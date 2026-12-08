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
export GOOGLE_CLOUD_PROJECT="${GOOGLE_CLOUD_PROJECT:-$PROJECT_ID}"
info "PROJECT_ID=${PROJECT_ID}"

# ---- Enable APIs ----
gcloud services enable \
  apikeys.googleapis.com \
  vision.googleapis.com \
  translate.googleapis.com \
  language.googleapis.com \
  storage.googleapis.com \
  --quiet || fail "enable services"

# ---- Task 1: API key (restricted to 3 APIs, as lab) ----
KEY_DISPLAY="gsp075-lab-key"
KEY_NAME=$(gcloud services api-keys list \
  --format="value(name)" \
  --filter="displayName=${KEY_DISPLAY}" 2>/dev/null | head -1)

if [ -z "$KEY_NAME" ]; then
  info "Creating API key (restricted to Vision/Translation/NL)..."
  if ! gcloud services api-keys create \
      --display-name="${KEY_DISPLAY}" \
      --api-target="service=vision.googleapis.com" \
      --api-target="service=translate.googleapis.com" \
      --api-target="service=language.googleapis.com" 2>/tmp/gsp075-key-create.err; then
    fail "api-keys create (GA) - trying alpha"
    cat /tmp/gsp075-key-create.err
    gcloud alpha services api-keys create \
      --display-name="${KEY_DISPLAY}" \
      --api-target="service=vision.googleapis.com" \
      --api-target="service=translate.googleapis.com" \
      --api-target="service=language.googleapis.com" \
      || fail "api-keys create (alpha) too"
  fi
  sleep 3
  KEY_NAME=$(gcloud services api-keys list \
    --format="value(name)" \
    --filter="displayName=${KEY_DISPLAY}" 2>/dev/null | head -1)
  if [ -z "$KEY_NAME" ]; then
    KEY_NAME=$(gcloud alpha services api-keys list \
      --format="value(name)" \
      --filter="displayName=${KEY_DISPLAY}" 2>/dev/null | head -1)
  fi
fi

API_KEY=""
if [ -n "$KEY_NAME" ]; then
  API_KEY=$(gcloud services api-keys get-key-string "$KEY_NAME" \
    --format="value(keyString)" 2>/dev/null \
    || gcloud alpha services api-keys get-key-string "$KEY_NAME" \
      --format="value(keyString)" 2>/dev/null)
fi

if [ -n "$API_KEY" ]; then
  export API_KEY
  printf '%s\n' "$API_KEY" > ~/.gsp075_api_key
  ok "API key ready (saved ~/.gsp075_api_key)"
else
  fail "Could not retrieve API key - run manually:"
  echo "  gcloud services api-keys create --display-name=${KEY_DISPLAY} \\"
  echo "    --api-target=service=vision.googleapis.com \\"
  echo "    --api-target=service=translate.googleapis.com \\"
  echo "    --api-target=service=language.googleapis.com"
  exit 1
fi

# ---- Task 2: Bucket ${PROJECT_ID}-bucket + public sign.jpg ----
BUCKET="${PROJECT_ID}-bucket"
if ! gcloud storage buckets describe "gs://${BUCKET}" >/dev/null 2>&1; then
  info "Creating bucket gs://${BUCKET}..."
  gcloud storage buckets create "gs://${BUCKET}" --project="${PROJECT_ID}" \
    || fail "bucket create"
fi
# Lab: Fine-grained + clear public access prevention
gcloud storage buckets update "gs://${BUCKET}" \
  --no-uniform-bucket-level-access >/dev/null 2>&1 \
  || true
gcloud storage buckets update "gs://${BUCKET}" \
  --public-access-prevention=none >/dev/null 2>&1 \
  || true

cd ~
info "Downloading sign.jpg..."
rm -f sign.jpg
for URL in \
  "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Extract%2C%20Analyze%2C%20and%20Translate%20Text%20from%20Images%20with%20the%20Cloud%20ML%20APIs/sign.jpg" \
  "https://raw.githubusercontent.com/Cloud-Wala-Banda/Labs-Solutions/main/Extract%2C%20Analyze%2C%20and%20Translate%20Text%20from%20Images%20with%20the%20Cloud%20ML%20APIs/sign.jpg" \
  "https://raw.githubusercontent.com/QUICK-GCP-LAB/2-Minutes-Labs-Solutions/main/Extract%2C%20Analyze%2C%20and%20Translate%20Text%20from%20Images%20with%20the%20Cloud%20ML%20APIs/sign.jpg"
