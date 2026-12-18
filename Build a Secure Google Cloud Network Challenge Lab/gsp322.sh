#!/bin/bash
# GSP322 - Build a Secure Google Cloud Network: Challenge Lab
# Course: Build a Secure Google Cloud Network (course_templates/654)
# Lab page: https://www.skills.google/focuses/12068
#           (Manual Last Updated November 7, 2026; Lab Last Tested November 7, 2026)
# Version marker: fix5-2026-12-18
#
# Task 1: remove the overly permissive firewall rules on acme-vpc
# Task 2: start the bastion host instance (it must have no public IP)
# Task 3: firewall rule allowing SSH (tcp/22) from the IAP service
#         (35.235.240.0/20), enabled on bastion via the Task 3 network tag
# Task 4: firewall rule allowing HTTP (tcp/80) from any address, enabled on
#         juice-shop via the Task 4 network tag
# Task 5: firewall rule allowing SSH (tcp/22) from the acme-mgmt-subnet
#         network address, enabled on juice-shop via the Task 5 network tag
# Task 6: SSH to bastion via IAP, then SSH from bastion to juice-shop
#
# The three network tags are randomised per lab instance (they are printed in
# the Task 3/4/5 text of your lab panel and cannot be detected from the
# environment), so the script prompts for them with read -p unless you export
# IAP_NET_TAG / HTTP_NET_TAG / INT_NET_TAG first. Everything else is detected
# at run time: Project ID from gcloud config, instance zones from the
# instance list, and the acme-mgmt-subnet CIDR from the subnet list.
# Reruns are resume-safe: existing correct rules/tags are verified and
# skipped, mismatched rules are updated in place, nothing healthy is deleted.

MARKER="fix5-2026-12-18"
set -uo pipefail
echo "=== GSP322 script marker: $MARKER ==="
echo "ALIGN-ON-LAB-OPEN: rule names ssh-ingress/http-ingress/internal-ssh-ingress and priority 1000 come from the lab text this solution was built against; if your panel names different rules, stop and align before running."
echo "ALIGN-ON-LAB-OPEN: Task 1 deletes every INGRESS rule on acme-vpc that allows tcp/22 (incl. port ranges covering 22) or all protocols from 0.0.0.0/0 or ::/0, except this script's own three rules. If your Task 1 text names specific rules only, compare the printed list before the deletes run."

# ---------- fixed values from the current lab text ----------
VPC_NAME="acme-vpc"
MGMT_SUBNET_NAME="acme-mgmt-subnet"
BASTION_NAME="bastion"
JUICE_NAME="juice-shop"
IAP_SOURCE_RANGE="35.235.240.0/20"
FW_SSH_IAP="ssh-ingress"
FW_HTTP="http-ingress"
FW_SSH_INTERNAL="internal-ssh-ingress"

# ---------- poll tuning (overridable for tests) ----------
POLL_INTERVAL="${POLL_INTERVAL:-15}"
RUNNING_TIMEOUT="${RUNNING_TIMEOUT:-300}"
HTTP_TIMEOUT="${HTTP_TIMEOUT:-300}"
SSH_TIMEOUT="${SSH_TIMEOUT:-300}"

PROJECT_ID=""
BASTION_ZONE=""
JUICE_ZONE=""
MGMT_SUBNET_CIDR=""
MGMT_SUBNET_REGION=""
IAP_TAG=""
HTTP_TAG=""
INT_TAG=""
LAST_HTTP_CODE="000"
LAST_HTTP_BODY=""
LAST_HTTP_EFFECTIVE=""
LAST_SSH_OUTPUT=""
REST_CODE="000"
REST_BODY=""
FETCH_ERR=""
HTTP_VERIFIED=0

# Per-run temp dir: fixed "$RUN_TMPDIR"/* paths can carry stale state from a
# previous lab project/run; every scratch file below lives under $RUN_TMPDIR.
RUN_TMPDIR="$(mktemp -d "${TMPDIR:-/tmp}/gsp322-run.XXXXXX")" || { echo "mktemp failed" >&2; exit 1; }
trap 'rm -rf "$RUN_TMPDIR"' EXIT

log()  { echo "[gsp322 $MARKER] $*"; }
warn() { echo "[gsp322 $MARKER] WARNING: $*" >&2; }
die()  { echo "[gsp322 $MARKER] ERROR: $*" >&2; exit 1; }

# ---------- CLI capability checks + REST fallback ----------
have_compute_subcommand() { # have_compute_subcommand <words...>
  gcloud compute "$@" --help >/dev/null 2>&1
}

# Plain-call REST helper: sets REST_CODE/REST_BODY globals in the CURRENT
# shell (never call inside $(...) - subshell globals die under set -u).
# curl exits 0 on HTTP 400, so the status code and error body are checked
# explicitly; a discarded body turns a rejected create into phantom success.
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

