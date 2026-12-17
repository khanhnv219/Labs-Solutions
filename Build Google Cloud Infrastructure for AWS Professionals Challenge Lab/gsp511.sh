#!/bin/bash
# GSP511 - Build Google Cloud Infrastructure for AWS Professionals: Challenge Lab
# Version marker: fix5-2026-12-17
# Lab: https://www.skills.google/focuses/60389?parent=catalog (course 687)
# Manual last updated 2026-11-18, lab last tested 2026-09-07 (checked 2026-12-14).
#
# Tasks 1-9, run straight through, resume-safe:
#   1-2. griffin-dev-vpc / griffin-prod-vpc (custom) + 2 subnets each + SSH firewalls
#   3.   Bastion griffin-bastion (e2-medium) with NICs in both mgmt subnets
#   4.   Cloud SQL MySQL griffin-dev-db + wordpress DB + wp_user (stormwind_rules)
#   5.   GKE griffin-dev (2 x e2-standard-4) in griffin-dev-wp
#   6.   wp-k8s files: wp-env.yaml secrets/volume + cloudsql-instance-credentials
#   7.   WordPress deployment + service; poll rollout, LB IP and HTTP installer
#   8.   Monitoring uptime check for the WordPress site (CLI or REST fallback)
#   9.   Grant roles/monitoring.editor to the second (additional engineer) user
#
# Fixed lab values are hardcoded. PROJECT_ID / REGION / ZONE are auto-detected
# (printed). Prompts are used only for panel values that cannot be detected
# (region/zone fallback, second-engineer email when IAM detection is ambiguous).

set -uo pipefail

MARKER="fix5-2026-12-17"
POLL_INTERVAL="${POLL_INTERVAL:-15}"
DEV_VPC="griffin-dev-vpc";  DEV_WP="griffin-dev-wp";    DEV_WP_RANGE="192.168.16.0/20"
DEV_MGMT="griffin-dev-mgmt"; DEV_MGMT_RANGE="192.168.32.0/20"
PROD_VPC="griffin-prod-vpc"; PROD_WP="griffin-prod-wp";  PROD_WP_RANGE="192.168.48.0/20"
PROD_MGMT="griffin-prod-mgmt"; PROD_MGMT_RANGE="192.168.64.0/20"
BASTION="griffin-bastion"
SQL_INSTANCE="griffin-dev-db"
CLUSTER="griffin-dev"
WP_USER="wp_user"; WP_PASSWORD="stormwind_rules"; WP_DB="wordpress"

echo "=== GSP511 solution ${MARKER} ==="

log()  { echo "[gsp511] $*"; }
warn() { echo "[gsp511][WARN] $*" >&2; }
die()  { echo "[gsp511][ERROR] $*" >&2; exit 1; }

# Sets the named variable in the CURRENT shell; EOF dies instead of
# looping forever on an empty value (read failure must not look like a
# wrong answer).
prompt_into() { # varname label regex
  local var="$1" label="$2" regex="$3" value=""
  while true; do
    if ! read -r -p "Enter ${label} (copy it from your lab panel/task text): " value; then
      die "Input ended (EOF) while waiting for ${label}. Re-run interactively and copy the value from your lab panel."
    fi
    if [[ "$value" =~ $regex ]]; then printf -v "$var" '%s' "$value"; return 0; fi
    warn "Value '${value}' does not look valid for ${label}; try again."
  done
}

norm_state() {
  local v="$1"
  v="$(printf '%s' "$v" | tr -d '[:space:]' | tr '[:lower:]' '[:upper:]')"
  v="${v#JOB_STATE_}"; v="${v#STATE_}"
  printf '%s' "$v"
}

run_create_or_exists() { # label command...
  local label="$1"; shift
  local err=""
  if err="$("$@" 2>&1 >/dev/null)"; then
    log "${label}: created."
    return 0
  fi
  if printf '%s' "$err" | grep -qiE 'ALREADY_EXISTS|already exists|status code 409|409 Conflict'; then
    log "${label}: already exists (resume); continuing to read-back verification."
    return 0
  fi
  warn "${label}: create FAILED. stderr:"
  printf '%s\n' "$err" >&2
  return 1
}

# Generic state poll: $1=label $2=getter-fn (sets POLL_STATE, prints raw
# stderr once) $3=success-state $4=terminal-fail regex $5=budget seconds.
# Normalized comparison, elapsed prints, fail-fast on terminal states and
# on 3 consecutive unreadable reads; never a bare silent "Unknown".
POLL_STATE=""
poll_state() {
  local label="$1" getter="$2" want="$3" terminal_re="$4" budget="${5:-600}"
  local start=$SECONDS unknown_streak=0
  while [ $((SECONDS - start)) -lt "$budget" ]; do
    "$getter" || true
    log "${label} poll (elapsed $((SECONDS-start))s/${budget}s): ${POLL_STATE}"
    [ "$POLL_STATE" = "$want" ] && return 0
    if printf '%s' "$POLL_STATE" | grep -Eq "^(${terminal_re})$"; then
      warn "${label} reached terminal state ${POLL_STATE}; stopping the poll early."
      return 1
    fi
    if [ "$POLL_STATE" = "UNKNOWN" ]; then
      unknown_streak=$((unknown_streak+1))
      [ "$unknown_streak" -ge 3 ] && { warn "${label} state unreadable 3 times in a row; stopping early."; return 1; }
    else
      unknown_streak=0
    fi
    sleep "$POLL_INTERVAL"
  done
  warn "${label} did not reach ${want} within ${budget}s (last: ${POLL_STATE})."
  return 1
}
# Getter factory body: describe -> normalized value(field); arg errors die
# fast, not-found maps to NOT_FOUND, anything else UNKNOWN with stderr shown.
describe_state() { # errfile command...
  local err_file="$1"; shift
  local out=""
  if out="$("$@" 2>"$err_file")"; then
    POLL_STATE="$(norm_state "$out")"
    [ -n "$POLL_STATE" ] || POLL_STATE="UNKNOWN"
    return 0
  fi
  if grep -qiE 'unrecognized arguments|invalid choice|unknown flag' "$err_file"; then
    cat "$err_file" >&2
    die "A describe command rejected its flags (see above); fix the CLI route before continuing."
  fi
  if grep -qiE 'not found|NOT_FOUND|404|does not exist' "$err_file"; then
    POLL_STATE="NOT_FOUND"; return 0
  fi
  warn "Describe failed: $(tail -n 2 "$err_file")"
  POLL_STATE="UNKNOWN"; return 1
}

REST_CODE=""; REST_BODY=""
rest_request() { # method url [json-body]
  local method="$1" url="$2" body="${3:-}"
  local tmp; tmp="$(mktemp)"
  if [ -n "$body" ]; then
    REST_CODE="$(curl -s -o "$tmp" -w '%{http_code}' -X "$method" -H "Authorization: Bearer ${ACCESS_TOKEN}" -H "Content-Type: application/json" -d "$body" "$url" || echo "000")"
  else
    REST_CODE="$(curl -s -o "$tmp" -w '%{http_code}' -X "$method" -H "Authorization: Bearer ${ACCESS_TOKEN}" "$url" || echo "000")"
  fi
  REST_BODY="$(cat "$tmp")"; rm -f "$tmp"
  case "$REST_CODE" in 2*) return 0;; esac
  return 1
}
rest_error_summary() {
  printf '%s' "$REST_BODY" | python3 -c '
import json,sys
try:
    d=json.load(sys.stdin); e=d.get("error",{})
    print(e.get("status",""), e.get("message","")[:300])
except Exception:
    print("(unparseable body)")
' 2>/dev/null || printf '(no body)'
}

