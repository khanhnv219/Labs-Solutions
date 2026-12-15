# Create and Manage Cloud Spanner Instances: Challenge Lab || [GSP381](https://www.skills.google/focuses/54357?parent=catalog) ||

Course: [Create and Manage Cloud Spanner Instances (course 643)](https://www.skills.google/course_templates/643) — this guide covers only its challenge lab GSP381.

Script marker: `fix2-2026-12-14` (updated 2026-12-14 against the current lab text at focuses/54357). fix2 runtime-detects the `--instance`/`--instances` flag spelling from `gcloud spanner databases describe --help` (plural checked first), treats ALREADY_EXISTS on instance/database create and DDL as a resume success, falls back to `--processing-units=1000` when `--nodes` is absent, and the REST helper tolerates HTTP 409.

## Run the following commands in Cloud Shell

Copy the **Region** value from the Task 1 table in your lab first (for example `us-east1` — your instance may show a different region). Project ID is auto-detected by the script; you do not need to export it.

```
export REGION=us-east1
```

Replace `us-east1` above with the Region shown in your Task 1 table. If you skip this, the script prompts you to copy that Region value (no default) and validates it against `gcloud spanner instance-configs`.

```
curl -LO https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/bd0de4fc329bc9c39cd7c757180df88a0f49fa95/Create%20and%20Manage%20Cloud%20Spanner%20Instances%20Challenge%20Lab/gsp381.sh
grep -n "fix2-2026-12-14" gsp381.sh
chmod +x gsp381.sh
./gsp381.sh
```

The `grep` must print the marker line (`MARKER="fix2-2026-12-14"`). If it prints nothing, you downloaded a stale copy — re-run the `curl` command above (it is pinned to commit `bd0de4fc329bc9c39cd7c757180df88a0f49fa95`, so it cannot serve a cached older script).

## What the script does (task → route)

| Task | Route in script |
| --- | --- |
| 1. Create instance `banking-ops-instance` (1 node) | Lists instances first and reuses the instance if it already exists; otherwise creates `regional-$REGION`, 1 node. Polls instance state to `READY` (max 900s, progress every 15s, diagnostics on timeout). |
| 2. Create database `banking-ops-db` | Lists databases first and reuses if present; otherwise creates. Polls database state to `READY`/`READY_OPTIMIZING` (max 600s). |
| 3. Create tables Portfolio, Category, Product, Customer | Checks `INFORMATION_SCHEMA.TABLES` per table and only creates missing tables with the exact lab DDL. |
| 4. Load Portfolio (3), Category (4), Product (9) | `INSERT OR UPDATE` with the exact lab rows — idempotent on rerun. Prints counts (expect 3/4/9). |
| 5. Load Customer (500 rows) | Downloads the official lab file `gs://spls/gsp381/Customer_List_500.csv` (HTTPS fallback `https://storage.googleapis.com/spls/gsp381/Customer_List_500.csv`), validates exactly 500 rows × 3 fields with unique 36-char IDs, then loads 5 batches of 100 via `INSERT OR UPDATE`. The lab text explicitly allows simple insert statements instead of Dataflow, so no Dataflow job, bucket, or `manifest.json` is needed. Skips the load if Customer already has ≥500 rows. |
| 6. Add `MarketingBudget INT64` to Category | Checks `INFORMATION_SCHEMA.COLUMNS` first; only runs `ALTER TABLE Category ADD COLUMN MarketingBudget INT64` if missing. |

Script rules: fixed lab names/SQL are hardcoded; Project ID is auto-detected from `gcloud config` and printed (prompted only if detection fails); the only prompted value is Region when it cannot be auto-detected from `gcloud config compute/region` or an existing instance; APIs (`spanner.googleapis.com`, `storage.googleapis.com`) are check-first with warn-and-continue; every `gcloud spanner` subcommand is existence-checked via `--help` and a REST fallback (`https://spanner.googleapis.com/v1`, `:updateDatabaseDdl`, `:commit` mutations, `:executeSql`) is printed and used if a subcommand is missing. The script runs straight through with **no pauses** (no step deletes or replaces a resource an earlier check needs, and there is no manual Console step). Reruns are resume-safe: finished tasks are detected and skipped.

## After the script finishes

The script prints a final verification (instance/database state, counts 3/4/9/500, `MarketingBudget` present). Then click **Check my progress** for Tasks 1–6 in the lab.

## Troubleshooting

- **Region prompt / "Instance config regional-… not found"**: copy Region exactly from the Task 1 table (not the Cloud Shell region) and rerun; the script lists valid instance configs before stopping.
- **Instance/database poll timeout**: the script prints `describe` + `list` diagnostics automatically. Spanner provisioning can take minutes; if the state is still `CREATING`, wait and rerun the script — it resumes and re-polls instead of recreating.
- **API enable warning**: student accounts often cannot enable APIs. The script warns and continues; it only stops later if a Spanner call actually fails, with the API error printed.
- **Customer count not 500**: rerun the script. Batches use `INSERT OR UPDATE`, so already-loaded rows are not duplicated; the workdir path is printed for inspection.
- **Existing instance with wrong region**: the script stops with the actual config printed. Delete that instance in the Console (Spanner → instance → Delete), then rerun with the lab Region.
- **Dataflow alternative (not used by this script)**: the lab also accepts a Dataflow `GCS_Text_to_Cloud_Spanner` load with a `manifest.json` (Customer/CustomerId/Name/Location, all STRING) after resetting the Dataflow API (`gcloud services disable dataflow.googleapis.com --force` then `enable`). The script's DML route avoids the Dataflow API reset, bucket staging, and job polling entirely.

## Known variants / unverified

- **Region is instance-specific**: the official lab page renders Region from the lab instance (`{{{project_0.default_region}}}`); a mirrored instance showed `us-east1`. Always copy your own Task 1 Region — the script validates it at runtime.
- **Task 5 checker internals unverified**: the lab text says any method is acceptable and insert statements may be used, but whether the checker inspects anything beyond the Customer table contents (e.g. a Dataflow job) could not be verified from the lab text. The script verifies the observable end state (500 rows) that the lab text requires.
- **Spanner state strings and `execute-sql` DML behaviour** depend on the lab session's gcloud version; the script existence-checks subcommands, polls `READY`/`READY_OPTIMIZING`, and verifies row counts after every load, with a REST `:commit`/`:executeSql` fallback route printed if the CLI route is unavailable.
- **Instance description** is not specified in the lab table (only Name, Region, 1 node); the script uses description `Banking Operations` and assumes the checker does not grade it.
- **Category.PortfolioInfo** is left NULL for the 4 loaded rows because the lab dataset for Category provides only 3 values per row.
- **Official CSV vs repo copy**: the script downloads `gs://spls/gsp381/Customer_List_500.csv` at runtime and validates it (500 rows, 3 fields, unique 36-char IDs), so it does not rely on the `Customer_List_500.csv` copy stored in this repo folder.

### Congratulations 🎉 for completing the Challenge Lab !
