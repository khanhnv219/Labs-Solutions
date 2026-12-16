#!/bin/bash
# gsp327 fix5-2026-12-16
# GSP327 Engineer Data for Predictive Modeling with BigQuery ML: Challenge Lab (course 627)
#
# Run in Cloud Shell inside the lab session:  bash gsp327.sh
#
# Fixed lab values (dataset taxirides, raw/prediction table names, lat/lon bounds,
# TRANSFORM feature engineering) are hardcoded. Instance-randomised values
# (cleaned table name, target column name, cleaning thresholds, model name) are
# runtime-detected when a previous run already created them, otherwise prompted
# with read -p (no default) so you copy them from your own task text. Any value
# can also be preset via env, e.g.
#   TABLE_NAME=taxi_training_data TARGET_COL=total_fare bash gsp327.sh
# Preset/detected values are validated with the same regexes as typed answers
# before they are interpolated into SQL.
#
# Every query is printed, dry-run first, then executed and verified by an
# end-state query (row counts, schema read-back, INFORMATION_SCHEMA.MODELS,
# ML.EVALUATE RMSE). Re-runs are resume-safe: an existing cleaned table with
# the expected schema and rows is kept, an existing linear_reg model with
# RMSE <= 10 is not retrained, and an existing predictions table whose row
# count matches its input is kept. A query error is never mistaken for an
# empty result: helpers return 2 on a real BigQuery error and callers fail
# fast with the real error printed.

set -uo pipefail

MARKER="gsp327 fix5-2026-12-16"
DATASET="taxirides"
RAW_TABLE="historical_taxi_rides_raw"
PRED_INPUT_TABLE="report_prediction_data"
PRED_TABLE="2015_fare_amount_predictions"
PROJECT_ID=""

log()  { echo "[gsp327] $*"; }
warn() { echo "[gsp327][WARN] $*" >&2; }
die()  { echo "[gsp327][ERROR] $*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Small pure helpers (mock-tested)
# ---------------------------------------------------------------------------
is_uint()   { [[ "$1" =~ ^[0-9]+$ ]]; }
is_number() { [[ "$1" =~ ^[0-9]+(\.[0-9]+)?([eE][+-]?[0-9]+)?$ ]]; }
is_name()   { [[ "$1" =~ ^[A-Za-z][A-Za-z0-9_]*$ ]]; }

norm_name() { # trim whitespace, strip surrounding quotes, lowercase
  local v="$1"
  v="${v//[[:space:]]/}"
  v="${v%\"}"; v="${v#\"}"
  printf '%s' "$v" | tr '[:upper:]' '[:lower:]'
}

sql_str_escape() { # escape a value for a GoogleSQL single-quoted string literal
  local v="$1"
  v="${v//\\/\\\\}"
  v="${v//\'/\\\'}"
  printf '%s' "$v"
}

rmse_ok() { # rmse_ok <value> : 0 when numeric and <= 10
  is_number "$1" || return 1
  awk -v r="$1" 'BEGIN{exit !(r <= 10)}'
}

# bq wrapper: always pin the lab project once known, so a failed
# `gcloud config set project` can never send queries to the wrong project.
bq() {
  if [ -n "${PROJECT_ID:-}" ]; then
    command bq --project_id="$PROJECT_ID" "$@"
  else
    command bq "$@"
  fi
}

# ---------------------------------------------------------------------------
# Bounded poll: poll_until <max_tries> <sleep_seconds> <command...>
# Command contract: rc 0 = ready, rc 1 = not ready yet, rc 2 = hard error
# (fail fast). Prints elapsed seconds on every attempt and the command's
# real output on first failure, on hard error, and on timeout.
# ---------------------------------------------------------------------------
poll_until() {
  local max_tries="$1" sleep_s="$2"; shift 2
  local try=1 start rc out_file
  start="$(date +%s)"
  out_file="$(mktemp)"
  while [ "$try" -le "$max_tries" ]; do
    "$@" >"$out_file" 2>&1; rc=$?
    if [ "$rc" -eq 0 ]; then
      rm -f "$out_file"
      return 0
    fi
    if [ "$rc" -eq 2 ]; then
      warn "poll: hard error on attempt $try/$max_tries (elapsed $(( $(date +%s) - start ))s): $*"
      cat "$out_file" >&2
      rm -f "$out_file"
      return 2
    fi
    log "poll: attempt $try/$max_tries not ready yet (elapsed $(( $(date +%s) - start ))s, timeout $(( max_tries * sleep_s ))s): $*"
    if [ "$try" -eq 1 ] && [ -s "$out_file" ]; then
      log "poll: first-attempt output:"
      sed 's/^/  /' "$out_file"
    fi
    [ "$try" -lt "$max_tries" ] && sleep "$sleep_s"
    try=$((try + 1))
  done
  warn "poll: timed out after $(( $(date +%s) - start ))s: $*"
  [ -s "$out_file" ] && sed 's/^/  /' "$out_file" >&2
  rm -f "$out_file"
  return 1
}

# ---------------------------------------------------------------------------
# Prompts (validated, no defaults). Skipped when the env var is already set,
# but presets are validated too. EOF on stdin dies instead of looping.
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
    is_name "$preset_norm" || die "$var preset '${!var}' is not a valid name (letters, digits, underscores, starting with a letter) - fix the env value or unset it"
    [ "$preset_norm" != "${!var}" ] && log "$var preset '${!var}' normalised to '$preset_norm'"
    printf -v "$var" '%s' "$preset_norm"; export "$var"
    log "$var = ${!var} (preset)"
    return 0
  fi
  while true; do
    read -r -p "Enter $desc: " val || die "stdin closed (EOF) while waiting for $var - re-run in an interactive Cloud Shell terminal"
    local norm; norm="$(normalize_name "$val")"
    if is_name "$norm"; then
      [ "$norm" != "$val" ] && log "normalised '$val' -> '$norm' (dataset/project prefix stripped)"
      printf -v "$var" '%s' "$norm"; export "$var"; return 0
    fi
    warn "Invalid name '$val' - letters, digits and underscores only, starting with a letter. A dataset prefix is stripped automatically; copy the name from your task text."
  done
}

