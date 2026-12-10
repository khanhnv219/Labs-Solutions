#!/bin/bash
# GSP089 - Cloud Monitoring: Qwik Start
# CP1 Create VM | CP2 Apache2 + HTTP 200 | CP3 Uptime + Alert policy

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
info "PROJECT_ID=${PROJECT_ID}"

export ZONE="${ZONE:-$(gcloud compute project-info describe \
  --format="value(commonInstanceMetadata.items[google-compute-default-zone])" 2>/dev/null)}"
export REGION="${REGION:-${ZONE%-*}}"
if [ -z "${ZONE}" ] || [ "${ZONE}" = "(unset)" ]; then
  fail "ZONE not set. export ZONE=<lab-zone>"
  exit 1
fi
info "ZONE=${ZONE} REGION=${REGION}"
gcloud config set compute/zone "${ZONE}" --quiet >/dev/null 2>&1 || true
gcloud config set compute/region "${REGION}" --quiet >/dev/null 2>&1 || true

VM="lamp-1-vm"

# Debian 12: package is `php` (not php7.0). Used both as startup-script and over SSH.
INSTALL_CMD='sudo DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 update -qq && sudo DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -y -qq apache2 php libapache2-mod-php curl && sudo systemctl enable apache2 && sudo systemctl restart apache2 && curl -sSO https://dl.google.com/cloudagents/add-google-cloud-ops-agent-repo.sh && sudo DEBIAN_FRONTEND=noninteractive bash add-google-cloud-ops-agent-repo.sh --also-install && sudo systemctl status google-cloud-ops-agent --no-pager || true'
STARTUP_FILE="gsp089-startup.sh"
printf '#!/bin/bash\n%s\n' "${INSTALL_CMD}" > "${STARTUP_FILE}"

ssh_vm() {
  gcloud compute ssh "${VM}" --zone="${ZONE}" --quiet \
    --ssh-flag="-o ConnectTimeout=10" --command="$1"
}

# sshd needs time after boot; "Connection refused" right after create is normal
wait_ssh() {
  for i in $(seq 1 24); do
    ssh_vm 'true' >/dev/null 2>&1 && return 0
    sleep 10
  done
  return 1
}

http_code() {
  local c
  c=$(curl -o /dev/null -s -w '%{http_code}' --max-time 5 "http://${VM_IP}/" 2>/dev/null) || true
  echo "${c:-000}"
}

# ---- CP1: Create VM ----
# Lab user usually has no compute.firewalls.create; the lab pre-creates default-allow-http
info "Ensuring firewall for HTTP (tcp:80 -> tag http-server)..."
if gcloud compute firewall-rules describe default-allow-http >/dev/null 2>&1; then
  skip "default-allow-http exists"
elif gcloud compute firewall-rules describe allow-http >/dev/null 2>&1; then
  skip "allow-http exists"
elif gcloud compute firewall-rules create allow-http \
    --direction=INGRESS --priority=1000 --network=default \
    --action=ALLOW --rules=tcp:80 \
    --source-ranges=0.0.0.0/0 \
    --target-tags=http-server >/dev/null 2>&1; then
  ok "allow-http created"
else
  skip "cannot create firewall (no permission) - relying on lab's default rules"
fi

NEW_VM=0
if gcloud compute instances describe "${VM}" --zone="${ZONE}" >/dev/null 2>&1; then
  skip "VM ${VM} exists"
  gcloud compute instances add-metadata "${VM}" --zone="${ZONE}" \
    --metadata-from-file=startup-script="${STARTUP_FILE}" >/dev/null 2>&1 || true
else
  info "Creating ${VM} (e2-medium, debian-12, http-server, startup-script installs Apache)..."
  # Try zones in region if resource pool exhausted
  CREATED=0
  for z in "${ZONE}" "${ZONE%-*}-a" "${ZONE%-*}-b" "${ZONE%-*}-c" "${ZONE%-*}-d"; do
    if gcloud compute instances create "${VM}" \
        --zone="${z}" \
        --machine-type=e2-medium \
        --image-family=debian-12 \
        --image-project=debian-cloud \
        --tags=http-server \
        --boot-disk-size=10GB \
        --boot-disk-type=pd-balanced \
        --metadata=enable-oslogin=TRUE \
        --metadata-from-file=startup-script="${STARTUP_FILE}" \
        --quiet 2>/dev/null; then
      if [ "${z}" != "${ZONE}" ]; then
        export ZONE="${z}"
        gcloud config set compute/zone "${ZONE}" --quiet >/dev/null 2>&1 || true
        info "created in alternate zone ${ZONE}"
      fi
      CREATED=1
      break
    fi
  done
  if [ "${CREATED}" -eq 1 ]; then
    NEW_VM=1
    ok "VM ${VM} in ${ZONE}"
  else
    fail "create VM ${VM}"
    exit 1
  fi
fi

# Wait RUNNING
for i in $(seq 1 30); do
  ST=$(gcloud compute instances describe "${VM}" --zone="${ZONE}" \
    --format="value(status)" 2>/dev/null || true)
  [ "${ST}" = "RUNNING" ] && break
  sleep 5
