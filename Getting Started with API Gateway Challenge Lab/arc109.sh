#!/bin/bash
# ARC109 Deploy and Secure Serverless APIs with API Gateway: Challenge Lab
# arc109 fix6-2026-12-15
# fix6: backend service account goes in the v1 top-level
#       gatewayServiceAccount field; fix5's gatewayConfig shape (from the
#       v1beta reference) drew HTTP 400 "Unknown name gatewayConfig" live.
# fix5: REST config payload uses the v1 field name openapiDocuments
#       (fix4 sent openApiDocuments + top-level backendConfig, HTTP 400);
#       every REST create now fails fast on an "error" response with the
#       real body printed instead of polling a resource that was never
#       created; operation names are parsed in full
#       (projects/.../operations/...) and polled, with operation errors
#       treated as failures; config existence is verified before the
#       gateway create.
# fix4: invoke_function_direct no longer runs inside $(...) - a function
#       called in command substitution runs in a subshell, so DIRECT_CODE
#       set inside it never reached the caller and set -u killed fix3 at
#       the Task 1 verify line (live failure 15 Dec 2026, function was
#       already ACTIVE). The helper now sets DIRECT_BODY/DIRECT_CODE
#       globals in the current shell; callers read them directly.
# fix3: ALREADY_EXISTS on any create (API, config, gateway, topic,
#       subscription) is a resume success with real stderr printed, never a
#       die (describe-guards stay, this covers describe races/flag misses);
#       runtime flag detection from --help for functions list regions flag
#       and api-gateway create flags (missing --location/--openapi-spec
#       routes to REST); REST creates print ALREADY_EXISTS resume;
#       deploy retry wait prints elapsed progress.
# Manual Last Updated October 13, 2026 (skills.google focuses/61484, course 662)
# Tasks: 1) Gen2 Cloud Run function gcfunction (nodejs22, public) returning "Hello World!"
#        2) API Gateway gcfunction-api exposing GET /gcfunction via openapispec.yaml
#        3) Pub/Sub topic demo-topic (+default subscription), redeploy function to
#           publish on invoke, invoke via gateway, verify message in subscription.
# Runs straight through; the only pause is a confirm before a destructive
# gateway/config delete-recreate repair (only entered if the route stays broken).
# Resume-safe: reruns detect finished tasks and skip them.

set -u
MARKER="arc109 fix6-2026-12-15"
echo "=== $MARKER ==="

FUNCTION_NAME="gcfunction"
API_ID="gcfunction-api"
CONFIG_ID="gcfunction-api"
GATEWAY_ID="gcfunction-api"
DISPLAY_NAME="gcfunction API"
TOPIC_ID="demo-topic"
SUBSCRIPTION_ID="demo-topic-sub"
RUNTIME="nodejs22"
ENTRY_POINT="helloHttp"
ROUTE_PATH="/gcfunction"

WORKDIR="$HOME/arc109-work"
mkdir -p "$WORKDIR"
cd "$WORKDIR" || { echo "ERROR: cannot cd $WORKDIR"; exit 1; }
echo "Working directory: $WORKDIR"

# ---------- Project auto-detect (print; prompt only if detection fails) ----------
PROJECT_ID="$(gcloud config get-value project 2>/dev/null | tr -d '[:space:]')"
if [ -z "$PROJECT_ID" ] || [ "$PROJECT_ID" = "(unset)" ]; then
  PROJECT_ID="${DEVSHELL_PROJECT_ID:-${GOOGLE_CLOUD_PROJECT:-}}"
fi
if [ -z "$PROJECT_ID" ]; then
  read -p "Project ID auto-detection failed. Copy your Project ID from the lab panel: " PROJECT_ID
fi
if [ -z "$PROJECT_ID" ]; then echo "ERROR: no Project ID."; exit 1; fi
echo "Project ID: $PROJECT_ID"
gcloud config set project "$PROJECT_ID" >/dev/null 2>&1 || true

PROJECT_NUMBER="$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)' 2>/dev/null | tr -d '[:space:]')"
if [ -z "$PROJECT_NUMBER" ]; then echo "ERROR: cannot describe project $PROJECT_ID"; exit 1; fi
echo "Project number: $PROJECT_NUMBER"
BACKEND_SA="${PROJECT_NUMBER}-compute@developer.gserviceaccount.com"
echo "Backend service account (Compute Engine default): $BACKEND_SA"

# ---------- Region: instance-randomised, copy from Task 1 / Task 2 Location ----------
if [ -n "${REGION:-}" ]; then
  echo "REGION taken from environment: $REGION"
else
  read -p "Copy the REGION from your lab Task 1 text (e.g. us-east1 or us-central1): " REGION
fi
if ! echo "$REGION" | grep -Eq '^[a-z]+(-[a-z]+)+[0-9]+$'; then
  echo "ERROR: REGION '$REGION' does not look like a GCP region (e.g. us-east1). Re-run and copy it exactly from the task text."
  exit 1
fi
echo "Region: $REGION"

# ---------- Runtime-validate pre-provisioned resources ----------
echo "--- Validating pre-provisioned resources ---"
if gcloud iam service-accounts describe "$BACKEND_SA" --project="$PROJECT_ID" >/dev/null 2>&1; then
  echo "OK: backend service account exists: $BACKEND_SA"
else
  echo "Service account describe failed; listing service accounts to confirm:"
  gcloud iam service-accounts list --project="$PROJECT_ID" --format='value(email)' 2>/dev/null || true
  echo "ERROR: Compute Engine default service account $BACKEND_SA not confirmed. It is required as the gateway backend service account."
  exit 1
