# GSP340 — Build a Data Warehouse with BigQuery: Challenge Lab

Solution script: `gsp340.sh` (marker `fix2-2026-12-12`, commit `055fde3c`).
The script runs straight through all four tasks with no pause between tasks.
The only value it prompts for is the partition expiration days from the
Task 1 text of your own lab instance. Fixed lab values (dataset and table
names, public datasets) are used directly, and the project ID is
auto-detected from the Cloud Shell gcloud configuration.

## Run the script

Run in Cloud Shell after starting the lab:

```bash
curl -fsSL -o gsp340.sh "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/055fde3c942db79051151c1d711c6d91ba17aeb7/Build%20a%20Data%20Warehouse%20with%20BigQuery%20Challenge%20Lab/gsp340.sh"
grep -n "fix2-2026-12-12" gsp340.sh
chmod +x gsp340.sh
./gsp340.sh
```

The grep must print the `fix2-2026-12-12` marker before you run the script.
When prompted, enter the partition expiration days from your Task 1 text
(for the 12 Dec 2026 instance this was 2175). After the script finishes,
click **Check my progress** for each task. Check Task 1 early, because its
partition carries an expiry.

## Task 1 — Partitioned Oxford policy tracker table

- Create dataset `covid`.
- Create table `oxford_policy_tracker`, partitioned by `date`, using the
  schema of `bigquery-public-data.covid19_govt_response.oxford_policy_tracker`.
- Load data from the same public table, excluding country codes GBR, BRA,
  CAN and USA.
- Set `partition_expiration_days=<days>` in the table OPTIONS, using the
  number of days given in your Task 1 text. Use exactly
  `partition_expiration_days`; `expiration_timestamp` or a dataset-level
  default table expiration does not satisfy the checker.

## Task 2 — Country area data

- Create table `country_area_data` in dataset `covid_data`, initially with
  the schema of `country_names_area` from the Census Bureau International
  public dataset:
  `bigquery-public-data.census_bureau_international.country_names_area`.
- Add the country area data from that public table into
  `covid_data.country_area_data`.
- Verify the row count of `country_area_data` matches the source table.

## Task 3 — Mobility record data

- Create table `mobility_data` in dataset `covid_data`, initially with the
  schema of `mobility_report` from the Google COVID-19 Mobility public
  dataset: `bigquery-public-data.covid19_google_mobility.mobility_report`.
- Add the mobility record data from that public table into
  `covid_data.mobility_data`.
- Verify the row count of `mobility_data` matches the source table.

## Task 4 — Delete null population and country area rows

Run against `covid_data.oxford_policy_tracker_by_countries`:

```sql
DELETE FROM covid_data.oxford_policy_tracker_by_countries
WHERE population IS NULL;

DELETE FROM covid_data.oxford_policy_tracker_by_countries
WHERE country_area IS NULL;
```

Verify afterwards that the counts of rows with null `population` and null
`country_area` are both 0.

## Dynamic variants — read this before reusing the solution

GSP340 is a **dynamic task**: parts of the lab are randomised per
instance, and different lab versions carry different task sets. When a new
variant appears, add support for it alongside the existing version — never
replace or delete the description of an older variant, because a later
instance may serve that older variant again.

Known variations:

- **Partition expiration days (Task 1)** are randomised per instance.
  Values seen so far: 90, 360, 720, 1080 and 2175. Always copy the number
  from the Task 1 text of the instance you are running; never hardcode a
  value from a previous instance.
- **Current task-set variant** (the one this guide and `gsp340.sh` fix2
  implement): Task 2 copies Census `country_names_area` into
  `covid_data.country_area_data`; Task 3 copies COVID-19 Mobility
  `mobility_report` into `covid_data.mobility_data`; Task 4 deletes null
  `population` / `country_area` rows from
  `covid_data.oxford_policy_tracker_by_countries`.
- **Older, different task-set variant** (recorded so it is recognised if
  it reappears): Task 2 updated a `consolidate_covid_tracker_data` table
  with mobility data, Task 3 ran a missing-data query, and Task 4 copied a
  `pop_data_2019` table. This variant does not match the current lab text;
  it is kept documented here as a known alternate version. If your lab
  text shows those table names, the fix2 script will not match your
  instance — add a branch for that variant instead of overwriting this one.

## Notes

- `RequestsDependencyWarning` messages from the `bq` CLI (urllib3 /
  charset_normalizer version mismatch) are harmless Cloud Shell warnings.
  They do not fail queries or affect checking; only a BigQuery `ERROR`
  result matters.
- The pre-created `covid_data` resources may still be provisioning when
  the lab starts. If they are not visible yet, wait a short time and
  reload; the script also waits for the Task 4 table to exist.
- Check Task 1 soon after the script finishes because its partition has
  an expiry.