done
info "VM status=${ST:-unknown}"
ok "CP1 ready -> Check my progress (Create a Compute Engine instance)"

# ---- CP2: Apache2 + PHP + Ops Agent + HTTP 200 ----
VM_IP=$(gcloud compute instances describe "${VM}" --zone="${ZONE}" \
  --format='value(networkInterfaces[0].accessConfigs[0].natIP)' 2>/dev/null || true)
info "EXTERNAL_IP=${VM_IP:-?}"

HTTP_CODE=$(http_code)
if [ "${HTTP_CODE}" != "200" ] && [ "${NEW_VM}" = "1" ]; then
  info "Waiting for startup-script to install apache2 + php + Ops Agent (up to ~5 min)..."
  for i in $(seq 1 30); do
    HTTP_CODE=$(http_code)
    [ "${HTTP_CODE}" = "200" ] && break
    sleep 10
  done
fi

if [ "${HTTP_CODE}" != "200" ]; then
  info "Installing apache2 + php + Ops Agent over SSH (waiting for sshd, up to ~4 min)..."
  if wait_ssh; then
    ssh_vm "${INSTALL_CMD}" && ok "Apache2 + Ops Agent installed" || fail "install over SSH"
  else
    fail "SSH to ${VM} not reachable"
  fi
  for i in $(seq 1 18); do
    HTTP_CODE=$(http_code)
    [ "${HTTP_CODE}" = "200" ] && break
    sleep 5
  done
fi

if [ "${HTTP_CODE}" = "200" ]; then
  ok "CP2 ready (HTTP 200 http://${VM_IP}) -> Check my progress (Apache + External IP)"
else
  fail "HTTP=${HTTP_CODE} on http://${VM_IP}"
fi

OPS_STATUS=$(ssh_vm 'systemctl is-active google-cloud-ops-agent || true' 2>/dev/null | tail -1)
info "Ops Agent: ${OPS_STATUS:-unknown} (startup-script may still be installing it)"

# ---- Monitoring metrics scope hint ----
info "Open Monitoring once in console to create metrics scope:"
echo "  https://console.cloud.google.com/monitoring?project=${PROJECT_ID}"

# ---- CP3: Uptime check (lab: HTTP / Resource Type=URL / Hostname=External IP / 1 min) ----
info "Uptime: Protocol=HTTP Resource Type=URL Hostname=${VM_IP} Period=60s Title=Lamp Uptime Check"

UPTIME_NAME="Lamp Uptime Check"
UPTIME_EXISTS=0

# If an old wrong-config check exists, delete then recreate
EXISTING_UPTIME=$(gcloud monitoring uptime list-configs --project="${PROJECT_ID}" \
  --format="value(name,displayName)" 2>/dev/null | awk -F'\t' -v n="${UPTIME_NAME}" '$2==n {print $1; exit}')
if [ -n "${EXISTING_UPTIME}" ]; then
  info "Found existing '${UPTIME_NAME}' -> delete + recreate with URL config"
  gcloud monitoring uptime delete "${EXISTING_UPTIME}" --project="${PROJECT_ID}" --quiet 2>/dev/null \
    || gcloud alpha monitoring uptime delete "${EXISTING_UPTIME}" --quiet 2>/dev/null \
    || true
  sleep 2
fi

# Lab: Resource Type = URL, Hostname = External IP of VM, Check Frequency = 1 minute
UPTIME_BODY=$(cat <<EOF
{
  "displayName": "Lamp Uptime Check",
  "monitoredResource": {
    "type": "uptime_url",
    "labels": {
      "host": "${VM_IP}",
      "project_id": "${PROJECT_ID}"
    }
  },
  "httpCheck": {
    "path": "/",
    "port": 80,
    "requestMethod": "GET",
    "validateSsl": false
  },
  "timeout": "10s",
  "period": "60s",
  "selectedRegions": [
    "USA",
    "EUROPE",
    "ASIA_PACIFIC"
  ]
}
EOF
)

ACCESS_TOKEN=$(gcloud auth print-access-token)
HTTP_RESP=$(curl -s -w '\n%{http_code}' -X POST \
  -H "Authorization: Bearer ${ACCESS_TOKEN}" \
  -H "Content-Type: application/json" \
  "https://monitoring.googleapis.com/v3/projects/${PROJECT_ID}/uptimeCheckConfigs" \
  -d "${UPTIME_BODY}")
UPTIME_CODE=$(echo "${HTTP_RESP}" | tail -1)
UPTIME_BODY_ERR=$(echo "${HTTP_RESP}" | sed '$d')

if [ "${UPTIME_CODE}" = "200" ]; then
  ok "Uptime check '${UPTIME_NAME}' created (uptime_url host=${VM_IP} period=60s)"
  UPTIME_EXISTS=1
