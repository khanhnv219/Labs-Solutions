#!/bin/bash
# GSP330 Implement DevOps Workflows in Google Cloud: Challenge Lab - Part 1 (Tasks 1-3)
# VERSION: fix6-2026-12-19
# Aligned with focuses/13287 (Manual Last Updated November 20, 2026): dedicated Gitea
# git-server VM (no GitHub account), manual Cloud Build triggers created via CLI.
# fix3 audit patch: JSON verdicts + enforced read-backs, ALREADY_EXISTS resume,
# stderr-honest polls, placeholder gate, Gitea API read-back, git SHA gates.
# fix5 sweep (2026-12-18 live classes): list-wrapped describe JSON normalised in
# every verdict, parse failures strike/die with tail (never a destructive
# repair), trigger scope/flag variants fall back (global create, delete-recreate),
# autoscaling repair carries --node-pool, stdout error tails printed.
# fix6 (2026-12-19 audit F1-F18): prompted project applied to gcloud config,
# empty verdict kv is a parse failure, trigger verdict distinguishes unreadable
# (die, never delete) from wrong attributes and polls after create/update,
# fetch_json_retry on cluster/AR read-backs, wider placeholder canonicalisation
# with remaining-token logging, AR confirm-gone before recreate, version gate
# accepts substitution and part-2 v2.0 forms, sample-app .gsp330-env guard +
# stale-zone die, cluster attribute polls after repairs, AR description and
# cluster location mismatches die, node-Ready gate, gcr.io ALIGN reporting
# (never silently rewritten), tool version-banner probes, non-interactive IAM
# fallback, trigger verdict compares step names + image refs, REST timeouts +
# string coercion, IAM/API propagation polls widened to 240s.
set -uo pipefail

VERSION_MARKER="fix6-2026-12-19"
log()  { echo "[gsp330-1] $*"; }
warn() { echo "[gsp330-1][WARN] $*" >&2; }
die()  { echo "[gsp330-1][ERROR] $*" >&2; exit 1; }

# Globals initialised before first use (set -u safe). Helpers that set
# globals are always called plainly, never inside $(...).
PROJECT_ID="${PROJECT_ID:-}"; PROJECT_NUMBER="${PROJECT_NUMBER:-}"
REGION="${REGION:-}"; ZONE="${ZONE:-}"; GIT_SERVER_IP="${GIT_SERVER_IP:-}"
RC_OUT=""; RC_ERR=""; RC_CODE=0
FETCH_JSON=""; FETCH_STATE=2
CLUSTER_LOC_FLAG="--zone"; CLUSTER_LOC_VAL=""
TRIGGER_REGION_USED=""
GITEA_USER="giteaadmin"; GITEA_PASS="GiteaPassword123"
APP_VERSION="v1.0"
TRIGGER_SA_EMAIL=""
CLUSTER_KV=""
TRIGGER_ABSENT=0
REGISTRY_ALIGN_NEEDED=0; REGISTRY_ALIGN_DETAIL=""
CHECK_WAIT_HINT=""
# Poll cadences (mock-overridable; defaults are the shipped values).
FETCH_RETRY_ATTEMPTS=3; FETCH_RETRY_INTERVAL=10
TRIGGER_POLL_ROUNDS=6; TRIGGER_POLL_INTERVAL=10
AR_GONE_TIMEOUT=120; AR_GONE_INTERVAL=10
ATTR_POLL_TIMEOUT=120; ATTR_POLL_INTERVAL=15
NODE_POLL_TIMEOUT=120; NODE_POLL_INTERVAL=10

# ---------- generic helpers ----------

normalize_state() { # trim, uppercase, strip enum prefixes
  local s="${1:-}"
  s="$(printf '%s' "$s" | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' | tr '[:lower:]' '[:upper:]')"
  s="${s#JOB_STATE_}"; s="${s#STATUS_}"; s="${s#STATE_}"
  printf '%s' "$s"
}

prompt_required() { # VARNAME "prompt text"  (EOF dies; paste artefacts normalised, never falls through)
  local var="$1" text="$2" val=""
  if ! read -r -p "$text" val; then
    [ -n "$val" ] || die "Input EOF while waiting for: $text"
  fi
  val="$(printf '%s' "$val" | sed -e 's/^[[:space:]`"'\''"]*//' -e 's/[[:space:]`"'\''"]*$//')"
  [ -n "$val" ] || die "Empty input for: $text"
  printf -v "$var" '%s' "$val"
}

rc_tail() { # print the captured error tail: stderr, else stdout (gcloud sometimes reports on stdout)
  if [ -n "$RC_ERR" ]; then printf '%s\n' "$RC_ERR" >&2
  elif [ -n "$RC_OUT" ]; then printf '%s\n' "$RC_OUT" >&2; fi
}

run_capture() { # cmd...  -> RC_OUT RC_ERR RC_CODE (plain call only)
  local of ef
  of="$(mktemp)"; ef="$(mktemp)"
  "$@" >"$of" 2>"$ef"; RC_CODE=$?
  RC_OUT="$(cat "$of")"; RC_ERR="$(cat "$ef")"
  rm -f "$of" "$ef"
}

run_capture_nostdin() { # cmd... -> RC_OUT RC_ERR RC_CODE; stdin /dev/null so an interactive prompt fails fast instead of hanging
  local of ef
  of="$(mktemp)"; ef="$(mktemp)"
  "$@" >"$of" 2>"$ef" </dev/null; RC_CODE=$?
  RC_OUT="$(cat "$of")"; RC_ERR="$(cat "$ef")"
  rm -f "$of" "$ef"
}

is_not_found()      { grep -qiE 'not[ _-]?found|NOT_FOUND|does not exist|no such (resource|cluster|repository|trigger)' <<<"${1:-}"; }
is_already_exists() { grep -qiE 'ALREADY_EXISTS|already exists|alreadyExists' <<<"${1:-}"; }
is_arg_error()      { grep -qiE 'unrecognized arguments|unrecognized argument|no such option|unknown flag|invalid choice' <<<"${1:-}"; }

run_create_or_exists() { # label cmd...
  local label="$1"; shift
  run_capture "$@"
  if [ "$RC_CODE" -eq 0 ]; then log "$label: created."; return 0; fi
  if is_already_exists "$RC_ERR" || is_already_exists "$RC_OUT"; then
    log "$label: already exists (resume). gcloud said: $(printf '%s' "${RC_ERR:-$RC_OUT}" | head -n 1)"
    return 0
  fi
  warn "$label: create FAILED (rc=$RC_CODE). stderr:"
  rc_tail
  die "$label create failed"
}

# Whole-token flag detection in help text. Plural forms are checked by
# callers before singular ones (singular is a prefix of plural).
has_flag() { # --flag cmd...  (ANSI colour codes stripped before matching: a bold flag is preceded by the letter m of ESC[1m)
  local flag="$1"; shift
  local help
  help="$("$@" --help 2>/dev/null || true)"
  [ -n "$help" ] || return 1
  help="$(printf '%s' "$help" | sed $'s/\x1b\\[[0-9;]*m//g')"
  grep -qE "(^|[[:space:]])${flag}([[:space:]=]|$)" <<<"$help"
}

has_cmd() { # cmd...  (subcommand exists if --help succeeds)
  "$@" --help >/dev/null 2>&1
}

probe_tool_banner() { # label regex cmd... -> 0 if the tool's real version banner matches (never command -v alone: a stub shim can exit 0)
  local label="$1" regex="$2"; shift 2
  run_capture "$@"
  local out="${RC_OUT:-$RC_ERR}"
  out="$(printf '%s' "$out" | sed $'s/\x1b\\[[0-9;]*m//g')"
  if [ "$RC_CODE" -eq 0 ] && grep -qiE "$regex" <<<"$out"; then
    log "Tool probe ok: $label ($(printf '%s' "$out" | head -n 1))"
    return 0
  fi
  warn "Tool probe FAILED: $label (rc=$RC_CODE). Output head:"
  printf '%s\n' "$out" | head -n 5 >&2
  return 1
}

probe_startup_tools() { # python3+PyYAML, gcloud, git banners; dies with a clear message (settles the PyYAML question up front)
  probe_tool_banner "python3" 'Python 3\.' python3 --version \
    || die "python3 --version did not print a Python 3 banner (see above). This script's JSON/YAML verdicts need a real python3; fix it, then rerun."
  run_capture python3 -c 'import yaml, sys; print("PyYAML", yaml.__version__)'
  if [ "$RC_CODE" -ne 0 ] || ! grep -q 'PyYAML' <<<"${RC_OUT:-}"; then
    rc_tail
    die "python3 cannot import yaml (PyYAML). Install it with: pip install --user pyyaml  — then rerun."
  fi
  log "Tool probe ok: PyYAML import ($(printf '%s' "$RC_OUT" | head -n 1))"
  probe_tool_banner "gcloud" 'Google Cloud SDK' gcloud --version \
    || die "gcloud --version did not print a Google Cloud SDK banner (see above). Fix gcloud, then rerun."
  probe_tool_banner "git" 'git version' git --version \
    || die "git --version did not print a git version banner (see above). Fix git, then rerun."
}

probe_kubectl() { # after get-credentials; dies unless the real client banner shows
  probe_tool_banner "kubectl" 'Client Version' kubectl version --client \
    || die "kubectl version --client did not print a Client Version banner (see above). Fix kubectl, then rerun."
}

gsutil_version_ok() { # 0 only if gsutil prints its real version banner (not command -v alone)
  probe_tool_banner "gsutil" 'gsutil version' gsutil version
}

basename_loc() { printf '%s' "${1##*/}"; } # projects/p/zones/us-central1-a -> us-central1-a

name_in_list() { # wanted ; reads list on stdin; short or full-path lines
  local want="$1" line short
  while IFS= read -r line; do
    line="$(printf '%s' "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    [ -n "$line" ] || continue
    short="${line##*/}"
    [ "$short" = "$want" ] && return 0
    [ "$line" = "$want" ] && return 0
  done
  return 1
}

http_code() { # url [curl args...] -> prints exactly one 3-digit code
  local url="$1"; shift
  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "$@" "$url" 2>/dev/null)" || code="000"
  case "$code" in [0-9][0-9][0-9]) : ;; *) code="000" ;; esac
  printf '%s' "$code"
}

# ---------- JSON verdicts (python3, file-arg, mockable) ----------

