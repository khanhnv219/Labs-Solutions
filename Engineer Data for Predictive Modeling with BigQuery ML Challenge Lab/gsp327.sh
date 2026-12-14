#!/bin/bash
# gsp327 fix1-2026-12-14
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
#
# Every query is printed, dry-run first, then executed and verified by an
# end-state query (row counts, INFORMATION_SCHEMA.MODELS, ML.EVALUATE RMSE).
# Re-runs are resume-safe: an existing cleaned table is kept, an existing model
# with RMSE <= 10 is not retrained, and an existing predictions table is kept.

set -uo pipefail

MARKER="gsp327 fix1-2026-12-14"
DATASET="taxirides"
RAW_TABLE="historical_taxi_rides_raw"
PRED_INPUT_TABLE="report_prediction_data"
PRED_TABLE="2015_fare_amount_predictions"

log()  { echo "[gsp327] $*"; }
warn() { echo "[gsp327][WARN] $*" >&2; }
die()  { echo "[gsp327][ERROR] $*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Bounded poll: poll_until <max_tries> <sleep_seconds> <command...>
# Returns 0 as soon as the command succeeds, 1 after max_tries failures.
# ---------------------------------------------------------------------------
poll_until() {
  local max_tries="$1" sleep_s="$2"; shift 2
  local try=1
  while [ "$try" -le "$max_tries" ]; do
    if "$@" >/dev/null 2>&1; then
      return 0
    fi
    log "poll: attempt $try/$max_tries not ready yet ($*)"
    sleep "$sleep_s"
    try=$((try + 1))
  done
  return 1
}

# ---------------------------------------------------------------------------
# Prompts (validated, no defaults). Skipped when the env var is already set.
# ---------------------------------------------------------------------------
prompt_name() { # prompt_name VAR "description"
  local var="$1" desc="$2" val=""
  if [ -n "${!var:-}" ]; then log "$var = ${!var} (preset)"; return 0; fi
  while true; do
    read -r -p "Enter $desc: " val
    if [[ "$val" =~ ^[A-Za-z][A-Za-z0-9_]*$ ]]; then
      printf -v "$var" '%s' "$val"; export "$var"; return 0
    fi
    warn "Invalid name '$val' - letters, digits and underscores only, starting with a letter. Copy it exactly from your task text."
  done
}

prompt_number() { # prompt_number VAR "description"
  local var="$1" desc="$2" val=""
  if [ -n "${!var:-}" ]; then log "$var = ${!var} (preset)"; return 0; fi
  while true; do
    read -r -p "Enter $desc: " val
    if [[ "$val" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
      printf -v "$var" '%s' "$val"; export "$var"; return 0
    fi
    warn "Invalid number '$val' - enter a plain number copied from your task text."
  done
}

# ---------------------------------------------------------------------------
# BigQuery helpers
# ---------------------------------------------------------------------------
bq_scalar() { # bq_scalar "SELECT ..." -> prints first data value, empty on failure
  bq query --use_legacy_sql=false --format=csv --quiet "$1" 2>/dev/null | tail -n +2 | head -n 1 | tr -d '[:space:]'
}

table_rows() { # table_rows <table> -> row count or empty
  bq_scalar "SELECT COUNT(*) FROM \`$DATASET.$1\`"
}

table_exists() { # table_exists <table>
  bq show --format=none "$PROJECT_ID:$DATASET.$1" >/dev/null 2>&1
}

raw_ready() { # lab note: data may take 1-3 minutes to populate
  local rows
  rows="$(table_rows "$RAW_TABLE")"
  [ -n "$rows" ] && [ "$rows" -gt 0 ] 2>/dev/null
}

model_exists() { # model_exists (uses $MODEL_NAME)
  [ "$(bq_scalar "SELECT model_name FROM \`$DATASET.INFORMATION_SCHEMA.MODELS\` WHERE model_name = '$MODEL_NAME'")" = "$MODEL_NAME" ]
}

model_rmse() { # prints RMSE of $MODEL_NAME or empty
  bq_scalar "SELECT root_mean_squared_error FROM ML.EVALUATE(MODEL \`$DATASET.$MODEL_NAME\`)"
}

run_query() { # run_query "<label>" "<sql>" [max_rows_to_show]
  local label="$1" sql="$2" show="${3:-20}"
  log "--- $label ---"
  echo "$sql"
  log "dry-run: $label"
  if ! bq query --use_legacy_sql=false --dry_run "$sql" >/dev/null; then
    die "dry-run failed for: $label (see the error above, fix the panel values, then re-run - the script is resume-safe)"
  fi
  log "executing: $label"
  if ! bq query --use_legacy_sql=false --max_rows="$show" "$sql"; then
    die "query failed for: $label"
  fi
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
    read -r -p "Project ID auto-detection failed. Enter the lab Project ID: " PROJECT_ID
  fi
  [ -n "$PROJECT_ID" ] || die "no project ID available"
  export PROJECT_ID
  gcloud config set project "$PROJECT_ID" >/dev/null 2>&1 || true
  log "Project ID: $PROJECT_ID"

  # API: check first, enable only if needed, warn-and-continue on permission errors.
  if gcloud services list --enabled --filter="config.name:bigquery.googleapis.com" --format="value(config.name)" 2>/dev/null | grep -q bigquery; then
    log "API bigquery.googleapis.com already enabled"
  else
    log "API bigquery.googleapis.com not listed as enabled - attempting enable (warning only if this fails)"
    gcloud services enable bigquery.googleapis.com 2>/dev/null \
      || warn "could not enable bigquery.googleapis.com (student accounts often cannot) - continuing, the API usually already works"
  fi

  # List what the lab pre-provisioned before relying on names.
  log "tables currently in $DATASET:"
  bq ls --format=csv "$DATASET" 2>/dev/null | tail -n +2 | cut -d, -f2 | sed 's/^/  /' \
    || die "dataset $DATASET not found - the lab pre-creates it; wait a minute and re-run"

  # The lab warns the source data may take 1-3 minutes to populate: bounded poll.
  poll_until 18 10 raw_ready \
    || die "$DATASET.$RAW_TABLE has no rows after 180s - wait for the lab data to populate, then re-run"
  log "verify: $DATASET.$RAW_TABLE rows=$(table_rows "$RAW_TABLE")"
  table_exists "$PRED_INPUT_TABLE" || die "$DATASET.$PRED_INPUT_TABLE not found - re-run after the lab data finishes populating"
  log "verify: $DATASET.$PRED_INPUT_TABLE rows=$(table_rows "$PRED_INPUT_TABLE")"

  # --- Resolve instance-randomised names: detect from a previous run, else prompt.
  if [ -z "${TABLE_NAME:-}" ]; then
    local candidates
    candidates="$(bq ls --format=csv "$DATASET" 2>/dev/null | tail -n +2 | cut -d, -f2 \
      | grep -vx "$RAW_TABLE" | grep -vx "$PRED_INPUT_TABLE" | grep -vx "$PRED_TABLE" || true)"
    if [ "$(printf '%s\n' "$candidates" | grep -c .)" = "1" ]; then
      TABLE_NAME="$candidates"
      log "TABLE_NAME = $TABLE_NAME (detected: only non-source table in $DATASET)"
    fi
  fi
  prompt_name TABLE_NAME "the cleaned training table name from Task 1 (make a copy to ___ in the same dataset)"

  if [ -z "${TARGET_COL:-}" ] && table_exists "$TABLE_NAME"; then
    # The target is the one column of the cleaned table that is not a known feature.
    TARGET_COL="$(bq query --use_legacy_sql=false --format=csv --quiet "
SELECT column_name FROM \`$DATASET.INFORMATION_SCHEMA.COLUMNS\`
WHERE table_name = '$TABLE_NAME'
  AND column_name NOT IN ('pickup_datetime','pickuplon','pickuplat','dropofflon','dropofflat','passengers')
LIMIT 1" 2>/dev/null | tail -n +2 | head -n 1 | tr -d '[:space:]')"
    [ -n "$TARGET_COL" ] && log "TARGET_COL = $TARGET_COL (detected from $TABLE_NAME schema)"
  fi
  prompt_name TARGET_COL "the target column name from Task 1 (Make sure your target column is called ___)"

  if [ -z "${MODEL_NAME:-}" ]; then
    local models
    models="$(bq query --use_legacy_sql=false --format=csv --quiet "SELECT model_name FROM \`$DATASET.INFORMATION_SCHEMA.MODELS\`" 2>/dev/null | tail -n +2 || true)"
    if [ "$(printf '%s\n' "$models" | grep -c .)" = "1" ]; then
      MODEL_NAME="$(printf '%s\n' "$models" | head -n 1 | tr -d '[:space:]')"
      log "MODEL_NAME = $MODEL_NAME (detected in INFORMATION_SCHEMA.MODELS)"
    fi
  fi
  prompt_name MODEL_NAME "the model name from Task 2 (Call the model ___)"

  # ============================ Task 1. Clean your training data ============================
  local train_rows=""
  if table_exists "$TABLE_NAME"; then
    train_rows="$(table_rows "$TABLE_NAME")"
  fi
  if [ -n "$train_rows" ] && [ "$train_rows" -gt 0 ] 2>/dev/null; then
    log "Task 1: $DATASET.$TABLE_NAME already holds $train_rows rows - skipping rebuild (resume)"
  else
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
    train_rows="$(table_rows "$TABLE_NAME")"
    [ -n "$train_rows" ] && [ "$train_rows" -gt 0 ] 2>/dev/null || die "verify failed: $DATASET.$TABLE_NAME is empty after Task 1"
    log "verify: $DATASET.$TABLE_NAME rows=$train_rows"
    if [ "$train_rows" -ge 1000000 ] 2>/dev/null; then
      warn "training table has $train_rows rows - the lab asks to sample to less than 1 million rows; delete the table and re-run if the Task 1 check fails on size"
    fi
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
  log "Task 1 done - click Check my progress (Create a cleaned copy of the data)"

  # ============================ Task 2. Create a BigQuery ML model ============================
  local rmse=""
  if model_exists; then
    rmse="$(model_rmse)"
    log "Task 2: model $DATASET.$MODEL_NAME already exists, RMSE=${rmse:-unknown}"
  fi
  if [ -n "$rmse" ] && awk "BEGIN{exit !($rmse <= 10)}"; then
    log "Task 2: existing model already meets RMSE <= 10 - skipping retrain (resume)"
  else
    [ -n "$rmse" ] && warn "existing model RMSE=$rmse is above 10 - retraining"
    run_query "Task 2: train fare prediction model" "
CREATE OR REPLACE MODEL \`$DATASET.$MODEL_NAME\`
TRANSFORM(
  * EXCEPT(pickup_datetime)
  , ST_Distance(ST_GeogPoint(pickuplon, pickuplat), ST_GeogPoint(dropofflon, dropofflat)) AS euclidean
  , CAST(EXTRACT(DAYOFWEEK FROM pickup_datetime) AS STRING) AS dayofweek
  , CAST(EXTRACT(HOUR FROM pickup_datetime) AS STRING) AS hourofday
)
OPTIONS(input_label_cols=['$TARGET_COL'], model_type='linear_reg')
AS
SELECT * FROM \`$DATASET.$TABLE_NAME\`
" 5
    poll_until 30 10 model_exists \
      || die "verify failed: model $DATASET.$MODEL_NAME did not appear in INFORMATION_SCHEMA.MODELS within 300s"
    rmse="$(model_rmse)"
  fi
  log "verify: model $DATASET.$MODEL_NAME exists (bq ls):"
  bq ls --format=csv "$DATASET" 2>/dev/null | grep -w "$MODEL_NAME" || true
  log "verify: ML.EVALUATE for $MODEL_NAME:"
  bq query --use_legacy_sql=false "SELECT * FROM ML.EVALUATE(MODEL \`$DATASET.$MODEL_NAME\`)" \
    || die "ML.EVALUATE failed for $MODEL_NAME"
  if [ -n "$rmse" ]; then
    if awk "BEGIN{exit !($rmse <= 10)}"; then
      log "verify: RMSE=$rmse <= 10 - Task 2 requirement met"
    else
      warn "RMSE=$rmse is above 10 - the Task 2 check needs RMSE <= 10. Re-run the script (fresh sample) or rebuild the training table with a larger sample, then re-check."
    fi
  fi
  log "Task 2 done - click Check my progress (Create BigQuery ML model with RMSE 10 or less)"

  # ============================ Task 3. Batch prediction on new data ============================
  local pred_rows=""
  if table_exists "$PRED_TABLE"; then
    pred_rows="$(table_rows "$PRED_TABLE")"
  fi
  if [ -n "$pred_rows" ] && [ "$pred_rows" -gt 0 ] 2>/dev/null; then
    log "Task 3: $DATASET.$PRED_TABLE already holds $pred_rows rows - skipping rebuild (resume)"
  else
    run_query "Task 3: batch predictions into $PRED_TABLE" "
CREATE OR REPLACE TABLE \`$DATASET.$PRED_TABLE\`
  AS
SELECT * FROM ML.PREDICT(MODEL \`$DATASET.$MODEL_NAME\`,(
  SELECT * FROM \`$DATASET.$PRED_INPUT_TABLE\`)
)
" 5
    pred_rows="$(table_rows "$PRED_TABLE")"
    [ -n "$pred_rows" ] && [ "$pred_rows" -gt 0 ] 2>/dev/null || die "verify failed: $DATASET.$PRED_TABLE is empty after Task 3"
  fi
  local input_rows
  input_rows="$(table_rows "$PRED_INPUT_TABLE")"
  log "verify: $DATASET.$PRED_TABLE rows=$pred_rows (prediction input rows=$input_rows)"
  [ "$pred_rows" = "$input_rows" ] || warn "prediction row count ($pred_rows) differs from input row count ($input_rows) - inspect before checking Task 3"
  bq query --use_legacy_sql=false --max_rows=5 "SELECT * FROM \`$DATASET.$PRED_TABLE\` LIMIT 5" || warn "sample read of $PRED_TABLE failed"
  log "Task 3 done - click Check my progress (Perform batch predictions and store in a new table $PRED_TABLE)"

  # ============================ Final verification summary ============================
  log "=== final verification ==="
  log "table $DATASET.$TABLE_NAME rows=$(table_rows "$TABLE_NAME")"
  log "table $DATASET.$PRED_TABLE rows=$(table_rows "$PRED_TABLE")"
  log "models in $DATASET:"
  bq query --use_legacy_sql=false --format=csv "SELECT model_name FROM \`$DATASET.INFORMATION_SCHEMA.MODELS\` ORDER BY model_name" 2>/dev/null | tail -n +2 | sed 's/^/  /' || true
  log "model $MODEL_NAME RMSE=$(model_rmse)"
  log "=== $MARKER complete. Click Check my progress for each task in the lab panel. ==="
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
