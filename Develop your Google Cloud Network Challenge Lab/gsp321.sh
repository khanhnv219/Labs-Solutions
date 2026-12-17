#!/bin/bash
# GSP321 - Develop your Google Cloud Network: Challenge Lab
# Course: Develop Your Google Cloud Network (course_templates/625)
# Lab page: https://www.skills.google/focuses/10603
#           (Manual Last Updated November 18, 2026; Lab Last Tested September 08, 2026)
# Version marker: fix4-2026-12-17
#
# Task 1: griffin-dev-vpc + griffin-dev-wp 192.168.16.0/20 + griffin-dev-mgmt 192.168.32.0/20
# Task 2: griffin-prod-vpc + griffin-prod-wp 192.168.48.0/20 + griffin-prod-mgmt 192.168.64.0/20
#         (created manually - the old Deployment Manager route is gone from the lab)
# Task 3: bastion with two NICs (griffin-dev-mgmt + griffin-prod-mgmt), SSH-able
# Task 4: MySQL Cloud SQL griffin-dev-db, database wordpress, user wp_user
# Task 5: GKE cluster griffin-dev (2 nodes, e2-standard-4) in griffin-dev-wp
# Task 6: files from gs://spls/gsp321/wp-k8s, wp-env.yaml secrets/volume,
#         cloud-sql-proxy service account key secret
# Task 7: WordPress deployment (YOUR_SQL_INSTANCE -> connection name) + service
# Task 8: uptime check for the WordPress site
# Task 9: grant Monitoring Editor (roles/monitoring.editor) to the second
#         lab user (the additional engineer), with --condition=None
#
# Fixed names/CIDRs/passwords below come from the current lab text. The only
# per-instance values are region/zone (and, only if IAM auto-detection finds
# zero or several candidates, the additional engineer's email): the script
# tries env vars, gcloud config, and existing resources first, and prompts
# with read -p only when detection fails. Project ID is auto-detected and
# printed. Reruns are resume-safe: finished tasks are verified and skipped.

MARKER="fix4-2026-12-17"
set -uo pipefail
echo "=== GSP321 script marker: $MARKER ==="
echo "ALIGN-ON-LAB-OPEN: SQL tier db-n1-standard-1 + MYSQL_8_0, bastion e2-medium, cluster 2 x e2-standard-4, uptime display name 'Wordpress Uptime' come from the lab text this solution was built against; if your panel differs, stop and align before running."
echo "ALIGN-ON-LAB-OPEN: wp-env/wp-deployment/wp-service file names, PVC/secret/deployment/service names are derived from the downloaded files at run time; the script prints what it derived."

# ---------- fixed values from the current lab text ----------
DEV_VPC="griffin-dev-vpc"
DEV_WP_SUBNET="griffin-dev-wp"
DEV_WP_CIDR="192.168.16.0/20"
DEV_MGMT_SUBNET="griffin-dev-mgmt"
DEV_MGMT_CIDR="192.168.32.0/20"
PROD_VPC="griffin-prod-vpc"
PROD_WP_SUBNET="griffin-prod-wp"
PROD_WP_CIDR="192.168.48.0/20"
PROD_MGMT_SUBNET="griffin-prod-mgmt"
PROD_MGMT_CIDR="192.168.64.0/20"
BASTION_NAME="bastion"
BASTION_MACHINE_TYPE="e2-medium"
BASTION_TAG="ssh"
FW_SSH_DEV="fw-ssh-dev"
FW_SSH_PROD="fw-ssh-prod"
SQL_INSTANCE="griffin-dev-db"
SQL_DATABASE="wordpress"
SQL_USER="wp_user"
SQL_PASSWORD="stormwind_rules"
CLUSTER_NAME="griffin-dev"
CLUSTER_MACHINE_TYPE="e2-standard-4"
CLUSTER_NODES=2
WP_BUCKET="gs://spls/gsp321/wp-k8s"
SA_NAME="cloud-sql-proxy"
UPTIME_DISPLAY_NAME="Wordpress Uptime"
ENGINEER_ROLE="roles/monitoring.editor"

# ---------- poll tuning (overridable for tests) ----------
POLL_INTERVAL="${POLL_INTERVAL:-15}"
RUNNING_TIMEOUT="${RUNNING_TIMEOUT:-300}"
SQL_TIMEOUT="${SQL_TIMEOUT:-900}"
CLUSTER_TIMEOUT="${CLUSTER_TIMEOUT:-900}"
ROLLOUT_TIMEOUT="${ROLLOUT_TIMEOUT:-600}"
LB_TIMEOUT="${LB_TIMEOUT:-600}"
HTTP_TIMEOUT="${HTTP_TIMEOUT:-300}"

PROJECT_ID=""
REGION=""
ZONE=""
WORKDIR=""
CONNECTION_NAME=""
LB_IP=""
LAST_HTTP_CODE="000"
LAST_HTTP_BODY=""
LAST_HTTP_EFFECTIVE=""
LAST_SSH_OUTPUT=""
REST_CODE="000"
REST_BODY=""
DEPLOYMENT_NAME="wordpress"
SERVICE_NAME="wordpress"
PVC_NAME="wordpress-volumeclaim"
APP_LABEL="app=wordpress"

log()  { echo "[gsp321 $MARKER] $*"; }
warn() { echo "[gsp321 $MARKER] WARNING: $*" >&2; }
die()  { echo "[gsp321 $MARKER] ERROR: $*" >&2; exit 1; }

# ---------- CLI capability checks + REST fallback ----------
have_subcommand() { # have_subcommand <gcloud words...>
  gcloud "$@" --help >/dev/null 2>&1
}

# Whole-token flag detection: a substring grep reports the singular spelling
# when only the plural exists (and vice versa).
help_contains() { # help_contains <flag> <gcloud words...>
  local flag="$1"; shift
  # SIGPIPE-safe (sweep 2026-12-16): capture help first; '--help | grep -Eq' under pipefail false-negatives.
  local help; help="$(gcloud "$@" --help 2>/dev/null)" || true
  grep -Eq "(^|[^a-zA-Z0-9-])${flag}([^a-zA-Z0-9-]|\$)" <<<"$help"
}

# Plain-call REST helper: sets REST_CODE/REST_BODY globals in the CURRENT
# shell (never call inside $(...) - subshell globals die under set -u).
# curl exits 0 on HTTP 400, so status + error body are checked explicitly.
rest_request() { # rest_request <method> <url> [json-body]
  local method="$1" url="$2" body="${3:-}" token out
  REST_CODE="000"; REST_BODY=""
  token="$(gcloud auth print-access-token 2>/dev/null)" || { REST_BODY="could not get access token"; return 1; }
  if [[ -n "$body" ]]; then
    out="$(curl -sS -m 60 -w $'\n%{http_code}' -X "$method" "$url" \
      -H "Authorization: Bearer $token" -H "Content-Type: application/json" -d "$body" 2>/dev/null)" || true
  else
    out="$(curl -sS -m 60 -w $'\n%{http_code}' -X "$method" "$url" -H "Authorization: Bearer $token" 2>/dev/null)" || true
  fi
  REST_CODE="$(printf '%s' "$out" | tail -n 1)"
  REST_BODY="$(printf '%s' "$out" | sed '$d')"
  [[ "$REST_CODE" =~ ^[0-9]{3}$ ]] || REST_CODE="000"
}

rest_ok() { # rest_ok <label>
  local label="$1"
  if [[ "$REST_CODE" == "409" ]]; then
    log "$label: HTTP 409 (already exists) - treating as resume, read-back will verify."
    return 0
  fi
  if [[ "$REST_CODE" =~ ^2[0-9][0-9]$ ]]; then
    if printf '%s' "$REST_BODY" | grep -q '"error"[[:space:]]*:'; then
      warn "$label: HTTP $REST_CODE but body carries an error object: $(printf '%s' "$REST_BODY" | head -c 300)"
      return 1
    fi
    return 0
  fi
  warn "$label: HTTP $REST_CODE - $(printf '%s' "$REST_BODY" | head -c 300)"
  return 1
}

# prompt_required <varname> <prompt> <regex> <hint>: current-shell prompt via
# printf -v; EOF dies immediately instead of spinning on empty reads.
prompt_required() {
  local varname="$1" prompt="$2" regex="$3" hint="$4" value="" tries=0
  while [[ "$tries" -lt 3 ]]; do
    if ! read -r -p "$prompt" value; then
      die "Input closed (EOF) while waiting for: $hint. Rerun interactively, or pre-set the value in the environment."
    fi
    if [[ "$value" =~ $regex ]]; then
      printf -v "$varname" '%s' "$value"
      return 0
    fi
    warn "That does not match the expected shape ($hint). Copy it character for character."
    tries=$((tries+1))
  done
  die "No valid value given for: $hint"
}

# run_create_or_exists <label> <cmd...>: ALREADY_EXISTS is a resume success.
run_create_or_exists() {
  local label="$1"; shift
  local out rc
  out="$("$@" 2>&1)"; rc=$?
  if [[ "$rc" == "0" ]]; then
    [[ -n "$out" ]] && printf '%s\n' "$out" | sed 's/^/  /'
    return 0
  fi
  if printf '%s' "$out" | grep -qi 'already exists\|ALREADY_EXISTS'; then
    log "$label: already exists - treating as resume; read-back will verify its shape."
    return 0
  fi
  warn "$label failed (rc=$rc):"
  printf '%s\n' "$out" | tail -n 10 | sed 's/^/  /'
  return 1
}

# normalize_state <raw>: trim, uppercase, strip enum prefixes.
normalize_state() {
  local s="$1"
  s="$(printf '%s' "$s" | tr -d '[:space:]' | tr '[:lower:]' '[:upper:]')"
  s="${s#JOB_STATE_}"; s="${s#STATE_}"; s="${s#CONDITION_}"
  printf '%s' "$s"
}

