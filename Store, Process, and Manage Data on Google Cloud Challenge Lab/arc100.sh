#!/usr/bin/env bash
# ARC100 "Store, Process, and Manage Data on Google Cloud: Challenge Lab" (Console variant)
# Script version marker: fix2-2026-12-14
# Matched against the current lab manual (Manual Last Updated November 5, 2026):
#   Task 1 bucket, Task 2 Pub/Sub topic, Task 3 Cloud Run function (2nd gen, Node.js 22,
#   Cloud Storage trigger, sharp thumbnail code), Task 4 upload image and verify thumbnail.
# Console-manual steps are automated via CLI equivalents the checker accepts (same resources);
# the script pauses only if the Eventarc trigger cannot be created by CLI redeploy, with exact
# Console click instructions.
set -uo pipefail

SCRIPT_MARKER="fix2-2026-12-14"
echo "=== ARC100 solution script ${SCRIPT_MARKER} ==="

POLL_INTERVAL="${POLL_INTERVAL:-15}"
STATE_POLL_TIMEOUT="${STATE_POLL_TIMEOUT:-300}"
THUMB_POLL_TIMEOUT="${THUMB_POLL_TIMEOUT:-240}"
TEST_IMAGE_URL="https://storage.googleapis.com/cloud-training/arc101/travel.jpg"
RUNTIME="nodejs22"

log()  { echo "[arc100] $*"; }
warn() { echo "[arc100][WARN] $*" >&2; }
die()  { echo "[arc100][ERROR] $*" >&2; exit 1; }

command -v gcloud >/dev/null 2>&1 || die "gcloud CLI not found. Run this script in Cloud Shell."

# ---------- Project (auto-detected, printed; prompt only if detection fails) ----------
PROJECT_ID="$(gcloud config get-value project 2>/dev/null || true)"
if [[ -z "${PROJECT_ID}" || "${PROJECT_ID}" == "(unset)" ]]; then
  read -r -p "Project ID could not be auto-detected. Copy the Project ID from the lab panel: " PROJECT_ID
  [[ -n "${PROJECT_ID}" ]] || die "Project ID is required."
  gcloud config set project "${PROJECT_ID}" >/dev/null
fi
log "Project ID: ${PROJECT_ID}"
PROJECT_NUMBER="$(gcloud projects describe "${PROJECT_ID}" --format='value(projectNumber)' 2>/dev/null || true)"
[[ -n "${PROJECT_NUMBER}" ]] || die "Could not describe project ${PROJECT_ID}; check you are signed in with the student account."
log "Project number: ${PROJECT_NUMBER}"

# ---------- Instance-randomised values (prompt only these; env preset accepted after validation) ----------
prompt_value() {
  # $1 var name, $2 prompt text, $3 validation regex, $4 hint
  local var="$1" text="$2" regex="$3" hint="$4" val="${!1:-}"
  if [[ -n "${val}" ]]; then
    if [[ "${val}" =~ ${regex} ]]; then log "${var} (from environment): ${val}"; return 0; fi
    warn "Preset ${var}='${val}' failed validation; please re-enter it."
    val=""
  fi
  while true; do
    read -r -p "${text} ${hint}: " val
    if [[ "${val}" =~ ${regex} ]]; then break; fi
    warn "Value '${val}' does not look valid. Copy it exactly from your lab task text."
  done
  printf -v "${var}" '%s' "${val}"
  log "${var}: ${val}"
}

prompt_value REGION   "Copy the REGION from the lab text ('Create all resources in the ... region')" '^[a-z]{2,}-[a-z]+[0-9]$' "(example: us-west1)"
prompt_value BUCKET   "Copy the BUCKET name from Task 1" '^[a-z0-9][a-z0-9-]{2,62}$' "(pattern: memories-bucket-${PROJECT_ID})"
prompt_value TOPIC    "Copy the Pub/Sub TOPIC name from Task 2" '^[A-Za-z][A-Za-z0-9._~%+-]{2,254}$' "(pattern: memories-topic-NNN)"
prompt_value FUNCTION "Copy the Cloud Run FUNCTION name from Task 3 (entry point is the same name)" '^[a-z][a-z0-9-]{0,62}$' "(example: memories-thumbnail-creator)"

