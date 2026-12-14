# GSP327 Engineer Data for Predictive Modeling with BigQuery ML: Challenge Lab

- Marker: `gsp327 fix1-2026-12-14`
- Course: 627 (Engineer Data for Predictive Modeling with BigQuery ML skill badge, 5 credits per inventory — re-verify credits on the lab page before Start)
- Script: `gsp327.sh`
- Lab page: https://www.skills.google/focuses/12379?parent=catalog

## Run commands

Run in Cloud Shell inside the lab session. Fetch by exact commit and grep the marker before running:

```bash
curl -sL "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/71f6cf52d0f07d10095d52b3830586a607436955/Engineer%20Data%20for%20Predictive%20Modeling%20with%20BigQuery%20ML%20Challenge%20Lab/gsp327.sh" -o gsp327.sh
grep -n "gsp327 fix1-2026-12-14" gsp327.sh
bash gsp327.sh
```

## Panel values to copy (script prompts, no defaults)

The lab randomises these per instance. The script runtime-detects them when a previous run already created them (the only non-source table in `taxirides`, the target column from that table's schema, the only model in `INFORMATION_SCHEMA.MODELS`); otherwise it prompts. Thresholds are only prompted when the cleaned table still has to be built. Any value can be preset via env, e.g. `TABLE_NAME=taxi_training_data TARGET_COL=total_fare bash gsp327.sh`.

| Prompt | Where to copy from |
|---|---|
| `TABLE_NAME` | Task 1: "Clean the data in `historical_taxi_rides_raw` and make a copy to ___ in the same dataset" |
| `TARGET_COL` | Task 1: "Make sure your target column is called ___" |
| `TRIP_DISTANCE_MIN` | Task 1: "Ensure `trip_distance` is greater than ___" |
| `FARE_AMOUNT_MIN` | Task 1: "Remove rows where `fare_amount` is very small (less than $___ for example)" |
| `PASSENGER_COUNT_MIN` | Task 1: "Ensure `passenger_count` is greater than ___" |
| `MODEL_NAME` | Task 2: "Call the model ___" |

Project ID is auto-detected from `gcloud config` and printed; the script only prompts if detection fails.

## What the script does (task mapping)

| Script step | Resource | Notes |
|---|---|---|
| Setup | Project, BigQuery API, `taxirides` tables | API check-first, warn-and-continue on enable failure. Lists `taxirides` tables, then bounded-polls (18×10s) until `historical_taxi_rides_raw` holds rows (lab note: data may take 1–3 minutes to populate) and verifies `report_prediction_data` exists. |
| Task 1 | `taxirides.$TABLE_NAME` | Canonical cleaning query: target `(tolls_amount + fare_amount) AS $TARGET_COL`, features renamed to the `report_prediction_data` shape (`pickuplon`, `pickuplat`, `dropofflon`, `dropofflat`, `passengers`), `RAND() < 0.001` sample, `trip_distance > $TRIP_DISTANCE_MIN`, `fare_amount >= $FARE_AMOUNT_MIN`, longitude −78…−70, latitude 37…45, `passenger_count > $PASSENGER_COUNT_MIN`. Dry-run first. Verify: row count > 0 (warns at ≥ 1M rows) and stored min/max bounds printed. Check: *Create a cleaned copy of the data*. |
| Task 2 | `taxirides.$MODEL_NAME` | `CREATE OR REPLACE MODEL ... TRANSFORM(* EXCEPT(pickup_datetime), ST_Distance(ST_GeogPoint(pickuplon, pickuplat), ST_GeogPoint(dropofflon, dropofflat)) AS euclidean, dayofweek, hourofday) OPTIONS(input_label_cols=['$TARGET_COL'], model_type='linear_reg')`. Bounded poll (30×10s) on `INFORMATION_SCHEMA.MODELS`; verify with `ML.EVALUATE` — RMSE must be ≤ 10. An existing model already at RMSE ≤ 10 is not retrained. Check: *Create BigQuery ML model with RMSE 10 or less*. |
| Task 3 | `taxirides.2015_fare_amount_predictions` | `CREATE OR REPLACE TABLE ... AS SELECT * FROM ML.PREDICT(MODEL taxirides.$MODEL_NAME, (SELECT * FROM taxirides.report_prediction_data))` (table name backtick-quoted, it starts with a digit). Verify: prediction row count equals `report_prediction_data` row count, sample rows printed. Check: *Perform batch predictions and store in a new table `2015_fare_amount_predictions`*. |

Every query is printed and dry-run (`bq query --dry_run`) before execution; a dry-run failure stops the script with the SQL and error visible. Re-runs resume: an existing cleaned table is kept, a passing model is not retrained, and an existing predictions table is kept.

## Pauses / manual steps

- No pauses. The script runs straight through Tasks 1–3.
- Click **Check my progress** per task in the lab panel after the script prints each "Task N done" line.
- If the script warns RMSE > 10: re-run it (fresh `RAND()` sample) — delete the model first if you want a guaranteed retrain (`bq rm -m taxirides.<MODEL_NAME>`), then re-check Task 2.

## Known variants

- Table/target/model names and the three thresholds are per-instance (canonical course values seen elsewhere: table `taxi_training_data`, model `fare_model`). Always copy from your task text; the script detects or prompts.
- The lat/lon bounds (−78…−70, 37…45) and the `RAND() < 0.001` sample are the canonical course values; if your task text states different bounds, edit the Task 1 query in the script before running and record the variant here.

## Unverified (not testable outside a live lab session)

- Exact per-instance names/thresholds in your session (public lab page renders them as placeholders) — the prompts exist for this reason.
- Whether the Task 1 checker enforces the "< 1 million rows" sample size strictly; the script warns at ≥ 1M rows but does not rebuild automatically.
- RMSE of the trained model in your session (depends on the random sample); the script evaluates and warns if > 10.
- Credits (5) from the 14/12 inventory; confirm on the lab page.