fi
echo "Existing functions in $REGION (before changes):"
# fix3: list flag spelling varies (--regions vs --region); detect from
# --help, and if the list is still rejected, print stderr and retry once
# with the other spelling immediately (no silent poll).
if gcloud functions list --help 2>&1 | grep -qE -- '--regions([=[:space:]]|$)'; then
  FUNCTIONS_LIST_REGION_FLAG="--regions"
elif gcloud functions list --help 2>&1 | grep -qE -- '--region([=[:space:]]|$)'; then
  FUNCTIONS_LIST_REGION_FLAG="--region"
else
  FUNCTIONS_LIST_REGION_FLAG="--regions"
fi
echo "Flag detection: gcloud functions list uses $FUNCTIONS_LIST_REGION_FLAG (from --help)."
if FN_LIST_OUT="$(gcloud functions list $FUNCTIONS_LIST_REGION_FLAG="$REGION" --project="$PROJECT_ID" --format='value(name,state)' 2>&1)"; then
  [ -n "$FN_LIST_OUT" ] && echo "$FN_LIST_OUT" || echo "(none listed)"
else
  echo "$FN_LIST_OUT" >&2
  if echo "$FN_LIST_OUT" | grep -qiE 'unrecognized arguments|no such option|unknown flag'; then
    ALT_FLAG="--region"; [ "$FUNCTIONS_LIST_REGION_FLAG" = "--region" ] && ALT_FLAG="--regions"
    echo "Retrying functions list immediately with $ALT_FLAG..."
    FUNCTIONS_LIST_REGION_FLAG="$ALT_FLAG"
    gcloud functions list $FUNCTIONS_LIST_REGION_FLAG="$REGION" --project="$PROJECT_ID" --format='value(name,state)' 2>&1 || echo "(none listed / list failed)"
  else
    echo "(none listed / list failed)"
  fi
fi
echo "Existing Pub/Sub topics (before changes):"
gcloud pubsub topics list --project="$PROJECT_ID" --format='value(name)' 2>/dev/null || echo "(none listed / list failed)"

# ---------- APIs: check-first, warn-continue ----------
echo "--- Enabling APIs (check-first) ---"
ENABLED_APIS="$(gcloud services list --enabled --project="$PROJECT_ID" --format='value(config.name)' 2>/dev/null || true)"
for api in apigateway.googleapis.com cloudfunctions.googleapis.com run.googleapis.com cloudbuild.googleapis.com artifactregistry.googleapis.com pubsub.googleapis.com servicemanagement.googleapis.com servicecontrol.googleapis.com; do
  if echo "$ENABLED_APIS" | grep -qx "$api"; then
    echo "Already enabled: $api"
  else
    echo "Enabling: $api"
    if ! gcloud services enable "$api" --project="$PROJECT_ID" --quiet 2>/tmp/arc109-api-enable.err; then
      echo "WARNING: could not enable $api (student accounts often lack permission). Continuing; will fail later only if the API truly does not work."
      sed 's/^/    /' /tmp/arc109-api-enable.err 2>/dev/null | head -5
    fi
  fi
done

# ---------- IAM grants (check-first, warn-continue) ----------
echo "--- IAM grants (check-first) ---"
# fix2: try --condition=None first (required non-interactively when the
# policy already contains conditional bindings); only if the installed
# gcloud rejects that flag as unrecognized/unknown, retry once without it.
# Real stderr is captured (kept in /tmp/arc109-iam.err) and printed per
# failed attempt; the route that succeeded is printed. Mirrors the GSP315
# fix3 grant_with_condition_fallback pattern.
grant_with_condition_fallback() { # label command...
  local label="$1"; shift
  local grant_err=""
  if grant_err="$("$@" --condition=None 2>&1 >/dev/null)"; then
    echo "$label: granted (--condition=None route)."
    return 0
  fi
  printf '%s\n' "$grant_err" > /tmp/arc109-iam.err
  if grep -qiE 'unrecognized arguments|no such option|unknown flag|invalid choice.*--condition|--condition.*(not|invalid)' <<<"$grant_err"; then
    echo "WARNING: $label: installed gcloud rejects --condition; first-attempt stderr was:" >&2
    sed 's/^/    /' /tmp/arc109-iam.err >&2 || true
    echo "$label: retrying without the flag..."
    if grant_err="$("$@" 2>&1 >/dev/null)"; then
      echo "$label: granted (fallback route without --condition)."
      return 0
    fi
    printf '%s\n' "$grant_err" > /tmp/arc109-iam.err
  fi
  sed 's/^/    /' /tmp/arc109-iam.err >&2 || true
  return 1
}

grant_if_missing() { # member role label
  local member="$1" role="$2" label="$3"
  if gcloud projects get-iam-policy "$PROJECT_ID" --format=json 2>/dev/null | grep -q "\"$member\"" && \
     gcloud projects get-iam-policy "$PROJECT_ID" --format=json 2>/dev/null | grep -q "\"$role\""; then
    echo "IAM binding present (member+role seen in policy): $label"
  else
    echo "Granting $role to $member ($label)"
    if ! grant_with_condition_fallback "IAM grant $label" \
        gcloud projects add-iam-policy-binding "$PROJECT_ID" --member="serviceAccount:$member" --role="$role" --quiet; then
      echo "WARNING: grant failed for $label; continuing (binding may already exist or student lacks permission)."
    fi
  fi
}
grant_if_missing "${PROJECT_NUMBER}@cloudbuild.gserviceaccount.com" "roles/artifactregistry.writer" "Cloud Build can push Gen2 build artifacts"
grant_if_missing "$BACKEND_SA" "roles/pubsub.publisher" "Function runtime SA can publish to demo-topic"

