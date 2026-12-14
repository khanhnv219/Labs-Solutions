#!/usr/bin/env bash
# GSP541 - Use Agent Skills with Multi-Agent Systems: Challenge Lab
# fix1-2026-12-14
#
# Current lab version (manual last updated 2026-12-08, lab last tested
# 2026-12-04; focuses/164314, course 1842). Single GEAR challenge lab,
# 6 checkpoints. Starter code comes from
# gs://<PROJECT_ID>-assets/multi-agent-system-skills-starter and every
# Task 1-5 checkpoint validates files uploaded to
# gs://<PROJECT_ID>-agent-bucket. Task 6 deploys 5 Cloud Run services:
# researcher, judge, content-builder, orchestrator, course-creator.
#
# Pause policy (12 Dec 2026 rule): run straight through. The script
# pauses exactly ONCE, in Task 5, while the local agents are running,
# so you can do the manual Web Preview test the script cannot do.
# No task deletes a resource an earlier checkpoint needs, so every
# other checkpoint can be clicked at the end from the final summary.
#
# Resume-safe: re-running skips Cloud Run services that are already
# Ready with the expected env config, reuses the downloaded starter
# tree, and re-applies the code patches idempotently.

set -Eeuo pipefail
trap 'echo "ERROR at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

MARKER="fix1-2026-12-14"
echo "GSP541 $MARKER"
echo "Use Agent Skills with Multi-Agent Systems: Challenge Lab"

log() { echo; echo "== $* =="; }
die() { echo "ERROR: $*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Readiness classification (mock-tested by --self-test).
# classify_response HTTP_CODE SERVICE_READY(yes|no)
#   200            -> pass (real route answered)
#   404 + Ready    -> pass (request reached the app; poll path differs)
#   401 / 403      -> fail (IAM still blocks the request)
#   anything else  -> fail (keep polling / report)
# ---------------------------------------------------------------------------
classify_response() {
  local code="$1" ready="$2"
  case "$code" in
    200) echo pass ;;
    404) [[ "$ready" == "yes" ]] && echo pass || echo fail ;;
    401|403) echo fail ;;
    *) echo fail ;;
  esac
}

if [[ "${1:-}" == "--self-test" ]]; then
  fail=0
  t() { # t code ready expected label
    local got; got="$(classify_response "$1" "$2")"
    if [[ "$got" == "$3" ]]; then echo "PASS: $4 ($1 ready=$2 -> $got)";
    else echo "FAIL: $4 ($1 ready=$2 -> $got, expected $3)"; fail=1; fi
  }
  t 200 yes pass "real route 200 passes"
  t 200 no  pass "real route 200 passes even before Ready flag"
  t 404 yes pass "app 404 with service Ready passes"
  t 404 no  fail "404 without Ready does not pass"
  t 403 yes fail "403 IAM block fails even when Ready"
  t 401 yes fail "401 IAM block fails"
  t 500 yes fail "500 fails"
  t 000 no  fail "no response fails"
  [[ $fail -eq 0 ]] && echo "SELF-TEST OK ($MARKER)" || { echo "SELF-TEST FAILED"; exit 1; }
  exit 0
fi

# ---------------------------------------------------------------------------
# Project (auto-detect, printed) and panel values (prompted, validated).
# REGION and MODEL are instance values from the lab panel/task text
# (project_0.default_region and project_0.startup_script.gemini_flash_model_id);
# the script cannot detect them, so it prompts unless already exported.
# ---------------------------------------------------------------------------
PROJECT_ID="$(gcloud config get-value project 2>/dev/null || true)"
if [[ -z "$PROJECT_ID" || "$PROJECT_ID" == "(unset)" ]]; then
  read -r -p "Project ID (auto-detection failed; copy it from the lab panel): " PROJECT_ID
  [[ -n "$PROJECT_ID" ]] || die "Project ID is required."
  gcloud config set project "$PROJECT_ID" >/dev/null
fi
echo "Project ID: $PROJECT_ID"

if [[ -z "${REGION:-}" ]]; then
  read -r -p "REGION (copy the default region value from your lab panel/task text, e.g. us-central1): " REGION
fi
[[ "$REGION" =~ ^[a-z]+-[a-z]+[0-9]+$ ]] || die "REGION '$REGION' does not look like a Google Cloud region (expected e.g. us-central1). Copy it exactly from the lab panel."
echo "Region: $REGION"

