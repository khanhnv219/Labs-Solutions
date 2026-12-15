#!/bin/bash
# Manage and Audit Agent Access in Gemini Enterprise: Challenge Lab
# (Google Skills course 1983, GEAR program; badge previously named
# "Govern Agent Access with Gemini platform").
#
# Verified task flow (course page + Credly + challenge scenario):
#   1. Set up the ADK environment and prepare the pre-written BigQuery
#      agent code for deployment (BigQuery toolset must allow writes).
#   2. Deploy the BigQuery-enabled agent to Agent Runtime with a
#      dedicated SPIFFE Agent Identity.
#   3. Identify the access failure (Playground/API query is blocked
#      before any IAM grant).
#   4. Grant least-privilege IAM roles to the agent identity so it can
#      query and update BigQuery.
#   5. Validate with natural-language queries (read + update).
#
# Run in Cloud Shell inside the lab session. The script auto-detects
# the project, region, agent code, dataset/table and the agent
# principal at run time; it prompts with read -p only for values that
# exist solely in your lab panel/task text (model id if the code needs
# one, code location if auto-discovery fails, the exact update
# instruction, and the principal only if the API does not return it).
# Reruns are resume-safe: an existing engine, existing IAM bindings
# and a passing agent query are detected and skipped, never redone.
# Version: fix3-2026-12-15 (banner, header and guide markers must match)
set -uo pipefail
SCRIPT_VERSION="fix3-2026-12-15"
echo "manage-and-audit-agent-access.sh version: ${SCRIPT_VERSION}"
trap 'echo "ERROR: script stopped at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

STATE_FILE="$HOME/agent-access-lab-state.env"
USER_ID="lab-user"

log()  { echo "[$(date +%H:%M:%S)] $*"; }
warn() { echo "WARNING: $*" >&2; }
die()  { echo "ERROR: $*" >&2; exit 1; }

# Prompt helpers: every interactive read dies on stdin EOF instead of
# looping forever or silently proceeding (class 1).
prompt_read() { # varname prompt
  local __var="$1" __prompt="$2" __val=""
  IFS= read -r -p "$__prompt" __val || die "Input closed (EOF) while waiting for: $__prompt"
  printf -v "$__var" '%s' "$__val"
}
prompt_pause() { # prompt -> dies on EOF (work not confirmed)
  local __val=""
  IFS= read -r -p "$1" __val || die "Input closed (EOF) at pause: $1"
}
prompt_pause_tolerant() { # final informational pause: EOF is fine
  local __val=""
  IFS= read -r -p "$1" __val || log "Input closed; finishing without the final pause."
}

# ---------------------------------------------------------------------------
# Readiness classification (mock-tested by --self-test).
#   200            -> READY
#   401 / 403      -> BLOCKED (identity/IAM blocks the request: fail fast)
#   404, not ready -> RETRY   (resource not visible yet)
#   404, ready     -> SERVING (platform says the engine is up; an
#                              app-generated 404 means the request
#                              reached the agent, so do not fail)
#   429 / 5xx      -> RETRY
# ---------------------------------------------------------------------------
classify_poll() {
  local code="$1" ready_flag="${2:-0}"
  case "$code" in
    200) echo "READY" ;;
    401|403) echo "BLOCKED" ;;
    404) if [ "$ready_flag" = "1" ]; then echo "SERVING"; else echo "RETRY"; fi ;;
    429|5*) echo "RETRY" ;;
    *) echo "RETRY" ;;
  esac
}

self_test() {
  local fails=0
  check() { # code ready expected label
    local got; got="$(classify_poll "$1" "$2")"
    if [ "$got" = "$3" ]; then echo "PASS: $4 -> $got";
    else echo "FAIL: $4 -> got $got, want $3"; fails=$((fails+1)); fi
  }
  check 200 0 READY   "real route returns 200"
  check 404 1 SERVING "404 while engine Ready (request reached agent)"
  check 404 0 RETRY   "404 before engine visible (keep polling)"
  check 403 0 BLOCKED "403 IAM block (fail fast)"
  check 401 0 BLOCKED "401 identity block (fail fast)"
  check 503 0 RETRY   "503 transient (keep polling)"
  check 429 0 RETRY   "429 transient (keep polling)"
  check 500 0 RETRY   "500 transient (keep polling)"
  check "" 0 RETRY    "empty code from transport failure (keep polling)"
  if [ "$fails" -eq 0 ]; then echo "SELF-TEST OK (${SCRIPT_VERSION})"; exit 0;
  else echo "SELF-TEST FAILED: $fails case(s)"; exit 1; fi
}
if [ "${1:-}" = "--self-test" ]; then self_test; fi

# ---------------------------------------------------------------------------
# Phase 0: project, region, CLIs, APIs
# ---------------------------------------------------------------------------
PROJECT_ID="${DEVSHELL_PROJECT_ID:-$(gcloud config get-value project 2>/dev/null || true)}"
[ "$PROJECT_ID" = "(unset)" ] && PROJECT_ID=""
while ! [[ "$PROJECT_ID" =~ ^[a-z][a-z0-9-]{4,28}[a-z0-9]$ ]]; do
  prompt_read PROJECT_ID "Project ID (auto-detection failed; copy it from the lab panel): "
done
gcloud config set project "$PROJECT_ID" >/dev/null || die "gcloud config set project $PROJECT_ID failed (see stderr above)."
PROJECT_NUMBER="$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)' 2>"$HOME/agent-access-project.err" || true)"
[ -n "$PROJECT_NUMBER" ] || { warn "Could not read project number:"; cat "$HOME/agent-access-project.err" >&2; }

REGION="${AGENT_REGION:-$(gcloud config get-value compute/region 2>/dev/null || true)}"
if [ -z "$REGION" ]; then
  REGION="$(gcloud compute project-info describe --project="$PROJECT_ID" \
    --format='value(commonInstanceMetadata.items[google-compute-default-region])' 2>/dev/null || true)"
fi
[ "$REGION" = "(unset)" ] && REGION=""
while ! [[ "$REGION" =~ ^[a-z]+-[a-z]+[0-9]+$ ]]; do
  prompt_read REGION "Region (copy the lab default region from the panel, e.g. us-central1): "
done
export PROJECT="$PROJECT_ID" GCP_PROJECT="$PROJECT_ID" GOOGLE_CLOUD_PROJECT="$PROJECT_ID"
export GOOGLE_CLOUD_LOCATION="global" CLOUDSDK_CORE_PROJECT="$PROJECT_ID"
log "Project: $PROJECT_ID (number: ${PROJECT_NUMBER:-unknown})  Region: $REGION"

for cli in gcloud bq curl python3; do
  command -v "$cli" >/dev/null 2>&1 || die "Required CLI not found: $cli"
done
log "CLI check: gcloud, bq, curl, python3 present."
PROJECT_IAM_ROUTE="rest"
if gcloud projects add-iam-policy-binding --help >/dev/null 2>&1; then
  PROJECT_IAM_ROUTE="gcloud"
  log "Route: project IAM via gcloud projects add-iam-policy-binding (--condition=None first, flag-less fallback)."
else
  warn "gcloud projects add-iam-policy-binding unavailable; project IAM will use the Cloud Resource Manager REST fallback."
fi
BQ_IAM_ROUTE="rest"
if bq add-iam-policy-binding --help >/dev/null 2>&1; then
  BQ_IAM_ROUTE="bq-cli"
  log "Route: dataset IAM via bq add-iam-policy-binding, verified by REST access-entry read-back (REST patch fallback)."
else
  log "Route: dataset IAM via BigQuery REST Dataset.access patch (bq CLI lacks add-iam-policy-binding)."
fi

log "Checking APIs (check-first; enabling is warn-and-continue in Qwiklabs)..."
REQUIRED_APIS=(aiplatform.googleapis.com bigquery.googleapis.com \
  storage.googleapis.com iam.googleapis.com cloudresourcemanager.googleapis.com \
  agentidentity.googleapis.com)
ENABLED_APIS="$(gcloud services list --enabled --project="$PROJECT_ID" \
  --format='value(config.name)' 2>/dev/null || true)"
MISSING_APIS=()
for api in "${REQUIRED_APIS[@]}"; do
  grep -qx "$api" <<<"$ENABLED_APIS" || MISSING_APIS+=("$api")
done
if [ "${#MISSING_APIS[@]}" -eq 0 ]; then
  log "All required APIs are already enabled."
else
  log "APIs not listed as enabled: ${MISSING_APIS[*]}"
  gcloud services enable "${MISSING_APIS[@]}" --project="$PROJECT_ID" 2>"$HOME/agent-access-apis.err" || {
    warn "Could not enable APIs (student accounts usually lack serviceusage.services.enable; lab APIs are normally pre-enabled). gcloud stderr:"
    tail -5 "$HOME/agent-access-apis.err" >&2
    warn "Continuing."
  }
fi

