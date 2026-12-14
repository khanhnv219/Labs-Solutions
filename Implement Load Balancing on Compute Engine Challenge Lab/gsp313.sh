#!/bin/bash
# GSP313 - Implement Load Balancing on Compute Engine: Challenge Lab
# Course: Implementing Cloud Load Balancing for Compute Engine (course_templates/648)
# Lab page: https://www.skills.google/focuses/10258 (Manual Last Updated August 24, 2026)
# Version marker: fix1-2026-12-14
#
# Task 1: web1/web2/web3 (e2-small, tag network-lb-tag, Apache) + www-firewall-network-lb
# Task 2: network-lb-ip-1 + legacy health check basic-check + www-pool + www-rule (port 80)
#         NOTE: the Task 2 table omits the health check, but the checker requires the
#         legacy basic-check attached to www-pool (verified Nov 2026). This script
#         always creates and attaches it.
# Task 3: lb-backend-template (e2-medium, tag allow-health-check) + lb-backend-group (MIG, size 2)
#         + fw-allow-health-check + http-basic-check (new health-checks API)
#         + web-backend-service + web-map-http + http-lb-proxy + lb-ipv4-1 + http-content-rule
#
# Only region / zone / image-family vary per lab instance. The script tries to
# runtime-detect them (env, gcloud config, project default metadata, existing
# web1 on a rerun) and prompts with read -p only when detection fails.
# Reruns are resume-safe: existing resources are verified and skipped, missing
# links (pool members, health checks, named ports, backends) are repaired.

MARKER="fix1-2026-12-14"
set -uo pipefail

# ---------- fixed names from the current lab text ----------
VM_NAMES=(web1 web2 web3)
VM_MACHINE_TYPE="e2-small"
VM_TAG="network-lb-tag"
FW_WWW="www-firewall-network-lb"
NLB_IP_NAME="network-lb-ip-1"
TARGET_POOL="www-pool"
NLB_RULE="www-rule"
LEGACY_HC="basic-check"
TEMPLATE_NAME="lb-backend-template"
TEMPLATE_MACHINE_TYPE="e2-medium"
TEMPLATE_TAG="allow-health-check"
MIG_NAME="lb-backend-group"
MIG_SIZE=2
FW_HC="fw-allow-health-check"
HC_SOURCE_RANGES="130.211.0.0/22,35.191.0.0/16"
GLB_IP_NAME="lb-ipv4-1"
NEW_HC="http-basic-check"
BACKEND_SERVICE="web-backend-service"
URL_MAP="web-map-http"
HTTP_PROXY="http-lb-proxy"
GLB_RULE="http-content-rule"
IMAGE_PROJECT="debian-cloud"
NETWORK_NAME="default"

# ---------- poll tuning (overridable for tests) ----------
POLL_INTERVAL="${POLL_INTERVAL:-20}"
VM_HTTP_TIMEOUT="${VM_HTTP_TIMEOUT:-600}"
POOL_TIMEOUT="${POOL_TIMEOUT:-600}"
BACKEND_TIMEOUT="${BACKEND_TIMEOUT:-900}"
LB_HTTP_TIMEOUT="${LB_HTTP_TIMEOUT:-300}"

PROJECT_ID=""
REGION=""
ZONE=""
IMAGE_FAMILY=""
WORKDIR=""
HTTP_CODE="000"
HTTP_BODY=""

log()  { echo "[gsp313 $MARKER] $*"; }
warn() { echo "[gsp313 $MARKER] WARNING: $*" >&2; }
die()  { echo "[gsp313 $MARKER] ERROR: $*" >&2; exit 1; }

# ---------- CLI capability checks + REST fallback ----------
# Returns 0 when `gcloud compute <args> --help` works in this CLI version.
have_subcommand() {
  gcloud compute "$@" --help >/dev/null 2>&1
}

help_contains() { # help_contains <flag> <subcommand...>
  local flag="$1"; shift
  gcloud compute "$@" --help 2>/dev/null | grep -q -- "$flag"
}

rest_post() { # rest_post <url> <json-body> ; prints response body, returns curl status
  local url="$1" body="$2" token
  token="$(gcloud auth print-access-token 2>/dev/null)" || return 1
  curl -sS -m 60 -X POST "$url" \
    -H "Authorization: Bearer $token" \
    -H "Content-Type: application/json" \
    -d "$body"
}

# Legacy health check for the target pool. Target pools only accept the legacy
# httpHealthChecks resource, so this must NOT use the new health-checks API.
create_legacy_health_check() {
  if gcloud compute http-health-checks describe "$LEGACY_HC" --project="$PROJECT_ID" >/dev/null 2>&1; then
    log "Legacy health check $LEGACY_HC already exists - skipping create."
    return 0
  fi
  if have_subcommand http-health-checks create; then
    log "Creating legacy health check $LEGACY_HC via CLI route: gcloud compute http-health-checks create"
    gcloud compute http-health-checks create "$LEGACY_HC" --port=80 --project="$PROJECT_ID" || return 1
  else
    warn "gcloud compute http-health-checks create not found in this CLI - using REST fallback route: POST global/httpHealthChecks"
    rest_post "https://compute.googleapis.com/compute/v1/projects/$PROJECT_ID/global/httpHealthChecks" \
      "{\"name\":\"$LEGACY_HC\",\"port\":80,\"requestPath\":\"/\"}" >/dev/null || return 1
  fi
  gcloud compute http-health-checks describe "$LEGACY_HC" --project="$PROJECT_ID" \
    --format="value(name,port)" 2>/dev/null | sed 's/^/  read-back legacy health check: /' || true
}

