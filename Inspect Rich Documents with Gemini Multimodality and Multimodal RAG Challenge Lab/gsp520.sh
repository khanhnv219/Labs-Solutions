#!/bin/bash
# GSP520 - Prep (Cloud Shell or Vertex AI Workbench terminal)
# Full lab runs in JupyterLab; this enables APIs and fetches the solved notebook + assets.

RED=$(tput setaf 1); GREEN=$(tput setaf 2); YELLOW=$(tput setaf 3)
CYAN=$(tput setaf 6); BOLD=$(tput bold); RESET=$(tput sgr0)

ok()   { echo "${GREEN}${BOLD}[OK]${RESET} $1"; }
fail() { echo "${RED}${BOLD}[FAIL]${RESET} $1"; exit 1; }
info() { echo "${CYAN}[..]${RESET} $1"; }

lab_default_region() {
  gcloud compute project-info describe \
    --format="value(commonInstanceMetadata.items[google-compute-default-region])" 2>/dev/null \
    || gcloud config get-value compute/region 2>/dev/null
}

echo "${YELLOW}${BOLD}GSP520 prep${RESET}"

PROJECT_ID=$(gcloud config get-value project 2>/dev/null)
[ -z "${PROJECT_ID}" ] && fail "Set gcloud project first"

LOCATION="${LOCATION:-$(lab_default_region)}"
[ -z "${LOCATION}" ] && fail "Could not detect REGION/LOCATION (export LOCATION=...)"

info "PROJECT=${PROJECT_ID} LOCATION=${LOCATION}"

info "Enabling Vertex AI / Notebook APIs (may take 1–2 min)..."
gcloud services enable \
  aiplatform.googleapis.com \
  notebooks.googleapis.com \
  storage.googleapis.com \
  --quiet

ok "APIs enabled"

NB_VER="inspect_rich_documents_w_gemini_multimodality_and_multimodal_rag-v1.0.0.ipynb"
NB_SHORT="inspect_rich_documents_w_gemini_multimodality_and_multimodal_rag.ipynb"
NOTEBOOK_URL="https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/refs/heads/main/Inspect%20Rich%20Documents%20with%20Gemini%20Multimodality%20and%20Multimodal%20RAG%20Challenge%20Lab/${NB_VER}"

mkdir -p "${HOME}/gsp520"
cd "${HOME}/gsp520" || fail "cd gsp520"

info "Downloading solved notebook..."
curl -fsSL -o "${NB_VER}" "${NOTEBOOK_URL}" || fail "download notebook"
cp -f "${NB_VER}" "${NB_SHORT}"
ok "Notebook: ${HOME}/gsp520/${NB_SHORT}"

info "Prefetching lab assets (optional, same as notebook Task 2)..."
gcloud storage rsync -r "gs://spls/gsp520" . 2>/dev/null || \
  gsutil -m rsync -r "gs://spls/gsp520" . 2>/dev/null || \
  info "Skip asset sync if gsutil/gcloud storage unavailable here"

echo
echo "${YELLOW}${BOLD}Next in JupyterLab (Gemini Platform → Notebooks → Workbench → Open JupyterLab):${RESET}"
echo "  1. Kernel: Python 3 (Local)"
echo "  2. Open ${NB_SHORT} from ${HOME}/gsp520 (Upload if your lab instance uses a different home path)"
echo "  3. Run Setup cells → restart kernel when prompted → Run All or run cells in order"
echo "  4. Auth error: Vertex AI → Dashboard → Enable all recommended APIs"
echo "  5. Check my progress after Task 1.1, 1.2, 1.6 (video), and Task 2.5 (RAG)"
echo
ok "Prep done — complete cells in Jupyter to score checkpoints"