# ---------- fix3: ALREADY_EXISTS tolerance + flag detection ----------
# create_or_exists <label> <command...>: prints real stderr; ALREADY_EXISTS
# (or "already exists") is a resume success, any other failure returns 1.
create_or_exists() {
  local label="$1"; shift
  local out rc
  out="$("$@" 2>&1)"; rc=$?
  if [ "$rc" = "0" ]; then
    [ -n "$out" ] && echo "$out"
    return 0
  fi
  echo "$out" >&2
  if echo "$out" | grep -qiE 'ALREADY_EXISTS|already exists'; then
    echo "$label: ALREADY_EXISTS - treating as resume success, continuing."
    return 0
  fi
  return 1
}
# flag_present <help-command...> <flag>: 0 if --help advertises the flag.
flag_present() {
  local flag="$1"; shift
  "$@" --help 2>&1 | grep -qE -- "${flag}([=[:space:]]|$)"
}

# ---------- CLI capability check + REST fallback route ----------
echo "--- CLI capability check ---"
USE_REST_GATEWAY=0
if gcloud api-gateway --help >/dev/null 2>&1 && gcloud api-gateway gateways create --help >/dev/null 2>&1; then
  echo "ROUTE: gcloud api-gateway CLI available."
else
  USE_REST_GATEWAY=1
  echo "ROUTE: gcloud api-gateway CLI missing -> REST fallback via https://apigateway.googleapis.com/v1 will be used for API/config/gateway creation."
fi
# fix3: verify the create flags this script relies on; route to REST if the
# installed CLI spells them differently (never guess a spelling silently).
if [ "$USE_REST_GATEWAY" = "0" ]; then
  if flag_present "--location" gcloud api-gateway gateways create && \
     flag_present "--api-config" gcloud api-gateway gateways create && \
     flag_present "--openapi-spec" gcloud api-gateway api-configs create && \
     flag_present "--backend-auth-service-account" gcloud api-gateway api-configs create; then
    echo "Flag detection: api-gateway create flags confirmed from --help (--location, --api-config, --openapi-spec, --backend-auth-service-account)."
  else
    USE_REST_GATEWAY=1
    echo "Flag detection: installed api-gateway CLI lacks an expected create flag (see --help); routing API/config/gateway creation to REST instead of guessing spellings."
  fi
fi
# fix3: FUNCTIONS_LIST_REGION_FLAG was detected from --help above (before
# the pre-change listing) and is reused for any later list call.
API_DISPLAY_FLAG=""
if [ "$USE_REST_GATEWAY" = "0" ] && gcloud api-gateway apis create --help 2>/dev/null | grep -q -- '--display-name'; then
  API_DISPLAY_FLAG="--display-name=$DISPLAY_NAME"
fi
CONFIG_DISPLAY_FLAG=""
if [ "$USE_REST_GATEWAY" = "0" ] && gcloud api-gateway api-configs create --help 2>/dev/null | grep -q -- '--display-name'; then
  CONFIG_DISPLAY_FLAG="--display-name=$DISPLAY_NAME"
fi
GATEWAY_DISPLAY_FLAG=""
if [ "$USE_REST_GATEWAY" = "0" ] && gcloud api-gateway gateways create --help 2>/dev/null | grep -q -- '--display-name'; then
  GATEWAY_DISPLAY_FLAG="--display-name=$DISPLAY_NAME"
fi

# ---------- Readiness classification (mock-tested: 200 pass / 404+ACTIVE pass / 403 fail) ----------
# classify_gateway_response <http_code> <gateway_state>
# returns 0=PASS, 1=FAIL_AUTH, 2=RETRY
classify_gateway_response() {
  local code="$1" state="$2"
  case "$code" in
    200) echo "PASS"; return 0 ;;
    401|403) echo "FAIL_AUTH"; return 1 ;;
    404)
      if [ "$state" = "ACTIVE" ]; then
        echo "PASS_READY_404"; return 0
      fi
      echo "RETRY"; return 2 ;;
    *) echo "RETRY"; return 2 ;;
  esac
}

print_function_diagnostics() {
  echo "--- Function diagnostics ---"
  gcloud functions describe "$FUNCTION_NAME" --region="$REGION" --gen2 --project="$PROJECT_ID" 2>&1 | head -40 || true
  echo "--- Function IAM policy ---"
  gcloud functions get-iam-policy "$FUNCTION_NAME" --region="$REGION" --gen2 --project="$PROJECT_ID" 2>&1 | head -30 || true
  echo "--- Last 20 function log lines ---"
  gcloud functions logs read "$FUNCTION_NAME" --region="$REGION" --gen2 --project="$PROJECT_ID" --limit=20 2>&1 | tail -20 || true
}
print_gateway_diagnostics() {
  echo "--- Gateway diagnostics ---"
  if [ "$USE_REST_GATEWAY" = "0" ]; then
    gcloud api-gateway gateways describe "$GATEWAY_ID" --location="$REGION" --project="$PROJECT_ID" 2>&1 | head -40 || true
    gcloud api-gateway api-configs describe "$CONFIG_ID" --api="$API_ID" --project="$PROJECT_ID" 2>&1 | head -40 || true
    echo "--- Recent API Gateway operations ---"
    gcloud api-gateway operations list --project="$PROJECT_ID" --limit=5 2>&1 | head -30 || true
  else
    echo "REST route: GET https://apigateway.googleapis.com/v1/projects/$PROJECT_ID/locations/$REGION/gateways/$GATEWAY_ID"
  fi
  echo "Last gateway HTTP code: ${LAST_GW_CODE:-none}"
  echo "Last gateway body snippet: $(echo "${LAST_GW_BODY:-}" | head -c 300)"
}

