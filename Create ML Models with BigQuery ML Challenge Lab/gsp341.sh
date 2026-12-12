#!/bin/bash
# GSP341 - Create ML Models with BigQuery ML: Challenge Lab
# Lab version: Manual Last Updated June 18, 2026 (skills.google, focuses/14294)
# Marker: fix1-2026-12-12
#
# Runs straight through Tasks 1-4 with NO pause: no task deletes or changes
# a resource that an earlier task needs for its check (all three models stay
# in the ecommerce dataset), so every "Check my progress" can be clicked at
# the end. See the guide .md for the pause justification.
echo "=== GSP341 Create ML Models with BigQuery ML - fix1-2026-12-12 ==="

set -u
set -o pipefail
trap 'echo "[ERROR] line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# ---------------------------------------------------------------- inputs ---
DEFAULT_PROJECT="$(gcloud config get-value project 2>/dev/null || true)"
read -r -p "Project ID [${DEFAULT_PROJECT}]: " PROJECT_ID
PROJECT_ID="${PROJECT_ID:-$DEFAULT_PROJECT}"
if [ -z "$PROJECT_ID" ]; then
  echo "[ERROR] Project ID is empty. Start the lab, open Cloud Shell, and re-run." >&2
  exit 1
fi

read -r -p "Dataset ID (checker expects 'ecommerce') [ecommerce]: " DATASET
DATASET="${DATASET:-ecommerce}"

read -r -p "BigQuery location (source data-to-insights.ecommerce is US) [US]: " LOCATION
LOCATION="${LOCATION:-US}"

# Evaluation window is explicit in the lab guide note (Task 1): May 1 - Jun 30, 2017.
read -r -p "Evaluation window start YYYYMMDD [20170501]: " EVAL_START
EVAL_START="${EVAL_START:-20170501}"
read -r -p "Evaluation window end YYYYMMDD [20170630]: " EVAL_END
EVAL_END="${EVAL_END:-20170630}"

# Prediction window: guide says only "the last 1 month (out of 12 months)".
# The web_analytics data runs 20160801-20170801, so the last month is July 2017.
read -r -p "Prediction window start YYYYMMDD [20170701]: " PREDICT_START
PREDICT_START="${PREDICT_START:-20170701}"
read -r -p "Prediction window end YYYYMMDD [20170801]: " PREDICT_END
PREDICT_END="${PREDICT_END:-20170801}"

TRAIN_START="20160801"
TRAIN_END="20170430"

echo "Project : $PROJECT_ID"
echo "Dataset : $DATASET (location $LOCATION)"
echo "Train   : $TRAIN_START - $TRAIN_END"
echo "Evaluate: $EVAL_START - $EVAL_END"
echo "Predict : $PREDICT_START - $PREDICT_END"

gcloud config set project "$PROJECT_ID" >/dev/null 2>&1 || \
  echo "[WARN] Could not set gcloud project; continuing with explicit --project_id flags."

# ---------------------------------------------------------------- helpers --
WORKDIR="$(mktemp -d)"
OUTDIR="$PWD/gsp341-output"
mkdir -p "$OUTDIR"
echo "SQL workdir: $WORKDIR"
echo "Outputs    : $OUTDIR"

step() { echo; echo ">>> $*"; }

# Run one SQL file with bq. Synchronous, with an elapsed-time ticker so long
# BQML training jobs show progress. Output is tee'd to a file for inspection.
run_sql() {
  local label="$1" sql_file="$2" out_file="$3"
  local start=$SECONDS ticker rc
  echo "--- $label"
  ( while true; do sleep 30; echo "    ... $label still running ($((SECONDS - start))s elapsed)"; done ) &
  ticker=$!
  timeout 1800 bq query \
    --project_id="$PROJECT_ID" \
    --location="$LOCATION" \
    --use_legacy_sql=false \
    --max_rows=100 \
    "$(cat "$sql_file")" >"$out_file" 2>&1
  rc=$?
  kill "$ticker" 2>/dev/null || true
  wait "$ticker" 2>/dev/null || true
  echo "    finished in $((SECONDS - start))s (exit $rc), output: $out_file"
  if [ "$rc" -ne 0 ]; then
    echo "[ERROR] $label failed. Last lines of output:" >&2
    tail -n 30 "$out_file" >&2 || true
    exit 1
  fi
  cat "$out_file"
}

