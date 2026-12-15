# Monitor and Manage Google Cloud Resources: Challenge Lab || [ARC101](https://www.skills.google/focuses/60441?parent=catalog) ||

Course: [Monitor and Manage Google Cloud Resources](https://www.skills.google/course_templates/653) (course ID 653) — this guide scripts **only the challenge lab** (ARC101), not the other required labs.
Lab manual last updated **November 5, 2026**. Script marker: **fix3-2026-12-14**.

fix3 (B3 audit, GSP380 lessons): ALREADY_EXISTS on bucket/topic/notification-channel/alert-policy create is a resume success with real stderr printed; the function state is normalised before comparison and the ACTIVE poll exits immediately on a terminal failure state; deploy trigger flags and monitoring create flags are detected from `--help` with an immediate flip/REST retry on "unrecognized arguments"; alert-policy and channel existence matching tolerates JSON spacing and prints the existing list on mismatch; the API-enable check reads the real exit code; the Task 1 IAM resume check verifies member AND role.

## Run in Cloud Shell

```bash
curl -LO "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/695c0eb569b38e2903c0992388e32f99261786e4/Monitor%20and%20Manage%20Google%20Cloud%20Resources%20Challenge%20Lab/arc101.sh"
grep -n "fix3-2026-12-14" arc101.sh
chmod +x arc101.sh
./arc101.sh
```

The grep must print the marker line before you run the script. If it prints nothing, you have a stale/wrong file — re-download.

## Values to copy from your lab panel

The script prompts for each of these (validated, no defaults). Copy them exactly from **your** task text — they differ per lab instance. Project ID is auto-detected from `gcloud config` and printed; you are only asked if detection fails.

| Prompt | Where it comes from |
|---|---|
| Region | Task 1 ("in region …"), also the scenario standard region |
| Bucket name | Task 1 (`travel-bucket-…`) |
| Second user email | Task 1 ("Grant Storage Object Viewer to …", `student-…@qwiklabs.net`) |
| Pub/Sub topic name | Task 2 (`travel-topic-…`) |
| Cloud Run Function name | Task 3 (e.g. `travel-thumbnail-maker`) |
| Your personal email | Task 4 alert notifications (your own email address) |

## What the script does, task by task

| Task | Script route | Readiness / verification |
|---|---|---|
| 1. Bucket + Storage Object Viewer | `gcloud storage buckets create` (falls back to `gsutil mb` if unavailable); `gcloud projects add-iam-policy-binding … roles/storage.objectViewer` | Bucket location read back; IAM binding read back from project policy |
| 2. Pub/Sub topic | `gcloud pubsub topics create` | Topic describe read back |
| 3. Thumbnail function | Gen2 `gcloud functions deploy --runtime=nodejs22 --trigger-event=google.storage.object.finalize`, entry point `thumbnail`; IAM grants for the Eventarc GCS trigger (GCS service agent `pubsub.publisher`, Eventarc service agent, build SA artifactregistry) with an IAM-propagation poll; bounded deploy retries (5) | Polls function state until `ACTIVE` (600s); uploads `travel.jpg`, polls bucket for the `64x64_thumbnail` object (300s), re-uploads once and polls again; prints function logs + Eventarc triggers as diagnostics on timeout |
| 4. Alerting policy | `gcloud alpha monitoring` CLI if present, else Monitoring REST API (route is printed); creates an email notification channel for your personal email, then policy `Active Cloud Run Function Instances` on `cloudfunctions.googleapis.com/function/active_instances` with threshold **> 0** | Policy read back; then a bounded metric-propagation poll (600s, elapsed progress printed) |

APIs are checked first (`gcloud services list --enabled`); a failed enable is a warning and the script continues. The script runs straight through with **no pauses** (nothing is deleted), and it is **resume-safe**: re-running skips the bucket, IAM grant, topic, an already-ACTIVE function with its trigger, an existing thumbnail, the notification channel, and an existing policy.

## After the script finishes

Click **Check my progress** for Tasks 1–4.

**Task 4 metric lag:** the alerting policy exists as soon as it is created, but the active-instances metric can lag several minutes behind the first function execution. The script polls for metric data and warns if it has not landed yet. If the Task 4 check fails right after the script ends, wait a few minutes and check again; if it still fails after ~10 minutes, upload `travel.jpg` to the bucket once more to generate a fresh execution, wait, and re-check.

## Troubleshooting

- **No thumbnail after the polls:** open Console → Cloud Run Functions → your function → **Triggers** tab. If no Cloud Storage trigger is shown, recreate it: **Add trigger → Cloud Storage → your bucket → Finalize (object created)**, save, then re-run `./arc101.sh` — it resumes at the test upload. (The lab text calls out this exact failure mode.)
- **Deploy keeps failing:** the script prints function describe, the last 20 function log lines, and the Eventarc trigger list after the 5th attempt. The usual cause is IAM propagation for the Eventarc/GCS service agents; wait a minute and re-run — finished tasks are skipped.
- **Prompt rejects a value:** copy the value character-for-character from the task text (bucket/topic names are instance-randomised; do not reuse values from a video or another lab instance).
- **Alert policy created without a channel:** if channel creation failed, add it in Console → Monitoring → Alerting → your policy → Edit → Notification channels → Email, then save.

## Known variants (additive record)

| Variant | Distinguishing values | Handling |
|---|---|---|
| Form values (all instances) | Bucket suffix, topic number, second-user `student-…` address, region, and function name vary per instance (mirror instance seen: bucket `travel-bucket-qwiklabs-gcp-02-f9680a7f70d2`, topic `travel-topic-427`, function `travel-thumbnail-maker`, region `us-central1`) | Script prompts for each value, validated; nothing instance-specific is hardcoded |
| Function source library | Lab text `index.js` uses `imagemagick-stream`; script uses `sharp` with identical behaviour, output name (`travel.64x64_thumbnail.jpg`), and topic publish | Checker-visible output is the thumbnail object + Pub/Sub message; topic name is embedded literally in `index.js` as the lab instructs |
| Monitoring CLI availability | Some Cloud Shell images lack `gcloud alpha monitoring` | Script checks CLI help at runtime, prints the route, and falls back to the Monitoring REST API |

## Unverified (needs the live lab session)

- The exact form values of your instance (bucket suffix pattern, topic number, region, whether the function name is form-given or fixed) — the script prompts instead of assuming.
- Whether the Task 4 checker requires the email notification channel to be attached, or only the policy/metric/threshold — the script attaches a channel to match the task wording.
- Whether the checker inspects function source/dependencies (sharp vs imagemagick-stream) or only the thumbnail + message output.
- Metric resource labelling for Gen2 in the timeSeries poll — the poll is advisory (warn-and-continue), the policy filter follows the lab's metric selection.

### Congratulations 🎉 for completing the Lab !
