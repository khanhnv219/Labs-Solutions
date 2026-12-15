#!/bin/bash
# ARC101 - Monitor and Manage Google Cloud Resources: Challenge Lab
# Course: Monitor and Manage Google Cloud Resources (course_templates/653)
# Marker: fix5-2026-12-15
# fix4: leaner polls per user feedback 15 Dec 2026 -- thumbnail
# verification polls 120s/10s with a re-upload between rounds (was
# 300s/15s passive waits), metric-data poll 300s/15s (was 600s/30s).
# Matched against lab manual last updated November 5, 2026 (focuses/60441).
# Tasks: 1) bucket + Storage Object Viewer for second user
#        2) Pub/Sub topic
#        3) Gen2 Node.js 22 thumbnail Cloud Run Function (Cloud Storage trigger),
#           verified by uploading travel.jpg and polling for the thumbnail object
#        4) alerting policy "Active Cloud Run Function Instances" (> 0) with
#           email notification channel
# fix3 (B3 audit, GSP380 lessons): ALREADY_EXISTS on bucket/topic/channel/
# policy create is a resume success, function state is normalised before
# comparison with terminal-failure exit, deploy/monitoring flags are
# detected from --help with immediate flip/REST retry on "unrecognized
# arguments", policy/channel existence matching tolerates JSON spacing
# and prints the list on mismatch, the API-enable check reads the real
# exit code, and the Task 1 IAM resume check verifies member AND role.
# Runs straight through. No destructive steps, so no pauses.
# Resume-safe: every task checks its finished state first and skips if done.

set -u
MARKER="fix5-2026-12-15"
echo "=== ARC101 script marker: $MARKER ==="

# ---------- helpers ----------
ts() { date +%H:%M:%S; }
log()  { echo "[$(ts)] $*"; }
warn() { echo "[$(ts)] WARNING: $*" >&2; }
die()  { echo "[$(ts)] ERROR: $*" >&2; exit 1; }

# Bounded poll with elapsed progress.
# usage: poll_until <timeout_s> <interval_s> <label> <check_function>
# check_function must return 0 when the awaited state is reached.
poll_until() {
  local timeout_s="$1" interval_s="$2" label="$3" fn="$4"
  local start=$SECONDS elapsed=0
  while :; do
    if "$fn"; then
      log "$label: OK (after ${elapsed}s)"
      return 0
    fi
    elapsed=$((SECONDS - start))
    if [ "$elapsed" -ge "$timeout_s" ]; then
      warn "$label: not ready after ${elapsed}s (timeout ${timeout_s}s)"
      return 1
    fi
    log "$label: waiting... elapsed ${elapsed}s / ${timeout_s}s"
    sleep "$interval_s"
  done
}

# === B3 helpers begin (mock-testable: extract this block and source it) ===
# Normalise a state string before comparing: trim, uppercase, strip the
# JOB_STATE_ enum prefix (gcloud value(state) can return human case like
# Active while scripts compare ACTIVE -- GSP380 fix4 lesson).
normalize_state() {
  printf '%s' "$1" | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' \
    | tr '[:lower:]' '[:upper:]' | sed 's/^JOB_STATE_//'
}
# Classify a function state string (normalised first): ACTIVE passes (0),
# terminal failures return 2, anything else is still-in-progress (1).
classify_function_state() {
  case "$(normalize_state "$1")" in
    ACTIVE) return 0 ;;
    FAILED|CANCELLED|DRAINED|STOPPED) return 2 ;;
    *) return 1 ;;
  esac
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

prompt_validated() {
  # usage: prompt_validated VARNAME "prompt text" "regex"
  local var="$1" text="$2" regex="$3" val=""
  val="${!var:-}"
  while :; do
    if [ -z "$val" ]; then
      read -r -p "$text: " val || die "no input for $var"
    fi
    if [[ "$val" =~ $regex ]]; then
      printf -v "$var" '%s' "$val"
      log "$var = $val"
      return 0
    fi
    warn "value '$val' does not look right for $var; copy it exactly from the lab panel/task text"
    val=""
  done
}

# fix2 (IAM-condition audit, mirroring GSP315 fix3): every
# add-iam-policy-binding tries --condition=None first (required
# non-interactively when the policy already holds conditional bindings).
# Only an unrecognized-flag stderr triggers one flag-less retry. Real
# stderr is printed for every failed attempt; nothing is discarded.
grant_with_condition_fallback() { # label, then gcloud command (without --condition)
  local label="$1"; shift
  local grant_err=""
  if grant_err="$("$@" --condition=None 2>&1 >/dev/null)"; then
    log "$label: granted (--condition=None route)"
    return 0
  fi
  warn "$label: attempt with --condition=None failed. gcloud stderr:"
  echo "$grant_err" >&2
  if printf '%s' "$grant_err" | grep -qiE 'unrecognized arguments|no such option|no such flag|unknown flag|invalid choice.*--condition|--condition.*(not|invalid)'; then
    warn "$label: installed gcloud rejects --condition; retrying once without the flag..."
    if grant_err="$("$@" 2>&1 >/dev/null)"; then
      log "$label: granted (fallback route without --condition)"
      return 0
    fi
    warn "$label: flag-less retry also failed. gcloud stderr:"
    echo "$grant_err" >&2
  fi
  return 1
}