py_verdict() { # script_name file args... ; python reads file, prints k=v lines
  local name="$1" file="$2"; shift 2
  python3 - "$name" "$file" "$@" <<'PYEOF'
import json, sys
name, path = sys.argv[1], sys.argv[2]
args = sys.argv[3:]
try:
    data = json.load(open(path))
except Exception as e:
    print("PARSE=error"); print("PARSE_ERR=%s" % e); sys.exit(0)

def out(k, v): print("%s=%s" % (k, v))

def first_dict(x):
    # GSP399 lesson: describe --format=json may wrap the object in a list.
    if isinstance(x, list):
        for e in x:
            if isinstance(e, dict):
                return e
        return {}
    return x if isinstance(x, dict) else {}

def dict_rows(x, *keys):
    if isinstance(x, list):
        return [e for e in x if isinstance(e, dict)]
    if isinstance(x, dict):
        for k in keys:
            if isinstance(x.get(k), list):
                return [e for e in x[k] if isinstance(e, dict)]
        return [x]
    return []

try:
    if name == "cluster":
        data = first_dict(data)
        st = str(data.get("status", "")).strip().upper()
        loc = str(data.get("location", "")).rsplit("/", 1)[-1]
        chan = str((data.get("releaseChannel") or {}).get("channel", "")).strip().upper() if isinstance(data.get("releaseChannel"), dict) else ""
        pools = [pp for pp in (data.get("nodePools") or []) if isinstance(pp, dict)]
        pool = pools[0] if pools else {}
        auto = pool.get("autoscaling") or {}
        if not isinstance(auto, dict): auto = {}
        enabled = bool(auto.get("enabled"))
        mn = auto.get("minNodeCount", auto.get("min_node_count", ""))
        mx = auto.get("maxNodeCount", auto.get("max_node_count", ""))
        if mn == "": mn = auto.get("totalMinNodeCount", "")
        if mx == "": mx = auto.get("totalMaxNodeCount", "")
        initial = 0; have_initial = False
        for pp in pools:
            if isinstance(pp.get("initialNodeCount"), int):
                initial += pp["initialNodeCount"]; have_initial = True
        current = data.get("currentNodeCount", "")
        out("STATUS", st); out("LOCATION", loc); out("CHANNEL", chan)
        out("POOL", str(pool.get("name", "")))
        out("AUTOSCALING", "enabled" if enabled else "disabled")
        out("MIN_NODES", mn); out("MAX_NODES", mx)
        out("INITIAL_NODES", initial if have_initial else "")
        out("CURRENT_NODES", current)
        auto_ok = enabled and str(mn) == "2" and str(mx) == "6"
        chan_ok = chan in ("REGULAR",)
        out("AUTO_OK", "1" if auto_ok else "0")
        out("CHAN_OK", "1" if chan_ok else "0")
    elif name == "ar_repo":
        data = first_dict(data)
        region = args[0] if args else ""
        full = str(data.get("name", ""))
        parts = full.split("/")
        loc = ""
        if "locations" in parts:
            i = parts.index("locations")
            if i + 1 < len(parts): loc = parts[i + 1]
        fmt = str(data.get("format", "")).strip().upper()
        desc = str(data.get("description", ""))
        out("FORMAT", fmt); out("LOCATION", loc); out("DESCRIPTION", desc)
        out("FORMAT_OK", "1" if fmt == "DOCKER" else "0")
        out("LOC_OK", "1" if loc == region else "0")
        out("DESC_OK", "1" if desc == "Awesome Lab" else "0")
    elif name == "trigger":
        import re as _re
        data = first_dict(data)
        sa_email = args[0] if args else ""
        want_steps = args[1] if len(args) > 1 else ""
        want_names = args[2] if len(args) > 2 else ""
        want_images = args[3] if len(args) > 3 else ""
        proj = args[4] if len(args) > 4 else ""
        nm = str(data.get("name", ""))
        sa = str(data.get("serviceAccount", ""))
        build = data.get("build") or {}
        if not isinstance(build, dict): build = {}
        steps = build.get("steps") or []
        if not isinstance(steps, list): steps = []
        steps = [s for s in steps if isinstance(s, dict)]
        names = [str(s.get("name", "")) for s in steps]
        def _strings(obj):
            if isinstance(obj, str): return [obj]
            if isinstance(obj, list): return [s for e in obj for s in _strings(e)]
            if isinstance(obj, dict): return [s for v in obj.values() for s in _strings(v)]
            return []
        def _imgs_from(obj):
            found = []
            for s in _strings(obj):
                found += _re.findall(r"(?:gcr\.io|[a-z0-9-]+-docker\.pkg\.dev)/[^\s\"']+", s)
            return sorted(set(i.rstrip("\\") for i in found if not _re.match(r"gcr\.io/(cloud-builders|cloud-builders-community|google\.com)/", i)))
        trig_images = _imgs_from(build)
        want_img_list = sorted(set(want_images.split(","))) if want_images else []
        want_name_list = want_names.split("|") if want_names else []
        out("NAME", nm); out("SA", sa); out("STEPS", len(steps))
        out("STEP_NAMES", "|".join(names))
        out("IMAGES", ",".join(trig_images))
        full_sa = "projects/%s/serviceAccounts/%s" % (proj, sa_email) if (proj and sa_email) else ""
        out("SA_OK", "1" if (sa_email and (sa == sa_email or (full_sa and sa == full_sa))) else "0")
        out("STEPS_OK", "1" if (want_steps != "" and str(len(steps)) == str(want_steps)) else "0")
        out("STEP_NAMES_OK", "1" if (want_name_list and names == want_name_list) else "0")
        out("IMAGES_OK", "1" if trig_images == want_img_list else "0")
        out("HAS_BUILD", "1" if steps else "0")
    elif name == "iam":
        data = first_dict(data)
        member, role = args[0], args[1]
        has = "0"; cond = "none"
        for b in data.get("bindings", []) or []:
            if isinstance(b, dict) and b.get("role") == role and member in (b.get("members") or []):
                has = "1"
                cond = "conditional" if b.get("condition") else "none"
        out("HAS", has); out("CONDITION", cond)
    elif name == "api":
        api = args[0]
        en = "0"
        for r in dict_rows(data, "services"):
            nm = str(r.get("name", ""))
            st = str(r.get("state", "")).strip().upper()
            if nm == api or nm.endswith("/" + api) or nm.endswith("services/" + api):
                en = "1" if st in ("ENABLED", "") else "0"
        out("ENABLED", en)
    elif name == "project_defaults":
        data = first_dict(data)
        items = ((data.get("commonInstanceMetadata") or {}).get("items")) or [] if isinstance(data.get("commonInstanceMetadata"), dict) else []
        m = {str(i.get("key", "")): str(i.get("value", "")) for i in items if isinstance(i, dict)}
        out("REGION", m.get("google-compute-default-region", ""))
        out("ZONE", m.get("google-compute-default-zone", ""))
    elif name == "gitea_repo":
        data = first_dict(data)
        fn = str(data.get("full_name", ""))
        out("FULL_NAME", fn)
        out("OK", "1" if fn.lower() == "giteaadmin/sample-app" else "0")
    elif name == "git_server":
        found = "0"
        for r in dict_rows(data, "items"):
            if str(r.get("name", "")).rsplit("/", 1)[-1] == "git-server":
                found = "1"
                out("STATUS", str(r.get("status", "")).strip().upper())
                out("ZONE", str(r.get("zone", "")).rsplit("/", 1)[-1])
                ip = ""
                for ni in r.get("networkInterfaces") or []:
                    if not isinstance(ni, dict): continue
                    for ac in ni.get("accessConfigs") or []:
                        if isinstance(ac, dict) and ac.get("natIP"): ip = ac["natIP"]
                out("IP", ip)
        out("FOUND", found)
except Exception as e:
    print("PARSE=error"); print("PARSE_ERR=shape:%s" % e)
PYEOF

}

kv_get() { # key ; reads k=v lines on stdin
  local key="$1" line
  while IFS= read -r line; do
    case "$line" in "$key="*) printf '%s' "${line#*=}"; return 0 ;; esac
  done
  printf ''
}

verdict_parse_failed() { # kv -> 0 if the verdict JSON failed to parse (tail printed)
  local kv="$1"
  # Empty kv = the python verdict died before printing anything (interpreter
  # missing/crashed). That is a parse failure, never a wrong-attribute verdict:
  # treating it as "fields empty" would drive delete/recreate branches.
  if [ -z "$(printf '%s' "$kv" | tr -d '[:space:]')" ]; then
    warn "JSON verdict produced no output (python3 verdict died?); treating as parse failure"
    return 0
  fi
  [ "$(printf '%s\n' "$kv" | kv_get PARSE)" = "error" ] || return 1
  warn "JSON parse failed: $(printf '%s\n' "$kv" | kv_get PARSE_ERR)"
  return 0
}

fetch_json() { # cmd... -> FETCH_JSON FETCH_STATE (0 ok, 1 not-found, 2 error)
  run_capture "$@"
  if [ "$RC_CODE" -eq 0 ]; then FETCH_JSON="$RC_OUT"; FETCH_STATE=0; return 0; fi
  FETCH_JSON=""
  if is_not_found "$RC_ERR" || is_not_found "$RC_OUT"; then FETCH_STATE=1; return 1; fi
  FETCH_STATE=2
  warn "Command failed (rc=$RC_CODE): $*"
  rc_tail
  return 2
}

fetch_json_retry() { # cmd... -> FETCH_JSON FETCH_STATE; bounded retries on transient errors only
  local attempt=0 start=$SECONDS rc=2
  while [ "$attempt" -lt "$FETCH_RETRY_ATTEMPTS" ]; do
    attempt=$((attempt + 1))
    fetch_json "$@"; rc=$?
    if [ "$rc" -eq 0 ]; then
      [ "$attempt" -gt 1 ] && log "fetch_json_retry: succeeded on attempt $attempt/$FETCH_RETRY_ATTEMPTS (elapsed $((SECONDS - start))s)"
      return 0
    fi
    [ "$rc" -eq 1 ] && return 1 # not-found is a real answer, not a transient
    if is_arg_error "$RC_ERR" || is_arg_error "$RC_OUT"; then
      warn "fetch_json_retry: argument error on attempt $attempt (elapsed $((SECONDS - start))s); not retrying. First stderr lines:"
      printf '%s\n' "${RC_ERR:-$RC_OUT}" | head -n 5 >&2
      return 2
    fi
    if [ "$attempt" -lt "$FETCH_RETRY_ATTEMPTS" ]; then
      warn "fetch_json_retry: attempt $attempt/$FETCH_RETRY_ATTEMPTS failed (elapsed $((SECONDS - start))s); first stderr lines:"
      printf '%s\n' "${RC_ERR:-$RC_OUT}" | head -n 5 >&2
      log "fetch_json_retry: re-fetching in ${FETCH_RETRY_INTERVAL}s (corrective re-check)..."
      sleep "$FETCH_RETRY_INTERVAL"
    fi
  done
  warn "fetch_json_retry: still failing after $FETCH_RETRY_ATTEMPTS attempts (elapsed $((SECONDS - start))s)"
  return 2
}

# ---------- detection ----------

detect_project() {
  [ -n "$PROJECT_ID" ] || PROJECT_ID="$(gcloud config get-value project 2>/dev/null || true)"
  [ -n "$PROJECT_ID" ] || PROJECT_ID="${DEVSHELL_PROJECT_ID:-${GOOGLE_CLOUD_PROJECT:-}}"
  [ -n "$PROJECT_ID" ] || prompt_required PROJECT_ID "Project ID not auto-detected. Copy the Project ID from your lab panel: "
  [[ "$PROJECT_ID" =~ ^[a-z][a-z0-9-]*[a-z0-9]$ ]] || die "Invalid Project ID: '$PROJECT_ID'"
  export PROJECT_ID
  # Apply the project to the CLI config so the prompt path and the auto-detect
  # path converge: every later gcloud call relies on the active config project
  # (this script passes no --project flags).
  run_capture gcloud config set project "$PROJECT_ID"
  if [ "$RC_CODE" -ne 0 ]; then
    rc_tail
    die "Could not set gcloud config project to $PROJECT_ID (stderr above)"
  fi
  local active_project=""
  active_project="$(gcloud config get-value project 2>/dev/null || true)"
  if [ "$active_project" != "$PROJECT_ID" ]; then
    die "gcloud config project read-back mismatch: set '$PROJECT_ID' but active project reads '${active_project:-empty}'. Fix 'gcloud config set project $PROJECT_ID', then rerun."
  fi
  log "gcloud config project verified: $active_project"
  run_capture gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)'
  PROJECT_NUMBER="$(printf '%s' "$RC_OUT" | tr -d '[:space:]')"
  if [ "$RC_CODE" -ne 0 ] || [ -z "$PROJECT_NUMBER" ]; then
    warn "projects describe stderr:"; rc_tail
    die "Could not read projectNumber for $PROJECT_ID (needed for service-account names). Fix project access, then rerun."
  fi
  export PROJECT_NUMBER
  TRIGGER_SA_EMAIL="${PROJECT_NUMBER}-compute@developer.gserviceaccount.com"
  log "PROJECT_ID=$PROJECT_ID PROJECT_NUMBER=$PROJECT_NUMBER"
}

detect_region_zone() {
  [ -n "$REGION" ] || REGION="$(gcloud config get-value compute/region 2>/dev/null || true)"
  [ -n "$ZONE" ] || ZONE="$(gcloud config get-value compute/zone 2>/dev/null || true)"
  if [ -z "$REGION" ] || [ -z "$ZONE" ]; then
    local tf; tf="$(mktemp)"
    if fetch_json gcloud compute project-info describe --format=json; then
      printf '%s' "$FETCH_JSON" >"$tf"
      local kv; kv="$(py_verdict project_defaults "$tf")"
      verdict_parse_failed "$kv" || true
      [ -n "$REGION" ] || REGION="$(printf '%s\n' "$kv" | kv_get REGION)"
      [ -n "$ZONE" ] || ZONE="$(printf '%s\n' "$kv" | kv_get ZONE)"
    fi
    rm -f "$tf"
  fi
  [ -n "$REGION" ] || { [ -n "$ZONE" ] && REGION="${ZONE%-*}"; }
  REGION="$(basename_loc "$REGION")"; ZONE="$(basename_loc "$ZONE")"
  local attempt=0
  while ! [[ "$REGION" =~ ^[a-z]+-[a-z]+[0-9]+$ ]]; do
    attempt=$((attempt+1)); [ "$attempt" -le 3 ] || die "Invalid region: '$REGION'"
    [ "$attempt" -gt 1 ] && warn "Region '$REGION' is not a bare region name (e.g. us-central1); retrying."
    prompt_required REGION "Region not auto-detected. Copy the region from your lab panel/task text: "
    REGION="$(basename_loc "$REGION")"
  done
  attempt=0
  while ! [[ "$ZONE" =~ ^[a-z]+-[a-z]+[0-9]+-[a-z]$ ]]; do
    attempt=$((attempt+1)); [ "$attempt" -le 3 ] || die "Invalid zone: '$ZONE'"
    [ "$attempt" -gt 1 ] && warn "Zone '$ZONE' is not a bare zone name (e.g. us-central1-a); retrying."
    prompt_required ZONE "Zone not auto-detected. Copy the zone from your lab panel/task text: "
    ZONE="$(basename_loc "$ZONE")"
  done
  export REGION ZONE
  gcloud config set compute/region "$REGION" >/dev/null 2>&1 || warn "Could not set compute/region"
  gcloud config set compute/zone "$ZONE" >/dev/null 2>&1 || warn "Could not set compute/zone"
  log "REGION=$REGION ZONE=$ZONE (compare with your lab panel)"
}

