#!/usr/bin/env bash
# GSP541 - Use Agent Skills with Multi-Agent Systems: Challenge Lab
# fix6-2026-12-16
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

MARKER="fix6-2026-12-16"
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
# === MOCK-EXTRACT-BEGIN ===
classify_response() {
  local code="$1" ready="$2"
  case "$code" in
    200) echo pass ;;
    404) [[ "$ready" == "yes" ]] && echo pass || echo fail ;;
    401|403) echo fail ;;
    *) echo fail ;;
  esac
}

# curl -w prints 000 AND exits nonzero on transport failure; a naive
# "$(curl ... || echo 000)" then yields a two-line code. Normalize here.
normalize_http_code() {
  local c="${1:-}"
  c="$(printf '%s' "$c" | tr -d '[:space:]')"
  if [[ "$c" =~ ^[0-9]{3}$ ]]; then printf '%s' "$c"; else printf '000'; fi
}

# Parse a Cloud Run service JSON (v1 gcloud shape or v2 REST shape) from
# stdin; print "url|ready(yes|no|failed)|detail" (pipe-delimited so an
# empty url field cannot shift columns the way IFS whitespace would).
# v2: terminalCondition.state CONDITION_SUCCEEDED/FAILED decides; the
#     conditions[] entries carry `state`, not `status`; `uri` alone is
#     transient during reconciliation and never implies Ready.
# v1: status.conditions[] Ready status True decides; False keeps polling
#     (pending and failed are indistinguishable without a terminal state).
parse_svc_json() {
  python3 -c '
import json, sys
raw = sys.stdin.read()
try:
    d = json.loads(raw)
except Exception:
    print("|no|unparseable describe JSON"); sys.exit()
def norm(s):
    return str(s or "").strip().upper()
url = (d.get("status", {}).get("url") or d.get("uri") or "").rstrip("/")
ready = "no"; detail = ""
term = d.get("terminalCondition") or d.get("status", {}).get("terminalCondition") or {}
tstate = norm(term.get("state") or term.get("status"))
if tstate == "CONDITION_SUCCEEDED":
    ready = "yes"; detail = "terminalCondition CONDITION_SUCCEEDED"
elif tstate == "CONDITION_FAILED":
    ready = "failed"; detail = "terminalCondition CONDITION_FAILED: " + str(term.get("message", ""))
else:
    conds = []
    conds += d.get("status", {}).get("conditions", []) or []
    conds += d.get("conditions", []) or []
    for c in conds:
        if norm(c.get("type")) == "READY":
            st = norm(c.get("state") or c.get("status"))
            if st in ("CONDITION_SUCCEEDED", "TRUE"):
                ready = "yes"; detail = "Ready condition succeeded"
            else:
                detail = "Ready condition " + (st or "unknown") + " " + str(c.get("reason", "")) + " " + str(c.get("message", ""))
            break
print(url + "|" + ready + "|" + detail.strip())
'
}

# Validate an A2A agent card body file. Verdict on stdout:
# ok | bad-json | missing-fields | localhost ; detail on stderr.
# Endpoint comes from `url` (A2A <=0.3) or supportedInterfaces[0].url
# (A2A 1.0). A localhost endpoint is fine locally, fatal on Cloud Run.
validate_card() { # validate_card BODYFILE remote|local
  python3 - "$1" "$2" <<'PYEOF'
import json, sys
from urllib.parse import urlparse
path, mode = sys.argv[1], sys.argv[2]
try:
    with open(path) as f:
        d = json.load(f)
except Exception as e:
    print(f"card detail: JSON parse failed: {e}", file=sys.stderr); print("bad-json"); sys.exit()
if not isinstance(d, dict):
    print("card detail: top level is not a JSON object", file=sys.stderr); print("bad-json"); sys.exit()
name = d.get("name")
endpoint = d.get("url")
if not endpoint:
    for key in ("supportedInterfaces", "additionalInterfaces"):
        v = d.get(key)
        if isinstance(v, list) and v and isinstance(v[0], dict) and v[0].get("url"):
            endpoint = v[0]["url"]; break
print(f"card detail: name={name!r} endpoint={endpoint!r}", file=sys.stderr)
if not name or not endpoint:
    print("missing-fields"); sys.exit()
host = (urlparse(str(endpoint)).hostname or "").lower()
if mode == "remote" and host in ("localhost", "127.0.0.1", "::1"):
    print("localhost"); sys.exit()
print("ok")
PYEOF
}

# Prompt into a named variable in the CURRENT shell; die clearly on EOF
# instead of dying silently via set -e or looping on closed stdin.
prompt_required() { # prompt_required VARNAME PROMPT
  local __var="$1" __prompt="$2" __val=""
  read -r -p "$__prompt" __val || die "stdin EOF while waiting for $__var. Re-run in an interactive Cloud Shell terminal, or export $__var before running."
  printf -v "$__var" '%s' "$__val"
}

# --- Cloud Run service layer -------------------------------------------
# Globals are initialized before first use and set by plain calls only
# (never inside $(...), which would lose them in a subshell).
SVC_JSON=""; SVC_URL=""; SVC_READY="no"; SVC_DETAIL=""
SVC_ERR_STATE="$(mktemp)"

