#!/bin/bash
# ARC112 - Deploy and Manage Applications on Google App Engine: Challenge Lab
# Course: Deploy and Manage Applications on Google App Engine (course_templates/671)
# Script version marker: fix3-2026-12-15
# Matched to lab manual last updated 2026-09-29 (3 tasks, Cloud Shell):
#   Task 1: Initialize App Engine in the specified region + download Hello World app
#   Task 2: Deploy the application (standard env, automatic_scaling max_instances: 1)
#   Task 3: Update the greeting message and redeploy
# Additive support for the older 4-task form (Enable App Engine Admin API /
# download on VM lab-setup / deploy / update message): the API step is always
# done check-first, and the lab-setup VM is cloned to as well when it exists.
# Language choice: Python (lab allows Python, PHP, or Go). Sample verified
# 2026-12-14: appengine/standard_python3/hello_world, runtime python312,
# main.py serves GET / returning "Hello World!".
#
# fix2 (B3 audit, GSP380 lessons): ALREADY_EXISTS on app create is a
# resume success (REST 409 likewise, real stderr printed), the app-create
# --region flag is verified from --help with a REST-route fallback, the
# version serving status is normalised before comparison, the traffic
# split match accepts any >=0.99 format and prints the versions list on
# mismatch, polls print elapsed time, and the API-enable check captures
# the real exit code and stderr.
#
# fix3 (2026-12-15): the sample is fetched with a sparse, shallow clone
# (fix2 full-cloned all of python-docs-samples, several minutes of silent
# download for one hello_world folder), app creation polls describe for
# up to 120s instead of dying on the first empty read-back (the REST
# create route returns a long-running operation), and the readiness poll
# tolerates up to 3 consecutive 401/403 responses before declaring an IAM
# block (deploy propagation grace).
#
# Run in Cloud Shell. The script prompts only for values randomised per lab
# instance that cannot be detected: the App Engine region (only when no app
# exists yet) and the target greeting message. Copy both exactly from your
# lab task text. You may preset TARGET_MESSAGE in the environment instead.

set -o pipefail

SCRIPT_MARKER="fix3-2026-12-15"
SAMPLE_REPO="https://github.com/GoogleCloudPlatform/python-docs-samples.git"
SAMPLE_DIR="python-docs-samples/appengine/standard_python3/hello_world"
DEFAULT_MESSAGE="Hello World!"
ALT_DEFAULT_MESSAGE="Hello, World!"
APP_ROUTE="/"
SERVICE="default"

