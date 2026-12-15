#!/bin/bash
# GSP306 Migrate a MySQL Database to Google Cloud SQL: Challenge Lab
# Marker: fix2-2026-12-15
# Matched to lab manual last updated October 27, 2026 (focuses/1740).
# Tasks: 1 create Cloud SQL instance, 2 configure database/user,
# 3 dump local wordpress DB + import + authorize blog instance,
# 4 point wp-config.php at Cloud SQL, 5 blog still responds.
# Fixed lab values (from lab text): pre-provisioned instance "blog",
# WordPress dir /var/www/html/wordpress, wp-config.php there, local DB
# "wordpress", user blogadmin / Password1*. Cloud SQL instance name
# "wordpress", database "wordpress", MySQL 8.0.
# Zone/region are auto-detected from the pre-provisioned blog instance
# (runtime list) and printed; compare them with the Zone/Region values
# in your lab panel. No prompt is needed when blog is found.
set -uo pipefail

MARKER="fix2-2026-12-15"
SQL_INSTANCE="wordpress"
DB_NAME="wordpress"
DB_USER="blogadmin"
DB_PASS='Password1*'
BLOG_INSTANCE="blog"
WP_DIR="/var/www/html/wordpress"
WP_CONFIG="${WP_DIR}/wp-config.php"

log()  { echo "[gsp306 ${MARKER}] $*"; }
warn() { echo "[gsp306 ${MARKER}] WARN: $*" >&2; }
die()  { echo "[gsp306 ${MARKER}] ERROR: $*" >&2; exit 1; }

# --- readiness classifiers (mock-tested outside the lab) -----------------
# classify_blog <http_code> <body_file> <location_header>
# Echoes one token: PASS, RETRY, FAIL_DB, FAIL_HTTP
classify_blog() {
  local code="$1" body_file="$2" location="${3:-}"
  code="$(printf '%s' "$code" | tr -d '[:space:]')"
  if [[ -f "$body_file" ]] && grep -qi "Error establishing a database connection" "$body_file"; then
    echo "FAIL_DB"; return 0
  fi
  case "$code" in
    200)
      if [[ -f "$body_file" ]] && grep -qiE "wp-content|wp-includes|wp-json|wordpress" "$body_file"; then
        echo "PASS"
      else
        echo "RETRY"
      fi
      ;;
    301|302|303|307|308)
      if [[ "$location" == *wordpress* ]]; then echo "PASS_REDIRECT"; else echo "RETRY"; fi
      ;;
    000|500|502|503|504) echo "RETRY" ;;
    *) echo "FAIL_HTTP" ;;
  esac
}

normalize_state() {
  local v="$1"
  v="$(printf '%s' "$v" | tr -d '[:space:]' | tr '[:lower:]' '[:upper:]')"
  v="${v#JOB_STATE_}"; v="${v#STATUS_}"
  printf '%s' "$v"
}

# classify_sql_state <state> -> PASS / RETRY / FAIL (normalized)
classify_sql_state() {
  case "$(normalize_state "$1")" in
    RUNNABLE) echo "PASS" ;;
    FAILED|SUSPENDED) echo "FAIL" ;;
    *) echo "RETRY" ;;
  esac
}

is_already_exists() {
  printf '%s' "$1" | grep -qiE 'already exists|alreadyexists|ALREADY_EXISTS|already-exists'
}

is_not_found() {
  printf '%s' "$1" | grep -qiE 'notfound|not found|does not exist|no such|404'
}

prompt_required() {
  local var="$1" prompt="$2" regex="$3" errmsg="$4" value=""
  if ! read -r -p "$prompt" value; then
    die "No input received (EOF) while waiting for: ${prompt} Rerun in an interactive Cloud Shell and copy the value from the lab panel."
  fi
  [[ "$value" =~ $regex ]] || die "$errmsg (got: '${value}')"
  printf -v "$var" '%s' "$value"
}

RC_CODE=0; RC_OUT=""; RC_ERR=""
run_capture() {
  local err_file=""
  err_file="$(mktemp)"
  RC_OUT="$("$@" 2>"$err_file")"; RC_CODE=$?
  RC_ERR="$(cat "$err_file" 2>/dev/null || true)"
  rm -f "$err_file"
  return 0
}

# rest_request <method> <url> <json-file>: plain-call; sets REST_CODE REST_BODY.
REST_CODE=""; REST_BODY=""
rest_request() {
  local method="$1" url="$2" body_file="$3" token="" out_file=""
  token="$(rest_token)" || die "REST fallback needs an access token (gcloud auth print-access-token failed)."
  out_file="$(mktemp)"
  REST_CODE="$(curl -sS -o "$out_file" -w '%{http_code}' -X "$method" -H "Authorization: Bearer ${token}" -H "Content-Type: application/json" "$url" -d @"$body_file" 2>/dev/null || echo 000)"
  REST_BODY="$(cat "$out_file" 2>/dev/null || true)"
  rm -f "$out_file"
  log "REST ${method} ${url} -> HTTP ${REST_CODE}"
  if [[ "$REST_CODE" != 2* && "$REST_CODE" != "409" ]]; then
    warn "REST response body: ${REST_BODY}"
  fi
  return 0
}

detect_project() {
  PROJECT="$(gcloud config get-value project 2>/dev/null | tr -d '[:space:]')"
  if [[ -z "${PROJECT}" || "${PROJECT}" == "(unset)" ]]; then
    PROJECT="${DEVSHELL_PROJECT_ID:-}"
  fi
  if [[ -z "${PROJECT}" ]]; then
    prompt_required PROJECT "Project ID auto-detection failed. Enter the Project ID from your lab panel: " '^[a-z][a-z0-9-]{4,28}[a-z0-9]$' "Invalid Project ID."
  fi
  [[ "$PROJECT" =~ ^[a-z][a-z0-9-]{4,28}[a-z0-9]$ ]] || die "Project ID '${PROJECT}' has an unexpected format; set it explicitly: gcloud config set project <PANEL_PROJECT_ID>, then rerun."
  log "Project: ${PROJECT}"
  gcloud config set project "$PROJECT" >/dev/null 2>&1 || warn "Could not set gcloud project config; continuing with --project flags."
}

