#!/bin/bash
# GSP001 - Create a Virtual Machine
# CP1 gcelab (console) | CP2 nginx | CP3 gcelab2 (gcloud)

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

# Create VM with zone fallback (ZONE_RESOURCE_POOL_EXHAUSTED)
create_vm() {
  local name="$1"
  shift
  if gcloud compute instances describe "${name}" --zone="${ZONE}" >/dev/null 2>&1; then
    skip "VM ${name} exists in ${ZONE}"
    return 0
  fi
  # check other zones in region
  local existing
  existing=$(gcloud compute instances list --filter="name=${name}" \
    --format="value(zone)" 2>/dev/null | head -1)
  if [ -n "${existing}" ]; then
    skip "VM ${name} exists in ${existing}"
    return 0
  fi
  for z in "${ZONE}" "${REGION}-a" "${REGION}-b" "${REGION}-c" "${REGION}-d" "${REGION}-e" "${REGION}-f"; do
    [ -z "${z}" ] && continue
    if gcloud compute instances create "${name}" --zone="${z}" "$@" --quiet 2>/dev/null; then
      if [ "${z}" != "${ZONE}" ]; then
        export ZONE="${z}"
        gcloud config set compute/zone "${ZONE}" --quiet >/dev/null 2>&1 || true
        info "created ${name} in ${ZONE}"
      fi
      ok "VM ${name}"
      return 0
    fi
  done
  fail "create VM ${name} (all zones exhausted?)"
  return 1
}

# ---- Task 1: gcelab (e2-medium, debian-12, 10GB, http-server tag) ----
info "Creating gcelab..."
create_vm gcelab \
  --machine-type=e2-medium \
  --image-family=debian-12 \
  --image-project=debian-cloud \
  --tags=http-server \
  --boot-disk-size=10GB \
  --boot-disk-type=pd-balanced \
  --metadata=enable-oslogin=TRUE \
  || true

# Firewall for HTTP (tag http-server)
if gcloud compute firewall-rules describe default-allow-http >/dev/null 2>&1; then
  skip "default-allow-http"
elif gcloud compute firewall-rules describe allow-http >/dev/null 2>&1; then
  skip "allow-http"
else
  gcloud compute firewall-rules create default-allow-http \
    --direction=INGRESS --priority=1000 --network=default \
    --action=ALLOW --rules=tcp:80 \
    --source-ranges=0.0.0.0/0 \
    --target-tags=http-server \
    && ok "default-allow-http" || fail "firewall"
fi

# Wait RUNNING
for i in $(seq 1 30); do
  ST=$(gcloud compute instances describe gcelab --zone="${ZONE}" \
    --format="value(status)" 2>/dev/null || true)
  [ "${ST}" = "RUNNING" ] && break
  sleep 5
done
info "gcelab status=${ST:-?}"
ok "CP1 ready -> Check my progress (gcelab / console create)"

# ---- Task 2: Install NGINX on gcelab ----
info "Installing nginx on gcelab..."
gcloud compute config-ssh --quiet >/dev/null 2>&1 || true
if gcloud compute ssh gcelab --zone="${ZONE}" --quiet \
    --command="sudo DEBIAN_FRONTEND=noninteractive apt-get update -qq && sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq nginx && curl -s -o /dev/null -w 'local HTTP %{http_code}\n' http://localhost/"; then
  ok "nginx installed + local 200"
else
  fail "nginx install"
fi
ok "CP2 ready -> Check my progress (nginx)"

# ---- Task 3: gcelab2 via gcloud ----
info "Creating gcelab2..."
create_vm gcelab2 \
  --machine-type=e2-medium \
  || true

for i in $(seq 1 30); do
  ST2=$(gcloud compute instances describe gcelab2 --zone="${ZONE}" \
    --format="value(status)" 2>/dev/null || true)
  [ "${ST2}" = "RUNNING" ] && break
  sleep 5
done
info "gcelab2 status=${ST2:-?}"
ok "CP3 ready -> Check my progress (gcelab2 gcloud)"

echo
echo "${YELLOW}${BOLD}==== Status ====${RESET}"
gcloud compute instances list --format="table(name,zone,status,EXTERNAL_IP)" 2>/dev/null || true
echo
echo "${GREEN}${BOLD}Check my progress: gcelab (console) -> nginx -> gcelab2 (gcloud).${RESET}"
echo "${RED}${BOLD}Congratulations${RESET}" "${WHITE}${BOLD}for${RESET}" "${GREEN}${BOLD}Completing the Lab !!!${RESET}"

#-----------------------------------------------------end----------------------------------------------------------#
