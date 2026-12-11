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

MIG_RATE_NAME="" MIG_RATE_REGION="" MIG_UTIL_NAME="" MIG_UTIL_REGION=""

load_managed_migs() {
  local -a names=() regs=()
  local name region_raw region_short i rate_i=0 util_i=1 def

  while read -r name region_raw; do
    [[ -n "${name}" && "${name}" == *-mig ]] || continue
    region_short="${region_raw#*regions/}"
    region_short="${region_short%%/*}"
    if [ -z "${region_short}" ] || [ "${region_short}" = "${region_raw}" ]; then
      region_short="${name%-mig}"
    fi
    names+=("${name}")
    regs+=("${region_short}")
  done < <(gcloud compute instance-groups managed list --format="value(name,region)" 2>/dev/null)

  if [ "${#names[@]}" -lt 2 ]; then
    return 1
  fi

  def="${DEFAULT_REGION:-${REGION_1:-}}"
  for i in "${!names[@]}"; do
    if [ "${regs[$i]}" = "${def}" ] || [ "${names[$i]}" = "${def}-mig" ]; then
      rate_i=$i
      break
    fi
  done
  for i in "${!names[@]}"; do
    if [ "$i" != "$rate_i" ]; then
      util_i=$i
      break
    fi
  done

  MIG_RATE_NAME="${names[$rate_i]}"
  MIG_RATE_REGION="${regs[$rate_i]}"
  MIG_UTIL_NAME="${names[$util_i]}"
  MIG_UTIL_REGION="${regs[$util_i]}"
  REGION_1="${MIG_RATE_REGION}"
  REGION_2="${MIG_UTIL_REGION}"
  export REGION_1 REGION_2 MIG_RATE_NAME MIG_RATE_REGION MIG_UTIL_NAME MIG_UTIL_REGION
  info "MIG RATE: ${MIG_RATE_NAME} (${MIG_RATE_REGION})"
  info "MIG UTIL: ${MIG_UTIL_NAME} (${MIG_UTIL_REGION})"
  return 0
}

if [ -z "${REGION_2:-}" ]; then
  if load_managed_migs; then
    info "Using MIGs discovered in project"
  elif [ "${REGION_1}" != "us-east1" ]; then
    REGION_2="us-east1"
  else
    REGION_2="us-central1"
  fi
fi
export REGION_2

info "REGION_1=${REGION_1} (RATE)  REGION_2=${REGION_2} (UTIL)  ZONE=${ZONE}"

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
    --action=ALLOW --rules=tcp \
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
  gcloud compute instance-groups managed set-named-ports "${name}" \
    --region="${region}" --named-ports=http:80 \
    >/dev/null 2>&1 || \
  gcloud compute instance-groups set-named-ports "${name}" \
    --region="${region}" --named-ports=http:80 \
    >/dev/null 2>&1 || true
}

detach_backend_security_policy() {
  if ! gcloud compute backend-services describe http-backend --global >/dev/null 2>&1; then
    return 0
  fi
  local policy
  policy=$(gcloud compute backend-services describe http-backend --global \
    --format="value(securityPolicy)" 2>/dev/null || true)
  [ -z "${policy}" ] && return 0
  info "Detaching security policy before backend edits..."
  gcloud compute backend-services update http-backend --global --security-policy="" \
    || gcloud compute backend-services update http-backend --global --no-security-policy \
    || fail "Cannot detach security policy from http-backend (detach manually in console)"
}

teardown_lb_for_backend_recreate() {
  detach_backend_security_policy
  info "Tearing down LB frontends before http-backend recreate..."
  gcloud compute forwarding-rules delete http-lb-forwarding-rule-2 --global --quiet 2>/dev/null || true
  gcloud compute forwarding-rules delete http-lb-forwarding-rule --global --quiet 2>/dev/null || true
  gcloud compute target-http-proxies delete http-lb-target-proxy-2 --quiet 2>/dev/null || true
  gcloud compute target-http-proxies delete http-lb-target-proxy --quiet 2>/dev/null || true
  gcloud compute url-maps delete http-lb --quiet 2>/dev/null || true
  gcloud compute backend-services delete http-backend --global --quiet 2>/dev/null || true
}

