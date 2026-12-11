#!/bin/bash
# GSP008 - Rent-a-VM to Process Earthquake Data

RED=$(tput setaf 1); GREEN=$(tput setaf 2); YELLOW=$(tput setaf 3)
CYAN=$(tput setaf 6); WHITE=$(tput setaf 7); BOLD=$(tput bold); RESET=$(tput sgr0)

ok()   { echo "${GREEN}${BOLD}[OK]${RESET} $1"; }
fail() { echo "${RED}${BOLD}[FAIL]${RESET} $1"; exit 1; }
info() { echo "${CYAN}[..]${RESET} $1"; }

prompt_if_empty() {
  local var_name="$1" label="$2" example="${3:-}"
  local current="${!var_name:-}"
  [ -n "${current}" ] && return 0
  local suffix=""
  [ -n "${example}" ] && suffix=" (e.g. ${example})"
  read -r -p "${label}${suffix}: " current
  [ -z "${current}" ] && fail "Required: ${label}"
  printf -v "${var_name}" '%s' "${current}"
  export "${var_name}"
}

VM_NAME="${VM_NAME:-earthquake-vm}"

echo "${YELLOW}${BOLD}Starting${RESET}" "${GREEN}${BOLD}GSP008${RESET}"

PROJECT_ID=$(gcloud config get-value project 2>/dev/null)
[ -z "${PROJECT_ID}" ] && fail "No gcloud project"

echo
echo "${YELLOW}${BOLD}Enter values from lab connection details:${RESET}"
prompt_if_empty ZONE "${CYAN}${BOLD}ZONE${RESET}" "us-central1-a"
prompt_if_empty REGION "${CYAN}${BOLD}REGION (bucket location)${RESET}" "us-central1"
prompt_if_empty BUCKET_NAME "${CYAN}${BOLD}BUCKET_NAME (globally unique, as in console)${RESET}"

gcloud config set compute/zone "${ZONE}" --quiet
gcloud config set compute/region "${REGION}" --quiet
info "PROJECT=${PROJECT_ID} ZONE=${ZONE} BUCKET=gs://${BUCKET_NAME}"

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
  gcloud storage buckets create "gs://${BUCKET_NAME}" \
    --location="${REGION}" \
    --public-access-prevention=unspecified \
    && ok "bucket gs://${BUCKET_NAME}" || fail "create bucket"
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