do
  curl -fsSL -o sign.jpg "$URL" && break
done

if [ -s sign.jpg ]; then
  gcloud storage cp sign.jpg "gs://${BUCKET}/sign.jpg" || fail "upload sign.jpg"
else
  fail "download sign.jpg - put file in ~ and re-run upload"
fi

# Public read (lab: Entity Public / allUsers / Reader) - fine-grained = object ACL
gsutil acl ch -u AllUsers:R "gs://${BUCKET}/sign.jpg" 2>/dev/null \
  || gcloud storage objects add-iam-policy-binding \
       "gs://${BUCKET}/sign.jpg" \
       --member=allUsers --role=roles/storage.objectViewer 2>/dev/null \
  || fail "make sign.jpg public"

# Verify public URL
PUB="https://storage.googleapis.com/${BUCKET}/sign.jpg"
if curl -fsS -o /dev/null -w '%{http_code}' "$PUB" | grep -qE '200'; then
  ok "sign.jpg is public: $PUB"
else
  fail "sign.jpg not publicly readable yet (grader may still pass on object exists)"
fi

# ---- Task 3-4: Vision OCR ----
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

info "Calling Vision API..."
HTTP=$(curl -s -o ocr-response.json -w '%{http_code}' -X POST \
  -H "Content-Type: application/json" \
  --data-binary @ocr-request.json \
  "https://vision.googleapis.com/v1/images:annotate?key=${API_KEY}")
if [ "$HTTP" = "200" ] && jq -e '.responses[0].textAnnotations' ocr-response.json >/dev/null 2>&1; then
  ok "OCR text detected"
else
  fail "Vision API HTTP $HTTP"
  head -c 400 ocr-response.json; echo
fi

# ---- Task 5: Translation ----
cat > translation-request.json <<'EOF'
{
  "q": "your_text_here",
  "target": "en"
}
EOF
python3 - <<'PY'
import json, pathlib
ocr = json.loads(pathlib.Path("ocr-response.json").read_text())
text = ocr["responses"][0]["textAnnotations"][0]["description"]
pathlib.Path("translation-request.json").write_text(
    json.dumps({"q": text, "target": "en"}, ensure_ascii=False)
)
print("translation q length:", len(text))
PY

HTTP=$(curl -s -o translation-response.json -w '%{http_code}' -X POST \
  -H "Content-Type: application/json" \
  --data-binary @translation-request.json \
  "https://translation.googleapis.com/language/translate/v2?key=${API_KEY}")
if [ "$HTTP" = "200" ] && jq -e '.data.translations[0].translatedText' translation-response.json >/dev/null 2>&1; then
  ok "Translation: $(jq -r '.data.translations[0].translatedText' translation-response.json | head -c 80)"
else
  fail "Translation API HTTP $HTTP"
  head -c 400 translation-response.json; echo
fi

# ---- Task 6: Natural Language analyzeEntities ----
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
pathlib.Path("nl-request.json").write_text(json.dumps({
    "document": {"type": "PLAIN_TEXT", "content": text},
    "encodingType": "UTF8",
}, ensure_ascii=False))
PY

HTTP=$(curl -s -o nl-response.json -w '%{http_code}' -X POST \
  -H "Content-Type: application/json" \
  --data-binary @nl-request.json \
  "https://language.googleapis.com/v1/documents:analyzeEntities?key=${API_KEY}")
if [ "$HTTP" = "200" ] && jq -e '.entities | length > 0' nl-response.json >/dev/null 2>&1; then
  ok "analyzeEntities: $(jq -r '[.entities[].name] | join(", ")' nl-response.json)"
else
  fail "NL API HTTP $HTTP"
  head -c 400 nl-response.json; echo
fi

echo
echo "${YELLOW}${BOLD}==== Checkpoint status ====${RESET}"
echo "1. API keys:"
gcloud services api-keys list --format="table(displayName,createTime)" 2>/dev/null | head -n 5
echo "2. Bucket + object:"
gcloud storage ls "gs://${BUCKET}" 2>/dev/null || true
echo "3. Last NL response entities: $(jq -r '.entities | length' nl-response.json 2>/dev/null || echo '?')"
echo
echo "${GREEN}${BOLD}If all [OK] above -> click Check my progress on all 3 tasks.${RESET}"
echo "${RED}${BOLD}Congratulations${RESET}" "${WHITE}${BOLD}for${RESET}" "${GREEN}${BOLD}Completing the Lab !!!${RESET}"

#-----------------------------------------------------end----------------------------------------------------------#