gcloud config set compute/region "${REGION}" >/dev/null 2>&1 || warn "Could not set compute/region config; continuing with explicit --region flags."

# ---------- CLI capability checks (print the route used; REST fallback where feasible) ----------
cli_has() { gcloud "$@" --help >/dev/null 2>&1; }

BUCKET_ROUTE="cli"
if cli_has storage buckets create; then log "Bucket route: gcloud storage buckets create"
elif command -v gsutil >/dev/null 2>&1; then BUCKET_ROUTE="gsutil"; log "Bucket route: gsutil mb (gcloud storage buckets create unavailable)"
else BUCKET_ROUTE="rest"; log "Bucket route: Cloud Storage REST API (no storage CLI found)"; fi

TOPIC_ROUTE="cli"
if cli_has pubsub topics create; then log "Topic route: gcloud pubsub topics create"
else TOPIC_ROUTE="rest"; log "Topic route: Pub/Sub REST API (gcloud pubsub topics create unavailable)"; fi

FUNCTION_ROUTE="cli"
if gcloud functions deploy --help 2>/dev/null | grep -q -- '--gen2' && gcloud functions deploy --help 2>/dev/null | grep -q -- '--trigger-bucket'; then
  log "Function route: gcloud functions deploy --gen2 --trigger-bucket"
else
  FUNCTION_ROUTE="console"
  warn "Installed gcloud lacks 'functions deploy --gen2/--trigger-bucket'. The function step will pause for the Console route."
fi

access_token() { gcloud auth print-access-token 2>/dev/null; }

# ---------- APIs: check first, enable only if missing, warn-and-continue on permission errors ----------
APIS=(artifactregistry.googleapis.com cloudfunctions.googleapis.com cloudbuild.googleapis.com eventarc.googleapis.com run.googleapis.com logging.googleapis.com pubsub.googleapis.com storage.googleapis.com)
ENABLED_APIS="$(gcloud services list --enabled --format='value(config.name)' 2>/dev/null || true)"
for api in "${APIS[@]}"; do
  if grep -qx "${api}" <<<"${ENABLED_APIS}"; then
    log "API already enabled: ${api}"
  else
    log "Enabling API: ${api}"
    if ! gcloud services enable "${api}" 2>/tmp/arc100-api-err.txt; then
      warn "Could not enable ${api} (student accounts often lack permission). Continuing; the API may already work."
      sed 's/^/    /' /tmp/arc100-api-err.txt >&2 || true
    fi
  fi
done

# ---------- IAM prerequisites for the Eventarc Cloud Storage trigger (warn-and-continue) ----------
GCS_SA=""
if cli_has storage service-agent; then
  GCS_SA="$(gcloud storage service-agent --project="${PROJECT_ID}" 2>/dev/null || true)"
fi
if [[ -z "${GCS_SA}" ]] && command -v gsutil >/dev/null 2>&1; then
  GCS_SA="$(gsutil kms serviceaccount -p "${PROJECT_NUMBER}" 2>/dev/null || true)"
fi
COMPUTE_SA="${PROJECT_NUMBER}-compute@developer.gserviceaccount.com"
EVENTARC_SA="service-${PROJECT_NUMBER}@gcp-sa-eventarc.iam.gserviceaccount.com"