ensure_api() { # api
  local api="$1" tf kv en
  tf="$(mktemp)"
  if fetch_json gcloud services list --enabled --format=json; then
    printf '%s' "$FETCH_JSON" >"$tf"
    kv="$(py_verdict api "$tf" "$api")"; en="$(printf '%s\n' "$kv" | kv_get ENABLED)"
    verdict_parse_failed "$kv" || true
    if [ "$en" = "1" ]; then log "API already enabled: $api"; rm -f "$tf"; return 0; fi
  fi
  log "Enabling API: $api"
  run_capture gcloud services enable "$api"
  if [ "$RC_CODE" -ne 0 ]; then
    warn "services enable $api failed (rc=$RC_CODE). stderr:"
    rc_tail
    warn "Continuing to read-back; downstream calls will surface a real error if the API is unusable."
  fi
  local start=$SECONDS deadline=$((SECONDS + 240))
  while [ $SECONDS -lt $deadline ]; do
    if fetch_json gcloud services list --enabled --format=json; then
      printf '%s' "$FETCH_JSON" >"$tf"
      kv="$(py_verdict api "$tf" "$api")"; en="$(printf '%s\n' "$kv" | kv_get ENABLED)"
    verdict_parse_failed "$kv" || true
      if [ "$en" = "1" ]; then
        log "API enabled (read back after $((SECONDS - start))s): $api"; rm -f "$tf"; return 0
      fi
    fi
    log "Waiting for API $api to read back enabled (elapsed $((SECONDS - start))s)..."
    sleep 10
  done
  rm -f "$tf"
  CHECK_WAIT_HINT="API/IAM propagation was still pending at a 240s read-back timeout; wait ~2 minutes before clicking Check."
  warn "API $api still not reading back enabled after 240s. Continuing; the first real call will print its own stderr. Wait ~2 minutes before clicking Check."
}

ensure_service_identity() { # service
  local svc="$1" track
  for track in beta alpha ""; do
    if [ -n "$track" ]; then
      run_capture gcloud "$track" services identity create --service="$svc"
    else
      run_capture gcloud services identity create --service="$svc"
    fi
    if [ "$RC_CODE" -eq 0 ]; then log "Service identity ensured for $svc (track: ${track:-GA})."; return 0; fi
    if is_already_exists "$RC_ERR"; then log "Service identity already exists for $svc (track: ${track:-GA})."; return 0; fi
    if is_arg_error "$RC_ERR"; then log "Track ${track:-GA} lacks 'services identity create'; trying next track..."; continue; fi
    warn "services identity create $svc failed on track ${track:-GA}. stderr:"
    rc_tail
    return 1
  done
  warn "No gcloud track offered 'services identity create' for $svc. Continuing; IAM read-back will catch a missing agent."
  return 1
}

grant_with_condition_fallback() { # label command...
  local label="$1"; shift
  run_capture "$@" --condition=None
  if [ "$RC_CODE" -eq 0 ]; then log "$label: granted (--condition=None route)."; return 0; fi
  if grep -qiE 'unrecognized arguments|no such option|unknown flag|invalid choice.*--condition|--condition.*(not|invalid)' <<<"$RC_ERR"; then
    log "$label: installed gcloud rejects --condition; retrying without the flag (stdin closed so a condition prompt fails fast instead of hanging)..."
    run_capture_nostdin "$@"
    if [ "$RC_CODE" -eq 0 ]; then log "$label: granted (fallback route without --condition)."; return 0; fi
  fi
  warn "$label: grant FAILED (rc=$RC_CODE). gcloud stderr:"
  rc_tail
  return 1
}

iam_has_role() { # member role -> 0 yes, 1 no, 2 error
  local member="$1" role="$2" tf kv
  tf="$(mktemp)"
  if fetch_json gcloud projects get-iam-policy "$PROJECT_ID" --format=json; then
    printf '%s' "$FETCH_JSON" >"$tf"
    kv="$(py_verdict iam "$tf" "serviceAccount:$member" "$role")"
    if verdict_parse_failed "$kv"; then rm -f "$tf"; return 2; fi
    rm -f "$tf"
    [ "$(printf '%s\n' "$kv" | kv_get HAS)" = "1" ] && return 0
    return 1
  fi
  rm -f "$tf"
  return 2
}

ensure_iam_role() { # member role
  local member="$1" role="$2" rc
  iam_has_role "$member" "$role"; rc=$?
  if [ "$rc" -eq 0 ]; then log "IAM ok: $member has $role"; return 0; fi
  grant_with_condition_fallback "IAM grant $role" gcloud projects add-iam-policy-binding "$PROJECT_ID" \
    --member="serviceAccount:$member" --role="$role" \
    || warn "Grant attempt for $role did not succeed; read-back poll will decide."
  local start=$SECONDS deadline=$((SECONDS + 240))
  while [ $SECONDS -lt $deadline ]; do
    iam_has_role "$member" "$role"; rc=$?
    if [ "$rc" -eq 0 ]; then
      log "IAM read back after $((SECONDS - start))s: $member has $role"; return 0
    fi
    log "Waiting for IAM propagation ($role for $member, elapsed $((SECONDS - start))s)..."
    sleep 10
  done
  CHECK_WAIT_HINT="API/IAM propagation was still pending at a 240s read-back timeout; wait ~2 minutes before clicking Check."
  warn "IAM role $role for $member not visible after 240s. Continuing; builds will surface any real error. Wait ~2 minutes before clicking Check."
  return 1
}

detect_git_server() {
  log "Runtime-validating pre-provisioned git-server VM"
  local tf kv start deadline vm_started=0
  tf="$(mktemp)"; start=$SECONDS; deadline=$((SECONDS + 180))
  while :; do
    if fetch_json gcloud compute instances list --filter='name=git-server' --format=json; then
      printf '%s' "$FETCH_JSON" >"$tf"
      kv="$(py_verdict git_server "$tf")"
      verdict_parse_failed "$kv" || true
      if [ "$(printf '%s\n' "$kv" | kv_get FOUND)" = "1" ]; then
        local st; st="$(printf '%s\n' "$kv" | kv_get STATUS)"
        GIT_SERVER_IP="$(printf '%s\n' "$kv" | kv_get IP)"
        log "git-server: status=$st zone=$(printf '%s\n' "$kv" | kv_get ZONE) ip=${GIT_SERVER_IP:-none} (elapsed $((SECONDS - start))s)"
        if [ "$st" = "RUNNING" ] && [ -n "$GIT_SERVER_IP" ]; then break; fi
        if [ "$st" = "TERMINATED" ]; then
          if [ "${vm_started:-0}" = "0" ]; then
            vm_started=1
            local gs_zone; gs_zone="$(printf '%s\n' "$kv" | kv_get ZONE)"
            log "Corrective: git-server TERMINATED; starting it in $gs_zone..."
            run_capture gcloud compute instances start git-server --zone="$gs_zone"
            [ "$RC_CODE" -eq 0 ] || { rc_tail; rm -f "$tf"; die "git-server start failed (stderr above). Start it in the Console, then rerun."; }
          fi
        elif [ "$st" = "STOPPING" ]; then
          log "git-server STOPPING; waiting for it to settle..."
        fi
      else
        log "git-server not listed yet (elapsed $((SECONDS - start))s)..."
      fi
    fi
    [ $SECONDS -lt $deadline ] || { rm -f "$tf"; die "git-server VM not found/RUNNING with external IP after 180s. This lab version expects a pre-provisioned git-server; check Task 1 in your lab text."; }
    sleep 15
  done
  rm -f "$tf"
  export GIT_SERVER_IP
  # Gitea readiness: real API route, lean poll, corrective VM status midway.
  start=$SECONDS; deadline=$((SECONDS + 180)); local serial_dumped=0
  while :; do
    local code; code="$(http_code "http://${GIT_SERVER_IP}:3000/api/v1/version")"
    if [ "$code" = "200" ]; then log "Gitea API ready (HTTP 200 after $((SECONDS - start))s)"; break; fi
    log "Gitea not ready yet (HTTP $code, elapsed $((SECONDS - start))s)..."
    if [ $((SECONDS - start)) -ge 90 ] && [ "${serial_dumped:-0}" = "0" ]; then
      serial_dumped=1
      log "Corrective check at 90s: git-server VM status + serial console tail (a failed startup script shows here):"
      gcloud compute instances list --filter='name=git-server' --format='table(name,zone,status)' 2>&1 | head -n 5 || true
      local gs_zone2; gs_zone2="$(gcloud compute instances list --filter='name=git-server' --format='value(zone)' 2>/dev/null | head -n 1)"; gs_zone2="$(basename_loc "$gs_zone2")"
      [ -n "$gs_zone2" ] && { gcloud compute instances get-serial-port-output git-server --zone="$gs_zone2" 2>&1 | tail -n 30 || true; }
    fi
    [ $SECONDS -lt $deadline ] || die "Gitea API did not become ready in 180s (last HTTP $code). Open http://${GIT_SERVER_IP}:3000 in a browser, confirm Gitea loads, then rerun."
    sleep 10
  done
}

# ---------- Gitea repo ----------

gitea_repo_ok() { # authenticated API read-back; 0 ok, 1 absent, 2 error
  local tf code
  tf="$(mktemp)"
  code="$(curl -s -o "$tf" -w '%{http_code}' --max-time 15 -u "${GITEA_USER}:${GITEA_PASS}" \
    "http://${GIT_SERVER_IP}:3000/api/v1/repos/${GITEA_USER}/sample-app" 2>/dev/null)" || code="000"
  case "$code" in
    200)
      local kv; kv="$(py_verdict gitea_repo "$tf")"
      if verdict_parse_failed "$kv"; then
        warn "Gitea repo GET 200 body head:"; head -c 300 "$tf" >&2; echo >&2
        rm -f "$tf"; return 2
      fi
      [ "$(printf '%s\n' "$kv" | kv_get OK)" = "1" ] && { rm -f "$tf"; return 0; }
      warn "Gitea repo GET returned 200 but unexpected body (full_name mismatch). Body head:"
      head -c 300 "$tf" >&2; echo >&2
      rm -f "$tf"
      return 2 ;;
    404) rm -f "$tf"; return 1 ;;
    401|403)
      warn "Gitea repo GET auth failed (HTTP $code). Body:"; head -c 300 "$tf" >&2; echo >&2
      rm -f "$tf"; return 2 ;;
    *)
      warn "Gitea repo GET HTTP $code. Body:"; head -c 300 "$tf" >&2; echo >&2
      rm -f "$tf"; return 2 ;;
  esac
}

ensure_gitea_repo() {
  local rc
  gitea_repo_ok; rc=$?
  if [ "$rc" -eq 0 ]; then log "Gitea repo ${GITEA_USER}/sample-app verified via API"; return 0; fi
  [ "$rc" -eq 1 ] || die "Gitea repo check errored (see above). Confirm Gitea credentials/UI, then rerun."
  log "Gitea repo absent; creating via API (POST /api/v1/user/repos)"
  local body resp code
  body="$(mktemp)"; resp="$(mktemp)"
  python3 - "$body" <<'PYEOF' || die "Could not build Gitea create JSON"
import json, sys
json.dump({"name": "sample-app", "private": False, "auto_init": False}, open(sys.argv[1], "w"))
PYEOF
  python3 -m json.tool "$body" >/dev/null || die "Gitea create JSON failed parse test"
  code="$(curl -s -o "$resp" -w '%{http_code}' --max-time 20 -u "${GITEA_USER}:${GITEA_PASS}" \
    -H 'Content-Type: application/json' -X POST "http://${GIT_SERVER_IP}:3000/api/v1/user/repos" \
    --data-binary "@$body" 2>/dev/null)" || code="000"
  log "Gitea create HTTP $code"
  head -c 500 "$resp"; echo
  case "$code" in
    201|422) : ;; # 422 = already-exists race; read-back decides
    *) rm -f "$body" "$resp"; die "Gitea repo create rejected (HTTP $code). Create sample-app manually in the Gitea UI (user ${GITEA_USER}), then rerun." ;;
  esac
  rm -f "$body" "$resp"
  local start=$SECONDS deadline=$((SECONDS + 60))
  while [ $SECONDS -lt $deadline ]; do
    gitea_repo_ok; rc=$?
    [ "$rc" -eq 0 ] && { log "Gitea repo verified after create"; return 0; }
    log "Waiting for Gitea repo read-back (elapsed $((SECONDS - start))s)..."
    sleep 10
  done
  die "Gitea repo sample-app not readable after create. Create it manually in the Gitea UI, then rerun."
}

# ---------- Artifact Registry ----------

