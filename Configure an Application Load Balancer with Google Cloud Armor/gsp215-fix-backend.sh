#!/bin/bash
# GSP215 — chỉ Task 3: gắn 2 MIG vào http-backend (RATE + UTILIZATION, port http:80)

set -euo pipefail

RED=$(tput setaf 1); GREEN=$(tput setaf 2); CYAN=$(tput setaf 6); BOLD=$(tput bold); RESET=$(tput sgr0)
ok() { echo "${GREEN}${BOLD}[OK]${RESET} $1"; }
fail() { echo "${RED}${BOLD}[FAIL]${RESET} $1"; exit 1; }
info() { echo "${CYAN}[..]${RESET} $1"; }

PROJECT_ID=$(gcloud config get-value project 2>/dev/null)
DEFAULT_REGION=$(gcloud compute project-info describe \
  --format="value(commonInstanceMetadata.items[google-compute-default-region])" 2>/dev/null || true)

declare -a NAMES=() REGS=()
while read -r name region_raw; do
  [[ -n "${name}" && "${name}" == *-mig ]] || continue
  r="${region_raw#*regions/}"; r="${r%%/*}"
  [[ -z "$r" || "$r" == "$region_raw" ]] && r="${name%-mig}"
  NAMES+=("$name"); REGS+=("$r")
done < <(gcloud compute instance-groups managed list --format="value(name,region)" 2>/dev/null)

[ "${#NAMES[@]}" -ge 2 ] || fail "Cần ≥2 nhóm *-mig; hiện có ${#NAMES[@]}"

rate_i=0; util_i=1
for i in "${!NAMES[@]}"; do
  if [ "${REGS[$i]}" = "${DEFAULT_REGION}" ] || [ "${NAMES[$i]}" = "${DEFAULT_REGION}-mig" ]; then
    rate_i=$i; break
  fi
done
for i in "${!NAMES[@]}"; do
  [ "$i" != "$rate_i" ] && util_i=$i && break
done

MIG1="${NAMES[$rate_i]}"; REG1="${REGS[$rate_i]}"
MIG2="${NAMES[$util_i]}"; REG2="${REGS[$util_i]}"
info "RATE: ${MIG1} @ ${REG1}"
info "UTIL: ${MIG2} @ ${REG2}"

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