# rest_ok <label>: 0 when REST_CODE is 2xx and body has no error object.
rest_ok() {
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

# normalize_prompt_value <raw>: strip backticks/quotes/whitespace a panel
# copy-paste carries, so a correct value is never rejected for its wrapping.
normalize_prompt_value() {
  local v="$1"
  v="${v//\`/}"; v="${v//\"/}"; v="${v//\'/}"
  v="${v#"${v%%[![:space:]]*}"}"; v="${v%"${v##*[![:space:]]}"}"
  printf '%s' "$v"
}

# prompt_required <varname> <prompt> <regex> <hint>: current-shell prompt via
# printf -v; EOF dies immediately instead of spinning on empty reads.
prompt_required() {
  local varname="$1" prompt="$2" regex="$3" hint="$4" value="" tries=0
  while [[ "$tries" -lt 3 ]]; do
    if ! read -r -p "$prompt" value; then
      die "Input closed (EOF) while waiting for: $hint. Rerun interactively, or pre-set the value in the environment."
    fi
    local raw="$value"; value="$(normalize_prompt_value "$value")"
    [[ "$value" == "$raw" ]] || log "Normalised pasted value (stripped wrapping): $value"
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
  s="${s#JOB_STATE_}"; s="${s#STATE_}"
  printf '%s' "$s"
}

verify_cli_surface() {
  local missing=0 sub
  for sub in "instances list" "instances describe" "instances start" \
             "instances add-tags" "instances add-metadata" \
             "instances delete-access-config" "instances get-serial-port-output" \
             "networks list" "networks subnets list" \
             "firewall-rules list" "firewall-rules describe" \
             "firewall-rules create" "firewall-rules delete" "ssh" "scp"; do
    # shellcheck disable=SC2086
    if have_compute_subcommand $sub; then
      log "CLI check OK: gcloud compute $sub"
    else
      warn "CLI check MISSING: gcloud compute $sub (REST fallback will be used where available)"
      missing=1
    fi
  done
  if have_compute_subcommand firewall-rules update; then
    log "CLI check OK: gcloud compute firewall-rules update (mismatched rules are updated in place)"
  else
    warn "gcloud compute firewall-rules update missing - mismatched rules will use the REST PATCH fallback"
  fi
  [[ "$missing" == "0" ]] || warn "Some gcloud compute subcommands are missing in this CLI version; continuing with fallbacks."
}

# ---------- project + API ----------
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

# ---------- runtime inventory ----------
instance_zone() { # instance_zone <name>
  local z
  z="$(gcloud compute instances list --project="$PROJECT_ID" \
    --filter="name=$1" --format='value(zone.basename())' 2>/dev/null | head -n 1)"
  if [[ -z "$z" ]]; then
    # Empty value() parse is a parser failure until JSON proves absence.
    z="$(gcloud compute instances list --project="$PROJECT_ID" --format=json 2>/dev/null \
      | INST="$1" python3 -c '
import json, os, sys
try:
    rows = json.load(sys.stdin)
    rows = rows if isinstance(rows, list) else [rows]  # list-shape guard
except Exception:
    print(""); sys.exit(0)
for r in rows:
    if r.get("name") == os.environ["INST"]:
        print((r.get("zone") or "").rstrip("/").split("/")[-1]); break
' 2>/dev/null || true)"
  fi
  printf '%s' "$z"
}

inventory() {
  log "Listing instances in $PROJECT_ID (runtime inventory before any change):"
  gcloud compute instances list --project="$PROJECT_ID" \
    --format='table(name,zone.basename(),status,networkInterfaces[0].network.basename(),networkInterfaces[0].networkIP)' 2>/dev/null \
    || die "Could not list instances. Wrong project, or Compute API not ready?"
  BASTION_ZONE="$(instance_zone "$BASTION_NAME")"
  JUICE_ZONE="$(instance_zone "$JUICE_NAME")"
  [[ -n "$BASTION_ZONE" ]] || die "Instance '$BASTION_NAME' not found. The lab pre-provisions it - check you are in the lab project ($PROJECT_ID)."
  [[ -n "$JUICE_ZONE" ]] || die "Instance '$JUICE_NAME' not found. The lab pre-provisions it - check you are in the lab project ($PROJECT_ID)."
  log "Detected: $BASTION_NAME in zone $BASTION_ZONE; $JUICE_NAME in zone $JUICE_ZONE"

  log "Listing networks:"
  # No subnetMode column: value(subnetMode) reads empty on current CLI
  # builds (real field x_gcloud_subnet_mode, GSP511 live 2026-12-17); the
  # mode is not needed here, so list names only instead of a blank column.
  gcloud compute networks list --project="$PROJECT_ID" --format='table(name)' 2>/dev/null || true
  local net_out net_rc
  net_out="$(gcloud compute networks describe "$VPC_NAME" --project="$PROJECT_ID" 2>&1)"; net_rc=$?
  if [[ "$net_rc" != "0" ]]; then
    if printf '%s' "$net_out" | grep -qi 'not found\|404'; then
      die "Network '$VPC_NAME' not found. Networks present are listed above - the lab should pre-provision $VPC_NAME."
    fi
    die "Could not describe network '$VPC_NAME' (rc=$net_rc): $(printf '%s' "$net_out" | tail -n 3 | tr '\n' ' ')"
  fi
  log "Validated pre-provisioned network: $VPC_NAME"

  # Subnet detection via one JSON list + parser: filter transforms such as
  # network.basename()= vary by CLI build, and a silently empty filtered
  # list must never read as "subnet missing" (parser failure != absence).
  log "Listing subnets of $VPC_NAME:"
  local subnets_json subnets_rc
  subnets_json="$(gcloud compute networks subnets list --project="$PROJECT_ID" --format=json 2>"$RUN_TMPDIR"/subnets.err)"; subnets_rc=$?
  if [[ "$subnets_rc" != "0" || -z "$subnets_json" ]]; then
    warn "Subnet list failed (rc=$subnets_rc): $(tail -n 3 "$RUN_TMPDIR"/subnets.err 2>/dev/null | tr '\n' ' ')"
    die "Could not list subnets. Check the Compute API/project, then rerun."
  fi
  local subnet_rows
  subnet_rows="$(printf '%s' "$subnets_json" | VPC="$VPC_NAME" python3 -c '
import json, os, sys
try:
    subs = json.load(sys.stdin)
    subs = subs if isinstance(subs, list) else [subs]  # list-shape guard
except Exception as e:
    print("PARSE_ERROR", e); sys.exit(2)
vpc = os.environ["VPC"]
for s in subs:
    net = (s.get("network") or "").rstrip("/").split("/")[-1]
    if net != vpc:
        continue
    region = (s.get("region") or "").rstrip("/").split("/")[-1]
    print("|".join([s.get("name",""), region, s.get("ipCidrRange","")]))
' 2>/dev/null)" || die "Subnet list JSON did not parse - refusing to guess the management subnet."
  printf '%s\n' "$subnet_rows" | sed 's/^/  subnet: /'
  local row
  row="$(printf '%s\n' "$subnet_rows" | awk -F'|' -v n="$MGMT_SUBNET_NAME" '$1==n{print; exit}')"
  if [[ -z "$row" ]]; then
    local count chosen=""
    count="$(printf '%s\n' "$subnet_rows" | grep -c . || true)"
    if [[ "$count" == "1" ]]; then
      row="$(printf '%s\n' "$subnet_rows" | head -n 1)"
      warn "Subnet acme-mgmt-subnet not found; using the only subnet on $VPC_NAME: ${row%%|*}"
    elif [[ "$count" -gt 1 ]]; then
      warn "Subnet acme-mgmt-subnet not found and $VPC_NAME has several subnets (listed above)."
      local tries=0
      while [[ -z "$chosen" && "$tries" -lt 3 ]]; do
        if ! read -r -p "Type the management subnet name (the one the bastion is in, from the list above): " chosen; then
          die "Input closed (EOF) while choosing the management subnet."
        fi
        chosen="$(normalize_prompt_value "$chosen")"
        row="$(printf '%s\n' "$subnet_rows" | awk -F'|' -v n="$chosen" '$1==n{print; exit}')"
        [[ -n "$row" ]] || { warn "'$chosen' is not in the subnet list."; chosen=""; }
        tries=$((tries+1))
      done
      [[ -n "$chosen" ]] || die "No valid management subnet chosen."
    else
      die "No subnets found on $VPC_NAME. The lab should pre-provision $MGMT_SUBNET_NAME."
    fi
  fi
  MGMT_SUBNET_NAME="${row%%|*}"
  MGMT_SUBNET_REGION="$(printf '%s' "$row" | awk -F'|' '{print $2}')"
  MGMT_SUBNET_CIDR="$(printf '%s' "$row" | awk -F'|' '{print $3}')"
  [[ "$MGMT_SUBNET_CIDR" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]] || die "Subnet $MGMT_SUBNET_NAME has no readable IPv4 CIDR (got '$MGMT_SUBNET_CIDR')."
  log "Validated management subnet: $MGMT_SUBNET_NAME ($MGMT_SUBNET_CIDR, region $MGMT_SUBNET_REGION) - Task 5 will use this detected CIDR as the SSH source range."
}

# ---------- per-instance network tags (prompt only these) ----------
valid_tag() { [[ "$1" =~ ^[a-z][a-z0-9-]{0,62}$ ]]; }

prompt_tag() { # prompt_tag <env-value> <task-label> <varname>
  local preset="$1" label="$2" varname="$3" value="" tries=0
  if [[ -n "$preset" ]]; then
    preset="$(normalize_prompt_value "$preset")"
    valid_tag "$preset" || die "Pre-set $varname='$preset' is not a valid network tag (lowercase letters, numbers, hyphens; starts with a letter)."
    log "Using pre-set $varname from the environment: $preset"
    printf -v "$varname" '%s' "$preset"
    return 0
  fi
  while [[ -z "$value" && "$tries" -lt 3 ]]; do
    if ! read -r -p "Copy the network tag from your lab panel $label exactly (it is randomised per lab instance): " value; then
      die "Input closed (EOF) while waiting for the $label tag. Rerun interactively, or export $varname first."
    fi
    local raw_tag="$value"; value="$(normalize_prompt_value "$value")"
    [[ "$value" == "$raw_tag" ]] || log "Normalised pasted tag (stripped wrapping): $value"
    if ! valid_tag "$value"; then
      warn "That is not a valid network tag shape (e.g. allow-ssh-iap-ingress-ql-595). Copy it character for character."
      value=""
    fi
    tries=$((tries+1))
  done
  [[ -n "$value" ]] || die "No valid tag given for $label. Rerun and copy the tag from the task text, or export $varname first."
  printf -v "$varname" '%s' "$value"
}

collect_tags() {
  prompt_tag "${IAP_NET_TAG:-}" "Task 3 (SSH from IAP to bastion)" IAP_TAG
  prompt_tag "${HTTP_NET_TAG:-}" "Task 4 (HTTP to juice-shop)" HTTP_TAG
  prompt_tag "${INT_NET_TAG:-}" "Task 5 (SSH from bastion subnet to juice-shop)" INT_TAG
  if [[ "$IAP_TAG" == "$HTTP_TAG" || "$IAP_TAG" == "$INT_TAG" || "$HTTP_TAG" == "$INT_TAG" ]]; then
    die "The three tags must be different. Got IAP=$IAP_TAG HTTP=$HTTP_TAG INT=$INT_TAG - re-copy them from Tasks 3, 4 and 5."
  fi
  log "Network tags for this lab instance: IAP=$IAP_TAG HTTP=$HTTP_TAG INTERNAL=$INT_TAG"
}

# ---------- probes (overridden by the mock test) ----------
# Sets FETCH_ERR (stderr, current shell) and echoes the normalized status.
# Callers must call it plainly into a variable via $(...) only for the echo;
# FETCH_ERR is set through a temp file because $() runs in a subshell.
FETCH_ERR_FILE="$RUN_TMPDIR/fetch-err"
fetch_instance_status() { # fetch_instance_status <name> <zone>
  local out rc
  out="$(gcloud compute instances describe "$1" --zone="$2" --project="$PROJECT_ID" \
    --format='value(status)' 2>"$FETCH_ERR_FILE")"; rc=$?
  if [[ "$rc" != "0" ]]; then
    echo "FETCH_ERROR"
    return 0
  fi
  normalize_state "$out"
}

http_probe() { # http_probe <ip> ; sets LAST_HTTP_CODE / LAST_HTTP_BODY / LAST_HTTP_EFFECTIVE
  local ip="$1" out last
  out="$(curl -sS -L --max-redirs 5 -m 10 -w $'\n%{http_code} %{url_effective}' "http://$ip/" 2>/dev/null || true)"
  last="$(printf '%s' "$out" | tail -n 1)"
  LAST_HTTP_CODE="${last%% *}"
  LAST_HTTP_EFFECTIVE="${last#* }"
  LAST_HTTP_BODY="$(printf '%s' "$out" | sed '$d' | head -c 600)"
  [[ "$LAST_HTTP_CODE" =~ ^[0-9]{3}$ ]] || LAST_HTTP_CODE="000"
}

ssh_probe_bastion() { # returns 0 when SSH via IAP to bastion works
  LAST_SSH_OUTPUT="$(gcloud compute ssh "$BASTION_NAME" --zone="$BASTION_ZONE" \
    --project="$PROJECT_ID" --tunnel-through-iap --quiet \
    --command="echo BASTION_OK" 2>&1)" && printf '%s' "$LAST_SSH_OUTPUT" | grep -q BASTION_OK
}

ssh_probe_juice_via_bastion() { # returns 0 when bastion can SSH to juice-shop
  LAST_SSH_OUTPUT="$(gcloud compute ssh "$BASTION_NAME" --zone="$BASTION_ZONE" \
    --project="$PROJECT_ID" --tunnel-through-iap --quiet \
    --command="gcloud compute ssh $JUICE_NAME --internal-ip --zone=$JUICE_ZONE --quiet --command='echo JUICE_OK'" 2>&1)" \
    && printf '%s' "$LAST_SSH_OUTPUT" | grep -q JUICE_OK
}

# ---------- bounded polls with diagnostics ----------
poll_instance_running() { # poll_instance_running <name> <zone>
  local name="$1" zone="$2" start now status started=0 fetch_failures=0 last_start=-1000000
  start="$(date +%s)"
  while :; do
    status="$(fetch_instance_status "$name" "$zone")"
    now="$(date +%s)"
    log "Instance $name status: $status (elapsed $((now-start))s / ${RUNNING_TIMEOUT}s)"
    [[ "$status" == "RUNNING" ]] && return 0
    if [[ "$status" == "FETCH_ERROR" ]]; then
      FETCH_ERR="$(cat "$FETCH_ERR_FILE" 2>/dev/null || true)"
      if printf '%s' "$FETCH_ERR" | grep -qi 'unrecognized arguments\|invalid choice'; then
        warn "Describe failed with a CLI argument error - not polling blindly: $(printf '%s' "$FETCH_ERR" | tail -n 2 | tr '\n' ' ')"
        return 1
      fi
      if printf '%s' "$FETCH_ERR" | grep -qi 'not found\|404'; then
        warn "Instance $name describe says NOT FOUND - not polling a missing instance: $(printf '%s' "$FETCH_ERR" | tail -n 2 | tr '\n' ' ')"
        return 1
      fi
      fetch_failures=$((fetch_failures+1))
      [[ "$fetch_failures" == "1" ]] && warn "Describe error (will retry): $(printf '%s' "$FETCH_ERR" | tail -n 2 | tr '\n' ' ')"
      if [[ "$fetch_failures" -ge 6 ]]; then
        warn "Describe failed 6 times in a row; last error: $(printf '%s' "$FETCH_ERR" | tail -n 3 | tr '\n' ' ')"
        return 1
      fi
    else
      fetch_failures=0
    fi
    if [[ "$status" == "SUSPENDED" ]]; then
      warn "Instance $name is SUSPENDED - resume it in the Console (Compute Engine > $name > Resume), then rerun."
      return 1
    fi
    if [[ "$status" == "TERMINATED" || "$status" == "STOPPED" ]]; then
      # Throttle restarts: at most one start attempt per 120 s (the old
      # condition re-issued start on every poll once elapsed >= 120 s).
      if [[ "$started" == "0" || $((now-last_start)) -ge 120 ]]; then
        log "Instance $name is $status - starting it..."
        run_create_or_exists "start $name" gcloud compute instances start "$name" --zone="$zone" --project="$PROJECT_ID" --quiet \
          || warn "Start command for $name failed; will keep polling."
        started=1; last_start="$now"
      fi
    fi
    if [[ $((now-start)) -ge "$RUNNING_TIMEOUT" ]]; then
      warn "Timeout waiting for $name to reach RUNNING. Diagnostics:"
      gcloud compute instances describe "$name" --zone="$zone" --project="$PROJECT_ID" \
        --format='yaml(status,statusMessage,networkInterfaces[0].networkIP,networkInterfaces[0].accessConfigs)' 2>/dev/null | sed 's/^/  /' || true
      gcloud compute instances get-serial-port-output "$name" --zone="$zone" --project="$PROJECT_ID" 2>/dev/null | tail -n 20 | sed 's/^/  serial: /' || true
      return 1
    fi
    sleep "$POLL_INTERVAL"
  done
}

poll_http_juice() { # poll_http_juice <ip>
  local ip="$1" start now auth_strikes=0 nf_strikes=0 wrong_strikes=0
  start="$(date +%s)"
  while :; do
    http_probe "$ip"
    now="$(date +%s)"
    log "HTTP probe http://$ip/ -> $LAST_HTTP_CODE (final: $LAST_HTTP_EFFECTIVE) (elapsed $((now-start))s / ${HTTP_TIMEOUT}s)"
    # Content gate: a bare 200 from any default web server is not juice-shop.
    if [[ "$LAST_HTTP_CODE" == "200" ]] && printf '%s' "$LAST_HTTP_BODY" | grep -qi 'juice'; then
      log "juice-shop is serving HTTP 200 with Juice Shop content. Body starts: $(printf '%s' "$LAST_HTTP_BODY" | head -c 120)"
      return 0
    fi
    if [[ "$LAST_HTTP_CODE" == "200" ]]; then
      warn "HTTP 200 but the body carries no Juice Shop content yet - wrong service or still starting."
      wrong_strikes=$((wrong_strikes+1))
    else
      wrong_strikes=0
    fi
    # Readiness classification (sweep 2026-12-16, GSP541 class): persistent
    # 401/403 = auth layer blocks before the app; persistent 404 = a server
    # answered but juice-shop is not serving / (wrong service/port/app).
    # Neither heals by polling - diagnose and stop early.
    case "$LAST_HTTP_CODE" in
      401|403) auth_strikes=$((auth_strikes+1)) ;;
      *) auth_strikes=0 ;;
    esac
    if [[ "$LAST_HTTP_CODE" == "404" ]]; then nf_strikes=$((nf_strikes+1)); else nf_strikes=0; fi
    if [[ "$auth_strikes" -ge 3 || "$nf_strikes" -ge 3 || "$wrong_strikes" -ge 6 ]]; then
      warn "Stopping early: HTTP $LAST_HTTP_CODE persisted (auth strikes=$auth_strikes, 404 strikes=$nf_strikes, 200-without-Juice-Shop strikes=$wrong_strikes). Diagnostics:"
      warn "  body snippet: $(printf '%s' "$LAST_HTTP_BODY" | head -c 200)"
      gcloud compute instances describe "$JUICE_NAME" --zone="$JUICE_ZONE" --project="$PROJECT_ID" \
        --format='yaml(status,tags.items,networkInterfaces[0].accessConfigs[0].natIP)' 2>/dev/null | sed 's/^/  /' || true
      gcloud compute instances get-serial-port-output "$JUICE_NAME" --zone="$JUICE_ZONE" --project="$PROJECT_ID" 2>/dev/null | tail -n 20 | sed 's/^/  serial: /' || true
      return 1
    fi
    if [[ $((now-start)) -ge "$HTTP_TIMEOUT" ]]; then
      warn "Timeout waiting for juice-shop HTTP 200. Diagnostics:"
      warn "  last HTTP code: $LAST_HTTP_CODE; body snippet: $(printf '%s' "$LAST_HTTP_BODY" | head -c 200)"
      gcloud compute firewall-rules list --project="$PROJECT_ID" \
        --filter="network.basename()=$VPC_NAME" \
        --format='table(name,sourceRanges.list(),allowed[].map().firewall_rule().list(),targetTags.list())' 2>/dev/null | sed 's/^/  /' || true
      gcloud compute instances describe "$JUICE_NAME" --zone="$JUICE_ZONE" --project="$PROJECT_ID" \
        --format='yaml(status,tags.items,networkInterfaces[0].accessConfigs[0].natIP)' 2>/dev/null | sed 's/^/  /' || true
      gcloud compute instances get-serial-port-output "$JUICE_NAME" --zone="$JUICE_ZONE" --project="$PROJECT_ID" 2>/dev/null | tail -n 20 | sed 's/^/  serial: /' || true
      return 1
    fi
    sleep "$POLL_INTERVAL"
  done
}