# New health check for the backend service (Task 3).
create_new_health_check() {
  if gcloud compute health-checks describe "$NEW_HC" --project="$PROJECT_ID" >/dev/null 2>&1; then
    log "Health check $NEW_HC already exists - skipping create."
    return 0
  fi
  if have_subcommand health-checks create http; then
    log "Creating health check $NEW_HC via CLI route: gcloud compute health-checks create http"
    gcloud compute health-checks create http "$NEW_HC" --port=80 --project="$PROJECT_ID" || return 1
  else
    warn "gcloud compute health-checks create http not found in this CLI - using REST fallback route: POST global/healthChecks"
    rest_post "https://compute.googleapis.com/compute/v1/projects/$PROJECT_ID/global/healthChecks" \
      "{\"name\":\"$NEW_HC\",\"type\":\"HTTP\",\"httpHealthCheck\":{\"port\":80,\"requestPath\":\"/\"}}" >/dev/null || return 1
  fi
  gcloud compute health-checks describe "$NEW_HC" --project="$PROJECT_ID" \
    --format="value(name,type)" 2>/dev/null | sed 's/^/  read-back health check: /' || true
}

# ---------- health / HTTP probes (overridden by the mock test) ----------
fetch_target_pool_health() {
  gcloud compute target-pools get-health "$TARGET_POOL" --region="$REGION" \
    --project="$PROJECT_ID" --format=json 2>/dev/null || echo "[]"
}

fetch_backend_health() {
  gcloud compute backend-services get-health "$BACKEND_SERVICE" --global \
    --project="$PROJECT_ID" --format=json 2>/dev/null || echo "[]"
}

count_healthy() { # count_healthy <json-text>
  local n
  n="$(printf '%s' "$1" | grep -oE '"(healthState|healthStatus)":[[:space:]]*"HEALTHY"' | wc -l)"
  echo "${n//[[:space:]]/}"
}

count_unhealthy() { # count_unhealthy <json-text>
  local n
  n="$(printf '%s' "$1" | grep -oE '"(healthState|healthStatus)":[[:space:]]*"(UNHEALTHY|UNKNOWN)"' | wc -l)"
  echo "${n//[[:space:]]/}"
}

http_probe() { # http_probe <url> ; sets HTTP_CODE and HTTP_BODY
  local url="$1" body_file
  body_file="$(mktemp)"
  HTTP_CODE="$(curl -s -m 10 -o "$body_file" -w '%{http_code}' "$url" 2>/dev/null || echo "000")"
  HTTP_BODY="$(head -c 500 "$body_file" 2>/dev/null || true)"
  rm -f "$body_file"
}

# ---------- diagnostics (best-effort, never fatal) ----------
diagnose_backend() {
  log "--- diagnostics: backend service health ---"
  fetch_backend_health || true
  log "--- diagnostics: MIG instances ---"
  gcloud compute instance-groups managed list-instances "$MIG_NAME" --zone="$ZONE" \
    --project="$PROJECT_ID" 2>&1 | head -n 30 || true
  log "--- diagnostics: health-check firewall $FW_HC ---"
  gcloud compute firewall-rules describe "$FW_HC" --project="$PROJECT_ID" 2>&1 | head -n 40 || true
  log "--- diagnostics: template tags ---"
  gcloud compute instance-templates describe "$TEMPLATE_NAME" --project="$PROJECT_ID" \
    --format="value(properties.tags.items)" 2>&1 || true
  log "--- diagnostics: last HTTP probe code=$HTTP_CODE body: $HTTP_BODY ---"
}

diagnose_pool() {
  log "--- diagnostics: target pool health ---"
  fetch_target_pool_health || true
  log "--- diagnostics: target pool config ---"
  gcloud compute target-pools describe "$TARGET_POOL" --region="$REGION" \
    --project="$PROJECT_ID" 2>&1 | head -n 40 || true
  log "--- diagnostics: firewall $FW_WWW ---"
  gcloud compute firewall-rules describe "$FW_WWW" --project="$PROJECT_ID" 2>&1 | head -n 40 || true
  log "--- diagnostics: instances ---"
  gcloud compute instances list --project="$PROJECT_ID" 2>&1 | head -n 20 || true
  log "--- diagnostics: last HTTP probe code=$HTTP_CODE body: $HTTP_BODY ---"
}

# ---------- bounded polls ----------
# poll_vm_http <vm> <ip> : Apache serves GET / with body "Web Server: <vm>".
poll_vm_http() {
  local vm="$1" ip="$2" start elapsed=0
  start="$(date +%s)"
  log "Polling http://$ip/ for $vm (timeout ${VM_HTTP_TIMEOUT}s, every ${POLL_INTERVAL}s)..."
  while :; do
    http_probe "http://$ip/"
    if [[ "$HTTP_CODE" == "200" && "$HTTP_BODY" == *"Web Server: $vm"* ]]; then
      log "$vm OK after ${elapsed}s: HTTP 200, body matches."
      return 0
    fi
    if [[ "$HTTP_CODE" == "403" ]]; then
      warn "$vm returned HTTP 403 (blocked, not a readiness wait). Body: $HTTP_BODY"
      return 2
    fi
    elapsed=$(( $(date +%s) - start ))
    if (( elapsed >= VM_HTTP_TIMEOUT )); then
      warn "$vm not serving expected page after ${elapsed}s (last code=$HTTP_CODE body: $HTTP_BODY)"
      gcloud compute instances describe "$vm" --zone="$ZONE" --project="$PROJECT_ID" \
        --format="value(status)" 2>&1 | sed 's/^/  instance status: /' || true
      return 1
    fi
    log "  $vm not ready yet (elapsed ${elapsed}s, code=$HTTP_CODE) - waiting ${POLL_INTERVAL}s..."
    sleep "$POLL_INTERVAL"
  done
}

