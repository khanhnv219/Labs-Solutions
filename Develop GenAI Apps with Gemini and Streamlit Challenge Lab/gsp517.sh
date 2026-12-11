#!/bin/bash
# GSP517 - Develop GenAI Apps with Gemini and Streamlit: Challenge Lab
# Tasks 2-5, run in Cloud Shell. Task 1 (prompt notebook in Workbench)
# is done separately - see the .md guide in this folder.
# Variables are asked with read -p at runtime; nothing to edit beforehand.
set -euo pipefail
echo "gsp517.sh version: fix5-2026-12-11 (correct app dir generative-ai/gemini/sample-apps/gemini-streamlit-cloudrun)"
# Never exit silently: report the failing line/command.
trap 'echo "ERROR: script stopped at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

DEFAULT_PROJECT="${DEVSHELL_PROJECT_ID:-$(gcloud config get-value project 2>/dev/null || true)}"
read -p "Project ID [${DEFAULT_PROJECT}]: " PROJECT_ID || true
PROJECT_ID="${PROJECT_ID:-$DEFAULT_PROJECT}"

DEFAULT_REGION="$(gcloud compute project-info describe \
  --format='value(commonInstanceMetadata.items[google-compute-default-region])' 2>/dev/null || true)"
read -p "Region (lab region, e.g. us-central1) [${DEFAULT_REGION}]: " REGION || true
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

echo "API step done. Continuing to Task 2..."

# Correct lab app directory (user-confirmed 2026-12-11):
#   ~/generative-ai/gemini/sample-apps/gemini-streamlit-cloudrun
# Do NOT full git clone GoogleCloudPlatform/generative-ai here: it is a
# huge repo, the clone takes minutes with little output in Cloud Shell
# (looks like the script stopped right after the API step). Create the
# exact directory with mkdir -p instead and download chef.py /
# Dockerfile / requirements.txt from Labs-Solutions into it below.
APP_DIR="$HOME/generative-ai/gemini/sample-apps/gemini-streamlit-cloudrun"
echo "Preparing app folder: $APP_DIR"
mkdir -p "$APP_DIR"
cd "$APP_DIR"
echo "Working directory: $(pwd)"

echo "Downloading updated chef.py / Dockerfile / requirements.txt from Labs-Solutions..."
# Cache-bust query: raw.githubusercontent serves branch files with
# Cache-Control max-age=300, which can hand back a stale version.
CB="?v=$(date +%s)"
for f in chef.py Dockerfile requirements.txt; do
  echo "  downloading $f ..."
  curl -fsSL --retry 3 -o "$f" "$REPO_RAW/$f$CB"
  echo "  ok: $f ($(wc -c < "$f") bytes)"
done

echo "Task 2: uploading chef.py to gs://${PROJECT_ID}-generative-ai/ ..."
if ! gcloud storage cp chef.py "gs://${PROJECT_ID}-generative-ai/"; then
  echo "Warning: upload failed; bucket may not exist yet. Trying to create it..."
  gcloud storage buckets create "gs://${PROJECT_ID}-generative-ai" \
    --project="$PROJECT_ID" --location="$REGION" || true
  gcloud storage cp chef.py "gs://${PROJECT_ID}-generative-ai/" || \
    echo "Warning: chef.py upload still failed; continuing, but check Task 2 manually."
fi
echo "Task 2 upload step done."
echo ">>> Check my progress: Task 2 (chef.py) <<<"

echo "Task 3: setting up venv and testing the app locally..."
echo "Creating venv gemini-streamlit (may take a minute)..."
python3 -m venv gemini-streamlit
echo "venv ready."
# shellcheck disable=SC1091
source gemini-streamlit/bin/activate
echo "Installing requirements with pip (may take a few minutes, progress below)..."
python3 -m pip install -r requirements.txt
echo "pip install done."
# Re-runs: stop a Streamlit left over from a previous run so port 8080 is free.
pkill -f "streamlit run chef.py" 2>/dev/null || true
sleep 1
# Cloud Shell Web Preview proxies port 8080 from a *.cloudshell.dev origin,
# so Streamlit rejects the WebSocket ("disallowed Origin or Host header")
# unless CORS/XSRF checks are off. Do NOT run `python3 chef.py` either:
# that is bare mode (missing ScriptRunContext warnings) and exits at once.
nohup streamlit run chef.py \
  --server.port=8080 \
  --server.address=0.0.0.0 \
  --server.headless=true \
  --server.enableCORS=false \
  --server.enableXsrfProtection=false > streamlit.log 2>&1 &
STREAMLIT_OK=""
for i in $(seq 1 30); do
  if curl -fsS http://localhost:8080 >/dev/null 2>&1; then
    STREAMLIT_OK=1
    echo "Streamlit is responding on http://localhost:8080 - open Web Preview > Preview on port 8080 to test it"
    break
  fi
  sleep 2
done
if [ -z "$STREAMLIT_OK" ]; then
  echo "Warning: Streamlit did not respond on port 8080 yet; see streamlit.log." \
       "Continuing to Task 4 - check Task 3 in the lab before relying on it."
fi
echo ">>> Check my progress: Task 3 (test application) <<<"

echo "Task 4: checking Artifact Registry repo $AR_REPO in $REGION..."
echo "Task 4: Artifact Registry repo + Cloud Build (takes several minutes)..."
if ! gcloud artifacts repositories describe "$AR_REPO" --location="$REGION" >/dev/null 2>&1; then
  # Tolerate "already exists" (re-run / race): only fail if it still isn't there.
  gcloud artifacts repositories create "$AR_REPO" \
    --location="$REGION" --repository-format=Docker || \
    gcloud artifacts repositories describe "$AR_REPO" --location="$REGION" >/dev/null
fi
echo "Task 4 build directory: $(pwd)"
ls -l
echo "Dockerfile being built:"
cat Dockerfile
# Always rebuild+push (even if repo/image already exist) so the image in
# Artifact Registry matches the current checker-friendly Dockerfile.
gcloud builds submit --tag "$REGION-docker.pkg.dev/$PROJECT_ID/$AR_REPO/$SERVICE_NAME:latest"
echo ">>> Check my progress: Task 4 (Dockerfile / Artifact Registry) <<<"

echo "Task 5: deploying to Cloud Run..."
gcloud run deploy "$SERVICE_NAME" \
  --port=8080 \
  --image="$REGION-docker.pkg.dev/$PROJECT_ID/$AR_REPO/$SERVICE_NAME:latest" \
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