ar_confirm_gone() { # poll describe until not-found after a delete; 0 gone, 1 still present at budget
  local start=$SECONDS deadline=$((SECONDS + AR_GONE_TIMEOUT)) rc=0
  while [ $SECONDS -lt $deadline ]; do
    fetch_json gcloud artifacts repositories describe my-repository --location="$REGION" --format=json; rc=$?
    if [ "$rc" -eq 1 ]; then
      log "AR repo my-repository confirmed gone (elapsed $((SECONDS - start))s); safe to recreate."
      return 0
    fi
    if [ "$rc" -eq 0 ]; then
      log "AR repo my-repository still deleting (describe still succeeds, elapsed $((SECONDS - start))s); re-checking in ${AR_GONE_INTERVAL}s..."
    else
      warn "AR confirm-gone describe errored (elapsed $((SECONDS - start))s); stderr above. Re-checking in ${AR_GONE_INTERVAL}s..."
      if is_arg_error "$RC_ERR" || is_arg_error "$RC_OUT"; then
        warn "AR confirm-gone hit an argument error; stopping the poll."
        return 1
      fi
    fi
    sleep "$AR_GONE_INTERVAL"
  done
  warn "AR repo my-repository still not confirmed gone after ${AR_GONE_TIMEOUT}s (elapsed $((SECONDS - start))s)."
  return 1
}

ensure_ar_repo() {
  local tf kv
  tf="$(mktemp)"
  if fetch_json_retry gcloud artifacts repositories describe my-repository --location="$REGION" --format=json; then
    printf '%s' "$FETCH_JSON" >"$tf"
    kv="$(py_verdict ar_repo "$tf" "$REGION")"
    if verdict_parse_failed "$kv"; then
      warn "AR describe raw head:"; head -c 300 "$tf" >&2; echo >&2; rm -f "$tf"
      die "AR repo describe JSON parse failed (see above); refusing to treat it as wrong format/location"
    fi
    log "AR repo my-repository: format=$(printf '%s\n' "$kv" | kv_get FORMAT) location=$(printf '%s\n' "$kv" | kv_get LOCATION) description='$(printf '%s\n' "$kv" | kv_get DESCRIPTION)'"
    if [ "$(printf '%s\n' "$kv" | kv_get FORMAT_OK)" != "1" ] || [ "$(printf '%s\n' "$kv" | kv_get LOC_OK)" != "1" ]; then
      warn "AR repo has wrong format/location; checking whether it is empty before recreating..."
      run_capture gcloud artifacts docker images list "${REGION}-docker.pkg.dev/${PROJECT_ID}/my-repository" --format='value(IMAGE)'
      if [ "$RC_CODE" -ne 0 ]; then
        rc_tail; rm -f "$tf"
        die "Cannot confirm AR repo emptiness; fix my-repository manually (docker format, $REGION), then rerun."
      fi
      if [ -n "$(printf '%s' "$RC_OUT" | tr -d '[:space:]')" ]; then
        rm -f "$tf"; die "AR repo my-repository has wrong format/location but already holds images. Fix manually, then rerun."
      fi
      log "AR repo empty; deleting and recreating in correct form..."
      run_capture gcloud artifacts repositories delete my-repository --location="$REGION" --quiet
      [ "$RC_CODE" -eq 0 ] || { rc_tail; rm -f "$tf"; die "AR repo delete failed"; }
      ar_confirm_gone || { rm -f "$tf"; die "AR repo my-repository deletion not confirmed gone; refusing to recreate over a still-deleting repo. Wait a minute, then rerun."; }
      run_create_or_exists "Artifact Registry repo my-repository" \
        gcloud artifacts repositories create my-repository \
        --repository-format=docker --location="$REGION" --description="Awesome Lab"
    elif [ "$(printf '%s\n' "$kv" | kv_get DESC_OK)" != "1" ]; then
      log "AR repo description differs; updating to 'Awesome Lab'..."
      if has_flag --description gcloud artifacts repositories update; then
        run_capture gcloud artifacts repositories update my-repository --location="$REGION" --description="Awesome Lab"
      else
        run_capture gcloud beta artifacts repositories update my-repository --location="$REGION" --description="Awesome Lab"
      fi
      [ "$RC_CODE" -eq 0 ] || { rc_tail; warn "AR description update failed; continuing to read-back."; }
    else
      log "Resume: AR repo my-repository already correct"
    fi
  elif [ "$FETCH_STATE" -eq 1 ]; then
    run_create_or_exists "Artifact Registry repo my-repository" \
      gcloud artifacts repositories create my-repository \
      --repository-format=docker --location="$REGION" --description="Awesome Lab"
  else
    rm -f "$tf"; die "AR repo describe failed for a non-not-found reason (see stderr above)"
  fi
  # Enforced read-back
  fetch_json_retry gcloud artifacts repositories describe my-repository --location="$REGION" --format=json \
    || { rm -f "$tf"; die "AR repo my-repository not readable after create/repair"; }
  printf '%s' "$FETCH_JSON" >"$tf"
  kv="$(py_verdict ar_repo "$tf" "$REGION")"
  if verdict_parse_failed "$kv"; then
    warn "AR describe raw head:"; head -c 300 "$tf" >&2; echo >&2; rm -f "$tf"
    die "AR repo read-back JSON parse failed (see above)"
  fi
  rm -f "$tf"
  [ "$(printf '%s\n' "$kv" | kv_get FORMAT_OK)" = "1" ] || die "AR repo format is not DOCKER after repair"
  [ "$(printf '%s\n' "$kv" | kv_get LOC_OK)" = "1" ] || die "AR repo location is not $REGION after repair"
  [ "$(printf '%s\n' "$kv" | kv_get DESC_OK)" = "1" ] || die "AR repo description is '$(printf '%s\n' "$kv" | kv_get DESCRIPTION)', not 'Awesome Lab', after the update route. Set the description to 'Awesome Lab' in Console > Artifact Registry > my-repository, then rerun."
  log "AR repo my-repository verified (docker, $REGION, description 'Awesome Lab')"
}

# ---------- GKE cluster ----------

cluster_loc_args() { printf '%s=%s' "$CLUSTER_LOC_FLAG" "$CLUSTER_LOC_VAL"; }

discover_cluster() { # 0 exists (sets loc globals + FETCH_JSON), 1 absent, 2 error
  if fetch_json_retry gcloud container clusters describe hello-cluster --zone="$ZONE" --format=json; then
    CLUSTER_LOC_FLAG="--zone"; CLUSTER_LOC_VAL="$ZONE"; return 0
  fi
  [ "$FETCH_STATE" -eq 1 ] || return 2
  if fetch_json_retry gcloud container clusters describe hello-cluster --region="$REGION" --format=json; then
    CLUSTER_LOC_FLAG="--region"; CLUSTER_LOC_VAL="$REGION"
    warn "hello-cluster exists as a REGIONAL cluster in $REGION (script creates zonal in $ZONE). Verifying its attributes; location mismatch will be reported."
    return 0
  fi
  [ "$FETCH_STATE" -eq 1 ] && return 1
  return 2
}

poll_cluster() { # timeout_s
  local timeout="${1:-900}"
  local start=$SECONDS
  local deadline=$((SECONDS + timeout))
  local strikes=0 parse_strikes=0 status="" tf kv midway=0
  tf="$(mktemp)"
  while [ $SECONDS -lt $deadline ]; do
    if fetch_json gcloud container clusters describe hello-cluster "$(cluster_loc_args)" --format=json; then
      strikes=0
      printf '%s' "$FETCH_JSON" >"$tf"
      kv="$(py_verdict cluster "$tf")"
      if verdict_parse_failed "$kv"; then
        parse_strikes=$((parse_strikes + 1))
        warn "Cluster describe JSON parse failed (strike $parse_strikes/3, elapsed $((SECONDS - start))s); raw head:"
        head -c 300 "$tf" >&2; echo >&2
        [ "$parse_strikes" -ge 3 ] && { rm -f "$tf"; die "Cluster describe JSON parse failed 3 times in a row; stopping instead of polling blind."; }
        sleep 15; continue
      fi
      parse_strikes=0
      status="$(normalize_state "$(printf '%s\n' "$kv" | kv_get STATUS)")"
      log "Cluster hello-cluster status: ${status:-EMPTY} (elapsed $((SECONDS - start))s)"
      case "$status" in
        RUNNING) rm -f "$tf"; return 0 ;;
        ERROR|STOPPING)
          warn "Cluster entered terminal state $status. Diagnostics:"
          gcloud container clusters describe hello-cluster "$(cluster_loc_args)" 2>&1 | head -n 60 || true
          rm -f "$tf"; return 1 ;;
        DEGRADED) warn "Cluster DEGRADED (running with issues); continuing to poll for RUNNING..." ;;
        PROVISIONING|RECONCILING|"") : ;;
        *) warn "Unrecognised cluster status '$status'; continuing to poll..." ;;
      esac
    else
      if [ "$FETCH_STATE" -eq 1 ]; then
        warn "Cluster describe says not-found during poll (elapsed $((SECONDS - start))s); it may still be registering..."
      else
        strikes=$((strikes + 1))
        warn "Cluster describe failed (strike $strikes/3, elapsed $((SECONDS - start))s); stderr printed above."
        if is_arg_error "$RC_ERR"; then rm -f "$tf"; die "Cluster describe argument error (location flag mismatch). See stderr above."; fi
        [ "$strikes" -ge 3 ] && { rm -f "$tf"; die "Cluster describe failed 3 times in a row; stopping instead of polling blind."; }
      fi
    fi
    if [ "$midway" -eq 0 ] && [ $((SECONDS - start)) -ge 300 ]; then
      midway=1
      log "Midway diagnostics (300s): node pools:"
      gcloud container node-pools list --cluster=hello-cluster "$(cluster_loc_args)" 2>&1 | head -n 20 || true
    fi
    sleep 15
  done
  warn "Cluster did not reach RUNNING in ${timeout}s (last: ${status:-unknown}). Diagnostics:"
  gcloud container clusters describe hello-cluster "$(cluster_loc_args)" 2>&1 | head -n 60 || true
  rm -f "$tf"
  return 1
}

poll_cluster_attr() { # KEY label repair_cmd... -> CLUSTER_KV; polls the attribute verdict after a repair (RUNNING alone does not prove the describe view caught up)
  local key="$1" label="$2"; shift 2
  local start=$SECONDS deadline=$((SECONDS + ATTR_POLL_TIMEOUT)) reapplied=0 tf
  tf="$(mktemp)"
  CLUSTER_KV=""
  while [ $SECONDS -lt $deadline ]; do
    if fetch_json_retry gcloud container clusters describe hello-cluster "$(cluster_loc_args)" --format=json; then
      printf '%s' "$FETCH_JSON" >"$tf"
      CLUSTER_KV="$(py_verdict cluster "$tf")"
      if verdict_parse_failed "$CLUSTER_KV"; then
        warn "Cluster describe raw head:"; head -c 300 "$tf" >&2; echo >&2; rm -f "$tf"
        die "Cluster describe JSON parse failed while polling $label (see above)"
      fi
      log "Cluster $label poll: $key=$(printf '%s\n' "$CLUSTER_KV" | kv_get "$key") channel=$(printf '%s\n' "$CLUSTER_KV" | kv_get CHANNEL) autoscaling=$(printf '%s\n' "$CLUSTER_KV" | kv_get AUTOSCALING) min=$(printf '%s\n' "$CLUSTER_KV" | kv_get MIN_NODES) max=$(printf '%s\n' "$CLUSTER_KV" | kv_get MAX_NODES) (elapsed $((SECONDS - start))s)"
      if [ "$(printf '%s\n' "$CLUSTER_KV" | kv_get "$key")" = "1" ]; then
        rm -f "$tf"
        log "Cluster $label verified after $((SECONDS - start))s"
        return 0
      fi
    else
      warn "Cluster $label poll: describe unreadable this round (elapsed $((SECONDS - start))s); re-checking..."
    fi
    # Corrective re-check between rounds: midway, re-apply the repair once if
    # the attribute still reads wrong, then wait for RUNNING again.
    if [ "$reapplied" -eq 0 ] && [ $((SECONDS - start)) -ge 60 ] && [ "$#" -gt 0 ]; then
      reapplied=1
      log "Corrective: $label still wrong at $((SECONDS - start))s; re-applying the repair once..."
      run_capture "$@"
      if [ "$RC_CODE" -ne 0 ]; then
        rc_tail
        warn "Corrective re-apply of $label repair failed (stderr above); continuing to poll the verdict."
      else
        poll_cluster 300 || { rm -f "$tf"; die "Cluster not RUNNING after corrective $label re-apply"; }
      fi
    fi
    sleep "$ATTR_POLL_INTERVAL"
  done
  warn "Cluster $label still wrong after ${ATTR_POLL_TIMEOUT}s. Last verdict:"
  printf '%s\n' "$CLUSTER_KV" >&2
  rm -f "$tf"
  die "Cluster $label did not read back correct within ${ATTR_POLL_TIMEOUT}s (last verdict above)"
}