if [[ -z "${MODEL:-}" ]]; then
  read -r -p "MODEL (copy the Gemini Flash model ID from your lab panel/task text): " MODEL
fi
[[ "$MODEL" =~ ^[A-Za-z0-9._-]+$ ]] || die "MODEL '$MODEL' is not a valid model ID (no spaces allowed). Copy it exactly from the lab panel."
echo "Model: $MODEL"

export GOOGLE_CLOUD_PROJECT="$PROJECT_ID"
export GOOGLE_CLOUD_LOCATION="global"
export GOOGLE_GENAI_USE_VERTEXAI="true"
export REGION MODEL

ASSETS_BUCKET="${PROJECT_ID}-assets"
AGENT_BUCKET="${PROJECT_ID}-agent-bucket"
STARTER_PREFIX="multi-agent-system-skills-starter"
WORKDIR="$HOME/$STARTER_PREFIX"

# ---------------------------------------------------------------------------
# CLI existence checks with REST fallback printed (skill rule).
# ---------------------------------------------------------------------------
log "Checking CLI surface"
cli_ok() { # cli_ok "label" cmd args...
  local label="$1"; shift
  if "$@" >/dev/null 2>&1; then echo "CLI ok: $label"; return 0; fi
  echo "CLI missing: $label"; return 1
}
RUN_CLI="gcloud"
if cli_ok "gcloud run deploy --source" gcloud run deploy --help && \
   gcloud run deploy --help 2>&1 | grep -q -- "--source"; then
  echo "Route: gcloud run deploy (CLI)"
else
  RUN_CLI="rest"
  echo "Route: Cloud Run Admin API v2 REST (https://run.googleapis.com/v2) for describe/list; deploy still needs gcloud run deploy --source or a container image - if this fallback triggers, report it before continuing."
fi
cli_ok "gcloud storage cp" gcloud storage cp --help || die "gcloud storage cp is unavailable; cannot download starter code or upload checkpoint files."
command -v python3 >/dev/null || die "python3 not found; the code patcher needs it."
command -v curl >/dev/null || die "curl not found; readiness polls need it."
if ! command -v uv >/dev/null; then
  echo "WARNING: uv not found; trying 'pip install uv' (the lab runs 'uv sync')."
  pip install uv || die "Could not install uv. Install it manually, then re-run this script."
fi

# ---------------------------------------------------------------------------
# APIs: check first, enable only if missing, warn-and-continue on denial.
# ---------------------------------------------------------------------------
log "Checking APIs (check-first, warn-and-continue)"
for api in run.googleapis.com cloudbuild.googleapis.com artifactregistry.googleapis.com aiplatform.googleapis.com storage.googleapis.com; do
  state="$(gcloud services list --project "$PROJECT_ID" --enabled --filter="config.name=$api" --format='value(config.name)' 2>/dev/null || true)"
  if [[ "$state" == "$api" ]]; then
    echo "API already enabled: $api"
  else
    echo "API not listed as enabled: $api - attempting enable (a permission error here is only a warning)."
    gcloud services enable "$api" --project "$PROJECT_ID" 2>&1 | tail -2 || \
      echo "WARNING: enabling $api failed or was denied; continuing - lab projects usually have it pre-enabled."
  fi
done

# ---------------------------------------------------------------------------
# Runtime-validate the pre-provisioned buckets before building commands.
# ---------------------------------------------------------------------------
log "Validating pre-provisioned buckets"
gcloud storage ls "gs://$ASSETS_BUCKET/$STARTER_PREFIX" >/dev/null 2>&1 || \
  die "Starter prefix gs://$ASSETS_BUCKET/$STARTER_PREFIX not found. Confirm the lab started fully and the project above is the lab project, then re-run."
echo "Starter found: gs://$ASSETS_BUCKET/$STARTER_PREFIX"
gcloud storage ls "gs://$AGENT_BUCKET" >/dev/null 2>&1 || \
  die "Checkpoint bucket gs://$AGENT_BUCKET not found. Confirm the lab started fully, then re-run."
echo "Checkpoint bucket found: gs://$AGENT_BUCKET"

