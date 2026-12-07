BLACK=`tput setaf 0`
RED=`tput setaf 1`
GREEN=`tput setaf 2`
YELLOW=`tput setaf 3`
BLUE=`tput setaf 4`
MAGENTA=`tput setaf 5`
CYAN=`tput setaf 6`
WHITE=`tput setaf 7`

BG_BLACK=`tput setab 0`
BG_RED=`tput setab 1`
BG_GREEN=`tput setab 2`
BG_YELLOW=`tput setab 3`
BG_BLUE=`tput setab 4`
BG_MAGENTA=`tput setab 5`
BG_CYAN=`tput setab 6`
BG_WHITE=`tput setab 7`

BOLD=`tput bold`
RESET=`tput sgr0`
#----------------------------------------------------start--------------------------------------------------#

echo "${YELLOW}${BOLD}Starting${RESET}" "${GREEN}${BOLD}Execution${RESET}"

export PROJECT_ID=$(gcloud config get-value project 2>/dev/null)
gcloud services enable appengine.googleapis.com storage.googleapis.com \
  vision.googleapis.com datastore.googleapis.com

# Task 1: Sample code
cd ~
rm -rf flex_and_vision
gcloud storage cp -r gs://spls/gsp023/flex_and_vision/ .
cd flex_and_vision

# Task 2: Authenticate API requests
# Lab pre-provisions qwiklab@${PROJECT_ID}.iam.gserviceaccount.com (scoped, no create/owner needed)
if ! gcloud iam service-accounts describe \
  "qwiklab@${PROJECT_ID}.iam.gserviceaccount.com" >/dev/null 2>&1; then
  gcloud iam service-accounts create qwiklab \
    --display-name "My qwiklab Service Account"
  gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
    --member "serviceAccount:qwiklab@${PROJECT_ID}.iam.gserviceaccount.com" \
    --role roles/owner
fi
rm -f ~/key.json
gcloud iam service-accounts keys create ~/key.json \
  --iam-account "qwiklab@${PROJECT_ID}.iam.gserviceaccount.com"
export GOOGLE_APPLICATION_CREDENTIALS="/home/${USER}/key.json"

# Task 3: Dependencies + App Engine app + bucket
python3 -m pip install -q -r requirements.txt

# AE_REGION from lab env if provided; else create only if missing
if [ -z "$AE_REGION" ]; then
  AE_REGION=$(gcloud app describe --format='value(locationId)' 2>/dev/null || true)
fi
if ! gcloud app describe >/dev/null 2>&1; then
  if [ -n "$AE_REGION" ]; then
    gcloud app create --region="$AE_REGION" --quiet
  else
    gcloud app create --region=us-central --quiet
  fi
fi

export CLOUD_STORAGE_BUCKET=${PROJECT_ID}
if ! gcloud storage buckets describe "gs://${PROJECT_ID}" >/dev/null 2>&1; then
  gcloud storage buckets create "gs://${PROJECT_ID}"
fi

# Run the Application (checkpoint) - start local app, upload a face photo, verify, stop
python main.py >/tmp/gsp023-local.log 2>&1 &
LOCAL_PID=$!
LOCAL_UP=0
for i in $(seq 1 45); do
  if curl -sf --max-time 2 http://127.0.0.1:8080/ >/dev/null 2>&1; then
    echo "${GREEN}Local app is up on :8080${RESET}"
    LOCAL_UP=1
    break
  fi
  sleep 1
done

if [ "$LOCAL_UP" = "1" ]; then
  # Face image for Vision/Datastore upload path (same as manual Choose File + Submit)
  FACE_IMG="/tmp/gsp023-face.jpg"
  if [ ! -f "$FACE_IMG" ]; then
    curl -fsSL -o "$FACE_IMG" \
      "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Deploy%20a%20Python%20App%20to%20App%20Engine%20Flexible%20Environment/Sundar.jpg" \
      || curl -fsSL -o "$FACE_IMG" \
      "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Deploying%20a%20Python%20Flask%20Web%20Application%20to%20App%20Engine%20Flexible/Sundar.jpg" \
      || true
  fi

  if [ -s "$FACE_IMG" ]; then
    echo "${YELLOW}Uploading face photo via /upload_photo (Vision + GCS + Datastore)...${RESET}"
    UPLOAD_CODE=$(curl -sS -o /tmp/gsp023-upload.out -w '%{http_code}' \
      -F "file=@${FACE_IMG};type=image/jpeg" \
      -F "submit=Submit" \
      --max-time 60 \
      http://127.0.0.1:8080/upload_photo || true)
    echo "${CYAN}upload_photo HTTP $UPLOAD_CODE${RESET}"
    # Give Vision/GCS/Datastore a moment to finish
    sleep 5
    # Confirm homepage lists the uploaded entity (joy likelihood)
    if curl -sS --max-time 15 http://127.0.0.1:8080/ | grep -qiE 'Joy Likelihood|was uploaded|gsp023|Sundar|\.jpg'; then
      echo "${GREEN}Run the Application: upload verified on homepage${RESET}"
    else
      echo "${YELLOW}Homepage did not show entity yet - check /tmp/gsp023-upload.out and local log${RESET}"
      head -c 500 /tmp/gsp023-upload.out 2>/dev/null || true
      echo
    fi
  else
    echo "${YELLOW}No face image available - do manual upload (see lab md):${RESET}"
    echo "${YELLOW}  Web Preview :8080 -> Choose File -> Submit${RESET}"
  fi
else
  echo "${RED}Local app failed to start - see /tmp/gsp023-local.log${RESET}"
  tail -n 50 /tmp/gsp023-local.log 2>/dev/null || true
fi

kill "$LOCAL_PID" 2>/dev/null || true
wait "$LOCAL_PID" 2>/dev/null || true
# Free port 8080 for any later local runs
fuser -k 8080/tcp 2>/dev/null || true

# Task 5: app.yaml per current lab (python 3.12 / ubuntu22 / $PORT)
cat > app.yaml <<EOF
runtime: python
env: flex
entrypoint: gunicorn -b :\$PORT main:app

runtime_config:
  operating_system: "ubuntu22"
  runtime_version: "3.12"

env_variables:
  CLOUD_STORAGE_BUCKET: ${PROJECT_ID}

manual_scaling:
  instances: 1
EOF

gcloud config set app/cloud_build_timeout 1000

# Deploy (foreground - grader needs completed deploy)
echo "${YELLOW}Deploying to App Engine Flexible (up to ~10 minutes)...${RESET}"
gcloud app deploy --quiet

echo "${CYAN}App URL: https://${PROJECT_ID}.appspot.com${RESET}"
gcloud app describe --format='value(defaultHostName)' 2>/dev/null | sed 's|^|https://|'

echo "${RED}${BOLD}Congratulations${RESET}" "${WHITE}${BOLD}for${RESET}" "${GREEN}${BOLD}Completing the Lab !!!${RESET}"

#-----------------------------------------------------end----------------------------------------------------------#