svc_json() { # svc_json SERVICE -> describe JSON on stdout; stderr printed once per change
  local svc="$1" errf out rc=0
  errf="$(mktemp)"
  if [[ "${RUN_CLI:-gcloud}" == "gcloud" ]]; then
    out="$(gcloud run services describe "$svc" --project "$PROJECT_ID" --region "$REGION" --format=json 2>"$errf")" || rc=$?
  else
    local token bodyf code
    token="$(gcloud auth print-access-token 2>"$errf")" || rc=$?
    bodyf="$(mktemp)"
    code="$(curl -s -o "$bodyf" -w '%{http_code}' -H "Authorization: Bearer $token" "https://run.googleapis.com/v2/projects/$PROJECT_ID/locations/$REGION/services/$svc")" || code="000"
    code="$(normalize_http_code "$code")"
    out="$(cat "$bodyf")"; rm -f "$bodyf"
    if [[ "$code" != 2* ]]; then
      printf 'Cloud Run REST describe %s -> HTTP %s: %s\n' "$svc" "$code" "$(printf '%s' "$out" | head -c 300)" >"$errf"
      rc=1; out=""
    fi
  fi
  if [[ $rc -ne 0 ]]; then
    if [[ -s "$errf" ]] && ! cmp -s "$errf" "$SVC_ERR_STATE"; then
      echo "describe $svc stderr:" >&2; cat "$errf" >&2; cp "$errf" "$SVC_ERR_STATE"
    fi
    rm -f "$errf"; return $rc
  fi
  rm -f "$errf"; printf '%s' "$out"
}

fetch_svc() { # fetch_svc SERVICE -> sets SVC_JSON/SVC_URL/SVC_READY/SVC_DETAIL (plain call only)
  SVC_JSON=""; SVC_URL=""; SVC_READY="no"; SVC_DETAIL=""
  SVC_JSON="$(svc_json "$1" || true)"
  [[ -n "$SVC_JSON" ]] || return 1
  local parsed
  parsed="$(printf '%s' "$SVC_JSON" | parse_svc_json)"
  IFS='|' read -r SVC_URL SVC_READY SVC_DETAIL <<<"$parsed"
  SVC_URL="${SVC_URL:-}"; SVC_READY="${SVC_READY:-no}"; SVC_DETAIL="${SVC_DETAIL:-}"
  return 0
}

svc_url() { fetch_svc "$1" || true; printf '%s' "$SVC_URL"; }
svc_ready() { fetch_svc "$1" || true; printf '%s' "$SVC_READY"; }