poll_nodes_ready() { # min_ready timeout interval -> 0 when >=min nodes Ready, 1 at budget (caller dies)
  local min_ready="${1:-2}" timeout="${2:-$NODE_POLL_TIMEOUT}" interval="${3:-$NODE_POLL_INTERVAL}"
  local start=$SECONDS deadline=$((SECONDS + timeout)) ready=0 nodes_out=""
  while [ $SECONDS -lt $deadline ]; do
    run_capture kubectl get nodes --no-headers
    if [ "$RC_CODE" -eq 0 ]; then
      nodes_out="$RC_OUT"
      ready="$(printf '%s\n' "$nodes_out" | grep -c ' Ready ' || true)"
      ready="$(printf '%s' "$ready" | tr -d '[:space:]')"; ready="${ready:-0}"
      log "Node readiness: $ready Ready (need >= $min_ready, elapsed $((SECONDS - start))s)"
      if [ "$ready" -ge "$min_ready" ] 2>/dev/null; then return 0; fi
    else
      warn "kubectl get nodes failed (elapsed $((SECONDS - start))s): $(printf '%s' "${RC_ERR:-$RC_OUT}" | head -n 1)"
    fi
    sleep "$interval"
  done
  warn "Node readiness gate: only $ready node(s) Ready after ${timeout}s (need >= $min_ready). Last node list:"
  printf '%s\n' "$nodes_out" >&2
  return 1
}

ensure_cluster() {
  local rc tf kv pool
  local pool_args=()
  tf="$(mktemp)"
  discover_cluster; rc=$?
  if [ "$rc" -eq 2 ]; then rm -f "$tf"; die "Cluster describe failed for a non-not-found reason (see stderr above)"; fi
  if [ "$rc" -eq 1 ]; then
    CLUSTER_LOC_FLAG="--zone"; CLUSTER_LOC_VAL="$ZONE"
    run_create_or_exists "Cluster hello-cluster" \
      gcloud container clusters create hello-cluster --zone="$ZONE" \
      --release-channel=regular --num-nodes=3 \
      --enable-autoscaling --min-nodes=2 --max-nodes=6
    discover_cluster; rc=$?
    [ "$rc" -eq 0 ] || { rm -f "$tf"; die "Cluster hello-cluster not readable after create"; }
  else
    log "Resume: cluster hello-cluster exists ($(cluster_loc_args))"
  fi
  poll_cluster 900 || { rm -f "$tf"; die "hello-cluster not RUNNING"; }
  # Attribute verdict + repairs
  fetch_json_retry gcloud container clusters describe hello-cluster "$(cluster_loc_args)" --format=json \
    || { rm -f "$tf"; die "Cluster not readable for attribute verdict"; }
  printf '%s' "$FETCH_JSON" >"$tf"
  kv="$(py_verdict cluster "$tf")"
  if verdict_parse_failed "$kv"; then
    warn "Cluster describe raw head:"; head -c 300 "$tf" >&2; echo >&2; rm -f "$tf"
    die "Cluster describe JSON parse failed (see above)"
  fi
  log "Cluster verdict: status=$(printf '%s\n' "$kv" | kv_get STATUS) location=$(printf '%s\n' "$kv" | kv_get LOCATION) channel=$(printf '%s\n' "$kv" | kv_get CHANNEL) autoscaling=$(printf '%s\n' "$kv" | kv_get AUTOSCALING) min=$(printf '%s\n' "$kv" | kv_get MIN_NODES) max=$(printf '%s\n' "$kv" | kv_get MAX_NODES) initial=$(printf '%s\n' "$kv" | kv_get INITIAL_NODES) current=$(printf '%s\n' "$kv" | kv_get CURRENT_NODES)"
  if [ "$(printf '%s\n' "$kv" | kv_get LOCATION)" != "$ZONE" ]; then
    rm -f "$tf"
    die "Cluster location is $(printf '%s\n' "$kv" | kv_get LOCATION), but the lab zone is $ZONE and this script creates a zonal cluster. A pre-existing regional hello-cluster does not match the Task 1 form this script verifies. If your lab text accepts a regional cluster, say so before rerunning; otherwise delete the regional hello-cluster in the Console, then rerun and the script will create the zonal cluster."
  fi
  pool="$(printf '%s\n' "$kv" | kv_get POOL)"
  if [ -n "$pool" ] && has_flag --node-pool gcloud container clusters update; then
    pool_args=(--node-pool="$pool")
    log "Node pool for autoscaling/resize repairs: $pool"
  fi
  if [ "$(printf '%s\n' "$kv" | kv_get AUTO_OK)" != "1" ]; then
    log "Repairing cluster autoscaling to min=2 max=6..."
    run_capture gcloud container clusters update hello-cluster "$(cluster_loc_args)" ${pool_args[@]+"${pool_args[@]}"} \
      --enable-autoscaling --min-nodes=2 --max-nodes=6
    [ "$RC_CODE" -eq 0 ] || { rc_tail; rm -f "$tf"; die "Cluster autoscaling repair failed"; }
    poll_cluster 600 || { rm -f "$tf"; die "Cluster not RUNNING after autoscaling repair"; }
    poll_cluster_attr AUTO_OK "autoscaling min=2/max=6" \
      gcloud container clusters update hello-cluster "$(cluster_loc_args)" ${pool_args[@]+"${pool_args[@]}"} \
      --enable-autoscaling --min-nodes=2 --max-nodes=6
    kv="$CLUSTER_KV"
  fi
  fetch_json_retry gcloud container clusters describe hello-cluster "$(cluster_loc_args)" --format=json \
    || { rm -f "$tf"; die "Cluster not readable after repairs"; }
  printf '%s' "$FETCH_JSON" >"$tf"; kv="$(py_verdict cluster "$tf")"
  if verdict_parse_failed "$kv"; then
    warn "Cluster describe raw head:"; head -c 300 "$tf" >&2; echo >&2; rm -f "$tf"
    die "Cluster describe JSON parse failed (see above)"
  fi
  if [ "$(printf '%s\n' "$kv" | kv_get CHAN_OK)" != "1" ]; then
    log "Repairing release channel to regular..."
    run_capture gcloud container clusters update hello-cluster "$(cluster_loc_args)" --release-channel=regular
    [ "$RC_CODE" -eq 0 ] || { rc_tail; rm -f "$tf"; die "Cluster release-channel repair failed"; }
    poll_cluster 600 || { rm -f "$tf"; die "Cluster not RUNNING after channel repair"; }
    poll_cluster_attr CHAN_OK "release channel REGULAR" \
      gcloud container clusters update hello-cluster "$(cluster_loc_args)" --release-channel=regular
    kv="$CLUSTER_KV"
  fi
  local initial current
  initial="$(printf '%s\n' "$kv" | kv_get INITIAL_NODES)"; current="$(printf '%s\n' "$kv" | kv_get CURRENT_NODES)"
  if [ -n "$initial" ] && [ "$initial" != "3" ] && [ -n "$current" ] && [ "$current" != "3" ]; then
    log "Resizing cluster to 3 nodes (initial=$initial current=$current)..."
    run_capture gcloud container clusters resize hello-cluster "$(cluster_loc_args)" ${pool_args[@]+"${pool_args[@]}"} --num-nodes=3 --quiet
    [ "$RC_CODE" -eq 0 ] || { rc_tail; warn "Cluster resize failed; continuing (autoscaling bounds are the enforced attributes)."; }
    poll_cluster 600 || { rm -f "$tf"; die "Cluster not RUNNING after resize"; }
    fetch_json_retry gcloud container clusters describe hello-cluster "$(cluster_loc_args)" --format=json \
      || { rm -f "$tf"; die "Cluster not readable after resize"; }
    printf '%s' "$FETCH_JSON" >"$tf"; kv="$(py_verdict cluster "$tf")"
  if verdict_parse_failed "$kv"; then
    warn "Cluster describe raw head:"; head -c 300 "$tf" >&2; echo >&2; rm -f "$tf"
    die "Cluster describe JSON parse failed (see above)"
  fi
  elif [ -n "$current" ] && [ "$current" != "3" ]; then
    warn "Cluster current node count is $current (initial ${initial:-unknown}); autoscaler drift is expected, not resizing."
  fi
  [ "$(printf '%s\n' "$kv" | kv_get AUTO_OK)" = "1" ] || { rm -f "$tf"; die "Cluster autoscaling still not min=2/max=6 after repair"; }
  [ "$(printf '%s\n' "$kv" | kv_get CHAN_OK)" = "1" ] || { rm -f "$tf"; die "Cluster release channel still not REGULAR after repair"; }
  rm -f "$tf"
  log "Cluster hello-cluster verified (RUNNING, location $ZONE, regular channel, autoscaling 2-6)"
  # Credentials + namespaces
  run_capture gcloud container clusters get-credentials hello-cluster "$(cluster_loc_args)"
  if [ "$RC_CODE" -ne 0 ]; then
    rc_tail
    if is_arg_error "$RC_ERR"; then
      log "get-credentials rejected $(cluster_loc_args); retrying with --location=$CLUSTER_LOC_VAL..."
      run_capture gcloud container clusters get-credentials hello-cluster --location="$CLUSTER_LOC_VAL"
      [ "$RC_CODE" -eq 0 ] || { rc_tail; die "get-credentials failed"; }
    else
      die "get-credentials failed"
    fi
  fi
  probe_kubectl
  log "kubectl context: $(kubectl config current-context 2>/dev/null || echo unknown)"
  local ns
  for ns in prod dev; do
    run_capture kubectl create namespace "$ns" --dry-run=client -o yaml
    [ "$RC_CODE" -eq 0 ] || { rc_tail; die "Namespace manifest render failed: $ns"; }
    local manifest="$RC_OUT"
    run_capture kubectl apply -f - <<<"$manifest"
    [ "$RC_CODE" -eq 0 ] || { rc_tail; die "Namespace apply failed: $ns"; }
    local start=$SECONDS deadline=$((SECONDS + 120)) phase=""
    while [ $SECONDS -lt $deadline ]; do
      run_capture kubectl get namespace "$ns" -o jsonpath='{.status.phase}'
      if [ "$RC_CODE" -eq 0 ]; then
        phase="$(normalize_state "$RC_OUT")"
        [ "$phase" = "ACTIVE" ] && break
      else
        warn "kubectl get namespace $ns failed: $(printf '%s' "${RC_ERR:-$RC_OUT}" | head -n 1)"
      fi
      log "Waiting for namespace $ns Active (phase=${phase:-unknown}, elapsed $((SECONDS - start))s)..."
      sleep 10
    done
    [ "$phase" = "ACTIVE" ] || die "Namespace $ns not Active after 120s (phase=${phase:-unknown})"
    log "Namespace $ns Active"
  done
  # Node readiness is gated, not just logged: RUNNING + namespaces Active do
  # not prove the node pool is serving.
  poll_nodes_ready 2 "$NODE_POLL_TIMEOUT" "$NODE_POLL_INTERVAL" \
    || die "Cluster nodes not Ready (>=2) after ${NODE_POLL_TIMEOUT}s (node list above). Wait for the node pool to settle, then rerun."
  log "Nodes: $(kubectl get nodes --no-headers 2>/dev/null | grep -c ' Ready ' || true) Ready (gate passed)"
}

# ---------- sample code + build configs ----------

