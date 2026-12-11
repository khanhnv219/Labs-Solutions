#!/bin/bash
# GSP008 - Rent-a-VM to Process Earthquake Data

RED=$(tput setaf 1); GREEN=$(tput setaf 2); YELLOW=$(tput setaf 3)
CYAN=$(tput setaf 6); WHITE=$(tput setaf 7); BOLD=$(tput bold); RESET=$(tput sgr0)

ok()   { echo "${GREEN}${BOLD}[OK]${RESET} $1"; }
fail() { echo "${RED}${BOLD}[FAIL]${RESET} $1"; exit 1; }
info() { echo "${CYAN}[..]${RESET} $1"; }

lab_default_zone() {
  gcloud compute project-info describe \
    --format="value(commonInstanceMetadata.items[google-compute-default-zone])" 2>/dev/null \
    || gcloud config get-value compute/zone 2>/dev/null
}

lab_default_region() {
  gcloud compute project-info describe \
    --format="value(commonInstanceMetadata.items[google-compute-default-region])" 2>/dev/null \
    || gcloud config get-value compute/region 2>/dev/null \
    || echo "$(lab_default_zone)" | sed 's/-[a-z]$//'
}

VM_NAME="${VM_NAME:-earthquake-vm}"

echo "${YELLOW}${BOLD}Starting${RESET}" "${GREEN}${BOLD}GSP008${RESET}"

PROJECT_ID=$(gcloud config get-value project 2>/dev/null)
[ -z "${PROJECT_ID}" ] && fail "No gcloud project"

# Lab Task 1: use default region and zone for the VM (no panel prompt).
ZONE="${ZONE:-$(lab_default_zone)}"
REGION="${REGION:-$(lab_default_region)}"
[ -z "${ZONE}" ] && fail "Could not determine default ZONE (set ZONE or run from Cloud Shell)"
[ -z "${REGION}" ] && fail "Could not determine default REGION (set REGION)"

# Task 6: unique bucket; default name per lab project (override with export BUCKET_NAME=...).
BUCKET_NAME="${BUCKET_NAME:-${PROJECT_ID}-earthquake-gsp008}"

gcloud config set compute/zone "${ZONE}" --quiet
gcloud config set compute/region "${REGION}" --quiet
info "PROJECT=${PROJECT_ID} ZONE=${ZONE} (default) REGION=${REGION} BUCKET=gs://${BUCKET_NAME}"

if ! gcloud compute instances describe "${VM_NAME}" --zone="${ZONE}" >/dev/null 2>&1; then
  gcloud compute instances create "${VM_NAME}" \
    --zone="${ZONE}" \
    --machine-type=e2-medium \
    --image-family=debian-12 \
    --image-project=debian-cloud \
    --scopes=https://www.googleapis.com/auth/cloud-platform \
    && ok "VM ${VM_NAME}" || fail "create VM"
else
  info "VM ${VM_NAME} exists"
fi

if ! gcloud storage buckets describe "gs://${BUCKET_NAME}" >/dev/null 2>&1; then
  gcloud storage buckets create "gs://${BUCKET_NAME}" --location="${REGION}" \
    || fail "create bucket"
  # Lab: fine-grained ACLs + allow public objects (earthquakes.htm / .png).
  gcloud storage buckets update "gs://${BUCKET_NAME}" \
    --no-uniform-bucket-level-access >/dev/null 2>&1 || true
  gcloud storage buckets update "gs://${BUCKET_NAME}" \
    --public-access-prevention=none >/dev/null 2>&1 || true
  ok "bucket gs://${BUCKET_NAME} (regional ${REGION})"
else
  info "bucket gs://${BUCKET_NAME} exists"
fi

REMOTE_SCRIPT=$(cat <<'REMOTE_EOF'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
sudo apt-get update -qq
sudo apt-get install -y python3.11-venv wget google-cloud-cli

python3 -m venv ~/earthquake-data
# shellcheck disable=SC1091
source ~/earthquake-data/bin/activate

cd ~
wget -q -O requirements.txt https://storage.googleapis.com/spls/gsp008/requirements.txt
pip3 install -q -r requirements.txt

PROJECT_ID=$(curl -s -H "Metadata-Flavor: Google" \
  http://metadata.google.internal/computeMetadata/v1/project/project-id)
gcloud storage cp -r "gs://${PROJECT_ID}-assets/lab2b" .
cd lab2b

bash ingest.sh
pip3 install -q cartopy
python3 transform.py
ls -l earthquakes.*
REMOTE_EOF
)

info "Installing software, ingesting USGS data, running transform.py on VM..."
gcloud compute ssh "${VM_NAME}" --zone="${ZONE}" --quiet \
  --command="bash -s" <<< "${REMOTE_SCRIPT}" || fail "remote pipeline"

info "Uploading earthquakes.* to Cloud Storage..."
gcloud compute ssh "${VM_NAME}" --zone="${ZONE}" --quiet \
  --command="cd ~/lab2b && gcloud storage cp earthquakes.* gs://${BUCKET_NAME}/earthquakes/" \
  || fail "upload to bucket"

for obj in earthquakes.htm earthquakes.png; do
  gcloud storage objects update "gs://${BUCKET_NAME}/earthquakes/${obj}" \
    --add-acl-grant=entity=allUsers,role=READER 2>/dev/null \
    && ok "public read: ${obj}" || info "set ${obj} public in console if checkpoint asks"
done

gcloud storage ls "gs://${BUCKET_NAME}/earthquakes/" || true
info "Public HTML: https://storage.googleapis.com/${BUCKET_NAME}/earthquakes/earthquakes.htm"

echo "${RED}${BOLD}Congratulations${RESET}" "${WHITE}${BOLD}for${RESET}" "${GREEN}${BOLD}Completing the Lab !!!${RESET}"