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

gcloud services enable \
  vision.googleapis.com \
  translation.googleapis.com \
  language.googleapis.com \
  storage.googleapis.com \
  apikeys.googleapis.com

# Task 1: Create API key
DISPLAY="gsp075-key"
KEY_NAME=$(gcloud services api-keys list \
  --format="value(name)" \
  --filter="displayName=${DISPLAY}" 2>/dev/null | head -1)
if [ -z "$KEY_NAME" ]; then
  gcloud services api-keys create --display-name="${DISPLAY}" >/dev/null
  KEY_NAME=$(gcloud services api-keys list \
    --format="value(name)" \
    --filter="displayName=${DISPLAY}" | head -1)
fi
API_KEY=$(gcloud services api-keys get-key-string "$KEY_NAME" \
  --format="value(keyString)")
export API_KEY
echo "${GREEN}API_KEY created${RESET}"

# Task 2: Bucket (lab name: ${PROJECT_ID}-bucket) + public sign.jpg
BUCKET="${PROJECT_ID}-bucket"
if ! gcloud storage buckets describe "gs://${BUCKET}" >/dev/null 2>&1; then
  # fine-grained so object-level ACL (allUsers:R) works like the lab
  gcloud storage buckets create "gs://${BUCKET}" \
    --project="${PROJECT_ID}" \
    --uniform-bucket-level-access=false \
    --public-access-prevention=none
fi

cd ~
if [ ! -f sign.jpg ]; then
  curl -fsSL -o sign.jpg \
    "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Extract%2C%20Analyze%2C%20and%20Translate%20Text%20from%20Images%20with%20the%20Cloud%20ML%20APIs/sign.jpg" \
    || curl -fsSL -o sign.jpg \
    "https://raw.githubusercontent.com/Cloud-Wala-Banda/Labs-Solutions/main/Extract%2C%20Analyze%2C%20and%20Translate%20Text%20from%20Images%20with%20the%20Cloud%20ML%20APIs/sign.jpg"
fi
gcloud storage cp sign.jpg "gs://${BUCKET}/sign.jpg"

# Public read on object (lab: Entity Public / allUsers / Reader)
gcloud storage objects add-iam-policy-binding \
  "gs://${BUCKET}/sign.jpg" \
  --member=allUsers \
  --role=roles/storage.objectViewer \
  >/dev/null 2>&1 \
  || gsutil acl ch -u AllUsers:R "gs://${BUCKET}/sign.jpg"

# Task 3: ocr-request.json
cat > ocr-request.json <<EOF
{
  "requests": [
      {
        "image": {
          "source": {
              "gcsImageUri": "gs://${BUCKET}/sign.jpg"
          }
        },
        "features": [
          {
            "type": "TEXT_DETECTION",
            "maxResults": 10
          }
        ]
      }
  ]
}
EOF

# Task 4: Vision OCR
curl -s -X POST -H "Content-Type: application/json" \
  --data-binary @ocr-request.json \
  "https://vision.googleapis.com/v1/images:annotate?key=${API_KEY}" \
  -o ocr-response.json
echo "${CYAN}OCR response (first 400 chars):${RESET}"
head -c 400 ocr-response.json; echo

# Task 5: Translation - placeholder MUST be your_text_here for sed
cat > translation-request.json <<'EOF'
{
  "q": "your_text_here",
  "target": "en"
}
EOF
STR=$(jq -r '.responses[0].textAnnotations[0].description // empty' ocr-response.json)
if [ -n "$STR" ]; then
  # Escape for sed replacement (newlines -> \n already in JSON string via jq -r may break sed; use python)
  python3 - <<'PY'
import json, pathlib
ocr = json.loads(pathlib.Path("ocr-response.json").read_text())
text = ocr["responses"][0]["textAnnotations"][0]["description"]
req = {"q": text, "target": "en"}
pathlib.Path("translation-request.json").write_text(json.dumps(req, ensure_ascii=False))
PY
else
  echo "${RED}OCR returned no text - check API key / bucket object${RESET}"
fi

curl -s -X POST -H "Content-Type: application/json" \
  --data-binary @translation-request.json \
  "https://translation.googleapis.com/language/translate/v2?key=${API_KEY}" \
  -o translation-response.json
echo "${CYAN}Translation response:${RESET}"
cat translation-response.json; echo

# Task 6: Natural Language analyzeEntities
cat > nl-request.json <<'EOF'
{
  "document":{
    "type":"PLAIN_TEXT",
    "content":"your_text_here"
  },
  "encodingType":"UTF8"
}
EOF
python3 - <<'PY'
import json, pathlib
tr = json.loads(pathlib.Path("translation-response.json").read_text())
text = tr["data"]["translations"][0]["translatedText"]
req = {
    "document": {"type": "PLAIN_TEXT", "content": text},
    "encodingType": "UTF8",
}
pathlib.Path("nl-request.json").write_text(json.dumps(req, ensure_ascii=False))
PY

curl -s -X POST -H "Content-Type: application/json" \
  --data-binary @nl-request.json \
  "https://language.googleapis.com/v1/documents:analyzeEntities?key=${API_KEY}" \
  -o nl-response.json
echo "${CYAN}NL entities (first 500 chars):${RESET}"
head -c 500 nl-response.json; echo

if jq -e '.entities | length > 0' nl-response.json >/dev/null 2>&1; then
  echo "${GREEN}analyzeEntities OK - entities found${RESET}"
else
  echo "${YELLOW}nl-response.json:${RESET}"; cat nl-response.json; echo
fi

echo "${RED}${BOLD}Congratulations${RESET}" "${WHITE}${BOLD}for${RESET}" "${GREEN}${BOLD}Completing the Lab !!!${RESET}"

#-----------------------------------------------------end----------------------------------------------------------#
