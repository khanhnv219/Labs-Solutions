#!/bin/bash
# GSP002 - Getting Started with Cloud Shell and gcloud

BLACK=$(tput setaf 0); RED=$(tput setaf 1); GREEN=$(tput setaf 2)
YELLOW=$(tput setaf 3); CYAN=$(tput setaf 6); WHITE=$(tput setaf 7)
BOLD=$(tput bold); RESET=$(tput sgr0)

ok()   { echo "${GREEN}${BOLD}[OK]${RESET} $1"; }
info() { echo "${CYAN}[..]${RESET} $1"; }
fail() { echo "${RED}${BOLD}[FAIL]${RESET} $1"; exit 1; }

prompt_if_empty() {
  local var_name="$1" label="$2" example="${3:-}"
  local current="${!var_name:-}"
  [ -n "${current}" ] && return 0
  local suffix=""
  [ -n "${example}" ] && suffix=" (e.g. ${example})"
  read -r -p "${label}${suffix}: " current
  [ -z "${current}" ] && fail "Required: ${label}"
  printf -v "${var_name}" '%s' "${current}"
  export "${var_name}"
}

echo "${YELLOW}${BOLD}Starting${RESET}" "${GREEN}${BOLD}GSP002${RESET}"

export PROJECT_ID=$(gcloud config get-value project 2>/dev/null)
echo
echo "${YELLOW}${BOLD}Enter value from lab connection details:${RESET}"
prompt_if_empty ZONE "${CYAN}${BOLD}ZONE${RESET}" "us-central1-a"
export REGION="${REGION:-${ZONE%-*}}"

gcloud config set compute/region "${REGION}" --quiet
gcloud config set compute/zone "${ZONE}" --quiet
info "PROJECT_ID=${PROJECT_ID} ZONE=${ZONE} REGION=${REGION}"

if gcloud compute instances describe gcelab2 --zone="${ZONE}" >/dev/null 2>&1; then
  info "gcelab2 already exists"
else
  gcloud compute instances create gcelab2 \
    --machine-type=e2-medium \
    --zone="${ZONE}" \
    && ok "created gcelab2" || exit 1
fi

gcloud compute instances add-tags gcelab2 \
  --zone="${ZONE}" --tags=http-server,https-server --quiet

info "Installing nginx on gcelab2..."
gcloud compute ssh gcelab2 --zone="${ZONE}" --quiet \
  --command="sudo apt-get update -qq && sudo apt-get install -y nginx -qq" \
  && ok "nginx installed" || true

if gcloud compute firewall-rules describe default-allow-http >/dev/null 2>&1; then
  info "default-allow-http exists"
else
  gcloud compute firewall-rules create default-allow-http \
    --direction=INGRESS --priority=1000 --network=default \
    --action=ALLOW --rules=tcp:80 \
    --source-ranges=0.0.0.0/0 --target-tags=http-server \
    && ok "default-allow-http" || exit 1
fi

EXTERNAL_IP=$(gcloud compute instances list --filter="name:gcelab2" \
  --format='value(EXTERNAL_IP)' 2>/dev/null || true)
if [ -n "${EXTERNAL_IP}" ]; then
  curl -s --max-time 15 "http://${EXTERNAL_IP}/" | head -c 200 && echo
fi

echo "${RED}${BOLD}Congratulations${RESET}" "${WHITE}${BOLD}for${RESET}" "${GREEN}${BOLD}Completing the Lab !!!${RESET}"