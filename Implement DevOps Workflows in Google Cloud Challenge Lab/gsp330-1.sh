#!/bin/bash
# GSP330 Implement DevOps Workflows in Google Cloud: Challenge Lab - Part 1 (Tasks 1-3)
# VERSION: fix5-2026-12-18
# Aligned with focuses/13287 (Manual Last Updated November 20, 2026): dedicated Gitea
# git-server VM (no GitHub account), manual Cloud Build triggers created via CLI.
# fix3 audit patch: JSON verdicts + enforced read-backs, ALREADY_EXISTS resume,
# stderr-honest polls, placeholder gate, Gitea API read-back, git SHA gates.
# fix5 sweep (2026-12-18 live classes): list-wrapped describe JSON normalised in
# every verdict, parse failures strike/die with tail (never a destructive
# repair), trigger scope/flag variants fall back (global create, delete-recreate),
# autoscaling repair carries --node-pool, stdout error tails printed.
set -uo pipefail

VERSION_MARKER="fix5-2026-12-18"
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
        data = first_dict(data)
        sa_email = args[0] if args else ""
        want_steps = args[1] if len(args) > 1 else ""
        nm = str(data.get("name", ""))
        sa = str(data.get("serviceAccount", ""))
        build = data.get("build") or {}
        if not isinstance(build, dict): build = {}
        steps = build.get("steps") or []
        if not isinstance(steps, list): steps = []
        out("NAME", nm); out("SA", sa); out("STEPS", len(steps))
        out("SA_OK", "1" if (sa_email and sa.endswith(sa_email)) else "0")
        out("STEPS_OK", "1" if (want_steps == "" or str(len(steps)) == str(want_steps)) else "0")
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

# ---------- detection ----------

