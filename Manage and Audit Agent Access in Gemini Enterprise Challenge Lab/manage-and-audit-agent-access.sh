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
set -uo pipefail
SCRIPT_VERSION="fix2-2026-12-14"
echo "manage-and-audit-agent-access.sh version: ${SCRIPT_VERSION}"
trap 'echo "ERROR: script stopped at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

STATE_FILE="$HOME/agent-access-lab-state.env"
USER_ID="lab-user"

log()  { echo "[$(date +%H:%M:%S)] $*"; }
warn() { echo "WARNING: $*" >&2; }
die()  { echo "ERROR: $*" >&2; exit 1; }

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
  if [ "$fails" -eq 0 ]; then echo "SELF-TEST OK (${SCRIPT_VERSION})"; exit 0;
  else echo "SELF-TEST FAILED: $fails case(s)"; exit 1; fi
}
if [ "${1:-}" = "--self-test" ]; then self_test; fi

# ---------------------------------------------------------------------------
# Phase 0: project, region, CLIs, APIs
# ---------------------------------------------------------------------------
PROJECT_ID="${DEVSHELL_PROJECT_ID:-$(gcloud config get-value project 2>/dev/null || true)}"
if [ -z "$PROJECT_ID" ]; then
  read -p "Project ID (auto-detection failed; copy it from the lab panel): " PROJECT_ID
fi
[ -n "$PROJECT_ID" ] || die "Project ID is required."
gcloud config set project "$PROJECT_ID" >/dev/null
PROJECT_NUMBER="$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)' 2>/dev/null || true)"

REGION="${AGENT_REGION:-$(gcloud config get-value compute/region 2>/dev/null || true)}"
if [ -z "$REGION" ]; then
  REGION="$(gcloud compute project-info describe --project="$PROJECT_ID" \
    --format='value(commonInstanceMetadata.items[google-compute-default-region])' 2>/dev/null || true)"
fi
while ! [[ "$REGION" =~ ^[a-z]+-[a-z]+[0-9]+$ ]]; do
  read -p "Region (copy the lab default region from the panel, e.g. us-central1): " REGION
done
export PROJECT="$PROJECT_ID" GCP_PROJECT="$PROJECT_ID" GOOGLE_CLOUD_PROJECT="$PROJECT_ID"
export GOOGLE_CLOUD_LOCATION="global" CLOUDSDK_CORE_PROJECT="$PROJECT_ID"
log "Project: $PROJECT_ID (number: ${PROJECT_NUMBER:-unknown})  Region: $REGION"

for cli in gcloud bq curl python3; do
  command -v "$cli" >/dev/null 2>&1 || die "Required CLI not found: $cli"
done
log "CLI check: gcloud, bq, curl, python3 present."
if gcloud projects add-iam-policy-binding --help >/dev/null 2>&1; then
  log "Route: project IAM via gcloud projects add-iam-policy-binding."
else
  warn "gcloud projects add-iam-policy-binding unavailable; IAM grants will use the REST fallback."
fi
if bq add-iam-policy-binding --help >/dev/null 2>&1; then
  BQ_IAM_ROUTE="bq-cli"; log "Route: dataset IAM via bq add-iam-policy-binding."
else
  BQ_IAM_ROUTE="rest"; log "Route: dataset IAM via BigQuery REST :setIamPolicy (bq CLI lacks the command)."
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
  gcloud services enable "${MISSING_APIS[@]}" --project="$PROJECT_ID" 2>/dev/null || \
    warn "Could not enable APIs (student accounts usually lack serviceusage.services.enable; lab APIs are normally pre-enabled). Continuing."
fi