iam_has_exact() { # role member
  gcloud projects get-iam-policy "$PROJECT_ID" --format=json 2>/dev/null | python3 -c '
import json,sys
role, member = sys.argv[1], sys.argv[2]
try:
    d=json.load(sys.stdin)
except Exception:
    sys.exit(1)
for b in d.get("bindings",[]):
    if b.get("role")==role and member in b.get("members",[]):
        sys.exit(0)
sys.exit(1)
' "$1" "$2"
}
grant_project_role() { # role member
  local role="$1" member="$2" err=""
  if iam_has_exact "$role" "$member"; then
    log "Resume: IAM binding already present: ${member} -> ${role}"
    return 0
  fi
  if err="$(gcloud projects add-iam-policy-binding "$PROJECT_ID" --member="$member" --role="$role" --condition=None 2>&1 >/dev/null)"; then
    log "IAM granted (--condition=None route): ${member} -> ${role}"
  elif printf '%s' "$err" | grep -qiE 'unrecognized arguments|no such option|unknown flag'; then
    log "Installed gcloud rejects --condition; retrying without the flag..."
    gcloud projects add-iam-policy-binding "$PROJECT_ID" --member="$member" --role="$role" >/dev/null \
      || die "IAM grant failed for ${member} -> ${role} (fallback route)."
    log "IAM granted (fallback route): ${member} -> ${role}"
  else
    printf '%s\n' "$err" >&2
    die "IAM grant failed for ${member} -> ${role}."
  fi
  local start=$SECONDS
  while [ $((SECONDS - start)) -lt 120 ]; do
    iam_has_exact "$role" "$member" && { log "IAM read-back confirmed after $((SECONDS-start))s: ${member} -> ${role}"; return 0; }
    sleep 10
  done
  die "IAM binding ${member} -> ${role} not visible after 120s propagation poll."
}

ensure_api() {
  local api="$1"
  # SIGPIPE-safe (sweep 2026-12-16): capture the list first; 'list | grep -qx' under pipefail false-negatives.
  local enabled; enabled="$(gcloud services list --enabled --project="$PROJECT_ID" \
       --filter="config.name=${api}" --format="value(config.name)" 2>/dev/null)" || true
  if grep -qx "$api" <<<"$enabled"; then
    log "API already enabled: ${api}"; return 0
  fi
  log "Enabling API: ${api}"
  if gcloud services enable "$api" --project="$PROJECT_ID" 2>/tmp/gsp511-api.err; then
    log "API enabled: ${api}"
  else
    warn "Could not enable ${api} (continuing; it may already work): $(tail -n 2 /tmp/gsp511-api.err 2>/dev/null)"
  fi
}

cli_has() {
  local cmd="$1" needle="${2:-}"
  # SIGPIPE-safe (sweep 2026-12-16): capture help first; '--help | grep -Eq' under pipefail false-negatives.
  if [ -n "$needle" ]; then
    local help; help="$($cmd --help 2>/dev/null)" || true
    grep -Eq "(^|[[:space:],])${needle}([=[:space:],]|$)" <<<"$help"
  else
    $cmd --help >/dev/null 2>&1
  fi
}

# ---------- project / region / zone ----------
PROJECT_ID="$(gcloud config get-value project 2>/dev/null || true)"
if [ -z "$PROJECT_ID" ] || [ "$PROJECT_ID" = "(unset)" ]; then
  prompt_into PROJECT_ID 'Project ID' '^[a-z][a-z0-9-]{4,28}[a-z0-9]$'
fi
export PROJECT_ID GOOGLE_CLOUD_PROJECT="$PROJECT_ID"
log "PROJECT_ID=${PROJECT_ID}"

REGION="$(gcloud config get-value compute/region 2>/dev/null || true)"
if [ -z "$REGION" ] || [ "$REGION" = "(unset)" ]; then
  prompt_into REGION 'region (panel value, e.g. us-east1)' '^[a-z]+-[a-z]+[0-9]+[a-z]?$'
fi
ZONE="$(gcloud config get-value compute/zone 2>/dev/null || true)"
if [ -z "$ZONE" ] || [ "$ZONE" = "(unset)" ]; then
  prompt_into ZONE 'zone (panel value, e.g. us-east1-b)' '^[a-z]+-[a-z]+[0-9]+-[a-z]$'
fi
export REGION ZONE
log "REGION=${REGION} ZONE=${ZONE}"
gcloud config set compute/region "$REGION" >/dev/null 2>&1 || true
gcloud config set compute/zone "$ZONE" >/dev/null 2>&1 || true

# ---------- CLI capability checks ----------
cli_has "gcloud compute networks create" "--subnet-mode" && log "CLI route: gcloud compute networks available." || warn "gcloud compute networks flags differ; documented flags will still be tried."
cli_has "gcloud container clusters create" "--machine-type" && log "CLI route: gcloud container clusters available." || warn "gcloud container clusters flags differ; documented flags will still be tried."
cli_has "gcloud sql instances create" "--database-version" && log "CLI route: gcloud sql instances available." || warn "gcloud sql flags differ; documented flags will still be tried."
if cli_has "gcloud monitoring uptime create"; then
  UPTIME_ROUTE="cli"; log "CLI route: gcloud monitoring uptime create available."
else
  UPTIME_ROUTE="rest"; log "CLI route: gcloud monitoring uptime create NOT available; Task 8 will use the Monitoring REST API fallback."
fi
if command -v kubectl >/dev/null 2>&1; then
  log "kubectl found: $(command -v kubectl)"
else
  warn "kubectl not found; trying gcloud components install kubectl."
  gcloud components install kubectl -q || die "kubectl is required for Tasks 6-7 and could not be installed."
fi

for api in compute.googleapis.com container.googleapis.com sqladmin.googleapis.com \
           monitoring.googleapis.com iam.googleapis.com servicenetworking.googleapis.com; do
  ensure_api "$api"
done

