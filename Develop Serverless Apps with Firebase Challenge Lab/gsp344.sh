#!/usr/bin/env bash
# GSP344 - Develop Serverless Apps with Firebase: Challenge Lab
# Updated for the current lab (manual last updated 2026-11-20):
# starter files from gs://<PROJECT>-lab-assets/lab06, Artifact Registry
# repos rest-api-repo + frontend-repo, --max-instances=1,
# --allow-unauthenticated on every Cloud Run service.
# Nothing to edit before running: values are asked with read -p and
# Enter accepts the auto-detected default.
set -uo pipefail

echo "=== GSP344 fix1-2026-12-12 ==="

trap 'echo "ERROR at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

SKIP_PAUSES=0
pause_check() {
  # $1 = task label printed as a Check my progress marker
  echo ""
  echo ">>> Check my progress: $1 <<<"
  if [ "$SKIP_PAUSES" = "1" ]; then
    return 0
  fi
  local ans=""
  read -r -p "Press Enter to continue (or type s + Enter to skip all remaining pauses): " ans || ans=""
  if [ "$ans" = "s" ] || [ "$ans" = "S" ]; then
    SKIP_PAUSES=1
    echo "Skipping remaining pauses."
  fi
}

# ---------------------------------------------------------------- inputs
DETECTED_PROJECT="$(gcloud config get-value project 2>/dev/null || true)"
if [ -z "$DETECTED_PROJECT" ] || [ "$DETECTED_PROJECT" = "(unset)" ]; then
  DETECTED_PROJECT="$(gcloud projects list --format='value(PROJECT_ID)' --filter='qwiklabs-gcp' 2>/dev/null | head -n 1 || true)"
fi
read -r -p "Project ID [${DETECTED_PROJECT}]: " INPUT_PROJECT || INPUT_PROJECT=""
PROJECT_ID="${INPUT_PROJECT:-$DETECTED_PROJECT}"
if [ -z "$PROJECT_ID" ]; then
  echo "ERROR: no Project ID. Copy it from the lab panel and re-run." >&2
  exit 1
fi

DETECTED_REGION="$(gcloud config get-value compute/region 2>/dev/null || true)"
if [ -z "$DETECTED_REGION" ] || [ "$DETECTED_REGION" = "(unset)" ]; then
  DETECTED_REGION="$(gcloud config get-value run/region 2>/dev/null || true)"
fi
if [ -z "$DETECTED_REGION" ] || [ "$DETECTED_REGION" = "(unset)" ]; then
  DETECTED_REGION=""
fi
echo "Region = the location shown in the lab panel (Task 1 'Add location')."
read -r -p "Region [${DETECTED_REGION}]: " INPUT_REGION || INPUT_REGION=""
REGION="${INPUT_REGION:-$DETECTED_REGION}"
if [ -z "$REGION" ]; then
  echo "ERROR: no Region. Copy the location from the lab panel and re-run." >&2
  exit 1
fi

export PROJECT_ID REGION
export GOOGLE_CLOUD_PROJECT="$PROJECT_ID"
echo "Project: $PROJECT_ID"
echo "Region:  $REGION"
gcloud config set project "$PROJECT_ID" --quiet
gcloud config set run/region "$REGION" --quiet || true

# ---------------------------------------------------------------- APIs
echo ""
echo "=== Enabling required APIs (warn-and-continue) ==="
ENABLED="$(gcloud services list --enabled --project="$PROJECT_ID" --format='value(config.name)' 2>/dev/null || true)"
for api in firestore.googleapis.com run.googleapis.com artifactregistry.googleapis.com cloudbuild.googleapis.com; do
  if printf '%s\n' "$ENABLED" | grep -qx "$api"; then
    echo "Already enabled: $api"
  else
    echo "Enabling: $api"
    if ! gcloud services enable "$api" --project="$PROJECT_ID"; then
      echo "WARNING: could not enable $api (often serviceusage.services.enable" >&2
      echo "         permission denied in Qwiklabs). Continuing - it may" >&2
      echo "         already be enabled by the lab provisioning." >&2
    fi
  fi
done

# ---------------------------------------------------------------- starter files
echo ""
echo "=== Downloading lab starter files ==="
mkdir -p "$HOME/pet-theory"
if [ -d "$HOME/pet-theory/lab06/firebase-import-csv/solution" ]; then
  echo "Starter files already present at ~/pet-theory/lab06 - reusing."
else
  echo "Copying gs://${PROJECT_ID}-lab-assets/lab06 ..."
  if ! gcloud storage cp -r "gs://${PROJECT_ID}-lab-assets/lab06" "$HOME/pet-theory/"; then
    echo "WARNING: lab-assets bucket copy failed. Falling back to the" >&2
    echo "         public pet-theory repo (same lab06 layout)." >&2
    if [ ! -d "$HOME/pet-theory/.git" ]; then
      rm -rf "$HOME/pet-theory"
      git clone https://github.com/rosera/pet-theory.git "$HOME/pet-theory"
    fi
  fi