# API check-first: warn and continue on enable-permission errors.
ensure_api() {
  local api="$1"
  run_capture gcloud services list --enabled --project="$PROJECT" --format="value(config.name)"
  [[ "$RC_CODE" -ne 0 ]] && warn "Listing enabled APIs failed (stderr: ${RC_ERR}); will still try to enable ${api}."
  if printf '%s\n' "$RC_OUT" | grep -qx "$api"; then
    log "API already enabled: ${api}"
    return 0
  fi
  log "API not listed as enabled, attempting enable: ${api}"
  if gcloud services enable "$api" --project="$PROJECT" >/dev/null 2>&1; then
    log "API enabled: ${api}"
  else
    warn "Could not enable ${api} (lab accounts often lack serviceusage.services.enable). Continuing; later calls will show whether the API works."
  fi
}

# CLI existence check; prints route. Sets global ROUTE_<name>=CLI|REST.
cli_route() {
  local name="$1"; shift
  if gcloud "$@" --help >/dev/null 2>&1; then
    log "CLI route available: gcloud $*"
    eval "ROUTE_${name}=CLI"
  else
    warn "CLI subcommand missing in installed gcloud: gcloud $* -> REST fallback will be used where implemented."
    eval "ROUTE_${name}=REST"
  fi
}

rest_token() { gcloud auth print-access-token 2>/dev/null; }

# REST fallback: create Cloud SQL instance (sqladmin v1beta4).
rest_sql_create() {
  local body_file=""
  body_file="$(mktemp /tmp/gsp306_create.XXXXXX.json)"
  SQL_INSTANCE="$SQL_INSTANCE" REGION="$REGION" ZONE="$ZONE" python3 -c '
import json,os,sys
payload={"name":os.environ["SQL_INSTANCE"],"databaseVersion":"MYSQL_8_0","region":os.environ["REGION"],"settings":{"tier":"db-n1-standard-1","activationPolicy":"ALWAYS","ipConfiguration":{"ipv4Enabled":True},"locationPreference":{"zone":os.environ["ZONE"]}}}
json.dump(payload,sys.stdout)
' > "$body_file" || { rm -f "$body_file"; die "Building the REST create payload failed."; }
  python3 -m json.tool "$body_file" >/dev/null || { rm -f "$body_file"; die "REST create payload did not parse as JSON."; }
  rest_request POST "https://sqladmin.googleapis.com/v1beta4/projects/${PROJECT}/instances" "$body_file"
  rm -f "$body_file"
  if [[ "$REST_CODE" == "409" ]] || is_already_exists "$REST_BODY"; then
    log "Resume: REST create reports the instance already exists; continuing to the RUNNABLE poll."
    return 0
  fi
  if [[ "$REST_CODE" != 2* ]]; then
    die "REST Cloud SQL create failed (HTTP ${REST_CODE}). Response: ${REST_BODY}"
  fi
  if printf '%s' "$REST_BODY" | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(0 if d.get("error") else 1)' 2>/dev/null; then
    die "REST Cloud SQL create returned an error object: ${REST_BODY}"
  fi
}

rest_sql_patch_networks() {
  local merged="$1" body_file=""
  body_file="$(mktemp /tmp/gsp306_nets.XXXXXX.json)"
  MERGED="$merged" python3 -c '
import json,os,sys
nets=[{"name":"gsp306-"+v.replace("/","-").replace(".","-"),"value":v} for v in os.environ["MERGED"].split(",") if v]
json.dump({"settings":{"ipConfiguration":{"authorizedNetworks":nets}}},sys.stdout)
' > "$body_file" || { rm -f "$body_file"; die "Building the REST networks payload failed."; }
  python3 -m json.tool "$body_file" >/dev/null || { rm -f "$body_file"; die "REST networks payload did not parse as JSON."; }
  rest_request PATCH "https://sqladmin.googleapis.com/v1beta4/projects/${PROJECT}/instances/${SQL_INSTANCE}" "$body_file"
  rm -f "$body_file"
  if [[ "$REST_CODE" != 2* ]]; then
    die "REST authorized-networks patch failed (HTTP ${REST_CODE}). Response: ${REST_BODY}"
  fi
}

# blog_field <python-expr-on-d>: parse blog instance JSON (first match).
# blog_json: plain-call helper; sets global BLOG_JSON (never call inside $(...)).
BLOG_JSON=""
blog_json() {
  run_capture gcloud compute instances list --project="$PROJECT" --filter="name=${BLOG_INSTANCE}" --format=json
  if [[ "$RC_CODE" -ne 0 ]]; then
    die "Listing instances to find '${BLOG_INSTANCE}' failed. Stderr: ${RC_ERR}"
  fi
  BLOG_JSON="$RC_OUT"
}

read_blog() {
  local json="" parsed=""
  blog_json
  json="$BLOG_JSON"
  parsed="$(printf '%s' "$json" | BLOG_NAME="$BLOG_INSTANCE" python3 -c '
import json,os,sys
try:
    items=json.load(sys.stdin)
except Exception:
    print("PARSE_FAIL"); raise SystemExit
name=os.environ["BLOG_NAME"]
match=[i for i in items if i.get("name")==name]
if not match:
    print("ABSENT"); raise SystemExit
i=match[0]
zone=i.get("zone","").rstrip("/").split("/")[-1]
ip=""
for ni in i.get("networkInterfaces",[]):
    for ac in ni.get("accessConfigs",[]):
        if ac.get("natIP"):
            ip=ac["natIP"]; break
print("{}|{}|{}".format(zone, ip, i.get("status","")))
' 2>/dev/null || true)"
  if [[ -z "$parsed" || "$parsed" == "PARSE_FAIL" ]]; then
    die "Instance list JSON did not parse (parser failure, not a mismatch). Rerun; if it persists, report the raw list output."
  fi
  if [[ "$parsed" == "ABSENT" ]]; then
    gcloud compute instances list --project="$PROJECT" --format="value(name,zone.basename(),status)" 2>/dev/null | sed 's/^/  instance: /' || true
    die "Pre-provisioned instance '${BLOG_INSTANCE}' not found in project ${PROJECT}. Confirm the lab started and you are in the student project, then rerun."
  fi
  IFS='|' read -r BLOG_ZONE BLOG_IP BLOG_STATUS <<< "$parsed"
  [[ -n "$BLOG_ZONE" ]] || die "Could not parse blog zone from instance JSON."
}

