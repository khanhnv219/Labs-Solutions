# GSP374 Perform Predictive Data Analysis in BigQuery: Challenge Lab

- Marker: `gsp374 fix1-2026-12-14`
- Course: 656 (Perform Predictive Data Analysis in BigQuery skill badge, 7 credits per inventory — re-verify credits on the lab page before Start)
- Script: `gsp374.sh`
- Lab page: https://www.skills.google/focuses/37320?parent=catalog

## Run commands

Run in Cloud Shell inside the lab session. Fetch by exact commit and grep the marker before running:

```bash
curl -sL "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/a5fbabc1b2149fc06de67cd5362feb334edef579/Perform%20Predictive%20Data%20Analysis%20in%20BigQuery%20Challenge%20Lab/gsp374.sh" -o gsp374.sh
grep -n "gsp374 fix1-2026-12-14" gsp374.sh
bash gsp374.sh
```

## Panel values to copy (script prompts, no defaults)

The lab randomises these per instance. The script runtime-detects the names when a previous run already created them (loaded `events<NNN>`/`tags2name<NNN>` tables, routines in `INFORMATION_SCHEMA.ROUTINES`, model in `INFORMATION_SCHEMA.MODELS`); otherwise it prompts. Any value can be preset via env, e.g. `EVENT_TABLE=events545 X_AXIS=105 bash gsp374.sh`.

| Prompt | Where to copy from |
|---|---|
| `EVENT_TABLE` | Task 1, Table name for `events.json` (e.g. `events545`) |
| `TAGS_TABLE` | Task 1, Table name for `tags2name.csv` (e.g. `tags2name545`) |
| `FUNC_DIST` | Task 4 distance code block, function name (e.g. `GetShotDistanceToGoal545`) |
| `FUNC_ANGLE` | Task 4 angle code block, function name (e.g. `GetShotAngleToGoal545`) |
| `MODEL` | Task 4 model step (e.g. `xg_logistic_reg_model_545`) |
| `X_AXIS` / `Y_AXIS` | Task 4 code blocks, field dimensions (e.g. `105` / `68`) |
| `X_GOAL_MOUTH` / `Y_GOAL_MOUTH` | Task 4 distance code block goal-mouth values (e.g. `100` / `50`) |
| `Y_HALF` | Task 4 angle code block, Y-axis half value (e.g. `34`) |

Project ID is auto-detected from `gcloud config` and printed; the script only prompts if detection fails.

## What the script does (task mapping)

| Script step | Resource | Notes |
|---|---|---|
| Setup | Project, BigQuery API, `soccer` dataset | API check-first, warn-and-continue on enable failure. Lists existing `soccer` tables before relying on any name. |
| Task 1 | `competitions`, `matches`, `teams`, `players`, `$EVENT_TABLE`, `$TAGS_TABLE` | `bq load --replace --autodetect` from `gs://spls/bq-soccer-analytics/` (JSONL; CSV for tags). Tables already holding rows are skipped. Verify: row count > 0 per table. Check: *Check tables are created*. |
| Task 2 | Penalty kick success rate query | Canonical form: `(Players.firstName \|\| ' ' \|\| Players.lastName) AS playerName`, tag 101 goals, `HAVING numPKAtt >= 5`, order by success rate. Dry-run first. Check: *Check penalty kick success rate*. |
| Task 3 | Shot distance analysis query | `isGoal` from tag 101, distance to goal-mouth midpoint with your `X_AXIS`/`Y_AXIS`, shots only (incl. penalties), `shotDistance < 50`, aggregates by `ROUND(shotDistance, 0)`. Dry-run first. Check: *Analyze shot distance*. |
| Task 4a | `soccer.$FUNC_DIST`, `soccer.$FUNC_ANGLE` | `CREATE OR REPLACE FUNCTION` in the exact form of the lab code blocks. Verify: `INFORMATION_SCHEMA.ROUTINES` + test call `(90, 50)`. Checks: *Calculate shot distance*, *Calculate shot angle*. |
| Task 4b | `soccer.$MODEL` | `CREATE OR REPLACE MODEL ... LOGISTIC_REG`, label `isGoal`, features shotType/shotDistance/shotAngle, World Cup filtered out, shots incl. penalties, angle `IS NOT NULL`. Bounded poll (30×10s) on `INFORMATION_SCHEMA.MODELS`, then prints `ML.EVALUATE`. Check: *Create BigQuery logistic regression model*. |
| Task 5 | `ML.PREDICT` on World Cup shots | All World Cup shots **including penalties** (current lab text), ordered by `predictedGoalProb`. Verify: prediction row count > 0. A second goals-only query (most impressive goals) runs as an extra. Check: *Make predictions from the model*. |

Every query is printed and dry-run (`bq query --dry_run`) before execution; a dry-run failure stops the script with the SQL and error visible. Re-runs resume: loaded tables, existing functions and an existing model are reused, never rebuilt.

## Pauses / manual steps

- No pauses. The script runs straight through Tasks 1–5.
- Manual, not scripted: after Task 4 the lab text asks you to open the model and view the **EVALUATION** tab (Log loss / ROC AUC). The script prints the same metrics via `ML.EVALUATE`; open the tab yourself if you want the console view.
- Click **Check my progress** per task in the lab panel after the script prints each "Task N done" line.

## Known variants

- Name suffixes are per-instance (seen: `events545`, `GetShotDistanceToGoal545`, `xg_logistic_reg_model_545`; also `…238` in older instances). The script detects or prompts — record your instance's suffix and field dimensions here if they differ.
- Field dimensions / goal-mouth values vary per instance (e.g. `105x68` vs other averages). Always copy from your Task 4 code blocks; do not reuse another instance's numbers.
- Task 5 wording: current lab text includes penalties in the prediction set; older solutions excluded them. The script follows the current text and adds a goals-only query as an extra.

## Unverified (not testable outside a live lab session)

- Checker internals for the query-only tasks (Tasks 2, 3, 5): the script follows the lab's canonical query forms (tag 101, `numPKAtt >= 5`, `shotDistance < 50`, `ROUND(shotDistance, 0)` aggregates) but whether the checker inspects query history or recomputes results is not public.
- Exact per-instance names/dimensions in your session (public lab page renders them as placeholders) — the prompts exist for this reason.
- `bq load --autodetect` CSV header handling for `tags2name.csv` in the live CLI version; the script verifies row counts after load, so a bad load stops loudly instead of passing silently.
- Credits (7) from the 14/12 inventory; confirm on the lab page.
