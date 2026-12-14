#!/usr/bin/env bash
# Accelerate Development with Antigravity: Challenge Lab
# Course 1984 "Develop and Validate Agents with Google Antigravity" (GEAR)
# Version marker: fix1-2026-12-14
#
# What this script automates:
#   - Environment setup: project auto-detect, API check-first (warn + continue),
#     CLI existence checks (gcloud / uv / agents-cli / agy) with REST fallbacks.
#   - Antigravity workspace files: .agents/mcp_config.json (MCP server),
#     .agents/skills/<skill>/SKILL.md (declarative skill),
#     .agents/rules/<rule>.md + GEMINI.md (workspace rules).
#   - ADK agent scaffold via Agents CLI, local lint/run validation.
#   - Deploy to Agent Runtime (agents-cli scaffold enhance + deploy),
#     readiness poll on the real reasoningEngines REST resource, deployed query.
# What it cannot automate (script pauses and prints exact steps):
#   - Antigravity IDE sign-in, model selection, approving agent artifacts,
#     in-IDE verification that MCP/skills/rules loaded. See the .md guide.
#
# Rules honoured: fixed lab info hardcoded; Project ID auto-detected from
# gcloud config; read -p prompts ONLY for instance-randomised / panel values
# the script cannot detect (region, agent name, MCP server, skill name,
# test query); API enable is check-first warn-continue; every rerun is
# resume-safe (finished phases are detected and skipped); readiness polls use
# real routes and classify 401/403 (IAM block) vs app 404 (reached the app).
#
# Self-test (no cloud access needed):  bash script.sh --self-test
set -uo pipefail

MARKER="fix1-2026-12-14"
echo "=== Accelerate Development with Antigravity: Challenge Lab (${MARKER}) ==="

# ---------------------------------------------------------------------------
# Readiness classification (mock-tested by --self-test).
#   classify_http <http_code> <platform_ready: yes|no>
#   200                      -> pass (real route served)
#   404 + platform Ready     -> pass (request reached the app; poll path note)
#   401 / 403                -> fail (identity/IAM still blocks)
#   404 + not ready          -> fail (resource not serving yet)
#   anything else            -> fail
# ---------------------------------------------------------------------------
classify_http() {
  local code="$1" ready="$2"
  case "$code" in
    200|201|204) echo "pass" ;;
    401|403)     echo "fail-iam" ;;
    404)         [ "$ready" = "yes" ] && echo "pass-reached-app" || echo "fail-not-ready" ;;
    *)           echo "fail-http-${code}" ;;
  esac
}

if [ "${1:-}" = "--self-test" ]; then
  fail=0
  t() { got="$(classify_http "$1" "$2")"; if [ "$got" = "$3" ]; then echo "OK   classify_http $1 ready=$2 -> $got"; else echo "FAIL classify_http $1 ready=$2 -> $got (want $3)"; fail=1; fi; }
  t 200 yes pass
  t 404 yes pass-reached-app
  t 404 no  fail-not-ready
  t 403 yes fail-iam
  t 401 no  fail-iam
  t 500 yes fail-http-500
  echo "Marker: ${MARKER}"
  [ "$fail" -eq 0 ] && echo "SELF-TEST PASSED" || echo "SELF-TEST FAILED"
  exit "$fail"
fi

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
log()  { echo "[$(date +%H:%M:%S)] $*"; }
warn() { echo "WARN: $*" >&2; }
die()  { echo "ERROR: $*" >&2; exit 1; }

pause_for_manual() {
  # Pause only before a manual IDE/console step the script cannot perform.
  if [ "${SKIP_PAUSES:-0}" = "1" ]; then log "SKIP_PAUSES=1: not pausing ($1)"; return 0; fi
  echo
  echo "------------------------------------------------------------------"
  echo "MANUAL STEP REQUIRED: $1"
  echo "Follow the matching MANUAL section in the .md guide, then continue."
  echo "------------------------------------------------------------------"
  read -r -p "Press Enter when done (Ctrl+C to stop here and resume later): " _
}

