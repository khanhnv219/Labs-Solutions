# GSP374 — Perform Predictive Data Analysis in BigQuery: Challenge Lab

Script: `gsp374.sh` — marker `gsp374 fix3-2026-12-15`
Repo path: `Perform Predictive Data Analysis in BigQuery Challenge Lab/gsp374.sh`

Run in Cloud Shell inside the lab session: `bash gsp374.sh`
Before running, grep the fetched file for `fix3-2026-12-15` so a stale
cached copy never runs; the first banner line prints the same marker.

## Prompts (copy exact values from your task text; no defaults)

Project ID is auto-detected and printed (prompted only if detection fails).
Then, in order:

| Prompt | Where to copy from | Example |
|---|---|---|
| Events table name | Task 1, table name for `events.json` | `events545` |
| Tags table name | Task 1, table name for `tags2name.csv` | `tags2name545` |
| Shot-distance function name | Task 4 | `GetShotDistanceToGoal545` |
| Shot-angle function name | Task 4 | `GetShotAngleToGoal545` |
| Model name | Task 4 | `xg_logistic_reg_model_545` |
| Field X-axis length | Task 4 code block | `105` |
| Field Y-axis length | Task 4 code block | `68` |
| X goal-mouth | Task 4 code block | `100` |
| Y goal-mouth | Task 4 code block | `50` |
| Y-axis half | Task 4 angle code block | `34` |

On a rerun, table/function/model names are detected from the dataset and
not re-prompted; the five numbers are always prompted. Any value can be
preset via env, e.g. `EVENT_TABLE=events545 X_AXIS=105 bash gsp374.sh`
(invalid presets are rejected and re-prompted).

## Flow / pause points

The script runs straight through with no internal pauses. Click
**Check my progress** in the lab panel after each task banner:

1. Task 1 — tables created (6 loads, each verified by row count + schema)
2. Task 2 — penalty kick success rate
3. Task 3 — shot distance analysis
4. Task 4 — shot distance function (test call printed)
5. Task 4 — shot angle function (test call printed)
6. Task 4 — logistic regression model (also open the model's EVALUATION
   tab for Log loss / ROC AUC, as the lab asks)
7. Task 5 — World Cup predictions (+ goals-only extra query)

Every query is printed, dry-run first, then executed; a BigQuery job that
ends DONE with an error stops the script with the real error printed.

## Duration

Roughly 5–10 minutes: six table loads (events.json is the large one),
about ten queries, and BQML logistic training (typically 1–3 minutes).

## Resume

Safe to re-run after any stop: tables that already hold rows are not
reloaded, an existing model is not retrained, and the two UDFs are
re-applied with the current panel constants. If you corrected constants
and want the model retrained, delete it first:
`bq rm --model -f soccer.<MODEL>`, then re-run.

## fix3-2026-12-15 changes

Prompt EOF now dies instead of looping; preset env values are validated;
BigQuery errors are printed instead of swallowed; table/model listing is
parsed from JSON (fix1 read the Type column of the CSV listing, so resume
detection of the events/tags tables never matched); dataset creation is
ALREADY_EXISTS-safe with a US location read-back; routine/model existence
uses exact matches; the model visibility poll is 120s with diagnostics;
final verification is a hard gate.

## Run commands (pin after push)

Fetch by exact commit and grep the marker before running. `83229c4d933af8026964c7c6d8c211715d0aedc8`
is replaced with the script commit SHA at push time (script commit first, then
this guide is pinned and pushed):

```bash
curl -sL "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/83229c4d933af8026964c7c6d8c211715d0aedc8/Perform%20Predictive%20Data%20Analysis%20in%20BigQuery%20Challenge%20Lab/gsp374.sh" -o "gsp374.sh"
grep -n "fix3-2026-12-15" "gsp374.sh"
bash "gsp374.sh"
```

If the startup banner does not show `fix3-2026-12-15`, you fetched a stale copy — stop and re-fetch.

## fix3-2026-12-15 changes

- `prompt_name` now normalises copied BigQuery names instead of rejecting
  them: `soccer.GetShotDistanceToGoal145` (the natural copy-paste from lab
  text, rejected live today) becomes `GetShotDistanceToGoal145`, with a log
  line. Backticks and project prefixes are stripped the same way; preset
  env values too.
- The five Task 4 number prompts now say where each value sits in the code
  block (dimensions comment `104x71`, `(<X> - x)`, `(<Y> - y)`, the number
  before `+ (7.32/2)`) instead of giving variant-specific examples
  (105/68/100/50/34) that did not match this instance (104/71/90/60/35.5).
  Mock-tested 6/6 prompt cases; not yet run live on GCP.
