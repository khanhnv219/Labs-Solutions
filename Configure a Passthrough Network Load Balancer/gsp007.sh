#!/bin/bash
# GSP007 - Configure a Passthrough Network Load Balancer

BLACK=$(tput setaf 0); RED=$(tput setaf 1); GREEN=$(tput setaf 2)
YELLOW=$(tput setaf 3); CYAN=$(tput setaf 6); WHITE=$(tput setaf 7)
BOLD=$(tput bold); RESET=$(tput sgr0)

ok()   { echo "${GREEN}${BOLD}[OK]${RESET} $1"; }
fail() { echo "${RED}${BOLD}[FAIL]${RESET} $1"; exit 1; }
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

echo "${YELLOW}${BOLD}Starting${RESET}" "${GREEN}${BOLD}GSP007${RESET}"

echo
echo "${YELLOW}${BOLD}Enter values from lab connection details:${RESET}"
prompt_if_empty REGION "${CYAN}${BOLD}REGION${RESET}" "us-central1"
prompt_if_empty ZONE "${CYAN}${BOLD}ZONE${RESET}" "us-central1-a"

gcloud config set compute/region "${REGION}" --quiet
gcloud config set compute/zone "${ZONE}" --quiet
info "REGION=${REGION} ZONE=${ZONE}"

startup_for() {
  local name="$1"
  cat <<EOF
#!/bin/bash
apt-get update
apt-get install apache2 -y
service apache2 restart
echo "<h3>Web Server: ${name}</h3>" | tee /var/www/html/index.html
EOF
}

create_www() {
  local name="$1"
  if gcloud compute instances describe "${name}" --zone="${ZONE}" >/dev/null 2>&1; then
    info "${name} exists"
    return 0
  fi
  local script
  script=$(startup_for "${name}")
  gcloud compute instances create "${name}" \
    --zone="${ZONE}" \
    --tags=network-lb-tag \
    --machine-type=e2-small \
    --image-family=debian-12 \
    --image-project=debian-cloud \
    --no-service-account \
    --no-scopes \
    --metadata="startup-script=${script}" \
    && ok "${name}" || fail "create ${name}"
}

create_www www1
create_www www2
create_www www3

if ! gcloud compute firewall-rules describe www-firewall-network-lb >/dev/null 2>&1; then
  gcloud compute firewall-rules create www-firewall-network-lb \
    --target-tags=network-lb-tag --allow=tcp:80 \
    && ok "firewall www-firewall-network-lb" || fail "firewall"
fi

if ! gcloud compute addresses describe network-lb-ip-1 --region="${REGION}" >/dev/null 2>&1; then
  gcloud compute addresses create network-lb-ip-1 --region="${REGION}" \
    && ok "static IP network-lb-ip-1" || fail "static IP"
fi

if ! gcloud compute http-health-checks describe basic-check >/dev/null 2>&1; then
  gcloud compute http-health-checks create basic-check \
    && ok "legacy HTTP health check basic-check" || fail "health check"
fi

if ! gcloud compute target-pools describe www-pool --region="${REGION}" >/dev/null 2>&1; then
  gcloud compute target-pools create www-pool \
    --region="${REGION}" --http-health-check=basic-check \
    && ok "target pool www-pool" || fail "target pool"
fi

gcloud compute target-pools add-instances www-pool \
  --region="${REGION}" \
  --instances=www1,www2,www3 \
  --instances-zone="${ZONE}" 2>/dev/null || \
gcloud compute target-pools add-instances www-pool \
  --region="${REGION}" \
  --instances=www1,www2,www3 \
  && ok "instances in www-pool" || fail "add-instances"

if ! gcloud compute forwarding-rules describe www-rule --region="${REGION}" >/dev/null 2>&1; then
  gcloud compute forwarding-rules create www-rule \
    --region="${REGION}" \
    --ports=80 \
    --address=network-lb-ip-1 \
    --target-pool=www-pool \
    && ok "forwarding rule www-rule" || fail "forwarding rule"
fi

IPADDRESS=$(gcloud compute forwarding-rules describe www-rule \
  --region="${REGION}" --format="get(IPAddress)" 2>/dev/null || true)
info "NLB IP: ${IPADDRESS:-pending}"
[ -n "${IPADDRESS}" ] && curl -s --max-time 5 "http://${IPADDRESS}/" | head -c 120 && echo

echo "${RED}${BOLD}Congratulations${RESET}" "${WHITE}${BOLD}for${RESET}" "${GREEN}${BOLD}Completing the Lab !!!${RESET}"