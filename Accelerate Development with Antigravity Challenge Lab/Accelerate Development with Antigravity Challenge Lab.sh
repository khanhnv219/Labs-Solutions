#!/usr/bin/env bash
# Accelerate Development with Antigravity: Challenge Lab
# Course 1984 "Develop and Validate Agents with Google Antigravity" (GEAR)
# Version marker: fix3-2026-12-16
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

MARKER="fix3-2026-12-16"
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

normalize_state() { # trim, uppercase, strip enum prefixes
  local v="${1:-}"; v="$(printf '%s' "$v" | tr -d ' \t\r\n' | tr '[:lower:]' '[:upper:]')"
  v="${v#STATE_}"; v="${v#REASONINGENGINE_}"; v="${v#JOB_STATE_}"; printf '%s' "$v"
}
# engine_verdict <http_code> <raw_state> <name_ok:yes|no>
# aiplatform v1 ReasoningEngine has NO top-level state field (discovery-derived
# v1 doc, crawled 2026-12-15): HTTP 200 + matching name + no state = ready.
# A state, when present (v1beta1/SDK shapes), is honoured after normalization.
engine_verdict() {
  local code="$1" st; st="$(normalize_state "${2:-}")"; local name_ok="${3:-no}"
  case "$code" in
    401|403) echo "fail-iam"; return;;
    404) echo "fail-not-ready"; return;;
    200|201|204) ;;
    000) echo "retry-transport"; return;;
    5*) echo "retry-http-${code}"; return;;
    *) echo "fail-http-${code}"; return;;
  esac
  [ "$name_ok" = "yes" ] || { echo "fail-parse"; return; }
  case "$st" in
    ""|ACTIVE|READY|SERVING) echo "ready";;
    FAILED|FAILURE|ERROR|CANCELLED|CANCELED|DELETED|STOPPED) echo "fail-terminal-${st}";;
    *) echo "wait-${st}";;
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
  v() { got="$(engine_verdict "$1" "$2" "$3")"; if [ "$got" = "$4" ]; then echo "OK   engine_verdict $1 state=$2 name=$3 -> $got"; else echo "FAIL engine_verdict $1 state=$2 name=$3 -> $got (want $4)"; fail=1; fi; }
  v 200 ACTIVE yes ready
  v 200 "" yes ready
  v 200 " active " yes ready
  v 200 CREATING yes wait-CREATING
  v 200 FAILED yes fail-terminal-FAILED
  v 200 ACTIVE no fail-parse
  v 403 ACTIVE yes fail-iam
  v 404 "" no fail-not-ready
  v 000 "" no retry-transport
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
  read -r -p "Press Enter when done (Ctrl+C to stop here and resume later): " _ || die "stdin EOF at manual pause - stopping cleanly; rerun to resume."
}

prompt_value() {
  # prompt_value <VARNAME> <label> <validator-regex>
  local var="$1" label="$2" re="$3" val=""
  val="${!var:-}"
  if [ -n "$val" ] && [[ "$val" =~ $re ]]; then log "${var} from environment/state: ${val}"; return 0; fi
  [ -n "$val" ] && warn "${var} from environment '${val}' fails validation; prompting."
  while true; do
    read -r -p "Enter ${label} (copy exactly from your lab task text/panel): " val || die "stdin EOF while prompting for ${var} - stopping cleanly (no loop); rerun with ${var} set or interactively."
    if [[ "$val" =~ $re ]]; then break; fi
    warn "Value '${val}' does not look valid; try again."
  done
  printf -v "$var" '%s' "$val"
  export "$var"
}

cli_has() { # cli_has <binary> <subcommand...> : help must succeed AND not say unknown
  local bin="$1"; shift
  command -v "$bin" >/dev/null 2>&1 || return 1
  local out; out="$("$bin" "$@" --help 2>&1)" || return 1
  grep -qiE "unknown command|no such command|invalid choice|unrecognized" <<<"$out" && return 1
  return 0
}
cli_flag_has() { # cli_flag_has <binary> <flag> <subcommand...> : whole-token flag in help
  local bin="$1" flag="$2"; shift 2
  command -v "$bin" >/dev/null 2>&1 || return 1
  # SIGPIPE-safe (sweep 2026-12-16): capture help first; '--help | grep -q' under
  # pipefail false-negatives when grep exits on first match (verified live GSP327).
  local help; help="$("$bin" "$@" --help 2>&1)" || true
  grep -qE "(^|[^A-Za-z0-9_-])${flag}([^A-Za-z0-9_-]|$)" <<<"$help"
}
run_cli() { # run_cli <logfile> <cmd...> : plain call, stderr visible, rc preserved
  local lf="$1"; shift
  "$@" >"$lf" 2>&1; local rc=$?; cat "$lf"; return $rc
}