# REST helpers ---------------------------------------------------------------
AIPLATFORM_BASE="https://${REGION}-aiplatform.googleapis.com/v1beta1/projects/${PROJECT_ID}/locations/${REGION}"
HTTP_CODE=""; HTTP_BODY=""
api_call() { # method url [json-body]
  local method="$1" url="$2" body="${3:-}"
  local token; token="$(gcloud auth print-access-token 2>/dev/null || true)"
  [ -n "$token" ] || die "Could not obtain an access token (gcloud auth print-access-token failed)."
  local resp
  if [ -n "$body" ]; then
    resp="$(curl -sS -w $'\n%{http_code}' -X "$method" \
      -H "Authorization: Bearer ${token}" -H "Content-Type: application/json" \
      "$url" -d "$body" 2>/dev/null || true)"
  else
    resp="$(curl -sS -w $'\n%{http_code}' -X "$method" \
      -H "Authorization: Bearer ${token}" "$url" 2>/dev/null || true)"
  fi
  HTTP_CODE="$(tail -n1 <<<"$resp")"
  HTTP_BODY="$(sed '$d' <<<"$resp")"
}
json_get() { # python-expr-on-d ; reads HTTP_BODY
  python3 -c "
import json,sys
try: d=json.loads(sys.argv[1])
except Exception: print(''); sys.exit(0)
try: print($1)
except Exception: print('')
" "$HTTP_BODY" 2>/dev/null || true
}

