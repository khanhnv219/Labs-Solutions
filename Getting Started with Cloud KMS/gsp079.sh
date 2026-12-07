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

export PROJECT_ID=$(gcloud config get-value project 2>/dev/null)
export DEVSHELL_PROJECT_ID="${DEVSHELL_PROJECT_ID:-$PROJECT_ID}"
export GOOGLE_CLOUD_PROJECT="${GOOGLE_CLOUD_PROJECT:-$PROJECT_ID}"

KEYRING_NAME=labkey
CRYPTOKEY_NAME=qwiklab

gcloud services enable cloudkms.googleapis.com storage.googleapis.com

# Task 1: Bucket ${PROJECT_ID}-kms_lab
export BUCKET_NAME="${PROJECT_ID}-kms_lab"
if ! gcloud storage buckets describe "gs://${BUCKET_NAME}" >/dev/null 2>&1; then
  gcloud storage buckets create "gs://${BUCKET_NAME}"
fi
echo "${GREEN}Bucket gs://${BUCKET_NAME} ready${RESET}"

# Task 2: Sample data
cd ~
gcloud storage cp "gs://${GOOGLE_CLOUD_PROJECT}-kms-lab-data/finance-dept/inbox/1.txt" .
tail -n 3 1.txt || true

# Task 4: KeyRing labkey + CryptoKey qwiklab
if ! gcloud kms keyrings describe "$KEYRING_NAME" --location=global >/dev/null 2>&1; then
  gcloud kms keyrings create "$KEYRING_NAME" --location=global
fi
if ! gcloud kms keys describe "$CRYPTOKEY_NAME" \
  --location=global --keyring="$KEYRING_NAME" >/dev/null 2>&1; then
  gcloud kms keys create "$CRYPTOKEY_NAME" --location=global \
    --keyring "$KEYRING_NAME" \
    --purpose encryption
fi
echo "${GREEN}KeyRing ${KEYRING_NAME} / CryptoKey ${CRYPTOKEY_NAME} ready${RESET}"

kms_encrypt() {
  local plain_b64=$1
  curl -s "https://cloudkms.googleapis.com/v1/projects/${DEVSHELL_PROJECT_ID}/locations/global/keyRings/${KEYRING_NAME}/cryptoKeys/${CRYPTOKEY_NAME}:encrypt" \
    -d "{\"plaintext\":\"${plain_b64}\"}" \
    -H "Authorization:Bearer $(gcloud auth application-default print-access-token)" \
    -H "Content-Type: application/json" \
    | jq -r '.ciphertext // empty'
}

# Task 5: Encrypt single file + upload
PLAINTEXT=$(base64 -w0 1.txt)
CIPHER=$(kms_encrypt "$PLAINTEXT")
if [ -z "$CIPHER" ]; then
  echo "${RED}Encrypt failed - check KMS API / permissions${RESET}"
else
  printf '%s' "$CIPHER" > 1.encrypted
  # verify decrypt round-trip
  curl -s "https://cloudkms.googleapis.com/v1/projects/${DEVSHELL_PROJECT_ID}/locations/global/keyRings/${KEYRING_NAME}/cryptoKeys/${CRYPTOKEY_NAME}:decrypt" \
    -d "{\"ciphertext\":\"$(cat 1.encrypted)\"}" \
    -H "Authorization:Bearer $(gcloud auth application-default print-access-token)" \
    -H "Content-Type: application/json" \
    | jq -r '.plaintext' | base64 -d | head -c 120
  echo
  gcloud storage cp 1.encrypted "gs://${BUCKET_NAME}/"
  echo "${GREEN}1.encrypted uploaded${RESET}"
fi

# Task 6: IAM on keyring for current user
USER_EMAIL=$(gcloud auth list --limit=1 2>/dev/null | grep '@' | awk '{print $2}')
if [ -n "$USER_EMAIL" ]; then
  gcloud kms keyrings add-iam-policy-binding "$KEYRING_NAME" \
    --location=global \
    --member="user:${USER_EMAIL}" \
    --role=roles/cloudkms.admin >/dev/null
  gcloud kms keyrings add-iam-policy-binding "$KEYRING_NAME" \
    --location=global \
    --member="user:${USER_EMAIL}" \
    --role=roles/cloudkms.cryptoKeyEncrypterDecrypter >/dev/null
  echo "${GREEN}IAM bindings applied for ${USER_EMAIL}${RESET}"
fi

# Task 7: Encrypt all finance-dept files + upload
gcloud storage cp -r "gs://${GOOGLE_CLOUD_PROJECT}-kms-lab-data/finance-dept" .

MYDIR=finance-dept
FILES=$(find "$MYDIR" -type f -not -name "*.encrypted")
for file in $FILES; do
  PLAINTEXT=$(base64 -w0 "$file")
  CIPHER=$(kms_encrypt "$PLAINTEXT")
  if [ -n "$CIPHER" ]; then
    printf '%s' "$CIPHER" > "$file.encrypted"
  else
    echo "${RED}Failed: $file${RESET}"
  fi
done

gcloud storage cp "${MYDIR}"/inbox/*.encrypted "gs://${BUCKET_NAME}/finance-dept/inbox/"
echo "${GREEN}Encrypted files uploaded to gs://${BUCKET_NAME}/finance-dept/inbox/${RESET}"

gcloud storage ls -r "gs://${BUCKET_NAME}" | head -n 30

echo "${RED}${BOLD}Congratulations${RESET}" "${WHITE}${BOLD}for${RESET}" "${GREEN}${BOLD}Completing the Lab !!!${RESET}"

#-----------------------------------------------------end----------------------------------------------------------#