# ---------------------------------------------------------------------------
# Phase 0. Project auto-detect (never prompt when gcloud config has it)
# ---------------------------------------------------------------------------
command -v gcloud >/dev/null 2>&1 || die "gcloud not found. Run this in Cloud Shell / the lab terminal."
PROJECT_ID="$(gcloud config get-value project 2>/dev/null || true)"
if [ -z "${PROJECT_ID}" ] || [ "${PROJECT_ID}" = "(unset)" ]; then
  read -r -p "Project auto-detect failed. Enter Project ID from the lab panel: " PROJECT_ID || die "stdin EOF at Project ID prompt."
  [ -n "${PROJECT_ID}" ] || die "No project ID."
  gcloud config set project "${PROJECT_ID}" >/dev/null
fi
export PROJECT_ID GOOGLE_CLOUD_PROJECT="${PROJECT_ID}"
log "Project ID (auto-detected): ${PROJECT_ID}  <-- verify against the lab panel"

# Resume: load non-secret prompt answers saved by a previous run (validated
# by prompt_value below; invalid values are re-prompted).
for _sf in "${HOME}/antigravity-lab/.lab-script-state.env" "${HOME}/agy-cli-projects/.lab-script-state.env"; do
  if [ -f "$_sf" ]; then log "Loading saved prompt state: ${_sf}"; set -a; . "$_sf"; set +a; break; fi
done
prompt_value REGION "Region (e.g. us-central1)" '^[a-z]+(-[a-z]+)+[0-9]+$'
export GOOGLE_CLOUD_LOCATION="${REGION}"
prompt_value AGENT_NAME "ADK agent / project name (kebab-case, e.g. customer-support-agent)" '^[a-z][a-z0-9-]*[a-z0-9]$'
prompt_value MCP_NAME "MCP server name from the task text" '^[A-Za-z0-9][A-Za-z0-9_-]*$'
prompt_value SKILL_NAME "custom agent skill name (kebab-case)" '^[a-z][a-z0-9-]*[a-z0-9]$'
prompt_value TEST_QUERY "test query to send the agent (from the task text)" '^.+$'

# MCP transport: stdio command or remote URL — instance-specific, undetectable.
MCP_TRANSPORT="${MCP_TRANSPORT:-}"
if [ -z "${MCP_TRANSPORT}" ]; then
  read -r -p "MCP transport [stdio/http] (from the task text): " MCP_TRANSPORT || die "stdin EOF at MCP transport prompt."
fi
case "${MCP_TRANSPORT}" in
  stdio)
    prompt_value MCP_COMMAND "MCP server launch command (e.g. uv run python mcp_server.py)" '^.+$' ;;
  http)
    prompt_value MCP_URL "MCP server URL (Streamable HTTP endpoint, ends with /mcp)" '^https?://.+$' ;;
  *) die "MCP_TRANSPORT must be stdio or http." ;;
esac

# Save prompt answers for resume (no secrets; values are lab-panel names).
mkdir -p "${HOME}/antigravity-lab"
{ printf 'REGION=%q\nAGENT_NAME=%q\nMCP_NAME=%q\nSKILL_NAME=%q\nMCP_TRANSPORT=%q\n' "${REGION}" "${AGENT_NAME}" "${MCP_NAME}" "${SKILL_NAME}" "${MCP_TRANSPORT}"
  printf 'MCP_COMMAND=%q\nMCP_URL=%q\nTEST_QUERY=%q\n' "${MCP_COMMAND:-}" "${MCP_URL:-}" "${TEST_QUERY}"; } > "${HOME}/antigravity-lab/.lab-script-state.env"

# ---------------------------------------------------------------------------
# Phase 1. APIs: check first, warn + continue (student accounts often cannot
# enable APIs; an already-working API must never stop the script).
# ---------------------------------------------------------------------------
APIS=(aiplatform.googleapis.com run.googleapis.com cloudbuild.googleapis.com cloudtrace.googleapis.com artifactregistry.googleapis.com)
ENABLED="$(gcloud services list --enabled --project "${PROJECT_ID}" --format='value(config.name)' 2>/dev/null || true)"
if [ -z "${ENABLED}" ]; then
  warn "gcloud services list returned nothing; falling back to Service Usage REST API."
  TOKEN="$(gcloud auth print-access-token 2>/tmp/token.err || true)"
  [ -n "${TOKEN}" ] || { warn "No access token for REST fallback:"; cat /tmp/token.err >&2; }
  SU_CODE="$(curl -s -o /tmp/services.json -w "%{http_code}" -H "Authorization: Bearer ${TOKEN}" \
    "https://serviceusage.googleapis.com/v1/projects/${PROJECT_ID}/services?filter=state:ENABLED&pageSize=200" 2>/tmp/su-curl.err || echo 000)"
  if [ "${SU_CODE}" = "200" ]; then
    ENABLED="$(python3 -c "import json;print('\n'.join(x.get('config',{}).get('name','') for x in json.load(open('/tmp/services.json')).get('services',[])))" 2>/dev/null || true)"
  else
    warn "Service Usage REST list HTTP ${SU_CODE}:"; head -c 600 /tmp/services.json >&2; echo >&2; cat /tmp/su-curl.err >&2
  fi
  log "REST fallback route used for API list (HTTP ${SU_CODE})."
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
import urllib.request
from mcp.server.fastmcp import FastMCP

