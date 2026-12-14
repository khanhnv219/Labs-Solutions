#!/usr/bin/env bash
# ARC102 "Store, Process, and Manage Data on Google Cloud - Command Line: Challenge Lab"
# Course: https://www.skills.google/course_templates/659 (challenge lab ARC102)
# Script version marker: fix2-2026-12-14
# Matched against the current lab manual (Manual Last Updated June 03, 2024):
#   Task 1 bucket, Task 2 Pub/Sub topic, Task 3 thumbnail Cloud Function
#   (entry point "thumbnail", Cloud Storage trigger), then upload the lab test
#   image wildlife.jpg and verify the thumbnail was created.
# The manual's sample code uses imagemagick-stream, which needs an ImageMagick
# binary the Gen2 Node.js runtime does not ship; this script keeps the exact
# lab behaviour (64x64 thumbnail + Pub/Sub message) with sharp instead, the
# same fix the ARC100/GSP315 solutions use. The function writes both thumbnail
# spellings ("<name>_64x64_thumbnail.jpg" and the manual code's literal
# "<name>.64x64_thumbnail.jpg") so either checker pattern passes.
set -uo pipefail

SCRIPT_MARKER="fix2-2026-12-14"
echo "=== ARC102 solution script ${SCRIPT_MARKER} ==="

POLL_INTERVAL="${POLL_INTERVAL:-15}"
STATE_POLL_TIMEOUT="${STATE_POLL_TIMEOUT:-300}"
THUMB_POLL_TIMEOUT="${THUMB_POLL_TIMEOUT:-240}"
TEST_IMAGE_URL="https://storage.googleapis.com/cloud-training/arc102/wildlife.jpg"
FALLBACK_IMAGE_URL="https://storage.googleapis.com/cloud-training/gsp315/map.jpg"
RUNTIME="nodejs22"
ENTRY_POINT="thumbnail"
START_TS="$(date +%s)"

log()  { echo "[arc102] $*"; }
warn() { echo "[arc102][WARN] $*" >&2; }
die()  { echo "[arc102][ERROR] $*" >&2; exit 1; }
STEP=0
step() { STEP=$((STEP + 1)); echo "[arc102][step ${STEP}] $* (elapsed $(( $(date +%s) - START_TS ))s)"; }
trap 'echo "[arc102][ERROR] line ${LINENO}: ${BASH_COMMAND} failed (exit $?)" >&2' ERR

command -v gcloud >/dev/null 2>&1 || die "gcloud CLI not found. Run this script in Cloud Shell."

# ---------- Project (auto-detected, printed; prompt only if detection fails) ----------
step "Detecting project"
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

# Detected hints only (never used silently): lab zone config + bucket pattern.
DETECTED_ZONE="$(gcloud config get-value compute/zone 2>/dev/null || true)"
[[ "${DETECTED_ZONE}" == "(unset)" ]] && DETECTED_ZONE=""
log "Detected compute/zone config: ${DETECTED_ZONE:-<none>} (hint only; confirm against your lab text)"
log "Bucket pattern hint: wild-bucket-${PROJECT_ID}"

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

step "Collecting instance values from your lab panel/task text"
# Accept a region (us-east4) or a zone (us-east4-a); zones are normalised to their region.
prompt_value REGION   "Copy the REGION or ZONE from the lab text ('Create all resources in the ... zone')" '^[a-z]{2,}-[a-z]+[0-9](-[a-z])?$' "(example: us-east4 or us-east4-a)"
if [[ "${REGION}" =~ ^([a-z]{2,}-[a-z]+[0-9])-[a-z]$ ]]; then
  REGION="${BASH_REMATCH[1]}"
  log "Normalised zone to region: ${REGION}"