say()  { echo ""; echo "=== $* ==="; }
info() { echo "[arc112] $*"; }
warn() { echo "[arc112][WARN] $*"; }
die()  { echo "[arc112][ERROR] $*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Readiness classification (unit-testable; see mock test in the guide).
#   200                                  -> PASS (app served the real route)
#   404 with version SERVING (Ready)     -> PASS (request reached the app;
#                                           poll path/content checked separately)
#   401 / 403                            -> FAIL (identity/IAM still blocking)
#   anything else                        -> RETRY
# ---------------------------------------------------------------------------
# === B3 helpers begin (mock-testable: extract this block and source it) ===
# Normalise a state string before comparing: trim, uppercase, strip the
# JOB_STATE_ enum prefix (gcloud value(state) can return human case like
# Serving while scripts compare SERVING -- GSP380 fix4 lesson).
normalize_state() {
  printf '%s' "$1" | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' \
    | tr '[:lower:]' '[:upper:]' | sed 's/^JOB_STATE_//'
}
# flag_present --flag CMD... : true when CMD --help lists the flag with a
# word boundary (so --region does not match a --regions-only help text).
flag_present() {
  local flag="$1"; shift
  "$@" --help 2>&1 | grep -qE -- "${flag}([=[:space:]]|$)"
}
# create_or_exists LABEL CMD... : run a create command; ALREADY_EXISTS is
# a resume success, never a die. On "unrecognized arguments" the
# --region/--regions spelling is flipped once and retried immediately.
# Real stderr is printed for every failed attempt.
create_or_exists() {
  local label="$1"; shift
  local out rc
  out="$("$@" 2>&1)"; rc=$?
  if (( rc == 0 )); then [[ -n "$out" ]] && echo "$out"; return 0; fi
  echo "$out" >&2
  if grep -qiE 'ALREADY_EXISTS|already exists' <<<"$out"; then
    info "$label: ALREADY_EXISTS -- treating as resume success, continuing."
    return 0
  fi
  if grep -qiE 'unrecognized arguments|no such option|unknown flag' <<<"$out"; then
    local -a cmd=("$@") i flipped=0
    for i in "${!cmd[@]}"; do
      case "${cmd[$i]}" in
        --region=*)  cmd[$i]="--regions=${cmd[$i]#--region=}"; flipped=1 ;;
        --regions=*) cmd[$i]="--region=${cmd[$i]#--regions=}"; flipped=1 ;;
      esac
    done
    if (( flipped == 1 )); then
      warn "$label: flag spelling rejected (see stderr above). Retrying once immediately with the flipped spelling..."
      out="$("${cmd[@]}" 2>&1)"; rc=$?
      [[ -n "$out" ]] && echo "$out" >&2
      if (( rc == 0 )) || grep -qiE 'ALREADY_EXISTS|already exists' <<<"$out"; then
        info "$label: succeeded after flag-spelling flip."
        return 0
      fi
    fi
  fi
  return 1
}
classify_readiness() {
  local code="$1" serving="$2"
  case "$code" in
    200) echo "PASS" ;;
    404)
      if [ "$(normalize_state "$serving")" = "SERVING" ]; then echo "PASS"; else echo "RETRY"; fi ;;
    401|403) echo "FAIL" ;;
    *) echo "RETRY" ;;
  esac
}
# === B3 helpers end ===

# ---------------------------------------------------------------------------
# CLI existence checks + REST fallback routing (printed).
# ---------------------------------------------------------------------------
cli_ok() { # cli_ok "gcloud app deploy"
  $1 --help >/dev/null 2>&1
}

ROUTE_DESCRIBE="cli"
ROUTE_CREATE="cli"
ROUTE_VERSIONS="cli"
check_cli_routes() {
  say "Checking gcloud CLI surface"
  if cli_ok "gcloud app describe"; then ROUTE_DESCRIBE="cli"; else ROUTE_DESCRIBE="rest"; fi
  if cli_ok "gcloud app create" && flag_present --region gcloud app create; then
    ROUTE_CREATE="cli"
  else
    ROUTE_CREATE="rest"
  fi
  if cli_ok "gcloud app versions list"; then ROUTE_VERSIONS="cli"; else ROUTE_VERSIONS="rest"; fi
  info "app describe route: $ROUTE_DESCRIBE"
  info "app create   route: $ROUTE_CREATE"
  info "versions     route: $ROUTE_VERSIONS"
  if cli_ok "gcloud app deploy"; then
    info "app deploy   route: cli (deploy needs the CLI uploader; no REST-only equivalent is used)"
  else
    die "gcloud app deploy is unavailable in this CLI. Update gcloud (gcloud components update) and rerun; the script is resume-safe."
  fi
  cli_ok "gcloud services list" || die "gcloud services list is unavailable; cannot check APIs."
}

access_token() { gcloud auth print-access-token 2>/dev/null; }

# Print "locationId defaultHostname" for the app, or nothing if no app exists.
app_describe() {
  if [ "$ROUTE_DESCRIBE" = "cli" ]; then
    gcloud app describe --project="$PROJECT_ID" \
      --format='value(locationId,defaultHostname)' 2>/dev/null
  else
    curl -s -H "Authorization: Bearer $(access_token)" \
      "https://appengine.googleapis.com/v1/apps/$PROJECT_ID" 2>/dev/null \
      | python3 -c 'import sys,json
try:
    d=json.load(sys.stdin)
    print(d.get("locationId",""), d.get("defaultHostname",""))
except Exception:
    pass'
  fi
}