dry_run_sql() {
  local label="$1" sql_file="$2"
  echo "--- dry-run check: $label"
  if ! bq query \
      --project_id="$PROJECT_ID" \
      --location="$LOCATION" \
      --use_legacy_sql=false \
      --dry_run \
      "$(cat "$sql_file")" >"$WORKDIR/dryrun.log" 2>&1; then
    echo "[ERROR] Dry-run failed for $label (syntax or access problem). Details:" >&2
    cat "$WORKDIR/dryrun.log" >&2 || true
    exit 1
  fi
  echo "    dry-run OK"
}

# Validate a model name against the actual model list of the dataset.
model_exists() {
  local model="$1" list
  list="$(bq ls -m --project_id="$PROJECT_ID" --format=json "$PROJECT_ID:$DATASET" 2>/dev/null || true)"
  if [ -z "$list" ]; then
    return 1
  fi
  printf '%s' "$list" | grep -Fq "\"$model\""
}

require_model() {
  local model="$1"
  if model_exists "$model"; then
    echo "    validated in model list: $DATASET.$model"
  else
    echo "[ERROR] Model $DATASET.$model not found in 'bq ls -m $PROJECT_ID:$DATASET'." >&2
    bq ls -m --project_id="$PROJECT_ID" "$PROJECT_ID:$DATASET" >&2 || true
    exit 1
  fi
}

show_roc_auc() {
  local out_file="$1"
  if grep -qi "roc_auc" "$out_file" 2>/dev/null; then
    echo "    roc_auc result:"
    grep -i -A2 "roc_auc" "$out_file" | head -n 6 || true
  else
    echo "[WARN] No roc_auc line found in $out_file - open the file to inspect."
  fi
}

render_sql() {
  # $1 = output file; SQL comes from stdin with __PLACEHOLDER__ tokens.
  local out="$1"
  cat >"$out.raw"
  sed -e "s/__PROJECT__/$PROJECT_ID/g" \
      -e "s/__DATASET__/$DATASET/g" \
      -e "s/__TRAIN_START__/$TRAIN_START/g" \
      -e "s/__TRAIN_END__/$TRAIN_END/g" \
      -e "s/__EVAL_START__/$EVAL_START/g" \
      -e "s/__EVAL_END__/$EVAL_END/g" \
      -e "s/__PREDICT_START__/$PREDICT_START/g" \
      -e "s/__PREDICT_END__/$PREDICT_END/g" \
      "$out.raw" >"$out"
  rm -f "$out.raw"
}

# ------------------------------------------------------------- API check ---
step "Checking BigQuery API"
if gcloud services list --enabled --project="$PROJECT_ID" \
     --format='value(config.name)' 2>/dev/null | grep -qx 'bigquery.googleapis.com'; then
  echo "bigquery.googleapis.com is already enabled."
else
  echo "bigquery.googleapis.com not listed as enabled; trying to enable it."
  if gcloud services enable bigquery.googleapis.com --project="$PROJECT_ID" 2>"$WORKDIR/api-enable.log"; then
    echo "Enabled bigquery.googleapis.com."
  else
    echo "[WARN] Enable failed or was denied (student accounts often lack"
    echo "       serviceusage.services.enable). Continuing anyway - BigQuery is"
    echo "       normally pre-enabled in lab projects. Log: $WORKDIR/api-enable.log"
  fi
fi

# ------------------------------------------------------------ SQL files ----
# Task 1 training query: verbatim from the current lab guide (formatting fixed).
render_sql "$WORKDIR/01_train_customer.sql" <<'SQL'
CREATE OR REPLACE MODEL `__PROJECT__.__DATASET__.customer_classification_model`
OPTIONS (
  model_type = 'logistic_reg',
  labels = ['will_buy_on_return_visit']
) AS
SELECT
  * EXCEPT(fullVisitorId)