# Read back the members holding a project role (flattened, one per line).
project_role_members() { # ROLE
  gcloud projects get-iam-policy "$PROJECT_ID" \
    --flatten='bindings[].members' \
    --filter="bindings.role=$1" \
    --format='value(bindings.members)' 2>/dev/null || true
}

member_has_project_role() { # MEMBER (full, e.g. serviceAccount:...) ROLE
  local members
  members="$(project_role_members "$2")"
  printf '%s\n' "$members" | grep -qxF "$1"
}

# ---------- project (auto-detect, printed) ----------
PROJECT_ID="$(gcloud config get-value project 2>/dev/null || true)"
if [ -z "$PROJECT_ID" ] || [ "$PROJECT_ID" = "(unset)" ]; then
  PROJECT_ID="${DEVSHELL_PROJECT_ID:-}"
fi
if [ -z "$PROJECT_ID" ]; then
  prompt_validated PROJECT_ID "Project ID (auto-detection failed; copy from lab panel)" '^[a-z][a-z0-9-]{4,28}[a-z0-9]$'
fi
gcloud config set project "$PROJECT_ID" >/dev/null 2>&1 || true
log "Project ID: $PROJECT_ID"
PROJECT_NUMBER="$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)' 2>/dev/null || true)"
[ -n "$PROJECT_NUMBER" ] || die "could not read project number for $PROJECT_ID"
log "Project number: $PROJECT_NUMBER"

# ---------- panel / form values (instance-randomised, prompted) ----------
echo
echo "Copy each value from YOUR lab panel/task text (they differ per lab instance)."
prompt_validated REGION        "Region for all resources (Task 1, e.g. us-central1)" '^[a-z]+-[a-z]+[0-9]$'
prompt_validated BUCKET_NAME   "Bucket name (Task 1)" '^[a-z0-9][a-z0-9._-]{1,61}[a-z0-9]$'
prompt_validated BUCKET_USER   "Second user email to grant Storage Object Viewer (Task 1)" '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$'
prompt_validated TOPIC_NAME    "Pub/Sub topic name (Task 2)" '^[A-Za-z][A-Za-z0-9._~%+-]{2,254}$'
prompt_validated FUNCTION_NAME "Cloud Run Function name (Task 3)" '^[a-z]([a-z0-9-]{0,61}[a-z0-9])?$'
prompt_validated PERSONAL_EMAIL "Your personal email for alert notifications (Task 4)" '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$'

gcloud config set compute/region "$REGION" >/dev/null 2>&1 || true

# ---------- CLI capability checks (print the route used) ----------
cli_has() { # cli_has "gcloud alpha monitoring policies create"
  $1 --help >/dev/null 2>&1
}
if cli_has "gcloud storage buckets create"; then
  STORAGE_ROUTE="gcloud storage"; log "Storage route: gcloud storage"
else
  STORAGE_ROUTE="gsutil"; log "Storage route: gsutil (gcloud storage not available)"
fi
if cli_has "gcloud alpha monitoring policies create"; then
  MONITORING_ROUTE="cli"; log "Monitoring route: gcloud alpha monitoring CLI"
else
  MONITORING_ROUTE="rest"; log "Monitoring route: Monitoring REST API (alpha CLI not available)"
fi
if cli_has "gcloud functions deploy"; then
  log "Functions route: gcloud functions deploy"
else
  die "gcloud functions deploy not available in this CLI"
fi

# ---------- APIs: check first, warn-and-continue on enable errors ----------
log "Checking APIs..."
ENABLED_APIS="$(gcloud services list --enabled --project="$PROJECT_ID" --format='value(config.name)' 2>/dev/null || true)"
for api in storage.googleapis.com pubsub.googleapis.com cloudfunctions.googleapis.com \
           cloudbuild.googleapis.com artifactregistry.googleapis.com run.googleapis.com \
           eventarc.googleapis.com logging.googleapis.com monitoring.googleapis.com; do
  if printf '%s\n' "$ENABLED_APIS" | grep -qx "$api"; then
    log "API already enabled: $api"
  else
    log "Enabling API: $api"
    api_out="$(gcloud services enable "$api" --project="$PROJECT_ID" 2>&1)"; api_rc=$?
    if [ "$api_rc" -ne 0 ]; then
      warn "could not enable $api (student accounts often lack permission); continuing - it may already work. gcloud output:"
      printf '%s\n' "$api_out" | tail -n 3 >&2
    fi
  fi