function_state() {
  # Uppercase-normalized (GSP380 fix4 lesson: human-cased state strings
  # like "Done" must never fail an enum comparison like "ACTIVE").
  gcloud functions describe "$FUNCTION_NAME" --region="$REGION" --gen2 --project="$PROJECT_ID" --format='value(state)' 2>/dev/null | tr -d '[:space:]' | tr '[:lower:]' '[:upper:]'
}
function_uri() {
  gcloud functions describe "$FUNCTION_NAME" --region="$REGION" --gen2 --project="$PROJECT_ID" --format='value(serviceConfig.uri)' 2>/dev/null | tr -d '[:space:]'
}
DIRECT_BODY=""; DIRECT_CODE=""
invoke_function_direct() { # sets DIRECT_BODY and DIRECT_CODE globals; call WITHOUT $(...) so the globals survive (fix4)
  local uri="$1"
  DIRECT_BODY="$(curl -s -m 30 -w '\n%{http_code}' "$uri/" 2>/dev/null || true)"
  DIRECT_CODE="$(echo "$DIRECT_BODY" | tail -1)"
  DIRECT_BODY="$(echo "$DIRECT_BODY" | sed '$d')"
}

wait_function_active() { # bounded 5 min
  local waited=0 state=""
  while [ "$waited" -lt 300 ]; do
    state="$(function_state)"
    echo "Function state: ${state:-unknown} (waited ${waited}s)"
    if [ "$state" = "ACTIVE" ]; then return 0; fi
    sleep 15; waited=$((waited+15))
  done
  echo "ERROR: function did not reach ACTIVE within 300s."
  print_function_diagnostics
  return 1
}

deploy_function() { # bounded retries for API propagation (lab note: wait a few minutes, retry)
  local attempt=1
  while [ "$attempt" -le 3 ]; do
    echo "Deploy attempt $attempt/3: $FUNCTION_NAME ($RUNTIME, Gen2, entry $ENTRY_POINT)"
    if gcloud functions deploy "$FUNCTION_NAME" --gen2 --region="$REGION" --runtime="$RUNTIME" \
        --trigger-http --allow-unauthenticated --entry-point="$ENTRY_POINT" \
        --source=. --project="$PROJECT_ID" --quiet; then
      return 0
    fi
    echo "Deploy attempt $attempt failed; waiting 45s (API propagation) then retrying."
    local w=0
    while [ "$w" -lt 45 ]; do sleep 15; w=$((w+15)); echo "  ...waiting for API propagation (${w}s/45s)"; done
    attempt=$((attempt+1))
  done
  echo "ERROR: function deploy failed after 3 attempts."
  print_function_diagnostics
  return 1
}

write_task1_code() {
  cat > index.js <<'EOF'
const functions = require('@google-cloud/functions-framework');

exports.helloHttp = functions.http('helloHttp', (req, res) => {
  res.status(200).send('Hello World!');
});
EOF
  cat > package.json <<'EOF'
{
  "dependencies": {
    "@google-cloud/functions-framework": "^3.0.0"
  }
}
EOF
}

write_task3_code() {
  cat > index.js <<'EOF'
/**
 * Responds to any HTTP request.
 *
 * @param {!express:Request} req HTTP request context.
 * @param {!express:Response} res HTTP response context.
 */
const {PubSub} = require('@google-cloud/pubsub');

const pubsub = new PubSub();

const topic = pubsub.topic('demo-topic');

const functions = require('@google-cloud/functions-framework');

exports.helloHttp = functions.http('helloHttp', (req, res) => {

  // Send a message to the topic
  topic.publishMessage({data: Buffer.from('Hello from Cloud Run functions!')});

  res.status(200).send("Message sent to Topic demo-topic!");

});
EOF
  cat > package.json <<'EOF'
{
  "dependencies": {
    "@google-cloud/functions-framework": "^3.0.0",
    "@google-cloud/pubsub": "^3.4.1"
  }
}
EOF
}

# ---------- Task 1: Create a Cloud Run function ----------
echo "=== Task 1: Cloud Run function $FUNCTION_NAME ==="
TASK3_CODE_DEPLOYED=0
EXISTING_STATE="$(function_state)"
if [ -n "$EXISTING_STATE" ]; then
  echo "Function already exists (state: $EXISTING_STATE). Checking which code version is live (resume detection)."
  wait_function_active || exit 1
  URI="$(function_uri)"
  invoke_function_direct "$URI"; BODY="$DIRECT_BODY"
  echo "Direct invoke GET $URI/ -> HTTP $DIRECT_CODE body: $BODY"
  case "$BODY" in
    *"Message sent to Topic demo-topic"*)
      echo "RESUME: Task 3 code already deployed. Skipping Task 1 deploy and Task 3 redeploy."
      TASK3_CODE_DEPLOYED=1 ;;
    *"Hello World"*)
      echo "RESUME: Task 1 code live. Skipping Task 1 deploy." ;;
    *)
      echo "Function responds unexpectedly; redeploying Task 1 code."
      write_task1_code; deploy_function || exit 1; wait_function_active || exit 1 ;;
  esac