# poll_pool_ready <nlb-ip> : all 3 pool members HEALTHY, then HTTP 200 via NLB.
poll_pool_ready() {
  local ip="$1" start elapsed=0 health healthy unhealthy
  start="$(date +%s)"
  log "Polling target pool $TARGET_POOL health (timeout ${POOL_TIMEOUT}s, every ${POLL_INTERVAL}s)..."
  while :; do
    health="$(fetch_target_pool_health)"
    healthy="$(count_healthy "$health")"
    unhealthy="$(count_unhealthy "$health")"
    log "  pool health: HEALTHY=$healthy UNHEALTHY/UNKNOWN=$unhealthy (elapsed ${elapsed}s)"
    if (( healthy >= 3 )); then
      break
    fi
    elapsed=$(( $(date +%s) - start ))
    if (( elapsed >= POOL_TIMEOUT )); then
      warn "Target pool did not reach 3 HEALTHY members after ${elapsed}s."
      diagnose_pool
      return 1
    fi
    sleep "$POLL_INTERVAL"
  done
  poll_lb_http "$ip" "Web Server: web" "$LB_HTTP_TIMEOUT" || { diagnose_pool; return 1; }
  log "Network load balancer OK: pool HEALTHY and http://$ip/ returns HTTP 200."
}

# poll_lb_http <ip> <body-needle> <timeout>
poll_lb_http() {
  local ip="$1" needle="$2" timeout="$3" start elapsed=0
  start="$(date +%s)"
  log "Polling http://$ip/ expecting body containing '$needle' (timeout ${timeout}s)..."
  while :; do
    http_probe "http://$ip/"
    if [[ "$HTTP_CODE" == "200" && "$HTTP_BODY" == *"$needle"* ]]; then
      log "  HTTP 200 after ${elapsed}s: $HTTP_BODY"
      return 0
    fi
    if [[ "$HTTP_CODE" == "403" ]]; then
      warn "Load balancer returned HTTP 403 (blocked, not a readiness wait). Body: $HTTP_BODY"
      return 2
    fi
    elapsed=$(( $(date +%s) - start ))
    if (( elapsed >= timeout )); then
      warn "Load balancer HTTP check failed after ${elapsed}s (last code=$HTTP_CODE body: $HTTP_BODY)"
      return 1
    fi
    log "  LB not ready yet (elapsed ${elapsed}s, code=$HTTP_CODE) - waiting ${POLL_INTERVAL}s..."
    sleep "$POLL_INTERVAL"
  done
}

# poll_backend_ready <glb-ip> : backend HEALTHY + HTTP 200 from the global LB IP.
# Full success needs MIG_SIZE healthy; >=1 healthy + HTTP 200 is accepted with a
# warning after the bounded wait, because the checker can pass while a second
# MIG instance is still finishing its startup script.
poll_backend_ready() {
  local ip="$1" start elapsed=0 health healthy unhealthy
  start="$(date +%s)"
  log "Polling backend service $BACKEND_SERVICE health (timeout ${BACKEND_TIMEOUT}s, every ${POLL_INTERVAL}s)..."
  while :; do
    health="$(fetch_backend_health)"
    healthy="$(count_healthy "$health")"
    unhealthy="$(count_unhealthy "$health")"
    log "  backend health: HEALTHY=$healthy UNHEALTHY/UNKNOWN=$unhealthy (elapsed ${elapsed}s)"
    if (( healthy >= MIG_SIZE )); then
      poll_lb_http "$ip" "Page served from:" "$LB_HTTP_TIMEOUT" || { diagnose_backend; return 1; }
      log "HTTP load balancer OK: $healthy backend(s) HEALTHY and http://$ip/ returns HTTP 200."
      return 0
    fi
    elapsed=$(( $(date +%s) - start ))
    if (( elapsed >= BACKEND_TIMEOUT )); then
      if (( healthy >= 1 )); then
        warn "Only $healthy/$MIG_SIZE backends HEALTHY after ${elapsed}s - checking LB HTTP before deciding."
        if poll_lb_http "$ip" "Page served from:" 60; then
          warn "LB serves traffic with $healthy healthy backend(s). Continuing; click Check my progress, and rerun this script if Task 3 still fails in a few minutes."
          diagnose_backend
          return 0
        fi
      fi
      warn "Backend service did not become healthy after ${elapsed}s."
      diagnose_backend
      return 1
    fi
    sleep "$POLL_INTERVAL"
  done
}

# ---------- detection helpers ----------
valid_region() { [[ "$1" =~ ^[a-z]+-[a-z]+[0-9]+$ ]]; }
valid_zone()   { [[ "$1" =~ ^[a-z]+-[a-z]+[0-9]+-[a-z]$ ]]; }
valid_family() { [[ "$1" =~ ^[a-z0-9][a-z0-9-]*$ ]]; }

prompt_value() { # prompt_value <label> <validator-fn> ; echoes value
  local label="$1" validator="$2" value="" tries=0
  while (( tries < 3 )); do
    read -r -p "Enter $label (copy it exactly from your lab task panel): " value || true
    value="$(echo "$value" | tr -d '[:space:]')"
    if [[ -n "$value" ]] && "$validator" "$value"; then
      echo "$value"
      return 0
    fi
    warn "Value '$value' does not look valid for $label. Try again."
    tries=$((tries + 1))
  done
  return 1
}

detect_project() {
  PROJECT_ID="$(gcloud config get-value project 2>/dev/null || true)"
  if [[ -z "$PROJECT_ID" || "$PROJECT_ID" == "(unset)" ]]; then
    PROJECT_ID="${DEVSHELL_PROJECT_ID:-}"
  fi
  if [[ -z "$PROJECT_ID" ]]; then
    local projects count
    projects="$(gcloud projects list --format='value(projectId)' 2>/dev/null || true)"
    count="$(printf '%s\n' "$projects" | grep -c . || true)"
    if [[ "$count" == "1" ]]; then
      PROJECT_ID="$projects"
    else
      die "Could not auto-detect the project ID. Run: gcloud config set project <PROJECT_ID from the lab panel>, then rerun."
    fi
  fi
  log "Project ID (auto-detected): $PROJECT_ID"
}