# ---------------------------------------------------------------------------
# Task 1 (setup part): download starter, uv sync, write .env
# ---------------------------------------------------------------------------
log "Task 1 setup: starter code and environment"
if [[ -d "$WORKDIR/agents" ]]; then
  echo "Starter tree already present at $WORKDIR - reusing (resume)."
else
  cd "$HOME"
  gcloud storage cp -r "gs://$ASSETS_BUCKET/$STARTER_PREFIX" .
fi
cd "$WORKDIR"
for d in agents/researcher agents/judge agents/content_builder agents/orchestrator app; do
  [[ -d "$d" ]] || die "Expected starter directory $WORKDIR/$d is missing. Listing:"$'\n'"$(ls -la)"
done
echo "Working directory: $WORKDIR"
uv sync
cat > .env <<EOF
export GOOGLE_CLOUD_PROJECT="$PROJECT_ID"
export GOOGLE_CLOUD_LOCATION="global"
export GOOGLE_GENAI_USE_VERTEXAI=true
export REGION=$REGION
export MODEL=$MODEL
EOF
# shellcheck disable=SC1091
source .env
echo ".env written and sourced (GOOGLE_CLOUD_PROJECT=$GOOGLE_CLOUD_PROJECT, LOCATION=$GOOGLE_CLOUD_LOCATION, REGION=$REGION, MODEL=$MODEL)"