save_state() {
  cat > "$STATE_FILE" <<EOF
ENGINE_ID="${ENGINE_ID:-}"
PRINCIPAL="${PRINCIPAL:-}"
DATASET="${DATASET:-}"
TABLE="${TABLE:-}"
AGENT_DIR="${AGENT_DIR:-}"
DISPLAY_NAME="${DISPLAY_NAME:-}"
EOF
}
load_state() {
  [ -f "$STATE_FILE" ] || return 0
  # shellcheck disable=SC1090
  . "$STATE_FILE" 2>/dev/null || true
  log "Resume state loaded from $STATE_FILE (engine: ${ENGINE_ID:-none})."
}
ENGINE_ID=""; PRINCIPAL=""; DATASET=""; TABLE=""; AGENT_DIR=""; DISPLAY_NAME=""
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
    remote_agent="$(gcloud storage ls "${bucket}/**/agent.py" 2>/dev/null | head -1 || true)"
    if [ -n "$remote_agent" ]; then
      # Code root = the prefix above the agent folder (holds requirements.txt).
      local agent_prefix="${remote_agent%/agent.py}"
      local root_prefix="${agent_prefix%/*}"
      local dest="$HOME/agent-access-lab-code"
      mkdir -p "$dest"
      log "Downloading lab code ${root_prefix} -> ${dest}"
      gcloud storage cp -r "${root_prefix}" "$dest/" >/dev/null 2>&1 || \
        gcloud storage cp -r "${agent_prefix}" "$dest/" >/dev/null
      found="$(find_agent_py_local || true)"
      if [ -n "$found" ]; then AGENT_DIR="$(dirname "$found")"; log "Agent code ready: $found"; return 0; fi
    fi
    log "Bucket listing (for reference):"
    gcloud storage ls "$bucket" 2>/dev/null | head -20 || true
  fi
  local src=""
  while [ -z "$src" ]; do
    read -p "Agent code location not auto-detected. Paste the gs:// path or local folder from your lab text: " src
    if [[ "$src" == gs://* ]]; then
      mkdir -p "$HOME/agent-access-lab-code"
      gcloud storage cp -r "$src" "$HOME/agent-access-lab-code/" >/dev/null || src=""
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
REQ=""
for cand in "$CODE_ROOT/requirements.txt" "$AGENT_DIR/requirements.txt"; do
  [ -f "$cand" ] && REQ="$cand" && break
done
if [ -n "$REQ" ]; then
  log "Installing dependencies from $REQ ..."
  python3 -m pip install -q -r "$REQ" || warn "pip install reported errors; continuing to CLI check."
else
  warn "No requirements.txt found next to the agent code."
fi
if ! command -v adk >/dev/null 2>&1; then
  log "adk CLI not found; installing google-adk ..."
  python3 -m pip install -q google-adk || true
fi
command -v adk >/dev/null 2>&1 || die "adk CLI unavailable after install attempts. Fallback: deploy with the Agent Platform SDK (client.runtimes.create with identity_type=AGENT_IDENTITY); see the guide."
if adk deploy agent_engine --help 2>/dev/null | grep -q "staging_bucket"; then
  log "Route: deploy via adk deploy agent_engine (flags verified from --help)."
else
  warn "adk deploy agent_engine --help does not list --staging_bucket; the deploy step will print the exact CLI error if flags differ."
fi

# .env for the agent (ADC + project). MODEL only if the code reads it.
ENV_FILE="$AGENT_DIR/.env"
if [ ! -f "$ENV_FILE" ] || ! grep -q "GOOGLE_CLOUD_PROJECT" "$ENV_FILE"; then
  cat > "$ENV_FILE" <<EOF
GOOGLE_GENAI_USE_VERTEXAI=TRUE
GOOGLE_CLOUD_PROJECT=${PROJECT_ID}
GOOGLE_CLOUD_LOCATION=global
EOF
  log "Wrote $ENV_FILE"
fi
if grep -qE 'environ(\.get)?\(["'"'"']MODEL|getenv\(["'"'"']MODEL' "$AGENT_DIR/agent.py" \
   && ! grep -q "^MODEL=" "$ENV_FILE"; then
  MODEL_ID=""
  while ! [[ "$MODEL_ID" =~ ^[A-Za-z0-9._-]+$ ]]; do
    read -p "Model ID (the code reads MODEL from .env; copy the model id from your lab panel/task text): " MODEL_ID
  done
  echo "MODEL=${MODEL_ID}" >> "$ENV_FILE"
  log "MODEL=${MODEL_ID} added to .env"
fi

# Configure the ADK BigQuery toolset to allow writes (the agent must
# query AND update). Patch only recognised shapes; show the diff.
log "Checking BigQuery write mode in agent.py ..."
python3 - "$AGENT_DIR/agent.py" <<'PY'
import re, shutil, sys
path = sys.argv[1]
src = open(path).read()
if "WriteMode.ALLOWED" in src or "write_mode=WriteMode.ALLOWED" in src:
    print("Write mode already ALLOWED; no patch needed."); sys.exit(0)
orig = src
# Pick the import style already used by the file.
mod = "google.adk.tools.bigquery" if "google.adk.tools.bigquery" in src else "google.adk.integrations.bigquery"
def ensure_import(s, name):
    if re.search(rf"^\s*from\s+\S+\s+import\s+[^\n]*\b{name}\b", s, re.M):
        return s
    line = f"from {mod}.config import {name}\n" if name == "WriteMode" else f"from {mod} import {name}\n"
    if line.strip() in s: return s
    # insert after the last google.adk import line
    m = list(re.finditer(r"^from google\.adk[^\n]*\n", s, re.M))
    if m:
        i = m[-1].end(); return s[:i] + line + s[i:]
    return line + s
if "WriteMode.BLOCKED" in src:
    src = src.replace("WriteMode.BLOCKED", "WriteMode.ALLOWED")
elif re.search(r"BigQueryToolConfig\((?![^)]*write_mode)", src):
    src = re.sub(r"BigQueryToolConfig\(", "BigQueryToolConfig(write_mode=WriteMode.ALLOWED, ", src, count=1)
    src = ensure_import(src, "WriteMode")
elif re.search(r"BigQueryToolset\((?![^)]*bigquery_tool_config)", src):
    src = re.sub(r"BigQueryToolset\(", "BigQueryToolset(bigquery_tool_config=BigQueryToolConfig(write_mode=WriteMode.ALLOWED), ", src, count=1)
    src = ensure_import(src, "WriteMode"); src = ensure_import(src, "BigQueryToolConfig")
else:
    print("UNRECOGNISED_SHAPE"); sys.exit(2)
if src != orig:
    shutil.copy(path, path + ".bak-fix1")
    open(path, "w").write(src)
    print("PATCHED")
PY
PATCH_RC=$?
if [ "$PATCH_RC" -eq 2 ]; then
  warn "Could not auto-patch the BigQuery write mode (unrecognised code shape)."
  echo "Manual edit required in $AGENT_DIR/agent.py:"
  echo "  Ensure the toolset is created with a config that allows writes, e.g.:"
  echo "    from google.adk.tools.bigquery.config import WriteMode"
  echo "    tool_config = BigQueryToolConfig(write_mode=WriteMode.ALLOWED)"
  echo "    bigquery_toolset = BigQueryToolset(credentials_config=..., bigquery_tool_config=tool_config)"
  read -p "Press Enter after editing agent.py (or Ctrl+C to stop): " _
elif [ -f "$AGENT_DIR/agent.py.bak-fix1" ]; then
  log "agent.py patched for write mode. Diff:"
  diff -u "$AGENT_DIR/agent.py.bak-fix1" "$AGENT_DIR/agent.py" || true
fi
python3 -m py_compile "$AGENT_DIR/agent.py" || die "agent.py does not compile after patching; inspect $AGENT_DIR/agent.py (backup: agent.py.bak-fix1)."
log "agent.py compiles."

# Agent Identity: .agent_engine_config.json instructs Agent Runtime to
# provision a dedicated SPIFFE identity for this deployment.
printf '{ "identity_type": "AGENT_IDENTITY" }\n' > "$AGENT_DIR/.agent_engine_config.json"
python3 -c "import json;json.load(open('$AGENT_DIR/.agent_engine_config.json'))" \
  && log "Agent Identity config written: $AGENT_DIR/.agent_engine_config.json"

# ---------------------------------------------------------------------------
# Phase 2: deploy to Agent Runtime (resume-safe)
# ---------------------------------------------------------------------------
list_engines() { # prints TSV: id <tab> displayName <tab> effectiveIdentity <tab> createTime
  api_call GET "${AIPLATFORM_BASE}/reasoningEngines"
  [ "$HTTP_CODE" = "200" ] || { warn "List engines HTTP $HTTP_CODE: ${HTTP_BODY:0:300}"; return 1; }
  python3 -c "
import json,sys
d=json.loads(sys.argv[1])
for e in d.get('reasoningEngines',[]):
    name=e.get('name',''); eid=name.rsplit('/',1)[-1]
    spec=e.get('spec',{}) or {}
    ident=spec.get('effectiveIdentity') or spec.get('effective_identity') or ''
    print(f\"{eid}\t{e.get('displayName','')}\t{ident}\t{e.get('createTime','')}\")
" "$HTTP_BODY" 2>/dev/null || true
}

engine_get() { # ENGINE_ID -> sets HTTP_CODE/HTTP_BODY
  api_call GET "${AIPLATFORM_BASE}/reasoningEngines/$1"
}

DISPLAY_NAME="${AGENT_DISPLAY_NAME:-${DISPLAY_NAME:-BigQuery Invoice Agent}}"
log "Agent display name: $DISPLAY_NAME (override with AGENT_DISPLAY_NAME if your lab text names it differently)."

if [ -n "$ENGINE_ID" ]; then
  engine_get "$ENGINE_ID"
  if [ "$HTTP_CODE" = "200" ]; then
    log "Resume: engine $ENGINE_ID already deployed; skipping deploy."
  else
    warn "Saved engine $ENGINE_ID not reachable (HTTP $HTTP_CODE); will redeploy."
    ENGINE_ID=""
  fi
fi
if [ -z "$ENGINE_ID" ]; then
  EXISTING="$(list_engines || true)"
  if [ -n "$EXISTING" ]; then
    log "Existing reasoning engines in $REGION:"
    echo "$EXISTING" | sed 's/^/  /'
    ENGINE_ID="$(awk -F'\t' -v dn="$DISPLAY_NAME" '$2==dn{print $1; exit}' <<<"$EXISTING")"
    [ -n "$ENGINE_ID" ] && log "Resume: found existing engine '$DISPLAY_NAME' ($ENGINE_ID); skipping deploy."
  fi
fi
if [ -z "$ENGINE_ID" ]; then
  STAGING_BUCKET="gs://${PROJECT_ID}-bucket"
  if ! gcloud storage ls "$STAGING_BUCKET" >/dev/null 2>&1; then
    STAGING_BUCKET=""
    while ! [[ "$STAGING_BUCKET" =~ ^gs://[A-Za-z0-9._-]+$ ]]; do
      read -p "Staging bucket (gs://...; copy from your lab panel/task text): " STAGING_BUCKET
    done
  fi
  log "Deploying agent to Agent Runtime (takes several minutes)..."
  DEPLOY_LOG="$HOME/agent-access-deploy.log"
  ( cd "$CODE_ROOT" && adk deploy agent_engine \
      --display_name "$DISPLAY_NAME" \
      --project "$PROJECT_ID" \
      --region "$REGION" \
      --staging_bucket "$STAGING_BUCKET" \
      "$AGENT_FOLDER" ) 2>&1 | tee "$DEPLOY_LOG"
  ENGINE_ID="$(grep -oE 'reasoningEngines/[0-9]+' "$DEPLOY_LOG" | tail -1 | cut -d/ -f2 || true)"
  if [ -z "$ENGINE_ID" ]; then
    ENGINE_ID="$(list_engines | awk -F'\t' -v dn="$DISPLAY_NAME" '$2==dn{print $1}' | tail -1 || true)"
  fi
  [ -n "$ENGINE_ID" ] || die "Deployment finished but no reasoningEngines ID could be parsed. See $DEPLOY_LOG"
  log "Deployed engine: projects/${PROJECT_ID}/locations/${REGION}/reasoningEngines/${ENGINE_ID}"
fi
save_state
echo ">>> Check my progress: deploy task (agent on Agent Runtime) <<<"

# Readiness: poll the real GET endpoint, then create a session.
wait_engine_ready() {
  local deadline=$((SECONDS + 300)) ready_flag=0
  while [ $SECONDS -lt $deadline ]; do
    engine_get "$ENGINE_ID"
    local cls; cls="$(classify_poll "$HTTP_CODE" "$ready_flag")"
    case "$cls" in
      READY)
        local methods; methods="$(json_get "','.join(m.get('name','') for m in d.get('spec',{}).get('classMethods',[]))")"
        log "Engine GET 200. classMethods: ${methods:-unknown}"
        ready_flag=1
        if create_session; then log "Engine ready (session created)."; return 0; fi
        ;;
      SERVING)
        log "Engine reported Ready earlier; 404 on probe means the request reached the agent. Continuing."
        return 0 ;;
      BLOCKED)
        warn "Engine probe blocked (HTTP $HTTP_CODE): ${HTTP_BODY:0:400}"
        print_diagnostics; return 1 ;;
      RETRY)
        log "Engine not ready yet (HTTP $HTTP_CODE); retrying in 15s..." ;;
    esac
    sleep 15
  done
  warn "Engine readiness poll timed out."
  print_diagnostics
  return 1
}

SESSION_ID=""
create_session() {
  api_call POST "${AIPLATFORM_BASE}/reasoningEngines/${ENGINE_ID}:query" \
    "{\"class_method\":\"async_create_session\",\"input\":{\"user_id\":\"${USER_ID}\"}}"
  if [ "$HTTP_CODE" = "200" ]; then
    SESSION_ID="$(json_get "d.get('output',{}).get('id','')")"
    [ -n "$SESSION_ID" ] && return 0
  fi
  warn "Create session HTTP $HTTP_CODE: ${HTTP_BODY:0:300}"
  return 1
}

QUERY_TEXT=""; QUERY_PERM_ERROR=0
agent_query() { # message -> sets QUERY_TEXT, QUERY_PERM_ERROR
  local msg="$1"
  [ -n "$SESSION_ID" ] || create_session || return 1
  local payload
  payload="$(python3 -c "
import json,sys
print(json.dumps({'class_method':'async_stream_query','input':{'user_id':sys.argv[1],'session_id':sys.argv[2],'message':sys.argv[3]}}))
" "$USER_ID" "$SESSION_ID" "$msg")"
  local token; token="$(gcloud auth print-access-token 2>/dev/null || true)"
  local raw
  raw="$(curl -sS -H "Authorization: Bearer ${token}" -H "Content-Type: application/json" \
    "${AIPLATFORM_BASE}/reasoningEngines/${ENGINE_ID}:streamQuery?alt=sse" -d "$payload" 2>/dev/null || true)"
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
  if grep -qiE 'PERMISSION_DENIED|does not have permission|permission.*denied|accessDenied|bigquery.*permission|403' <<<"$raw $QUERY_TEXT"; then
    QUERY_PERM_ERROR=1
  else
    QUERY_PERM_ERROR=0
  fi
  [ -n "$QUERY_TEXT" ] || QUERY_TEXT="$(head -c 1500 <<<"$raw")"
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
  engine_get "$ENGINE_ID"
  local ident=""
  if [ "$HTTP_CODE" = "200" ]; then
    ident="$(json_get "d.get('spec',{}).get('effectiveIdentity') or d.get('spec',{}).get('effective_identity') or ''")"
  fi
  if [ -n "$ident" ]; then
    case "$ident" in
      principal://*) PRINCIPAL="$ident" ;;
      spiffe://*)    PRINCIPAL="principal://${ident#spiffe://}" ;;
      *)             PRINCIPAL="principal://${ident}" ;;
    esac
    log "Agent principal from API (spec.effectiveIdentity): $PRINCIPAL"
    return 0
  fi
  # Documented fallback: build the principal from org/project trust domain.
  local org_id trust
  org_id="$(gcloud projects get-ancestors "$PROJECT_ID" --filter='type=organization' \
    --format='value(id)' 2>/dev/null | head -1 || true)"
  if [ -n "$org_id" ]; then trust="agents.global.org-${org_id}.system.id.goog";
  else trust="agents.global.proj-${PROJECT_NUMBER}.system.id.goog"; fi
  PRINCIPAL="principal://${trust}/resources/aiplatform/projects/${PROJECT_NUMBER}/locations/${REGION}/reasoningEngines/${ENGINE_ID}"
  log "Agent principal constructed (API did not return effectiveIdentity): $PRINCIPAL"
}

