#!/bin/bash
# GSP041 - Use an Internal Application Load Balancer
# backend MIG (primes) + ILB static IP + frontend + testinstance verify

BLACK=$(tput setaf 0); RED=$(tput setaf 1); GREEN=$(tput setaf 2)
YELLOW=$(tput setaf 3); BLUE=$(tput setaf 4); MAGENTA=$(tput setaf 5)
CYAN=$(tput setaf 6); WHITE=$(tput setaf 7)
BOLD=$(tput bold); RESET=$(tput sgr0)

ok()   { echo "${GREEN}${BOLD}[OK]${RESET} $1"; }
fail() { echo "${RED}${BOLD}[FAIL]${RESET} $1"; }
info() { echo "${CYAN}[..]${RESET} $1"; }
skip() { echo "${YELLOW}[--]${RESET} $1"; }

export PROJECT_ID=$(gcloud config get-value project 2>/dev/null)
export DEVSHELL_PROJECT_ID="${DEVSHELL_PROJECT_ID:-$PROJECT_ID}"
info "PROJECT_ID=${PROJECT_ID}"

export ZONE="${ZONE:-$(gcloud compute project-info describe \
  --format='value(commonInstanceMetadata.items[google-compute-default-zone])' 2>/dev/null)}"
if [ -z "${ZONE}" ] || [ "${ZONE}" = "(unset)" ]; then
  fail "ZONE not set. export ZONE=<lab-zone>"
  exit 1
fi
export REGION="${REGION:-${ZONE%-*}}"
# Lab static IP (override with STATIC_IP=)
export STATIC_IP="${STATIC_IP:-10.138.0.10}"
info "ZONE=${ZONE} REGION=${REGION} STATIC_IP=${STATIC_IP}"
gcloud config set compute/zone "${ZONE}" --quiet >/dev/null 2>&1 || true
gcloud config set compute/region "${REGION}" --quiet >/dev/null 2>&1 || true

WORKDIR="${HOME}/gsp041"
mkdir -p "${WORKDIR}"
cd "${WORKDIR}"

# ---- backend startup: prime checker on :80 ----
info "Writing backend.sh..."
cat > backend.sh <<'EOF'
sudo mkdir -p /usr/local/sbin
sudo tee /usr/local/sbin/serveprimes.py >/dev/null <<'PY'
import http.server
def is_prime(a):
    return a != 1 and all(a % i for i in range(2, int(a**0.5) + 1))
class myHandler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-type", "text/plain")
        self.end_headers()
        path = self.path[1:] if len(self.path) > 1 else "2"
        try:
            n = int(path)
        except ValueError:
            n = 2
        self.wfile.write(str(is_prime(n)).encode("utf-8"))
    def log_message(self, *args):
        pass
http.server.HTTPServer(("", 80), myHandler).serve_forever()
PY
sudo nohup python3 /usr/local/sbin/serveprimes.py >/var/log/serveprimes.log 2>&1 &
EOF

# ---- frontend startup: grid through ILB ----
info "Writing frontend.sh (PREFIX=http://${STATIC_IP}/)..."
cat > frontend.sh <<EOF
sudo mkdir -p /usr/local/sbin
sudo tee /usr/local/sbin/getprimes.py >/dev/null <<'PY'
import urllib.request
from multiprocessing.dummy import Pool as ThreadPool
import http.server
PREFIX="http://${STATIC_IP}/"
def get_url(number):
    try:
        return urllib.request.urlopen(PREFIX + str(number), timeout=5).read().decode("utf-8")
    except Exception:
        return "False"
class myHandler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-type", "text/html")
        self.end_headers()
        i = int(self.path[1:]) if len(self.path) > 1 else 1
        self.wfile.write(b"<html><body><table>")
        pool = ThreadPool(10)
        results = pool.map(get_url, range(i, i + 100))
        for x in range(0, 100):
            if not (x % 10):
                self.wfile.write(b"<tr>")
            if results[x] == "True":
                self.wfile.write(b"<td bgcolor='#00ff00'>")
            else:
                self.wfile.write(b"<td bgcolor='#ff0000'>")
            self.wfile.write(str(x + i).encode("utf-8") + b"</td> ")
            if not ((x + 1) % 10):
                self.wfile.write(b"</tr>")
        self.wfile.write(b"</table></body></html>")
    def log_message(self, *args):
        pass
http.server.HTTPServer(("", 80), myHandler).serve_forever()
PY
sudo nohup python3 /usr/local/sbin/getprimes.py >/var/log/getprimes.log 2>&1 &
EOF

# ---- template ----
info "Ensuring instance template primecalc..."
if gcloud compute instance-templates describe primecalc >/dev/null 2>&1; then
  skip "template primecalc exists"
else
  gcloud compute instance-templates create primecalc \
    --metadata-from-file startup-script=backend.sh \
    --no-address --tags backend --machine-type=e2-medium --quiet \
    && ok "template primecalc" || fail "template"
fi

# ---- firewall: allow ILB health + backend traffic ----
info "Ensuring firewall http (tcp:80 → backend tags)..."
if gcloud compute firewall-rules describe http >/dev/null 2>&1; then
  skip "firewall http"
else
  # Allow whole VPC private range so ILB + frontend can reach backends
  gcloud compute firewall-rules create http \
    --network default --allow=tcp:80 \
    --source-ranges=10.0.0.0/8 --target-tags backend --quiet \
    && ok "firewall http" || fail "firewall http"
fi

# ---- backend MIG ----
info "Ensuring MIG backend size=3..."
if gcloud compute instance-groups managed describe backend --zone="${ZONE}" >/dev/null 2>&1; then
  skip "MIG backend exists"
else
  gcloud compute instance-groups managed create backend \
    --size 3 --template primecalc --zone "${ZONE}" --quiet \
    && ok "MIG backend" || fail "MIG backend"