prompt_number() { # prompt_number VAR "description"
  local var="$1" desc="$2" val=""
  if [ -n "${!var:-}" ]; then
    is_number "${!var}" || die "$var preset '${!var}' is not a plain number - fix the env value or unset it"
    log "$var = ${!var} (preset)"
    return 0
  fi
  while true; do
    read -r -p "Enter $desc: " val || die "stdin closed (EOF) while waiting for $var - re-run in an interactive Cloud Shell terminal"
    if is_number "$val"; then
      printf -v "$var" '%s' "$val"; export "$var"; return 0
    fi
    warn "Invalid number '$val' - enter a plain number copied from your task text."
  done
}

# ---------------------------------------------------------------------------
# BigQuery helpers. Return-code contract: 0 ok, 1 empty/absent (query itself
# succeeded), 2 real BigQuery/CLI error (real stderr printed, never swallowed).
# ---------------------------------------------------------------------------
bq_scalar() { # bq_scalar "SELECT ..." -> prints first data value
  local out err_file rc val
  err_file="$(mktemp)"
  out="$(bq query --use_legacy_sql=false --format=csv --quiet "$1" 2>"$err_file")"; rc=$?
  if [ "$rc" -ne 0 ]; then
    warn "bq query failed (rc=$rc): $1"
    cat "$err_file" >&2
    rm -f "$err_file"
    return 2
  fi
  rm -f "$err_file"
  val="$(printf '%s\n' "$out" | tail -n +2 | head -n 1 | tr -d '[:space:]')"
  printf '%s' "$val"
  [ -n "$val" ] && return 0
  return 1
}

bq_rows_csv() { # bq_rows_csv "SELECT ..." -> prints data lines (header stripped), rc 2 on error
  local out err_file rc
  err_file="$(mktemp)"
  out="$(bq query --use_legacy_sql=false --format=csv --quiet "$1" 2>"$err_file")"; rc=$?
  if [ "$rc" -ne 0 ]; then
    warn "bq query failed (rc=$rc): $1"
    cat "$err_file" >&2
    rm -f "$err_file"
    return 2
  fi
  rm -f "$err_file"
  printf '%s\n' "$out" | tail -n +2 | tr -d '\r'
}

