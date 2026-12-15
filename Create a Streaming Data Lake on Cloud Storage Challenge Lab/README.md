# Create a Streaming Data Lake on Cloud Storage: Challenge Lab || [ARC110](https://www.skills.google/focuses/62701?parent=catalog) ||

Script version: `fix3-2026-12-15` (matches the current lab manual, Last Updated May 18, 2026; Lab Last Tested April 15, 2026).

fix3 (2026-12-15, ARC106 live lessons): the Dataflow service identity is created via the beta/alpha gcloud track (GA lab builds reject `services identity`), its serviceAgent binding is read back with a bounded propagation poll before submitting, the Beam submit passes `--service_account_email` explicitly, the job id is discovered via `jobs list` by name (fix2 grepped the submit log for 'job-[a-z0-9]+', which matches no Dataflow job id), a first FAILED job waits 90s and resubmits once automatically, and the Dataflow API disable/enable cycle runs only on the first run.

fix2 (B3 audit, GSP380 lessons): Dataflow job states are normalised (trim/uppercase/strip JOB_STATE_) before every comparison, with STOPPED/DRAINED/DONE terminal in both polls; ALREADY_EXISTS on topic/bucket/app/scheduler create is a resume success (REST HTTP 409 likewise, real stderr printed); the Dataflow region-flag spelling is detected from `--help` (plural first) with an immediate flip retry; existing-job detection scans every job with the lab name and picks an active one, so the Dataflow API is never bounced under a running job; the submitter poll and both bounded polls print elapsed progress.

## Badge note — course 705 needs all 4 labs

ARC110 is the challenge lab of the **Create a Streaming Data Lake on Cloud Storage** skill badge (course 705). The badge requires **all 4 labs**, not ARC110 alone:

| Lab | Title | Credits* |
|---|---|---|
| GSP095 | Pub/Sub: Qwik Start - Command Line | free |
| GSP207 | Dataflow: Qwik Start - Python | 1 |
| GSP903 | Stream Processing with Cloud Pub/Sub and Dataflow: Qwik Start | 1 |
| ARC110 | Create a Streaming Data Lake on Cloud Storage: Challenge Lab | 1 |

\* Credit figures from a 2024 lab list (total 3 credits for all 4 labs); the public course/focuses pages do not display credits, so confirm on the course page before starting.

**Order:** run ARC110 first (script below). If the badge does not issue after ARC110 passes at 100%, finish whichever of the 3 guided labs (GSP095, GSP207, GSP903) are still unticked on the course page — they are short Qwik Starts done manually.

## What the script does

| Task | Script action |
|---|---|
| Setup | Auto-detects Project ID from `gcloud config` (prints it). Prompts for the 4 instance-randomised values (REGION, TOPIC, MESSAGE, BUCKET) — copy them from your task text. Checks APIs first (warn-and-continue), then performs the lab-directed Dataflow API disable → enable cycle (skipped if a job is already running). |
| Task 1 | Creates the Pub/Sub topic with the exact name from your Task 1 text; reuses it if it already exists. |
| Task 2 | Creates the App Engine app (if missing), reads its location, creates scheduler job `publisher-job` there with schedule `* * * * *` publishing your message body to the topic, then runs (starts) the job. An existing job with mismatched topic/schedule/message is updated. |
| Task 3 | Creates the Cloud Storage bucket with the exact name from your Task 3 text in your region; reuses it if it already exists. |
| Task 4 | Clones `python-docs-samples`, runtime-verifies `PubSubToGCS.py` still defines `--input_topic/--output_path/--window_size/--num_shards`, installs `requirements.txt` in a venv, submits the streaming pipeline (fixed window 2 minutes, `workerDiskType=pd-standard`, `workerMachineType=e2-standard-2`, output `gs://<BUCKET>/samples/output`), polls the job to `RUNNING` (bounded ~10 min), re-triggers the scheduler, then polls Cloud Storage until output files land (bounded ~12 min) and prints the listing + first file content. |

Notes:

- The Dataflow sink is **Cloud Storage** (the data lake), not BigQuery.
- The script runs straight through with **no pauses** (no check-blocking delete, no manual console step) and is **resume-safe**: re-running it reuses the existing topic/app/job/bucket/running Dataflow job instead of recreating them.
- It deliberately leaves the Dataflow job **RUNNING** and the scheduler enabled. Do not cancel the job before Task 4's check passes.
- If a `gcloud` subcommand is missing in the lab CLI, the script prints and uses a REST fallback (Pub/Sub / Cloud Scheduler) or `gsutil` (bucket).
- You may preset `REGION`, `TOPIC`, `MESSAGE`, `BUCKET` as environment variables to skip the prompts.

## Panel values to copy from your lab text

The public focuses page renders these blank — they are randomised per lab instance:

- **REGION** — "Create all resources in the ___ region" (one known instance: `us-east4`)
- **TOPIC** — Task 1, "create a Pub/Sub topic called ___" (one known instance: `topic1`)
- **MESSAGE** — Task 2, "Message body: ___" (one known instance: `Hello World!`)
- **BUCKET** — Task 3 bucket name (in known instances: `<PROJECT_ID>-bucket`)

Fixed in the lab text (already hardcoded in the script): 1-minute scheduler interval, 2-minute fixed window, `workerDiskType=pd-standard`, `workerMachineType=e2-standard-2`.

## Run the following commands in Cloud Shell

```bash
curl -LO https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/c071e6ac75e8f887bea2ab1f4d0aa04820de9814/Create%20a%20Streaming%20Data%20Lake%20on%20Cloud%20Storage%20Challenge%20Lab/arc110.sh

grep -n "fix3-2026-12-15" arc110.sh

chmod +x arc110.sh

./arc110.sh
```

The `grep` must print the `fix3-2026-12-15` marker before you run the script; if it prints nothing, you downloaded a stale copy — re-download from the commit-pinned URL above.

When the script finishes, click **Check my progress** for Tasks 1–4 in the lab panel. Task 4's check can lag a few minutes behind the first output file; if it fails while the job is RUNNING and files exist in the bucket, wait a minute and check again before changing anything.

## Unverified / watch items

- Credits (ARC110 = 1, all-4-labs total = 3) come from a 2024 lab list; current credit cost is not shown on the public pages — verify on the course page.
- Whether the badge issues on ARC110 100% alone or strictly needs all 4 labs ticked is unresolved from public pages; the empirical test is to pass ARC110 and see, then finish any unticked guided labs.
- The scheduler job name (`publisher-job`) is not specified in the lab text; the script uses the name from the GSP903 guided lab.
- The bucket-name pattern `<PROJECT_ID>-bucket` is observed in known instances but the script still asks you to copy the exact Task 3 name.
- Beam/`requirements.txt` versions resolve at run time in Cloud Shell; the script verifies the sample's argument surface and that `apache_beam` imports before submitting.
- The script was syntax-checked and mock-tested outside the lab (fresh submit, resume, and job-failed paths); it has not been run inside a live ARC110 session.

### Congratulations 🎉 for completing the Lab !

##### *You Have Successfully Demonstrated Your Skills And Determination.*

#### *Well done!*
