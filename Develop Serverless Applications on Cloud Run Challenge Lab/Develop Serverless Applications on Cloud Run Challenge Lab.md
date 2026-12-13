# Develop Serverless Applications on Cloud Run: Challenge Lab || GSP328 ||

Updated 2026-12-13 (`fix2-2026-12-13`) for the current lab version
(manual last updated 2026-11-20). The old script in this folder was
broken against the current lab:

- It deployed with service-name variables that were never set, so every
  `gcloud run deploy` ran without a service name.
- It cloned the public pet-theory repo; the lab now gives starter files
  in `gs://<PROJECT_ID>-assets/pet-theory` (repo is only a fallback).
- It never passed `--allow-unauthenticated` / `--no-allow-unauthenticated`.
- Task 3 never deleted the public billing service.
- Service accounts were created with the wrong display names
  ("Billing Service Account Cloud Run"); the current lab pre-provisions
  the accounts and asks you to **update** the display names to
  `Billing Service Cloud Run` and `Billing Service Cloud Run Invoker`.
- Tasks 5/7 never attached a service account, Task 6 never granted
  `roles/run.invoker`, and the production frontend never got the
  `BILLING_URL` env var its code requires.

Nothing to edit before running: Project ID, Region and every randomised
service / service-account name are asked with `read -p`. Enter accepts
the auto-detected default, but the defaults are the base names without
the random suffix — type the exact names from your lab tables
(e.g. `public-billing-service-461`).

## Run in Cloud Shell

Start the lab, open Cloud Shell, then:

```
curl -LO https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/refs/heads/main/Develop%20Serverless%20Applications%20on%20Cloud%20Run%20Challenge%20Lab/gsp328.sh
chmod +x gsp328.sh
grep -m1 "fix2-2026-12-13" gsp328.sh
./gsp328.sh
```

The grep must print the `fix2-2026-12-13` marker; if it prints nothing
you got a cached old copy — re-download with a cache-buster:
`curl -L -o gsp328.sh "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/refs/heads/main/Develop%20Serverless%20Applications%20on%20Cloud%20Run%20Challenge%20Lab/gsp328.sh?x=$RANDOM"`.

## Pause policy

Per the 12 Dec 2026 rule the script runs straight through and pauses
exactly **once**: after Tasks 1–2, before Task 3 deletes the public
billing service. Task 1 cannot be checked after that deletion, so the
pause tells you to click **Check my progress** for Task 1 (Task 2 can
be checked at the same time), then press Enter. All other tasks stay
checkable, so they are checked at the end from the script's final
summary. The script is idempotent — re-running rebuilds/redeploys the
same images and services; note a re-run redeploys the Task 1 public
service and pauses again before deleting it.

## What the script does, task by task

Provisioning: sets project + `run/region` (no `run/platform` — fully
managed is the default), validates the region against
`gcloud run regions list`, enables `run`, `cloudbuild`, `iam` and
`storage` APIs only if not already enabled (warn-and-continue if
enable is denied), and downloads
`gs://<PROJECT_ID>-assets/pet-theory` to `~/pet-theory`
(public repo clone only as a fallback). Images are built with Cloud
Build to `gcr.io/<PROJECT_ID>/...`, as the lab tables require.

### Task 1 — Enable a public service
Builds `pet-theory/lab07/unit-api-billing` as `billing-staging-api:0.1`,
deploys the Task 1 billing service `--allow-unauthenticated`, curls it
until HTTP 200.
**Check my progress: Deploy a Public Billing Service** (at the pause).

### Task 2 — Deploy a frontend service
Builds `staging-frontend-billing` as `frontend-staging:0.1`, deploys
`--allow-unauthenticated`, curls until HTTP 200.
**Check my progress: Deploy the Frontend Service** (pause or end).

### Task 3 — Deploy a private service
Deletes the Task 1 public billing service (waits until it disappears
from `gcloud run services list`), builds `staging-api-billing` as
`billing-staging-api:0.2`, deploys `--no-allow-unauthenticated`, sets
`BILLING_URL` and `SERVICE_URL` from the service URL, and curls it with
an identity token until HTTP 200.
**Check my progress: Deploy a Private Billing Service**.