# ---------- Tasks 1-2: VPCs + subnets + SSH firewalls ----------
ensure_vpc() {
  local vpc="$1" wp="$2" wp_range="$3" mgmt="$4" mgmt_range="$5"
  if gcloud compute networks describe "$vpc" --format="value(name)" >/dev/null 2>&1; then
    log "Resume: VPC already exists: ${vpc}"
  else
    log "Creating VPC ${vpc} (custom subnet mode)"
    run_create_or_exists "VPC ${vpc}" gcloud compute networks create "$vpc" --subnet-mode=custom --project="$PROJECT_ID" \
      || die "VPC creation failed: ${vpc}"
  fi
  # Enforce checker-visible subnet mode (an auto-mode VPC fails the task).
  # gcloud exposes the field as x_gcloud_subnet_mode; value(subnetMode) reads
  # empty. Try the real field first, then a recursive JSON parse. A genuinely
  # AUTO mode dies; an unreadable mode only warns (the VPC was created above
  # with --subnet-mode=custom, or pre-existed and its subnets are verified next).
  local mode
  mode="$(norm_state "$(gcloud compute networks describe "$vpc" --format="value(x_gcloud_subnet_mode)" 2>/dev/null || true)")"
  if [ -z "$mode" ]; then
    mode="$(gcloud compute networks describe "$vpc" --format=json 2>/dev/null | python3 -c '
import json,sys
def find(o):
    if isinstance(o,dict):
        for k,v in o.items():
            if k.lower() in ("x_gcloud_subnet_mode","subnetmode") and isinstance(v,str): return v
            r=find(v)
            if r: return r
    if isinstance(o,list):
        for v in o:
            r=find(v)
            if r: return r
    return ""
try: print(find(json.load(sys.stdin)).upper())
except Exception: print("")
' 2>/dev/null || true)"
  fi
  case "$mode" in
    CUSTOM) log "VPC ${vpc} subnetMode verified: CUSTOM" ;;
    AUTO) die "VPC ${vpc} subnetMode is AUTO, expected CUSTOM. Fix it in the console and re-run." ;;
    *) warn "VPC ${vpc} subnetMode unreadable via CLI; continuing (created with --subnet-mode=custom; subnets verified below)." ;;
  esac
  local subnet range existing
  for pair in "${wp}:${wp_range}" "${mgmt}:${mgmt_range}"; do
    subnet="${pair%%:*}"; range="${pair##*:}"
    existing="$(gcloud compute networks subnets describe "$subnet" --region="$REGION" --format="value(ipCidrRange)" 2>/dev/null || true)"
    if [ -n "$existing" ]; then
      if [ "$existing" = "$range" ]; then
        log "Resume: subnet ${subnet} already exists with ${range}."
      else
        die "Subnet ${subnet} exists with range ${existing}, expected ${range}. Fix it in the console (delete/recreate would break later checks) and re-run."
      fi
    else
      log "Creating subnet ${subnet} ${range} in ${REGION}"
      run_create_or_exists "Subnet ${subnet}" gcloud compute networks subnets create "$subnet" --network="$vpc" \
        --region="$REGION" --range="$range" --project="$PROJECT_ID" \
        || die "Subnet creation failed: ${subnet}"
      existing="$(gcloud compute networks subnets describe "$subnet" --region="$REGION" --format="value(ipCidrRange)")"
      [ "$existing" = "$range" ] || die "Subnet ${subnet} read-back range '${existing}' != '${range}'."
    fi
  done
  local fw="${vpc}-allow-ssh"
  if gcloud compute firewall-rules describe "$fw" --format="value(name)" >/dev/null 2>&1; then
    log "Resume: firewall already exists: ${fw}"
  else
    log "Creating firewall ${fw} (tcp:22 to tag 'bastion')"
    run_create_or_exists "Firewall ${fw}" gcloud compute firewall-rules create "$fw" --network="$vpc" \
      --allow=tcp:22 --source-ranges=0.0.0.0/0 --target-tags=bastion \
      --project="$PROJECT_ID" || die "Firewall creation failed: ${fw}"
  fi
  enforce_firewall "$fw" "$vpc"
  gcloud compute networks subnets list --network="$vpc" --format="table(name,region,ipCidrRange)" | sed 's/^/    /'
}

# Read back and enforce the SSH firewall shape; repair via update when the
# existing rule drifted (DENY/disabled/wrong ranges can never pass).
enforce_firewall() { # fw vpc
  local fw="$1" vpc="$2" json verdict
  json="$(gcloud compute firewall-rules describe "$fw" --format=json)" || die "Firewall ${fw} not readable."
  verdict="$(printf '%s' "$json" | python3 -c '
import json,sys
d=json.load(sys.stdin)
problems=[]
if d.get("direction","INGRESS")!="INGRESS": problems.append("direction="+str(d.get("direction")))
if d.get("disabled"): problems.append("disabled=true")
allowed=d.get("allowed",[])
tcp22=any(a.get("IPProtocol")=="tcp" and "22" in [str(p) for p in a.get("ports",[])] for a in allowed)
if not tcp22: problems.append("no tcp:22 allow")
if "0.0.0.0/0" not in d.get("sourceRanges",[]): problems.append("sourceRanges missing 0.0.0.0/0")
if "bastion" not in d.get("targetTags",[]): problems.append("targetTags missing bastion")
print(";".join(problems) if problems else "OK")
')"
  if [ "$verdict" != "OK" ]; then
    warn "Firewall ${fw} drifted (${verdict}); repairing via update."
    gcloud compute firewall-rules update "$fw" --allow=tcp:22 --source-ranges=0.0.0.0/0 --target-tags=bastion --no-disabled >/dev/null \
      || die "Firewall repair failed for ${fw}."
    json="$(gcloud compute firewall-rules describe "$fw" --format=json)"
    verdict="$(printf '%s' "$json" | python3 -c '
import json,sys
d=json.load(sys.stdin)
allowed=d.get("allowed",[])
tcp22=any(a.get("IPProtocol")=="tcp" and "22" in [str(p) for p in a.get("ports",[])] for a in allowed)
print("OK" if (tcp22 and not d.get("disabled") and "0.0.0.0/0" in d.get("sourceRanges",[]) and "bastion" in d.get("targetTags",[])) else "BAD")
')"
    [ "$verdict" = "OK" ] || die "Firewall ${fw} still wrong after repair."
  fi
  log "Firewall ${fw} verified: INGRESS tcp:22 from 0.0.0.0/0 to tag bastion, enabled."
}

log "--- Task 1: development VPC ---"
ensure_vpc "$DEV_VPC" "$DEV_WP" "$DEV_WP_RANGE" "$DEV_MGMT" "$DEV_MGMT_RANGE"
echo ">>> Task 1 ready: click 'Check my progress' for 'Create development VPC manually'."
log "--- Task 2: production VPC ---"
ensure_vpc "$PROD_VPC" "$PROD_WP" "$PROD_WP_RANGE" "$PROD_MGMT" "$PROD_MGMT_RANGE"
echo ">>> Task 2 ready: click 'Check my progress' for 'Create production VPC manually'."

# ---------- Task 3: bastion ----------
log "--- Task 3: bastion host ${BASTION} ---"
get_instance_status() {
  describe_state /tmp/gsp511-inst.err gcloud compute instances describe "$BASTION" --zone="$ZONE" --format="value(status)"
}
get_instance_status || true
if [ "$POLL_STATE" != "NOT_FOUND" ]; then
  log "Resume: bastion already exists (state ${POLL_STATE}); validating shape."
else
  log "Creating bastion ${BASTION} (e2-medium, ${ZONE}, NICs: ${DEV_MGMT} + ${PROD_MGMT})"
  run_create_or_exists "Bastion ${BASTION}" gcloud compute instances create "$BASTION" \
    --zone="$ZONE" --machine-type=e2-medium \
    --image-family=debian-12 --image-project=debian-cloud \
    --network-interface="subnet=${DEV_MGMT}" \
    --network-interface="subnet=${PROD_MGMT},no-address" \
    --tags=bastion --project="$PROJECT_ID" \
    || die "Bastion creation failed."
