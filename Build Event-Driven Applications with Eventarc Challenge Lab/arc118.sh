#!/usr/bin/env bash
# ARC118 "Build Event-Driven Applications with Eventarc: Challenge Lab"
# Script version marker: fix5-2026-12-15
# fix5: REST trigger payload now carries the required trigger.name
# (projects/<id>/locations/<region>/triggers/<id>); fix4 omitted it and
# the API rejected the create with "trigger.name is empty" live.
# INVALID_ARGUMENT create failures now die immediately instead of
# retrying an unfixable payload six times.
# fix4 (live failure 15 Dec 2026): the trigger was never created but the
# script polled "Unknown" for 300s -- the REST create used curl without
# an HTTP-status check (curl exits 0 on HTTP 400) and sent a bare SA
# email where the API expects the full serviceAccounts resource name,
# and describe failures were swallowed by 2>/dev/null + pipefail (the
# doubled "Unknown" line). fix4: REST create checks HTTP status and the
# error body, sends projects/<id>/serviceAccounts/<email>, trigger
# existence is verified by describe after any create success claim
# (create output + describe stderr printed on failure), trigger_ready
# captures describe output before parsing so failures print once with
# their real stderr, and normalize_state reads only the first line.
# Matched against the current lab manual (Manual Last Updated April 16, 2026,
# skills.google focuses/63244, course_templates/727):
#   Task 1 Pub/Sub topic <PROJECT_ID>-topic + subscription <PROJECT_ID>-topic-sub
#   Task 2 Cloud Run sink "pubsub-events" from image gcr.io/cloudrun/hello
#   Task 3 Eventarc Pub/Sub trigger "pubsub-events-trigger"
#          (--transport-topic=<PROJECT_ID>-topic), then publish a test message.
# fix3 (B3 audit, GSP380 lessons): ALREADY_EXISTS on topic/subscription/
# trigger create is a resume success (REST 409 likewise), flag spellings
# are detected from --help with an immediate flip/REST-route retry on
# "unrecognized arguments", trigger/Run states are normalised before
# comparison with terminal-failure exit, and every poll prints elapsed.
# Supersedes the old "Get Started with Eventarc Challenge Lab" script (same lab,
# old title): adds API check-first, resume-safe skips, bounded Eventarc
# service-agent retries, real readiness polling and log-verified delivery.
set -uo pipefail

SCRIPT_MARKER="fix5-2026-12-15"
echo "=== ARC118 solution script ${SCRIPT_MARKER} ==="

POLL_INTERVAL="${POLL_INTERVAL:-10}"
RUN_READY_TIMEOUT="${RUN_READY_TIMEOUT:-300}"
TRIGGER_READY_TIMEOUT="${TRIGGER_READY_TIMEOUT:-300}"
DELIVERY_TIMEOUT="${DELIVERY_TIMEOUT:-180}"
DELIVERY_RETRY_TIMEOUT="${DELIVERY_RETRY_TIMEOUT:-120}"

# Fixed lab values (from the current lab manual; do not prompt for these)
SERVICE="pubsub-events"
IMAGE="gcr.io/cloudrun/hello"
TRIGGER="pubsub-events-trigger"
EVENT_TYPE="google.cloud.pubsub.topic.v1.messagePublished"

CURRENT_STEP="startup"
trap 'echo "[arc118][ERROR] Failed during step: ${CURRENT_STEP} (line ${LINENO})" >&2' ERR

log()  { echo "[arc118] $*"; }
warn() { echo "[arc118][WARN] $*" >&2; }
die()  { echo "[arc118][ERROR] $*" >&2; exit 1; }
step() { CURRENT_STEP="$*"; echo; echo "----- STEP: $* -----"; }

# === B3 helpers begin (mock-testable: extract this block and source it) ===
# Normalise a state string before comparing: trim, uppercase, strip the
# JOB_STATE_ enum prefix (gcloud value(state) can return human case like
# Active/Done while scripts compare ACTIVE/DONE -- GSP380 fix4 lesson).
normalize_state() {
  printf '%s' "$1" | head -1 | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' \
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
    log "$label: ALREADY_EXISTS -- treating as resume success, continuing."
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
        log "$label: succeeded after flag-spelling flip."
        return 0
      fi
    fi
  fi
  return 1
}
# === B3 helpers end ===

command -v gcloud >/dev/null 2>&1 || die "gcloud CLI not found. Run this script in Cloud Shell."
command -v python3 >/dev/null 2>&1 || warn "python3 not found; JSON parsing fallbacks will be used where possible."