API_BASE_URL = os.environ.get("EXTERNAL_API_BASE_URL", "https://example.com")
mcp = FastMCP(os.environ.get("MCP_SERVER_NAME", "external-api"))


@mcp.tool()
def fetch_api(path: str) -> str:
    """Fetch a resource from the external API by relative path (e.g. /items/1)."""
    req = urllib.request.Request(f"{API_BASE_URL.rstrip('/')}/{path.lstrip('/')}")
    with urllib.request.urlopen(req, timeout=30) as resp:
        return resp.read().decode("utf-8", "replace")[:8000]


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
    if not parts: sys.exit("MCP_COMMAND is empty/whitespace - cannot build stdio entry")
    entry = {"command": parts[0], "args": parts[1:]}
else:
    if not url: sys.exit("MCP_URL is empty - cannot build http entry")
    entry = {"serverUrl": url}
paths = [".agents/mcp_config.json", os.path.expanduser("~/.gemini/config/mcp_config.json"), os.path.expanduser("~/.gemini/antigravity/mcp_config.json")]
for path in paths:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    data = {}
    if os.path.exists(path):
        try:
            with open(path) as f: data = json.load(f)
        except Exception as e:
            print(f"WARN: existing {path} is invalid JSON ({e}); backing up to {path}.bak", file=sys.stderr)
            os.replace(path, path + ".bak"); data = {}
    if not isinstance(data, dict): data = {}
    data.setdefault("mcpServers", {})[name] = entry
    with open(path, "w") as f: json.dump(data, f, indent=2)
    with open(path) as f: back = json.load(f)
    got = back.get("mcpServers", {}).get(name)
    if got != entry: sys.exit(f"read-back mismatch in {path}: got {got!r} want {entry!r}")
    print(f"Wrote+verified MCP entry '{name}' -> {path}")
PYEOF
[ $? -eq 0 ] || die "MCP config writer failed - see output above."
python3 -m json.tool .agents/mcp_config.json >/dev/null || die "mcp_config.json is not valid JSON."
# (writer above already died on failure under set -u? no set -e: check rc explicitly)
[ -f .agents/mcp_config.json ] || die "mcp_config.json missing after writer."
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
python3 - "${SKILL_FILE}" "${SKILL_NAME}" <<'PYEOF' || die "SKILL.md frontmatter read-back failed (see above)."
import sys
path, want = sys.argv[1:3]
txt = open(path, encoding="utf-8", errors="replace").read().replace("\r\n", "\n")
if not txt.startswith("---\n"): sys.exit(f"{path}: missing YAML frontmatter opener")
fm = txt.split("---", 2)[1] if txt.count("---") >= 2 else ""
fields = {}
for line in fm.splitlines():
    if ":" in line:
        k, v = line.split(":", 1); fields[k.strip()] = v.strip().strip('"').strip("'")
if fields.get("name") != want: sys.exit(f"{path}: frontmatter name {fields.get('name')!r} != {want!r}")
if not fields.get("description"): sys.exit(f"{path}: frontmatter missing description")
print(f"SKILL.md frontmatter read-back OK: name={want}")
PYEOF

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
if [ -f GEMINI.md ]; then
  grep -q "${MCP_NAME}" GEMINI.md && grep -q "${SKILL_NAME}" GEMINI.md || {
    log "Existing GEMINI.md missing MCP/skill references; appending managed section."
    printf '\n<!-- managed by %s -->\n- MCP server: %s\n- Skill: %s\n- Region: %s\n' "${MARKER}" "${MCP_NAME}" "${SKILL_NAME}" "${REGION}" >> GEMINI.md; }
fi
grep -q "${MCP_NAME}" GEMINI.md || die "GEMINI.md read-back: MCP name missing."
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
python3 - "${RULE_FILE}" <<'PYEOF' || die "Rule file trigger read-back failed."
import sys
txt = open(sys.argv[1], encoding="utf-8", errors="replace").read().replace("\r\n", "\n")
fm = txt.split("---", 2)[1] if txt.startswith("---\n") and txt.count("---") >= 2 else ""
trig = [l.split(":",1)[1].strip() for l in fm.splitlines() if l.strip().startswith("trigger:")]
if not trig or not trig[0]: sys.exit("rule file missing trigger frontmatter")
print(f"Rule trigger read-back OK: {trig[0]}")
PYEOF
log "Workspace rules validated."