# REST helpers ---------------------------------------------------------------
AIPLATFORM_BASE="https://${REGION}-aiplatform.googleapis.com/v1beta1/projects/${PROJECT_ID}/locations/${REGION}"
HTTP_CODE=""; HTTP_BODY=""
api_call() { # method url [json-body] -> sets HTTP_CODE/HTTP_BODY; never dies (subshell-safe)
  local method="$1" url="$2" body="${3:-}"
  HTTP_CODE="000"; HTTP_BODY=""
  if [ -n "$body" ]; then
    if ! python3 -c "import json,sys; json.loads(sys.argv[1])" "$body" 2>/dev/null; then
      warn "Refusing to send invalid JSON body to $method $url"
      return 1
    fi
  fi
  local token=""
  token="$(gcloud auth print-access-token 2>"$HOME/agent-access-token.err" || true)"
  if [ -z "$token" ]; then
    warn "Could not obtain an access token. gcloud stderr:"
    cat "$HOME/agent-access-token.err" >&2
    return 1
  fi
  local resp="" errf
  errf="$(mktemp)"
  if [ -n "$body" ]; then
    resp="$(curl -sS -w $'\n%{http_code}' -X "$method" \
      -H "Authorization: Bearer ${token}" -H "Content-Type: application/json" \
      "$url" -d "$body" 2>"$errf" || true)"
  else
    resp="$(curl -sS -w $'\n%{http_code}' -X "$method" \
      -H "Authorization: Bearer ${token}" "$url" 2>"$errf" || true)"
  fi
  HTTP_CODE="$(tail -n1 <<<"$resp")"
  HTTP_BODY="$(sed '$d' <<<"$resp")"
  if ! [[ "$HTTP_CODE" =~ ^[0-9]{3}$ ]]; then
    HTTP_CODE="000"; HTTP_BODY=""
    warn "curl transport failure on $method $url. curl stderr:"
    cat "$errf" >&2
    rm -f "$errf"
    return 1
  fi
  rm -f "$errf"
  return 0
}
json_get() { # python-expr-on-d ; reads HTTP_BODY
  python3 -c "
import json,sys
try: d=json.loads(sys.argv[1])
except Exception: print(''); sys.exit(0)
try: print($1)
except Exception: print('')
" "${HTTP_BODY:-}" 2>/dev/null || true
}

save_state() {
  {
    printf 'ENGINE_ID=%q\n' "${ENGINE_ID:-}"
    printf 'PRINCIPAL=%q\n' "${PRINCIPAL:-}"
    printf 'PRINCIPAL_SOURCE=%q\n' "${PRINCIPAL_SOURCE:-}"
    printf 'DATASET=%q\n' "${DATASET:-}"
    printf 'TABLE=%q\n' "${TABLE:-}"
    printf 'AGENT_DIR=%q\n' "${AGENT_DIR:-}"
    printf 'DISPLAY_NAME=%q\n' "${DISPLAY_NAME:-}"
    printf 'UPDATE_DONE=%q\n' "${UPDATE_DONE:-}"
  } > "$STATE_FILE"
}
load_state() {
  [ -f "$STATE_FILE" ] || return 0
  # shellcheck disable=SC1090
  . "$STATE_FILE" 2>/dev/null || true
  log "Resume state loaded from $STATE_FILE (engine: ${ENGINE_ID:-none})."
}
ENGINE_ID=""; PRINCIPAL=""; PRINCIPAL_SOURCE=""; DATASET=""; TABLE=""; AGENT_DIR=""; DISPLAY_NAME=""; UPDATE_DONE=""
CODE_CHANGED_THIS_RUN=0; WRITE_PATCHED_THIS_RUN=0
load_state

# ---------------------------------------------------------------------------
# Phase 1: locate and prepare the pre-written BigQuery agent code
# ---------------------------------------------------------------------------
find_agent_py_local() {
  local f
  while IFS= read -r f; do
    if grep -q "BigQueryToolset" "$f" 2>/dev/null; then echo "$f"; return 0; fi
  done < <(find "$HOME" -maxdepth 5 -name agent.py -not -path "*/.local/*" 2>/dev/null | head -20)
  return 1
}