detect_project() {
  [ -n "$PROJECT_ID" ] || PROJECT_ID="$(gcloud config get-value project 2>/dev/null || true)"
  [ -n "$PROJECT_ID" ] || PROJECT_ID="${DEVSHELL_PROJECT_ID:-${GOOGLE_CLOUD_PROJECT:-}}"
  [ -n "$PROJECT_ID" ] || prompt_required PROJECT_ID "Project ID not auto-detected. Copy the Project ID from your lab panel: "
  [[ "$PROJECT_ID" =~ ^[a-z][a-z0-9-]*[a-z0-9]$ ]] || die "Invalid Project ID: '$PROJECT_ID'"
  export PROJECT_ID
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
  local start=$SECONDS deadline=$((SECONDS + 120))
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
  warn "API $api still not reading back enabled after 120s. Continuing; the first real call will print its own stderr."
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
    log "$label: installed gcloud rejects --condition; retrying without the flag..."
    run_capture "$@"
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
  local start=$SECONDS deadline=$((SECONDS + 120))
  while [ $SECONDS -lt $deadline ]; do
    iam_has_role "$member" "$role"; rc=$?
    if [ "$rc" -eq 0 ]; then
      log "IAM read back after $((SECONDS - start))s: $member has $role"; return 0
    fi
    log "Waiting for IAM propagation ($role for $member, elapsed $((SECONDS - start))s)..."
    sleep 10
  done
  warn "IAM role $role for $member not visible after 120s. Continuing; builds will surface any real error."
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

ensure_ar_repo() {
  local tf kv
  tf="$(mktemp)"
  if fetch_json gcloud artifacts repositories describe my-repository --location="$REGION" --format=json; then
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
  fetch_json gcloud artifacts repositories describe my-repository --location="$REGION" --format=json \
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
  [ "$(printf '%s\n' "$kv" | kv_get DESC_OK)" = "1" ] || warn "AR repo description still differs from 'Awesome Lab' (checker may or may not inspect it)"
  log "AR repo my-repository verified (docker, $REGION)"
}

# ---------- GKE cluster ----------

cluster_loc_args() { printf '%s=%s' "$CLUSTER_LOC_FLAG" "$CLUSTER_LOC_VAL"; }

discover_cluster() { # 0 exists (sets loc globals + FETCH_JSON), 1 absent, 2 error
  if fetch_json gcloud container clusters describe hello-cluster --zone="$ZONE" --format=json; then
    CLUSTER_LOC_FLAG="--zone"; CLUSTER_LOC_VAL="$ZONE"; return 0
  fi
  [ "$FETCH_STATE" -eq 1 ] || return 2
  if fetch_json gcloud container clusters describe hello-cluster --region="$REGION" --format=json; then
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
  fetch_json gcloud container clusters describe hello-cluster "$(cluster_loc_args)" --format=json \
    || { rm -f "$tf"; die "Cluster not readable for attribute verdict"; }
  printf '%s' "$FETCH_JSON" >"$tf"
  kv="$(py_verdict cluster "$tf")"
  if verdict_parse_failed "$kv"; then
    warn "Cluster describe raw head:"; head -c 300 "$tf" >&2; echo >&2; rm -f "$tf"
    die "Cluster describe JSON parse failed (see above)"
  fi
  log "Cluster verdict: status=$(printf '%s\n' "$kv" | kv_get STATUS) location=$(printf '%s\n' "$kv" | kv_get LOCATION) channel=$(printf '%s\n' "$kv" | kv_get CHANNEL) autoscaling=$(printf '%s\n' "$kv" | kv_get AUTOSCALING) min=$(printf '%s\n' "$kv" | kv_get MIN_NODES) max=$(printf '%s\n' "$kv" | kv_get MAX_NODES) initial=$(printf '%s\n' "$kv" | kv_get INITIAL_NODES) current=$(printf '%s\n' "$kv" | kv_get CURRENT_NODES)"
  if [ "$(printf '%s\n' "$kv" | kv_get LOCATION)" != "$ZONE" ]; then
    warn "Cluster location is $(printf '%s\n' "$kv" | kv_get LOCATION), lab zone is $ZONE. Continuing (checker may accept regional); align with your lab text if Task 1 fails."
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
  fi
  fetch_json gcloud container clusters describe hello-cluster "$(cluster_loc_args)" --format=json \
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
    fetch_json gcloud container clusters describe hello-cluster "$(cluster_loc_args)" --format=json \
      || { rm -f "$tf"; die "Cluster not readable after channel repair"; }
    printf '%s' "$FETCH_JSON" >"$tf"; kv="$(py_verdict cluster "$tf")"
  if verdict_parse_failed "$kv"; then
    warn "Cluster describe raw head:"; head -c 300 "$tf" >&2; echo >&2; rm -f "$tf"
    die "Cluster describe JSON parse failed (see above)"
  fi
  fi
  local initial current
  initial="$(printf '%s\n' "$kv" | kv_get INITIAL_NODES)"; current="$(printf '%s\n' "$kv" | kv_get CURRENT_NODES)"
  if [ -n "$initial" ] && [ "$initial" != "3" ] && [ -n "$current" ] && [ "$current" != "3" ]; then
    log "Resizing cluster to 3 nodes (initial=$initial current=$current)..."
    run_capture gcloud container clusters resize hello-cluster "$(cluster_loc_args)" ${pool_args[@]+"${pool_args[@]}"} --num-nodes=3 --quiet
    [ "$RC_CODE" -eq 0 ] || { rc_tail; warn "Cluster resize failed; continuing (autoscaling bounds are the enforced attributes)."; }
    poll_cluster 600 || { rm -f "$tf"; die "Cluster not RUNNING after resize"; }
    fetch_json gcloud container clusters describe hello-cluster "$(cluster_loc_args)" --format=json \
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
  log "Cluster hello-cluster verified (RUNNING, regular channel, autoscaling 2-6)"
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
  log "Nodes: $(kubectl get nodes --no-headers 2>/dev/null | grep -c ' Ready ' || true) Ready"
}

# ---------- sample code + build configs ----------

yaml_config_check() { # file -> prints k=v lines (STEPS, REGISTRY, IMAGES, HAS_VERSION, PLACEHOLDERS)
  python3 - "$1" "$APP_VERSION" "$REGION" <<'PYEOF'
import re, sys
path, version, region = sys.argv[1], sys.argv[2], sys.argv[3]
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
except ImportError:
    print("YAML_OK=unavailable"); print("STEPS=")
except Exception as e:
    print("YAML_OK=0"); print("YAML_ERR=%s" % str(e)[:200]); print("STEPS=")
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
]
total = 0
for pat, val in subs:
    text, n = re.subn(pat, val, text)
    if n: print("replaced %s x%d" % (pat, n)); total += n
# Bare PROJECT_ID token (not the $PROJECT_ID / ${PROJECT_ID} Cloud Build built-in)
text, n = re.subn(r"(?<![A-Za-z0-9_${])PROJECT_ID(?![A-Za-z0-9_}])", proj, text)
if n: print("replaced bare PROJECT_ID x%d" % n); total += n
# Stale project literal from a previous lab instance baked into the config
def _stale(m):
    return proj if m.group(0) != proj else m.group(0)
text, n = re.subn(r"qwiklabs-gcp-[0-9]+-[a-f0-9]+", _stale, text)
if n: print("normalised qwiklabs project literals x%d" % n); total += n
open(path, "w").write(text)
print("TOTAL_REPLACED=%d" % total)
PYEOF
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
  else
    local tmp; tmp="$(mktemp -d)"
    if has_cmd gcloud storage cp; then
      log "Storage route: CLI 'gcloud storage cp'"
      run_capture gcloud storage cp -r "gs://spls/gsp330/sample-app/*" "$tmp/"
      [ "$RC_CODE" -eq 0 ] || { rc_tail; rm -rf "$tmp"; die "Sample code copy failed (gcloud storage)"; }
    elif command -v gsutil >/dev/null 2>&1; then
      log "Storage route: gsutil fallback"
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
      grep -n "<[^>]*>" "$f" >&2 || true
      die "Unresolved placeholders remain in $f: $ph (lines above). Align with your lab text, then rerun."
    fi
    local yok; yok="$(printf '%s\n' "$kv" | kv_get YAML_OK)"
    if [ "$yok" = "0" ]; then
      warn "YAML parse error in $f: $(printf '%s\n' "$kv" | kv_get YAML_ERR)"; cat "$f" >&2
      die "Build config $f is not valid YAML"
    fi
    [ "$yok" = "unavailable" ] && warn "PyYAML unavailable; YAML structure check skipped for $f (trigger create will validate)."
    local steps; steps="$(printf '%s\n' "$kv" | kv_get STEPS)"
    if [ -n "$steps" ] && [ "$steps" = "0" ]; then die "Build config $f has no steps"; fi
    [ "$(printf '%s\n' "$kv" | kv_get HAS_VERSION)" = "1" ] \
      || die "Build config $f does not reference $APP_VERSION after canonicalise. Check the version string in your lab text (script assumes $APP_VERSION), then rerun."
    [ "$(printf '%s\n' "$kv" | kv_get AR_REGION_OK)" = "1" ] \
      || die "Build config $f targets an Artifact Registry region other than $REGION: $(printf '%s\n' "$kv" | kv_get IMAGES)"
    local reg; reg="$(printf '%s\n' "$kv" | kv_get REGISTRY)"
    log "$f: steps=${steps:-unknown} registry=$reg images=$(printf '%s\n' "$kv" | kv_get IMAGES)"
    case "$reg" in
      gcr.io) warn "WATCH: $f pushes to gcr.io while Task 1 created Artifact Registry repo my-repository. If the part-2 build fails on the registry, align the image path with your lab text." ;;
      mixed) warn "WATCH: $f mixes gcr.io and Artifact Registry image paths; align with your lab text if part-2 builds fail." ;;
      none) warn "No image reference found in $f; check the config against your lab text." ;;
    esac
    [ "$(printf '%s\n' "$kv" | kv_get MENTIONS_CLUSTER)" = "1" ] \
      || warn "$f does not mention hello-cluster; check its deploy step against your lab text."
  done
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

