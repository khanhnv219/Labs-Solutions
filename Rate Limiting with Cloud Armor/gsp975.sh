#!/bin/bash
# GSP975 - Rate Limiting with Cloud Armor
# CP1 firewall (20) | CP2 templates+MIGs (20) | CP3 HTTP LB (20)
# CP4 Test LB / siege-vm (20) | CP5 Cloud Armor rate-limit (20)

BLACK=`tput setaf 0`
RED=`tput setaf 1`
GREEN=`tput setaf 2`
YELLOW=`tput setaf 3`
BLUE=`tput setaf 4`
MAGENTA=`tput setaf 5`
CYAN=`tput setaf 6`
WHITE=`tput setaf 7`

BG_BLACK=`tput setab 0`
BG_RED=`tput setab 1`
BG_GREEN=`tput setab 2`
BG_YELLOW=`tput setab 3`
BG_BLUE=`tput setab 4`
BG_MAGENTA=`tput setab 5`
BG_CYAN=`tput setab 6`
BG_WHITE=`tput setab 7`

BOLD=`tput bold`
RESET=`tput sgr0`
#----------------------------------------------------start--------------------------------------------------#

echo "${YELLOW}${BOLD}Starting${RESET}" "${GREEN}${BOLD}Execution${RESET}"

ok()   { echo "${GREEN}${BOLD}[OK]${RESET} $1"; }
fail() { echo "${RED}${BOLD}[FAIL]${RESET} $1"; }
info() { echo "${CYAN}[..]${RESET} $1"; }
skip() { echo "${YELLOW}[--]${RESET} $1"; }

export PROJECT_ID=$(gcloud config get-value project 2>/dev/null)
export DEVSHELL_PROJECT_ID="${DEVSHELL_PROJECT_ID:-$PROJECT_ID}"
export PROJECT_NUMBER=$(gcloud projects describe "${PROJECT_ID}" --format="value(projectNumber)" 2>/dev/null)
info "PROJECT_ID=${PROJECT_ID}"

# ---- Regions / zone ----
# Lab panel: REGION (backend1), REGION 3 (backend2), REGION 2 + ZONE (siege)
# export REGION_1=... REGION_2=... ZONE=... before run if auto-detect wrong
DEFAULT_REGION=$(gcloud compute project-info describe \
  --format="value(commonInstanceMetadata.items[google-compute-default-region])" 2>/dev/null || true)
DEFAULT_ZONE=$(gcloud compute project-info describe \
  --format="value(commonInstanceMetadata.items[google-compute-default-zone])" 2>/dev/null || true)

export REGION_1="${REGION_1:-${DEFAULT_REGION:-us-central1}}"
export ZONE="${ZONE:-${DEFAULT_ZONE:-${REGION_1}-a}}"

if [ -z "${REGION_2:-}" ]; then
  if [ "${REGION_1}" != "us-east1" ]; then
    REGION_2="us-east1"
  else
    REGION_2="us-central1"
  fi
fi
export REGION_2

info "REGION_1=${REGION_1} (Rate/50)"
info "REGION_2=${REGION_2} (Util/80)"
info "ZONE=${ZONE}"

# ---- APIs ----
gcloud services enable \
  compute.googleapis.com \
  osconfig.googleapis.com \
  --quiet >/dev/null 2>&1 || true

# ---- CP1: Firewalls ----
info "Creating firewall rules..."
if gcloud compute firewall-rules describe default-allow-http >/dev/null 2>&1; then
  skip "default-allow-http exists"
else
  gcloud compute firewall-rules create default-allow-http \
    --direction=INGRESS --priority=1000 --network=default \
    --action=ALLOW --rules=tcp:80 \
    --source-ranges=0.0.0.0/0 \
    --target-tags=http-server \
    && ok "default-allow-http" || fail "default-allow-http"
fi

if gcloud compute firewall-rules describe default-allow-health-check >/dev/null 2>&1; then
  skip "default-allow-health-check exists"
else
  gcloud compute firewall-rules create default-allow-health-check \
    --direction=INGRESS --priority=1000 --network=default \
    --action=ALLOW --rules=tcp:80 \
    --source-ranges=130.211.0.0/22,35.191.0.0/16 \
    --target-tags=http-server \
    && ok "default-allow-health-check" || fail "default-allow-health-check"
fi
ok "CP1 ready -> Check my progress (firewall)"

# ---- CP2: Instance templates + MIGs ----
STARTUP_URL="gs://spls/gsp975/startup.sh"

