# Build Event-Driven Applications with Eventarc: Challenge Lab || [ARC118](https://www.skills.google/focuses/63244?parent=catalog) ||

Skill badge: **Build Event-Driven Applications with Eventarc** ([course_templates/727](https://www.skills.google/course_templates/727)). ARC118 is the badge's challenge lab (the only lab this solution scripts).

Script version: `fix5-2026-12-15`, matched against the current lab manual (Manual Last Updated April 16, 2026). fix5 adds the required `trigger.name` resource name to the REST create payload (its absence drew a live HTTP 400 "trigger.name is empty") and stops immediately on INVALID_ARGUMENT instead of retrying an unfixable payload. fix4 fixes a live failure where the trigger was never created yet the script polled "Unknown" for 300s: the REST create now checks HTTP status and the error body, sends the full service-account resource name, trigger existence is verified by describe after any create success claim, and describe failures print their real stderr once instead of being swallowed.

fix3 (B3 audit, GSP380 lessons): ALREADY_EXISTS on topic/subscription/trigger create is a resume success (REST HTTP 409 likewise, real stderr printed); the Cloud Run region flag and all Eventarc create flags are verified from `--help` (plural first, word-boundary) with an immediate flip/REST-route retry on "unrecognized arguments"; trigger and Run Ready states are normalised before comparison with terminal-failure exit; every poll (Run readiness, trigger, delivery) prints elapsed/timeout progress.

> Note: this lab was previously titled "Get Started with Eventarc: Challenge Lab". The old solution under that folder name has been replaced by this one; the tasks are unchanged.

## What the script does

| Task | Lab requirement | Script route |
|---|---|---|
| 1 | Pub/Sub topic `<PROJECT_ID>-topic` with subscription `<PROJECT_ID>-topic-sub` | Lists existing topics/subscriptions first, creates only what is missing (`gcloud pubsub`, REST fallback), reads both back with `describe` |
| 2 | Cloud Run sink `pubsub-events`, image `gcr.io/cloudrun/hello` | `gcloud run deploy --allow-unauthenticated` (bounded 3 attempts), readiness = platform Ready condition **plus** `GET /` on the service URL (the hello image really serves `/`; an app-generated 404 with Ready also passes, 401/403 keeps polling) |
| 3 | Eventarc Pub/Sub trigger `pubsub-events-trigger` with `--transport-topic=<PROJECT_ID>-topic`, then publish a test message | `gcloud eventarc triggers create` with `type=google.cloud.pubsub.topic.v1.messagePublished` (REST fallback), bounded 6-attempt retry for Eventarc service-agent propagation, read-back verifies destination/transport/event type, publishes a test message and verifies delivery via the sink's POST request logs (bounded poll, one republish, diagnostics on timeout) |

Script behaviour:

- Project ID is auto-detected from `gcloud config` and printed (prompt only if detection fails).
- The only prompted value is the **region** ("Create all resources in the ___ region" in the lab text) — validated, no default. On a re-run, if `pubsub-events` already exists, the region is detected from it and no prompt appears. `REGION_PRESET=<region> ./arc118.sh` also works and is validated the same way.
- Topic/subscription names are derived from the detected Project ID (`<PROJECT_ID>-topic`, `<PROJECT_ID>-topic-sub`), exactly as the manual states them.
- APIs (Pub/Sub, Cloud Run, Eventarc, Logging, Cloud Build) are checked first and enabled only if missing; a permission error on enable is a warning, not a stop.
- IAM prerequisites are granted up front (warn-and-continue): compute default service account → `roles/eventarc.eventReceiver` + `roles/run.invoker`; Eventarc service agent → `roles/iam.serviceAccountTokenCreator` on the compute service account.
- Resume-safe: an existing topic/subscription, a Ready `pubsub-events` with the right image, and a matching trigger are detected and skipped. A trigger with the wrong configuration is deleted and recreated (Task 3 resource only). Re-running after a mid-lab stop costs nothing for finished tasks.
- The script pauses only if `gcloud run deploy` is unavailable in the installed CLI (exact Console steps are printed). Otherwise it runs straight through and ends by telling you to click **Check my progress**.

## Run in Cloud Shell

Fetch the script at the exact commit and verify the version marker before running:

```bash
curl -LO "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/b70277ea32d05ac58814682694177c92b2d51c66/Build%20Event-Driven%20Applications%20with%20Eventarc%20Challenge%20Lab/arc118.sh"
grep "fix5-2026-12-15" arc118.sh
chmod +x arc118.sh
./arc118.sh
```

The script asks for one value: the **region** from "Create all resources in the ___ region" (example `us-central1`). Everything else is auto-detected or fixed by the lab manual.

When the script prints "All ARC118 tasks are in place", click **Check my progress** for Tasks 1–3 in the lab panel.

## Variants

- **Current form (manual updated April 16, 2026):** topic `<PROJECT_ID>-topic`, subscription `<PROJECT_ID>-topic-sub`, service `pubsub-events` (`gcr.io/cloudrun/hello`), trigger `pubsub-events-trigger` on the existing topic via `--transport-topic`. The region is the only per-instance variable.
- **Old title, same tasks:** "Get Started with Eventarc: Challenge Lab" (pre-2026 title) had identical task names/values; the old script required a manual `export LOCATION=` and had no retries or delivery verification.
- If a future form renames the service/trigger or changes the image, update the fixed values at the top of `arc118.sh` additively and record the new variant here — do not delete this entry.

## Troubleshooting

- **Trigger creation fails with a service-agent permission error:** normal on a fresh project; the script retries 6 times over ~2 minutes. If it still fails, wait a minute and re-run `./arc118.sh` (resume-safe).
- **Delivery not observed in logs:** the script republishes once and prints trigger/subscription/log diagnostics. The lab's test step is the publish itself, so Task 3 may still check green; if not, wait 1–2 minutes and re-run the script to republish.
- **Wrong region entered:** resources are created in the entered region and the checker looks in the lab region. Re-run the script and enter the correct region; it will create the missing pieces there (the wrong-region copies are harmless leftovers in a timed lab project).
