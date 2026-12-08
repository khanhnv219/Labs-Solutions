#!/bin/bash
# GSP222 - It Speaks! Create Synthetic Speech Using Text-to-Speech
# Checkpoints: 1) Enable Text-to-Speech API  2) Create service account tts-qwiklab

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

ok()   { echo "${GREEN}${BOLD}[OK]${RESET} $1"; }
fail() { echo "${RED}${BOLD}[FAIL]${RESET} $1"; }
info() { echo "${CYAN}[..]${RESET} $1"; }

export PROJECT_ID=$(gcloud config get-value project 2>/dev/null)
export DEVSHELL_PROJECT_ID="${DEVSHELL_PROJECT_ID:-$PROJECT_ID}"
export GOOGLE_CLOUD_PROJECT="${GOOGLE_CLOUD_PROJECT:-$PROJECT_ID}"
info "PROJECT_ID=${PROJECT_ID}"

# ---- Task 1: Enable Text-to-Speech API (checkpoint 50) ----
info "Enabling Text-to-Speech API..."
if gcloud services enable texttospeech.googleapis.com --quiet; then
  ok "texttospeech.googleapis.com enabled"
else
  fail "enable texttospeech.googleapis.com"
fi

# ---- Task 2: Virtual environment (not graded, lab step) ----
info "Setting up Python virtualenv..."
if [ ! -d venv ]; then
  sudo apt-get install -y virtualenv >/dev/null 2>&1 || true
  python3 -m venv venv || fail "python3 -m venv"
fi
# shellcheck disable=SC1091
source venv/bin/activate 2>/dev/null || true

# ---- Task 3: Create service account tts-qwiklab (checkpoint 50) ----
SA_EMAIL="tts-qwiklab@${PROJECT_ID}.iam.gserviceaccount.com"
info "Creating service account tts-qwiklab..."
if gcloud iam service-accounts describe "${SA_EMAIL}" >/dev/null 2>&1; then
  ok "Service account already exists: ${SA_EMAIL}"
else
  if gcloud iam service-accounts create tts-qwiklab \
      --display-name="tts-qwiklab" \
      --project="${PROJECT_ID}"; then
    ok "Created ${SA_EMAIL}"
  else
    fail "Create service account"
  fi
fi

# Key for local client (optional; lab only grades SA existence)
if [ ! -f tts-qwiklab.json ]; then
  info "Creating SA key..."
  gcloud iam service-accounts keys create tts-qwiklab.json \
    --iam-account="${SA_EMAIL}" >/dev/null 2>&1 \
    && ok "Key saved tts-qwiklab.json" \
    || info "Key create skipped (optional for checkpoints)"
fi
export GOOGLE_APPLICATION_CREDENTIALS=tts-qwiklab.json

TOKEN=$(gcloud auth print-access-token)
HDR_AUTH=(-H "Authorization: Bearer ${TOKEN}")
HDR_PROJ=(-H "X-Goog-User-Project: ${GOOGLE_CLOUD_PROJECT}")
HDR_CT=(-H "Content-Type: application/json; charset=utf-8")

# ---- Task 4: List voices ----
info "Listing voices..."
HTTP=$(curl -s -o voices.json -w '%{http_code}' "${HDR_AUTH[@]}" "${HDR_PROJ[@]}" "${HDR_CT[@]}" \
  "https://texttospeech.googleapis.com/v1/voices")
if [ "$HTTP" = "200" ]; then
  ok "voices: $(jq '.voices | length' voices.json 2>/dev/null || echo '?') voices"
else
  fail "GET /v1/voices HTTP $HTTP"
fi

HTTP=$(curl -s -o voices-en.json -w '%{http_code}' "${HDR_AUTH[@]}" "${HDR_PROJ[@]}" "${HDR_CT[@]}" \
  "https://texttospeech.googleapis.com/v1/voices?language_code=en")
[ "$HTTP" = "200" ] && ok "voices?language_code=en" || fail "voices en HTTP $HTTP"

# ---- Task 5: Synthesize from text ----
cat > synthesize-text.json <<'EOF'
{
  "input": {
    "text": "Cloud Text-to-Speech API allows developers to include natural-sounding, synthetic human speech as playable audio in their applications. The Text-to-Speech API converts text or Speech Synthesis Markup Language (SSML) input into audio data like MP3 or LINEAR16 (the encoding used in WAV files)."
  },
  "voice": {
    "languageCode": "en-gb",
    "name": "en-GB-Standard-A",
    "ssmlGender": "FEMALE"
  },
  "audioConfig": {
    "audioEncoding": "MP3"
  }
}
EOF

info "Calling text:synthesize..."
HTTP=$(curl -s -o synthesize-text.txt -w '%{http_code}' -X POST \
  "${HDR_AUTH[@]}" "${HDR_PROJ[@]}" "${HDR_CT[@]}" \
  -d @synthesize-text.json \
  "https://texttospeech.googleapis.com/v1/text:synthesize")
