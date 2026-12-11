#!/bin/bash
# GSP612 - Secure a Compromised VM

BLACK=$(tput setaf 0); RED=$(tput setaf 1); GREEN=$(tput setaf 2)
YELLOW=$(tput setaf 3); CYAN=$(tput setaf 6); WHITE=$(tput setaf 7)
BOLD=$(tput bold); RESET=$(tput sgr0)

ok()   { echo "${GREEN}${BOLD}[OK]${RESET} $1"; }
fail() { echo "${RED}${BOLD}[FAIL]${RESET} $1"; }
info() { echo "${CYAN}[..]${RESET} $1"; }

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

echo "${YELLOW}${BOLD}Starting${RESET}" "${GREEN}${BOLD}GSP612${RESET}"

NETWORK=client-vpc
echo
echo "${YELLOW}${BOLD}Enter values from lab connection details:${RESET}"
prompt_if_empty REGION "${CYAN}${BOLD}REGION (my-subnet)${RESET}" "us-central1"
prompt_if_empty BASTION_IP "${CYAN}${BOLD}Bastion host external IP${RESET}" "34.1.2.3"

info "REGION=${REGION} BASTION_IP=${BASTION_IP}"

create_fw() {
  local name="$1"; shift
  if gcloud compute firewall-rules describe "${name}" >/dev/null 2>&1; then
    info "firewall ${name} exists"
    return 0
  fi
  gcloud compute firewall-rules create "${name}" "$@" && ok "${name}" || fail "${name}"
}

create_fw critical-fw-rule \
  --network="${NETWORK}" --priority=1000 --direction=INGRESS \
  --action=DENY --target-tags=compromised-vm \
  --source-ranges=0.0.0.0/0 --rules=tcp:80

create_fw bastion-fw-rule \
  --network="${NETWORK}" --priority=1000 --direction=INGRESS \
  --action=ALLOW --target-tags=bastion \
  --source-ranges=0.0.0.0/0 --rules=tcp:22

ok "CP1 initial firewall rules"

create_fw allow-ssh-from-bastion \
  --network="${NETWORK}" --priority=1000 --direction=INGRESS \
  --action=ALLOW --target-tags=compromised-vm \
  --source-ranges="${BASTION_IP}/32" --rules=tcp:22
ok "CP2 allow-ssh-from-bastion"

if gcloud compute networks subnets describe my-subnet --region="${REGION}" >/dev/null 2>&1; then
  gcloud compute networks subnets update my-subnet \
    --region="${REGION}" --enable-flow-logs \
    && ok "CP3 VPC flow logs on my-subnet" || fail "flow logs"
else
  fail "subnet my-subnet not found in region ${REGION} — check REGION from lab panel"
fi

echo "${RED}${BOLD}Congratulations${RESET}" "${WHITE}${BOLD}for${RESET}" "${GREEN}${BOLD}Completing the Lab !!!${RESET}"