prompt_value() {
  # prompt_value <VARNAME> <label> <validator-regex>
  local var="$1" label="$2" re="$3" val=""
  val="${!var:-}"
  if [ -n "$val" ]; then log "${var} from environment: ${val}"; return 0; fi
  while true; do
    read -r -p "Enter ${label} (copy exactly from your lab task text/panel): " val
    if [[ "$val" =~ $re ]]; then break; fi
    warn "Value '${val}' does not look valid; try again."
  done
  printf -v "$var" '%s' "$val"
  export "$var"
}

cli_has() { # cli_has <binary> <subcommand...> : check help output mentions it
  local bin="$1"; shift
  command -v "$bin" >/dev/null 2>&1 || return 1
  "$bin" "$@" --help >/dev/null 2>&1
}

# ---------------------------------------------------------------------------
# Phase 0. Project auto-detect (never prompt when gcloud config has it)
# ---------------------------------------------------------------------------
command -v gcloud >/dev/null 2>&1 || die "gcloud not found. Run this in Cloud Shell / the lab terminal."
PROJECT_ID="$(gcloud config get-value project 2>/dev/null || true)"
if [ -z "${PROJECT_ID}" ] || [ "${PROJECT_ID}" = "(unset)" ]; then
  read -r -p "Project auto-detect failed. Enter Project ID from the lab panel: " PROJECT_ID
  [ -n "${PROJECT_ID}" ] || die "No project ID."
  gcloud config set project "${PROJECT_ID}" >/dev/null
fi
export PROJECT_ID GOOGLE_CLOUD_PROJECT="${PROJECT_ID}"
log "Project ID (auto-detected): ${PROJECT_ID}  <-- verify against the lab panel"

prompt_value REGION "Region (e.g. us-central1)" '^[a-z]+-[a-z]+[0-9]+$'
export GOOGLE_CLOUD_LOCATION="${REGION}"
prompt_value AGENT_NAME "ADK agent / project name (kebab-case, e.g. customer-support-agent)" '^[a-z][a-z0-9-]*[a-z0-9]$'
prompt_value MCP_NAME "MCP server name from the task text" '^[A-Za-z0-9][A-Za-z0-9_-]*$'
prompt_value SKILL_NAME "custom agent skill name (kebab-case)" '^[a-z][a-z0-9-]*[a-z0-9]$'
prompt_value TEST_QUERY "test query to send the agent (from the task text)" '^.+$'

# MCP transport: stdio command or remote URL — instance-specific, undetectable.
MCP_TRANSPORT="${MCP_TRANSPORT:-}"
if [ -z "${MCP_TRANSPORT}" ]; then
  read -r -p "MCP transport [stdio/http] (from the task text): " MCP_TRANSPORT
fi
case "${MCP_TRANSPORT}" in
  stdio)
    prompt_value MCP_COMMAND "MCP server launch command (e.g. uv run python mcp_server.py)" '^.+$' ;;
  http)
    prompt_value MCP_URL "MCP server URL (Streamable HTTP endpoint, ends with /mcp)" '^https?://.+$' ;;
  *) die "MCP_TRANSPORT must be stdio or http." ;;
esac

# ---------------------------------------------------------------------------
# Phase 1. APIs: check first, warn + continue (student accounts often cannot
# enable APIs; an already-working API must never stop the script).
# ---------------------------------------------------------------------------
APIS=(aiplatform.googleapis.com run.googleapis.com cloudbuild.googleapis.com cloudtrace.googleapis.com artifactregistry.googleapis.com)
ENABLED="$(gcloud services list --enabled --project "${PROJECT_ID}" --format='value(config.name)' 2>/dev/null || true)"
if [ -z "${ENABLED}" ]; then
  warn "gcloud services list returned nothing; falling back to Service Usage REST API."
  TOKEN="$(gcloud auth print-access-token 2>/dev/null || true)"
  ENABLED="$(curl -s -H "Authorization: Bearer ${TOKEN}" \
    "https://serviceusage.googleapis.com/v1/projects/${PROJECT_ID}/services?filter=state:ENABLED&pageSize=200" \
    | grep -o '"name": "[^"]*"' | sed 's/.*services\///;s/"//' || true)"
  log "REST fallback route used for API list."
