#!/bin/bash
# GSP323 Prepare Data for ML APIs on Google Cloud: Challenge Lab
# VERSION: fix11-2026-12-18
# fix5 (live lab text 2026-12-17): Task 3/4 destinations end in .result;
# the old normalisation appended /speech-result.json to any non-.json URI,
# uploading to the wrong object. Now only a trailing-slash URI gains a
# filename, and a previously mis-normalised saved value is repaired.
# Cluster create flags aligned to the lab hint (image 2.2-debian12,
# pd-standard disks, num-masters=1, max-idle=15m); shape check verifies
# disk types. Lab text names NO cluster (hint uses $DATAPROC_CLUSTER
# placeholder) - gsp323-cluster default stands.
# fix4 (audit 2026-12-17): cli_has captures help + strips ANSI + matches
# subcommands (no grep -q SIGPIPE under pipefail); all grep -q pipelines
# converted to herestrings/[[ =~ ]]; poll_state fails fast on NOT_FOUND
# and prints mid-poll diagnostics every 300s; value(zone) basename,
# case-insensitive disabled check, PROJECT_NUMBER empty guard, region
# fallback via JSON parse, DF_FOUND_* global init.
# Aligned with focuses/11044 (Manual Last Updated August 17, 2026): Dataflow
# GCS_Text_to_BigQuery from gs://spls/gsp323, Managed Apache Spark SparkPageRank,
# Speech-to-Text on task3.flac, Natural Language entities on the Odin sentence.
# Panel-randomised values (dataset/table/bucket/cluster/upload URIs) are prompted
# with validation; Project ID and region are auto-detected and printed.
set -uo pipefail

VERSION_MARKER="fix11-2026-12-18"
log()  { echo "[gsp323] $*"; }
warn() { echo "[gsp323][WARN] $*" >&2; }
die()  { echo "[gsp323][ERROR] $*" >&2; exit 1; }
# err_tail <file> [n]: last n lines of an error capture with known
# warning noise removed. A bare `tail -n 2` hid the real BigQuery error
# behind urllib3 warnings in fix5's live run; never truncate blind.
err_tail() {
  local f="$1" n="${2:-20}"
  { grep -v -iE 'urllib3|RequestsDependencyWarning|warnings\.warn' "$f" 2>/dev/null || true; } | tail -n "$n"
}

detect_project() {
  PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null || true)}"
  [ -z "${PROJECT_ID:-}" ] && PROJECT_ID="${DEVSHELL_PROJECT_ID:-${GOOGLE_CLOUD_PROJECT:-}}"
  if [ -z "${PROJECT_ID:-}" ]; then
    read -r -p "Project ID not auto-detected. Copy the Project ID from your lab panel: " PROJECT_ID \
      || die "Input ended (EOF) while waiting for the Project ID. Re-run interactively."
  fi
  [[ "$PROJECT_ID" =~ ^[a-z][a-z0-9-]*[a-z0-9]$ ]] || die "Invalid Project ID: '$PROJECT_ID'"
  export PROJECT_ID
  PROJECT_NUMBER="$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)' 2>/dev/null || true)"
  if [ -z "${PROJECT_NUMBER:-}" ]; then
    PROJECT_NUMBER="$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)' 2>/dev/null || true)"
  fi
  export PROJECT_NUMBER
  # Empty projectNumber would silently corrupt the compute-SA and
  # service-agent names built from it; fail here with a clear message.
  [ -n "${PROJECT_NUMBER:-}" ] || die "Project number unreadable for $PROJECT_ID (value(projectNumber) came back empty twice). Run 'gcloud projects describe $PROJECT_ID' to see the error, fix it, then re-run."
  log "PROJECT_ID=$PROJECT_ID PROJECT_NUMBER=$PROJECT_NUMBER"
}

detect_region() {
  REGION="${REGION:-$(gcloud config get-value compute/region 2>/dev/null || true)}"
  if [ -z "${REGION:-}" ]; then
    # JSON parse instead of a value() projection over the items list:
    # the projection form returns empty on some gcloud builds.
    REGION="$(gcloud compute project-info describe --format=json 2>/dev/null | python3 -c '
import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    sys.exit(0)
for it in d.get("commonInstanceMetadata",{}).get("items",[]):
    if it.get("key")=="google-compute-default-region":
        print(it.get("value","")); break
' || true)"
  fi
  if [ -z "${REGION:-}" ]; then
    local z
    z="$(gcloud config get-value compute/zone 2>/dev/null || true)"
    [ -n "$z" ] && REGION="${z%-*}"
  fi
  if [ -z "${REGION:-}" ]; then
    read -r -p "Region not auto-detected. Copy the region endpoint from Task 1 in your lab text: " REGION \
      || die "Input ended (EOF) while waiting for the region. Re-run interactively."
  fi
  [[ "$REGION" =~ ^[a-z]+-[a-z]+[0-9]+$ ]] || die "Invalid region: '$REGION'"
  export REGION
  log "REGION=$REGION"
}

# Panel values persist across reruns (resume must not re-ask all six);
# env presets are regex-validated before any use, never trusted raw.
STATE_FILE="$HOME/.gsp323-state.env"
load_state() {
  [ -f "$STATE_FILE" ] || return 0
  # shellcheck disable=SC1090
  . "$STATE_FILE" 2>/dev/null || warn "State file $STATE_FILE unreadable; values will be re-prompted."
}
save_state() {
  {
    printf 'DATASET=%q\n' "${DATASET:-}"
    printf 'TABLE=%q\n' "${TABLE:-}"
    printf 'BUCKET=%q\n' "${BUCKET:-}"
    printf 'CLUSTER_NAME=%q\n' "${CLUSTER_NAME:-}"
    printf 'SPEECH_OUTPUT=%q\n' "${SPEECH_OUTPUT:-}"
    printf 'NL_OUTPUT=%q\n' "${NL_OUTPUT:-}"
  } > "$STATE_FILE"
}
prompt_validated() { # varname prompt regex hint
  local var="$1" prompt="$2" regex="$3" hint="$4" val=""
  val="${!var:-}"
  if [[ "$val" =~ $regex ]]; then
    log "$var=$val (from env/state; validated)"
    export "$var=$val"
    return 0
  fi
  [ -n "$val" ] && warn "Preset $var='$val' failed validation; prompting instead."
  while true; do
    if ! read -r -p "$prompt" val; then
      die "Input ended (EOF) while waiting for $var. Re-run interactively and copy the value from your lab text."
    fi
    if [[ "$val" =~ $regex ]]; then break; fi
    warn "Invalid value '$val'. $hint"
  done
  export "$var=$val"
  log "$var=$val"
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
  if grep -qiE 'ALREADY_EXISTS|already exists|status code 409|409 Conflict' <<<"$err"; then
    log "${label}: already exists (resume); continuing to read-back verification."
    return 0
  fi
  warn "${label}: create FAILED. stderr:"
  printf '%s\n' "$err" >&2
  return 1
}

