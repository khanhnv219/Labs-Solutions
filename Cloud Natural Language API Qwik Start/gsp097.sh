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

# Task 1: Create an API key
export GOOGLE_CLOUD_PROJECT=$(gcloud config get-value core/project)
echo "${CYAN}Project: $GOOGLE_CLOUD_PROJECT${RESET}"

# Lab pre-creates my-natlang-sa — just verify
gcloud iam service-accounts list --filter="email:my-natlang-sa@" --format='value(email)'

# Create credentials key (idempotent: recreate if exists)
if [ -f "$HOME/key.json" ]; then
  rm -f "$HOME/key.json"
fi
gcloud iam service-accounts keys create "$HOME/key.json" \
  --iam-account my-natlang-sa@${GOOGLE_CLOUD_PROJECT}.iam.gserviceaccount.com

export GOOGLE_APPLICATION_CREDENTIALS="$HOME/key.json"
echo "${GREEN}GOOGLE_APPLICATION_CREDENTIALS=$GOOGLE_APPLICATION_CREDENTIALS${RESET}"

# Task 2: Analyze entities + upload result
gcloud ml language analyze-entities \
  --content="Michelangelo Caravaggio, Italian painter, is known for 'The Calling of Saint Matthew'." \
  > result.json

echo "${CYAN}result.json preview:${RESET}"
cat result.json
echo

BUCKET="gs://${GOOGLE_CLOUD_PROJECT}-nlp/"
# Fallback: discover lab bucket if naming differs
if ! gcloud storage buckets describe "$BUCKET" >/dev/null 2>&1; then
  BUCKET=$(gcloud storage buckets list --format='value(name)' 2>/dev/null | head -n 1)
fi
echo "${CYAN}Uploading to $BUCKET${RESET}"
gcloud storage cp result.json "$BUCKET"

echo "${RED}${BOLD}Congratulations${RESET}" "${WHITE}${BOLD}for${RESET}" "${GREEN}${BOLD}Completing the Lab !!!${RESET}"

#-----------------------------------------------------end----------------------------------------------------------#