table_rows() { # table_rows <table> -> prints row count; rc 2 on query error / non-numeric
  local rows rc
  rows="$(bq_scalar "SELECT COUNT(*) FROM \`$DATASET.$1\`")"; rc=$?
  if [ "$rc" -eq 2 ]; then return 2; fi
  if ! is_uint "$rows"; then
    warn "table_rows: COUNT(*) for $DATASET.$1 returned non-numeric '$rows'"
    return 2
  fi
  printf '%s' "$rows"
}

table_exists() { # table_exists <table> : 0 exists, 1 not found, 2 other error
  # NOTE: bq prints "BigQuery error in show operation: Not found: ..." to
  # STDOUT in some builds, so capture stdout+stderr together before matching.
  local out rc
  out="$(bq show "$PROJECT_ID:$DATASET.$1" 2>&1)"; rc=$?
  if [ "$rc" -eq 0 ]; then return 0; fi
  if printf '%s' "$out" | grep -qi 'not found'; then return 1; fi
  warn "bq show $PROJECT_ID:$DATASET.$1 failed (rc=$rc):"
  printf '%s\n' "$out" >&2
  return 2
}

list_table_ids() { # prints table/model ids in $DATASET, one per line; rc 2 on error
  local out err_file rc
  err_file="$(mktemp)"
  out="$(bq ls --format=csv "$DATASET" 2>"$err_file")"; rc=$?
  if [ "$rc" -ne 0 ]; then
    warn "bq ls $DATASET failed (rc=$rc):"
    cat "$err_file" >&2
    rm -f "$err_file"
    return 2
  fi
  rm -f "$err_file"
  printf '%s\n' "$out" | tail -n +2 | cut -d, -f2 | tr -d '\r' | sed 's/^[[:space:]"]*//; s/[[:space:]"]*$//' | grep -v '^$' || true
}

raw_ready() { # lab note: data may take 1-3 minutes to populate. rc 2 = query error
  local rows rc
  rows="$(table_rows "$RAW_TABLE")"; rc=$?
  [ "$rc" -eq 2 ] && return 2
  if is_uint "$rows" && [ "$rows" -gt 0 ]; then return 0; fi
  log "raw_ready: $DATASET.$RAW_TABLE rows=${rows:-0} (waiting for lab data to populate)"
  return 1
}

list_model_ids() { # prints model ids in $DATASET, one per line; rc 2 on error
  # Uses bq ls --models (location-agnostic) instead of INFORMATION_SCHEMA.MODELS,
  # whose dataset-level view fails when the dataset is outside the query location.
  local out err_file rc
  err_file="$(mktemp)"
  out="$(bq ls --models "$DATASET" 2>"$err_file")"; rc=$?
  if [ "$rc" -ne 0 ]; then
    warn "bq ls --models $DATASET failed (rc=$rc):"
    cat "$err_file" >&2
    rm -f "$err_file"
    return 2
  fi
  rm -f "$err_file"
  # Pretty table: line 1 header, line 2 dashes, data rows from line 3, id is field 1.
  # (--format=csv prints nothing for models in this bq build - verified live 16/12.)
  printf '%s\n' "$out" | awk 'NR>2 {print $1}' | grep -v '^$' || true
}

model_exists() { # 0 exists, 1 absent, 2 CLI error. Case-insensitive match.
  local ids rc id
  ids="$(list_model_ids)"; rc=$?
  [ "$rc" -eq 2 ] && return 2
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    [ "$(norm_name "$id")" = "$(norm_name "$MODEL_NAME")" ] && return 0
  done <<< "$ids"
  return 1
}

model_rmse() { # prints RMSE of $MODEL_NAME; rc 2 on evaluate error / non-numeric
  local val rc
  val="$(bq_scalar "SELECT root_mean_squared_error FROM ML.EVALUATE(MODEL \`$DATASET.$MODEL_NAME\`)")"; rc=$?
  [ "$rc" -eq 2 ] && return 2
  if ! is_number "$val"; then
    warn "model_rmse: ML.EVALUATE for $MODEL_NAME returned non-numeric '$val'"
    return 2
  fi
  printf '%s' "$val"
}

model_type() { # prints normalized modelType (e.g. LINEAR_REG); rc 1 unparseable, 2 CLI error
  local out err_file rc t
  err_file="$(mktemp)"
  out="$(bq show --model --format=prettyjson "$PROJECT_ID:$DATASET.$MODEL_NAME" 2>"$err_file")"; rc=$?
  if [ "$rc" -ne 0 ]; then
    warn "bq show --model $MODEL_NAME failed (rc=$rc):"
    cat "$err_file" >&2
    rm -f "$err_file"
    return 2
  fi
  rm -f "$err_file"
  t="$(printf '%s' "$out" | grep -o '"modelType"[[:space:]]*:[[:space:]]*"[^"]*"' | head -n 1 | sed 's/.*"\([^"]*\)"$/\1/')"
  [ -n "$t" ] || return 1
  printf '%s' "$t" | tr '[:lower:]' '[:upper:]' | tr -d '[:space:]'
}

table_columns() { # table_columns <table> -> normalized sorted column names, one per line
  local cols rc
  cols="$(bq_rows_csv "SELECT column_name FROM \`$DATASET.INFORMATION_SCHEMA.COLUMNS\` WHERE table_name = '$(sql_str_escape "$1")' ORDER BY ordinal_position")"; rc=$?
  [ "$rc" -eq 2 ] && return 2
  printf '%s\n' "$cols" | while IFS= read -r c; do [ -n "$c" ] && norm_name "$c"; echo; done | grep -v '^$' | sort
}

verify_training_schema() { # 0 when $TABLE_NAME holds exactly target + 6 feature columns
  local cols rc expected
  cols="$(table_columns "$TABLE_NAME")"; rc=$?
  [ "$rc" -eq 2 ] && return 2
  expected="$(printf '%s\n' "$(norm_name "$TARGET_COL")" pickup_datetime pickuplon pickuplat dropofflon dropofflat passengers | sort)"
  if [ "$cols" = "$expected" ]; then return 0; fi
  warn "schema mismatch for $DATASET.$TABLE_NAME"
  warn "  expected: $(printf '%s' "$expected" | tr '\n' ' ')"
  warn "  actual:   $(printf '%s' "$cols" | tr '\n' ' ')"
  return 1
}

run_query() { # run_query "<label>" "<sql>" [max_rows_to_show]
  local label="$1" sql="$2" show="${3:-20}"
  local out_file rc
  out_file="$(mktemp)"
  log "--- $label ---"
  echo "$sql"
  log "dry-run: $label"
  bq query --use_legacy_sql=false --dry_run "$sql" >"$out_file" 2>&1; rc=$?
  if [ "$rc" -ne 0 ]; then
    cat "$out_file" >&2
    rm -f "$out_file"
    die "dry-run failed for: $label (see the error above, fix the panel values, then re-run - the script is resume-safe)"
  fi
  log "executing: $label"
  # bq query is synchronous: it waits for the job and exits nonzero when the
  # job finishes DONE with an errorResult, printing the real error. Capture
  # and surface it; never fall through to verifying a failed create.
  bq query --use_legacy_sql=false --max_rows="$show" "$sql" >"$out_file" 2>&1; rc=$?
  cat "$out_file"
  rm -f "$out_file"
  [ "$rc" -eq 0 ] || die "query failed for: $label (rc=$rc, real error above)"
}

# ---------------------------------------------------------------------------
main() {
  log "=== $MARKER ==="

  command -v bq >/dev/null 2>&1 || die "bq CLI not found - run this in Cloud Shell inside the lab session"
  bq version 2>/dev/null | head -n 1 || true

  # Project ID: auto-detect and print; prompt only if detection fails.
  PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null)}"
  [ -n "$PROJECT_ID" ] || PROJECT_ID="${DEVSHELL_PROJECT_ID:-${GOOGLE_CLOUD_PROJECT:-}}"
  if [ -z "$PROJECT_ID" ]; then
    read -r -p "Project ID auto-detection failed. Enter the lab Project ID: " PROJECT_ID \
      || die "stdin closed (EOF) while waiting for the Project ID"
  fi
  [ -n "$PROJECT_ID" ] || die "no project ID available"
  export PROJECT_ID
  gcloud config set project "$PROJECT_ID" >/dev/null 2>&1 || true
  log "Project ID: $PROJECT_ID (pinned on every bq call via --project_id)"

  # API: check first, enable only if needed, warn-and-continue on permission errors.
  if gcloud services list --enabled --filter="config.name:bigquery.googleapis.com" --format="value(config.name)" 2>/dev/null | grep -q bigquery; then
    log "API bigquery.googleapis.com already enabled"
  else
    log "API bigquery.googleapis.com not listed as enabled - attempting enable (warning only if this fails)"
    gcloud services enable bigquery.googleapis.com 2>/dev/null \
      || warn "could not enable bigquery.googleapis.com (student accounts often cannot) - continuing, the API usually already works"
  fi

  # List what the lab pre-provisioned before relying on names; read back the
  # dataset location (checker-relevant property, queries inherit it).
  local ids rc
  ids="$(list_table_ids)"; rc=$?
  [ "$rc" -eq 2 ] && die "dataset $DATASET not readable (real error above) - the lab pre-creates it; wait a minute and re-run"
  log "tables currently in $DATASET:"
  printf '%s\n' "$ids" | sed 's/^/  /'
  local ds_loc
  ds_loc="$(bq show --format=prettyjson "$PROJECT_ID:$DATASET" 2>/dev/null | grep -o '"location"[[:space:]]*:[[:space:]]*"[^"]*"' | head -n 1 | sed 's/.*"\([^"]*\)"$/\1/')"
  log "verify: dataset $DATASET location=${ds_loc:-unparseable (queries inherit the dataset location)}"

  # The lab warns the source data may take 1-3 minutes to populate: bounded
  # poll (180s at 10s) that fails fast on a real query error.
  poll_until 18 10 raw_ready
  rc=$?
  [ "$rc" -eq 0 ] || die "$DATASET.$RAW_TABLE not ready (rc=$rc, see poll output above) - wait for the lab data to populate, then re-run"
  local raw_rows pred_in_rows
  raw_rows="$(table_rows "$RAW_TABLE")" || die "could not count $DATASET.$RAW_TABLE rows (real error above)"
  log "verify: $DATASET.$RAW_TABLE rows=$raw_rows"
  table_exists "$PRED_INPUT_TABLE"; rc=$?
  [ "$rc" -eq 0 ] || die "$DATASET.$PRED_INPUT_TABLE not found (rc=$rc) - re-run after the lab data finishes populating"
  pred_in_rows="$(table_rows "$PRED_INPUT_TABLE")" || die "could not count $DATASET.$PRED_INPUT_TABLE rows (real error above)"
  log "verify: $DATASET.$PRED_INPUT_TABLE rows=$pred_in_rows"

  # --- Resolve instance-randomised names: detect from a previous run, else prompt.
  if [ -z "${TABLE_NAME:-}" ]; then
    local candidates
    candidates="$(printf '%s\n' "$ids" | grep -vix "$RAW_TABLE" | grep -vix "$PRED_INPUT_TABLE" | grep -vix "$PRED_TABLE" || true)"
    if [ "$(printf '%s\n' "$candidates" | grep -c .)" = "1" ]; then
      TABLE_NAME="$candidates"
      log "TABLE_NAME = $TABLE_NAME (detected: only non-source table in $DATASET)"
    fi
  fi
  prompt_name TABLE_NAME "the cleaned training table name from Task 1 (make a copy to ___ in the same dataset; bare name, a dataset prefix is stripped automatically)"

  table_exists "$TABLE_NAME"; rc=$?
  if [ -z "${TARGET_COL:-}" ] && [ "$rc" -eq 0 ]; then
    # The target is the one column of the cleaned table that is not a known feature.
    TARGET_COL="$(bq_scalar "
SELECT column_name FROM \`$DATASET.INFORMATION_SCHEMA.COLUMNS\`
WHERE table_name = '$(sql_str_escape "$TABLE_NAME")'
  AND column_name NOT IN ('pickup_datetime','pickuplon','pickuplat','dropofflon','dropofflat','passengers')
ORDER BY ordinal_position
LIMIT 1")"
    [ -n "$TARGET_COL" ] && log "TARGET_COL = $TARGET_COL (detected from $TABLE_NAME schema)"
  fi
  prompt_name TARGET_COL "the target column name from Task 1 (Make sure your target column is called ___)"

  if [ -z "${MODEL_NAME:-}" ]; then
    local models
    models="$(list_model_ids)" || models=""
    if [ "$(printf '%s\n' "$models" | grep -c .)" = "1" ]; then
      MODEL_NAME="$(printf '%s\n' "$models" | head -n 1 | tr -d '[:space:]')"
      log "MODEL_NAME = $MODEL_NAME (detected via bq ls --models)"
    fi
  fi
  prompt_name MODEL_NAME "the model name from Task 2 (Call the model ___; bare name, a dataset prefix is stripped automatically)"

  # ============================ Task 1. Clean your training data ============================
  local train_rows="" schema_rc=1
  table_exists "$TABLE_NAME"; rc=$?
  if [ "$rc" -eq 0 ]; then
    train_rows="$(table_rows "$TABLE_NAME")" || die "could not count $DATASET.$TABLE_NAME rows (real error above)"
    verify_training_schema; schema_rc=$?
    [ "$schema_rc" -eq 2 ] && die "schema read-back for $DATASET.$TABLE_NAME failed (real error above)"
  elif [ "$rc" -eq 2 ]; then
    die "could not check $DATASET.$TABLE_NAME existence (real error above)"
  fi
  if [ -n "$train_rows" ] && is_uint "$train_rows" && [ "$train_rows" -gt 0 ] && [ "$schema_rc" -eq 0 ]; then
    log "Task 1: $DATASET.$TABLE_NAME already holds $train_rows rows with the expected schema - skipping rebuild (resume)"
  else
    [ "$schema_rc" -eq 1 ] && [ -n "$train_rows" ] && warn "existing $DATASET.$TABLE_NAME has the wrong schema - rebuilding with CREATE OR REPLACE"
    prompt_number TRIP_DISTANCE_MIN   "the Task 1 threshold: Ensure trip_distance is greater than ___"
    prompt_number FARE_AMOUNT_MIN     "the Task 1 threshold: Remove rows where fare_amount is very small (less than \$___)"
    prompt_number PASSENGER_COUNT_MIN "the Task 1 threshold: Ensure passenger_count is greater than ___"
    log "panel values: TABLE_NAME=$TABLE_NAME TARGET_COL=$TARGET_COL TRIP_DISTANCE_MIN=$TRIP_DISTANCE_MIN FARE_AMOUNT_MIN=$FARE_AMOUNT_MIN PASSENGER_COUNT_MIN=$PASSENGER_COUNT_MIN MODEL_NAME=$MODEL_NAME"

    run_query "Task 1: create cleaned training table" "
CREATE OR REPLACE TABLE
  \`$DATASET.$TABLE_NAME\` AS
SELECT
  (tolls_amount + fare_amount) AS $TARGET_COL,
  pickup_datetime,
  pickup_longitude AS pickuplon,
  pickup_latitude AS pickuplat,
  dropoff_longitude AS dropofflon,
  dropoff_latitude AS dropofflat,
  passenger_count AS passengers
FROM
  \`$DATASET.$RAW_TABLE\`
WHERE
  RAND() < 0.001
  AND trip_distance > $TRIP_DISTANCE_MIN
  AND fare_amount >= $FARE_AMOUNT_MIN
  AND pickup_longitude > -78
  AND pickup_longitude < -70
  AND dropoff_longitude > -78
  AND dropoff_longitude < -70
  AND pickup_latitude > 37
  AND pickup_latitude < 45
  AND dropoff_latitude > 37
  AND dropoff_latitude < 45
  AND passenger_count > $PASSENGER_COUNT_MIN
" 5
    train_rows="$(table_rows "$TABLE_NAME")" || die "could not count $DATASET.$TABLE_NAME rows after Task 1 (real error above)"
    [ "$train_rows" -gt 0 ] || die "verify failed: $DATASET.$TABLE_NAME is empty after Task 1"
    verify_training_schema || die "verify failed: $DATASET.$TABLE_NAME schema does not match the expected target + feature columns (see above)"
    log "verify: $DATASET.$TABLE_NAME rows=$train_rows, schema OK"
    log "verify: cleaning bounds actually stored in $TABLE_NAME:"
    bq query --use_legacy_sql=false "
SELECT
  COUNT(*) AS rows_total,
  MIN($TARGET_COL) AS min_target,
  MIN(passengers) AS min_passengers,
  MIN(pickuplon) AS min_pickuplon, MAX(pickuplon) AS max_pickuplon,
  MIN(pickuplat) AS min_pickuplat, MAX(pickuplat) AS max_pickuplat
FROM \`$DATASET.$TABLE_NAME\`" || warn "bounds verify query failed"
  fi
  if is_uint "$train_rows" && [ "$train_rows" -ge 1000000 ]; then
    warn "training table has $train_rows rows - the lab asks to sample to less than 1 million rows; if the Task 1 check fails on size, drop the table and re-run"
  fi
  log "Task 1 done - click Check my progress (Create a cleaned copy of the data)"

  # ============================ Task 2. Create a BigQuery ML model ============================
  local rmse="" mtype="" need_train=1
  model_exists; rc=$?
  if [ "$rc" -eq 2 ]; then
    die "could not check model $DATASET.$MODEL_NAME existence (real error above)"
  elif [ "$rc" -eq 0 ]; then
    mtype="$(model_type)"; rc=$?
    if [ "$rc" -eq 1 ]; then
      warn "model $MODEL_NAME exists but modelType was unparseable - relying on ML.EVALUATE only"
      mtype=""
    elif [ "$rc" -eq 2 ]; then
      die "model $MODEL_NAME is listed but not readable via bq show --model (real error above)"
    fi
    rmse="$(model_rmse)"; rc=$?
    [ "$rc" -eq 2 ] && die "ML.EVALUATE failed for existing model $MODEL_NAME (real error above) - not retraining blindly; fix the error and re-run"
    log "Task 2: model $DATASET.$MODEL_NAME already exists, modelType=${mtype:-unknown}, RMSE=$rmse"
    if rmse_ok "$rmse" && { [ -z "$mtype" ] || [ "$mtype" = "LINEAR_REG" ]; }; then
      need_train=0
      log "Task 2: existing model already meets RMSE <= 10 - skipping retrain (resume)"
    else
      warn "existing model does not meet the requirement (modelType=${mtype:-unknown}, RMSE=$rmse) - retraining"
    fi
  fi
  if [ "$need_train" -eq 1 ]; then
    run_query "Task 2: train fare prediction model" "
CREATE OR REPLACE MODEL \`$DATASET.$MODEL_NAME\`
TRANSFORM(
  * EXCEPT(pickup_datetime)
  , ST_Distance(ST_GeogPoint(pickuplon, pickuplat), ST_GeogPoint(dropofflon, dropofflat)) AS euclidean
  , CAST(EXTRACT(DAYOFWEEK FROM pickup_datetime) AS STRING) AS dayofweek
  , CAST(EXTRACT(HOUR FROM pickup_datetime) AS STRING) AS hourofday
)
OPTIONS(input_label_cols=['$(sql_str_escape "$TARGET_COL")'], model_type='linear_reg')
AS
SELECT * FROM \`$DATASET.$TABLE_NAME\`
" 5
    # CREATE MODEL via bq query is synchronous (training finished when it
    # returns); this short poll only absorbs catalog visibility lag.
    poll_until 12 10 model_exists
    rc=$?
    [ "$rc" -eq 0 ] || die "verify failed: model $DATASET.$MODEL_NAME did not appear in bq ls --models within 120s (rc=$rc)"
    mtype="$(model_type)" || die "verify failed: model $MODEL_NAME not readable via bq show --model after training (real error above)"
    [ "$mtype" = "LINEAR_REG" ] || die "verify failed: model $MODEL_NAME modelType=$mtype, expected LINEAR_REG"
    rmse="$(model_rmse)" || die "ML.EVALUATE failed for $MODEL_NAME after training (real error above)"
  fi
  log "verify: model $DATASET.$MODEL_NAME exists (bq ls):"
  list_table_ids | grep -ix "$MODEL_NAME" || warn "model $MODEL_NAME not seen in bq ls field-2 listing (INFORMATION_SCHEMA already confirmed it)"
  log "verify: ML.EVALUATE for $MODEL_NAME:"
  bq query --use_legacy_sql=false "SELECT * FROM ML.EVALUATE(MODEL \`$DATASET.$MODEL_NAME\`)" \
    || die "ML.EVALUATE failed for $MODEL_NAME"
  if rmse_ok "$rmse"; then
    log "verify: RMSE=$rmse <= 10 - Task 2 requirement met"
  else
    warn "RMSE=$rmse is above 10 - the Task 2 check needs RMSE <= 10. Re-run the script (fresh sample) or rebuild the training table with a larger sample, then re-check."
  fi
  log "Task 2 done - click Check my progress (Create BigQuery ML model with RMSE 10 or less)"

  # ============================ Task 3. Batch prediction on new data ============================
  local pred_rows="" pred_cols="" pred_rc=1
  table_exists "$PRED_TABLE"; rc=$?
  if [ "$rc" -eq 0 ]; then
    pred_rows="$(table_rows "$PRED_TABLE")" || die "could not count $DATASET.$PRED_TABLE rows (real error above)"
    pred_cols="$(table_columns "$PRED_TABLE")" || die "schema read-back for $DATASET.$PRED_TABLE failed (real error above)"
    if printf '%s\n' "$pred_cols" | grep -qx "predicted_$(norm_name "$TARGET_COL")"; then pred_rc=0; fi
  elif [ "$rc" -eq 2 ]; then
    die "could not check $DATASET.$PRED_TABLE existence (real error above)"
  fi
  if [ -n "$pred_rows" ] && [ "$pred_rows" -gt 0 ] && [ "$pred_rows" = "$pred_in_rows" ] && [ "$pred_rc" -eq 0 ]; then
    log "Task 3: $DATASET.$PRED_TABLE already holds $pred_rows rows matching its input, with predicted_$(norm_name "$TARGET_COL") - skipping rebuild (resume)"
  else
    [ -n "$pred_rows" ] && warn "existing $DATASET.$PRED_TABLE is stale (rows=$pred_rows vs input=$pred_in_rows, predicted column rc=$pred_rc) - rebuilding"
    run_query "Task 3: batch predictions into $PRED_TABLE" "
CREATE OR REPLACE TABLE \`$DATASET.$PRED_TABLE\`
  AS
SELECT * FROM ML.PREDICT(MODEL \`$DATASET.$MODEL_NAME\`,(
  SELECT * FROM \`$DATASET.$PRED_INPUT_TABLE\`)
)
" 5
    pred_rows="$(table_rows "$PRED_TABLE")" || die "could not count $DATASET.$PRED_TABLE rows after Task 3 (real error above)"
    [ "$pred_rows" -gt 0 ] || die "verify failed: $DATASET.$PRED_TABLE is empty after Task 3"
    pred_cols="$(table_columns "$PRED_TABLE")" || die "schema read-back for $DATASET.$PRED_TABLE failed (real error above)"
    printf '%s\n' "$pred_cols" | grep -qx "predicted_$(norm_name "$TARGET_COL")" \
      || die "verify failed: $DATASET.$PRED_TABLE has no predicted_$(norm_name "$TARGET_COL") column (actual: $(printf '%s' "$pred_cols" | tr '\n' ' '))"
  fi
  log "verify: $DATASET.$PRED_TABLE rows=$pred_rows (prediction input rows=$pred_in_rows)"
  [ "$pred_rows" = "$pred_in_rows" ] || die "verify failed: prediction row count ($pred_rows) differs from input row count ($pred_in_rows) after rebuild - inspect $PRED_TABLE before checking Task 3"
  bq query --use_legacy_sql=false --max_rows=5 "SELECT * FROM \`$DATASET.$PRED_TABLE\` LIMIT 5" || warn "sample read of $PRED_TABLE failed"
  log "Task 3 done - click Check my progress (Perform batch predictions and store in a new table $PRED_TABLE)"

  # ============================ Final verification summary ============================
  log "=== final verification ==="
  log "table $DATASET.$TABLE_NAME rows=$(table_rows "$TABLE_NAME")"
  log "table $DATASET.$PRED_TABLE rows=$(table_rows "$PRED_TABLE")"
  log "models in $DATASET:"
  list_model_ids | sed 's/^/  /' || true
  log "model $MODEL_NAME RMSE=$(model_rmse)"
  log "=== $MARKER complete. Click Check my progress for each task in the lab panel. ==="
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