# ---------- Project (auto-detected, printed; prompt only if detection fails) ----------
step "Detect project"
PROJECT_ID="$(gcloud config get-value project 2>/dev/null || true)"
if [[ -z "${PROJECT_ID}" || "${PROJECT_ID}" == "(unset)" ]]; then
  PROJECT_ID="${DEVSHELL_PROJECT_ID:-}"
fi
if [[ -z "${PROJECT_ID}" ]]; then
  read -r -p "Project ID could not be auto-detected. Copy the Project ID from the lab panel: " PROJECT_ID
  [[ -n "${PROJECT_ID}" ]] || die "Project ID is required."
  gcloud config set project "${PROJECT_ID}" >/dev/null
fi
log "Project ID: ${PROJECT_ID}"
PROJECT_NUMBER="$(gcloud projects describe "${PROJECT_ID}" --format='value(projectNumber)' 2>/dev/null || true)"
[[ -n "${PROJECT_NUMBER}" ]] || die "Could not describe project ${PROJECT_ID}; check you are signed in with the student account."
log "Project number: ${PROJECT_NUMBER}"

TOPIC="${PROJECT_ID}-topic"
SUBSCRIPTION="${PROJECT_ID}-topic-sub"
log "Topic: ${TOPIC} | Subscription: ${SUBSCRIPTION} | Service: ${SERVICE} | Trigger: ${TRIGGER}"

# ---------- Region (instance-randomised: runtime-detect on resume, else prompt) ----------
step "Determine region"
REGION=""
# Resume path: if the sink already exists, its region is the lab region.
SVC_LIST="$(gcloud run services list --platform=managed --format='value(metadata.name,metadata.labels[cloud.googleapis.com/location])' 2>/dev/null || true)"
# Match both the short name and a full resource path ending in /<name>.
EXISTING_SVC_REGION="$(printf '%s\n' "${SVC_LIST}" | awk -v s="${SERVICE}" '{n=$1; sub(/.*\//,"",n); if (n==s) {print $2; exit}}' || true)"
[[ -n "${EXISTING_SVC_REGION}" ]] || log "Existing Cloud Run services (name, location): ${SVC_LIST:-<none listed>}"
if [[ -n "${EXISTING_SVC_REGION}" ]]; then
  REGION="${EXISTING_SVC_REGION}"
  log "Region (detected from existing service ${SERVICE}): ${REGION}"
fi
if [[ -z "${REGION}" && -n "${REGION_PRESET:-}" ]]; then
  if [[ "${REGION_PRESET}" =~ ^[a-z]{2,}-[a-z]+[0-9]$ ]]; then REGION="${REGION_PRESET}"; log "Region (from REGION_PRESET): ${REGION}";
  else warn "REGION_PRESET='${REGION_PRESET}' failed validation; ignoring it."; fi
fi
if [[ -z "${REGION}" ]]; then
  CONFIG_REGION="$(gcloud config get-value compute/region 2>/dev/null || true)"
  [[ -n "${CONFIG_REGION}" && "${CONFIG_REGION}" != "(unset)" ]] && log "Note: gcloud compute/region is '${CONFIG_REGION}' — only use it if it matches the lab text."
  while true; do
    read -r -p "Copy the REGION from the lab text ('Create all resources in the ... region', e.g. us-central1): " REGION
    if [[ "${REGION}" =~ ^[a-z]{2,}-[a-z]+[0-9]$ ]]; then break; fi
    warn "Value '${REGION}' does not look like a region. Copy it exactly from your lab task text."
  done
  log "Region: ${REGION}"
fi
gcloud config set compute/region "${REGION}" >/dev/null 2>&1 || warn "Could not set compute/region; continuing with explicit --region flags."
gcloud config set run/region "${REGION}" >/dev/null 2>&1 || true
gcloud config set eventarc/location "${REGION}" >/dev/null 2>&1 || true

# ---------- CLI capability checks (print the route used; REST fallback where feasible) ----------
step "Check CLI capabilities"
cli_has() { gcloud "$@" --help >/dev/null 2>&1; }

PUBSUB_ROUTE="cli"
if cli_has pubsub topics create && cli_has pubsub subscriptions create; then
  log "Pub/Sub route: gcloud pubsub topics/subscriptions create"
else
  PUBSUB_ROUTE="rest"; log "Pub/Sub route: Pub/Sub REST API (gcloud pubsub create commands unavailable)"
fi