### Task 4 — Create a billing service account
The account is pre-provisioned: the script validates the entered name
against `gcloud iam service-accounts list` and runs
`gcloud iam service-accounts update --display-name "Billing Service Cloud Run"`
(create only as a fallback if the name is not found).
**Check my progress: Create a Billing Service Account**.

### Task 5 — Deploy the billing service
Builds `prod-api-billing` as `billing-prod-api:0.1`, deploys
`--no-allow-unauthenticated --service-account <Task 4 account>`, curls
with an identity token until HTTP 200.
**Check my progress: Deploy the Billing Service**.

### Task 6 — Frontend service account
Updates the pre-provisioned frontend account's display name to
`Billing Service Cloud Run Invoker` and grants it `roles/run.invoker`
on the Task 5 billing service (`add-iam-policy-binding`), waiting
until the binding is visible in the service IAM policy.
**Check my progress: Create the Frontend Service Account**.

### Task 7 — Redeploy the frontend service
Builds `prod-frontend-billing` as `frontend-prod:0.1`, deploys
`--allow-unauthenticated --service-account <Task 6 account>
--set-env-vars BILLING_URL=<Task 5 URL>`, curls until HTTP 200, then
tests `POST /` (the frontend's call into the private billing service;
warn-only while IAM propagates). Open the printed frontend URL — it
should display billing data from the private service.
**Check my progress: Deploy the Frontend Service**.

## Notes / unverified placeholders

- **Region and all service / service-account names** are randomised
  per lab instance and only visible after Start Lab; the script asks
  for each one. Copy them exactly from the lab tables — the defaults
  lack the random suffix.
- The starter-files bucket `gs://<PROJECT_ID>-assets/pet-theory` is
  derived from the detected Project ID, exactly as the lab's
  provisioning step shows it.
- Task 7's assessment text says "Enable Authentication" but its table
  says `unauthenticated` and the final step opens the public UI; the
  script follows the table (`--allow-unauthenticated`). Authentication
  to the billing service is handled by the frontend's service account.
- If a check fails right after a step, wait 30s and retry once
  (activity-tracking lag), then re-run `./gsp328.sh`.


## fix2 (2026-12-13): Task 5 readiness + resume

`prod-api-billing/index.js` has **no `GET /` route** (it is commented out;
routes are `POST /`, `GET /billing`, `GET /billing/:ref`). Polling `GET /`
therefore returns Express `404 Cannot GET /` on a perfectly healthy service —
fix1 burned 180s on that and stopped before Task 6. Verified live 13/12/2026:
`billing-prod-service-923` Ready=True, authenticated `GET /` -> Express 404,
unauthenticated -> 403, and **Task 5 Check my progress passed** with that
deployment.

fix2 readiness for Task 5: authenticated `GET /billing` (expects 200), or
service `Ready=True` plus any authenticated app response that is not
401/403. On failure it prints the IAM policy and last 20 log lines.

Re-runs resume: if the private billing service exists and the public one is
already deleted, Tasks 1-3 and the pause are skipped; an already-Ready
`billing-prod-service` with image `billing-prod-api:0.1` is not rebuilt or
redeployed, so a re-run goes straight to Task 6 (frontend SA +
`roles/run.invoker` on the prod billing service) and Task 7 (frontend prod
deploy with `BILLING_URL` + frontend SA).

Manual Task 5 verification:

```bash
gcloud run services describe billing-prod-service-923 --region us-east1 \
  --format='value(status.conditions[0].status,status.url)'
PROD_BILLING_URL=$(gcloud run services describe billing-prod-service-923 \
  --region us-east1 --format='value(status.url)')
curl -s -o /dev/null -w '%{http_code}\n' \
  -H "Authorization: Bearer $(gcloud auth print-identity-token --audiences=$PROD_BILLING_URL)" \
  $PROD_BILLING_URL/billing
gcloud run services logs read billing-prod-service-923 --region us-east1 --limit 20
```
