#!/bin/bash
# Define color variables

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

echo "${BG_MAGENTA}${BOLD}Starting Execution${RESET}"

export PROJECT_ID=$(gcloud config get-value project)
export PROJECT_NUMBER=$(gcloud projects describe $PROJECT_ID \
    --format='value(projectNumber)')
export ZONE=$(gcloud compute project-info describe \
    --format="value(commonInstanceMetadata.items[google-compute-default-zone])")
export REGION=$(echo "$ZONE" | cut -d '-' -f 1-2)
export SCAN_LOCATION=${REGION%%-*}

SCAN_REPO=artifact-scanning-repo
PROD_REPO=artifact-prod-repo
IMAGE=sample-image
SCAN_IMAGE=$REGION-docker.pkg.dev/$PROJECT_ID/$SCAN_REPO/$IMAGE
PROD_IMAGE=$REGION-docker.pkg.dev/$PROJECT_ID/$PROD_REPO/$IMAGE
ATTESTOR_PATH=projects/$PROJECT_ID/attestors/vulnerability-attestor
KEY_VERSION_PATH=projects/$PROJECT_ID/locations/global/keyRings/binauthz-keys/cryptoKeys/lab-key/cryptoKeyVersions/1
CB_SA=${PROJECT_NUMBER}@cloudbuild.gserviceaccount.com
COMPUTE_SA=${PROJECT_NUMBER}-compute@developer.gserviceaccount.com
BINAUTHZ_SA=service-${PROJECT_NUMBER}@gcp-sa-binaryauthorization.iam.gserviceaccount.com

step() {
    echo
    echo "${BG_BLUE}${BOLD} $1 ${RESET}"
    echo
}

# ----------------------------------------------------------------- Task 1
step "Task 1: Enable APIs, sample app, Artifact Registry repos"

gcloud services enable \
    cloudkms.googleapis.com \
    run.googleapis.com \
    cloudbuild.googleapis.com \
    container.googleapis.com \
    containerregistry.googleapis.com \
    artifactregistry.googleapis.com \
    containerscanning.googleapis.com \
    ondemandscanning.googleapis.com \
    binaryauthorization.googleapis.com

mkdir -p sample-app && cd sample-app
gcloud storage cp gs://spls/gsp521/* .

gcloud artifacts repositories create $SCAN_REPO \
    --repository-format=docker \
    --location=$REGION \
    --description="Scanning repository" 2>/dev/null || true

gcloud artifacts repositories create $PROD_REPO \
    --repository-format=docker \
    --location=$REGION \
    --description="Production repository" 2>/dev/null || true

gcloud auth configure-docker $REGION-docker.pkg.dev --quiet

# ----------------------------------------------------------------- IAM
step "IAM for Cloud Build and Compute service accounts"

for ROLE in \
    roles/iam.serviceAccountUser \
    roles/ondemandscanning.admin \
    roles/binaryauthorization.attestorsViewer \
    roles/cloudkms.signerVerifier \
    roles/containeranalysis.notes.attacher \
    roles/run.admin \
    roles/artifactregistry.writer
do
    gcloud projects add-iam-policy-binding $PROJECT_ID \
        --member="serviceAccount:$CB_SA" \
        --role="$ROLE" --condition=None --quiet >/dev/null 2>&1 || true
done

gcloud projects add-iam-policy-binding $PROJECT_ID \
    --member="serviceAccount:$COMPUTE_SA" \
    --role="roles/cloudkms.signerVerifier" --condition=None --quiet >/dev/null 2>&1 || true

# ----------------------------------------------------------------- Task 2
step "Task 2: Basic Cloud Build pipeline (build + push to scanning repo)"

cat > cloudbuild.yaml <<EOF
steps:

- id: "build"
  name: 'gcr.io/cloud-builders/docker'
  args: ['build', '-t', '$SCAN_IMAGE:latest', '.']
  waitFor: ['-']

