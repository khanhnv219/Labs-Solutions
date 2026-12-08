#!/bin/bash
# GSP081 - Deploy a Cloud Run Function via the Google Cloud Console
# HTTP function GCFunction | gen2 | max-instances 5 | nodejs22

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
  fail "REGION not set. export REGION=<lab-region>"
  exit 1
fi
info "REGION=${REGION}"
gcloud config set run/region "${REGION}" --quiet >/dev/null 2>&1 || true

FUNC="GCFunction"
STAGE_BUCKET="${PROJECT_ID}"
WORKDIR="${HOME}/gcfunction-src"

info "Enabling APIs..."
gcloud services enable \
  cloudfunctions.googleapis.com \
  cloudbuild.googleapis.com \
  run.googleapis.com \
  eventarc.googleapis.com \
  artifactregistry.googleapis.com \
  storage.googleapis.com \
  --quiet >/dev/null 2>&1 || true
ok "APIs enabled"

info "Ensuring stage bucket gs://${STAGE_BUCKET}..."
if gcloud storage buckets describe "gs://${STAGE_BUCKET}" >/dev/null 2>&1; then
  skip "bucket exists"
else
  gcloud storage buckets create "gs://${STAGE_BUCKET}" --location="${REGION}" --quiet \
    && ok "bucket created" || fail "create bucket"
fi

info "Ensuring gcf-admin-robot has artifactregistry.reader..."
PROJECT_NUMBER=$(gcloud projects describe "${PROJECT_ID}" --format='value(projectNumber)' 2>/dev/null)
SA_EMAIL="service-${PROJECT_NUMBER}@gcf-admin-robot.iam.gserviceaccount.com"
if gcloud projects get-iam-policy "${PROJECT_ID}" \
    --flatten="bindings[].members" \
    --filter="bindings.members:${SA_EMAIL} AND bindings.role:roles/artifactregistry.reader" \
    --format="value(bindings.role)" 2>/dev/null | grep -q artifactregistry; then
  skip "IAM binding exists"
else
  gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
    --member="serviceAccount:${SA_EMAIL}" \
    --role="roles/artifactregistry.reader" \
    --condition=None --quiet >/dev/null \
    && ok "IAM binding added" || fail "IAM binding"
fi

info "Preparing source in ${WORKDIR}..."
mkdir -p "${WORKDIR}"
cat > "${WORKDIR}/index.js" <<'EOF'
exports.GCFunction = (req, res) => {
  let message = req.query.message || req.body.message || 'Hey There !';
  res.status(200).send(message);
};
EOF
cat > "${WORKDIR}/package.json" <<'EOF'
{
  "name": "sample-http",
  "version": "0.0.1",
  "main": "index.js",
  "dependencies": {
    "express": "^4.18.2"
  }
}
EOF
ok "source files written"

info "Deploying ${FUNC} (gen2 HTTP, max-instances=5, nodejs22)..."
if gcloud functions describe "${FUNC}" --region="${REGION}" --gen2 >/dev/null 2>&1; then
  skip "function exists - updating"
fi
if gcloud functions deploy "${FUNC}" \
    --gen2 \
    --region="${REGION}" \
    --runtime=nodejs22 \
    --source="${WORKDIR}" \
    --entry-point=GCFunction \
    --trigger-http \
    --allow-unauthenticated \
    --max-instances=5 \
    --quiet; then
  ok "deployed ${FUNC}"
else
  fail "deploy ${FUNC}"
  # retry once after ensuring SA binding (common race)
  sleep 10
  gcloud functions deploy "${FUNC}" \
    --gen2 \
    --region="${REGION}" \
    --runtime=nodejs22 \
    --source="${WORKDIR}" \
    --entry-point=GCFunction \
    --trigger-http \
    --allow-unauthenticated \
    --max-instances=5 \
    --quiet \
    && ok "deployed ${FUNC} (retry)" || { fail "deploy still failing"; exit 1; }
fi

gcloud functions describe "${FUNC}" --region="${REGION}" --gen2 \
  --format="yaml(name,state,serviceConfig.uri,serviceConfig.maxInstanceCount)" 2>/dev/null || true

info "Invoking function..."
URL=$(gcloud functions describe "${FUNC}" --region="${REGION}" --gen2 \
  --format="value(serviceConfig.uri)" 2>/dev/null)
if [ -n "${URL}" ]; then
  RESP=$(curl -sS -m 30 -X POST "${URL}" -H 'Content-Type: application/json' \
    -d '{"message":"Nice to Meet You !"}' 2>/dev/null || true)
  info "POST message → ${RESP:-empty}"
  RESP2=$(curl -sS -m 30 "${URL}?message=Stay%20Cool" 2>/dev/null || true)
  info "GET  message → ${RESP2:-empty}"
else
  gcloud functions call "${FUNC}" --region="${REGION}" --gen2 \
    --data='{"message":"Nice to Meet You !"}' 2>/dev/null || true
  gcloud functions call "${FUNC}" --region="${REGION}" --gen2 \
    --data='{"message":"Stay Cool"}' 2>/dev/null || true
fi

echo
echo "${YELLOW}${BOLD}==== Status ====${RESET}"
gcloud functions describe "${FUNC}" --region="${REGION}" --gen2 \
  --format="table(name,state,serviceConfig.maxInstanceCount)" 2>/dev/null || true
echo
echo "${GREEN}${BOLD}Check: HTTP function ACTIVE, max instances = 5, invoke returns message.${RESET}"
echo "${RED}${BOLD}Congratulations${RESET}" "${WHITE}${BOLD}for${RESET}" "${GREEN}${BOLD}Completing the Lab !!!${RESET}"

#-----------------------------------------------------end----------------------------------------------------------#