# fix2: try --condition=None first (required non-interactively when the
# policy already contains conditional bindings); only if the installed
# gcloud rejects that flag as unrecognized/unknown, retry once without it.
# Real stderr is captured (kept in /tmp/arc100-iam-err.txt) and printed per
# failed attempt; the route that succeeded is printed. Mirrors the GSP315
# fix3 grant_with_condition_fallback pattern.
grant_with_condition_fallback() { # $1 label, rest: command...
  local label="$1"; shift
  local grant_err=""
  if grant_err="$("$@" --condition=None 2>&1 >/dev/null)"; then
    log "$label: granted (--condition=None route)."
    return 0
  fi
  printf '%s\n' "$grant_err" > /tmp/arc100-iam-err.txt
  if grep -qiE 'unrecognized arguments|no such option|unknown flag|invalid choice.*--condition|--condition.*(not|invalid)' <<<"$grant_err"; then
    warn "$label: installed gcloud rejects --condition; first-attempt stderr was:"
    sed 's/^/    /' /tmp/arc100-iam-err.txt >&2 || true
    warn "$label: retrying without the flag..."
    if grant_err="$("$@" 2>&1 >/dev/null)"; then
      log "$label: granted (fallback route without --condition)."
      return 0
    fi
    printf '%s\n' "$grant_err" > /tmp/arc100-iam-err.txt
  fi
  sed 's/^/    /' /tmp/arc100-iam-err.txt >&2 || true
  return 1
}

grant_project_role() { # $1 member, $2 role
  log "Granting $2 to $1"
  grant_with_condition_fallback "IAM grant $2 -> $1" \
    gcloud projects add-iam-policy-binding "${PROJECT_ID}" --member="$1" --role="$2" \
    || warn "IAM grant $2 -> $1 failed (may already exist or permission is limited). Continuing."
}
if [[ -n "${GCS_SA}" ]]; then
  log "Cloud Storage service account: ${GCS_SA}"
  grant_project_role "serviceAccount:${GCS_SA}" "roles/pubsub.publisher"
else
  warn "Could not resolve the Cloud Storage service account; skipping its Pub/Sub Publisher grant. Deploy may still succeed."
fi
grant_project_role "serviceAccount:${COMPUTE_SA}" "roles/eventarc.eventReceiver"
log "Granting roles/iam.serviceAccountTokenCreator to the Eventarc service agent on ${COMPUTE_SA}"
grant_with_condition_fallback "Token Creator grant roles/iam.serviceAccountTokenCreator -> serviceAccount:${EVENTARC_SA} on ${COMPUTE_SA}" \
  gcloud iam service-accounts add-iam-policy-binding "${COMPUTE_SA}" \
  --member="serviceAccount:${EVENTARC_SA}" --role="roles/iam.serviceAccountTokenCreator" \
  || warn "Token Creator grant failed (may already exist). Continuing."

# ---------- Task 1: bucket (runtime list first; create under the exact checker name) ----------
log "Task 1: bucket gs://${BUCKET} in ${REGION}"
bucket_exists() {
  case "${BUCKET_ROUTE}" in
    cli)    gcloud storage buckets describe "gs://${BUCKET}" >/dev/null 2>&1 ;;
    gsutil) gsutil ls -b "gs://${BUCKET}" >/dev/null 2>&1 ;;
    rest)   curl -fsS -H "Authorization: Bearer $(access_token)" "https://storage.googleapis.com/storage/v1/b/${BUCKET}" >/dev/null 2>&1 ;;
  esac
}
if bucket_exists; then
  log "Bucket gs://${BUCKET} already exists (resume: skipping creation)."
else
  case "${BUCKET_ROUTE}" in
    cli)    gcloud storage buckets create "gs://${BUCKET}" --location="${REGION}" || die "Bucket creation failed." ;;
    gsutil) gsutil mb -l "${REGION}" "gs://${BUCKET}" || die "Bucket creation failed." ;;
    rest)   curl -fsS -X POST -H "Authorization: Bearer $(access_token)" -H "Content-Type: application/json" \
              "https://storage.googleapis.com/storage/v1/b?project=${PROJECT_ID}" \
              -d "{\"name\":\"${BUCKET}\",\"location\":\"${REGION}\"}" >/dev/null || die "Bucket creation via REST failed." ;;
  esac