app_create() { # app_create <region> ; ALREADY_EXISTS = resume success
  local region="$1"
  if [ "$ROUTE_CREATE" = "cli" ]; then
    create_or_exists "App Engine app" gcloud app create --project="$PROJECT_ID" --region="$region" --quiet
  else
    local resp code
    resp="$(curl -sS -X POST -H "Authorization: Bearer $(access_token)" \
      -H "Content-Type: application/json" \
      -w $'\n%{http_code}' \
      -d "{\"id\":\"$PROJECT_ID\",\"locationId\":\"$region\"}" \
      "https://appengine.googleapis.com/v1/apps?appsId=$PROJECT_ID" 2>&1)" || { echo "$resp" >&2; return 1; }
    code="${resp##*$'\n'}"
    case "$code" in
      200|201) return 0 ;;
      409) info "App Engine app: HTTP 409 ALREADY_EXISTS -- treating as resume success."; return 0 ;;
      *) echo "$resp" >&2; warn "App create REST route returned HTTP $code."; return 1 ;;
    esac
  fi
}

# Print serving status of the version receiving traffic (SERVING or empty).
serving_status() {
  if [ "$ROUTE_VERSIONS" = "cli" ]; then
    local rows st
    rows="$(gcloud app versions list --project="$PROJECT_ID" --service="$SERVICE" \
      --format='value(servingStatus,trafficSplit)' 2>/dev/null || true)"
    # Accept any traffic-split format for "all traffic" (1, 1.0, 1.00).
    st="$(printf '%s\n' "$rows" | awk '$2+0>=0.99 {print $1; exit}')"
    if [ -z "$st" ]; then
      info "Versions (servingStatus,trafficSplit): ${rows:-<none listed>}" >&2
    fi
    printf '%s' "$st"
  else
    curl -s -H "Authorization: Bearer $(access_token)" \
      "https://appengine.googleapis.com/v1/apps/$PROJECT_ID/services/$SERVICE/versions" 2>/dev/null \
      | python3 -c 'import sys,json
try:
    d=json.load(sys.stdin)
    for v in d.get("versions",[]):
        if float(v.get("trafficSplit",0) or 0) >= 0.99:
            print(v.get("servingStatus","")); break
except Exception:
    pass'
  fi
}

# ---------------------------------------------------------------------------
# Project + API handling (check-first, warn-and-continue on enable errors).
# ---------------------------------------------------------------------------
detect_project() {
  PROJECT_ID="$(gcloud config get-value project 2>/dev/null)"
  if [ -z "$PROJECT_ID" ] || [ "$PROJECT_ID" = "(unset)" ]; then
    PROJECT_ID="${DEVSHELL_PROJECT_ID:-}"
  fi
  if [ -z "$PROJECT_ID" ]; then
    read -p "Project ID (auto-detection failed; copy it from the lab panel): " PROJECT_ID
  fi
  [ -n "$PROJECT_ID" ] || die "No project ID. Set it with: gcloud config set project <PROJECT_ID>"
  info "Project ID: $PROJECT_ID"
  gcloud config set project "$PROJECT_ID" >/dev/null 2>&1 || true
}

ensure_api() { # ensure_api <api>
  local api="$1" enabled
  enabled="$(gcloud services list --enabled --project="$PROJECT_ID" \
    --filter="config.name=$api" --format='value(config.name)' 2>/dev/null)"
  if [ "$enabled" = "$api" ]; then
    info "API already enabled: $api"
    return 0
  fi
  info "API not listed as enabled, trying to enable: $api"
  local api_out api_rc
  api_out="$(gcloud services enable "$api" --project="$PROJECT_ID" 2>&1)"; api_rc=$?
  if [ "$api_rc" -eq 0 ]; then
    info "API enable requested: $api"
  else
    warn "Could not enable $api (student accounts often lack permission). Continuing; later steps verify the API actually works. gcloud output:"
    printf '%s\n' "$api_out" | tail -n 5 >&2
  fi
}

