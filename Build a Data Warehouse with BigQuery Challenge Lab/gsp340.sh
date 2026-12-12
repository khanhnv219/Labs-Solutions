#!/bin/bash
# GSP340 - Build a Data Warehouse with BigQuery: Challenge Lab
# Marker: fix1-2026-12-12
# Current lab version (manual last updated July 29, 2026): 4 tasks.
#   Task 1: dataset `covid`, table `oxford_policy_tracker` PARTITION BY date,
#           partition expiry (default 1080 days - confirm from your task text),
#           populated from bigquery-public-data.covid19_govt_response.oxford_policy_tracker
#           excluding GBR, BRA, CAN, USA.
#   Task 2: populate the mobility record in pre-created
#           `covid_data.consolidate_covid_tracker_data` from
#           bigquery-public-data.covid19_google_mobility.mobility_report (averaged per country+date).
#   Task 3: query countries missing population / country_area data in
#           `covid_data.oxford_policy_tracker_worldwide` (UNION ALL, ordered by country name).
#   Task 4: create `covid_data.pop_data_2019` as a copy of
#           bigquery-public-data.covid19_ecdc.covid_19_geographic_distribution_worldwide.
#
# Flow: runs straight through Tasks 1-4 with NO pauses (rule of 12 Dec 2026).
# No pause is needed: nothing later deletes/changes a resource an earlier
# check depends on (Task 3 only runs a query; Task 4 creates a new table),
# and there is no mandatory Console-only step. Click "Check my progress"
# for all 4 tasks after the script finishes - check Task 1 promptly,
# because its partitions carry an expiration.
# Re-runnable / idempotent: CREATE OR REPLACE + UPDATE; safe to run again.

set -u
set -o pipefail

echo "=== GSP340 fix1-2026-12-12 ==="

err_trap() {
  local rc=$?
  echo "ERROR: command failed (exit $rc) near line ${BASH_LINENO[0]}: ${BASH_COMMAND}" >&2
  echo "Fix the cause above, then re-run ./gsp340.sh (idempotent)." >&2
  exit "$rc"
}
trap err_trap ERR

# ---------- helpers ----------
bq_query() {
  # $1 = SQL
  bq query --use_legacy_sql=false --location="$LOCATION" --project_id="$PROJECT_ID" "$1"
}

bq_scalar() {
  # $1 = SQL returning one row/one column; echoes the value (empty on failure)
  local out
  out="$(bq query --use_legacy_sql=false --location="$LOCATION" --project_id="$PROJECT_ID" --format=csv "$1" 2>/dev/null | tail -n 1)" || out=""
  echo "$out"
}

dataset_exists() { bq show --project_id="$PROJECT_ID" "$1" >/dev/null 2>&1; }
table_exists()   { bq show --project_id="$PROJECT_ID" "$1.$2" >/dev/null 2>&1; }

list_tables() {
  bq ls --project_id="$PROJECT_ID" --format=csv "$1" 2>/dev/null | tail -n +2 | cut -d, -f1 || true
}

validate_table_name() {
  # $1=dataset $2=current name $3=label ; echoes validated name (prompts if missing)
  local ds="$1" name="$2" label="$3" tries=0 tables
  while ! table_exists "$ds" "$name"; do
    tries=$((tries+1))
    if [ "$tries" -gt 3 ]; then
      echo "ERROR: table '$name' ($label) not found in dataset '$ds' after 3 tries." >&2
      return 1
    fi
    echo "Table '$name' ($label) not found in '$ds'. Tables present:" >&2
    tables="$(list_tables "$ds")"
    echo "$tables" >&2
    read -p "Enter the exact $label table name from the list above: " name
  done
  echo "$name"
}

# ---------- inputs (Start-Lab values; Enter = auto-detected default) ----------
AUTO_PROJECT="$(gcloud config get-value project 2>/dev/null || true)"
read -p "Project ID [${AUTO_PROJECT}]: " PROJECT_ID
PROJECT_ID="${PROJECT_ID:-$AUTO_PROJECT}"
if [ -z "$PROJECT_ID" ]; then echo "ERROR: Project ID is required." >&2; exit 1; fi
gcloud config set project "$PROJECT_ID" >/dev/null 2>&1 || true