RUN_ROUTE="cli"
RUN_REGION_FLAG="--region"
if gcloud run deploy --help 2>/dev/null | grep -q -- '--image'; then
  # Detect the region flag spelling from --help, plural first (word
  # boundary, so --region never matches a --regions-only help text).
  if flag_present --regions gcloud run deploy; then RUN_REGION_FLAG="--regions";
  elif flag_present --region gcloud run deploy; then RUN_REGION_FLAG="--region"; fi
  log "Cloud Run route: gcloud run deploy (region flag detected from --help: ${RUN_REGION_FLAG})"
else
  RUN_ROUTE="console"; log "Cloud Run route: Console fallback (gcloud run deploy unavailable)"
fi

EVENTARC_ROUTE="cli"
if flag_present --transport-topic gcloud eventarc triggers create \
   && flag_present --destination-run-service gcloud eventarc triggers create \
   && flag_present --service-account gcloud eventarc triggers create \
   && flag_present --location gcloud eventarc triggers create; then
  log "Eventarc route: gcloud eventarc triggers create (all create flags verified from --help)"
else
  EVENTARC_ROUTE="rest"; log "Eventarc route: Eventarc REST API (an expected create flag is missing from gcloud eventarc triggers create --help)"
fi

access_token() { gcloud auth print-access-token 2>/dev/null; }

# ---------- APIs: check first, enable only if missing, warn-and-continue ----------
step "Ensure APIs"
ensure_api() {
  local api="$1" enabled
  enabled="$(gcloud services list --enabled --filter="config.name=${api}" --format='value(config.name)' 2>/dev/null || true)"
  if [[ "${enabled}" == "${api}" ]]; then log "API already enabled: ${api}"; return 0; fi
  log "Enabling API: ${api}"
  if gcloud services enable "${api}" 2>/tmp/arc118-api-err.txt; then
    log "Enabled: ${api}"
  else
    warn "Could not enable ${api} (student accounts often lack serviceusage permission). Continuing — the lab usually pre-enables it. Error: $(tail -1 /tmp/arc118-api-err.txt 2>/dev/null)"
  fi
}
for api in pubsub.googleapis.com run.googleapis.com eventarc.googleapis.com logging.googleapis.com cloudbuild.googleapis.com; do
  ensure_api "${api}"
done

# ---------- IAM prerequisites for Eventarc -> Cloud Run (warn-and-continue) ----------
step "Grant IAM prerequisites (warn-and-continue)"
COMPUTE_SA="${PROJECT_NUMBER}-compute@developer.gserviceaccount.com"
EVENTARC_SA="service-${PROJECT_NUMBER}@gcp-sa-eventarc.iam.gserviceaccount.com"
# fix2 (IAM-condition audit): every add-iam-policy-binding tries
# --condition=None first (required non-interactively when the policy already
# holds conditional bindings). Only an unrecognized-flag stderr triggers one
# flag-less retry. Real stderr is printed for every failed attempt.
grant_with_condition_fallback() { # $1 label, rest = gcloud command (without --condition)
  local label="$1"; shift
  local grant_err=""
  if grant_err="$("$@" --condition=None 2>&1 >/dev/null)"; then
    log "${label}: granted (--condition=None route)."
    return 0
  fi
  warn "${label}: attempt with --condition=None failed. gcloud stderr:"
  echo "${grant_err}" >&2
  if grep -qiE 'unrecognized arguments|no such option|no such flag|unknown flag|invalid choice.*--condition|--condition.*(not|invalid)' <<<"${grant_err}"; then
    warn "${label}: installed gcloud rejects --condition; retrying once without the flag..."
    if grant_err="$("$@" 2>&1 >/dev/null)"; then
      log "${label}: granted (fallback route without --condition)."
      return 0
    fi
    warn "${label}: flag-less retry also failed. gcloud stderr:"
    echo "${grant_err}" >&2
  fi
  return 1
}
grant() { # $1 member $2 role $3 description ; project-level
  if grant_with_condition_fallback "Grant $2 to $1 ($3)" gcloud projects add-iam-policy-binding "${PROJECT_ID}" --member="$1" --role="$2"; then
    log "Granted $2 to $1 ($3)"
  else
    warn "Could not grant $2 to $1 ($3); continuing (gcloud stderr printed above)."
  fi
}
grant "serviceAccount:${COMPUTE_SA}" "roles/eventarc.eventReceiver" "trigger service account can receive Eventarc events"
grant "serviceAccount:${COMPUTE_SA}" "roles/run.invoker" "trigger service account can invoke the sink"
# Ensure the Eventarc service identity exists before granting it TokenCreator
# (fix2, mirroring GSP315 fix3): identity creation auto-grants
# roles/eventarc.serviceAgent and makes the EVENTARC_SA principal grantable.
log "Ensuring the Eventarc service identity exists..."
if identity_out="$(gcloud services identity create --service=eventarc.googleapis.com --project="${PROJECT_ID}" 2>&1)"; then
  log "Eventarc service identity: ${identity_out}"