done

# ---------- Task 1: bucket + Storage Object Viewer ----------
log "Task 1: bucket gs://$BUCKET_NAME in $REGION"
bucket_exists() {
  if [ "$STORAGE_ROUTE" = "gcloud storage" ]; then
    gcloud storage buckets describe "gs://$BUCKET_NAME" --project="$PROJECT_ID" >/dev/null 2>&1
  else
    gsutil ls -b "gs://$BUCKET_NAME" >/dev/null 2>&1
  fi
}
if bucket_exists; then
  log "Resume: bucket already exists, skipping creation"
else
  if [ "$STORAGE_ROUTE" = "gcloud storage" ]; then
    create_or_exists "Bucket gs://$BUCKET_NAME" gcloud storage buckets create "gs://$BUCKET_NAME" --project="$PROJECT_ID" --location="$REGION" \
      || die "bucket creation failed (see stderr above)"
  else
    create_or_exists "Bucket gs://$BUCKET_NAME" gsutil mb -p "$PROJECT_ID" -l "$REGION" "gs://$BUCKET_NAME" || die "bucket creation failed (see stderr above)"
  fi
  bucket_exists || die "bucket gs://$BUCKET_NAME still not visible after creation"
fi
# Read back effective location
if [ "$STORAGE_ROUTE" = "gcloud storage" ]; then
  BUCKET_LOC="$(gcloud storage buckets describe "gs://$BUCKET_NAME" --project="$PROJECT_ID" --format='value(location)' 2>/dev/null || true)"
else
  BUCKET_LOC="$(gsutil ls -L -b "gs://$BUCKET_NAME" 2>/dev/null | awk '/Location constraint/ {print $NF}')"
fi
log "Bucket location read back: ${BUCKET_LOC:-unknown}"

log "Task 1: grant Storage Object Viewer to $BUCKET_USER on project $PROJECT_ID"
iam_has_binding() {
  # Verify member AND role (fix3): the user holding some other role must
  # not make the script skip the Storage Object Viewer grant.
  member_has_project_role "user:$BUCKET_USER" "roles/storage.objectViewer"
}
if iam_has_binding; then
  log "Resume: IAM binding for $BUCKET_USER already present (verify role in output below)"
  gcloud projects get-iam-policy "$PROJECT_ID" --format=json 2>/dev/null \
    | grep -A2 -B2 "$BUCKET_USER" || true
else
  grant_with_condition_fallback "Task 1 IAM grant (roles/storage.objectViewer for $BUCKET_USER)" \
    gcloud projects add-iam-policy-binding "$PROJECT_ID" \
    --member="user:$BUCKET_USER" --role="roles/storage.objectViewer" --quiet \
    || die "IAM grant failed (see gcloud stderr above)"
  log "IAM grant applied; read back:"
  gcloud projects get-iam-policy "$PROJECT_ID" --format=json 2>/dev/null \
    | grep -A2 -B2 "$BUCKET_USER" || warn "binding not visible yet (IAM propagation can lag)"
fi

# ---------- Task 2: Pub/Sub topic ----------
log "Task 2: Pub/Sub topic $TOPIC_NAME"
if gcloud pubsub topics describe "$TOPIC_NAME" --project="$PROJECT_ID" >/dev/null 2>&1; then
  log "Resume: topic already exists, skipping creation"
else
  create_or_exists "Topic $TOPIC_NAME" gcloud pubsub topics create "$TOPIC_NAME" --project="$PROJECT_ID" || die "topic creation failed (see stderr above)"
fi
gcloud pubsub topics describe "$TOPIC_NAME" --project="$PROJECT_ID" --format='value(name)' \
  | sed 's/^/Topic read back: /'

# ---------- Task 3: thumbnail Cloud Run Function ----------
log "Task 3: Gen2 function $FUNCTION_NAME (Node.js 22, entry point thumbnail, Cloud Storage trigger on $BUCKET_NAME)"

# IAM the Eventarc GCS trigger needs (idempotent; warn-and-continue)
GCS_SA="service-${PROJECT_NUMBER}@gs-project-accounts.iam.gserviceaccount.com"
EVENTARC_SA="service-${PROJECT_NUMBER}@gcp-sa-eventarc.iam.gserviceaccount.com"
BUILD_SA="${PROJECT_NUMBER}@cloudbuild.gserviceaccount.com"
# fix2 (mirroring GSP315 fix3): create the Eventarc service identity first;
# Google then auto-grants roles/eventarc.serviceAgent to it, and a direct
# setIamPolicy grant of that role can be denied for student accounts.
# Warn-and-continue: the read-back checks below are the real verification.
log "Ensuring the Eventarc service identity exists..."
if identity_out="$(gcloud services identity create --service=eventarc.googleapis.com --project="$PROJECT_ID" 2>&1)"; then
  log "Eventarc service identity: $identity_out"