trigger_verdict_ok() { # name cfg -> 0 ok, 1 bad/absent (prints reasons)
  local name="$1" cfg="$2" tf kv steps
  tf="$(mktemp)"
  steps="$(yaml_config_check "$cfg" | kv_get STEPS)"
  if ! trigger_fetch "$name"; then rm -f "$tf"; return 1; fi
  printf '%s' "$FETCH_JSON" >"$tf"
  kv="$(py_verdict trigger "$tf" "$TRIGGER_SA_EMAIL" "$steps")"
  if verdict_parse_failed "$kv"; then
    warn "Trigger describe raw head:"; head -c 300 "$tf" >&2; echo >&2; rm -f "$tf"; return 1
  fi
  rm -f "$tf"
  log "Trigger $name: region=$TRIGGER_REGION_USED sa=$(printf '%s\n' "$kv" | kv_get SA) steps=$(printf '%s\n' "$kv" | kv_get STEPS) (config steps=${steps:-unknown})"
  [ "$(printf '%s\n' "$kv" | kv_get HAS_BUILD)" = "1" ] || { warn "Trigger $name has no inline build steps"; return 1; }
  [ "$(printf '%s\n' "$kv" | kv_get SA_OK)" = "1" ] || { warn "Trigger $name service account mismatch (want $TRIGGER_SA_EMAIL)"; return 1; }
  [ "$(printf '%s\n' "$kv" | kv_get STEPS_OK)" = "1" ] || { warn "Trigger $name step count differs from $cfg"; return 1; }
  return 0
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
    resp = urllib.request.urlopen(req).read().decode()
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
    if trigger_verdict_ok "$name" "$cfg"; then log "Resume: trigger $name verified"; return 0; fi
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
      trigger_verdict_ok "$name" "$cfg" || die "Trigger $name still fails verdict after update"
      log "Trigger $name repaired and verified"; return 0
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
  trigger_verdict_ok "$name" "$cfg" || die "Trigger $name not verified after create"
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

  log "Part 1 done ($VERSION_MARKER). Click 'Check my progress' for Tasks 1-3, then run gsp330-2.sh."
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