else
  warn "Eventarc identity create failed; continuing (trigger creation retries cover propagation). gcloud stderr:"
  echo "${identity_out}" >&2
fi
# Eventarc service agent mints OIDC tokens for the trigger service account.
if grant_with_condition_fallback "Grant roles/iam.serviceAccountTokenCreator to Eventarc service agent on ${COMPUTE_SA}" gcloud iam service-accounts add-iam-policy-binding "${COMPUTE_SA}" --member="serviceAccount:${EVENTARC_SA}" --role="roles/iam.serviceAccountTokenCreator"; then
  log "Granted roles/iam.serviceAccountTokenCreator to Eventarc service agent on ${COMPUTE_SA}"
else
  warn "Could not grant tokenCreator to the Eventarc service agent yet (it may still be propagating); trigger creation retries will cover propagation (gcloud stderr printed above)."
fi

# ---------- Task 1: Pub/Sub topic + subscription ----------
step "Task 1: Pub/Sub topic and subscription"
log "Existing topics:"; gcloud pubsub topics list --format='value(name)' 2>/dev/null | sed 's/^/  /' || warn "Could not list topics (continuing)."
log "Existing subscriptions:"; gcloud pubsub subscriptions list --format='value(name)' 2>/dev/null | sed 's/^/  /' || warn "Could not list subscriptions (continuing)."

topic_exists() { gcloud pubsub topics describe "${TOPIC}" >/dev/null 2>&1; }
sub_exists()   { gcloud pubsub subscriptions describe "${SUBSCRIPTION}" >/dev/null 2>&1; }

rest_put_or_exists() { # $1 label $2 url $3 body ; HTTP 409 = resume success
  local label="$1" url="$2" body="$3" tok resp code
  tok="$(access_token)"; [[ -n "${tok}" ]] || return 1
  resp="$(curl -sS -X PUT -H "Authorization: Bearer ${tok}" -H "Content-Type: application/json" \
    -w $'\n%{http_code}' "${url}" -d "${body}" 2>&1)" || { echo "${resp}" >&2; return 1; }
  code="${resp##*$'\n'}"
  case "${code}" in
    200|201) return 0 ;;
    409) log "$label: HTTP 409 ALREADY_EXISTS -- treating as resume success."; return 0 ;;
    *) echo "${resp}" >&2; warn "$label: REST create returned HTTP ${code}."; return 1 ;;
  esac
}
create_topic_rest() {
  rest_put_or_exists "Topic ${TOPIC}" \
    "https://pubsub.googleapis.com/v1/projects/${PROJECT_ID}/topics/${TOPIC}" '{}'
}
create_sub_rest() {
  rest_put_or_exists "Subscription ${SUBSCRIPTION}" \
    "https://pubsub.googleapis.com/v1/projects/${PROJECT_ID}/subscriptions/${SUBSCRIPTION}" \
    "{\"topic\":\"projects/${PROJECT_ID}/topics/${TOPIC}\"}"
}

if topic_exists; then
  log "Topic ${TOPIC} already exists — skipping creation (resume-safe)."
else
  if [[ "${PUBSUB_ROUTE}" == "cli" ]]; then create_or_exists "Topic ${TOPIC}" gcloud pubsub topics create "${TOPIC}" || die "Topic creation failed via CLI (see stderr above)."
  else create_topic_rest || die "Topic creation failed via REST."; fi
fi
topic_exists || die "Topic ${TOPIC} still not found after creation."
log "Topic verified: $(gcloud pubsub topics describe "${TOPIC}" --format='value(name)' 2>/dev/null)"

if sub_exists; then
  log "Subscription ${SUBSCRIPTION} already exists — skipping creation (resume-safe)."
else
  if [[ "${PUBSUB_ROUTE}" == "cli" ]]; then create_or_exists "Subscription ${SUBSCRIPTION}" gcloud pubsub subscriptions create "${SUBSCRIPTION}" --topic="${TOPIC}" || die "Subscription creation failed via CLI (see stderr above)."
  else create_sub_rest || die "Subscription creation failed via REST."; fi
fi
sub_exists || die "Subscription ${SUBSCRIPTION} still not found after creation."
log "Subscription verified: $(gcloud pubsub subscriptions describe "${SUBSCRIPTION}" --format='value(name,topic)' 2>/dev/null)"
log "Task 1 resources ready. (Click 'Check my progress' for Task 1 in the lab panel when convenient.)"

