#!/bin/bash
# GSP215 - Configure an Application Load Balancer with Google Cloud Armor
# CP1 firewall | CP2 templates+MIGs | CP3 global external ALB | CP4 siege test | CP5 denylist

BLACK=$(tput setaf 0); RED=$(tput setaf 1); GREEN=$(tput setaf 2)
YELLOW=$(tput setaf 3); BLUE=$(tput setaf 4); MAGENTA=$(tput setaf 5)
CYAN=$(tput setaf 6); WHITE=$(tput setaf 7)
BOLD=$(tput bold); RESET=$(tput sgr0)

ok()   { echo "${GREEN}${BOLD}[OK]${RESET} $1"; }
fail() { echo "${RED}${BOLD}[FAIL]${RESET} $1"; }
info() { echo "${CYAN}[..]${RESET} $1"; }
skip() { echo "${YELLOW}[--]${RESET} $1"; }

echo "${YELLOW}${BOLD}Starting${RESET}" "${GREEN}${BOLD}GSP215${RESET}"

export PROJECT_ID=$(gcloud config get-value project 2>/dev/null)
export DEVSHELL_PROJECT_ID="${DEVSHELL_PROJECT_ID:-$PROJECT_ID}"
info "PROJECT_ID=${PROJECT_ID}"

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

info "REGION_1=${REGION_1}  REGION_2=${REGION_2}  ZONE=${ZONE}"

gcloud services enable compute.googleapis.com --quiet >/dev/null 2>&1 || true

STARTUP_URL="gs://spls/gsp215/gcpnet/httplb/startup.sh"

# ---- CP1: Firewalls ----
if gcloud compute firewall-rules describe default-allow-http >/dev/null 2>&1; then
  skip "default-allow-http exists"
else
  gcloud compute firewall-rules create default-allow-http \
    --direction=INGRESS --priority=1000 --network=default \
    --action=ALLOW --rules=tcp:80 \
    --source-ranges=0.0.0.0/0 --target-tags=http-server \
    && ok "default-allow-http" || fail "default-allow-http"
fi

if gcloud compute firewall-rules describe default-allow-health-check >/dev/null 2>&1; then
  skip "default-allow-health-check exists"
else
  gcloud compute firewall-rules create default-allow-health-check \
    --direction=INGRESS --priority=1000 --network=default \
    --action=ALLOW --rules=tcp:80 \
    --source-ranges=130.211.0.0/22,35.191.0.0/16 --target-tags=http-server \
    && ok "default-allow-health-check" || fail "default-allow-health-check"
fi
ok "CP1 ready"

create_template() {
  local name="$1" region="$2"
  if gcloud compute instance-templates describe "${name}" >/dev/null 2>&1; then
    skip "template ${name}"
    return 0
  fi
  gcloud compute instance-templates create "${name}" \
    --machine-type=e2-micro \
    --network=default --subnet=default \
    --region="${region}" \
    --tags=http-server \
    --metadata=startup-script-url="${STARTUP_URL}" \
    && ok "template ${name}" || fail "template ${name}"
}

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
    --min-num-replicas=1 --max-num-replicas=2 \
    --target-cpu-utilization=0.8 --cool-down-period=45 \
    >/dev/null 2>&1 || true
  gcloud compute instance-groups set-named-ports "${name}" \
    --region="${region}" --named-ports=http:80 \
    >/dev/null 2>&1 || true
}

create_mig "${REGION_1}-mig" "${REGION_1}" "${REGION_1}-template"
create_mig "${REGION_2}-mig" "${REGION_2}" "${REGION_2}-template"

for pair in "${REGION_1}-mig:${REGION_1}" "${REGION_2}-mig:${REGION_2}"; do
  mig="${pair%%:*}"
  reg="${pair##*:}"
  info "Waiting for instances in ${mig}..."
  for _ in $(seq 1 30); do
  count=$(gcloud compute instance-groups managed list-instances "${mig}" \
    --region="${reg}" --format="value(status)" 2>/dev/null | grep -c RUNNING || true)
    [ "${count:-0}" -ge 1 ] && break
    sleep 10
  done
done
ok "CP2 ready"

if gcloud compute health-checks describe http-health-check >/dev/null 2>&1; then
  skip "http-health-check exists"
else
  gcloud compute health-checks create tcp http-health-check \
    --port=80 --check-interval=5 --timeout=5 \
    --unhealthy-threshold=2 --healthy-threshold=2 \
    && ok "http-health-check" || fail "http-health-check"
fi

if ! gcloud compute backend-services describe http-backend --global >/dev/null 2>&1; then
  gcloud compute backend-services create http-backend \
    --global --load-balancing-scheme=EXTERNAL_MANAGED \
    --protocol=HTTP --port-name=http \
    --health-checks=http-health-check \
    --enable-logging --logging-sample-rate=1.0 \
    && ok "http-backend" || fail "http-backend"
else
  skip "http-backend exists"
fi

gcloud compute backend-services add-backend http-backend --global \
  --instance-group="${REGION_1}-mig" --region="${REGION_1}" \
  --balancing-mode=RATE --max-rate-per-instance=50 --capacity-scaler=1.0 \
  2>/dev/null || skip "backend ${REGION_1}-mig may exist"

