#!/bin/bash
# gsp374 fix3-2026-12-15
# GSP374 Perform Predictive Data Analysis in BigQuery: Challenge Lab (course 656)
#
# Run in Cloud Shell inside the lab session:  bash gsp374.sh
#
# Fixed lab values (dataset, bucket paths, pre-loaded table names) are hardcoded.
# Instance-randomised values (events/tags table names, UDF names, model name,
# field dimensions, goal-mouth coordinates) are runtime-detected when a previous
# run already created them, otherwise prompted with read -p (no default) so you
# copy them from your own task text. Any value can also be preset via env, e.g.
#   EVENT_TABLE=events545 X_AXIS=105 bash gsp374.sh
#
# Every query is printed, dry-run first, then executed and verified by an
# end-state query (row counts / INFORMATION_SCHEMA). Re-runs are resume-safe:
# tables that already hold rows are not reloaded and the model is only retrained
# when missing.
#
# fix2-2026-12-15 (audit): prompt EOF dies instead of looping; preset env
# values are validated like typed ones; bq_scalar surfaces real stderr instead
# of swallowing it; table/model listing parsed from JSON (csv f1 fallback) -
# the fix1 csv cut -f2 read the Type column, never the tableId; dataset
# create is ALREADY_EXISTS-safe (--force) with location read-back; exact (=)
# routine/model existence checks (LIKE treats _ as a wildcard); model poll
# trimmed to 120s with diagnostics; final verification is a hard gate.
# bq runs with --synchronous_mode=true (the default, now explicit): the bq
# reference states the command waits and returns the job completion status
# as the exit code, so a BigQuery job that ends DONE with status.errorResult
# exits non-zero and run_query/load die with the real error printed.

set -uo pipefail

MARKER="gsp374 fix3-2026-12-15"
DATASET="soccer"
BUCKET="gs://spls/bq-soccer-analytics"

log()  { echo "[gsp374] $*"; }
warn() { echo "[gsp374][WARN] $*" >&2; }
die()  { echo "[gsp374][ERROR] $*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# State helpers. BigQuery job states are PENDING/RUNNING/DONE (JobStatus.state
# in the BigQuery v2 discovery doc); DONE alone does not mean success -
# JobStatus.errorResult present means the job completed and failed. bq with
# --synchronous_mode=true maps that to a non-zero exit code, which run_query
# and load_table treat as fatal. normalize_state trims/uppercases and strips
# enum prefixes so human-cased or prefixed states compare correctly.
# ---------------------------------------------------------------------------
normalize_state() { # normalize_state <raw> -> normalized state on stdout
  local s
  s="$(printf '%s' "${1:-}" | tr -d '[:space:]' | tr '[:lower:]' '[:upper:]')"
  s="${s#JOB_STATE_}"
  printf '%s' "$s"
}

job_state_class() { # job_state_class <raw> -> SUCCESS|FAILURE|ACTIVE|UNKNOWN
  local s
  s="$(normalize_state "${1:-}")"
  case "$s" in
    DONE|SUCCEEDED|SUCCESS) printf 'SUCCESS' ;;
    FAILED|FAILURE|CANCELLED|CANCELED|DRAINED|STOPPED|ERROR) printf 'FAILURE' ;;
    PENDING|RUNNING|QUEUED|UPDATING|ACTIVE) printf 'ACTIVE' ;;
    *) printf 'UNKNOWN' ;;
  esac
}

is_positive_int() { # is_positive_int <value>
  [[ "${1:-}" =~ ^[0-9]+$ ]] && [ "$1" -gt 0 ]
}

# ---------------------------------------------------------------------------
# Bounded poll: poll_until <max_tries> <sleep_seconds> <command...>
# Returns 0 as soon as the command succeeds, 1 after max_tries failures.
# The command's stdout+stderr are captured (never swallowed silently): the
# first failure's output is printed once so an argument/permission error is
# visible immediately instead of after a full timeout, and every attempt
# logs elapsed time.
# ---------------------------------------------------------------------------
poll_until() {
  local max_tries="$1" sleep_s="$2"; shift 2
  local try=1 elapsed=0 out="" out_file=""
  out_file="$(mktemp)"
  while [ "$try" -le "$max_tries" ]; do
    if "$@" >"$out_file" 2>&1; then
      rm -f "$out_file"
      return 0
    fi
    out="$(cat "$out_file")"
    if [ "$try" -eq 1 ] && [ -n "$out" ]; then
      warn "poll: first attempt output: $out"
    fi
    log "poll: attempt $try/$max_tries not ready yet (elapsed ${elapsed}s, timeout $((max_tries * sleep_s))s): $*"
    if [ "$try" -lt "$max_tries" ]; then
      sleep "$sleep_s"
      elapsed=$((elapsed + sleep_s))
    fi
    try=$((try + 1))
  done
  rm -f "$out_file"
  return 1
}

# ---------------------------------------------------------------------------
# Prompts (validated, no defaults). Skipped when the env var is already set.
# ---------------------------------------------------------------------------

# Normalise a BigQuery name the user copied from lab text: lab text shows
# qualified names (soccer.GetShotDistanceToGoal145, `dataset.table`,
# project.dataset.table) while the script needs the bare name and adds the
# dataset itself. Strip backticks/whitespace and any dot prefix instead of
# rejecting the natural copy-paste (live lesson, GSP374 15 Dec 2026).
normalize_name() { # normalize_name <value> -> bare name on stdout
  local v="$1"
  v="${v//\`/}"
  v="$(printf '%s' "$v" | tr -d '[:space:]')"
  v="${v##*.}"
  printf '%s' "$v"
}