fi
if ! poll_state "Bastion" get_instance_status RUNNING "TERMINATED|STOPPED" 450; then
  gcloud compute instances describe "$BASTION" --zone="$ZONE" 2>&1 | head -n 60
  die "Bastion is not RUNNING; see diagnostics above."
fi
# Enforce checker-visible bastion shape: machine type, tag, both mgmt NICs
# (subnetwork values are full paths; match on the short-name suffix).
gcloud compute instances describe "$BASTION" --zone="$ZONE" --format=json > /tmp/gsp511-bastion.json \
  || die "Bastion not readable after RUNNING."
python3 - "$DEV_MGMT" "$PROD_MGMT" <<'PYEOF' || die "Bastion shape mismatch (see above); fix it in the console and re-run."
import json, sys
d = json.load(open("/tmp/gsp511-bastion.json"))
problems = []
mt = d.get("machineType","").rsplit("/",1)[-1]
if mt != "e2-medium": problems.append(f"machineType={mt}")
tags = d.get("tags",{}).get("items",[])
if "bastion" not in tags: problems.append(f"tags={tags}")
subs = [ni.get("subnetwork","").rsplit("/",1)[-1] for ni in d.get("networkInterfaces",[])]
for want in sys.argv[1:3]:
    if want not in subs: problems.append(f"missing NIC subnet {want} (have {subs})")
print("Bastion NIC subnets:", subs)
if problems:
    print("MISMATCH:", "; ".join(problems)); sys.exit(1)
print("Bastion shape verified: e2-medium, tag bastion, both mgmt NICs.")
PYEOF
BASTION_IP="$(gcloud compute instances describe "$BASTION" --zone="$ZONE" --format="value(networkInterfaces[0].accessConfigs[0].natIP)" 2>/dev/null || true)"
log "Bastion external IP: ${BASTION_IP:-none}"
log "Testing SSH (bounded, non-interactive)..."
if timeout 120 gcloud compute ssh "$BASTION" --zone="$ZONE" --command="echo bastion-ssh-ok; hostname" \
     --ssh-flag="-o StrictHostKeyChecking=no" --ssh-flag="-o BatchMode=yes" >/tmp/gsp511-ssh.out 2>/tmp/gsp511-ssh.err && grep -q "bastion-ssh-ok" /tmp/gsp511-ssh.out; then
  log "SSH test passed."
else
  warn "SSH test did not confirm yet (instance may still be booting SSH): $(tail -n 3 /tmp/gsp511-ssh.err 2>/dev/null). The NIC/firewall setup above is what the checker needs; retry SSH in a minute."
fi
echo ">>> Task 3 ready: click 'Check my progress' for 'Create bastion host'."

# ---------- Task 4: Cloud SQL ----------
log "--- Task 4: Cloud SQL ${SQL_INSTANCE} ---"
get_sql_state() {
  describe_state /tmp/gsp511-sql.err gcloud sql instances describe "$SQL_INSTANCE" --format="value(state)"
}
get_sql_state || true
if [ "$POLL_STATE" != "NOT_FOUND" ]; then
  log "Resume: Cloud SQL instance already exists: ${SQL_INSTANCE} (state ${POLL_STATE})"
else
  log "Creating MySQL instance ${SQL_INSTANCE} in ${REGION} (MYSQL_8_0, db-n1-standard-1)"
  run_create_or_exists "Cloud SQL ${SQL_INSTANCE}" gcloud sql instances create "$SQL_INSTANCE" \
    --database-version=MYSQL_8_0 --tier=db-n1-standard-1 \
    --region="$REGION" --project="$PROJECT_ID" \
    || die "Cloud SQL creation failed."
fi
if ! poll_state "Cloud SQL" get_sql_state RUNNABLE "FAILED|SUSPENDED" 900; then
  gcloud sql instances describe "$SQL_INSTANCE" 2>&1 | head -n 60
  gcloud sql operations list --instance="$SQL_INSTANCE" --limit=5 2>&1 | head -n 20
  die "Cloud SQL is not RUNNABLE; see diagnostics above."
fi
# Enforce checker-visible instance attributes.
gcloud sql instances describe "$SQL_INSTANCE" --format=json > /tmp/gsp511-sql.json || die "Cloud SQL instance not readable."
python3 - "$REGION" <<'PYEOF' || die "Cloud SQL shape mismatch (see above); fix it in the console and re-run."
import json, sys
d = json.load(open("/tmp/gsp511-sql.json"))
problems = []
if d.get("databaseVersion") != "MYSQL_8_0": problems.append("databaseVersion=" + str(d.get("databaseVersion")))
tier = d.get("settings",{}).get("tier","")
if tier != "db-n1-standard-1": problems.append("tier=" + str(tier))
if d.get("region") != sys.argv[1]: problems.append("region=" + str(d.get("region")))
if problems:
    print("MISMATCH:", "; ".join(problems)); sys.exit(1)
print("Cloud SQL shape verified: MYSQL_8_0, db-n1-standard-1, region", sys.argv[1])
PYEOF
SQL_CONNECTION="$(gcloud sql instances describe "$SQL_INSTANCE" --format="value(connectionName)")"
log "Instance connection name: ${SQL_CONNECTION}"

# Equivalent of the lab SQL (CREATE DATABASE / CREATE USER ...@% / GRANT) via
# the Cloud SQL Admin API; read back after each change.
# SIGPIPE-safe (sweep 2026-12-16): capture lists first; 'list | grep -qx' under pipefail false-negatives.
db_list="$(gcloud sql databases list --instance="$SQL_INSTANCE" --format="value(name)" 2>/dev/null)" || true
if grep -qx "$WP_DB" <<<"$db_list"; then
  log "Resume: database '${WP_DB}' already exists."
else
  run_create_or_exists "Database ${WP_DB}" gcloud sql databases create "$WP_DB" --instance="$SQL_INSTANCE" || die "Database creation failed."
fi
user_list="$(gcloud sql users list --instance="$SQL_INSTANCE" --format="value(name)" 2>/dev/null)" || true
if grep -qx "$WP_USER" <<<"$user_list"; then
  log "Resume: user '${WP_USER}' already exists; enforcing the lab password + host."
  # A pre-existing user with a drifted password silently breaks WordPress;
  # passwords cannot be read back, so set the lab value unconditionally.
  gcloud sql users set-password "$WP_USER" --instance="$SQL_INSTANCE" --host="%" --password="$WP_PASSWORD" >/dev/null \
    || die "Could not set the lab password for ${WP_USER}."
else
  run_create_or_exists "User ${WP_USER}" gcloud sql users create "$WP_USER" --instance="$SQL_INSTANCE" --host="%" --password="$WP_PASSWORD" \
    || die "User creation failed."