# ---------- Task 2: Cloud Run sink ----------
step "Task 2: Cloud Run sink ${SERVICE}"
svc_json() { gcloud run services describe "${SERVICE}" --region="${REGION}" --platform=managed --format=json 2>/dev/null; }
svc_ready() { # echoes True/False/Unknown from the Ready condition
  svc_json | python3 -c '
import json,sys
try: d=json.load(sys.stdin)
except Exception: print("Unknown"); sys.exit(0)
conds=(d.get("status",{}) or {}).get("conditions",[]) or []
for c in conds:
    if c.get("type")=="Ready": print(c.get("status","Unknown")); sys.exit(0)
print("Unknown")' 2>/dev/null || echo "Unknown"
}
svc_image() {
  svc_json | python3 -c '
import json,sys
try: d=json.load(sys.stdin)
except Exception: print(""); sys.exit(0)
cs=(((d.get("spec",{}) or {}).get("template",{}) or {}).get("spec",{}) or {}).get("containers",[]) or []
print(cs[0].get("image","") if cs else "")' 2>/dev/null || echo ""
}
svc_url() { gcloud run services describe "${SERVICE}" --region="${REGION}" --platform=managed --format='value(status.url)' 2>/dev/null; }

# Readiness classifier: real route of gcr.io/cloudrun/hello is GET / (200).
# 200 -> pass. 401/403 -> IAM still blocks (fail, keep polling).
# App-generated 404 while platform Ready -> request reached the app (pass).
# Anything else -> fail.
classify_http() { # $1 http code, $2 ready True/False/Unknown -> echoes PASS/FAIL
  local code="$1" ready="$2"
  case "${code}" in
    200|201|204) echo "PASS" ;;
    401|403) echo "FAIL" ;;
    404) [[ "$(normalize_state "${ready}")" == "TRUE" ]] && echo "PASS" || echo "FAIL" ;;
    *) echo "FAIL" ;;
  esac
}

poll_run_ready() {
  local start=$SECONDS deadline=$((SECONDS + RUN_READY_TIMEOUT)) ready code verdict url
  while (( SECONDS < deadline )); do
    ready="$(svc_ready)"
    url="$(svc_url)"
    code="000"
    if [[ -n "${url}" ]]; then
      code="$(curl -sS -o /tmp/arc118-hello-body.txt -w '%{http_code}' --max-time 15 "${url}/" 2>/dev/null || echo 000)"
    fi
    verdict="$(classify_http "${code}" "${ready}")"
    log "Run readiness: Ready=${ready} GET / -> HTTP ${code} (${verdict}) elapsed=$((SECONDS-start))s/${RUN_READY_TIMEOUT}s"
    [[ "${verdict}" == "PASS" ]] && return 0
    sleep "${POLL_INTERVAL}"
  done
  warn "Cloud Run readiness poll timed out. Diagnostics:"
  gcloud run services describe "${SERVICE}" --region="${REGION}" --platform=managed 2>/dev/null | sed 's/^/  /' || true
  gcloud run services get-iam-policy "${SERVICE}" --region="${REGION}" --platform=managed 2>/dev/null | sed 's/^/  /' || true
  echo "  Last body snippet: $(head -c 300 /tmp/arc118-hello-body.txt 2>/dev/null)"
  gcloud logging read "resource.type=\"cloud_run_revision\" AND resource.labels.service_name=\"${SERVICE}\"" --limit=20 --format='value(timestamp,severity,textPayload)' 2>/dev/null | sed 's/^/  /' || true
  return 1
}

DEPLOYED=0
if svc_json >/dev/null 2>&1 && [[ -n "$(svc_url)" ]]; then
  CUR_IMG="$(svc_image)"
  if [[ "${CUR_IMG}" == "${IMAGE}" ]]; then
    log "Service ${SERVICE} already exists with image ${IMAGE} — skipping deploy (resume-safe)."
    DEPLOYED=1
  else
    log "Service ${SERVICE} exists but image is '${CUR_IMG}' (expected ${IMAGE}) — redeploying."
  fi
fi