else
  write_task1_code
  deploy_function || exit 1
  wait_function_active || exit 1
fi
URI="$(function_uri)"
if [ -z "$URI" ]; then
  URI="https://${FUNCTION_NAME}-${PROJECT_NUMBER}.${REGION}.run.app"
  echo "Function URI not returned by describe; constructed from lab pattern: $URI"
else
  echo "Function URI (from describe): $URI"
fi
invoke_function_direct "$URI"; BODY="$DIRECT_BODY"
echo "Task 1 verify: GET $URI/ -> HTTP $DIRECT_CODE body: $BODY"
if [ "$TASK3_CODE_DEPLOYED" = "0" ]; then
  case "$BODY" in
    *"Hello World"*) echo "Task 1 OK: function returns Hello World! (you may click Check my progress for Task 1 now; script continues)" ;;
    *) echo "WARNING: expected 'Hello World!' from Task 1 code. Continuing; diagnostics:"; print_function_diagnostics ;;
  esac
fi

# ---------- Task 2: Create an API Gateway ----------
echo "=== Task 2: API Gateway $API_ID ==="
cat > openapispec.yaml <<EOF
swagger: '2.0'
info:
  title: gcfunction API
  description: Sample API on API Gateway with a Google Cloud Run functions backend
  version: 1.0.0
schemes:
  - https
produces:
  - application/json
x-google-backend:
  address: ${URI}
paths:
  /gcfunction:
    get:
      summary: gcfunction
      operationId: gcfunction
      responses:
        '200':
          description: A successful response
          schema:
            type: string
EOF
echo "openapispec.yaml backend address: $URI"

gateway_state() {
  if [ "$USE_REST_GATEWAY" = "0" ]; then
    gcloud api-gateway gateways describe "$GATEWAY_ID" --location="$REGION" --project="$PROJECT_ID" --format='value(state)' 2>/dev/null | tr -d '[:space:]' | tr '[:lower:]' '[:upper:]'
  else
    curl -s -m 30 -H "Authorization: Bearer $(gcloud auth print-access-token 2>/dev/null)" \
      "https://apigateway.googleapis.com/v1/projects/$PROJECT_ID/locations/$REGION/gateways/$GATEWAY_ID" 2>/dev/null \
      | grep -o '"state": *"[^"]*"' | head -1 | sed 's/.*: *"//;s/"//' | tr '[:lower:]' '[:upper:]'
  fi
}
gateway_hostname() {
  if [ "$USE_REST_GATEWAY" = "0" ]; then
    gcloud api-gateway gateways describe "$GATEWAY_ID" --location="$REGION" --project="$PROJECT_ID" --format='value(defaultHostname)' 2>/dev/null | tr -d '[:space:]'
  else
    curl -s -m 30 -H "Authorization: Bearer $(gcloud auth print-access-token 2>/dev/null)" \
      "https://apigateway.googleapis.com/v1/projects/$PROJECT_ID/locations/$REGION/gateways/$GATEWAY_ID" 2>/dev/null \
      | grep -o '"defaultHostname": *"[^"]*"' | head -1 | sed 's/.*: *"//;s/"//'
  fi
}

create_api_gateway_cli() {
  if gcloud api-gateway apis describe "$API_ID" --project="$PROJECT_ID" >/dev/null 2>&1; then
    echo "RESUME: API $API_ID already exists. Skipping API create."
  else
    echo "Creating API $API_ID"
    # shellcheck disable=SC2086
    create_or_exists "API $API_ID" gcloud api-gateway apis create "$API_ID" $API_DISPLAY_FLAG --project="$PROJECT_ID" --quiet || return 1
  fi
  if gcloud api-gateway api-configs describe "$CONFIG_ID" --api="$API_ID" --project="$PROJECT_ID" >/dev/null 2>&1; then
    echo "RESUME: API config $CONFIG_ID already exists. Skipping config create (route check below will catch a stale backend)."
  else
    echo "Creating API config $CONFIG_ID from openapispec.yaml (backend SA: $BACKEND_SA)"
    # shellcheck disable=SC2086
    create_or_exists "API config $CONFIG_ID" gcloud api-gateway api-configs create "$CONFIG_ID" --api="$API_ID" --openapi-spec=openapispec.yaml \
      --backend-auth-service-account="$BACKEND_SA" $CONFIG_DISPLAY_FLAG --project="$PROJECT_ID" --quiet || return 1
  fi
  local st; st="$(gateway_state)"
  if [ -n "$st" ]; then
    echo "RESUME: Gateway $GATEWAY_ID already exists (state: $st). Skipping gateway create."
  else
    echo "Creating gateway $GATEWAY_ID in $REGION (lab note: creation takes ~10 minutes)"
    # shellcheck disable=SC2086
    create_or_exists "Gateway $GATEWAY_ID" gcloud api-gateway gateways create "$GATEWAY_ID" --api="$API_ID" --api-config="$CONFIG_ID" \
      --location="$REGION" $GATEWAY_DISPLAY_FLAG --project="$PROJECT_ID" --quiet || return 1
  fi
}

rest_poll_operation() { # full operation resource name, bounded 20 min
  local op="$1" waited=0 resp=""
  while [ "$waited" -lt 1200 ]; do
    resp="$(curl -s -m 30 -H "Authorization: Bearer $(gcloud auth print-access-token 2>/dev/null)" "https://apigateway.googleapis.com/v1/$op" 2>/dev/null)"
    if echo "$resp" | grep -q '"done": *true'; then
      if echo "$resp" | grep -q '"error"'; then
        echo "ERROR: operation $op finished with an error: $(echo "$resp" | head -c 600)"
        return 1
      fi
      echo "Operation $op done=true (waited ${waited}s)"
      return 0
    fi
    echo "Operation $op done=false (waited ${waited}s)"
    sleep 30; waited=$((waited+30))
  done
  echo "ERROR: operation $op did not finish within 1200s."
  return 1
}