gcloud compute backend-services add-backend http-backend --global \
  --instance-group="${REGION_2}-mig" --region="${REGION_2}" \
  --balancing-mode=UTILIZATION --max-utilization=0.8 --capacity-scaler=1.0 \
  2>/dev/null || skip "backend ${REGION_2}-mig may exist"

sleep 15

if ! gcloud compute url-maps describe http-lb >/dev/null 2>&1; then
  gcloud compute url-maps create http-lb --default-service=http-backend \
    && ok "url map http-lb" || fail "url map"
else
  skip "http-lb exists"
fi

if ! gcloud compute target-http-proxies describe http-lb-target-proxy >/dev/null 2>&1; then
  gcloud compute target-http-proxies create http-lb-target-proxy --url-map=http-lb \
    && ok "target proxy" || fail "target proxy"
else
  skip "http-lb-target-proxy exists"
fi

if ! gcloud compute forwarding-rules describe http-lb-forwarding-rule --global >/dev/null 2>&1; then
  gcloud compute forwarding-rules create http-lb-forwarding-rule \
    --global --load-balancing-scheme=EXTERNAL_MANAGED --network-tier=PREMIUM \
    --ip-version=IPV4 --target-http-proxy=http-lb-target-proxy --ports=80 \
    && ok "IPv4 forwarding rule" || fail "IPv4 FR"
else
  skip "http-lb-forwarding-rule exists"
fi

if ! gcloud compute forwarding-rules describe http-lb-forwarding-rule-2 --global >/dev/null 2>&1; then
  gcloud compute forwarding-rules create http-lb-forwarding-rule-2 \
    --global --load-balancing-scheme=EXTERNAL_MANAGED --network-tier=PREMIUM \
    --ip-version=IPV6 --target-http-proxy=http-lb-target-proxy --ports=80 \
    && ok "IPv6 forwarding rule" || fail "IPv6 FR"
else
  skip "http-lb-forwarding-rule-2 exists"
fi

LB_IP=$(gcloud compute forwarding-rules describe http-lb-forwarding-rule --global \
  --format="value(IPAddress)" 2>/dev/null || true)
info "LB IPv4: ${LB_IP:-pending}"
ok "CP3 ready"

if ! gcloud compute instances describe siege-vm --zone="${ZONE}" >/dev/null 2>&1; then
  gcloud compute instances create siege-vm \
    --project="${PROJECT_ID}" --zone="${ZONE}" \
    --machine-type=e2-medium \
    --network-interface=network-tier=PREMIUM,stack-type=IPV4_ONLY,subnet=default \
    --metadata=enable-oslogin=TRUE \
    --image-family=debian-12 --image-project=debian-cloud \
    --boot-disk-size=10 --boot-disk-type=pd-balanced \
    && ok "siege-vm" || fail "siege-vm"
else
  skip "siege-vm exists"
fi

EXTERNAL_IP=$(gcloud compute instances describe siege-vm --zone="${ZONE}" \
  --format="get(networkInterfaces[0].accessConfigs[0].natIP)" 2>/dev/null || true)
info "siege-vm IP: ${EXTERNAL_IP:-?}"

if [ -n "${LB_IP}" ] && [ -n "${EXTERNAL_IP}" ]; then
  gcloud compute ssh siege-vm --zone="${ZONE}" --project="${PROJECT_ID}" --quiet \
    --command="sudo apt-get update -qq && sudo apt-get -y install siege -qq && export LB_IP=${LB_IP} && siege -c 150 -t120s http://\$LB_IP" \
    || true
fi
ok "CP4 ready (Test LB + siege)"

if ! gcloud compute security-policies describe denylist-siege >/dev/null 2>&1; then
  gcloud compute security-policies create denylist-siege \
    && ok "policy denylist-siege" || fail "create policy"
else
  skip "denylist-siege exists"
fi

if [ -n "${EXTERNAL_IP}" ]; then
  if gcloud compute security-policies rules describe 100 --security-policy=denylist-siege >/dev/null 2>&1; then
    skip "rule 100 exists"
  else
    gcloud compute security-policies rules create 100 \
      --security-policy=denylist-siege \
      --action=deny-403 \
      --src-ip-ranges="${EXTERNAL_IP}/32" \
      && ok "denylist rule for ${EXTERNAL_IP}" || fail "deny rule"
  fi
  gcloud compute backend-services update http-backend \
    --security-policy=denylist-siege --global \
    && ok "policy attached to http-backend" || fail "attach policy"
fi
ok "CP5 ready"

echo
echo "${GREEN}${BOLD}Check my progress: firewall -> templates/MIGs -> ALB -> Test -> Denylist.${RESET}"
echo "${RED}${BOLD}Congratulations${RESET}" "${WHITE}${BOLD}for${RESET}" "${GREEN}${BOLD}Completing the Lab !!!${RESET}"

cd ~ || true
for file in gsp* arc* shell*; do
  [ -f "$file" ] && rm -f "$file" && echo "File removed: $file"
done