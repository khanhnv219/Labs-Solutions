#!/bin/bash
# GSP064 - Manage Access Control with IAM
# bucket + sample.txt | remove roles/viewer from USER_2 | add roles/storage.objectViewer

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

# Second student email: USER_2 / USERNAME_2 / prompt
USER_2="${USER_2:-${USERNAME_2:-}}"
if [ -z "${USER_2}" ]; then
  echo -ne "${YELLOW}Email of student 2 (USER_2): ${RESET}"
  read -r USER_2 || true
fi
if [ -z "${USER_2}" ]; then
  fail "USER_2 not set. export USER_2=<student2-email>"
  exit 1
fi
info "USER_2=${USER_2}"

info "Ensuring bucket gs://${PROJECT_ID}..."
if gcloud storage buckets describe "gs://${PROJECT_ID}" >/dev/null 2>&1; then
  skip "bucket exists"
else
  gcloud storage buckets create "gs://${PROJECT_ID}" --location=us --uniform-bucket-level-access \
    && ok "bucket created" || fail "create bucket"
fi

info "Uploading sample.txt..."
echo "Awesome Lab Solution" > sample.txt
if gcloud storage cp sample.txt "gs://${PROJECT_ID}/" --quiet; then
  ok "sample.txt uploaded"
else
  gsutil cp sample.txt "gs://${PROJECT_ID}/" && ok "sample.txt uploaded" || fail "upload"
fi

info "Removing roles/viewer from ${USER_2}..."
if gcloud projects remove-iam-policy-binding "${PROJECT_ID}" \
    --member="user:${USER_2}" --role=roles/viewer \
    --condition=None --quiet 2>/dev/null; then
  ok "removed roles/viewer"
else
  skip "roles/viewer not bound (already removed or never granted)"
fi

info "Adding roles/storage.objectViewer to ${USER_2}..."
if gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
    --member="user:${USER_2}" --role=roles/storage.objectViewer \
    --condition=None --quiet 2>/dev/null; then
  ok "added roles/storage.objectViewer"
else
  fail "add roles/storage.objectViewer"
fi

echo
echo "${YELLOW}${BOLD}==== Status ====${RESET}"
gcloud storage ls "gs://${PROJECT_ID}/sample.txt" 2>/dev/null || gsutil ls "gs://${PROJECT_ID}/sample.txt" 2>/dev/null || true
gcloud projects get-iam-policy "${PROJECT_ID}" \
  --flatten="bindings[].members" \
  --filter="bindings.members:user:${USER_2}" \
  --format="table(bindings.role)" 2>/dev/null || true
echo
echo "${GREEN}${BOLD}Check: sample.txt in bucket; ${USER_2} has storage.objectViewer (no viewer).${RESET}"
echo "${RED}${BOLD}Congratulations${RESET}" "${WHITE}${BOLD}for${RESET}" "${GREEN}${BOLD}Completing the Lab !!!${RESET}"

#-----------------------------------------------------end----------------------------------------------------------#
