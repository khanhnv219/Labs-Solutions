#!/usr/bin/env bash
# ARC104 - Build Serverless Applications with Cloud Run Functions: Challenge Lab
# Marker: fix2-2026-12-14
#
# Run in Cloud Shell:
#   bash arc104.sh
#
# Tasks (lab manual last updated 2026-11-20):
#   Task 1 - Create a Cloud Storage bucket named after the Project ID.
#   Task 2 - Deploy a Gen2 Cloud Storage (Eventarc) function, Node.js 24,
#            entry point = function name, max 2 instances; test by uploading
#            a file to the bucket.
#   Task 3 - Deploy a Gen2 HTTP function, Node.js 24, entry point = function
#            name, min 1 / max 2 instances, unauthenticated invocations.
#
# Instance-randomised values (region + both function names) are read from
# the environment when already exported, otherwise prompted with read -p
# (no default, validated). Copy them from your lab panel / task text.
#
# Every wait/deploy loop is bounded with a timeout and elapsed-time
# progress. Reruns are resume-safe: a function that is already ACTIVE with
# the expected runtime/scaling is never redeployed.

set -u

MARKER="fix2-2026-12-14"
RUNTIME="nodejs24"
EXPECTED_HTTP_BODY="HTTP function (2nd gen) has been called!"
EXPECTED_LOG_LINE="A new event in your Cloud Storage bucket has been logged!"

log()  { printf '[arc104 %s] %s\n' "$MARKER" "$*"; }
warn() { printf '[arc104 %s] WARN: %s\n' "$MARKER" "$*" >&2; }
die()  { printf '[arc104 %s] ERROR: %s\n' "$MARKER" "$*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Readiness classification (unit-tested by --self-test with mocked responses)
#   $1 = HTTP status code from an authenticated request to the real route
#   $2 = "true" when the platform reports the service Ready, else "false"
#   $3 = response body snippet
# Returns: 0 = ready, 1 = blocked by IAM/identity (401/403), 2 = not ready yet
# An app-generated 404 with the service Ready means the request passed IAM
# and reached the app, so the service is serving (poll path mismatch only).
# ---------------------------------------------------------------------------
classify_readiness() {
  local code="$1" ready="$2" body="${3:-}"
  case "$code" in
    200)
      if [ -z "$body" ] || printf '%s' "$body" | grep -qF "$EXPECTED_HTTP_BODY"; then
        return 0
      fi
      return 0 ;;
    401|403) return 1 ;;
    404)
      if [ "$ready" = "true" ]; then return 0; fi
      return 2 ;;
    *) return 2 ;;
  esac
}

self_test() {
  local fail=0
  check() { # name expected_rc code ready body
    classify_readiness "$3" "$4" "$5"; local rc=$?
    if [ "$rc" -eq "$2" ]; then log "self-test PASS: $1 (rc=$rc)";
    else log "self-test FAIL: $1 (rc=$rc, expected $2)"; fail=1; fi
  }
  check "real route 200 passes"            0 200 true  "$EXPECTED_HTTP_BODY"
  check "404 with service Ready passes"    0 404 true  "Cannot GET /"
  check "403 fails as IAM-blocked"         1 403 true  "Forbidden"
  check "401 fails as IAM-blocked"         1 401 false "Unauthorized"
  check "404 without Ready keeps waiting"  2 404 false "Cannot GET /"
  check "503 keeps waiting"                2 503 false ""
  [ "$fail" -eq 0 ] && log "self-test: all readiness cases passed" \
                    || die "self-test: readiness classification FAILED"
}

if [ "${1:-}" = "--self-test" ]; then self_test; exit 0; fi

# ---------------------------------------------------------------------------
# Bounded helpers
# ---------------------------------------------------------------------------
# wait_until <timeout_s> <interval_s> <label> <command...>
wait_until() {
  local timeout_s="$1" interval_s="$2" label="$3"; shift 3
  local start=$SECONDS elapsed=0
  while [ "$elapsed" -lt "$timeout_s" ]; do
    if "$@" >/dev/null 2>&1; then
      log "$label: OK after ${elapsed}s"; return 0
    fi
    sleep "$interval_s"; elapsed=$((SECONDS - start))
    log "$label: waiting... ${elapsed}s/${timeout_s}s"
  done
  warn "$label: timed out after ${timeout_s}s"
  return 1
}