read -p "BigQuery location [US]: " LOCATION; LOCATION="${LOCATION:-US}"

echo "Check your Task 1 text for the partition expiry number (variants differ)."
read -p "Partition expiration days for Task 1 [1080]: " EXPIRY_DAYS; EXPIRY_DAYS="${EXPIRY_DAYS:-1080}"
case "$EXPIRY_DAYS" in (*[!0-9]*|"") echo "ERROR: expiry must be a positive integer." >&2; exit 1;; esac

read -p "Task 1 dataset [covid]: " DS1; DS1="${DS1:-covid}"
read -p "Task 1 table [oxford_policy_tracker]: " T1; T1="${T1:-oxford_policy_tracker}"
read -p "Pre-created dataset (Tasks 2-4) [covid_data]: " PRE_DS; PRE_DS="${PRE_DS:-covid_data}"
read -p "Task 2 mobility table [consolidate_covid_tracker_data]: " MOB_TABLE; MOB_TABLE="${MOB_TABLE:-consolidate_covid_tracker_data}"
read -p "Task 3 worldwide table [oxford_policy_tracker_worldwide]: " WW_TABLE; WW_TABLE="${WW_TABLE:-oxford_policy_tracker_worldwide}"
read -p "Task 4 population table [pop_data_2019]: " POP_TABLE; POP_TABLE="${POP_TABLE:-pop_data_2019}"

# ---------- API check-first (warn-and-continue; student accounts often cannot enable) ----------
echo "--- Checking BigQuery API ---"
if gcloud services list --enabled --project="$PROJECT_ID" --format='value(config.name)' 2>/dev/null | grep -qx "bigquery.googleapis.com"; then
  echo "bigquery.googleapis.com already enabled."
else
  echo "bigquery.googleapis.com not listed as enabled; trying to enable (warn-and-continue on failure)..."
  gcloud services enable bigquery.googleapis.com --project="$PROJECT_ID" \
    || echo "WARNING: could not enable API (serviceusage.services.enable may be denied). Continuing - it is normally pre-enabled in this lab."
fi

# ---------- wait for pre-created resources (provisioning) ----------
echo "--- Waiting for pre-created dataset '$PRE_DS' ---"
WAITED=0
until dataset_exists "$PRE_DS"; do
  if [ "$WAITED" -ge 300 ]; then
    echo "ERROR: dataset '$PRE_DS' still not visible after 300s. Refresh BigQuery in the Console; if the name differs, re-run and enter it at the prompt." >&2
    exit 1
  fi
  echo "  not visible yet (${WAITED}s elapsed) - resources may still be provisioning, retrying in 15s..."
  sleep 15; WAITED=$((WAITED+15))
done
echo "Dataset '$PRE_DS' is ready."

MOB_TABLE="$(validate_table_name "$PRE_DS" "$MOB_TABLE" "Task 2 mobility")"
WW_TABLE="$(validate_table_name "$PRE_DS" "$WW_TABLE" "Task 3 worldwide")"
echo "Using: $PRE_DS.$MOB_TABLE (Task 2), $PRE_DS.$WW_TABLE (Task 3)"