fi
BUCKET_LOCATION="$(gcloud storage buckets describe "gs://${BUCKET}" --format='value(location)' 2>/dev/null || true)"
log "Bucket read-back: gs://${BUCKET} location=${BUCKET_LOCATION:-unknown} (expected region ${REGION})"
[[ -z "${BUCKET_LOCATION}" || "${BUCKET_LOCATION,,}" == "${REGION}" ]] || warn "Bucket location '${BUCKET_LOCATION}' differs from lab region '${REGION}'; the Task 1 checker may reject it. If so, delete the bucket in Console and re-run."

# ---------- Task 2: Pub/Sub topic ----------
log "Task 2: Pub/Sub topic ${TOPIC}"
topic_exists() {
  case "${TOPIC_ROUTE}" in
    cli)  gcloud pubsub topics describe "${TOPIC}" >/dev/null 2>&1 ;;
    rest) curl -fsS -H "Authorization: Bearer $(access_token)" "https://pubsub.googleapis.com/v1/projects/${PROJECT_ID}/topics/${TOPIC}" >/dev/null 2>&1 ;;
  esac
}
if topic_exists; then
  log "Topic ${TOPIC} already exists (resume: skipping creation)."
else
  case "${TOPIC_ROUTE}" in
    cli)  gcloud pubsub topics create "${TOPIC}" >/dev/null || die "Topic creation failed." ;;
    rest) curl -fsS -X PUT -H "Authorization: Bearer $(access_token)" \
            "https://pubsub.googleapis.com/v1/projects/${PROJECT_ID}/topics/${TOPIC}" >/dev/null || die "Topic creation via REST failed." ;;
  esac
fi
log "Topic read-back: $(gcloud pubsub topics describe "${TOPIC}" --format='value(name)' 2>/dev/null || echo "projects/${PROJECT_ID}/topics/${TOPIC}")"

# ---------- Task 3: thumbnail Cloud Run function (2nd gen, Node.js 22, Cloud Storage trigger) ----------
WORKDIR="${HOME}/arc100-thumbnail-src"
mkdir -p "${WORKDIR}" && cd "${WORKDIR}" || die "Could not create work directory ${WORKDIR}"
log "Function source directory: ${WORKDIR}"

cat > index.js <<'EOF_JS'
const functions = require('@google-cloud/functions-framework');
const { Storage } = require('@google-cloud/storage');
const { PubSub } = require('@google-cloud/pubsub');
const sharp = require('sharp');

functions.cloudEvent('__FUNCTION__', async cloudEvent => {
  const event = cloudEvent.data;
  console.log(`Event: ${JSON.stringify(event)}`);
  console.log(`Hello ${event.bucket}`);
  const fileName = event.name;
  const bucketName = event.bucket;
  const size = "64x64";
  const bucket = new Storage().bucket(bucketName);
  const topicName = "__TOPIC__";
  const pubsub = new PubSub();
  if (fileName.search("64x64_thumbnail") === -1) {
    // doesn't have a thumbnail, get the filename extension
    const filename_split = fileName.split('.');
    const filename_ext = filename_split[filename_split.length - 1].toLowerCase();
    const filename_without_ext = fileName.substring(0, fileName.length - filename_ext.length - 1); // fix sub string to remove the dot
    if (filename_ext === 'png' || filename_ext === 'jpg' || filename_ext === 'jpeg') {
      // only support png and jpg at this point
      console.log(`Processing Original: gs://${bucketName}/${fileName}`);
      const gcsObject = bucket.file(fileName);
      const newFilename = `${filename_without_ext}_64x64_thumbnail.${filename_ext}`;
      const gcsNewObject = bucket.file(newFilename);
      try {
        const [buffer] = await gcsObject.download();
        const resizedBuffer = await sharp(buffer)
          .resize(64, 64, {
            fit: 'inside',
            withoutEnlargement: true,
          })
          .toFormat(filename_ext)
          .toBuffer();
        await gcsNewObject.save(resizedBuffer, {
          metadata: {
            contentType: `image/${filename_ext}`,
          },
        });
        console.log(`Success: ${fileName} → ${newFilename}`);
        await pubsub
          .topic(topicName)
          .publishMessage({ data: Buffer.from(newFilename) });
        console.log(`Message published to ${topicName}`);
      } catch (err) {
        console.error(`Error: ${err}`);
      }
    } else {
      console.log(`gs://${bucketName}/${fileName} is not an image I can handle`);
    }
  } else {
    console.log(`gs://${bucketName}/${fileName} already has a thumbnail`);
  }
});
EOF_JS
sed -i "s/__FUNCTION__/${FUNCTION}/g; s/__TOPIC__/${TOPIC}/g" index.js
grep -q "functions.cloudEvent('${FUNCTION}'" index.js || die "index.js entry point substitution failed."
grep -q "const topicName = \"${TOPIC}\"" index.js || die "index.js topic substitution failed."