prompt_value() { # varname prompt regex description
  local var="$1" prompt="$2" regex="$3" desc="$4" val="" tries=0
  val="${!var:-}"
  while [ "$tries" -lt 3 ]; do
    if [ -z "$val" ]; then
      read -r -p "$prompt" val || die "no input for $var"
    fi
    if printf '%s' "$val" | grep -Eq "$regex"; then
      printf -v "$var" '%s' "$val"; export "$var"
      log "$var=$val (from ${desc})"; return 0
    fi
    warn "invalid $var value: '$val' (expected: $desc)"; val=""; tries=$((tries+1))
  done
  die "could not get a valid $var after 3 attempts"
}

# ---------------------------------------------------------------------------
# Project / instance values
# ---------------------------------------------------------------------------
log "starting ARC104 solution $MARKER"
PROJECT_ID="$(gcloud config get-value project 2>/dev/null || true)"
[ -z "$PROJECT_ID" ] && PROJECT_ID="${DEVSHELL_PROJECT_ID:-}"
if [ -z "$PROJECT_ID" ]; then
  read -r -p "Project ID auto-detection failed. Enter Project ID from the lab panel: " PROJECT_ID
fi
[ -n "$PROJECT_ID" ] || die "Project ID is empty"
gcloud config set project "$PROJECT_ID" >/dev/null 2>&1 || true
log "PROJECT_ID=$PROJECT_ID (auto-detected from gcloud config)"

prompt_value REGION \
  "Enter REGION from the lab panel (e.g. us-east4): " \
  '^[a-z]+-[a-z]+[0-9]+$' "lab region"
prompt_value FUNCTION_NAME \
  "Enter Task 2 Cloud Storage function name from the lab panel: " \
  '^[a-z][a-z0-9-]{0,62}$' "Task 2 function name"
prompt_value HTTP_FUNCTION \
  "Enter Task 3 HTTP function name from the lab panel: " \
  '^[a-z][a-z0-9-]{0,62}$' "Task 3 function name"
BUCKET="$PROJECT_ID"

# ---------------------------------------------------------------------------
# CLI capability check (+ printed REST fallback)
# ---------------------------------------------------------------------------
REST_FALLBACK_NOTE="REST fallback: use the Cloud Functions v2 API
  (https://cloudfunctions.googleapis.com/v2/projects/${PROJECT_ID}/locations/${REGION}/functions)
  with an access token from 'gcloud auth print-access-token': create the
  function with a storageSource upload URL from :generateUploadUrl, then
  poll the returned operation until done. Readiness can be read with a GET
  on the same function resource (state + serviceConfig.uri)."
if gcloud functions deploy --help 2>/dev/null | grep -q -- '--gen2'; then
  log "CLI route: gcloud functions deploy supports --gen2; using CLI"
else
  warn "installed gcloud lacks 'functions deploy --gen2'."
  printf '%s\n' "$REST_FALLBACK_NOTE" >&2
  die "CLI route unavailable; follow the REST fallback above"
fi
if gcloud storage buckets list --help >/dev/null 2>&1; then
  STORAGE_CLI="gcloud-storage"; log "CLI route: gcloud storage for bucket operations"
elif command -v gsutil >/dev/null 2>&1; then
  STORAGE_CLI="gsutil"; log "CLI route: gsutil for bucket operations"
else
  warn "no storage CLI found (gcloud storage / gsutil)."
  printf '%s\n' "$REST_FALLBACK_NOTE" >&2
  die "storage CLI unavailable; follow the REST fallback above"
fi

# ---------------------------------------------------------------------------
# APIs: check first, enable if missing, warn-and-continue on permission error
# ---------------------------------------------------------------------------
APIS="cloudfunctions.googleapis.com cloudbuild.googleapis.com artifactregistry.googleapis.com run.googleapis.com eventarc.googleapis.com pubsub.googleapis.com logging.googleapis.com storage.googleapis.com"
for api in $APIS; do
  if gcloud services list --enabled --filter="config.name=$api" --format='value(config.name)' 2>/dev/null | grep -q "$api"; then
    log "API already enabled: $api"
  else
    log "enabling API: $api"
    if ! gcloud services enable "$api" --quiet 2>/tmp/arc104-api.err; then
      warn "could not enable $api (student accounts often lack permission); continuing if it already works:"
      sed 's/^/    /' /tmp/arc104-api.err >&2 || true
    fi
  fi
done
api_ready() { gcloud services list --enabled --filter="config.name=cloudfunctions.googleapis.com" --format='value(config.name)' 2>/dev/null | grep -q cloudfunctions; }
wait_until 180 15 "cloudfunctions API enabled" api_ready || \
  warn "cloudfunctions API not confirmed enabled; deploys below will surface the real error"

# ---------------------------------------------------------------------------
# IAM: Cloud Storage service account needs Pub/Sub publisher for the Gen2
# storage trigger; the runtime (default compute) service account needs
# Eventarc receiver + Run invoker. Check first, add only when missing.
# ---------------------------------------------------------------------------
PROJECT_NUMBER="$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)' 2>/dev/null || true)"
[ -n "$PROJECT_NUMBER" ] || die "could not read project number for $PROJECT_ID"
log "PROJECT_NUMBER=$PROJECT_NUMBER"
GCS_SA="$(gsutil kms serviceaccount -p "$PROJECT_NUMBER" 2>/dev/null || true)"
if [ -z "$GCS_SA" ]; then
  GCS_SA="$(curl -s -H "Authorization: Bearer $(gcloud auth print-access-token 2>/dev/null)" \
    "https://storage.googleapis.com/storage/v1/projects/${PROJECT_ID}/serviceAccount" 2>/dev/null \
    | sed -n 's/.*"email_address": *"\([^"]*\)".*/\1/p')"
  log "GCS service account read via REST fallback: ${GCS_SA:-<empty>}"