# ---------- Task 1: partitioned oxford_policy_tracker ----------
echo "=== Task 1: create $DS1.$T1 partitioned by date, expiry ${EXPIRY_DAYS} days, excluding GBR/BRA/CAN/USA ==="
bq_query "
CREATE SCHEMA IF NOT EXISTS \`$PROJECT_ID.$DS1\`
OPTIONS(location='$LOCATION');
"
bq_query "
CREATE OR REPLACE TABLE \`$PROJECT_ID.$DS1.$T1\`
PARTITION BY date
OPTIONS(partition_expiration_days=$EXPIRY_DAYS)
AS
SELECT *
FROM \`bigquery-public-data.covid19_govt_response.oxford_policy_tracker\`
WHERE alpha_3_code NOT IN ('GBR','BRA','CAN','USA');
"
EXCLUDED_LEFT="$(bq_scalar "SELECT COUNT(*) FROM \`$PROJECT_ID.$DS1.$T1\` WHERE alpha_3_code IN ('GBR','BRA','CAN','USA')")"
ROW_COUNT="$(bq_scalar "SELECT COUNT(*) FROM \`$PROJECT_ID.$DS1.$T1\`")"
echo "Task 1 verify: rows=$ROW_COUNT, excluded-country rows remaining=$EXCLUDED_LEFT (expect 0)"
if [ "${EXCLUDED_LEFT:-x}" != "0" ]; then
  echo "WARNING: excluded-country rows still present or count query failed - inspect $DS1.$T1 before checking Task 1."
fi
echo ">>> Task 1 done (check it promptly after the script ends - partitions expire) <<<"

# ---------- Task 2: populate mobility record ----------
echo "=== Task 2: populate mobility in $PRE_DS.$MOB_TABLE ==="
SCHEMA_JSON="$(bq show --format=json --project_id="$PROJECT_ID" "$PRE_DS.$MOB_TABLE")"
MOB_SQL_FILE="$(mktemp /tmp/gsp340_mobility.XXXXXX.sql)"
SCHEMA_JSON="$SCHEMA_JSON" PROJECT_ID="$PROJECT_ID" PRE_DS="$PRE_DS" MOB_TABLE="$MOB_TABLE" \
python3 - > "$MOB_SQL_FILE" <<'PYEOF'
import json, os, sys
schema = json.loads(os.environ["SCHEMA_JSON"])["schema"]["fields"]
proj, ds, tbl = os.environ["PROJECT_ID"], os.environ["PRE_DS"], os.environ["MOB_TABLE"]
avgs = ["avg_retail","avg_grocery","avg_parks","avg_transit","avg_workplace","avg_residential"]
keys = ["retail","grocery","parks","transit","workplace","residential"]
names = [f["name"] for f in schema]
country_col = "country_name" if "country_name" in names else ("country_region" if "country_region" in names else None)
if country_col is None or "date" not in names:
    sys.exit(f"ERROR: expected country_name/country_region + date columns, schema has: {names}")
mob = next((f for f in schema if f["name"] == "mobility"), None)
if mob is not None and mob.get("type") == "RECORD" and mob.get("fields"):
    sub = [f["name"] for f in mob["fields"]]
    if len(sub) < 6:
        sys.exit(f"ERROR: mobility STRUCT has {len(sub)} fields, expected 6: {sub}")
    set_clause = "mobility = STRUCT(" + ", ".join(f"m.{a} AS {s}" for a, s in zip(avgs, sub[:6])) + ")"
    print(f"-- mobility STRUCT fields detected: {sub[:6]}", file=sys.stderr)
else:
    flat = {}
    for k, a in zip(keys, avgs):
        col = next((n for n in names if k in n.lower()), None)
        if col: flat[col] = a
    if len(flat) < 6:
        sys.exit(f"ERROR: no mobility STRUCT and flat mobility columns incomplete ({flat}); schema: {names}")
    set_clause = ", ".join(f"{c} = m.{a}" for c, a in flat.items())
    print(f"-- flat mobility columns detected: {flat}", file=sys.stderr)
print(f"""
UPDATE `{proj}.{ds}.{tbl}` t
SET {set_clause}
FROM (
  SELECT country_region, date,
    AVG(retail_and_recreation_percent_change_from_baseline) AS avg_retail,
    AVG(grocery_and_pharmacy_percent_change_from_baseline) AS avg_grocery,
    AVG(parks_percent_change_from_baseline) AS avg_parks,
    AVG(transit_stations_percent_change_from_baseline) AS avg_transit,
    AVG(workplaces_percent_change_from_baseline) AS avg_workplace,
    AVG(residential_percent_change_from_baseline) AS avg_residential
  FROM `bigquery-public-data.covid19_google_mobility.mobility_report`
  GROUP BY country_region, date
) m
WHERE t.{country_col} = m.country_region AND t.date = m.date
""")
PYEOF
echo "Generated mobility UPDATE:"
cat "$MOB_SQL_FILE"
bq_query "$(cat "$MOB_SQL_FILE")"
MOB_FILLED="$(bq_scalar "SELECT COUNT(*) FROM \`$PROJECT_ID.$PRE_DS.$MOB_TABLE\` WHERE mobility IS NOT NULL" )"
if [ -z "$MOB_FILLED" ]; then
  MOB_FILLED="$(bq_scalar "SELECT COUNT(*) FROM \`$PROJECT_ID.$PRE_DS.$MOB_TABLE\` WHERE mobility.retail_and_recreation IS NOT NULL")"
fi
echo "Task 2 verify: rows with mobility populated = ${MOB_FILLED:-unknown}"
echo ">>> Task 2 done <<<"

# ---------- Task 3: query missing population / country_area ----------
echo "=== Task 3: query missing population & country_area in $PRE_DS.$WW_TABLE ==="
WW_SCHEMA="$(bq show --format=json --project_id="$PROJECT_ID" "$PRE_DS.$WW_TABLE")"
WW_COUNTRY_COL="$(SCHEMA_JSON="$WW_SCHEMA" python3 - <<'PYEOF'
import json, os, sys
names = [f["name"] for f in json.loads(os.environ["SCHEMA_JSON"])["schema"]["fields"]]
for c in ("country_name", "country_region"):
    if c in names:
        print(c); break
else:
    sys.exit(f"ERROR: no country_name/country_region column in worldwide table; schema: {names}")
for req in ("population", "country_area"):
    if req not in names:
        sys.exit(f"ERROR: column '{req}' missing in worldwide table; schema: {names}")
PYEOF
)"
echo "Worldwide table country column: $WW_COUNTRY_COL"
# UNION ALL (not UNION) so a country missing both values appears twice, per lab text.
bq_query "
SELECT DISTINCT $WW_COUNTRY_COL AS country_name
FROM \`$PROJECT_ID.$PRE_DS.$WW_TABLE\`
WHERE population IS NULL
UNION ALL
SELECT DISTINCT $WW_COUNTRY_COL AS country_name
FROM \`$PROJECT_ID.$PRE_DS.$WW_TABLE\`
WHERE country_area IS NULL
ORDER BY country_name
"
echo ">>> Task 3 done (query job recorded in BigQuery job history) <<<"

# ---------- Task 4: pop_data_2019 copy ----------
echo "=== Task 4: create $PRE_DS.$POP_TABLE from ECDC covid_19_geographic_distribution_worldwide ==="
bq_query "
CREATE OR REPLACE TABLE \`$PROJECT_ID.$PRE_DS.$POP_TABLE\`
AS
SELECT *
FROM \`bigquery-public-data.covid19_ecdc.covid_19_geographic_distribution_worldwide\`;
"
SRC_ROWS="$(bq_scalar "SELECT COUNT(*) FROM \`bigquery-public-data.covid19_ecdc.covid_19_geographic_distribution_worldwide\`")"
DST_ROWS="$(bq_scalar "SELECT COUNT(*) FROM \`$PROJECT_ID.$PRE_DS.$POP_TABLE\`")"
echo "Task 4 verify: source rows=$SRC_ROWS, $POP_TABLE rows=$DST_ROWS"
if [ -n "$SRC_ROWS" ] && [ "$SRC_ROWS" != "$DST_ROWS" ]; then
  echo "WARNING: row counts differ - re-run the script or inspect $PRE_DS.$POP_TABLE before checking Task 4."
fi
echo ">>> Task 4 done <<<"

# ---------- summary ----------
echo ""
echo "=== GSP340 fix1-2026-12-12 finished ==="
echo "Now click 'Check my progress' for each task in the lab page:"
echo "  Task 1: $DS1.$T1 partitioned by date, expiry ${EXPIRY_DAYS} days, GBR/BRA/CAN/USA excluded (check promptly - partitions expire)"
echo "  Task 2: mobility populated in $PRE_DS.$MOB_TABLE"
echo "  Task 3: missing population/country_area query run (UNION ALL, ordered by country name)"
echo "  Task 4: $PRE_DS.$POP_TABLE copied from ECDC covid_19_geographic_distribution_worldwide"
echo "If a check fails, re-run ./gsp340.sh (idempotent) and check again; report the verify lines above."