verify_cli_surface() {
  local sub
  for sub in "compute networks create" "compute networks update" \
             "compute networks subnets create" \
             "compute instances create" "compute instances set-machine-type" \
             "compute firewall-rules create" "compute firewall-rules update" \
             "compute ssh" "sql instances create" "sql databases create" \
             "sql users list" "sql users create" "sql users set-password" \
             "container clusters create" "container clusters get-credentials" \
             "container clusters resize" \
             "iam service-accounts keys create" "projects get-iam-policy" \
             "projects add-iam-policy-binding"; do
    # shellcheck disable=SC2086
    if have_subcommand $sub; then
      log "CLI check OK: gcloud $sub"
    else
      warn "CLI check MISSING: gcloud $sub in this CLI version"
    fi
  done
  if have_subcommand monitoring uptime create; then
    log "CLI check OK: gcloud monitoring uptime create (Task 8 tries the CLI first, REST fallback on failure)"
  else
    warn "gcloud monitoring uptime create missing - Task 8 will use the Monitoring REST API route"
  fi
  command -v kubectl >/dev/null 2>&1 || die "kubectl not found. Run this in Cloud Shell (kubectl is preinstalled there)."
  command -v gsutil >/dev/null 2>&1 || warn "gsutil not found - Task 6 will fall back to gcloud storage cp."
}

# ---------- project, region/zone, APIs ----------
detect_project() {
  PROJECT_ID="$(gcloud config get-value project 2>/dev/null || true)"
  [[ "$PROJECT_ID" == "(unset)" ]] && PROJECT_ID=""
  if [[ -z "$PROJECT_ID" ]]; then
    PROJECT_ID="${DEVSHELL_PROJECT_ID:-${GOOGLE_CLOUD_PROJECT:-}}"
  fi
  if [[ -z "$PROJECT_ID" ]]; then
    prompt_required PROJECT_ID "Project ID could not be auto-detected. Copy it from your lab panel: " '^[a-z][a-z0-9-]{4,28}[a-z0-9]$' "Project ID"
  fi
  [[ -n "$PROJECT_ID" ]] || die "No Project ID. Set it with: gcloud config set project <PROJECT_ID>"
  gcloud config set project "$PROJECT_ID" >/dev/null 2>&1 || true
  log "Project ID (auto-detected): $PROJECT_ID"
}

detect_region_zone() {
  ZONE="${ZONE:-}"
  REGION="${REGION:-}"
  if [[ -z "$ZONE" ]]; then
    ZONE="$(gcloud config get-value compute/zone 2>/dev/null || true)"
    [[ "$ZONE" == "(unset)" ]] && ZONE=""
    [[ -n "$ZONE" ]] && log "Zone detected from gcloud config: $ZONE"
  fi
  if [[ -z "$ZONE" ]]; then
    ZONE="$(gcloud container clusters list --project="$PROJECT_ID" \
      --filter="name=$CLUSTER_NAME" --format='value(location)' 2>/dev/null | head -n 1)"
    [[ -n "$ZONE" ]] && log "Zone detected from the existing $CLUSTER_NAME cluster (rerun): $ZONE"
  fi
  if [[ -z "$ZONE" ]]; then
    ZONE="$(gcloud compute instances list --project="$PROJECT_ID" \
      --filter="name=$BASTION_NAME" --format='value(zone.basename())' 2>/dev/null | head -n 1)"
    [[ -n "$ZONE" ]] && log "Zone detected from the existing $BASTION_NAME instance (rerun): $ZONE"
  fi
  if [[ -z "$ZONE" ]]; then
    prompt_required ZONE "Copy the Zone from your lab panel (the lab region/zone are randomised per instance, e.g. us-central1-a): " '^[a-z]+-[a-z]+[0-9]+-[a-z]$' "zone (shape us-central1-a)"
  fi
  [[ -n "$ZONE" ]] || die "No zone given. Rerun and copy the zone from your lab panel, or export ZONE first."
  if [[ -z "$REGION" ]]; then
    REGION="$(gcloud config get-value compute/region 2>/dev/null || true)"
    [[ "$REGION" == "(unset)" ]] && REGION=""
  fi
  [[ -n "$REGION" ]] || REGION="${ZONE%-*}"
  log "Region: $REGION  Zone: $ZONE"
  log "If these differ from your lab panel, press Ctrl+C now, export REGION/ZONE from the panel, and rerun."
  gcloud compute zones describe "$ZONE" --project="$PROJECT_ID" >/dev/null 2>&1 \
    || warn "Zone $ZONE did not verify via gcloud compute zones describe - double-check it against your lab panel."
}

check_api() { # check_api <service>
  local svc="$1" enabled
  enabled="$(gcloud services list --enabled --project="$PROJECT_ID" \
    --filter="config.name=$svc" --format='value(config.name)' 2>/dev/null || true)"
  if [[ -n "$enabled" ]]; then
    log "API already enabled: $svc"
    return 0
  fi
  log "API $svc not listed as enabled - trying to enable it (check-first)..."
  local out rc
  out="$(gcloud services enable "$svc" --project="$PROJECT_ID" 2>&1)"; rc=$?
  if [[ "$rc" == "0" ]]; then
    log "API enabled: $svc"
  else
    warn "Could not enable $svc (lab student accounts often lack this permission). Real error: $(printf '%s' "$out" | tail -n 2 | tr '\n' ' ')"
    warn "Continuing - the API usually already works; later calls will fail fast with their real errors if it does not."
  fi
}

# ---------- probes (overridden by the mock test) ----------
# Fetch helpers echo the normalized state, or FETCH_ERROR with the real
# stderr in $FETCH_ERR_FILE. Swallowed stderr + a bare "UNKNOWN" once made
# argument errors poll blind for the full timeout.
FETCH_ERR_FILE="/tmp/gsp321-fetch-err"
fetch_instance_status() { # fetch_instance_status <name> <zone>
  local out rc
  out="$(gcloud compute instances describe "$1" --zone="$2" --project="$PROJECT_ID" \
    --format='value(status)' 2>"$FETCH_ERR_FILE")"; rc=$?
  [[ "$rc" == "0" ]] || { echo "FETCH_ERROR"; return 0; }
  normalize_state "$out"
}

fetch_sql_state() {
  local out rc
  out="$(gcloud sql instances describe "$SQL_INSTANCE" --project="$PROJECT_ID" \
    --format='value(state)' 2>"$FETCH_ERR_FILE")"; rc=$?
  [[ "$rc" == "0" ]] || { echo "FETCH_ERROR"; return 0; }
  normalize_state "$out"
}

fetch_cluster_status() {
  local out rc
  out="$(gcloud container clusters describe "$CLUSTER_NAME" --location="$ZONE" --project="$PROJECT_ID" \
    --format='value(status)' 2>"$FETCH_ERR_FILE")"; rc=$?
  [[ "$rc" == "0" ]] || { echo "FETCH_ERROR"; return 0; }
  normalize_state "$out"
}

fetch_lb_ip() {
  local ip host
  ip="$(kubectl get service "$SERVICE_NAME" -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
  if [[ -z "$ip" ]]; then
    host="$(kubectl get service "$SERVICE_NAME" -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)"
    ip="$host"
  fi
  printf '%s' "$ip"
}

# WordPress answers / with a 302 to /wp-admin/install.php whose redirect
# body does not mention WordPress; follow redirects and judge the final
# page (200 + WordPress in body), never the bare 302.
http_probe() { # http_probe <ip> ; sets LAST_HTTP_CODE / LAST_HTTP_BODY / LAST_HTTP_EFFECTIVE
  local ip="$1" out
  out="$(curl -sS -L --max-redirs 5 -m 15 -w $'\n%{http_code} %{url_effective}' "http://$ip/" 2>/dev/null || true)"
  local last
  last="$(printf '%s' "$out" | tail -n 1)"
  LAST_HTTP_CODE="${last%% *}"
  LAST_HTTP_EFFECTIVE="${last#* }"
  LAST_HTTP_BODY="$(printf '%s' "$out" | sed '$d' | head -c 600)"
  [[ "$LAST_HTTP_CODE" =~ ^[0-9]{3}$ ]] || LAST_HTTP_CODE="000"
}

# wp_http_verdict <code> <body>: READY | RETRY (pure, mock-tested)
wp_http_verdict() {
  if [[ "$1" == "200" ]] && printf '%s' "$2" | grep -qi wordpress; then
    echo "READY"
  else
    echo "RETRY"
  fi
}

ssh_probe_bastion() {
  LAST_SSH_OUTPUT="$(gcloud compute ssh "$BASTION_NAME" --zone="$ZONE" \
    --project="$PROJECT_ID" --quiet --command="echo BASTION_OK" 2>&1)" \
    && printf '%s' "$LAST_SSH_OUTPUT" | grep -q BASTION_OK
}

# ---------- bounded polls with diagnostics ----------
# poll_until <label> <timeout> <probe-fn> <success...> -- <terminal-fail...>
# Fails fast on terminal states and on CLI argument errors; prints the real
# stderr once instead of polling a bare FETCH_ERROR to timeout.
poll_until() {
  local label="$1" timeout="$2" probe="$3"; shift 3
  local -a success=() terminal=()
  local seen_sep=0 a
  for a in "$@"; do
    if [[ "$a" == "--" ]]; then seen_sep=1; continue; fi
    if [[ "$seen_sep" == "1" ]]; then terminal+=("$a"); else success+=("$a"); fi
  done
  local start now value fetch_failures=0
  start="$(date +%s)"
  while :; do
    value="$("$probe")"
    now="$(date +%s)"
    log "$label: $value (elapsed $((now-start))s / ${timeout}s)"
    local want
    for want in "${success[@]}"; do [[ "$value" == "$want" ]] && return 0; done
    for want in "${terminal[@]}"; do
      if [[ "$value" == "$want" ]]; then
        warn "$label reached terminal state $value - failing fast instead of polling to timeout."
        return 1
      fi
    done
    if [[ "$value" == "FETCH_ERROR" ]]; then
      local err
      err="$(cat "$FETCH_ERR_FILE" 2>/dev/null || true)"
      if printf '%s' "$err" | grep -qi 'unrecognized arguments\|invalid choice'; then
        warn "$label: probe failed with a CLI argument error: $(printf '%s' "$err" | tail -n 2 | tr '\n' ' ')"
        return 1
      fi
      fetch_failures=$((fetch_failures+1))
      [[ "$fetch_failures" == "1" ]] && warn "$label: probe error (will retry): $(printf '%s' "$err" | tail -n 2 | tr '\n' ' ')"
      if [[ "$fetch_failures" -ge 6 ]]; then
        warn "$label: probe failed 6 times in a row; last error: $(printf '%s' "$err" | tail -n 3 | tr '\n' ' ')"
        return 1
      fi
    else
      fetch_failures=0
    fi
    if [[ $((now-start)) -ge "$timeout" ]]; then
      warn "Timeout waiting for $label to reach: ${success[*]}"
      return 1
    fi
    sleep "$POLL_INTERVAL"
  done
}

