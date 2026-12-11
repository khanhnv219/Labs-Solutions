#!/bin/bash
# GSP215 — chỉ Task 3: gắn 2 MIG vào http-backend (RATE + UTILIZATION, port http:80)

set -euo pipefail

RED=$(tput setaf 1); GREEN=$(tput setaf 2); YELLOW=$(tput setaf 3); CYAN=$(tput setaf 6); BOLD=$(tput bold); RESET=$(tput sgr0)
ok() { echo "${GREEN}${BOLD}[OK]${RESET} $1"; }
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

echo "${YELLOW}${BOLD}GSP215 — fix task 3 (http-backend)${RESET}"
echo "${YELLOW}Values from lab connection details:${RESET}"
echo

prompt_if_empty REGION_1 "${CYAN}${BOLD}REGION (backend 1)${RESET}" "us-central1"
prompt_if_empty REGION_2 "${CYAN}${BOLD}REGION 3 (backend 2)${RESET}" "europe-west1"

MIG1="${REGION_1}-mig"; REG1="${REGION_1}"
MIG2="${REGION_2}-mig"; REG2="${REGION_2}"
info "RATE: ${MIG1} @ ${REG1}"
info "UTIL: ${MIG2} @ ${REG2}"

gcloud compute instance-groups managed describe "${MIG1}" --region="${REG1}" >/dev/null \
  || fail "Missing ${MIG1} in ${REG1} — complete task 2 first"
gcloud compute instance-groups managed describe "${MIG2}" --region="${REG2}" >/dev/null \
  || fail "Missing ${MIG2} in ${REG2} — complete task 2 first"

for pair in "${MIG1}:${REG1}" "${MIG2}:${REG2}"; do
  ig="${pair%%:*}"; reg="${pair##*:}"
  gcloud compute instance-groups managed set-named-ports "$ig" --region="$reg" --named-ports=http:80 \
    || gcloud compute instance-groups set-named-ports "$ig" --region="$reg" --named-ports=http:80
done
ok "named ports http:80"

if ! gcloud compute health-checks describe http-health-check >/dev/null 2>&1; then
  gcloud compute health-checks create tcp http-health-check \
    --port=80 --check-interval=5 --timeout=5 \
    --unhealthy-threshold=2 --healthy-threshold=2
fi

if ! gcloud compute backend-services describe http-backend --global >/dev/null 2>&1; then
  gcloud compute backend-services create http-backend \
    --global --load-balancing-scheme=EXTERNAL_MANAGED \
    --protocol=HTTP --port-name=http \
    --health-checks=http-health-check \
    --enable-logging --logging-sample-rate=1.0
  ok "created http-backend"
else
  scheme=$(gcloud compute backend-services describe http-backend --global --format="value(loadBalancingScheme)")
  port=$(gcloud compute backend-services describe http-backend --global --format="value(portName)")
  if [ "$scheme" != "EXTERNAL_MANAGED" ] || [ "$port" != "http" ]; then
    fail "http-backend sai scheme/port ($scheme / $port). Chạy ./gsp215.sh hoặc xóa http-backend trong console."
  fi
fi

policy=$(gcloud compute backend-services describe http-backend --global --format="value(securityPolicy)" 2>/dev/null || true)
if [ -n "${policy}" ]; then
  info "Gỡ Cloud Armor tạm thời để gắn backend..."
  gcloud compute backend-services update http-backend --global --security-policy="" \
    || gcloud compute backend-services update http-backend --global --no-security-policy || true
fi

add_one() {
  local ig="$1" reg="$2"; shift 2
  if gcloud compute backend-services describe http-backend --global \
      --format="value(backends.group)" | grep -q "/instanceGroups/${ig}"; then
    gcloud compute backend-services update-backend http-backend --global \
      --instance-group="$ig" --region="$reg" "$@"
  else
    gcloud compute backend-services add-backend http-backend --global \
      --instance-group="$ig" --region="$reg" "$@"
  fi
}

info "Gắn backend 1 (RATE)..."
add_one "$MIG1" "$REG1" \
  --balancing-mode=RATE --max-rate-per-instance=50 --capacity-scaler=1.0
ok "$MIG1 RATE"

info "Gắn backend 2 (UTILIZATION)..."
add_one "$MIG2" "$REG2" \
  --balancing-mode=UTILIZATION --max-utilization=0.8 --capacity-scaler=1.0
ok "$MIG2 UTILIZATION"

gcloud compute backend-services describe http-backend --global \
  --format="yaml(portName,backends)"

if [ -n "${policy}" ]; then
  info "Gắn lại Cloud Armor denylist-siege (nếu đã tạo policy task 5)..."
  gcloud compute security-policies describe denylist-siege >/dev/null 2>&1 && \
    gcloud compute backend-services update http-backend --global --security-policy=denylist-siege \
    && ok "reattached denylist-siege" || info "bỏ qua reattach policy"
fi

echo "${GREEN}${BOLD}Xong — chờ 1–2 phút rồi Check my progress (task 3).${RESET}"