discover_blog() {
  log "Runtime list: looking for pre-provisioned instance '${BLOG_INSTANCE}' ..."
  read_blog
  ZONE="$BLOG_ZONE"
  REGION="${ZONE%-*}"
  log "Blog instance: name=${BLOG_INSTANCE} zone=${ZONE} region=${REGION} externalIP=${BLOG_IP:-<none>} status=${BLOG_STATUS}"
  log "Compare zone/region above with the Zone/Region values in your lab panel; they must match. If your panel shows different values, stop and report both."
  if [[ "$(normalize_state "$BLOG_STATUS")" != "RUNNING" ]]; then
    log "Blog instance is ${BLOG_STATUS}; starting it ..."
    gcloud compute instances start "$BLOG_INSTANCE" --project="$PROJECT" --zone="$ZONE" --quiet \
      || die "Could not start blog instance."
    local elapsed=0
    while [[ "$elapsed" -lt 300 ]]; do
      read_blog
      log "  [${elapsed}s/300s] blog status=${BLOG_STATUS} externalIP=${BLOG_IP:-<none>}"
      [[ "$(normalize_state "$BLOG_STATUS")" == "RUNNING" && -n "$BLOG_IP" ]] && break
      sleep 15; elapsed=$((elapsed + 15))
    done
    ZONE="$BLOG_ZONE"; REGION="${ZONE%-*}"
  fi
  [[ -n "$BLOG_IP" ]] || die "Blog instance has no external IP (status=${BLOG_STATUS}). Wait for it to run with an external IP, then rerun."
  log "Blog ready: zone=${ZONE} region=${REGION} externalIP=${BLOG_IP} (re-read after any start; ephemeral IPs can change on restart)."
}

poll_sql_runnable() {
  local budget="${1:-900}" elapsed=0 state="" verdict="" err_strikes=0 checked_ops=0
  while [[ "$elapsed" -lt "$budget" ]]; do
    run_capture gcloud sql instances describe "$SQL_INSTANCE" --project="$PROJECT" --format="value(state)"
    if [[ "$RC_CODE" -ne 0 ]]; then
      err_strikes=$((err_strikes + 1))
      [[ "$err_strikes" -eq 1 ]] && warn "Cloud SQL describe failed (stderr: ${RC_ERR})"
      if printf '%s' "$RC_ERR" | grep -qiE 'unrecognized arguments|unrecognized argument'; then
        die "Cloud SQL describe rejected its arguments; not polling blind. Stderr: ${RC_ERR}"
      fi
      [[ "$err_strikes" -ge 3 ]] && die "Cloud SQL describe failed 3 times in a row. Last stderr: ${RC_ERR}"
      state=""
    else
      err_strikes=0
      state="$(printf '%s' "$RC_OUT" | head -n1)"
    fi
    verdict="$(classify_sql_state "$state")"
    log "  [${elapsed}s/${budget}s] Cloud SQL state=${state:-<none>} -> ${verdict}"
    [[ "$verdict" == "PASS" ]] && return 0
    if [[ "$verdict" == "FAIL" ]]; then
      gcloud sql operations list --instance="$SQL_INSTANCE" --project="$PROJECT" --limit=5 2>&1 || true
      die "Cloud SQL instance entered terminal state $(normalize_state "$state"); see operations above."
    fi
    if [[ "$elapsed" -ge 180 && "$checked_ops" -eq 0 ]]; then
      checked_ops=1
      log "Corrective check at ${elapsed}s: recent Cloud SQL operations:"
      gcloud sql operations list --instance="$SQL_INSTANCE" --project="$PROJECT" --limit=5 2>&1 || true
    fi
    sleep 15; elapsed=$((elapsed + 15))
  done
  warn "Cloud SQL instance did not reach RUNNABLE within ${budget}s. Diagnostics:"
  gcloud sql instances describe "$SQL_INSTANCE" --project="$PROJECT" 2>&1 | head -n 60 || true
  gcloud sql operations list --instance="$SQL_INSTANCE" --project="$PROJECT" --limit=5 2>&1 || true
  die "Cloud SQL instance ${SQL_INSTANCE} not RUNNABLE (last state=${state:-<none>})."
}