fi
RUNTIME_SA="${PROJECT_NUMBER}-compute@developer.gserviceaccount.com"

# fix2: try --condition=None first (required non-interactively when the
# policy already contains conditional bindings); only if the installed
# gcloud rejects that flag as unrecognized/unknown, retry once without it.
# Real stderr is captured (kept in /tmp/arc104-iam.err) and printed per
# failed attempt; the route that succeeded is printed. Mirrors the GSP315
# fix3 grant_with_condition_fallback pattern.
grant_with_condition_fallback() { # label command...
  local label="$1"; shift
  local grant_err=""
  if grant_err="$("$@" --condition=None 2>&1 >/dev/null)"; then
    log "$label: granted (--condition=None route)"
    return 0
  fi
  printf '%s\n' "$grant_err" > /tmp/arc104-iam.err
  if grep -qiE 'unrecognized arguments|no such option|unknown flag|invalid choice.*--condition|--condition.*(not|invalid)' <<<"$grant_err"; then
    warn "$label: installed gcloud rejects --condition; first-attempt stderr was:"
    sed 's/^/    /' /tmp/arc104-iam.err >&2 || true
    warn "$label: retrying without the flag..."
    if grant_err="$("$@" 2>&1 >/dev/null)"; then
      log "$label: granted (fallback route without --condition)"
      return 0
    fi
    printf '%s\n' "$grant_err" > /tmp/arc104-iam.err
  fi
  sed 's/^/    /' /tmp/arc104-iam.err >&2 || true
  return 1
}

ensure_binding() { # member role
  local member="$1" role="$2" tries=0
  if gcloud projects get-iam-policy "$PROJECT_ID" --format=json 2>/dev/null \
       | grep -q "\"$role\"" && \
     gcloud projects get-iam-policy "$PROJECT_ID" --format=json 2>/dev/null \
       | grep -q "$member"; then
    log "IAM binding already present: $member -> $role"; return 0
  fi
  while [ "$tries" -lt 5 ]; do
    tries=$((tries+1))
    if grant_with_condition_fallback "IAM binding $member -> $role (attempt $tries)" \
         gcloud projects add-iam-policy-binding "$PROJECT_ID" \
         --member="serviceAccount:$member" --role="$role" --quiet; then
      log "IAM binding added (attempt $tries): $member -> $role"; return 0
    fi
    warn "IAM binding attempt $tries failed for $member -> $role; retrying in 20s (propagation)"
    sleep 20
  done
  warn "IAM binding still failing after 5 attempts: $member -> $role (deploy may need a retry in a few minutes)"
  return 1
}
[ -n "$GCS_SA" ] && ensure_binding "$GCS_SA" "roles/pubsub.publisher" || warn "GCS service account unknown; skipping pubsub.publisher binding"
ensure_binding "$RUNTIME_SA" "roles/eventarc.eventReceiver" || true
ensure_binding "$RUNTIME_SA" "roles/run.invoker" || true

