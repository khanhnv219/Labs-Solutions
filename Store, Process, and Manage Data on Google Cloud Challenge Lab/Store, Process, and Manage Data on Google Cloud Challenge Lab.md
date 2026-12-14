# Store, Process, and Manage Data on Google Cloud: Challenge Lab || [ARC100](https://www.skills.google/focuses/60439?parent=catalog) ||

Skill badge: **Store, Process, and Manage Data on Google Cloud - Console**. ARC100 is the badge's challenge lab (the only lab this solution scripts).

Script version: `fix1-2026-12-14`, matched against the current lab manual (Manual Last Updated November 5, 2026).

## What the script does

The lab is the Console variant, but every task is automated with the CLI equivalent that creates the same resources the checker verifies. The script pauses for a manual Console step only if the Eventarc trigger cannot be created by a CLI redeploy (exact click instructions are printed at that point and repeated below).

| Task | Lab requirement | Script route |
|---|---|---|
| 1 | Bucket `memories-bucket-<project>` in the lab region | `gcloud storage buckets create` (gsutil/REST fallback), location read back |
| 2 | Pub/Sub topic `memories-topic-NNN` | `gcloud pubsub topics create` (REST fallback) |
| 3 | Cloud Run function (2nd gen), Node.js 22, Cloud Storage trigger, entry point = function name, `sharp` thumbnail code | `gcloud functions deploy --gen2 --trigger-bucket`, polls state until ACTIVE, verifies the `google.cloud.storage.object.v1.finalized` Eventarc trigger |
| 4 | Upload a JPG/PNG and verify the thumbnail | Downloads `https://storage.googleapis.com/cloud-training/arc101/travel.jpg`, uploads it, polls the bucket for `travel_64x64_thumbnail.jpg` (retry uploads + one redeploy + diagnostics if it does not appear) |

Script behaviour:

- Project ID is auto-detected from `gcloud config` and printed.
- You are prompted (`read -p`, validated, no defaults) only for the four instance-randomised values: region, bucket, topic, function name. Copy them from your lab panel/task text. Exporting `REGION`/`BUCKET`/`TOPIC`/`FUNCTION` beforehand also works; presets are validated the same way.
- APIs are checked first and enabled only if missing; a permission error on enable is a warning, not a stop.
- IAM prerequisites for the Eventarc Cloud Storage trigger are granted up front: Cloud Storage service account → `roles/pubsub.publisher`; compute default service account → `roles/eventarc.eventReceiver`; Eventarc service agent → `roles/iam.serviceAccountTokenCreator` on the compute service account. Grants are warn-and-continue.
- Deploy is bounded to 3 attempts with IAM-propagation waits (the old script looped forever). Readiness is the function state ACTIVE — this is an event-driven function, so there is no HTTP route to poll.
- Resume-safe: an existing bucket/topic/ACTIVE function is detected and skipped; the thumbnail test still runs, and the script redeploys once if the test fails. Re-running after a mid-lab stop costs nothing for finished tasks.
- Function source is written to `~/arc100-thumbnail-src` (`index.js` + `package.json`, the lab's current `sharp` versions).

## Run in Cloud Shell

Fetch the script at the exact commit and verify the version marker before running:

```bash
curl -LO "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/1c6179715b70363c1140ba98df60f64d0a787735/Store%2C%20Process%2C%20and%20Manage%20Data%20on%20Google%20Cloud%20Challenge%20Lab/arc100.sh"
grep "fix1-2026-12-14" arc100.sh
chmod +x arc100.sh
./arc100.sh
```

The script asks for, in order:

1. Region — from "Create all resources in the ___ region" (example `us-west1`).
2. Bucket — Task 1 (pattern `memories-bucket-<your-project-id>`).
3. Topic — Task 2 (pattern `memories-topic-NNN`).
4. Function — Task 3 (example `memories-thumbnail-creator`; the entry point is the same name).

When the script prints "all tasks done", click **Check my progress** for Tasks 1–4 in the lab panel.

## Manual Console fallback (only if the script pauses)

If the script reports the Eventarc trigger is missing after its redeploy, recreate it in the Console:

1. Open **Cloud Run**, click the function (your Task 3 name).
2. Open the **Triggers** tab → **Add trigger** → **Eventarc trigger**.
3. Event provider **Cloud Storage**, event type `google.cloud.storage.object.v1.finalized`, bucket = your Task 1 bucket, region = your lab region, destination = the function.
4. Grant any roles the form requests, click **Create**, and wait for the green **Creating Eventarc trigger** checkbox under **Creating service**.
5. Press Enter in Cloud Shell; the script re-tests with a fresh upload.

If the installed `gcloud` lacks `functions deploy --gen2`, the script instead pauses with full Console creation steps (Cloud Run → Create function → 2nd generation → Node.js 22 → Cloud Storage trigger → paste `index.js`/`package.json` from `~/arc100-thumbnail-src` → Deploy).

## Troubleshooting

- **Permission denied mentioning Service Agent propagation:** wait a few minutes and re-run `./arc100.sh`; it resumes without redoing finished tasks. The script already grants Eventarc Service Agent / Event Receiver / Token Creator / Pub/Sub Publisher roles to the correct service accounts.
- **Function ACTIVE but no thumbnail:** the script prints the function describe, Eventarc trigger list, and last logs, re-uploads under a new object name, and redeploys once before failing. If it still fails, check the **Triggers** tab in the Console (lab Task 4 note) and use the manual fallback above.
- **Bucket location warning:** the script reads back the bucket location; if a previous attempt created the bucket in the wrong region, delete it in the Console and re-run.

## Known variants (additive — record new ones here, never replace)

- Function name/entry point seen as `memories-thumbnail-creator` (current manual) and `memories-thumbnail-maker` (older script); the script prompts for the name, so both work.
- Bucket is `memories-bucket-<project-id>`; topic number (`memories-topic-NNN`) and region/zone vary per instance — all prompted, none hardcoded.
- Older lab code used `imagemagick-stream` + `fast-crc32c`; the current manual uses `sharp` with `@google-cloud/storage ^6.11.0`. This script ships the `sharp` version only, because the checker verifies the thumbnail output, not the library.