poll_bastion_ssh() {
  local start now
  start="$(date +%s)"
  while :; do
    if ssh_probe_bastion; then
      log "SSH to bastion works."
      return 0
    fi
    now="$(date +%s)"
    warn "SSH to bastion not yet working (elapsed $((now-start))s / ${RUNNING_TIMEOUT}s). Last output: $(printf '%s' "$LAST_SSH_OUTPUT" | tail -n 3)"
    if [[ $((now-start)) -ge "$RUNNING_TIMEOUT" ]]; then
      warn "Diagnostics:"
      gcloud compute instances describe "$BASTION_NAME" --zone="$ZONE" --project="$PROJECT_ID" \
        --format='yaml(status,tags.items,networkInterfaces)' 2>/dev/null | sed 's/^/  /' || true
      gcloud compute firewall-rules list --project="$PROJECT_ID" \
        --format='table(name,network.basename(),sourceRanges.list(),targetTags.list())' 2>/dev/null | sed 's/^/  /' || true
      return 1
    fi
    sleep "$POLL_INTERVAL"
  done
}

poll_wordpress_http() { # poll_wordpress_http <ip>
  local ip="$1" start now auth_strikes=0 wrong_strikes=0
  start="$(date +%s)"
  while :; do
    http_probe "$ip"
    now="$(date +%s)"
    log "HTTP probe http://$ip/ -> $LAST_HTTP_CODE (final: $LAST_HTTP_EFFECTIVE) (elapsed $((now-start))s / ${HTTP_TIMEOUT}s)"
    if [[ "$(wp_http_verdict "$LAST_HTTP_CODE" "$LAST_HTTP_BODY")" == "READY" ]]; then
      log "WordPress site responds (installer page). Body starts: $(printf '%s' "$LAST_HTTP_BODY" | head -c 120)"
      return 0
    fi
    if [[ "$LAST_HTTP_CODE" == "200" ]]; then
      warn "HTTP 200 but the final body does not mention WordPress yet - the app may still be starting."
      wrong_strikes=$((wrong_strikes+1))
    else
      wrong_strikes=0
    fi
    # Readiness classification (sweep 2026-12-16, GSP541 class): persistent
    # 401/403 = auth layer blocks before the app; persistent 200-without-
    # WordPress = something else is serving (wrong image/docroot). Neither
    # heals by polling - diagnose and stop early.
    case "$LAST_HTTP_CODE" in
      401|403) auth_strikes=$((auth_strikes+1)) ;;
      *) auth_strikes=0 ;;
    esac
    if [[ "$auth_strikes" -ge 3 || "$wrong_strikes" -ge 6 ]]; then
      warn "Stopping early: auth strikes=$auth_strikes, 200-without-WordPress strikes=$wrong_strikes. The service is answering but not serving WordPress. Diagnostics:"
      warn "  last HTTP code: $LAST_HTTP_CODE; final URL: $LAST_HTTP_EFFECTIVE; body snippet: $(printf '%s' "$LAST_HTTP_BODY" | head -c 200)"
      kubectl get pods -o wide 2>/dev/null | sed 's/^/  /' || true
      kubectl logs -l "$APP_LABEL" -c wordpress --tail=20 2>/dev/null | sed 's/^/  wordpress log: /' || true
      kubectl logs -l "$APP_LABEL" -c cloudsql-proxy --tail=20 2>/dev/null | sed 's/^/  cloudsql-proxy log: /' || true
      return 1
    fi
    if [[ $((now-start)) -ge "$HTTP_TIMEOUT" ]]; then
      warn "Timeout waiting for the WordPress site. Diagnostics:"
      warn "  last HTTP code: $LAST_HTTP_CODE; final URL: $LAST_HTTP_EFFECTIVE; body snippet: $(printf '%s' "$LAST_HTTP_BODY" | head -c 200)"
      kubectl get pods -o wide 2>/dev/null | sed 's/^/  /' || true
      kubectl describe pod -l "$APP_LABEL" 2>/dev/null | tail -n 30 | sed 's/^/  /' || true
      kubectl logs -l "$APP_LABEL" -c wordpress --tail=20 2>/dev/null | sed 's/^/  wordpress log: /' || true
      kubectl logs -l "$APP_LABEL" -c cloudsql-proxy --tail=20 2>/dev/null | sed 's/^/  cloudsql-proxy log: /' || true
      kubectl get service "$SERVICE_NAME" -o yaml 2>/dev/null | sed 's/^/  /' || true
      return 1
    fi
    sleep "$POLL_INTERVAL"
  done
}

# ---------- Tasks 1-2: VPCs and subnets ----------
network_subnet_mode() { # network_subnet_mode <name> -> CUSTOM|AUTO|ABSENT|PARSE_ERROR
  # gcloud exposes the mode as x_gcloud_subnet_mode; value(subnetMode) reads
  # empty on current CLI builds (verified live in GSP511, 2026-12-17), so try
  # the real field first, then a JSON describe parsed case-insensitively.
  # An empty parse is a parser failure, never a mode mismatch.
  local out rc
  out="$(gcloud compute networks describe "$1" --project="$PROJECT_ID" --format='value(x_gcloud_subnet_mode)' 2>/tmp/gsp321-net.err)"; rc=$?
  if [[ "$rc" != "0" ]]; then
    if grep -qi 'not found\|404' /tmp/gsp321-net.err 2>/dev/null; then echo "ABSENT"; else echo "PARSE_ERROR"; fi
    return 0
  fi
  out="$(normalize_state "$out")"
  if [[ -z "$out" ]]; then
    out="$(gcloud compute networks describe "$1" --project="$PROJECT_ID" --format=json 2>/tmp/gsp321-net.err | python3 -c '
import json,sys
def find(o):
    if isinstance(o,dict):
        for k,v in o.items():
            if k.lower() in ("x_gcloud_subnet_mode","subnetmode") and isinstance(v,str): return v
        for v in o.values():
            r=find(v)
            if r: return r
    if isinstance(o,list):
        for v in o:
            r=find(v)
            if r: return r
    return ""
try:
    print(find(json.load(sys.stdin)))
except Exception:
    print("")
' 2>/dev/null || true)"
    out="$(normalize_state "$out")"
  fi
  [[ -n "$out" ]] || { echo "PARSE_ERROR"; return 0; }
  echo "$out"
}

ensure_network() { # ensure_network <name>
  local name="$1" mode
  mode="$(network_subnet_mode "$name")"
  case "$mode" in
    CUSTOM)
      log "Network $name already exists in custom subnet mode - skipping create."
      ;;
    AUTO)
      # Checker Tasks 1-2 expect custom-mode VPCs with the lab subnets; an
      # auto-mode network of the same name (manual attempt) must be
      # converted, not silently accepted. Conversion is one-way and
      # preserves existing subnets (networks update reference).
      warn "Network $name exists but is AUTO subnet mode - converting to custom (one-way, preserves subnets)..."
      gcloud compute networks update "$name" --project="$PROJECT_ID" --switch-to-custom-subnet-mode \
        || die "Failed to convert network $name to custom subnet mode. Convert it in VPC networks > $name, then rerun."
      ;;
    ABSENT)
      log "Creating network $name (custom subnet mode)..."
      run_create_or_exists "create network $name" gcloud compute networks create "$name" --project="$PROJECT_ID" --subnet-mode=custom \
        || die "Failed to create network $name."
      ;;
    *)
      die "Could not read network $name (mode=$mode). Describe error: $(tail -n 2 /tmp/gsp321-net.err 2>/dev/null | tr '\n' ' ')"
      ;;
  esac
  mode="$(network_subnet_mode "$name")"
  case "$mode" in
    CUSTOM)
      log "Read-back verified: network $name is CUSTOM subnet mode."
      ;;
    AUTO)
      die "Read-back: network $name subnet mode is AUTO, not CUSTOM. The Task 1/2 checker would fail - fix the network mode and rerun."
      ;;
    *)
      # Mode unreadable via CLI after a custom-mode create/convert: warn and
      # let subnet creation + read-back below prove the shape, instead of
      # dying on a parser failure (GSP511 fix4 precedent, 2026-12-17).
      warn "Read-back: network $name subnet mode unreadable (mode=$mode); continuing - subnets are created and verified next."
      ;;
  esac
}

