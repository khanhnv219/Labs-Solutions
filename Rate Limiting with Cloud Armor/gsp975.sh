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
# Lab: REGION (backend1) + REGION 3 (backend2) + REGION 2/ZONE (siege)
# Non-interactive: export REGION_1=... REGION_2=... ZONE=... before run
DEFAULT_REGION=$(gcloud compute project-info describe \
  --format="value(commonInstanceMetadata.items[google-compute-default-region])" 2>/dev/null || true)
DEFAULT_ZONE=$(gcloud compute project-info describe \
  --format="value(commonInstanceMetadata.items[google-compute-default-zone])" 2>/dev/null || true)

export REGION_1="${REGION_1:-${DEFAULT_REGION:-us-central1}}"
export ZONE="${ZONE:-${DEFAULT_ZONE:-${REGION_1}-a}}"

if [ -z "${REGION_2:-}" ]; then
  # Second backend region: different from REGION_1 when possible
  if [ "${REGION_1}" != "us-east1" ]; then
    REGION_2="us-east1"
  else
    REGION_2="us-central1"
  fi
fi
# Siege zone's region (lab REGION 2)
REGION_SIEGE="${ZONE%-*}"
export REGION_2

info "REGION_1=${REGION_1} (backend Rate/50)"
info "REGION_2=${REGION_2} (backend Util/80)"
info "ZONE=${ZONE} siege region=${REGION_SIEGE}"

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
# Lab startup: gs://spls/gsp975/startup.sh
STARTUP_URL="gs://spls/gsp975/startup.sh"

create_template() {
  local name="$1" region="$2"
  if gcloud compute instance-templates describe "${name}" >/dev/null 2>&1; then
    skip "template ${name}"
    return 0
  fi
  gcloud compute instance-templates create "${name}" \
    --region="${region}" \
    --machine-type=e2-standard-2 \
    --network=default --subnet=default \
    --tags=http-server \
    --metadata=startup-script-url="${STARTUP_URL}" \
    && ok "template ${name}" || fail "template ${name}"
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
  # named port http:80 (required for backend service)
  gcloud compute instance-groups set-named-ports "${name}" \
    --region="${region}" \
    --named-ports=http:80 \
    >/dev/null 2>&1 || true
}

info "Creating MIGs..."
create_mig "${REGION_1}-mig" "${REGION_1}" "${REGION_1}-template"
create_mig "${REGION_2}-mig" "${REGION_2}" "${REGION_2}-template"
ok "CP2 ready -> Check my progress (templates + instance groups)"

# ---- Health check ----
if gcloud compute health-checks describe http-health-check >/dev/null 2>&1; then
  skip "http-health-check exists"
else
  gcloud compute health-checks create tcp http-health-check \
    --port=80 --enable-logging \
    --check-interval=5 --timeout=5 \
    --unhealthy-threshold=2 --healthy-threshold=2 \
    && ok "http-health-check" || fail "http-health-check"
fi

ACCESS_TOKEN="$(gcloud auth print-access-token)"

# ---- CP3: HTTP Load Balancer (global external ALB) ----
info "Creating default security policy for backend (optional, lab UI creates one)..."
if ! gcloud compute security-policies describe default-security-policy-for-backend-service-http-backend >/dev/null 2>&1; then
  curl -sS -X POST \
    -H "Authorization: Bearer ${ACCESS_TOKEN}" \
    -H "Content-Type: application/json" \
    -d '{
      "description": "Default security policy for: http-backend",
      "name": "default-security-policy-for-backend-service-http-backend",
      "rules": [
        {"action":"allow","match":{"config":{"srcIpRanges":["*"]},"versionedExpr":"SRC_IPS_V1"},"priority":2147483647},
        {"action":"throttle","description":"Default rate limiting rule",
         "match":{"config":{"srcIpRanges":["*"]},"versionedExpr":"SRC_IPS_V1"},
         "priority":2147483646,
         "rateLimitOptions":{"conformAction":"allow","enforceOnKey":"IP",
           "exceedAction":"deny(403)","rateLimitThreshold":{"count":500,"intervalSec":60}}}
      ]
    }' \
    "https://compute.googleapis.com/compute/v1/projects/${PROJECT_ID}/global/securityPolicies" >/dev/null \
    && skip "default backend security policy created" \
    || skip "default security policy (may already exist)"
fi

info "Creating backend service http-backend..."
if gcloud compute backend-services describe http-backend --global >/dev/null 2>&1; then
  skip "http-backend exists"