task1_create_sql() {
  log "Task 1: Create Cloud SQL instance '${SQL_INSTANCE}' (MySQL 8.0, zone ${ZONE}) ..."
  run_capture gcloud sql instances describe "$SQL_INSTANCE" --project="$PROJECT" --format="value(state)"
  if [[ "$RC_CODE" -eq 0 ]]; then
    log "Resume: Cloud SQL instance '${SQL_INSTANCE}' already exists (state=${RC_OUT}); skipping create."
  elif is_not_found "$RC_ERR"; then
    if [[ "${ROUTE_SQL_CREATE}" == "CLI" ]]; then
      log "CLI route: gcloud sql instances create ${SQL_INSTANCE}"
      run_capture gcloud sql instances create "$SQL_INSTANCE" --project="$PROJECT" \
        --database-version=MYSQL_8_0 --tier=db-n1-standard-1 \
        --activation-policy=ALWAYS --zone="$ZONE" --quiet
      if [[ "$RC_CODE" -ne 0 ]]; then
        if is_already_exists "$RC_ERR"; then
          log "Resume: create reported ALREADY_EXISTS; instance exists. Continuing to poll."
        elif printf '%s' "$RC_ERR" | grep -qiE 'tier|machine type|not supported|invalid.*edition'; then
          warn "Create with tier db-n1-standard-1 failed on tier grounds (stderr: ${RC_ERR}); retrying with tier db-custom-1-3840 (checker does not depend on tier)."
          run_capture gcloud sql instances create "$SQL_INSTANCE" --project="$PROJECT" \
            --database-version=MYSQL_8_0 --tier=db-custom-1-3840 \
            --activation-policy=ALWAYS --zone="$ZONE" --quiet
          if [[ "$RC_CODE" -ne 0 ]]; then
            if is_already_exists "$RC_ERR"; then
              log "Resume: retry reported ALREADY_EXISTS; instance exists. Continuing to poll."
            else
              die "Cloud SQL create failed with both tiers. Stderr: ${RC_ERR}"
            fi
          fi
        else
          die "Cloud SQL create failed. Stderr: ${RC_ERR}"
        fi
      fi
    else
      rest_sql_create
    fi
  else
    die "Checking for an existing Cloud SQL instance failed for a non-not-found reason. Stderr: ${RC_ERR}"
  fi
  poll_sql_runnable 900
  # Read back checker-visible attributes (JSON parse; parser failure != mismatch).
  run_capture gcloud sql instances describe "$SQL_INSTANCE" --project="$PROJECT" --format=json
  [[ "$RC_CODE" -ne 0 ]] && die "Read-back describe failed after RUNNABLE. Stderr: ${RC_ERR}"
  local parsed=""
  parsed="$(printf '%s' "$RC_OUT" | python3 -c '
import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    print("PARSE_FAIL"); raise SystemExit
ip=""
for a in d.get("ipAddresses",[]):
    if a.get("type")=="PRIMARY" and a.get("ipAddress"):
        ip=a["ipAddress"]; break
if not ip and d.get("ipAddresses"):
    ip=d["ipAddresses"][0].get("ipAddress","")
print("{}|{}|{}|{}".format(d.get("databaseVersion","?"), d.get("region","?"), d.get("settings",{}).get("tier","?"), ip))
' 2>/dev/null || true)"
  [[ -n "$parsed" && "$parsed" != "PARSE_FAIL" ]] || die "Instance read-back JSON did not parse; rerun (instance is RUNNABLE)."
  local dbver="" region="" tier=""
  IFS='|' read -r dbver region tier SQL_IP <<< "$parsed"
  log "Task 1 read-back: instance=${SQL_INSTANCE} databaseVersion=${dbver} region=${region} tier=${tier} primaryIP=${SQL_IP}"
  case "$dbver" in
    MYSQL_8_0*) : ;;
    *) die "Checker-attribute mismatch: databaseVersion is '${dbver}', expected MYSQL_8_0. The instance is not disposable; stop and report instead of letting the checker fail." ;;
  esac
  [[ "$region" == "$REGION" ]] || die "Checker-attribute mismatch: instance region is '${region}', expected '${REGION}' (blog region). Stop and report."
  [[ -n "$SQL_IP" ]] || die "Cloud SQL instance has no public IP address."
  log "-> Click 'Check my progress' for Task 1 when ready (script continues)."
}

task2_configure_db() {
  log "Task 2: Configure database '${DB_NAME}' and user '${DB_USER}' ..."
  log "CLI route: gcloud sql users set-password root (host %)"
  gcloud sql users set-password root --host='%' --instance="$SQL_INSTANCE" \
    --project="$PROJECT" --password="$DB_PASS" --quiet \
    || die "Setting Cloud SQL root password failed."
  run_capture gcloud sql databases list --instance="$SQL_INSTANCE" --project="$PROJECT" --format="value(name)"
  [[ "$RC_CODE" -ne 0 ]] && die "Listing databases failed. Stderr: ${RC_ERR}"
  if printf '%s\n' "$RC_OUT" | grep -qx "$DB_NAME"; then
    log "Resume: database '${DB_NAME}' already exists on Cloud SQL."
  else
    run_capture gcloud sql databases create "$DB_NAME" --instance="$SQL_INSTANCE" --project="$PROJECT" --quiet
    if [[ "$RC_CODE" -ne 0 ]]; then
      if is_already_exists "$RC_ERR"; then
        log "Resume: database create reported ALREADY_EXISTS; continuing."
      else
        die "Creating database ${DB_NAME} failed. Stderr: ${RC_ERR}"
      fi
    fi
  fi
  # Ensure the blogadmin user through the API too (checker may list users via
  # the API); the blog-VM grant in Task 3 still applies privileges.
  run_capture gcloud sql users list --instance="$SQL_INSTANCE" --project="$PROJECT" --format=json
  [[ "$RC_CODE" -ne 0 ]] && die "Listing Cloud SQL users failed. Stderr: ${RC_ERR}"
  local user_present=""
  user_present="$(printf '%s' "$RC_OUT" | DB_USER="$DB_USER" python3 -c '
import json,os,sys
try:
    users=json.load(sys.stdin)
except Exception:
    print("PARSE_FAIL"); raise SystemExit
u=os.environ["DB_USER"]
print("yes" if any(x.get("name")==u and x.get("host","%")=="%" for x in users) else "no")
' 2>/dev/null || true)"
  [[ "$user_present" == "PARSE_FAIL" || -z "$user_present" ]] && die "Users list JSON did not parse; rerun."
  if [[ "$user_present" == "yes" ]]; then
    log "Resume: user '${DB_USER}'@% already exists; resetting its password to the lab value."
    gcloud sql users set-password "$DB_USER" --host='%' --instance="$SQL_INSTANCE" --project="$PROJECT" --password="$DB_PASS" --quiet \
      || die "Setting ${DB_USER} password failed."
  else
    run_capture gcloud sql users create "$DB_USER" --host='%' --instance="$SQL_INSTANCE" --project="$PROJECT" --password="$DB_PASS" --quiet
    if [[ "$RC_CODE" -ne 0 ]]; then
      if is_already_exists "$RC_ERR"; then
        log "Resume: user create reported ALREADY_EXISTS; setting password instead."
        gcloud sql users set-password "$DB_USER" --host='%' --instance="$SQL_INSTANCE" --project="$PROJECT" --password="$DB_PASS" --quiet \
          || die "Setting ${DB_USER} password failed."
      else
        die "Creating user ${DB_USER} failed. Stderr: ${RC_ERR}"
      fi
    fi
  fi
  # Read back and enforce both.
  run_capture gcloud sql databases list --instance="$SQL_INSTANCE" --project="$PROJECT" --format="value(name)"
  printf '%s\n' "$RC_OUT" | grep -qx "$DB_NAME" || die "Read-back: database '${DB_NAME}' missing after Task 2."
  run_capture gcloud sql users list --instance="$SQL_INSTANCE" --project="$PROJECT" --format="value(name,host)"
  [[ "$RC_CODE" -ne 0 ]] && die "Users read-back failed. Stderr: ${RC_ERR}"
  printf '%s\n' "$RC_OUT" | sed 's/^/  user: /'
  printf '%s\n' "$RC_OUT" | grep -qE "^${DB_USER}[[:space:]]+%" || die "Read-back: user '${DB_USER}'@% missing after Task 2 (users above)."
  log "-> Click 'Check my progress' for Task 2 when ready (script continues)."
}