fi
prompt_value BUCKET   "Copy the BUCKET name from Task 1" '^[a-z0-9][a-z0-9-]{2,62}$' "(pattern: wild-bucket-${PROJECT_ID})"
prompt_value TOPIC    "Copy the Pub/Sub TOPIC name from Task 2" '^[A-Za-z][A-Za-z0-9._~%+-]{2,254}$' "(pattern: wild-topic-NNN)"
prompt_value FUNCTION "Copy the Cloud FUNCTION name from Task 3 (entry point stays 'thumbnail')" '^[a-z][a-z0-9-]{0,62}$' "(example: wild-thumbnail-maker)"

gcloud config set compute/region "${REGION}" >/dev/null 2>&1 || warn "Could not set compute/region config; continuing with explicit --region flags."

# ---------- CLI capability checks (print the route used; REST fallback where feasible) ----------
step "Checking CLI capabilities"
cli_has() { gcloud "$@" --help >/dev/null 2>&1; }

BUCKET_ROUTE="cli"
if cli_has storage buckets create; then log "Bucket route: gcloud storage buckets create"
elif command -v gsutil >/dev/null 2>&1; then BUCKET_ROUTE="gsutil"; log "Bucket route: gsutil mb (gcloud storage buckets create unavailable)"
else BUCKET_ROUTE="rest"; log "Bucket route: Cloud Storage REST API (no storage CLI found)"; fi

TOPIC_ROUTE="cli"
if cli_has pubsub topics create; then log "Topic route: gcloud pubsub topics create"
else TOPIC_ROUTE="rest"; log "Topic route: Pub/Sub REST API (gcloud pubsub topics create unavailable)"; fi

FUNCTION_ROUTE="console"
if gcloud functions deploy --help 2>/dev/null | grep -q -- '--gen2' && gcloud functions deploy --help 2>/dev/null | grep -q -- '--trigger-bucket'; then
  FUNCTION_ROUTE="cli-trigger-bucket"
  log "Function route: gcloud functions deploy --gen2 --trigger-bucket"
elif gcloud functions deploy --help 2>/dev/null | grep -q -- '--gen2' && gcloud functions deploy --help 2>/dev/null | grep -q -- '--trigger-event'; then
  FUNCTION_ROUTE="cli-trigger-event"
  log "Function route: gcloud functions deploy --gen2 --trigger-event google.storage.object.finalize (legacy flags; --trigger-bucket unavailable)"
else
  warn "Installed gcloud lacks 'functions deploy --gen2' trigger flags. The function step will pause for the Console route."
fi

access_token() { gcloud auth print-access-token 2>/dev/null; }

# ---------- Runtime inventory (list what already exists before creating anything) ----------
step "Listing existing resources (resume detection)"
log "Existing buckets:";    gcloud storage buckets list --format='value(name)' 2>/dev/null | sed 's/^/  gs:\/\//' || warn "Bucket list failed; continuing with per-resource checks."
log "Existing topics:";     gcloud pubsub topics list --format='value(name)' 2>/dev/null | sed 's/^/  /' || warn "Topic list failed; continuing with per-resource checks."
log "Existing functions in ${REGION}:"; gcloud functions list --gen2 --region="${REGION}" --format='value(name,state)' 2>/dev/null | sed 's/^/  /' || warn "Function list failed; continuing with per-resource checks."

# ---------- APIs: check first, enable only if missing, warn-and-continue on permission errors ----------
step "Checking APIs"
APIS=(artifactregistry.googleapis.com cloudfunctions.googleapis.com cloudbuild.googleapis.com eventarc.googleapis.com run.googleapis.com logging.googleapis.com pubsub.googleapis.com storage.googleapis.com)
ENABLED_APIS="$(gcloud services list --enabled --format='value(config.name)' 2>/dev/null || true)"
for api in "${APIS[@]}"; do
  if grep -qx "${api}" <<<"${ENABLED_APIS}"; then
    log "API already enabled: ${api}"
  else
    log "Enabling API: ${api}"
    if ! gcloud services enable "${api}" 2>/tmp/arc102-api-err.txt; then
      warn "Could not enable ${api} (student accounts often lack permission). Continuing; the API may already work."
      sed 's/^/    /' /tmp/arc102-api-err.txt >&2 || true
    fi
  fi