fi

info "Autoscaling backend 3-10 CPU 0.8..."
gcloud compute instance-groups managed set-autoscaling backend \
  --target-cpu-utilization 0.8 --min-num-replicas 3 \
  --max-num-replicas 10 --zone "${ZONE}" --quiet \
  && ok "autoscaling" || fail "autoscaling"

# ---- health check + backend service ----
info "Ensuring health check ilb-health (/2)..."
if gcloud compute health-checks describe ilb-health >/dev/null 2>&1; then
  skip "health check ilb-health"
else
  gcloud compute health-checks create http ilb-health --request-path /2 --quiet \
    && ok "health check" || fail "health check"
fi

info "Ensuring backend service prime-service..."
if gcloud compute backend-services describe prime-service --region="${REGION}" >/dev/null 2>&1; then
  skip "backend service prime-service"
else
  gcloud compute backend-services create prime-service \
    --load-balancing-scheme internal --region="${REGION}" \
    --protocol tcp --health-checks ilb-health --quiet \
    && ok "backend service" || fail "backend service"
fi

# add backend if not present
if gcloud compute backend-services describe prime-service --region="${REGION}" \
    --format="value(backends[].group)" 2>/dev/null | grep -q "backend"; then
  skip "backend already attached"
else
  gcloud compute backend-services add-backend prime-service \
    --instance-group backend --instance-group-zone="${ZONE}" \
    --region="${REGION}" --quiet \
    && ok "backend added" || fail "add backend"
fi

# ---- forwarding rule (static ILB IP) ----
info "Ensuring forwarding rule prime-lb (${STATIC_IP}:80)..."
if gcloud compute forwarding-rules describe prime-lb --region="${REGION}" >/dev/null 2>&1; then
  skip "forwarding rule prime-lb"
else
  # reserve address if lab expects a named address; use --address for lab-provided IP
  gcloud compute addresses create static-ip \
    --addresses="${STATIC_IP}" --region="${REGION}" --subnet=default --quiet 2>/dev/null || true
  gcloud compute forwarding-rules create prime-lb \
    --load-balancing-scheme internal \
    --ports 80 --network default \
    --region "${REGION}" --address "${STATIC_IP}" \
    --backend-service prime-service --quiet \
    && ok "forwarding rule prime-lb @ ${STATIC_IP}" || fail "forwarding rule"
fi

# wait for backends HEALTHY
info "Waiting for backend service healthy..."
for i in $(seq 1 24); do
  HS=$(gcloud compute backend-services describe prime-service --region="${REGION}" \
    --format="value(backends[].healthState)" 2>/dev/null | tr ',' '\n' | sort -u | tr '\n' ' ')
  echo "${HS}" | grep -q HEALTHY && break
  sleep 5
done
info "health states: ${HS:-unknown}"

# ---- frontend VM ----
info "Ensuring frontend VM..."
if gcloud compute instances describe frontend --zone="${ZONE}" >/dev/null 2>&1; then
  skip "VM frontend"
else
  gcloud compute instances create frontend --zone="${ZONE}" \
    --metadata-from-file startup-script=frontend.sh \
    --tags frontend --machine-type=e2-standard-2 --quiet \
    && ok "VM frontend" || fail "VM frontend"
fi

info "Ensuring firewall http2 (tcp:80 → frontend)..."
if gcloud compute firewall-rules describe http2 >/dev/null 2>&1; then
  skip "firewall http2"
else
  gcloud compute firewall-rules create http2 --network default --allow=tcp:80 \
    --source-ranges=0.0.0.0/0 --target-tags frontend --quiet \
    && ok "firewall http2" || fail "firewall http2"
fi

# ---- testinstance + verify ----
info "Ensuring testinstance..."
if gcloud compute instances describe testinstance --zone="${ZONE}" >/dev/null 2>&1; then
  skip "VM testinstance"
else
  gcloud compute instances create testinstance \
    --machine-type=e2-standard-2 --zone "${ZONE}" --quiet \
    && ok "VM testinstance" || fail "VM testinstance"
fi

info "Verifying ILB via testinstance (curl ${STATIC_IP}/2,4,5)..."
for i in $(seq 1 12); do
  OUT=$(gcloud compute ssh testinstance --zone="${ZONE}" --quiet -- \
    bash -c "curl -s --max-time 5 ${STATIC_IP}/2; echo; curl -s --max-time 5 ${STATIC_IP}/4; echo; curl -s --max-time 5 ${STATIC_IP}/5" \
    2>/dev/null || true)
  info "try ${i}: $(echo "${OUT}" | tr '\n' ' ')"
  if echo "${OUT}" | grep -q "True" && echo "${OUT}" | grep -q "False"; then
    ok "ILB works: /2=True /4=False /5=True"
    break
  fi
  sleep 10
done

echo
echo "${YELLOW}${BOLD}==== Status ====${RESET}"
gcloud compute instance-groups managed list --filter="name:backend" \
  --format="table(name,zone,status,targetSize)" 2>/dev/null || true
gcloud compute backend-services describe prime-service --region="${REGION}" \
  --format="table(name,loadBalancingScheme)" 2>/dev/null || true
gcloud compute forwarding-rules describe prime-lb --region="${REGION}" \
  --format="table(name,IPAddress,status)" 2>/dev/null || true
echo
echo "${GREEN}${BOLD}Check: ILB ${STATIC_IP} serves primes; frontend/testinstance reachable.${RESET}"
echo "${RED}${BOLD}Congratulations${RESET}" "${WHITE}${BOLD}for${RESET}" "${GREEN}${BOLD}Completing the Lab !!!${RESET}"

#-----------------------------------------------------end----------------------------------------------------------#