authorized_networks() {
  run_capture gcloud sql instances describe "$SQL_INSTANCE" --project="$PROJECT" --format=json
  [[ "$RC_CODE" -ne 0 ]] && die "Describing instance for authorized networks failed. Stderr: ${RC_ERR}"
  local out=""
  out="$(printf '%s' "$RC_OUT" | python3 -c '
import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    print("PARSE_FAIL"); raise SystemExit
nets=d.get("settings",{}).get("ipConfiguration",{}).get("authorizedNetworks",[])
print(",".join(n.get("value","") for n in nets if n.get("value")))
' 2>/dev/null || true)"
  [[ "$out" == "PARSE_FAIL" ]] && die "Authorized-networks JSON did not parse (parser failure, not an empty list). Rerun."
  printf '%s' "$out"
}

task3_authorize_blog() {
  log "Task 3 (authorization part): authorize blog external IP ${BLOG_IP}/32 on Cloud SQL ..."
  local current="" merged=""
  current="$(authorized_networks)"
  log "Current authorized networks: ${current:-<none>}"
  if printf ',%s,' "$current" | grep -q ",${BLOG_IP}/32,"; then
    log "Resume: blog IP already authorized (read-back enforced)."
    return 0
  fi
  merged="${BLOG_IP}/32"
  [[ -n "$current" ]] && merged="${current},${BLOG_IP}/32"
  if [[ "${ROUTE_SQL_PATCH}" == "CLI" ]]; then
    log "CLI route: gcloud sql instances patch --authorized-networks ${merged}"
    gcloud sql instances patch "$SQL_INSTANCE" --project="$PROJECT" --authorized-networks="$merged" --quiet \
      || die "Authorizing blog IP failed."
  else
    rest_sql_patch_networks "$merged"
  fi
  poll_sql_runnable 300
  # Enforce the read-back (bounded, one corrective re-patch).
  local elapsed=0 repatched=0 now=""
  while [[ "$elapsed" -lt 300 ]]; do
    now="$(authorized_networks)"
    log "  [${elapsed}s/300s] authorized networks: ${now:-<none>}"
    if printf ',%s,' "$now" | grep -q ",${BLOG_IP}/32,"; then
      log "Authorization read-back enforced: ${BLOG_IP}/32 present."
      return 0
    fi
    if [[ "$elapsed" -ge 120 && "$repatched" -eq 0 ]]; then
      repatched=1
      log "Corrective action: re-patching authorized networks once..."
      merged="${BLOG_IP}/32"; [[ -n "$now" ]] && merged="${now},${BLOG_IP}/32"
      if [[ "${ROUTE_SQL_PATCH}" == "CLI" ]]; then
        gcloud sql instances patch "$SQL_INSTANCE" --project="$PROJECT" --authorized-networks="$merged" --quiet || warn "Corrective re-patch reported an issue; continuing read-back poll."
      else
        rest_sql_patch_networks "$merged"
      fi
      poll_sql_runnable 300
    fi
    sleep 15; elapsed=$((elapsed + 15))
  done
  die "Blog IP ${BLOG_IP}/32 still not in authorized networks after patch (last read-back: ${now:-<none>})."
}

