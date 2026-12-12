# GSP340 - Build a Data Warehouse with BigQuery: Challenge Lab

Marker: `fix2-2026-12-12`

Rewritten for the lab version verified from the user's lab session
(screenshots, 12 Dec 2026). The earlier fix1 targeted a different lab
variant (`consolidate_covid_tracker_data`, `pop_data_2019`, missing-data
query) and does not match this lab's Tasks 2-4.

## Tasks (current lab)

1. **Create a table partitioned by date.** Create dataset `covid` and table
   `oxford_policy_tracker` in it, partitioned by `date`, with partition
   expiration set to the number of days stated in *your* Task 1 text
   (randomised per instance: 90, 360, 720, 1080, 2175, ...). The table
   initially uses the schema of
   `bigquery-public-data.covid19_govt_response.oxford_policy_tracker`, then
   is populated from that table excluding GBR, BRA, CAN and USA.
   Use `partition_expiration_days=<N>` in the table OPTIONS - table-level
   `expiration_timestamp` or dataset `default_table_expiration_days` do
   not satisfy this check.
2. **Create a new table for country area data.** Create
   `covid_data.country_area_data` initially using the schema of
   `bigquery-public-data.census_bureau_international.country_names_area`
   (Census Bureau International public dataset), then add the data from
   `country_names_area`.
3. **Create a new table for mobility record data.** Create
   `covid_data.mobility_data` initially using the schema of
   `bigquery-public-data.covid19_google_mobility.mobility_report`
   (Google COVID 19 Mobility public dataset), then add the data from
   `mobility_report`.
4. **Delete null population and country area data.** Delete from
   `covid_data.oxford_policy_tracker_by_countries` where `population` is
   null, then delete where `country_area` is null.

## Run it (Cloud Shell)

```bash
curl -fsSL -o gsp340.sh "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/<COMMIT>/Build%20a%20Data%20Warehouse%20with%20BigQuery%20Challenge%20Lab/gsp340.sh"
grep -n "fix2-2026-12-12" gsp340.sh
chmod +x gsp340.sh
./gsp340.sh
```

Replace `<COMMIT>` with the fix2 commit hash (the commit-specific URL
avoids stale GitHub raw cache; grep must print the marker before running).

## What the script does

- **Project ID is auto-detected** from `gcloud config` and printed - not
  prompted. Fixed lab values (dataset/table names, public dataset names)
  are hardcoded from the lab text - not prompted. The **only prompt** is
  the partition expiration days, because that number is randomised per
  instance and cannot be detected: copy it from your Task 1 text
  (e.g. `2175`).
- API check-first: enables `bigquery.googleapis.com` only if missing, and
  warns-and-continues if the student account cannot enable APIs.
- Waits (with progress, up to 600s) for the pre-created `covid_data`
  dataset and later for `oxford_policy_tracker_by_countries`, per the
  lab note that resources may still be provisioning. Detects the
  `covid_data` location and runs all queries there.
- Every SQL statement is dry-run validated, printed, then executed.
- Task 1: two steps mirroring the lab wording - create the partitioned
  table with the source schema (`WHERE FALSE`), then INSERT excluding
  GBR/BRA/CAN/USA. Verifies row count, zero excluded-country rows, and
  reads back `timePartitioning.expirationMs`.
- Tasks 2-3: same two-step copy (create with source schema, then INSERT),
  verifies destination row count equals source row count.
- Task 4: verifies `population` and `country_area` columns exist, prints
  null counts before, runs the two DELETEs in lab order, verifies both
  null counts are 0 afterwards.
- **No pauses**: the script runs straight through Tasks 1-4. Task 4
  deletes rows only in the pre-created
  `covid_data.oxford_policy_tracker_by_countries`, a different table from
  Task 1's `covid.oxford_policy_tracker`, and Tasks 2-3 tables are
  untouched, so no earlier check is blocked. Click **Check my progress**
  for all 4 tasks after the script finishes - Task 1 promptly, because
  its partitions carry an expiration.
- Idempotent: safe to re-run after a failure. Leftover tables from the
  old fix1 script (e.g. `covid_data.pop_data_2019`) are harmless and are
  left untouched.

## If a check fails

- Task 1: confirm the expiry number you entered matches your Task 1 text
  exactly, and that the script's verify line shows
  `excluded-country rows remaining=0` and the expected `expirationMs`
  (days x 86400000). Re-run and check promptly.
- Tasks 2-3: compare the verify row counts (source vs destination).
- Task 4: verify line must show both null counts = 0.
- Still failing: re-run `./gsp340.sh` (idempotent), then check again and
  report the verify lines.