else
  info "REST ${UPTIME_CODE}: $(echo "${UPTIME_BODY_ERR}" | head -c 400)"
  # gcloud CLI fallback — still URL type + external IP hostname (--period is in minutes)
  if gcloud monitoring uptime create "${UPTIME_NAME}" \
      --project="${PROJECT_ID}" \
      --resource-type=uptime-url \
      --resource-labels="host=${VM_IP},project_id=${PROJECT_ID}" \
      --protocol=http \
      --port=80 \
      --path="/" \
      --period=1 \
      --timeout=10; then
    ok "Uptime check via gcloud (uptime-url host=${VM_IP})"
    UPTIME_EXISTS=1
  else
    fail "Create uptime check (URL / ${VM_IP} / 1 min)"
  fi
fi

# Verify config matches lab
if [ "${UPTIME_EXISTS}" = "1" ]; then
  UPTIME_INFO=$(gcloud monitoring uptime list-configs --project="${PROJECT_ID}" \
    --filter="displayName=\"${UPTIME_NAME}\"" \
    --format="value(displayName,monitoredResource.type,period)" 2>/dev/null | head -1)
  info "verify: ${UPTIME_INFO}"
fi

# ---- Notification channel + Alert policy ----
# Email: use ALERT_EMAIL env, else USER_EMAIL, else prompt once
ALERT_EMAIL="${ALERT_EMAIL:-${USER_EMAIL:-}}"
if [ -z "${ALERT_EMAIL}" ]; then
  echo -ne "${YELLOW}Email for alerts (Enter to skip): ${RESET}"
  read -r ALERT_EMAIL || true
fi

CHANNEL_ID=""
if [ -n "${ALERT_EMAIL}" ]; then
  info "Ensuring email channel for ${ALERT_EMAIL}..."
  # Find existing channel with this email
  CHANNEL_ID=$(gcloud beta monitoring channels list --format="value(name)" 2>/dev/null | head -1)
  if [ -z "${CHANNEL_ID}" ]; then
    cat > email-channel.json <<EOF
{
  "type": "email",
  "displayName": "gsp089-email",
  "labels": { "email_address": "${ALERT_EMAIL}" }
}
EOF
    CHANNEL_ID=$(gcloud beta monitoring channels create \
      --channel-content-from-file=email-channel.json \
      --format="value(name)" 2>/dev/null || true)
  fi
  info "CHANNEL_ID=${CHANNEL_ID:-none}"
else
  skip "no email - alert without notification channel"
fi

if gcloud monitoring policies list --format="value(displayName)" 2>/dev/null \
    | grep -qx "Inbound Traffic Alert"; then
  skip "Inbound Traffic Alert exists"
else
  info "Creating alert policy Inbound Traffic Alert..."
  if [ -n "${CHANNEL_ID}" ]; then
    NOTIF="\"notificationChannels\": [\"${CHANNEL_ID}\"],"
  else
    NOTIF=""
  fi
  cat > alert-policy.json <<EOF
{
  "displayName": "Inbound Traffic Alert",
  "combiner": "OR",
  ${NOTIF}
  "conditions": [{
    "displayName": "VM Instance - Network traffic",
    "conditionThreshold": {
      "filter": "metric.type=\"agent.googleapis.com/interface/traffic\" AND resource.type=\"gce_instance\"",
      "comparison": "COMPARISON_GT",
      "thresholdValue": 500,
      "duration": "60s",
      "aggregations": [{
        "alignmentPeriod": "60s",
        "perSeriesAligner": "ALIGN_RATE"
      }],
      "trigger": { "count": 1 }
    }
  }],
  "enabled": true,
  "documentation": { "content": "Inbound Traffic Alert", "mimeType": "text/markdown" }
}
EOF
  if gcloud monitoring policies create --policy-from-file=alert-policy.json 2>/dev/null; then
    ok "alert policy created"
  else
    gcloud alpha monitoring policies create --policy-from-file=alert-policy.json \
      && ok "alert policy (alpha)" || fail "create alert policy"
  fi
fi

echo
echo "${YELLOW}${BOLD}==== Checkpoint status ====${RESET}"
echo "1. VM:"
gcloud compute instances list --filter="name:${VM}" \
  --format="table(name,zone,status)" 2>/dev/null || true
echo "2. Apache:"
echo "   http://${VM_IP:-?} -> HTTP ${HTTP_CODE}"
echo "3. Uptime + Alert:"
gcloud monitoring uptime list-configs --project="${PROJECT_ID}" \
  --format="table(displayName)" 2>/dev/null || true
gcloud monitoring policies list --format="table(displayName)" 2>/dev/null || true
echo
echo "${GREEN}${BOLD}Check order: Create VM -> Apache/HTTP -> Uptime + Alert.${RESET}"
echo "${CYAN}Manual extras (no CP): dashboard CPU load + received packets; Logs Explorer.${RESET}"
echo "${RED}${BOLD}Congratulations${RESET}" "${WHITE}${BOLD}for${RESET}" "${GREEN}${BOLD}Completing the Lab !!!${RESET}"

#-----------------------------------------------------end----------------------------------------------------------#