svc_env_has() { # svc_env_has SERVICE KEY VALUE -> yes|no
  fetch_svc "$1" || { printf 'no'; return; }
  SVC_JSON_ENV="$SVC_JSON" python3 - "$2" "$3" <<'PYEOF'
import json, os, sys
try:
    d = json.loads(os.environ.get("SVC_JSON_ENV", ""))
except Exception:
    print("no"); sys.exit()
key, want = sys.argv[1], sys.argv[2]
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

verify_envs() { # verify_envs SERVICE ENVS_CSV -> 0 when every pair reads back
  local svc="$1" envs="$2" ok=1 pair k v
  local -a pairs=()
  IFS=',' read -ra pairs <<<"$envs"
  for pair in "${pairs[@]}"; do
    k="${pair%%=*}"; v="${pair#*=}"
    if [[ "$(svc_env_has "$svc" "$k" "$v")" != "yes" ]]; then ok=0; echo "env drift on $svc: $k != $v"; fi
  done
  [[ $ok -eq 1 ]]
}

svc_exists() { # short name and full resource path both match
  local list errf
  errf="$(mktemp)"
  list="$(gcloud run services list --project "$PROJECT_ID" --region "$REGION" --format='value(metadata.name)' 2>"$errf" || true)"
  if [[ -s "$errf" ]]; then echo "services list stderr:" >&2; cat "$errf" >&2; fi
  rm -f "$errf"
  grep -Eq "(^|/)$1\$" <<<"$list"
}

verify_invoker() { # allUsers run.invoker read-back; grant with --condition=None, flagless fallback
  local svc="$1" tries=0 policy="" errf
  errf="$(mktemp)"
  while (( tries < 6 )); do
    policy="$(gcloud run services get-iam-policy "$svc" --project "$PROJECT_ID" --region "$REGION" --format=json 2>"$errf" || true)"
    if (( tries == 0 )) && [[ -s "$errf" ]]; then echo "get-iam-policy $svc stderr:" >&2; cat "$errf" >&2; fi
    if printf '%s' "$policy" | python3 -c 'import json,sys; d=json.load(sys.stdin); ok=any(b.get("role")=="roles/run.invoker" and "allUsers" in (b.get("members") or []) for b in d.get("bindings",[])); sys.exit(0 if ok else 1)' 2>/dev/null; then
      echo "IAM read-back OK: $svc allows allUsers run.invoker"; rm -f "$errf"; return 0
    fi
    if (( tries == 0 )); then
      echo "IAM read-back: allUsers run.invoker not present on $svc yet - granting (deploy used --allow-unauthenticated; propagation can lag)."
      gcloud run services add-iam-policy-binding "$svc" --project "$PROJECT_ID" --region "$REGION" --member=allUsers --role=roles/run.invoker --condition=None 2>&1 | tail -3 || \
        gcloud run services add-iam-policy-binding "$svc" --project "$PROJECT_ID" --region "$REGION" --member=allUsers --role=roles/run.invoker 2>&1 | tail -3 || true
    fi
    tries=$((tries + 1)); sleep 10
  done
  rm -f "$errf"
  echo "IAM policy for $svc:"; printf '%s\n' "$policy" | head -c 1000; echo
  die "$svc does not allow unauthenticated invocations after grant attempts; the lab agents and frontend call it without identity tokens."
}

diagnostics() { # diagnostics SERVICE URL LAST_CODE BODY_FILE
  local svc="$1" url="$2" code="$3" body="$4"
  echo "--- diagnostics for $svc ---"
  echo "URL: $url  last HTTP: $code"
  fetch_svc "$svc" || true
  echo "Readiness detail: ${SVC_DETAIL:-unavailable}"
  echo "Conditions:"
  printf '%s' "$SVC_JSON" | python3 -c 'import json,sys; d=json.load(sys.stdin); out={"terminalCondition": d.get("terminalCondition"), "conditions": d.get("conditions", d.get("status",{}).get("conditions",[]))}; print(json.dumps(out, indent=1))' 2>/dev/null || echo "(unavailable)"
  echo "IAM policy:"; gcloud run services get-iam-policy "$svc" --project "$PROJECT_ID" --region "$REGION" 2>/dev/null | head -20 || echo "(unavailable)"
  echo "Last response body (first 500 chars):"; head -c 500 "$body" 2>/dev/null; echo
  echo "Last 20 log lines:"
  gcloud logging read "resource.type=cloud_run_revision AND resource.labels.service_name=$svc" \
    --project "$PROJECT_ID" --limit 20 --order=desc --format='value(textPayload)' 2>/dev/null | head -20 || echo "(logs unavailable)"
  echo "--- end diagnostics ---"
}

wait_service() { # wait_service SERVICE ROUTE_PATH TIMEOUT
  local svc="$1" path="$2" timeout="$3" waited=0 empty_streak=0
  local body; body="$(mktemp)"
  local code="000" verdict="fail" card="n/a"
  while (( waited < timeout )); do
    fetch_svc "$svc" || true
    if [[ "$SVC_READY" == "failed" ]]; then
      diagnostics "$svc" "$SVC_URL" "$code" "$body"; rm -f "$body"
      die "$svc reached a terminal failed state ($SVC_DETAIL). See diagnostics above; fix the cause and re-run (resume-safe)."
    fi
    if [[ -n "$SVC_URL" ]]; then
      empty_streak=0
      code="$(curl -s -o "$body" -w '%{http_code}' --max-time 10 "${SVC_URL}${path}")" || code="000"
      code="$(normalize_http_code "$code")"
      verdict="$(classify_response "$code" "$SVC_READY")"
      card="n/a"
      if [[ "$path" == *agent-card.json ]]; then
        if [[ "$code" == "404" ]]; then
          # The card path is lab-stated and real; a 404 here means the A2A
          # mount is missing, so Ready alone must not pass this route.
          verdict="fail"; card="http-404"
        elif [[ "$verdict" == "pass" && "$code" == "200" ]]; then
          card="$(validate_card "$body" remote)"
          if [[ "$card" == "localhost" || "$card" == "missing-fields" ]]; then
            diagnostics "$svc" "$SVC_URL" "$code" "$body"; rm -f "$body"
            die "$svc serves an agent card with verdict '$card' - remote agents cannot call it. See the card detail and diagnostics above; fix the agent card URL configuration and re-run."
          fi
          [[ "$card" == "ok" ]] || verdict="fail"
        fi
      fi
      echo "poll $svc ${path}: HTTP $code, Ready=$SVC_READY, card=$card -> $verdict (${waited}s/${timeout}s)"
      if [[ "$verdict" == "pass" ]]; then rm -f "$body"; echo "Ready: $svc at $SVC_URL"; return 0; fi
    else
      empty_streak=$((empty_streak + 1))
      echo "poll $svc: no URL yet (empty streak $empty_streak, ${waited}s/${timeout}s)"
      if (( empty_streak >= 6 )); then
        diagnostics "$svc" "" "$code" "$body"; rm -f "$body"
        die "$svc has no service URL after 6 consecutive describe attempts. See diagnostics above (describe stderr was printed when it changed)."
      fi
    fi
    sleep 10; waited=$((waited + 10))
  done
  diagnostics "$svc" "$SVC_URL" "$code" "$body"; rm -f "$body"
  die "$svc did not become ready within ${timeout}s (last HTTP $code, Ready=$SVC_READY). See diagnostics above; fix the cause and re-run (resume-safe)."
}

deploy_service() { # deploy_service SERVICE SOURCE_DIR ENV_VARS_CSV ROUTE_PATH
  local svc="$1" src="$2" envs="$3" path="$4"
  if svc_exists "$svc"; then
    fetch_svc "$svc" || true
    if [[ "$SVC_READY" == "yes" ]] && verify_envs "$svc" "$envs"; then
      echo "Resume: $svc already deployed, Ready, env config matches - skipping deploy."
      wait_service "$svc" "$path" 120
      verify_invoker "$svc"
      return 0
    fi
    echo "Resume: $svc exists but is not Ready with matching env config (Ready=$SVC_READY) - redeploying."
  fi
  echo "Deploying $svc from $src ..."
  if ! gcloud run deploy "$svc" \
    --source "$src" \
    --project "$PROJECT_ID" \
    --region "$REGION" \
    --allow-unauthenticated \
    --memory 512Mi \
    --set-env-vars "$envs" \
    --quiet; then
    die "gcloud run deploy failed for $svc (output above). Fix the cause and re-run (resume-safe)."
  fi
  wait_service "$svc" "$path" 600
  verify_envs "$svc" "$envs" || die "Post-deploy env read-back mismatch on $svc (drift lines above)."
  verify_invoker "$svc"
}

poll_local() { # poll_local URL LABEL TIMEOUT [PID]
  local url="$1" label="$2" timeout="$3" pid="${4:-}" waited=0 code="000" verdict=""
  local body; body="$(mktemp)"
  while (( waited < timeout )); do
    code="$(curl -s -o "$body" -w '%{http_code}' --max-time 5 "$url")" || code="000"
    code="$(normalize_http_code "$code")"
    if [[ "$code" == "200" ]]; then
      if [[ "$url" == *agent-card.json ]]; then
        verdict="$(validate_card "$body" local)"
        if [[ "$verdict" == "ok" ]]; then echo "Local OK: $label ($url -> 200, agent card JSON valid)"; rm -f "$body"; return 0; fi
        echo "poll $label: HTTP 200 but agent card verdict=$verdict (${waited}s/${timeout}s)"
      else
        echo "Local OK: $label ($url -> 200)"; rm -f "$body"; return 0
      fi
    else
      echo "poll $label: HTTP $code (${waited}s/${timeout}s)"
    fi
    if [[ -n "$pid" ]] && ! kill -0 "$pid" 2>/dev/null; then
      # run_local.sh may exit after spawning detached uvicorn/streamlit
      # children; only a dead launcher with no children left is fatal.
      if pgrep -f "uvicorn|streamlit" >/dev/null 2>&1; then
        echo "run_local.sh (PID $pid) exited but local agent processes are still running - continuing to poll $label."
        pid=""
      else
        echo "run_local.sh (PID $pid) exited while waiting for $label - see the local log tail printed by the caller."
        rm -f "$body"; return 1
      fi
    fi
    sleep 5; waited=$((waited + 5))
  done
  echo "Local poll timed out: $label ($url last HTTP $code after ${timeout}s)"
  rm -f "$body"; return 1
}

upload() { # upload local-path (cp + size read-back; checkpoints read these files)
  local local_path="$1" remote="gs://$AGENT_BUCKET/$1"
  echo "Uploading $local_path -> $remote"
  gcloud storage cp "$local_path" "$remote"
  local local_size remote_listing remote_size
  local_size="$(wc -c <"$local_path" | tr -d ' ')"
  remote_listing="$(gcloud storage ls -l "$remote" 2>&1)" || { echo "$remote_listing" >&2; die "Upload read-back failed for $remote."; }
  remote_size="$(printf '%s\n' "$remote_listing" | python3 -c 'import sys; rows=[l.split() for l in sys.stdin if l.strip()]; sizes=[r[0] for r in rows if r and r[0].isdigit()]; print(sizes[0] if sizes else "")')"
  [[ "$remote_size" == "$local_size" ]] || die "Upload read-back size mismatch for $remote: local $local_size bytes, remote '${remote_size:-unparseable}'. Listing: $remote_listing"
  echo "Read-back OK: $remote ($remote_size bytes)"
}
# === MOCK-EXTRACT-END ===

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
  p() { # p json expected_ready label
    local got; got="$(printf '%s' "$1" | parse_svc_json | cut -d'|' -f2)"
    if [[ "$got" == "$2" ]]; then echo "PASS: $3 (-> $got)";
    else echo "FAIL: $3 (-> $got, expected $2)"; fail=1; fi
  }
  p '{"status":{"url":"https://x.run.app/","conditions":[{"type":"Ready","status":"True"}]}}' yes "v1 Ready True"
  p '{"uri":"https://x.run.app","terminalCondition":{"type":"Ready","state":"CONDITION_SUCCEEDED"}}' yes "v2 terminal succeeded"
  p '{"uri":"https://x.run.app","terminalCondition":{"type":"Ready","state":"CONDITION_FAILED","message":"boom"}}' failed "v2 terminal failed"
  p '{"uri":"https://x.run.app"}' no "v2 uri alone is not Ready"
  p '' no "empty JSON"
  p 'garbage' no "garbage JSON"
  cf="$(mktemp)"
  printf '{"name":"a","url":"https://x.run.app/a2a"}' >"$cf"
  [[ "$(validate_card "$cf" remote 2>/dev/null)" == "ok" ]] && echo "PASS: card ok" || { echo "FAIL: card ok"; fail=1; }
  printf '{"name":"a","url":"http://localhost:8002/a2a"}' >"$cf"
  [[ "$(validate_card "$cf" remote 2>/dev/null)" == "localhost" ]] && echo "PASS: card localhost rejected remote" || { echo "FAIL: card localhost"; fail=1; }
  printf 'not json' >"$cf"
  [[ "$(validate_card "$cf" remote 2>/dev/null)" == "bad-json" ]] && echo "PASS: card bad-json" || { echo "FAIL: card bad-json"; fail=1; }
  rm -f "$cf"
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
  prompt_required PROJECT_ID "Project ID (auto-detection failed; copy it from the lab panel): "
  [[ -n "$PROJECT_ID" ]] || die "Project ID is required."
  gcloud config set project "$PROJECT_ID" >/dev/null
fi
echo "Project ID: $PROJECT_ID"

if [[ -z "${REGION:-}" ]]; then
  prompt_required REGION "REGION (copy the default region value from your lab panel/task text, e.g. us-central1): "
fi
[[ "${REGION:-}" =~ ^[a-z]+-[a-z]+[0-9]+$ ]] || die "REGION '$REGION' does not look like a Google Cloud region (expected e.g. us-central1). Copy it exactly from the lab panel."
echo "Region: $REGION"

if [[ -z "${MODEL:-}" ]]; then
  prompt_required MODEL "MODEL (copy the Gemini Flash model ID from your lab panel/task text): "
fi
[[ "${MODEL:-}" =~ ^[A-Za-z0-9._-]+$ ]] || die "MODEL '$MODEL' is not a valid model ID (no spaces allowed). Copy it exactly from the lab panel."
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
# Capture help first: grep -q exits on first match, gcloud then dies on SIGPIPE,
# and under pipefail the pipeline reports failure even though --source exists.
# Also strip ANSI color codes: SDK 594 help wraps flag names in ESC[1m...ESC[m,
# so "--source" is followed by ESC, not "=" (verified live 16/12/2026 via od -c).
deploy_help="$(gcloud run deploy --help 2>&1 | sed 's/\x1b\[[0-9;]*m//g' || true)"
if grep -Eq '(^|[[:space:]])--source([=[:space:]]|$)' <<<"$deploy_help" && \
   gcloud run services describe --help >/dev/null 2>&1; then
  echo "Route: gcloud run deploy --source (CLI), describe via CLI"
else
  die "gcloud run deploy --source is unavailable in this gcloud build. Task 6 deploys from source and cannot fall back to REST without a container image; update gcloud (or report this) before continuing."
fi
cli_ok "gcloud storage cp" gcloud storage cp --help || die "gcloud storage cp is unavailable; cannot download starter code or upload checkpoint files."
command -v python3 >/dev/null || die "python3 not found; the code patcher needs it."
command -v curl >/dev/null || die "curl not found; readiness polls need it."
if ! command -v uv >/dev/null; then
  echo "WARNING: uv not found; trying 'pip install uv' (the lab runs 'uv sync')."
  python3 -m pip install --user uv || die "Could not install uv. Install it manually, then re-run this script."
  export PATH="$HOME/.local/bin:$PATH"
  command -v uv >/dev/null || die "uv installed but not on PATH ($HOME/.local/bin). Add it to PATH, then re-run this script."
fi

# ---------------------------------------------------------------------------
# APIs: check first, enable only if missing, warn-and-continue on denial.
# ---------------------------------------------------------------------------
log "Checking APIs (check-first, warn-and-continue)"
for api in run.googleapis.com cloudbuild.googleapis.com artifactregistry.googleapis.com aiplatform.googleapis.com storage.googleapis.com; do
  errf="$(mktemp)"
  state="$(gcloud services list --project "$PROJECT_ID" --enabled --filter="config.name=$api" --format='value(config.name)' 2>"$errf" || true)"
  if [[ -s "$errf" ]]; then echo "services list stderr for $api:"; cat "$errf"; fi
  rm -f "$errf"
  if grep -qx "$api" <<<"$state"; then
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
if ! out="$(gcloud storage ls "gs://$ASSETS_BUCKET/$STARTER_PREFIX" 2>&1)"; then
  echo "$out" >&2
  die "Starter prefix gs://$ASSETS_BUCKET/$STARTER_PREFIX not found (storage stderr above). Confirm the lab started fully and the project above is the lab project, then re-run."
fi
echo "Starter found: gs://$ASSETS_BUCKET/$STARTER_PREFIX"
if ! out="$(gcloud storage ls "gs://$AGENT_BUCKET" 2>&1)"; then
  echo "$out" >&2
  die "Checkpoint bucket gs://$AGENT_BUCKET not found (storage stderr above). Confirm the lab started fully, then re-run."
fi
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
  [[ -d "$d" ]] || die "Expected starter directory $WORKDIR/$d is missing (if a partial download is present, delete $WORKDIR and re-run). Listing:"$'\n'"$(ls -la)"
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
    # Lab Task 1 wording, verbatim (manual 2026-12-08): the checkpoint may
    # match on this text, so it goes in exactly as the lab states it. The
    # skills_search guard from earlier fixes stays as one extra sentence.
    lab_rules = ("Do not try to invoke any skills or tools directly. "
                 "Do not output raw function calls or JSON payloads. "
                 "Always respond to the user with natural language text "
                 "based on the information gathered.")
    guard = "Do not call any function named 'skills_search'."
    if "Always respond to the user with natural language text" in t:
        print(f"already patched: {p}")
    else:
        addition = lab_rules if "skills_search" in t else lab_rules + " " + guard
        p.write_text(t.rstrip() + "\n\n" + addition + "\n")
        print(f"patched {p}: appended lab-exact researcher skill rules")

elif mode == "tools-toolset":
    path, toolset = sys.argv[2], sys.argv[3]
    p, t = read(path)
    # Already-patched means the tools list itself holds the toolset. The
    # toolset name also appears at its definition, so a bare substring
    # check would skip a multiline tools=[None] list (fix6 hardening).
    if re.search(rf"tools\s*=\s*\[\s*{toolset}\s*,?\s*\]", t, re.S):
        print(f"already patched: {p}")
    else:
        t = sub_required(p, t, r"tools\s*=\s*\[\s*None\s*,?\s*\]", f"tools=[{toolset}]", f"tools None -> {toolset}", flags=re.S)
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
    if re.search(r"output_schema\s*=\s*JudgeFeedback", t):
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
    m = re.search(r"def\s+(\w+)\s*\(([^)]*)\)\s*(?:->\s*[^:]+)?:", t)
    if not m:
        fail("no function definition found in check_format.py", p, t)
    # Behavior test first: a file whose checker already returns the right
    # dict for passing and failing samples is done, whatever its source
    # shape (keeps reruns byte-identical instead of rewriting the file).
    try:
        import importlib.util, inspect
        spec = importlib.util.spec_from_file_location("check_format_probe", p)
        mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)
        fn = getattr(mod, m.group(1))
        def call(sample):
            r = fn(sample)
            if inspect.iscoroutine(r):
                import asyncio; r = asyncio.run(r)
            return r
        good = call("# Course Title\n\n## Module One\n\nBody text.\n")
        bad = call("Plain text with no headings at all.\n")
        if (isinstance(good, dict) and good.get("success") is True and isinstance(good.get("message"), str)
                and isinstance(bad, dict) and bad.get("success") is False and isinstance(bad.get("message"), str)):
            print(f"already patched: {p} (behavior test: pass sample True, fail sample False)")
            sys.exit(0)
        print(f"check_format behavior test not satisfied yet (good={good!r}, bad={bad!r}); patching")
    except SystemExit:
        raise
    except Exception as e:
        print(f"check_format behavior probe raised {type(e).__name__}: {e}; patching")
    # Starter already computes has_h1/has_h2 and ends in pass: keep its own
    # heading logic, only replace the TODO/pass tail with the return dict.
    if "has_h1" in t and "has_h2" in t and '"success"' not in t:
        tail = (
            "    if has_h1 and has_h2:\n"
            '        return {"success": True, "message": "Format check passed: both required headings are present."}\n'
            "    missing = []\n"
            "    if not has_h1:\n"
            '        missing.append("H1 heading (# )")\n'
            "    if not has_h2:\n"
            '        missing.append("H2 heading (## )")\n'
            '    return {"success": False, "message": "Format check failed: missing " + ", ".join(missing)}\n'
        )
        t2, n = re.subn(r"(?m)^[ \t]*pass[ \t]*$", tail.rstrip("\n"), t, count=1)
        if n == 1:
            p.write_text(t2)
            print(f"patched {p}: kept starter has_h1/has_h2 logic, return dict added")
            sys.exit(0)
    fname, params = m.group(1), m.group(2)
    def_prefix = "async def" if re.search(rf"async\s+def\s+{fname}\s*\(", t) else "def"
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
        f"{def_prefix} {fname}({params}):\n"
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
    # The starter TODO may already mention check_format by name; only the
    # appended instruction itself counts as patched.
    if "Before finalizing your output, run the" in t:
        print(f"already patched: {p}")
    else:
        p.write_text(t.rstrip() + "\n\n" + line + "\n")
        print(f"patched {p}: appended check_format instruction")