# ---------------------------------------------------------------------------
# Prompts (instance-randomised values only, validated, no defaults).
# ---------------------------------------------------------------------------
prompt_region() {
  while true; do
    read -p "App Engine region (copy exactly from Task 1, e.g. us-central): " REGION
    REGION="$(echo "$REGION" | tr -d '[:space:]')"
    if echo "$REGION" | grep -Eq '^[a-z]+(-[a-z]+[0-9]*){1,3}$'; then
      break
    fi
    warn "Region '$REGION' does not look like an App Engine region id. Try again."
  done
  info "Region from lab text: $REGION"
}

prompt_target_message() {
  if [ -n "${TARGET_MESSAGE:-}" ]; then
    info "Target message from environment TARGET_MESSAGE: $TARGET_MESSAGE"
  else
    while true; do
      read -p "Target greeting message (copy exactly from the update task, including punctuation): " TARGET_MESSAGE
      [ -n "$TARGET_MESSAGE" ] && break
      warn "Message must not be empty."
    done
  fi
  if [ "$TARGET_MESSAGE" = "$DEFAULT_MESSAGE" ] || [ "$TARGET_MESSAGE" = "$ALT_DEFAULT_MESSAGE" ]; then
    die "Target message equals the default greeting; copy the NEW message from the update task."
  fi
  info "Target message: $TARGET_MESSAGE"
}

# ---------------------------------------------------------------------------
# App Engine application: describe first, never recreate.
# ---------------------------------------------------------------------------
ensure_app() {
  say "Task 1a: Initialize App Engine"
  local desc loc host
  desc="$(app_describe)"
  loc="$(echo "$desc" | awk '{print $1}')"
  host="$(echo "$desc" | awk '{print $2}')"
  if [ -n "$loc" ]; then
    REGION="$loc"
    info "App Engine app already exists in region: $REGION (resuming; not recreating)"
    info "Default hostname: $host"
    return 0
  fi
  info "No App Engine app found yet."
  prompt_region
  info "Creating App Engine app in region $REGION ..."
  app_create "$REGION" || die "App creation failed. Check the region value against Task 1 and rerun."
  # App creation is a long-running operation on the REST route: poll the
  # read-back for up to ~120s instead of dying on the first empty reply.
  local poll_start=$SECONDS
  loc=""
  while [ $((SECONDS-poll_start)) -lt 120 ]; do
    desc="$(app_describe)"
    loc="$(echo "$desc" | awk '{print $1}')"
    host="$(echo "$desc" | awk '{print $2}')"
    [ -n "$loc" ] && break
    info "App not visible yet after create; waiting... elapsed=$((SECONDS-poll_start))s/120s"
    sleep 10
  done
  [ -n "$loc" ] || die "App still not visible 120s after create. Wait a minute and rerun (resume-safe)."
  REGION="$loc"
  info "App Engine app ready. Region: $REGION  Hostname: $host"
}

app_url() {
  local host
  host="$(app_describe | awk '{print $2}')"
  [ -n "$host" ] || die "Could not read defaultHostname from app describe."
  echo "https://$host"
}