pause_for_manual "MANUAL-1..4 (IDE-only, script cannot do these): 1) Open Antigravity IDE and sign in with the lab account. 2) Open folder ${WORKSPACE}. 3) Confirm MCP server '${MCP_NAME}' appears connected (MCP panel), skill '${SKILL_NAME}' is listed, and GEMINI.md rules are active. 4) Run the task prompt(s) from the lab text in the IDE agent panel and approve any artifacts it asks for. Then press Enter."

# ---------------------------------------------------------------------------
# Phase 4. Scaffold the ADK agent (resume-safe: existing project is reused).
# ---------------------------------------------------------------------------
if [ -f "${AGENT_NAME}/app/agent.py" ]; then
  log "Resume: agent project already scaffolded at ${AGENT_NAME}/ — skipping scaffold create."
elif [ -f app/agent.py ]; then
  AGENT_NAME="."; log "Resume: workspace itself is the agent project (app/agent.py present)."
else
  log "Scaffolding ADK agent '${AGENT_NAME}'..."
  SCAFFOLD_ARGS=("${AGENT_NAME}")
  cli_flag_has agents-cli --prototype scaffold create && SCAFFOLD_ARGS+=(--prototype)
  cli_flag_has agents-cli --yes scaffold create && SCAFFOLD_ARGS+=(--yes)
  log "scaffold create args (help-detected): ${SCAFFOLD_ARGS[*]}"
  if ! run_cli /tmp/scaffold-create.log agents-cli scaffold create "${SCAFFOLD_ARGS[@]}"; then
    if grep -qiE "already exists|ALREADY_EXISTS" /tmp/scaffold-create.log && [ -f "${AGENT_NAME}/app/agent.py" ]; then
      log "Resume: scaffold create reported already-exists and app/agent.py is present - continuing."
    else
      grep -qiE "unrecognized|no such option|unknown" /tmp/scaffold-create.log && warn "CLI argument error above - help for this CLI version:" && agents-cli scaffold create --help 2>&1 | head -40 >&2
      die "scaffold create failed - see /tmp/scaffold-create.log."
    fi
  fi
  [ -f "${AGENT_NAME}/app/agent.py" ] || die "scaffold create reported success but ${AGENT_NAME}/app/agent.py is missing (read-back failed)."
fi
AGENT_DIR="${WORKSPACE}/${AGENT_NAME}"
[ "${AGENT_NAME}" = "." ] && AGENT_DIR="${WORKSPACE}"
cd "${AGENT_DIR}" || die "Agent dir missing: ${AGENT_DIR}"
log "Agent dir: ${AGENT_DIR}"

# Wire the MCP toolset into the ADK agent (idempotent patch; scaffold file
# format preserved — root_agent/tools structure is not rewritten wholesale).
if ! grep -q "McpToolset" app/agent.py; then
  python3 - "${MCP_NAME}" "${MCP_TRANSPORT}" "${MCP_COMMAND:-}" "${MCP_URL:-}" "${WORKSPACE}/mcp_server.py" <<'PYEOF' || die "mcp_tools.py generation failed."
import shlex, sys
name, transport, command, url, server_path = sys.argv[1:6]
if transport == "stdio":
    parts = shlex.split(command) if command.strip() else []
    if not parts:
        parts = ["uv", "run", "--with", "mcp", "python", server_path]
    body = f"""    return McpToolset(
        connection_params=StdioConnectionParams(
            server_params=StdioServerParameters(
                command={parts[0]!r},
                args={parts[1:]!r},
                env={{"MCP_SERVER_NAME": MCP_NAME}},
            )
        )
    )"""
else:
    body = f"""    from google.adk.tools.mcp_tool.mcp_toolset import StreamableHTTPConnectionParams
    return McpToolset(
        connection_params=StreamableHTTPConnectionParams(url=os.environ.get("MCP_URL", {url!r}))
    )"""
src = f'''"""MCP toolset wiring for the {name} server (generated)."""
import os
from google.adk.tools.mcp_tool.mcp_toolset import McpToolset, StdioConnectionParams
from mcp import StdioServerParameters

MCP_NAME = {name!r}
MCP_TRANSPORT = {transport!r}


def build_mcp_toolset():
{body}
'''
open("app/mcp_tools.py", "w").write(src)
print("Wrote app/mcp_tools.py (values repr-escaped; stdio command honoured).")
PYEOF
  python3 - <<'PYEOF' || die "app/agent.py wiring patch failed - see output above."