if [[ "${DEPLOYED}" == "0" ]]; then
  if [[ "${RUN_ROUTE}" == "cli" ]]; then
    ATTEMPT=1
    until gcloud run deploy "${SERVICE}" --image="${IMAGE}" --platform=managed "${RUN_REGION_FLAG}=${REGION}" --allow-unauthenticated --quiet; do
      if (( ATTEMPT >= 3 )); then die "Cloud Run deploy failed after 3 attempts."; fi
      warn "Deploy attempt ${ATTEMPT} failed; waiting 20s (IAM/API propagation) and retrying..."
      ATTEMPT=$((ATTEMPT+1)); sleep 20
    done
  else
    echo
    echo "MANUAL STEP: gcloud run deploy is unavailable in this CLI. Create the sink in the Console:"
    echo "  1. Cloud Run -> Deploy container -> Service name: ${SERVICE}"
    echo "  2. Container image URL: ${IMAGE}  |  Region: ${REGION}"
    echo "  3. Authentication: Allow unauthenticated invocations -> Create"
    read -r -p "Press Enter when the service shows a green Ready check... " _
  fi
fi
poll_run_ready || die "Cloud Run sink did not become ready; see diagnostics above."
log "Sink ready: $(svc_url) (image: $(svc_image))"
log "Task 2 resources ready. (Click 'Check my progress' for Task 2 in the lab panel when convenient.)"

# ---------- Task 3: Eventarc Pub/Sub trigger + test message ----------
step "Task 3: Eventarc trigger ${TRIGGER}"
TRIGGER_DESCRIBE_ERR="$(mktemp)"
trigger_json() { gcloud eventarc triggers describe "${TRIGGER}" --location="${REGION}" --format=json 2>"${TRIGGER_DESCRIBE_ERR}"; }
DESCRIBE_ERR_PRINTED=0
TRIGGER_STATE="Unknown"
trigger_ready() {
  # Sets TRIGGER_STATE in the current shell (call WITHOUT $(...): a
  # subshell would lose DESCRIBE_ERR_PRINTED and the state alike).
  # Capture first, parse second: piping gcloud straight into python
  # under pipefail made a failed describe print "Unknown" twice and hid
  # the real stderr (fix4).
  local j=""
  j="$(trigger_json)" || true
  if [[ -z "${j}" ]]; then
    if [[ "${DESCRIBE_ERR_PRINTED}" == "0" && -s "${TRIGGER_DESCRIBE_ERR}" ]]; then
      warn "Trigger describe failed; real stderr: $(head -c 400 "${TRIGGER_DESCRIBE_ERR}")"
      DESCRIBE_ERR_PRINTED=1
    fi
    TRIGGER_STATE="Unknown"; return 0
  fi
  TRIGGER_STATE="$(printf '%s' "${j}" | python3 -c '
import json,sys
try: d=json.load(sys.stdin)
except Exception: print("Unknown"); sys.exit(0)
conds=(d.get("conditions",{}) or {}).get("conditions",[]) or d.get("conditions",[]) or []
if isinstance(conds,dict): conds=list(conds.values())
for c in conds:
    if isinstance(c,dict) and c.get("type")=="Ready": print(c.get("status","Unknown")); sys.exit(0)
print(d.get("state","Unknown"))' 2>/dev/null || echo "Unknown")"
}
trigger_matches() { # destination service + transport topic + event type
  trigger_json | python3 -c '
import json,sys
svc,topic,etype=sys.argv[1],sys.argv[2],sys.argv[3]
try: d=json.load(sys.stdin)
except Exception: sys.exit(1)
dest=(d.get("destination",{}) or {}).get("cloudRun",{}) or {}
trans=(d.get("transport",{}) or {}).get("pubsub",{}) or {}
filters=d.get("eventFilters",[]) or []
ok = dest.get("service")==svc and trans.get("topic","").endswith("/topics/"+topic) and any(f.get("attribute")=="type" and f.get("value")==etype for f in filters)
sys.exit(0 if ok else 1)' "${SERVICE}" "${TOPIC}" "${EVENT_TYPE}" 2>/dev/null
}