check_compute_api() {
  local enabled
  enabled="$(gcloud services list --enabled --project="$PROJECT_ID" \
    --filter="config.name:compute.googleapis.com" --format='value(config.name)' 2>/dev/null || true)"
  if [[ "$enabled" == *"compute.googleapis.com"* ]]; then
    log "Compute Engine API already enabled - skipping enable."
    return 0
  fi
  log "Compute Engine API not listed as enabled - trying to enable (lab accounts often lack this permission)..."
  if gcloud services enable compute.googleapis.com --project="$PROJECT_ID" 2>&1 | tail -n 3; then
    log "Compute Engine API enable call succeeded."
  else
    warn "Could not enable the Compute Engine API (likely a lab permission limit). Continuing - the API usually already works in lab projects."
  fi
}

detect_region_zone_image() {
  # 1) environment, 2) gcloud config, 3) project default metadata,
  # 4) existing web1 (rerun), 5) prompt.
  ZONE="${ZONE:-$(gcloud config get-value compute/zone 2>/dev/null || true)}"
  REGION="${REGION:-$(gcloud config get-value compute/region 2>/dev/null || true)}"
  [[ "$ZONE" == "(unset)" ]] && ZONE=""
  [[ "$REGION" == "(unset)" ]] && REGION=""

  if [[ -z "$ZONE" ]]; then
    ZONE="$(gcloud compute project-info describe --project="$PROJECT_ID" \
      --format='value(commonInstanceMetadata.items[google-compute-default-zone])' 2>/dev/null | tail -n 1 || true)"
  fi
  if [[ -z "$REGION" ]]; then
    REGION="$(gcloud compute project-info describe --project="$PROJECT_ID" \
      --format='value(commonInstanceMetadata.items[google-compute-default-region])' 2>/dev/null | tail -n 1 || true)"
  fi

  if [[ -z "$ZONE" ]]; then
    local existing_zone
    existing_zone="$(gcloud compute instances list --project="$PROJECT_ID" \
      --filter='name=web1' --format='value(zone.basename())' 2>/dev/null | head -n 1 || true)"
    [[ -n "$existing_zone" ]] && ZONE="$existing_zone"
  fi

  if [[ -z "$ZONE" ]]; then
    ZONE="$(prompt_value "Zone (e.g. us-central1-a)" valid_zone)" || die "No valid zone provided."
  fi
  if [[ -z "$REGION" ]]; then
    REGION="${ZONE%-*}"
  fi
  valid_zone "$ZONE" || die "Zone '$ZONE' is invalid. Copy the zone from the Task 1 table in your lab panel."
  valid_region "$REGION" || die "Region '$REGION' is invalid. Copy the region from the Task 1 table in your lab panel."
  if [[ "$ZONE" != "$REGION"-* ]]; then
    die "Zone '$ZONE' is not inside region '$REGION'. Copy both values from the Task 1 table in your lab panel."
  fi

  IMAGE_FAMILY="${IMAGE_FAMILY:-}"
  if [[ -z "$IMAGE_FAMILY" ]]; then
    local src_image
    src_image="$(gcloud compute instances describe web1 --zone="$ZONE" --project="$PROJECT_ID" \
      --format='value(disks[0].sourceImage.basename())' 2>/dev/null || true)"
    if [[ -n "$src_image" ]]; then
      IMAGE_FAMILY="$(gcloud compute images describe "$src_image" --project="$IMAGE_PROJECT" \
        --format='value(family)' 2>/dev/null || true)"
    fi
  fi
  if [[ -z "$IMAGE_FAMILY" ]]; then
    IMAGE_FAMILY="$(prompt_value "image-family (e.g. debian-12)" valid_family)" || die "No valid image-family provided."
  fi
  valid_family "$IMAGE_FAMILY" || die "image-family '$IMAGE_FAMILY' is invalid."
  local resolved tries=0
  while (( tries < 3 )); do
    resolved="$(gcloud compute images describe-from-family "$IMAGE_FAMILY" --project="$IMAGE_PROJECT" \
      --format='value(name)' 2>/dev/null || true)"
    if [[ -n "$resolved" ]]; then
      log "image-family '$IMAGE_FAMILY' resolves to image: $resolved"
      break
    fi
    warn "image-family '$IMAGE_FAMILY' did not resolve in project $IMAGE_PROJECT."
    tries=$((tries + 1))
    if (( tries < 3 )); then
      IMAGE_FAMILY="$(prompt_value "image-family (copy it from the Task 1 table)" valid_family)" || die "No valid image-family provided."
    else
      die "image-family '$IMAGE_FAMILY' does not resolve. Copy the exact image-family from the Task 1 table and rerun."
    fi
  done

  gcloud config set compute/region "$REGION" >/dev/null 2>&1 || true
  gcloud config set compute/zone "$ZONE" >/dev/null 2>&1 || true
  log "Region: $REGION | Zone: $ZONE | image-family: $IMAGE_FAMILY | image-project: $IMAGE_PROJECT"
}

validate_network() {
  log "Runtime-validating pre-provisioned resources (networks + instances)..."
  gcloud compute networks list --project="$PROJECT_ID" 2>&1 | head -n 15 || true
  if ! gcloud compute networks describe "$NETWORK_NAME" --project="$PROJECT_ID" >/dev/null 2>&1; then
    die "Network '$NETWORK_NAME' not found. This lab expects the default auto-mode VPC - check you are in the lab project ($PROJECT_ID)."
  fi
  log "Network '$NETWORK_NAME' confirmed."
  gcloud compute instances list --project="$PROJECT_ID" 2>&1 | head -n 15 || true
}