elif mode == "orchestrator":
    p, t = read("agents/orchestrator/agent.py")

    def sub_after(text, anchor_pattern, pattern, repl, label):
        # Replace the first `pattern` at or after the anchor match; fall
        # back to a lone occurrence anywhere; fail with a snippet else.
        am = re.search(anchor_pattern, text, re.S)
        if am:
            m2 = re.search(pattern, text[am.start():], re.S)
            if m2:
                s, e = am.start() + m2.start(), am.start() + m2.end()
                print(f"patched {p}: {label} (anchored)")
                return text[:s] + repl + text[e:]
        hits = list(re.finditer(pattern, text, re.S))
        if len(hits) == 1:
            m2 = hits[0]
            print(f"patched {p}: {label} (single occurrence)")
            return text[:m2.start()] + repl + text[m2.end():]
        fail(f"{label}: anchor/pattern not uniquely found in {p} ({len(hits)} pattern hits)", p, text)

    if 'create_save_output_callback("judge_feedback")' in t:
        print(f"already patched: {p} (judge callback)")
    else:
        # Anchor to the judge RemoteA2aAgent assignment so a researcher or
        # content-builder remote with its own None callback is untouched.
        t = sub_after(t, r"(?m)^\s*\w*judge\w*\s*=\s*RemoteA2aAgent\s*\(",
                      r"after_agent_callback\s*=\s*None",
                      'after_agent_callback=create_save_output_callback("judge_feedback")',
                      "judge after_agent_callback")
    if re.search(r"EventActions\s*\(\s*escalate\s*=\s*True\s*\)", t):
        print(f"already patched: {p} (escalation)")
    else:
        t = sub_after(t, r"class\s+EscalationChecker\b",
                      r"actions\s*=\s*None",
                      "actions=EventActions(escalate=True)",
                      "EscalationChecker Event actions")
    # Anchor each sub_agents [None] to its workflow-agent constructor so
    # variable naming (research_loop vs research_loop_agent) and list
    # formatting (multiline, trailing comma) cannot break the patch.
    if re.search(r"\[\s*researcher\s*,\s*judge\s*,\s*escalation_checker\s*,?\s*\]", t, re.S):
        print(f"already patched: {p} (research_loop)")
    else:
        t = sub_after(t, r"LoopAgent\s*\(",
                      r"sub_agents\s*=\s*\[\s*None\s*,?\s*\]",
                      "sub_agents=[researcher, judge, escalation_checker]",
                      "research_loop sub-agents")
    if re.search(r"\[\s*research_loop\s*,\s*content_builder\s*,?\s*\]", t, re.S):
        print(f"already patched: {p} (root_agent)")
    else:
        t = sub_after(t, r"SequentialAgent\s*\(",
                      r"sub_agents\s*=\s*\[\s*None\s*,?\s*\]",
                      "sub_agents=[research_loop, content_builder]",
                      "root_agent sub-agents")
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
echo "Orchestrator wiring read-back (env names the Task 6 deploy step sets):"
for v in RESEARCHER_AGENT_CARD_URL JUDGE_AGENT_CARD_URL CONTENT_BUILDER_AGENT_CARD_URL; do
  grep -n "$v" agents/orchestrator/agent.py || echo "WARNING: $v is not referenced in agents/orchestrator/agent.py - check how the starter builds remote agent URLs before Task 6."
