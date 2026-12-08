#!/bin/bash
# GSP758 - Measuring Speech-to-Text Accuracy
# Checkpoint 1: Create Workbench instance "lab-workbench" (25)
# Checkpoints 2-4: run notebook cells (manual in JupyterLab)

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

ok()   { echo "${GREEN}${BOLD}[OK]${RESET} $1"; }
fail() { echo "${RED}${BOLD}[FAIL]${RESET} $1"; }
info() { echo "${CYAN}[..]${RESET} $1"; }

export PROJECT_ID=$(gcloud config get-value project 2>/dev/null)
export DEVSHELL_PROJECT_ID="${DEVSHELL_PROJECT_ID:-$PROJECT_ID}"
info "PROJECT_ID=${PROJECT_ID}"

# ---- Zone: env > project default metadata ----
if [ -z "${ZONE:-}" ]; then
  ZONE=$(gcloud compute project-info describe \
    --format="value(commonInstanceMetadata.items[google-compute-default-zone])" 2>/dev/null || true)
fi
if [ -z "${ZONE:-}" ] || [ "${ZONE}" = "(unset)" ]; then
  fail "ZONE empty. Run: export ZONE=<lab-zone>  then re-run"
  exit 1
fi
REGION="${ZONE%-*}"
info "ZONE=${ZONE} REGION=${REGION}"

# ---- Enable APIs ----
info "Enabling APIs..."
gcloud services enable \
  notebooks.googleapis.com \
  aiplatform.googleapis.com \
  speech.googleapis.com \
  compute.googleapis.com \
  storage.googleapis.com \
  --quiet && ok "APIs enabled" || fail "enable APIs"

# ---- Task 1: Create Workbench instance lab-workbench (checkpoint 25) ----
INSTANCE="lab-workbench"
info "Creating Workbench instance '${INSTANCE}' in ${ZONE} (takes a few minutes)..."

if gcloud workbench instances describe "${INSTANCE}" \
    --location="${ZONE}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
  ok "Instance already exists: ${INSTANCE}"
else
  if gcloud workbench instances create "${INSTANCE}" \
      --location="${ZONE}" \
      --project="${PROJECT_ID}" \
      --vm-image-project=cloud-notebooks-managed \
      --vm-image-family=workbench-instances \
      --machine-type=e2-standard-4 \
      --metadata=idle-timeout-seconds=10800; then
    ok "Create submitted: ${INSTANCE}"
  else
    fail "workbench instances create - check zone/quota, retry:"
    echo "  gcloud workbench instances create ${INSTANCE} --location=${ZONE}"
    exit 1
  fi
fi

# Wait until ACTIVE (best-effort)
info "Waiting for instance ACTIVE (up to ~5 min)..."
for i in $(seq 1 30); do
  STATE=$(gcloud workbench instances describe "${INSTANCE}" \
    --location="${ZONE}" --project="${PROJECT_ID}" \
    --format='value(state)' 2>/dev/null || true)
  if [ "${STATE}" = "ACTIVE" ]; then
    ok "Instance state: ACTIVE"
    break
  fi
  echo "  state=${STATE:-unknown} (${i}/30)"
  sleep 10
done

echo
echo "${YELLOW}${BOLD}==== Checkpoint status ====${RESET}"
echo "1. Workbench instance:"
gcloud workbench instances list --location="${ZONE}" \
  --format="table(name,state,location)" 2>/dev/null || true

echo
echo "${CYAN}${BOLD}NEXT STEPS (checkpoints 2-4 in notebook):${RESET}"
echo "  1. Open: https://console.cloud.google.com/vertex-ai/workbench/instances?project=${PROJECT_ID}"
echo "  2. Wait green check -> Open JupyterLab -> Terminal"
echo "  3. Run:"
echo "       gcloud storage cp gs://spls/gsp758/notebook/measuring-accuracy.ipynb ."
echo "       gcloud storage cp gs://spls/gsp758/notebook/simple_wer_v2.py ."
echo "  4. Open measuring-accuracy.ipynb and Run All cells (or each section):"
echo "       - Gather Audio Files and Ground Truth"
echo "       - Get the Machine Transcript"
echo "       - Compute the WER"
echo "  5. Click Check my progress on Tasks 1-4"
echo
echo "${GREEN}${BOLD}Task 1 checkpoint should pass once instance is ACTIVE.${RESET}"
echo "${RED}${BOLD}Congratulations${RESET}" "${WHITE}${BOLD}for${RESET}" "${GREEN}${BOLD}Completing the Lab !!!${RESET}"

#-----------------------------------------------------end----------------------------------------------------------#