set_mig_http_port() {
  local ig="$1" reg="$2"
  gcloud compute instance-groups managed set-named-ports "${ig}" \
    --region="${reg}" --named-ports=http:80 \
    || gcloud compute instance-groups set-named-ports "${ig}" \
    --region="${reg}" --named-ports=http:80 \
    || fail "named port http:80 on ${ig}"
}

backend_has_ig() {
  local ig="$1"
  gcloud compute backend-services describe http-backend --global \
    --format="value(backends.group)" 2>/dev/null | grep -q "/instanceGroups/${ig}"
}

attach_or_update_backend() {
  local ig="$1" reg="$2"
  shift 2
  if backend_has_ig "${ig}"; then
    gcloud compute backend-services update-backend http-backend --global \
      --instance-group="${ig}" --region="${reg}" "$@"
  else
    gcloud compute backend-services add-backend http-backend --global \
      --instance-group="${ig}" --region="${reg}" "$@"
  fi
}

ensure_http_backend() {
  local scheme port_name backend_count mig1 mig2 reg1 reg2

  load_managed_migs || {
    fail "Cannot find two *-mig instance groups in project"
    return 1
  }

  mig1="${MIG_RATE_NAME}"
  mig2="${MIG_UTIL_NAME}"
  reg1="${MIG_RATE_REGION}"
  reg2="${MIG_UTIL_REGION}"

  set_mig_http_port "${mig1}" "${reg1}"
  set_mig_http_port "${mig2}" "${reg2}"

  if gcloud compute backend-services describe http-backend --global >/dev/null 2>&1; then
    scheme=$(gcloud compute backend-services describe http-backend --global \
      --format="value(loadBalancingScheme)" 2>/dev/null)
    port_name=$(gcloud compute backend-services describe http-backend --global \
      --format="value(portName)" 2>/dev/null)
    backend_count=$(gcloud compute backend-services describe http-backend --global \
      --format="value(backends[].balancingMode)" 2>/dev/null | wc -w | tr -d ' ')

    if [ "${scheme}" != "EXTERNAL_MANAGED" ] || [ "${port_name}" != "http" ] || [ "${backend_count:-0}" -lt 2 ]; then
      info "http-backend needs fix (scheme=${scheme} portName=${port_name} backends=${backend_count})"
      teardown_lb_for_backend_recreate
    fi
  fi

  if ! gcloud compute backend-services describe http-backend --global >/dev/null 2>&1; then
    gcloud compute backend-services create http-backend \
      --global --load-balancing-scheme=EXTERNAL_MANAGED \
      --protocol=HTTP --port-name=http \
      --health-checks=http-health-check \
      --enable-logging --logging-sample-rate=1.0 \
      || { fail "http-backend create"; return 1; }
    ok "http-backend created"
  fi

  detach_backend_security_policy

  info "Attaching ${mig1} (RATE)..."
  attach_or_update_backend "${mig1}" "${reg1}" \
    --balancing-mode=RATE --max-rate-per-instance=50 --capacity-scaler=1.0 \
    && ok "attached ${mig1} RATE" || { fail "attach ${mig1}"; return 1; }

  info "Attaching ${mig2} (UTILIZATION)..."
  attach_or_update_backend "${mig2}" "${reg2}" \
    --balancing-mode=UTILIZATION --max-utilization=0.8 --capacity-scaler=1.0 \
    && ok "attached ${mig2} UTILIZATION" || { fail "attach ${mig2}"; return 1; }

  gcloud compute backend-services describe http-backend --global \
    --format="yaml(name,portName,protocol,loadBalancingScheme,backends)" 2>/dev/null || true

  info "Waiting for backends to become healthy (up to 6 min)..."
  local healthy=0
  for _ in $(seq 1 36); do
    healthy=0
    for pair in "${mig1}:${reg1}" "${mig2}:${reg2}"; do
      ig="${pair%%:*}"
      reg="${pair##*:}"
      h=$(gcloud compute backend-services get-health http-backend --global \
        --instance-group="${ig}" --region="${reg}" \
        --format="value(status.healthStatus.healthState)" 2>/dev/null \
        | grep -c HEALTHY || true)
      healthy=$((healthy + h))
    done
    [ "${healthy}" -ge 2 ] && break
    sleep 10
  done
  [ "${healthy}" -ge 2 ] && ok "backends healthy" || info "wait 1–2 min then Check my progress (task 3)"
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

ensure_http_backend || fail "CP3 http-backend setup failed"
sleep 30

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