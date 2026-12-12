#!/bin/bash
# GSP340 - Build a Data Warehouse with BigQuery: Challenge Lab
# Marker: fix2-2026-12-12
#
# Rewritten for the lab version in the user's session (verified from the
# user's lab screenshots, 12 Dec 2026):
#   Task 1: Create dataset `covid` + table `oxford_policy_tracker`
#           PARTITION BY date, partition_expiration_days = <number in YOUR
#           Task 1 text> (randomised per instance: 90/360/720/1080/2175...),
#           schema + data from
#           bigquery-public-data.covid19_govt_response.oxford_policy_tracker
#           excluding GBR, BRA, CAN, USA.
#   Task 2: Create `covid_data.country_area_data` with the schema of
#           bigquery-public-data.census_bureau_international.country_names_area,
#           then populate it from that table.
#   Task 3: Create `covid_data.mobility_data` with the schema of
#           bigquery-public-data.covid19_google_mobility.mobility_report,
#           then populate it from that table.
#   Task 4: DELETE rows from `covid_data.oxford_policy_tracker_by_countries`
#           WHERE population IS NULL, then WHERE country_area IS NULL.
#
# Prompt rule (12 Dec 2026): fixed lab values (dataset/table names, public
# dataset names) are hardcoded below, NOT prompted. Project ID is
# auto-detected from gcloud config, NOT prompted. The ONLY prompt is the
# partition expiration days, which is randomised per lab instance and cannot
# be detected - copy the number from your Task 1 text.
#
# Flow: runs straight through Tasks 1-4 with NO pauses. No pause is needed:
# Task 4 deletes rows only in the pre-created
# covid_data.oxford_policy_tracker_by_countries, a different table from
# Task 1's covid.oxford_policy_tracker, and Tasks 2-3 tables are untouched,
# so no earlier check is blocked. Check all 4 tasks after the script ends
# (Task 1 promptly - its partitions carry an expiration).
#
# Re-runnable / idempotent: CREATE OR REPLACE + INSERT; safe to run again.
# Leftover tables from the old fix1 script (e.g. covid_data.pop_data_2019)
# are harmless - the checker looks at the tables above - and are left alone.

set -euo pipefail

echo "=== GSP340 fix2-2026-12-12 ==="

err_trap() {
  local rc=$?
  echo "ERROR: command failed (exit $rc) near line ${BASH_LINENO[0]}: ${BASH_COMMAND}" >&2
  echo "Fix the cause above, then re-run ./gsp340.sh (idempotent)." >&2
  exit "$rc"
}
trap err_trap ERR

# ---------- fixed lab values (from lab text; not prompted) ----------
DS1="covid"
T1="oxford_policy_tracker"
PRE_DS="covid_data"
T4_TABLE="oxford_policy_tracker_by_countries"
SRC_OXFORD="bigquery-public-data.covid19_govt_response.oxford_policy_tracker"
SRC_CENSUS="bigquery-public-data.census_bureau_international.country_names_area"
SRC_MOBILITY="bigquery-public-data.covid19_google_mobility.mobility_report"

# ---------- project: auto-detect, do not prompt ----------
PROJECT_ID="$(gcloud config get-value project 2>/dev/null || true)"
if [ -z "$PROJECT_ID" ] || [ "$PROJECT_ID" = "(unset)" ]; then
  PROJECT_ID="${GOOGLE_CLOUD_PROJECT:-${DEVSHELL_PROJECT_ID:-}}"
fi
if [ -z "$PROJECT_ID" ]; then
  read -p "Project ID (auto-detect failed, enter it): " PROJECT_ID
fi
if [ -z "$PROJECT_ID" ]; then echo "ERROR: Project ID is required." >&2; exit 1; fi
echo "Project ID (auto-detected): $PROJECT_ID"
gcloud config set project "$PROJECT_ID" >/dev/null 2>&1 || true

command -v bq >/dev/null 2>&1 || { echo "ERROR: bq CLI not found in this shell." >&2; exit 1; }
echo "bq CLI: $(command -v bq)"