create_template() {
  local name="$1" region="$2"
  if gcloud compute instance-templates describe "${name}" >/dev/null 2>&1; then
    skip "template ${name}"
    return 0
  fi
  # Global template with regional subnet (lab: Location=Global, Subnet default(REGION))
  gcloud compute instance-templates create "${name}" \
    --machine-type=e2-standard-2 \
    --network-interface="network=default,subnet=default" \
    --tags=http-server \
    --metadata=startup-script-url="${STARTUP_URL}" \
    && ok "template ${name}" || {
      # fallback: regional template
      gcloud compute instance-templates create "${name}" \
        --region="${region}" \
        --machine-type=e2-standard-2 \
        --network=default --subnet=default \
        --tags=http-server \
        --metadata=startup-script-url="${STARTUP_URL}" \
        && ok "template ${name} (regional)" || fail "template ${name}"
    }
}

info "Creating instance templates..."
create_template "${REGION_1}-template" "${REGION_1}"
create_template "${REGION_2}-template" "${REGION_2}"

create_mig() {
  local name="$1" region="$2" template="$3"
  if gcloud compute instance-groups managed describe "${name}" --region="${region}" >/dev/null 2>&1; then
    skip "mig ${name}"
  else
    gcloud compute instance-groups managed create "${name}" \
      --region="${region}" --template="${template}" --size=1 \
      && ok "mig ${name}" || fail "mig ${name}"
  fi
  gcloud compute instance-groups managed set-autoscaling "${name}" \
    --region="${region}" \
    --min-num-replicas=1 --max-num-replicas=5 \
    --target-cpu-utilization=0.8 --cool-down-period=45 \
    >/dev/null 2>&1 || true
  # named port http:80 (required for backend service portName=http)
  gcloud compute instance-groups set-named-ports "${name}" \
    --region="${region}" \
    --named-ports=http:80 \
    >/dev/null 2>&1 || true
}

info "Creating MIGs..."
create_mig "${REGION_1}-mig" "${REGION_1}" "${REGION_1}-template"
create_mig "${REGION_2}-mig" "${REGION_2}" "${REGION_2}-template"

# Wait for at least 1 running instance per MIG (health check needs it)
wait_mig() {
  local name="$1" region="$2"
  info "Waiting for instances in ${name}..."
  for i in $(seq 1 36); do
    count=$(gcloud compute instance-groups managed list-instances "${name}" \
      --region="${region}" --format="value(status)" 2>/dev/null \
      | grep -c RUNNING || true)
    if [ "${count:-0}" -ge 1 ]; then
      ok "${name}: ${count} RUNNING"
      return 0
    fi
    sleep 10
  done
  fail "${name}: no RUNNING instance yet (continue anyway)"
}
wait_mig "${REGION_1}-mig" "${REGION_1}"
wait_mig "${REGION_2}-mig" "${REGION_2}"
ok "CP2 ready -> Check my progress (templates + instance groups)"

# ---- Health check (lab: TCP port 80) ----
if gcloud compute health-checks describe http-health-check >/dev/null 2>&1; then
  skip "http-health-check exists"
else
  gcloud compute health-checks create tcp http-health-check \
    --port=80 --enable-logging \
    --check-interval=5 --timeout=5 \
    --unhealthy-threshold=2 --healthy-threshold=2 \
    && ok "http-health-check" || fail "http-health-check"
fi

# ---- CP3: HTTP Load Balancer (Global external ALB) ----
# Use gcloud (not REST) so errors surface; no security policy on create (attach in CP5)

info "Creating backend service http-backend..."
if gcloud compute backend-services describe http-backend --global >/dev/null 2>&1; then
  skip "http-backend exists"
else
  if gcloud compute backend-services create http-backend \
      --global \
      --load-balancing-scheme=EXTERNAL_MANAGED \
      --protocol=HTTP \
      --port-name=http \
      --health-checks=http-health-check \
      --enable-logging --logging-sample-rate=1.0 \
      --description="http backend"; then
    ok "http-backend created"
  else
    fail "create http-backend"
  fi
fi

# Attach backends (regional MIGs). Named port must be http:80.
info "Adding backends..."
if gcloud compute backend-services add-backend http-backend --global \
    --instance-group="${REGION_1}-mig" --region="${REGION_1}" \
    --balancing-mode=RATE --max-rate-per-instance=50 \
    --capacity-scaler=1.0 2>/dev/null; then
  ok "backend ${REGION_1}-mig RATE 50"
elif gcloud compute backend-services describe http-backend --global \
    --format="value(backends[].group)" 2>/dev/null | grep -q "${REGION_1}-mig"; then
  skip "backend ${REGION_1}-mig already attached"