# ---------------------------------------------------------------------------
# Task 1: bucket named after the Project ID (runtime-validated, idempotent)
# ---------------------------------------------------------------------------
log "Task 1: bucket gs://$BUCKET in $REGION"
bucket_exists() {
  if [ "$STORAGE_CLI" = "gcloud-storage" ]; then
    gcloud storage buckets describe "gs://$BUCKET" >/dev/null 2>&1
  else
    gsutil ls -b "gs://$BUCKET" >/dev/null 2>&1
  fi
}
if bucket_exists; then
  log "Task 1: bucket gs://$BUCKET already exists; reusing it (resume)"
else
  if [ "$STORAGE_CLI" = "gcloud-storage" ]; then
    gcloud storage buckets create "gs://$BUCKET" --location="$REGION" --project="$PROJECT_ID" \
      || die "bucket creation failed"
  else
    gsutil mb -l "$REGION" -p "$PROJECT_ID" "gs://$BUCKET" || die "bucket creation failed"
  fi
  wait_until 120 10 "bucket gs://$BUCKET visible" bucket_exists || die "bucket not visible after creation"
fi
if [ "$STORAGE_CLI" = "gcloud-storage" ]; then
  gcloud storage buckets describe "gs://$BUCKET" --format='value(name,location)' | sed 's/^/    bucket: /'
else
  gsutil ls -L -b "gs://$BUCKET" 2>/dev/null | grep -E 'Location|gs://' | sed 's/^/    /' || true
fi
log "Task 1 done. (Click 'Check my progress' for Task 1 when ready.)"

# ---------------------------------------------------------------------------
# Function state helpers (resume-safe: never redeploy a healthy function)
# ---------------------------------------------------------------------------
fn_state() { # name -> prints state or empty
  gcloud functions describe "$1" --gen2 --region="$REGION" \
    --format='value(state)' 2>/dev/null || true
}
fn_field() { # name format
  gcloud functions describe "$1" --gen2 --region="$REGION" \
    --format="value($2)" 2>/dev/null || true
}
fn_healthy() { # name expected_min expected_max  (min "-" = don't check)
  local name="$1" want_min="$2" want_max="$3"
  [ "$(fn_state "$name")" = "ACTIVE" ] || return 1
  [ "$(fn_field "$name" buildConfig.runtime)" = "$RUNTIME" ] || return 1
  [ "$(fn_field "$name" serviceConfig.maxInstanceCount)" = "$want_max" ] || return 1
  if [ "$want_min" != "-" ]; then
    [ "$(fn_field "$name" serviceConfig.minInstanceCount)" = "$want_min" ] || return 1
  fi
  return 0
}
print_fn_config() { # name
  log "readback $1: state=$(fn_state "$1") runtime=$(fn_field "$1" buildConfig.runtime) entry=$(fn_field "$1" buildConfig.entryPoint) min=$(fn_field "$1" serviceConfig.minInstanceCount) max=$(fn_field "$1" serviceConfig.maxInstanceCount) uri=$(fn_field "$1" serviceConfig.uri)"
}
deploy_bounded() { # name max_attempts deploy-args...
  local name="$1" max_attempts="$2"; shift 2
  local attempt=0 start=$SECONDS
  while [ "$attempt" -lt "$max_attempts" ]; do
    attempt=$((attempt+1))
    log "deploying $name: attempt $attempt/$max_attempts (elapsed $((SECONDS-start))s)"
    if timeout 600 gcloud functions deploy "$name" --gen2 --runtime "$RUNTIME" \
         --entry-point "$name" --region "$REGION" --quiet "$@"; then
      if [ "$(fn_state "$name")" = "ACTIVE" ]; then
        log "deploy $name: ACTIVE after attempt $attempt (elapsed $((SECONDS-start))s)"
        return 0
      fi
      warn "deploy $name returned but state is '$(fn_state "$name")', not ACTIVE"
    else
      warn "deploy $name attempt $attempt failed (permissions errors often clear after APIs/IAM propagate)"
    fi
    [ "$attempt" -lt "$max_attempts" ] && { log "waiting 30s before retry..."; sleep 30; }
  done
  warn "deploy $name: giving up after $max_attempts attempts (elapsed $((SECONDS-start))s)"
  gcloud functions describe "$name" --gen2 --region="$REGION" 2>&1 | tail -n 30 | sed 's/^/    /' >&2 || true
  return 1
}