# ssh_path_corrective: mid-poll repair - re-verify the three rules and tags
# the SSH path depends on (propagation gaps heal here instead of by waiting).
ssh_path_corrective() {
  warn "Mid-poll corrective: re-verifying firewall rules and tags the SSH path needs..."
  ensure_fw "$FW_SSH_IAP" "tcp:22" "$IAP_SOURCE_RANGE" "$IAP_TAG" "Task 3 (corrective)" || warn "Corrective Task 3 re-verify failed; polling continues."
  ensure_tag "$BASTION_NAME" "$BASTION_ZONE" "$IAP_TAG" || warn "Corrective bastion tag re-verify failed; polling continues."
  ensure_fw "$FW_SSH_INTERNAL" "tcp:22" "$MGMT_SUBNET_CIDR" "$INT_TAG" "Task 5 (corrective)" || warn "Corrective Task 5 re-verify failed; polling continues."
  ensure_tag "$JUICE_NAME" "$JUICE_ZONE" "$INT_TAG" || warn "Corrective juice-shop tag re-verify failed; polling continues."
}

poll_ssh_path() {
  local start now corrected=0
  start="$(date +%s)"
  now="$start"  # init before first elapsed log (fix5: was unbound under set -u)
  while :; do
    if ssh_probe_bastion; then
      log "SSH via IAP to bastion works (elapsed $((now-start))s)."
      if ssh_probe_juice_via_bastion; then
        log "SSH from bastion to juice-shop works. Task 6 path verified end to end."
        return 0
      fi
      warn "Bastion reachable, but bastion -> juice-shop SSH not yet working. Last output: $(printf '%s' "$LAST_SSH_OUTPUT" | tail -n 3)"
    else
      warn "SSH via IAP to bastion not yet working. Last output: $(printf '%s' "$LAST_SSH_OUTPUT" | tail -n 3)"
    fi
    now="$(date +%s)"
    if [[ $((now-start)) -ge 120 && "$corrected" == "0" ]]; then
      corrected=1
      ssh_path_corrective
      now="$(date +%s)"
    fi
    if [[ $((now-start)) -ge "$SSH_TIMEOUT" ]]; then
      warn "Timeout waiting for the SSH path. Diagnostics:"
      gcloud compute firewall-rules list --project="$PROJECT_ID" \
        --filter="network.basename()=$VPC_NAME" \
        --format='table(name,disabled,sourceRanges.list(),allowed[].map().firewall_rule().list(),targetTags.list())' 2>/dev/null | sed 's/^/  /' || true
      gcloud compute instances describe "$BASTION_NAME" --zone="$BASTION_ZONE" --project="$PROJECT_ID" \
        --format='yaml(status,tags.items,networkInterfaces[0].accessConfigs)' 2>/dev/null | sed 's/^/  bastion: /' || true
      gcloud compute instances describe "$JUICE_NAME" --zone="$JUICE_ZONE" --project="$PROJECT_ID" \
        --format='yaml(status,tags.items,networkInterfaces[0].networkIP)' 2>/dev/null | sed 's/^/  juice-shop: /' || true
      warn "Hint from the lab text: retry the IAP connection with the --troubleshoot flag, e.g. gcloud compute ssh $BASTION_NAME --zone=$BASTION_ZONE --tunnel-through-iap --troubleshoot"
      return 1
    fi
    sleep "$POLL_INTERVAL"
  done
}