verify_cli_surface() {
  local missing=0 sub
  for sub in "instances create" "firewall-rules create" "addresses create" \
             "target-pools create" "target-pools add-instances" "target-pools get-health" \
             "forwarding-rules create" "instance-templates create" \
             "instance-groups managed create" "instance-groups managed set-named-ports" \
             "backend-services create" "backend-services add-backend" "backend-services get-health" \
             "url-maps create" "target-http-proxies create"; do
    # shellcheck disable=SC2086
    if ! have_subcommand $sub; then
      warn "Missing CLI subcommand: gcloud compute $sub"
      missing=1
    fi
  done
  if have_subcommand http-health-checks create; then
    log "Legacy health-check route: CLI (gcloud compute http-health-checks create)"
  else
    warn "Legacy health-check route: REST fallback will be used (CLI subcommand missing)"
  fi
  if have_subcommand health-checks create http; then
    log "New health-check route: CLI (gcloud compute health-checks create http)"
  else
    warn "New health-check route: REST fallback will be used (CLI subcommand missing)"
  fi
  (( missing == 0 )) || die "This gcloud version lacks required subcommands (see warnings above). Update gcloud or use Cloud Shell, then rerun."
}

# ---------- idempotent resource helpers ----------
instance_exists() { gcloud compute instances describe "$1" --zone="$ZONE" --project="$PROJECT_ID" >/dev/null 2>&1; }

ensure_firewall() { # ensure_firewall <name> <target-tag> <source-ranges>
  local name="$1" tag="$2" ranges="$3" desc
  if gcloud compute firewall-rules describe "$name" --project="$PROJECT_ID" >/dev/null 2>&1; then
    desc="$(gcloud compute firewall-rules describe "$name" --project="$PROJECT_ID" \
      --format='value(allowed[0].IPProtocol,allowed[0].ports[0],targetTags[0],sourceRanges)' 2>/dev/null || true)"
    log "Firewall $name already exists - read-back (proto,port,tag,ranges): $desc"
    if [[ "$desc" != *"tcp"* || "$desc" != *"80"* || "$desc" != *"$tag"* ]]; then
      warn "Firewall $name exists but does not match tcp:80 + tag $tag. Repairing with update..."
      gcloud compute firewall-rules update "$name" --project="$PROJECT_ID" \
        --rules=tcp:80 --target-tags="$tag" --source-ranges="$ranges" \
        || gcloud compute firewall-rules update "$name" --project="$PROJECT_ID" \
             --allow=tcp:80 --target-tags="$tag" --source-ranges="$ranges" \
        || warn "Firewall update failed - check $name manually in the Console."
    fi
    return 0
  fi
  log "Creating firewall rule $name (tcp:80 -> tag $tag, sources $ranges)..."
  gcloud compute firewall-rules create "$name" --project="$PROJECT_ID" \
    --network="$NETWORK_NAME" --direction=INGRESS --action=ALLOW \
    --rules=tcp:80 --source-ranges="$ranges" --target-tags="$tag" || return 1
  gcloud compute firewall-rules describe "$name" --project="$PROJECT_ID" \
    --format='value(name,allowed[0].ports[0],targetTags[0])' 2>/dev/null | sed 's/^/  read-back firewall: /' || true
}

ensure_regional_address() { # ensure_regional_address <name>
  local name="$1"
  if gcloud compute addresses describe "$name" --region="$REGION" --project="$PROJECT_ID" >/dev/null 2>&1; then
    log "Regional address $name already exists - skipping create."
  else
    log "Reserving regional static IP $name in $REGION..."
    gcloud compute addresses create "$name" --region="$REGION" --project="$PROJECT_ID" || return 1
  fi
  gcloud compute addresses describe "$name" --region="$REGION" --project="$PROJECT_ID" \
    --format='value(address)' 2>/dev/null | sed "s/^/  $name = /" || true
}

ensure_global_address() { # ensure_global_address <name>
  local name="$1"
  if gcloud compute addresses describe "$name" --global --project="$PROJECT_ID" >/dev/null 2>&1; then
    log "Global address $name already exists - skipping create."
  else
    log "Reserving global static IP $name..."
    gcloud compute addresses create "$name" --ip-version=IPV4 --global --project="$PROJECT_ID" || return 1
  fi
  gcloud compute addresses describe "$name" --global --project="$PROJECT_ID" \
    --format='value(address)' 2>/dev/null | sed "s/^/  $name = /" || true
}