# ---------------------------------------------------------------------------
# Code patcher: applies each task's edit, verifies, prints what changed.
# Idempotent; stops with a file snippet if an expected pattern is absent.
# ---------------------------------------------------------------------------
patch_py() { python3 - "$@" <<'PYEOF'
import re, sys
from pathlib import Path

def read(p):
    p = Path(p)
    if not p.exists():
        print(f"PATCH-FAIL: {p} does not exist"); sys.exit(1)
    return p, p.read_text()

def fail(msg, p=None, text=None):
    print(f"PATCH-FAIL: {msg}")
    if p is not None and text is not None:
        print(f"--- first 40 lines of {p} ---")
        print("\n".join(text.splitlines()[:40]))
    sys.exit(1)

def sub_required(p, text, pattern, repl, label, count=1, flags=0):
    new, n = re.subn(pattern, repl, text, count=count, flags=flags)
    if n == 0:
        fail(f"{label}: pattern not found in {p}: {pattern}", p, text)
    print(f"patched {p}: {label} ({n} replacement)")
    return new

mode = sys.argv[1]

if mode == "researcher-skill":
    p, t = read("agents/researcher/skills/SKILL.md")
    rules = ("Do not try to invoke any skills or tools directly. "
             "Do not output raw function calls or JSON payloads. "
             "Do not call any function named 'skills_search'. "
             "Provide your research findings directly as a plain text summary.")
    if "skills_search" in t and "plain text summary" in t:
        print(f"already patched: {p}")
    else:
        p.write_text(t.rstrip() + "\n\n" + rules + "\n")
        print(f"patched {p}: appended researcher skill rules")

elif mode == "tools-toolset":
    path, toolset = sys.argv[2], sys.argv[3]
    p, t = read(path)
    if toolset in t and "tools=[None]" not in t.replace(" ", ""):
        print(f"already patched: {p}")
    else:
        t = sub_required(p, t, r"tools\s*=\s*\[\s*None\s*\]", f"tools=[{toolset}]", f"tools None -> {toolset}")
        p.write_text(t)

elif mode == "judge":
    p, t = read("agents/judge/agent.py")
    m = re.search(r"class\s+JudgeFeedback\s*\(\s*BaseModel\s*\)\s*:(.*?)(?=\nclass\s|\n[A-Za-z_].*=|\Z)", t, re.S)
    if not m:
        fail("JudgeFeedback(BaseModel) class not found (lab says it is pre-defined)", p, t)
    body = m.group(1)
    for field in ("status", "feedback"):
        if not re.search(rf"^\s*{field}\s*[:=]", body, re.M):
            fail(f"JudgeFeedback is missing the '{field}' field", p, t)
    print("verified: JudgeFeedback(BaseModel) declares status and feedback")
    if "output_schema=JudgeFeedback" in t.replace(" ", ""):
        print(f"already patched: {p} (output_schema)")
    else:
        t = sub_required(p, t, r"output_schema\s*=\s*None", "output_schema=JudgeFeedback", "output_schema None -> JudgeFeedback")
    for param in ("disallow_transfer_to_parent", "disallow_transfer_to_peers"):
        if re.search(rf"{param}\s*=\s*True", t):
            print(f"already patched: {p} ({param}=True)")
        else:
            t = sub_required(p, t, rf"{param}\s*=\s*(False|None)", f"{param}=True", f"{param} -> True")
    p.write_text(t)

elif mode == "check-format":
    p, t = read("agents/content_builder/skills/scripts/check_format.py")
    # Discover the checker function name/signature from the starter file.
    m = re.search(r"def\s+(\w+)\s*\(([^)]*)\)\s*:", t)
    if not m:
        fail("no function definition found in check_format.py", p, t)
    fname, params = m.group(1), m.group(2)
    first_param = params.split(",")[0].split("=")[0].split(":")[0].strip() or "text"
    # Discover the two required headings: prefer heading literals quoted in
    # the starter script or SKILL.md; fall back to H1+H2 markdown structure.
    skill = Path("agents/content_builder/skills/SKILL.md")
    skill_text = skill.read_text() if skill.exists() else ""
    literals = []
    for src in (t, skill_text):
        for h in re.findall(r"['\"`](#{1,6}\s+[^'\"`\n]{2,80})['\"`]", src):
            h = h.strip()
            if h not in literals:
                literals.append(h)
    if len(literals) >= 2:
        required = literals[:2]
        check_expr = " and ".join(f"{h!r} in {first_param}" for h in required)
        detail = f"required headings detected from starter files: {required}"
    else:
        check_expr = (f"bool(re.search(r'^#\\s+\\S', {first_param}, re.M)) "
                      f"and bool(re.search(r'^##\\s+\\S', {first_param}, re.M))")
        detail = "no heading literals found; falling back to H1 + H2 markdown heading check"
    print(f"check_format: {detail}")
    new = (
        '"""Format validation for generated course modules (GSP541 Task 3)."""\n'
        "import re\n\n\n"
        f"def {fname}({params}):\n"
        f'    """Return {{"success": bool, "message": str}} for the module text."""\n'
        f"    success = bool({check_expr})\n"
        "    if success:\n"
        '        message = "Format check passed: both required headings are present."\n'
        "    else:\n"
        '        message = "Format check failed: both required headings must be present in the course module."\n'
        '    return {"success": success, "message": message}\n'
    )
    if t.strip() == new.strip():
        print(f"already patched: {p}")
    else:
        p.write_text(new)
        print(f"patched {p}: {fname}({params}) now returns success/message dict")

elif mode == "content-builder-skill":
    p, t = read("agents/content_builder/skills/SKILL.md")
    line = ("Before finalizing your output, run the `check_format` validation "
            "script tool to verify the formatting of the generated course module, "
            "and fix any issues it reports before presenting the final module.")
    if "check_format" in t:
        print(f"already patched: {p}")
    else:
        p.write_text(t.rstrip() + "\n\n" + line + "\n")
        print(f"patched {p}: appended check_format instruction")

elif mode == "orchestrator":
    p, t = read("agents/orchestrator/agent.py")
    if 'create_save_output_callback("judge_feedback")' in t:
        print(f"already patched: {p} (judge callback)")
    else:
        t = sub_required(p, t, r"after_agent_callback\s*=\s*None",
                         'after_agent_callback=create_save_output_callback("judge_feedback")',
                         "judge after_agent_callback")
    if "EventActions(escalate=True)" in t.replace(" ", ""):
        print(f"already patched: {p} (escalation)")
    else:
        t = sub_required(p, t, r"actions\s*=\s*None", "actions=EventActions(escalate=True)",
                         "EscalationChecker Event actions")
    # Anchor each [None] replacement to its variable name so file order
    # cannot swap the two lists.
    if re.search(r"\[\s*researcher\s*,\s*judge\s*,\s*escalation_checker\s*\]", t):
        print(f"already patched: {p} (research_loop)")
    else:
        t = sub_required(p, t, r"(research_loop\b[^\]]*?)\[\s*None\s*\]",
                         r"\g<1>[researcher, judge, escalation_checker]",
                         "research_loop sub-agents", count=1, flags=re.S)
    if re.search(r"\[\s*research_loop\s*,\s*content_builder\s*\]", t):
        print(f"already patched: {p} (root_agent)")
    else:
        t = sub_required(p, t, r"(root_agent\b[^\]]*?)\[\s*None\s*\]",
                         r"\g<1>[research_loop, content_builder]",
                         "root_agent sub-agents", count=1, flags=re.S)
    p.write_text(t)

elif mode == "run-local":
    p, t = read("run_local.sh")
    subs = [
        ("YOUR_GCLOUD_COMMAND_HERE", "$(gcloud config get-value project)"),
        ("YOUR_REGION_VARIABLE_HERE", "global"),
        ("YOUR_LOCAL_JUDGE_URL", "http://localhost:8002/a2a/agent/.well-known/agent-card.json"),
        ("YOUR_LOCAL_CONTENT_BUILDER_URL", "http://localhost:8003/a2a/agent/.well-known/agent-card.json"),
    ]
    changed = False
    for old, new in subs:
        if old in t:
            t = t.replace(old, new); changed = True
            print(f"patched {p}: {old} -> {new}")
    leftovers = re.findall(r"YOUR_[A-Z_]+", t)
    if leftovers:
        fail(f"unreplaced placeholders remain in run_local.sh: {sorted(set(leftovers))}", p, t)
    for needle in ("localhost:8002/a2a/agent/.well-known/agent-card.json",
                   "localhost:8003/a2a/agent/.well-known/agent-card.json"):
        if needle not in t:
            fail(f"expected endpoint {needle} not present after patching", p, t)
    if changed:
        p.write_text(t)
    else:
        print(f"already patched: {p}")

else:
    print(f"PATCH-FAIL: unknown mode {mode}"); sys.exit(1)
PYEOF
}