# ---------- Task 1: remove overly permissive rules ----------
task1_remove_permissive() {
  log "=== Task 1: remove overly permissive firewall rules on $VPC_NAME ==="
  log "Current firewall rules on $VPC_NAME:"
  gcloud compute firewall-rules list --project="$PROJECT_ID" \
    --filter="network.basename()=$VPC_NAME" \
    --format='table(name,disabled,sourceRanges.list(),allowed[].map().firewall_rule().list(),targetTags.list())' 2>/dev/null || true

  command -v python3 >/dev/null 2>&1 || die "python3 not found - Task 1 needs a real JSON parser to tell 'no permissive rules' from 'list failed'. Run in Cloud Shell."
  local to_delete
  to_delete="$(permissive_rules)" || die "Could not compute the permissive-rule list (see error above). Refusing to report Task 1 done on a failed read."

  if [[ -z "$to_delete" ]]; then
    log "No overly permissive ingress rules found (nothing allows tcp/22 or all protocols from 0.0.0.0/0). Task 1 already satisfied - skipping deletes."
  else
    local rule
    while IFS= read -r rule; do
      [[ -n "$rule" ]] || continue
      log "Deleting overly permissive rule: $rule"
      gcloud compute firewall-rules delete "$rule" --project="$PROJECT_ID" --quiet \
        || die "Delete of $rule failed. Delete it manually in VPC network > Firewall, then rerun (resume-safe)."
    done <<< "$to_delete"
  fi
  # Hard gate: re-scan; a surviving permissive rule fails the Task 1 checker.
  local remaining
  remaining="$(permissive_rules)" || die "Post-delete re-scan failed - cannot verify Task 1."
  if [[ -n "$remaining" ]]; then
    die "Task 1 incomplete: permissive rule(s) still present: $(printf '%s' "$remaining" | tr '\n' ' '). Delete them in VPC network > Firewall and rerun."
  fi
  log "Read-back verified: no permissive ingress rules remain on $VPC_NAME."
  gcloud compute firewall-rules list --project="$PROJECT_ID" \
    --filter="network.basename()=$VPC_NAME" --format='value(name)' 2>/dev/null | sed 's/^/  rule: /' || true
}