ensure_subnet() { # ensure_subnet <name> <network> <cidr>
  local name="$1" network="$2" cidr="$3" existing_cidr existing_net
  if gcloud compute networks subnets describe "$name" --region="$REGION" --project="$PROJECT_ID" >/dev/null 2>&1; then
    existing_cidr="$(gcloud compute networks subnets describe "$name" --region="$REGION" --project="$PROJECT_ID" --format='value(ipCidrRange)' 2>/dev/null || true)"
    existing_net="$(gcloud compute networks subnets describe "$name" --region="$REGION" --project="$PROJECT_ID" --format='value(network.basename())' 2>/dev/null || true)"
    if [[ "$existing_cidr" == "$cidr" && "$existing_net" == "$network" ]]; then
      log "Subnet $name already exists with the correct CIDR/network - skipping."
    else
      die "Subnet $name exists but differs (CIDR $existing_cidr on $existing_net; lab needs $cidr on $network). Subnet CIDRs cannot be shrunk - delete that subnet in the Console and rerun."
    fi
  else
    log "Creating subnet $name ($cidr) on $network in $REGION..."
    run_create_or_exists "create subnet $name" gcloud compute networks subnets create "$name" --project="$PROJECT_ID" \
      --network="$network" --region="$REGION" --range="$cidr" \
      || die "Failed to create subnet $name."
  fi
  local rb_cidr rb_net
  rb_cidr="$(gcloud compute networks subnets describe "$name" --region="$REGION" --project="$PROJECT_ID" --format='value(ipCidrRange)' 2>/dev/null || true)"
  rb_net="$(gcloud compute networks subnets describe "$name" --region="$REGION" --project="$PROJECT_ID" --format='value(network.basename())' 2>/dev/null || true)"
  if [[ "$rb_cidr" != "$cidr" || "$rb_net" != "$network" ]]; then
    die "Read-back: subnet $name is $rb_cidr on $rb_net; lab needs $cidr on $network. The checker would fail - fix the subnet and rerun."
  fi
  log "Read-back verified: subnet $name = $cidr on $network ($REGION)."
}

task1_dev_vpc() {
  log "=== Task 1: create development VPC manually ==="
  ensure_network "$DEV_VPC"
  ensure_subnet "$DEV_WP_SUBNET" "$DEV_VPC" "$DEV_WP_CIDR"
  ensure_subnet "$DEV_MGMT_SUBNET" "$DEV_VPC" "$DEV_MGMT_CIDR"
}

task2_prod_vpc() {
  log "=== Task 2: create production VPC manually ==="
  ensure_network "$PROD_VPC"
  ensure_subnet "$PROD_WP_SUBNET" "$PROD_VPC" "$PROD_WP_CIDR"
  ensure_subnet "$PROD_MGMT_SUBNET" "$PROD_VPC" "$PROD_MGMT_CIDR"
}

# ---------- Task 3: bastion ----------
# fw_ssh_verdict <name> <network>: MATCH | MUTABLE:<f> | RECREATE:<f> | ABSENT | PARSE_ERROR
# Checker attributes: network, INGRESS, enabled, no denied, tcp:22 exactly,
# sourceRanges exactly [0.0.0.0/0], target tag ssh. Update cannot change
# network/direction/action (firewall-rules update reference), so those
# mismatches recreate.
fw_ssh_verdict() {
  local name="$1" network="$2" json rc
  json="$(gcloud compute firewall-rules describe "$name" --project="$PROJECT_ID" --format=json 2>/tmp/gsp321-fw.err)"; rc=$?
  if [[ "$rc" != "0" ]]; then
    if grep -qi 'not found\|404' /tmp/gsp321-fw.err 2>/dev/null; then echo "ABSENT"; else echo "PARSE_ERROR"; fi
    return 0
  fi
  printf '%s' "$json" | NETWORK="$network" TAG="$BASTION_TAG" python3 -c '
import json, os, sys
try:
    r = json.load(sys.stdin)
except Exception:
    print("PARSE_ERROR"); sys.exit(0)
mutable, recreate = [], []
net = (r.get("network") or "").rstrip("/").split("/")[-1]
if net != os.environ["NETWORK"]: recreate.append("network=" + (net or "?"))
if (r.get("direction") or "INGRESS") != "INGRESS": recreate.append("direction")
if r.get("denied"): recreate.append("denied-present")
if r.get("disabled"): mutable.append("disabled")
if sorted(r.get("sourceRanges") or []) != ["0.0.0.0/0"]: mutable.append("sourceRanges")
allowed = r.get("allowed") or []
exact = len(allowed) == 1 and (allowed[0].get("IPProtocol") or "").lower() == "tcp" and [str(p) for p in (allowed[0].get("ports") or [])] == ["22"]
if not exact: mutable.append("allowed")
if os.environ["TAG"] not in (r.get("targetTags") or []): mutable.append("targetTags")
if recreate: print("RECREATE:" + ",".join(recreate))
elif mutable: print("MUTABLE:" + ",".join(mutable))
else: print("MATCH")
' 2>/dev/null || echo "PARSE_ERROR"
}

fw_ssh_create() { # fw_ssh_create <name> <network>
  run_create_or_exists "create firewall $1" gcloud compute firewall-rules create "$1" --project="$PROJECT_ID" \
    --network="$2" --direction=INGRESS --action=ALLOW \
    --rules=tcp:22 --source-ranges=0.0.0.0/0 --target-tags="$BASTION_TAG"
}

ensure_fw_ssh() { # ensure_fw_ssh <name> <network>
  local name="$1" network="$2" verdict
  verdict="$(fw_ssh_verdict "$name" "$network")"
  case "$verdict" in
    MATCH)
      log "Firewall rule $name already matches exactly - skipping."
      ;;
    ABSENT)
      log "Creating firewall rule $name (tcp:22 from 0.0.0.0/0, tag $BASTION_TAG, network $network)..."
      fw_ssh_create "$name" "$network" || die "Failed to create firewall rule $name."
      ;;
    MUTABLE:*)
      log "Firewall rule $name differs in mutable field(s) ${verdict#MUTABLE:} - updating in place."
      gcloud compute firewall-rules update "$name" --project="$PROJECT_ID" \
        --allow=tcp:22 --source-ranges=0.0.0.0/0 --target-tags="$BASTION_TAG" --no-disabled \
        || die "Failed to update firewall rule $name."
      ;;
    RECREATE:*)
      log "Firewall rule $name differs in field(s) update cannot fix (${verdict#RECREATE:}) - deleting and recreating."
      gcloud compute firewall-rules delete "$name" --project="$PROJECT_ID" --quiet \
        || die "Failed to delete mismatched firewall rule $name."
      fw_ssh_create "$name" "$network" || die "Failed to recreate firewall rule $name."
      ;;
    *)
      die "Could not read firewall rule $name (verdict=$verdict). Describe error: $(tail -n 2 /tmp/gsp321-fw.err 2>/dev/null | tr '\n' ' ')"
      ;;
  esac
  verdict="$(fw_ssh_verdict "$name" "$network")"
  [[ "$verdict" == "MATCH" ]] || die "Read-back: firewall rule $name verdict is $verdict, not MATCH. Bastion SSH would fail - fix the rule and rerun."
  log "Read-back verified: $name allows tcp:22 from 0.0.0.0/0 to tag $BASTION_TAG on $network (enabled)."
}

task3_bastion() {
  log "=== Task 3: create bastion host (two NICs) ==="
  if gcloud compute instances describe "$BASTION_NAME" --zone="$ZONE" --project="$PROJECT_ID" >/dev/null 2>&1; then
    local subnets mt
    subnets="$(gcloud compute instances describe "$BASTION_NAME" --zone="$ZONE" --project="$PROJECT_ID" \
      --format='value(networkInterfaces[].subnetwork.basename().list())' 2>/dev/null || true)"
    log "Bastion already exists; its subnets: $subnets"
    # Exact-token match: a substring grep also matches griffin-dev-mgmt-2.
    if printf '%s' "$subnets" | tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | grep -qx "$DEV_MGMT_SUBNET" \
       && printf '%s' "$subnets" | tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | grep -qx "$PROD_MGMT_SUBNET"; then
      log "Bastion already has both required NICs - skipping create."
    else
      die "Bastion exists but is not connected to both $DEV_MGMT_SUBNET and $PROD_MGMT_SUBNET (found: $subnets). NICs cannot be added to a running design here - delete the bastion in the Console and rerun."
    fi
    mt="$(gcloud compute instances describe "$BASTION_NAME" --zone="$ZONE" --project="$PROJECT_ID" \
      --format='value(machineType.basename())' 2>/dev/null || true)"
    if [[ "$mt" != "$BASTION_MACHINE_TYPE" ]]; then
      warn "Bastion machine type is $mt; lab needs $BASTION_MACHINE_TYPE. Correcting (stop -> set-machine-type -> start)..."
      gcloud compute instances stop "$BASTION_NAME" --zone="$ZONE" --project="$PROJECT_ID" --quiet \
        || die "Could not stop bastion to change its machine type."
      poll_until "bastion stop" 300 fetch_instance_status_bastion TERMINATED STOPPED -- SUSPENDED \
        || die "Bastion did not stop for the machine-type change."
      gcloud compute instances set-machine-type "$BASTION_NAME" --zone="$ZONE" --project="$PROJECT_ID" \
        --machine-type="$BASTION_MACHINE_TYPE" \
        || die "Could not set bastion machine type to $BASTION_MACHINE_TYPE."
      gcloud compute instances start "$BASTION_NAME" --zone="$ZONE" --project="$PROJECT_ID" --quiet \
        || die "Could not restart bastion after the machine-type change."
    fi
  else
    log "Creating bastion ($BASTION_MACHINE_TYPE) with NICs on $DEV_MGMT_SUBNET and $PROD_MGMT_SUBNET..."
    run_create_or_exists "create bastion" gcloud compute instances create "$BASTION_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
      --machine-type="$BASTION_MACHINE_TYPE" --tags="$BASTION_TAG" \
      --network-interface="network=$DEV_VPC,subnet=$DEV_MGMT_SUBNET" \
      --network-interface="network=$PROD_VPC,subnet=$PROD_MGMT_SUBNET" \
      || die "Failed to create bastion."
  fi
  # The bastion must carry the ssh tag or fw-ssh-* never applies to it.
  local bastion_tags
  bastion_tags="$(gcloud compute instances describe "$BASTION_NAME" --zone="$ZONE" --project="$PROJECT_ID" \
    --format='value(tags.items.list())' 2>/dev/null || true)"
  if printf '%s' "$bastion_tags" | tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | grep -qx "$BASTION_TAG"; then
    log "Bastion already carries tag $BASTION_TAG."
  else
    log "Adding tag $BASTION_TAG to bastion..."
    gcloud compute instances add-tags "$BASTION_NAME" --zone="$ZONE" --project="$PROJECT_ID" --tags="$BASTION_TAG" \
      || die "Failed to add tag $BASTION_TAG to bastion."
  fi
  ensure_fw_ssh "$FW_SSH_DEV" "$DEV_VPC"
  ensure_fw_ssh "$FW_SSH_PROD" "$PROD_VPC"
  poll_until "bastion status" "$RUNNING_TIMEOUT" fetch_instance_status_bastion RUNNING -- TERMINATED STOPPED SUSPENDED \
    || die "Bastion did not reach RUNNING."
  gcloud compute instances describe "$BASTION_NAME" --zone="$ZONE" --project="$PROJECT_ID" \
    --format='value(name,status,networkInterfaces[].subnetwork.basename().list())' 2>/dev/null | sed 's/^/  read-back bastion: /' || true
  poll_bastion_ssh || die "Bastion is RUNNING but SSH does not work yet. See diagnostics above; rerun after a minute (resume-safe)."
}