# ---------------------------------------------------------------------------
# Download the sample (Cloud Shell $HOME; plus lab-setup VM when present).
# ---------------------------------------------------------------------------
download_sample() {
  say "Task 1b: Download the Hello World app"
  cd "$HOME" || die "Cannot cd to \$HOME"
  if [ -d "$SAMPLE_DIR" ]; then
    info "Sample already present at ~/$SAMPLE_DIR (resuming; not re-cloning)"
  elif [ -d "python-docs-samples/.git" ]; then
    info "~/python-docs-samples exists but $SAMPLE_DIR is missing; sparse-checking it out..."
    git -C python-docs-samples sparse-checkout set appengine/standard_python3/hello_world \
      || die "~/python-docs-samples exists but $SAMPLE_DIR is missing and sparse-checkout failed. Listing:"$'\n'"$(ls python-docs-samples/appengine 2>/dev/null)"
  elif [ -d "python-docs-samples" ]; then
    die "~/python-docs-samples exists but $SAMPLE_DIR is missing. Listing:"$'\n'"$(ls python-docs-samples/appengine 2>/dev/null)"
  else
    info "Cloning $SAMPLE_REPO into \$HOME (sparse: appengine/standard_python3/hello_world only)..."
    if git clone --depth 1 --filter=blob:none --sparse "$SAMPLE_REPO" python-docs-samples; then
      git -C python-docs-samples sparse-checkout set appengine/standard_python3/hello_world || true
    fi
    if [ ! -d "$SAMPLE_DIR" ]; then
      warn "Sparse clone did not yield $SAMPLE_DIR; falling back to a full clone..."
      rm -rf python-docs-samples
      git clone "$SAMPLE_REPO" || die "git clone failed. Check network and rerun."
    fi
  fi
  [ -f "$SAMPLE_DIR/app.yaml" ] || die "app.yaml not found in $SAMPLE_DIR"
  [ -f "$SAMPLE_DIR/main.py" ]  || die "main.py not found in $SAMPLE_DIR"
  info "Sample ready: ~/$SAMPLE_DIR"

  # Additive older-variant support: clone on the lab-setup VM too when the
  # lab provides one. Harmless on the current Cloud-Shell-only form.
  local zone
  zone="$(gcloud compute instances list --project="$PROJECT_ID" \
    --filter='name=lab-setup' --format='value(zone)' 2>/dev/null | head -n 1)"
  if [ -n "$zone" ]; then
    info "Detected pre-provisioned VM lab-setup in zone $zone (older 4-task form); cloning there too."
    if gcloud compute ssh lab-setup --project="$PROJECT_ID" --zone="$zone" --quiet \
        --command="test -d $SAMPLE_DIR || (cd ~ && git clone --depth 1 --filter=blob:none --sparse $SAMPLE_REPO python-docs-samples && git -C python-docs-samples sparse-checkout set appengine/standard_python3/hello_world)" 2>&1 | tail -n 3; then
      info "lab-setup VM clone done (or already present)."
    else
      warn "Clone on lab-setup VM failed; continuing with the Cloud Shell copy (current lab form needs only Cloud Shell)."
    fi
  else
    info "No lab-setup VM in this lab instance (current Cloud Shell form)."
  fi
}

# ---------------------------------------------------------------------------
# app.yaml: runtime check + automatic_scaling max_instances: 1 (idempotent).
# ---------------------------------------------------------------------------
prepare_app_yaml() {
  say "Preparing app.yaml"
  cd "$HOME/$SAMPLE_DIR" || die "Cannot cd to sample dir"
  info "Working directory: $(pwd)"
  local runtime
  runtime="$(grep -E '^runtime:' app.yaml | head -n 1 | awk '{print $2}')"
  info "Runtime in app.yaml: ${runtime:-<none>}"
  case "$runtime" in
    python312|python313|python314|python311)
      info "Runtime $runtime is a supported standard runtime; keeping it." ;;
    python37|python38|python39|python310)
      warn "Runtime $runtime is end-of-support/deprecated; updating to python312 (supported)."
      sed -i "s/^runtime:.*/runtime: python312/" app.yaml ;;
    php81)
      warn "Runtime php81 is deprecated; updating to php83 per lab note."
      sed -i "s/^runtime:.*/runtime: php83/" app.yaml ;;
    "")
      die "No runtime line in app.yaml; wrong sample directory?" ;;
    *)
      warn "Runtime '$runtime' not in the known list; keeping it and letting deploy validate it." ;;
  esac
  if grep -Eq '^env:[[:space:]]*flex' app.yaml; then
    die "app.yaml says env: flex, but the lab requires the standard environment. Wrong sample directory."
  fi
  if grep -Eq '^[[:space:]]*max_instances:' app.yaml; then
    info "max_instances already set; not appending again."
  elif grep -Eq '^automatic_scaling:' app.yaml; then
    sed -i '/^automatic_scaling:/a\  max_instances: 1' app.yaml
    info "Inserted max_instances: 1 under existing automatic_scaling."
  else
    printf '\nautomatic_scaling:\n  max_instances: 1\n' >> app.yaml
    info "Appended automatic_scaling max_instances: 1."
  fi
  info "app.yaml now:"
  grep -E '^(runtime|env|automatic_scaling):|max_instances' app.yaml || true
}