FROM
  (SELECT
    fullVisitorId,
    IFNULL(totals.bounces, 0) AS bounces,
    IFNULL(totals.timeOnSite, 0) AS time_on_site
  FROM
    `data-to-insights.ecommerce.web_analytics`
  WHERE
    totals.newVisits = 1
    AND date BETWEEN '__TRAIN_START__' AND '__TRAIN_END__')
JOIN
  (SELECT
    fullvisitorid,
    IF(COUNTIF(totals.transactions > 0 AND totals.newVisits IS NULL) > 0, 1, 0) AS will_buy_on_return_visit
  FROM
    `data-to-insights.ecommerce.web_analytics`
  GROUP BY fullvisitorid)
USING (fullVisitorId);
SQL

# Task 2: ML.EVALUATE the baseline model on the unseen May-Jun 2017 window.
render_sql "$WORKDIR/02_evaluate_customer.sql" <<'SQL'
SELECT
  roc_auc,
  CASE
    WHEN roc_auc > 0.9 THEN 'good'
    WHEN roc_auc > 0.8 THEN 'fair'
    WHEN roc_auc > 0.7 THEN 'decent'
    WHEN roc_auc > 0.6 THEN 'not great'
    ELSE 'poor'
  END AS model_quality
FROM
  ML.EVALUATE(MODEL `__PROJECT__.__DATASET__.customer_classification_model`, (
    SELECT
      * EXCEPT(fullVisitorId)
    FROM
      (SELECT
        fullVisitorId,
        IFNULL(totals.bounces, 0) AS bounces,
        IFNULL(totals.timeOnSite, 0) AS time_on_site
      FROM
        `data-to-insights.ecommerce.web_analytics`
      WHERE
        totals.newVisits = 1
        AND date BETWEEN '__EVAL_START__' AND '__EVAL_END__')
    JOIN
      (SELECT
        fullvisitorid,
        IF(COUNTIF(totals.transactions > 0 AND totals.newVisits IS NULL) > 0, 1, 0) AS will_buy_on_return_visit
      FROM
        `data-to-insights.ecommerce.web_analytics`
      GROUP BY fullvisitorid)
    USING (fullVisitorId)
  ));
SQL

# Task 3 training query: baseline features + latest_ecommerce_progress
# (checkout progress), trafficSource.source/medium + channelGrouping
# (traffic source), device.deviceCategory, geoNetwork.country, pageviews.
# This is the same feature set the guide spells out for the Task 4 model.
render_sql "$WORKDIR/03_train_improved.sql" <<'SQL'
CREATE OR REPLACE MODEL `__PROJECT__.__DATASET__.improved_customer_classification_model`
OPTIONS (
  model_type = 'logistic_reg',
  labels = ['will_buy_on_return_visit']
) AS
WITH all_visitor_stats AS (
  SELECT
    fullvisitorid,
    IF(COUNTIF(totals.transactions > 0 AND totals.newVisits IS NULL) > 0, 1, 0) AS will_buy_on_return_visit
  FROM `data-to-insights.ecommerce.web_analytics`
  GROUP BY fullvisitorid
)
SELECT * EXCEPT(unique_session_id) FROM (
  SELECT
    CONCAT(fullvisitorid, CAST(visitId AS STRING)) AS unique_session_id,
    will_buy_on_return_visit,
    MAX(CAST(h.eCommerceAction.action_type AS INT64)) AS latest_ecommerce_progress,
    IFNULL(totals.bounces, 0) AS bounces,
    IFNULL(totals.timeOnSite, 0) AS time_on_site,
    IFNULL(totals.pageviews, 0) AS pageviews,
    trafficSource.source,
    trafficSource.medium,
    channelGrouping,
    device.deviceCategory,
    IFNULL(geoNetwork.country, '') AS country
  FROM `data-to-insights.ecommerce.web_analytics`,
    UNNEST(hits) AS h
  JOIN all_visitor_stats USING (fullvisitorid)
  WHERE totals.newVisits = 1
    AND date BETWEEN '__TRAIN_START__' AND '__TRAIN_END__'
  GROUP BY
    unique_session_id,
    will_buy_on_return_visit,
    bounces,
    time_on_site,
    totals.pageviews,
    trafficSource.source,
    trafficSource.medium,
    channelGrouping,
    device.deviceCategory,
    country
);
SQL