else
  warn "Eventarc identity create failed; continuing to the grant read-back checks. gcloud stderr:"
  echo "$identity_out" >&2
fi
grant() { # grant MEMBER ROLE
  local member="$1" role="$2" poll
  log "Grant $role to $member"
  # The service-agent role is auto-granted at identity creation; verify by
  # read-back before attempting a direct grant.
  if [ "$role" = "roles/eventarc.serviceAgent" ] && member_has_project_role "$member" "$role"; then
    log "Already granted: $role to $member (verified by policy read-back; skipping add-iam-policy-binding)"
    return 0
  fi
  if grant_with_condition_fallback "Grant $role to $member" \
      gcloud projects add-iam-policy-binding "$PROJECT_ID" --member="$member" --role="$role" --quiet; then
    return 0
  fi
  if [ "$role" = "roles/eventarc.serviceAgent" ]; then
    log "Direct grant of $role was denied; polling policy read-back (identity creation auto-grants it, but propagation can lag)..."
    for poll in 1 2 3 4 5 6 7 8; do
      if member_has_project_role "$member" "$role"; then
        log "Granted $role to $member (confirmed by policy read-back on poll $poll/8)"
        return 0
      fi
      log "Read-back poll $poll/8: $role not visible yet for $member; waiting 15s..."
      sleep 15
    done
  fi
  warn "grant $role to $member failed (see gcloud stderr above; may already exist or propagate later); continuing"
}
grant "serviceAccount:$GCS_SA" "roles/pubsub.publisher"
grant "serviceAccount:$EVENTARC_SA" "roles/eventarc.serviceAgent"
grant "serviceAccount:$BUILD_SA" "roles/artifactregistry.writer"

iam_policy_has() { # iam_policy_has MEMBER_SUBSTRING
  gcloud projects get-iam-policy "$PROJECT_ID" --format=json 2>/dev/null | grep -q "$1"
}
check_gcs_publisher() { iam_policy_has "gs-project-accounts"; }
poll_until 180 15 "IAM propagation (GCS service agent publisher)" check_gcs_publisher \
  || warn "IAM binding not visible yet; deploy retries below will absorb propagation lag"

function_state() {
  gcloud functions describe "$FUNCTION_NAME" --gen2 --region="$REGION" --project="$PROJECT_ID" \
    --format='value(state)' 2>/dev/null || true
}
function_active() {
  local s; s="$(function_state)"
  classify_function_state "$s"
}
# Poll for ACTIVE with elapsed progress; exit 1 immediately on a terminal
# failure state instead of burning the full timeout (fix3).
poll_function_active() { # timeout_s interval_s
  local timeout_s="$1" interval_s="$2" start=$SECONDS elapsed=0 s rc
  while :; do
    s="$(function_state)"
    classify_function_state "$s"; rc=$?
    elapsed=$((SECONDS - start))
    log "Function state: '${s:-<none>}' (normalised: $(normalize_state "$s")) elapsed ${elapsed}s / ${timeout_s}s"
    if [ "$rc" -eq 0 ]; then log "Function ACTIVE state: OK (after ${elapsed}s)"; return 0; fi
    if [ "$rc" -eq 2 ]; then warn "Function reached terminal failure state '${s}'; stopping the poll early."; return 1; fi
    if [ "$elapsed" -ge "$timeout_s" ]; then warn "Function ACTIVE state: not ready after ${elapsed}s (timeout ${timeout_s}s)"; return 1; fi
    sleep "$interval_s"
  done
}
trigger_ok() {
  gcloud functions describe "$FUNCTION_NAME" --gen2 --region="$REGION" --project="$PROJECT_ID" \
    --format=json 2>/dev/null | grep -q "$BUCKET_NAME"
}

WORKDIR="$(mktemp -d)"
log "Function source dir: $WORKDIR"
cd "$WORKDIR" || die "cannot cd to $WORKDIR"

# index.js: same behaviour and naming as the lab text (skip *_thumbnail, jpg/png
# only, publish new filename to the topic, set content type). Uses sharp instead
# of the lab text's imagemagick-stream, which is unreliable on the Node.js 22
# Gen2 buildpack; checker-visible output (travel.64x64_thumbnail.jpg + Pub/Sub
# message) is identical. Topic name is embedded literally, as the lab instructs.
cat > index.js <<'EOF_JS'
"use strict";
const { Storage } = require("@google-cloud/storage");
const { PubSub } = require("@google-cloud/pubsub");
const sharp = require("sharp");