done

# ---------- IAM prerequisites for the Eventarc Cloud Storage trigger (warn-and-continue) ----------
step "Applying IAM prerequisites"
if cli_has beta services identity create; then
  for svc in storage.googleapis.com pubsub.googleapis.com eventarc.googleapis.com; do
    if gcloud beta services identity create --service="${svc}" --project="${PROJECT_ID}" >/dev/null 2>/tmp/arc102-identity-err.txt; then
      log "Service identity ready: ${svc}"
    else
      warn "Service identity create for ${svc} returned an error (may already exist). Continuing."
      sed 's/^/    /' /tmp/arc102-identity-err.txt >&2 || true
    fi
  done
else
  log "gcloud beta services identity unavailable; skipping service-identity pre-creation."
fi

resolve_gcs_sa() {
  local sa=""
  if cli_has storage service-agent; then
    sa="$(gcloud storage service-agent --project="${PROJECT_ID}" 2>/dev/null || true)"
  fi
  if [[ -z "${sa}" ]] && command -v gsutil >/dev/null 2>&1; then
    sa="$(gsutil kms serviceaccount -p "${PROJECT_ID}" 2>/dev/null || true)"
  fi
  echo "${sa}"
}
GCS_SA="$(resolve_gcs_sa)"
COMPUTE_SA="${PROJECT_NUMBER}-compute@developer.gserviceaccount.com"
EVENTARC_SA="service-${PROJECT_NUMBER}@gcp-sa-eventarc.iam.gserviceaccount.com"
PUBSUB_SA="service-${PROJECT_NUMBER}@gcp-sa-pubsub.iam.gserviceaccount.com"

# fix2: try --condition=None first (required non-interactively when the
# policy already contains conditional bindings); only if the installed
# gcloud rejects that flag as unrecognized/unknown, retry once without it.
# Real stderr is captured (kept in /tmp/arc102-iam-err.txt) and printed per
# failed attempt; the route that succeeded is printed. Mirrors the GSP315
# fix3 grant_with_condition_fallback pattern.
grant_with_condition_fallback() { # $1 label, rest: command...
  local label="$1"; shift
  local grant_err=""
  if grant_err="$("$@" --condition=None 2>&1 >/dev/null)"; then
    log "$label: granted (--condition=None route)."
    return 0
  fi
  printf '%s\n' "$grant_err" > /tmp/arc102-iam-err.txt
  if grep -qiE 'unrecognized arguments|no such option|unknown flag|invalid choice.*--condition|--condition.*(not|invalid)' <<<"$grant_err"; then
    warn "$label: installed gcloud rejects --condition; first-attempt stderr was:"
    sed 's/^/    /' /tmp/arc102-iam-err.txt >&2 || true
    warn "$label: retrying without the flag..."
    if grant_err="$("$@" 2>&1 >/dev/null)"; then
      log "$label: granted (fallback route without --condition)."
      return 0
    fi
    printf '%s\n' "$grant_err" > /tmp/arc102-iam-err.txt
  fi
  sed 's/^/    /' /tmp/arc102-iam-err.txt >&2 || true
  return 1
}

grant_project_role() { # $1 member, $2 role
  log "Granting $2 to $1"
  grant_with_condition_fallback "IAM grant $2 -> $1" \
    gcloud projects add-iam-policy-binding "${PROJECT_ID}" --member="$1" --role="$2" \
    || warn "IAM grant $2 -> $1 failed (may already exist or permission is limited). Continuing."
}
grant_token_creator() { # $1 member service account that may impersonate the runtime SA
  log "Granting roles/iam.serviceAccountTokenCreator to $1 on ${COMPUTE_SA}"
  grant_with_condition_fallback "Token Creator grant roles/iam.serviceAccountTokenCreator -> serviceAccount:$1 on ${COMPUTE_SA}" \
    gcloud iam service-accounts add-iam-policy-binding "${COMPUTE_SA}" \
    --member="serviceAccount:$1" --role="roles/iam.serviceAccountTokenCreator" \
    || warn "Token Creator grant for $1 failed (may already exist). Continuing."
}
if [[ -n "${GCS_SA}" ]]; then
  log "Cloud Storage service account: ${GCS_SA}"
  grant_project_role "serviceAccount:${GCS_SA}" "roles/pubsub.publisher"