write_remote_script() {
  REMOTE_SCRIPT="$(mktemp /tmp/gsp306_remote.XXXXXX.sh)"
  cat > "$REMOTE_SCRIPT" <<'REMOTE_EOF'
#!/bin/bash
# Runs ON the blog VM. Args: <cloud-sql-ip>
set -uo pipefail
SQLIP="$1"
DB_NAME="wordpress"
DB_USER="blogadmin"
export MYSQL_PWD='Password1*'
WP_CONFIG="/var/www/html/wordpress/wp-config.php"
log() { echo "[blog-remote] $*"; }
die() { echo "[blog-remote] ERROR: $*" >&2; exit 1; }

[[ -f "$WP_CONFIG" ]] || die "wp-config.php not found at ${WP_CONFIG}"
log "wp-config DB lines before (password redacted):"
grep -E "DB_(NAME|USER|HOST)" "$WP_CONFIG" || true

if ! command -v mysql >/dev/null 2>&1 || ! command -v mysqldump >/dev/null 2>&1; then
  log "Installing MySQL client ..."
  sudo apt-get update -y >/dev/null 2>&1 || true
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y default-mysql-client \
    || sudo DEBIAN_FRONTEND=noninteractive apt-get install -y mysql-client \
    || sudo DEBIAN_FRONTEND=noninteractive apt-get install -y mariadb-client \
    || die "Could not install a MySQL client on blog."
fi
log "mysql client: $(mysql --version 2>&1)"
log "mysqldump: $(mysqldump --version 2>&1)"

# Local source check (skip requirement if wp-config already migrated).
CURRENT_HOST="$(grep -E "DB_HOST" "$WP_CONFIG" | head -n1 || true)"
LOCAL_POSTS=""
if LOCAL_POSTS="$(mysql -u "$DB_USER" -N -e "SELECT COUNT(*) FROM ${DB_NAME}.wp_posts;" 2>/dev/null)"; then
  log "Local wordpress.wp_posts count: ${LOCAL_POSTS}"
else
  LOCAL_POSTS="$(mysql -h 127.0.0.1 -u "$DB_USER" -N -e "SELECT COUNT(*) FROM ${DB_NAME}.wp_posts;" 2>/dev/null || echo "")"
  [[ -n "$LOCAL_POSTS" ]] && log "Local wordpress.wp_posts count (via 127.0.0.1): ${LOCAL_POSTS}"
fi

# Remote admin: database + user + grant (idempotent).
log "Configuring Cloud SQL database/user/grant as root ..."
mysql -h "$SQLIP" -u root <<SQL || die "Remote admin SQL failed (check authorized networks + root password)."
CREATE DATABASE IF NOT EXISTS ${DB_NAME};
CREATE USER IF NOT EXISTS '${DB_USER}'@'%' IDENTIFIED BY 'Password1*';
ALTER USER '${DB_USER}'@'%' IDENTIFIED BY 'Password1*';
GRANT ALL PRIVILEGES ON ${DB_NAME}.* TO '${DB_USER}'@'%';
FLUSH PRIVILEGES;
SQL

REMOTE_POSTS="$(mysql -h "$SQLIP" -u "$DB_USER" -N -e "SELECT COUNT(*) FROM ${DB_NAME}.wp_posts;" 2>/dev/null || echo "")"
log "Cloud SQL wordpress.wp_posts count before import: ${REMOTE_POSTS:-<table missing>}"

if [[ -n "$REMOTE_POSTS" && -n "$LOCAL_POSTS" && "$REMOTE_POSTS" =~ ^[0-9]+$ && "$LOCAL_POSTS" =~ ^[0-9]+$ && "$REMOTE_POSTS" -ge "$LOCAL_POSTS" && "$REMOTE_POSTS" -gt 0 ]]; then
  log "Resume: Cloud SQL already holds the migrated data (${REMOTE_POSTS} posts >= local ${LOCAL_POSTS}); skipping dump/import."
elif [[ -n "$REMOTE_POSTS" && -z "$LOCAL_POSTS" && "$REMOTE_POSTS" =~ ^[0-9]+$ && "$REMOTE_POSTS" -gt 0 && "$CURRENT_HOST" == *"$SQLIP"* ]]; then
  log "Resume: wp-config already points at Cloud SQL and data exists (${REMOTE_POSTS} posts); local DB no longer needed. Skipping dump/import."
else
  [[ -n "$LOCAL_POSTS" ]] || die "Cannot read local ${DB_NAME}.wp_posts as ${DB_USER}. Local MySQL may be stopped; check 'sudo service mysql status' on blog, then rerun."
  log "Dumping local ${DB_NAME} ..."
  if ! mysqldump -u "$DB_USER" --single-transaction "$DB_NAME" > /tmp/wordpress_backup.sql 2>/tmp/mysqldump.err; then
    log "First dump attempt failed; retrying with compatibility flags. First error:"; cat /tmp/mysqldump.err || true
    mysqldump -u "$DB_USER" --single-transaction --column-statistics=0 --set-gtid-purged=OFF "$DB_NAME" > /tmp/wordpress_backup.sql \
      || die "mysqldump failed twice. See errors above."
  fi
  [[ -s /tmp/wordpress_backup.sql ]] || die "Dump file is empty."
  grep -q "CREATE TABLE" /tmp/wordpress_backup.sql || die "Dump file has no CREATE TABLE; refusing to import."
  log "Dump OK: $(wc -c < /tmp/wordpress_backup.sql) bytes, $(grep -c 'CREATE TABLE' /tmp/wordpress_backup.sql) tables."
  log "Importing into Cloud SQL ${SQLIP} ..."
  mysql -h "$SQLIP" -u root "$DB_NAME" < /tmp/wordpress_backup.sql || die "Import into Cloud SQL failed."
  REMOTE_POSTS="$(mysql -h "$SQLIP" -u "$DB_USER" -N -e "SELECT COUNT(*) FROM ${DB_NAME}.wp_posts;" 2>/dev/null || echo "")"
  log "Cloud SQL wp_posts after import: ${REMOTE_POSTS:-<missing>}"
  [[ "$REMOTE_POSTS" =~ ^[0-9]+$ && "$REMOTE_POSTS" -gt 0 ]] || die "Import verification failed: wp_posts missing/empty on Cloud SQL. wp-config NOT changed; blog still on local DB."
fi

SITEURL="$(mysql -h "$SQLIP" -u "$DB_USER" -N -e "SELECT option_value FROM ${DB_NAME}.wp_options WHERE option_name='siteurl';" 2>/dev/null || echo "")"
log "Cloud SQL wp_options.siteurl: ${SITEURL:-<none>}"

# Task 4: reconfigure wp-config.php (only after import verified above).
log "Reconfiguring wp-config.php to Cloud SQL ${SQLIP} ..."
if [[ -f "${WP_CONFIG}.bak-gsp306-original" ]]; then
  log "Backup already exists: ${WP_CONFIG}.bak-gsp306-original"
elif [[ -f "${WP_CONFIG}.bak-gsp306-fix1" ]]; then
  log "Legacy backup from an earlier run found (${WP_CONFIG}.bak-gsp306-fix1); keeping it as the original."
  sudo cp "${WP_CONFIG}.bak-gsp306-fix1" "${WP_CONFIG}.bak-gsp306-original"
else
  sudo cp "$WP_CONFIG" "${WP_CONFIG}.bak-gsp306-original"
fi
sudo sed -i -E "s/(define\(\s*['\"]DB_NAME['\"]\s*,\s*['\"])[^'\"]*(['\"])/\1${DB_NAME}\2/" "$WP_CONFIG"
sudo sed -i -E "s/(define\(\s*['\"]DB_USER['\"]\s*,\s*['\"])[^'\"]*(['\"])/\1${DB_USER}\2/" "$WP_CONFIG"
sudo sed -i -E "s/(define\(\s*['\"]DB_PASSWORD['\"]\s*,\s*['\"])[^'\"]*(['\"])/\1Password1*\2/" "$WP_CONFIG"
sudo sed -i -E "s/(define\(\s*['\"]DB_HOST['\"]\s*,\s*['\"])[^'\"]*(['\"])/\1${SQLIP}\2/" "$WP_CONFIG"
log "wp-config DB lines after (password redacted):"
grep -E "DB_(NAME|USER|HOST)" "$WP_CONFIG" || true
grep -E "DB_HOST" "$WP_CONFIG" | grep -q "$SQLIP" || die "wp-config DB_HOST does not contain Cloud SQL IP ${SQLIP} after edit. Inspect ${WP_CONFIG} (backup: ${WP_CONFIG}.bak-gsp306-original)."
grep -E "DB_NAME" "$WP_CONFIG" | grep -q "$DB_NAME" || die "wp-config DB_NAME read-back mismatch after edit."
grep -E "DB_USER" "$WP_CONFIG" | grep -q "$DB_USER" || die "wp-config DB_USER read-back mismatch after edit."
if command -v php >/dev/null 2>&1; then
  php -l "$WP_CONFIG" >/dev/null 2>&1 || die "wp-config.php fails php -l syntax check after edit; restore from ${WP_CONFIG}.bak-gsp306-original and report."
  log "wp-config.php php -l syntax OK."
else
  log "php CLI not present; skipped wp-config syntax check (read-backs above still enforced)."
fi

sudo systemctl restart apache2 2>/dev/null || sudo service apache2 restart || die "Apache restart failed."
# Enforced local check (bounded, one corrective restart).
local_ok=0; elapsed=0; restarted=0
while [[ "$elapsed" -lt 90 ]]; do
  for path in "/" "/wordpress/"; do
    code="$(curl -s -o /tmp/blog_local.html -w '%{http_code}' --max-time 10 "http://127.0.0.1${path}" || echo 000)"
    log "  [${elapsed}s/90s] local curl http://127.0.0.1${path} -> HTTP ${code}; markers: $(grep -oiE 'wp-content|wordpress|database connection' /tmp/blog_local.html 2>/dev/null | sort -u | tr '\n' ' ' || true)"
    if grep -qi "Error establishing a database connection" /tmp/blog_local.html 2>/dev/null; then
      sudo tail -n 20 /var/log/apache2/error.log 2>/dev/null || true
      die "Local WordPress reports a database connection error after reconfigure. wp-config backup: ${WP_CONFIG}.bak-gsp306-original"
    fi
    if [[ "$code" == "200" ]] && grep -qiE 'wp-content|wp-includes|wordpress' /tmp/blog_local.html; then local_ok=1; break; fi
  done
  [[ "$local_ok" -eq 1 ]] && break
  if [[ "$elapsed" -ge 30 && "$restarted" -eq 0 ]]; then
    restarted=1; log "Corrective action: restarting Apache once more..."
    sudo systemctl restart apache2 2>/dev/null || sudo service apache2 restart || true
  fi
  sleep 10; elapsed=$((elapsed + 10))
done
[[ "$local_ok" -eq 1 ]] || { sudo tail -n 20 /var/log/apache2/error.log 2>/dev/null || true; die "Local blog check did not pass within 90s (see Apache log above)."; }
log "Remote part complete (local blog check enforced)."
REMOTE_EOF
  chmod +x "$REMOTE_SCRIPT"
}

