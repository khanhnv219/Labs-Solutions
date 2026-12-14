#!/bin/bash
# gsp374 fix1-2026-12-14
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

set -uo pipefail

MARKER="gsp374 fix1-2026-12-14"
DATASET="soccer"
BUCKET="gs://spls/bq-soccer-analytics"

log()  { echo "[gsp374] $*"; }
warn() { echo "[gsp374][WARN] $*" >&2; }
die()  { echo "[gsp374][ERROR] $*" >&2; exit 1; }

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

load_table() { # load_table <table> <format> <gcs_file>
  local table="$1" format="$2" file="$3" rows=""
  if table_exists "$table"; then
    rows="$(table_rows "$table")"
    if [ -n "$rows" ] && [ "$rows" -gt 0 ] 2>/dev/null; then
      log "Task 1: $DATASET.$table already holds $rows rows - skipping load (resume)"
      return 0
    fi
  fi
  log "Task 1: loading $BUCKET/$file -> $DATASET.$table ($format)"
  bq load --replace --autodetect --source_format="$format" \
    "$PROJECT_ID:$DATASET.$table" "$BUCKET/$file" \
    || die "bq load failed for $table from $file"
  rows="$(table_rows "$table")"
  [ -n "$rows" ] && [ "$rows" -gt 0 ] 2>/dev/null || die "verify failed: $DATASET.$table is empty after load"
  log "verify: $DATASET.$table rows=$rows"
}

detect_routine() { # detect_routine <LIKE pattern> -> routine name or empty
  bq_scalar "SELECT routine_name FROM \`$DATASET.INFORMATION_SCHEMA.ROUTINES\` WHERE routine_name LIKE '$1' ORDER BY routine_name LIMIT 1"
}

detect_model() { # detect_model <LIKE pattern> -> model name or empty
  bq_scalar "SELECT model_name FROM \`$DATASET.INFORMATION_SCHEMA.MODELS\` WHERE model_name LIKE '$1' ORDER BY model_name LIMIT 1"
}