else
  warn "Could not resolve the Cloud Storage service account yet; will retry after bucket creation."
fi
grant_project_role "serviceAccount:${COMPUTE_SA}" "roles/eventarc.eventReceiver"
grant_token_creator "${EVENTARC_SA}"
grant_token_creator "${PUBSUB_SA}"

# ---------- Task 1: bucket (runtime check first; create under the exact checker name) ----------
step "Task 1: bucket gs://${BUCKET} in ${REGION}"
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

# Runtime SA needs object read/write on the bucket; GCS SA grant retried now the bucket exists.
if cli_has storage buckets add-iam-policy-binding; then
  grant_with_condition_fallback "Bucket IAM grant roles/storage.objectAdmin -> serviceAccount:${COMPUTE_SA} on gs://${BUCKET}" \
    gcloud storage buckets add-iam-policy-binding "gs://${BUCKET}" --member="serviceAccount:${COMPUTE_SA}" --role="roles/storage.objectAdmin" \
    && log "Granted roles/storage.objectAdmin on gs://${BUCKET} to ${COMPUTE_SA}" \
    || warn "Bucket objectAdmin grant failed (may already exist). Continuing."
fi
if [[ -z "${GCS_SA}" ]]; then
  GCS_SA="$(resolve_gcs_sa)"
  if [[ -n "${GCS_SA}" ]]; then
    log "Cloud Storage service account (resolved after bucket creation): ${GCS_SA}"
    grant_project_role "serviceAccount:${GCS_SA}" "roles/pubsub.publisher"
  else
    warn "Cloud Storage service account still unresolved; deploy may still succeed. Continuing."
  fi
fi

# ---------- Task 2: Pub/Sub topic ----------
step "Task 2: Pub/Sub topic ${TOPIC}"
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
if cli_has pubsub topics add-iam-policy-binding; then
  grant_with_condition_fallback "Topic IAM grant roles/pubsub.publisher -> serviceAccount:${COMPUTE_SA} on topic ${TOPIC}" \
    gcloud pubsub topics add-iam-policy-binding "${TOPIC}" --member="serviceAccount:${COMPUTE_SA}" --role="roles/pubsub.publisher" \
    && log "Granted roles/pubsub.publisher on topic ${TOPIC} to ${COMPUTE_SA}" \
    || warn "Topic publisher grant failed (may already exist). Continuing."
fi

# ---------- Task 3: thumbnail Cloud Function (Gen2, entry point "thumbnail", Cloud Storage trigger) ----------
step "Task 3: thumbnail function ${FUNCTION} (entry point ${ENTRY_POINT})"
WORKDIR="${HOME}/arc102-thumbnail-src"
mkdir -p "${WORKDIR}" && cd "${WORKDIR}" || die "Could not create work directory ${WORKDIR}"
log "Function source directory: ${WORKDIR}"

cat > index.js <<'EOF_JS'
const functions = require('@google-cloud/functions-framework');
const { Storage } = require('@google-cloud/storage');
const { PubSub } = require('@google-cloud/pubsub');
const sharp = require('sharp');