upload() { # upload local-path
  echo "Uploading $1 -> gs://$AGENT_BUCKET/$1"
  gcloud storage cp "$1" "gs://$AGENT_BUCKET/$1"
}

# ---------------------------------------------------------------------------
# Task 1: researcher agent (skill rules + researcher_toolset)
# ---------------------------------------------------------------------------
log "Task 1: Define a tool-using agent using ADK (researcher)"
patch_py researcher-skill
patch_py tools-toolset agents/researcher/agent.py researcher_toolset
python3 -m py_compile agents/researcher/agent.py && echo "py_compile OK: agents/researcher/agent.py"
upload agents/researcher/skills/SKILL.md
upload agents/researcher/agent.py
echo "Task 1 checkpoint files uploaded. (Check my progress: Define a tool-using agent using ADK)"

# ---------------------------------------------------------------------------
# Task 2: judge structured output (JudgeFeedback schema)
# ---------------------------------------------------------------------------
log "Task 2: Implement structured output validation (judge)"
patch_py judge
python3 -m py_compile agents/judge/agent.py && echo "py_compile OK: agents/judge/agent.py"
upload agents/judge/agent.py
echo "Task 2 checkpoint file uploaded. (Check my progress: Implement structured output validation)"

# ---------------------------------------------------------------------------
# Task 3: content builder (check_format script + skill + toolset)
# ---------------------------------------------------------------------------
log "Task 3: Define the Content Builder agent"
patch_py check-format
patch_py content-builder-skill
patch_py tools-toolset agents/content_builder/agent.py content_builder_toolset
python3 -m py_compile agents/content_builder/agent.py agents/content_builder/skills/scripts/check_format.py && echo "py_compile OK: content_builder files"
upload agents/content_builder/skills/scripts/check_format.py
upload agents/content_builder/skills/SKILL.md
upload agents/content_builder/agent.py
echo "Task 3 checkpoint files uploaded. (Check my progress: Define the Content Builder agent)"

# ---------------------------------------------------------------------------
# Task 4: orchestrator remote connections + loop/sequential workflow
# ---------------------------------------------------------------------------
log "Task 4: Configure remote connections and workflow (orchestrator)"
patch_py orchestrator
python3 -m py_compile agents/orchestrator/agent.py && echo "py_compile OK: agents/orchestrator/agent.py"
upload agents/orchestrator/agent.py
echo "Task 4 checkpoint file uploaded. (Check my progress: Configure remote connections and workflow)"