- id: "push"
  name: 'gcr.io/cloud-builders/docker'
  args: ['push', '$SCAN_IMAGE:latest']

images:
  - $SCAN_IMAGE:latest
EOF

gcloud builds submit

# ----------------------------------------------------------------- Task 3
step "Task 3: Attestor, KMS key, Binary Authorization policy"

cat > ./vulnerability_note.json <<EOF
{
  "attestation": {
    "hint": {
      "human_readable_name": "Container Vulnerabilities attestation authority"
    }
  }
}
EOF

NOTE_ID=vulnerability_note
curl -s -X POST \
    -H "Content-Type: application/json" \
    -H "Authorization: Bearer $(gcloud auth print-access-token)" \
    --data-binary @./vulnerability_note.json \
    "https://containeranalysis.googleapis.com/v1/projects/${PROJECT_ID}/notes/?noteId=${NOTE_ID}" >/dev/null

curl -s \
    -H "Authorization: Bearer $(gcloud auth print-access-token)" \
    "https://containeranalysis.googleapis.com/v1/projects/${PROJECT_ID}/notes/${NOTE_ID}" >/dev/null

ATTESTOR_ID=vulnerability-attestor
gcloud container binauthz attestors create $ATTESTOR_ID \
    --attestation-authority-note=$NOTE_ID \
    --attestation-authority-note-project=$PROJECT_ID 2>/dev/null || true

gcloud container binauthz attestors list

cat > ./iam_request.json <<EOF
{
  "resource": "projects/${PROJECT_ID}/notes/${NOTE_ID}",
  "policy": {
    "bindings": [
      {
        "role": "roles/containeranalysis.notes.occurrences.viewer",
        "members": [
          "serviceAccount:${BINAUTHZ_SA}"
        ]
      }
    ]
  }
}
EOF

curl -s -X POST \
    -H "Content-Type: application/json" \
    -H "Authorization: Bearer $(gcloud auth print-access-token)" \
    --data-binary @./iam_request.json \
    "https://containeranalysis.googleapis.com/v1/projects/${PROJECT_ID}/notes/${NOTE_ID}:setIamPolicy" >/dev/null

KEY_LOCATION=global
KEYRING=binauthz-keys
KEY_NAME=lab-key

gcloud kms keyrings create "$KEYRING" --location="$KEY_LOCATION" 2>/dev/null || true

gcloud kms keys create "$KEY_NAME" \
    --keyring="$KEYRING" --location="$KEY_LOCATION" \
    --purpose=asymmetric-signing \
    --default-algorithm="ec-sign-p256-sha256" 2>/dev/null || true

gcloud beta container binauthz attestors public-keys add \
    --attestor="$ATTESTOR_ID" \
    --keyversion-project="$PROJECT_ID" \
    --keyversion-location="$KEY_LOCATION" \
    --keyversion-keyring="$KEYRING" \
    --keyversion-key="$KEY_NAME" \
    --keyversion=1 2>/dev/null || true

cat > my_policy.yaml <<EOF
defaultAdmissionRule:
  enforcementMode: ENFORCED_BLOCK_AND_AUDIT_LOG
  evaluationMode: REQUIRE_ATTESTATION
  requireAttestationsBy:
    - $ATTESTOR_PATH
globalPolicyEvaluationMode: ENABLE
name: projects/$PROJECT_ID/policy
EOF

gcloud container binauthz policy import my_policy.yaml

# ----------------------------------------------------------------- Task 4a
step "Task 4a: Install custom binauthz-attestation build step"

git clone --depth 1 https://github.com/GoogleCloudPlatform/cloud-builders-community.git
cd cloud-builders-community/binauthz-attestation
gcloud builds submit . --config cloudbuild.yaml
cd ../..
rm -rf cloud-builders-community

# ----------------------------------------------------------------- Task 4b
step "Task 4b: Full pipeline with scan + sign (build FAILS on CRITICAL - expected)"

cd sample-app

cat > cloudbuild.yaml <<EOF
steps:

- id: "build"
  name: 'gcr.io/cloud-builders/docker'
  args: ['build', '-t', '$SCAN_IMAGE:latest', '.']
  waitFor: ['-']

- id: "push"
  name: 'gcr.io/cloud-builders/docker'
  args: ['push', '$SCAN_IMAGE:latest']

- id: scan
  name: 'gcr.io/cloud-builders/gcloud'
  entrypoint: 'bash'
  args:
  - '-c'
  - |
    (gcloud artifacts docker images scan \\
    $SCAN_IMAGE:latest \\
    --location $SCAN_LOCATION \\
    --format="value(response.scan)") > /workspace/scan_id.txt

- id: severity check
  name: 'gcr.io/cloud-builders/gcloud'
  entrypoint: 'bash'
  args:
  - '-c'
  - |
    gcloud artifacts docker images list-vulnerabilities \$(cat /workspace/scan_id.txt) \\
    --format="value(vulnerability.effectiveSeverity)" | if grep -Fxq CRITICAL; \\
    then echo "Failed vulnerability check for CRITICAL level" && exit 1; else echo \\
    "No CRITICAL vulnerability found, congrats !" && exit 0; fi

- id: 'create-attestation'
  name: 'gcr.io/${PROJECT_ID}/binauthz-attestation:latest'
  args:
    - '--artifact-url'
    - '$SCAN_IMAGE:latest'
    - '--attestor'
    - '$ATTESTOR_PATH'
    - '--keyversion'
    - '$KEY_VERSION_PATH'

- id: "push-to-prod"
  name: 'gcr.io/cloud-builders/docker'
  args:
    - 'tag'
    - '$SCAN_IMAGE:latest'
    - '$PROD_IMAGE:latest'

- id: "push-to-prod-final"
  name: 'gcr.io/cloud-builders/docker'
  args: ['push', '$PROD_IMAGE:latest']

- id: 'create-attestation-prod'
  name: 'gcr.io/${PROJECT_ID}/binauthz-attestation:latest'
  args:
    - '--artifact-url'
    - '$PROD_IMAGE:latest'
    - '--attestor'
    - '$ATTESTOR_PATH'
    - '--keyversion'
    - '$KEY_VERSION_PATH'

- id: 'deploy-to-cloud-run'
  name: 'gcr.io/cloud-builders/gcloud'
  entrypoint: 'bash'
  args:
  - '-c'
  - |
    gcloud run deploy auth-service --image=$PROD_IMAGE:latest \\
    --binary-authorization=default --region=$REGION --allow-unauthenticated

images:
  - $SCAN_IMAGE:latest
EOF

if gcloud builds submit; then
    echo "${YELLOW}Build succeeded unexpectedly - expected CRITICAL failure at severity check${RESET}"
else
    echo "${GREEN}Build failed at severity check as expected (Task 4 checkpoint)${RESET}"
fi

# ----------------------------------------------------------------- Task 5
step "Task 5: Fix Dockerfile (python:3.12-slim) and rebuild"

cat > ./Dockerfile <<'EOF'
FROM python:3.12-slim

# App
WORKDIR /app
COPY . ./

RUN pip3 install Flask==3.0.3
RUN pip3 install gunicorn==23.0.0
RUN pip3 install Werkzeug==3.0.4

CMD exec gunicorn --bind :$PORT --workers 1 --threads 8 main:app
EOF

gcloud builds submit

gcloud beta run services add-iam-policy-binding auth-service \
    --region=$REGION --member=allUsers --role=roles/run.invoker --quiet

SERVICE_URL=$(gcloud run services describe auth-service \
    --region=$REGION --format='value(status.url)')
echo "${CYAN}Cloud Run URL: $SERVICE_URL${RESET}"
curl -s "$SERVICE_URL" >/dev/null && echo "${GREEN}Service is responding${RESET}"

echo "${BG_RED}${BOLD}Congratulations For Completing The Lab !!!${RESET}"

#-----------------------------------------------------end----------------------------------------------------------#