if [ "$HTTP" = "200" ] && jq -e '.audioContent' synthesize-text.txt >/dev/null 2>&1; then
  ok "synthesize-text (MP3 base64)"
else
  fail "synthesize text HTTP $HTTP"; head -c 300 synthesize-text.txt; echo
fi

# ---- tts_decode.py ----
cat > tts_decode.py <<'PY'
import argparse
from base64 import decodebytes
import json

def decode_tts_output(input_file, output_file):
    with open(input_file) as input:
        response = json.load(input)
        audio_data = response['audioContent']
        with open(output_file, "wb") as new_file:
            new_file.write(decodebytes(audio_data.encode('utf-8')))

if __name__ == '__main__':
    parser = argparse.ArgumentParser(description="Decode output from Cloud Text-to-Speech")
    parser.add_argument('--input', help='The response from the Text-to-Speech API.', required=True)
    parser.add_argument('--output', help='The name of the audio file to create', required=True)
    args = parser.parse_args()
    decode_tts_output(args.input, args.output)
PY

python3 tts_decode.py --input synthesize-text.txt --output synthesize-text-audio.mp3 \
  && ok "synthesize-text-audio.mp3 ($(stat -c%s synthesize-text-audio.mp3 2>/dev/null || echo '?') bytes)" \
  || fail "decode synthesize-text"

# ---- Task 6: Synthesize from SSML ----
cat > synthesize-ssml.json <<'EOF'
{
  "input": {
    "ssml": "<speak>Cloud Text-to-Speech API allows developers to include natural-sounding, synthetic human speech as playable audio in their applications. The Text-to-Speech API converts text or Speech Synthesis Markup Language <emphasis level=\"moderate\">SSML</emphasis> input into audio data like MP3 or LINEAR16 (the encoding used in WAV files).</speak>"
  },
  "voice": {
    "languageCode": "en-GB",
    "name": "en-GB-Standard-A",
    "ssmlGender": "FEMALE"
  },
  "audioConfig": {
    "audioEncoding": "MP3"
  }
}
EOF

HTTP=$(curl -s -o synthesize-ssml.txt -w '%{http_code}' -X POST \
  "${HDR_AUTH[@]}" "${HDR_PROJ[@]}" "${HDR_CT[@]}" \
  -d @synthesize-ssml.json \
  "https://texttospeech.googleapis.com/v1/text:synthesize")
if [ "$HTTP" = "200" ] && jq -e '.audioContent' synthesize-ssml.txt >/dev/null 2>&1; then
  ok "synthesize-ssml"
  python3 tts_decode.py --input synthesize-ssml.txt --output synthesize-ssml-audio.mp3 \
    && ok "synthesize-ssml-audio.mp3" \
    || fail "decode synthesize-ssml"
else
  fail "synthesize ssml HTTP $HTTP"; head -c 300 synthesize-ssml.txt; echo
fi

# ---- Task 7: Audio settings + device profile (v1beta1) ----
cat > synthesize-with-settings.json <<'EOF'
{
  "input": {
    "text": "The Text-to-Speech API is ideal for any application that plays audio of human speech to users. It allows you to convert arbitrary strings, words, and sentences into the sound of a person speaking the same things."
  },
  "voice": {
    "languageCode": "en-us",
    "name": "en-GB-Standard-A",
    "ssmlGender": "FEMALE"
  },
  "audioConfig": {
    "speakingRate": 1.15,
    "pitch": -2,
    "audioEncoding": "OGG_OPUS",
    "effectsProfileId": ["headphone-class-device"]
  }
}
EOF

HTTP=$(curl -s -o synthesize-with-settings.txt -w '%{http_code}' -X POST \
  "${HDR_AUTH[@]}" "${HDR_PROJ[@]}" "${HDR_CT[@]}" \
  -d @synthesize-with-settings.json \
  "https://texttospeech.googleapis.com/v1beta1/text:synthesize")
if [ "$HTTP" = "200" ] && jq -e '.audioContent' synthesize-with-settings.txt >/dev/null 2>&1; then
  ok "synthesize-with-settings (OGG_OPUS)"
  python3 tts_decode.py --input synthesize-with-settings.txt --output synthesize-with-settings-audio.mp3 \
    && ok "synthesize-with-settings-audio.mp3" \
    || fail "decode synthesize-with-settings"
else
  fail "synthesize settings HTTP $HTTP"; head -c 300 synthesize-with-settings.txt; echo
fi

echo
echo "${YELLOW}${BOLD}==== Checkpoint status ====${RESET}"
echo "1. TTS API:"
gcloud services list --enabled --filter="name:texttospeech.googleapis.com" --format="value(name)" 2>/dev/null
echo "2. Service account:"
gcloud iam service-accounts list --filter="email:tts-qwiklab" --format="value(email)" 2>/dev/null
echo
echo "${GREEN}${BOLD}Both [OK] -> click Check my progress on Task 1 and Task 3.${RESET}"
echo "${BG_RED}${BOLD}Congratulations For Completing The Lab !!!${RESET}"

#-----------------------------------------------------end----------------------------------------------------------#