locate_agent_code() {
  if [ -n "$AGENT_DIR" ] && [ -f "$AGENT_DIR/agent.py" ]; then
    log "Resume: reusing agent code at $AGENT_DIR"; return 0
  fi
  local found=""
  found="$(find_agent_py_local || true)"
  if [ -n "$found" ]; then
    AGENT_DIR="$(dirname "$found")"
    log "Found BigQuery agent code locally: $found"
    return 0
  fi
  local bucket="gs://${PROJECT_ID}-bucket"
  log "No local agent code; checking lab bucket ${bucket} ..."
  if gcloud storage ls "$bucket" >/dev/null 2>&1; then
    local remote_agent=""
    local pat
    for pat in "**/agent.py" "*/agent.py" "agent.py"; do
      remote_agent="$(gcloud storage ls "${bucket}/${pat}" 2>/dev/null | head -1 || true)"
      [ -n "$remote_agent" ] && break
    done
    if [ -n "$remote_agent" ]; then
      # Code root = the prefix above the agent folder (holds requirements.txt).
      local agent_prefix="${remote_agent%/agent.py}"
      local root_prefix="${agent_prefix%/*}"
      local dest="$HOME/agent-access-lab-code"
      mkdir -p "$dest"
      log "Downloading lab code ${root_prefix} -> ${dest}"
      if ! gcloud storage cp -r "${root_prefix}" "$dest/" >"$HOME/agent-access-storage.err" 2>&1; then
        warn "Copy of ${root_prefix} failed; trying ${agent_prefix}. gcloud output:"
        tail -5 "$HOME/agent-access-storage.err" >&2
        gcloud storage cp -r "${agent_prefix}" "$dest/" || warn "Copy of ${agent_prefix} also failed (see stderr above)."
      fi
      found="$(find_agent_py_local || true)"
      if [ -n "$found" ]; then AGENT_DIR="$(dirname "$found")"; log "Agent code ready: $found"; return 0; fi
    fi
    log "Bucket listing (for reference):"
    gcloud storage ls "$bucket" 2>/dev/null | head -20 || true
  fi
  local src=""
  while [ -z "$src" ]; do
    prompt_read src "Agent code location not auto-detected. Paste the gs:// path or local folder from your lab text: "
    if [[ "$src" == gs://* ]]; then
      mkdir -p "$HOME/agent-access-lab-code"
      gcloud storage cp -r "$src" "$HOME/agent-access-lab-code/" || { warn "Copy from $src failed (see stderr above)."; src=""; }
      found="$(find_agent_py_local || true)"
      [ -n "$found" ] && AGENT_DIR="$(dirname "$found")"
    elif [ -f "$src/agent.py" ]; then
      AGENT_DIR="$src"
    elif [ -f "$src" ] && [ "$(basename "$src")" = "agent.py" ]; then
      AGENT_DIR="$(dirname "$src")"
    else
      warn "No agent.py found at '$src'."; src=""
    fi
  done
  log "Agent code ready: $AGENT_DIR/agent.py"
}
locate_agent_code
CODE_ROOT="$(dirname "$AGENT_DIR")"
AGENT_FOLDER="$(basename "$AGENT_DIR")"
log "Validating agent code (runtime check, guide names are not trusted):"
grep -n "root_agent\|BigQueryToolset\|BigQueryToolConfig\|WriteMode\|write_mode" "$AGENT_DIR/agent.py" | head -20 || true
grep -q "root_agent" "$AGENT_DIR/agent.py" || die "agent.py has no root_agent; wrong code folder."
grep -q "BigQueryToolset" "$AGENT_DIR/agent.py" || die "agent.py has no BigQueryToolset; wrong code folder."

# Install dependencies (lab requirements include the ADK version matched
# to Agent Runtime).
export PATH="$PATH:$HOME/.local/bin"
pip_install() { # pip args... -> fail-fast with real pip output on error
  local logf="$HOME/agent-access-pip.log"
  log "pip install $* ..."
  if python3 -m pip install "$@" >"$logf" 2>&1; then tail -3 "$logf"; return 0; fi
  warn "pip install failed ($*). Last pip output:"
  tail -40 "$logf" >&2
  return 1
}
bq_toolset_import_ok() {
  python3 -c "from google.adk.integrations.bigquery import BigQueryToolset" 2>/dev/null || \
  python3 -c "from google.adk.tools.bigquery import BigQueryToolset" 2>/dev/null
}
REQ=""
for cand in "$CODE_ROOT/requirements.txt" "$AGENT_DIR/requirements.txt"; do
  [ -f "$cand" ] && REQ="$cand" && break
done
if command -v adk >/dev/null 2>&1 && bq_toolset_import_ok; then
  log "Resume: adk CLI and BigQuery toolset already importable; skipping pip install."
elif [ -n "$REQ" ]; then
  pip_install -r "$REQ" || die "pip install -r $REQ failed; fix the pip errors above and rerun."
else
  warn "No requirements.txt found next to the agent code."
fi
if ! command -v adk >/dev/null 2>&1; then
  pip_install google-adk || die "pip install google-adk failed; see pip output above."
fi
command -v adk >/dev/null 2>&1 || die "adk CLI unavailable after install attempts. Fallback: deploy with the Agent Platform SDK (client.runtimes.create with identity_type=AGENT_IDENTITY, api_version v1beta1); see the guide."
bq_toolset_import_ok || warn "BigQuery toolset import check failed locally; verify $REQ includes the ADK BigQuery dependencies before deploying."
# Detect adk deploy flags from the installed CLI help (whole-token match;
# underscore and hyphen spellings both accepted).
ADK_HELP="$(adk deploy agent_engine --help 2>&1 || true)"
[ -n "$ADK_HELP" ] || die "adk deploy agent_engine --help produced no output; cannot verify deploy flags."
ADK_TOKENS="$(grep -oE -- '--[a-zA-Z][a-zA-Z0-9_-]*' <<<"$ADK_HELP" | sort -u)"
adk_flag() { # logical_name -> prints the spelling present in --help
  local n="$1" h="${1//_/-}"
  if grep -qx -- "--$n" <<<"$ADK_TOKENS"; then echo "--$n"; return 0; fi
  if [ "$h" != "$n" ] && grep -qx -- "--$h" <<<"$ADK_TOKENS"; then echo "--$h"; return 0; fi
  return 1
}
ADK_FLAG_PROJECT="$(adk_flag project)" || die "adk deploy agent_engine --help lists no project flag; installed ADK version is incompatible."
ADK_FLAG_REGION="$(adk_flag region)" || die "adk deploy agent_engine --help lists no region flag; installed ADK version is incompatible."
ADK_FLAG_DISPLAY="$(adk_flag display_name)" || die "adk deploy agent_engine --help lists no display-name flag; cannot set the checker-visible agent name."
ADK_FLAG_STAGING="$(adk_flag staging_bucket || true)"
ADK_FLAG_CONFIG="$(adk_flag agent_engine_config_file || true)"
log "Route: adk deploy agent_engine flags detected: $ADK_FLAG_PROJECT $ADK_FLAG_REGION $ADK_FLAG_DISPLAY staging=${ADK_FLAG_STAGING:-<none>} config=${ADK_FLAG_CONFIG:-<auto>}"

# .env for the agent (ADC + project). MODEL only if the code reads it.
ENV_FILE="$AGENT_DIR/.env"
if [ ! -f "$ENV_FILE" ] || ! grep -q "GOOGLE_CLOUD_PROJECT" "$ENV_FILE"; then
  cat > "$ENV_FILE" <<EOF
GOOGLE_GENAI_USE_VERTEXAI=TRUE
GOOGLE_CLOUD_PROJECT=${PROJECT_ID}
GOOGLE_CLOUD_LOCATION=global
EOF
  CODE_CHANGED_THIS_RUN=1
  log "Wrote $ENV_FILE"
fi
if grep -qE 'environ(\.get)?\(["'"'"']MODEL|getenv\(["'"'"']MODEL' "$AGENT_DIR/agent.py" \
   && ! grep -q "^MODEL=" "$ENV_FILE"; then
  MODEL_ID=""
  while ! [[ "$MODEL_ID" =~ ^[A-Za-z0-9._-]+$ ]]; do
    prompt_read MODEL_ID "Model ID (the code reads MODEL from .env; copy the model id from your lab panel/task text): "
  done
  echo "MODEL=${MODEL_ID}" >> "$ENV_FILE"
  CODE_CHANGED_THIS_RUN=1
  log "MODEL=${MODEL_ID} added to .env"
fi

# Configure the ADK BigQuery toolset to allow writes (the agent must
# query AND update). Patch only recognised shapes; show the diff.
log "Checking BigQuery write mode in agent.py ..."
PATCH_LOG="$HOME/agent-access-writemode.log"
python3 - "$AGENT_DIR/agent.py" >"$PATCH_LOG" 2>&1 <<'PY'
import ast, shutil, sys
path = sys.argv[1]
src = open(path).read()
try:
    tree = ast.parse(src)
except SyntaxError as e:
    print(f"SYNTAX_ERROR: {e}"); sys.exit(3)
lines = src.splitlines(keepends=True)
starts = [0]
for ln in lines: starts.append(starts[-1] + len(ln))
def off(lineno, col): return starts[lineno-1] + col
def call_name(node):
    f = node.func
    if isinstance(f, ast.Name): return f.id
    if isinstance(f, ast.Attribute): return f.attr
    return ""
for n in ast.walk(tree):
    if isinstance(n, ast.Attribute) and n.attr == "ALLOWED" and isinstance(n.value, ast.Name) and n.value.id == "WriteMode":
        print("ALREADY_ALLOWED"); sys.exit(0)
calls = [n for n in ast.walk(tree) if isinstance(n, ast.Call)]
tool_configs = [c for c in calls if call_name(c) == "BigQueryToolConfig"]
toolsets = [c for c in calls if call_name(c) == "BigQueryToolset"]
edits = []
need_toolconfig_import = False
def patch_config_call(c):
    for kw in c.keywords:
        if kw.arg == "write_mode":
            v = kw.value
            if isinstance(v, ast.Attribute) and isinstance(v.value, ast.Name) and v.value.id == "WriteMode" and v.attr in ("BLOCKED", "PROTECTED"):
                edits.append((off(v.lineno, v.col_offset), off(v.end_lineno, v.end_col_offset), "WriteMode.ALLOWED"))
                return True
            return False
    fend = off(c.func.end_lineno, c.func.end_col_offset)
    i = src.index("(", fend)
    edits.append((i+1, i+1, "write_mode=WriteMode.ALLOWED, "))
    return True
patched = False
if tool_configs:
    patched = patch_config_call(tool_configs[0])
elif toolsets:
    ts = toolsets[0]
    kwargs = {kw.arg for kw in ts.keywords if kw.arg}
    if "bigquery_tool_config" not in kwargs:
        fend = off(ts.func.end_lineno, ts.func.end_col_offset)
        i = src.index("(", fend)
        edits.append((i+1, i+1, "bigquery_tool_config=BigQueryToolConfig(write_mode=WriteMode.ALLOWED), "))
        need_toolconfig_import = True
        patched = True
if not patched:
    print("UNRECOGNISED_SHAPE"); sys.exit(2)
imported = set()
last_adk_import_end = 0
mod_base = None
for n in tree.body:
    if isinstance(n, ast.ImportFrom) and n.module and n.module.startswith("google.adk"):
        last_adk_import_end = off(n.end_lineno, n.end_col_offset)
        while last_adk_import_end < len(src) and src[last_adk_import_end] != "\n": last_adk_import_end += 1
        if last_adk_import_end < len(src): last_adk_import_end += 1
        for a in n.names: imported.add(a.asname or a.name)
        if "integrations.bigquery" in n.module: mod_base = "google.adk.integrations.bigquery"
        elif "tools.bigquery" in n.module and mod_base is None: mod_base = "google.adk.tools.bigquery"
if mod_base is None: mod_base = "google.adk.integrations.bigquery"
need = []
if "WriteMode" not in imported: need.append("WriteMode")
if need_toolconfig_import and "BigQueryToolConfig" not in imported: need.append("BigQueryToolConfig")
if need:
    edits.append((last_adk_import_end, last_adk_import_end, f"from {mod_base}.config import {', '.join(need)}\n"))
edits.sort(key=lambda e: e[0], reverse=True)
out = src
for st, en, r in edits: out = out[:st] + r + out[en:]
try:
    ast.parse(out)
except SyntaxError as e:
    print(f"PATCH_SYNTAX_ERROR: {e}"); sys.exit(3)
shutil.copy(path, path + ".bak-fix3")
open(path, "w").write(out)
print("PATCHED")
PY
PATCH_RC=$?
cat "$PATCH_LOG"
if [ "$PATCH_RC" -eq 0 ]; then
  if grep -q "PATCHED" "$PATCH_LOG"; then WRITE_PATCHED_THIS_RUN=1; CODE_CHANGED_THIS_RUN=1; fi
elif [ "$PATCH_RC" -eq 2 ]; then
  warn "Could not auto-patch the BigQuery write mode (unrecognised code shape)."
  echo "Manual edit required in $AGENT_DIR/agent.py:"
  echo "  Ensure the toolset is created with a config that allows writes, e.g.:"
  echo "    from google.adk.integrations.bigquery.config import BigQueryToolConfig, WriteMode"
  echo "    tool_config = BigQueryToolConfig(write_mode=WriteMode.ALLOWED)"
  echo "    bigquery_toolset = BigQueryToolset(credentials_config=..., bigquery_tool_config=tool_config)"
  prompt_pause "Press Enter after editing agent.py (or Ctrl+C to stop): "
  grep -q "WriteMode.ALLOWED" "$AGENT_DIR/agent.py" || die "agent.py still has no WriteMode.ALLOWED after the manual edit; fix the BigQuery tool config and rerun."
  WRITE_PATCHED_THIS_RUN=1; CODE_CHANGED_THIS_RUN=1
else
  die "Write-mode patcher failed (exit $PATCH_RC); see the patcher output above."
fi
if [ -f "$AGENT_DIR/agent.py.bak-fix3" ]; then
  log "agent.py patched for write mode. Diff:"
  diff -u "$AGENT_DIR/agent.py.bak-fix3" "$AGENT_DIR/agent.py" || true
fi
python3 -m py_compile "$AGENT_DIR/agent.py" || die "agent.py does not compile after patching; inspect $AGENT_DIR/agent.py (backup: agent.py.bak-fix3)."
grep -q "WriteMode.ALLOWED" "$AGENT_DIR/agent.py" || die "WriteMode.ALLOWED not present after patching; refusing to deploy a read-only agent."
log "agent.py compiles."

# Agent Identity: .agent_engine_config.json instructs Agent Runtime to
# provision a dedicated SPIFFE identity for this deployment.
grep -q "AGENT_IDENTITY" "$AGENT_DIR/.agent_engine_config.json" 2>/dev/null || CODE_CHANGED_THIS_RUN=1
python3 - "$AGENT_DIR/.agent_engine_config.json" <<'PY' || die "Could not write the Agent Identity config."
import json, sys
path = sys.argv[1]
try:
    cfg = json.load(open(path))
    if not isinstance(cfg, dict): cfg = {}
except Exception:
    cfg = {}
cfg["identity_type"] = "AGENT_IDENTITY"
json.dump(cfg, open(path, "w"), indent=2)
print(json.dumps(cfg))
PY
python3 -c "import json,sys; json.load(open(sys.argv[1]))" "$AGENT_DIR/.agent_engine_config.json" \
  && log "Agent Identity config written: $AGENT_DIR/.agent_engine_config.json"

# ---------------------------------------------------------------------------
# Phase 2: deploy to Agent Runtime (resume-safe)
# ---------------------------------------------------------------------------
ENGINES_TSV=""; LIST_HTTP=""
refresh_engines() { # plain call: sets ENGINES_TSV + LIST_HTTP globals
  api_call GET "${AIPLATFORM_BASE}/reasoningEngines"
  LIST_HTTP="$HTTP_CODE"
  ENGINES_TSV=""
  if [ "$HTTP_CODE" != "200" ]; then
    warn "List engines HTTP $HTTP_CODE: ${HTTP_BODY:0:300}"
    return 1
  fi
  ENGINES_TSV="$(python3 -c "
import json,sys
try: d=json.loads(sys.argv[1])
except Exception: sys.exit(1)
for e in d.get('reasoningEngines',[]):
    name=e.get('name',''); eid=name.rsplit('/',1)[-1]
    spec=e.get('spec',{}) or {}
    ident=spec.get('effectiveIdentity') or spec.get('effective_identity') or ''
    itype=spec.get('identityType') or spec.get('identity_type') or ''
    print(f\"{eid}\t{e.get('displayName','')}\t{ident}\t{e.get('createTime','')}\t{itype}\")
" "$HTTP_BODY")" || { warn "Could not parse the reasoningEngines list response."; return 1; }
  return 0
}
pick_engine_by_name() { # displayName -> newest createTime match, or empty
  [ -n "$ENGINES_TSV" ] || return 0
  awk -F'\t' -v dn="$1" '$2==dn' <<<"$ENGINES_TSV" | sort -t$'\t' -k4 -r | head -1 | cut -f1
}

engine_get() { # ENGINE_ID -> sets HTTP_CODE/HTTP_BODY
  api_call GET "${AIPLATFORM_BASE}/reasoningEngines/$1"
}
verify_engine_identity_type() {
  local itype
  itype="$(json_get "d.get('spec',{}).get('identityType') or d.get('spec',{}).get('identity_type') or ''")"
  if [ -n "$itype" ] && [ "$itype" != "AGENT_IDENTITY" ]; then
    die "Engine $ENGINE_ID has identityType=$itype, not AGENT_IDENTITY: this deployment did not enable Agent Identity (check .agent_engine_config.json and the ADK version). Delete this engine in Console > Agent Runtime, then rerun this script; it redeploys with Agent Identity and re-grants IAM for the new principal."
  fi
  [ -n "$itype" ] && log "Engine identityType verified: $itype"
  return 0
}
readback_engine() { # bounded GET poll: the deployed engine must be readable
  local i dn
  for i in $(seq 1 6); do
    engine_get "$ENGINE_ID"
    if [ "$HTTP_CODE" = "200" ]; then
      dn="$(json_get "d.get('displayName','')")"
      [ "$dn" = "$DISPLAY_NAME" ] || warn "Engine displayName read-back is '$dn', expected '$DISPLAY_NAME'."
      verify_engine_identity_type
      return 0
    fi
    log "Engine read-back attempt $i/6: HTTP $HTTP_CODE; retrying in 10s..."
    sleep 10
  done
  warn "Engine read-back failed. Last HTTP $HTTP_CODE: ${HTTP_BODY:0:400}"
  return 1
}

DISPLAY_NAME_SOURCE="default"
if [ -n "${AGENT_DISPLAY_NAME:-}" ]; then
  DISPLAY_NAME="$AGENT_DISPLAY_NAME"; DISPLAY_NAME_SOURCE="env"
elif [ -n "$DISPLAY_NAME" ]; then
  DISPLAY_NAME_SOURCE="state"
else
  DISPLAY_NAME="BigQuery Invoice Agent"
fi
log "Agent display name: $DISPLAY_NAME (source: $DISPLAY_NAME_SOURCE)."

ENGINE_REUSED=0
if [ "${FORCE_REDEPLOY:-0}" = "1" ]; then
  warn "FORCE_REDEPLOY=1: ignoring saved/existing engines; a fresh engine (new principal) will be deployed."
  ENGINE_ID=""; PRINCIPAL=""; PRINCIPAL_SOURCE=""
fi
if [ -n "$ENGINE_ID" ]; then
  engine_get "$ENGINE_ID"
  if [ "$HTTP_CODE" = "200" ]; then
    log "Resume: engine $ENGINE_ID already deployed; skipping deploy."
    ENGINE_REUSED=1
  else
    warn "Saved engine $ENGINE_ID not reachable (HTTP $HTTP_CODE); will redeploy."
    ENGINE_ID=""
  fi
fi
if [ -z "$ENGINE_ID" ] && [ "${FORCE_REDEPLOY:-0}" != "1" ]; then
  if refresh_engines; then
    if [ -n "$ENGINES_TSV" ]; then
      log "Existing reasoning engines in $REGION:"
      echo "$ENGINES_TSV" | sed 's/^/  /'
      ENGINE_ID="$(pick_engine_by_name "$DISPLAY_NAME")"
      if [ -n "$ENGINE_ID" ]; then
        log "Resume: found existing engine '$DISPLAY_NAME' ($ENGINE_ID); skipping deploy."
        ENGINE_REUSED=1
      fi
    fi
  elif [ "$LIST_HTTP" = "401" ] || [ "$LIST_HTTP" = "403" ]; then
    die "Cannot list reasoning engines (HTTP $LIST_HTTP); refusing to deploy blind (duplicate-engine risk). Check aiplatform permissions and rerun."
  else
    warn "Engine list failed (HTTP $LIST_HTTP); continuing to deploy (deploy errors fail fast)."
  fi
fi
if [ "$ENGINE_REUSED" -eq 1 ]; then
  readback_engine || die "Existing engine $ENGINE_ID is not readable; see the read-back output above."
  if [ "$CODE_CHANGED_THIS_RUN" -eq 1 ]; then
    die "Agent code/config changed this run (write mode, .env, or identity config), but engine $ENGINE_ID runs the previously deployed code. Delete engine $ENGINE_ID in Console > Agent Runtime > your agent > Delete, then rerun this script: it redeploys the patched code and re-grants IAM to the new principal. (Or rerun with FORCE_REDEPLOY=1 and delete the old engine afterwards so the checker sees only the new one.)"
  fi
fi
if [ -z "$ENGINE_ID" ]; then
  if [ "$DISPLAY_NAME_SOURCE" = "default" ]; then
    DN_IN=""
    prompt_read DN_IN "Agent display name (copy from your lab task text, or press Enter for '$DISPLAY_NAME'): "
    [ -n "$DN_IN" ] && DISPLAY_NAME="$DN_IN"
    log "Agent display name: $DISPLAY_NAME"
  fi
  STAGING_BUCKET=""
  if [ -n "$ADK_FLAG_STAGING" ]; then
    STAGING_BUCKET="gs://${PROJECT_ID}-bucket"
    while ! gcloud storage ls "$STAGING_BUCKET" >"$HOME/agent-access-storage.err" 2>&1; do
      warn "Staging bucket $STAGING_BUCKET is not accessible:"
      tail -3 "$HOME/agent-access-storage.err" >&2
      prompt_read STAGING_BUCKET "Staging bucket (gs://...; copy from your lab panel/task text): "
      [[ "$STAGING_BUCKET" =~ ^gs://[A-Za-z0-9._-]+$ ]] || { warn "Bucket must look like gs://name"; STAGING_BUCKET="gs://invalid-"; }
    done
  else
    log "Installed adk has no staging-bucket flag; deploying without it (ADK default staging)."
  fi
  log "Deploying agent to Agent Runtime (takes several minutes)..."
  DEPLOY_LOG="$HOME/agent-access-deploy.log"
  ADK_ARGS=("$ADK_FLAG_PROJECT" "$PROJECT_ID" "$ADK_FLAG_REGION" "$REGION" "$ADK_FLAG_DISPLAY" "$DISPLAY_NAME")
  [ -n "$ADK_FLAG_STAGING" ] && ADK_ARGS+=("$ADK_FLAG_STAGING" "$STAGING_BUCKET")
  [ -n "$ADK_FLAG_CONFIG" ] && ADK_ARGS+=("$ADK_FLAG_CONFIG" "$AGENT_DIR/.agent_engine_config.json")
  ( cd "$CODE_ROOT" && adk deploy agent_engine "${ADK_ARGS[@]}" "$AGENT_FOLDER" ) 2>&1 | tee "$DEPLOY_LOG"
  DEPLOY_RC=${PIPESTATUS[0]}
  if [ "$DEPLOY_RC" -ne 0 ]; then
    warn "adk deploy failed (exit $DEPLOY_RC). Last deploy output:"
    tail -60 "$DEPLOY_LOG" >&2
    die "Deployment failed; fix the error above and rerun (resume-safe)."
  fi
  ENGINE_ID="$(grep -oE 'reasoningEngines/[0-9]+' "$DEPLOY_LOG" | tail -1 | cut -d/ -f2 || true)"
  if [ -z "$ENGINE_ID" ]; then
    refresh_engines || true
    ENGINE_ID="$(pick_engine_by_name "$DISPLAY_NAME")"
  fi
  [ -n "$ENGINE_ID" ] || die "Deployment reported success but no reasoningEngines ID could be parsed. See $DEPLOY_LOG"
  readback_engine || die "Deployed engine $ENGINE_ID failed read-back; see the output above and $DEPLOY_LOG"
  log "Deployed engine: projects/${PROJECT_ID}/locations/${REGION}/reasoningEngines/${ENGINE_ID}"
fi
save_state
echo ">>> Check my progress: deploy task (agent on Agent Runtime) <<<"

# Readiness: poll the real GET endpoint, then create a session.
METHODS_CSV=""
pick_method() { # candidates... -> first present in METHODS_CSV, else first candidate
  local c
  for c in "$@"; do
    case ",$METHODS_CSV," in *",$c,"*) echo "$c"; return 0 ;; esac
  done
  echo "$1"
}
wait_engine_ready() {
  local start=$SECONDS deadline=$((SECONDS + 300)) ready_flag=0
  while [ $SECONDS -lt $deadline ]; do
    engine_get "$ENGINE_ID"
    local cls; cls="$(classify_poll "$HTTP_CODE" "$ready_flag")"
    case "$cls" in
      READY)
        METHODS_CSV="$(json_get "','.join(m.get('name','') for m in d.get('spec',{}).get('classMethods',[]))")"
        log "Engine GET 200 (elapsed $((SECONDS-start))s). classMethods: ${METHODS_CSV:-unknown}"
        ready_flag=1
        if create_session; then log "Engine ready (session created)."; return 0; fi
        log "Session creation not ready yet; retrying in 15s (elapsed $((SECONDS-start))s)..."
        ;;
      SERVING)
        log "Engine reported Ready earlier; 404 on probe means the request reached the agent. Continuing."
        return 0 ;;
      BLOCKED)
        warn "Engine probe blocked (HTTP $HTTP_CODE): ${HTTP_BODY:0:400}"
        print_diagnostics; return 1 ;;
      RETRY)
        log "Engine not ready yet (HTTP $HTTP_CODE, elapsed $((SECONDS-start))s); retrying in 15s..." ;;
    esac
    sleep 15
  done
  warn "Engine readiness poll timed out after $((SECONDS-start))s."
  print_diagnostics
  return 1
}