import re, sys
src = open("app/agent.py").read()
if "from app.mcp_tools import build_mcp_toolset" not in src:
    m = re.search(r"^from google\.adk[^\n]*$|^import google\.adk[^\n]*$", src, re.M)
    if m: src = src[:m.end()] + "\nfrom app.mcp_tools import build_mcp_toolset" + src[m.end():]
    else: src = "from app.mcp_tools import build_mcp_toolset\n" + src
if "build_mcp_toolset()" not in src:
    m = re.search(r"tools\s*=\s*\[", src)
    if m:
        close = src.index("]", m.end())
        inner = src[m.end():close]
        add = "build_mcp_toolset()" if not inner.strip() else (", build_mcp_toolset()" if not inner.rstrip().endswith(",") else " build_mcp_toolset()")
        src = src[:close] + add + src[close:]
    else:
        m2 = re.search(r"Agent\s*\(", src)
        if not m2: sys.exit("no Agent( call and no tools=[...] in app/agent.py - cannot wire McpToolset; first 40 lines:\n" + "\n".join(src.splitlines()[:40]))
        src = src[:m2.end()] + "tools=[build_mcp_toolset()], " + src[m2.end():]
open("app/agent.py", "w").write(src)
back = open("app/agent.py").read()
if "from app.mcp_tools import build_mcp_toolset" not in back or "build_mcp_toolset()" not in back:
    sys.exit("read-back failed: McpToolset import/call not present after patch")
print("Patched+verified app/agent.py: build_mcp_toolset() wired into tools.")
PYEOF
else
  grep -q "build_mcp_toolset()" app/agent.py || die "app/agent.py mentions McpToolset but build_mcp_toolset() call is missing - fix wiring manually or delete the partial patch and rerun."
  log "Resume: McpToolset already wired in app/agent.py - skipping patch."
fi
python3 -m py_compile app/agent.py app/mcp_tools.py || die "agent code does not compile."
log "Agent code compiles."