fi
gcloud sql users list --instance="$SQL_INSTANCE" --format=json | python3 -c '
import json,sys
users=json.load(sys.stdin)
ok=any(u.get("name")==sys.argv[1] and u.get("host")=="%" for u in users)
print("wp_user host % verified" if ok else "wp_user with host % NOT found: " + str([(u.get("name"),u.get("host")) for u in users]))
sys.exit(0 if ok else 1)
' "$WP_USER" || die "User ${WP_USER} with host % could not be verified."
log "Databases:"; gcloud sql databases list --instance="$SQL_INSTANCE" --format="value(name)" | sed 's/^/    /'
log "Users:"; gcloud sql users list --instance="$SQL_INSTANCE" --format="table(name,host)" | sed 's/^/    /'
echo ">>> Task 4 ready: click 'Check my progress' for 'Create and configure Cloud SQL Instance'."

# ---------- Task 5: GKE cluster ----------
log "--- Task 5: GKE cluster ${CLUSTER} ---"
get_cluster_status() {
  describe_state /tmp/gsp511-cluster.err gcloud container clusters describe "$CLUSTER" --zone="$ZONE" --format="value(status)"
}
get_cluster_status || true
if [ "$POLL_STATE" != "NOT_FOUND" ]; then
  log "Resume: cluster already exists: ${CLUSTER} (status ${POLL_STATE})"
else
  log "Creating cluster ${CLUSTER} (2 x e2-standard-4, ${DEV_WP}, ${ZONE})"
  run_create_or_exists "Cluster ${CLUSTER}" gcloud container clusters create "$CLUSTER" \
    --zone="$ZONE" --num-nodes=2 --machine-type=e2-standard-4 \
    --network="$DEV_VPC" --subnetwork="$DEV_WP" --enable-ip-alias \
    --project="$PROJECT_ID" || die "Cluster creation failed."
fi
if ! poll_state "Cluster" get_cluster_status RUNNING "ERROR" 900; then
  gcloud container clusters describe "$CLUSTER" --zone="$ZONE" 2>&1 | head -n 60
  gcloud container operations list --zone="$ZONE" --limit=5 2>&1 | head -n 20
  die "Cluster is not RUNNING; see diagnostics above."
fi
# Enforce checker-visible cluster shape; node count is repairable by resize.
gcloud container clusters describe "$CLUSTER" --zone="$ZONE" --format=json > /tmp/gsp511-cluster.json || die "Cluster not readable."
CLUSTER_VERDICT="$(python3 - "$DEV_VPC" "$DEV_WP" <<'PYEOF'
import json, sys
d = json.load(open("/tmp/gsp511-cluster.json"))
problems = []
net = d.get("network","").rsplit("/",1)[-1]
sub = d.get("subnetwork","").rsplit("/",1)[-1]
if net != sys.argv[1]: problems.append("network=" + net)
if sub != sys.argv[2]: problems.append("subnetwork=" + sub)
pools = d.get("nodePools",[])
mt = pools[0].get("config",{}).get("machineType","") if pools else ""
if mt != "e2-standard-4": problems.append("machineType=" + mt)
nodes = d.get("currentNodeCount", 0)
print("NODES=" + str(nodes))
if problems: print("MISMATCH: " + "; ".join(problems))
PYEOF
)"
printf '%s\n' "$CLUSTER_VERDICT" | sed 's/^/    /'
printf '%s' "$CLUSTER_VERDICT" | grep -q '^MISMATCH' && die "Cluster shape mismatch (see above); fix it in the console and re-run."
NODE_COUNT="$(printf '%s' "$CLUSTER_VERDICT" | sed -n 's/^NODES=//p')"
if [ "${NODE_COUNT:-0}" != "2" ]; then
  warn "Cluster has ${NODE_COUNT} node(s), expected 2; resizing."
  gcloud container clusters resize "$CLUSTER" --zone="$ZONE" --num-nodes=2 --quiet >/dev/null \
    || die "Cluster resize failed."
  poll_state "Cluster" get_cluster_status RUNNING "ERROR" 600 || die "Cluster not RUNNING after resize."
fi
log "Cluster shape verified: ${DEV_VPC}/${DEV_WP}, e2-standard-4, 2 nodes."
gcloud container clusters get-credentials "$CLUSTER" --zone="$ZONE" --project="$PROJECT_ID" \
  || die "get-credentials failed."
kubectl get nodes -o wide | sed 's/^/    /'
echo ">>> Task 5 ready: click 'Check my progress' for 'Create Kubernetes cluster'."

# ---------- Task 6: prepare cluster ----------
log "--- Task 6: prepare Kubernetes cluster (wp-k8s) ---"
WPDIR="$HOME/wp-k8s"
mkdir -p "$WPDIR"
if [ -f "$WPDIR/wp-env.yaml" ] && [ -f "$WPDIR/wp-deployment.yaml" ] && [ -f "$WPDIR/wp-service.yaml" ]; then
  log "Resume: wp-k8s files already present in ${WPDIR}; skipping copy."
else
  log "Copying gs://spls/gsp511/wp-k8s/* to ${WPDIR}/"
  if ! gcloud storage cp -r "gs://spls/gsp511/wp-k8s/*" "$WPDIR/" 2>/tmp/gsp511-cp.err; then
    warn "gcloud storage cp failed, falling back to gsutil: $(tail -n 2 /tmp/gsp511-cp.err 2>/dev/null)"
    gsutil -m cp -r "gs://spls/gsp511/wp-k8s/*" "$WPDIR/" || die "Could not copy wp-k8s files."
  fi
fi
log "wp-k8s files:"; ls -1 "$WPDIR" | sed 's/^/    /'
for f in wp-env.yaml wp-deployment.yaml wp-service.yaml; do
  [ -f "$WPDIR/$f" ] || die "Expected file missing after copy: $WPDIR/$f (runtime list above shows what the lab actually provided)."
done
cd "$WPDIR" || die "Cannot cd to $WPDIR"