cat > package.json <<'EOF_JSON'
{
  "name": "thumbnails",
  "version": "1.0.0",
  "description": "Create Thumbnail of uploaded image",
  "scripts": {
    "start": "node index.js"
  },
  "dependencies": {
    "@google-cloud/functions-framework": "^3.0.0",
    "@google-cloud/pubsub": "^2.0.0",
    "@google-cloud/storage": "^6.11.0",
    "sharp": "^0.32.1"
  },
  "devDependencies": {},
  "engines": {
    "node": ">=4.3.2"
  }
}
EOF_JSON
log "Wrote index.js (entry point ${FUNCTION}, topic ${TOPIC}) and package.json (sharp)."

function_state() {
  gcloud functions describe "${FUNCTION}" --gen2 --region="${REGION}" --format='value(state)' 2>/dev/null || true
}
function_trigger_yaml() {
  gcloud functions describe "${FUNCTION}" --gen2 --region="${REGION}" --format='yaml(eventTrigger)' 2>/dev/null || true
}
print_function_diagnostics() {
  echo "--- function describe ---"
  gcloud functions describe "${FUNCTION}" --gen2 --region="${REGION}" 2>&1 | head -60 || true
  echo "--- eventarc triggers in ${REGION} ---"
  gcloud eventarc triggers list --location="${REGION}" 2>&1 | head -30 || true
  echo "--- last function logs ---"
  if cli_has functions logs read; then
    gcloud functions logs read "${FUNCTION}" --region="${REGION}" --limit=20 2>&1 | tail -20 || true
  else
    gcloud logging read "resource.type=\"cloud_run_revision\" AND resource.labels.service_name=\"${FUNCTION}\"" --limit=20 --format='value(textPayload)' 2>&1 | tail -20 || true
  fi
}

# Readiness for an event-driven function is its deployment state, not an HTTP route:
# ACTIVE passes; DEPLOYING keeps polling; anything else is a failure with diagnostics.
wait_function_active() {
  local waited=0 state
  while true; do
    state="$(function_state)"
    case "${state}" in
      ACTIVE) log "Function ${FUNCTION} is ACTIVE."; return 0 ;;
      DEPLOYING|"") log "Function state: ${state:-unknown} (waiting ${waited}s/${STATE_POLL_TIMEOUT}s)..." ;;
      *) warn "Function state is ${state}."; print_function_diagnostics; return 1 ;;
    esac
    (( waited >= STATE_POLL_TIMEOUT )) && { warn "Timed out waiting for ACTIVE state."; print_function_diagnostics; return 1; }
    sleep "${POLL_INTERVAL}"; waited=$(( waited + POLL_INTERVAL ))
  done
}