SESSION_ID=""
create_session() {
  local method payload
  method="$(pick_method async_create_session create_session)"
  payload="$(python3 -c "
import json,sys
print(json.dumps({'class_method':sys.argv[1],'input':{'user_id':sys.argv[2]}}))
" "$method" "$USER_ID")" || { warn "Could not build the create-session payload."; return 1; }
  api_call POST "${AIPLATFORM_BASE}/reasoningEngines/${ENGINE_ID}:query" "$payload"
  if [ "$HTTP_CODE" = "200" ]; then
    SESSION_ID="$(json_get "d.get('output',{}).get('id') or d.get('output',{}).get('session_id') or d.get('output',{}).get('sessionId') or (d.get('output',{}).get('name','').rsplit('/',1)[-1] if d.get('output',{}).get('name') else '')")"
    [ -n "$SESSION_ID" ] && return 0
    warn "Create session returned 200 but no session id in output: ${HTTP_BODY:0:300}"
    return 1
  fi
  warn "Create session ($method) HTTP $HTTP_CODE: ${HTTP_BODY:0:300}"
  return 1
}

QUERY_TEXT=""; QUERY_PERM_ERROR=0; QUERY_WRITE_BLOCKED=0; QUERY_HTTP="000"
agent_query() { # message -> sets QUERY_TEXT, QUERY_PERM_ERROR, QUERY_WRITE_BLOCKED, QUERY_HTTP
  QUERY_TEXT=""; QUERY_PERM_ERROR=0; QUERY_WRITE_BLOCKED=0; QUERY_HTTP="000"
  local msg="$1"
  [ -n "$SESSION_ID" ] || create_session || return 1
  local method payload token="" raw="" errf
  method="$(pick_method async_stream_query stream_query)"
  payload="$(python3 -c "
import json,sys
print(json.dumps({'class_method':sys.argv[1],'input':{'user_id':sys.argv[2],'session_id':sys.argv[3],'message':sys.argv[4]}}))
" "$method" "$USER_ID" "$SESSION_ID" "$msg")" || { warn "Could not build the agent query payload."; return 1; }
  token="$(gcloud auth print-access-token 2>"$HOME/agent-access-token.err" || true)"
  if [ -z "$token" ]; then
    warn "No access token for agent query. gcloud stderr:"
    cat "$HOME/agent-access-token.err" >&2
    return 1
  fi
  errf="$(mktemp)"
  raw="$(curl -sS -w $'\n%{http_code}' -H "Authorization: Bearer ${token}" -H "Content-Type: application/json" \
    "${AIPLATFORM_BASE}/reasoningEngines/${ENGINE_ID}:streamQuery?alt=sse" -d "$payload" 2>"$errf" || true)"
  QUERY_HTTP="$(tail -n1 <<<"$raw")"
  raw="$(sed '$d' <<<"$raw")"
  if ! [[ "$QUERY_HTTP" =~ ^[0-9]{3}$ ]]; then
    QUERY_HTTP="000"
    warn "Agent query transport failure. curl stderr:"
    cat "$errf" >&2
  fi
  rm -f "$errf"
  QUERY_TEXT="$(python3 -c "
import json,sys
texts=[]
for line in sys.stdin.read().splitlines():
    line=line.strip()
    if line.startswith('data:'): line=line[5:].strip()
    if not line.startswith('{'): continue
    try: ev=json.loads(line)
    except Exception: continue
    def walk(o):
        if isinstance(o,dict):
            if isinstance(o.get('text'),str): texts.append(o['text'])
            for v in o.values(): walk(v)
        elif isinstance(o,list):
            for v in o: walk(v)
    walk(ev)
print('\n'.join(texts))
" <<<"$raw")"
  if [ "$QUERY_HTTP" = "401" ] || [ "$QUERY_HTTP" = "403" ] || grep -qiE 'PERMISSION_DENIED|does not have permission|permission denied|accessDenied|bigquery.*permission' <<<"$raw $QUERY_TEXT"; then
    QUERY_PERM_ERROR=1
  fi
  if grep -qiE 'write mode|writes? (are )?blocked|read-only mode|WriteMode\.BLOCKED' <<<"$raw $QUERY_TEXT"; then
    QUERY_WRITE_BLOCKED=1
  fi
  [ -n "$QUERY_TEXT" ] || QUERY_TEXT="$(head -c 1500 <<<"$raw")"
  if [ "$QUERY_HTTP" != "200" ]; then
    warn "Agent query HTTP $QUERY_HTTP: ${QUERY_TEXT:0:300}"
  fi
  return 0
}

