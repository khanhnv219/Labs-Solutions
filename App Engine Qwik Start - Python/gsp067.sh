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

export PROJECT_ID=$(gcloud config get-value project 2>/dev/null)

# Task 1: Enable App Engine Admin API
gcloud services enable appengine.googleapis.com

# Prefer lab REGION, else derive from configured zone, else us-central
if [ -z "$REGION" ]; then
  ZONE_CFG=$(gcloud config get-value compute/zone 2>/dev/null)
  if [ -n "$ZONE_CFG" ]; then
    REGION="${ZONE_CFG%-*}"
  else
    REGION="us-central"
  fi
fi
echo "${CYAN}Region: $REGION${RESET}"
gcloud config set compute/region "$REGION"

# Task 2: Download the Hello World app (idempotent)
if [ -d python-docs-samples ]; then
  rm -rf python-docs-samples
fi
git clone --depth 1 https://github.com/GoogleCloudPlatform/python-docs-samples.git
cd python-docs-samples/appengine/standard_python3/hello_world

# Task 4: Make a change - Hello World! -> Hello, Cruel World!
sed -i 's/Hello World!/Hello, Cruel World!/g' main.py

# Ensure supported App Engine Python runtime (sample may ship EOL python39/310)
if [ -f app.yaml ]; then
  sed -i -E 's/^runtime:[[:space:]]*python[0-9]+/runtime: python312/' app.yaml
fi
# Ensure gunicorn present for standard runtime entrypoint
if [ -f requirements.txt ]; then
  grep -q '^gunicorn' requirements.txt || echo 'gunicorn==22.0.0' >> requirements.txt
else
  echo 'gunicorn==22.0.0' > requirements.txt
fi

# Task 5: Create App Engine app (if needed) + deploy
if ! gcloud app describe >/dev/null 2>&1; then
  gcloud app create --region="$REGION" --quiet
fi

yes | gcloud app deploy --quiet

echo "${CYAN}App URL:${RESET}"
gcloud app browse --no-launch >/dev/null 2>&1 || true
gcloud app describe --format='value(defaultHostName)' 2>/dev/null | sed 's|^|https://|'

echo "${BG_RED}${BOLD}Congratulations For Completing The Lab !!!${RESET}"

#-----------------------------------------------------end----------------------------------------------------------#