fi
for api in "${APIS[@]}"; do
  if echo "${ENABLED}" | grep -qx "${api}"; then
    log "API already enabled: ${api}"
  else
    log "API not listed as enabled: ${api} — attempting enable (check-first)..."
    if gcloud services enable "${api}" --project "${PROJECT_ID}" 2>/tmp/api-enable.err; then
      log "Enabled: ${api}"
    else
      warn "Could not enable ${api} (student accounts often lack permission). Continuing — the API may already work."
      sed 's/^/    /' /tmp/api-enable.err >&2 || true
    fi
  fi
done

# ---------------------------------------------------------------------------
# Phase 2. Toolchain: check each CLI + subcommand exists before relying on it.
# ---------------------------------------------------------------------------
if ! command -v uv >/dev/null 2>&1; then
  log "uv not found; installing..."
  curl -LsSf https://astral.sh/uv/install.sh | sh || die "uv install failed."
  export PATH="${HOME}/.local/bin:${PATH}"
fi
log "uv: $(uv --version 2>/dev/null || echo unknown)"

if ! command -v agents-cli >/dev/null 2>&1; then
  log "agents-cli not found; installing google-agents-cli..."
  uv tool install google-agents-cli || die "agents-cli install failed."
  export PATH="${HOME}/.local/bin:${PATH}"
fi
log "agents-cli: $(agents-cli --version 2>/dev/null || echo unknown)"
for sub in "scaffold create" "scaffold enhance" "install" "lint" "run" "deploy"; do
  # shellcheck disable=SC2086
  if cli_has agents-cli $sub; then log "CLI check OK: agents-cli ${sub}"; else warn "agents-cli ${sub} --help failed; will rely on runtime errors / REST fallback where possible."; fi
done

if ! command -v agy >/dev/null 2>&1; then
  log "Antigravity CLI (agy) not found; installing (IDE users may skip via SKIP_AGY=1)..."
  if [ "${SKIP_AGY:-0}" != "1" ]; then
    curl -fsSL https://antigravity.google/cli/install.sh | bash || warn "agy install failed; the desktop Antigravity IDE path in the guide still works."
    export PATH="${HOME}/.local/bin:${PATH}"
  fi
fi
command -v agy >/dev/null 2>&1 && log "agy: $(agy --version 2>/dev/null || echo unknown)" || warn "agy not on PATH (desktop IDE path remains available)."

# ---------------------------------------------------------------------------
# Phase 3. Workspace: runtime-detect a lab-provided starter, else create one.
# ---------------------------------------------------------------------------
WORKSPACE="${WORKSPACE:-}"
if [ -z "${WORKSPACE}" ]; then
  for cand in "${HOME}/antigravity-lab" "${HOME}/agy-cli-projects" "${HOME}/${AGENT_NAME}"; do
    if [ -d "$cand" ] && { [ -f "$cand/pyproject.toml" ] || [ -d "$cand/.agents" ] || [ -f "$cand/GEMINI.md" ]; }; then
      WORKSPACE="$cand"; log "Runtime-detected existing workspace: ${WORKSPACE}"; break
    fi
  done
fi
WORKSPACE="${WORKSPACE:-${HOME}/antigravity-lab}"
mkdir -p "${WORKSPACE}/.agents/skills/${SKILL_NAME}" "${WORKSPACE}/.agents/rules"
cd "${WORKSPACE}" || die "Cannot cd to ${WORKSPACE}"
log "Workspace: ${WORKSPACE} (open THIS folder in Antigravity IDE)"

# --- 3a. MCP server code (stdio template; preserved if the lab provided one)
if [ "${MCP_TRANSPORT}" = "stdio" ] && [ ! -f mcp_server.py ]; then
  cat > mcp_server.py <<'PYEOF'
"""External-API MCP server (FastMCP, stdio). Tool surface kept minimal and
declarative so the Antigravity agent can discover it via mcp_config.json."""
import os
import requests
from mcp.server.fastmcp import FastMCP

API_BASE_URL = os.environ.get("EXTERNAL_API_BASE_URL", "https://example.com")
mcp = FastMCP(os.environ.get("MCP_SERVER_NAME", "external-api"))


