#!/bin/bash
# GSP612 - Secure a Compromised VM

BLACK=$(tput setaf 0); RED=$(tput setaf 1); GREEN=$(tput setaf 2)
YELLOW=$(tput setaf 3); CYAN=$(tput setaf 6); WHITE=$(tput setaf 7)
BOLD=$(tput bold); RESET=$(tput sgr0)

ok()   { echo "${GREEN}${BOLD}[OK]${RESET} $1"; }
fail() { echo "${RED}${BOLD}[FAIL]${RESET} $1"; }
info() { echo "${CYAN}[..]${RESET} $1"; }

echo "${YELLOW}${BOLD}Starting${RESET}" "${GREEN}${BOLD}GSP612${RESET}"

NETWORK=client-vpc
export REGION="${REGION:-$(gcloud compute project-info describe \
  --format='value(commonInstanceMetadata.items[google-compute-default-region])' 2>/dev/null)}"
export BASTION_IP="${BASTION_IP:-}"

if [ -z "${BASTION_IP}" ]; then
  BASTION_ZONE=$(gcloud compute instances list --filter="name=bastion-host" \
    --format="value(zone)" 2>/dev/null | head -n1)
  if [ -n "${BASTION_ZONE}" ]; then
    BASTION_IP=$(gcloud compute instances describe bastion-host --zone="${BASTION_ZONE}" \
      --format='get(networkInterfaces[0].accessConfigs[0].natIP)' 2>/dev/null)
  fi
fi

info "REGION=${REGION} BASTION_IP=${BASTION_IP:-not set}"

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

if [ -z "${BASTION_IP}" ]; then
  fail "Set export BASTION_IP=<bastion external IP from lab panel> then re-run for allow-ssh-from-bastion"
else
  create_fw allow-ssh-from-bastion \
    --network="${NETWORK}" --priority=1000 --direction=INGRESS \
    --action=ALLOW --target-tags=compromised-vm \
    --source-ranges="${BASTION_IP}/32" --rules=tcp:22
  ok "CP2 allow-ssh-from-bastion"
fi

if gcloud compute networks subnets describe my-subnet --region="${REGION}" >/dev/null 2>&1; then
  gcloud compute networks subnets update my-subnet \
    --region="${REGION}" --enable-flow-logs \
    && ok "CP3 VPC flow logs on my-subnet" || fail "flow logs"
else
  fail "subnet my-subnet not found in region ${REGION}; export REGION=<lab region>"
fi

echo "${RED}${BOLD}Congratulations${RESET}" "${WHITE}${BOLD}for${RESET}" "${GREEN}${BOLD}Completing the Lab !!!${RESET}"