# ---------- the only prompt: randomised partition expiration days ----------
echo "Task 1 partition expiration days is randomised per lab instance."
echo "Copy the exact number from YOUR Task 1 text (e.g. 2175)."
EXPIRY_DAYS=""
while [ -z "$EXPIRY_DAYS" ]; do
  read -p "Partition expiration days from your Task 1 text: " EXPIRY_DAYS
  case "$EXPIRY_DAYS" in
    ""|*[!0-9]*) echo "Please enter a positive integer (digits only)."; EXPIRY_DAYS="" ;;
  esac
done
echo "Using partition_expiration_days=$EXPIRY_DAYS"

# ---------- helpers ----------
# LOCATION is set after the covid_data dataset location is detected.
LOCATION="US"

bq_query() {
  # $1 = SQL. Dry-run first (validates syntax + table/column existence),
  # then execute. Prints the SQL so failures are diagnosable.
  local sql="$1"
  echo "--- SQL ---"
  echo "$sql"
  bq query --use_legacy_sql=false --location="$LOCATION" --project_id="$PROJECT_ID" --dry_run "$sql" >/dev/null
  echo "--- dry-run OK, executing ---"
  bq query --use_legacy_sql=false --location="$LOCATION" --project_id="$PROJECT_ID" "$sql"
}

bq_scalar() {
  # $1 = SQL returning one row/one column; echoes the value (empty on failure)
  local out
  out="$(bq query --use_legacy_sql=false --location="$LOCATION" --project_id="$PROJECT_ID" --format=csv "$1" 2>/dev/null | tail -n 1)" || out=""
  echo "$out"
}

dataset_exists() { bq show --project_id="$PROJECT_ID" "$1" >/dev/null 2>&1; }
table_exists()   { bq show --project_id="$PROJECT_ID" "$1.$2" >/dev/null 2>&1; }

wait_for() {
  # $1 = description, rest = check command. Polls up to 600s with progress.
  local desc="$1"; shift
  local waited=0
  until "$@" >/dev/null 2>&1; do
    if [ "$waited" -ge 600 ]; then
      echo "ERROR: $desc still not visible after 600s. Lab resources may still be provisioning - wait, refresh BigQuery, then re-run ./gsp340.sh." >&2
      exit 1
    fi
    echo "  $desc not visible yet (${waited}s elapsed) - provisioning, retrying in 15s..."
    sleep 15; waited=$((waited+15))
  done
  echo "$desc is ready."
}

# ---------- API check-first (warn-and-continue) ----------
echo "--- Checking BigQuery API ---"
if gcloud services list --enabled --project="$PROJECT_ID" --format='value(config.name)' 2>/dev/null | grep -qx "bigquery.googleapis.com"; then
  echo "bigquery.googleapis.com already enabled."
else
  echo "bigquery.googleapis.com not listed as enabled; trying to enable (warn-and-continue on failure)..."
  gcloud services enable bigquery.googleapis.com --project="$PROJECT_ID" \
    || echo "WARNING: could not enable API (serviceusage.services.enable may be denied). Continuing - it is normally pre-enabled in this lab."
fi

# ---------- wait for pre-created covid_data, detect its location ----------
echo "--- Waiting for pre-created dataset '$PRE_DS' ---"
wait_for "dataset $PRE_DS" dataset_exists "$PRE_DS"

DS_LOCATION="$(bq show --format=json --project_id="$PROJECT_ID" "$PRE_DS" 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("location","US"))' 2>/dev/null || echo "US")"
LOCATION="${DS_LOCATION:-US}"
echo "Dataset $PRE_DS location: $LOCATION (all queries run in this location)"