# ---------------------------------------------------------------------------
# Deploy + readiness/content polling on the real route GET /.
# ---------------------------------------------------------------------------
fetch_app() { # sets HTTP_CODE and HTTP_BODY
  local url="$1" tmp
  tmp="$(mktemp)"
  HTTP_CODE="$(curl -s -o "$tmp" -w '%{http_code}' --max-time 20 "$url$APP_ROUTE" 2>/dev/null || echo 000)"
  HTTP_BODY="$(cat "$tmp" 2>/dev/null)"
  rm -f "$tmp"
}

diagnostics() {
  warn "Diagnostics:"
  gcloud app versions list --project="$PROJECT_ID" --service="$SERVICE" 2>&1 | head -n 15 || true
  gcloud app services describe "$SERVICE" --project="$PROJECT_ID" 2>&1 | head -n 30 || true
  info "Last HTTP code: ${HTTP_CODE:-?}  Body snippet: $(echo "${HTTP_BODY:-}" | head -c 200)"
  if cli_ok "gcloud app logs read"; then
    gcloud app logs read --project="$PROJECT_ID" --limit=20 2>&1 | tail -n 25 || true
  else
    warn "gcloud app logs read unavailable; REST fallback: GET https://appengine.googleapis.com/v1/apps/$PROJECT_ID/services/$SERVICE/versions"
  fi
}

# Poll until the version is SERVING and GET / returns the expected message.
poll_serving() { # poll_serving <url> <expected-substring> <label>
  local url="$1" expected="$2" label="$3" i verdict serving start=$SECONDS fail_count=0
  info "Polling $url$APP_ROUTE for: $expected ($label)"
  for i in $(seq 1 30); do
    fetch_app "$url"
    serving="$(serving_status)"
    verdict="$(classify_readiness "$HTTP_CODE" "$serving")"
    if [ "$verdict" = "FAIL" ]; then
      fail_count=$((fail_count+1))
      if [ "$fail_count" -ge 3 ]; then
        diagnostics
        die "HTTP $HTTP_CODE from the app URL on 3 consecutive polls: identity/IAM is blocking the request. Check the app URL and rerun."
      fi
      warn "HTTP $HTTP_CODE (poll $fail_count/3 before declaring an IAM block; deploy propagation grace)."
    else
      fail_count=0
    fi
    if [ "$HTTP_CODE" = "200" ] && echo "$HTTP_BODY" | grep -Fq "$expected"; then
      info "Serving OK: HTTP 200 with expected message ($label)."
      return 0
    fi
    if [ "$verdict" = "PASS" ] && [ "$HTTP_CODE" = "404" ]; then
      warn "Version is SERVING but GET $APP_ROUTE returned an app 404; content check still pending. Body: $(echo "$HTTP_BODY" | head -c 120)"
    fi
    info "Attempt $i/30: HTTP $HTTP_CODE serving=${serving:-?} verdict=$verdict elapsed=$((SECONDS-start))s/300s; waiting 10s ..."
    sleep 10
  done
  diagnostics
  die "Timed out waiting for '$expected' at $url$APP_ROUTE ($label). See diagnostics above, fix, and rerun (resume-safe)."
}

deploy_app() { # deploy_app <label>
  local label="$1"
  info "Deploying ($label): gcloud app deploy --quiet"
  gcloud app deploy --project="$PROJECT_ID" --quiet \
    || die "gcloud app deploy failed ($label). Read the error above; common causes: deprecated runtime in app.yaml, wrong region/app, or quota. Rerun after fixing."
}