# Task 3 evaluation: same feature query on the May-Jun 2017 window.
render_sql "$WORKDIR/04_evaluate_improved.sql" <<'SQL'
SELECT
  roc_auc,
  CASE
    WHEN roc_auc > 0.9 THEN 'good'
    WHEN roc_auc > 0.8 THEN 'fair'
    WHEN roc_auc > 0.7 THEN 'decent'
    WHEN roc_auc > 0.6 THEN 'not great'
    ELSE 'poor'
  END AS model_quality
FROM
  ML.EVALUATE(MODEL `__PROJECT__.__DATASET__.improved_customer_classification_model`, (
    WITH all_visitor_stats AS (
      SELECT
        fullvisitorid,
        IF(COUNTIF(totals.transactions > 0 AND totals.newVisits IS NULL) > 0, 1, 0) AS will_buy_on_return_visit
      FROM `data-to-insights.ecommerce.web_analytics`
      GROUP BY fullvisitorid
    )
    SELECT * EXCEPT(unique_session_id) FROM (
      SELECT
        CONCAT(fullvisitorid, CAST(visitId AS STRING)) AS unique_session_id,
        will_buy_on_return_visit,
        MAX(CAST(h.eCommerceAction.action_type AS INT64)) AS latest_ecommerce_progress,
        IFNULL(totals.bounces, 0) AS bounces,
        IFNULL(totals.timeOnSite, 0) AS time_on_site,
        IFNULL(totals.pageviews, 0) AS pageviews,
        trafficSource.source,
        trafficSource.medium,
        channelGrouping,
        device.deviceCategory,
        IFNULL(geoNetwork.country, '') AS country
      FROM `data-to-insights.ecommerce.web_analytics`,
        UNNEST(hits) AS h
      JOIN all_visitor_stats USING (fullvisitorid)
      WHERE totals.newVisits = 1
        AND date BETWEEN '__EVAL_START__' AND '__EVAL_END__'
      GROUP BY
        unique_session_id,
        will_buy_on_return_visit,
        bounces,
        time_on_site,
        totals.pageviews,
        trafficSource.source,
        trafficSource.medium,
        channelGrouping,
        device.deviceCategory,
        country
    )
  ));
SQL

# Task 4 training query: verbatim from the current lab guide (formatting fixed).
render_sql "$WORKDIR/05_train_finalized.sql" <<'SQL'
CREATE OR REPLACE MODEL `__PROJECT__.__DATASET__.finalized_classification_model`
OPTIONS (
  model_type = 'logistic_reg',
  labels = ['will_buy_on_return_visit']
) AS
WITH all_visitor_stats AS (
  SELECT
    fullvisitorid,
    IF(COUNTIF(totals.transactions > 0 AND totals.newVisits IS NULL) > 0, 1, 0) AS will_buy_on_return_visit
  FROM `data-to-insights.ecommerce.web_analytics`
  GROUP BY fullvisitorid
)
SELECT * EXCEPT(unique_session_id) FROM (
  SELECT
    CONCAT(fullvisitorid, CAST(visitId AS STRING)) AS unique_session_id,
    will_buy_on_return_visit,
    MAX(CAST(h.eCommerceAction.action_type AS INT64)) AS latest_ecommerce_progress,
    IFNULL(totals.bounces, 0) AS bounces,
    IFNULL(totals.timeOnSite, 0) AS time_on_site,
    IFNULL(totals.pageviews, 0) AS pageviews,
    trafficSource.source,
    trafficSource.medium,
    channelGrouping,
    device.deviceCategory,
    IFNULL(geoNetwork.country, '') AS country
  FROM `data-to-insights.ecommerce.web_analytics`,
    UNNEST(hits) AS h
  JOIN all_visitor_stats USING (fullvisitorid)
  WHERE totals.newVisits = 1
    AND date BETWEEN '__TRAIN_START__' AND '__TRAIN_END__'
  GROUP BY
    unique_session_id,
    will_buy_on_return_visit,
    bounces,
    time_on_site,
    totals.pageviews,
    trafficSource.source,
    trafficSource.medium,
    channelGrouping,
    device.deviceCategory,
    country
);
SQL