log "wp-env.yaml credential lines before edit:"
grep -ni "username\|password\|wp_user\|stormwind" wp-env.yaml | sed 's/^/    /' || true
# Canonicalising patcher (GENAI160 lesson): rewrite the WHOLE credential
# value for username/password keys whatever placeholder form it takes
# (YOUR_*, <...>, bare USERNAME/PASSWORD tokens, ${VAR:-default} env
# defaults, already-correct values), then validate on EVERY path —
# including "already correct" — that both lab values are present, no
# placeholder token remains, and the file still parses as YAML-ish
# key/value structure. Presence of a marker string never proves validity.
patch_wp_env() {
  python3 - "$WP_USER" "$WP_PASSWORD" <<'PYEOF'
import re, sys
user, password = sys.argv[1], sys.argv[2]
path = "wp-env.yaml"
text = open(path).read()
orig = text
def canonicalise(text, key, value):
    # Match "key: <anything>" or "key=<anything>" lines (any quoting),
    # plus bare-token placeholder values on the key's line.
    pat = re.compile(r"(?im)^([ \t\-]*" + key + r"[ \t]*[:=][ \t]*).*$")
    if pat.search(text):
        return pat.sub(lambda m: m.group(1) + value, text), True
    return text, False
text, u_ok = canonicalise(text, r"username", user)
text, p_ok = canonicalise(text, r"password", password)
if not (u_ok and p_ok):
    print(f"PATCH-FAIL: username key found={u_ok} password key found={p_ok}")
    sys.exit(2)
# Validate the whole patched file, every path.
placeholders = ["YOUR_USERNAME", "YOUR_PASSWORD", "<username>", "<password>"]
leftovers = [t for t in placeholders if t in text]
if re.search(r"(?im)^[ \t\-]*(username|password)[ \t]*[:=][ \t]*(USERNAME|PASSWORD)[ \t]*$", text):
    leftovers.append("bare USERNAME/PASSWORD token")
if leftovers:
    print("PATCH-FAIL: placeholder tokens remain:", leftovers); sys.exit(2)
if user not in text or password not in text:
    print("PATCH-FAIL: lab values missing after patch"); sys.exit(2)
# Structural sanity: every non-empty, non-comment line must look like
# YAML (key:, - item, or indented continuation) — catches a mangled file.
for i, line in enumerate(text.splitlines(), 1):
    s = line.strip()
    if not s or s.startswith("#") or s == "---":
        continue
    if not re.match(r"^(-\s+)?[A-Za-z0-9_\-\.]+\s*(:|-|\|)", s) and not line.startswith((" ", "\t")):
        print(f"PATCH-FAIL: line {i} does not look like YAML: {line!r}"); sys.exit(2)
if text != orig:
    open(path, "w").write(text)
    print("wp-env.yaml patched and validated.")
else:
    print("wp-env.yaml already canonical; validated anyway.")
PYEOF
}
if ! patch_wp_env; then
  warn "Could not auto-fill wp-env.yaml credentials. File content:"
  cat wp-env.yaml
  echo "Manual step: edit wp-env.yaml so username=${WP_USER} and password=${WP_PASSWORD}, then press Enter to continue."
  if ! read -r -p "Press Enter after editing wp-env.yaml: " _; then
    die "Input ended (EOF) at the manual wp-env.yaml step. Edit the file and re-run."
  fi
  patch_wp_env || die "wp-env.yaml still does not validate with ${WP_USER}/${WP_PASSWORD}."
fi
kubectl apply -f wp-env.yaml || die "kubectl apply wp-env.yaml failed."
# Read-back: the applied objects must exist. PVC binding (fix5, live failure
# 2026-12-17): GKE's default StorageClasses use WaitForFirstConsumer, so the
# WordPress PVC stays Pending until the Task 7 deployment's pod is scheduled
# against it — it can NEVER reach Bound at this point. Requiring Bound here
# (fix4) died after 180s on a healthy setup. Correct contract: the PVC must
# exist and not be Lost; Pending is expected and fine. The Bound requirement
# moves to Task 7, after the deployment is applied.
kubectl get secrets,pvc 2>/dev/null | sed 's/^/    /' || true
PVC_NAMES="$(kubectl get pvc -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null || true)"
if [ -n "$PVC_NAMES" ]; then
  while IFS= read -r pvc_name; do
    [ -n "$pvc_name" ] || continue
    pvc_phase="$(kubectl get pvc "$pvc_name" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    pvc_sc="$(kubectl get pvc "$pvc_name" -o jsonpath='{.spec.storageClassName}' 2>/dev/null || true)"
    sc_mode=""
    [ -n "$pvc_sc" ] && sc_mode="$(kubectl get storageclass "$pvc_sc" -o jsonpath='{.volumeBindingMode}' 2>/dev/null || true)"
    case "$pvc_phase" in
      Bound) log "PVC ${pvc_name}: Bound." ;;
      Pending) log "PVC ${pvc_name}: Pending (storageClass=${pvc_sc:-default} bindingMode=${sc_mode:-unknown}) — expected until the Task 7 pod is scheduled; Bound is enforced after the deployment is applied." ;;
      Lost) kubectl describe pvc "$pvc_name" 2>&1 | tail -n 20; die "PVC ${pvc_name} is Lost." ;;
      *) warn "PVC ${pvc_name}: phase unreadable ('${pvc_phase}'); continuing — Task 7 enforces Bound." ;;
    esac
  done <<<"$PVC_NAMES"
else
  warn "No PVC found after applying wp-env.yaml; Task 7 will surface any volume problem."
fi

PROXY_SA="cloud-sql-proxy@${PROJECT_ID}.iam.gserviceaccount.com"
if gcloud iam service-accounts describe "$PROXY_SA" --format="value(email)" >/dev/null 2>&1; then
  log "Pre-provisioned service account confirmed: ${PROXY_SA}"
else
  die "Service account ${PROXY_SA} not found. The lab says it was already set up; list accounts with: gcloud iam service-accounts list"
fi
if kubectl get secret cloudsql-instance-credentials >/dev/null 2>&1; then
  log "Resume: secret cloudsql-instance-credentials already exists; skipping key creation."
else
  # Key material lives in a private temp dir removed on ANY exit path.
  KEYDIR="$(mktemp -d)"; chmod 700 "$KEYDIR"
  trap 'rm -rf "$KEYDIR"' EXIT
  gcloud iam service-accounts keys create "$KEYDIR/key.json" --iam-account="$PROXY_SA" \
    || die "Service account key creation failed."
  kubectl create secret generic cloudsql-instance-credentials --from-file "$KEYDIR/key.json" \
    --dry-run=client -o yaml | kubectl apply -f - || die "Secret creation failed."
  rm -rf "$KEYDIR"; trap - EXIT
  log "Secret cloudsql-instance-credentials created (local key removed)."
fi
secret_data="$(kubectl get secret cloudsql-instance-credentials -o jsonpath='{.data}' 2>/dev/null)" || true
grep -q 'key.json' <<<"$secret_data" \
  || die "Secret cloudsql-instance-credentials exists but has no key.json entry."
echo ">>> Task 6 ready: click 'Check my progress' for 'Prepare the Kubernetes cluster'."

# ---------- Task 7: WordPress deployment ----------
log "--- Task 7: WordPress deployment ---"
# Canonicalising connection-name patcher: replace every placeholder form
# (YOUR_SQL_INSTANCE, <...>, ${...} defaults, bare INSTANCE_CONNECTION_NAME
# token) and validate on every path that the real connection name is
# present and no placeholder remains.
python3 - "$SQL_CONNECTION" <<'PYEOF' || die "wp-deployment.yaml connection-name patch/validation failed; inspect the file and re-run."
import re, sys
conn = sys.argv[1]
path = "wp-deployment.yaml"
text = open(path).read()
orig = text
patterns = [r"YOUR_SQL_INSTANCE", r"<[^>\n]*INSTANCE[^>\n]*>", r"\$\{[^}]*INSTANCE[^}]*\}",
            r"(?<![A-Za-z0-9_\-])INSTANCE_CONNECTION_NAME(?![A-Za-z0-9_\-])"]
for pat in patterns:
    text = re.sub(pat, conn, text)
if conn not in text:
    print("PATCH-FAIL: connection name not present after patch"); sys.exit(2)
leftovers = [p for p in ["YOUR_SQL_INSTANCE", "INSTANCE_CONNECTION_NAME"] if p in text]
if leftovers:
    print("PATCH-FAIL: placeholders remain:", leftovers); sys.exit(2)
if text != orig:
    open(path, "w").write(text)
    print("wp-deployment.yaml patched and validated.")
else:
    print("wp-deployment.yaml already carries the connection name; validated anyway.")
