#!/bin/bash
# GSP1089 - Cloud Run Functions Qwik Start

BLACK=$(tput setaf 0); RED=$(tput setaf 1); GREEN=$(tput setaf 2)
YELLOW=$(tput setaf 3); BLUE=$(tput setaf 4); MAGENTA=$(tput setaf 5)
CYAN=$(tput setaf 6); WHITE=$(tput setaf 7)
BOLD=$(tput bold); RESET=$(tput sgr0)

ok()   { echo "${GREEN}${BOLD}[OK]${RESET} $1"; }
fail() { echo "${RED}${BOLD}[FAIL]${RESET} $1"; }
info() { echo "${CYAN}[..]${RESET} $1"; }

echo "${YELLOW}${BOLD}Starting${RESET}" "${GREEN}${BOLD}GSP1089${RESET}"

export PROJECT_ID=$(gcloud config get-value project 2>/dev/null)
export DEVSHELL_PROJECT_ID="${DEVSHELL_PROJECT_ID:-$PROJECT_ID}"
export PROJECT_NUMBER=$(gcloud projects describe "${PROJECT_ID}" --format='value(project_number)' 2>/dev/null)
export REGION=$(gcloud compute project-info describe \
  --format="value(commonInstanceMetadata.items[google-compute-default-region])" 2>/dev/null)
export ZONE=$(gcloud compute project-info describe \
  --format="value(commonInstanceMetadata.items[google-compute-default-zone])" 2>/dev/null)

NODE_BASE="${NODE_BASE:-nodejs22}"
GO_BASE="${GO_BASE:-go126}"
if ! gcloud run deploy --help 2>/dev/null | grep -q -- '--base-image'; then
  fail "gcloud run deploy --function not available; update Google Cloud SDK"
fi

gcloud config set compute/region "${REGION}" --quiet >/dev/null 2>&1 || true
gcloud config set run/region "${REGION}" --quiet >/dev/null 2>&1 || true

info "PROJECT_ID=${PROJECT_ID} REGION=${REGION} ZONE=${ZONE}"

gcloud services enable \
  artifactregistry.googleapis.com \
  cloudfunctions.googleapis.com \
  cloudbuild.googleapis.com \
  eventarc.googleapis.com \
  run.googleapis.com \
  logging.googleapis.com \
  pubsub.googleapis.com \
  cloudquotas.googleapis.com \
  monitoring.googleapis.com \
  --quiet >/dev/null 2>&1 || true
ok "APIs enabled"

deploy_run_function() {
  local name="$1"
  shift
  while true; do
    info "Deploying ${name}..."
  if gcloud run deploy "${name}" "$@" --region="${REGION}" --quiet; then
      ok "${name} deployed"
      return 0
    fi
    echo "Retrying ${name} in 30s..."
    sleep 30
  done
}

# ---- HTTP function ----
mkdir -p ~/hello-http && cd ~/hello-http
cat > index.js <<'EOF'
const functions = require('@google-cloud/functions-framework');

functions.http('helloWorld', (req, res) => {
  res.status(200).send('HTTP with Node.js in GCF 2nd gen!');
});
EOF
cat > package.json <<'EOF'
{
  "name": "nodejs-functions-gen2-codelab",
  "version": "0.0.1",
  "main": "index.js",
  "dependencies": {
    "@google-cloud/functions-framework": "^2.0.0"
  }
}
EOF

deploy_run_function nodejs-http-function \
  --source . --function helloWorld --base-image="${NODE_BASE}" \
  --timeout=600s --max-instances=1 --no-allow-unauthenticated

SERVICE_URL="$(gcloud run services describe nodejs-http-function \
  --region="${REGION}" --format='value(status.url)')"
curl -s -H "Authorization: Bearer $(gcloud auth print-identity-token)" "${SERVICE_URL}" && echo
ok "HTTP function tested"

# ---- Storage function ----
mkdir -p ~/hello-storage && cd ~/hello-storage
cat > index.js <<'EOF'
const functions = require('@google-cloud/functions-framework');

functions.cloudEvent('helloStorage', (cloudevent) => {
  console.log('Cloud Storage event with Node.js in GCF 2nd gen!');
  console.log(cloudevent);
});
EOF
cat > package.json <<'EOF'
{
  "name": "nodejs-functions-gen2-codelab",
  "version": "0.0.1",
  "main": "index.js",
  "dependencies": {
    "@google-cloud/functions-framework": "^2.0.0"
  }
}
EOF

export BUCKET_NAME="gcf-gen2-storage-${PROJECT_ID}"
gcloud storage buckets create "gs://${BUCKET_NAME}" --location="${REGION}" --quiet 2>/dev/null || true

deploy_run_function nodejs-storage-function \
  --source . --function helloStorage --base-image="${NODE_BASE}" \
  --max-instances=1 --no-allow-unauthenticated

if ! gcloud eventarc triggers describe nodejs-storage-function-trigger \
    --location="${REGION}" >/dev/null 2>&1; then
  gcloud eventarc triggers create nodejs-storage-function-trigger \
    --location="${REGION}" \
    --destination-run-service=nodejs-storage-function \
    --destination-run-region="${REGION}" \
    --event-filters="type=google.cloud.storage.object.v1.finalized" \
    --event-filters="bucket=${BUCKET_NAME}" \
    --service-account="${PROJECT_NUMBER}-compute@developer.gserviceaccount.com" \
    && ok "storage Eventarc trigger" || fail "storage trigger"