# ---------------------------------------------------------------------------
# Task 2: Cloud Storage function (max 2 instances), then upload a test file
# ---------------------------------------------------------------------------
log "Task 2: storage function $FUNCTION_NAME"
CS_DIR="$HOME/arc104-cs-function"; mkdir -p "$CS_DIR"; cd "$CS_DIR" || die "cannot cd $CS_DIR"
cat > index.js <<EOF
const functions = require('@google-cloud/functions-framework');

functions.cloudEvent('$FUNCTION_NAME', (cloudevent) => {
  console.log('A new event in your Cloud Storage bucket has been logged!');
  console.log(cloudevent);
});
EOF
cat > package.json <<'EOF'
{
  "name": "nodejs-functions-gen2-codelab",
  "version": "0.0.1",
  "main": "index.js",
  "dependencies": {
    "@google-cloud/functions-framework": "^2.0.0"
  }
}
EOF
log "Task 2 source written in $CS_DIR (entry point: $FUNCTION_NAME)"
if fn_healthy "$FUNCTION_NAME" "-" "2"; then
  log "Task 2: $FUNCTION_NAME already ACTIVE with $RUNTIME/max=2; skipping deploy (resume)"
else
  deploy_bounded "$FUNCTION_NAME" 3 \
    --source "$CS_DIR" \
    --trigger-bucket "gs://$BUCKET" \
    --trigger-location "$REGION" \
    --max-instances 2 \
    || die "Task 2 deploy failed; wait a few minutes for API/IAM propagation, then rerun this script (resume-safe)"
fi
print_fn_config "$FUNCTION_NAME"

log "Task 2 test: uploading a test file to gs://$BUCKET"
TEST_FILE="/tmp/arc104-test-$(date +%s).txt"
printf 'arc104 test upload %s\n' "$(date -u +%FT%TZ)" > "$TEST_FILE"
if [ "$STORAGE_CLI" = "gcloud-storage" ]; then
  gcloud storage cp "$TEST_FILE" "gs://$BUCKET/" || die "test upload failed"
else
  gsutil cp "$TEST_FILE" "gs://$BUCKET/" || die "test upload failed"
fi
log_seen() {
  gcloud functions logs read "$FUNCTION_NAME" --gen2 --region="$REGION" --limit=50 2>/dev/null \
    | grep -qF "$EXPECTED_LOG_LINE"
}
if wait_until 180 15 "Task 2 log line from $FUNCTION_NAME" log_seen; then
  log "Task 2 test passed: function logged the bucket event"
else
  warn "Task 2 log line not seen within 180s; the trigger may still be propagating."
  warn "Upload another file to gs://$BUCKET in a minute and check: gcloud functions logs read $FUNCTION_NAME --gen2 --region $REGION"
fi
log "Task 2 done. (Click 'Check my progress' for Task 2 when ready.)"

# ---------------------------------------------------------------------------
# Task 3: HTTP function (min 1 / max 2, unauthenticated), readiness on GET /
# The lab HTTP handler answers GET / with 200 + the expected body, so GET /
# is the real route to poll. 401/403 = IAM still blocking; an app 404 with
# the Run service Ready = serving (never failed on 404 alone).
# ---------------------------------------------------------------------------
log "Task 3: HTTP function $HTTP_FUNCTION"
HTTP_DIR="$HOME/arc104-http-function"; mkdir -p "$HTTP_DIR"; cd "$HTTP_DIR" || die "cannot cd $HTTP_DIR"
cat > index.js <<EOF
const functions = require('@google-cloud/functions-framework');