const gcs = new Storage();
const pubsub = new PubSub();

exports.thumbnail = async (event, context) => {
  const fileName = event.name;
  const bucketName = event.bucket;
  const size = "64x64";
  const bucket = gcs.bucket(bucketName);
  const topicName = "REPLACE_WITH_YOUR_TOPIC ID";

  if (fileName.search("64x64_thumbnail") !== -1) {
    console.log(`gs://${bucketName}/${fileName} already has a thumbnail`);
    return;
  }
  const filenameSplit = fileName.split(".");
  const filenameExt = filenameSplit[filenameSplit.length - 1];
  const filenameWithoutExt = fileName.substring(0, fileName.length - filenameExt.length);
  if (filenameExt.toLowerCase() !== "png" && filenameExt.toLowerCase() !== "jpg") {
    console.log(`gs://${bucketName}/${fileName} is not an image I can handle`);
    return;
  }
  console.log(`Processing Original: gs://${bucketName}/${fileName}`);
  const newFilename = filenameWithoutExt + size + "_thumbnail." + filenameExt;
  const [contents] = await bucket.file(fileName).download();
  const thumbnail = await sharp(contents).resize(64, 64).toBuffer();
  await bucket.file(newFilename).save(thumbnail, {
    contentType: "image/" + filenameExt.toLowerCase(),
  });
  console.log(`Success: ${fileName} -> ${newFilename}`);
  const messageId = await pubsub
    .topic(topicName)
    .publishMessage({ data: Buffer.from(newFilename) });
  console.log(`Message ${messageId} published.`);
};
EOF_JS
sed -i "s/REPLACE_WITH_YOUR_TOPIC ID/$TOPIC_NAME/" index.js
grep -q "topicName = \"$TOPIC_NAME\"" index.js || die "topic substitution into index.js failed"
log "index.js topic line: $(grep 'topicName =' index.js)"

cat > package.json <<'EOF_PKG'
{
  "name": "thumbnails",
  "version": "1.0.0",
  "description": "Create Thumbnail of uploaded image",
  "scripts": {
    "start": "node index.js"
  },
  "dependencies": {
    "@google-cloud/pubsub": "^4.0.0",
    "@google-cloud/storage": "^7.0.0",
    "sharp": "^0.33.0"
  },
  "devDependencies": {},
  "engines": {
    "node": "22"
  }
}
EOF_PKG

# Detect the deploy trigger-flag spelling from --help (fix3): the lab-text
# route is --trigger-resource/--trigger-event; newer Gen2 CLIs spell the
# storage trigger --trigger-bucket. The detected route is printed.
TRIGGER_ROUTE="resource"
if flag_present --trigger-resource gcloud functions deploy; then
  TRIGGER_ROUTE="resource"; log "Deploy trigger flags (from --help): --trigger-resource/--trigger-event"
elif flag_present --trigger-bucket gcloud functions deploy; then
  TRIGGER_ROUTE="bucket"; log "Deploy trigger flags (from --help): --trigger-bucket"
else
  warn "gcloud functions deploy --help shows neither --trigger-resource nor --trigger-bucket; trying the lab-text route and relying on the unrecognized-arguments flip."
fi
deploy_function() {
  local out rc
  if [ "$TRIGGER_ROUTE" = "bucket" ]; then
    out="$(gcloud functions deploy "$FUNCTION_NAME" \
      --gen2 --runtime=nodejs22 \
      --trigger-bucket="$BUCKET_NAME" \
      --trigger-location="$REGION" \
      --entry-point=thumbnail \
      --region="$REGION" --project="$PROJECT_ID" --source=. --quiet 2>&1)"; rc=$?
  else
    out="$(gcloud functions deploy "$FUNCTION_NAME" \
      --gen2 --runtime=nodejs22 \
      --trigger-resource="$BUCKET_NAME" \
      --trigger-event=google.storage.object.finalize \
      --entry-point=thumbnail \
      --region="$REGION" --project="$PROJECT_ID" --source=. --quiet 2>&1)"; rc=$?
  fi
  [[ -n "$out" ]] && printf '%s\n' "$out" >&2
  if [ "$rc" -ne 0 ] && [ "${DEPLOY_FLIPPED:-0}" = "0" ] && printf '%s' "$out" | grep -qiE 'unrecognized arguments|no such option|unknown flag'; then
    warn "Deploy flag rejected by this gcloud (see stderr above). Flipping the trigger-flag spelling and retrying once immediately..."
    DEPLOY_FLIPPED=1
    if [ "$TRIGGER_ROUTE" = "resource" ]; then TRIGGER_ROUTE="bucket"; else TRIGGER_ROUTE="resource"; fi
    deploy_function
    return $?
  fi
  return "$rc"
}

