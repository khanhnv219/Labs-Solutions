# GSP903 - Stream Processing with Cloud Pub/Sub and Dataflow: Qwik Start

Course: Create a Streaming Data Lake on Cloud Storage (course_templates/705).
Lab guide: https://www.skills.google/focuses/18457 (Manual Last Updated
November 24, 2026; Lab Last Tested April 15, 2026).

Script version marker: **fix1-2026-12-15**.

## Run

Open the lab, Start Lab, open Cloud Shell, then:

```bash
curl -LO "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/29dfcdc120c18fae9c9a02ab2beabc07cb51938b/Stream%20Processing%20with%20Cloud%20PubSub%20and%20Dataflow%20Qwik%20Start/gsp903.sh"
grep -n "fix1-2026-12-15" gsp903.sh
chmod +x gsp903.sh
./gsp903.sh
```

Do not run the script if the `grep` finds no `fix1-2026-12-15` marker —
that means a stale cached copy.

## What it does

- Project ID auto-detected; REGION/ZONE auto-detected from gcloud
  config, prompted only when detection fails. Fixed lab values:
  bucket `${PROJECT_ID}-bucket`, topic `my-id`, scheduler
  `publisher-job` every minute with message `Hello!`.
- Setup checkpoint: disables (with `--force`) then enables the
  Dataflow API once; reruns skip the bounce.
- Task 1: bucket, topic, App Engine app (AE region mapping
  us-central1→us-central, europe-west1→europe-west, else the lab
  region), scheduler job created and run (RESOURCE_EXHAUSTED retried),
  sparse clone of python-docs-samples `pubsub/streaming-analytics`,
  Beam installed in a venv.
- Task 3: submits `PubSubToGCS.py` on DataflowRunner with
  window_size 2, num_shards 2, worker disk type as the full
  `compute.googleapis.com/projects/<id>/zones/<zone>/diskTypes/pd-standard`
  resource, machine type e2-standard-2, explicit Compute Engine
  worker service account. The Dataflow service identity is ensured
  via the beta/alpha gcloud tracks; a first FAILED job is resubmitted
  once after a 90s propagation wait. Job discovery ignores jobs
  created before the current submit.
- Task 4: polls for output files under `gs://<bucket>/samples/`
  (bounded 420s) and prints the first file.
- Task 5 cleanup runs only after you press Enter at the pause:
  delete the scheduler job, cancel the Dataflow job, delete the
  topic, remove samples/temp files, delete the bucket. Click
  Check my progress for the setup, Task 1 and Task 3 objectives
  before pressing Enter.

Reruns are resume-safe: existing resources are skipped, an active
Dataflow job is reused, and polls print elapsed progress.
