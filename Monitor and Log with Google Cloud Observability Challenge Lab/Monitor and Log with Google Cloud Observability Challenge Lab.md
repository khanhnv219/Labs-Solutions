# Monitor and Log with Google Cloud Observability: Challenge Lab || GSP338 ||

Updated 2026-12-12 (`fix1-2026-12-12`) for the current lab version
(Manual Last Updated October 27, 2026). The script runs straight
through Tasks 1-5 with no pause after each task; it prints a final
summary listing every task to check. The only prompts are at the
start, for values that exist only after **Start Lab** - nothing to
edit before running.

## Before running - read your lab text first

Two values are randomised per lab session, so copy them from YOUR
lab tab (public copies show different values, e.g.
`large_video_upload_rate` vs `huge_video_upload_rate`):

1. **Task 3 / Tip 5**: the exact log-based metric name.
2. **Task 5**: the alert threshold (uploads per second, e.g. `5`).

## Run (Cloud Shell, in the lab project)

```
curl -LO https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/refs/heads/main/Monitor%20and%20Log%20with%20Google%20Cloud%20Observability%20Challenge%20Lab/gsp338.sh
chmod +x gsp338.sh
./gsp338.sh
```

Verify you got the current version first:

```
grep -n "fix1-2026-12-12" gsp338.sh
```

Prompts (press Enter to accept auto-detected defaults):

- Project ID (auto-detected from Cloud Shell)
- Log-based metric name - **no default, copy from Task 3/Tip 5**
- Alert threshold per second - **no default, copy from Task 5**
- Instance name (default `video-queue-monitor`, validated against
  `gcloud compute instances list`)
- Alert policy name, notification email (type `none` to skip the
  email channel - the lab allows an alert without notifications)

## What the script does

- **Task 1 - Configure Cloud Monitoring**: enables
  `monitoring.googleapis.com` (plus logging/compute) if not already
  enabled - checks first, warns and continues if the student account
  cannot enable APIs. Lists dashboards to confirm `Media_Dashboard`
  is reachable.
- **Task 2 - Custom queue metric**: finds `video-queue-monitor` in
  the real instance list, reads its startup script (metadata key
  `startup-script`, Tip 1 calls it `startup_script` - both are
  handled and written back), fills in `MY_PROJECT_ID`,
  `MY_GCE_INSTANCE_ID` and `MY_GCE_INSTANCE_ZONE` with the real
  project/instance ID/zone, adds an Ops Agent install/start block
  before the Go app's `go run` line, ensures the VM service account
  can write metrics (scopes + `roles/monitoring.metricWriter`),
  restarts the instance, then polls up to 8 minutes for the metric
  `custom.googleapis.com/opencensus/my.videoservice.org/measure/input_queue_size`.
  If the original startup script is missing/unusable it builds a
  full replacement (Go + `gs://spls/gsp338/video_queue/main.go`).
- **Task 3 - Log-based metric**: creates (or updates) the metric
  with the Tip 4 filter `textPayload=~"file_format\: ([4,8]K).*"`.
  Idempotent: an existing metric with a `file_format` filter is kept.
- **Task 4 - Media_Dashboard**: finds the dashboard by display name
  via the Monitoring API (creates `Media_Dashboard` only if it is
  not visible yet), preserves its existing charts, and appends line
  charts for `input_queue_size` and for
  `logging.googleapis.com/user/<your metric name>` if missing.
  Falls back to `gcloud monitoring dashboards update` if the REST
  PATCH fails.
- **Task 5 - Alert**: creates an email notification channel if you
  gave an email (reuses an existing one for that address), then an
  alert policy on the log-based metric: 60s rolling window,
  `ALIGN_RATE`, any time series violates, threshold above your
  Task 5 value. Skips creation if an identical policy already exists.

No pauses between tasks: nothing in this lab deletes or changes a
resource that an earlier task needs to be checked against, so all
five checks can be clicked at the end. Re-running the script is
safe.

## Checking progress

Click **Check my progress** for Tasks 1-5 after the script finishes.
Monitoring data lags resource creation:

- Task 2 metric and Task 4 chart data can take **5-10 minutes** to
  appear (the Go app installs Go/Ops Agent on boot). If a check
  fails, wait and re-check before changing anything.
- If Task 1 still fails, open
  `https://console.cloud.google.com/monitoring?project=<PROJECT_ID>`
  once in the Console (first visit initialises Monitoring), then
  re-check.
- If Task 2 still fails after ~10 minutes, re-run the script - it
  prints the VM serial-port output when the metric times out, which
  shows startup-script errors.

## Manual fallbacks (only if the script reports a failure)

- **Task 4 charts**: Console > Monitoring > Dashboards >
  `Media_Dashboard` > Add widget > Line. Chart 1: search `queue`
  and pick the `input_queue_size` custom metric. Chart 2: uncheck
  "Active resources & metrics", search your metric name, pick the
  log-based metric. Apply both.
- **Task 5 alert**: Console > Logging > Log-based metrics > your
  metric > Create alert from metric. Rolling window 1 minute,
  function `rate`, aggregation none, threshold above your Task 5
  value, any time series violates. Notification channel optional.

### Congratulations for completing the Lab!