done
if grep -n "localhost" agents/orchestrator/agent.py; then
  echo "NOTE: localhost references above are acceptable only as local fallbacks that the env vars override on Cloud Run."
fi
echo "Task 4 checkpoint file uploaded. (Check my progress: Configure remote connections and workflow)"

# ---------------------------------------------------------------------------
# Task 5: local test (patch run_local.sh, upload, run, manual Web Preview)
# ---------------------------------------------------------------------------
log "Task 5: Test the system locally"
patch_py run-local
chmod +x run_local.sh
upload run_local.sh
echo "Task 5 checkpoint file uploaded. (Check my progress: Test the system locally)"

LOCAL_LOG="$WORKDIR/run_local.log"
LOCAL_PID=""
TASK6_ALREADY_DEPLOYED=0
if svc_exists course-creator; then
  fetch_svc course-creator || true
  [[ "$SVC_READY" == "yes" ]] && TASK6_ALREADY_DEPLOYED=1
fi
if [[ $TASK6_ALREADY_DEPLOYED -eq 1 ]]; then
  echo "Resume: course-creator is already deployed and Ready - skipping the local simulation retest (the Task 5 checkpoint file was uploaded above)."
else
  already_local=0
  card_body="$(mktemp)"
  code="$(curl -s -o "$card_body" -w '%{http_code}' --max-time 3 "http://localhost:8002/a2a/agent/.well-known/agent-card.json")" || code="000"
  code="$(normalize_http_code "$code")"
  if [[ "$code" == "200" && "$(validate_card "$card_body" local)" == "ok" ]]; then
    already_local=1
  fi
  rm -f "$card_body"
  if [[ $already_local -eq 1 ]]; then
    echo "Local agents already responding on port 8002 with a valid agent card - reusing running simulation (resume)."
  else
    echo "Starting local simulation: ./run_local.sh (log: $LOCAL_LOG)"
    nohup ./run_local.sh >"$LOCAL_LOG" 2>&1 &
    LOCAL_PID=$!
    echo "run_local.sh PID: $LOCAL_PID"
  fi

  local_ok=1
  poll_local "http://localhost:8002/a2a/agent/.well-known/agent-card.json" "Judge agent card (8002)" 240 "$LOCAL_PID" || local_ok=0
  poll_local "http://localhost:8003/a2a/agent/.well-known/agent-card.json" "Content Builder agent card (8003)" 120 "$LOCAL_PID" || local_ok=0
  poll_local "http://localhost:8001/a2a/agent/.well-known/agent-card.json" "Researcher agent card (8001)" 120 "$LOCAL_PID" || \
    echo "NOTE: Researcher card on 8001 did not return 200 with a valid card; the lab only pins the 8002/8003 card URLs, so this alone is not fatal - check $LOCAL_LOG."
  poll_local "http://localhost:8080/" "Local frontend (8080)" 180 "$LOCAL_PID" || local_ok=0
  if [[ $local_ok -ne 1 ]]; then
    echo "--- last 40 lines of $LOCAL_LOG ---"; tail -40 "$LOCAL_LOG" || true
    die "Local simulation did not become ready. Read the log above, fix the cause, then re-run this script (it resumes)."
  fi

  echo
  echo "MANUAL STEP (the script's only pause):"
  echo " 1. In Cloud Shell, click Web Preview -> Preview on port 8080."
  echo " 2. Enter a topic, e.g. 'Create a course about the history of coffee.', and submit."
  echo " 3. Watch this terminal's log ($LOCAL_LOG): orchestrator -> researcher -> judge loop -> content builder."
  read -r -p "Press Enter after the local test produced a course module (or Ctrl+C to stop here): " _ || die "stdin EOF at the Task 5 manual pause. Re-run in an interactive Cloud Shell terminal; the script resumes."

  if [[ -n "${LOCAL_PID:-}" ]]; then
    echo "Stopping local simulation (PID $LOCAL_PID and its uvicorn children)..."
    kill "$LOCAL_PID" 2>/dev/null || true
    pkill -f "uvicorn" 2>/dev/null || true
    sleep 2
  fi