PYEOF
kubectl apply -f wp-deployment.yaml || die "kubectl apply wp-deployment.yaml failed."
kubectl apply -f wp-service.yaml || die "kubectl apply wp-service.yaml failed."
# Read-back: service must be LoadBalancer on port 80.
SVC_JSON="$(kubectl get svc -o json)" || die "Could not read services back."
WP_SVC="$(printf '%s' "$SVC_JSON" | python3 -c '
import json,sys
d=json.load(sys.stdin)
svcs=d.get("items",[])
lb=[s for s in svcs if s.get("spec",{}).get("type")=="LoadBalancer"]
named=[s for s in lb if "wordpress" in s.get("metadata",{}).get("name","") or "wp" in s.get("metadata",{}).get("name","")]
pick=(named or lb or svcs or [{}])[0]
print(pick.get("metadata",{}).get("name",""))
')"
[ -n "$WP_SVC" ] || die "No service found after apply."
SVC_TYPE="$(kubectl get svc "$WP_SVC" -o jsonpath='{.spec.type}')"
SVC_PORT="$(kubectl get svc "$WP_SVC" -o jsonpath='{.spec.ports[0].port}')"
log "WordPress service: ${WP_SVC} type=${SVC_TYPE} port=${SVC_PORT}"
[ "$SVC_TYPE" = "LoadBalancer" ] && [ "$SVC_PORT" = "80" ] \
  || die "Service ${WP_SVC} is ${SVC_TYPE}:${SVC_PORT}, expected LoadBalancer:80."

# PVC Bound is enforced HERE (fix5): with WaitForFirstConsumer the claim only
# binds once the deployment's pod is scheduled, which needs the deployment
# applied first. Poll every PVC by name; a provisioning failure surfaces in
# describe/events long before the budget ends, so check events at 120s and
# stop early on a hard provisioning error instead of waiting out the clock.
poll_pvcs_bound() {
  local budget="${1:-300}" start=$SECONDS names="" phase="" all_bound=1 checked_events=0
  names="$(kubectl get pvc -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null || true)"
  [ -n "$names" ] || { log "No PVCs to bind; skipping PVC poll."; return 0; }
  while [ $((SECONDS - start)) -lt "$budget" ]; do
    all_bound=1
    while IFS= read -r pvc_name; do
      [ -n "$pvc_name" ] || continue
      phase="$(kubectl get pvc "$pvc_name" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
      log "PVC poll (elapsed $((SECONDS-start))s/${budget}s): ${pvc_name} phase=${phase:-unreadable}"
      [ "$phase" = "Bound" ] || all_bound=0
      if [ "$phase" = "Lost" ]; then
        kubectl describe pvc "$pvc_name" 2>&1 | tail -n 25
        die "PVC ${pvc_name} is Lost."
      fi
    done <<<"$names"
    [ "$all_bound" = "1" ] && { log "All PVCs Bound."; return 0; }
    if [ "$checked_events" = "0" ] && [ $((SECONDS-start)) -ge 120 ]; then
      checked_events=1
      local ev; ev="$(kubectl get events --field-selector reason=ProvisioningFailed -o jsonpath='{range .items[*]}{.message}{"\n"}{end}' 2>/dev/null || true)"
      if [ -n "$ev" ]; then
        warn "PVC provisioning is failing (not just slow): ${ev}"
        kubectl describe pvc 2>&1 | tail -n 30
        die "PVC provisioning failed; see events above."
      fi
      log "PVC still Pending at 120s but no ProvisioningFailed events; pod scheduling/provisioning may still be in flight."
    fi
    sleep 10
  done
  warn "PVC(s) did not reach Bound in ${budget}s. Diagnostics:"
  kubectl get pvc,pods -o wide 2>&1 | head -n 30
  kubectl describe pvc 2>&1 | tail -n 30
  kubectl get events --sort-by=.lastTimestamp 2>&1 | tail -n 15
  return 1
}
poll_pvcs_bound 300 || die "WordPress PVC did not bind after the deployment was applied; see diagnostics above."

get_lb_ip() {
  kubectl get svc "$WP_SVC" -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null | tr -d '[:space:]'
}
get_http_code() {
  # Normalised (sweep 2026-12-16): curl -w already prints 000 on transport
  # failure AND exits nonzero, so '|| echo 000' produced '000000'. Capture,
  # then validate to exactly one 3-digit code.
  local code; code="$(curl -s -o /dev/null -w "%{http_code}" --max-time 15 "http://$1/" 2>/dev/null)" || true
  [[ "$code" =~ ^[0-9]{3}$ ]] || code="000"
  printf '%s' "$code"
}
# WordPress installer answers 200 (or a redirect to install.php). A 403/404
# from the app still proves the LB reaches WordPress, but the checker wants
# the installer, so only 200/301/302 pass. Lean poll: 15s checks, elapsed
# prints, one corrective rollout restart at 180s, 600s budget (LB
# provisioning is legitimately slow).
poll_wordpress() {
  local budget="${1:-600}" start=$SECONDS ip="" code="" restarted=0 auth_strikes=0 nf_strikes=0
  while [ $((SECONDS - start)) -lt "$budget" ]; do
    ip="$(get_lb_ip)"
    if [ -n "$ip" ]; then
      code="$(get_http_code "$ip")"
      log "WordPress poll (elapsed $((SECONDS-start))s/${budget}s): LB=${ip} HTTP=${code}"
      case "$code" in 200|301|302) LB_IP="$ip"; return 0;; esac
      # Readiness classification (sweep 2026-12-16, GSP541 class): rollout
      # already confirmed before this poll, so persistent 404 = app reached,
      # installer route wrong; persistent 401/403 = auth layer blocks.
      # Neither heals by polling - diagnose and stop early.
      case "$code" in
        401|403) auth_strikes=$((auth_strikes+1)) ;;
        *) auth_strikes=0 ;;
      esac
      if [ "$code" = "404" ]; then nf_strikes=$((nf_strikes+1)); else nf_strikes=0; fi
      if [ "$auth_strikes" -ge 3 ] || [ "$nf_strikes" -ge 3 ]; then
        warn "WordPress poll stopping early: HTTP $code persisted (auth strikes=$auth_strikes, 404 strikes=$nf_strikes) after a confirmed rollout. Diagnostics:"
        kubectl get pods,svc -o wide 2>&1 | head -n 30
        local pod2; pod2="$(kubectl get pods -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
        [ -n "$pod2" ] && kubectl logs "$pod2" --tail=20 2>&1 | tail -n 25
        curl -s --max-time 15 "http://${ip}/" | head -c 800; echo
        return 1
      fi
    else
      log "WordPress poll (elapsed $((SECONDS-start))s/${budget}s): LB IP not assigned yet"
    fi
    if [ "$restarted" = "0" ] && [ $((SECONDS-start)) -ge 180 ]; then
      warn "No installer after 180s; corrective action: rollout restart."
      kubectl rollout restart deployment >/dev/null 2>&1 || true
      restarted=1
    fi
    sleep "$POLL_INTERVAL"
  done
  warn "WordPress installer did not answer 200/301/302. Diagnostics:"
  kubectl get pods,svc -o wide 2>&1 | head -n 30
  kubectl describe deployment 2>&1 | head -n 60
  local pod; pod="$(kubectl get pods -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
  [ -n "$pod" ] && kubectl logs "$pod" --tail=20 2>&1 | tail -n 25
  [ -n "$ip" ] && curl -s --max-time 15 "http://${ip}/" | head -c 800; echo
  return 1
}
log "Waiting for rollout..."
if ! kubectl rollout status deployment --timeout=300s 2>&1 | tail -n 5; then
  warn "Rollout did not confirm in 300s; corrective rollout restart, then one more wait."
  kubectl rollout restart deployment >/dev/null 2>&1 || true
  kubectl rollout status deployment --timeout=300s 2>&1 | tail -n 5 \
    || { kubectl get pods -o wide; kubectl describe deployment 2>&1 | head -n 60; die "WordPress deployment rollout failed."; }