poll_ssh_ready() {
  local i=0
  for ((i=1; i<=12; i++)); do
    run_capture gcloud compute ssh "$BLOG_INSTANCE" --project="$PROJECT" --zone="$ZONE" --quiet --command="echo ssh-ok"
    if [[ "$RC_CODE" -eq 0 ]] && printf '%s' "$RC_OUT" | grep -q "ssh-ok"; then
      log "SSH to blog ready (attempt ${i})."
      return 0
    fi
    [[ "$i" -eq 1 ]] && warn "First SSH attempt stderr: ${RC_ERR}"
    log "SSH poll ${i}/12: not ready yet; waiting 15s ..."
    sleep 15
  done
  warn "SSH to blog not ready. Diagnostics:"
  gcloud compute instances describe "$BLOG_INSTANCE" --project="$PROJECT" --zone="$ZONE" --format="value(status,networkInterfaces[0].accessConfigs[0].natIP)" 2>/dev/null || true
  gcloud compute instances get-serial-port-output "$BLOG_INSTANCE" --project="$PROJECT" --zone="$ZONE" 2>/dev/null | tail -n 20 || true
  die "Cannot SSH to blog instance. Try the SSH button in the console once, then rerun."
}

task34_migrate_and_reconfigure() {
  log "Tasks 3-4: dump/import + wp-config reconfigure (runs on blog via SSH) ..."
  poll_ssh_ready
  write_remote_script
  gcloud compute scp "$REMOTE_SCRIPT" "${BLOG_INSTANCE}:/tmp/gsp306_remote.sh" \
    --project="$PROJECT" --zone="$ZONE" --quiet || die "SCP of remote script to blog failed."
  gcloud compute ssh "$BLOG_INSTANCE" --project="$PROJECT" --zone="$ZONE" --quiet \
    --command="bash /tmp/gsp306_remote.sh ${SQL_IP}" \
    || die "Remote migration script failed on blog. Read its [blog-remote] output above; wp-config backup is ${WP_CONFIG}.bak-gsp306-original on blog. Fix and rerun (resume-safe)."
  log "-> Click 'Check my progress' for Tasks 3 and 4 when ready (script continues to validation)."
}

# blog_fetch <url>: single request; sets BF_CODE BF_LOC BF_BODY(file)
BF_CODE=""; BF_LOC=""
blog_fetch() {
  local url="$1" hdr=""
  hdr="$(mktemp)"
  BF_CODE="$(curl -s -o "$BODY_FILE" -D "$hdr" -w '%{http_code}' --max-time 15 "$url" 2>/dev/null || echo 000)"
  BF_LOC="$(grep -i '^location:' "$hdr" | head -n1 | sed -E 's/^[Ll]ocation:[[:space:]]*//' | tr -d '\r' || true)"
  rm -f "$hdr"
}