if function_active && trigger_ok; then
  log "Resume: function already ACTIVE with bucket trigger, skipping deploy"
else
  DEPLOY_OK=0
  for attempt in 1 2 3 4 5; do
    log "Deploy attempt $attempt/5..."
    if deploy_function; then
      if poll_function_active 600 20; then
        DEPLOY_OK=1; break
      fi
    fi
    warn "deploy attempt $attempt did not reach ACTIVE; state now: $(function_state)"
    [ "$attempt" -lt 5 ] && sleep $((attempt * 20))
  done
  if [ "$DEPLOY_OK" -ne 1 ]; then
    echo "--- diagnostics: function describe ---"
    gcloud functions describe "$FUNCTION_NAME" --gen2 --region="$REGION" --project="$PROJECT_ID" 2>&1 | head -n 60
    echo "--- diagnostics: function logs (last 20) ---"
    gcloud functions logs read "$FUNCTION_NAME" --gen2 --region="$REGION" --project="$PROJECT_ID" --limit=20 2>&1 | tail -n 25
    echo "--- diagnostics: eventarc triggers ---"
    gcloud eventarc triggers list --location="$REGION" --project="$PROJECT_ID" 2>&1 | head -n 30
    die "function did not become ACTIVE after 5 attempts; see diagnostics above"
  fi
fi
log "Function state read back: $(function_state)"
if trigger_ok; then
  log "Trigger read back: bucket $BUCKET_NAME present in function description"
else
  warn "bucket trigger not visible in function description; check the Triggers tab in Console (see guide: recreate trigger, then re-upload)"
fi

# Test upload + thumbnail poll (bounded, with retry uploads and diagnostics)
thumbnail_exists() {
  if [ "$STORAGE_ROUTE" = "gcloud storage" ]; then
    gcloud storage ls "gs://$BUCKET_NAME/" --project="$PROJECT_ID" 2>/dev/null | grep -q "64x64_thumbnail"
  else
    gsutil ls "gs://$BUCKET_NAME/" 2>/dev/null | grep -q "64x64_thumbnail"
  fi
}
upload_test_image() {
  if [ ! -f travel.jpg ]; then
    curl -fsSL -o travel.jpg "https://storage.googleapis.com/cloud-training/arc101/travel.jpg" \
      || wget -q -O travel.jpg "https://storage.googleapis.com/cloud-training/arc101/travel.jpg" \
      || die "could not download travel.jpg test image"
  fi
  if [ "$STORAGE_ROUTE" = "gcloud storage" ]; then
    gcloud storage cp travel.jpg "gs://$BUCKET_NAME/travel.jpg" --project="$PROJECT_ID" >/dev/null
  else
    gsutil cp travel.jpg "gs://$BUCKET_NAME/travel.jpg" >/dev/null
  fi
  log "Uploaded travel.jpg to gs://$BUCKET_NAME/"
}
if thumbnail_exists; then
  log "Resume: thumbnail object already in bucket, skipping test upload"
else
  upload_test_image
  if ! poll_until 120 10 "Thumbnail object (64x64_thumbnail) in bucket" thumbnail_exists; then
    warn "no thumbnail yet; re-uploading to retrigger the function"
    upload_test_image
    if ! poll_until 120 10 "Thumbnail object after re-upload" thumbnail_exists; then
      echo "--- diagnostics: bucket listing ---"
      if [ "$STORAGE_ROUTE" = "gcloud storage" ]; then
        gcloud storage ls "gs://$BUCKET_NAME/" --project="$PROJECT_ID" 2>&1 | head -n 20
      else
        gsutil ls "gs://$BUCKET_NAME/" 2>&1 | head -n 20
      fi
      echo "--- diagnostics: function logs (last 20) ---"
      gcloud functions logs read "$FUNCTION_NAME" --gen2 --region="$REGION" --project="$PROJECT_ID" --limit=20 2>&1 | tail -n 25
      echo "--- diagnostics: eventarc triggers ---"
      gcloud eventarc triggers list --location="$REGION" --project="$PROJECT_ID" 2>&1 | head -n 30
      warn "thumbnail not confirmed. If the Triggers tab in Console shows no Cloud Storage trigger, recreate it (Console > Cloud Run Functions > $FUNCTION_NAME > Triggers > Add trigger > Cloud Storage > $BUCKET_NAME > Finalize), then re-run this script - it will resume at the test upload."
    fi
  fi
fi
if thumbnail_exists; then
  log "Thumbnail confirmed in bucket:"
  if [ "$STORAGE_ROUTE" = "gcloud storage" ]; then
    gcloud storage ls "gs://$BUCKET_NAME/" --project="$PROJECT_ID" 2>/dev/null | grep "64x64_thumbnail"
  else
    gsutil ls "gs://$BUCKET_NAME/" 2>/dev/null | grep "64x64_thumbnail"
  fi