else
  fail "add-backend ${REGION_1}-mig"
  gcloud compute backend-services add-backend http-backend --global \
    --instance-group="${REGION_1}-mig" --region="${REGION_1}" \
    --balancing-mode=RATE --max-rate-per-instance=50 || true
fi

if gcloud compute backend-services add-backend http-backend --global \
    --instance-group="${REGION_2}-mig" --region="${REGION_2}" \
    --balancing-mode=UTILIZATION --max-utilization=0.8 \
    --capacity-scaler=1.0 2>/dev/null; then
  ok "backend ${REGION_2}-mig UTIL 0.8"
elif gcloud compute backend-services describe http-backend --global \
    --format="value(backends[].group)" 2>/dev/null | grep -q "${REGION_2}-mig"; then
  skip "backend ${REGION_2}-mig already attached"
else
  fail "add-backend ${REGION_2}-mig"
fi

info "Waiting for backends to register..."
sleep 15
gcloud compute backend-services describe http-backend --global \
  --format="table(name, backends[].group, backends[].balancingMode)" 2>/dev/null || true

# URL map
if ! gcloud compute url-maps describe http-lb >/dev/null 2>&1; then
  gcloud compute url-maps create http-lb \
    --default-service=http-backend \
    && ok "url map http-lb" || fail "url map http-lb"
else
  skip "http-lb exists"
fi

# Target proxy
if ! gcloud compute target-http-proxies describe http-lb-target-proxy >/dev/null 2>&1; then
  gcloud compute target-http-proxies create http-lb-target-proxy \
    --url-map=http-lb \
    && ok "target proxy" || fail "target proxy"
else
  skip "http-lb-target-proxy exists"
fi

# Forwarding rules IPv4 + IPv6 (Global external ALB)
if ! gcloud compute forwarding-rules describe http-lb-forwarding-rule --global >/dev/null 2>&1; then
  gcloud compute forwarding-rules create http-lb-forwarding-rule \
    --global \
    --load-balancing-scheme=EXTERNAL_MANAGED \
    --network-tier=PREMIUM \
    --ip-version=IPV4 \
    --target-http-proxy=http-lb-target-proxy \
    --ports=80 \
    && ok "IPv4 forwarding rule" || fail "IPv4 forwarding rule"
else
  skip "http-lb-forwarding-rule exists"
fi

if ! gcloud compute forwarding-rules describe http-lb-forwarding-rule-2 --global >/dev/null 2>&1; then
  gcloud compute forwarding-rules create http-lb-forwarding-rule-2 \
    --global \
    --load-balancing-scheme=EXTERNAL_MANAGED \
    --network-tier=PREMIUM \
    --ip-version=IPV6 \
    --target-http-proxy=http-lb-target-proxy \
    --ports=80 \
    && ok "IPv6 forwarding rule" || fail "IPv6 forwarding rule"
else
  skip "http-lb-forwarding-rule-2 exists"
fi

LB_IP=$(gcloud compute forwarding-rules describe http-lb-forwarding-rule --global \
  --format="value(IPAddress)" 2>/dev/null || true)
info "LB IPv4: ${LB_IP:-pending}"

# Verify CP3 resources exist
MISSING=0
for r in "backend-services http-backend --global" "url-maps http-lb" \
         "target-http-proxies http-lb-target-proxy" \
         "forwarding-rules http-lb-forwarding-rule --global"; do
  # shellcheck disable=SC2086
  if ! gcloud compute $r >/dev/null 2>&1; then
    fail "missing: gcloud compute $r"
    MISSING=1
  fi
done
if [ "${MISSING}" -eq 0 ]; then
  ok "CP3 ready -> Check my progress (HTTP Load Balancer)"
else
  fail "CP3 incomplete - see errors above"
fi

# ---- CP4: siege-vm ----
info "Creating siege-vm in ${ZONE}..."
if gcloud compute instances describe siege-vm --zone="${ZONE}" >/dev/null 2>&1; then
  skip "siege-vm exists"
else
  gcloud compute instances create siege-vm \
    --project="${PROJECT_ID}" \
    --zone="${ZONE}" \
    --machine-type=e2-medium \
    --network-interface=network-tier=PREMIUM,stack-type=IPV4_ONLY,subnet=default \
    --tags=http-server \
    --metadata=enable-oslogin=TRUE \
    --maintenance-policy=MIGRATE \
    --scopes=https://www.googleapis.com/auth/devstorage.read_only,https://www.googleapis.com/auth/logging.write,https://www.googleapis.com/auth/monitoring.write \
    --create-disk=auto-delete=yes,boot=yes,device-name=siege-vm,mode=rw,size=10,type=pd-balanced \
    --image-family=debian-12 --image-project=debian-cloud \
    && ok "siege-vm" || fail "create siege-vm"