fetch_instance_status_bastion() { fetch_instance_status "$BASTION_NAME" "$ZONE"; }

# ---------- Task 4: Cloud SQL ----------
task4_sql() {
  log "=== Task 4: create and configure Cloud SQL instance ==="
  if gcloud sql instances describe "$SQL_INSTANCE" --project="$PROJECT_ID" >/dev/null 2>&1; then
    log "Cloud SQL instance $SQL_INSTANCE already exists - skipping create."
  else
    log "Creating MySQL Cloud SQL instance $SQL_INSTANCE in $REGION..."
    if ! gcloud sql instances create "$SQL_INSTANCE" --project="$PROJECT_ID" \
        --database-version=MYSQL_8_0 --region="$REGION" --tier=db-n1-standard-1 \
        --root-password="$SQL_PASSWORD" 2>/tmp/gsp321-sql-create.log; then
      if grep -qi 'already exists\|ALREADY_EXISTS' /tmp/gsp321-sql-create.log; then
        log "SQL create reported already-exists (race with the describe check) - continuing to the state poll."
      else
        warn "Create with MYSQL_8_0 failed (see /tmp/gsp321-sql-create.log) - retrying with the default MySQL version..."
        tail -n 5 /tmp/gsp321-sql-create.log | sed 's/^/  /' || true
        gcloud sql instances create "$SQL_INSTANCE" --project="$PROJECT_ID" \
          --region="$REGION" --tier=db-n1-standard-1 --root-password="$SQL_PASSWORD" \
          || die "Failed to create Cloud SQL instance $SQL_INSTANCE."
      fi
    fi
  fi
  poll_until "Cloud SQL $SQL_INSTANCE state" "$SQL_TIMEOUT" fetch_sql_state RUNNABLE -- SUSPENDED FAILED FAILED_MAINTENANCE || {
    warn "Diagnostics:"
    gcloud sql instances describe "$SQL_INSTANCE" --project="$PROJECT_ID" 2>/dev/null | tail -n 30 | sed 's/^/  /' || true
    gcloud sql operations list --instance="$SQL_INSTANCE" --project="$PROJECT_ID" --limit=5 2>/dev/null | sed 's/^/  /' || true
    die "Cloud SQL instance did not reach RUNNABLE. See diagnostics above; rerun (resume-safe)."
  }
  CONNECTION_NAME="$(gcloud sql instances describe "$SQL_INSTANCE" --project="$PROJECT_ID" --format='value(connectionName)' 2>/dev/null || true)"
  [[ "$CONNECTION_NAME" =~ ^[a-z][a-z0-9-]*:[a-z0-9-]+:$SQL_INSTANCE$ ]] \
    || die "Could not read a valid connection name for $SQL_INSTANCE (got '$CONNECTION_NAME'). Task 7 needs it - check the instance in Cloud SQL and rerun."
  log "Cloud SQL connection name: $CONNECTION_NAME"

  if gcloud sql databases describe "$SQL_DATABASE" --instance="$SQL_INSTANCE" --project="$PROJECT_ID" >/dev/null 2>&1; then
    log "Database $SQL_DATABASE already exists - skipping create."
  else
    log "Creating database $SQL_DATABASE (equivalent of: CREATE DATABASE $SQL_DATABASE;)..."
    run_create_or_exists "create database $SQL_DATABASE" gcloud sql databases create "$SQL_DATABASE" --instance="$SQL_INSTANCE" --project="$PROJECT_ID" \
      || die "Failed to create database $SQL_DATABASE."
  fi

  # Exact name+host parse: a substring grep matches wp_user2, and a user
  # existing only as wp_user@<specific-host> still needs wp_user@% for the
  # proxy connection WordPress uses.
  local users_json user_host
  users_json="$(gcloud sql users list --instance="$SQL_INSTANCE" --project="$PROJECT_ID" --format=json 2>/tmp/gsp321-users.err)" \
    || die "Could not list SQL users: $(tail -n 2 /tmp/gsp321-users.err 2>/dev/null | tr '\n' ' ')"
  user_host="$(printf '%s' "$users_json" | SQL_USER="$SQL_USER" python3 -c '
import json, os, sys
try:
    users = json.load(sys.stdin)
except Exception:
    print("PARSE_ERROR"); sys.exit(0)
u = os.environ["SQL_USER"]
hosts = [x.get("host", "") for x in users if x.get("name") == u]
print("%" if "%" in hosts else (hosts[0] if hosts else ""))
' 2>/dev/null)"
  [[ "$user_host" != "PARSE_ERROR" ]] || die "SQL users list did not parse - refusing to guess whether $SQL_USER exists."
  if [[ "$user_host" == "%" ]]; then
    log "SQL user $SQL_USER@% already exists - resetting its password to the lab value..."
    gcloud sql users set-password "$SQL_USER" --instance="$SQL_INSTANCE" --project="$PROJECT_ID" \
      --host='%' --password="$SQL_PASSWORD" \
      || die "set-password for $SQL_USER@% failed. WordPress would not connect - reset it in Cloud SQL > Users and rerun."
  else
    [[ -n "$user_host" ]] && warn "SQL user $SQL_USER exists only as @$user_host; creating $SQL_USER@% as well (WordPress connects via the proxy as @%)."
    log "Creating SQL user $SQL_USER@% (equivalent of the lab CREATE USER + GRANT statements)..."
    run_create_or_exists "create SQL user $SQL_USER" gcloud sql users create "$SQL_USER" --instance="$SQL_INSTANCE" --project="$PROJECT_ID" \
      --host='%' --password="$SQL_PASSWORD" \
      || die "Failed to create SQL user $SQL_USER."
  fi
  log "Read-back - databases and users on $SQL_INSTANCE:"
  gcloud sql databases list --instance="$SQL_INSTANCE" --project="$PROJECT_ID" --format='value(name)' 2>/dev/null | sed 's/^/  database: /' || true
  gcloud sql users list --instance="$SQL_INSTANCE" --project="$PROJECT_ID" --format='value(name,host)' 2>/dev/null | sed 's/^/  user: /' || true
}

# ---------- Task 5: GKE cluster ----------
# cluster_verdict: MATCH | NODES:<n> | MISMATCH:<fields> | ABSENT | PARSE_ERROR
# Checker attributes: network, subnetwork, node machine type, node count.
cluster_verdict() {
  local json rc
  json="$(gcloud container clusters describe "$CLUSTER_NAME" --location="$ZONE" --project="$PROJECT_ID" --format=json 2>/tmp/gsp321-cluster.err)"; rc=$?
  if [[ "$rc" != "0" ]]; then
    if grep -qi 'not found\|404' /tmp/gsp321-cluster.err 2>/dev/null; then echo "ABSENT"; else echo "PARSE_ERROR"; fi
    return 0
  fi
  printf '%s' "$json" | DEV_VPC="$DEV_VPC" DEV_WP_SUBNET="$DEV_WP_SUBNET" MT="$CLUSTER_MACHINE_TYPE" NODES="$CLUSTER_NODES" python3 -c '
import json, os, sys
try:
    c = json.load(sys.stdin)
except Exception:
    print("PARSE_ERROR"); sys.exit(0)
def base(u): return (u or "").rstrip("/").split("/")[-1]
bad = []
if base(c.get("network")) != os.environ["DEV_VPC"]: bad.append("network=" + (base(c.get("network")) or "?"))
if base(c.get("subnetwork")) != os.environ["DEV_WP_SUBNET"]: bad.append("subnetwork=" + (base(c.get("subnetwork")) or "?"))
pools = c.get("nodePools") or []
mt = ((pools[0].get("config") or {}).get("machineType") if pools else "") or ""
if mt != os.environ["MT"]: bad.append("machineType=" + (mt or "?"))
nodes = c.get("currentNodeCount")
if nodes is None and pools: nodes = pools[0].get("initialNodeCount")
if bad: print("MISMATCH:" + ",".join(bad))
elif str(nodes) != os.environ["NODES"]: print("NODES:" + str(nodes))
else: print("MATCH")
' 2>/dev/null || echo "PARSE_ERROR"
}

