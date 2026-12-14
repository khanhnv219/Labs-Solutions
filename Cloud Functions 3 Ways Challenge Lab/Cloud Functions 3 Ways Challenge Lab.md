# Cloud Functions: 3 Ways: Challenge Lab || ARC104

Build Serverless Applications with Cloud Run Functions: Challenge Lab
(lab manual last updated 2026-11-20).

## Tasks

1. Create a Cloud Storage bucket named after your Project ID, in the lab region.
2. Create, deploy, and test a Gen2 Cloud Storage function (Node.js 24,
   entry point = function name, max 2 instances). Test by uploading any
   file to the bucket.
3. Create and deploy a Gen2 HTTP function (Node.js 24, entry point =
   function name, min 1 / max 2 instances, allow unauthenticated
   invocations).

Region and both function names are randomised per lab instance — copy
them from your lab panel / task text. Known instance variants include
regions such as `us-east4` and `europe-west4` with name pairs such as
`cs-logger`/`http-responder` and `cs-tracker`/`http-messenger`; always
trust the values shown in your own lab instance.

## Run in Cloud Shell

```bash
curl -LO "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/681731322362996aef8ec9a14c838ef952ec177e/Cloud%20Functions%203%20Ways%20Challenge%20Lab/arc104.sh"
grep -n "fix2-2026-12-14" arc104.sh
bash arc104.sh
```

The script prompts (validated, no default) for REGION, the Task 2
storage function name, and the Task 3 HTTP function name — or reuses
them when already exported:

```bash
export REGION=
export FUNCTION_NAME=
export HTTP_FUNCTION=
bash arc104.sh
```

Project ID is auto-detected from `gcloud config` and printed; the
bucket name is the Project ID.

## Behaviour (fix2-2026-12-14)

- APIs are checked first; a permission error while enabling warns and
  continues instead of stopping.
- IAM: grants the Cloud Storage service account `roles/pubsub.publisher`
  and the runtime service account `roles/eventarc.eventReceiver` +
  `roles/run.invoker` when missing (bounded retries for propagation).
- Every deploy/wait loop is bounded (max 3 deploy attempts, timed polls
  with elapsed-time progress) — no infinite loops.
- Resume-safe: rerunning skips bucket creation and any function that is
  already ACTIVE with the expected runtime/scaling; a healthy function
  is never redeployed.
- Readiness polls the HTTP function's real route `GET /` (the lab
  handler answers 200 there). 401/403 is treated as IAM still blocking;
  an app 404 with the Run service Ready counts as serving. On timeout
  the script prints service conditions, IAM policy, last status/body,
  and the last 20 log lines.
- Runs straight through with no pauses; click **Check my progress**
  after each task.

## Troubleshooting

- Permissions error on deploy: wait a few minutes for APIs/IAM to
  propagate, then rerun `bash arc104.sh` (resume-safe).
- Task 2 log line not seen: upload another file to the bucket and run
  `gcloud functions logs read <FUNCTION_NAME> --gen2 --region <REGION>`.
- Verify the script copy is current: `bash arc104.sh --self-test`
  should print all readiness cases passed.