fi

# ---------------------------------------------------------------------------
# Task 6: deploy 5 Cloud Run services (resume-safe per service)
# Readiness: Ready condition + poll the real A2A agent-card route for the
# four agents and GET / for the frontend (the lab opens the frontend URL
# in a browser). 401/403 = IAM block; app 404 + Ready = serving.
# ---------------------------------------------------------------------------
log "Task 6: Deploy the microservices to Cloud Run"

BASE_ENVS="GOOGLE_CLOUD_PROJECT=$PROJECT_ID,GOOGLE_CLOUD_LOCATION=$GOOGLE_CLOUD_LOCATION,GOOGLE_GENAI_USE_VERTEXAI=true,MODEL=$MODEL"
CARD_PATH="/a2a/agent/.well-known/agent-card.json"

deploy_service researcher      agents/researcher/      "$BASE_ENVS" "$CARD_PATH"
deploy_service judge           agents/judge/           "$BASE_ENVS" "$CARD_PATH"
deploy_service content-builder agents/content_builder/ "$BASE_ENVS" "$CARD_PATH"

fetch_svc researcher || true; RESEARCHER_URL="$SVC_URL"
fetch_svc judge || true; JUDGE_URL="$SVC_URL"
fetch_svc content-builder || true; CONTENT_BUILDER_URL="$SVC_URL"
echo "Researcher URL:      $RESEARCHER_URL"
echo "Judge URL:           $JUDGE_URL"
echo "Content Builder URL: $CONTENT_BUILDER_URL"
[[ -n "$RESEARCHER_URL" && -n "$JUDGE_URL" && -n "$CONTENT_BUILDER_URL" ]] || die "Could not capture specialist service URLs."

