#!/bin/bash
# GSP080 - Deploy a Cloud Run Function via the Command Line
# helloPubSub | trigger-topic cf-demo | gen2 nodejs22

BLACK=$(tput setaf 0); RED=$(tput setaf 1); GREEN=$(tput setaf 2)
YELLOW=$(tput setaf 3); BLUE=$(tput setaf 4); MAGENTA=$(tput setaf 5)
CYAN=$(tput setaf 6); WHITE=$(tput setaf 7)
BOLD=$(tput bold); RESET=$(tput sgr0)

ok()   { echo "${GREEN}${BOLD}[OK]${RESET} $1"; }
fail() { echo "${RED}${BOLD}[FAIL]${RESET} $1"; }
info() { echo "${CYAN}[..]${RESET} $1"; }
skip() { echo "${YELLOW}[--]${RESET} $1"; }

export PROJECT_ID=$(gcloud config get-value project 2>/dev/null)
export DEVSHELL_PROJECT_ID="${DEVSHELL_PROJECT_ID:-$PROJECT_ID}"
info "PROJECT_ID=${PROJECT_ID}"

export REGION="${REGION:-$(gcloud compute project-info describe \
  --format='value(commonInstanceMetadata.items[google-compute-default-region])' 2>/dev/null)}"
if [ -z "${REGION}" ] || [ "${REGION}" = "(unset)" ]; then
  export REGION="${ZONE%-*}"
fi
if [ -z "${REGION}" ]; then
  fail "REGION not set. export REGION=<lab-region>"
  exit 1
fi
info "REGION=${REGION}"
gcloud config set run/region "${REGION}" --quiet >/dev/null 2>&1 || true

FUNC="nodejs-pubsub-function"
ENTRY="helloPubSub"
TOPIC="cf-demo"
STAGE_BUCKET="${PROJECT_ID}-bucket"
SA_NAME="cloudfunctionsa"
SA_EMAIL="${SA_NAME}@${PROJECT_ID}.iam.gserviceaccount.com"
WORKDIR="${HOME}/gcf_hello_world"
TEST_MSG="Cloud Function Gen2"

info "Enabling APIs..."
gcloud services enable \
  cloudfunctions.googleapis.com \
  cloudbuild.googleapis.com \
  run.googleapis.com \
  eventarc.googleapis.com \
  pubsub.googleapis.com \
  artifactregistry.googleapis.com \
  storage.googleapis.com \
  iam.googleapis.com \
  --quiet >/dev/null 2>&1 || true
ok "APIs enabled"

if gcloud storage buckets describe "gs://${STAGE_BUCKET}" >/dev/null 2>&1; then
  skip "bucket gs://${STAGE_BUCKET}"
else
  gcloud storage buckets create "gs://${STAGE_BUCKET}" --location="${REGION}" --quiet \
    && ok "bucket gs://${STAGE_BUCKET}" || fail "create bucket"
fi

if gcloud pubsub topics describe "${TOPIC}" >/dev/null 2>&1; then
  skip "topic ${TOPIC}"
else
  gcloud pubsub topics create "${TOPIC}" --quiet && ok "topic ${TOPIC}" || fail "create topic"
fi

if gcloud iam service-accounts describe "${SA_EMAIL}" >/dev/null 2>&1; then
  skip "SA ${SA_EMAIL}"
else
  gcloud iam service-accounts create "${SA_NAME}" \
    --display-name="Cloud Functions Service Account" --quiet \
    && ok "SA ${SA_EMAIL}" || fail "create SA"
fi
for ROLE in roles/run.invoker roles/eventarc.eventReceiver \
            roles/pubsub.subscriber roles/logging.logWriter roles/storage.objectViewer; do
  gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
    --member="serviceAccount:${SA_EMAIL}" --role="${ROLE}" \
    --condition=None --quiet >/dev/null 2>&1 || true
done
info "IAM roles for SA ensured"

info "Preparing source in ${WORKDIR}..."
mkdir -p "${WORKDIR}"
cat > "${WORKDIR}/index.js" <<'EOF'
const functions = require('@google-cloud/functions-framework');

functions.cloudEvent('helloPubSub', cloudEvent => {
  const base64name = cloudEvent.data.message.data;
  const name = base64name
    ? Buffer.from(base64name, 'base64').toString()
    : 'World';
  console.log(`Hello, ${name}!`);
});
EOF
cat > "${WORKDIR}/package.json" <<'EOF'
{
  "name": "gcf_hello_world",
  "version": "1.0.0",
  "main": "index.js",
  "scripts": {
    "start": "node index.js",
    "test": "echo \"No test specified\" && exit 0"
  },
  "dependencies": {
    "@google-cloud/functions-framework": "^3.0.0"
  }
}
EOF
ok "source files written"

info "Deploying ${FUNC} (gen2, nodejs22, topic=${TOPIC})..."
if gcloud functions describe "${FUNC}" --region="${REGION}" --gen2 >/dev/null 2>&1; then
  skip "function exists - updating"
fi
if gcloud functions deploy "${FUNC}" \
    --gen2 \
    --runtime=nodejs22 \
    --region="${REGION}" \
    --source="${WORKDIR}" \
    --entry-point="${ENTRY}" \
    --trigger-topic="${TOPIC}" \
    --stage-bucket="gs://${STAGE_BUCKET}" \
    --service-account="${SA_EMAIL}" \
    --allow-unauthenticated \
    --quiet; then
  ok "deployed ${FUNC}"
else
  fail "deploy ${FUNC}"
  exit 1
fi

gcloud functions describe "${FUNC}" --region="${REGION}" --gen2 \
  --format="yaml(name,state,serviceConfig.uri,buildConfig.entryPoint)" 2>/dev/null || true

info "Publishing test message to ${TOPIC}..."
gcloud pubsub topics publish "${TOPIC}" --message="${TEST_MSG}" --quiet \
  && ok "message published" || fail "publish"

info "Waiting 20s for execution + logs..."
sleep 20
gcloud functions logs read "${FUNC}" --region="${REGION}" --gen2 --limit=20 2>/dev/null || true

echo
echo "${YELLOW}${BOLD}==== Status ====${RESET}"
gcloud functions describe "${FUNC}" --region="${REGION}" --gen2 \
  --format="table(name,state)" 2>/dev/null || true
gcloud pubsub topics list --filter="name:${TOPIC}" \
  --format="table(name)" 2>/dev/null || true
echo
echo "${GREEN}${BOLD}Check: function ACTIVE + publish message → logs show 'Hello, Cloud Function Gen2!'${RESET}"
echo "${RED}${BOLD}Congratulations${RESET}" "${WHITE}${BOLD}for${RESET}" "${GREEN}${BOLD}Completing the Lab !!!${RESET}"

#-----------------------------------------------------end----------------------------------------------------------#
