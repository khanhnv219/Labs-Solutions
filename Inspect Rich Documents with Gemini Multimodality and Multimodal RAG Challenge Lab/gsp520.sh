#!/bin/bash
# GSP520 - Prep (Cloud Shell or Vertex AI Workbench terminal)
# Lab notebook uses google-genai + gemini-3.5-flash-lite (LOCATION=global).
# Grader checks the lab-provided notebook path in Jupyter — use patch-in-place, not v1.0.0.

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

REGION="${REGION:-$(lab_default_region)}"
info "PROJECT=${PROJECT_ID} REGION=${REGION:-n/a} (Gen AI client uses LOCATION=global in notebook)"

info "Enabling Vertex AI / Notebook APIs (may take 1–2 min)..."
gcloud services enable \
  aiplatform.googleapis.com \
  notebooks.googleapis.com \
  storage.googleapis.com \
  --quiet

ok "APIs enabled"

REPO_BASE="https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/refs/heads/main/Inspect%20Rich%20Documents%20with%20Gemini%20Multimodality%20and%20Multimodal%20RAG%20Challenge%20Lab"
NB_SHORT="inspect_rich_documents_w_gemini_multimodality_and_multimodal_rag.ipynb"
PATCH_SCRIPT="gsp520_patch_notebook.py"

mkdir -p "${HOME}/gsp520"
cd "${HOME}/gsp520" || fail "cd gsp520"

info "Downloading solution notebook + patcher..."
curl -fsSL -o "${NB_SHORT}" "${REPO_BASE}/${NB_SHORT}" || fail "download notebook"
curl -fsSL -o "${PATCH_SCRIPT}" "${REPO_BASE}/${PATCH_SCRIPT}" || fail "download patch script"

LAB_NB="${HOME}/${NB_SHORT}"
if [ -f "${LAB_NB}" ]; then
  info "Found lab notebook at ${LAB_NB} — patching placeholders in place..."
  python3 "${PATCH_SCRIPT}" "${LAB_NB}" || python "${PATCH_SCRIPT}" "${LAB_NB}" || fail "patch failed"
  ok "Patched lab notebook: ${LAB_NB}"
else
  info "Lab notebook not in ${HOME}; open ${HOME}/gsp520/${NB_SHORT} in Jupyter or upload/copy to ${HOME}/${NB_SHORT} and re-run patch"
  ok "Downloaded filled notebook: ${HOME}/gsp520/${NB_SHORT}"
fi

info "Prefetching lab assets (Task 2)..."
gcloud storage rsync -r "gs://spls/gsp520" . 2>/dev/null || \
  gsutil -m rsync -r "gs://spls/gsp520" . 2>/dev/null || \
  info "Skip asset sync if gsutil/gcloud storage unavailable here"

echo
echo "${YELLOW}${BOLD}Next in JupyterLab (Gemini Platform → Notebooks → Workbench → Open JupyterLab):${RESET}"
echo "  1. Open the lab file ${NB_SHORT} (prefer ${HOME}/${NB_SHORT} after patch)"
echo "  2. Kernel: Python 3 (Local) — run Setup cells, restart kernel when prompted"
echo "  3. Save notebook (Ctrl+S) before each Check my progress"
echo "  4. Checkpoints: Task 1.1, 1.2, 1.6 (video), Task 2.5 (RAG)"
echo "  5. Auth errors: Agent Platform → Dashboard → Enable all recommended APIs"
echo
ok "Prep done"