# ---------------------------------------------------------------------------
# Task 5: local test (patch run_local.sh, upload, run, manual Web Preview)
# ---------------------------------------------------------------------------
log "Task 5: Test the system locally"
patch_py run-local
chmod +x run_local.sh
upload run_local.sh
echo "Task 5 checkpoint file uploaded. (Check my progress: Test the system locally)"

poll_local() { # poll_local URL LABEL TIMEOUT
  local url="$1" label="$2" timeout="$3" waited=0 code="000"
  while (( waited < timeout )); do
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$url" || echo 000)"
    if [[ "$code" == "200" ]]; then echo "Local OK: $label ($url -> 200)"; return 0; fi
    sleep 5; waited=$((waited + 5))
  done
  echo "Local poll timed out: $label ($url last HTTP $code after ${timeout}s)"
  return 1
}

LOCAL_LOG="$WORKDIR/run_local.log"
if curl -s -o /dev/null --max-time 3 "http://localhost:8002/a2a/agent/.well-known/agent-card.json"; then
  echo "Local agents already responding on port 8002 - reusing running simulation (resume)."
  LOCAL_PID=""
else
  echo "Starting local simulation: ./run_local.sh (log: $LOCAL_LOG)"
  nohup ./run_local.sh >"$LOCAL_LOG" 2>&1 &
  LOCAL_PID=$!
  echo "run_local.sh PID: $LOCAL_PID"
fi

local_ok=1
poll_local "http://localhost:8002/a2a/agent/.well-known/agent-card.json" "Judge agent card (8002)" 240 || local_ok=0
poll_local "http://localhost:8003/a2a/agent/.well-known/agent-card.json" "Content Builder agent card (8003)" 120 || local_ok=0
poll_local "http://localhost:8001/a2a/agent/.well-known/agent-card.json" "Researcher agent card (8001)" 120 || \
  echo "NOTE: Researcher card on 8001 did not return 200; the lab only pins the 8002/8003 card URLs, so this alone is not fatal - check $LOCAL_LOG."
poll_local "http://localhost:8080/" "Local frontend (8080)" 180 || local_ok=0
if [[ $local_ok -ne 1 ]]; then
  echo "--- last 40 lines of $LOCAL_LOG ---"; tail -40 "$LOCAL_LOG" || true
  die "Local simulation did not become ready. Read the log above, fix the cause, then re-run this script (it resumes)."
fi

echo
echo "MANUAL STEP (the script's only pause):"
echo " 1. In Cloud Shell, click Web Preview -> Preview on port 8080."
echo " 2. Enter a topic, e.g. 'Create a course about the history of coffee.', and submit."
echo " 3. Watch this terminal's log ($LOCAL_LOG): orchestrator -> researcher -> judge loop -> content builder."
read -r -p "Press Enter after the local test produced a course module (or Ctrl+C to stop here): " _

if [[ -n "${LOCAL_PID:-}" ]]; then
  echo "Stopping local simulation (PID $LOCAL_PID and its uvicorn children)..."
  kill "$LOCAL_PID" 2>/dev/null || true
  pkill -f "uvicorn" 2>/dev/null || true
  sleep 2
fi

# ---------------------------------------------------------------------------
# Task 6: deploy 5 Cloud Run services (resume-safe per service)
# Readiness: Ready condition + poll the real A2A agent-card route for the
# four agents and GET / for the frontend (the lab opens the frontend URL
# in a browser). 401/403 = IAM block; app 404 + Ready = serving.
# ---------------------------------------------------------------------------
log "Task 6: Deploy the microservices to Cloud Run"

svc_json() { # svc_json SERVICE -> describe JSON (CLI, REST fallback)
  local svc="$1"
  if [[ "$RUN_CLI" == "gcloud" ]]; then
    gcloud run services describe "$svc" --project "$PROJECT_ID" --region "$REGION" --format=json 2>/dev/null
  else
    local token; token="$(gcloud auth print-access-token)"
    curl -s -H "Authorization: Bearer $token" \
      "https://run.googleapis.com/v2/projects/$PROJECT_ID/locations/$REGION/services/$svc"
  fi
}