# ---------- tasks ----------
task1() {
  log "=== Task 1: Create multiple web server instances ==="
  ensure_firewall "$FW_WWW" "$VM_TAG" "0.0.0.0/0" || die "Failed to create firewall $FW_WWW."

  local vm n script status tags
  for vm in "${VM_NAMES[@]}"; do
    n="${vm#web}"
    script="$WORKDIR/${vm}.sh"
    cat > "$script" <<EOF
#!/bin/bash
apt-get update
apt-get install apache2 -y
service apache2 restart
echo "<h3>Web Server: ${vm}</h3>" | tee /var/www/html/index.html
EOF
    if instance_exists "$vm"; then
      status="$(gcloud compute instances describe "$vm" --zone="$ZONE" --project="$PROJECT_ID" --format='value(status)' 2>/dev/null || true)"
      tags="$(gcloud compute instances describe "$vm" --zone="$ZONE" --project="$PROJECT_ID" --format='value(tags.items)' 2>/dev/null || true)"
      log "Instance $vm already exists (status=$status tags=$tags) - resume: skipping create."
      if [[ "$tags" != *"$VM_TAG"* ]]; then
        warn "$vm is missing tag $VM_TAG - adding it."
        gcloud compute instances add-tags "$vm" --zone="$ZONE" --project="$PROJECT_ID" --tags="$VM_TAG" || warn "add-tags failed for $vm."
      fi
      if [[ "$status" == "TERMINATED" ]]; then
        warn "$vm is TERMINATED - starting it."
        gcloud compute instances start "$vm" --zone="$ZONE" --project="$PROJECT_ID" || warn "start failed for $vm."
      fi
      continue
    fi
    log "Creating instance $vm ($VM_MACHINE_TYPE, $ZONE, tag $VM_TAG)..."
    gcloud compute instances create "$vm" --project="$PROJECT_ID" \
      --zone="$ZONE" --machine-type="$VM_MACHINE_TYPE" \
      --network="$NETWORK_NAME" --tags="$VM_TAG" \
      --image-family="$IMAGE_FAMILY" --image-project="$IMAGE_PROJECT" \
      --metadata-from-file="startup-script=$script" \
      || die "Failed to create instance $vm. Read the error above, fix it, and rerun (resume-safe)."
    gcloud compute instances describe "$vm" --zone="$ZONE" --project="$PROJECT_ID" \
      --format='value(name,status,machineType.basename(),tags.items)' 2>/dev/null | sed 's/^/  read-back instance: /' || true
  done
  log "Task 1 resources created. Apache installs in the background while Task 2 resources are created."
}

