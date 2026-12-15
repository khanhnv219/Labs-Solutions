# Create and Manage Bigtable Instances: Challenge Lab || GSP380

Course: https://www.skills.google/course_templates/650 (skill badge; challenge lab = GSP380)
Lab: https://www.skills.google/focuses/92500

Script marker: `fix6-2026-12-14` — always grep for it before running.

## Run in Cloud Shell

```bash
curl -LO https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/e94c8a68c1e5ebe2c7b4dc1c3e619749d3e5b237/Create%20and%20Manage%20Bigtable%20Instances%20Challenge%20Lab/gsp380.sh
grep -n "fix6-2026-12-14" gsp380.sh
chmod +x gsp380.sh
./gsp380.sh
```

Script commit: `e94c8a68c1e5ebe2c7b4dc1c3e619749d3e5b237` (commit-pinned URL above; verified raw contains marker `fix6-2026-12-14`).
- fix6 (audit 14/12, after the live pass): `job_state` now aggregates every job with the same name by priority (any active job wins, then DONE, then failures) instead of trusting `jobs list` order -- reruns can leave an old DONE job beside a newer RUNNING import, and reading the old one would skip the wait and verify partial data. `poll_table` prints elapsed/timeout progress (the 900s restore poll was silent, which looked like a hang twice on 14/12). Mock tests: 8 job-state cases + poll progress, all pass.
- fix5 (live failure 14/12): the Task 2 checkpoint requires the staging bucket `gs://<PROJECT_ID>` to be **multi-regional**; fix4 created it regional in the lab region and the checkpoint scored 10/20 with "Please create the multi-regional cloud storage bucket". The script now creates the bucket with `--location=US`, reads back location + locationType, and if a regional bucket with that name already exists it deletes it (Dataflow temp files only) and recreates it multi-regional before launching Dataflow -- this also applies on resume runs, because the checker inspects the bucket itself.
- fix4 (live failure 14/12): `dataflow jobs list --format='value(state)'` returns human states (`Done`, `Running`) while the script compared against `JOB_STATE_DONE`, so the poll loop printed `job import-sessions state: Done` forever on a finished job. Script now normalizes every state (trim, uppercase, strip `JOB_STATE_` prefix) before comparing, exits the poll on the first terminal state, and prints elapsed time in each poll line; Bigtable READY polls are normalized the same way.

fix2 (live failure 14/12/2026): the installed gcloud spells the tables-list flag `--instances`, not `--instance`. The script now detects the `--instance`/`--instances` spelling per subcommand from `--help`, and a tables-list CLI argument error prints the real stderr, flips the flag spelling immediately, and falls back to per-table `tables describe` instead of polling 300s.

## Panel values to copy (script prompts, validated)

- **Zone (Task 1 table)** — script auto-detects and prints it; press Enter only if it matches the panel Zone, otherwise type the panel Zone. Region is derived from the zone and printed — check it against the panel Region.
- **Zone for cluster c2 (Task 3)** — lab says "Select any available zone". Script auto-picks another UP zone in the same region; press Enter to accept or type a different available zone.
- Project ID is auto-detected from `gcloud config` and printed (prompt only if detection fails).

## What the script does

| Task | Script action |
|---|---|
| 1 | Instance `ecommerce-recommendations`, Edition **Enterprise** (never Enterprise Plus), SSD, cluster `ecommerce-recommendations-c1`, autoscaling 1–5 nodes @ 60% CPU. Polls instance/cluster READY (600s, diagnostics on timeout), reads back autoscaling. |
| 2 | Tables `SessionHistory` (Engagements, Sales) and `PersonalizedProducts` (Recommendations); staging bucket `gs://<PROJECT_ID>` (**multi-regional US**, checker requirement; a regional bucket with that name is deleted and recreated); Dataflow jobs `import-sessions` + `import-recommendations` from `gs://spls/gsp380/retail-engagements-sales-00000-of-00001` and `gs://spls/gsp380/retail-recommendations-00000-of-00001`. Polls both jobs to DONE (1500s each), prints cbt row counts. |
| 3 | Replication cluster `ecommerce-recommendations-c2` in the chosen second zone, autoscaling matched to c1 (1–5 @ 60). Runs while Dataflow imports are in flight. |
| 4 | Backup `PersonalizedProducts_7` (retention 7d) on c1, polls READY, restores to table `PersonalizedProducts_7_restored`, polls until the table exists. |
| 5 | Deletes the backup, all tables, then the instance; polls until the instance is gone. |

- **Single pause:** before Task 5 only. Click *Check my progress* for Tasks 1, 2 (two checks), 3, 4 and answer the two Task 2 questions; type `Y` only at 80/100. Task 5 deletes everything Tasks 1–4 check.
- **Resume-safe:** rerun skips existing instance/clusters/tables/DONE jobs/backup/restored table and continues at the first unfinished step.
- **APIs:** check-first; a permission error on enable is a warning, not a stop. Dataflow API is restarted once only if a job launch fails (per lab note), then the launch is retried.
- **CLI variance:** script checks each `gcloud bigtable/dataflow` subcommand and the `--edition` flag at run time and prints the route used, with a Bigtable Admin REST fallback (`https://bigtableadmin.googleapis.com/v2/projects/<PROJECT>/instances`, `edition=ENTERPRISE`) if the CLI lacks it.

## Task 2 questions (verified live 14/12/2026 — lab passed with these answers)

- Q1 (user engagements): `red_shoes`
- Q2 (product recommendations): `green_jacket` and `green_hat`

Verify with cbt after the imports finish, e.g.
`cbt -instance=ecommerce-recommendations read SessionHistory count=10` and
`cbt -instance=ecommerce-recommendations lookup PersonalizedProducts <user-row-key>`.

## Known variants / history

- Source files moved: old script used `gs://cloud-training/OCBL377/retail-...`; current lab (manual updated 2026-10-27) uses `gs://spls/gsp380/retail-...`. Script uses the `spls/gsp380` paths and runtime-checks readability.
- Old script deleted the instance after a fixed `sleep 300` with no checkpoint; fix1 polls real states and pauses before any delete.

## Unverified (only the live lab session can confirm)

- Exact Task 2 question wording (official page crawl omits the question text; the two answers above were accepted in the live lab on 14/12/2026).
- Whether the lab panel Zone equals the Cloud Shell default zone in your instance (script prints the detected zone for comparison).
- `gcloud` field paths used for autoscaling read-back on your SDK version (script falls back to an idempotent update if read-back is empty).
- Dataflow job-name reuse after a FAILED job of the same name (script relaunches with the lab-required name; if the launch is rejected for a name conflict, check Dataflow > Jobs and rerun).