# permissive_rules: echoes names of INGRESS rules on $VPC_NAME allowing
# tcp/22 (incl. ranges covering 22) or all protocols from 0.0.0.0/0 or ::/0,
# excluding this script's own rules. Returns nonzero on list/parse failure
# so an empty answer can never masquerade as "already satisfied".
permissive_rules() {
  local json rc
  json="$(gcloud compute firewall-rules list --project="$PROJECT_ID" --format=json 2>"$RUN_TMPDIR"/fw.err)"; rc=$?
  if [[ "$rc" != "0" ]]; then
    warn "firewall-rules list failed (rc=$rc): $(tail -n 3 "$RUN_TMPDIR"/fw.err 2>/dev/null | tr '\n' ' ')"
    return 1
  fi
  printf '%s' "$json" | VPC="$VPC_NAME" python3 -c '
import json, os, sys
try:
    rules = json.load(sys.stdin)
    rules = rules if isinstance(rules, list) else [rules]  # list-shape guard
except Exception as e:
    print("PARSE_ERROR", e, file=sys.stderr); sys.exit(2)
vpc = os.environ["VPC"]
ours = {"ssh-ingress", "http-ingress", "internal-ssh-ingress"}
def covers22(ports):
    if not ports:
        return True
    for p in ports:
        p = str(p)
        if "-" in p:
            lo, _, hi = p.partition("-")
            try:
                if int(lo) <= 22 <= int(hi):
                    return True
            except ValueError:
                pass
        elif p == "22":
            return True
    return False
for r in rules:
    name = r.get("name", "")
    if name in ours:
        continue
    net = (r.get("network") or "").rstrip("/").split("/")[-1]
    if net != vpc:
        continue
    if (r.get("direction") or "INGRESS") != "INGRESS":
        continue
    sources = r.get("sourceRanges") or []
    if "0.0.0.0/0" not in sources and "::/0" not in sources:
        continue
    for a in r.get("allowed") or []:
        proto = (a.get("IPProtocol") or "").lower()
        if proto == "all" or (proto == "tcp" and covers22(a.get("ports") or [])):
            print(name)
            break
'
}

# ---------- Task 2: start bastion, no public IP ----------
task2_start_bastion() {
  log "=== Task 2: start the bastion host (no public IP) ==="
  poll_instance_running "$BASTION_NAME" "$BASTION_ZONE" \
    || die "Bastion did not reach RUNNING. See diagnostics above, then rerun (resume-safe)."

  # Scan ALL NICs/access configs via JSON: a value([0]) probe misses a
  # public IP on a second interface, and an empty parse must not read as
  # "no public IP" (the Task 2 checker inspects exactly this attribute).
  local ac_rows
  ac_rows="$(bastion_access_configs)" || die "Could not read bastion access configs - refusing to guess its public-IP state."
  if [[ -n "$ac_rows" ]]; then
    local nic_name ac_name nat_ip
    while IFS='|' read -r nic_name ac_name nat_ip; do
      [[ -n "$ac_name" ]] || continue
      warn "Bastion has a public IP ($nat_ip) on $nic_name - the lab requires none. Removing access config '$ac_name'..."
      gcloud compute instances delete-access-config "$BASTION_NAME" --zone="$BASTION_ZONE" --project="$PROJECT_ID" \
        --access-config-name="$ac_name" --network-interface="$nic_name" --quiet \
        || die "Could not remove the bastion public IP. Remove it in Compute Engine > bastion > Edit > Network interfaces."
    done <<< "$ac_rows"
  else
    log "Bastion has no public IP - as required."
  fi
  ac_rows="$(bastion_access_configs)" || die "Post-removal read-back of bastion access configs failed."
  [[ -z "$ac_rows" ]] || die "Bastion still has access config(s): $ac_rows - remove them in Compute Engine > bastion > Edit > Network interfaces, then rerun."
  log "Read-back verified: bastion has no public IP on any interface."
  gcloud compute instances describe "$BASTION_NAME" --zone="$BASTION_ZONE" --project="$PROJECT_ID" \
    --format='value(name,status,networkInterfaces[0].networkIP)' 2>/dev/null | sed 's/^/  read-back bastion: /' || true

  poll_instance_running "$JUICE_NAME" "$JUICE_ZONE" \
    || die "juice-shop did not reach RUNNING. See diagnostics above, then rerun (resume-safe)."
}