task5_cluster() {
  log "=== Task 5: create Kubernetes cluster ==="
  local verdict
  verdict="$(cluster_verdict)"
  case "$verdict" in
    MATCH|NODES:*)
      log "Cluster $CLUSTER_NAME already exists with the lab shape - skipping create."
      ;;
    ABSENT)
      local -a args=(--project="$PROJECT_ID" --zone="$ZONE" --network="$DEV_VPC"
        --subnetwork="$DEV_WP_SUBNET" --machine-type="$CLUSTER_MACHINE_TYPE"
        --num-nodes="$CLUSTER_NODES")
      if help_contains "--enable-ip-alias" container clusters create; then
        args+=(--enable-ip-alias)
        log "CLI supports --enable-ip-alias - creating a VPC-native cluster (GKE allocates secondary ranges on $DEV_WP_SUBNET)."
      fi
      log "Creating cluster $CLUSTER_NAME ($CLUSTER_NODES x $CLUSTER_MACHINE_TYPE) in $DEV_WP_SUBNET, zone $ZONE..."
      run_create_or_exists "create cluster $CLUSTER_NAME" gcloud container clusters create "$CLUSTER_NAME" "${args[@]}" \
        || die "Failed to create cluster $CLUSTER_NAME."
      ;;
    MISMATCH:*)
      die "Cluster $CLUSTER_NAME exists but differs from the lab shape (${verdict#MISMATCH:}). Network/subnet/machine type cannot be changed in place - delete the cluster in Kubernetes Engine and rerun."
      ;;
    *)
      die "Could not read cluster $CLUSTER_NAME (verdict=$verdict). Describe error: $(tail -n 2 /tmp/gsp321-cluster.err 2>/dev/null | tr '\n' ' ')"
      ;;
  esac
  poll_until "cluster $CLUSTER_NAME status" "$CLUSTER_TIMEOUT" fetch_cluster_status RUNNING -- ERROR STOPPING || {
    warn "Diagnostics:"
    gcloud container clusters describe "$CLUSTER_NAME" --location="$ZONE" --project="$PROJECT_ID" 2>/dev/null | tail -n 30 | sed 's/^/  /' || true
    die "Cluster did not reach RUNNING. See diagnostics above; rerun (resume-safe)."
  }
  verdict="$(cluster_verdict)"
  if [[ "$verdict" == NODES:* ]]; then
    warn "Cluster node count is ${verdict#NODES:}; lab needs $CLUSTER_NODES. Resizing..."
    gcloud container clusters resize "$CLUSTER_NAME" --location="$ZONE" --project="$PROJECT_ID" \
      --num-nodes="$CLUSTER_NODES" --quiet \
      || die "Cluster resize to $CLUSTER_NODES nodes failed."
    poll_until "cluster $CLUSTER_NAME status" "$CLUSTER_TIMEOUT" fetch_cluster_status RUNNING -- ERROR STOPPING \
      || die "Cluster did not return to RUNNING after resize."
    verdict="$(cluster_verdict)"
  fi
  [[ "$verdict" == "MATCH" ]] || die "Read-back: cluster verdict is $verdict, not MATCH. The Task 5 checker would fail - fix the cluster and rerun."
  log "Read-back verified: cluster $CLUSTER_NAME on $DEV_VPC/$DEV_WP_SUBNET, $CLUSTER_NODES x $CLUSTER_MACHINE_TYPE."
  gcloud container clusters get-credentials "$CLUSTER_NAME" --location="$ZONE" --project="$PROJECT_ID" \
    || die "Could not get cluster credentials."
  # Node readiness gate (lean 300 s): Task 6 applies land on NotReady nodes
  # only after long Pending waits that look like script hangs.
  local start now ready
  start="$(date +%s)"
  while :; do
    ready="$(kubectl get nodes -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>/dev/null | grep -c '^True$' || true)"
    now="$(date +%s)"
    log "Nodes Ready: $ready/$CLUSTER_NODES (elapsed $((now-start))s / 300s)"
    [[ "$ready" -ge "$CLUSTER_NODES" ]] && break
    if [[ $((now-start)) -ge 300 ]]; then
      kubectl get nodes -o wide 2>/dev/null | sed 's/^/  /' || true
      die "Cluster nodes did not become Ready in 300 s. See node state above; rerun (resume-safe)."
    fi
    sleep "$POLL_INTERVAL"
  done
}

# patch_wp_env <file>: canonicalises username/password lines. Handles the
# original placeholders, an already-patched file (idempotent), and quoted
# values; refuses block-scalar values it cannot rewrite safely instead of
# orphaning multi-line content (env-file patching lesson, GSP338).
patch_wp_env() {
  local file="$1"
  if grep -Eq "^[[:space:]]*(username|password):[[:space:]]*[|>]" "$file"; then
    warn "wp-env.yaml uses a block scalar for username/password - refusing to rewrite it blindly."
    return 1
  fi
  if command -v python3 >/dev/null 2>&1; then
    WP_USER="$SQL_USER" WP_PASS="$SQL_PASSWORD" python3 - "$file" <<'PYEOF'
import os, re, sys
path = sys.argv[1]
text = open(path).read()
user = os.environ["WP_USER"]; pw = os.environ["WP_PASS"]
text = text.replace("YOUR_USERNAME", user).replace("YOUR_PASSWORD", pw)
text, n1 = re.subn(r"(?m)^(\s*username:\s*).*$", r"\g<1>" + user, text)
text, n2 = re.subn(r"(?m)^(\s*password:\s*).*$", r"\g<1>" + pw, text)
if n1 == 0 or n2 == 0:
    print("username/password lines not found (n1=%d n2=%d)" % (n1, n2), file=sys.stderr)
    sys.exit(1)
open(path, "w").write(text)
print("patched wp-env.yaml: username set, password set (value not printed)")
PYEOF
  else
    warn "python3 not found - patching wp-env.yaml with sed (validation gates still apply)."
    sed -i "s/YOUR_USERNAME/$SQL_USER/g; s/YOUR_PASSWORD/$SQL_PASSWORD/g" "$file"
    sed -i "s/^\( *username:\).*/\1 $SQL_USER/; s/^\( *password:\).*/\1 $SQL_PASSWORD/" "$file"
  fi
}

# derive_k8s_names: read deployment/service/PVC names + pod label selector
# from the downloaded YAML (first metadata.name per kind), falling back to
# the lab's wordpress defaults. Prints what it derived.
derive_k8s_names() {
  local dep svc pvc lbl
  dep="$(awk '/^kind: Deployment/{k=1} k&&/^  name:/{print $2; exit}' "$WORKDIR/wp-deployment.yaml" 2>/dev/null)"
  svc="$(awk '/^kind: Service/{k=1} k&&/^  name:/{print $2; exit}' "$WORKDIR/wp-service.yaml" 2>/dev/null)"
  pvc="$(awk '/^kind: PersistentVolumeClaim/{k=1} k&&/^  name:/{print $2; exit}' "$WORKDIR/wp-env.yaml" 2>/dev/null)"
  lbl="$(grep -m1 -E '^[[:space:]]+app:' "$WORKDIR/wp-deployment.yaml" 2>/dev/null | sed 's/.*app:[[:space:]]*//' | tr -d '"')"
  [[ -n "$dep" ]] && DEPLOYMENT_NAME="$dep"
  [[ -n "$svc" ]] && SERVICE_NAME="$svc"
  [[ -n "$pvc" ]] && PVC_NAME="$pvc"
  [[ -n "$lbl" ]] && APP_LABEL="app=$lbl"
  log "Derived from supplied YAML: deployment=$DEPLOYMENT_NAME service=$SERVICE_NAME pvc=$PVC_NAME selector=$APP_LABEL"
}