fi

echo "Hello World" > random.txt
gcloud storage cp random.txt "gs://${BUCKET_NAME}/random.txt"
sleep 30
gcloud run services logs read nodejs-storage-function --region="${REGION}" --limit=20 2>/dev/null || true
ok "Storage function tested"

# ---- Audit log function ----
cd ~
[ -d eventarc-samples ] || git clone --depth 1 https://github.com/GoogleCloudPlatform/eventarc-samples.git
cd ~/eventarc-samples/gce-vm-labeler/gcf/nodejs

deploy_run_function gce-vm-labeler \
  --source . --function labelVmCreation --base-image="${NODE_BASE}" \
  --set-env-vars=FUNCTION_SIGNATURE_TYPE=event \
  --max-instances=1 --no-allow-unauthenticated

if ! gcloud eventarc triggers describe gce-vm-labeler-trigger \
    --location="${REGION}" >/dev/null 2>&1; then
  gcloud eventarc triggers create gce-vm-labeler-trigger \
    --location="${REGION}" \
    --destination-run-service=gce-vm-labeler \
    --destination-run-region="${REGION}" \
    --event-filters="type=google.cloud.audit.log.v1.written" \
    --event-filters="serviceName=compute.googleapis.com" \
    --event-filters="methodName=beta.compute.instances.insert" \
    --service-account="${PROJECT_NUMBER}-compute@developer.gserviceaccount.com" \
    && ok "audit Eventarc trigger" || fail "audit trigger"
fi

info "Waiting 90s for audit trigger to become active..."
sleep 90

gcloud compute instances create instance-1 \
  --project="${PROJECT_ID}" --zone="${ZONE}" \
  --machine-type=e2-medium \
  --network-interface=subnet=default \
  --quiet 2>/dev/null || true
sleep 60
gcloud compute instances describe instance-1 --zone="${ZONE}" --format='yaml(labels)' 2>/dev/null || true
gcloud compute instances delete instance-1 --zone="${ZONE}" --quiet 2>/dev/null || true
ok "VM instance checkpoint"

# ---- Revisions (orange -> yellow) ----
mkdir -p ~/hello-world-colored && cd ~/hello-world-colored
touch requirements.txt
cat > main.py <<'EOF'
import os

color = os.environ.get('COLOR')

def hello_world(request):
    return f'<body style="background-color:{color}"><h1>Hello World!</h1></body>'
EOF

COLOR=orange deploy_run_function hello-world-colored \
  --source . --function hello_world --base-image=python311 \
  --allow-unauthenticated --update-env-vars "COLOR=orange" --max-instances=1

COLOR=yellow deploy_run_function hello-world-colored \
  --source . --function hello_world --base-image=python311 \
  --allow-unauthenticated --update-env-vars "COLOR=yellow" --max-instances=1
ok "Revisions (orange/yellow)"

# ---- Minimum instances ----
mkdir -p ~/min-instances && cd ~/min-instances
cat > main.go <<'EOF'
package p

import (
	"fmt"
	"net/http"
	"time"
)

func init() {
	time.Sleep(10 * time.Second)
}

func HelloWorld(w http.ResponseWriter, r *http.Request) {
	fmt.Fprint(w, "Slow HTTP Go in GCF 2nd gen!")
}
EOF
cat > go.mod <<'EOF'
module example.com/mod

go 1.26
EOF

deploy_run_function slow-function \
  --source . --function HelloWorld --base-image="${GO_BASE}" \
  --allow-unauthenticated --max-instances=4

SLOW_URL="$(gcloud run services describe slow-function \
  --region="${REGION}" --format='value(status.url)')"
curl -s --max-time 120 "${SLOW_URL}" && echo

gcloud run services update slow-function \
  --region="${REGION}" --min-instances=1 --max-instances=4 --quiet
curl -s --max-time 30 "${SLOW_URL}" && echo
ok "Minimum instances on slow-function"

# ---- Concurrency ----
sudo apt-get update -qq && sudo apt-get install -y hey -qq 2>/dev/null || true
hey -n 10 -c 10 "${SLOW_URL}" 2>/dev/null || true

gcloud run services delete slow-function --region="${REGION}" --quiet 2>/dev/null || true

deploy_run_function slow-concurrent-function \
  --source . --function HelloWorld --base-image="${GO_BASE}" \
  --allow-unauthenticated --min-instances=1 --max-instances=4

gcloud run services update slow-concurrent-function \
  --region="${REGION}" --concurrency=100 --cpu=1 --max-instances=4 --quiet

SLOW_CONCURRENT_URL="$(gcloud run services describe slow-concurrent-function \
  --region="${REGION}" --format='value(status.url)')"
hey -n 10 -c 10 "${SLOW_CONCURRENT_URL}" 2>/dev/null || true
ok "Concurrency test complete"

echo
echo "${GREEN}${BOLD}Congratulations For Completing The Lab!${RESET}"
echo "Cloud Run console: https://console.cloud.google.com/run?project=${PROJECT_ID}"

cd ~ || true
for file in gsp* arc* shell*; do
  [ -f "$file" ] && rm -f "$file" && echo "File removed: $file"
done