create_trigger_cli() {
  gcloud eventarc triggers create "${TRIGGER}" \
    --location="${REGION}" \
    --destination-run-service="${SERVICE}" \
    --destination-run-region="${REGION}" \
    --transport-topic="${TOPIC}" \
    --event-filters="type=${EVENT_TYPE}" \
    --service-account="${COMPUTE_SA}" --quiet
}
create_trigger_rest() {
  local tok; tok="$(access_token)"; [[ -n "${tok}" ]] || return 1
  # fix4: curl exits 0 on HTTP errors unless told otherwise, so capture
  # status + body and fail on either; serviceAccount must be the full
  # resource name projects/<id>/serviceAccounts/<email>, not a bare email.
  local body_file http_code
  body_file="$(mktemp)"
  http_code="$(curl -sS -o "${body_file}" -w '%{http_code}' -X POST -H "Authorization: Bearer ${tok}" -H "Content-Type: application/json" \
    "https://eventarc.googleapis.com/v1/projects/${PROJECT_ID}/locations/${REGION}/triggers?triggerId=${TRIGGER}" \
    -d "{\"name\":\"projects/${PROJECT_ID}/locations/${REGION}/triggers/${TRIGGER}\",\"eventFilters\":[{\"attribute\":\"type\",\"value\":\"${EVENT_TYPE}\"}],\"serviceAccount\":\"projects/${PROJECT_ID}/serviceAccounts/${COMPUTE_SA}\",\"destination\":{\"cloudRun\":{\"service\":\"${SERVICE}\",\"region\":\"${REGION}\"}},\"transport\":{\"pubsub\":{\"topic\":\"projects/${PROJECT_ID}/topics/${TOPIC}\"}}}" 2>&1)" || { cat "${body_file}" >&2; rm -f "${body_file}"; return 1; }
  if [[ "${http_code}" -ge 400 ]] || grep -q '"error"' "${body_file}"; then
    echo "Eventarc REST trigger create failed (HTTP ${http_code}): $(head -c 800 "${body_file}")" >&2
    rm -f "${body_file}"; return 1
  fi
  log "Eventarc REST trigger create accepted (HTTP ${http_code})."
  rm -f "${body_file}"
  return 0
}

if trigger_json >/dev/null 2>&1 && [[ -n "$(trigger_json)" ]]; then
  if trigger_matches; then
    log "Trigger ${TRIGGER} already exists with the expected destination/transport/event type — skipping creation (resume-safe)."
  else
    warn "Trigger ${TRIGGER} exists but does not match the expected configuration; deleting and recreating it (Task 3 resource only)."
    gcloud eventarc triggers delete "${TRIGGER}" --location="${REGION}" --quiet || die "Could not delete the mismatched trigger."
    NEED_CREATE=1
  fi
else
  NEED_CREATE=1
fi

if [[ "${NEED_CREATE:-0}" == "1" ]]; then
  ATTEMPT=1
  while true; do
    CREATE_OUT=""
    if [[ "${EVENTARC_ROUTE}" == "cli" ]]; then CREATE_OUT="$(create_trigger_cli 2>&1)" && break; else CREATE_OUT="$(create_trigger_rest 2>&1)" && break; fi
    echo "${CREATE_OUT}" >&2
    if grep -qiE 'ALREADY_EXISTS|already exists' <<<"${CREATE_OUT}"; then
      log "Trigger ${TRIGGER}: ALREADY_EXISTS -- treating as resume success."
      break
    fi
    if grep -q 'INVALID_ARGUMENT' <<<"${CREATE_OUT}"; then
      die "Trigger creation rejected as INVALID_ARGUMENT (payload error; retrying the same payload cannot help). Create output above names the offending field."
    fi
    if grep -qiE 'unrecognized arguments|no such option|unknown flag' <<<"${CREATE_OUT}" && [[ "${EVENTARC_ROUTE}" == "cli" ]]; then
      warn "Trigger create flag rejected by this gcloud (see stderr above). Switching to the Eventarc REST route immediately..."
      EVENTARC_ROUTE="rest"
      continue
    fi
    if (( ATTEMPT >= 6 )); then die "Eventarc trigger creation failed after 6 attempts. Common cause: Eventarc service agent still propagating — wait a minute and re-run this script (it resumes safely)."; fi
    warn "Trigger creation attempt ${ATTEMPT} failed (often Eventarc service-agent propagation); waiting 20s and retrying..."
    ATTEMPT=$((ATTEMPT+1)); sleep 20
  done
fi

# fix4: a create that claims success must prove the trigger exists.
# Verify by describe (real stderr kept) before polling readiness, so a
# silently failed create dies here with evidence instead of after a
# 300s "Unknown" poll.
if [[ "${NEED_CREATE:-0}" == "1" ]]; then
  VSTART=$SECONDS; VFOUND=0
  while (( SECONDS - VSTART < 120 )); do
    if [[ -n "$(trigger_json)" ]]; then VFOUND=1; break; fi
    log "Trigger ${TRIGGER} not visible yet after create (elapsed=$((SECONDS-VSTART))s/120s); describe stderr: $(head -c 200 "${TRIGGER_DESCRIBE_ERR}")"
    sleep 10
  done
  if [[ "${VFOUND}" != "1" ]]; then
    gcloud eventarc triggers list --location="${REGION}" 2>&1 | sed 's/^/  /' || true
    die "Trigger ${TRIGGER} still not found 120s after a create that reported success. Last create output: ${CREATE_OUT:-<none>}; describe stderr: $(head -c 400 "${TRIGGER_DESCRIBE_ERR}")"
  fi
  log "Trigger ${TRIGGER} verified to exist after create."