# ---------- Task 6: prepare the cluster ----------
task6_prepare() {
  log "=== Task 6: prepare the Kubernetes cluster ==="
  WORKDIR="$HOME/gsp321-wp-k8s"
  mkdir -p "$WORKDIR"
  log "Working directory: $WORKDIR"
  if [[ -f "$WORKDIR/wp-env.yaml" && -f "$WORKDIR/wp-deployment.yaml" && -f "$WORKDIR/wp-service.yaml" ]]; then
    log "WordPress files already downloaded - skipping copy."
  else
    log "Copying files from $WP_BUCKET ..."
    if command -v gsutil >/dev/null 2>&1; then
      gsutil -m cp -r "$WP_BUCKET/*" "$WORKDIR/" || die "gsutil copy from $WP_BUCKET failed."
    else
      warn "gsutil missing - using gcloud storage cp route."
      gcloud storage cp -r "$WP_BUCKET/*" "$WORKDIR/" || die "gcloud storage copy from $WP_BUCKET failed."
    fi
  fi
  local f
  for f in wp-env.yaml wp-deployment.yaml wp-service.yaml; do
    [[ -f "$WORKDIR/$f" ]] || die "Expected file $f not found in $WORKDIR after copying $WP_BUCKET. Files present: $(ls "$WORKDIR" 2>/dev/null | tr '\n' ' ')"
  done
  log "Supplied wp-env.yaml (before patching secrets):"
  sed 's/^/  /' "$WORKDIR/wp-env.yaml"

  log "Setting username=$SQL_USER and the lab password in wp-env.yaml..."
  patch_wp_env "$WORKDIR/wp-env.yaml" || die "Failed to patch wp-env.yaml."
  # Validate on EVERY path (incl. already-patched reruns): marker presence
  # never proves the file is right - a half-patched file must not apply.
  if grep -q "YOUR_" "$WORKDIR/wp-env.yaml"; then
    die "wp-env.yaml still contains a YOUR_ placeholder after patching. Inspect $WORKDIR/wp-env.yaml."
  fi
  grep -Eq "^[[:space:]]*username:[[:space:]]*\"?$SQL_USER\"?[[:space:]]*$" "$WORKDIR/wp-env.yaml" \
    || die "wp-env.yaml username line is not exactly '$SQL_USER' after patching. Inspect $WORKDIR/wp-env.yaml."
  grep -Eq "^[[:space:]]*password:[[:space:]]*\"?$SQL_PASSWORD\"?[[:space:]]*$" "$WORKDIR/wp-env.yaml" \
    || die "wp-env.yaml password line does not hold the lab password after patching. Inspect $WORKDIR/wp-env.yaml."
  grep -n "username:" "$WORKDIR/wp-env.yaml" | sed 's/^/  read-back: /' || true
  log "wp-env.yaml validated: username/password lines exact, no YOUR_ placeholders."

  # Derive resource names from the supplied files instead of assuming them.
  derive_k8s_names
  log "Applying wp-env.yaml (secrets + volume)..."
  kubectl apply -f "$WORKDIR/wp-env.yaml" || die "kubectl apply wp-env.yaml failed."
  log "Read-back - secrets and PVC:"
  kubectl get secrets 2>/dev/null | sed 's/^/  /' || true
  kubectl get pvc 2>/dev/null | sed 's/^/  /' || true
  local pvc_status
  pvc_status="$(kubectl get pvc "$PVC_NAME" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
  if [[ "$pvc_status" == "Bound" ]]; then
    log "PVC $PVC_NAME is Bound."
  else
    warn "PVC $PVC_NAME is '${pvc_status:-unknown}' (WaitForFirstConsumer classes bind once the WordPress pod starts in Task 7; the Task 7 rollout gate catches a PVC that never binds)."
  fi

  if kubectl get secret cloudsql-instance-credentials >/dev/null 2>&1; then
    log "Secret cloudsql-instance-credentials already exists - skipping key creation."
  else
    local sa_email="$SA_NAME@$PROJECT_ID.iam.gserviceaccount.com"
    gcloud iam service-accounts describe "$sa_email" --project="$PROJECT_ID" >/dev/null 2>&1 \
      || die "Service account $sa_email not found. The lab pre-creates it - check the project."
    log "Creating a key for $sa_email and storing it as secret cloudsql-instance-credentials..."
    gcloud iam service-accounts keys create "$WORKDIR/key.json" --iam-account="$sa_email" --project="$PROJECT_ID" \
      || die "Failed to create the service account key."
    chmod 600 "$WORKDIR/key.json" 2>/dev/null || true
    local secret_yaml="$WORKDIR/.secret.yaml"
    if ! kubectl create secret generic cloudsql-instance-credentials --from-file="key.json=$WORKDIR/key.json" \
        --dry-run=client -o yaml > "$secret_yaml" 2>/tmp/gsp321-secret.err; then
      rm -f "$WORKDIR/key.json" "$secret_yaml"
      die "Failed to render secret cloudsql-instance-credentials: $(tail -n 2 /tmp/gsp321-secret.err 2>/dev/null | tr '\n' ' ')"
    fi
    kubectl apply -f "$secret_yaml" || { rm -f "$WORKDIR/key.json" "$secret_yaml"; die "Failed to create secret cloudsql-instance-credentials."; }
    rm -f "$WORKDIR/key.json" "$secret_yaml"
    log "Local key.json deleted after storing it in the cluster secret."
  fi
  # describe prints key names + sizes only; jsonpath {.data} would print the
  # base64 service-account key into the terminal log.
  kubectl describe secret cloudsql-instance-credentials 2>/dev/null | sed 's/^/  read-back secret: /' \
    || die "Read-back: secret cloudsql-instance-credentials not found after creation."
  # SIGPIPE-safe (sweep 2026-12-16): capture first; 'kubectl | grep -q .' under pipefail can false-negative.
  local key_present; key_present="$(kubectl get secret cloudsql-instance-credentials -o jsonpath='{.data.key\.json}' 2>/dev/null)" || true
  [ -n "$key_present" ] \
    || die "Read-back: secret cloudsql-instance-credentials has no key.json entry."
  log "Read-back verified: secret cloudsql-instance-credentials holds key.json (content not printed)."
}

# ---------- Task 7: WordPress deployment ----------
task7_wordpress() {
  log "=== Task 7: create a WordPress deployment ==="
  [[ -n "$CONNECTION_NAME" ]] || CONNECTION_NAME="$(gcloud sql instances describe "$SQL_INSTANCE" --project="$PROJECT_ID" --format='value(connectionName)' 2>/dev/null || true)"
  [[ -n "$CONNECTION_NAME" ]] || die "Could not read the Cloud SQL connection name for $SQL_INSTANCE."
  # Canonicalise the connection name: replace the placeholder AND any stale
  # connection name from an earlier run (project:region:griffin-dev-db
  # shape), then validate on every path.
  log "Setting the SQL connection name to $CONNECTION_NAME in wp-deployment.yaml..."
  CONNECTION_NAME="$CONNECTION_NAME" python3 - "$WORKDIR/wp-deployment.yaml" <<'PYEOF' || die "Failed to patch wp-deployment.yaml."
import os, re, sys
path = sys.argv[1]
conn = os.environ["CONNECTION_NAME"]
text = open(path).read()
text = text.replace("YOUR_SQL_INSTANCE", conn)
text, n = re.subn(r"[a-z][a-z0-9-]*:[a-z0-9-]+:griffin-dev-db", conn, text)
open(path, "w").write(text)
print("connection name canonicalised (%d stale occurrence(s) replaced)" % n)
PYEOF
  if grep -q "YOUR_" "$WORKDIR/wp-deployment.yaml"; then
    die "wp-deployment.yaml still contains a YOUR_ placeholder: $(grep -o 'YOUR_[A-Z_]*' "$WORKDIR/wp-deployment.yaml" | sort -u | tr '\n' ' ')"
  fi
  grep -qF "$CONNECTION_NAME" "$WORKDIR/wp-deployment.yaml" \
    || die "wp-deployment.yaml does not contain the connection name $CONNECTION_NAME after patching."
  grep -n "instances=" "$WORKDIR/wp-deployment.yaml" | sed 's/^/  read-back: /' || grep -nF "$CONNECTION_NAME" "$WORKDIR/wp-deployment.yaml" | sed 's/^/  read-back: /' || true

  log "Applying wp-deployment.yaml and wp-service.yaml..."
  kubectl apply -f "$WORKDIR/wp-deployment.yaml" || die "kubectl apply wp-deployment.yaml failed."
  kubectl apply -f "$WORKDIR/wp-service.yaml" || die "kubectl apply wp-service.yaml failed."

  log "Waiting for the $DEPLOYMENT_NAME rollout (timeout ${ROLLOUT_TIMEOUT}s)..."
  if ! kubectl rollout status "deployment/$DEPLOYMENT_NAME" --timeout="${ROLLOUT_TIMEOUT}s"; then
    warn "Rollout did not complete in time. Diagnostics:"
    kubectl get pods -o wide 2>/dev/null | sed 's/^/  /' || true
    kubectl get pvc "$PVC_NAME" 2>/dev/null | sed 's/^/  /' || true
    kubectl describe pod -l "$APP_LABEL" 2>/dev/null | tail -n 40 | sed 's/^/  /' || true
    kubectl logs -l "$APP_LABEL" -c cloudsql-proxy --tail=20 2>/dev/null | sed 's/^/  cloudsql-proxy log: /' || true
    die "WordPress rollout failed. See diagnostics above; fix and rerun (resume-safe)."
  fi

  local start now
  start="$(date +%s)"
  LB_IP=""
  while [[ -z "$LB_IP" ]]; do
    LB_IP="$(fetch_lb_ip)"
    now="$(date +%s)"
    [[ -n "$LB_IP" ]] && break
    log "Waiting for the LoadBalancer IP (elapsed $((now-start))s / ${LB_TIMEOUT}s)..."
    if [[ $((now-start)) -ge "$LB_TIMEOUT" ]]; then
      kubectl get service "$SERVICE_NAME" -o yaml 2>/dev/null | sed 's/^/  /' || true
      die "LoadBalancer IP was not assigned in time. See the service state above; rerun (resume-safe)."
    fi
    sleep "$POLL_INTERVAL"
  done
  log "WordPress LoadBalancer IP: $LB_IP"
  poll_wordpress_http "$LB_IP" \
    || die "WordPress site is not serving yet. See diagnostics above; rerun (resume-safe)."
  log "Visit http://$LB_IP/ - you should see the WordPress installer. The dev team completes the install; do not install it yourself."
}

# ---------- Task 8: uptime check ----------
# uptime_verdict <host>: EXISTS | ABSENT | PARSE_ERROR - parses the list
# JSON (monitoredResource.labels.host), never greps raw spacing variants.
uptime_verdict() {
  local host="$1"
  rest_request GET "https://monitoring.googleapis.com/v3/projects/$PROJECT_ID/uptimeCheckConfigs"
  if [[ ! "$REST_CODE" =~ ^2[0-9][0-9]$ ]]; then
    warn "Uptime list failed: HTTP $REST_CODE - $(printf '%s' "$REST_BODY" | head -c 200)"
    echo "PARSE_ERROR"; return 0
  fi
  printf '%s' "$REST_BODY" | HOST="$host" python3 -c '
import json, os, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("PARSE_ERROR"); sys.exit(0)
host = os.environ["HOST"]
for c in d.get("uptimeCheckConfigs") or []:
    labels = ((c.get("monitoredResource") or {}).get("labels") or {})
    if labels.get("host") == host:
        print("EXISTS"); sys.exit(0)
print("ABSENT")
' 2>/dev/null || echo "PARSE_ERROR"
}

