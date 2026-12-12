# Develop Serverless Apps with Firebase: Challenge Lab || GSP344 ||

Updated 2026-12-12 (`fix1-2026-12-12`) for the current lab version
(manual last updated 2026-11-20):

- Starter files come from `gs://<PROJECT_ID>-lab-assets/lab06`
  (the script downloads them; public pet-theory repo is only a fallback).
- Images go to Artifact Registry repos `rest-api-repo` and
  `frontend-repo` — **not** `gcr.io` like the old script.
- Every Cloud Run service: `--allow-unauthenticated --max-instances=1`.
- Staging frontend is built **before** `app.js` is pointed at the REST
  API (staging serves the demo dataset), production after.
- Nothing to edit before running: Project ID and Region are asked with
  `read -p`, Enter accepts the auto-detected default. Region must match
  the location shown in the lab panel (Task 1 "Add location") — it
  differs per lab instance, so check the panel if detection is empty
  or looks wrong.

## Run in Cloud Shell

Start the lab, open Cloud Shell, then:

```
curl -LO https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/refs/heads/main/Develop%20Serverless%20Apps%20with%20Firebase%20Challenge%20Lab/gsp344.sh
chmod +x gsp344.sh
grep -m1 "fix1-2026-12-12" gsp344.sh
./gsp344.sh
```

The grep must print the `fix1-2026-12-12` marker; if it prints nothing
you got a cached old copy — re-download with a cache-buster
(`curl -LO "...gsp344.sh?x=$RANDOM"` won't save the right name, so use
`curl -L -o gsp344.sh "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/refs/heads/main/Develop%20Serverless%20Apps%20with%20Firebase%20Challenge%20Lab/gsp344.sh?x=$RANDOM"`).

The script pauses after every task with a
`>>> Check my progress: ... <<<` marker — click **Check my progress**
for that task in the lab panel, then press Enter to continue
(type `s` + Enter once to skip all remaining pauses).
The script is idempotent: re-running it reuses the existing Firestore
database, Artifact Registry repos, starter files and services.

## What the script does, task by task

### Task 1 - Create a Firestore database
Creates the `(default)` Firestore database, Native mode, Standard
edition, in the lab Region (skipped if it already exists), then waits
until it reports READY.
**Check my progress: Create a Firestore database**

### Task 2 - Import the database
In `pet-theory/lab06/firebase-import-csv/solution`:
`npm install`, then `node index.js netflix_titles_original.csv`.
If the import exits non-zero (a known cause is the script failing to
write a log entry with `logging.logEntries.create` denied after the
data was written), the script retries once and tells you to verify
collection `data` in the Firestore UI before continuing.
**Check my progress: Populate the Firestore database**

### Task 3 - Create the REST API
Creates Artifact Registry repo `rest-api-repo`, builds
`pet-theory/lab06/firebase-rest-api/solution-01` as
`<REGION>-docker.pkg.dev/<PROJECT_ID>/rest-api-repo/rest-api:0.1`,
deploys Cloud Run service `netflix-dataset-service`
(`--allow-unauthenticated --max-instances=1`) and curls it —
expected `{"status":"Netflix Dataset! Make a query."}`.
**Check my progress: Deploy and test the REST API**

### Task 4 - Configure Firestore API access
Builds `firebase-rest-api/solution-02` as `rest-api:0.2`, redeploys
`netflix-dataset-service`, curls `$SERVICE_URL/2019` — expected JSON
dataset of 2019 titles read from Firestore.
**Check my progress: Deploy and test the Rest API**

### Task 5 - Deploy the staging frontend
Creates Artifact Registry repo `frontend-repo`, builds
`pet-theory/lab06/firebase-frontend` **unmodified** (demo dataset
`data/netflix.json`) as `frontend-repo/frontend-staging:0.1`, deploys
`frontend-staging-service` with env var
`REST_API_SERVICE=<REST API URL>`, `--allow-unauthenticated
--max-instances=1`.
**Check my progress: Deploy the staging frontend**

### Task 6 - Deploy the production frontend
Edits `firebase-frontend/public/app.js` so
`const REST_API_SERVICE = "<SERVICE_URL>/2020";` (year appended, as
the lab requires; original kept as `app.js.orig`), builds
`frontend-repo/frontend-production:0.1`, deploys
`frontend-production-service` with the same env var and flags.
Open the printed production URL — it should list 2020 Netflix titles
fetched live from Firestore via the REST API.
**Check my progress: Deploy the production frontend**

## Notes / unverified placeholders

- **Region** is only visible in the lab panel after Start Lab; the
  script auto-detects from gcloud config and asks you to confirm.
  Firestore location, Artifact Registry and Cloud Run all use it.
- `REST_API_SERVICE` is set both in `app.js` (with `/2020`, per the
  lab) and as a Cloud Run env var (the lab table lists the field for
  both frontends); the env var alone does not change the static
  frontend behaviour.
- If Tasks 5/6 checks fail despite correct services, verify the
  images really are in `frontend-repo` (not `rest-api-repo`) and the
  services are in the lab Region with max instances = 1 — that is the
  most commonly reported mismatch for this lab.