# bastion_access_configs: echoes "nic|ac-name|natIP" per access config on
# any bastion NIC; nonzero on describe/parse failure.
bastion_access_configs() {
  local json rc
  json="$(gcloud compute instances describe "$BASTION_NAME" --zone="$BASTION_ZONE" --project="$PROJECT_ID" --format=json 2>"$RUN_TMPDIR"/bastion.err)"; rc=$?
  if [[ "$rc" != "0" ]]; then
    warn "Bastion describe failed (rc=$rc): $(tail -n 3 "$RUN_TMPDIR"/bastion.err 2>/dev/null | tr '\n' ' ')"
    return 1
  fi
  printf '%s' "$json" | python3 -c '
import json, sys
try:
    inst = json.load(sys.stdin)
    inst = inst[0] if isinstance(inst, list) and inst else ({} if isinstance(inst, list) else inst)  # list-wrapped describe guard (GSP399 fix9 lesson)
except Exception as e:
    print("PARSE_ERROR", e, file=sys.stderr); sys.exit(2)
for nic in inst.get("networkInterfaces") or []:
    for ac in nic.get("accessConfigs") or []:
        print("|".join([nic.get("name",""), ac.get("name",""), ac.get("natIP","")]))
'
}

# ---------- Tasks 3-5: firewall rules + tags ----------
# fw_verdict <name> <allow tcp:port> <source> <tag>: echoes one of
# MATCH | MUTABLE:<fields> | RECREATE:<fields> | ABSENT | PARSE_ERROR.
# The checker inspects attributes, not existence: network, direction,
# disabled, denied, exact sourceRanges, exact allowed set, target tag.
# network/direction/denied cannot be fixed by `firewall-rules update`
# (its --action does not exist; update cannot change direction/network),
# so those mismatches take the delete+recreate path.
fw_verdict() {
  local name="$1" allow="$2" source="$3" tag="$4" json rc
  json="$(gcloud compute firewall-rules describe "$name" --project="$PROJECT_ID" --format=json 2>"$RUN_TMPDIR"/fwdesc.err)"; rc=$?
  if [[ "$rc" != "0" ]]; then
    # Combined-stream existence check: some CLI builds print the not-found
    # line to stdout while stderr holds only warnings.
    if printf '%s %s' "$json" "$(cat "$RUN_TMPDIR"/fwdesc.err 2>/dev/null)" | grep -qi 'not found\|404'; then echo "ABSENT"; else echo "PARSE_ERROR"; fi
    return 0
  fi
  printf '%s' "$json" | ALLOW="$allow" SOURCE="$source" TAG="$tag" VPC="$VPC_NAME" python3 -c '
import json, os, sys
try:
    r = json.load(sys.stdin)
    r = r[0] if isinstance(r, list) and r else ({} if isinstance(r, list) else r)  # list-wrapped describe guard (GSP399 fix9 lesson)
except Exception:
    print("PARSE_ERROR"); sys.exit(0)
proto, _, port = os.environ["ALLOW"].partition(":")
source, tag, vpc = os.environ["SOURCE"], os.environ["TAG"], os.environ["VPC"]
mutable, recreate = [], []
net = (r.get("network") or "").rstrip("/").split("/")[-1]
if net != vpc: recreate.append("network=" + (net or "?"))
if (r.get("direction") or "INGRESS") != "INGRESS": recreate.append("direction")
if r.get("denied"): recreate.append("denied-present")
if r.get("disabled"): mutable.append("disabled")
if sorted(r.get("sourceRanges") or []) != [source]: mutable.append("sourceRanges")
allowed = r.get("allowed") or []
exact = len(allowed) == 1 and (allowed[0].get("IPProtocol") or "").lower() == proto and [str(p) for p in (allowed[0].get("ports") or [])] == [port]
if not exact: mutable.append("allowed")
if tag not in (r.get("targetTags") or []): mutable.append("targetTags")
if r.get("priority") not in (1000, "1000", None): mutable.append("priority")
if recreate: print("RECREATE:" + ",".join(recreate))
elif mutable: print("MUTABLE:" + ",".join(mutable))
else: print("MATCH")
' 2>/dev/null || echo "PARSE_ERROR"
}

fw_create_cli() { # fw_create_cli <name> <allow> <source> <tag>
  run_create_or_exists "create firewall $1" gcloud compute firewall-rules create "$1" --project="$PROJECT_ID" \
    --network="$VPC_NAME" --direction=INGRESS --action=ALLOW --priority=1000 \
    --rules="$2" --source-ranges="$3" --target-tags="$4"
}

fw_create_rest() { # fw_create_rest <name> <allow> <source> <tag>
  local name="$1" allow="$2" source="$3" tag="$4" payload
  payload="$(NAME="$name" ALLOW="$allow" SOURCE="$source" TAG="$tag" PROJECT_ID="$PROJECT_ID" VPC="$VPC_NAME" python3 -c '
import json, os
proto, _, port = os.environ["ALLOW"].partition(":")
print(json.dumps({
  "name": os.environ["NAME"],
  "network": "https://www.googleapis.com/compute/v1/projects/%s/global/networks/%s" % (os.environ["PROJECT_ID"], os.environ["VPC"]),
  "direction": "INGRESS", "priority": 1000,
  "allowed": [{"IPProtocol": proto, "ports": [port]}],
  "sourceRanges": [os.environ["SOURCE"]],
  "targetTags": [os.environ["TAG"]],
}))')" || return 1
  printf '%s' "$payload" | python3 -m json.tool >/dev/null || return 1
  rest_request POST "https://compute.googleapis.com/compute/v1/projects/$PROJECT_ID/global/firewalls" "$payload"
  rest_ok "REST create firewall $name"
}

ensure_fw() { # ensure_fw <name> <allow> <source> <tag> <label>
  local name="$1" allow="$2" source="$3" tag="$4" label="$5" verdict
  verdict="$(fw_verdict "$name" "$allow" "$source" "$tag")"
  case "$verdict" in
    MATCH)
      log "$label: firewall rule $name already matches exactly (allow $allow from $source, tag $tag, network $VPC_NAME, enabled) - skipping."
      ;;
    ABSENT)
      if have_compute_subcommand firewall-rules create; then
        log "$label: creating firewall rule $name via CLI (allow $allow from $source, tag $tag, network $VPC_NAME)"
        fw_create_cli "$name" "$allow" "$source" "$tag" || die "Failed to create firewall rule $name."
      else
        warn "$label: firewall-rules create missing in this CLI - using REST fallback: POST global/firewalls"
        fw_create_rest "$name" "$allow" "$source" "$tag" || die "REST create failed for firewall rule $name (HTTP $REST_CODE)."
      fi
      ;;
    MUTABLE:*)
      log "$label: firewall rule $name differs in mutable field(s) ${verdict#MUTABLE:} - updating in place."
      if have_compute_subcommand firewall-rules update; then
        gcloud compute firewall-rules update "$name" --project="$PROJECT_ID" \
          --allow="$allow" --source-ranges="$source" --target-tags="$tag" --priority=1000 --no-disabled \
          || die "Failed to update firewall rule $name."
      else
        warn "$label: firewall-rules update missing - REST PATCH fallback for $name."
        rest_request GET "https://compute.googleapis.com/compute/v1/projects/$PROJECT_ID/global/firewalls/$name"
        rest_ok "REST GET firewall $name" || die "REST GET failed for firewall rule $name."
        local payload
        payload="$(printf '%s' "$REST_BODY" | ALLOW="$allow" SOURCE="$source" TAG="$tag" python3 -c '