ORCH_ENVS="RESEARCHER_AGENT_CARD_URL=$RESEARCHER_URL$CARD_PATH,JUDGE_AGENT_CARD_URL=$JUDGE_URL$CARD_PATH,CONTENT_BUILDER_AGENT_CARD_URL=$CONTENT_BUILDER_URL$CARD_PATH,$BASE_ENVS"
deploy_service orchestrator agents/orchestrator/ "$ORCH_ENVS" "$CARD_PATH"

fetch_svc orchestrator || true; ORCHESTRATOR_URL="$SVC_URL"
echo "Orchestrator URL: $ORCHESTRATOR_URL"
[[ -n "$ORCHESTRATOR_URL" ]] || die "Could not capture orchestrator URL."

echo "Frontend wiring read-back (env name the deploy step sets):"
grep -rn "AGENT_SERVER_URL" app || echo "WARNING: AGENT_SERVER_URL is not referenced under app/ - check how the starter frontend locates the orchestrator before relying on the deploy."
deploy_service course-creator app "AGENT_SERVER_URL=$ORCHESTRATOR_URL,GOOGLE_CLOUD_PROJECT=$PROJECT_ID" "/"

fetch_svc course-creator || true; FRONTEND_URL="$SVC_URL"
[[ -n "$FRONTEND_URL" ]] || die "Could not capture the course-creator frontend URL."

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