# ---------- Task 1: partitioned oxford_policy_tracker ----------
echo "=== Task 1: create $DS1.$T1 partitioned by date, partition_expiration_days=$EXPIRY_DAYS, excluding GBR/BRA/CAN/USA ==="
bq_query "
CREATE SCHEMA IF NOT EXISTS \`$PROJECT_ID.$DS1\`
OPTIONS(location='$LOCATION');
"
# Step 1 (lab wording): create the table with the source schema, partitioned.
bq_query "
CREATE OR REPLACE TABLE \`$PROJECT_ID.$DS1.$T1\`
PARTITION BY date
OPTIONS(
  partition_expiration_days=$EXPIRY_DAYS,
  description='oxford_policy_tracker table from the COVID 19 Government Response public dataset, partitioned by date with partition expiration $EXPIRY_DAYS days.'
)
AS
SELECT *
FROM \`$SRC_OXFORD\`
WHERE FALSE;
"
# Step 2 (lab wording): populate, excluding GBR/BRA/CAN/USA.
bq_query "
INSERT INTO \`$PROJECT_ID.$DS1.$T1\`
SELECT *
FROM \`$SRC_OXFORD\`
WHERE alpha_3_code NOT IN ('GBR','BRA','CAN','USA');
"
T1_ROWS="$(bq_scalar "SELECT COUNT(*) FROM \`$PROJECT_ID.$DS1.$T1\`")"
T1_EXCLUDED="$(bq_scalar "SELECT COUNT(*) FROM \`$PROJECT_ID.$DS1.$T1\` WHERE alpha_3_code IN ('GBR','BRA','CAN','USA')")"
T1_EXPIRY_MS="$(bq show --format=json --project_id="$PROJECT_ID" "$DS1.$T1" 2>/dev/null | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("timePartitioning",{}).get("expirationMs",""))' 2>/dev/null || echo "")"
echo "Task 1 verify: rows=$T1_ROWS, excluded-country rows remaining=$T1_EXCLUDED (expect 0), partition expirationMs=$T1_EXPIRY_MS (expect $((EXPIRY_DAYS*86400000)))"
if [ "${T1_EXCLUDED:-x}" != "0" ]; then
  echo "WARNING: excluded-country rows still present or count query failed - inspect $DS1.$T1 before checking Task 1."
fi
echo ">>> Task 1 done (check it promptly after the script ends - partitions expire) <<<"

# ---------- Task 2: country_area_data from Census ----------
echo "=== Task 2: create $PRE_DS.country_area_data from $SRC_CENSUS ==="
bq_query "
CREATE OR REPLACE TABLE \`$PROJECT_ID.$PRE_DS.country_area_data\`
AS
SELECT *
FROM \`$SRC_CENSUS\`
WHERE FALSE;
"
bq_query "
INSERT INTO \`$PROJECT_ID.$PRE_DS.country_area_data\`
SELECT *
FROM \`$SRC_CENSUS\`;
"
T2_SRC="$(bq_scalar "SELECT COUNT(*) FROM \`$SRC_CENSUS\`")"
T2_DST="$(bq_scalar "SELECT COUNT(*) FROM \`$PROJECT_ID.$PRE_DS.country_area_data\`")"
echo "Task 2 verify: source rows=$T2_SRC, country_area_data rows=$T2_DST"
if [ -n "$T2_SRC" ] && [ "$T2_SRC" != "$T2_DST" ]; then
  echo "WARNING: row counts differ - re-run the script or inspect $PRE_DS.country_area_data before checking Task 2."
fi
echo ">>> Task 2 done <<<"

# ---------- Task 3: mobility_data from Google COVID19 Mobility ----------
echo "=== Task 3: create $PRE_DS.mobility_data from $SRC_MOBILITY ==="
bq_query "
CREATE OR REPLACE TABLE \`$PROJECT_ID.$PRE_DS.mobility_data\`
AS
SELECT *
FROM \`$SRC_MOBILITY\`
WHERE FALSE;
"
bq_query "
INSERT INTO \`$PROJECT_ID.$PRE_DS.mobility_data\`
SELECT *
FROM \`$SRC_MOBILITY\`;
"
T3_SRC="$(bq_scalar "SELECT COUNT(*) FROM \`$SRC_MOBILITY\`")"
T3_DST="$(bq_scalar "SELECT COUNT(*) FROM \`$PROJECT_ID.$PRE_DS.mobility_data\`")"
echo "Task 3 verify: source rows=$T3_SRC, mobility_data rows=$T3_DST"
if [ -n "$T3_SRC" ] && [ "$T3_SRC" != "$T3_DST" ]; then
  echo "WARNING: row counts differ - re-run the script or inspect $PRE_DS.mobility_data before checking Task 3."
fi
echo ">>> Task 3 done <<<"

# ---------- Task 4: delete null population / country_area rows ----------
echo "=== Task 4: delete null population/country_area rows from $PRE_DS.$T4_TABLE ==="
wait_for "table $PRE_DS.$T4_TABLE" table_exists "$PRE_DS" "$T4_TABLE"

# Verify the columns the lab names actually exist before deleting anything.
T4_SCHEMA="$(bq show --format=json --project_id="$PROJECT_ID" "$PRE_DS.$T4_TABLE")"
SCHEMA_JSON="$T4_SCHEMA" python3 - <<'PYEOF'
import json, os, sys
names = [f["name"] for f in json.loads(os.environ["SCHEMA_JSON"])["schema"]["fields"]]
missing = [c for c in ("population", "country_area") if c not in names]
if missing:
    sys.exit(f"ERROR: columns {missing} not found in oxford_policy_tracker_by_countries; schema columns: {names}")
print("Task 4 columns verified: population, country_area present.")
PYEOF

T4_BEFORE="$(bq_scalar "SELECT COUNT(*) FROM \`$PROJECT_ID.$PRE_DS.$T4_TABLE\`")"
T4_POP_NULLS="$(bq_scalar "SELECT COUNT(*) FROM \`$PROJECT_ID.$PRE_DS.$T4_TABLE\` WHERE population IS NULL")"
T4_AREA_NULLS="$(bq_scalar "SELECT COUNT(*) FROM \`$PROJECT_ID.$PRE_DS.$T4_TABLE\` WHERE country_area IS NULL")"
echo "Task 4 before: rows=$T4_BEFORE, population NULLs=$T4_POP_NULLS, country_area NULLs=$T4_AREA_NULLS"

bq_query "
DELETE FROM \`$PROJECT_ID.$PRE_DS.$T4_TABLE\`
WHERE population IS NULL;
"
T4_MID="$(bq_scalar "SELECT COUNT(*) FROM \`$PROJECT_ID.$PRE_DS.$T4_TABLE\`")"
echo "Task 4 after population delete: rows=$T4_MID"

bq_query "
DELETE FROM \`$PROJECT_ID.$PRE_DS.$T4_TABLE\`
WHERE country_area IS NULL;
"
T4_AFTER="$(bq_scalar "SELECT COUNT(*) FROM \`$PROJECT_ID.$PRE_DS.$T4_TABLE\`")"
T4_POP_NULLS_AFTER="$(bq_scalar "SELECT COUNT(*) FROM \`$PROJECT_ID.$PRE_DS.$T4_TABLE\` WHERE population IS NULL")"
T4_AREA_NULLS_AFTER="$(bq_scalar "SELECT COUNT(*) FROM \`$PROJECT_ID.$PRE_DS.$T4_TABLE\` WHERE country_area IS NULL")"
echo "Task 4 verify: rows $T4_BEFORE -> $T4_AFTER, population NULLs=$T4_POP_NULLS_AFTER (expect 0), country_area NULLs=$T4_AREA_NULLS_AFTER (expect 0)"
if [ "${T4_POP_NULLS_AFTER:-x}" != "0" ] || [ "${T4_AREA_NULLS_AFTER:-x}" != "0" ]; then
  echo "WARNING: null rows remain or count query failed - inspect $PRE_DS.$T4_TABLE before checking Task 4."
fi
echo ">>> Task 4 done <<<"

# ---------- summary ----------
echo ""
echo "=== GSP340 fix2-2026-12-12 finished ==="
echo "Now click 'Check my progress' for each task in the lab page:"
echo "  Task 1: $DS1.$T1 partitioned by date, partition_expiration_days=$EXPIRY_DAYS, GBR/BRA/CAN/USA excluded (check promptly - partitions expire)"
echo "  Task 2: $PRE_DS.country_area_data copied from $SRC_CENSUS"
echo "  Task 3: $PRE_DS.mobility_data copied from $SRC_MOBILITY"
echo "  Task 4: null population/country_area rows deleted from $PRE_DS.$T4_TABLE"
echo "If a check fails, re-run ./gsp340.sh (idempotent) and check again; report the verify lines above."