import json, os, sys
r = json.load(sys.stdin)
r = r[0] if isinstance(r, list) and r else ({} if isinstance(r, list) else r)  # list-wrapped describe guard (GSP399 fix9 lesson)
proto, _, port = os.environ["ALLOW"].partition(":")
print(json.dumps({
  "fingerprint": r.get("fingerprint", ""),
  "allowed": [{"IPProtocol": proto, "ports": [port]}],
  "sourceRanges": [os.environ["SOURCE"]],
  "targetTags": [os.environ["TAG"]],
  "priority": 1000, "disabled": False,
}))')" || die "Could not build REST PATCH payload for $name."
        printf '%s' "$payload" | python3 -m json.tool >/dev/null || die "REST PATCH payload for $name is not valid JSON."
        rest_request PATCH "https://compute.googleapis.com/compute/v1/projects/$PROJECT_ID/global/firewalls/$name" "$payload"
        rest_ok "REST PATCH firewall $name" || die "REST PATCH failed for firewall rule $name (HTTP $REST_CODE)."
      fi
      ;;
    RECREATE:*)
      log "$label: firewall rule $name differs in field(s) update cannot fix (${verdict#RECREATE:}) - deleting and recreating in the exact checker form."
      gcloud compute firewall-rules delete "$name" --project="$PROJECT_ID" --quiet \
        || die "Failed to delete mismatched firewall rule $name."
      local tries=0
      while [[ "$(fw_verdict "$name" "$allow" "$source" "$tag")" != "ABSENT" && "$tries" -lt 6 ]]; do
        log "$label: waiting for deleted rule $name to disappear (elapsed $((tries*5))s / 30s)..."
        sleep 5; tries=$((tries+1))
      done
      if have_compute_subcommand firewall-rules create; then
        log "$label: recreating $name via CLI route."
        fw_create_cli "$name" "$allow" "$source" "$tag" || die "Failed to recreate firewall rule $name."
      else
        warn "$label: recreating $name via REST route (CLI create missing)."
        fw_create_rest "$name" "$allow" "$source" "$tag" || die "REST recreate failed for firewall rule $name (HTTP $REST_CODE)."
      fi
      ;;
    *)
      die "$label: could not read firewall rule $name (verdict=$verdict). Describe error: $(tail -n 2 "$RUN_TMPDIR"/fwdesc.err 2>/dev/null | tr '\n' ' ')"
      ;;
  esac
  # Hard read-back gate: existence is not enough, attributes must match.
  verdict="$(fw_verdict "$name" "$allow" "$source" "$tag")"
  if [[ "$verdict" != "MATCH" ]]; then
    gcloud compute firewall-rules describe "$name" --project="$PROJECT_ID" --format=json 2>/dev/null | head -c 1200 | sed 's/^/  /' || true
    die "$label: firewall rule $name read-back verdict is $verdict, not MATCH. The checker would fail this rule - fix it in VPC network > Firewall and rerun."
  fi
  log "$label: read-back verified - $name allows $allow from $source with tag $tag on $VPC_NAME (enabled)."
}