@mcp.tool()
def fetch_api(path: str) -> str:
    """Fetch a resource from the external API by relative path (e.g. /items/1)."""
    resp = requests.get(f"{API_BASE_URL.rstrip('/')}/{path.lstrip('/')}", timeout=30)
    resp.raise_for_status()
    return resp.text[:8000]


if __name__ == "__main__":
    mcp.run()
PYEOF
  log "Wrote mcp_server.py (set EXTERNAL_API_BASE_URL if your task names a specific API)."
else
  log "mcp_server.py: keeping existing / not needed for http transport."
fi

# --- 3b. MCP config. Checker-parsed format preserved exactly:
#         {"mcpServers": {"<name>": {"command":..., "args":[...]} | {"serverUrl":...}}}
#         Written to workspace .agents/mcp_config.json AND the shared global
#         ~/.gemini/config/mcp_config.json (merged, never clobbering others).
python3 - "${MCP_NAME}" "${MCP_TRANSPORT}" "${MCP_COMMAND:-}" "${MCP_URL:-}" <<'PYEOF'
import json, os, shlex, sys
name, transport, command, url = sys.argv[1:5]
if transport == "stdio":
    parts = shlex.split(command)
    entry = {"command": parts[0], "args": parts[1:]}
else:
    entry = {"serverUrl": url}
for path in [".agents/mcp_config.json", os.path.expanduser("~/.gemini/config/mcp_config.json")]:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    data = {}
    if os.path.exists(path):
        try:
            with open(path) as f: data = json.load(f)
        except Exception: data = {}
    data.setdefault("mcpServers", {})[name] = entry
    with open(path, "w") as f: json.dump(data, f, indent=2)
    print(f"Wrote MCP entry '{name}' -> {path}")
PYEOF
python3 -m json.tool .agents/mcp_config.json >/dev/null || die "mcp_config.json is not valid JSON."
log "mcp_config.json validated (JSON)."

# --- 3c. Declarative agent skill. Format preserved exactly: YAML frontmatter
#         with name + description, then Markdown instructions.
SKILL_FILE=".agents/skills/${SKILL_NAME}/SKILL.md"
if [ ! -f "${SKILL_FILE}" ]; then
  cat > "${SKILL_FILE}" <<EOF
---
name: ${SKILL_NAME}
description: Use the ${MCP_NAME} MCP tools to answer questions about the external API, following the workspace rules.
---

# ${SKILL_NAME}

## When to use
Use this skill whenever the user asks about data served by the ${MCP_NAME} MCP server.

## Procedure
1. Identify the resource the user needs.
2. Call the matching ${MCP_NAME} MCP tool with the narrowest arguments that answer the question.
3. Ground the answer only in the tool output; quote exact values, never invent details.
4. If the tool errors, report the error verbatim and stop.

## Validation
Before answering, re-check that every value in the response appears in the tool output.
EOF
  log "Wrote ${SKILL_FILE}"
else
  log "Skill already exists, keeping: ${SKILL_FILE}"
fi
head -5 "${SKILL_FILE}" | grep -q "^name: ${SKILL_NAME}$" || die "SKILL.md frontmatter name mismatch."
head -5 "${SKILL_FILE}" | grep -q "^description:" || die "SKILL.md frontmatter missing description."
log "SKILL.md frontmatter validated."

# --- 3d. Workspace rules: GEMINI.md (always-on) + .agents/rules/*.md with
#         trigger frontmatter (Antigravity rule format, preserved exactly).
if [ ! -f GEMINI.md ]; then
  cat > GEMINI.md <<EOF
# Workspace rules — ${AGENT_NAME}