# Task 4 prediction: ML.PREDICT on new visitors in the last month (July 2017).
# unique_session_id is kept as a pass-through column so each prediction row
# identifies the visitor session.
render_sql "$WORKDIR/06_predict_finalized.sql" <<'SQL'
SELECT
  *
FROM
  ML.PREDICT(MODEL `__PROJECT__.__DATASET__.finalized_classification_model`, (
    WITH all_visitor_stats AS (
      SELECT
        fullvisitorid,
        IF(COUNTIF(totals.transactions > 0 AND totals.newVisits IS NULL) > 0, 1, 0) AS will_buy_on_return_visit
      FROM `data-to-insights.ecommerce.web_analytics`
      GROUP BY fullvisitorid
    )
    SELECT
      CONCAT(fullvisitorid, CAST(visitId AS STRING)) AS unique_session_id,
      will_buy_on_return_visit,
      MAX(CAST(h.eCommerceAction.action_type AS INT64)) AS latest_ecommerce_progress,
      IFNULL(totals.bounces, 0) AS bounces,
      IFNULL(totals.timeOnSite, 0) AS time_on_site,
      IFNULL(totals.pageviews, 0) AS pageviews,
      trafficSource.source,
      trafficSource.medium,
      channelGrouping,
      device.deviceCategory,
      IFNULL(geoNetwork.country, '') AS country
    FROM `data-to-insights.ecommerce.web_analytics`,
      UNNEST(hits) AS h
    JOIN all_visitor_stats USING (fullvisitorid)
    WHERE totals.newVisits = 1
      AND date BETWEEN '__PREDICT_START__' AND '__PREDICT_END__'
    GROUP BY
      unique_session_id,
      will_buy_on_return_visit,
      bounces,
      time_on_site,
      totals.pageviews,
      trafficSource.source,
      trafficSource.medium,
      channelGrouping,
      device.deviceCategory,
      country
  ))
ORDER BY predicted_will_buy_on_return_visit DESC;
SQL

# ------------------------------------------------------------------ Task 1 --
step "Task 1. Create dataset '$DATASET' and model customer_classification_model"
if bq show --project_id="$PROJECT_ID" --format=json "$PROJECT_ID:$DATASET" >"$WORKDIR/dataset.json" 2>/dev/null; then
  echo "Dataset $DATASET already exists (idempotent re-run)."
  if grep -q '"location": "US"' "$WORKDIR/dataset.json" 2>/dev/null; then
    echo "    location: US (matches the source dataset)."
  else
    echo "[WARN] Existing dataset location is not US; training against"
    echo "       data-to-insights.ecommerce (US) may fail. Check: bq show $PROJECT_ID:$DATASET"
  fi
else
  bq --project_id="$PROJECT_ID" --location="$LOCATION" mk -d \
    --description="GSP341 ecommerce ML models" "$PROJECT_ID:$DATASET" || {
    echo "[ERROR] Could not create dataset $DATASET." >&2; exit 1; }
  echo "Dataset $DATASET created in $LOCATION."
fi

dry_run_sql "train customer_classification_model" "$WORKDIR/01_train_customer.sql"
run_sql "Task 1: train customer_classification_model" \
  "$WORKDIR/01_train_customer.sql" "$OUTDIR/01_train_customer.out"
require_model "customer_classification_model"