instance_has_tag() { # instance_has_tag <instance> <zone> <tag>
  local tags rc
  tags="$(gcloud compute instances describe "$1" --zone="$2" --project="$PROJECT_ID" \
    --format='value(tags.items.list())' 2>"$RUN_TMPDIR"/tags.err)"; rc=$?
  [[ "$rc" == "0" ]] || return 2
  # Capture-first exact-token match in-shell: a tr|sed|grep -qx pipeline
  # under pipefail false-negatives when grep exits early and sed dies on
  # SIGPIPE (proven live 2026-12-16).
  local -a arr=(); local t
  IFS=',' read -ra arr <<< "$tags"
  for t in "${arr[@]}"; do
    t="${t#"${t%%[![:space:]]*}"}"; t="${t%"${t##*[![:space:]]}"}"
    [[ "$t" == "$3" ]] && return 0
  done
  return 1
}

ensure_tag() { # ensure_tag <instance> <zone> <tag>
  local inst="$1" zone="$2" tag="$3"
  if instance_has_tag "$inst" "$zone" "$tag"; then
    log "Instance $inst already has tag $tag - skipping."
  else
    log "Adding tag $tag to $inst..."
    gcloud compute instances add-tags "$inst" --zone="$zone" --project="$PROJECT_ID" --tags="$tag" \
      || die "Failed to add tag $tag to $inst."
  fi
  if ! instance_has_tag "$inst" "$zone" "$tag"; then
    die "Read-back: instance $inst still does not carry tag $tag. Add it in Compute Engine > $inst > Edit > Network tags, then rerun."
  fi
  log "Read-back verified: $inst carries tag $tag."
}

task345_rules() {
  log "=== Task 3: SSH from IAP to bastion (tag $IAP_TAG) ==="
  ensure_fw "$FW_SSH_IAP" "tcp:22" "$IAP_SOURCE_RANGE" "$IAP_TAG" "Task 3"
  ensure_tag "$BASTION_NAME" "$BASTION_ZONE" "$IAP_TAG"

  log "=== Task 4: HTTP to juice-shop (tag $HTTP_TAG) ==="
  ensure_fw "$FW_HTTP" "tcp:80" "0.0.0.0/0" "$HTTP_TAG" "Task 4"
  ensure_tag "$JUICE_NAME" "$JUICE_ZONE" "$HTTP_TAG"

  log "=== Task 5: SSH from $MGMT_SUBNET_NAME ($MGMT_SUBNET_CIDR) to juice-shop (tag $INT_TAG) ==="
  ensure_fw "$FW_SSH_INTERNAL" "tcp:22" "$MGMT_SUBNET_CIDR" "$INT_TAG" "Task 5"
  ensure_tag "$JUICE_NAME" "$JUICE_ZONE" "$INT_TAG"
}

# ---------- Task 6: SSH path + HTTP verification ----------
# juice_external_ip: value() first, JSON scan of every NIC as fallback (an
# empty value() parse must not read as "no external IP").
juice_external_ip() {
  local ip
  ip="$(gcloud compute instances describe "$JUICE_NAME" --zone="$JUICE_ZONE" --project="$PROJECT_ID" \
    --format='value(networkInterfaces[0].accessConfigs[0].natIP)' 2>/dev/null || true)"
  if [[ -z "$ip" ]]; then
    ip="$(gcloud compute instances describe "$JUICE_NAME" --zone="$JUICE_ZONE" --project="$PROJECT_ID" --format=json 2>/dev/null \
      | python3 -c '
import json, sys
try:
    inst = json.load(sys.stdin)
    inst = inst[0] if isinstance(inst, list) and inst else ({} if isinstance(inst, list) else inst)  # list-wrapped describe guard (GSP399 fix9 lesson)
except Exception:
    print(""); sys.exit(0)
for nic in inst.get("networkInterfaces") or []:
    for ac in nic.get("accessConfigs") or []:
        if ac.get("natIP"):
            print(ac["natIP"]); sys.exit(0)
print("")
' 2>/dev/null || true)"
  fi
  printf '%s' "$ip"
}

# juice_existing_ssh_keys: current ssh-keys metadata value via JSON parse.
# Returns nonzero on describe/parse failure so the caller never overwrites
# existing keys with a value built from a failed read.
juice_existing_ssh_keys() {
  local json rc
  json="$(gcloud compute instances describe "$JUICE_NAME" --zone="$JUICE_ZONE" --project="$PROJECT_ID" --format=json 2>"$RUN_TMPDIR"/juice-keys.err)"; rc=$?
  [[ "$rc" == "0" ]] || return 1
  printf '%s' "$json" | python3 -c '
import json, sys
try:
    inst = json.load(sys.stdin)
    inst = inst[0] if isinstance(inst, list) and inst else ({} if isinstance(inst, list) else inst)  # list-wrapped describe guard (GSP399 fix9 lesson)
except Exception:
    sys.exit(2)
for item in ((inst.get("metadata") or {}).get("items") or []):
    if item.get("key") == "ssh-keys":
        print(item.get("value") or ""); sys.exit(0)
print("")
'
}

task6_verify() {
  log "=== Task 6: SSH to bastion via IAP, then to juice-shop; verify HTTP ==="
  local juice_ip
  juice_ip="$(juice_external_ip)"
  if [[ -n "$juice_ip" ]]; then
    poll_http_juice "$juice_ip" \
      || die "juice-shop HTTP check failed. See diagnostics above; fix and rerun (resume-safe)."
    HTTP_VERIFIED=1
  else
    warn "juice-shop has no external IP (value() and JSON reads agree) - HTTP is NOT verified by this run; the SSH path check below still runs. Open the juice-shop external IP in a browser before clicking Check my progress for Task 4."
  fi

  if poll_ssh_path; then
    return 0
  fi

  warn "The gcloud-on-bastion SSH route did not succeed. Trying the key-based fallback: generate a key on bastion, register it on juice-shop, then SSH bastion -> juice-shop."
  local bastion_user juice_internal pubkey existing_keys
  bastion_user="$(gcloud compute ssh "$BASTION_NAME" --zone="$BASTION_ZONE" --project="$PROJECT_ID" \
    --tunnel-through-iap --quiet --command='whoami' 2>/dev/null | tail -n 1)"
  juice_internal="$(gcloud compute instances describe "$JUICE_NAME" --zone="$JUICE_ZONE" --project="$PROJECT_ID" \
    --format='value(networkInterfaces[0].networkIP)' 2>/dev/null || true)"
  if [[ ! "$bastion_user" =~ ^[a-z_][a-z0-9_-]*$ || -z "$juice_internal" ]]; then
    die "SSH path failed and the fallback could not read a valid bastion user ('$bastion_user') / juice-shop internal IP. See diagnostics above; try the lab hint: gcloud compute ssh $BASTION_NAME --zone=$BASTION_ZONE --tunnel-through-iap --troubleshoot"
  fi
  pubkey="$(gcloud compute ssh "$BASTION_NAME" --zone="$BASTION_ZONE" --project="$PROJECT_ID" \
    --tunnel-through-iap --quiet \
    --command='test -f ~/.ssh/gsp322_key || ssh-keygen -t ed25519 -N "" -f ~/.ssh/gsp322_key >/dev/null 2>&1; cat ~/.ssh/gsp322_key.pub' 2>/dev/null | grep -E '^ssh-' | tail -n 1)"
  [[ -n "$pubkey" ]] || die "Fallback failed: could not get a public key from bastion."
  existing_keys="$(juice_existing_ssh_keys)" \
    || die "Fallback failed: could not read juice-shop ssh-keys metadata - refusing to overwrite it blind."
  if printf '%s' "$existing_keys" | grep -qF "$pubkey"; then
    log "Bastion key already registered on juice-shop - skipping metadata update."
  else
    local tmpkeys
    tmpkeys="$(mktemp)"
    if [[ -n "$existing_keys" ]]; then printf '%s\n' "$existing_keys" > "$tmpkeys"; fi
    printf '%s:%s\n' "$bastion_user" "$pubkey" >> "$tmpkeys"
    gcloud compute instances add-metadata "$JUICE_NAME" --zone="$JUICE_ZONE" --project="$PROJECT_ID" \
      --metadata-from-file="ssh-keys=$tmpkeys" >/dev/null \
      || { rm -f "$tmpkeys"; die "Fallback failed: could not register the bastion key on juice-shop."; }
    rm -f "$tmpkeys"
    log "Registered bastion SSH key on juice-shop for user $bastion_user; waiting for metadata to propagate..."
    sleep 20
  fi
  local start now
  start="$(date +%s)"
  while :; do
    LAST_SSH_OUTPUT="$(gcloud compute ssh "$BASTION_NAME" --zone="$BASTION_ZONE" --project="$PROJECT_ID" \
      --tunnel-through-iap --quiet \
      --command="ssh -i ~/.ssh/gsp322_key -o StrictHostKeyChecking=no -o ConnectTimeout=10 $bastion_user@$juice_internal 'echo JUICE_OK'" 2>&1)" || true
    if printf '%s' "$LAST_SSH_OUTPUT" | grep -q JUICE_OK; then
      log "Fallback SSH bastion -> juice-shop ($juice_internal) works. Task 6 path verified."
      return 0
    fi
    now="$(date +%s)"
    warn "Fallback SSH not yet working (elapsed $((now-start))s / ${SSH_TIMEOUT}s). Last output: $(printf '%s' "$LAST_SSH_OUTPUT" | tail -n 3)"
    [[ $((now-start)) -lt "$SSH_TIMEOUT" ]] || die "SSH path still failing after the fallback. Diagnostics were printed above; also try the Console SSH button on bastion, then SSH to $juice_internal, and click Check my progress."
    sleep "$POLL_INTERVAL"
  done
}

main() {
  log "Starting GSP322 solution ($MARKER)"
  command -v gcloud >/dev/null 2>&1 || die "gcloud not found. Run this in Cloud Shell."
  command -v curl >/dev/null 2>&1 || die "curl not found. Run this in Cloud Shell."
  command -v python3 >/dev/null 2>&1 || die "python3 not found - this script parses JSON verdicts with it. Run in Cloud Shell."

  detect_project
  check_api compute.googleapis.com
  check_api iap.googleapis.com
  verify_cli_surface
  inventory
  collect_tags

  task1_remove_permissive
  task2_start_bastion
  task345_rules
  task6_verify

  if [[ "$HTTP_VERIFIED" == "1" ]]; then
    log "=== All tasks configured and verified (HTTP content gate passed) ==="
  else
    log "=== Tasks configured; SSH path verified, HTTP NOT verified (no juice-shop external IP was readable) ==="
  fi
  log "Final read-back - firewall rules on $VPC_NAME:"
  gcloud compute firewall-rules list --project="$PROJECT_ID" \
    --filter="network.basename()=$VPC_NAME" \
    --format='table(name,sourceRanges.list(),allowed[].map().firewall_rule().list(),targetTags.list())' 2>/dev/null || true
  log "Now click 'Check my progress' for Tasks 1-6 in the lab panel."
  log "Rerunning ./gsp322.sh is resume-safe: correct rules and tags are skipped."
}

if [[ "${GSP322_LIB_ONLY:-}" != "1" ]]; then
  main "$@"
fi
