#!/bin/bash
# GSP517 - Develop GenAI Apps with Gemini and Streamlit: Challenge Lab
# Tasks 2-5, run in Cloud Shell. Task 1 (prompt notebook in Workbench)
# is done separately - see the .md guide in this folder.
# Variables are asked with read -p at runtime; nothing to edit beforehand.
set -euo pipefail

DEFAULT_PROJECT="${DEVSHELL_PROJECT_ID:-$(gcloud config get-value project 2>/dev/null || true)}"
read -p "Project ID [${DEFAULT_PROJECT}]: " PROJECT_ID
PROJECT_ID="${PROJECT_ID:-$DEFAULT_PROJECT}"

DEFAULT_REGION="$(gcloud compute project-info describe \
  --format='value(commonInstanceMetadata.items[google-compute-default-region])' 2>/dev/null || true)"
read -p "Region (lab region, e.g. us-central1) [${DEFAULT_REGION}]: " REGION
REGION="${REGION:-$DEFAULT_REGION}"

if [ -z "$PROJECT_ID" ] || [ -z "$REGION" ]; then
  echo "Project ID and Region are both required." >&2
  exit 1
fi

# Every alias the lab / chef.py has used across versions.
export PROJECT="$PROJECT_ID" GCP_PROJECT="$PROJECT_ID" GOOGLE_CLOUD_PROJECT="$PROJECT_ID"
export GCP_REGION="$REGION" GOOGLE_CLOUD_REGION="$REGION"
export GOOGLE_CLOUD_LOCATION="global"
AR_REPO='chef-repo'
SERVICE_NAME='chef-streamlit-app'
REPO_RAW="https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/refs/heads/main/Develop%20GenAI%20Apps%20with%20Gemini%20and%20Streamlit%20Challenge%20Lab"

echo "Project: $PROJECT_ID  Region: $REGION"
gcloud config set project "$PROJECT_ID"

# Qwiklabs pre-enables these APIs and the student account usually has no
# serviceusage.services.enable permission, so enabling must never be fatal:
# check what is already enabled, only try the missing ones, and continue
# with a warning if that fails. A genuinely missing API will surface as a
# clear error in the build/deploy step that actually needs it.
echo "Checking APIs..."
REQUIRED_APIS=(aiplatform.googleapis.com run.googleapis.com \
  cloudbuild.googleapis.com artifactregistry.googleapis.com)
ENABLED_APIS="$(gcloud services list --enabled --project="$PROJECT_ID" \
  --format='value(config.name)' 2>/dev/null || true)"
MISSING_APIS=()
for api in "${REQUIRED_APIS[@]}"; do
  if ! grep -qx "$api" <<<"$ENABLED_APIS"; then
    MISSING_APIS+=("$api")
  fi
done
if [ "${#MISSING_APIS[@]}" -eq 0 ]; then
  echo "All required APIs are already enabled."
else
  echo "APIs not listed as enabled: ${MISSING_APIS[*]}"
  echo "Trying to enable them (this may fail in Qwiklabs; continuing either way)..."
  gcloud services enable "${MISSING_APIS[@]}" --project="$PROJECT_ID" || \
    echo "Warning: could not enable APIs (no permission in Qwiklabs is normal;" \
         "they are usually pre-enabled). Continuing..."
fi

cd "$HOME"
if [ ! -d generative-ai ]; then
  git clone https://github.com/GoogleCloudPlatform/generative-ai.git
fi
cd generative-ai/gemini/sample-apps/gemini-streamlit-cloudrun

echo "Downloading updated chef.py / Dockerfile / requirements.txt from Labs-Solutions..."
curl -fsSL -o chef.py "$REPO_RAW/chef.py"
curl -fsSL -o Dockerfile "$REPO_RAW/Dockerfile"
curl -fsSL -o requirements.txt "$REPO_RAW/requirements.txt"

echo "Task 2: uploading chef.py to gs://${PROJECT_ID}-generative-ai/ ..."
gcloud storage cp chef.py "gs://${PROJECT_ID}-generative-ai/"
echo ">>> Check my progress: Task 2 (chef.py) <<<"

echo "Task 3: setting up venv and testing the app locally..."
python3 -m venv gemini-streamlit
# shellcheck disable=SC1091
source gemini-streamlit/bin/activate
python3 -m pip install -q -r requirements.txt
# Re-runs: stop a Streamlit left over from a previous run so port 8080 is free.
pkill -f "streamlit run chef.py" 2>/dev/null || true
sleep 1
nohup streamlit run chef.py \
  --browser.serverAddress=localhost \
  --server.enableCORS=false \
  --server.enableXsrfProtection=false \
  --server.port 8080 > streamlit.log 2>&1 &
STREAMLIT_OK=""
for i in $(seq 1 30); do
  if curl -fsS http://localhost:8080 >/dev/null 2>&1; then
    STREAMLIT_OK=1
    echo "Streamlit is responding on http://localhost:8080 (Web Preview port 8080)"
    break
  fi
  sleep 2
done
if [ -z "$STREAMLIT_OK" ]; then
  echo "Warning: Streamlit did not respond on port 8080 yet; see streamlit.log." \
       "Continuing to Task 4 - check Task 3 in the lab before relying on it."
fi
echo ">>> Check my progress: Task 3 (test application) <<<"

echo "Task 4: Artifact Registry repo + Cloud Build (takes several minutes)..."
if ! gcloud artifacts repositories describe "$AR_REPO" --location="$REGION" >/dev/null 2>&1; then
  # Tolerate "already exists" (re-run / race): only fail if it still isn't there.
  gcloud artifacts repositories create "$AR_REPO" \
    --location="$REGION" --repository-format=Docker || \
    gcloud artifacts repositories describe "$AR_REPO" --location="$REGION" >/dev/null
fi
gcloud builds submit --tag "$REGION-docker.pkg.dev/$PROJECT_ID/$AR_REPO/$SERVICE_NAME"
echo ">>> Check my progress: Task 4 (Dockerfile / Artifact Registry) <<<"

echo "Task 5: deploying to Cloud Run..."
gcloud run deploy "$SERVICE_NAME" \
  --port=8080 \
  --image="$REGION-docker.pkg.dev/$PROJECT_ID/$AR_REPO/$SERVICE_NAME" \
  --allow-unauthenticated \
  --region="$REGION" \
  --platform=managed \
  --project="$PROJECT_ID" \
  --set-env-vars="GCP_PROJECT=$PROJECT_ID,GCP_REGION=$REGION,PROJECT=$PROJECT_ID,REGION=$REGION,GOOGLE_CLOUD_LOCATION=global"

CLOUD_RUN_URL="$(gcloud run services describe "$SERVICE_NAME" \
  --region="$REGION" --format='value(status.url)' 2>/dev/null || true)"
if [ -z "$CLOUD_RUN_URL" ]; then
  echo "Warning: could not read the Cloud Run URL; find $SERVICE_NAME in the" \
       "Cloud Run console for region $REGION."
fi
echo
echo "Cloud Run service: $CLOUD_RUN_URL"
echo "Open it, generate a recipe once, then:"
echo ">>> Check my progress: Task 5 (Cloud Run) <<<"