# fix5: a REST create that returns an "error" object must fail fast with the
# real response printed, never fall through to polling a resource that was
# never created (live failure 15 Dec 2026: config create 400'd on wrong
# JSON field names, then the script polled a nonexistent gateway for 20 min).
rest_create_or_fail() { # label, response; polls the returned operation
  local label="$1" resp="$2"
  if echo "$resp" | grep -qiE 'ALREADY_EXISTS|already exists'; then
    echo "$label: ALREADY_EXISTS (REST) - treating as resume success. Response: $(echo "$resp" | head -c 300)"
    return 0
  fi
  if echo "$resp" | grep -q '"error"'; then
    echo "ERROR: $label create failed (REST). Response: $(echo "$resp" | head -c 800)"
    return 1
  fi
  local op; op="$(echo "$resp" | grep -o '"name": *"projects/[^"]*/operations/[^"]*"' | head -1 | sed 's/.*: *"//;s/"//')"
  if [ -n "$op" ]; then
    rest_poll_operation "$op" || return 1
  else
    echo "$label create response (no operation name found): $(echo "$resp" | head -c 300)"
  fi
  return 0
}

create_api_gateway_rest() {
  local token; token="$(gcloud auth print-access-token 2>/dev/null)"
  local base="https://apigateway.googleapis.com/v1/projects/$PROJECT_ID/locations/global/apis"
  if curl -s -m 30 -H "Authorization: Bearer $token" "$base/$API_ID" | grep -q '"name"'; then
    echo "RESUME: API $API_ID already exists (REST). Skipping API create."
  else
    echo "Creating API $API_ID via REST"
    local resp; resp="$(curl -s -m 60 -X POST -H "Authorization: Bearer $token" -H 'Content-Type: application/json' \
      "$base?apiId=$API_ID" -d "{\"displayName\":\"$DISPLAY_NAME\"}")"
    rest_create_or_fail "API $API_ID" "$resp" || return 1
  fi
  if curl -s -m 30 -H "Authorization: Bearer $token" "$base/$API_ID/configs/$CONFIG_ID" | grep -q '"name"'; then
    echo "RESUME: API config $CONFIG_ID already exists (REST). Skipping config create."
  else
    echo "Creating API config $CONFIG_ID via REST"
    local b64; b64="$(base64 -w0 openapispec.yaml)"
    # fix6: REST field names per the v1 reference (verified live 15 Dec
    # 2026): openapiDocuments (lowercase "api") and the top-level
    # gatewayServiceAccount. v1 has no gatewayConfig/backendConfig field
    # (that shape is v1beta/Terraform); sending it draws HTTP 400
    # "Unknown name gatewayConfig at 'api_config'".
    local resp; resp="$(curl -s -m 60 -X POST -H "Authorization: Bearer $token" -H 'Content-Type: application/json' \
      "$base/$API_ID/configs?apiConfigId=$CONFIG_ID" \
      -d "{\"displayName\":\"$DISPLAY_NAME\",\"openapiDocuments\":[{\"document\":{\"path\":\"openapispec.yaml\",\"contents\":\"$b64\"}}],\"gatewayServiceAccount\":\"$BACKEND_SA\"}")"
    rest_create_or_fail "API config $CONFIG_ID" "$resp" || return 1
  fi
  if ! curl -s -m 30 -H "Authorization: Bearer $token" "$base/$API_ID/configs/$CONFIG_ID" | grep -q '"name"'; then
    echo "ERROR: API config $CONFIG_ID still not visible after create; refusing to create a gateway against a missing config."
    return 1
  fi
  local st; st="$(gateway_state)"
  if [ -n "$st" ]; then
    echo "RESUME: Gateway $GATEWAY_ID already exists (state: $st). Skipping gateway create."
  else
    echo "Creating gateway $GATEWAY_ID via REST (takes ~10 minutes)"
    local resp; resp="$(curl -s -m 60 -X POST -H "Authorization: Bearer $token" -H 'Content-Type: application/json' \
      "https://apigateway.googleapis.com/v1/projects/$PROJECT_ID/locations/$REGION/gateways?gatewayId=$GATEWAY_ID" \
      -d "{\"displayName\":\"$DISPLAY_NAME\",\"apiConfig\":\"projects/$PROJECT_ID/locations/global/apis/$API_ID/configs/$CONFIG_ID\"}")"
    rest_create_or_fail "Gateway $GATEWAY_ID" "$resp" || return 1
  fi
}

if [ "$USE_REST_GATEWAY" = "0" ]; then
  create_api_gateway_cli || { echo "ERROR: API Gateway creation failed (CLI route)."; print_gateway_diagnostics; exit 1; }
else
  create_api_gateway_rest || { echo "ERROR: API Gateway creation failed (REST route)."; print_gateway_diagnostics; exit 1; }
fi