task8_uptime() {
  log "=== Task 8: enable monitoring (uptime check) ==="
  [[ -n "$LB_IP" ]] || LB_IP="$(fetch_lb_ip)"
  [[ -n "$LB_IP" ]] || die "No LoadBalancer IP available for the uptime check. Finish Task 7 first."
  local verdict
  verdict="$(uptime_verdict "$LB_IP")"
  if [[ "$verdict" == "EXISTS" ]]; then
    log "An uptime check for host $LB_IP already exists - skipping create."
    return 0
  fi
  [[ "$verdict" == "ABSENT" ]] || die "Could not verify existing uptime checks (verdict=$verdict). Refusing to create a possible duplicate blindly - check Monitoring > Uptime checks and rerun."
  local created=0
  if have_subcommand monitoring uptime create; then
    # Reference syntax: positional DISPLAY_NAME + --resource-type +
    # --resource-labels (monitoring uptime create reference). The old
    # `create http <id>` form passes "http" as the display name and dies
    # on the extra positional.
    log "Trying the CLI route: gcloud monitoring uptime create \"$UPTIME_DISPLAY_NAME\" --resource-type=uptime-url ..."
    if gcloud monitoring uptime create "$UPTIME_DISPLAY_NAME" --project="$PROJECT_ID" \
        --resource-type=uptime-url --resource-labels="host=$LB_IP,project_id=$PROJECT_ID" \
        --protocol=http --path="/" --port=80 2>/tmp/gsp321-uptime.log; then
      created=1
      log "Uptime check created via the CLI."
    else
      warn "CLI uptime create failed - falling back to the Monitoring REST API. CLI error:"
      tail -n 5 /tmp/gsp321-uptime.log | sed 's/^/  /' || true
    fi
  else
    warn "gcloud monitoring uptime create not available - using the Monitoring REST API route."
  fi
  if [[ "$created" != "1" ]]; then
    log "Creating the uptime check via REST: POST monitoring.googleapis.com/v3/projects/$PROJECT_ID/uptimeCheckConfigs (host $LB_IP, path /)..."
    local payload
    payload="$(DISPLAY_NAME="$UPTIME_DISPLAY_NAME" HOST="$LB_IP" PROJECT_ID="$PROJECT_ID" python3 -c '
import json, os
print(json.dumps({
  "displayName": os.environ["DISPLAY_NAME"],
  "monitoredResource": {"type": "uptime_url", "labels": {"host": os.environ["HOST"], "project_id": os.environ["PROJECT_ID"]}},
  "httpCheck": {"path": "/", "port": 80},
  "period": "60s", "timeout": "10s",
}))')" || die "Could not build the uptime-check payload."
    printf '%s' "$payload" | python3 -m json.tool >/dev/null || die "Uptime-check payload is not valid JSON."
    rest_request POST "https://monitoring.googleapis.com/v3/projects/$PROJECT_ID/uptimeCheckConfigs" "$payload"
    if rest_ok "REST create uptime check" && printf '%s' "$REST_BODY" | grep -q '"name"[[:space:]]*:[[:space:]]*"projects/'; then
      created=1
      log "Uptime check created via REST."
    else
      warn "REST uptime create did not confirm a created resource name."
    fi
  fi
  if [[ "$created" != "1" ]]; then
    warn "Automatic uptime check creation failed. Manual step (the script pauses here):"
    warn "  1. Open Monitoring > Uptime checks > Create uptime check"
    warn "  2. Protocol HTTP, Resource type URL, Hostname $LB_IP, Path /, Title: $UPTIME_DISPLAY_NAME"
    warn "  3. Create it, then come back here."
    if ! read -r -p "Press Enter after creating the uptime check in the Console (or Ctrl+C to stop): " _; then
      die "Input closed (EOF) at the manual uptime-check pause. Create the check in Monitoring > Uptime checks and rerun (resume-safe)."
    fi
  fi
  # Hard read-back gate with a short propagation poll.
  local start now
  start="$(date +%s)"
  while :; do
    verdict="$(uptime_verdict "$LB_IP")"
    now="$(date +%s)"
    log "Uptime read-back for $LB_IP: $verdict (elapsed $((now-start))s / 120s)"
    [[ "$verdict" == "EXISTS" ]] && break
    [[ $((now-start)) -lt 120 ]] || die "No uptime check for $LB_IP after creation. Create it in Monitoring > Uptime checks (host $LB_IP, path /) and rerun."
    sleep 10
  done
  log "Read-back verified: uptime check for $LB_IP exists."
}

# ---------- Task 9: additional engineer ----------
task9_engineer() {
  log "=== Task 9: provide access for an additional engineer ==="
  local current_account policy candidates candidate_count engineer=""
  current_account="$(gcloud config get-value account 2>/dev/null || true)"
  log "Current lab account: ${current_account:-unknown}"
  policy="$(gcloud projects get-iam-policy "$PROJECT_ID" --format=json 2>/dev/null || true)"
  [[ -n "$policy" ]] || die "Could not read the project IAM policy."
  candidates="$(printf '%s' "$policy" | CURRENT_ACCOUNT="$current_account" python3 -c '
import json, os, sys
cur = os.environ.get("CURRENT_ACCOUNT", "")
try:
    p = json.load(sys.stdin)
except Exception:
    print("PARSE_ERROR"); sys.exit(0)
users = []
for b in p.get("bindings", []):
    for m in b.get("members", []):
        if m.startswith("user:"):
            email = m[5:]
            if email != cur and email not in users:
                users.append(email)
for u in users:
    print(u)
' 2>/dev/null)"
  [[ "$candidates" != "PARSE_ERROR" ]] || die "Project IAM policy did not parse - refusing to guess the additional engineer."
  candidate_count="$(printf '%s\n' "$candidates" | grep -c . || true)"
  if [[ "$candidate_count" == "1" ]]; then
    engineer="$(printf '%s\n' "$candidates" | head -n 1)"
    log "Auto-detected the additional engineer (the other lab user): $engineer"
  elif [[ "$candidate_count" -gt 1 ]]; then
    warn "Several other user accounts are on the project:"
    printf '%s\n' "$candidates" | sed 's/^/  candidate: /'
    local tries=0
    while [[ -z "$engineer" && "$tries" -lt 3 ]]; do
      if ! read -r -p "Type the additional engineer's email (the second lab user, from the list above): " engineer; then
        die "Input closed (EOF) while choosing the additional engineer."
      fi
      printf '%s\n' "$candidates" | grep -qx "$engineer" || { warn "'$engineer' is not in the candidate list."; engineer=""; }
      tries=$((tries+1))
    done
  else
    warn "No other user account found in the IAM policy yet."
    prompt_required engineer "Copy the second lab user email from your lab panel (Username 2): " '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' "email address"
  fi
  [[ -n "$engineer" ]] || die "No additional engineer email identified. Rerun and copy Username 2 from your lab panel."

  if engineer_has_role "$policy" "$engineer"; then
    log "$engineer already has an unconditional $ENGINEER_ROLE binding - skipping grant."
  else
    grant_engineer_role "$engineer"
  fi
  # Hard read-back gate with propagation poll + one corrective re-grant.
  local start now regranted=0
  start="$(date +%s)"
  while :; do
    policy="$(gcloud projects get-iam-policy "$PROJECT_ID" --format=json 2>/dev/null || true)"
    now="$(date +%s)"
    if [[ -n "$policy" ]] && engineer_has_role "$policy" "$engineer"; then
      log "Read-back verified: $engineer holds $ENGINEER_ROLE (elapsed $((now-start))s)."
      break
    fi
    log "Waiting for the $ENGINEER_ROLE binding to read back for $engineer (elapsed $((now-start))s / 180s)..."
    if [[ $((now-start)) -ge 60 && "$regranted" == "0" ]]; then
      warn "Binding not visible after 60 s - re-granting once (corrective pass)..."
      grant_engineer_role "$engineer"
      regranted=1
    fi
    [[ $((now-start)) -lt 180 ]] || die "Read-back: $engineer does not hold $ENGINEER_ROLE after grant + re-grant. Grant it in IAM & Admin > IAM and rerun."
    sleep 10
  done
}

# engineer_has_role <policy-json> <email>: unconditional binding only - a
# conditional monitoring.editor binding does not satisfy the lab check.
engineer_has_role() {
  printf '%s' "$1" | ENGINEER="$2" ROLE="$ENGINEER_ROLE" python3 -c '
import json, os, sys
eng = "user:" + os.environ["ENGINEER"]
try:
    p = json.load(sys.stdin)
except Exception:
    sys.exit(1)
for b in p.get("bindings", []):
    if b.get("role") == os.environ["ROLE"] and eng in b.get("members", []) and not b.get("condition"):
        sys.exit(0)
sys.exit(1)
' 2>/dev/null
}

grant_engineer_role() { # grant_engineer_role <email>
  local engineer="$1" out rc
  log "Granting $ENGINEER_ROLE to $engineer (with --condition=None, as the lab note requires)..."
  out="$(gcloud projects add-iam-policy-binding "$PROJECT_ID" \
    --member="user:$engineer" --role="$ENGINEER_ROLE" --condition=None 2>&1)"; rc=$?
  if [[ "$rc" == "0" ]]; then
    return 0
  fi
  if printf '%s' "$out" | grep -qi 'unrecognized arguments.*condition\|--condition'; then
    warn "This gcloud build rejected --condition=None - retrying flag-less. Original error: $(printf '%s' "$out" | tail -n 2 | tr '\n' ' ')"
    gcloud projects add-iam-policy-binding "$PROJECT_ID" \
      --member="user:$engineer" --role="$ENGINEER_ROLE" \
      || die "Failed to grant $ENGINEER_ROLE to $engineer (flag-less retry also failed)."
    return 0
  fi
  warn "Grant failed (rc=$rc): $(printf '%s' "$out" | tail -n 3 | tr '\n' ' ')"
  die "Failed to grant $ENGINEER_ROLE to $engineer."
}

main() {
  log "Starting GSP321 solution ($MARKER)"
  command -v gcloud >/dev/null 2>&1 || die "gcloud not found. Run this in Cloud Shell."
  command -v curl >/dev/null 2>&1 || die "curl not found. Run this in Cloud Shell."
  command -v python3 >/dev/null 2>&1 || die "python3 not found - this script parses JSON verdicts with it. Run in Cloud Shell."

  detect_project
  check_api compute.googleapis.com
  check_api container.googleapis.com
  check_api sqladmin.googleapis.com
  check_api monitoring.googleapis.com
  verify_cli_surface
  detect_region_zone

  task1_dev_vpc
  task2_prod_vpc
  task3_bastion
  task4_sql
  task5_cluster
  task6_prepare
  task7_wordpress
  task8_uptime
  task9_engineer

  log "=== All tasks configured and verified ==="
  log "WordPress site: http://$LB_IP/ (installer page - the dev team finishes the install)"
  log "Now click 'Check my progress' for Tasks 1-9 in the lab panel."
  log "Rerunning ./gsp321.sh is resume-safe: finished resources are verified and skipped."
}

if [[ "${GSP321_LIB_ONLY:-}" != "1" ]]; then
  main "$@"
fi
