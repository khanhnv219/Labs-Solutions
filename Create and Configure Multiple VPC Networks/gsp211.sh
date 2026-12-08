#!/bin/bash
# GSP211 - Create and Configure Multiple VPC Networks
# managementnet + privatenet | subnets | firewall | VMs | vm-appliance (3 NICs)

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

# Zones from lab VMs (mynet-vm-1 / mynet-vm-2), fallback to metadata
ZONE_1=$(gcloud compute instances list mynet-vm-1 --format='value(zone)' 2>/dev/null | head -1)
ZONE_2=$(gcloud compute instances list mynet-vm-2 --format='value(zone)' 2>/dev/null | head -1)
if [ -z "${ZONE_1}" ]; then
  ZONE_1="${ZONE:-$(gcloud compute project-info describe \
    --format='value(commonInstanceMetadata.items[google-compute-default-zone])' 2>/dev/null)}"
fi
if [ -z "${ZONE_2}" ]; then
  ZONE_2="${ZONE_1}"
fi
REGION_1="${REGION_1:-${ZONE_1%-*}}"
REGION_2="${REGION_2:-${ZONE_2%-*}}"
info "ZONE_1=${ZONE_1} REGION_1=${REGION_1}"
info "ZONE_2=${ZONE_2} REGION_2=${REGION_2}"

ensure_net() {
  local name="$1"
  if gcloud compute networks describe "${name}" >/dev/null 2>&1; then
    skip "network ${name}"
  else
    gcloud compute networks create "${name}" --subnet-mode=custom --quiet \
      && ok "network ${name}" || fail "network ${name}"
  fi
}

ensure_subnet() {
  local name="$1" net="$2" region="$3" range="$4"
  if gcloud compute networks subnets describe "${name}" --region="${region}" >/dev/null 2>&1; then
    skip "subnet ${name}"
  else
    gcloud compute networks subnets create "${name}" \
      --network="${net}" --region="${region}" --range="${range}" --quiet \
      && ok "subnet ${name}" || fail "subnet ${name}"
  fi
}

ensure_fw() {
  local name="$1" net="$2"
  if gcloud compute firewall-rules describe "${name}" >/dev/null 2>&1; then
    skip "firewall ${name}"
  else
    gcloud compute firewall-rules create "${name}" \
      --direction=INGRESS --priority=1000 --network="${net}" \
      --action=ALLOW --rules=icmp,tcp:22,tcp:3389 \
      --source-ranges=0.0.0.0/0 --quiet \
      && ok "firewall ${name}" || fail "firewall ${name}"
  fi
}

ensure_vm() {
  local name="$1" zone="$2" subnet="$3"
  if gcloud compute instances describe "${name}" --zone="${zone}" >/dev/null 2>&1; then
    skip "VM ${name}"
  else
    gcloud compute instances create "${name}" \
      --zone="${zone}" --machine-type=e2-micro --subnet="${subnet}" --quiet \
      && ok "VM ${name}" || fail "VM ${name}"
  fi
}

ensure_net managementnet
ensure_net privatenet

ensure_subnet managementsubnet-1 managementnet "${REGION_1}" 10.130.0.0/20
ensure_subnet privatesubnet-1   privatenet   "${REGION_1}" 172.16.0.0/24
ensure_subnet privatesubnet-2   privatenet   "${REGION_2}" 172.20.0.0/20

ensure_fw managementnet-allow-icmp-ssh-rdp managementnet
ensure_fw privatenet-allow-icmp-ssh-rdp   privatenet

ensure_vm managementnet-vm-1 "${ZONE_1}" managementsubnet-1
ensure_vm privatenet-vm-1   "${ZONE_1}" privatesubnet-1

info "Ensuring vm-appliance (3 NICs)..."
if gcloud compute instances describe vm-appliance --zone="${ZONE_1}" >/dev/null 2>&1; then
  skip "VM vm-appliance"
else
  gcloud compute instances create vm-appliance \
    --zone="${ZONE_1}" \
    --machine-type=e2-standard-4 \
    --network-interface=network-tier=PREMIUM,stack-type=IPV4_ONLY,subnet=privatesubnet-1 \
    --network-interface=network-tier=PREMIUM,stack-type=IPV4_ONLY,subnet=managementsubnet-1 \
    --network-interface=network-tier=PREMIUM,stack-type=IPV4_ONLY,subnet=mynetwork \
    --quiet \
    && ok "VM vm-appliance" || fail "VM vm-appliance"
fi

echo
echo "${YELLOW}${BOLD}==== Status ====${RESET}"
gcloud compute networks list --filter="name:(managementnet OR privatenet)" \
  --format="table(name,subnetMode)" 2>/dev/null || true
gcloud compute networks subnets list --filter="network:(managementnet OR privatenet)" \
  --format="table(name,region,ipCidrRange)" 2>/dev/null || true
gcloud compute instances list --filter="name:(managementnet-vm-1 OR privatenet-vm-1 OR vm-appliance)" \
  --format="table(name,zone,status)" 2>/dev/null || true
echo
echo "${GREEN}${BOLD}Check: networks/subnets/firewalls/VMs + vm-appliance 3 NICs.${RESET}"
echo "${RED}${BOLD}Congratulations${RESET}" "${WHITE}${BOLD}for${RESET}" "${GREEN}${BOLD}Completing the Lab !!!${RESET}"

#-----------------------------------------------------end----------------------------------------------------------#