detect_bq_target() {
  if [ -n "$DATASET" ] && [ -n "$TABLE" ]; then
    log "Resume: BigQuery target ${DATASET}.${TABLE}"; return 0
  fi
  log "Discovering BigQuery datasets/tables at run time..."
  local datasets; datasets="$(bq ls --project_id="$PROJECT_ID" --format=prettyjson 2>/dev/null | \
    python3 -c "import json,sys; [print(d['datasetReference']['datasetId']) for d in json.load(sys.stdin)]" 2>/dev/null || true)"
  [ -n "$datasets" ] || datasets="$(bq ls --project_id="$PROJECT_ID" 2>/dev/null | awk 'NR>2{print $1}' || true)"
  local found=""
  local ds
  for ds in $datasets; do
    local tables; tables="$(bq ls --project_id="$PROJECT_ID" "$ds" 2>/dev/null | awk 'NR>2{print $1}' || true)"
    local t
    for t in $tables; do
      log "  candidate: ${ds}.${t}"
      if [[ "${t,,}" == *invoice* && -z "$found" ]]; then found="${ds}.${t}"; fi
    done
  done
  if [ -n "$found" ]; then
    DATASET="${found%%.*}"; TABLE="${found#*.}"
    log "Selected invoice table: ${DATASET}.${TABLE}"
    return 0
  fi
  local target=""
  while ! [[ "$target" =~ ^[A-Za-z0-9_]+\.[A-Za-z0-9_]+$ ]]; do
    read -p "BigQuery target as DATASET.TABLE (copy from your lab task text): " target
  done
  DATASET="${target%%.*}"; TABLE="${target#*.}"
  log "BigQuery target: ${DATASET}.${TABLE}"
}