yaml_config_check() { # file -> prints k=v lines (STEPS, STEP_NAMES, REGISTRY, IMAGES, HAS_VERSION, VERSION_FORM, VERSION_OK, STALE_ZONES, PLACEHOLDERS)
  python3 - "$1" "$APP_VERSION" "$REGION" "$ZONE" <<'PYEOF'
import re, sys
path, version, region, zone = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
text = open(path).read()
ph = re.findall(r"<[^>\n]+>", text)
bare = re.findall(r"(?<![A-Za-z0-9_${])PROJECT_ID(?![A-Za-z0-9_}])|\bYOUR_[A-Z_]+\b", text)
print("PLACEHOLDERS=%s" % (",".join(sorted(set(ph + bare))) if (ph or bare) else ""))
print("HAS_VERSION=%s" % ("1" if version in text else "0"))
try:
    import yaml
    doc = yaml.safe_load(text)
    print("YAML_OK=1")
    steps = (doc or {}).get("steps") or []
    print("STEPS=%d" % len(steps))
    print("STEP_NAMES=%s" % "|".join(str(s.get("name", "")) for s in steps if isinstance(s, dict)))
except ImportError:
    print("YAML_OK=unavailable"); print("STEPS="); print("STEP_NAMES=")
except Exception as e:
    print("YAML_OK=0"); print("YAML_ERR=%s" % str(e)[:200]); print("STEPS="); print("STEP_NAMES=")
imgs = re.findall(r"(?:gcr\.io|[a-z0-9-]+-docker\.pkg\.dev)/[^\s\"']+", text)
# Cloud Build builder images are not the app image; exclude them from
# registry detection or every config looks like it targets gcr.io.
imgs = [i for i in imgs if not re.match(r"gcr\.io/(cloud-builders|cloud-builders-community|google\.com)/", i)]
print("IMAGES=%s" % ",".join(sorted(set(imgs))))
reg = "none"
if any(i.startswith("gcr.io") for i in imgs) and any("docker.pkg.dev" in i for i in imgs): reg = "mixed"
elif any(i.startswith("gcr.io") for i in imgs): reg = "gcr.io"
elif any("docker.pkg.dev" in i for i in imgs): reg = "artifact-registry"
print("REGISTRY=%s" % reg)
bad_region = [i for i in imgs if "docker.pkg.dev" in i and not i.startswith(region + "-docker.pkg.dev")]
print("AR_REGION_OK=%s" % ("0" if bad_region else "1"))
print("MENTIONS_CLUSTER=%s" % ("1" if "hello-cluster" in text else "0"))
# Version form: literal v1.0, a Cloud Build substitution reference, the part-2
# v2.0 state (part-1 rerun after part 2), some other image tag, or none.
subst = re.search(r"\$\{?_?(VERSION|IMAGE_TAG|APP_VERSION|TAG)(?![A-Za-z0-9_])\}?", text)
tagged = [i for i in imgs if ":" in i.rsplit("/", 1)[-1]]
if version in text: vform = "literal"
elif "v2.0" in text: vform = "v2.0-part2"
elif subst: vform = "substitution"
elif tagged: vform = "other-tag"
else: vform = "none"
print("VERSION_FORM=%s" % vform)
print("VERSION_OK=%s" % ("1" if vform in ("literal", "v2.0-part2", "substitution") else "0"))
print("TAGGED_IMAGES=%s" % ",".join(sorted(set(tagged))))
# Stale zone literals baked in by a previous run/instance (resume guard).
zones_found = sorted(set(re.findall(r"\b[a-z]+-[a-z]+[0-9]+-[a-z]\b", text)))
print("STALE_ZONES=%s" % ",".join(z for z in zones_found if z != zone))
PYEOF
}

canonicalise_config() { # file ; replaces known placeholders, prints counts
  python3 - "$1" "$REGION" "$ZONE" "$PROJECT_ID" "$APP_VERSION" <<'PYEOF'
import re, sys
path, region, zone, proj, version = sys.argv[1:6]
text = open(path).read()
subs = [
    (r"<your-region>", region), (r"<region>", region), (r"\bYOUR_REGION\b", region),
    (r"<your-zone>", zone), (r"<zone>", zone), (r"\bYOUR_ZONE\b", zone),
    (r"<your-version>", version), (r"<version>", version),
    (r"<your-image-version>", version), (r"<image-version>", version),
    (r"<your-project-id>", proj), (r"<project-id>", proj),
    (r"<your-project>", proj), (r"<project>", proj),
    (r"<PROJECT_ID>", proj), (r"<your-project_id>", proj),
    (r"<your-repository>", "my-repository"), (r"<repository>", "my-repository"),
    # Uppercase / YOUR_* family (the placeholder gate catches these spellings,
    # so canonicalise must replace them too, not just the lowercase forms)
    (r"<REGION>", region), (r"<ZONE>", zone),
    (r"<PROJECT-ID>", proj), (r"<PROJECT>", proj),
    (r"<VERSION>", version), (r"<IMAGE-TAG>", version), (r"<TAG>", version),
    (r"<REPOSITORY>", "my-repository"),
    (r"\bYOUR_PROJECT_ID\b", proj), (r"\bYOUR_PROJECT\b", proj),
    (r"\bYOUR_VERSION\b", version), (r"\bYOUR_IMAGE_TAG\b", version),
    (r"\bYOUR_TAG\b", version), (r"\bYOUR_REPOSITORY\b", "my-repository"),
]
total = 0
for pat, val in subs:
    text, n = re.subn(pat, val, text)
    if n: print("replaced %s x%d" % (pat, n)); total += n
# Bare PROJECT_ID token (not the $PROJECT_ID / ${PROJECT_ID} Cloud Build built-in)
text, n = re.subn(r"(?<![A-Za-z0-9_${])PROJECT_ID(?![A-Za-z0-9_}])", proj, text)
if n: print("replaced bare PROJECT_ID x%d" % n); total += n
# Generic pass: any remaining angle/YOUR_* placeholder whose name mentions a
# known concept gets the matching value, printed so a wrong guess is visible.
def _concept_value(name):
    low = name.lower()
    if "region" in low: return region
    if "zone" in low: return zone
    if "project" in low: return proj
    if "version" in low or "tag" in low: return version
    if "repositor" in low or "repo" in low: return "my-repository"
    return None
def _generic_angle(m):
    global total
    val = _concept_value(m.group(1))
    if val is None: return m.group(0)
    total += 1
    print("generic replaced <%s> -> %s" % (m.group(1), val))
    return val
text = re.sub(r"<([^>\n]+)>", _generic_angle, text)
def _generic_your(m):
    global total
    val = _concept_value(m.group(0))
    if val is None: return m.group(0)
    total += 1
    print("generic replaced %s -> %s" % (m.group(0), val))
    return val
text = re.sub(r"\bYOUR_[A-Z_]+\b", _generic_your, text)
# Log every placeholder-looking token that still remains, explicitly, so the
# gate downstream never has to fail silently on an unrecognised spelling.
remaining = sorted(set(re.findall(r"<[^>\n]+>", text) + re.findall(r"\bYOUR_[A-Z_]+\b", text)))
for tok in remaining:
    print("REMAINING placeholder-looking token (not replaced): %s" % tok)
# Stale project literal from a previous lab instance baked into the config
def _stale(m):
    return proj if m.group(0) != proj else m.group(0)
text, n = re.subn(r"qwiklabs-gcp-[0-9]+-[a-f0-9]+", _stale, text)
if n: print("normalised qwiklabs project literals x%d" % n); total += n
open(path, "w").write(text)
print("TOTAL_REPLACED=%d" % total)
PYEOF
}

sample_env_write() { # app_dir ; records which project/region/zone/version the tree was canonicalised for
  local app="$1"
  printf 'PROJECT_ID=%s\nREGION=%s\nZONE=%s\nAPP_VERSION=%s\n' "$PROJECT_ID" "$REGION" "$ZONE" "$APP_VERSION" >"$app/.gsp330-env" \
    || die "Could not write $app/.gsp330-env"
  log "Sample-app guard written: $app/.gsp330-env (project=$PROJECT_ID region=$REGION zone=$ZONE version=$APP_VERSION)"
}

sample_env_check() { # app_dir -> 0 marker matches detected values, 1 mismatch (printed), 2 no marker
  local app="$1" marker="$1/.gsp330-env" line k v mp="" mr="" mz="" mv=""
  [ -f "$marker" ] || return 2
  while IFS= read -r line; do
    k="${line%%=*}"; v="${line#*=}"
    case "$k" in
      PROJECT_ID) mp="$v" ;; REGION) mr="$v" ;; ZONE) mz="$v" ;; APP_VERSION) mv="$v" ;;
    esac
  done <"$marker"
  if [ "$mp" = "$PROJECT_ID" ] && [ "$mr" = "$REGION" ] && [ "$mz" = "$ZONE" ]; then
    log "Sample-app guard: .gsp330-env matches (project=$mp region=$mr zone=$mz version=${mv:-unknown})"
    return 0
  fi
  warn "Sample-app guard MISMATCH: .gsp330-env says project=${mp:-empty} region=${mr:-empty} zone=${mz:-empty} version=${mv:-empty}, detected project=$PROJECT_ID region=$REGION zone=$ZONE version=$APP_VERSION. Re-canonicalising the tree for the detected values; stale literals are checked loudly below."
  return 1
}

report_registry_align() { # file kv ; prints every image ref; gcr.io refs get an explicit ALIGN line (never silently rewritten)
  local f="$1" kv="$2" reg imgs img
  reg="$(printf '%s\n' "$kv" | kv_get REGISTRY)"
  imgs="$(printf '%s\n' "$kv" | kv_get IMAGES)"
  log "Image refs found in $f:"
  if [ -n "$imgs" ]; then
    printf '%s\n' "$imgs" | tr ',' '\n' | while IFS= read -r img; do [ -n "$img" ] && log "  image ref: $img"; done
  else
    log "  (none)"
  fi
  case "$reg" in
    gcr.io|mixed)
      REGISTRY_ALIGN_NEEDED=1
      REGISTRY_ALIGN_DETAIL="${REGISTRY_ALIGN_DETAIL:+$REGISTRY_ALIGN_DETAIL; }$f registry=$reg refs=$imgs"
      warn "ALIGN: $f still points image refs at gcr.io, while this script created Artifact Registry repo my-repository (${REGION}-docker.pkg.dev/${PROJECT_ID}/my-repository). The checker may expect Artifact Registry refs. Do NOT click Check yet: read the Task 1/3 registry wording in your lab text and report it; the script does not silently rewrite registry refs."
      ;;
    none) warn "No image reference found in $f; check the config against your lab text." ;;
  esac
}

ensure_sample_code() {
  local app="$HOME/sample-app"
  mkdir -p "$app"
  local complete=0 nfiles=0
  nfiles="$(find "$app" -type f -not -path '*/.git/*' 2>/dev/null | wc -l | tr -d ' ')"
  if [ -f "$app/cloudbuild.yaml" ] && [ -f "$app/cloudbuild-dev.yaml" ] && [ -f "$app/Dockerfile" ] && [ "${nfiles:-0}" -ge 4 ]; then
    complete=1
  fi
  if [ "$complete" -eq 1 ]; then
    log "Resume: sample-app code already present ($nfiles files)"
    local guard_rc=0
    sample_env_check "$app"; guard_rc=$?
    if [ "$guard_rc" -eq 1 ]; then
      log "Resume guard: tree was canonicalised for different values; re-canonicalising below (stale literals die loudly)."
    elif [ "$guard_rc" -eq 2 ]; then
      log "Resume guard: no .gsp330-env marker yet (pre-fix6 tree); canonicalising and writing one."
    fi
  else
    local tmp; tmp="$(mktemp -d)"
    if has_cmd gcloud storage cp; then
      log "Storage route: CLI 'gcloud storage cp'"
      run_capture gcloud storage cp -r "gs://spls/gsp330/sample-app/*" "$tmp/"
      [ "$RC_CODE" -eq 0 ] || { rc_tail; rm -rf "$tmp"; die "Sample code copy failed (gcloud storage)"; }
    elif gsutil_version_ok; then
      log "Storage route: gsutil fallback (version banner verified)"
      run_capture gsutil cp -r "gs://spls/gsp330/sample-app/*" "$tmp/"
      [ "$RC_CODE" -eq 0 ] || { rc_tail; rm -rf "$tmp"; die "Sample code copy failed (gsutil)"; }
    else
      rm -rf "$tmp"; die "Neither 'gcloud storage' nor gsutil is available to fetch sample code"
    fi
    # Normalise layout: shallowest dir holding cloudbuild.yaml becomes app root.
    local root=""
    root="$(find "$tmp" -name cloudbuild.yaml -printf '%h\n' 2>/dev/null | awk '{print length, $0}' | sort -n | head -n 1 | cut -d' ' -f2-)"
    [ -n "$root" ] || { find "$tmp" -type f | head -n 30 >&2; rm -rf "$tmp"; die "cloudbuild.yaml not found in downloaded sample code (listing above)"; }
    cp -a "$root/." "$app/" || { rm -rf "$tmp"; die "Could not stage sample code into $app"; }
    rm -rf "$tmp"
    log "Sample code staged at $app"
  fi
  [ -f "$app/cloudbuild.yaml" ] || die "sample-app/cloudbuild.yaml missing"
  [ -f "$app/cloudbuild-dev.yaml" ] || die "sample-app/cloudbuild-dev.yaml missing"
  [ -f "$app/Dockerfile" ] || die "sample-app/Dockerfile missing (sample copy incomplete)"
  log "Sample files:"
  ( cd "$app" && find . -type f -not -path './.git/*' | sort | head -n 40 )
  log "Dockerfile ENTRYPOINT (read-only, never rewritten): $(grep -i '^ENTRYPOINT' "$app/Dockerfile" || echo 'none found')"
  local f kv
  for f in "$app/cloudbuild.yaml" "$app/cloudbuild-dev.yaml"; do
    log "Canonicalising placeholders in $f:"
    canonicalise_config "$f" || die "Placeholder canonicalise failed for $f"
    kv="$(yaml_config_check "$f")"
    local ph; ph="$(printf '%s\n' "$kv" | kv_get PLACEHOLDERS)"
    if [ -n "$ph" ]; then
      warn "Remaining placeholder-looking tokens in $f: $ph"
      grep -n "<[^>]*>" "$f" >&2 || true
      grep -n "YOUR_[A-Z_]*" "$f" >&2 || true
      die "Unresolved placeholders remain in $f: $ph (lines above). Align with your lab text, then rerun."
    fi
    local stale_zones; stale_zones="$(printf '%s\n' "$kv" | kv_get STALE_ZONES)"
    if [ -n "$stale_zones" ]; then
      warn "Stale zone literal(s) in $f (lab zone is $ZONE): $stale_zones"
      grep -nE "$(printf '%s' "$stale_zones" | tr ',' '|')" "$f" >&2 || true
      die "Build config $f carries stale zone literal(s) $stale_zones from a previous run/instance (lines above); the trigger would deploy against the wrong zone. Fix the zone to $ZONE in $f (or delete ~/sample-app and rerun for a fresh download), then rerun."
    fi
    local yok; yok="$(printf '%s\n' "$kv" | kv_get YAML_OK)"
    if [ "$yok" = "0" ]; then
      warn "YAML parse error in $f: $(printf '%s\n' "$kv" | kv_get YAML_ERR)"; cat "$f" >&2
      die "Build config $f is not valid YAML"
    fi
    [ "$yok" = "unavailable" ] && warn "PyYAML unavailable; YAML structure check skipped for $f (trigger create will validate)."
    local steps; steps="$(printf '%s\n' "$kv" | kv_get STEPS)"
    if [ -n "$steps" ] && [ "$steps" = "0" ]; then die "Build config $f has no steps"; fi
    local vform; vform="$(printf '%s\n' "$kv" | kv_get VERSION_FORM)"
    case "$vform" in
      literal) log "$f: version form matched: literal $APP_VERSION" ;;
      substitution) log "$f: version form matched: Cloud Build substitution reference (value supplied at trigger run time); accepting without a literal $APP_VERSION" ;;
      v2.0-part2) log "$f: version form matched: v2.0 (part-2 state detected; this is a part-1 rerun after part 2, skipping the $APP_VERSION gate)" ;;
      other-tag)
        warn "$f: no $APP_VERSION reference, but image tag(s) exist: $(printf '%s\n' "$kv" | kv_get TAGGED_IMAGES). Continuing; align the version with your lab text if Task 2/3 fails."
        grep -nE 'gcr\.io|docker\.pkg\.dev' "$f" >&2 || true
        ;;
      *) die "Build config $f references no version and no tagged image after canonicalise (version form: ${vform:-unknown}). Check the version string in your lab text (script assumes $APP_VERSION), then rerun." ;;
    esac
    [ "$(printf '%s\n' "$kv" | kv_get AR_REGION_OK)" = "1" ] \
      || die "Build config $f targets an Artifact Registry region other than $REGION: $(printf '%s\n' "$kv" | kv_get IMAGES)"
    local reg; reg="$(printf '%s\n' "$kv" | kv_get REGISTRY)"
    log "$f: steps=${steps:-unknown} registry=$reg images=$(printf '%s\n' "$kv" | kv_get IMAGES)"
    report_registry_align "$f" "$kv"
    [ "$(printf '%s\n' "$kv" | kv_get MENTIONS_CLUSTER)" = "1" ] \
      || warn "$f does not mention hello-cluster; check its deploy step against your lab text."
  done
  sample_env_write "$app"
  log "cloudbuild.yaml:"; cat "$app/cloudbuild.yaml"
  log "cloudbuild-dev.yaml:"; cat "$app/cloudbuild-dev.yaml"
}