print_diagnostics() {
  echo "--- Diagnostics ---"
  engine_get "$ENGINE_ID" || true
  echo "Engine GET HTTP ${HTTP_CODE:-?}: ${HTTP_BODY:0:600}"
  echo "Project IAM bindings for principal ${PRINCIPAL:-<unknown>}:"
  project_bindings_for_principal || true
  echo "Recent Agent Runtime log lines (best effort):"
  gcloud logging read "resource.type=\"aiplatform.googleapis.com/ReasoningEngine\" AND resource.labels.reasoning_engine_id=\"${ENGINE_ID}\"" \
    --project="$PROJECT_ID" --limit=20 --format='value(textPayload)' 2>/dev/null | head -20 || \
    echo "(no logs readable with that filter; open Agent Runtime > your agent > Logs in the console)"
  echo "--- End diagnostics ---"
}

# wait_engine_ready is invoked after the IAM helpers below are defined.

# ---------------------------------------------------------------------------
# Phase 3: agent principal, BigQuery target, access-failure check, IAM
# ---------------------------------------------------------------------------
resolve_principal() {
  local start=$SECONDS deadline=$((SECONDS + 180)) ident=""
  while [ $SECONDS -lt $deadline ]; do
    engine_get "$ENGINE_ID"
    if [ "$HTTP_CODE" = "200" ]; then
      verify_engine_identity_type
      ident="$(json_get "d.get('spec',{}).get('effectiveIdentity') or d.get('spec',{}).get('effective_identity') or ''")"
      [ -n "$ident" ] && break
    fi
    log "Waiting for spec.effectiveIdentity (HTTP $HTTP_CODE, elapsed $((SECONDS-start))s); retrying in 15s..."
    sleep 15
  done
  if [ -n "$ident" ]; then
    case "$ident" in
      *@*.iam.gserviceaccount.com)
        die "Engine effectiveIdentity is a service account ($ident), not an Agent Identity: this deployment did not enable AGENT_IDENTITY. Delete engine $ENGINE_ID in Console > Agent Runtime and rerun this script." ;;
      principalSet://*)
        die "Engine effectiveIdentity is a principalSet ($ident), not a single-agent principal; refusing to grant IAM to a set." ;;
      principal://*) PRINCIPAL="$ident" ;;
      spiffe://*)    PRINCIPAL="principal://${ident#spiffe://}" ;;
      *)             PRINCIPAL="principal://${ident}" ;;
    esac
    PRINCIPAL_SOURCE="api"
    log "Agent principal from API (spec.effectiveIdentity): $PRINCIPAL"
  else
    warn "spec.effectiveIdentity still empty after $((SECONDS-start))s; constructing the principal from the trust domain."
    local org_id="" trust=""
    org_id="$(gcloud projects get-ancestors "$PROJECT_ID" --format='value(id,type)' 2>"$HOME/agent-access-ancestors.err" | awk -F'\t' '$2=="organization"{print $1; exit}' || true)"
    [ -n "$org_id" ] || { warn "No organization ancestor found (or lookup failed):"; tail -3 "$HOME/agent-access-ancestors.err" >&2; }
    if [ -n "$org_id" ] && [ -n "$PROJECT_NUMBER" ]; then
      trust="agents.global.org-${org_id}.system.id.goog"
    elif [ -n "$PROJECT_NUMBER" ]; then
      trust="agents.global.proj-${PROJECT_NUMBER}.system.id.goog"
    fi
    if [ -n "$trust" ]; then
      PRINCIPAL="principal://${trust}/resources/aiplatform/projects/${PROJECT_NUMBER}/locations/${REGION}/reasoningEngines/${ENGINE_ID}"
      PRINCIPAL_SOURCE="constructed"
      warn "Constructed principal: $PRINCIPAL"
      warn "Verify it in Console > Agent Runtime > your agent > Identity tab before clicking Check my progress."
      local corrected=""
      prompt_read corrected "Press Enter to accept the constructed principal, or paste the corrected principal://... value: "
      if [ -n "$corrected" ]; then PRINCIPAL="$corrected"; PRINCIPAL_SOURCE="manual"; fi
    else
      prompt_read PRINCIPAL "Project number/org unknown. Paste the agent principal from Console > Agent Runtime > your agent > Identity (principal://...): "
      PRINCIPAL_SOURCE="manual"
    fi
  fi
  [[ "$PRINCIPAL" =~ ^principal://[A-Za-z0-9._/:-]+$ ]] || die "Agent principal has an unexpected shape: '$PRINCIPAL'. Copy the exact principal:// value from the console Identity tab and rerun."
  save_state
}

detect_bq_target() {
  if [ -n "$DATASET" ] && [ -n "$TABLE" ]; then
    log "Resume: BigQuery target ${DATASET}.${TABLE}"; return 0
  fi
  log "Discovering BigQuery datasets/tables at run time..."
  local datasets=""
  datasets="$(bq ls --project_id="$PROJECT_ID" --format=prettyjson 2>"$HOME/agent-access-bq.err" | \
    python3 -c "
import json,sys
try:
    for d in json.load(sys.stdin): print(d['datasetReference']['datasetId'])
except Exception: pass
" 2>/dev/null || true)"
  if [ -z "$datasets" ]; then
    warn "bq ls datasets returned nothing. bq stderr:"
    tail -5 "$HOME/agent-access-bq.err" >&2
    datasets="$(bq ls --project_id="$PROJECT_ID" 2>/dev/null | awk 'NR>2{print $1}' || true)"
  fi
  local invoice_matches="" ds
  for ds in $datasets; do
    local tables=""
    tables="$(bq ls --project_id="$PROJECT_ID" --format=prettyjson "$ds" 2>/dev/null | \
      python3 -c "
import json,sys
try:
    for t in json.load(sys.stdin): print(t['tableReference']['tableId'])
except Exception: pass
" 2>/dev/null || true)"
    [ -n "$tables" ] || tables="$(bq ls --project_id="$PROJECT_ID" "$ds" 2>/dev/null | awk 'NR>2{print $1}' || true)"
    local t
    for t in $tables; do
      log "  candidate: ${ds}.${t}"
      if [[ "${t,,}" == *invoice* ]]; then invoice_matches="${invoice_matches}${ds}.${t}"$'\n'; fi
    done
  done
  local match_count=0
  [ -n "$invoice_matches" ] && match_count="$(grep -c . <<<"$invoice_matches")"
  if [ "$match_count" -eq 1 ]; then
    local found; found="$(head -1 <<<"$invoice_matches")"
    DATASET="${found%%.*}"; TABLE="${found#*.}"
    log "Selected invoice table: ${DATASET}.${TABLE}"
    return 0
  fi
  if [ "$match_count" -gt 1 ]; then
    log "Multiple invoice tables found:"
    echo "$invoice_matches" | sed 's/^/  /'
  fi
  local target=""
  while ! [[ "$target" =~ ^[A-Za-z0-9_]+\.[A-Za-z0-9_]+$ ]]; do
    prompt_read target "BigQuery target as DATASET.TABLE (copy from your lab task text): "
  done
  DATASET="${target%%.*}"; TABLE="${target#*.}"
  log "BigQuery target: ${DATASET}.${TABLE}"
}

project_bindings_for_principal() {
  if [ "$PROJECT_IAM_ROUTE" = "rest" ]; then
    api_call GET "https://cloudresourcemanager.googleapis.com/v1/projects/${PROJECT_ID}:getIamPolicy?options.requestedPolicyVersion=3"
    if [ "$HTTP_CODE" != "200" ]; then
      warn "Project getIamPolicy HTTP $HTTP_CODE: ${HTTP_BODY:0:200}"
      echo "(could not read project IAM policy)"; return 0
    fi
    python3 -c "
import json,sys
try: p=json.loads(sys.argv[1])
except Exception: print('(could not read project IAM policy)'); sys.exit(0)
me=sys.argv[2]
roles=[b['role'] for b in p.get('bindings',[]) if me in b.get('members',[])]
print('\n'.join(roles) if roles else '(no project-level bindings for this principal)')
" "$HTTP_BODY" "$PRINCIPAL"
    return 0
  fi
  local pol=""
  pol="$(gcloud projects get-iam-policy "$PROJECT_ID" --format=json 2>"$HOME/agent-access-iam.err")" || {
    warn "gcloud get-iam-policy failed:"
    cat "$HOME/agent-access-iam.err" >&2
    echo "(could not read project IAM policy)"; return 0
  }
  python3 -c "
import json,sys
try: p=json.loads(sys.argv[1])
except Exception: print('(could not read project IAM policy)'); sys.exit(0)
me=sys.argv[2]
roles=[b['role'] for b in p.get('bindings',[]) if me in b.get('members',[])]
print('\n'.join(roles) if roles else '(no project-level bindings for this principal)')
" "$pol" "$PRINCIPAL"
}
project_has_role() { project_bindings_for_principal | grep -qx "$1"; }

# Project IAM grant with --condition=None first (required in
# non-interactive mode when the project policy already contains
# conditional bindings); if the installed gcloud rejects that flag,
# retry once without it. Real stderr is captured to
# $HOME/agent-access-iam.err and printed per failed attempt; prints
# which route succeeded.
grant_project_role_gcloud() { # role
  local role="$1"
  if gcloud projects add-iam-policy-binding "$PROJECT_ID" \
       --member="$PRINCIPAL" --role="$role" --condition=None --quiet >/dev/null 2>"$HOME/agent-access-iam.err"; then
    log "Granted $role (project, --condition=None route)."
    return 0
  fi
  if grep -qiE 'unrecognized arguments|no such option|unknown flag|invalid choice' "$HOME/agent-access-iam.err" 2>/dev/null; then
    log "Installed gcloud rejects --condition; retrying $role grant without the flag..."
    if gcloud projects add-iam-policy-binding "$PROJECT_ID" \
         --member="$PRINCIPAL" --role="$role" --quiet >/dev/null 2>"$HOME/agent-access-iam.err"; then
      log "Granted $role (project, fallback route without --condition)."
      return 0
    fi
  fi
  warn "gcloud grant failed for $role. gcloud stderr:"
  cat "$HOME/agent-access-iam.err" >&2
  return 1
}
grant_project_role_rest() { # role -> CRM v1 read-modify-write with etag round-trip
  local role="$1"
  api_call GET "https://cloudresourcemanager.googleapis.com/v1/projects/${PROJECT_ID}:getIamPolicy?options.requestedPolicyVersion=3"
  [ "$HTTP_CODE" = "200" ] || { warn "Project getIamPolicy HTTP $HTTP_CODE: ${HTTP_BODY:0:300}"; return 1; }
  local new_policy=""
  new_policy="$(python3 -c "
import json,sys
p=json.loads(sys.argv[1]); role,me=sys.argv[2],sys.argv[3]
p.setdefault('bindings',[])
for b in p['bindings']:
    if b.get('role')==role and 'condition' not in b:
        if me not in b.setdefault('members',[]): b['members'].append(me)
        break
else:
    p['bindings'].append({'role':role,'members':[me]})
print(json.dumps({'policy':p}))
" "$HTTP_BODY" "$role" "$PRINCIPAL")" || { warn "Could not build the project policy update."; return 1; }
  [ -n "$new_policy" ] || { warn "Empty project policy update."; return 1; }
  api_call POST "https://cloudresourcemanager.googleapis.com/v1/projects/${PROJECT_ID}:setIamPolicy" "$new_policy"
  [ "$HTTP_CODE" = "200" ] || { warn "Project setIamPolicy HTTP $HTTP_CODE: ${HTTP_BODY:0:300}"; return 1; }
  log "Granted $role (project, via REST setIamPolicy)."
  return 0
}
grant_project_role() { # role -> grant + bounded checker-attribute read-back
  local role="$1"
  if project_has_role "$role"; then log "Resume: project role $role already granted."; return 0; fi
  log "Granting project role $role to agent principal..."
  : > "$HOME/agent-access-iam.err"
  local ok=1
  if [ "$PROJECT_IAM_ROUTE" = "rest" ]; then
    grant_project_role_rest "$role" && ok=0
  else
    grant_project_role_gcloud "$role" && ok=0
  fi
  if [ "$ok" -ne 0 ] && grep -qiE 'principal|member' "$HOME/agent-access-iam.err" 2>/dev/null; then
    warn "The principal may be wrong. Copy the exact principal:// value from"
    warn "Console > Agent Runtime > your agent > Identity tab."
    local p=""
    while ! [[ "$p" =~ ^principal://[A-Za-z0-9._/:-]+$ ]]; do
      prompt_read p "Paste the agent principal (principal://...): "
    done
    PRINCIPAL="$p"; PRINCIPAL_SOURCE="manual"; save_state
    if [ "$PROJECT_IAM_ROUTE" = "rest" ]; then
      grant_project_role_rest "$role" && ok=0
    else
      grant_project_role_gcloud "$role" && ok=0
    fi
    [ "$ok" -eq 0 ] && log "Granted $role (project) with corrected principal."
  fi
  [ "$ok" -eq 0 ] || return 1
  local i
  for i in $(seq 1 6); do
    if project_has_role "$role"; then
      log "Read-back verified: $role present for principal."
      return 0
    fi
    log "Grant read-back $i/6: $role not visible yet; retrying in 10s..."
    sleep 10
  done
  warn "Grant reported success but $role is not visible in the project policy read-back."
  return 1
}
verify_grants_readback() {
  log "Effective project bindings for agent principal:"
  project_bindings_for_principal | sed 's/^/  /'
  log "Effective dataset bindings for agent principal:"
  dataset_bindings_for_principal | sed 's/^/  /'
  local missing=0
  project_has_role "roles/bigquery.jobUser" || { warn "Read-back: roles/bigquery.jobUser missing at project level."; missing=1; }
  dataset_has_role "roles/bigquery.dataEditor" || { warn "Read-back: roles/bigquery.dataEditor missing on dataset $DATASET."; missing=1; }
  return $missing
}

dataset_access_json() { # GET dataset with IAM access entries (v3)
  api_call GET "https://bigquery.googleapis.com/bigquery/v2/projects/${PROJECT_ID}/datasets/${DATASET}?accessPolicyVersion=3"
}
dataset_bindings_for_principal() {
  dataset_access_json
  if [ "$HTTP_CODE" != "200" ]; then
    warn "Dataset GET HTTP $HTTP_CODE: ${HTTP_BODY:0:200}"
    echo "(could not read dataset IAM policy)"; return 0
  fi
  python3 -c "
import json,sys
try: d=json.loads(sys.argv[1])
except Exception: print('(could not read dataset IAM policy)'); sys.exit(0)
me=sys.argv[2]
norm={'WRITER':'roles/bigquery.dataEditor','READER':'roles/bigquery.dataViewer','OWNER':'roles/bigquery.dataOwner'}
roles=[]
for e in d.get('access',[]) or []:
    if e.get('iamMember')==me:
        r=e.get('role',''); roles.append(norm.get(r,r))
print('\n'.join(roles) if roles else '(no dataset bindings for this principal)')
" "$HTTP_BODY" "$PRINCIPAL"
}
dataset_has_role() { dataset_bindings_for_principal | grep -qx "$1"; }
dataset_readback_poll() { # role -> bounded read-back poll
  local role="$1" i
  for i in $(seq 1 6); do
    dataset_has_role "$role" && return 0
    log "Dataset grant read-back $i/6: $role not visible yet; retrying in 10s..."
    sleep 10
  done
  return 1
}

grant_dataset_role() { # role
  local role="$1"
  if dataset_has_role "$role"; then log "Resume: dataset role $role already granted."; return 0; fi
  log "Granting dataset role $role on ${DATASET} to agent principal..."
  if [ "$BQ_IAM_ROUTE" = "bq-cli" ]; then
    # BigQuery dataset IAM does not support IAM Conditions and bq has no
    # --condition flag, so no --condition=None here (unlike project IAM).
    if bq add-iam-policy-binding --member="$PRINCIPAL" --role="$role" \
         "${PROJECT_ID}:${DATASET}" >/dev/null 2>"$HOME/agent-access-iam.err"; then
      if dataset_readback_poll "$role"; then
        log "Granted $role (dataset, via bq CLI; read-back verified)."
        return 0
      fi
      warn "bq grant reported success but the access-entry read-back does not show $role; trying the REST patch."
    else
      warn "bq dataset grant failed. bq stderr:"
      cat "$HOME/agent-access-iam.err" >&2
      warn "Trying the REST access-entry patch."
    fi
  fi
  # Discovery-correct REST route: BigQuery v2 has no
  # datasets.getIamPolicy/setIamPolicy methods; dataset IAM lives in
  # Dataset.access entries (iamMember). Read-modify-write preserves all
  # existing entries (including authorized views/routines) verbatim.
  dataset_access_json
  [ "$HTTP_CODE" = "200" ] || { warn "Dataset GET HTTP $HTTP_CODE: ${HTTP_BODY:0:300}"; return 1; }
  local patch_body=""
  patch_body="$(python3 -c "
import json,sys
d=json.loads(sys.argv[1]); role,me=sys.argv[2],sys.argv[3]
norm={'WRITER':'roles/bigquery.dataEditor','READER':'roles/bigquery.dataViewer','OWNER':'roles/bigquery.dataOwner'}
access=d.get('access',[]) or []
for e in access:
    if e.get('iamMember')==me and norm.get(e.get('role',''),e.get('role',''))==role:
        print(json.dumps({'access':access})); sys.exit(0)
access.append({'role':role,'iamMember':me})
body={'access':access}
if d.get('etag'): body['etag']=d['etag']
print(json.dumps(body))
" "$HTTP_BODY" "$role" "$PRINCIPAL")" || { warn "Could not build the dataset access patch."; return 1; }
  [ -n "$patch_body" ] || { warn "Empty dataset access patch."; return 1; }
  api_call PATCH "https://bigquery.googleapis.com/bigquery/v2/projects/${PROJECT_ID}/datasets/${DATASET}?accessPolicyVersion=3" "$patch_body"
  [ "$HTTP_CODE" = "200" ] || { warn "Dataset PATCH HTTP $HTTP_CODE: ${HTTP_BODY:0:300}"; return 1; }
  if dataset_readback_poll "$role"; then
    log "Granted $role (dataset, via REST access-entry patch; read-back verified)."
    return 0
  fi
  warn "Dataset PATCH returned 200 but the read-back does not show $role for the principal."
  return 1
}

wait_engine_ready || die "Agent engine did not become ready."
resolve_principal
detect_bq_target
save_state

SCHEMA_Q="What is the schema of the ${TABLE} table in the ${DATASET} dataset? List its columns and types."
grants_present=0
if dataset_has_role "roles/bigquery.dataEditor" && project_has_role "roles/bigquery.jobUser"; then
  grants_present=1
  log "Resume: least-privilege grants already present; skipping the pre-grant failure check."
fi
if [ "$grants_present" -eq 0 ]; then
  log "Identifying the access failure BEFORE granting IAM (expected to be blocked)..."
  agent_query "$SCHEMA_Q" || true
  echo "$QUERY_TEXT" > "$HOME/agent-access-pre-grant.txt"
  if [ "$QUERY_PERM_ERROR" -eq 1 ]; then
    log "Access failure identified (permission block before grant). Snippet:"
    head -c 600 <<<"$QUERY_TEXT"; echo
  else
    warn "Pre-grant query did not show a permission error. Response snippet:"
    head -c 600 <<<"$QUERY_TEXT"; echo
    warn "Continuing; the grant + validation phases still verify effective access."
  fi
  echo ">>> Check my progress: identify-access-failure task (if your lab checks it separately) <<<"
fi

log "Granting least-privilege IAM to the agent identity..."
grant_project_role "roles/serviceusage.serviceUsageConsumer" || warn "serviceUsageConsumer grant failed; continuing."
grant_project_role "roles/bigquery.jobUser" || die "Could not grant roles/bigquery.jobUser."
grant_dataset_role "roles/bigquery.dataEditor" || warn "Dataset-level dataEditor grant failed; escalation below will cover project-level access."
verify_grants_readback || warn "Read-back shows a missing least-privilege binding; the validation poll below will surface the effect."
save_state
echo ">>> Check my progress: IAM grant task <<<"

poll_agent_access() { # seconds -> 0 when schema query succeeds without perm error
  local budget="$1" start=$SECONDS round=0
  local deadline=$((SECONDS + budget))
  while [ $SECONDS -lt $deadline ]; do
    round=$((round+1))
    agent_query "$SCHEMA_Q" || true
    if [ "$QUERY_PERM_ERROR" -eq 0 ] && [ "$QUERY_HTTP" = "200" ] && [ -n "$QUERY_TEXT" ]; then
      log "Agent query succeeded (elapsed $((SECONDS-start))s). Snippet:"
      head -c 800 <<<"$QUERY_TEXT"; echo
      return 0
    fi
    log "Agent still blocked (round $round, HTTP $QUERY_HTTP, perm_error=$QUERY_PERM_ERROR, elapsed $((SECONDS-start))s/${budget}s); retrying in 15s..."
    if [ $((round % 4)) -eq 0 ]; then verify_grants_readback || true; fi
    sleep 15
  done
  return 1
}

log "Validating agent access (polling the real query endpoint; IAM can take a minute to propagate)..."
if ! poll_agent_access 240; then
  warn "Least-privilege access not effective yet; running a corrective round (read-back + re-grant any missing role)."
  verify_grants_readback || true
  grant_project_role "roles/serviceusage.serviceUsageConsumer" || warn "serviceUsageConsumer re-grant failed; continuing."
  grant_project_role "roles/bigquery.jobUser" || true
  grant_dataset_role "roles/bigquery.dataEditor" || true
  if ! poll_agent_access 180; then
    warn "Still blocked. Escalating beyond least privilege can fail a checker that inspects exact IAM bindings, so escalation needs your explicit confirmation."
    ESCALATE=""
    prompt_read ESCALATE "Type ESCALATE to grant project-level roles/bigquery.user, or press Enter to stop with diagnostics: "
    if [ "$ESCALATE" = "ESCALATE" ]; then
      grant_project_role "roles/bigquery.user" || warn "bigquery.user grant failed."
      if ! poll_agent_access 180; then
        ESCALATE=""
        prompt_read ESCALATE "Type ESCALATE to also grant project-level roles/bigquery.dataEditor, or press Enter to stop: "
        if [ "$ESCALATE" = "ESCALATE" ]; then
          grant_project_role "roles/bigquery.dataEditor" || warn "Project-level dataEditor grant failed."
          poll_agent_access 180 || { print_diagnostics; die "Agent still cannot query BigQuery after escalation. See diagnostics above."; }
        else
          print_diagnostics
          die "Agent cannot query BigQuery with least-privilege grants; stopped before project-level dataEditor escalation."
        fi
      fi
    else
      print_diagnostics
      echo "Manual fallback: Console > IAM & Admin > IAM > Include Google-provided role grants,"
      echo "find the agent principal (${PRINCIPAL}) and confirm BigQuery Job User (project)"
      echo "plus BigQuery Data Editor (dataset ${DATASET} or project), then rerun this script."
      die "Agent cannot query BigQuery with least-privilege grants; stopped before escalation (checker least-privilege safety)."
    fi
  fi
fi
log "Agent can query BigQuery with its own identity."
echo ">>> Check my progress: validate-query task <<<"

# ---------------------------------------------------------------------------
# Phase 4: validate read + update with natural-language instructions
# ---------------------------------------------------------------------------
bq_count() {
  local out=""
  out="$(bq query --project_id="$PROJECT_ID" --use_legacy_sql=false --format=csv \
    "SELECT COUNT(*) AS n FROM \`${PROJECT_ID}.${DATASET}.${TABLE}\`" 2>"$HOME/agent-access-bq.err" | tail -1)"
  if [[ "$out" =~ ^[0-9]+$ ]]; then
    echo "$out"
  else
    warn "Row-count query failed:"
    tail -5 "$HOME/agent-access-bq.err" >&2
    echo "unknown"
  fi
}
COUNT_BEFORE="$(bq_count)"
log "Row count before update: ${COUNT_BEFORE}"

agent_query "How many rows are in the ${DATASET}.${TABLE} table? Answer with the number and how you computed it." || true
log "Agent count answer:"
head -c 800 <<<"$QUERY_TEXT"; echo

UPDATE_INSTRUCTION=""
DO_UPDATE=1
if [ "${UPDATE_DONE:-}" = "1" ]; then
  REDO=""
  prompt_read REDO "Resume: the update already completed in a previous run. Type REDO to send it again, or press Enter to skip the update: "
  [ "$REDO" = "REDO" ] || DO_UPDATE=0
fi
if [ "$DO_UPDATE" -eq 1 ]; then
  prompt_read UPDATE_INSTRUCTION "Paste the exact update instruction from your lab task text (e.g. mark an invoice paid / add a new invoice with the given fields), or type SKIP for manual Playground steps: "
  if [ "$UPDATE_INSTRUCTION" = "SKIP" ] || [ -z "$UPDATE_INSTRUCTION" ]; then
    echo "Manual Playground steps:"
    echo "  1. Console > Agent Runtime > your agent (${DISPLAY_NAME}) > Playground tab."
    echo "  2. Ask: ${SCHEMA_Q}"
    echo "  3. Ask: How many rows are in the ${DATASET}.${TABLE} table?"
    echo "  4. Give the exact update instruction from your lab task text."
    echo "  5. Ask the agent to display the affected record to confirm the update."
    prompt_pause "Press Enter after completing the Playground update: "
    UPDATE_DONE=1; save_state
  else
    log "Sending update instruction to the agent..."
    agent_query "$UPDATE_INSTRUCTION" || true
    log "Agent update response:"
    head -c 1200 <<<"$QUERY_TEXT"; echo
    if [ "$QUERY_WRITE_BLOCKED" -eq 1 ]; then
      print_diagnostics
      die "Update blocked by the agent's BigQuery write mode (the deployed code still blocks writes). The patched agent.py needs a fresh deploy: delete engine $ENGINE_ID in Console > Agent Runtime and rerun, or rerun with FORCE_REDEPLOY=1."
    fi
    if [ "$QUERY_PERM_ERROR" -eq 1 ] || [ "$QUERY_HTTP" != "200" ]; then
      print_diagnostics
      die "Update was blocked (HTTP $QUERY_HTTP). See diagnostics; rerun after fixing IAM."
    fi
    agent_query "Display the record(s) in ${DATASET}.${TABLE} affected by the previous update, showing all fields." || true
    log "Agent verification answer:"
    head -c 1200 <<<"$QUERY_TEXT"; echo
    UPDATE_DONE=1; save_state
  fi
else
  log "Resume: skipping the update (already completed in a previous run)."
fi

COUNT_AFTER="$(bq_count)"
log "Row count after update: ${COUNT_AFTER} (before: ${COUNT_BEFORE})"
log "Recent BigQuery jobs in the project (agent jobs run under its identity):"
bq ls -j --project_id="$PROJECT_ID" -n 5 2>/dev/null | head -12 || true
echo ">>> Check my progress: validate-update task <<<"

cat <<EOF

================ SUMMARY (${SCRIPT_VERSION}) ================
Engine        : projects/${PROJECT_ID}/locations/${REGION}/reasoningEngines/${ENGINE_ID}
Display name  : ${DISPLAY_NAME}
Agent principal: ${PRINCIPAL}
BigQuery      : ${PROJECT_ID}.${DATASET}.${TABLE} (rows ${COUNT_BEFORE} -> ${COUNT_AFTER})
Playground    : https://console.cloud.google.com/vertex-ai/agents/agent-engines/locations/${REGION}/agent-engines/${ENGINE_ID}/playground?project=${PROJECT_ID}

Final manual steps:
  1. Open the Playground link above and repeat the schema + count
     questions once, then give the update instruction from your lab
     task text if you have not already (the API calls above run the
     same BigQuery jobs, but some checkers look at the table state
     only after a Playground session).
  2. Click "Check my progress" for every task in the lab panel.
  3. If a check fails, rerun this script (resume-safe) and report
     which task failed plus the script output around it.
==============================================================
EOF
if [ "${SKIP_PLAYGROUND_PAUSE:-0}" != "1" ]; then
  prompt_pause_tolerant "Press Enter after the Playground pass and Check my progress clicks: "
fi
log "Done."