fi

# ---------- Task 4: alerting policy ----------
log "Task 4: alerting policy 'Active Cloud Run Function Instances' (metric > 0, notify $PERSONAL_EMAIL)"
POLICY_NAME="Active Cloud Run Function Instances"
METRIC_FILTER='resource.type = \"cloud_function\" AND metric.type = \"cloudfunctions.googleapis.com/function/active_instances\"'

rest_token() { gcloud auth print-access-token 2>/dev/null; }

channel_name_existing() {
  if [ "$MONITORING_ROUTE" = "cli" ]; then
    gcloud alpha monitoring channels list --project="$PROJECT_ID" --format=json 2>/dev/null \
      | grep -B5 -A5 "$PERSONAL_EMAIL" | grep -o '"name": "[^"]*"' | head -n 1 | cut -d'"' -f4
  else
    curl -s -H "Authorization: Bearer $(rest_token)" \
      "https://monitoring.googleapis.com/v3/projects/$PROJECT_ID/notificationChannels" 2>/dev/null \
      | grep -B5 -A5 "$PERSONAL_EMAIL" | grep -o '"name": "[^"]*"' | head -n 1 | cut -d'"' -f4
  fi
}
CHANNEL_NAME="$(channel_name_existing || true)"
if [ -n "$CHANNEL_NAME" ]; then
  log "Resume: email notification channel already exists: $CHANNEL_NAME"
else
  if [ "$MONITORING_ROUTE" = "cli" ]; then
    chan_out="$(gcloud alpha monitoring channels create --project="$PROJECT_ID" \
      --display-name="ARC101 personal email" --type=email \
      --channel-labels="email_address=$PERSONAL_EMAIL" --format='value(name)' 2>&1)"; chan_rc=$?
    if [ "$chan_rc" -eq 0 ]; then
      CHANNEL_NAME="$(printf '%s' "$chan_out" | tail -n 1)"
    else
      echo "$chan_out" >&2
      if printf '%s' "$chan_out" | grep -qiE 'ALREADY_EXISTS|already exists'; then
        log "Notification channel: ALREADY_EXISTS -- treating as resume success, re-reading its name."
        CHANNEL_NAME="$(channel_name_existing || true)"
      elif printf '%s' "$chan_out" | grep -qiE 'unrecognized arguments|no such option|unknown flag'; then
        warn "Monitoring CLI flag rejected (see stderr above). Switching to the Monitoring REST route immediately..."
        MONITORING_ROUTE="rest"
        CHANNEL_NAME="$(curl -s -X POST -H "Authorization: Bearer $(rest_token)" -H 'Content-Type: application/json' \
          -d "{\"type\":\"email\",\"displayName\":\"ARC101 personal email\",\"labels\":{\"email_address\":\"$PERSONAL_EMAIL\"}}" \
          "https://monitoring.googleapis.com/v3/projects/$PROJECT_ID/notificationChannels" 2>/dev/null \
          | grep -o '"name": "[^"]*"' | head -n 1 | cut -d'"' -f4)"
      fi
    fi
  else
    CHANNEL_NAME="$(curl -s -X POST -H "Authorization: Bearer $(rest_token)" -H 'Content-Type: application/json' \
      -d "{\"type\":\"email\",\"displayName\":\"ARC101 personal email\",\"labels\":{\"email_address\":\"$PERSONAL_EMAIL\"}}" \
      "https://monitoring.googleapis.com/v3/projects/$PROJECT_ID/notificationChannels" 2>/dev/null \
      | grep -o '"name": "[^"]*"' | head -n 1 | cut -d'"' -f4)"
  fi
  if [ -n "$CHANNEL_NAME" ]; then
    log "Notification channel created: $CHANNEL_NAME"
  else
    warn "notification channel creation failed; policy will be created without a channel (add the email channel in Console > Monitoring > Alerting > Edit notification channels if the checker requires it)"
  fi
fi