# ------------------------------------------------------------------ Task 2 --
step "Task 2. Evaluate customer_classification_model on $EVAL_START-$EVAL_END"
require_model "customer_classification_model"
dry_run_sql "evaluate customer_classification_model" "$WORKDIR/02_evaluate_customer.sql"
run_sql "Task 2: ML.EVALUATE customer_classification_model" \
  "$WORKDIR/02_evaluate_customer.sql" "$OUTDIR/02_evaluate_customer.out"
show_roc_auc "$OUTDIR/02_evaluate_customer.out"

# ------------------------------------------------------------------ Task 3 --
step "Task 3. Train improved_customer_classification_model and evaluate it"
dry_run_sql "train improved_customer_classification_model" "$WORKDIR/03_train_improved.sql"
run_sql "Task 3: train improved_customer_classification_model" \
  "$WORKDIR/03_train_improved.sql" "$OUTDIR/03_train_improved.out"
require_model "improved_customer_classification_model"
dry_run_sql "evaluate improved_customer_classification_model" "$WORKDIR/04_evaluate_improved.sql"
run_sql "Task 3: ML.EVALUATE improved_customer_classification_model" \
  "$WORKDIR/04_evaluate_improved.sql" "$OUTDIR/04_evaluate_improved.out"
show_roc_auc "$OUTDIR/04_evaluate_improved.out"
echo "Compare: improved roc_auc (Task 3) should be higher than baseline roc_auc (Task 2)."

# ------------------------------------------------------------------ Task 4 --
step "Task 4. Train finalized_classification_model and predict July 2017 new visitors"
dry_run_sql "train finalized_classification_model" "$WORKDIR/05_train_finalized.sql"
run_sql "Task 4: train finalized_classification_model" \
  "$WORKDIR/05_train_finalized.sql" "$OUTDIR/05_train_finalized.out"
require_model "finalized_classification_model"
dry_run_sql "predict with finalized_classification_model" "$WORKDIR/06_predict_finalized.sql"
run_sql "Task 4: ML.PREDICT finalized_classification_model ($PREDICT_START-$PREDICT_END)" \
  "$WORKDIR/06_predict_finalized.sql" "$OUTDIR/06_predict_finalized.out"
if grep -qi "predicted_will_buy_on_return_visit" "$OUTDIR/06_predict_finalized.out" 2>/dev/null; then
  echo "    prediction output contains predicted_will_buy_on_return_visit."
else
  echo "[WARN] Prediction output did not show predicted_will_buy_on_return_visit; inspect $OUTDIR/06_predict_finalized.out"
fi

# ----------------------------------------------------------------- summary --
step "Summary - all tasks done, check them now"
echo "Models in $PROJECT_ID:$DATASET:"
bq ls -m --project_id="$PROJECT_ID" "$PROJECT_ID:$DATASET" || true
echo
echo "roc_auc results:"
show_roc_auc "$OUTDIR/02_evaluate_customer.out"
show_roc_auc "$OUTDIR/04_evaluate_improved.out"
echo
echo "Outputs saved in: $OUTDIR"
echo
echo "NEXT (manual, in the lab page): click 'Check my progress' for ALL FOUR tasks:"
echo "  Task 1 - dataset ecommerce + customer_classification_model"
echo "  Task 2 - ML.EVALUATE customer_classification_model ($EVAL_START-$EVAL_END)"
echo "  Task 3 - improved_customer_classification_model trained + evaluated"
echo "  Task 4 - finalized_classification_model trained + ML.PREDICT ($PREDICT_START-$PREDICT_END)"
echo
echo "No mid-script check was needed: nothing was deleted or replaced in a way"
echo "that blocks an earlier check, so all four checks work at the end."
echo "If Task 2 or Task 3 does not clear on the first click despite the roc_auc"
echo "values above, wait 1-2 minutes and click again (grader lag is reported"
echo "for this lab); if it still fails, re-run this script (it is idempotent)"
echo "and check again. See the guide .md troubleshooting section."
echo "=== GSP341 fix1-2026-12-12 DONE ==="