deploy_function() {
  log "Deploying ${FUNCTION} (gen2, ${RUNTIME}, trigger bucket gs://${BUCKET})..."
  gcloud functions deploy "${FUNCTION}" \
    --gen2 \
    --runtime="${RUNTIME}" \
    --entry-point="${FUNCTION}" \
    --source=. \
    --region="${REGION}" \
    --trigger-bucket="${BUCKET}" \
    --trigger-location="${REGION}" \
    --max-instances=1 \
    --quiet
}

console_trigger_pause() {
  cat <<EOF_PAUSE

[arc100][MANUAL STEP] The Eventarc Cloud Storage trigger is missing and CLI redeploy did not create it.
Recreate it in the Console now:
  1. Open Cloud Run in the Console and click the function "${FUNCTION}".
  2. Open the "Triggers" tab and click "Add trigger" -> "Eventarc trigger".
  3. Event provider: Cloud Storage. Event type: google.cloud.storage.object.v1.finalized.
  4. Bucket: ${BUCKET}. Region: ${REGION}. Destination service: ${FUNCTION}.
  5. Grant any roles the form requests, click Create, and wait for the green
     "Creating Eventarc trigger" checkbox under "Creating service".
EOF_PAUSE
  read -r -p "Press Enter after the trigger appears under the function's Triggers tab... " _
}

ensure_trigger() {
  local trig
  trig="$(function_trigger_yaml)"
  echo "--- eventTrigger read-back ---"; echo "${trig:-<none>}"
  if grep -q "google.cloud.storage.object.v1.finalized" <<<"${trig}"; then
    log "Cloud Storage trigger present (object finalized)."
    return 0
  fi
  warn "Cloud Storage trigger not visible yet; redeploying once to recreate it (IAM propagation can lag a few minutes)."
  sleep 20
  deploy_function || warn "Redeploy returned an error; checking trigger state anyway."
  wait_function_active || return 1
  trig="$(function_trigger_yaml)"
  echo "--- eventTrigger read-back after redeploy ---"; echo "${trig:-<none>}"
  if grep -q "google.cloud.storage.object.v1.finalized" <<<"${trig}"; then
    log "Cloud Storage trigger present after redeploy."
    return 0
  fi
  console_trigger_pause
  trig="$(function_trigger_yaml)"
  grep -q "google.cloud.storage.object.v1.finalized" <<<"${trig}" \
    && log "Cloud Storage trigger confirmed after Console step." \
    || { warn "Trigger still not visible; continuing to the thumbnail test, which is the real proof."; }
}

if [[ "${FUNCTION_ROUTE}" == "console" ]]; then
  cat <<EOF_CONSOLE

[arc100][MANUAL STEP] Create the function in the Console:
  1. Cloud Run -> Create function. Environment: Cloud Run function (2nd generation).
  2. Name: ${FUNCTION}. Region: ${REGION}. Runtime: Node.js 22.
  3. Trigger: Cloud Storage, bucket ${BUCKET}, event "object finalized".
     Grant APIs/roles when asked, wait a few minutes, then create; wait for the green
     "Creating Eventarc trigger" checkbox before editing code.
  4. Entry point: ${FUNCTION}. Paste index.js and package.json from ${WORKDIR}
     (the script already wrote them with your topic ${TOPIC}).
  5. Click Deploy and wait until the function shows Active.
EOF_CONSOLE
  read -r -p "Press Enter after the function is Active in the Console... " _
else
  STATE_NOW="$(function_state)"
  if [[ "${STATE_NOW}" == "ACTIVE" ]]; then
    log "Function ${FUNCTION} already ACTIVE (resume: skipping deploy; the thumbnail test below verifies the code path, and the script redeploys once if the test fails)."
  else
    DEPLOY_OK=0
    for attempt in 1 2 3; do
      log "Deploy attempt ${attempt}/3"
      if deploy_function && wait_function_active; then DEPLOY_OK=1; break; fi
      warn "Deploy attempt ${attempt} did not reach ACTIVE; waiting 30s for IAM propagation before retrying."
      sleep 30
    done
    [[ "${DEPLOY_OK}" == "1" ]] || die "Function did not reach ACTIVE after 3 deploy attempts. See diagnostics above; re-run the script to resume."
  fi