# ---------------------------------------------------------------------------
# Update the greeting in main.py (exact-string replace, verified by grep).
# ---------------------------------------------------------------------------
update_message() {
  say "Task 3a: Update the greeting message"
  cd "$HOME/$SAMPLE_DIR" || die "Cannot cd to sample dir"
  if grep -Fq "$TARGET_MESSAGE" main.py; then
    info "main.py already contains the target message (resuming; not editing again)."
    return 0
  fi
  grep -Eq 'route\("/"\)|get\("/"\)' main.py \
    || warn "Could not confirm a GET / route in main.py; continuing, the poll will verify serving content."
  TARGET_MESSAGE="$TARGET_MESSAGE" python3 - <<'PYEOF'
import os, sys
target = os.environ["TARGET_MESSAGE"]
src = open("main.py").read()
for old in ("Hello World!", "Hello, World!"):
    if old in src:
        open("main.py", "w").write(src.replace(old, target))
        print(f"[arc112] Replaced '{old}' with target message in main.py")
        sys.exit(0)
print("[arc112][ERROR] Neither 'Hello World!' nor 'Hello, World!' found in main.py", file=sys.stderr)
sys.exit(1)
PYEOF
  [ $? -eq 0 ] || { grep -n "return" main.py | head -n 10; die "Could not update main.py automatically. Edit the return string in main.py to the target message, then rerun."; }
  grep -Fq "$TARGET_MESSAGE" main.py || die "Target message not found in main.py after edit."
  info "main.py updated and verified by grep."
}

# ---------------------------------------------------------------------------
main() {
  say "ARC112 App Engine Challenge Lab - script $SCRIPT_MARKER"
  detect_project
  check_cli_routes

  say "APIs (check-first)"
  ensure_api "appengine.googleapis.com"
  ensure_api "cloudbuild.googleapis.com"

  ensure_app
  download_sample
  info ">>> Task 1 state ready (app initialized + sample downloaded). Its check stays valid for the rest of the run."

  prompt_target_message
  prepare_app_yaml

  local url
  url="$(app_url)"
  info "App URL: $url"

  # Resume detection from what is actually serving right now.
  fetch_app "$url"
  local serving_now=""
  [ "$HTTP_CODE" = "200" ] && serving_now="$HTTP_BODY"
  if echo "$serving_now" | grep -Fq "$TARGET_MESSAGE"; then
    say "Resume: updated message already serving"
    info "GET $APP_ROUTE already returns the target message. Skipping both deploys."
  else
    if echo "$serving_now" | grep -Fq "$DEFAULT_MESSAGE" || echo "$serving_now" | grep -Fq "$ALT_DEFAULT_MESSAGE"; then
      say "Resume: initial version already serving"
      info "Default greeting is live; skipping the first deploy."
    else
      say "Task 2: Deploy your application"
      deploy_app "initial deploy"
      poll_serving "$url" "$DEFAULT_MESSAGE" "initial deploy"
    fi

    # Pause before the redeploy replaces the serving greeting, so the
    # Task 2 check can run against the initial deployment.
    echo ""
    echo ">>> Initial deployment verified at $url"
    echo ">>> Click 'Check my progress' for the Deploy task now (Task 2 in the 3-task form)."
    read -p "Press Enter after that check passes to continue with the update redeploy: " _

    update_message
    say "Task 3b: Redeploy the updated application"
    deploy_app "update redeploy"
    poll_serving "$url" "$TARGET_MESSAGE" "update redeploy"
  fi

  say "Final verification"
  fetch_app "$url"
  info "GET $url$APP_ROUTE -> HTTP $HTTP_CODE"
  info "Body: $HTTP_BODY"
  gcloud app versions list --project="$PROJECT_ID" --service="$SERVICE" 2>/dev/null | head -n 10 || true
  echo ""
  echo ">>> App URL: $url"
  echo ">>> Click 'Check my progress' for the update task now (Task 3 in the 3-task form),"
  echo ">>> and for Task 1 if you have not checked it yet."
  echo ">>> If the Deploy check fails because the greeting already changed, shift traffic"
  echo ">>> back to the first version, check it, then shift back (see the guide)."
  say "Done - ARC112 script $SCRIPT_MARKER"
}

if [ -z "${ARC112_SOURCE_ONLY:-}" ]; then
  main "$@"
fi