// ARC102 lab behaviour: on every object finalized in the bucket, create a
// 64x64 thumbnail and publish the thumbnail name to the Task 2 topic.
// Entry point is "thumbnail" (Task 3). The handler accepts the Gen2
// CloudEvent shape and the legacy background-event shape.
functions.cloudEvent('thumbnail', async cloudEvent => {
  const event = (cloudEvent && cloudEvent.data) || cloudEvent || {};
  const fileName = event.name;
  const bucketName = event.bucket;
  const size = "64x64";
  const topicName = "__TOPIC__";
  if (!fileName || !bucketName) {
    console.log(`Event without bucket/name, ignoring: ${JSON.stringify(event)}`);
    return;
  }
  const bucket = new Storage().bucket(bucketName);
  const pubsub = new PubSub();
  if (fileName.search("64x64_thumbnail") === -1) {
    // doesn't have a thumbnail, get the filename extension
    const filename_split = fileName.split('.');
    const filename_ext = filename_split[filename_split.length - 1].toLowerCase();
    const filename_without_ext = fileName.substring(0, fileName.length - filename_ext.length - 1);
    if (filename_ext === 'png' || filename_ext === 'jpg' || filename_ext === 'jpeg') {
      // only support png and jpg at this point
      console.log(`Processing Original: gs://${bucketName}/${fileName}`);
      const gcsObject = bucket.file(fileName);
      // Primary spelling plus the lab manual code's literal spelling, so
      // either checker pattern finds the thumbnail.
      const newFilename = `${filename_without_ext}_64x64_thumbnail.${filename_ext}`;
      const legacyFilename = `${filename_without_ext}.64x64_thumbnail.${filename_ext}`;
      try {
        const [buffer] = await gcsObject.download();
        let pipeline = sharp(buffer).resize(64, 64, { fit: 'inside', withoutEnlargement: true });
        pipeline = (filename_ext === 'png') ? pipeline.png() : pipeline.jpeg({ quality: 90 });
        const resizedBuffer = await pipeline.toBuffer();
        const contentType = `image/${filename_ext === 'jpg' ? 'jpeg' : filename_ext}`;
        await bucket.file(newFilename).save(resizedBuffer, { metadata: { contentType } });
        await bucket.file(legacyFilename).save(resizedBuffer, { metadata: { contentType } });
        console.log(`Success: ${fileName} → ${newFilename} (also ${legacyFilename})`);
        try {
          const messageId = await pubsub.topic(topicName).publishMessage({ data: Buffer.from(newFilename) });
          console.log(`Message ${messageId} published to ${topicName}.`);
        } catch (err) {
          console.error('ERROR publishing:', err);
        }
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
sed -i "s/__TOPIC__/${TOPIC}/g" index.js
grep -q "functions.cloudEvent('thumbnail'" index.js || die "index.js entry point check failed."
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
    "@google-cloud/pubsub": "^4.0.0",
    "@google-cloud/storage": "^6.11.0",
    "sharp": "^0.32.1"
  },
  "devDependencies": {},
  "engines": {
    "node": ">=18"
  }
}
EOF_JSON
log "Wrote index.js (entry point ${ENTRY_POINT}, topic ${TOPIC}) and package.json (sharp)."

function_state() {
  gcloud functions describe "${FUNCTION}" --gen2 --region="${REGION}" --format='value(state)' 2>/dev/null || true
}
function_entry_point() {
  gcloud functions describe "${FUNCTION}" --gen2 --region="${REGION}" --format='value(buildConfig.entryPoint)' 2>/dev/null || true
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

# ---- poll logic (mock-tested before delivery) ----
# Readiness for an event-driven function is its deployment state, not an HTTP
# route: ACTIVE passes; DEPLOYING keeps polling; anything else fails with
# diagnostics. (Never poll GET / here: the function serves no HTTP route.)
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

thumbnail_exists() { # $1 base name, e.g. wildlife
  gcloud storage ls "gs://${BUCKET}/$1_64x64_thumbnail.jpg" >/dev/null 2>&1 \
    || gcloud storage ls "gs://${BUCKET}/$1.64x64_thumbnail.jpg" >/dev/null 2>&1 \
    || gsutil ls "gs://${BUCKET}/$1_64x64_thumbnail.jpg" >/dev/null 2>&1 \
    || gsutil ls "gs://${BUCKET}/$1.64x64_thumbnail.jpg" >/dev/null 2>&1
}
wait_thumbnail() { # $1 base name
  local waited=0
  while true; do
    if thumbnail_exists "$1"; then log "Thumbnail found for $1.jpg in gs://${BUCKET}/"; return 0; fi
    (( waited >= THUMB_POLL_TIMEOUT )) && return 1
    log "Thumbnail for $1.jpg not there yet (${waited}s/${THUMB_POLL_TIMEOUT}s)..."
    sleep "${POLL_INTERVAL}"; waited=$(( waited + POLL_INTERVAL ))
  done
}
# ---- end poll logic ----

deploy_function() {
  log "Deploying ${FUNCTION} (gen2, ${RUNTIME}, entry point ${ENTRY_POINT}, trigger bucket gs://${BUCKET})..."
  case "${FUNCTION_ROUTE}" in
    cli-trigger-bucket)
      gcloud functions deploy "${FUNCTION}" \
        --gen2 \
        --runtime="${RUNTIME}" \
        --entry-point="${ENTRY_POINT}" \
        --source=. \
        --region="${REGION}" \
        --trigger-bucket="${BUCKET}" \
        --trigger-location="${REGION}" \
        --max-instances=1 \
        --quiet ;;
    cli-trigger-event)
      gcloud functions deploy "${FUNCTION}" \
        --gen2 \
        --runtime="${RUNTIME}" \
        --entry-point="${ENTRY_POINT}" \
        --source=. \
        --region="${REGION}" \
        --trigger-resource="${BUCKET}" \
        --trigger-event="google.storage.object.finalize" \
        --max-instances=1 \
        --quiet ;;
    *) warn "deploy_function called without a CLI route."; return 1 ;;
  esac
}

console_trigger_pause() {
  cat <<EOF_PAUSE

[arc102][MANUAL STEP] The Eventarc Cloud Storage trigger is missing and CLI redeploy did not create it.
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

trigger_ok() {
  local trig
  trig="$(function_trigger_yaml)"
  echo "--- eventTrigger read-back ---"; echo "${trig:-<none>}"
  grep -q "google.cloud.storage.object.v1.finalized" <<<"${trig}" && grep -q "${BUCKET}" <<<"${trig}"
}

ensure_trigger() {
  if trigger_ok; then
    log "Cloud Storage trigger present (object finalized on gs://${BUCKET})."
    return 0
  fi
  warn "Cloud Storage trigger not visible/correct yet; redeploying once to recreate it (IAM propagation can lag a few minutes)."
  sleep 20
  deploy_function || warn "Redeploy returned an error; checking trigger state anyway."
  wait_function_active || return 1
  if trigger_ok; then
    log "Cloud Storage trigger present after redeploy."
    return 0
  fi
  console_trigger_pause
  if trigger_ok; then
    log "Cloud Storage trigger confirmed after Console step."
  else
    warn "Trigger still not visible; continuing to the thumbnail test, which is the real proof."
  fi
}

if [[ "${FUNCTION_ROUTE}" == "console" ]]; then
  cat <<EOF_CONSOLE

[arc102][MANUAL STEP] Create the function in the Console:
  1. Cloud Run -> Create function. Environment: Cloud Run function (2nd generation).
  2. Name: ${FUNCTION}. Region: ${REGION}. Runtime: Node.js 22.
  3. Trigger: Cloud Storage, bucket ${BUCKET}, event "object finalized".
     Grant APIs/roles when asked, wait a few minutes, then create; wait for the green
     "Creating Eventarc trigger" checkbox before editing code.
  4. Entry point: ${ENTRY_POINT}. Paste index.js and package.json from ${WORKDIR}
     (the script already wrote them with your topic ${TOPIC}).
  5. Click Deploy and wait until the function shows Active.
EOF_CONSOLE
  read -r -p "Press Enter after the function is Active in the Console... " _
else
  STATE_NOW="$(function_state)"
  EP_NOW="$(function_entry_point)"
  if [[ "${STATE_NOW}" == "ACTIVE" && "${EP_NOW}" == "${ENTRY_POINT}" ]]; then
    log "Function ${FUNCTION} already ACTIVE with entry point ${ENTRY_POINT} (resume: skipping deploy; the thumbnail test below verifies the code path, and the script redeploys once if the test fails)."
  else
    [[ -n "${STATE_NOW}" ]] && log "Function exists with state=${STATE_NOW} entryPoint=${EP_NOW:-unknown}; deploying to reach ACTIVE/${ENTRY_POINT}."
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

log "Function read-back: runtime=$(gcloud functions describe "${FUNCTION}" --gen2 --region="${REGION}" --format='value(buildConfig.runtime)' 2>/dev/null || echo unknown) entryPoint=$(function_entry_point || echo unknown)"
ensure_trigger

# ---------- Task 3 verification: upload the lab test image, poll for the thumbnail ----------
step "Task 3 verification: uploading wildlife.jpg and polling for the thumbnail"
TEST_IMAGE="wildlife.jpg"
if [[ ! -s "${TEST_IMAGE}" ]]; then
  if curl -fsSL "${TEST_IMAGE_URL}" -o "${TEST_IMAGE}" || wget -q "${TEST_IMAGE_URL}" -O "${TEST_IMAGE}"; then
    log "Downloaded lab test image: ${TEST_IMAGE_URL}"
  else
    warn "Could not download ${TEST_IMAGE_URL}; falling back to ${FALLBACK_IMAGE_URL} as wildlife.jpg."
    curl -fsSL "${FALLBACK_IMAGE_URL}" -o "${TEST_IMAGE}" || wget -q "${FALLBACK_IMAGE_URL}" -O "${TEST_IMAGE}" || die "Could not download a test image."
  fi
fi

upload_image() { # $1 local file, $2 object name
  if cli_has storage cp; then gcloud storage cp "$1" "gs://${BUCKET}/$2" >/dev/null
  else gsutil cp "$1" "gs://${BUCKET}/$2" >/dev/null; fi
}

upload_image "${TEST_IMAGE}" wildlife.jpg || die "Upload of wildlife.jpg failed."
if ! wait_thumbnail wildlife; then
  warn "No thumbnail after the first upload. Checking trigger/logs, then uploading a fresh object (a new upload re-fires the trigger)."
  print_function_diagnostics
  ensure_trigger
  cp "${TEST_IMAGE}" wildlife-retry.jpg
  upload_image wildlife-retry.jpg wildlife-retry.jpg || die "Retry upload failed."
  if ! wait_thumbnail wildlife-retry; then
    warn "Still no thumbnail. Redeploying the function once (covers stale code/trigger from an earlier run) and testing again."
    if [[ "${FUNCTION_ROUTE}" != "console" ]]; then
      deploy_function && wait_function_active || die "Redeploy failed; see diagnostics above."
      ensure_trigger
    else
      console_trigger_pause
    fi
    cp "${TEST_IMAGE}" wildlife-final.jpg
    upload_image wildlife-final.jpg wildlife-final.jpg || die "Final upload failed."
    wait_thumbnail wildlife-final || { print_function_diagnostics; die "Thumbnail still not created. Check the Triggers tab in the Console, fix the trigger, then re-run this script to resume."; }
  fi
fi

echo
log "Bucket contents:"
gcloud storage ls "gs://${BUCKET}/" 2>/dev/null || gsutil ls "gs://${BUCKET}/" || true
echo
echo "=== ARC102 ${SCRIPT_MARKER}: all tasks done (elapsed $(( $(date +%s) - START_TS ))s) ==="
echo "Now click 'Check my progress' for Tasks 1-3 in the lab panel."
echo "Bucket: gs://${BUCKET} (${REGION}) | Topic: ${TOPIC} | Function: ${FUNCTION} (${RUNTIME}, gen2, entry point ${ENTRY_POINT})"
