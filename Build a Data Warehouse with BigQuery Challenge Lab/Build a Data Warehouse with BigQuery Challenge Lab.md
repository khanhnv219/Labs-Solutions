# Build a Data Warehouse with BigQuery: Challenge Lab || [GSP340](https://www.skills.google/course_templates/624/labs/597938) ||

Updated 2026-12-12 (`fix1-2026-12-12`) against the current lab guide
(manual last updated July 29, 2026): 4 tasks — (1) create dataset `covid`
+ date-partitioned table `oxford_policy_tracker` with a partition expiry,
excluding GBR/BRA/CAN/USA, (2) populate the mobility record in the
pre-created `covid_data.consolidate_covid_tracker_data`, (3) query
countries missing population / country_area data in
`covid_data.oxford_policy_tracker_worldwide`, (4) create
`covid_data.pop_data_2019` as a copy of the ECDC
`covid_19_geographic_distribution_worldwide` table.

The old solution in this folder was outdated: wrong partition expiry
(1445 days), created unrelated `country_area_data` / `mobility_data`
tables, and deleted rows from a non-existent
`oxford_policy_tracker_by_countries` table instead of doing Tasks 2–4.

Values that only appear after **Start Lab** are asked by the script with
`read -p` at runtime (Enter accepts the auto-detected/default value) —
nothing to edit before running:

- **Project ID** — auto-detected from `gcloud config`.
- **Partition expiration days (Task 1)** — default `1080`; **check the
  number in your own Task 1 text** and type it if it differs (lab
  variants use different values). This is the one value that could not
  be verified without starting the lab.
- Dataset/table names default to `covid` / `oxford_policy_tracker` /
  `covid_data` / `consolidate_covid_tracker_data` /
  `oxford_policy_tracker_worldwide` / `pop_data_2019`; the script
  validates the pre-created tables against the actual table list and
  asks for the exact name if one is missing.

### Run in Cloud Shell

```bash
curl -fsSL -o gsp340.sh "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Build%20a%20Data%20Warehouse%20with%20BigQuery%20Challenge%20Lab/gsp340.sh?v=$(date +%s)"
grep -n "fix1-2026" gsp340.sh
chmod +x gsp340.sh
./gsp340.sh
```

> GitHub raw can serve a cached copy for a few minutes after a push.
> If `grep` does not show `fix1-2026-12-12`, wait or download from the
> commit-specific URL given when the update was reported.

### Flow — runs straight through, no pauses

The script runs Tasks 1–4 in one go with **no pauses** (rule of
12 Dec 2026). No pause is justified here: no later step deletes or
changes a resource an earlier check depends on (Task 3 only runs a
query, Task 4 creates a new table), and there is no mandatory
Console-only step. Click **Check my progress** for all 4 tasks after
the script finishes — check Task 1 promptly, because its partitions
carry an expiration.

- **API check:** `bigquery.googleapis.com` is checked first; enabling
  is warn-and-continue because Qwiklabs student accounts usually lack
  `serviceusage.services.enable` and the API is pre-enabled.
- **Provisioning wait:** polls for the pre-created `covid_data` dataset
  for up to 5 minutes with progress echoes (the lab warns resources
  may still be provisioning), then validates the Task 2/3 table names
  against the real table list.
- **Task 1:** `CREATE SCHEMA covid` (location US) +
  `CREATE OR REPLACE TABLE covid.oxford_policy_tracker PARTITION BY date
  OPTIONS(partition_expiration_days=<your value>)` as
  `SELECT * FROM bigquery-public-data.covid19_govt_response.oxford_policy_tracker
  WHERE alpha_3_code NOT IN ('GBR','BRA','CAN','USA')` — schema comes
  from the source table. Verifies row count and that 0 excluded-country
  rows remain.
- **Task 2:** inspects the real schema of
  `consolidate_covid_tracker_data` first, then builds the `UPDATE`
  from what it finds: if `mobility` is a STRUCT, it sets it with the
  actual subfield names (mapped positionally to retail / grocery /
  parks / transit / workplaces / residential averages); if the table
  uses flat mobility columns instead, it sets those. Averages come
  from `bigquery-public-data.covid19_google_mobility.mobility_report`
  grouped by `country_region, date`, joined on country name + date
  (lab Tip 5). Verifies how many rows have mobility populated.
- **Task 3:** runs the missing-data query so it lands in BigQuery job
  history: countries with `population IS NULL` `UNION ALL` countries
  with `country_area IS NULL`, `ORDER BY country_name` — `UNION ALL`
  (lab Tip 6) so a country missing both appears twice. The country
  column name is detected from the table schema.
- **Task 4:** `CREATE OR REPLACE TABLE covid_data.pop_data_2019 AS
  SELECT * FROM bigquery-public-data.covid19_ecdc.covid_19_geographic_distribution_worldwide`
  (same schema + data as the source). Verifies source vs copy row
  counts match.

### Manual steps

None required — everything is done by the script. After it finishes,
click **Check my progress** on Tasks 1, 2, 3 and 4 in the lab page.

If the Task 3 check does not pass from the script's query job, re-run
the same query once in the BigQuery Console query editor (the script
prints the exact SQL via its task output / this guide) and check
again — some checkers inspect Console query history.

### Notes

- Script is re-runnable: `CREATE OR REPLACE` + `UPDATE` make every
  task idempotent; re-run it if a check fails, then check again.
- Task 1 partitions expire `partition_expiration_days` after each
  partition's date, and the source data is from 2020–2022 — do not
  leave the lab sitting for a long time before checking Task 1.
- If Task 2 reports an unexpected schema, the script stops and prints
  the actual column list — report that output instead of guessing.