# ---------------------------------------------------------------------------
# Phase 5/6. Engine state helpers (plain-call globals; never $(...) - class A)
# ---------------------------------------------------------------------------
ENGINE_CODE="000"; ENGINE_STATE=""; ENGINE_NAME=""; ENGINE_PARSE="bad"; ENGINE_ERR=""
engine_state() { # sets ENGINE_CODE/STATE/NAME/PARSE; call plainly, not in $(...)
  ENGINE_CODE="000"; ENGINE_STATE=""; ENGINE_NAME=""; ENGINE_PARSE="bad"; ENGINE_ERR=""
  local token; token="$(gcloud auth print-access-token 2>/tmp/token.err || true)"
  if [ -z "${token}" ]; then ENGINE_ERR="no access token: $(cat /tmp/token.err 2>/dev/null)"; return 0; fi
  ENGINE_CODE="$(curl -s -o /tmp/engine.json -w "%{http_code}" -H "Authorization: Bearer ${token}" \
    "https://${REGION}-aiplatform.googleapis.com/v1/${RUNTIME_ID}" 2>/tmp/engine-curl.err || echo 000)"
  [ -s /tmp/engine-curl.err ] && ENGINE_ERR="$(cat /tmp/engine-curl.err)"
  if [ -s /tmp/engine.json ]; then
    local parsed
    parsed="$(python3 -c "
import json,sys
try: d=json.load(open('/tmp/engine.json'))
except Exception as e: print('bad||'); sys.exit(0)
st=d.get('state') or d.get('spec',{}).get('state') or ''
print('ok|'+str(st)+'|'+str(d.get('name','')))
" 2>/dev/null || printf 'bad||')"
    IFS='|' read -r ENGINE_PARSE ENGINE_STATE ENGINE_NAME <<<"${parsed}"
  fi
  return 0
}
normalize_runtime_id() { # short numeric or partial -> full resource name
  local v="${1:-}"
  case "$v" in
    projects/*/locations/*/reasoningEngines/*) printf '%s' "$v";;
    reasoningEngines/*) printf 'projects/%s/locations/%s/%s' "${PROJECT_ID}" "${REGION}" "$v";;
    [0-9]*) printf 'projects/%s/locations/%s/reasoningEngines/%s' "${PROJECT_ID}" "${REGION}" "$v";;
    *) printf '%s' "$v";;
  esac
}
read_runtime_id() { # deployment_metadata.json (several known keys) or deploy log
  local v=""
  if [ -f deployment_metadata.json ]; then
    v="$(python3 -c "
import json
d=json.load(open('deployment_metadata.json'))
for k in ('remote_agent_runtime_id','reasoning_engine_id','agent_runtime_id','name','resource_name'):
    if d.get(k): print(d[k]); break
else:
    for val in d.values():
        if isinstance(val,str) and 'reasoningEngines/' in val: print(val); break
" 2>/dev/null || true)"
  fi
  [ -n "$v" ] || v="$(grep -oE 'projects/[^[:space:]\"'\'']+/reasoningEngines/[A-Za-z0-9_-]+' /tmp/deploy.log 2>/dev/null | head -1 || true)"
  normalize_runtime_id "$v"
}
iam_diagnostics() {
  echo "--- IAM diagnostics ---"
  gcloud projects get-iam-policy "${PROJECT_ID}" --format=json > /tmp/iam.json 2>/tmp/iam.err \
    && python3 -c "
import json
d=json.load(open('/tmp/iam.json'))
for b in d.get('bindings',[]):
    r=b.get('role','')
    if 'aiplatform' in r or 'agent' in r.lower(): print(r, b.get('members',[]))
" || { warn "get-iam-policy failed:"; cat /tmp/iam.err >&2; }
  head -c 600 /tmp/engine.json 2>/dev/null; echo
}

RUNTIME_ID="$(read_runtime_id)"
DEPLOYED_READY="no"
if [ -n "${RUNTIME_ID}" ]; then
  engine_state
  NAME_OK="no"; [ "${ENGINE_NAME}" = "${RUNTIME_ID}" ] && NAME_OK="yes"
  VERDICT="$(engine_verdict "${ENGINE_CODE}" "${ENGINE_STATE}" "${NAME_OK}")"
  log "Existing Agent Runtime: ${RUNTIME_ID} (HTTP ${ENGINE_CODE}, state=${ENGINE_STATE:-<none-v1>}, name_ok=${NAME_OK}, verdict=${VERDICT})"
  case "${VERDICT}" in
    ready) DEPLOYED_READY="yes"; log "Resume: deployed engine is ACTIVE/reachable - local validation and redeploy will be skipped.";;
    wait-*) log "Resume: engine still provisioning (${VERDICT}) - skipping local validation, will poll without redeploying."; DEPLOYED_READY="poll";;
    fail-terminal-*) warn "Existing engine is terminal (${VERDICT}); will redeploy."; RUNTIME_ID="";;
    fail-not-ready) warn "Existing engine ID returns 404 (deleted?); will redeploy."; RUNTIME_ID="";;
    fail-iam) iam_diagnostics; die "Existing engine blocked by IAM (HTTP ${ENGINE_CODE}). Fix roles, then rerun - the script resumes.";;
    *) warn "Existing engine check inconclusive (${VERDICT}, parse=${ENGINE_PARSE}); body:"; head -c 600 /tmp/engine.json >&2; echo >&2; RUNTIME_ID="";;
  esac
fi

# ---------------------------------------------------------------------------
# Phase 5. Local validation (skipped when a healthy engine already exists).
# ---------------------------------------------------------------------------
if [ "${DEPLOYED_READY}" = "no" ]; then
  log "Installing agent dependencies (agents-cli install = uv sync)..."
  run_cli /tmp/install.log agents-cli install || warn "agents-cli install reported issues; continuing to lint for detail."
  if cli_has agents-cli lint; then
    run_cli /tmp/lint.log agents-cli lint || die "agents-cli lint failed - fix the output above, then rerun (resume-safe). Deploying past a lint failure wastes a deploy cycle."
  else
    warn "agents-cli lint unavailable in this CLI version; using py_compile + local run as validation."
  fi
  log "Local run test: agents-cli run \"${TEST_QUERY}\""
  rm -f /tmp/local-run.log
  if run_cli /tmp/local-run.log agents-cli run "${TEST_QUERY}"; then
    grep -qE "Traceback|ModuleNotFoundError|ImportError" /tmp/local-run.log && warn "Local run log contains a traceback - inspect before deploy." || log "Local run completed."
  else
    warn "Local run exited non-zero; inspect /tmp/local-run.log. Continuing only if the failure is a known local-only limitation."
    tail -20 /tmp/local-run.log >&2 || true
  fi
  cli_flag_has agents-cli --stop-server run && agents-cli run --stop-server >/dev/null 2>&1 || true
  pause_for_manual "MANUAL-5: In the lab page click 'Check my progress' for the local-prototype / IDE task(s) NOW, while the local agent still exists (the next phase enhances the scaffold and removes local files). Then press Enter."
else
  log "Resume: skipping local install/lint/run and the check-progress pause (engine already deployed)."
fi

# ---------------------------------------------------------------------------
# Phase 6. Agent Runtime deployment (never redeploy a healthy engine).
# ---------------------------------------------------------------------------
if [ -z "${RUNTIME_ID}" ]; then
  if [ -f app/agent_runtime_app.py ] || [ -f app/app_utils/reasoning_engine_adapter.py ]; then
    log "Resume: Agent Runtime scaffold already enhanced - skipping scaffold enhance."
  else
    log "Enhancing scaffold for Agent Runtime (backs up first; removes Dockerfile/fast_api_app)..."
    ENH_ARGS=()
    if cli_flag_has agents-cli --deployment-target scaffold enhance; then
      TARGET_VAL="agent_runtime"
      ENH_HELP="$(agents-cli scaffold enhance --help 2>&1)" || true
      grep -q "agent-runtime" <<<"$ENH_HELP" && TARGET_VAL="agent-runtime"
      ENH_ARGS+=(--deployment-target "${TARGET_VAL}")
    else
      warn "scaffold enhance help shows no --deployment-target flag; trying bare enhance (stderr will show)."
    fi
    cli_flag_has agents-cli --yes scaffold enhance && ENH_ARGS+=(--yes)
    run_cli /tmp/enhance.log agents-cli scaffold enhance "${ENH_ARGS[@]}" || {
      grep -qiE "unrecognized|no such option|unknown" /tmp/enhance.log && agents-cli scaffold enhance --help 2>&1 | head -40 >&2
      die "scaffold enhance failed - see /tmp/enhance.log."; }
  fi
  command -v uv >/dev/null 2>&1 && uv lock || warn "uv lock skipped."
  DEP_ARGS=()
  cli_flag_has agents-cli --project deploy && DEP_ARGS+=(--project "${PROJECT_ID}")
  cli_flag_has agents-cli --region deploy && DEP_ARGS+=(--region "${REGION}")
  log "Deploying to Agent Runtime (project ${PROJECT_ID}, region ${REGION}; help-detected args: ${DEP_ARGS[*]:-<none>}) - this takes ~5-10 minutes..."
  rm -f /tmp/deploy.log
  if ! run_cli /tmp/deploy.log agents-cli deploy "${DEP_ARGS[@]}"; then
    RUNTIME_ID="$(read_runtime_id)"
    if grep -qiE "already exists|ALREADY_EXISTS" /tmp/deploy.log && [ -n "${RUNTIME_ID}" ]; then
      log "Deploy reported already-exists with runtime ID ${RUNTIME_ID} - verifying via readiness poll instead of dying."
    else
      grep -qiE "unrecognized|no such option|unknown" /tmp/deploy.log && agents-cli deploy --help 2>&1 | head -40 >&2
      die "agents-cli deploy failed - see /tmp/deploy.log."
    fi
  fi
  RUNTIME_ID="$(read_runtime_id)"
  [ -n "${RUNTIME_ID}" ] || die "Deploy finished but no Agent Runtime ID found in deployment_metadata.json or deploy log."
  case "${RUNTIME_ID}" in projects/*/locations/*/reasoningEngines/*) ;; *) die "Runtime ID '${RUNTIME_ID}' is not a full reasoningEngines resource name.";; esac
fi
log "Agent Runtime ID: ${RUNTIME_ID}"

# Readiness poll on the REAL resource route (never GET /). Creation poll:
# 40 x 15s = 600s (deploy takes ~5-10 min), elapsed printed, terminal states
# and parse/transport streaks fail fast, IAM tolerated for 3 polls (propagation).
log "Polling reasoningEngine readiness (REST GET /v1/${RUNTIME_ID})..."
READY="no"; IAM_STREAK=0; BAD_STREAK=0; START_TS=$(date +%s)
for i in $(seq 1 40); do
  engine_state
  NAME_OK="no"; [ "${ENGINE_NAME}" = "${RUNTIME_ID}" ] && NAME_OK="yes"
  VERDICT="$(engine_verdict "${ENGINE_CODE}" "${ENGINE_STATE}" "${NAME_OK}")"
  ELAPSED=$(( $(date +%s) - START_TS ))
  log "Poll ${i}/40 (${ELAPSED}s elapsed): HTTP ${ENGINE_CODE} state=${ENGINE_STATE:-<none-v1>} parse=${ENGINE_PARSE} verdict=${VERDICT}"
  if [ "$i" -eq 1 ] && [ "${VERDICT}" != "ready" ]; then
    echo "--- first-poll diagnostics (body + curl stderr) ---"; head -c 800 /tmp/engine.json 2>/dev/null; echo; printf '%s\n' "${ENGINE_ERR}" >&2
  fi
  case "${VERDICT}" in
    ready) READY="yes"; break;;
    fail-terminal-*) head -c 1000 /tmp/engine.json; echo; die "Agent Runtime reached terminal state ${ENGINE_STATE} - see body above; fix and rerun (a redeploy will be attempted).";;
    fail-iam) IAM_STREAK=$((IAM_STREAK+1)); [ "${IAM_STREAK}" -ge 3 ] && { iam_diagnostics; die "Readiness blocked by IAM (HTTP ${ENGINE_CODE}) after ${IAM_STREAK} polls. Fix roles, then rerun - the script resumes."; }
      log "IAM block poll ${IAM_STREAK}/3 (propagation grace) - retrying in 15s.";;
    fail-parse|retry-transport) BAD_STREAK=$((BAD_STREAK+1)); [ "${BAD_STREAK}" -ge 6 ] && { head -c 1000 /tmp/engine.json; echo; printf '%s\n' "${ENGINE_ERR}" >&2; die "Readiness poll: ${BAD_STREAK} consecutive parse/transport failures - stopping early instead of burning the full timeout."; };;
    *) IAM_STREAK=0; BAD_STREAK=0;;
  esac
  [ "$i" -lt 40 ] && sleep 15
done
if [ "${READY}" != "yes" ]; then
  echo "--- Timeout diagnostics ---"
  echo "Last HTTP: ${ENGINE_CODE}  Last state: ${ENGINE_STATE:-<none-v1>}  Parse: ${ENGINE_PARSE}"
  head -c 1000 /tmp/engine.json 2>/dev/null; echo
  tail -20 /tmp/deploy.log 2>/dev/null || true
  die "Agent Runtime did not become ready in 600s. Rerun to resume polling (no redeploy if the engine is provisioning)."
fi
log "Agent Runtime is ready (HTTP 200, name verified)."

# ---------------------------------------------------------------------------
# Phase 7. Validate the deployed agent (agents-cli run --url, REST fallback).
# REST shape (aiplatform v1 streamQuery): {"classMethod":"stream_query",
# "input":{"message":..., "user_id":...}} - input is a free-form object;
# built with a JSON encoder, never string interpolation.
# ---------------------------------------------------------------------------
RUNTIME_URL="https://${REGION}-aiplatform.googleapis.com/v1/${RUNTIME_ID}"
QUERY_OK="no"
rm -f /tmp/deployed-run.log
if cli_has agents-cli run && cli_flag_has agents-cli --url run; then
  RUN_ARGS=(--url "${RUNTIME_URL}")
  cli_flag_has agents-cli --mode run && RUN_ARGS+=(--mode adk)
  log "Querying deployed agent via agents-cli run ${RUN_ARGS[*]}"
  if run_cli /tmp/deployed-run.log agents-cli run "${RUN_ARGS[@]}" "${TEST_QUERY}"; then
    if [ -s /tmp/deployed-run.log ] && ! grep -qE "Traceback|ModuleNotFoundError" /tmp/deployed-run.log; then QUERY_OK="yes"; log "Deployed query succeeded via agents-cli."; fi
  else
    grep -qiE "unrecognized|no such option|unknown" /tmp/deployed-run.log && warn "agents-cli run rejected an argument (see above) - falling back to REST :streamQuery."
    warn "agents-cli run --url failed; trying REST :streamQuery fallback."
  fi
else
  warn "agents-cli run --url not available in this CLI version (help-detected); using REST :streamQuery."
fi
if [ "${QUERY_OK}" != "yes" ]; then
  log "REST fallback: POST ${RUNTIME_URL}:streamQuery"
  python3 - "${TEST_QUERY}" > /tmp/streamquery.json <<'PYEOF' || die "streamQuery payload build failed."
import json, sys
print(json.dumps({"classMethod": "stream_query", "input": {"message": sys.argv[1], "user_id": "lab-user"}}))
PYEOF
  python3 -m json.tool /tmp/streamquery.json >/dev/null || die "streamQuery payload is not valid JSON."
  TOKEN="$(gcloud auth print-access-token 2>/tmp/token.err || true)"
  [ -n "${TOKEN}" ] || die "No access token for REST query: $(cat /tmp/token.err)"
  SQ_CODE="$(curl -s -o /tmp/streamquery.out -w "%{http_code}" -H "Authorization: Bearer ${TOKEN}" -H "Content-Type: application/json" \
    -X POST "${RUNTIME_URL}:streamQuery" -d @/tmp/streamquery.json 2>/tmp/sq-curl.err || echo 000)"
  log "streamQuery HTTP ${SQ_CODE}; response (first 2000 chars):"
  head -c 2000 /tmp/streamquery.out; echo
  case "${SQ_CODE}" in
    200|201|204) if [ -s /tmp/streamquery.out ] && ! grep -q '"error"' /tmp/streamquery.out; then QUERY_OK="yes"; else warn "streamQuery 2xx but empty/error body - treating as not verified."; fi;;
    401|403) iam_diagnostics;;
    *) cat /tmp/sq-curl.err >&2 || true;;
  esac
fi
[ "${QUERY_OK}" = "yes" ] || die "Deployed agent did not answer the test query successfully - see logs above. The engine is deployed; fix the query/agent issue and rerun (resume skips redeploy)."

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