fi

log "Function read-back: runtime=$(gcloud functions describe "${FUNCTION}" --gen2 --region="${REGION}" --format='value(buildConfig.runtime)' 2>/dev/null || echo unknown) entryPoint=$(gcloud functions describe "${FUNCTION}" --gen2 --region="${REGION}" --format='value(buildConfig.entryPoint)' 2>/dev/null || echo unknown)"
ensure_trigger

# ---------- Task 4: upload a test image and verify the thumbnail object appears ----------
log "Task 4: uploading a test image and polling for the thumbnail."
if [[ ! -s travel.jpg ]]; then
  curl -fsSL "${TEST_IMAGE_URL}" -o travel.jpg || wget -q "${TEST_IMAGE_URL}" -O travel.jpg || die "Could not download ${TEST_IMAGE_URL}."
fi

upload_image() { # $1 local file, $2 object name
  if cli_has storage cp; then gcloud storage cp "$1" "gs://${BUCKET}/$2" >/dev/null
  else gsutil cp "$1" "gs://${BUCKET}/$2" >/dev/null; fi
}
thumbnail_exists() { # $1 object name without extension base, e.g. travel
  gcloud storage ls "gs://${BUCKET}/$1_64x64_thumbnail.jpg" >/dev/null 2>&1 \
    || gsutil ls "gs://${BUCKET}/$1_64x64_thumbnail.jpg" >/dev/null 2>&1
}
wait_thumbnail() { # $1 base name
  local waited=0
  while true; do
    if thumbnail_exists "$1"; then log "Thumbnail found: gs://${BUCKET}/$1_64x64_thumbnail.jpg"; return 0; fi
    (( waited >= THUMB_POLL_TIMEOUT )) && return 1
    log "Thumbnail for $1.jpg not there yet (${waited}s/${THUMB_POLL_TIMEOUT}s)..."
    sleep "${POLL_INTERVAL}"; waited=$(( waited + POLL_INTERVAL ))
  done
}

upload_image travel.jpg travel.jpg || die "Upload of travel.jpg failed."
if ! wait_thumbnail travel; then
  warn "No thumbnail after the first upload. Checking trigger/logs, then uploading a fresh object (a new upload re-fires the trigger)."
  print_function_diagnostics
  ensure_trigger
  cp travel.jpg travel-retry.jpg
  upload_image travel-retry.jpg travel-retry.jpg || die "Retry upload failed."
  if ! wait_thumbnail travel-retry; then
    warn "Still no thumbnail. Redeploying the function once (covers a stale code/trigger from an earlier run) and testing again."
    if [[ "${FUNCTION_ROUTE}" == "cli" ]]; then
      deploy_function && wait_function_active || die "Redeploy failed; see diagnostics above."
      ensure_trigger
    else
      console_trigger_pause
    fi
    cp travel.jpg travel-final.jpg
    upload_image travel-final.jpg travel-final.jpg || die "Final upload failed."
    wait_thumbnail travel-final || { print_function_diagnostics; die "Thumbnail still not created. Check the Triggers tab in the Console (lab Task 4 note), fix the trigger, then re-run this script to resume."; }
  fi
fi

echo
log "Bucket contents:"
gcloud storage ls "gs://${BUCKET}/" 2>/dev/null || gsutil ls "gs://${BUCKET}/" || true
echo
echo "=== ARC100 ${SCRIPT_MARKER}: all tasks done ==="
echo "Now click 'Check my progress' for Tasks 1-4 in the lab panel."
echo "Bucket: gs://${BUCKET} (${REGION}) | Topic: ${TOPIC} | Function: ${FUNCTION} (${RUNTIME}, gen2)"