fi

info "Installing siege on siege-vm..."
gcloud compute ssh siege-vm \
  --zone="${ZONE}" --project="${PROJECT_ID}" --quiet \
  --command="sudo apt-get update -qq && sudo apt-get -y install siege -qq" \
  && ok "siege installed" || fail "install siege"

# Wait for LB to answer 200 (up to ~6 min) then check from siege-vm
if [ -n "${LB_IP}" ]; then
  info "Waiting for http://${LB_IP} -> 200 (up to 6 min)..."
  for i in $(seq 1 36); do
    CODE=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://${LB_IP}/" 2>/dev/null || echo 000)
    if [ "${CODE}" = "200" ]; then
      ok "LB HTTP 200 from Cloud Shell (${i})"
      break
    fi
    sleep 10
  done
  info "Connectivity check from siege-vm..."
  gcloud compute ssh siege-vm --zone="${ZONE}" --project="${PROJECT_ID}" --quiet \
    --command="curl -s -o /dev/null -w 'HTTP %{http_code}\n' --max-time 15 http://${LB_IP} || true" \
    || true
fi
ok "CP4 ready -> Check my progress (Test the HTTP Load Balancer)"

# ---- CP5: Cloud Armor rate limiting policy ----
info "Creating Cloud Armor policy rate-limit-siege..."
if gcloud compute security-policies describe rate-limit-siege >/dev/null 2>&1; then
  skip "rate-limit-siege exists"
else
  gcloud compute security-policies create rate-limit-siege \
    --description="policy for rate limiting" \
    && ok "policy created" || fail "create rate-limit-siege"
fi

if gcloud compute security-policies rules describe 100 --security-policy=rate-limit-siege >/dev/null 2>&1; then
  skip "rule 100 exists"
else
  gcloud beta compute security-policies rules create 100 \
    --security-policy=rate-limit-siege \
    --expression="true" \
    --action=rate-based-ban \
    --rate-limit-threshold-count=50 \
    --rate-limit-threshold-interval-sec=120 \
    --ban-duration-sec=300 \
    --conform-action=allow \
    --exceed-action=deny-429 \
    --enforce-on-key-configs=ip \
    && ok "rule 100 rate-based-ban" || fail "create rule 100"
fi

info "Attaching rate-limit-siege to http-backend..."
if gcloud compute backend-services update http-backend \
    --security-policy=rate-limit-siege --global 2>/dev/null; then
  ok "attached to http-backend"
else
  # maybe already attached
  POLICY=$(gcloud compute backend-services describe http-backend --global \
    --format="value(securityPolicy)" 2>/dev/null || true)
  if echo "${POLICY}" | grep -q rate-limit-siege; then
    skip "already attached"
  else
    fail "attach security policy: ${POLICY}"
    gcloud compute backend-services update http-backend \
      --security-policy=rate-limit-siege --global || true
  fi
fi

echo
echo "${YELLOW}${BOLD}==== Checkpoint status ====${RESET}"
echo "1. Firewall:"
gcloud compute firewall-rules list --filter="name:(default-allow-http OR default-allow-health-check)" \
  --format="table(name)" 2>/dev/null
echo "2. Templates / MIGs:"
gcloud compute instance-templates list --format="value(name)" 2>/dev/null | grep template || true
gcloud compute instance-groups managed list --format="table(name,region)" 2>/dev/null || true
echo "3. LB:"
gcloud compute url-maps list --format="value(name)" 2>/dev/null | grep http-lb || true
gcloud compute forwarding-rules list --global --filter="name:http-lb" \
  --format="table(name,IPAddress,IPVersion)" 2>/dev/null || true
gcloud compute backend-services describe http-backend --global \
  --format="table(name, backends[].group)" 2>/dev/null || true
echo "   IPv4=${LB_IP:-?}"
echo "4. siege-vm:"
gcloud compute instances list --filter="name:siege-vm" --format="table(name,zone,status)" 2>/dev/null || true
echo "5. Cloud Armor:"
gcloud compute security-policies list --format="table(name)" 2>/dev/null | grep -E 'NAME|rate-limit' || true
gcloud compute backend-services describe http-backend --global \
  --format="value(securityPolicy)" 2>/dev/null || true
echo
echo "${GREEN}${BOLD}Click Check my progress in order: firewall -> templates/MIGs -> LB -> Test -> Armor.${RESET}"
echo "${RED}${BOLD}Congratulations${RESET}" "${WHITE}${BOLD}for${RESET}" "${GREEN}${BOLD}Completing the Lab !!!${RESET}"

#-----------------------------------------------------end----------------------------------------------------------#