# Wait for gateway ACTIVE (bounded 20 min; lab says ~10 min)
GW_WAITED=0; GW_STATE=""
while [ "$GW_WAITED" -lt 1200 ]; do
  GW_STATE="$(gateway_state)"
  echo "Gateway state: ${GW_STATE:-unknown} (waited ${GW_WAITED}s)"
  if [ "$GW_STATE" = "ACTIVE" ]; then break; fi
  if [ "$GW_STATE" = "FAILED" ] || [ "$GW_STATE" = "DELETING" ]; then
    echo "ERROR: gateway entered state $GW_STATE."
    print_gateway_diagnostics; exit 1
  fi
  sleep 30; GW_WAITED=$((GW_WAITED+30))
done
if [ "$GW_STATE" != "ACTIVE" ]; then
  echo "ERROR: gateway did not reach ACTIVE within 1200s."
  print_gateway_diagnostics; exit 1
fi
GW_HOST="$(gateway_hostname)"
if [ -z "$GW_HOST" ]; then echo "ERROR: gateway ACTIVE but no defaultHostname returned."; print_gateway_diagnostics; exit 1; fi
GATEWAY_URL="https://${GW_HOST}${ROUTE_PATH}"
echo "Gateway URL: https://$GW_HOST"
echo "Gateway test route (from lab OpenAPI paths): GET $GATEWAY_URL"

# Poll the real gateway route. 200=PASS. 401/403=auth blocked (fail).
# 404 with gateway ACTIVE = gateway serving but route/backend mismatch:
# readiness passes (backend verified directly), then a bounded retry looks
# for a real 200; only a persistently broken route enters the repair path.
LAST_GW_CODE=""; LAST_GW_BODY=""
poll_gateway_route() { # bounded seconds; returns 0 on 200, 3 on persistent 404+ACTIVE, 1 on auth fail
  local bound="$1" waited=0 verdict=""
  while [ "$waited" -lt "$bound" ]; do
    LAST_GW_BODY="$(curl -s -m 30 -w '\n%{http_code}' "$GATEWAY_URL" 2>/dev/null || true)"
    LAST_GW_CODE="$(echo "$LAST_GW_BODY" | tail -1)"
    LAST_GW_BODY="$(echo "$LAST_GW_BODY" | sed '$d')"
    GW_STATE="$(gateway_state)"
    verdict="$(classify_gateway_response "$LAST_GW_CODE" "$GW_STATE")"
    echo "GET $GATEWAY_URL -> HTTP $LAST_GW_CODE (gateway $GW_STATE) verdict=$verdict body: $(echo "$LAST_GW_BODY" | head -c 120)"
    case "$verdict" in
      PASS) return 0 ;;
      FAIL_AUTH)
        echo "ERROR: gateway route blocked by auth/IAM (HTTP $LAST_GW_CODE). 401/403 means identity/IAM still blocks the request."
        print_gateway_diagnostics; print_function_diagnostics; return 1 ;;
      PASS_READY_404)
        echo "Gateway is ACTIVE and serving, but $ROUTE_PATH returned 404. Verifying backend directly before deciding:"
        local b; invoke_function_direct "$URI"; b="$DIRECT_BODY"
        echo "Backend direct GET $URI/ -> HTTP $DIRECT_CODE body: $b"
        echo "Backend reachable; gateway route mismatch suspected (stale config backend or spec path). Retrying route for a real 200..." ;;
      *) echo "Route not ready yet; retrying..." ;;
    esac
    sleep 20; waited=$((waited+20))
  done
  if [ "$LAST_GW_CODE" = "404" ] && [ "$GW_STATE" = "ACTIVE" ]; then return 3; fi
  echo "ERROR: gateway route did not return 200 within ${bound}s (last HTTP $LAST_GW_CODE)."
  print_gateway_diagnostics
  return 1
}

poll_gateway_route 300
ROUTE_RC=$?
if [ "$ROUTE_RC" = "3" ]; then
  echo "Gateway ACTIVE but route $ROUTE_PATH persistently 404: the existing API config likely points at a stale backend."
  echo "Repair requires DELETING the gateway and API config and recreating them with the current backend ($URI)."
  echo "This is destructive and blocks the Task 2 check until recreation finishes (~10 min)."
  read -p "Type RECREATE to delete and recreate gateway+config, or anything else to stop here: " CONFIRM
  if [ "$CONFIRM" != "RECREATE" ]; then
    echo "Stopped before destructive repair. Fix the config backend to $URI, then rerun this script (resume-safe)."
    print_gateway_diagnostics
    exit 1
  fi
  if [ "$USE_REST_GATEWAY" = "0" ]; then
    gcloud api-gateway gateways delete "$GATEWAY_ID" --location="$REGION" --project="$PROJECT_ID" --quiet || true
    gcloud api-gateway api-configs delete "$CONFIG_ID" --api="$API_ID" --project="$PROJECT_ID" --quiet || true
  else
    TOKEN="$(gcloud auth print-access-token 2>/dev/null)"
    curl -s -m 60 -X DELETE -H "Authorization: Bearer $TOKEN" "https://apigateway.googleapis.com/v1/projects/$PROJECT_ID/locations/$REGION/gateways/$GATEWAY_ID" >/dev/null || true
    sleep 60
    curl -s -m 60 -X DELETE -H "Authorization: Bearer $TOKEN" "https://apigateway.googleapis.com/v1/projects/$PROJECT_ID/locations/global/apis/$API_ID/configs/$CONFIG_ID" >/dev/null || true
  fi
  if [ "$USE_REST_GATEWAY" = "0" ]; then create_api_gateway_cli || exit 1; else create_api_gateway_rest || exit 1; fi
  GW_WAITED=0; GW_STATE=""
  while [ "$GW_WAITED" -lt 1200 ]; do
    GW_STATE="$(gateway_state)"; echo "Gateway state: ${GW_STATE:-unknown} (waited ${GW_WAITED}s)"
    [ "$GW_STATE" = "ACTIVE" ] && break
    sleep 30; GW_WAITED=$((GW_WAITED+30))
  done
  [ "$GW_STATE" = "ACTIVE" ] || { echo "ERROR: recreated gateway not ACTIVE in 1200s."; print_gateway_diagnostics; exit 1; }
  GW_HOST="$(gateway_hostname)"; GATEWAY_URL="https://${GW_HOST}${ROUTE_PATH}"
  echo "Recreated gateway URL: https://$GW_HOST"
  poll_gateway_route 300 || { echo "ERROR: route still not 200 after recreate."; print_gateway_diagnostics; exit 1; }