# ---------- git push ----------

gitea_askpass() { # prints path to a 700 askpass file (password never in argv/URL)
  local ap; ap="$(mktemp)"; printf '#!/bin/sh\necho %s\n' "$GITEA_PASS" >"$ap"; chmod 700 "$ap"; printf '%s' "$ap"
}

remote_sha() { # branch -> prints sha or empty (authenticated ls-remote via askpass)
  local branch="$1" ap; ap="$(gitea_askpass)"
  GIT_ASKPASS="$ap" GIT_TERMINAL_PROMPT=0 git ls-remote "http://${GITEA_USER}@${GIT_SERVER_IP}:3000/${GITEA_USER}/sample-app.git" "refs/heads/$branch" 2>/dev/null \
    | awk -v ref="refs/heads/$branch" '$2 == ref {print $1}' | head -n 1
  rm -f "$ap"
}

push_branch() { # branch
  local branch="$1"
  local ap; ap="$(gitea_askpass)"
  run_capture env GIT_ASKPASS="$ap" GIT_TERMINAL_PROMPT=0 git push -u "http://${GITEA_USER}@${GIT_SERVER_IP}:3000/${GITEA_USER}/sample-app.git" "$branch"
  rm -f "$ap"
  if [ "$RC_CODE" -ne 0 ]; then
    rc_tail
    if grep -qiE 'non-fast-forward|fetch first|rejected' <<<"$RC_ERR"; then
      die "git push $branch rejected as non-fast-forward: the Gitea branch diverged. Inspect the repo in the Gitea UI; do not force-push blindly."
    fi
    die "git push $branch failed"
  fi
  local local_sha remote
  local_sha="$(git rev-parse "refs/heads/$branch")"
  remote="$(remote_sha "$branch")"
  [ -n "$remote" ] || die "Remote branch $branch not found after push"
  [ "$remote" = "$local_sha" ] || die "Remote $branch sha $remote != local $local_sha after push"
  log "Remote $branch verified at $local_sha"
}

ensure_git_push() {
  local app="$HOME/sample-app"
  cd "$app" || die "Cannot cd $app"
  if [ -d .git ]; then log "Resume: git repo already initialized"; else git init >/dev/null || die "git init failed"; fi
  # Keep the local resume guard out of the pushed repo (info/exclude is local-only).
  if [ -d .git/info ] && ! grep -qx '.gsp330-env' .git/info/exclude 2>/dev/null; then
    printf '.gsp330-env\n' >>.git/info/exclude || warn "Could not add .gsp330-env to .git/info/exclude; it may be committed (harmless)."
  fi
  local want_url="http://${GIT_SERVER_IP}:3000/${GITEA_USER}/sample-app.git"
  local cur_url; cur_url="$(git remote get-url origin 2>/dev/null || true)"
  if [ -z "$cur_url" ]; then
    git remote add origin "$want_url" || die "git remote add failed"
  elif [ "$cur_url" != "$want_url" ]; then
    log "Correcting origin URL ($cur_url -> $want_url)"
    git remote set-url origin "$want_url" || die "git remote set-url failed"
  fi
  # master: reuse existing, else rename current, else create (never rename dev away)
  if git show-ref --verify --quiet refs/heads/master; then
    run_capture git checkout master
    [ "$RC_CODE" -eq 0 ] || { rc_tail; die "git checkout master failed (stderr above)"; }
  elif git rev-parse --verify HEAD >/dev/null 2>&1; then
    git branch -m master || die "git branch -m master failed"
  else
    git checkout -b master >/dev/null 2>&1 || die "git checkout -b master failed"
  fi
  git add .
  if git diff --cached --quiet; then
    log "No changes to commit on master"
  else
    git commit -m "initial commit" >/dev/null || die "git commit failed"
  fi
  git rev-parse --verify refs/heads/master >/dev/null 2>&1 || die "master has no commit after commit step"
  push_branch master
  # dev: create from master, fast-forward if behind, preserve if diverged
  if git show-ref --verify --quiet refs/heads/dev; then
    git checkout dev >/dev/null 2>&1 || die "git checkout dev failed"
    if git merge-base --is-ancestor dev master; then
      if [ "$(git rev-parse dev)" != "$(git rev-parse master)" ]; then
        git merge --ff-only master >/dev/null || die "git fast-forward dev failed"
        log "dev fast-forwarded to master"
      fi
    else
      warn "dev has diverged from master (dev=$(git rev-parse --short dev) master=$(git rev-parse --short master)); leaving dev untouched."
    fi
  else
    git checkout -b dev master >/dev/null 2>&1 || die "git checkout -b dev failed"
  fi
  push_branch dev
  log "Remote branches verified: master + dev"
}

# ---------- Cloud Build triggers ----------

trigger_fetch() { # name -> FETCH_JSON + TRIGGER_REGION_USED; 0 ok 1 absent 2 error
  local name="$1"
  if fetch_json gcloud builds triggers describe "$name" --region="$REGION" --format=json; then
    TRIGGER_REGION_USED="$REGION"; return 0
  fi
  if [ "$FETCH_STATE" -eq 2 ] && { is_arg_error "$RC_ERR" || is_arg_error "$RC_OUT"; }; then
    warn "Trigger describe rejected --region; trying the global region..."
  else
    [ "$FETCH_STATE" -eq 1 ] || return 2
  fi
  if fetch_json gcloud builds triggers describe "$name" --format=json; then
    TRIGGER_REGION_USED="global"
    warn "Trigger $name found in global region (script creates regional in $REGION); verifying attributes."
    return 0
  fi
  [ "$FETCH_STATE" -eq 1 ] && return 1
  return 2
}

trigger_verdict_ok() { # name cfg -> 0 ok, 1 bad attributes/absent (repairable), 2 unreadable (fetch/parse failure; NEVER repair by deleting)
  local name="$1" cfg="$2" tf kv cfg_kv steps step_names images frc=0
  tf="$(mktemp)"
  cfg_kv="$(yaml_config_check "$cfg")"
  steps="$(printf '%s\n' "$cfg_kv" | kv_get STEPS)"
  step_names="$(printf '%s\n' "$cfg_kv" | kv_get STEP_NAMES)"
  images="$(printf '%s\n' "$cfg_kv" | kv_get IMAGES)"
  TRIGGER_ABSENT=0
  trigger_fetch "$name"; frc=$?
  if [ "$frc" -eq 2 ]; then
    warn "Trigger $name verdict UNREADABLE: describe failed for a non-not-found reason (stderr above). Refusing to treat this as bad attributes."
    rm -f "$tf"; return 2
  fi
  if [ "$frc" -eq 1 ]; then
    TRIGGER_ABSENT=1
    warn "Trigger $name verdict: trigger absent on re-fetch (may still be propagating)"
    rm -f "$tf"; return 1
  fi
  printf '%s' "$FETCH_JSON" >"$tf"
  kv="$(py_verdict trigger "$tf" "$TRIGGER_SA_EMAIL" "$steps" "$step_names" "$images" "$PROJECT_ID")"
  if verdict_parse_failed "$kv"; then
    warn "Trigger $name verdict UNREADABLE: describe JSON parse failed. Raw head:"; head -c 300 "$tf" >&2; echo >&2; rm -f "$tf"; return 2
  fi
  rm -f "$tf"
  log "Trigger $name: region=$TRIGGER_REGION_USED sa=$(printf '%s\n' "$kv" | kv_get SA) steps=$(printf '%s\n' "$kv" | kv_get STEPS) (config steps=${steps:-unknown}) step_names=$(printf '%s\n' "$kv" | kv_get STEP_NAMES) images=$(printf '%s\n' "$kv" | kv_get IMAGES)"
  [ "$(printf '%s\n' "$kv" | kv_get HAS_BUILD)" = "1" ] || { warn "Trigger $name has no inline build steps"; return 1; }
  [ "$(printf '%s\n' "$kv" | kv_get SA_OK)" = "1" ] || { warn "Trigger $name service account mismatch (want projects/$PROJECT_ID/serviceAccounts/$TRIGGER_SA_EMAIL)"; return 1; }
  [ "$(printf '%s\n' "$kv" | kv_get STEPS_OK)" = "1" ] || { warn "Trigger $name step count differs from $cfg (trigger=$(printf '%s\n' "$kv" | kv_get STEPS) config=${steps:-unknown})"; return 1; }
  [ "$(printf '%s\n' "$kv" | kv_get STEP_NAMES_OK)" = "1" ] || { warn "Trigger $name step names differ from $cfg (trigger=$(printf '%s\n' "$kv" | kv_get STEP_NAMES) config=$step_names)"; return 1; }
  [ "$(printf '%s\n' "$kv" | kv_get IMAGES_OK)" = "1" ] || { warn "Trigger $name image refs differ from $cfg (trigger=$(printf '%s\n' "$kv" | kv_get IMAGES) config=$images)"; return 1; }
  return 0
}