svc_ready() { # svc_ready SERVICE -> yes|no
  local json; json="$(svc_json "$1" || true)"
  [[ -n "$json" ]] || { echo no; return; }
  python3 - "$json" <<'PYEOF'
import json, sys
try:
    d = json.loads(sys.argv[1])
except Exception:
    print("no"); sys.exit()
conds = []
st = d.get("status", {})
conds += st.get("conditions", [])
conds += d.get("conditions", [])
term = d.get("terminalCondition") or st.get("terminalCondition") or {}
if term: conds.append(term)
ready = any(c.get("type") == "Ready" and str(c.get("status", "")).lower() in ("true", "condition_succeeded") for c in conds)
if not conds and (st.get("url") or d.get("uri")):
    ready = True
print("yes" if ready else "no")
PYEOF
}

svc_url() {
  local json; json="$(svc_json "$1" || true)"
  python3 - "$json" <<'PYEOF'
import json, sys
try:
    d = json.loads(sys.argv[1])
except Exception:
    print(""); sys.exit()
print(d.get("status", {}).get("url") or d.get("uri") or "")
PYEOF
}

svc_env_has() { # svc_env_has SERVICE KEY VALUE
  local json; json="$(svc_json "$1" || true)"
  python3 - "$json" "$2" "$3" <<'PYEOF'
import json, sys
try:
    d = json.loads(sys.argv[1])
except Exception:
    print("no"); sys.exit()
key, want = sys.argv[2], sys.argv[3]
envs = []
def walk(x):
    if isinstance(x, dict):
        if x.get("name") == key and "value" in x:
            envs.append(str(x["value"]))
        for v in x.values(): walk(v)
    elif isinstance(x, list):
        for v in x: walk(v)
walk(d)
print("yes" if want in envs else "no")
PYEOF
}

svc_exists() {
  local list
  list="$(gcloud run services list --project "$PROJECT_ID" --region "$REGION" --format='value(metadata.name)' 2>/dev/null || true)"
  grep -qx "$1" <<<"$list"
}

diagnostics() { # diagnostics SERVICE URL LAST_CODE BODY_FILE
  local svc="$1" url="$2" code="$3" body="$4"
  echo "--- diagnostics for $svc ---"
  echo "URL: $url  last HTTP: $code"
  echo "Conditions:"; svc_json "$svc" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(json.dumps(d.get("status",{}).get("conditions", d.get("conditions",[])), indent=1))' 2>/dev/null || echo "(unavailable)"
  echo "IAM policy:"; gcloud run services get-iam-policy "$svc" --project "$PROJECT_ID" --region "$REGION" 2>/dev/null | head -20 || echo "(unavailable)"
  echo "Last response body (first 500 chars):"; head -c 500 "$body" 2>/dev/null; echo
  echo "Last 20 log lines:"
  gcloud logging read "resource.type=cloud_run_revision AND resource.labels.service_name=$svc" \
    --project "$PROJECT_ID" --limit 20 --order=desc --format='value(textPayload)' 2>/dev/null | head -20 || echo "(logs unavailable)"
  echo "--- end diagnostics ---"
}

wait_service() { # wait_service SERVICE ROUTE_PATH TIMEOUT
  local svc="$1" path="$2" timeout="$3" waited=0
  local body; body="$(mktemp)"
  local url="" code="000" ready="no" verdict="fail"
  while (( waited < timeout )); do
    url="$(svc_url "$svc")"
    ready="$(svc_ready "$svc")"
    if [[ -n "$url" ]]; then
      code="$(curl -s -o "$body" -w '%{http_code}' --max-time 10 "${url}${path}" || echo 000)"
      verdict="$(classify_response "$code" "$ready")"
      echo "poll $svc ${path}: HTTP $code, Ready=$ready -> $verdict (${waited}s/${timeout}s)"
      if [[ "$verdict" == "pass" ]]; then rm -f "$body"; echo "Ready: $svc at $url"; return 0; fi
    else
      echo "poll $svc: no URL yet (${waited}s/${timeout}s)"
    fi
    sleep 10; waited=$((waited + 10))
  done
  diagnostics "$svc" "$url" "$code" "$body"
  rm -f "$body"
  die "$svc did not become ready within ${timeout}s (last HTTP $code, Ready=$ready). See diagnostics above; fix the cause and re-run (resume-safe)."
}

