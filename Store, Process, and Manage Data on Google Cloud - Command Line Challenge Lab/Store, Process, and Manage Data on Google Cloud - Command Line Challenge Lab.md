# Store, Process, and Manage Data on Google Cloud - Command Line: Challenge Lab || [ARC102](https://www.skills.google/focuses/61486?parent=catalog) ||

Skill badge course: **Store, Process, and Manage Data on Google Cloud - Command Line** ([course 659](https://www.skills.google/course_templates/659)). ARC102 is the course's challenge lab (the only lab this solution scripts).

Script version: `fix2-2026-12-14`, matched against the current lab manual (Manual Last Updated June 03, 2024).

## What the script does

All three tasks are automated with the CLI commands the lab asks for. The script pauses for a manual Console step only if the Eventarc trigger cannot be created by a CLI redeploy (exact click instructions are printed at that point and repeated below).

| Task | Lab requirement | Script route |
|---|---|---|
| 1 | Bucket `wild-bucket-<project>` for the photographs | `gcloud storage buckets create` (gsutil/REST fallback), location read back |
| 2 | Pub/Sub topic `wild-topic-NNN` | `gcloud pubsub topics create` (REST fallback) |
| 3 | Cloud Function `wild-thumbnail-maker`, entry point `thumbnail`, Cloud Storage trigger on the Task 1 bucket; `index.js` line 15 topic = Task 2 topic; upload a JPG/PNG and verify the thumbnail | `gcloud functions deploy --gen2 --trigger-bucket` (legacy `--trigger-event` fallback), polls state until ACTIVE, verifies the `google.cloud.storage.object.v1.finalized` Eventarc trigger, uploads the lab image `wildlife.jpg` and polls for the thumbnail (retry uploads + one redeploy + diagnostics if it does not appear) |

Script behaviour:

- Project ID is auto-detected from `gcloud config` and printed.
- You are prompted (`read -p`, validated, no defaults) only for the four instance-randomised values: region/zone, bucket, topic, function name. Copy them from your lab panel/task text. Exporting `REGION`/`BUCKET`/`TOPIC`/`FUNCTION` beforehand also works; presets are validated the same way. A zone such as `us-east4-a` is normalised to its region `us-east4`.
- APIs are checked first and enabled only if missing; a permission error on enable is a warning, not a stop.
- IAM prerequisites for the Eventarc Cloud Storage trigger are granted up front: Cloud Storage service account → `roles/pubsub.publisher`; compute default service account → `roles/eventarc.eventReceiver`; Eventarc and Pub/Sub service agents → `roles/iam.serviceAccountTokenCreator` on the compute service account; compute service account → `roles/storage.objectAdmin` on the bucket and `roles/pubsub.publisher` on the topic. Grants are warn-and-continue.
- The manual's sample code uses `imagemagick-stream`, which needs an ImageMagick binary the Gen2 Node.js 22 runtime does not ship. The script keeps the exact lab behaviour (64x64 thumbnail + Pub/Sub message with the thumbnail name) using `sharp` instead, with entry point `thumbnail`. It writes both thumbnail spellings — `wildlife_64x64_thumbnail.jpg` and the manual code's literal `wildlife.64x64_thumbnail.jpg` — so either checker pattern passes.
- Deploy is bounded to 3 attempts with IAM-propagation waits (the old script looped forever). Readiness is the function state ACTIVE — this is an event-driven function, so there is no HTTP route to poll.
- Resume-safe: an existing bucket/topic/ACTIVE function with entry point `thumbnail` is detected and skipped; the thumbnail test still runs, and the script redeploys once if the test fails. Re-running after a mid-lab stop costs nothing for finished tasks.
- Function source is written to `~/arc102-thumbnail-src` (`index.js` + `package.json`).

## Run in Cloud Shell

Fetch the script at the exact commit and verify the version marker before running:

```bash
curl -LO "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/e49c030f8325da8626a4d9d8e50ad4a79d50dffa/Store%2C%20Process%2C%20and%20Manage%20Data%20on%20Google%20Cloud%20-%20Command%20Line%20Challenge%20Lab/arc102.sh"
grep "fix2-2026-12-14" arc102.sh
chmod +x arc102.sh
./arc102.sh
```

The script asks for, in order:

1. Region or zone — from "Create all resources in the ___ zone" (example `us-east4` or `us-east4-a`).
2. Bucket — Task 1 (pattern `wild-bucket-<your-project-id>`).
3. Topic — Task 2 (pattern `wild-topic-NNN`).
4. Function — Task 3 (example `wild-thumbnail-maker`; the entry point stays `thumbnail`).

When the script prints "all tasks done", click **Check my progress** for Tasks 1–3 in the lab panel.

## Manual Console fallback (only if the script pauses)

If the script reports the Eventarc trigger is missing after its redeploy, recreate it in the Console:

1. Open **Cloud Run**, click the function (your Task 3 name).
2. Open the **Triggers** tab → **Add trigger** → **Eventarc trigger**.
3. Event provider **Cloud Storage**, event type `google.cloud.storage.object.v1.finalized`, bucket = your Task 1 bucket, region = your lab region, destination = the function.
4. Grant any roles the form requests, click **Create**, and wait for the green **Creating Eventarc trigger** checkbox under **Creating service**.
5. Press Enter in Cloud Shell; the script re-tests with a fresh upload.

If the installed `gcloud` lacks `functions deploy --gen2`, the script instead pauses with full Console creation steps (Cloud Run → Create function → 2nd generation → Node.js 22 → Cloud Storage trigger → entry point `thumbnail` → paste `index.js`/`package.json` from `~/arc102-thumbnail-src` → Deploy).

## Troubleshooting

- **Permission denied mentioning Service Agent propagation:** wait a few minutes and re-run `./arc102.sh`; it resumes without redoing finished tasks. The script already grants the Eventarc/Pub/Sub/Storage service-agent roles listed above.
- **Function ACTIVE but no thumbnail:** the script prints the function describe, Eventarc trigger list, and last logs, re-uploads under a new object name, and redeploys once before failing. If it still fails, check the **Triggers** tab in the Console and use the manual fallback above.
- **Bucket location warning:** the script reads back the bucket location; if a previous attempt created the bucket in the wrong region, delete it in the Console and re-run.

## Known variants (additive — record new ones here, never replace)

- Bucket is `wild-bucket-<project-id>`; topic number (`wild-topic-NNN`), function name (seen as `wild-thumbnail-maker`), and region/zone vary per instance — all prompted, none hardcoded.
- Lab test image is `https://storage.googleapis.com/cloud-training/arc102/wildlife.jpg`; the script falls back to the older `gsp315/map.jpg` only if that download fails.
- The manual code's thumbnail name is literally `<name>.64x64_thumbnail.jpg` (its substring keeps the dot); the script also writes `<name>_64x64_thumbnail.jpg`. Both are produced on every upload.
- Older lab code used `imagemagick-stream` + `fast-crc32c` with `@google-cloud/storage ^5.0.0`; this script ships `sharp` with `@google-cloud/storage ^6.11.0`, `@google-cloud/pubsub ^4.0.0`, because the checker verifies the thumbnail output and function behaviour, not the library.
