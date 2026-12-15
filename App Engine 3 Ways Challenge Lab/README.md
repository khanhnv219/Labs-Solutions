# ARC112 — Deploy and Manage Applications on Google App Engine: Challenge Lab

Course: **Deploy and Manage Applications on Google App Engine** ([course_templates/671](https://www.skills.google/course_templates/671)) — this guide covers only its challenge lab, **ARC112** ([focuses/63241](https://www.skills.google/focuses/63241?parent=catalog)).

Script version marker: **fix3-2026-12-15** (matched to the lab manual last updated 2026-09-29).

fix3 (2026-12-15): sparse shallow clone of the sample (fix2 full-cloned python-docs-samples), app creation polls the read-back for up to 120s (REST create is a long-running operation), and the readiness poll tolerates 3 consecutive 401/403 responses before declaring an IAM block.

fix2 (B3 audit, GSP380 lessons): ALREADY_EXISTS on App Engine app create is a resume success (REST HTTP 409 likewise, real stderr printed); the app-create --region flag is verified from `--help` with a REST-route fallback; the version serving status is normalised before comparison; the traffic-split match accepts any >=0.99 format and prints the versions list on mismatch; polls print elapsed time; the API-enable check captures the real exit code and stderr.

## Before you start — copy these values from your lab panel

| Value | Where to copy it | Notes |
|---|---|---|
| App Engine region | Task 1 text: `gcloud app create --region=<REGION>` | The script prompts for it **only if no App Engine app exists yet** in the project. Copy it exactly (e.g. `us-central`). |
| Target greeting message | The update task text ("change the default greeting message to …") | Copy exactly, including punctuation and capitalisation. The script prompts for it, or preset it with `export TARGET_MESSAGE="..."` before running. |
| Project ID | Lab panel | Auto-detected from `gcloud config` and printed; you are only asked if auto-detection fails. |

## Run (in Cloud Shell)

```bash
curl -LO "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/c071e6ac75e8f887bea2ab1f4d0aa04820de9814/App%20Engine%203%20Ways%20Challenge%20Lab/arc112.sh"
grep -n "fix3-2026-12-15" arc112.sh
chmod +x arc112.sh
./arc112.sh
```

Do not run the script if the `grep` finds no `fix3-2026-12-15` marker — that means a stale cached copy.

## What the script does (task by task)

| Lab task (3-task form, manual 2026-09-29) | Script route |
|---|---|
| Task 1 — Initialize App Engine in the specified region | `gcloud app describe` first (REST `GET /v1/apps/{project}` fallback if the CLI subcommand is missing). If an app already exists it is reused and its region printed — never recreated. Only when no app exists does it prompt for the region, then `gcloud app create --region=<REGION>` (REST `POST /v1/apps` fallback), then describe read-back. |
| Task 1 — Download the Hello World app | Python choice (lab allows Python/PHP/Go): `git clone` of `python-docs-samples` into `$HOME`, sample at `appengine/standard_python3/hello_world`. Reuses the clone on rerun. |
| Task 2 — Deploy the application | Verifies `app.yaml` runtime (sample ships `python312`; deprecated Python runtimes are bumped to `python312`, `php81`→`php83`), appends `automatic_scaling: max_instances: 1` only if absent, then `gcloud app deploy --quiet`. Polls the real route `GET /` (verified in `main.py`) plus version `SERVING` status until HTTP 200 returns `Hello World!`. |
| **Pause** | After the initial deploy verifies, the script pauses: click **Check my progress** for the Deploy task, then press Enter. The pause exists because the next redeploy replaces the serving greeting that the Deploy check may read. |
| Task 3 — Deploy updates | Replaces `Hello World!` (or `Hello, World!`) in `main.py` with your exact target message via a Python exact-string replace, verifies by `grep`, redeploys, and polls `GET /` until the target message is served. |

APIs (`appengine.googleapis.com`, `cloudbuild.googleapis.com`) are handled check-first: the script lists enabled APIs, enables only if missing, and treats an enable-permission error as a warning and continues.

**Resume-safe:** rerunning detects what is actually serving. If the target message is already live, both deploys are skipped; if the default greeting is live, the first deploy is skipped. A rerun never recreates the App Engine app and never re-appends `max_instances`.

**Readiness classification:** HTTP 200 on `GET /` passes; an app-generated 404 with the version `SERVING` counts as "reached the app" (content is still verified separately); 401/403 fails as an identity/IAM block. On timeout the script prints versions, service describe, the last HTTP code/body, and the last 20 log lines. This logic was mock-tested before delivery (200→PASS, 404+SERVING→PASS, 403→FAIL).

## Known variants (additive — do not delete when updating)

| Variant | Distinguishing signs | Script handling |
|---|---|---|
| Current 3-task form (manual 2026-09-29) | Task 1 combines app init + download in Cloud Shell; region shown as a substituted value in Task 1; Task 2 note adds `max_instances: 1` and the PHP runtime note | Primary path above. |
| Older 4-task form | Task 1 = enable the App Engine Admin API; Task 2 = download on VM `lab-setup`; deploy region stated in the deploy task (seen: `us-central`, `us-east4`); target messages seen: `Welcome to this world!`, `Goodbye world!` | API step always runs check-first; if a `lab-setup` VM exists the script also clones the sample there (harmless on the current form); region/message prompts take whatever the panel shows. |
| Greeting spelling | Python sample returns `Hello World!`; some forms quote `Hello, World!` | The updater replaces either spelling; the serving check accepts either as the initial state. |

## Troubleshooting

- **Deploy check fails after the update redeploy** (checker read the new greeting): shift traffic back to the first version, check, then shift forward again:
  ```bash
  gcloud app versions list --service=default
  gcloud app services set-traffic default --splits=<FIRST_VERSION>=1
  # click Check my progress for the Deploy task, then:
  gcloud app services set-traffic default --splits=<NEW_VERSION>=1
  ```
- **App created in the wrong region:** an App Engine app's region cannot be changed. If the script printed a pre-existing region that differs from Task 1, the lab project was already initialized differently — end and restart the lab, then run the script before creating anything by hand.
- **Deploy fails mentioning runtime:** the script prints the `app.yaml` runtime it found. `python312`/`php83` are supported; if the sample ever ships an older runtime, the script bumps known deprecated ones automatically — read the deploy error, fix `runtime:` in `app.yaml`, rerun.
- **Instance quota errors on redeploy:** confirm `automatic_scaling: max_instances: 1` is in `app.yaml` (the script ensures it); old versions can be stopped from the App Engine Versions page if quota still blocks.
- **Poll times out but the browser shows the page:** rerun the script; resume detection reads the live greeting and skips finished deploys.

## Unverified (needs the live lab session)

- The exact region and target-message values for your instance (panel-substituted; the public lab text strips them) — the script prompts for both.
- Whether the Task 2 checker reads the live greeting (the pause covers this either way).
- Real deploy time and quota behaviour in the lab project.