fi

# Poll trigger Ready condition (platform state, bounded). State is
# normalised first (True/Active human case vs TRUE/ACTIVE), terminal
# failures exit immediately instead of polling to the timeout.
TSTART=$SECONDS
DEADLINE=$((SECONDS + TRIGGER_READY_TIMEOUT))
while (( SECONDS < DEADLINE )); do
  trigger_ready; TSTATE="${TRIGGER_STATE}"
  TNORM="$(normalize_state "${TSTATE}")"
  log "Trigger state: ${TSTATE} (normalised: ${TNORM}) elapsed=$((SECONDS-TSTART))s/${TRIGGER_READY_TIMEOUT}s"
  case "${TNORM}" in
    TRUE|ACTIVE|READY) break ;;
    FAILED|CANCELLED|DRAINED|STOPPED)
      gcloud eventarc triggers describe "${TRIGGER}" --location="${REGION}" 2>/dev/null | sed 's/^/  /' || true
      die "Trigger reached terminal state '${TSTATE}'; see describe output above." ;;
  esac
  sleep "${POLL_INTERVAL}"
done
trigger_matches || warn "Trigger read-back does not fully match expectations; inspect the describe output below."
gcloud eventarc triggers describe "${TRIGGER}" --location="${REGION}" 2>/dev/null | sed 's/^/  /' || true

# Test: publish a message and verify delivery in the sink's request logs.
publish_test() {
  local msg="ARC118 test message ${SCRIPT_MARKER} $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  log "Publishing test message to ${TOPIC}: ${msg}"
  gcloud pubsub topics publish "${TOPIC}" --message="${msg}" || die "Publishing the test message failed."
}
delivery_seen() { # $1 RFC3339 lower bound
  local out
  out="$(gcloud logging read "resource.type=\"cloud_run_revision\" AND resource.labels.service_name=\"${SERVICE}\" AND httpRequest.requestMethod=\"POST\" AND timestamp>=\"$1\"" --limit=5 --format='value(timestamp,httpRequest.status)' 2>/dev/null || true)"
  [[ -n "${out}" ]] && { echo "${out}" | sed 's/^/  delivered: /'; return 0; }
  return 1
}
poll_delivery() { # $1 timeout seconds, $2 since timestamp
  local start=$SECONDS deadline=$((SECONDS + $1))
  while (( SECONDS < deadline )); do
    delivery_seen "$2" && return 0
    log "Waiting for Eventarc delivery log... elapsed=$((SECONDS-start))s/$1s"
    sleep "${POLL_INTERVAL}"
  done
  return 1
}

SINCE="$(date -u -d '2 minutes ago' +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u +%Y-%m-%dT%H:%M:%SZ)"
publish_test
if poll_delivery "${DELIVERY_TIMEOUT}" "${SINCE}"; then
  log "Delivery verified: the sink received an Eventarc POST after the test publish."
else
  warn "No delivery log yet; publishing once more and polling again..."
  SINCE="$(date -u -d '2 minutes ago' +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u +%Y-%m-%dT%H:%M:%SZ)"
  publish_test
  if poll_delivery "${DELIVERY_RETRY_TIMEOUT}" "${SINCE}"; then
    log "Delivery verified on the second publish."
  else
    warn "Delivery not observed in logs within the bounded poll. The trigger exists and messages were published (the lab's test step); the checker may still pass. Diagnostics:"
    gcloud eventarc triggers describe "${TRIGGER}" --location="${REGION}" 2>/dev/null | sed 's/^/  /' || true
    gcloud pubsub subscriptions list --format='value(name,topic)' 2>/dev/null | sed 's/^/  /' || true
    gcloud logging read "resource.type=\"cloud_run_revision\" AND resource.labels.service_name=\"${SERVICE}\"" --limit=20 --format='value(timestamp,severity,textPayload)' 2>/dev/null | sed 's/^/  /' || true
    warn "If Task 3 check fails, wait 1-2 minutes and re-run this script — it republishes the test message without recreating finished resources."
  fi
fi

step "Done"
echo "All ARC118 tasks are in place:"
echo "  Task 1: topic ${TOPIC} + subscription ${SUBSCRIPTION}"
echo "  Task 2: Cloud Run sink ${SERVICE} (${IMAGE}) in ${REGION} — $(svc_url)"
echo "  Task 3: Eventarc trigger ${TRIGGER} on ${TOPIC} -> ${SERVICE}, test message published"
echo "Now click 'Check my progress' for Tasks 1-3 in the lab panel."