task5_validate_blog() {
  log "Task 5: Validate blog responds on http://${BLOG_IP}/ ..."
  local i=0 verdict="" corrected=0
  BODY_FILE="$(mktemp /tmp/gsp306_blog.XXXXXX.html)"
  for ((i=1; i<=20; i++)); do
    blog_fetch "http://${BLOG_IP}/"
    verdict="$(classify_blog "$BF_CODE" "$BODY_FILE" "$BF_LOC")"
    log "Blog poll ${i}/20: GET / -> HTTP ${BF_CODE} redirect=${BF_LOC:-<none>} -> ${verdict}"
    if [[ "$verdict" == "PASS" ]]; then
      log "Task 5 OK: blog root serves WordPress via Cloud SQL."
      return 0
    fi
    if [[ "$verdict" == "PASS_REDIRECT" || "$BF_CODE" == 3* ]]; then
      # Follow the redirect target explicitly and enforce it.
      local target="$BF_LOC"
      case "$target" in
        http://*|https://*) : ;;
        /*) target="http://${BLOG_IP}${target}" ;;
        *) target="http://${BLOG_IP}/wordpress/" ;;
      esac
      blog_fetch "$target"
      verdict="$(classify_blog "$BF_CODE" "$BODY_FILE" "$BF_LOC")"
      log "Blog poll ${i}/20: GET ${target} -> HTTP ${BF_CODE} -> ${verdict}"
      if [[ "$verdict" == "PASS" ]]; then
        log "Task 5 OK: blog serves WordPress at ${target} via Cloud SQL."
        return 0
      fi
    else
      # Root answered but not WordPress yet: also enforce the /wordpress/ path.
      blog_fetch "http://${BLOG_IP}/wordpress/"
      verdict="$(classify_blog "$BF_CODE" "$BODY_FILE" "$BF_LOC")"
      log "Blog poll ${i}/20: GET /wordpress/ -> HTTP ${BF_CODE} -> ${verdict}"
      if [[ "$verdict" == "PASS" ]]; then
        log "Task 5 OK: blog serves WordPress at /wordpress/ via Cloud SQL."
        return 0
      fi
    fi
    if [[ "$verdict" == "FAIL_DB" ]]; then
      warn "WordPress reports a database connection error. Diagnostics follow; not waiting the full poll."
      break
    fi
    if [[ "$i" -eq 8 && "$corrected" -eq 0 ]]; then
      corrected=1
      log "Corrective action: restarting Apache on blog and re-checking Cloud SQL connectivity..."
      gcloud compute ssh "$BLOG_INSTANCE" --project="$PROJECT" --zone="$ZONE" --quiet --command="sudo systemctl restart apache2 || sudo service apache2 restart; MYSQL_PWD='Password1*' mysql -h ${SQL_IP} -u blogadmin -N -e 'SELECT COUNT(*) FROM wordpress.wp_posts;'" 2>&1 | sed 's/^/  blog: /' || warn "Corrective SSH reported an issue; continuing poll."
    fi
    sleep 15
  done
  warn "Blog validation did not pass. Diagnostics:"
  echo "--- last HTTP body snippet ---"; head -c 600 "$BODY_FILE" 2>/dev/null; echo
  local diag_err=""
  diag_err="$(mktemp)"
  if ! gcloud compute ssh "$BLOG_INSTANCE" --project="$PROJECT" --zone="$ZONE" --quiet --command="
    echo '--- wp-config DB lines ---'; grep -E \"DB_(NAME|USER|HOST)\" ${WP_CONFIG} || true
    echo '--- apache status ---'; (systemctl is-active apache2 || service apache2 status) 2>&1 | head -n 5
    echo '--- apache error log (last 20) ---'; sudo tail -n 20 /var/log/apache2/error.log 2>/dev/null || true
    echo '--- Cloud SQL connectivity from blog ---'; MYSQL_PWD='Password1*' mysql -h ${SQL_IP} -u blogadmin -N -e 'SELECT COUNT(*) FROM wordpress.wp_posts;' 2>&1 | head -n 5
  " 2>"$diag_err"; then
    warn "SSH diagnostics failed. Stderr: $(cat "$diag_err")"
  fi
  rm -f "$diag_err"
  die "Blog does not respond correctly yet (last verdict=${verdict:-unknown}, HTTP=${BF_CODE:-000}). Use diagnostics above, fix, rerun (resume-safe; import/config steps will be skipped if already done)."
}

main() {
  log "Starting GSP306 solution (${MARKER}). Lab manual: October 27, 2026."
  detect_project
  ensure_api sqladmin.googleapis.com
  ensure_api compute.googleapis.com
  cli_route SQL_CREATE sql instances create
  cli_route SQL_PATCH sql instances patch
  cli_route SQL_USERS sql users set-password
  cli_route COMPUTE_SSH compute ssh
  # Read-backs/polls depend on these CLI surfaces; fail early and clearly.
  for sub in "sql instances describe" "sql databases list" "sql users list" "compute instances list"; do
    if ! gcloud $sub --help >/dev/null 2>&1; then
      die "Required CLI surface missing in this gcloud build: gcloud ${sub}. The script's read-back gates depend on it; update gcloud (gcloud components update) and rerun."
    fi
  done
  log "Align-on-lab-open: Cloud SQL instance name/tier are not named in the lab text (script uses wordpress / MySQL 8.0); Task 2 checker route (API user list vs MySQL grant) and blog root vs /wordpress/ are both covered by read-backs below; watch the first run."
  discover_blog
  task1_create_sql
  task2_configure_db
  task3_authorize_blog
  task34_migrate_and_reconfigure
  task5_validate_blog
  log "All tasks done. Final read-back:"
  gcloud sql instances describe "$SQL_INSTANCE" --project="$PROJECT" --format="value(name,state,ipAddresses[0].ipAddress)" 2>/dev/null || true
  log "Now click 'Check my progress' for Tasks 1-5. Blog: http://${BLOG_IP}/ (WordPress under /wordpress/ if root redirects)."
  log "Congratulations - GSP306 complete (${MARKER})."
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