fi
LB_IP=""
poll_wordpress 600 || die "WordPress site is not serving the installer yet; see diagnostics above."
log "WordPress installer reachable at http://${LB_IP}/"
echo ">>> Task 7 ready: click 'Check my progress' for 'Create a WordPress deployment'."

# ---------- Task 8: uptime check ----------
log "--- Task 8: monitoring uptime check ---"
ACCESS_TOKEN="$(gcloud auth print-access-token 2>/dev/null || true)"
# Prints "displayName host" lines; a failed list returns non-zero instead
# of looking like "no checks" (which would create duplicates).
list_uptime_hosts() {
  if ! rest_request GET "https://monitoring.googleapis.com/v3/projects/${PROJECT_ID}/uptimeCheckConfigs"; then
    warn "Uptime list failed: HTTP ${REST_CODE} $(rest_error_summary)"
    return 1
  fi
  printf '%s' "$REST_BODY" | python3 -c '
import json,sys
d=json.load(sys.stdin)
for c in d.get("uptimeCheckConfigs",[]):
    labels=c.get("monitoredResource",{}).get("labels",{})
    print(c.get("displayName",""), labels.get("host",""))
'
}
uptime_targets_lb() {
  local hosts
  hosts="$(list_uptime_hosts)" || return 1
  printf '%s\n' "$hosts" | grep -qF "$LB_IP"
}
wait_uptime_visible() { # bounded read-back gate after create
  local start=$SECONDS
  while [ $((SECONDS-start)) -lt 120 ]; do
    uptime_targets_lb && return 0
    log "Uptime read-back poll (elapsed $((SECONDS-start))s/120s): not visible yet"
    sleep 10
  done
  return 1
}
if uptime_targets_lb; then
  log "Resume: an uptime check already targets ${LB_IP}:"
  list_uptime_hosts | sed 's/^/    /'
else
  created=0
  if [ "$UPTIME_ROUTE" = "cli" ]; then
    log "Creating uptime check via CLI for ${LB_IP}"
    if gcloud monitoring uptime create "griffin-dev-wordpress-uptime" \
      --resource-type=uptime-url --resource-labels="host=${LB_IP},project_id=${PROJECT_ID}" \
      --protocol=http --port=80 --path="/" --period=5 --timeout=10 \
      --project="$PROJECT_ID" 2>/tmp/gsp511-uptime.err; then
      created=1
    else
      warn "CLI uptime create failed: $(tail -n 2 /tmp/gsp511-uptime.err). Falling back to REST."
    fi
  fi
  if [ "$created" = "1" ]; then
    wait_uptime_visible || die "CLI uptime create reported success but no check for ${LB_IP} is readable back."
  else
    log "Creating uptime check via REST for ${LB_IP}"
    [ -n "$ACCESS_TOKEN" ] || die "No access token for Monitoring REST fallback."
    UPTIME_BODY="$(python3 -c '
import json,sys
print(json.dumps({"displayName":"griffin-dev-wordpress-uptime",
  "monitoredResource":{"type":"uptime_url","labels":{"host":sys.argv[1],"project_id":sys.argv[2]}},
  "httpCheck":{"path":"/","port":80,"useSsl":False},"period":"300s","timeout":"10s"}))
' "$LB_IP" "$PROJECT_ID")"
    printf '%s' "$UPTIME_BODY" | python3 -m json.tool >/dev/null || die "Internal error: uptime JSON did not parse."
    if ! rest_request POST "https://monitoring.googleapis.com/v3/projects/${PROJECT_ID}/uptimeCheckConfigs" "$UPTIME_BODY"; then
      if [ "$REST_CODE" = "409" ]; then
        log "Uptime create returned 409 (already exists); verifying by read-back."
      else
        die "Uptime REST create failed: HTTP ${REST_CODE} $(rest_error_summary)"
      fi
    fi
    wait_uptime_visible || die "Uptime check creation could not be confirmed for ${LB_IP}."
  fi
  log "Uptime checks now:"; list_uptime_hosts | sed 's/^/    /'
fi
echo ">>> Task 8 ready: click 'Check my progress' for 'Enable monitoring'."

# ---------- Task 9: second engineer access ----------
log "--- Task 9: grant Monitoring Editor to the additional engineer ---"
CURRENT_ACCOUNT="$(gcloud config get-value account 2>/dev/null || true)"
log "Current account: ${CURRENT_ACCOUNT}"
CANDIDATES="$(gcloud projects get-iam-policy "$PROJECT_ID" --format=json 2>/dev/null | python3 -c '
import json,sys
users=set()
try:
    d=json.load(sys.stdin)
except Exception:
    sys.exit(0)
for b in d.get("bindings",[]):
    for m in b.get("members",[]):
        if m.startswith("user:"):
            users.add(m[5:])
for u in sorted(users):
    print(u)
' | grep -Fvx "$CURRENT_ACCOUNT" || true)"
CAND_COUNT="$(printf '%s\n' "$CANDIDATES" | grep -c . || true)"
log "Other user members found in project IAM: ${CAND_COUNT}"
printf '%s\n' "$CANDIDATES" | sed 's/^/    candidate: /'
if [ "$CAND_COUNT" = "1" ]; then
  ENGINEER="$CANDIDATES"
  log "Detected additional engineer: ${ENGINEER}"
else
  prompt_into ENGINEER 'additional engineer email (second lab user, from the lab panel)' '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$'
fi
[ "$ENGINEER" != "$CURRENT_ACCOUNT" ] || die "Detected engineer equals the current account (${CURRENT_ACCOUNT}); re-run and enter the second lab user."
grant_project_role "roles/monitoring.editor" "user:${ENGINEER}"
log "Readback (monitoring.editor members):"
gcloud projects get-iam-policy "$PROJECT_ID" --format=json | python3 -c '
import json,sys
d=json.load(sys.stdin)
for b in d.get("bindings",[]):
    if b.get("role")=="roles/monitoring.editor":
        print("    " + ", ".join(b.get("members",[])))
'
echo ">>> Task 9 ready: click 'Check my progress' for 'Provide access for an additional engineer'."
log "GSP511 ${MARKER} finished. PROJECT_ID=${PROJECT_ID} REGION=${REGION} ZONE=${ZONE} WP=http://${LB_IP}/ SQL=${SQL_CONNECTION}"