# Service identity: GA track may lack the command; try beta, alpha, GA.
# Created EARLY so agent propagation runs during later setup (a Dataflow
# job launched seconds after identity creation can FAIL on propagation).
ensure_service_identity() { # service
  local svc="$1" track err=""
  for track in beta alpha ""; do
    if err="$(gcloud $track services identity create --service="$svc" --project="$PROJECT_ID" 2>&1 >/dev/null)"; then
      log "Service identity ensured for ${svc} (track: ${track:-GA})."
      return 0
    fi
    if grep -qiE 'ALREADY_EXISTS|already exists' <<<"$err"; then
      log "Service identity already exists for ${svc} (track: ${track:-GA})."
      return 0
    fi
    if grep -qiE 'Invalid choice|unrecognized|no such command' <<<"$err"; then
      continue
    fi
    warn "Service identity create for ${svc} (track ${track:-GA}) failed: $(printf '%s' "$err" | tail -n 2)"
    return 1
  done
  warn "No gcloud track could create the service identity for ${svc}."
  return 1
}
# Read back the auto-granted serviceAgent binding with a bounded poll.
wait_service_agent() { # service role
  local svc="$1" role="$2" agent="service-${PROJECT_NUMBER:-}@dataflow-service-producer-prod.iam.gserviceaccount.com"
  [ -n "${PROJECT_NUMBER:-}" ] || { warn "Project number unknown; skipping the service-agent poll."; return 1; }
  [ "$svc" = "dataflow.googleapis.com" ] || agent=""
  [ -n "$agent" ] || return 0
  local start=$SECONDS
  while [ $((SECONDS-start)) -lt 120 ]; do
    if gcloud projects get-iam-policy "$PROJECT_ID" --format=json 2>/dev/null | python3 -c '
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
' "$role" "serviceAccount:$agent"; then
      log "Service agent binding visible after $((SECONDS-start))s: $agent -> $role"
      return 0
    fi
    sleep 10
  done
  warn "Service agent binding $agent -> $role not visible after 120s; the first job launch may hit a propagation race (handled by resubmit)."
  return 1
}

ensure_api() {
  local api="$1" enabled=""
  # Capture first, then match: piping a long list into grep -q under
  # pipefail can SIGPIPE gcloud and read as "not enabled".
  enabled="$(gcloud services list --enabled --filter="config.name:$api" --format='value(config.name)' 2>/dev/null || true)"
  if grep -qx "$api" <<<"$enabled"; then
    log "API already enabled: $api"; return 0
  fi
  log "Enabling API: $api"
  gcloud services enable "$api" 2>/dev/null || warn "Could not enable $api (may already work or permission limited). Continuing."
}

cli_has() { # "gcloud a b" [flag-or-subcommand]
  local cmd="$1" pat="${2:-}" help_out=""
  # Capture the help text first: piping --help into grep -q under
  # pipefail SIGPIPEs gcloud on long help and reads as "flag missing"
  # (GSP541 lesson). Matching a captured string cannot SIGPIPE.
  help_out="$($cmd --help 2>/dev/null || true)"
  [ -n "$help_out" ] || return 1
  [ -n "$pat" ] || return 0
  # Strip ANSI colour codes before matching; gcloud help may embed
  # them around flag names, which silently breaks the match.
  help_out="$(printf '%s' "$help_out" | sed $'s/\033\\[[0-9;]*m//g')"
  local bare="${pat#--}"
  # Flag form (--gcs-location, --max-failures-per-hour) ...
  if grep -Eq "(^|[^A-Za-z0-9_-])--${bare}([^A-Za-z0-9_-]|$)" <<<"$help_out"; then return 0; fi
  # ... or subcommand form listed at line start (create, analyze-entities).
  grep -Eq "^[[:space:]]+${bare}([[:space:]]|$)" <<<"$help_out"
}

# IAM grant with --condition=None first (required in non-interactive mode
# when the project policy already contains conditional bindings); if the
# installed gcloud rejects that flag, retry once without it. Real stderr
# is captured and printed per failed attempt; prints which route
# succeeded. Returns non-zero on failure so callers keep warn-and-continue.
grant_with_condition_fallback() { # label command...
  local label="$1"; shift
  local grant_err=""
  if grant_err="$("$@" --condition=None 2>&1 >/dev/null)"; then
    log "$label: granted (--condition=None route)."
    return 0
  fi
  if grep -qiE 'unrecognized arguments|no such option|unknown flag|invalid choice.*--condition|--condition.*(not|invalid)' <<<"$grant_err"; then
    log "$label: installed gcloud rejects --condition; retrying without the flag..."
    if grant_err="$("$@" 2>&1 >/dev/null)"; then
      log "$label: granted (fallback route without --condition)."
      return 0
    fi
  fi
  warn "$label: grant FAILED. gcloud stderr:"
  echo "$grant_err" >&2
  return 1
}

storage_cp() { # src dst [content-type]
  local src="$1" dst="$2" ct="${3:-}"
  if cli_has "gcloud storage cp" && { [ -z "$ct" ] || cli_has "gcloud storage cp" "content-type"; }; then
    if [ -n "$ct" ]; then
      gcloud storage cp --content-type="$ct" "$src" "$dst"
    else
      gcloud storage cp "$src" "$dst"
    fi
  else
    log "Storage route: gsutil fallback"
    if [ -n "$ct" ]; then
      gsutil -h "Content-Type:$ct" cp "$src" "$dst"
    else
      gsutil cp "$src" "$dst"
    fi
  fi
}

bucket_exists() { # name without gs://
  if cli_has "gcloud storage buckets describe"; then
    gcloud storage buckets describe "gs://$1" >/dev/null 2>&1
  else
    gsutil ls "gs://$1" >/dev/null 2>&1
  fi
}

object_content_type() { # gs:// uri
  if cli_has "gcloud storage objects describe"; then
    gcloud storage objects describe "$1" --format='value(contentType)' 2>/dev/null || true
  else
    gsutil stat "$1" 2>/dev/null | awk -F': ' '/Content-Type/ {print $2}' | head -n 1
  fi
}

# ---------- bounded job polls ----------
# Shared poll engine: normalized states (JOB_STATE_DONE == Done == DONE),
# terminal sets fail fast, describe stderr shown once, arg errors die,
# 3-strike UNKNOWN fail-fast, elapsed prints, 15s intervals.
POLL_STATE=""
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
  warn "Describe failed: $(err_tail "$err_file" 5 | tr '\n' ' ')"
  POLL_STATE="UNKNOWN"; return 1
}
poll_state() { # label getter want terminal-regex budget_s [diag-getter]
  local label="$1" getter="$2" want="$3" terminal_re="$4" budget="${5:-1800}" diag="${6:-}"
  local start=$SECONDS unknown_streak=0 last_diag=0 elapsed=0
  while [ $((SECONDS - start)) -lt "$budget" ]; do
    "$getter" || true
    elapsed=$((SECONDS-start))
    log "${label} poll (elapsed ${elapsed}s/${budget}s): ${POLL_STATE}"
    [ "$POLL_STATE" = "$want" ] && return 0
    if [[ "$POLL_STATE" =~ ^(${terminal_re})$ ]]; then
      warn "${label} reached terminal state ${POLL_STATE}; stopping the poll early."
      return 1
    fi
    # NOT_FOUND counts toward the strike limit too: a wrong/stale id
    # must fail in ~45s, not wait out the whole budget passively.
    # (3 strikes still leaves room for create-visibility lag.)
    if [ "$POLL_STATE" = "UNKNOWN" ] || [ "$POLL_STATE" = "NOT_FOUND" ]; then
      unknown_streak=$((unknown_streak+1))
      [ "$unknown_streak" -ge 3 ] && { warn "${label} state unreadable/not found 3 times in a row; stopping early instead of waiting out the budget."; return 1; }
    else
      unknown_streak=0
    fi
    # Mid-poll diagnostics every 300s so a long job shows more than
    # a bare state word (status details / create time).
    if [ -n "$diag" ] && [ $((elapsed-last_diag)) -ge 300 ]; then
      last_diag=$elapsed
      log "${label} mid-poll diagnostics at ${elapsed}s:"
      "$diag" || true
    fi
    sleep 15
  done
  warn "${label} did not reach ${want} within ${budget}s (last: ${POLL_STATE})."
  return 1
}

