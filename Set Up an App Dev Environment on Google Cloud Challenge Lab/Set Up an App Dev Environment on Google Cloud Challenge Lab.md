# Set Up an App Dev Environment on Google Cloud: Challenge Lab || [GSP315](https://www.skills.google/focuses/10379?parent=catalog) ||

Script marker: `fix2-2026-12-14` (matched to the lab manual last updated November 20, 2026)

## What the script does

Runs straight through all four tasks, with no pause after each task:

1. **Task 1** — creates the bucket as a **Regional** bucket in the lab region, then reads the location back.
2. **Task 2** — creates the Pub/Sub topic.
3. **Task 3** — deploys the thumbnail **Cloud Run Function (2nd generation, Node.js 22)** with a Cloud Storage trigger on the Task 1 bucket, using the current lab code (`sharp`), entry point equal to the function name. It waits for the function to report `ACTIVE` (a Storage-triggered function has no HTTP route to poll), uploads the lab test image `map.jpg`, and waits for `map_64x64_thumbnail.jpg` to appear.
4. **Task 4** — removes the previous cloud engineer (Username 2): reads the IAM policy as JSON, removes every binding that user holds (conditional bindings are removed with their exact condition expression, unconditional ones with `--condition=None`), and reads the policy back to verify.

Before the tasks it auto-detects the Project ID and region from `gcloud config` (and prints them), checks which APIs are already enabled before enabling anything (an enable permission error is a warning, not a stop), and grants the service-account roles the lab asks for: Eventarc Event Receiver, Eventarc Service Agent, Service Account Token Creator, and Pub/Sub Publisher. All IAM grants pass `--condition=None`, because a project policy that already contains conditional bindings rejects condition-less grants in non-interactive mode (seen live on 2026-12-14); resource-level grants fall back to a flag-less retry if the installed gcloud rejects the flag, and grant failures print the real gcloud error.

Reruns are resume-safe: an existing bucket/topic in the right state, an already-`ACTIVE` function with the right trigger, an existing thumbnail, and an already-removed user are all detected and skipped, so a rerun never redeploys a healthy function. Deploy retries are bounded (3 attempts). The only pause is a confirmation before deleting a same-named bucket that sits in the wrong location.

## Values to copy from your lab panel

The script prompts for exactly these instance-randomised values (it cannot detect them). Copy each one exactly as shown in your lab:

- **Task 1 bucket name** (e.g. `qwiklabs-gcp-02-xxxxxxxxxxxx-bucket`)
- **Task 2 Pub/Sub topic name** (e.g. `topic-memories-433`)
- **Task 3 Cloud Run Function name** (e.g. `memories-thumbnail-creator`)
- **Task 4 Username 2** — the previous cloud engineer's email (e.g. `student-00-xxxxxxxxxxxx@qwiklabs.net`)

Project ID and region are auto-detected and printed. Only if auto-detection fails does the script ask for the region shown in your lab panel.

## Run the following commands in Cloud Shell

Download the script at the exact commit below (a commit URL cannot serve a stale cached copy), verify the marker, then run it:

```
curl -o gsp315.sh "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/8689e1a80aa5a3c73106966fc13c921598536d3f/Set%20Up%20an%20App%20Dev%20Environment%20on%20Google%20Cloud%20Challenge%20Lab/gsp315.sh"
grep "fix2-2026-12-14" gsp315.sh
chmod +x gsp315.sh
./gsp315.sh
```

Answer the four prompts with the values from your lab panel. When the script finishes, click **Check my progress** for every task. If the thumbnail was still pending, refresh the bucket in the Console; rerunning `./gsp315.sh` is safe.

## Lab variants on record

- **Current manual (November 20, 2026):** function code uses `sharp` (`sharp ^0.32.1`, `@google-cloud/storage ^6.11.0`), supports `png`/`jpg`/`jpeg`, thumbnail named `<name>_64x64_thumbnail.<ext>`. This script follows this variant.
- **Older manual:** function code used `imagemagick-stream` + `fast-crc32c` (`@google-cloud/storage ^5.0.0`), `png`/`jpg` only. If your lab panel still shows the ImageMagick code, stop and report the panel text instead of running this script, so support for that variant can be added alongside.

### Congratulations 🎉 for completing the Lab !