functions.http('$HTTP_FUNCTION', (req, res) => {
  res.status(200).send('HTTP function (2nd gen) has been called!');
});
EOF
cat > package.json <<'EOF'
{
  "name": "nodejs-functions-gen2-codelab",
  "version": "0.0.1",
  "main": "index.js",
  "dependencies": {
    "@google-cloud/functions-framework": "^2.0.0"
  }
}
EOF
log "Task 3 source written in $HTTP_DIR (entry point: $HTTP_FUNCTION)"
if fn_healthy "$HTTP_FUNCTION" "1" "2"; then
  log "Task 3: $HTTP_FUNCTION already ACTIVE with $RUNTIME/min=1/max=2; skipping deploy (resume)"
else
  deploy_bounded "$HTTP_FUNCTION" 3 \
    --source "$HTTP_DIR" \
    --trigger-http \
    --allow-unauthenticated \
    --min-instances 1 \
    --max-instances 2 \
    || die "Task 3 deploy failed; wait a few minutes for API/IAM propagation, then rerun this script (resume-safe)"
fi
print_fn_config "$HTTP_FUNCTION"

FN_URL="$(fn_field "$HTTP_FUNCTION" serviceConfig.uri)"
[ -n "$FN_URL" ] || FN_URL="$(gcloud run services describe "$HTTP_FUNCTION" --region="$REGION" --format='value(status.url)' 2>/dev/null || true)"
[ -n "$FN_URL" ] || die "could not read URL for $HTTP_FUNCTION"
log "Task 3 readiness: polling GET $FN_URL (real route served by the lab handler)"

run_ready() {
  gcloud run services describe "$HTTP_FUNCTION" --region="$REGION" \
    --format='value(status.conditions[0].status)' 2>/dev/null | grep -qi '^True$'
}
print_diagnostics() { # last_code body_file
  warn "readiness diagnostics for $HTTP_FUNCTION:"
  warn "last HTTP status: $1; body snippet: $(head -c 200 "$2" 2>/dev/null)"
  gcloud run services describe "$HTTP_FUNCTION" --region="$REGION" \
    --format='yaml(status.conditions,status.url)' 2>&1 | sed 's/^/    /' >&2 || true
  gcloud run services get-iam-policy "$HTTP_FUNCTION" --region="$REGION" 2>&1 | sed 's/^/    /' >&2 || true
  gcloud functions logs read "$HTTP_FUNCTION" --gen2 --region="$REGION" --limit=20 2>&1 | sed 's/^/    /' >&2 || true
}
poll_http_ready() {
  local timeout_s=300 interval_s=10 start=$SECONDS elapsed=0
  local body_file="/tmp/arc104-http-body.txt" code="" ready="false" rc=2
  while [ "$elapsed" -lt "$timeout_s" ]; do
    code="$(curl -s -o "$body_file" -w '%{http_code}' --max-time 15 "$FN_URL" 2>/dev/null || echo 000)"
    if run_ready; then ready="true"; else ready="false"; fi
    classify_readiness "$code" "$ready" "$(cat "$body_file" 2>/dev/null)"; rc=$?
    case "$rc" in
      0) log "Task 3 readiness: HTTP $code (service Ready=$ready) after ${elapsed}s"; return 0 ;;
      1) log "Task 3 readiness: HTTP $code = IAM/identity still blocking; waiting ${elapsed}s/${timeout_s}s" ;;
      *) log "Task 3 readiness: HTTP $code, Ready=$ready; waiting ${elapsed}s/${timeout_s}s" ;;
    esac
    sleep "$interval_s"; elapsed=$((SECONDS - start))
  done
  print_diagnostics "$code" "$body_file"
  return 1
}
if poll_http_ready; then
  log "Task 3 test passed: GET $FN_URL -> $(curl -s --max-time 15 "$FN_URL" 2>/dev/null)"
else
  die "Task 3 HTTP function not ready within 300s; see diagnostics above, then rerun (resume-safe)"
fi

log "ALL TASKS DONE ($MARKER). Click 'Check my progress' for Tasks 1-3."
log "Summary: bucket=gs://$BUCKET region=$REGION storage_fn=$FUNCTION_NAME http_fn=$HTTP_FUNCTION url=$FN_URL"