deploy_service() { # deploy_service SERVICE SOURCE_DIR ENV_VARS_CSV ROUTE_PATH
  local svc="$1" src="$2" envs="$3" path="$4"
  if svc_exists "$svc" && [[ "$(svc_ready "$svc")" == "yes" ]]; then
    # Verify expected env config before skipping (resume-safety).
    local ok=1 pair k v
    IFS=',' read -ra pairs <<<"$envs"
    for pair in "${pairs[@]}"; do
      k="${pair%%=*}"; v="${pair#*=}"
      if [[ "$(svc_env_has "$svc" "$k" "$v")" != "yes" ]]; then ok=0; echo "env drift on $svc: $k != $v"; fi
    done
    if [[ $ok -eq 1 ]]; then
      echo "Resume: $svc already deployed, Ready, env config matches - skipping deploy."
      wait_service "$svc" "$path" 120
      return 0
    fi
    echo "Resume: $svc exists but env config differs - redeploying."
  fi
  echo "Deploying $svc from $src ..."
  gcloud run deploy "$svc" \
    --source "$src" \
    --project "$PROJECT_ID" \
    --region "$REGION" \
    --allow-unauthenticated \
    --memory 512Mi \
    --set-env-vars "$envs" \
    --quiet
  wait_service "$svc" "$path" 600
}

BASE_ENVS="GOOGLE_CLOUD_PROJECT=$PROJECT_ID,GOOGLE_CLOUD_LOCATION=$GOOGLE_CLOUD_LOCATION,GOOGLE_GENAI_USE_VERTEXAI=true,MODEL=$MODEL"
CARD_PATH="/a2a/agent/.well-known/agent-card.json"

deploy_service researcher      agents/researcher/      "$BASE_ENVS" "$CARD_PATH"
deploy_service judge           agents/judge/           "$BASE_ENVS" "$CARD_PATH"
deploy_service content-builder agents/content_builder/ "$BASE_ENVS" "$CARD_PATH"

RESEARCHER_URL="$(svc_url researcher)"
JUDGE_URL="$(svc_url judge)"
CONTENT_BUILDER_URL="$(svc_url content-builder)"
echo "Researcher URL:      $RESEARCHER_URL"
echo "Judge URL:           $JUDGE_URL"
echo "Content Builder URL: $CONTENT_BUILDER_URL"
[[ -n "$RESEARCHER_URL" && -n "$JUDGE_URL" && -n "$CONTENT_BUILDER_URL" ]] || die "Could not capture specialist service URLs."

ORCH_ENVS="RESEARCHER_AGENT_CARD_URL=$RESEARCHER_URL$CARD_PATH,JUDGE_AGENT_CARD_URL=$JUDGE_URL$CARD_PATH,CONTENT_BUILDER_AGENT_CARD_URL=$CONTENT_BUILDER_URL$CARD_PATH,$BASE_ENVS"
deploy_service orchestrator agents/orchestrator/ "$ORCH_ENVS" "$CARD_PATH"

ORCHESTRATOR_URL="$(svc_url orchestrator)"
echo "Orchestrator URL: $ORCHESTRATOR_URL"
[[ -n "$ORCHESTRATOR_URL" ]] || die "Could not capture orchestrator URL."

deploy_service course-creator app "AGENT_SERVER_URL=$ORCHESTRATOR_URL,GOOGLE_CLOUD_PROJECT=$PROJECT_ID" "/"

FRONTEND_URL="$(svc_url course-creator)"

log "All services deployed"
echo "researcher:      $RESEARCHER_URL"
echo "judge:           $JUDGE_URL"
echo "content-builder: $CONTENT_BUILDER_URL"
echo "orchestrator:    $ORCHESTRATOR_URL"
echo "course-creator:  $FRONTEND_URL"
echo
echo "Final manual verification (Task 6): open the course-creator URL above,"
echo "enter a topic (e.g. 'The history of cloud computing'), click Start Building,"
echo "and confirm a course module is generated. Orchestrator logs:"
echo "  gcloud logging read \"resource.type=cloud_run_revision AND resource.labels.service_name=orchestrator\" --project=$PROJECT_ID --limit 100 --order=asc --format=\"value(textPayload)\""
echo
echo "Now click Check my progress for all six checkpoints:"
echo " 1. Define a tool-using agent using ADK"
echo " 2. Implement structured output validation"
echo " 3. Define the Content Builder agent"
echo " 4. Configure remote connections and workflow"
echo " 5. Test the system locally"
echo " 6. Deploy the microservices to Cloud Run"
echo
echo "GSP541 $MARKER done."