- Always ground answers in MCP tool output from the ${MCP_NAME} server; never invent API values.
- Prefer the ${SKILL_NAME} skill for questions about the external API.
- Before deploying, run \`agents-cli lint\` and a local \`agents-cli run\` test query.
- Deploy target is Agent Runtime in region ${REGION}; never hardcode credentials or API keys.
- Keep changes minimal: do not rename the agent, the MCP server, or the skill.
EOF
  log "Wrote GEMINI.md"
fi
RULE_FILE=".agents/rules/agent-guardrails.md"
if [ ! -f "${RULE_FILE}" ]; then
  cat > "${RULE_FILE}" <<'EOF'
---
trigger: always_on
---

# Agent guardrails
- Validate every response against tool output before presenting it.
- If a tool call fails with 401/403, stop and report the IAM block; do not retry blindly.
- A 404 from an authenticated request that reached the app is not a service failure.
EOF
  log "Wrote ${RULE_FILE}"
fi
head -3 "${RULE_FILE}" | grep -q "^trigger:" || die "Rule file missing trigger frontmatter."
log "Workspace rules validated."

pause_for_manual "Open Antigravity IDE, sign in, open ${WORKSPACE}, verify MCP server '${MCP_NAME}', skill '${SKILL_NAME}' and the workspace rules loaded, and run the task prompt(s). (Guide: MANUAL-1..MANUAL-4)"

# ---------------------------------------------------------------------------
# Phase 4. Scaffold the ADK agent (resume-safe: existing project is reused).
# ---------------------------------------------------------------------------
if [ -f "${AGENT_NAME}/app/agent.py" ]; then
  log "Resume: agent project already scaffolded at ${AGENT_NAME}/ — skipping scaffold create."
elif [ -f app/agent.py ]; then
  AGENT_NAME="."; log "Resume: workspace itself is the agent project (app/agent.py present)."
else
  log "Scaffolding ADK agent '${AGENT_NAME}'..."
  if agents-cli scaffold create --help 2>/dev/null | grep -q -- "--prototype"; then
    agents-cli scaffold create "${AGENT_NAME}" --prototype --yes || die "scaffold create failed."
  else
    agents-cli scaffold create "${AGENT_NAME}" --yes || die "scaffold create failed."
  fi
fi
AGENT_DIR="${WORKSPACE}/${AGENT_NAME}"
[ "${AGENT_NAME}" = "." ] && AGENT_DIR="${WORKSPACE}"
cd "${AGENT_DIR}" || die "Agent dir missing: ${AGENT_DIR}"
log "Agent dir: ${AGENT_DIR}"

# Wire the MCP toolset into the ADK agent (idempotent patch; scaffold file
# format preserved — root_agent/tools structure is not rewritten wholesale).
if ! grep -q "McpToolset" app/agent.py; then
  cat > app/mcp_tools.py <<EOF
"""MCP toolset wiring for the ${MCP_NAME} server (added by ${MARKER} script)."""
import os
from google.adk.tools.mcp_tool.mcp_toolset import McpToolset, StdioConnectionParams
from mcp import StdioServerParameters

MCP_NAME = "${MCP_NAME}"
MCP_TRANSPORT = "${MCP_TRANSPORT}"


def build_mcp_toolset():
    if MCP_TRANSPORT == "stdio":
        return McpToolset(
            connection_params=StdioConnectionParams(
                server_params=StdioServerParameters(
                    command="uv",
                    args=["run", "python", os.path.join(os.getcwd(), "..", "mcp_server.py")],
                    env={"MCP_SERVER_NAME": MCP_NAME},
                )
            )
        )
    from google.adk.tools.mcp_tool.mcp_toolset import StreamableHTTPConnectionParams
    return McpToolset(
        connection_params=StreamableHTTPConnectionParams(url=os.environ.get("MCP_URL", "${MCP_URL:-}"))
    )
EOF
  python3 - <<'PYEOF'
import re
src = open("app/agent.py").read()
src = src.replace("from google.adk.agents import Agent",
                  "from google.adk.agents import Agent\nfrom app.mcp_tools import build_mcp_toolset", 1)
src = re.sub(r"tools=\[([^\]]*)\]", lambda m: f"tools=[{m.group(1).rstrip()}, build_mcp_toolset()]" if m.group(1).strip() else "tools=[build_mcp_toolset()]", src, count=1)
open("app/agent.py", "w").write(src)
print("Patched app/agent.py: McpToolset wired into root_agent tools.")
PYEOF
else
  log "Resume: McpToolset already wired in app/agent.py — skipping patch."
fi
python3 -m py_compile app/agent.py app/mcp_tools.py || die "agent code does not compile."
log "Agent code compiles."

# ---------------------------------------------------------------------------
# Phase 5. Local validation (run BEFORE the destructive enhance step).
# ---------------------------------------------------------------------------
log "Installing agent dependencies (agents-cli install = uv sync)..."
agents-cli install || warn "agents-cli install reported issues; continuing to lint for detail."
if cli_has agents-cli lint; then
  agents-cli lint || warn "agents-cli lint failed — read the output above before deploying."
else
  warn "agents-cli lint unavailable in this CLI version; using py_compile + local run as validation."
fi

log "Local run test: agents-cli run \"${TEST_QUERY}\""
if agents-cli run "${TEST_QUERY}" 2>&1 | tee /tmp/local-run.log; then
  grep -qiE "error|traceback" /tmp/local-run.log && warn "Local run log contains errors — inspect before deploy." || log "Local run completed."
else
  warn "Local run exited non-zero; inspect /tmp/local-run.log. Continuing only if the failure is a known local-only limitation."
fi
agents-cli run --stop-server >/dev/null 2>&1 || true

pause_for_manual "Click 'Check my progress' for the local-prototype / IDE task(s) now, while the local agent still exists to be checked. (Guide: MANUAL-5)"

# ---------------------------------------------------------------------------
# Phase 6. Agent Runtime deployment (resume-safe via deployment_metadata.json
# + live REST state check; never redeploy a healthy engine).
# ---------------------------------------------------------------------------
RUNTIME_ID=""
if [ -f deployment_metadata.json ]; then
  RUNTIME_ID="$(python3 -c "import json;print(json.load(open('deployment_metadata.json')).get('remote_agent_runtime_id',''))" 2>/dev/null || true)"
fi

engine_state() { # echoes "<http_code> <state>" via REST (fallback route)
  local token; token="$(gcloud auth print-access-token 2>/dev/null || true)"
  curl -s -o /tmp/engine.json -w "%{http_code}" -H "Authorization: Bearer ${token}" \
    "https://${REGION}-aiplatform.googleapis.com/v1/${RUNTIME_ID}" 2>/dev/null
  python3 -c "import json;print(' '+json.load(open('/tmp/engine.json')).get('state',''))" 2>/dev/null || echo " "
}

if [ -n "${RUNTIME_ID}" ]; then
  read -r CODE STATE <<<"$(engine_state)"
  log "Existing Agent Runtime: ${RUNTIME_ID} (HTTP ${CODE}, state ${STATE:-unknown})"
  if [ "$(classify_http "${CODE}" yes)" = "pass" ]; then
    log "Resume: deployed engine is reachable — skipping redeploy."
  else
    warn "Existing engine not reachable (HTTP ${CODE}); will redeploy."
    RUNTIME_ID=""
  fi
fi

if [ -z "${RUNTIME_ID}" ]; then
  if [ -f app/agent_runtime_app.py ] || [ -f app/app_utils/reasoning_engine_adapter.py ]; then
    log "Resume: Agent Runtime scaffold already enhanced — skipping scaffold enhance."
  else
    log "Enhancing scaffold for Agent Runtime (backs up first; removes Dockerfile/fast_api_app)..."
    agents-cli scaffold enhance --deployment-target agent_runtime --yes || die "scaffold enhance failed."
  fi
  command -v uv >/dev/null 2>&1 && uv lock || warn "uv lock skipped."
  log "Deploying to Agent Runtime (project ${PROJECT_ID}, region ${REGION}) — this takes ~5-10 minutes..."
  agents-cli deploy --project "${PROJECT_ID}" --region "${REGION}" 2>&1 | tee /tmp/deploy.log || die "agents-cli deploy failed — see /tmp/deploy.log."
  RUNTIME_ID="$(python3 -c "import json;print(json.load(open('deployment_metadata.json')).get('remote_agent_runtime_id',''))" 2>/dev/null || true)"
  [ -n "${RUNTIME_ID}" ] || RUNTIME_ID="$(grep -o 'projects/[^ ]*/reasoningEngines/[0-9]*' /tmp/deploy.log | head -1 || true)"
  [ -n "${RUNTIME_ID}" ] || die "Deploy finished but no Agent Runtime ID found in deployment_metadata.json or deploy log."
fi
log "Agent Runtime ID: ${RUNTIME_ID}"

# Readiness poll on the REAL resource route (never GET /). Bounded, with
# automatic diagnostics on timeout.
log "Polling reasoningEngine readiness (REST GET /v1/${RUNTIME_ID})..."
READY="no"; LAST_CODE=""; LAST_STATE=""
for i in $(seq 1 30); do
  read -r LAST_CODE LAST_STATE <<<"$(engine_state)"
  VERDICT="$(classify_http "${LAST_CODE}" "$([ "${LAST_STATE}" = "ACTIVE" ] && echo yes || echo no)")"
  log "Poll ${i}/30: HTTP ${LAST_CODE} state=${LAST_STATE:-unknown} verdict=${VERDICT}"
  if [ "${LAST_CODE}" = "200" ] && { [ "${LAST_STATE}" = "ACTIVE" ] || [ -z "${LAST_STATE}" ]; }; then READY="yes"; break; fi
  if [ "${VERDICT}" = "fail-iam" ]; then
    echo "--- IAM diagnostics ---"
    gcloud projects get-iam-policy "${PROJECT_ID}" --format='value(bindings.role,bindings.members)' 2>/dev/null | grep -iE "aiplatform|agent" | head -20 || true
    head -c 600 /tmp/engine.json; echo
    die "Readiness blocked by IAM (HTTP ${LAST_CODE}). Fix roles, then rerun — the script resumes."
  fi
  sleep 20
done
if [ "${READY}" != "yes" ]; then
  echo "--- Timeout diagnostics ---"
  echo "Last HTTP: ${LAST_CODE}  Last state: ${LAST_STATE:-unknown}"
  head -c 1000 /tmp/engine.json; echo
  tail -20 /tmp/deploy.log 2>/dev/null || true
  die "Agent Runtime did not become ACTIVE in time. Rerun to resume polling."
fi
log "Agent Runtime is ACTIVE."

# ---------------------------------------------------------------------------
# Phase 7. Validate the deployed agent (agents-cli run --url, REST fallback).
# ---------------------------------------------------------------------------
RUNTIME_URL="https://${REGION}-aiplatform.googleapis.com/v1/${RUNTIME_ID}"
log "Querying deployed agent: ${TEST_QUERY}"
if cli_has agents-cli run; then
  agents-cli run --url "${RUNTIME_URL}" --mode adk "${TEST_QUERY}" 2>&1 | tee /tmp/deployed-run.log || warn "agents-cli run --url failed; trying REST :streamQuery fallback."
fi
if [ ! -s /tmp/deployed-run.log ] || grep -qiE "error|traceback" /tmp/deployed-run.log; then
  log "REST fallback: POST ${RUNTIME_URL}:streamQuery"
  TOKEN="$(gcloud auth print-access-token 2>/dev/null || true)"
  curl -s -H "Authorization: Bearer ${TOKEN}" -H "Content-Type: application/json" \
    -X POST "${RUNTIME_URL}:streamQuery" \
    -d "{\"input\":{\"message\":\"${TEST_QUERY}\"}}" | head -c 2000; echo
fi

ENGINE_NUM="${RUNTIME_ID##*/}"
echo
echo "=================================================================="
echo "DONE (${MARKER})"
echo "Project:        ${PROJECT_ID}"
echo "Region:         ${REGION}"
echo "Workspace:      ${WORKSPACE}"
echo "Agent dir:      ${AGENT_DIR}"
echo "Agent Runtime:  ${RUNTIME_ID}"
echo "Console Playground:"
echo "  https://console.cloud.google.com/vertex-ai/agents/agent-engines/locations/${REGION}/agent-engines/${ENGINE_NUM}/playground?project=${PROJECT_ID}"
echo "Next: open the Playground, send the test query, confirm the MCP tool"
echo "call + grounded answer, then click 'Check my progress' for every task."
echo "=================================================================="