fi
for d in firebase-import-csv/solution firebase-rest-api/solution-01 \
         firebase-rest-api/solution-02 firebase-frontend firebase-frontend/public; do
  if [ ! -d "$HOME/pet-theory/lab06/$d" ]; then
    echo "ERROR: expected directory missing: ~/pet-theory/lab06/$d" >&2
    echo "List what was downloaded with: ls -R ~/pet-theory | head -50" >&2
    exit 1
  fi
done
echo "Starter files OK."

# ---------------------------------------------------------------- Task 1
echo ""
echo "=== Task 1: Create Firestore database (Native mode, Standard edition) in $REGION ==="
if gcloud firestore databases describe --database='(default)' \
     --project="$PROJECT_ID" >/dev/null 2>&1; then
  echo "Firestore (default) database already exists - skipping create."
else
  if ! gcloud firestore databases create --database='(default)' \
        --location="$REGION" --type=firestore-native --edition=standard \
        --project="$PROJECT_ID"; then
    echo "Create with --edition=standard failed; retrying without --edition ..."
    gcloud firestore databases create --database='(default)' \
      --location="$REGION" --type=firestore-native --project="$PROJECT_ID" || {
        echo "WARNING: create returned an error - it may already exist." >&2
        echo "         Verifying with describe ..." >&2
        gcloud firestore databases describe --database='(default)' \
          --project="$PROJECT_ID" || exit 1
      }
  fi
fi
echo "Waiting for Firestore database to be ready ..."
ELAPSED=0
while [ "$ELAPSED" -lt 300 ]; do
  STATE="$(gcloud firestore databases describe --database='(default)' \
    --project="$PROJECT_ID" --format='value(state)' 2>/dev/null || true)"
  echo "  state=${STATE:-unknown} (${ELAPSED}s elapsed)"
  case "$STATE" in
    READY|"") break ;;
  esac
  sleep 10
  ELAPSED=$((ELAPSED + 10))
done
pause_check "Task 1 - Create a Firestore database"

# ---------------------------------------------------------------- Task 2
echo ""
echo "=== Task 2: Import Netflix CSV into Firestore ==="
cd "$HOME/pet-theory/lab06/firebase-import-csv/solution" || exit 1
if [ ! -f netflix_titles_original.csv ]; then
  echo "ERROR: netflix_titles_original.csv not found in $(pwd)" >&2
  ls -la >&2
  exit 1
fi
echo "npm install ..."
npm install
echo "node index.js netflix_titles_original.csv ..."
if ! node index.js netflix_titles_original.csv; then
  echo "WARNING: import exited non-zero. A known cause is the script" >&2
  echo "         failing to write a log entry (logging.logEntries.create" >&2
  echo "         denied) after the data was already written. Retrying once ..." >&2
  if ! node index.js netflix_titles_original.csv; then
    echo "WARNING: import failed again. Open Firestore in the Console and" >&2
    echo "         check collection 'data' has documents before continuing." >&2
    read -r -p "Press Enter to continue anyway, or Ctrl+C to stop: " _ || true
  fi
fi
echo "Verify in the Firestore UI: collection 'data' should contain documents."
pause_check "Task 2 - Populate the Firestore database"

# ---------------------------------------------------------------- helpers
ensure_repo() {
  # $1 = Artifact Registry repository name
  if gcloud artifacts repositories describe "$1" --location="$REGION" \
       --project="$PROJECT_ID" >/dev/null 2>&1; then
    echo "Artifact Registry repo already exists: $1"
  else
    echo "Creating Artifact Registry repo: $1 ($REGION)"
    gcloud artifacts repositories create "$1" \
      --repository-format=docker --location="$REGION" \
      --project="$PROJECT_ID" || {
        echo "WARNING: create $1 failed - verifying it exists ..." >&2
        gcloud artifacts repositories describe "$1" --location="$REGION" \
          --project="$PROJECT_ID" || exit 1
      }
  fi
}

build_and_deploy() {
  # $1 = source dir, $2 = image (repo/name:tag), $3 = Cloud Run service
  # $4 = optional extra deploy args (e.g. --set-env-vars=...)
  local src="$1" image="$2" service="$3" extra="${4:-}"
  local full_image="${REGION}-docker.pkg.dev/${PROJECT_ID}/${image}"
  echo "Building $full_image from $src ..." >&2
  ( cd "$src" && gcloud builds submit --tag "$full_image" \
      --project="$PROJECT_ID" . ) >&2 || return 1
  echo "Deploying Cloud Run service $service ..." >&2
  # shellcheck disable=SC2086
  gcloud run deploy "$service" --image="$full_image" --region="$REGION" \
    --allow-unauthenticated --max-instances=1 --project="$PROJECT_ID" \
    --quiet $extra >&2 || return 1
  gcloud run services describe "$service" --region="$REGION" \
    --project="$PROJECT_ID" --format='value(status.url)'
}

require_url() {
  # $1 = URL, $2 = label; fail loudly instead of continuing with empty URL
  if [ -z "$1" ]; then
    echo "ERROR: $2 deploy produced no service URL - see errors above." >&2
    exit 1
  fi
}