elif [ "$ROUTE_RC" != "0" ]; then
  exit 1
fi
echo "Task 2 OK: GET $GATEWAY_URL returns 200 (you may click Check my progress for Task 2 now; script continues)"

# ---------- Task 3: Pub/Sub topic + publish via API backend ----------
echo "=== Task 3: Pub/Sub topic $TOPIC_ID ==="
if gcloud pubsub topics describe "$TOPIC_ID" --project="$PROJECT_ID" >/dev/null 2>&1; then
  echo "RESUME: Topic $TOPIC_ID already exists. Skipping topic create."
else
  create_or_exists "Topic $TOPIC_ID" gcloud pubsub topics create "$TOPIC_ID" --project="$PROJECT_ID" || { echo "ERROR: topic create failed."; exit 1; }
fi
# Lab: keep "create a default subscription" enabled. CLI topic create makes
# none, so create the default subscription explicitly (name demo-topic-sub).
if gcloud pubsub subscriptions describe "$SUBSCRIPTION_ID" --project="$PROJECT_ID" >/dev/null 2>&1; then
  echo "RESUME: Subscription $SUBSCRIPTION_ID already exists. Skipping subscription create."
else
  create_or_exists "Subscription $SUBSCRIPTION_ID" gcloud pubsub subscriptions create "$SUBSCRIPTION_ID" --topic="$TOPIC_ID" --project="$PROJECT_ID" || { echo "ERROR: subscription create failed."; exit 1; }
fi

if [ "$TASK3_CODE_DEPLOYED" = "1" ]; then
  echo "RESUME: Task 3 code already live. Skipping redeploy."
else
  write_task3_code
  deploy_function || exit 1
  wait_function_active || exit 1
  URI="$(function_uri)"; [ -n "$URI" ] || URI="https://${FUNCTION_NAME}-${PROJECT_NUMBER}.${REGION}.run.app"
  invoke_function_direct "$URI"; BODY="$DIRECT_BODY"
  echo "Task 3 code verify (direct): GET $URI/ -> HTTP $DIRECT_CODE body: $BODY"
fi

echo "Invoking via API Gateway: GET $GATEWAY_URL"
INVOKE_OK=0; ATTEMPT=1
while [ "$ATTEMPT" -le 5 ]; do
  LAST_GW_BODY="$(curl -s -m 30 -w '\n%{http_code}' "$GATEWAY_URL" 2>/dev/null || true)"
  LAST_GW_CODE="$(echo "$LAST_GW_BODY" | tail -1)"
  LAST_GW_BODY="$(echo "$LAST_GW_BODY" | sed '$d')"
  echo "Gateway invoke attempt $ATTEMPT/5 -> HTTP $LAST_GW_CODE body: $LAST_GW_BODY"
  case "$LAST_GW_BODY" in
    *"Message sent to Topic demo-topic"*) INVOKE_OK=1; break ;;
  esac
  sleep 20; ATTEMPT=$((ATTEMPT+1))
done
if [ "$INVOKE_OK" != "1" ]; then
  echo "ERROR: gateway invoke did not return the Task 3 message after 5 attempts."
  print_gateway_diagnostics; print_function_diagnostics
  exit 1
fi

echo "Waiting for the published message in subscription $SUBSCRIPTION_ID (lab note: may take ~5 min; pulling WITHOUT ack so the message stays for the checker)..."
MSG_WAITED=0; MSG_FOUND=0
while [ "$MSG_WAITED" -lt 300 ]; do
  RAW_MSG="$(gcloud pubsub subscriptions pull "$SUBSCRIPTION_ID" --project="$PROJECT_ID" --limit=1 --format='value(message.data)' 2>/dev/null | head -1)"
  if [ -n "$RAW_MSG" ]; then
    DECODED="$(echo "$RAW_MSG" | base64 -d 2>/dev/null || echo "$RAW_MSG")"
    echo "Message in subscription (waited ${MSG_WAITED}s): $DECODED"
    MSG_FOUND=1; break
  fi
  echo "No message yet (waited ${MSG_WAITED}s); invoking gateway once more and retrying..."
  curl -s -m 30 "$GATEWAY_URL" >/dev/null 2>&1 || true
  sleep 20; MSG_WAITED=$((MSG_WAITED+20))
done
if [ "$MSG_FOUND" != "1" ]; then
  echo "ERROR: no message appeared in $SUBSCRIPTION_ID within 300s."
  print_function_diagnostics
  exit 1
fi

echo "=== $MARKER complete ==="
echo "Function: $URI"
echo "Gateway:  https://$GW_HOST  (test: curl $GATEWAY_URL)"
echo "Topic:    $TOPIC_ID  Subscription: $SUBSCRIPTION_ID"
echo "Now click Check my progress for Task 1, Task 2 and Task 3 in order."