DF_JOB_ID=""
DF_FOUND_ID=""; DF_FOUND_STATE=""
get_dataflow_state() { describe_state /tmp/gsp323-df.err gcloud dataflow jobs describe "$DF_JOB_ID" --region="$REGION" --format='value(currentState)'; }
diag_dataflow() { gcloud dataflow jobs describe "$DF_JOB_ID" --region="$REGION" --format='value(currentState,createTime)' 2>/dev/null | sed 's/^/[gsp323]   /' || true; }
poll_dataflow() { # job_id timeout_s
  DF_JOB_ID="$1"
  if poll_state "Dataflow job $1" get_dataflow_state DONE "FAILED|CANCELLED|DRAINED|STOPPED" "${2:-1800}" diag_dataflow; then
    return 0
  fi
  gcloud dataflow jobs describe "$1" --region="$REGION" 2>&1 | grep -v -iE 'urllib3|RequestsDependencyWarning|warnings\.warn' | tail -n 120 || true
  log "Console: https://console.cloud.google.com/dataflow/jobs/$REGION/$1?project=$PROJECT_ID"
  return 1
}

DP_CLUSTER=""
get_dataproc_cluster_state() { describe_state /tmp/gsp323-dpc.err gcloud dataproc clusters describe "$DP_CLUSTER" --region="$REGION" --format='value(status.state)'; }
diag_dataproc_cluster() { gcloud dataproc clusters describe "$DP_CLUSTER" --region="$REGION" --format='value(status.state,status.details)' 2>/dev/null | sed 's/^/[gsp323]   /' || true; }
poll_dataproc_cluster() { # cluster timeout_s
  DP_CLUSTER="$1"
  if poll_state "Dataproc cluster $1" get_dataproc_cluster_state RUNNING "ERROR|DELETING|STOPPED" "${2:-1200}" diag_dataproc_cluster; then
    return 0
  fi
  gcloud dataproc clusters describe "$1" --region="$REGION" 2>&1 | grep -v -iE 'urllib3|RequestsDependencyWarning|warnings\.warn' | tail -n 120 || true
  return 1
}

DP_JOB_ID=""
get_dataproc_job_state() { describe_state /tmp/gsp323-dpj.err gcloud dataproc jobs describe "$DP_JOB_ID" --region="$REGION" --format='value(status.state)'; }
diag_dataproc_job() { gcloud dataproc jobs describe "$DP_JOB_ID" --region="$REGION" --format='value(status.state,status.details)' 2>/dev/null | sed 's/^/[gsp323]   /' || true; }
poll_dataproc_job() { # job_id timeout_s
  DP_JOB_ID="$1"
  if poll_state "Dataproc job $1" get_dataproc_job_state DONE "ERROR|CANCELLED" "${2:-1800}" diag_dataproc_job; then
    return 0
  fi
  gcloud dataproc jobs describe "$1" --region="$REGION" 2>&1 | grep -v -iE 'urllib3|RequestsDependencyWarning|warnings\.warn' | tail -n 120 || true
  return 1
}