prompt_name() { # prompt_name VAR "description"
  local var="$1" desc="$2" val=""
  if [ -n "${!var:-}" ]; then
    local preset_norm; preset_norm="$(normalize_name "${!var}")"
    if [[ "$preset_norm" =~ ^[A-Za-z][A-Za-z0-9_]*$ ]]; then
      [ "$preset_norm" != "${!var}" ] && log "$var preset '${!var}' normalised to '$preset_norm'"
      printf -v "$var" '%s' "$preset_norm"; export "$var"
      log "$var = ${!var} (preset)"; return 0
    fi
    warn "preset $var='${!var}' is not a valid BigQuery name - ignoring it and prompting instead"
    unset "$var"
  fi
  while true; do
    read -r -p "Enter $desc: " val || die "stdin closed while waiting for $var - re-run interactively or preset $var via env"
    local norm; norm="$(normalize_name "$val")"
    if [[ "$norm" =~ ^[A-Za-z][A-Za-z0-9_]*$ ]]; then
      [ "$norm" != "$val" ] && log "normalised '$val' -> '$norm' (dataset/project prefix stripped)"
      printf -v "$var" '%s' "$norm"; export "$var"; return 0
    fi
    warn "Invalid name '$val' - letters, digits and underscores only, starting with a letter. A dataset prefix (soccer.) is stripped automatically; copy the name from your task text."
  done
}