trigger_verdict_poll() { # name cfg label -> 0 verified; dies after TRIGGER_POLL_ROUNDS rounds (rc2 unreadable dies with diagnostics, never deletes)
  local name="$1" cfg="$2" label="$3"
  local round=0 start=$SECONDS vrc=1
  while [ "$round" -lt "$TRIGGER_POLL_ROUNDS" ]; do
    round=$((round + 1))
    trigger_verdict_ok "$name" "$cfg"; vrc=$?
    if [ "$vrc" -eq 0 ]; then
      log "Trigger $name verified ($label, round $round/$TRIGGER_POLL_ROUNDS, elapsed $((SECONDS - start))s)"
      return 0
    fi
    if [ "$vrc" -eq 2 ]; then
      warn "Trigger $name unreadable on round $round/$TRIGGER_POLL_ROUNDS ($label, elapsed $((SECONDS - start))s); re-fetching..."
    else
      warn "Trigger $name not verified on round $round/$TRIGGER_POLL_ROUNDS ($label, elapsed $((SECONDS - start))s); re-fetching..."
    fi
    [ "$round" -lt "$TRIGGER_POLL_ROUNDS" ] && sleep "$TRIGGER_POLL_INTERVAL"
  done
  if [ "$vrc" -eq 2 ]; then
    die "Trigger $name UNREADABLE after $TRIGGER_POLL_ROUNDS verdict rounds ($label, elapsed $((SECONDS - start))s): describe fetch/parse kept failing (diagnostics above). Refusing to delete or recreate on an unreadable verdict. Check 'gcloud builds triggers describe $name --region=$REGION' manually, then rerun."
  fi
  die "Trigger $name not verified after $TRIGGER_POLL_ROUNDS verdict rounds ($label, elapsed $((SECONDS - start))s; last verdict reasons above)"
}

rest_create_trigger() { # name cfg
  local name="$1" cfg="$2"
  warn "REST fallback: POST https://cloudbuild.googleapis.com/v1/projects/$PROJECT_ID/locations/$REGION/triggers"
  python3 - "$cfg" "$name" <<'PYEOF'
import json, os, subprocess, sys, urllib.error, urllib.request
cfg, name = sys.argv[1], sys.argv[2]
try:
    import yaml
except ImportError:
    sys.exit("PyYAML unavailable for REST fallback")
build = yaml.safe_load(open(cfg))
if not isinstance(build, dict) or not build.get("steps"):
    sys.exit("build config has no steps")
# YAML coerces unquoted scalars (e.g. _VERSION: 1.0 -> float); the API expects
# strings for substitutions, step args and env entries, so coerce scalars.
def _s(v):
    if isinstance(v, bool): return "true" if v else "false"
    if isinstance(v, (int, float)): return str(v)
    return v
subs = build.get("substitutions")
if isinstance(subs, dict):
    build["substitutions"] = {str(k): _s(v) for k, v in subs.items()}
for _step in build.get("steps") or []:
    if isinstance(_step, dict):
        for _key in ("args", "env"):
            if isinstance(_step.get(_key), list):
                _step[_key] = [_s(v) for v in _step[_key]]
token = subprocess.check_output(["gcloud", "auth", "print-access-token"]).decode().strip()
proj = os.environ["PROJECT_ID"]; region = os.environ["REGION"]
sa = os.environ["TRIGGER_SA_EMAIL"]
body = {"name": name, "build": build,
        "serviceAccount": "projects/%s/serviceAccounts/%s" % (proj, sa)}
payload = json.dumps(body).encode()
json.loads(payload)  # parse test before sending
req = urllib.request.Request(
    "https://cloudbuild.googleapis.com/v1/projects/%s/locations/%s/triggers" % (proj, region),
    data=payload, method="POST",
    headers={"Authorization": "Bearer %s" % token, "Content-Type": "application/json"})
try:
    resp = urllib.request.urlopen(req, timeout=30).read().decode()
except urllib.error.HTTPError as e:
    body = e.read().decode()
    print("HTTP %s: %s" % (e.code, body[:1000]), file=sys.stderr)
    if e.code == 409:
        print("trigger already exists (409); the verdict gate decides")
        sys.exit(0)
    sys.exit(3)
data = json.loads(resp)
if isinstance(data, list):
    data = next((e for e in data if isinstance(e, dict)), {})
if not isinstance(data, dict):
    print("unexpected trigger create response shape: %s" % str(data)[:500], file=sys.stderr)
    sys.exit(3)
if data.get("error"):
    print("API error: %s" % json.dumps(data["error"])[:1000], file=sys.stderr)
    sys.exit(3)
print("created trigger id=%s name=%s" % (data.get("id", "?"), data.get("name", "?")))
PYEOF
}

ensure_trigger() { # name cfg
  local name="$1" cfg="$2" rc
  # Trigger SA must exist before create (PROJECT_NUMBER sanity)
  run_capture gcloud iam service-accounts describe "$TRIGGER_SA_EMAIL" --format='value(email)'
  if [ "$RC_CODE" -ne 0 ]; then
    rc_tail
    die "Trigger service account $TRIGGER_SA_EMAIL not found; PROJECT_NUMBER may be wrong."
  fi
  trigger_fetch "$name"; rc=$?
  if [ "$rc" -eq 0 ]; then
    local vrc=1 vround=0 vstart=$SECONDS
    trigger_verdict_ok "$name" "$cfg"; vrc=$?
    # Unreadable verdicts get bounded re-fetches; they never fall into the
    # repair/delete path below.
    while [ "$vrc" -eq 2 ] && [ "$vround" -lt "$TRIGGER_POLL_ROUNDS" ]; do
      vround=$((vround + 1))
      warn "Trigger $name verdict unreadable (retry $vround/$TRIGGER_POLL_ROUNDS, elapsed $((SECONDS - vstart))s); re-fetching..."
      sleep "$TRIGGER_POLL_INTERVAL"
      trigger_verdict_ok "$name" "$cfg"; vrc=$?
    done
    if [ "$vrc" -eq 2 ]; then
      die "Trigger $name exists but its verdict is UNREADABLE (describe fetch/parse failure, diagnostics above). Refusing to delete or recreate it on an unreadable verdict. Check 'gcloud builds triggers describe $name --region=$REGION' manually, then rerun."
    fi
    if [ "$vrc" -eq 0 ]; then log "Resume: trigger $name verified"; return 0; fi
    if [ "$TRIGGER_ABSENT" -eq 1 ]; then
      warn "Trigger $name vanished between fetches; treating as absent and creating it..."
      rc=1
    else
    warn "Trigger $name exists but failed verdict; repairing..."
    local region_args=()
    [ "$TRIGGER_REGION_USED" != "global" ] && region_args=(--region="$TRIGGER_REGION_USED")
    if has_flag --inline-config gcloud builds triggers update manual; then
      log "Trigger repair route: 'gcloud builds triggers update manual --inline-config'"
      run_capture gcloud builds triggers update manual "$name" ${region_args[@]+"${region_args[@]}"} \
        --inline-config="$cfg" \
        --service-account="projects/${PROJECT_ID}/serviceAccounts/${TRIGGER_SA_EMAIL}"
      if [ "$RC_CODE" -ne 0 ]; then
        if is_arg_error "$RC_ERR" || is_arg_error "$RC_OUT"; then
          warn "Trigger update rejected an argument (stderr above); deleting and recreating $name..."
          run_capture gcloud builds triggers delete "$name" ${region_args[@]+"${region_args[@]}"} --quiet
          [ "$RC_CODE" -eq 0 ] || { rc_tail; die "Trigger delete failed: $name"; }
          rc=1
        else
          rc_tail; die "Trigger update failed: $name"
        fi
      fi
    else
      log "No trigger update route; deleting and recreating $name..."
      run_capture gcloud builds triggers delete "$name" ${region_args[@]+"${region_args[@]}"} --quiet
      [ "$RC_CODE" -eq 0 ] || { rc_tail; die "Trigger delete failed: $name"; }
      rc=1
    fi
    if [ "$rc" -eq 0 ]; then
      trigger_verdict_poll "$name" "$cfg" "after update"
      log "Trigger $name repaired and verified"; return 0
    fi
    fi
  elif [ "$rc" -eq 2 ]; then
    die "Trigger describe failed for a non-not-found reason (see stderr above)"
  fi
  # Create path
  if has_flag --inline-config gcloud builds triggers create manual; then
    log "Trigger route: CLI 'gcloud builds triggers create manual --inline-config'"
    local create_args=(gcloud builds triggers create manual
      --name="$name"
      --inline-config="$cfg"
      --service-account="projects/${PROJECT_ID}/serviceAccounts/${TRIGGER_SA_EMAIL}")
    if has_flag --region gcloud builds triggers create manual; then
      run_capture "${create_args[@]}" --region="$REGION"
      if [ "$RC_CODE" -ne 0 ] && ! is_already_exists "$RC_ERR" && ! is_already_exists "$RC_OUT" \
         && { is_arg_error "$RC_ERR" || is_arg_error "$RC_OUT"; }; then
        warn "Trigger create rejected --region (stderr above); retrying in the global region..."
        run_capture "${create_args[@]}"
      fi
    else
      log "Trigger create help has no --region token; creating in the global region."
      run_capture "${create_args[@]}"
    fi
    if [ "$RC_CODE" -eq 0 ]; then
      log "Trigger $name: created."
    elif is_already_exists "$RC_ERR" || is_already_exists "$RC_OUT"; then
      log "Trigger $name: already exists (resume)."
    else
      warn "Trigger $name: create FAILED (rc=$RC_CODE). stderr:"
      rc_tail
      die "Trigger $name create failed"
    fi
  else
    warn "CLI lacks 'triggers create manual --inline-config'."
    rest_create_trigger "$name" "$cfg" \
      || die "REST trigger create failed for $name; create it manually in Console > Cloud Build > Triggers (manual, region $REGION, inline config $cfg, SA $TRIGGER_SA_EMAIL), then rerun."
  fi
  trigger_verdict_poll "$name" "$cfg" "after create"
  log "Trigger verified: $name"
}

# ---------- main ----------

main() {
  log "GSP330 part 1 script $VERSION_MARKER (Tasks 1-3)"
  log "ALIGN ON LAB OPEN (compare with your lab text before trusting a green run):"
  log "  git-server VM pre-provisioned; Gitea user ${GITEA_USER}; repo sample-app (master+dev)"
  log "  cluster hello-cluster: zonal, Regular channel, 3 nodes, autoscaling 2-6; namespaces prod+dev"
  log "  Artifact Registry my-repository: docker, lab region, description 'Awesome Lab'"
  log "  build configs canonicalised to version $APP_VERSION; triggers sample-app-prod-deploy + sample-app-dev-deploy (manual, regional)"
  log "  WATCH: registry targeted by the sample configs is printed after download (AR vs gcr.io is never assumed)"
  probe_startup_tools
  detect_project
  detect_region_zone
  export TRIGGER_SA_EMAIL

  # ----- Task 1: APIs, IAM, git config, repo, cluster, namespaces -----
  ensure_api compute.googleapis.com
  ensure_api container.googleapis.com
  ensure_api cloudbuild.googleapis.com
  ensure_api artifactregistry.googleapis.com
  ensure_service_identity cloudbuild.googleapis.com || true
  ensure_iam_role "${PROJECT_NUMBER}@cloudbuild.gserviceaccount.com" "roles/container.developer" || true
  # The triggers run AS the compute default SA: grant it the build roles too
  # (warn-and-prove; builds surface any real permission failure).
  ensure_iam_role "$TRIGGER_SA_EMAIL" "roles/container.developer" || true
  ensure_iam_role "$TRIGGER_SA_EMAIL" "roles/artifactregistry.writer" || true

  git config --global user.name "Student" || die "git config user.name failed"
  git config --global user.email "student@qwiklabs.net" || die "git config user.email failed"
  log "Git configured: Student <student@qwiklabs.net>"

  ensure_ar_repo
  ensure_cluster

  # ----- Task 2: sample code -> git server (master + dev) -----
  detect_git_server
  ensure_sample_code
  ensure_gitea_repo
  ensure_git_push

  # ----- Task 3: Cloud Build triggers -----
  cd "$HOME/sample-app" || die "Cannot cd sample-app"
  ensure_trigger sample-app-prod-deploy cloudbuild.yaml
  ensure_trigger sample-app-dev-deploy cloudbuild-dev.yaml
  log "Final trigger gate:"
  local t
  for t in sample-app-prod-deploy sample-app-dev-deploy; do
    trigger_fetch "$t" || die "Final gate: trigger $t missing"
    log "  $t present (region=$TRIGGER_REGION_USED)"
  done
  log "Remote branches:"
  git ls-remote "http://${GIT_SERVER_IP}:3000/${GITEA_USER}/sample-app.git" 2>/dev/null | head -n 10 || true

  if [ "$REGISTRY_ALIGN_NEEDED" -eq 1 ]; then
    warn "ALIGN (final): image refs still point at gcr.io ($REGISTRY_ALIGN_DETAIL) while Task 1 created Artifact Registry repo my-repository. The checker may expect Artifact Registry refs — read the Task 1/3 registry wording in your lab text and report it BEFORE clicking Check. The script did not silently rewrite the refs."
  fi
  [ -n "$CHECK_WAIT_HINT" ] && warn "$CHECK_WAIT_HINT"
  log "Part 1 done ($VERSION_MARKER). Click 'Check my progress' for Tasks 1-3, then run gsp330-2.sh."
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