# BigQuery row count with an rc contract: a failed query retries 3x with
# stderr shown, then dies — it must never read as "0 rows" (that would
# resubmit the import and duplicate rows).
BQ_ROWS=""
get_bq_rows() {
  local attempt out=""
  for attempt in 1 2 3; do
    if out="$(bq query --use_legacy_sql=false --format=csv "SELECT COUNT(*) FROM \`$PROJECT_ID.$DATASET.$TABLE\`" 2>/tmp/gsp323-bq.err)"; then
      BQ_ROWS="$(printf '%s\n' "$out" | tail -n 1 | tr -d '[:space:]')"
      [[ "$BQ_ROWS" =~ ^[0-9]+$ ]] && return 0
      warn "BigQuery count parse failed (attempt ${attempt}); raw: $(printf '%s' "$out" | head -c 200)"
    else
      warn "BigQuery count query failed (attempt ${attempt}): $(tail -n 2 /tmp/gsp323-bq.err)"
    fi
    sleep 10
  done
  die "Could not read the BigQuery row count after 3 attempts; see stderr above."
}

# Discover a Dataflow job by name through the API (active first, else
# newest). createTime can be EMPTY in lab gcloud builds (csv lesson), so
# the comparison is guarded and a known previous id is excluded.
find_dataflow_job() { # name-prefix exclude-id -> sets DF_FOUND_ID DF_FOUND_STATE
  local prefix="$1" exclude="${2:-}"
  DF_FOUND_ID=""; DF_FOUND_STATE=""
  local listing
  listing="$(gcloud dataflow jobs list --region="$REGION" --format='csv[no-heading](id,name,currentState,createTime)' 2>/tmp/gsp323-dflist.err)" || {
    warn "Dataflow jobs list failed: $(tail -n 2 /tmp/gsp323-dflist.err)"
    return 1
  }
  local best_active="" best_done="" best_any="" best_any_time=""
  local id name state ctime nstate
  while IFS=, read -r id name state ctime; do
    [ -n "$id" ] || continue
    [ "$id" = "$exclude" ] && continue
    case "$name" in "$prefix"*) ;; *) continue;; esac
    nstate="$(norm_state "$state")"
    case "$nstate" in
      RUNNING|PENDING|QUEUED|DRAINING|UPDATING) [ -z "$best_active" ] && best_active="$id|$nstate" ;;
      DONE) [ -z "$best_done" ] && best_done="$id|$nstate" ;;
    esac
    if [ -n "$ctime" ]; then
      if [ -z "$best_any_time" ] || [[ "$ctime" > "$best_any_time" ]]; then
        best_any="$id|$nstate"; best_any_time="$ctime"
      fi
    elif [ -z "$best_any" ]; then
      best_any="$id|$nstate"
    fi
  done <<EOF
$listing
EOF
  local pick="${best_active:-${best_done:-$best_any}}"
  [ -n "$pick" ] || return 1
  DF_FOUND_ID="${pick%%|*}"; DF_FOUND_STATE="${pick##*|}"
  return 0
}

json_check() { # file python-expr-description
  python3 - "$1" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
if isinstance(d, dict) and "error" in d:
    print("API error:", json.dumps(d["error"])[:500]); sys.exit(1)
print("JSON ok, top-level keys:", list(d.keys())[:8] if isinstance(d, dict) else type(d).__name__)
PYEOF
}

get_api_key() {
  if cli_has "gcloud services api-keys" "create"; then
    log "API key route: CLI 'gcloud services api-keys'"
    local name
    name="$(gcloud services api-keys list --filter='displayName=gsp323' --format='value(name)' 2>/dev/null | head -n 1)"
    if [ -z "$name" ]; then
      # Current gcloud refuses unrestricted keys ("API keys must be created
      # with API target restrictions"); target the two ML APIs this lab uses.
      run_create_or_exists "API key gsp323" gcloud services api-keys create --display-name=gsp323 \
        --api-target=service=speech.googleapis.com --api-target=service=language.googleapis.com \
        || die "API key create failed (see stderr above)"
      name="$(gcloud services api-keys list --filter='displayName=gsp323' --format='value(name)' 2>/dev/null | head -n 1)"
    fi
    [ -n "$name" ] || die "API key name not found after create"
    API_KEY="$(gcloud services api-keys get-key-string "$name" --format='value(keyString)' 2>/tmp/gsp323-key.err || true)"
    [ -n "$API_KEY" ] || die "get-key-string failed: $(tail -n 2 /tmp/gsp323-key.err)"
  else
    warn "CLI lacks 'gcloud services api-keys'. REST fallback: POST https://apikeys.googleapis.com/v2/projects/$PROJECT_NUMBER/locations/global/keys"
    API_KEY="$(python3 - <<'PYEOF'
import json, os, subprocess, sys, time, urllib.error, urllib.request
token = subprocess.check_output(["gcloud", "auth", "print-access-token"]).decode().strip()
num = os.environ["PROJECT_NUMBER"]
def call(url, method="GET", body=None):
    req = urllib.request.Request(url, method=method,
        data=json.dumps(body).encode() if body is not None else None,
        headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"})
    try:
        return json.loads(urllib.request.urlopen(req).read().decode())
    except urllib.error.HTTPError as e:
        print(f"HTTP {e.code}: {e.read().decode()[:500]}", file=sys.stderr); sys.exit(1)
op = call(f"https://apikeys.googleapis.com/v2/projects/{num}/locations/global/keys", "POST", {"displayName": "gsp323", "restrictions": {"apiTargets": [{"service": "speech.googleapis.com"}, {"service": "language.googleapis.com"}]}})
for _ in range(30):
    if op.get("error"):
        print("Operation error:", json.dumps(op["error"])[:500], file=sys.stderr); sys.exit(1)
    if op.get("done"): break
    time.sleep(2); op = call("https://apikeys.googleapis.com/v2/" + op["name"].lstrip("/").removeprefix("v2/"))
else:
    print("API key operation did not finish in 60s", file=sys.stderr); sys.exit(1)
name = op.get("response", {}).get("name", "")
if not name:
    print("Operation finished without a key name:", json.dumps(op)[:500], file=sys.stderr); sys.exit(1)
print(call(f"https://apikeys.googleapis.com/v2/{name}:getKeyString")["keyString"])
PYEOF
)" || die "API key REST fallback failed (see stderr above)"
  fi
  [ -n "${API_KEY:-}" ] || die "Could not obtain API key"
  export API_KEY
  log "API key obtained (hidden, ends ...${API_KEY: -4})"
}

main() {
  log "GSP323 script $VERSION_MARKER"
  detect_project
  detect_region
  load_state

  prompt_validated DATASET "Copy the BigQuery dataset name from Task 1 in your lab text: " '^[A-Za-z_][A-Za-z0-9_]*$' "Dataset names use letters, numbers and underscores."
  prompt_validated TABLE "Copy the BigQuery table name from Task 1 in your lab text: " '^[A-Za-z_][A-Za-z0-9_]*$' "Table names use letters, numbers and underscores."
  prompt_validated BUCKET "Copy the Cloud Storage bucket name from Task 1 (name only, no gs://): " '^[a-z0-9][a-z0-9._-]*[a-z0-9]$' "Bucket names are lowercase letters, numbers, dots, dashes and underscores."
  prompt_validated CLUSTER_NAME "Task 2 cluster name (copy it if your lab text names one; otherwise type gsp323-cluster): " '^[a-z][a-z0-9-]*$' "Cluster names are lowercase letters, numbers and dashes."
  prompt_validated SPEECH_OUTPUT "Copy the Task 3 upload destination (full gs:// URI, e.g. gs://bucket/result.json): " '^gs://[^ ]+$' "Must start with gs:// and contain no spaces."
  prompt_validated NL_OUTPUT "Copy the Task 4 upload destination (full gs:// URI, e.g. gs://bucket/result.json): " '^gs://[^ ]+$' "Must start with gs:// and contain no spaces."
  # Destination normalisation (fix5): the lab names exact objects ending in
  # .result (e.g. gs://bucket/task3-gcs-419.result). Use the URI exactly as
  # given; only a directory-style URI (trailing slash) gains a filename.
  # Repair a value mis-normalised by fix4 and persisted in the state file.
  case "$SPEECH_OUTPUT" in
    *.result/speech-result.json) SPEECH_OUTPUT="${SPEECH_OUTPUT%/speech-result.json}" ;;
    */) SPEECH_OUTPUT="${SPEECH_OUTPUT}speech-result.json" ;;
  esac
  case "$NL_OUTPUT" in
    *.result/nl-result.json) NL_OUTPUT="${NL_OUTPUT%/nl-result.json}" ;;
    */) NL_OUTPUT="${NL_OUTPUT}nl-result.json" ;;
  esac
  save_state
  log "Speech upload -> $SPEECH_OUTPUT"
  log "Natural Language upload -> $NL_OUTPUT"

  for api in dataflow.googleapis.com dataproc.googleapis.com bigquery.googleapis.com storage.googleapis.com speech.googleapis.com language.googleapis.com apikeys.googleapis.com compute.googleapis.com; do
    ensure_api "$api"
  done
  # Service identity early: propagation runs during the setup below.
  ensure_service_identity dataflow.googleapis.com || warn "Dataflow service identity unconfirmed; first launch may hit the propagation race (resubmit handles it)."
  wait_service_agent dataflow.googleapis.com roles/dataflow.serviceAgent || true

  # Compute SA storage.admin (lab setup check; add only if missing)
  local compute_sa="${PROJECT_NUMBER}-compute@developer.gserviceaccount.com"
  local roles
  roles="$(gcloud projects get-iam-policy "$PROJECT_ID" --flatten='bindings[].members' \
    --filter="bindings.members:$compute_sa" --format='value(bindings.role)' 2>/dev/null || true)"
  if grep -qx "roles/storage.admin" <<<"$roles"; then
    log "IAM ok: $compute_sa has roles/storage.admin"
  else
    warn "Compute SA lacks roles/storage.admin; attempting to add"
    grant_with_condition_fallback "IAM grant roles/storage.admin" gcloud projects add-iam-policy-binding "$PROJECT_ID" --member="serviceAccount:$compute_sa" --role="roles/storage.admin" \
      || warn "Could not add storage.admin. Continuing; Dataflow/Spark will surface any real error."
  fi

  # ----- Task 1: Dataflow GCS_Text_to_BigQuery -----
  log "=== Task 1: Dataflow job ==="
  if bq show --format=json "$PROJECT_ID:$DATASET" >/tmp/gsp323-ds.json 2>/dev/null; then
    log "Resume: dataset $DATASET exists"
  else
    run_create_or_exists "Dataset $DATASET" bq mk --location="$REGION" "$DATASET" || die "Dataset create failed"
    bq show --format=json "$PROJECT_ID:$DATASET" >/tmp/gsp323-ds.json || die "Dataset $DATASET not readable after create."
  fi
  DS_LOC="$(python3 -c 'import json; print(json.load(open("/tmp/gsp323-ds.json")).get("location",""))' 2>/dev/null || true)"
  [ "$(norm_state "$DS_LOC")" = "$(norm_state "$REGION")" ] \
    || die "Dataset $DATASET location is '${DS_LOC:-unreadable}', expected $REGION (Dataflow output must share the dataset location). Fix it in the console and re-run."
  log "Dataset location verified: $DS_LOC"
  if bucket_exists "$BUCKET"; then
    log "Resume: bucket gs://$BUCKET exists"
  else
    if cli_has "gcloud storage buckets create"; then
      run_create_or_exists "Bucket gs://$BUCKET" gcloud storage buckets create --project="$PROJECT_ID" --location="$REGION" "gs://$BUCKET" || die "Bucket create failed"
    else
      run_create_or_exists "Bucket gs://$BUCKET" gsutil mb -p "$PROJECT_ID" -l "$REGION" "gs://$BUCKET" || die "Bucket create failed"
    fi
  fi
  # Bucket location read-back: staging/temp must sit in the job region.
  BKT_LOC="$(gcloud storage buckets describe "gs://$BUCKET" --format='value(location)' 2>/dev/null || gsutil ls -L -b "gs://$BUCKET" 2>/dev/null | awk -F': ' '/Location constraint/ {print $2}' | head -n 1)"
  if [ -z "${BKT_LOC:-}" ]; then
    # One retry before any recreate decision: an empty read must not
    # be mistaken for a wrong-location bucket.
    BKT_LOC="$(gcloud storage buckets describe "gs://$BUCKET" --format='value(location)' 2>/dev/null || true)"
  fi
  if [ "$(norm_state "$BKT_LOC")" != "$(norm_state "$REGION")" ]; then
    if [ -n "$(gcloud storage ls "gs://$BUCKET/" 2>/dev/null | head -n 1)" ]; then
      die "Bucket gs://$BUCKET location is '${BKT_LOC:-unreadable}', expected $REGION, and it is not empty. Fix it in the console and re-run."
    fi
    warn "Bucket gs://$BUCKET location '${BKT_LOC:-unreadable}' != $REGION and bucket is empty; recreating."
    gcloud storage buckets delete "gs://$BUCKET" >/dev/null || die "Could not delete wrong-location bucket."
    local bkt_start=$SECONDS
    while bucket_exists "$BUCKET"; do
      [ $((SECONDS-bkt_start)) -gt 120 ] && die "Bucket deletion did not land within 120s."
      sleep 10
    done
    run_create_or_exists "Bucket gs://$BUCKET" gcloud storage buckets create --project="$PROJECT_ID" --location="$REGION" "gs://$BUCKET" || die "Bucket recreation failed"
    BKT_LOC="$(gcloud storage buckets describe "gs://$BUCKET" --format='value(location)')"
    [ "$(norm_state "$BKT_LOC")" = "$(norm_state "$REGION")" ] || die "Recreated bucket location '$BKT_LOC' != $REGION."
  fi
  log "Bucket location verified: $BKT_LOC"

  local workdir="$HOME/gsp323-work"
  mkdir -p "$workdir" && cd "$workdir" || die "Cannot create workdir"
  log "Working directory: $(pwd)"
  storage_cp "gs://spls/gsp323/lab.schema" "./lab.schema" || die "Schema download failed"
  log "lab.schema (Dataflow template JSONPath format, used exactly as downloaded):"
  cat lab.schema
  # The template schema file wraps the field list ({"BigQuery Schema": [...]});
  # bq mk rejects that wrapper ("Table schemas must be specified as JSON
  # lists"), so unwrap a bare list for table creation. The Dataflow job
  # still receives the original lab.schema via JSONPath.
  python3 - <<'PYEOF' || die "Could not unwrap lab.schema into a bq schema list"
import json
d = json.load(open("lab.schema"))
fields = d if isinstance(d, list) else (d.get("BigQuery Schema") or d.get("fields") or [])
assert fields, "no field list found in lab.schema"
json.dump(fields, open("table-schema.json", "w"))
print(f"table-schema.json: {len(fields)} fields unwrapped for bq mk")
PYEOF
  if bq show "$DATASET.$TABLE" >/dev/null 2>&1; then
    log "Resume: table $DATASET.$TABLE exists"
  else
    run_create_or_exists "Table $DATASET.$TABLE" bq mk --table "$DATASET.$TABLE" table-schema.json || die "Table create failed"
  fi
  bq show --format=json "$DATASET.$TABLE" >/tmp/gsp323-table.json || die "Table $DATASET.$TABLE not readable."
  verify_table_schema() {
  python3 - <<'PYEOF'
import json
want = json.load(open("lab.schema"))
if isinstance(want, dict):
    want = want.get("BigQuery Schema") or want.get("fields") or []
got = json.load(open("/tmp/gsp323-table.json")).get("schema", {}).get("fields", [])
def sig(fields):
    return sorted((f.get("name",""), f.get("type","")) for f in fields)
w, g = sig(want), sig(got)
print(f"Schema fields: want {len(w)}, got {len(g)}")
if w != g:
    print("want:", w); print("got: ", g); raise SystemExit(1)
print("Schema verified.")
PYEOF
  }
  if ! verify_table_schema; then
    # A pre-existing table can carry the lab hint's 16-field Edit-as-text
    # schema; the Dataflow template loads with lab.schema's 12 fields and
    # would fail against it. An empty mismatched table is safe to replace.
    get_bq_rows
    if [ "${BQ_ROWS:-0}" -gt 0 ]; then
      die "Table $DATASET.$TABLE schema does not match lab.schema and it already has $BQ_ROWS rows; refusing to drop it. Delete it manually if those rows are disposable, then re-run."
    fi
    warn "Table $DATASET.$TABLE schema mismatches lab.schema and the table is empty; dropping and recreating with lab.schema fields."
    bq rm -f -t "$DATASET.$TABLE" || die "Could not drop mismatched empty table $DATASET.$TABLE"
    run_create_or_exists "Table $DATASET.$TABLE" bq mk --table "$DATASET.$TABLE" table-schema.json || die "Table recreate failed"
    bq show --format=json "$DATASET.$TABLE" >/tmp/gsp323-table.json || die "Table $DATASET.$TABLE not readable after recreate."
    verify_table_schema || die "Table schema still does not match lab.schema after recreate (see above)."
  fi

  local job_id="" rows=""
  get_bq_rows; rows="$BQ_ROWS"
  # Same-name aggregation: an ACTIVE job wins over an old DONE one; a DONE
  # job plus rows>0 is a finished Task 1; a DONE job with 0 rows means the
  # import produced nothing and must be resubmitted.
  if find_dataflow_job "gsp323-dataflow" ""; then
    log "Existing Dataflow job: $DF_FOUND_ID state=$DF_FOUND_STATE (rows=$rows)"
    case "$DF_FOUND_STATE" in
      RUNNING|PENDING|QUEUED|DRAINING|UPDATING)
        log "Resume: polling the already-active job instead of submitting a duplicate."
        job_id="$DF_FOUND_ID"
        poll_dataflow "$job_id" 1800 || die "Dataflow job failed"
        get_bq_rows; rows="$BQ_ROWS"
        ;;
      DONE)
        if [ "$rows" -gt 0 ]; then
          log "Resume: Dataflow job $DF_FOUND_ID already DONE and table has $rows rows; skipping Task 1 job"
          job_id="$DF_FOUND_ID"
        else
          warn "A DONE job exists but the table has 0 rows; resubmitting the import."
        fi
        ;;
      *) warn "Existing job state $DF_FOUND_STATE is not usable; submitting a fresh job." ;;
    esac
  fi
  if [ -z "$job_id" ] || { [ "$rows" -eq 0 ] && [ "$DF_FOUND_STATE" != "DONE" ]; }; then
    # Worker SA: verify it exists and is not disabled, pass it explicitly.
    SA_DISABLED="$(gcloud iam service-accounts describe "$compute_sa" --format='value(disabled)' 2>/dev/null || true)"
    # Case-insensitive: value(disabled) prints True/False on some
    # builds and true/false on others; norm_state uppercases.
    [ "$(norm_state "$SA_DISABLED")" = "TRUE" ] && die "Worker service account $compute_sa is disabled."
    log "Worker service account: $compute_sa (disabled=${SA_DISABLED:-False})"
    submit_dataflow() { # exclude-id -> sets job_id
      local job_name="gsp323-dataflow-$(date +%s)"
      if cli_has "gcloud dataflow jobs run" "--gcs-location"; then
        log "Dataflow route: CLI 'gcloud dataflow jobs run' (job $job_name)"
        local out=""
        if out="$(gcloud dataflow jobs run "$job_name" \
          --gcs-location="gs://dataflow-templates-$REGION/latest/GCS_Text_to_BigQuery" \
          --region="$REGION" \
          --worker-machine-type=e2-standard-2 \
          --service-account-email="$compute_sa" \
          --staging-location="gs://$BUCKET/temp" \
          --parameters="inputFilePattern=gs://spls/gsp323/lab.csv,JSONPath=gs://spls/gsp323/lab.schema,outputTable=$PROJECT_ID:$DATASET.$TABLE,bigQueryLoadingTemporaryDirectory=gs://$BUCKET/bigquery_temp,javascriptTextTransformGcsPath=gs://spls/gsp323/lab.js,javascriptTextTransformFunctionName=transform" \
          --format='value(job.id)' 2>/tmp/gsp323-submit.err)"; then
          job_id="$(printf '%s' "$out" | tr -d '[:space:]')"
        else
          warn "Dataflow submit failed:"; err_tail /tmp/gsp323-submit.err 20 >&2
          job_id=""
        fi
      else
        warn "CLI lacks 'dataflow jobs run --gcs-location'. REST fallback: POST https://dataflow.googleapis.com/v1b3/projects/$PROJECT_ID/locations/$REGION/templates:launch"
        job_id="$(DF_JOB_NAME="$job_name" python3 - <<'PYEOF'
import json, os, subprocess, sys, urllib.error, urllib.request
token = subprocess.check_output(["gcloud", "auth", "print-access-token"]).decode().strip()
p, r, b = os.environ["PROJECT_ID"], os.environ["REGION"], os.environ["BUCKET"]
ds, tb = os.environ["DATASET"], os.environ["TABLE"]
body = {"jobName": os.environ["DF_JOB_NAME"],
  "gcsPath": f"gs://dataflow-templates-{r}/latest/GCS_Text_to_BigQuery",
  "environment": {"tempLocation": f"gs://{b}/temp", "serviceAccountEmail": os.environ["COMPUTE_SA"], "workerMachineType": "e2-standard-2"},
  "parameters": {"inputFilePattern": "gs://spls/gsp323/lab.csv",
    "JSONPath": "gs://spls/gsp323/lab.schema",
    "outputTable": f"{p}:{ds}.{tb}",
    "bigQueryLoadingTemporaryDirectory": f"gs://{b}/bigquery_temp",
    "javascriptTextTransformGcsPath": "gs://spls/gsp323/lab.js",
    "javascriptTextTransformFunctionName": "transform"}}
req = urllib.request.Request(f"https://dataflow.googleapis.com/v1b3/projects/{p}/locations/{r}/templates:launch",
  data=json.dumps(body).encode(), method="POST",
  headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"})
try:
    resp = json.loads(urllib.request.urlopen(req).read().decode())
except urllib.error.HTTPError as e:
    print(f"HTTP {e.code}: {e.read().decode()[:500]}", file=sys.stderr); sys.exit(1)
print(resp["job"]["id"])
PYEOF
)" || job_id=""
      fi
      if [ -z "$job_id" ]; then
        # A submitter can exit nonzero after creating the job: ask the API.
        # The jobs list lags a fresh submit by seconds, so retry discovery
        # a few times instead of dying on the first empty list.
        warn "No job id from the submitter; discovering by name via the API."
        local disc_try
        for disc_try in 1 2 3 4; do
          if find_dataflow_job "$job_name" "$1"; then
            job_id="$DF_FOUND_ID"
            log "Discovered job via API: $job_id (state $DF_FOUND_STATE)"
            break
          fi
          log "Discovery attempt $disc_try found nothing yet (list lag?); waiting 10s"
          sleep 10
        done
      fi
      [ -n "$job_id" ] || die "Dataflow job submit produced no discoverable job id (see stderr above)."
    }
    # df_job_errors <job-id>: print the job's ERROR messages (the worker
    # failure reason lives here, not in `jobs describe`). Empty output =
    # messages unreadable; caller falls back to the propagation resubmit.
    df_job_errors() {
      local tok; tok="$(gcloud auth print-access-token 2>/dev/null || true)"
      [ -n "$tok" ] || return 0
      curl -s -H "Authorization: Bearer $tok" \
        "https://dataflow.googleapis.com/v1b3/projects/$PROJECT_ID/locations/$REGION/jobs/$1/messages" 2>/dev/null \
        | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for m in d.get("jobMessages", []):
    if m.get("messageImportance") in ("JOB_MESSAGE_ERROR", "JOB_MESSAGE_BASIC"):
        print(m.get("messageImportance", ""), (m.get("messageText") or "")[:400])
' 2>/dev/null | tail -n 10 || true
    }
    COMPUTE_SA="$compute_sa" submit_dataflow ""
    log "Dataflow job id: $job_id"
    if ! poll_dataflow "$job_id" 1800; then
      # First FAILED seconds after identity creation is usually the
      # service-agent propagation race — but a deterministic failure
      # (UDF/schema) would just burn another cycle. Read the job's
      # ERROR messages and resubmit only when they name an access /
      # propagation cause, or when messages are unreadable.
      local df_errs=""
      df_errs="$(df_job_errors "$job_id")"
      if [ -n "$df_errs" ]; then
        warn "Dataflow job ERROR messages:"; printf '%s\n' "$df_errs" >&2
      fi
      if [ -n "$df_errs" ] && ! grep -qiE 'service account|permission|propagat|403|access' <<<"$df_errs"; then
        die "Dataflow job failed for a non-propagation reason (see ERROR messages above); not resubmitting blindly."
      fi
      warn "Treating as a possible propagation race: waiting 75s, re-ensuring identity, resubmitting once."
      sleep 75
      ensure_service_identity dataflow.googleapis.com || true
      wait_service_agent dataflow.googleapis.com roles/dataflow.serviceAgent || true
      failed_id="$job_id"
      COMPUTE_SA="$compute_sa" submit_dataflow "$failed_id"
      log "Resubmitted Dataflow job id: $job_id"
      poll_dataflow "$job_id" 1800 || die "Dataflow job failed after the propagation resubmit; see diagnostics above."
    fi
    get_bq_rows; rows="$BQ_ROWS"
    log "Table $DATASET.$TABLE rows: $rows"
    [ "$rows" -gt 0 ] || die "Dataflow job finished DONE but the table has 0 rows; check the job in Console before checking progress."
  fi

  # ----- Task 2: Managed Apache Spark SparkPageRank -----
  log "=== Task 2: Managed Apache Spark job ==="
  gcloud dataproc clusters list --region="$REGION" --format='table(clusterName,status.state)' 2>/dev/null || true
  # Idle-delete flag spelling: current gcloud renamed --max-idle to
  # --delete-max-idle; the lab hint still shows the old spelling. Gate
  # on the installed CLI instead of assuming either (fix8).
  local idle_flag="--max-idle=15m"
  if cli_has "gcloud dataproc clusters create" "delete-max-idle"; then
    idle_flag="--delete-max-idle=15m"
  fi
  log "Dataproc idle-delete flag route: $idle_flag"
  create_dataproc_cluster() {
    log "Creating cluster $CLUSTER_NAME (N2D n2d-standard-2, 2 workers, 100GB disks, external IPs allowed)"
    run_create_or_exists "Dataproc cluster $CLUSTER_NAME" gcloud dataproc clusters create "$CLUSTER_NAME" --region="$REGION" \
      --master-machine-type=n2d-standard-2 --worker-machine-type=n2d-standard-2 \
      --master-boot-disk-type=pd-standard --worker-boot-disk-type=pd-standard \
      --num-masters=1 --num-workers=2 --master-boot-disk-size=100GB --worker-boot-disk-size=100GB \
      "$idle_flag" --image-version=2.2-debian12
  }
  cluster_shape_ok() {
    gcloud dataproc clusters describe "$CLUSTER_NAME" --region="$REGION" --format=json >/tmp/gsp323-dpcluster.json 2>/tmp/gsp323-dpdesc.err \
      || { warn "Dataproc cluster not readable:"; err_tail /tmp/gsp323-dpdesc.err 10 >&2; return 1; }
    python3 - <<'PYEOF'
import json
d = json.load(open("/tmp/gsp323-dpcluster.json"))
cfg = d.get("config", {})
problems = []
mt = cfg.get("masterConfig", {}).get("machineTypeUri", "").rsplit("/", 1)[-1]
wt = cfg.get("workerConfig", {}).get("machineTypeUri", "").rsplit("/", 1)[-1]
nw = cfg.get("workerConfig", {}).get("numInstances", 0)
if mt != "n2d-standard-2": problems.append("master=" + mt)
if wt != "n2d-standard-2": problems.append("worker=" + wt)
if nw != 2: problems.append("workers=" + str(nw))
# Lab table: Standard Persistent Disk on both node types. The API omits
# bootDiskType when it is the pd-standard default, so absent = pd-standard.
mdt = cfg.get("masterConfig", {}).get("diskConfig", {}).get("bootDiskType", "pd-standard")
wdt = cfg.get("workerConfig", {}).get("diskConfig", {}).get("bootDiskType", "pd-standard")
if mdt != "pd-standard": problems.append("masterDisk=" + str(mdt))
if wdt != "pd-standard": problems.append("workerDisk=" + str(wdt))
if problems:
    print("MISMATCH:", "; ".join(problems)); raise SystemExit(1)
print("Dataproc cluster shape verified: n2d-standard-2 master + 2 workers.")
PYEOF
  }
  # Ensure loop: a cluster found DELETING (15m idle-delete), STOPPED or
  # ERROR, or with the wrong shape, is disposable in this lab — delete
  # and recreate instead of polling a corpse or dying on shape (fix8).
  local cluster_ready=0 cyc
  for cyc in 1 2 3; do
    DP_CLUSTER="$CLUSTER_NAME"; get_dataproc_cluster_state || true
    log "Cluster ensure cycle $cyc: state=$POLL_STATE"
    case "$POLL_STATE" in
      RUNNING) ;;
      STOPPED)
        log "Cluster STOPPED; starting it"
        gcloud dataproc clusters start "$CLUSTER_NAME" --region="$REGION" || die "Dataproc cluster start failed" ;;
      DELETING|ERROR)
        log "Cluster $POLL_STATE; deleting so it can be recreated clean"
        gcloud dataproc clusters delete "$CLUSTER_NAME" --region="$REGION" --quiet || true
        poll_state "Dataproc cluster $CLUSTER_NAME deletion" get_dataproc_cluster_state NOT_FOUND "ERROR" 600 diag_dataproc_cluster || true
        create_dataproc_cluster || die "Dataproc cluster create failed" ;;
      NOT_FOUND)
        create_dataproc_cluster || die "Dataproc cluster create failed" ;;
      *) log "Cluster state $POLL_STATE; polling for RUNNING" ;;
    esac
    if ! poll_dataproc_cluster "$CLUSTER_NAME" 1200; then
      DP_CLUSTER="$CLUSTER_NAME"; get_dataproc_cluster_state || true
      case "$POLL_STATE" in
        DELETING|STOPPED|ERROR|NOT_FOUND) warn "Cluster went $POLL_STATE during poll; re-entering ensure loop"; continue ;;
        *) break ;;
      esac
    fi
    if cluster_shape_ok; then cluster_ready=1; break; fi
    warn "Cluster shape mismatch (see above); the cluster is disposable here — deleting and recreating once with lab shape"
    gcloud dataproc clusters delete "$CLUSTER_NAME" --region="$REGION" --quiet || true
    poll_state "Dataproc cluster $CLUSTER_NAME deletion" get_dataproc_cluster_state NOT_FOUND "ERROR" 600 diag_dataproc_cluster || true
  done
  [ "$cluster_ready" = "1" ] || die "Dataproc cluster not RUNNING with lab shape after ensure cycles"

  local master master_zone
  master="$(gcloud dataproc clusters describe "$CLUSTER_NAME" --region="$REGION" --format='value(config.masterConfig.instanceNames[0])' 2>/dev/null || true)"
  [ -n "$master" ] || die "Master instance name not found for cluster $CLUSTER_NAME"
  master_zone="$(gcloud compute instances list --filter="name=$master" --format='value(zone)' 2>/dev/null | head -n 1)"
  # value(zone) returns the full zone URL; --zone wants the short name.
  master_zone="${master_zone##*/}"
  [ -n "$master_zone" ] || die "Master zone not found for $master"
  log "Master: $master ($master_zone)"

  local hdfs_ok=0 attempt ssh_out=""
  for attempt in 1 2 3 4 5; do
    log "HDFS copy attempt $attempt (cp -f every time: a truncated /data.txt from a killed copy must not be reused)"
    # --quiet + BatchMode: first SSH from a fresh Cloud Shell otherwise
    # blocks on gcloud's interactive key/host prompts (live hang 2026-12-17).
    # timeout bounds each attempt so a stalled connection retries instead
    # of hanging the run.
    if ssh_out="$(timeout 240 gcloud --quiet compute ssh "$master" --zone="$master_zone" --ssh-flag="-o BatchMode=yes" --ssh-flag="-o ConnectTimeout=30" --ssh-flag="-o StrictHostKeyChecking=no" --command="hdfs dfs -cp -f gs://spls/gsp323/data.txt /data.txt; hdfs dfs -ls /data.txt" 2>&1)"; then
      printf '%s\n' "$ssh_out" | tail -n 10
      hdfs_ok=1; break
    fi
    warn "SSH/HDFS attempt $attempt failed; full output (warning noise filtered):"
    printf '%s\n' "$ssh_out" | grep -v -iE 'urllib3|RequestsDependencyWarning|warnings\.warn' | tail -n 60 >&2 || true
    warn "Retrying in 20s"
    sleep 20
  done
  [ "$hdfs_ok" = "1" ] || die "HDFS copy failed after retries. SSH to $master manually, run 'hdfs dfs -cp gs://spls/gsp323/data.txt /data.txt', then rerun this script."

  local spark_done spark_active
  # A DONE job only counts when it is THIS lab's SparkPageRank job on this
  # cluster (any other DONE job would be a false resume skip). A still
  # PENDING/RUNNING PageRank job is polled instead of duplicated (fix8).
  spark_done="$(gcloud dataproc jobs list --region="$REGION" --format=json 2>/dev/null | python3 -c '
import json,sys
cluster = sys.argv[1]
try:
    jobs = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for j in jobs:
    state = j.get("status", {}).get("state", "")
    place = j.get("placement", {}).get("clusterName", "")
    main_class = j.get("sparkJob", {}).get("mainClass", "")
    if state == "DONE" and place == cluster and "SparkPageRank" in main_class:
        print(j.get("reference", {}).get("jobId", ""))
        break
' "$CLUSTER_NAME" | head -n 1)"
  spark_active="$(gcloud dataproc jobs list --region="$REGION" --format=json 2>/dev/null | python3 -c '
import json,sys
cluster = sys.argv[1]
try:
    jobs = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for j in jobs:
    state = j.get("status", {}).get("state", "")
    place = j.get("placement", {}).get("clusterName", "")
    main_class = j.get("sparkJob", {}).get("mainClass", "")
    if state in ("PENDING", "RUNNING") and place == cluster and "SparkPageRank" in main_class:
        print(j.get("reference", {}).get("jobId", ""))
        break
' "$CLUSTER_NAME" | head -n 1)"
  if [ -n "$spark_done" ]; then
    log "Resume: Spark job $spark_done already DONE on $CLUSTER_NAME; skipping submit"
  elif [ -n "$spark_active" ]; then
    log "Resume: Spark job $spark_active already active on $CLUSTER_NAME; polling it instead of submitting a duplicate"
    poll_dataproc_job "$spark_active" 1800 || die "Spark job failed"
  else
    local spark_args=(gcloud dataproc jobs submit spark --cluster="$CLUSTER_NAME" --region="$REGION"
      --class=org.apache.spark.examples.SparkPageRank
      --jars=file:///usr/lib/spark/examples/jars/spark-examples.jar)
    if cli_has "gcloud dataproc jobs submit spark" "max-failures-per-hour"; then
      spark_args+=(--max-failures-per-hour=1)
      log "Spark route: CLI with --max-failures-per-hour=1"
    else
      log "Spark route: CLI without max-failures flag (not in this CLI version; REST: POST https://dataproc.googleapis.com/v1/projects/$PROJECT_ID/regions/$REGION/jobs:submit)"
    fi
    local spark_id
    spark_id="$("${spark_args[@]}" --async --format='value(reference.jobId)' -- /data.txt 2>/tmp/gsp323-spark.err || true)"
    if [ -z "$spark_id" ]; then
      warn "Spark submit returned no job id:"; err_tail /tmp/gsp323-spark.err 20 >&2
      spark_id="$(gcloud dataproc jobs list --region="$REGION" --format=json 2>/dev/null | python3 -c '
import json,sys
cluster = sys.argv[1]
try:
    jobs = json.load(sys.stdin)
except Exception:
    sys.exit(0)
active = [j for j in jobs if j.get("placement",{}).get("clusterName")==cluster and "SparkPageRank" in j.get("sparkJob",{}).get("mainClass","") and j.get("status",{}).get("state","") in ("PENDING","RUNNING")]
if active:
    print(active[0].get("reference",{}).get("jobId",""))
' "$CLUSTER_NAME")"
      [ -n "$spark_id" ] && log "Discovered Spark job via API: $spark_id"
    fi
    [ -n "$spark_id" ] || die "Spark job submit returned no job id (see stderr above)"
    log "Spark job id: $spark_id"
    poll_dataproc_job "$spark_id" 1800 || die "Spark job failed"
  fi

  # ----- Task 3: Speech-to-Text -----
  log "=== Task 3: Speech-to-Text API ==="
  get_api_key
  cat > speech-request.json <<'EOF'
{
  "config": {
      "encoding":"FLAC",
      "languageCode": "en-US"
  },
  "audio": {
      "uri":"gs://spls/gsp323/task3.flac"
  }
}
EOF
  python3 -m json.tool speech-request.json >/dev/null || die "speech-request.json did not parse (internal error)."
  # A just-created API key can 400 "API key not valid" for a short
  # propagation window; retry 400/403 a few times before dying (fix8).
  local speech_try
  SPEECH_CODE=""
  # fix11: primary route is the live-proven OAuth token + quota-project
  # header (17 Dec 2026: user-token call without x-goog-user-project failed
  # Task 3 check; with the header it passed). API-key route stays as fallback.
  SPEECH_TOKEN="$(gcloud auth print-access-token 2>/dev/null || true)"
  for speech_try in 1 2 3 4; do
    if [ -n "$SPEECH_TOKEN" ]; then
      SPEECH_CODE="$(curl -s -o speech-result.json -w '%{http_code}' -X POST -H "Authorization: Bearer $SPEECH_TOKEN" -H "x-goog-user-project: $PROJECT_ID" -H "Content-Type: application/json" --data-binary @speech-request.json \
        "https://speech.googleapis.com/v1/speech:recognize")" || die "Speech API request failed (curl error)"
      log "Speech route: OAuth token + x-goog-user-project=$PROJECT_ID"
    else
      SPEECH_CODE="$(curl -s -o speech-result.json -w '%{http_code}' -X POST -H "Content-Type: application/json" --data-binary @speech-request.json \
        "https://speech.googleapis.com/v1/speech:recognize?key=${API_KEY}")" || die "Speech API request failed (curl error)"
      log "Speech route: API key (no OAuth token available)"
    fi
    log "Speech API HTTP $SPEECH_CODE (attempt $speech_try)"
    case "$SPEECH_CODE" in
      2*) break ;;
      400|403)
        if [ "$speech_try" -lt 4 ]; then
          warn "Speech HTTP $SPEECH_CODE may be API-key propagation; waiting 20s and retrying"
          sleep 20
        fi ;;
      *) break ;;
    esac
  done
  case "$SPEECH_CODE" in 2*) ;; *) cat speech-result.json; die "Speech API returned HTTP $SPEECH_CODE";; esac
  json_check speech-result.json || { cat speech-result.json; die "Speech result invalid"; }
  python3 - <<'PYEOF' || die "Speech transcript not verified"
import json
d = json.load(open("speech-result.json"))
res = d.get("results") or []
assert res, "no results in speech response"
txt = res[0]["alternatives"][0]["transcript"]
print("Transcript:", txt[:200])
PYEOF
  storage_cp ./speech-result.json "$SPEECH_OUTPUT" "application/json" || die "Speech upload failed"
  CT="$(object_content_type "$SPEECH_OUTPUT")"
  log "Uploaded $SPEECH_OUTPUT contentType=$CT"
  if [ "$CT" != "application/json" ]; then
    warn "Content-Type is '$CT', expected application/json; re-uploading once."
    storage_cp ./speech-result.json "$SPEECH_OUTPUT" "application/json" || die "Speech re-upload failed"
    CT="$(object_content_type "$SPEECH_OUTPUT")"
    [ "$CT" = "application/json" ] || die "Speech object Content-Type still '$CT' after re-upload."
  fi

  # ----- Task 4: Natural Language entities -----
  log "=== Task 4: Cloud Natural Language API ==="
  local odin="Old Norse texts portray Odin as one-eyed and long-bearded, frequently wielding a spear named Gungnir and wearing a cloak and a broad hat."
  if cli_has "gcloud ml language" "analyze-entities"; then
    log "NL route: CLI 'gcloud ml language analyze-entities'"
    gcloud ml language analyze-entities --content="$odin" --format=json > nl-result.json 2>/tmp/gsp323-nl.err \
      || { warn "gcloud ml language failed:"; err_tail /tmp/gsp323-nl.err 10 >&2; warn "falling back to REST"; }
  fi
  if [ ! -s nl-result.json ] || ! json_check nl-result.json >/dev/null 2>&1; then
    log "NL route: REST https://language.googleapis.com/v1/documents:analyzeEntities"
    local token
    token="$(gcloud auth print-access-token 2>/dev/null || true)"
    [ -n "$token" ] || die "No access token for NL REST call"
    python3 - "$odin" "$token" <<'PYEOF' || die "NL REST call failed"
import json, sys, urllib.error, urllib.request
text, token = sys.argv[1], sys.argv[2]
body = {"document": {"type": "PLAIN_TEXT", "content": text}, "encodingType": "UTF8"}
req = urllib.request.Request("https://language.googleapis.com/v1/documents:analyzeEntities",
  data=json.dumps(body).encode(), method="POST",
  headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"})
try:
    open("nl-result.json", "w").write(urllib.request.urlopen(req).read().decode())
except urllib.error.HTTPError as e:
    print(f"HTTP {e.code}: {e.read().decode()[:500]}", file=sys.stderr); sys.exit(1)
print("NL REST ok")
PYEOF
  fi
  json_check nl-result.json || { cat nl-result.json; die "NL result invalid"; }
  python3 - <<'PYEOF' || die "NL entities not verified"
import json
d = json.load(open("nl-result.json"))
ents = d.get("entities") or []
names = [e.get("name") for e in ents]
print("Entities:", names[:10])
assert any("Odin" in (n or "") for n in names), "Odin entity missing"
PYEOF
  storage_cp ./nl-result.json "$NL_OUTPUT" "application/json" || die "NL upload failed"
  CT="$(object_content_type "$NL_OUTPUT")"
  log "Uploaded $NL_OUTPUT contentType=$CT"
  if [ "$CT" != "application/json" ]; then
    warn "Content-Type is '$CT', expected application/json; re-uploading once."
    storage_cp ./nl-result.json "$NL_OUTPUT" "application/json" || die "NL re-upload failed"
    CT="$(object_content_type "$NL_OUTPUT")"
    [ "$CT" = "application/json" ] || die "NL object Content-Type still '$CT' after re-upload."
  fi

  log "GSP323 done ($VERSION_MARKER). Click 'Check my progress' for each task (Dataflow/Spark jobs must show finished)."
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
