# Streaming Analytics into BigQuery: Challenge Lab || [ARC106](https://www.skills.google/focuses/61948?parent=catalog) ||

Course: [Streaming Analytics into BigQuery](https://www.skills.google/course_templates/752)
(1 hour, Introductory, 1 credit). This folder scripts **only the
challenge lab** (ARC106), not the other required labs of the course.

Updated 2026-12-14 (`fix3-2026-12-15`) against the current lab guide

fix2 (B3 audit, GSP380 lessons): ALREADY_EXISTS on bucket/dataset/table/topic create is a resume success (REST HTTP 409 likewise) and a Dataflow launch that finds the job name already active resumes onto that job; the Dataflow region-flag spelling is detected from `--help` (plural first) with an immediate flip retry on "unrecognized arguments"; job-state reads fall back from jobs list to jobs describe and print real stderr; existing-job selection scans every job with the lab name and picks an active one; job states are normalised (trim/uppercase/strip JOB_STATE_) with STOPPED terminal; both polls print elapsed/timeout progress.
(manual last updated May 18, 2026): 5 tasks — (1) create a Cloud
Storage bucket named after the Project ID, (2) create a BigQuery
dataset in **US (multi-region)** and a table with one `STRING` column
`data`, (3) create a Pub/Sub topic with a default subscription,
(4) run a Dataflow job from the Custom Template
`gs://dataflow-templates-<region>/latest/PubSub_to_BigQuery` streaming
the topic into the table with the bucket as temp location,
(5) publish `{"data": "73.4 F"}` and validate rows in BigQuery.

The old script in this folder was unsafe to rerun: it launched **two**
Dataflow jobs (a flex-template job first, then the classic one under a
different name), polled `jobs list` with an unbounded `while true`
grep that could match any running job, queried BigQuery once
immediately after publishing (streaming rows are not instant), and
required editing `REGION/DATASET/TABLE/TOPIC/JOB` placeholders by hand.
`fix3-2026-12-15` replaces it.

## Panel values — copy these from your lab text

The script prompts for the instance-randomised values with `read -p`
(validated, no defaults) — nothing to edit before running:

| Value | Where it appears | Example shape |
|---|---|---|
| Region | "Create all resources in the ___ region" + Task 4 regional endpoint | `us-central1` |
| Dataset | Task 2.1 | `sensors_164` |
| Table | Task 2.2 | `temperature_646` |
| Topic | Task 3.1 | `sensors-temp-65367` |
| Dataflow job name | Task 4.1 | `dfjob-46321` |

Fixed by the lab text and hardcoded in the script: bucket name =
Project ID (auto-detected from `gcloud config`, printed), dataset
location `US`, column `data:STRING`, test message
`{"data": "73.4 F"}`. Region is auto-detected from
`gcloud config compute/region` when set; if the Dataflow template
bucket for that region does not exist, the script re-prompts the
region from your lab text. Preset any value to skip its prompt, e.g.
`REGION=us-central1 DATASET=... ./arc106.sh` (handy on reruns).

## Run in Cloud Shell

```bash
curl -fsSL -o arc106.sh "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/ac850fca473d5a66dbf0d4e42bdd11794153708e/Streaming%20Analytics%20into%20BigQuery%20Challenge%20Lab/arc106.sh"
grep -n "fix3-2026-12-15" arc106.sh
chmod +x arc106.sh
./arc106.sh
```

The URL is pinned to the script commit
`f666dd17cbd489d9bbe42e6a6a55b348791d210b`, so no cache-busting is
needed; the `grep` must show the `fix3-2026-12-15` marker before you
run anything. If it does not, stop and re-download — do not run a
stale copy.

## Flow — runs straight through, one conditional pause

The script runs Tasks 1–5 in one go. It pauses **only** if the table
already exists with a schema other than exactly `data:STRING`: then it
prints the actual schema and asks you to type `DELETE` before
deleting/recreating, because the delete is destructive and Task 2's
check depends on that table. In a fresh lab this never triggers.

- **API check:** `dataflow`, `pubsub`, `bigquery`, `storage` and
  `compute` APIs are checked first; enabling is warn-and-continue
  because student accounts usually lack `serviceusage.services.enable`
  and the lab pre-enables them.
- **Resume-safe:** an existing bucket/dataset/table (schema-validated)/
  topic/subscription and an already-active Dataflow job with the lab
  job name are detected and reused; rerunning after a stop costs
  nothing for finished tasks. A job found in a terminal state
  (FAILED/CANCELLED/…) is relaunched under the same lab name.
- **Dataflow template risk (runtime-verified):** the lab text names
  the classic template `latest/PubSub_to_BigQuery`. The script stats
  that object and `latest/flex/PubSub_to_BigQuery_Flex` in
  `gs://dataflow-templates-<region>` at runtime and prints the route
  it uses, falling back in order: classic template via
  `gcloud dataflow jobs run` → flex template via
  `gcloud dataflow flex-template run` (only if the classic object is
  gone) → Dataflow REST `templates:launch` (only if the gcloud
  dataflow CLI subcommands are missing). Parameters on every route:
  `inputTopic=projects/<project>/topics/<topic>`,
  `outputTableSpec=<project>:<dataset>.<table>`, temp/staging
  `gs://<project>/temp`. Pub/Sub and BigQuery creation likewise check
  the CLI first and print a REST route if one is used.
- **Readiness polls (bounded):** the job state is polled every 20s
  for up to 15 minutes until RUNNING; then the test message is
  published and BigQuery is polled with `SELECT COUNT(*)` every 15s
  for up to 10 minutes, republishing every 2 minutes if no row has
  landed (the lab text advises sending another message). On timeout
  or a terminal job state the script prints the job describe output,
  the last 20 job log lines, the topic's subscriptions and the table
  description.
- **The job is left RUNNING** at the end — Tasks 4 and 5 check it.
  Do not stop/drain it before clicking **Check my progress** for all
  5 tasks.

## Troubleshooting

- **Job stuck in PENDING/QUEUED:** Dataflow worker startup can take
  several minutes; the 15-minute poll covers normal cases. If it
  times out, read the printed log lines — `ZONE_RESOURCE_POOL_EXHAUSTED`
  in the lab region is a known transient; rerun the script (it resumes
  and re-polls the same job) rather than launching a second job.
- **Job RUNNING but no rows:** the script republishes automatically.
  If it still times out, check the printed subscriptions and logs;
  a common cause is a mistyped topic/table name at the prompt —
  compare against the "Values in use" block the script prints.
- **Template stat fails for your region:** the script re-prompts the
  region once. Use the exact regional endpoint from Task 4 of your
  lab text.
- **Task 4 check fails while the job runs:** make sure the job name
  is exactly the one from Task 4.1 (the script uses your prompted
  `JOB` verbatim) and that you did not stop the job.

## Known variants (additive record)

- **Current form (manual May 18, 2026):** classic Custom Template
  `gs://dataflow-templates-<region>/latest/PubSub_to_BigQuery`, dataset
  location US, single `data:STRING` column, default subscription on
  the topic. Name shapes seen in mirrors: dataset `sensors_<n>`,
  table `temperature_<n>`, topic `sensors-temp-<n>`, job
  `dfjob-<n>` — the numbers are per-instance; always copy yours.
- If a future lab version switches Task 4 to the flex template
  (`latest/flex/PubSub_to_BigQuery_Flex`), the script already branches
  to it when the classic object is absent; record the new wording
  here rather than replacing this entry.

## What was verified vs. what the script verifies at runtime

Verified before delivery (2026-12-14): the current lab text on
skills.google (focuses/61948, manual last updated May 18, 2026) and
the course page (course_templates/752) — task list, fixed values,
template path shape, test message; `bash -n` syntax check; mock tests
of both poll loops (PENDING→RUNNING, FAILED→diagnostics, timeout,
0→rows, republish, prompt validation) all pass.

Verified by the script inside your lab session: Project ID and
region, API enablement, CLI subcommand availability, template object
existence in your region, existing resources and table schema, job
state transitions, and rows landing in BigQuery.

Not verifiable without starting the lab (not done for this update):
your instance's randomised names/region, whether the classic template
object is present in your assigned region on the day, and the exact
checker behaviour for the default subscription. The script prints
each of these as it decides, so watch the "Selecting CLI / REST
routes" and "Values in use" blocks on the first run.