model_exists() { # model_exists (uses $MODEL)
  [ "$(detect_model "$MODEL")" = "$MODEL" ]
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

  # Dataset: list what the lab pre-provisioned before relying on names.
  if bq ls -d --format=csv 2>/dev/null | grep -qw "$DATASET"; then
    log "dataset $DATASET exists"
  else
    log "dataset $DATASET not found - creating it (US)"
    bq mk --dataset --location=US "$PROJECT_ID:$DATASET" || die "could not create dataset $DATASET"
  fi
  log "tables currently in $DATASET:"
  bq ls --format=csv "$DATASET" 2>/dev/null | tail -n +2 | cut -d, -f2 | sed 's/^/  /' || true

  # --- Resolve instance-randomised names: detect from a previous run, else prompt.
  if [ -z "${EVENT_TABLE:-}" ]; then
    local cand
    cand="$(bq ls --format=csv "$DATASET" 2>/dev/null | tail -n +2 | cut -d, -f2 | grep -E '^events[0-9]+$' | head -n 1)"
    if [ -n "$cand" ] && [ "$(table_rows "$cand")" -gt 0 ] 2>/dev/null; then
      EVENT_TABLE="$cand"; log "EVENT_TABLE = $EVENT_TABLE (detected, already loaded)"
    fi
  fi
  prompt_name EVENT_TABLE "the events table name from Task 1 (Table name for events.json, e.g. events545)"

  if [ -z "${TAGS_TABLE:-}" ]; then
    local cand
    cand="$(bq ls --format=csv "$DATASET" 2>/dev/null | tail -n +2 | cut -d, -f2 | grep -E '^tags2name[0-9]*$' | head -n 1)"
    if [ -n "$cand" ] && [ "$(table_rows "$cand")" -gt 0 ] 2>/dev/null; then
      TAGS_TABLE="$cand"; log "TAGS_TABLE = $TAGS_TABLE (detected, already loaded)"
    fi
  fi
  prompt_name TAGS_TABLE "the tags table name from Task 1 (Table name for tags2name.csv, e.g. tags2name545)"

  if [ -z "${FUNC_DIST:-}" ]; then
    FUNC_DIST="$(detect_routine 'GetShotDistanceToGoal%')"
    [ -n "$FUNC_DIST" ] && log "FUNC_DIST = $FUNC_DIST (detected in INFORMATION_SCHEMA.ROUTINES)"
  fi
  prompt_name FUNC_DIST "the shot-distance function name from Task 4 (e.g. GetShotDistanceToGoal545)"

  if [ -z "${FUNC_ANGLE:-}" ]; then
    FUNC_ANGLE="$(detect_routine 'GetShotAngleToGoal%')"
    [ -n "$FUNC_ANGLE" ] && log "FUNC_ANGLE = $FUNC_ANGLE (detected in INFORMATION_SCHEMA.ROUTINES)"
  fi
  prompt_name FUNC_ANGLE "the shot-angle function name from Task 4 (e.g. GetShotAngleToGoal545)"

  if [ -z "${MODEL:-}" ]; then
    MODEL="$(detect_model 'xg_logistic_reg_model%')"
    [ -n "$MODEL" ] && log "MODEL = $MODEL (detected in INFORMATION_SCHEMA.MODELS)"
  fi
  prompt_name MODEL "the model name from Task 4 (e.g. xg_logistic_reg_model_545)"

  # Field dimensions / goal-mouth coordinates appear in the Task 3 text and the
  # Task 4 code blocks of your lab instance; they cannot be detected.
  prompt_number X_AXIS       "the field X-axis length from the Task 4 code block (e.g. 105)"
  prompt_number Y_AXIS       "the field Y-axis length from the Task 4 code block (e.g. 68)"
  prompt_number X_GOAL_MOUTH "the X goal-mouth value from the Task 4 code block (e.g. 100)"
  prompt_number Y_GOAL_MOUTH "the Y goal-mouth value from the Task 4 code block (e.g. 50)"
  prompt_number Y_HALF       "the Y-axis half value from the Task 4 angle code block (e.g. 34)"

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
  [ "$(detect_routine "$FUNC_DIST")" = "$FUNC_DIST" ] || die "verify failed: function $DATASET.$FUNC_DIST not found in INFORMATION_SCHEMA.ROUTINES"
  log "verify: function $DATASET.$FUNC_DIST exists; test call:"
  bq query --use_legacy_sql=false "SELECT \`$DATASET.$FUNC_DIST\`(90, 50) AS dist_from_90_50" || die "test call of $FUNC_DIST failed"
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
  [ "$(detect_routine "$FUNC_ANGLE")" = "$FUNC_ANGLE" ] || die "verify failed: function $DATASET.$FUNC_ANGLE not found in INFORMATION_SCHEMA.ROUTINES"
  log "verify: function $DATASET.$FUNC_ANGLE exists; test call:"
  bq query --use_legacy_sql=false "SELECT \`$DATASET.$FUNC_ANGLE\`(90, 50) AS angle_from_90_50" || die "test call of $FUNC_ANGLE failed"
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
  poll_until 30 10 model_exists || die "verify failed: model $DATASET.$MODEL did not appear in INFORMATION_SCHEMA.MODELS within 300s"
  log "verify: model $DATASET.$MODEL exists (bq ls):"
  bq ls --format=csv "$DATASET" 2>/dev/null | grep -w "$MODEL" || true
  log "model evaluation (the lab also asks you to view the EVALUATION tab - Log loss / ROC AUC):"
  bq query --use_legacy_sql=false "SELECT * FROM ML.EVALUATE(MODEL \`$DATASET.$MODEL\`)" || warn "ML.EVALUATE failed - check the model in the BigQuery console EVALUATION tab"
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
  [ -n "$pred_count" ] && [ "$pred_count" -gt 0 ] 2>/dev/null || die "verify failed: Task 5 prediction returned no rows"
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

  # ============================ Final verification summary ============================
  log "=== final verification ==="
  local t
  for t in competitions matches teams players "$EVENT_TABLE" "$TAGS_TABLE"; do
    log "table $DATASET.$t rows=$(table_rows "$t")"
  done
  log "routines:"
  bq query --use_legacy_sql=false --format=csv "SELECT routine_name FROM \`$DATASET.INFORMATION_SCHEMA.ROUTINES\` ORDER BY routine_name" 2>/dev/null | tail -n +2 | sed 's/^/  /' || true
  log "models:"
  bq ls --format=csv "$DATASET" 2>/dev/null | grep -w "$MODEL" || true
  log "=== $MARKER complete. Click Check my progress for each task in the lab panel. ==="
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