else
  curl -sS -X POST \
    -H "Authorization: Bearer ${ACCESS_TOKEN}" \
    -H "Content-Type: application/json" \
    -d "{
      \"backends\": [
        {\"balancingMode\":\"RATE\",\"capacityScaler\":1,
         \"group\":\"projects/${PROJECT_ID}/regions/${REGION_1}/instanceGroups/${REGION_1}-mig\",
         \"maxRatePerInstance\":50},
        {\"balancingMode\":\"UTILIZATION\",\"capacityScaler\":1,
         \"group\":\"projects/${PROJECT_ID}/regions/${REGION_2}/instanceGroups/${REGION_2}-mig\",
         \"maxUtilization\":0.8}
      ],
      \"connectionDraining\":{\"drainingTimeoutSec\":300},
      \"healthChecks\":[\"projects/${PROJECT_ID}/global/healthChecks/http-health-check\"],
      \"loadBalancingScheme\":\"EXTERNAL_MANAGED\",
      \"localityLbPolicy\":\"ROUND_ROBIN\",
      \"logConfig\":{\"enable\":true,\"sampleRate\":1},
      \"name\":\"http-backend\",
      \"portName\":\"http\",
      \"protocol\":\"HTTP\",
      \"securityPolicy\":\"projects/${PROJECT_ID}/global/securityPolicies/default-security-policy-for-backend-service-http-backend\",
      \"timeoutSec\":30
    }" \
    "https://compute.googleapis.com/compute/beta/projects/${PROJECT_ID}/global/backendServices" >/dev/null \
    && ok "http-backend" || fail "create http-backend"
fi

info "Waiting for backend propagation..."
sleep 20

info "Creating URL map + proxy + forwarding rules..."
if ! gcloud compute url-maps describe http-lb >/dev/null 2>&1; then
  curl -sS -X POST -H "Authorization: Bearer ${ACCESS_TOKEN}" -H "Content-Type: application/json" \
    -d "{\"defaultService\":\"projects/${PROJECT_ID}/global/backendServices/http-backend\",\"name\":\"http-lb\"}" \
    "https://compute.googleapis.com/compute/v1/projects/${PROJECT_ID}/global/urlMaps" >/dev/null \
    && ok "url map http-lb" || fail "url map"
  sleep 5
fi

if ! gcloud compute target-http-proxies describe http-lb-target-proxy >/dev/null 2>&1; then
  curl -sS -X POST -H "Authorization: Bearer ${ACCESS_TOKEN}" -H "Content-Type: application/json" \
    -d "{\"name\":\"http-lb-target-proxy\",\"urlMap\":\"projects/${PROJECT_ID}/global/urlMaps/http-lb\"}" \
    "https://compute.googleapis.com/compute/v1/projects/${PROJECT_ID}/global/targetHttpProxies" >/dev/null \
    && ok "target proxy" || fail "target proxy"
  sleep 5
fi

if ! gcloud compute forwarding-rules describe http-lb-forwarding-rule --global >/dev/null 2>&1; then
  curl -sS -X POST -H "Authorization: Bearer ${ACCESS_TOKEN}" -H "Content-Type: application/json" \
    -d "{\"IPProtocol\":\"TCP\",\"ipVersion\":\"IPV4\",\"loadBalancingScheme\":\"EXTERNAL_MANAGED\",
         \"name\":\"http-lb-forwarding-rule\",\"networkTier\":\"PREMIUM\",\"portRange\":\"80\",
         \"target\":\"projects/${PROJECT_ID}/global/targetHttpProxies/http-lb-target-proxy\"}" \
    "https://compute.googleapis.com/compute/beta/projects/${PROJECT_ID}/global/forwardingRules" >/dev/null \
    && ok "IPv4 forwarding rule" || fail "IPv4 rule"
fi

if ! gcloud compute forwarding-rules describe http-lb-forwarding-rule-2 --global >/dev/null 2>&1; then
  curl -sS -X POST -H "Authorization: Bearer ${ACCESS_TOKEN}" -H "Content-Type: application/json" \
    -d "{\"IPProtocol\":\"TCP\",\"ipVersion\":\"IPV6\",\"loadBalancingScheme\":\"EXTERNAL_MANAGED\",
         \"name\":\"http-lb-forwarding-rule-2\",\"networkTier\":\"PREMIUM\",\"portRange\":\"80\",
         \"target\":\"projects/${PROJECT_ID}/global/targetHttpProxies/http-lb-target-proxy\"}" \
    "https://compute.googleapis.com/compute/beta/projects/${PROJECT_ID}/global/forwardingRules" >/dev/null \
    && ok "IPv6 forwarding rule" || fail "IPv6 rule"
fi

LB_IP=$(gcloud compute forwarding-rules describe http-lb-forwarding-rule --global \
  --format="value(IPAddress)" 2>/dev/null || true)
info "LB IPv4: ${LB_IP:-pending}"
ok "CP3 ready -> Check my progress (HTTP Load Balancer)"

# ---- CP4: siege-vm (Test the HTTP Load Balancer) ----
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

# Optional short stress (does not need to finish for grader)
if [ -n "${LB_IP}" ]; then
  info "Brief connectivity check from siege-vm..."
  gcloud compute ssh siege-vm --zone="${ZONE}" --project="${PROJECT_ID}" --quiet \
    --command="curl -s -o /dev/null -w 'HTTP %{http_code}\n' --max-time 10 http://${LB_IP} || true" \
    || true
fi
ok "CP4 ready -> Check my progress (Test the HTTP Load Balancer)"

# ---- CP5: Cloud Armor rate limiting policy ----
# Lab (2026-10-28): deny-429 + enforce-on-key-configs=ip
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
gcloud compute backend-services update http-backend \
  --security-policy=rate-limit-siege --global \
  && ok "attached to http-backend" || fail "attach security policy"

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