curl_retry() {
  # $1 = URL; prints body, retries a few times for cold start
  local url="$1" i=1
  while [ "$i" -le 6 ]; do
    echo "curl $url (attempt $i)"
    if curl -sS --max-time 30 "$url"; then
      echo ""
      return 0
    fi
    echo "  (not responding yet, waiting 10s)"
    sleep 10
    i=$((i + 1))
  done
  echo "WARNING: $url did not respond after retries." >&2
  return 0
}

# ---------------------------------------------------------------- Task 3
echo ""
echo "=== Task 3: Create the REST API (rest-api:0.1) ==="
ensure_repo rest-api-repo
SERVICE_URL="$(build_and_deploy \
  "$HOME/pet-theory/lab06/firebase-rest-api/solution-01" \
  "rest-api-repo/rest-api:0.1" netflix-dataset-service | tail -n 1)"
require_url "$SERVICE_URL" "netflix-dataset-service (0.1)"
echo "SERVICE_URL=$SERVICE_URL"
curl_retry "$SERVICE_URL"
echo 'Expected: {"status":"Netflix Dataset! Make a query."}'
pause_check "Task 3 - Deploy and test the REST API"

# ---------------------------------------------------------------- Task 4
echo ""
echo "=== Task 4: Configure Firestore API access (rest-api:0.2) ==="
SERVICE_URL="$(build_and_deploy \
  "$HOME/pet-theory/lab06/firebase-rest-api/solution-02" \
  "rest-api-repo/rest-api:0.2" netflix-dataset-service | tail -n 1)"
require_url "$SERVICE_URL" "netflix-dataset-service (0.2)"
echo "SERVICE_URL=$SERVICE_URL"
curl_retry "$SERVICE_URL/2019" | head -c 1000
echo ""
echo "Expected: JSON dataset of 2019 titles from Firestore."
pause_check "Task 4 - Deploy and test the Rest API"

# ---------------------------------------------------------------- Task 5
echo ""
echo "=== Task 5: Deploy the staging frontend (demo dataset) ==="
ensure_repo frontend-repo
# Staging must be built BEFORE app.js is pointed at the REST API:
# it serves the bundled demo dataset (data/netflix.json).
STAGING_URL="$(build_and_deploy \
  "$HOME/pet-theory/lab06/firebase-frontend" \
  "frontend-repo/frontend-staging:0.1" frontend-staging-service \
  "--set-env-vars=REST_API_SERVICE=${SERVICE_URL}" | tail -n 1)"
require_url "$STAGING_URL" "frontend-staging-service"
echo "Staging URL: $STAGING_URL"
curl_retry "$STAGING_URL" | head -c 500
echo ""
pause_check "Task 5 - Deploy the staging frontend"

# ---------------------------------------------------------------- Task 6
echo ""
echo "=== Task 6: Deploy the production frontend (real REST API data) ==="
APP_JS="$HOME/pet-theory/lab06/firebase-frontend/public/app.js"
if [ ! -f "$APP_JS" ]; then
  echo "ERROR: $APP_JS not found." >&2
  exit 1
fi
[ -f "$APP_JS.orig" ] || cp "$APP_JS" "$APP_JS.orig"
if grep -q "REST_API_SERVICE = \"${SERVICE_URL}/2020\"" "$APP_JS"; then
  echo "app.js already points at ${SERVICE_URL}/2020 - no edit needed."
else
  # Restore the pristine file first so re-runs stay idempotent, then
  # replace the demo-dataset line (any quote style) with the REST API URL
  # including the year, as the lab requires.
  cp "$APP_JS.orig" "$APP_JS"
  if grep -Eq 'REST_API_SERVICE[[:space:]]*=' "$APP_JS"; then
    sed -i -E "s#^([[:space:]]*(const|let|var)[[:space:]]+)?REST_API_SERVICE[[:space:]]*=.*#const REST_API_SERVICE = \"${SERVICE_URL}/2020\";#" "$APP_JS"
  else
    sed -i "1i const REST_API_SERVICE = \"${SERVICE_URL}/2020\";" "$APP_JS"
  fi
fi
echo "app.js REST_API_SERVICE line now:"
grep -n "REST_API_SERVICE" "$APP_JS" || true

PROD_URL="$(build_and_deploy \
  "$HOME/pet-theory/lab06/firebase-frontend" \
  "frontend-repo/frontend-production:0.1" frontend-production-service \
  "--set-env-vars=REST_API_SERVICE=${SERVICE_URL}" | tail -n 1)"
require_url "$PROD_URL" "frontend-production-service"
echo "Production URL: $PROD_URL"
curl_retry "$PROD_URL" | head -c 500
echo ""
echo "Open the production URL in the browser: it should list Netflix"
echo "titles for 2020 fetched live from Firestore via the REST API."
pause_check "Task 6 - Deploy the production frontend"

echo ""
echo "=== GSP344 done ==="
echo "REST API:   $SERVICE_URL"
echo "Staging:    $STAGING_URL"
echo "Production: $PROD_URL"