project_bindings_for_principal() {
  gcloud projects get-iam-policy "$PROJECT_ID" --format=json 2>/dev/null | python3 -c "
import json,sys
p=json.load(sys.stdin); me=sys.argv[1]
roles=[b['role'] for b in p.get('bindings',[]) if me in b.get('members',[])]
print('\n'.join(roles) if roles else '(no project-level bindings for this principal)')
" "$PRINCIPAL" 2>/dev/null || echo "(could not read project IAM policy)"
}
project_has_role() { project_bindings_for_principal | grep -qx "$1"; }

# Project IAM grant with --condition=None first (required in
# non-interactive mode when the project policy already contains
# conditional bindings); if the installed gcloud rejects that flag,
# retry once without it. Real stderr is captured to
# $HOME/agent-access-iam.err and printed per failed attempt; prints
# which route succeeded.
grant_project_role_with_condition_fallback() { # role
  local role="$1"
  if gcloud projects add-iam-policy-binding "$PROJECT_ID" \
       --member="$PRINCIPAL" --role="$role" --condition=None --quiet >/dev/null 2>"$HOME/agent-access-iam.err"; then
    log "Granted $role (project, --condition=None route)."
    return 0
  fi
  if grep -qiE 'unrecognized arguments|no such option|unknown flag|invalid choice.*--condition|--condition.*(not|invalid)' "$HOME/agent-access-iam.err" 2>/dev/null; then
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

grant_project_role() { # role
  local role="$1"
  if project_has_role "$role"; then log "Resume: project role $role already granted."; return 0; fi
  log "Granting project role $role to agent principal..."
  if grant_project_role_with_condition_fallback "$role"; then
    return 0
  fi
  if grep -qi "invalid" "$HOME/agent-access-iam.err" 2>/dev/null; then
    warn "The principal may be wrong. Copy the exact principal:// value from"
    warn "Console > Agent Runtime > your agent > Identity tab."
    local p=""
    while ! [[ "$p" =~ ^principal:// ]]; do
      read -p "Paste the agent principal (principal://...): " p
    done
    PRINCIPAL="$p"; save_state
    grant_project_role_with_condition_fallback "$role" || return 1
    log "Granted $role (project) with corrected principal."
    return 0
  fi
  return 1
}

dataset_bindings_for_principal() {
  if [ "$BQ_IAM_ROUTE" = "bq-cli" ]; then
    bq get-iam-policy "${PROJECT_ID}:${DATASET}" --format=prettyjson 2>/dev/null | python3 -c "
import json,sys
p=json.load(sys.stdin); me=sys.argv[1]
roles=[b['role'] for b in p.get('bindings',[]) if me in b.get('members',[])]
print('\n'.join(roles) if roles else '(no dataset bindings for this principal)')
" "$PRINCIPAL" 2>/dev/null || echo "(could not read dataset IAM policy)"
  else
    api_call GET "https://bigquery.googleapis.com/bigquery/v2/projects/${PROJECT_ID}/datasets/${DATASET}:getIamPolicy?options.requestedPolicyVersion=3"
    python3 -c "
import json,sys
p=json.loads(sys.argv[1]); me=sys.argv[2]
roles=[b['role'] for b in p.get('bindings',[]) if me in b.get('members',[])]
print('\n'.join(roles) if roles else '(no dataset bindings for this principal)')
" "$HTTP_BODY" "$PRINCIPAL" 2>/dev/null || echo "(could not read dataset IAM policy)"
  fi
}
dataset_has_role() { dataset_bindings_for_principal | grep -qx "$1"; }

grant_dataset_role() { # role
  local role="$1"
  if dataset_has_role "$role"; then log "Resume: dataset role $role already granted."; return 0; fi
  log "Granting dataset role $role on ${DATASET} to agent principal..."
  if [ "$BQ_IAM_ROUTE" = "bq-cli" ]; then
    # BigQuery dataset IAM does not support IAM Conditions and bq has no
    # --condition flag, so no --condition=None here (unlike project IAM).
    if bq add-iam-policy-binding --member="$PRINCIPAL" --role="$role" \
         "${PROJECT_ID}:${DATASET}" >/dev/null 2>"$HOME/agent-access-iam.err"; then
      log "Granted $role (dataset, via bq CLI)."; return 0
    fi
    warn "bq dataset grant failed. bq stderr:"
    cat "$HOME/agent-access-iam.err" >&2
    warn "Trying REST fallback."
  fi
  # REST fallback: read-modify-write (getIamPolicy -> merge the member
  # into the existing role binding, or append a new binding -> POST
  # setIamPolicy with the full policy incl. etag), so existing dataset
  # bindings are preserved, never overwritten.
  api_call GET "https://bigquery.googleapis.com/bigquery/v2/projects/${PROJECT_ID}/datasets/${DATASET}:getIamPolicy?options.requestedPolicyVersion=3"
  [ "$HTTP_CODE" = "200" ] || { warn "Dataset getIamPolicy HTTP $HTTP_CODE"; return 1; }
  local new_policy
  new_policy="$(python3 -c "
import json,sys
p=json.loads(sys.argv[1]); role,me=sys.argv[2],sys.argv[3]
p.setdefault('bindings',[])
for b in p['bindings']:
    if b.get('role')==role:
        if me not in b.setdefault('members',[]): b['members'].append(me)
        break
else:
    p['bindings'].append({'role':role,'members':[me]})
print(json.dumps({'policy':p}))
" "$HTTP_BODY" "$role" "$PRINCIPAL")"
  api_call POST "https://bigquery.googleapis.com/bigquery/v2/projects/${PROJECT_ID}/datasets/${DATASET}:setIamPolicy" "$new_policy"
  if [ "$HTTP_CODE" = "200" ]; then log "Granted $role (dataset, via REST)."; return 0; fi
  warn "Dataset setIamPolicy HTTP $HTTP_CODE: ${HTTP_BODY:0:300}"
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
log "Effective project bindings for agent principal:"
project_bindings_for_principal | sed 's/^/  /'
log "Effective dataset bindings for agent principal:"
dataset_bindings_for_principal | sed 's/^/  /'
save_state
echo ">>> Check my progress: IAM grant task <<<"

poll_agent_access() { # seconds -> 0 when schema query succeeds without perm error
  local budget="$1" deadline=$((SECONDS + budget))
  while [ $SECONDS -lt $deadline ]; do
    agent_query "$SCHEMA_Q" || true
    if [ "$QUERY_PERM_ERROR" -eq 0 ] && [ -n "$QUERY_TEXT" ]; then
      log "Agent query succeeded. Snippet:"
      head -c 800 <<<"$QUERY_TEXT"; echo
      return 0
    fi
    log "Agent still blocked (IAM propagation or missing role); retrying in 20s..."
    sleep 20
  done
  return 1
}

log "Validating agent access (polling the real query endpoint; IAM can take a minute to propagate)..."
if ! poll_agent_access 240; then
  warn "Least-privilege grants not sufficient yet; escalating to project-level BigQuery User."
  grant_project_role "roles/bigquery.user" || true
  if ! poll_agent_access 180; then
    warn "Still blocked; escalating to project-level BigQuery Data Editor."
    grant_project_role "roles/bigquery.dataEditor" || true
    if ! poll_agent_access 180; then
      print_diagnostics
      echo "Manual fallback: Console > IAM & Admin > IAM > Include Google-provided role grants,"
      echo "find the agent principal (${PRINCIPAL}) and confirm BigQuery Job User (project)"
      echo "plus BigQuery Data Editor (dataset ${DATASET} or project), then rerun this script."
      die "Agent still cannot query BigQuery after escalation. See diagnostics above."
    fi
  fi
fi
log "Agent can query BigQuery with its own identity."
echo ">>> Check my progress: validate-query task <<<"

# ---------------------------------------------------------------------------
# Phase 4: validate read + update with natural-language instructions
# ---------------------------------------------------------------------------
bq_count() {
  bq query --project_id="$PROJECT_ID" --use_legacy_sql=false --format=csv \
    "SELECT COUNT(*) AS n FROM \`${PROJECT_ID}.${DATASET}.${TABLE}\`" 2>/dev/null | tail -1
}
COUNT_BEFORE="$(bq_count || echo unknown)"
log "Row count before update: ${COUNT_BEFORE}"

agent_query "How many rows are in the ${DATASET}.${TABLE} table? Answer with the number and how you computed it." || true
log "Agent count answer:"
head -c 800 <<<"$QUERY_TEXT"; echo

UPDATE_INSTRUCTION=""
read -p "Paste the exact update instruction from your lab task text (e.g. mark an invoice paid / add a new invoice with the given fields), or type SKIP for manual Playground steps: " UPDATE_INSTRUCTION
if [ "$UPDATE_INSTRUCTION" = "SKIP" ] || [ -z "$UPDATE_INSTRUCTION" ]; then
  echo "Manual Playground steps:"
  echo "  1. Console > Agent Runtime > your agent (${DISPLAY_NAME}) > Playground tab."
  echo "  2. Ask: ${SCHEMA_Q}"
  echo "  3. Ask: How many rows are in the ${DATASET}.${TABLE} table?"
  echo "  4. Give the exact update instruction from your lab task text."
  echo "  5. Ask the agent to display the affected record to confirm the update."
  read -p "Press Enter after completing the Playground update: " _
else
  log "Sending update instruction to the agent..."
  agent_query "$UPDATE_INSTRUCTION" || true
  log "Agent update response:"
  head -c 1200 <<<"$QUERY_TEXT"; echo
  if [ "$QUERY_PERM_ERROR" -eq 1 ]; then
    print_diagnostics
    die "Update was blocked by permissions. See diagnostics; rerun after fixing IAM."
  fi
  agent_query "Display the record(s) in ${DATASET}.${TABLE} affected by the previous update, showing all fields." || true
  log "Agent verification answer:"
  head -c 1200 <<<"$QUERY_TEXT"; echo
fi

COUNT_AFTER="$(bq_count || echo unknown)"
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
  read -p "Press Enter after the Playground pass and Check my progress clicks: " _
fi
log "Done."