policy_exists() {
  if [ "$MONITORING_ROUTE" = "cli" ]; then
    local names
    names="$(gcloud alpha monitoring policies list --project="$PROJECT_ID" --format='value(displayName)' 2>/dev/null || true)"
    if printf '%s\n' "$names" | grep -qxF "$POLICY_NAME"; then return 0; fi
    log "Existing alert policies (displayName): ${names:-<none listed>}"
    return 1
  else
    local body
    body="$(curl -s -H "Authorization: Bearer $(rest_token)" \
      "https://monitoring.googleapis.com/v3/projects/$PROJECT_ID/alertPolicies" 2>/dev/null || true)"
    # Match both JSON spacings ("displayName": "X" and "displayName":"X").
    if printf '%s' "$body" | grep -qE "\"displayName\": ?\"$POLICY_NAME\""; then return 0; fi
    log "Existing alert policies (displayName values): $(printf '%s' "$body" | grep -oE '"displayName": ?"[^"]*"' | head -n 10)"
    return 1
  fi
}

if policy_exists; then
  log "Resume: alerting policy already exists, skipping creation"
else
  if [ -n "$CHANNEL_NAME" ]; then
    CHANNELS_JSON="\"$CHANNEL_NAME\""
  else
    CHANNELS_JSON=""
  fi
  cat > alert-policy.json <<EOF_POL
{
  "displayName": "$POLICY_NAME",
  "combiner": "OR",
  "enabled": true,
  "conditions": [
    {
      "displayName": "Cloud Function - Active instances",
      "conditionThreshold": {
        "filter": "$METRIC_FILTER",
        "aggregations": [
          { "alignmentPeriod": "60s", "perSeriesAligner": "ALIGN_MEAN", "crossSeriesReducer": "REDUCE_NONE" }
        ],
        "comparison": "COMPARISON_GT",
        "thresholdValue": 0,
        "duration": "0s",
        "trigger": { "count": 1 }
      }
    }
  ],
  "notificationChannels": [$CHANNELS_JSON],
  "alertStrategy": { "autoClose": "604800s" }
}
EOF_POL
  if [ "$MONITORING_ROUTE" = "cli" ]; then
    if create_or_exists "Alert policy $POLICY_NAME" gcloud alpha monitoring policies create --project="$PROJECT_ID" \
      --policy-from-file=alert-policy.json; then
      :
    elif policy_exists; then
      log "Alert policy present after CLI attempt -- continuing."
    else
      warn "CLI policy create failed (see stderr above). Trying the Monitoring REST route..."
      curl -s -X POST -H "Authorization: Bearer $(rest_token)" -H 'Content-Type: application/json' \
        -d @alert-policy.json \
        "https://monitoring.googleapis.com/v3/projects/$PROJECT_ID/alertPolicies" \
        | head -c 500; echo
      policy_exists || die "alert policy creation failed (CLI and REST routes)"
    fi
  else
    curl -s -X POST -H "Authorization: Bearer $(rest_token)" -H 'Content-Type: application/json' \
      -d @alert-policy.json \
      "https://monitoring.googleapis.com/v3/projects/$PROJECT_ID/alertPolicies" \
      | head -c 500; echo
    policy_exists || die "alert policy creation failed (REST route)"
  fi
fi
log "Alert policy read back:"
if [ "$MONITORING_ROUTE" = "cli" ]; then
  gcloud alpha monitoring policies list --project="$PROJECT_ID" \
    --format='table(displayName,enabled,conditions[0].conditionThreshold.filter,conditions[0].conditionThreshold.thresholdValue)' 2>/dev/null | head -n 10
else
  curl -s -H "Authorization: Bearer $(rest_token)" \
    "https://monitoring.googleapis.com/v3/projects/$PROJECT_ID/alertPolicies" 2>/dev/null \
    | grep -E 'displayName|thresholdValue|metric.type' | head -n 10
fi

# Metric propagation poll: the policy exists immediately, but the active-instances
# metric can lag several minutes behind the first function execution. Bounded poll
# with elapsed progress; warn (do not fail) if data has not landed yet.
metric_has_data() {
  local end start
  end="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  start="$(date -u -d '-30 minutes' +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u +%Y-%m-%dT%H:%M:%SZ)"
  curl -s -G -H "Authorization: Bearer $(rest_token)" \
    --data-urlencode "filter=metric.type=\"cloudfunctions.googleapis.com/function/active_instances\"" \
    --data-urlencode "interval.startTime=$start" \
    --data-urlencode "interval.endTime=$end" \
    "https://monitoring.googleapis.com/v3/projects/$PROJECT_ID/timeSeries" 2>/dev/null \
    | grep -q '"timeSeries"'
}
log "Polling for active-instances metric data (propagation can take a few minutes)..."
if poll_until 300 15 "Active-instances metric data visible" metric_has_data; then
  log "Metric data is flowing; Task 4 check should pass now."
else
  warn "metric data not visible yet. The policy is created; Cloud Monitoring metric ingestion can lag several minutes after the first execution. Wait a few minutes, then click Check my progress for Task 4. If it still fails after ~10 minutes, re-upload travel.jpg to generate a fresh execution and check again."
fi

echo
echo "=== ARC101 done (marker $MARKER) ==="
echo "Now click Check my progress for Tasks 1-4 in the lab panel."
echo "Task 4 note: if its check fails immediately, wait for metric propagation (see warning above) and re-check."
