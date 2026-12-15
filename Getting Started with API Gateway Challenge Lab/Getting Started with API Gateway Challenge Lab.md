# Deploy and Secure Serverless APIs with API Gateway: Challenge Lab || [ARC109](https://www.skills.google/focuses/61484?parent=catalog) ||

Course: [Deploy and Secure Serverless APIs with API Gateway (course 662)](https://www.skills.google/course_templates/662) — this script covers **only the challenge lab** (ARC109), not the other labs in the course.
Manual Last Updated October 13, 2026. Script marker: `arc109 fix6-2026-12-15`. fix6 puts the backend service account in the v1 top-level `gatewayServiceAccount` field (the v1 API has no `gatewayConfig`; that shape drew a live HTTP 400). fix5 corrects the REST API-config payload field name to `openapiDocuments` after a live HTTP 400, and makes every REST create fail fast on an error response instead of polling a resource that was never created. fix4 fixes a live failure from 15 Dec 2026: the direct-invoke helper ran inside `$(...)`, so the HTTP code it set never reached the caller and `set -u` stopped the script right after the function went ACTIVE; the helper now sets its results in the current shell. fix3 treats ALREADY_EXISTS on any create (API, config, gateway, topic, subscription, CLI and REST) as a resume success with real stderr printed, runtime-detects the functions-list regions flag and api-gateway create flags from `--help` (missing expected flags route creation to REST), and prints elapsed progress during deploy-retry waits.

## Panel values you must copy

| Value | Where to copy it from |
| --- | --- |
| `REGION` | Task 1 text ("called `gcfunction` in the ___ region") — same value as Task 2 **Location**. The script prompts for it (no default) and validates the format. Known forms: `us-east1`, `us-central1`; other regions follow the same prompt. |

Project ID is auto-detected from `gcloud config` and printed (prompted only if detection fails). Everything else is fixed by the lab: function `gcfunction` (Gen2, Node.js 22, public), API ID / Config Name / gateway `gcfunction-api`, display name `gcfunction API`, backend service account = Compute Engine default, topic `demo-topic`.

## Run the following commands in CloudShell

```bash
curl -LO https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/35753f1e52150bca61acbea3ccfa7bf3250cdc6c/Getting%20Started%20with%20API%20Gateway%20Challenge%20Lab/arc109.sh
grep -n "arc109 fix6-2026-12-15" arc109.sh
chmod +x arc109.sh
./arc109.sh
```

The grep must print the marker line before you run. If it prints nothing, you downloaded a stale/wrong file — delete it and re-download from the commit-pinned URL above.

## What the script does

- **Task 1** — Deploys Gen2 Cloud Run function `gcfunction` (Node.js 22, `--allow-unauthenticated`, entry point `helloHttp` via `@google-cloud/functions-framework`) returning `Hello World!`, polls until `ACTIVE`, and verifies the direct invoke.
- **Task 2** — Writes `openapispec.yaml` exactly as in the lab, with `x-google-backend.address` set to the deployed function's real URI (read back from `describe`, not guessed). Creates API `gcfunction-api`, config `gcfunction-api` (backend SA = Compute Engine default), and the gateway in your region. Polls gateway state until `ACTIVE` (bounded 20 min; lab says ~10 min), then polls the real route `GET https://<gateway-host>/gcfunction`:
  - `200` → pass.
  - `401/403` → auth/IAM still blocks → fail with gateway + function diagnostics (state, IAM policy, last logs).
  - `404` with gateway `ACTIVE` → gateway is serving but the route/backend mismatches → backend is verified directly, the route is retried for a real `200`, and only a persistently broken route enters the repair path below.
- **Task 3** — Creates topic `demo-topic` plus the default subscription `demo-topic-sub` (CLI topic creation makes no subscription, so the script creates it explicitly, matching the lab's "keep default subscription enabled"). Redeploys the function with the lab's exact `package.json`/`index.js` snippet (publishes `Hello from Cloud Run functions!`), invokes it **via the gateway**, and polls the subscription for the message (bounded 5 min, pulled **without ack** so the message stays for the checker).

The script runs straight through with **no pauses on the happy path**. The single pause is a `RECREATE` confirmation before deleting/recreating a gateway+config whose route stays `404` while `ACTIVE` (stale backend) — that delete blocks the Task 2 check until recreation finishes, so it never happens silently.

**Resume-safe:** rerunning detects a live `Hello World!` function (Task 1 done), a live `Message sent to Topic demo-topic!` function (Task 3 code done), existing API/config/gateway/topic/subscription, and skips finished steps.

**APIs** are checked first and enabled only if missing; a permission error warns and continues. IAM grants (Cloud Build → `roles/artifactregistry.writer`, runtime SA → `roles/pubsub.publisher`) are check-first and warn-continue. If `gcloud api-gateway` is missing in the lab CLI, the script prints the route and falls back to the API Gateway REST API for API/config/gateway creation and operation polling.

After the script finishes, click **Check my progress** for Task 1, Task 2, and Task 3 in order.

## Form variants (additive — record new ones here)

| Variant | Distinguishing values | Handling |
| --- | --- | --- |
| Region `us-east1` | Task 1/Task 2 Location = `us-east1` | Prompt `REGION=us-east1` |
| Region `us-central1` | Task 1/Task 2 Location = `us-central1` | Prompt `REGION=us-central1` |
| Other region | Any other region in Task 1 text | Same prompt; validated by format. Note: API Gateway only supports some locations — if gateway creation fails on location, check the task text again. |
| Old manual (pre-Oct 2026) | Entry point `helloWorld`, function shown as `GCFunction` | Superseded. Current manual uses `gcfunction` + `helloHttp` (functions-framework). Script follows the current manual; `helloWorld` handling was not kept because the checker follows the current task text. |

## Troubleshooting

- **Function deploy fails immediately** — lab note: Cloud Run Admin APIs may still be propagating. The script retries 3× with 45s waits, then prints function diagnostics.
- **Gateway stuck not ACTIVE** — script polls 20 min with state prints, then dumps gateway/config describe + recent operations.
- **Route returns 403** — IAM blocks the request (function not public, or backend SA issue). Script prints the function IAM policy; confirm `--allow-unauthenticated` took effect.
- **Route returns 404 while gateway ACTIVE** — stale API config backend. Script verifies the backend directly, retries, then offers the confirmed `RECREATE` repair.
- **No message in subscription** — script re-invokes the gateway while polling for 5 min, then prints function logs. Check the logs for publish errors (runtime SA needs Pub/Sub publish permission).

## Unverified (checked at run time in the lab session)

- Exact checker expectations for the gateway ID and the default subscription name (`demo-topic-sub`) — script uses the console-equivalent names; the lab text only fixes API ID/Config Name/display name/topic.
- Whether your instance's region is an API Gateway-supported location.
- `gcloud api-gateway` flag availability in the lab CLI version — script checks `--help` at run time and prints which route (CLI or REST fallback) it uses.
- Live behavior (deploy times, message latency) — all polls are bounded with diagnostics instead of fixed sleeps.