task2() {
  log "=== Task 2: Configure the load balancing service ==="
  ensure_regional_address "$NLB_IP_NAME" || die "Failed to reserve $NLB_IP_NAME."
  create_legacy_health_check || die "Failed to create legacy health check $LEGACY_HC."

  if gcloud compute target-pools describe "$TARGET_POOL" --region="$REGION" --project="$PROJECT_ID" >/dev/null 2>&1; then
    log "Target pool $TARGET_POOL already exists - resume: verifying members + health check."
  else
    log "Creating target pool $TARGET_POOL with legacy health check $LEGACY_HC..."
    if help_contains "--http-health-check" target-pools create; then
      gcloud compute target-pools create "$TARGET_POOL" --region="$REGION" --project="$PROJECT_ID" \
        --http-health-check="$LEGACY_HC" || die "Failed to create target pool $TARGET_POOL."
    else
      gcloud compute target-pools create "$TARGET_POOL" --region="$REGION" --project="$PROJECT_ID" \
        || die "Failed to create target pool $TARGET_POOL."
    fi
  fi

  # Attach the legacy health check if it is not attached yet (checker requires it).
  local pool_hcs
  pool_hcs="$(gcloud compute target-pools describe "$TARGET_POOL" --region="$REGION" --project="$PROJECT_ID" \
    --format='value(healthChecks)' 2>/dev/null || true)"
  if [[ "$pool_hcs" != *"$LEGACY_HC"* ]]; then
    log "Attaching legacy health check $LEGACY_HC to $TARGET_POOL (required by the Task 2 checker)..."
    gcloud compute target-pools add-health-checks "$TARGET_POOL" --region="$REGION" --project="$PROJECT_ID" \
      --http-health-check="$LEGACY_HC" || die "Failed to attach $LEGACY_HC to $TARGET_POOL."
  else
    log "Target pool already has health check $LEGACY_HC attached."
  fi

  # Add only the members that are missing.
  local members vm missing=()
  members="$(gcloud compute target-pools describe "$TARGET_POOL" --region="$REGION" --project="$PROJECT_ID" \
    --format='value(instances)' 2>/dev/null || true)"
  for vm in "${VM_NAMES[@]}"; do
    instance_exists "$vm" || die "Instance $vm not found in $ZONE - Task 1 must finish before Task 2 membership."
    [[ "$members" == *"$vm"* ]] || missing+=("$vm")
  done
  if (( ${#missing[@]} > 0 )); then
    local joined
    joined="$(IFS=,; echo "${missing[*]}")"
    log "Adding instances to $TARGET_POOL: $joined"
    if help_contains "--instances-zone" target-pools add-instances; then
      gcloud compute target-pools add-instances "$TARGET_POOL" --region="$REGION" --project="$PROJECT_ID" \
        --instances="$joined" --instances-zone="$ZONE" || die "Failed to add instances to $TARGET_POOL."
    else
      gcloud compute target-pools add-instances "$TARGET_POOL" --region="$REGION" --project="$PROJECT_ID" \
        --instances="$joined" --zone="$ZONE" || die "Failed to add instances to $TARGET_POOL."
    fi
  else
    log "All of web1, web2, web3 are already members of $TARGET_POOL."
  fi
  gcloud compute target-pools describe "$TARGET_POOL" --region="$REGION" --project="$PROJECT_ID" \
    --format='value(name,healthChecks,instances)' 2>/dev/null | sed 's/^/  read-back target pool: /' || true

  if gcloud compute forwarding-rules describe "$NLB_RULE" --region="$REGION" --project="$PROJECT_ID" >/dev/null 2>&1; then
    log "Forwarding rule $NLB_RULE already exists - skipping create."
  else
    log "Creating forwarding rule $NLB_RULE (TCP 80 -> $TARGET_POOL via $NLB_IP_NAME)..."
    gcloud compute forwarding-rules create "$NLB_RULE" --region="$REGION" --project="$PROJECT_ID" \
      --ports=80 --ip-protocol=TCP --address="$NLB_IP_NAME" --target-pool="$TARGET_POOL" \
      || die "Failed to create forwarding rule $NLB_RULE."
  fi
  gcloud compute forwarding-rules describe "$NLB_RULE" --region="$REGION" --project="$PROJECT_ID" \
    --format='value(name,IPAddress,ports,target.basename())' 2>/dev/null | sed 's/^/  read-back forwarding rule: /' || true
}

verify_task1_and_2() {
  local vm ip nlb_ip
  for vm in "${VM_NAMES[@]}"; do
    ip="$(gcloud compute instances describe "$vm" --zone="$ZONE" --project="$PROJECT_ID" \
      --format='get(networkInterfaces[0].accessConfigs[0].natIP)' 2>/dev/null || true)"
    [[ -n "$ip" ]] || die "Could not read external IP for $vm."
    poll_vm_http "$vm" "$ip" || die "$vm is not serving its Apache page yet. Wait a minute and rerun (resume-safe), or reset the VM as the lab text suggests."
  done
  nlb_ip="$(gcloud compute forwarding-rules describe "$NLB_RULE" --region="$REGION" --project="$PROJECT_ID" \
    --format='get(IPAddress)' 2>/dev/null || true)"
  [[ -n "$nlb_ip" ]] || die "Could not read IP address of forwarding rule $NLB_RULE."
  poll_pool_ready "$nlb_ip" || die "Network load balancer is not healthy yet. See diagnostics above; rerun in a few minutes (resume-safe)."
  log "Tasks 1-2 verified by live traffic. You can click Check my progress for Tasks 1 and 2 now, or after the script finishes."
}

task3() {
  log "=== Task 3: Create an HTTP load balancer ==="

  local backend_script="$WORKDIR/lb-backend.sh"
  cat > "$backend_script" <<'EOF'
#!/bin/bash
apt-get update
apt-get install apache2 -y
vm_hostname="$(curl -s -H 'Metadata-Flavor: Google' http://169.254.169.254/computeMetadata/v1/instance/name)"
echo "Page served from: $vm_hostname" | tee /var/www/html/index.html
systemctl restart apache2
EOF

  if gcloud compute instance-templates describe "$TEMPLATE_NAME" --project="$PROJECT_ID" >/dev/null 2>&1; then
    log "Instance template $TEMPLATE_NAME already exists - resume: skipping create (templates are immutable)."
    gcloud compute instance-templates describe "$TEMPLATE_NAME" --project="$PROJECT_ID" \
      --format='value(name,properties.machineType,properties.tags.items)' 2>/dev/null | sed 's/^/  read-back template: /' || true
  else
    log "Creating instance template $TEMPLATE_NAME ($TEMPLATE_MACHINE_TYPE, tag $TEMPLATE_TAG)..."
    gcloud compute instance-templates create "$TEMPLATE_NAME" --project="$PROJECT_ID" \
      --machine-type="$TEMPLATE_MACHINE_TYPE" --network="$NETWORK_NAME" \
      --tags="$TEMPLATE_TAG" --image-family="$IMAGE_FAMILY" --image-project="$IMAGE_PROJECT" \
      --metadata-from-file="startup-script=$backend_script" \
      || die "Failed to create instance template $TEMPLATE_NAME."
    gcloud compute instance-templates describe "$TEMPLATE_NAME" --project="$PROJECT_ID" \
      --format='value(name,properties.machineType,properties.tags.items)' 2>/dev/null | sed 's/^/  read-back template: /' || true
  fi

  if gcloud compute instance-groups managed describe "$MIG_NAME" --zone="$ZONE" --project="$PROJECT_ID" >/dev/null 2>&1; then
    local size
    size="$(gcloud compute instance-groups managed describe "$MIG_NAME" --zone="$ZONE" --project="$PROJECT_ID" \
      --format='value(targetSize)' 2>/dev/null || true)"
    log "Managed instance group $MIG_NAME already exists (targetSize=$size) - resume: skipping create."
    if [[ "$size" != "$MIG_SIZE" ]]; then
      warn "MIG targetSize is $size, expected $MIG_SIZE - resizing."
      gcloud compute instance-groups managed resize "$MIG_NAME" --zone="$ZONE" --project="$PROJECT_ID" \
        --size="$MIG_SIZE" || warn "MIG resize failed - check $MIG_NAME manually."
    fi
  else
    log "Creating managed instance group $MIG_NAME (size $MIG_SIZE, $ZONE)..."
    gcloud compute instance-groups managed create "$MIG_NAME" --project="$PROJECT_ID" \
      --template="$TEMPLATE_NAME" --size="$MIG_SIZE" --zone="$ZONE" \
      || die "Failed to create managed instance group $MIG_NAME."
  fi

  local named_ports
  named_ports="$(gcloud compute instance-groups managed describe "$MIG_NAME" --zone="$ZONE" --project="$PROJECT_ID" \
    --format='value(namedPorts)' 2>/dev/null || true)"
  if [[ "$named_ports" == *"http"* && "$named_ports" == *"80"* ]]; then
    log "MIG named port http:80 already set."
  else
    log "Setting MIG named port http:80 on $MIG_NAME..."
    gcloud compute instance-groups managed set-named-ports "$MIG_NAME" --zone="$ZONE" --project="$PROJECT_ID" \
      --named-ports=http:80 || die "Failed to set named ports on $MIG_NAME."
  fi

  ensure_firewall "$FW_HC" "$TEMPLATE_TAG" "$HC_SOURCE_RANGES" || die "Failed to create firewall $FW_HC."
  create_new_health_check || die "Failed to create health check $NEW_HC."
  ensure_global_address "$GLB_IP_NAME" || die "Failed to reserve $GLB_IP_NAME."

  if gcloud compute backend-services describe "$BACKEND_SERVICE" --global --project="$PROJECT_ID" >/dev/null 2>&1; then
    log "Backend service $BACKEND_SERVICE already exists - resume: verifying health check + backend."
    local bs_hcs
    bs_hcs="$(gcloud compute backend-services describe "$BACKEND_SERVICE" --global --project="$PROJECT_ID" \
      --format='value(healthChecks)' 2>/dev/null || true)"
    if [[ "$bs_hcs" != *"$NEW_HC"* ]]; then
      warn "Backend service is missing health check $NEW_HC - updating."
      gcloud compute backend-services update "$BACKEND_SERVICE" --global --project="$PROJECT_ID" \
        --health-checks="$NEW_HC" || warn "Backend service health-check update failed."
    fi
  else
    log "Creating backend service $BACKEND_SERVICE (HTTP, port-name http, health check $NEW_HC)..."
    local -a bs_args=(--protocol=HTTP --port-name=http --health-checks="$NEW_HC" --global --project="$PROJECT_ID")
    if help_contains "--load-balancing-scheme" backend-services create; then
      bs_args+=(--load-balancing-scheme=EXTERNAL)
    fi
    gcloud compute backend-services create "$BACKEND_SERVICE" "${bs_args[@]}" \
      || die "Failed to create backend service $BACKEND_SERVICE."
  fi

  local backends
  backends="$(gcloud compute backend-services describe "$BACKEND_SERVICE" --global --project="$PROJECT_ID" \
    --format='value(backends.group)' 2>/dev/null || true)"
  if [[ "$backends" == *"$MIG_NAME"* ]]; then
    log "MIG $MIG_NAME is already a backend of $BACKEND_SERVICE."
  else
    log "Adding MIG $MIG_NAME as backend of $BACKEND_SERVICE..."
    gcloud compute backend-services add-backend "$BACKEND_SERVICE" --global --project="$PROJECT_ID" \
      --instance-group="$MIG_NAME" --instance-group-zone="$ZONE" \
      || die "Failed to add backend $MIG_NAME to $BACKEND_SERVICE."
  fi
  gcloud compute backend-services describe "$BACKEND_SERVICE" --global --project="$PROJECT_ID" \
    --format='value(name,protocol,portName,healthChecks,backends.group)' 2>/dev/null | sed 's/^/  read-back backend service: /' || true

  if gcloud compute url-maps describe "$URL_MAP" --project="$PROJECT_ID" >/dev/null 2>&1; then
    log "URL map $URL_MAP already exists - skipping create."
  else
    log "Creating URL map $URL_MAP (default service $BACKEND_SERVICE)..."
    gcloud compute url-maps create "$URL_MAP" --project="$PROJECT_ID" \
      --default-service="$BACKEND_SERVICE" || die "Failed to create URL map $URL_MAP."
  fi

  if gcloud compute target-http-proxies describe "$HTTP_PROXY" --project="$PROJECT_ID" >/dev/null 2>&1; then
    log "Target HTTP proxy $HTTP_PROXY already exists - skipping create."
  else
    log "Creating target HTTP proxy $HTTP_PROXY (URL map $URL_MAP)..."
    gcloud compute target-http-proxies create "$HTTP_PROXY" --project="$PROJECT_ID" \
      --url-map="$URL_MAP" || die "Failed to create target HTTP proxy $HTTP_PROXY."
  fi

  if gcloud compute forwarding-rules describe "$GLB_RULE" --global --project="$PROJECT_ID" >/dev/null 2>&1; then
    log "Global forwarding rule $GLB_RULE already exists - skipping create."
  else
    log "Creating global forwarding rule $GLB_RULE (80 -> $HTTP_PROXY via $GLB_IP_NAME)..."
    local -a fr_args=(--global --target-http-proxy="$HTTP_PROXY" --ports=80 --address="$GLB_IP_NAME" --project="$PROJECT_ID")
    if help_contains "--load-balancing-scheme" forwarding-rules create; then
      fr_args+=(--load-balancing-scheme=EXTERNAL)
    fi
    gcloud compute forwarding-rules create "$GLB_RULE" "${fr_args[@]}" \
      || die "Failed to create global forwarding rule $GLB_RULE."
  fi
  gcloud compute forwarding-rules describe "$GLB_RULE" --global --project="$PROJECT_ID" \
    --format='value(name,IPAddress,ports,target.basename())' 2>/dev/null | sed 's/^/  read-back global forwarding rule: /' || true
}

verify_task3() {
  local glb_ip
  glb_ip="$(gcloud compute addresses describe "$GLB_IP_NAME" --global --project="$PROJECT_ID" \
    --format='get(address)' 2>/dev/null || true)"
  [[ -n "$glb_ip" ]] || die "Could not read global address $GLB_IP_NAME."
  poll_backend_ready "$glb_ip" || die "HTTP load balancer is not healthy yet. See diagnostics above; the lab text says 3-5 minutes is normal - wait and rerun (resume-safe)."
  log "Task 3 verified: http://$glb_ip/ serves 'Page served from: lb-backend-group-...'."
}

main() {
  log "Starting GSP313 solution ($MARKER)"
  command -v gcloud >/dev/null 2>&1 || die "gcloud not found. Run this in Cloud Shell."
  command -v curl >/dev/null 2>&1 || die "curl not found. Run this in Cloud Shell."
  WORKDIR="$(mktemp -d)"
  trap 'rm -rf "$WORKDIR"' EXIT

  detect_project
  check_compute_api
  detect_region_zone_image
  verify_cli_surface
  validate_network

  task1
  task2
  verify_task1_and_2
  task3
  verify_task3

  log "=== All resources created and verified by live traffic ==="
  log "Now click 'Check my progress' for Task 1, Task 2 and Task 3 in the lab panel."
  log "If Task 3 still fails, wait 3-5 minutes for the global load balancer to settle, click again, and rerun this script if needed (reruns skip finished work)."
}

if [[ "${GSP313_LIB_ONLY:-}" != "1" ]]; then
  main "$@"
fi
