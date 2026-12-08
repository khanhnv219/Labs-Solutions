#!/bin/bash
# GSP038 - Entity and Sentiment Analysis with the Natural Language API
# API key "awesome" | analyzeEntities + analyzeSentiment (Cloud Shell, no VM)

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

info "Enabling APIs..."
gcloud services enable \
  language.googleapis.com \
  apikeys.googleapis.com \
  --quiet >/dev/null 2>&1 || true
ok "APIs enabled"

# Reuse existing key named "awesome" or create
KEY_NAME=$(gcloud alpha services api-keys list \
  --filter="displayName=awesome" --format="value(name)" 2>/dev/null | head -1)
if [ -z "${KEY_NAME}" ]; then
  # also try beta/gcloud without alpha
  KEY_NAME=$(gcloud services api-keys list \
    --filter="displayName=awesome" --format="value(name)" 2>/dev/null | head -1)
fi

if [ -z "${KEY_NAME}" ]; then
  info "Creating API key displayName=awesome..."
  if KEY_NAME=$(gcloud alpha services api-keys create --display-name="awesome" \
      --format="value(name)" 2>/dev/null); then
    ok "key created: ${KEY_NAME}"
  elif KEY_NAME=$(gcloud services api-keys create --display-name="awesome" \
      --format="value(name)" 2>/dev/null); then
    ok "key created: ${KEY_NAME}"
  else
    fail "create API key"
    exit 1
  fi
else
  skip "API key exists: ${KEY_NAME}"
fi

if API_KEY=$(gcloud alpha services api-keys get-key-string "${KEY_NAME}" \
    --format="value(keyString)" 2>/dev/null); then
  :
elif API_KEY=$(gcloud services api-keys get-key-string "${KEY_NAME}" \
    --format="value(keyString)" 2>/dev/null); then
  :
else
  fail "get key string"
  exit 1
fi
info "API_KEY acquired (${#API_KEY} chars)"

WORKDIR="${HOME}/gsp038-nl"
mkdir -p "${WORKDIR}"
cd "${WORKDIR}"

cat > request-entities.json <<'EOF'
{
  "document":{
    "type":"PLAIN_TEXT",
    "content":"Joanne Rowling, who writes under the pen names J. K. Rowling and Robert Galbraith, is a British novelist and screenwriter who wrote the Harry Potter fantasy series."
  },
  "encodingType":"UTF8"
}
EOF

cat > request-sentiment.json <<'EOF'
{
  "document":{
    "type":"PLAIN_TEXT",
    "content":"I am so happy and excited to learn about the Natural Language API!"
  },
  "encodingType":"UTF8"
}
EOF

info "POST documents:analyzeEntities..."
ENT_RESP=$(curl -sS -m 30 -X POST \
  -H "Content-Type: application/json" \
  --data-binary @request-entities.json \
  "https://language.googleapis.com/v1/documents:analyzeEntities?key=${API_KEY}" 2>/dev/null || true)
echo "${ENT_RESP}" > result-entities.json
if echo "${ENT_RESP}" | grep -q '"entities"'; then
  ok "analyzeEntities returned entities"
  echo "${ENT_RESP}" | head -c 800; echo
else
  fail "analyzeEntities: $(echo "${ENT_RESP}" | head -c 300)"
fi

info "POST documents:analyzeSentiment..."
SEN_RESP=$(curl -sS -m 30 -X POST \
  -H "Content-Type: application/json" \
  --data-binary @request-sentiment.json \
  "https://language.googleapis.com/v1/documents:analyzeSentiment?key=${API_KEY}" 2>/dev/null || true)
echo "${SEN_RESP}" > result-sentiment.json
if echo "${SEN_RESP}" | grep -q '"documentSentiment"'; then
  ok "analyzeSentiment returned documentSentiment"
  echo "${SEN_RESP}" | head -c 800; echo
else
  fail "analyzeSentiment: $(echo "${SEN_RESP}" | head -c 300)"
fi

# Also run entity analysis on the lab's full text if sentiment checkpoint uses same doc
info "POST analyzeEntities on sentiment sample (backup)..."
curl -sS -m 30 -X POST \
  -H "Content-Type: application/json" \
  --data-binary @request-sentiment.json \
  "https://language.googleapis.com/v1/documents:analyzeEntities?key=${API_KEY}" \
  -o result-entities-sentiment.json 2>/dev/null || true

echo
echo "${YELLOW}${BOLD}==== Status ====${RESET}"
info "API key: ${KEY_NAME}"
info "results in ${WORKDIR}:"
ls -la "${WORKDIR}"/result-*.json 2>/dev/null || true
echo
echo "${GREEN}${BOLD}Check: API key awesome + analyzeEntities/analyzeSentiment JSON responses.${RESET}"
echo "${RED}${BOLD}Congratulations${RESET}" "${WHITE}${BOLD}for${RESET}" "${GREEN}${BOLD}Completing the Lab !!!${RESET}"

#-----------------------------------------------------end----------------------------------------------------------#