prompt_number() { # prompt_number VAR "description"
  local var="$1" desc="$2" val=""
  if [ -n "${!var:-}" ]; then
    if [[ "${!var}" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
      log "$var = ${!var} (preset)"; return 0
    fi
    warn "preset $var='${!var}' is not a plain number - ignoring it and prompting instead"
    unset "$var"
  fi
  while true; do
    read -r -p "Enter $desc: " val || die "stdin closed while waiting for $var - re-run interactively or preset $var via env"
    if [[ "$val" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
      printf -v "$var" '%s' "$val"; export "$var"; return 0
    fi
    warn "Invalid number '$val' - enter a plain number copied from your task text."
  done
}

# ---------------------------------------------------------------------------
# BigQuery helpers
# ---------------------------------------------------------------------------
bq_scalar() { # bq_scalar "SELECT ..." -> prints first data value; on bq failure prints the real stderr to stderr and returns non-zero
  local out_file="" err_file="" rc=0 value=""
  out_file="$(mktemp)"; err_file="$(mktemp)"
  bq --synchronous_mode=true query --use_legacy_sql=false --format=csv --quiet "$1" >"$out_file" 2>"$err_file" || rc=$?
  if [ "$rc" -ne 0 ]; then
    warn "bq query failed (rc=$rc): $(cat "$err_file")"
    rm -f "$out_file" "$err_file"
    return "$rc"
  fi
  if [ ! -s "$out_file" ]; then
    warn "bq query returned empty output (no CSV header) for: $1"
    rm -f "$out_file" "$err_file"
    return 1
  fi
  # csv format carries a header row; the first data row is line 2. Values
  # handled here (counts, routine/model names) contain no whitespace.
  value="$(sed -n '2p' "$out_file" | tr -d '[:space:]')"
  rm -f "$out_file" "$err_file"
  printf '%s' "$value"
  return 0
}

table_rows() { # table_rows <table> -> row count or empty
  bq_scalar "SELECT COUNT(*) FROM \`$DATASET.$1\`"
}

table_exists() { # table_exists <table> -> 0 exists, 1 not found, 2 other error (stderr printed)
  local err_file="" rc=0
  err_file="$(mktemp)"
  bq show --format=none "$PROJECT_ID:$DATASET.$1" >/dev/null 2>"$err_file" || rc=$?
  if [ "$rc" -eq 0 ]; then rm -f "$err_file"; return 0; fi
  if grep -qi "not found" "$err_file"; then rm -f "$err_file"; return 1; fi
  warn "bq show $DATASET.$1 failed (rc=$rc): $(cat "$err_file")"
  rm -f "$err_file"
  return 2
}

# --- JSON read-back helpers (real JSON parser: python3 json) -----------------
# bq --format=json output shapes (BigQuery v2): tables.list entries carry
# tableReference.tableId, models.list entries carry modelReference.modelId,
# datasets.get carries location, tables.get carries schema.fields[] and
# numRows, models.get carries modelType. Names are normalized to the short
# id so short (events545) and full (project:soccer.events545) forms match.
py_list_ids() { # py_list_ids <table|model> ; bq ls JSON on stdin -> short ids
  python3 -c '
import json, sys
kind = sys.argv[1]
try:
    data = json.load(sys.stdin)
except Exception as e:
    print(f"json parse failed: {e}", file=sys.stderr); sys.exit(1)
if isinstance(data, dict):
    data = data.get("tables") or data.get("models") or []
for item in data:
    ref = item.get("tableReference") if kind == "table" else item.get("modelReference")
    if ref:
        name = ref.get("tableId") or ref.get("modelId") or ""
    else:
        name = item.get("id") or ""
    name = name.split(":")[-1].split(".")[-1].strip()
    if name:
        print(name)
' "$1"
}

py_csv_ids() { # bq ls --format=csv on stdin -> short ids (first column is tableId/modelId)
  python3 -c '
import csv, sys
rows = list(csv.reader(sys.stdin))
for row in rows[1:]:
    if row:
        name = row[0].split(":")[-1].split(".")[-1].strip()
        if name:
            print(name)
'
}

list_table_ids() { # list_table_ids -> short table ids in $DATASET, one per line
  local out_file="" err_file="" rc=0 ids=""
  out_file="$(mktemp)"; err_file="$(mktemp)"
  bq ls --format=json "$DATASET" >"$out_file" 2>"$err_file" || rc=$?
  if [ "$rc" -ne 0 ]; then
    warn "bq ls $DATASET failed (rc=$rc): $(cat "$err_file")"
    rm -f "$out_file" "$err_file"; return "$rc"
  fi
  ids="$(py_list_ids table <"$out_file" 2>"$err_file")" || ids=""
  if [ -z "$ids" ] && [ -s "$out_file" ] && [ "$(tr -d '[:space:]' <"$out_file")" != "[]" ]; then
    warn "JSON table list unparseable ($(cat "$err_file")) - falling back to csv parsing"
    bq ls --format=csv "$DATASET" 2>"$err_file" | py_csv_ids || true
    rm -f "$out_file" "$err_file"; return 0
  fi
  rm -f "$out_file" "$err_file"
  [ -n "$ids" ] && printf '%s\n' "$ids"
  return 0
}

list_model_ids() { # list_model_ids -> short model ids in $DATASET, one per line
  local out_file="" err_file="" rc=0 ids=""
  out_file="$(mktemp)"; err_file="$(mktemp)"
  bq ls --models --format=json "$DATASET" >"$out_file" 2>"$err_file" || rc=$?
  if [ "$rc" -ne 0 ]; then
    warn "bq ls --models $DATASET failed (rc=$rc): $(cat "$err_file")"
    rm -f "$out_file" "$err_file"; return "$rc"
  fi
  ids="$(py_list_ids model <"$out_file" 2>"$err_file")" || ids=""
  if [ -z "$ids" ] && [ -s "$out_file" ] && [ "$(tr -d '[:space:]' <"$out_file")" != "[]" ]; then
    warn "JSON model list unparseable ($(cat "$err_file")) - falling back to csv parsing"
    bq ls --models --format=csv "$DATASET" 2>"$err_file" | py_csv_ids || true
    rm -f "$out_file" "$err_file"; return 0
  fi
  rm -f "$out_file" "$err_file"
  [ -n "$ids" ] && printf '%s\n' "$ids"
  return 0
}

dataset_location() { # dataset_location -> normalized location or empty (stderr printed on failure)
  local out_file="" err_file="" rc=0 loc=""
  out_file="$(mktemp)"; err_file="$(mktemp)"
  bq show --format=json "$PROJECT_ID:$DATASET" >"$out_file" 2>"$err_file" || rc=$?
  if [ "$rc" -ne 0 ]; then
    warn "bq show dataset $DATASET failed (rc=$rc): $(cat "$err_file")"
    rm -f "$out_file" "$err_file"; return "$rc"
  fi
  loc="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("location",""))' <"$out_file" 2>"$err_file")" || loc=""
  if [ -z "$loc" ]; then
    warn "dataset JSON had no parseable location: $(cat "$err_file")"
    rm -f "$out_file" "$err_file"; return 1
  fi
  rm -f "$out_file" "$err_file"
  normalize_state "$loc"
  return 0
}

verify_table_schema() { # verify_table_schema <table> -> dies unless schema read-back parses with >=1 field
  local table="$1" out_file="" err_file="" rc=0 fields="" num_rows=""
  out_file="$(mktemp)"; err_file="$(mktemp)"
  bq show --format=json "$PROJECT_ID:$DATASET.$table" >"$out_file" 2>"$err_file" || rc=$?
  if [ "$rc" -ne 0 ]; then
    warn "bq show $DATASET.$table failed (rc=$rc): $(cat "$err_file")"
    rm -f "$out_file" "$err_file"
    die "verify failed: table $DATASET.$table is not readable after load"
  fi
  fields="$(python3 -c '
import json, sys
d = json.load(sys.stdin)
names = [f.get("name","") for f in d.get("schema",{}).get("fields",[])]
print(",".join(n for n in names if n))
print(d.get("numRows",""))
' <"$out_file" 2>"$err_file")" || fields=""
  rm -f "$out_file" "$err_file"
  num_rows="$(printf '%s\n' "$fields" | sed -n '2p')"
  fields="$(printf '%s\n' "$fields" | sed -n '1p')"
  [ -n "$fields" ] || die "verify failed: table $DATASET.$table schema read-back had no fields"
  log "verify: $DATASET.$table schema fields: $fields${num_rows:+ (numRows=$num_rows)}"
}

model_type_of() { # model_type_of -> normalized modelType or empty
  local out_file="" err_file="" rc=0 mt=""
  out_file="$(mktemp)"; err_file="$(mktemp)"
  bq show --model --format=json "$PROJECT_ID:$DATASET.$MODEL" >"$out_file" 2>"$err_file" || rc=$?
  if [ "$rc" -ne 0 ]; then
    warn "bq show --model $DATASET.$MODEL failed (rc=$rc): $(cat "$err_file")"
    rm -f "$out_file" "$err_file"; return "$rc"
  fi
  mt="$(python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("modelType") or d.get("model_type") or "")' <"$out_file" 2>"$err_file")" || mt=""
  rm -f "$out_file" "$err_file"
  mt="$(normalize_state "$mt")"
  [ "$mt" = "LOGISTIC_REG" ] && mt="LOGISTIC_REGRESSION"
  printf '%s' "$mt"
}

run_query() { # run_query "<label>" "<sql>" [max_rows_to_show]
  local label="$1" sql="$2" show="${3:-20}"
  log "--- $label ---"
  echo "$sql"
  log "dry-run: $label"
  # stdout discarded, stderr kept visible: a dry-run rejection prints the
  # real BigQuery error above the die message.
  if ! bq --synchronous_mode=true query --use_legacy_sql=false --dry_run "$sql" >/dev/null; then
    die "dry-run failed for: $label (see the error above, fix the panel values, then re-run - the script is resume-safe)"
  fi
  log "executing: $label"
  # --synchronous_mode=true: bq waits for the job and returns its completion
  # status as the exit code, so a job ending DONE with status.errorResult
  # fails here with the real error printed, never as a phantom success.
  if ! bq --synchronous_mode=true query --use_legacy_sql=false --max_rows="$show" "$sql"; then
    die "query failed for: $label (BigQuery job error printed above)"
  fi
}

load_table() { # load_table <table> <format> <gcs_file>
  local table="$1" format="$2" file="$3" rows=""
  if table_exists "$table"; then
    rows="$(table_rows "$table")"
    if is_positive_int "$rows"; then
      log "Task 1: $DATASET.$table already holds $rows rows - skipping load (resume)"
      verify_table_schema "$table"
      return 0
    fi
  fi
  log "Task 1: loading $BUCKET/$file -> $DATASET.$table ($format)"
  # --synchronous_mode=true: a load job ending DONE with errorResult exits
  # non-zero here with the real error printed.
  bq --synchronous_mode=true load --replace --autodetect --source_format="$format" \
    "$PROJECT_ID:$DATASET.$table" "$BUCKET/$file" \
    || die "bq load failed for $table from $file"
  rows="$(table_rows "$table")"
  is_positive_int "$rows" || die "verify failed: $DATASET.$table is empty after load (rows='${rows}')"
  log "verify: $DATASET.$table rows=$rows"
  verify_table_schema "$table"
}

detect_routine() { # detect_routine <LIKE pattern> -> routine name or empty
  bq_scalar "SELECT routine_name FROM \`$DATASET.INFORMATION_SCHEMA.ROUTINES\` WHERE routine_name LIKE '$1' ORDER BY routine_name LIMIT 1"
}

detect_model() { # detect_model <LIKE pattern> -> model name or empty
  bq_scalar "SELECT model_name FROM \`$DATASET.INFORMATION_SCHEMA.MODELS\` WHERE model_name LIKE '$1' ORDER BY model_name LIMIT 1"
}

routine_exists_exact() { # routine_exists_exact <name> -> exact match (LIKE would treat _ as a wildcard)
  [ "$(bq_scalar "SELECT routine_name FROM \`$DATASET.INFORMATION_SCHEMA.ROUTINES\` WHERE routine_name = '$1' LIMIT 1")" = "$1" ]
}

model_exists() { # model_exists (uses $MODEL) -> exact match (LIKE would treat _ as a wildcard)
  [ "$(bq_scalar "SELECT model_name FROM \`$DATASET.INFORMATION_SCHEMA.MODELS\` WHERE model_name = '$MODEL' LIMIT 1")" = "$MODEL" ]
}

print_model_diagnostics() {
  warn "models currently in $DATASET (INFORMATION_SCHEMA.MODELS):"
  bq --synchronous_mode=true query --use_legacy_sql=false --format=csv \
    "SELECT model_name, model_type FROM \`$DATASET.INFORMATION_SCHEMA.MODELS\` ORDER BY model_name" >&2 || true
  warn "bq ls --models $DATASET:"
  bq ls --models --format=csv "$DATASET" >&2 || true
}

ensure_dataset() { # create $DATASET in US if needed; read back and enforce location
  local loc="" tables="" models=""
  if loc="$(dataset_location)"; then
    log "dataset $DATASET exists (location=$loc)"
  else
    log "dataset $DATASET not readable - creating it (US, ALREADY_EXISTS-safe)"
    # bq mk --force: exit 0 when the dataset already exists (resume race).
    bq mk --force --dataset --location=US "$PROJECT_ID:$DATASET" \
      || die "could not create dataset $DATASET"
    loc="$(dataset_location)" || die "verify failed: dataset $DATASET not readable after create"
    log "dataset $DATASET created (location=$loc)"
  fi
  if [ "$loc" != "US" ]; then
    tables="$(list_table_ids || true)"
    models="$(list_model_ids || true)"
    if [ -z "$tables" ] && [ -z "$models" ]; then
      warn "dataset $DATASET is in $loc but the lab bucket $BUCKET is US and the dataset is empty - recreating it in US"
      bq rm --recursive --force "$PROJECT_ID:$DATASET" || die "could not delete empty wrong-location dataset $DATASET"
      poll_until 6 5 dataset_gone || die "dataset $DATASET still readable after delete - wait a minute and re-run"
      bq mk --force --dataset --location=US "$PROJECT_ID:$DATASET" || die "could not recreate dataset $DATASET in US"
      loc="$(dataset_location)" || die "verify failed: dataset $DATASET not readable after recreate"
    else
      die "dataset $DATASET location is $loc, expected US (loads from $BUCKET would fail cross-location) and it already holds data - delete/recreate it in US in the console, then re-run"
    fi
  fi
  [ "$loc" = "US" ] || die "verify failed: dataset $DATASET location=$loc, expected US"
  log "verify: dataset $DATASET location=US"
}

dataset_gone() { # dataset_gone -> 0 when the dataset show fails with Not found
  local err_file="" rc=0
  err_file="$(mktemp)"
  bq show --format=none "$PROJECT_ID:$DATASET" >/dev/null 2>"$err_file" || rc=$?
  if [ "$rc" -ne 0 ] && grep -qi "not found" "$err_file"; then rm -f "$err_file"; return 0; fi
  rm -f "$err_file"
  return 1
}

# ---------------------------------------------------------------------------
main() {
  log "=== $MARKER ==="

  command -v bq >/dev/null 2>&1 || die "bq CLI not found - run this in Cloud Shell inside the lab session"
  command -v gcloud >/dev/null 2>&1 || die "gcloud CLI not found - run this in Cloud Shell inside the lab session"
  command -v python3 >/dev/null 2>&1 || die "python3 not found - needed to parse bq JSON read-backs"
  bq version 2>/dev/null | sed -n '1p' || true

  # Project ID: auto-detect and print; prompt only if detection fails.
  PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null)}"
  [ -n "$PROJECT_ID" ] || PROJECT_ID="${DEVSHELL_PROJECT_ID:-${GOOGLE_CLOUD_PROJECT:-}}"
  if [ -z "$PROJECT_ID" ]; then
    read -r -p "Project ID auto-detection failed. Enter the lab Project ID: " PROJECT_ID || die "stdin closed while waiting for the Project ID"
  fi
  [ -n "$PROJECT_ID" ] || die "no project ID available"
  export PROJECT_ID
  gcloud config set project "$PROJECT_ID" >/dev/null || warn "gcloud config set project failed (see above) - bq calls still use explicit project references"
  log "Project ID: $PROJECT_ID"

  # API: check first, enable only if needed, warn-and-continue on permission
  # errors (student accounts often cannot enable APIs; the dataset read-back
  # below is the hard gate if the API really is unusable).
  local api_list="" api_err=""
  api_err="$(mktemp)"
  api_list="$(gcloud services list --enabled --filter="config.name:bigquery.googleapis.com" --format="value(config.name)" 2>"$api_err")" || true
  if printf '%s' "$api_list" | grep -q bigquery; then
    log "API bigquery.googleapis.com already enabled"
  else
    [ -s "$api_err" ] && warn "gcloud services list stderr: $(cat "$api_err")"
    log "API bigquery.googleapis.com not listed as enabled - attempting enable (warning only if this fails)"
    if ! gcloud services enable bigquery.googleapis.com >"$api_err" 2>&1; then
      warn "could not enable bigquery.googleapis.com: $(cat "$api_err") - continuing, the API usually already works"
    fi
  fi
  rm -f "$api_err"

  # Dataset: create if needed (ALREADY_EXISTS-safe), then read back and
  # enforce the checker-visible location (US, matching $BUCKET).
  ensure_dataset
  log "tables currently in $DATASET:"
  list_table_ids | sed 's/^/  /' || true

  # --- Resolve instance-randomised names: detect from a previous run, else prompt.
  if [ -z "${EVENT_TABLE:-}" ]; then
    local cand
    cand="$(list_table_ids | grep -E '^events[0-9]+$' | sed -n '1p')"
    if [ -n "$cand" ] && is_positive_int "$(table_rows "$cand")"; then
      EVENT_TABLE="$cand"; log "EVENT_TABLE = $EVENT_TABLE (detected, already loaded)"
    fi
  fi
  prompt_name EVENT_TABLE "the events table name from Task 1 (Table name for events.json, e.g. events545)"

  if [ -z "${TAGS_TABLE:-}" ]; then
    local cand
    cand="$(list_table_ids | grep -E '^tags2name[0-9]*$' | sed -n '1p')"
    if [ -n "$cand" ] && is_positive_int "$(table_rows "$cand")"; then
      TAGS_TABLE="$cand"; log "TAGS_TABLE = $TAGS_TABLE (detected, already loaded)"
    fi
  fi
  prompt_name TAGS_TABLE "the tags table name from Task 1 (Table name for tags2name.csv, e.g. tags2name545)"

  if [ -z "${FUNC_DIST:-}" ]; then
    FUNC_DIST="$(detect_routine 'GetShotDistanceToGoal%')"
    [ -n "$FUNC_DIST" ] && log "FUNC_DIST = $FUNC_DIST (detected in INFORMATION_SCHEMA.ROUTINES)"
  fi
  prompt_name FUNC_DIST "the shot-distance function name from Task 4 (e.g. GetShotDistanceToGoal545; a soccer. prefix is stripped automatically)"

  if [ -z "${FUNC_ANGLE:-}" ]; then
    FUNC_ANGLE="$(detect_routine 'GetShotAngleToGoal%')"
    [ -n "$FUNC_ANGLE" ] && log "FUNC_ANGLE = $FUNC_ANGLE (detected in INFORMATION_SCHEMA.ROUTINES)"
  fi
  prompt_name FUNC_ANGLE "the shot-angle function name from Task 4 (e.g. GetShotAngleToGoal545; a soccer. prefix is stripped automatically)"

  if [ -z "${MODEL:-}" ]; then
    MODEL="$(detect_model 'xg_logistic_reg_model%')"
    [ -n "$MODEL" ] && log "MODEL = $MODEL (detected in INFORMATION_SCHEMA.MODELS)"
  fi
  prompt_name MODEL "the model name from Task 4 (e.g. xg_logistic_reg_model_545; a soccer. prefix is stripped automatically)"

  # Field dimensions / goal-mouth coordinates appear in the Task 3 text and the
  # Task 4 code blocks of your lab instance; they cannot be detected.
  prompt_number X_AXIS       "the field X-axis length - the number before x in the dimensions comment (e.g. 104 in 104x71), also in * <X>/100"
  prompt_number Y_AXIS       "the field Y-axis length - the number after x in the dimensions comment (e.g. 71 in 104x71), also in * <Y>/100"
  prompt_number X_GOAL_MOUTH "the X goal-mouth value - the number in (<X> - x) in the distance function"
  prompt_number Y_GOAL_MOUTH "the Y goal-mouth value - the number in (<Y> - y) in the distance function"
  prompt_number Y_HALF       "the Y-axis half value - the number before + (7.32/2) in the angle function (half of the Y length)"

  log "panel values: EVENT_TABLE=$EVENT_TABLE TAGS_TABLE=$TAGS_TABLE FUNC_DIST=$FUNC_DIST FUNC_ANGLE=$FUNC_ANGLE MODEL=$MODEL X_AXIS=$X_AXIS Y_AXIS=$Y_AXIS X_GOAL_MOUTH=$X_GOAL_MOUTH Y_GOAL_MOUTH=$Y_GOAL_MOUTH Y_HALF=$Y_HALF"

  # ============================ Task 1. Data ingestion ============================
  load_table competitions NEWLINE_DELIMITED_JSON competitions.json
  load_table matches      NEWLINE_DELIMITED_JSON matches.json
  load_table teams        NEWLINE_DELIMITED_JSON teams.json
  load_table players      NEWLINE_DELIMITED_JSON players.json
  load_table "$EVENT_TABLE" NEWLINE_DELIMITED_JSON events.json
  load_table "$TAGS_TABLE"  CSV                    tags2name.csv
  log "Task 1 done - click Check my progress (Check tables are created) in the lab panel"

  # ============================ Task 2. Penalty kick success rate ============================
  run_query "Task 2: penalty kick success rate by player" "
SELECT
  playerId,
  (Players.firstName || ' ' || Players.lastName) AS playerName,
  COUNT(id) AS numPKAtt,
  SUM(IF(101 IN UNNEST(tags.id), 1, 0)) AS numPKGoals,
  SAFE_DIVIDE(
    SUM(IF(101 IN UNNEST(tags.id), 1, 0)),
    COUNT(id)
  ) AS PKSuccessRate
FROM
  \`$DATASET.$EVENT_TABLE\` Events
LEFT JOIN
  \`$DATASET.players\` Players ON
  Events.playerId = Players.wyId
WHERE
  eventName = 'Free Kick' AND
  subEventName = 'Penalty'
GROUP BY
  playerId, playerName
HAVING
  numPKAtt >= 5
ORDER BY
  PKSuccessRate DESC, numPKAtt DESC
" 20
  log "Task 2 done - click Check my progress (Check penalty kick success rate)"

  # ============================ Task 3. Shot distance analysis ============================
  run_query "Task 3: goals by shot distance" "
WITH
Shots AS
(
SELECT
  *,
  /* 101 is known Tag for 'goals' from goals table */
  (101 IN UNNEST(tags.id)) AS isGoal,
  /* Translate 0-100 (x,y) coordinate-based distances to absolute positions
     using \"average\" field dimensions of ${X_AXIS}x${Y_AXIS} before combining in 2D dist calc */
  SQRT(
    POW(
      ($X_GOAL_MOUTH - positions[ORDINAL(1)].x) * $X_AXIS/100,
      2) +
    POW(
      ($Y_GOAL_MOUTH - positions[ORDINAL(1)].y) * $Y_AXIS/100,
      2)
  ) AS shotDistance
FROM
  \`$DATASET.$EVENT_TABLE\`
WHERE
  /* Includes both \"open play\" & free kick shots (including penalties) */
  eventName = 'Shot' OR
  (eventName = 'Free Kick' AND subEventName IN ('Free kick shot', 'Penalty'))
)
SELECT
  ROUND(shotDistance, 0) AS ShotDistRound0,
  COUNT(*) AS numShots,
  SUM(IF(isGoal, 1, 0)) AS numGoals,
  AVG(IF(isGoal, 1, 0)) AS goalPct
FROM
  Shots
WHERE
  shotDistance < 50
GROUP BY
  ShotDistRound0
ORDER BY
  ShotDistRound0
" 60
  log "Task 3 done - click Check my progress (Analyze shot distance)"

  # ============================ Task 4. UDFs + expected goals model ============================
  run_query "Task 4: create shot distance function" "
CREATE OR REPLACE FUNCTION \`$DATASET.$FUNC_DIST\`(x INT64, y INT64)
RETURNS FLOAT64
AS (
  /* Translate 0-100 (x,y) coordinate-based distances to absolute positions
     using \"average\" field dimensions of ${X_AXIS}x${Y_AXIS} before combining in 2D dist calc */
  SQRT(
    POW(($X_GOAL_MOUTH - x) * $X_AXIS/100, 2) +
    POW(($Y_GOAL_MOUTH - y) * $Y_AXIS/100, 2)
  )
);
" 5
  routine_exists_exact "$FUNC_DIST" || die "verify failed: function $DATASET.$FUNC_DIST not found in INFORMATION_SCHEMA.ROUTINES"
  log "verify: function $DATASET.$FUNC_DIST exists (data_type=$(bq_scalar "SELECT data_type FROM \`$DATASET.INFORMATION_SCHEMA.ROUTINES\` WHERE routine_name = '$FUNC_DIST' LIMIT 1")); test call:"
  bq --synchronous_mode=true query --use_legacy_sql=false "SELECT \`$DATASET.$FUNC_DIST\`(90, 50) AS dist_from_90_50" || die "test call of $FUNC_DIST failed"
  log "Task 4 (distance) done - click Check my progress (Calculate shot distance)"

  run_query "Task 4: create shot angle function" "
CREATE OR REPLACE FUNCTION \`$DATASET.$FUNC_ANGLE\`(x INT64, y INT64)
RETURNS FLOAT64
AS (
  SAFE.ACOS(
    /* Have to translate 0-100 (x,y) coordinates to absolute positions using
       \"average\" field dimensions of ${X_AXIS}x${Y_AXIS} before using in various distance calcs */
    SAFE_DIVIDE(
      ( /* Squared distance between shot and 1 post, in meters */
        (POW($X_AXIS - (x * $X_AXIS/100), 2) +
         POW($Y_HALF + (7.32/2) - (y * $Y_AXIS/100), 2)) +
        /* Squared distance between shot and other post, in meters */
        (POW($X_AXIS - (x * $X_AXIS/100), 2) +
         POW($Y_HALF - (7.32/2) - (y * $Y_AXIS/100), 2)) -
        /* Squared length of goal opening, in meters */
        POW(7.32, 2)
      ),
      (2 *
        /* Distance between shot and 1 post, in meters */
        SQRT(POW($X_AXIS - (x * $X_AXIS/100), 2) +
             POW($Y_HALF + 7.32/2 - (y * $Y_AXIS/100), 2)) *
        /* Distance between shot and other post, in meters */
        SQRT(POW($X_AXIS - (x * $X_AXIS/100), 2) +
             POW($Y_HALF - 7.32/2 - (y * $Y_AXIS/100), 2))
      )
    )
    /* Translate radians to degrees */
  ) * 180 / ACOS(-1)
);
" 5
  routine_exists_exact "$FUNC_ANGLE" || die "verify failed: function $DATASET.$FUNC_ANGLE not found in INFORMATION_SCHEMA.ROUTINES"
  log "verify: function $DATASET.$FUNC_ANGLE exists (data_type=$(bq_scalar "SELECT data_type FROM \`$DATASET.INFORMATION_SCHEMA.ROUTINES\` WHERE routine_name = '$FUNC_ANGLE' LIMIT 1")); test call:"
  bq --synchronous_mode=true query --use_legacy_sql=false "SELECT \`$DATASET.$FUNC_ANGLE\`(90, 50) AS angle_from_90_50" || die "test call of $FUNC_ANGLE failed"
  log "Task 4 (angle) done - click Check my progress (Calculate shot angle)"

  if model_exists; then
    log "Task 4: model $DATASET.$MODEL already exists - skipping training (resume)"
  else
    run_query "Task 4: train expected goals model" "
CREATE OR REPLACE MODEL \`$DATASET.$MODEL\`
OPTIONS(
  model_type = 'LOGISTIC_REG',
  input_label_cols = ['isGoal']
) AS
SELECT
  Events.subEventName AS shotType,
  /* 101 is known Tag for 'goals' from goals table */
  (101 IN UNNEST(Events.tags.id)) AS isGoal,
  \`$DATASET.$FUNC_DIST\`(Events.positions[ORDINAL(1)].x,
    Events.positions[ORDINAL(1)].y) AS shotDistance,
  \`$DATASET.$FUNC_ANGLE\`(Events.positions[ORDINAL(1)].x,
    Events.positions[ORDINAL(1)].y) AS shotAngle
FROM
  \`$DATASET.$EVENT_TABLE\` Events
LEFT JOIN
  \`$DATASET.matches\` Matches ON
  Events.matchId = Matches.wyId
LEFT JOIN
  \`$DATASET.competitions\` Competitions ON
  Matches.competitionId = Competitions.wyId
WHERE
  /* Filter out World Cup matches for model fitting purposes */
  Competitions.name != 'World Cup' AND
  /* Includes both \"open play\" & free kick shots (including penalties) */
  (
    eventName = 'Shot' OR
    (eventName = 'Free Kick' AND subEventName IN ('Free kick shot', 'Penalty'))
  ) AND
  \`$DATASET.$FUNC_ANGLE\`(Events.positions[ORDINAL(1)].x,
    Events.positions[ORDINAL(1)].y) IS NOT NULL
;
" 5
  fi
  # CREATE MODEL ran synchronously, so the model should already be visible;
  # this is a short propagation/verification poll (120s), not a training wait.
  if ! poll_until 12 10 model_exists; then
    print_model_diagnostics
    die "verify failed: model $DATASET.$MODEL did not appear in INFORMATION_SCHEMA.MODELS within 120s (diagnostics above)"
  fi
  list_model_ids | grep -Fx "$MODEL" >/dev/null || { print_model_diagnostics; die "verify failed: model $MODEL not listed by bq ls --models $DATASET"; }
  local mt=""
  mt="$(model_type_of || true)"
  if [ -n "$mt" ]; then
    [ "$mt" = "LOGISTIC_REGRESSION" ] || die "verify failed: model $DATASET.$MODEL has modelType=$mt, expected LOGISTIC_REGRESSION - delete it (bq rm --model -f $DATASET.$MODEL) and re-run to retrain"
    log "verify: model $DATASET.$MODEL exists (modelType=$mt)"
  else
    warn "model $DATASET.$MODEL exists but its modelType could not be read back - check the EVALUATION tab in the console"
  fi
  log "model evaluation (the lab also asks you to view the EVALUATION tab - Log loss / ROC AUC):"
  bq --synchronous_mode=true query --use_legacy_sql=false "SELECT * FROM ML.EVALUATE(MODEL \`$DATASET.$MODEL\`)" || warn "ML.EVALUATE failed - check the model in the BigQuery console EVALUATION tab"
  log "Task 4 done - click Check my progress (Create BigQuery logistic regression model)"

  # ============================ Task 5. Predictions on World Cup shots ============================
  local pred_sql="
SELECT
  predicted_isGoal_probs[ORDINAL(1)].prob AS predictedGoalProb,
  * EXCEPT (predicted_isGoal, predicted_isGoal_probs)
FROM
  ML.PREDICT(
    MODEL \`$DATASET.$MODEL\`,
    (
      SELECT
        Events.playerId,
        (Players.firstName || ' ' || Players.lastName) AS playerName,
        Teams.name AS teamName,
        CAST(Matches.dateutc AS DATE) AS matchDate,
        Matches.label AS match,
        /* Convert match period and event seconds to minute of match */
        CAST((CASE
          WHEN Events.matchPeriod = '1H' THEN 0
          WHEN Events.matchPeriod = '2H' THEN 45
          WHEN Events.matchPeriod = 'E1' THEN 90
          WHEN Events.matchPeriod = 'E2' THEN 105
          ELSE 120
          END) +
          CEILING(Events.eventSec / 60) AS INT64)
          AS matchMinute,
        Events.subEventName AS shotType,
        /* 101 is known Tag for 'goals' from goals table */
        (101 IN UNNEST(Events.tags.id)) AS isGoal,
        \`$DATASET.$FUNC_DIST\`(Events.positions[ORDINAL(1)].x,
          Events.positions[ORDINAL(1)].y) AS shotDistance,
        \`$DATASET.$FUNC_ANGLE\`(Events.positions[ORDINAL(1)].x,
          Events.positions[ORDINAL(1)].y) AS shotAngle
      FROM
        \`$DATASET.$EVENT_TABLE\` Events
      LEFT JOIN
        \`$DATASET.matches\` Matches ON
          Events.matchId = Matches.wyId
      LEFT JOIN
        \`$DATASET.competitions\` Competitions ON
          Matches.competitionId = Competitions.wyId
      LEFT JOIN
        \`$DATASET.players\` Players ON
          Events.playerId = Players.wyId
      LEFT JOIN
        \`$DATASET.teams\` Teams ON
          Events.teamId = Teams.wyId
      WHERE
        /* Look only at World Cup matches to apply model */
        Competitions.name = 'World Cup' AND
        /* Includes both \"open play\" & free kick shots (including penalties) */
        (
          eventName = 'Shot' OR
          (eventName = 'Free Kick' AND subEventName IN ('Free kick shot', 'Penalty'))
        )
    )
  )
ORDER BY
  predictedGoalProb
"
  run_query "Task 5: predicted goal probability for all World Cup shots" "$pred_sql" 20

  local pred_count
  pred_count="$(bq_scalar "
SELECT COUNT(*) FROM ML.PREDICT(
  MODEL \`$DATASET.$MODEL\`,
  (SELECT
     Events.subEventName AS shotType,
     (101 IN UNNEST(Events.tags.id)) AS isGoal,
     \`$DATASET.$FUNC_DIST\`(Events.positions[ORDINAL(1)].x, Events.positions[ORDINAL(1)].y) AS shotDistance,
     \`$DATASET.$FUNC_ANGLE\`(Events.positions[ORDINAL(1)].x, Events.positions[ORDINAL(1)].y) AS shotAngle
   FROM \`$DATASET.$EVENT_TABLE\` Events
   LEFT JOIN \`$DATASET.matches\` Matches ON Events.matchId = Matches.wyId
   LEFT JOIN \`$DATASET.competitions\` Competitions ON Matches.competitionId = Competitions.wyId
   WHERE Competitions.name = 'World Cup'
     AND (eventName = 'Shot' OR (eventName = 'Free Kick' AND subEventName IN ('Free kick shot', 'Penalty')))))")"
  is_positive_int "$pred_count" || die "verify failed: Task 5 prediction returned no rows (count='${pred_count}')"
  log "verify: Task 5 prediction rows=$pred_count"

  # Same prediction restricted to goals only - the most impressive World Cup goals.
  run_query "Task 5 (extra): most impressive World Cup goals" "
SELECT
  predicted_isGoal_probs[ORDINAL(1)].prob AS predictedGoalProb,
  * EXCEPT (predicted_isGoal, predicted_isGoal_probs)
FROM
  ML.PREDICT(
    MODEL \`$DATASET.$MODEL\`,
    (
      SELECT
        Events.playerId,
        (Players.firstName || ' ' || Players.lastName) AS playerName,
        Teams.name AS teamName,
        CAST(Matches.dateutc AS DATE) AS matchDate,
        Matches.label AS match,
        CAST((CASE
          WHEN Events.matchPeriod = '1H' THEN 0
          WHEN Events.matchPeriod = '2H' THEN 45
          WHEN Events.matchPeriod = 'E1' THEN 90
          WHEN Events.matchPeriod = 'E2' THEN 105
          ELSE 120
          END) +
          CEILING(Events.eventSec / 60) AS INT64)
          AS matchMinute,
        Events.subEventName AS shotType,
        (101 IN UNNEST(Events.tags.id)) AS isGoal,
        \`$DATASET.$FUNC_DIST\`(Events.positions[ORDINAL(1)].x,
          Events.positions[ORDINAL(1)].y) AS shotDistance,
        \`$DATASET.$FUNC_ANGLE\`(Events.positions[ORDINAL(1)].x,
          Events.positions[ORDINAL(1)].y) AS shotAngle
      FROM
        \`$DATASET.$EVENT_TABLE\` Events
      LEFT JOIN
        \`$DATASET.matches\` Matches ON
          Events.matchId = Matches.wyId
      LEFT JOIN
        \`$DATASET.competitions\` Competitions ON
          Matches.competitionId = Competitions.wyId
      LEFT JOIN
        \`$DATASET.players\` Players ON
          Events.playerId = Players.wyId
      LEFT JOIN
        \`$DATASET.teams\` Teams ON
          Events.teamId = Teams.wyId
      WHERE
        Competitions.name = 'World Cup' AND
        (
          eventName = 'Shot' OR
          (eventName = 'Free Kick' AND subEventName IN ('Free kick shot', 'Penalty'))
        ) AND
        /* Filter only to goals scored */
        (101 IN UNNEST(Events.tags.id))
    )
  )
ORDER BY
  predictedGoalProb
" 20
  log "Task 5 done - click Check my progress (Make predictions from the model)"

  # ============================ Final verification (hard gate) ============================
  log "=== final verification ==="
  local t="" t_rows=""
  for t in competitions matches teams players "$EVENT_TABLE" "$TAGS_TABLE"; do
    t_rows="$(table_rows "$t")"
    is_positive_int "$t_rows" || die "final verify failed: table $DATASET.$t rows='${t_rows}'"
    log "table $DATASET.$t rows=$t_rows"
  done
  routine_exists_exact "$FUNC_DIST" || die "final verify failed: function $DATASET.$FUNC_DIST missing"
  routine_exists_exact "$FUNC_ANGLE" || die "final verify failed: function $DATASET.$FUNC_ANGLE missing"
  log "routines: $FUNC_DIST, $FUNC_ANGLE present"
  model_exists || die "final verify failed: model $DATASET.$MODEL missing"
  list_model_ids | grep -Fx "$MODEL" >/dev/null || die "final verify failed: model $MODEL not listed by bq ls --models $DATASET"
  log "model: $DATASET.$MODEL present"
  log "=== $MARKER complete. Click Check my progress for each task in the lab panel. ==="
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
