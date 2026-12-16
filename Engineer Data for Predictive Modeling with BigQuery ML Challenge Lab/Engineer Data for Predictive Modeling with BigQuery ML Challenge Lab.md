# GSP327 Guide — Engineer Data for Predictive Modeling with BigQuery ML (fix3-2026-12-15)

Repo path: `Engineer Data for Predictive Modeling with BigQuery ML Challenge Lab/gsp327.sh`

Run in Cloud Shell inside the lab session: `bash gsp327.sh`
First output line must read `=== gsp327 fix3-2026-12-15 ===` — if it shows
fix1, you have a stale copy; re-fetch before running.

## What the script does
- Task 1: builds the cleaned training table from `taxirides.historical_taxi_rides_raw`
  (RAND() < 0.001 sample, your panel thresholds, NYC lat/lon bounds).
- Task 2: trains `linear_reg` with the lab TRANSFORM (euclidean distance,
  dayofweek, hourofday), then verifies ML.EVALUATE RMSE ≤ 10.
- Task 3: batch-predicts `report_prediction_data` into
  `2015_fare_amount_predictions` and verifies row count + predicted column.
- Prints "Task N done - click Check my progress" after each task; click the
  lab's Check buttons as they appear (no pause points inside the script —
  it runs straight through; re-runs resume and skip finished tasks).

## Prompts (copy exactly from YOUR task text — values are randomised per instance)
Only asked when not auto-detected from a previous run; no defaults:
1. Cleaned training table name — Task 1 "make a copy to ___ in the same dataset".
2. Target column name — Task 1 "Make sure your target column is called ___".
3. Model name — Task 2 "Call the model ___".
4. Only if Task 1 must (re)build: trip_distance > ___, fare_amount ≥ $___,
   passenger_count > ___ (plain numbers from the Task 1 bullets).
Fixed values (dataset `taxirides`, raw/prediction table names, bounds) are
hardcoded — never prompted. Any prompt value can be preset via env, e.g.
`TABLE_NAME=... TARGET_COL=... MODEL_NAME=... bash gsp327.sh` (presets are
validated; an invalid preset stops the script with a clear message).

## Timing
- Raw data may take 1–3 min to populate (script polls up to 180s, prints
  elapsed; a real BigQuery error stops it immediately with the error shown).
- Task 1 query: ~1 min. Task 2 training: a few minutes (synchronous).
  Task 3: ~1 min. Total typically 5–10 min plus data-population wait.

## If it stops
- The script prints the real BigQuery error before stopping — read that
  first. Fix the panel value / wait for data, then re-run the same command:
  finished tasks are detected (schema + rows for Task 1, RMSE ≤ 10 for
  Task 2, row-count match for Task 3) and skipped, never redone.
- "RMSE above 10" warning: re-run for a fresh random sample; if it persists,
  drop the training table in the console and re-run so Task 1 rebuilds.

## Run commands (pin after push)

Fetch by exact commit and grep the marker before running. `83229c4d933af8026964c7c6d8c211715d0aedc8`
is replaced with the script commit SHA at push time (script commit first, then
this guide is pinned and pushed):

```bash
curl -sL "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/83229c4d933af8026964c7c6d8c211715d0aedc8/Engineer%20Data%20for%20Predictive%20Modeling%20with%20BigQuery%20ML%20Challenge%20Lab/gsp327.sh" -o "gsp327.sh"
grep -n "fix3-2026-12-15" "gsp327.sh"
bash "gsp327.sh"
```

If the startup banner does not show `fix3-2026-12-15`, you fetched a stale copy — stop and re-fetch.

## fix3-2026-12-15 changes

- `prompt_name` now normalises copied BigQuery names instead of rejecting
  them: backticks, whitespace and any dataset/project prefix
  (`taxirides.<table>`, `project.dataset.<table>`) are stripped to the bare
  name, with a log line showing the normalisation. Preset env values are
  normalised the same way. Lesson from the live GSP374 run earlier today,
  where the natural copy-paste `soccer.GetShotDistanceToGoal145` was
  rejected. Mock-tested 6/6 cases (qualified, backticked, project-qualified,
  bare, preset, invalid-then-retry); not yet run live on GCP.
