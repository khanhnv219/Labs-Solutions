#!/bin/bash
# GSP315 - Set Up an App Dev Environment on Google Cloud: Challenge Lab
# Marker: fix3-2026-12-14
# Matched to the current lab manual (Manual Last Updated November 20, 2026):
#   Task 1: Regional bucket | Task 2: Pub/Sub topic
#   Task 3: Cloud Run Function (Gen2, Node.js 22, Cloud Storage trigger, sharp)
#   Task 4: Remove the previous cloud engineer (Username 2)
# Run straight through; reruns are resume-safe. The only pause is a
# confirmation before deleting a same-named bucket that sits in the
# wrong location (a destructive step no earlier check can survive).

set -euo pipefail
trap 'echo "ERROR: step failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

step() { echo ""; echo "==> $*"; }
warn() { echo "WARNING: $*" >&2; }
die()  { echo "ERROR: $*" >&2; exit 1; }

echo "GSP315 solution script - fix3-2026-12-14"

# ---------------------------------------------------------------------------
# Inputs. Project ID and region are auto-detected; only the values that are
# randomised per lab instance (bucket, topic, function, Username 2) are
# prompted, because the script cannot detect them. Copy each one exactly
# from your lab panel.
# ---------------------------------------------------------------------------
step "Detecting project and region"

PROJECT_ID="$(gcloud config get-value project 2>/dev/null || true)"
if [[ -z "$PROJECT_ID" || "$PROJECT_ID" == "(unset)" ]]; then
  PROJECT_ID="${DEVSHELL_PROJECT_ID:-}"
fi
if [[ -z "$PROJECT_ID" ]]; then
  read -r -p "Project ID auto-detection failed. Enter the Project ID from your lab panel: " PROJECT_ID
fi
[[ -n "$PROJECT_ID" ]] || die "No Project ID available."
echo "Project ID: $PROJECT_ID"
gcloud config set project "$PROJECT_ID" >/dev/null 2>&1 || true

REGION="$(gcloud config get-value compute/region 2>/dev/null || true)"
if [[ -z "$REGION" || "$REGION" == "(unset)" ]]; then
  ZONE="$(gcloud config get-value compute/zone 2>/dev/null || true)"
  if [[ -z "$ZONE" || "$ZONE" == "(unset)" ]]; then
    ZONE="$(gcloud compute project-info describe --project "$PROJECT_ID" \
      --format='value(commonInstanceMetadata.items[google-compute-default-zone])' 2>/dev/null || true)"
  fi
  if [[ -n "$ZONE" && "$ZONE" != "(unset)" ]]; then
    REGION="${ZONE%-*}"
  fi
fi
if [[ -z "$REGION" || "$REGION" == "(unset)" ]]; then
  read -r -p "Region auto-detection failed. Enter the Region from your lab panel (e.g. europe-west4): " REGION
fi
[[ "$REGION" =~ ^[a-z]+-[a-z]+[0-9]+$ ]] || die "Region '$REGION' does not look like a Google Cloud region."
echo "Region: $REGION"
gcloud config set compute/region "$REGION" >/dev/null 2>&1 || true

# prompt_value <var-name> <label> <regex> <hint>
# Uses an already-exported value when present (handy on reruns), otherwise
# prompts with read -p until the value matches the expected shape.
prompt_value() {
  local var_name="$1" label="$2" regex="$3" hint="$4" value=""
  value="${!var_name:-}"
  if [[ -n "$value" ]]; then
    echo "$label: using exported value '$value'"
  fi
  while [[ ! "$value" =~ $regex ]]; do
    if [[ -n "$value" ]]; then
      warn "'$value' does not look right. $hint"
    fi
    read -r -p "$label - copy it exactly from your lab panel: " value
  done
  printf -v "$var_name" '%s' "$value"
  export "$var_name"
}

step "Lab-instance values (copy each one from your lab panel)"

# Accept a pasted gs:// prefix or trailing slash for the bucket name.
if [[ -n "${BUCKET_NAME:-}" ]]; then
  BUCKET_NAME="${BUCKET_NAME#gs://}"; BUCKET_NAME="${BUCKET_NAME%/}"
fi
prompt_value BUCKET_NAME "Task 1 bucket name" \
  '^[a-z0-9][a-z0-9._-]{1,61}[a-z0-9]$' \
  "Bucket names are lowercase letters, digits, dashes, underscores and dots."
BUCKET_NAME="${BUCKET_NAME#gs://}"; BUCKET_NAME="${BUCKET_NAME%/}"

prompt_value TOPIC_NAME "Task 2 Pub/Sub topic name" \
  '^[A-Za-z][A-Za-z0-9._~%+-]{2,254}$' \
  "Topic names start with a letter (e.g. topic-memories-433)."

prompt_value FUNCTION_NAME "Task 3 Cloud Run Function name" \
  '^[a-z]([-a-z0-9]{0,61}[a-z0-9])?$' \
  "Function names are lowercase letters, digits and dashes."

# Accept a pasted user: prefix for Username 2.
if [[ -n "${USERNAME_2:-}" ]]; then
  USERNAME_2="${USERNAME_2#user:}"
fi
prompt_value USERNAME_2 "Task 4 Username 2 (previous cloud engineer)" \
  '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' \
  "Username 2 is an email address (e.g. student-00-xxxxxxxxxxxx@qwiklabs.net)."
USERNAME_2="${USERNAME_2#user:}"

echo ""
echo "Project:  $PROJECT_ID"
echo "Region:   $REGION"
echo "Bucket:   gs://$BUCKET_NAME"
echo "Topic:    $TOPIC_NAME"
echo "Function: $FUNCTION_NAME"
echo "Remove:   $USERNAME_2"

# ---------------------------------------------------------------------------
# CLI route checks: confirm each subcommand exists in the installed gcloud
# before relying on it, fall back where it does not, and print the route.
# ---------------------------------------------------------------------------
step "Checking CLI routes"

if gcloud storage buckets create --help >/dev/null 2>&1; then
  STORAGE_ROUTE="gcloud-storage"
elif command -v gsutil >/dev/null 2>&1; then
  STORAGE_ROUTE="gsutil"
else
  STORAGE_ROUTE="rest"
fi
echo "Storage route: $STORAGE_ROUTE"

if gcloud pubsub topics create --help >/dev/null 2>&1; then
  PUBSUB_ROUTE="gcloud-pubsub"
else
  PUBSUB_ROUTE="rest"
fi
echo "Pub/Sub route: $PUBSUB_ROUTE"

FUNCTIONS_HELP="$(gcloud functions deploy --help 2>&1 || true)"
if grep -q 'trigger-event-filters' <<<"$FUNCTIONS_HELP"; then
  FUNCTIONS_ROUTE="eventarc-filters"
elif grep -q 'trigger-resource' <<<"$FUNCTIONS_HELP"; then
  FUNCTIONS_ROUTE="legacy-trigger"
else
  FUNCTIONS_ROUTE="rest"
fi
echo "Functions deploy route: $FUNCTIONS_ROUTE"

access_token() { gcloud auth print-access-token 2>/dev/null; }

# ---------------------------------------------------------------------------
# APIs: check first, enable only what is missing. Student accounts often
# cannot enable APIs, so an enable failure is a warning, not a stop.
# ---------------------------------------------------------------------------
step "Checking required APIs"

REQUIRED_APIS=(
  artifactregistry.googleapis.com
  cloudbuild.googleapis.com
  cloudfunctions.googleapis.com
  eventarc.googleapis.com
  run.googleapis.com
  pubsub.googleapis.com
  storage.googleapis.com
  logging.googleapis.com
)
ENABLED_APIS="$(gcloud services list --enabled --project "$PROJECT_ID" \
  --format='value(config.name)' 2>/dev/null || true)"
for api in "${REQUIRED_APIS[@]}"; do
  if grep -qx "$api" <<<"$ENABLED_APIS"; then
    echo "API already enabled: $api"
  else
    echo "Enabling API: $api"
    if ! gcloud services enable "$api" --project "$PROJECT_ID" --quiet; then
      warn "Could not enable $api (student accounts often lack permission). Continuing; later steps will surface a real failure if the API is unusable."
    fi
  fi
done

# ---------------------------------------------------------------------------
# IAM grants the lab asks for (Eventarc Service Agent, Eventarc Event
# Receiver, Service Account Token Creator, Pub/Sub Publisher), each on
# its correct service account. add-iam-policy-binding is idempotent, so
# reruns are safe. Bounded retries cover permission propagation.
# ---------------------------------------------------------------------------
step "Granting IAM roles to service accounts"

PROJECT_NUMBER="$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)')"
[[ -n "$PROJECT_NUMBER" ]] || die "Could not read the project number."
COMPUTE_SA="${PROJECT_NUMBER}-compute@developer.gserviceaccount.com"
EVENTARC_SA="service-${PROJECT_NUMBER}@gcp-sa-eventarc.iam.gserviceaccount.com"
PUBSUB_SA="service-${PROJECT_NUMBER}@gcp-sa-pubsub.iam.gserviceaccount.com"
GCS_SA="$(gsutil kms serviceaccount -p "$PROJECT_ID" 2>/dev/null || true)"
if [[ -z "$GCS_SA" ]]; then
  GCS_SA="service-${PROJECT_NUMBER}@gs-project-accounts.iam.gserviceaccount.com"
fi
echo "Compute (runtime) SA: $COMPUTE_SA"
echo "Eventarc SA:          $EVENTARC_SA"
echo "Pub/Sub SA:           $PUBSUB_SA"
echo "Cloud Storage SA:     $GCS_SA"

# fix3 (live failure 2026-12-14): a direct setIamPolicy grant of
# roles/eventarc.serviceAgent can be denied for student accounts even when
# other project grants succeed. The documented route is to create the
# Eventarc service identity first; Google then auto-grants the
# service-agent role to it. Warn-and-continue: the read-back below is the
# real verification.
echo "Ensuring the Eventarc service identity exists..."
if identity_out="$(gcloud services identity create --service=eventarc.googleapis.com --project "$PROJECT_ID" 2>&1)"; then
  echo "$identity_out"
else
  warn "Eventarc identity create failed; continuing to the grant read-back checks: $identity_out"
fi

# Read back the members holding a project role (flattened, one per line).
project_role_members() {
  gcloud projects get-iam-policy "$PROJECT_ID" \
    --flatten='bindings[].members' \
    --filter="bindings.role=$1" \
    --format='value(bindings.members)' 2>/dev/null || true
}

member_has_project_role() {
  local member="$1" role="$2" members
  members="$(project_role_members "$role")"
  grep -qx "serviceAccount:$member" <<<"$members"
}

grant_project_role() {
  local member="$1" role="$2" attempt grant_err=""
  # The Eventarc service-agent role is auto-granted when the identity is
  # created, so verify by read-back before attempting a direct grant.
  if [[ "$role" == "roles/eventarc.serviceAgent" ]]; then
    if member_has_project_role "$member" "$role"; then
      echo "Already granted: $role to $member (verified by policy read-back; skipping add-iam-policy-binding)."
      return 0
    fi
  fi
  for attempt in 1 2 3; do
    # --condition=None is required in non-interactive mode when the project
    # policy already contains conditional bindings (seen live 2026-12-14).
    if grant_err="$(gcloud projects add-iam-policy-binding "$PROJECT_ID" \
        --member="serviceAccount:$member" --role="$role" \
        --condition=None --quiet 2>&1 >/dev/null)"; then
      echo "Granted $role to $member"
      return 0
    fi
    echo "Grant attempt $attempt for $role to $member failed:"
    echo "$grant_err" >&2
    echo "Waiting for propagation before retrying..."
    sleep 15
  done
  if [[ "$role" == "roles/eventarc.serviceAgent" ]]; then
    echo "Direct grant of $role was denied; polling policy read-back (identity creation auto-grants it, but propagation can lag)..."
    for poll in $(seq 1 8); do
      if member_has_project_role "$member" "$role"; then
        echo "Granted $role to $member (confirmed by policy read-back on poll $poll/8)."
        return 0
      fi
      echo "Read-back poll $poll/8: $role not visible yet for $member; waiting 15s..."
      sleep 15
    done
  fi
  warn "Could not grant $role to $member after 3 attempts (last error above). Continuing; the deploy step retries and will report a real failure."
  return 0
}

# Resource-level grants (bucket/topic/run): try --condition=None first; if
# the installed gcloud rejects that flag, retry without it. Prints which
# route succeeded; returns non-zero (with the real stderr shown) on failure.
grant_with_condition_fallback() {
  local label="$1"; shift
  local grant_err=""
  if grant_err="$("$@" --condition=None 2>&1 >/dev/null)"; then
    echo "$label: granted (--condition=None route)."
    return 0
  fi
  if grep -qiE 'unrecognized arguments|no such option|unknown flag|invalid choice.*--condition|--condition.*(not|invalid)' <<<"$grant_err"; then
    echo "$label: installed gcloud rejects --condition; retrying without the flag..."
    if grant_err="$("$@" 2>&1 >/dev/null)"; then
      echo "$label: granted (fallback route without --condition)."
      return 0
    fi
  fi
  echo "$grant_err" >&2
  return 1
}

grant_project_role "$COMPUTE_SA"  "roles/eventarc.eventReceiver"
grant_project_role "$EVENTARC_SA" "roles/eventarc.serviceAgent"
grant_project_role "$GCS_SA"      "roles/pubsub.publisher"
grant_project_role "$PUBSUB_SA"   "roles/iam.serviceAccountTokenCreator"

# Read the grants back so the effective policy is confirmed in-session.
echo "Event Receiver bindings now on the project:"
gcloud projects get-iam-policy "$PROJECT_ID" \
  --flatten='bindings[].members' \
  --filter='bindings.role=roles/eventarc.eventReceiver' \
  --format='value(bindings.members)' 2>/dev/null || warn "Could not read back the IAM policy."

# ---------------------------------------------------------------------------
# Task 1: Regional bucket. List what exists first; create under the exact
# lab name; verify the location read-back.
# ---------------------------------------------------------------------------
step "Task 1: bucket gs://$BUCKET_NAME in $REGION"

bucket_exists() {
  case "$STORAGE_ROUTE" in
    gcloud-storage) gcloud storage buckets describe "gs://$BUCKET_NAME" >/dev/null 2>&1 ;;
    gsutil)         gsutil ls -b "gs://$BUCKET_NAME" >/dev/null 2>&1 ;;
    rest)           curl -sf -o /dev/null -H "Authorization: Bearer $(access_token)" \
                      "https://storage.googleapis.com/storage/v1/b/$BUCKET_NAME" ;;
  esac
}

bucket_location() {
  case "$STORAGE_ROUTE" in
    gcloud-storage) gcloud storage buckets describe "gs://$BUCKET_NAME" \
                      --format='value(location)' 2>/dev/null || true ;;
    gsutil)         gsutil ls -L -b "gs://$BUCKET_NAME" 2>/dev/null \
                      | awk -F': ' '/Location constraint/{print $2}' ;;
    rest)           curl -s -H "Authorization: Bearer $(access_token)" \
                      "https://storage.googleapis.com/storage/v1/b/$BUCKET_NAME?fields=location" \
                      | python3 -c 'import sys,json; print(json.load(sys.stdin).get("location",""))' 2>/dev/null || true ;;
  esac
}

create_bucket() {
  case "$STORAGE_ROUTE" in
    gcloud-storage) gcloud storage buckets create "gs://$BUCKET_NAME" \
                      --project "$PROJECT_ID" --location "$REGION" ;;
    gsutil)         gsutil mb -p "$PROJECT_ID" -l "$REGION" "gs://$BUCKET_NAME" ;;
    rest)           curl -sf -X POST -H "Authorization: Bearer $(access_token)" \
                      -H "Content-Type: application/json" \
                      -d "{\"name\":\"$BUCKET_NAME\",\"location\":\"$REGION\"}" \
                      "https://storage.googleapis.com/storage/v1/b?project=$PROJECT_ID" >/dev/null ;;
  esac
}

echo "Existing buckets:"
case "$STORAGE_ROUTE" in
  gcloud-storage) gcloud storage buckets list --project "$PROJECT_ID" \
                    --format='value(name,location)' 2>/dev/null || true ;;
  gsutil)         gsutil ls -p "$PROJECT_ID" 2>/dev/null || true ;;
  rest)           echo "(REST route: skipping bucket list)" ;;
esac

if bucket_exists; then
  EXISTING_LOCATION="$(bucket_location)"
  echo "Bucket already exists (location: ${EXISTING_LOCATION:-unknown})."
  if [[ "$(tr '[:upper:]' '[:lower:]' <<<"${EXISTING_LOCATION:-}")" != "$REGION" ]]; then
    warn "Bucket location '${EXISTING_LOCATION:-unknown}' does not match the lab region '$REGION'. The Task 1 check needs a Regional bucket in $REGION."
    read -r -p "Type DELETE to remove this bucket and recreate it in $REGION, or press Enter to stop and fix it in the Console: " CONFIRM_DELETE
    if [[ "$CONFIRM_DELETE" == "DELETE" ]]; then
      case "$STORAGE_ROUTE" in
        gcloud-storage) gcloud storage rm -r "gs://$BUCKET_NAME" ;;
        gsutil)         gsutil rm -r "gs://$BUCKET_NAME" ;;
        rest)           die "REST route cannot delete a bucket safely here. Delete gs://$BUCKET_NAME in the Console, then rerun this script." ;;
      esac
      create_bucket
    else
      die "Stopping before any destructive step. Delete or rename gs://$BUCKET_NAME in the Console, then rerun this script (reruns resume safely)."
    fi
  else
    echo "Resuming: bucket already in $REGION, skipping creation."
  fi
else
  create_bucket
fi

FINAL_LOCATION="$(bucket_location)"
echo "Bucket location read-back: ${FINAL_LOCATION:-unknown} (lab region: $REGION)"
[[ "$(tr '[:upper:]' '[:lower:]' <<<"${FINAL_LOCATION:-}")" == "$REGION" ]] \
  || die "Bucket location read-back does not match $REGION. Check the bucket in the Console, then rerun."

# The function runtime SA downloads originals and writes thumbnails here.
echo "Granting the runtime SA object access on the bucket..."
case "$STORAGE_ROUTE" in
  gcloud-storage)
    grant_with_condition_fallback "Bucket IAM grant" \
      gcloud storage buckets add-iam-policy-binding "gs://$BUCKET_NAME" \
      --member="serviceAccount:$COMPUTE_SA" --role="roles/storage.objectAdmin" \
      || warn "Bucket IAM grant failed (error above); the compute SA may already have project-level access." ;;
  gsutil)
    gsutil iam ch "serviceAccount:$COMPUTE_SA:objectAdmin" "gs://$BUCKET_NAME" >/dev/null \
      || warn "Bucket IAM grant failed; the compute SA may already have project-level access." ;;
  rest)
    warn "REST route: skipping bucket IAM grant; the compute SA may already have project-level access." ;;
esac

# ---------------------------------------------------------------------------
# Task 2: Pub/Sub topic under the exact lab name.
# ---------------------------------------------------------------------------
step "Task 2: Pub/Sub topic $TOPIC_NAME"

topic_exists() {
  case "$PUBSUB_ROUTE" in
    gcloud-pubsub) gcloud pubsub topics describe "$TOPIC_NAME" --project "$PROJECT_ID" >/dev/null 2>&1 ;;
    rest)          curl -sf -o /dev/null -H "Authorization: Bearer $(access_token)" \
                     "https://pubsub.googleapis.com/v1/projects/$PROJECT_ID/topics/$TOPIC_NAME" ;;
  esac
}

echo "Existing topics:"
if [[ "$PUBSUB_ROUTE" == "gcloud-pubsub" ]]; then
  gcloud pubsub topics list --project "$PROJECT_ID" --format='value(name)' 2>/dev/null || true
else
  echo "(REST route: skipping topic list)"
fi

if topic_exists; then
  echo "Resuming: topic already exists, skipping creation."
else
  case "$PUBSUB_ROUTE" in
    gcloud-pubsub) gcloud pubsub topics create "$TOPIC_NAME" --project "$PROJECT_ID" ;;
    rest)          curl -sf -X PUT -H "Authorization: Bearer $(access_token)" \
                     "https://pubsub.googleapis.com/v1/projects/$PROJECT_ID/topics/$TOPIC_NAME" >/dev/null ;;
  esac
fi
topic_exists || die "Topic $TOPIC_NAME could not be verified after creation."
echo "Topic verified: projects/$PROJECT_ID/topics/$TOPIC_NAME"

# The function publishes the thumbnail name to this topic.
if [[ "$PUBSUB_ROUTE" == "gcloud-pubsub" ]]; then
  if ! grant_with_condition_fallback "Topic publisher grant" \
    gcloud pubsub topics add-iam-policy-binding "$TOPIC_NAME" --project "$PROJECT_ID" \
    --member="serviceAccount:$COMPUTE_SA" --role="roles/pubsub.publisher" --quiet; then
    # Student accounts often lack topic-level IAM permissions; the grant is
    # unnecessary when the runtime SA already publishes via a project role.
    if member_has_project_role "$COMPUTE_SA" "roles/pubsub.publisher" \
       || member_has_project_role "$COMPUTE_SA" "roles/editor"; then
      echo "Topic publisher grant unnecessary: $COMPUTE_SA already holds project-level publish access (verified by policy read-back)."
    else
      warn "Topic publisher grant failed (error above) and no project-level publisher/editor access found for $COMPUTE_SA; the function may fail to publish."
    fi
  fi
fi

# ---------------------------------------------------------------------------
# Task 3: thumbnail Cloud Run Function (Gen2, Node.js 22, Storage trigger).
# Code is the current lab code (sharp). Entry point equals the function
# name, as the lab requires.
# ---------------------------------------------------------------------------
step "Task 3: Cloud Run Function $FUNCTION_NAME"

FUNC_DIR="$HOME/gsp315-thumbnail-function"
mkdir -p "$FUNC_DIR"
cd "$FUNC_DIR"
echo "Function source directory: $FUNC_DIR"

cat > index.js <<'EOF_JS'
const functions = require('@google-cloud/functions-framework');
const { Storage } = require('@google-cloud/storage');
const { PubSub } = require('@google-cloud/pubsub');
const sharp = require('sharp');

functions.cloudEvent('__FUNCTION_NAME__', async cloudEvent => {
  const event = cloudEvent.data;
  console.log(`Event: ${JSON.stringify(event)}`);
  console.log(`Hello ${event.bucket}`);

  const fileName = event.name;
  const bucketName = event.bucket;
  const size = "64x64";
  const bucket = new Storage().bucket(bucketName);
  const topicName = "__TOPIC_NAME__";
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
        console.log(`Success: ${fileName} -> ${newFilename}`);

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

sed -i "s/__FUNCTION_NAME__/$FUNCTION_NAME/g; s/__TOPIC_NAME__/$TOPIC_NAME/g" index.js
if grep -q '__FUNCTION_NAME__\|__TOPIC_NAME__' index.js; then
  die "Placeholder substitution failed in index.js."
fi
grep -q "functions.cloudEvent('$FUNCTION_NAME'" index.js \
  || die "Entry point in index.js does not match the function name."
grep -q "\"$TOPIC_NAME\"" index.js \
  || die "Topic name in index.js does not match Task 2."
if command -v node >/dev/null 2>&1; then
  node --check index.js && echo "index.js syntax OK (node --check)."
else
  echo "node not found locally; skipping syntax check (Cloud Build will compile on deploy)."
fi

# Resume check: a healthy existing function is never redeployed.
function_state() {
  gcloud functions describe "$FUNCTION_NAME" --gen2 --region "$REGION" \
    --project "$PROJECT_ID" --format='value(state)' 2>/dev/null || true
}

# Readiness for a Storage-triggered function: there is no HTTP route to
# poll. Ready means the platform reports the function ACTIVE; the
# end-to-end proof is the thumbnail object appearing after the test
# upload below. Never assume GET / returns 200 here.
function_ready() {
  [[ "$1" == "ACTIVE" ]]
}

print_function_diagnostics() {
  echo "--- Function describe ---"
  gcloud functions describe "$FUNCTION_NAME" --gen2 --region "$REGION" \
    --project "$PROJECT_ID" 2>&1 | head -n 60 || true
  echo "--- Underlying Cloud Run service ---"
  gcloud run services describe "$FUNCTION_NAME" --region "$REGION" \
    --project "$PROJECT_ID" 2>&1 | head -n 40 || true
  echo "--- Eventarc triggers ---"
  gcloud eventarc triggers list --location "$REGION" --project "$PROJECT_ID" 2>&1 | head -n 20 || true
  echo "--- Last function logs ---"
  gcloud functions logs read "$FUNCTION_NAME" --gen2 --region "$REGION" \
    --project "$PROJECT_ID" --limit 20 2>&1 | head -n 30 || true
}

deploy_with_gcloud() {
  if [[ "$FUNCTIONS_ROUTE" == "eventarc-filters" ]]; then
    gcloud functions deploy "$FUNCTION_NAME" \
      --gen2 \
      --runtime nodejs22 \
      --region "$REGION" \
      --project "$PROJECT_ID" \
      --source . \
      --entry-point "$FUNCTION_NAME" \
      --trigger-event-filters="type=google.cloud.storage.object.v1.finalized" \
      --trigger-event-filters="bucket=$BUCKET_NAME" \
      --quiet
  else
    gcloud functions deploy "$FUNCTION_NAME" \
      --gen2 \
      --runtime nodejs22 \
      --region "$REGION" \
      --project "$PROJECT_ID" \
      --source . \
      --entry-point "$FUNCTION_NAME" \
      --trigger-resource "$BUCKET_NAME" \
      --trigger-event google.storage.object.finalize \
      --quiet
  fi
}

deploy_with_rest() {
  echo "REST route: uploading source and creating the function via the Cloud Functions v2 API."
  local token upload_json upload_url storage_bucket storage_object create_body
  token="$(access_token)"
  [[ -n "$token" ]] || die "REST route needs an access token; gcloud auth print-access-token failed."
  command -v zip >/dev/null 2>&1 || die "REST route needs the zip command to package the source."
  (cd "$FUNC_DIR" && zip -q -r "$FUNC_DIR/function-source.zip" index.js package.json)
  upload_json="$(curl -sf -X POST -H "Authorization: Bearer $token" \
    -H "Content-Type: application/json" -d '{}' \
    "https://cloudfunctions.googleapis.com/v2/projects/$PROJECT_ID/locations/$REGION/functions:generateUploadUrl")"
  upload_url="$(python3 -c 'import sys,json; print(json.load(sys.stdin)["uploadUrl"])' <<<"$upload_json")"
  local put_json
  put_json="$(curl -sf -X PUT -H "Content-Type: application/zip" \
    --data-binary "@$FUNC_DIR/function-source.zip" "$upload_url")"
  storage_bucket="$(python3 -c 'import sys,json; d=json.load(sys.stdin); print(d.get("storageSource",{}).get("bucket",""))' <<<"$put_json")"
  storage_object="$(python3 -c 'import sys,json; d=json.load(sys.stdin); print(d.get("storageSource",{}).get("object",""))' <<<"$put_json")"
  [[ -n "$storage_bucket" && -n "$storage_object" ]] \
    || die "REST source upload did not return a storage source."
  create_body="$(python3 - "$PROJECT_ID" "$REGION" "$FUNCTION_NAME" "$BUCKET_NAME" "$COMPUTE_SA" "$storage_bucket" "$storage_object" <<'EOF_PY'
import json, sys
project, region, fn, bucket, sa, sb, so = sys.argv[1:8]
print(json.dumps({
    "name": f"projects/{project}/locations/{region}/functions/{fn}",
    "buildConfig": {
        "runtime": "nodejs22",
        "entryPoint": fn,
        "source": {"storageSource": {"bucket": sb, "object": so}},
    },
    "serviceConfig": {"serviceAccountEmail": sa},
    "eventTrigger": {
        "triggerRegion": region,
        "eventType": "google.cloud.storage.object.v1.finalized",
        "eventFilters": [{"attribute": "bucket", "value": bucket}],
        "serviceAccountEmail": sa,
    },
}))
EOF_PY
)"
  curl -sf -X POST -H "Authorization: Bearer $token" \
    -H "Content-Type: application/json" -d "$create_body" \
    "https://cloudfunctions.googleapis.com/v2/projects/$PROJECT_ID/locations/$REGION/functions?functionId=$FUNCTION_NAME" >/dev/null
}

EXISTING_STATE="$(function_state)"
SKIP_DEPLOY=0
if function_ready "$EXISTING_STATE"; then
  FUNC_JSON="$(gcloud functions describe "$FUNCTION_NAME" --gen2 --region "$REGION" \
    --project "$PROJECT_ID" --format=json 2>/dev/null || true)"
  if grep -q "$BUCKET_NAME" <<<"$FUNC_JSON" && grep -q 'nodejs22' <<<"$FUNC_JSON"; then
    echo "Resuming: function already ACTIVE with a Storage trigger on gs://$BUCKET_NAME and runtime nodejs22. Skipping deploy."
    SKIP_DEPLOY=1
  else
    echo "Function exists and is ACTIVE but its trigger/runtime do not match this lab instance. Redeploying to correct it."
  fi
fi

if [[ "$SKIP_DEPLOY" -eq 0 ]]; then
  DEPLOY_OK=0
  for attempt in 1 2 3; do
    echo "Deploy attempt $attempt of 3 (route: $FUNCTIONS_ROUTE)..."
    if [[ "$FUNCTIONS_ROUTE" == "rest" ]]; then
      if deploy_with_rest; then DEPLOY_OK=1; break; fi
    else
      if deploy_with_gcloud; then DEPLOY_OK=1; break; fi
    fi
    if [[ "$attempt" -lt 3 ]]; then
      echo "Deploy failed (Eventarc permissions can take a few minutes to propagate). Waiting 30s..."
      sleep 30
    fi
  done
  if [[ "$DEPLOY_OK" -ne 1 ]]; then
    print_function_diagnostics
    die "Function deploy failed after 3 bounded attempts. Fix the cause above, then rerun this script (reruns resume safely)."
  fi
fi

# Bounded readiness poll on the platform state (no HTTP route exists).
step "Waiting for the function to become ACTIVE"
READY=0
for i in $(seq 1 20); do
  STATE="$(function_state)"
  echo "Poll $i/20: function state = ${STATE:-unknown}"
  if function_ready "$STATE"; then
    READY=1
    break
  fi
  sleep 15
done
if [[ "$READY" -ne 1 ]]; then
  print_function_diagnostics
  die "Function did not reach ACTIVE within 5 minutes. See diagnostics above, then rerun this script."
fi
echo "Function is ACTIVE."
gcloud run services describe "$FUNCTION_NAME" --region "$REGION" --project "$PROJECT_ID" \
  --format='value(status.url)' 2>/dev/null | sed 's/^/Underlying Cloud Run service URL (informational; the trigger is Cloud Storage): /' || true

# Eventarc invokes the service as the runtime SA; make sure it may.
grant_with_condition_fallback "Run invoker grant" \
  gcloud run services add-iam-policy-binding "$FUNCTION_NAME" --region "$REGION" \
  --project "$PROJECT_ID" --member="serviceAccount:$COMPUTE_SA" \
  --role="roles/run.invoker" --quiet \
  || warn "Could not add run.invoker for the runtime SA (error above; deploy may have granted it already)."

# Test the function end to end: upload map.jpg and wait for the thumbnail.
step "Testing the function with map.jpg"

object_exists() {
  case "$STORAGE_ROUTE" in
    gcloud-storage) gcloud storage ls "gs://$BUCKET_NAME/$1" >/dev/null 2>&1 ;;
    gsutil)         gsutil ls "gs://$BUCKET_NAME/$1" >/dev/null 2>&1 ;;
    rest)           curl -sf -o /dev/null -H "Authorization: Bearer $(access_token)" \
                      "https://storage.googleapis.com/storage/v1/b/$BUCKET_NAME/o/$1" ;;
  esac
}

THUMBNAIL="map_64x64_thumbnail.jpg"
if object_exists "$THUMBNAIL"; then
  echo "Resuming: $THUMBNAIL already exists in the bucket. Skipping the test upload."
else
  cd "$FUNC_DIR"
  if ! curl -sf -o map.jpg "https://storage.googleapis.com/cloud-training/gsp315/map.jpg"; then
    wget -q -O map.jpg "https://storage.googleapis.com/cloud-training/gsp315/map.jpg" \
      || die "Could not download the lab test image map.jpg."
  fi
  case "$STORAGE_ROUTE" in
    gcloud-storage) gcloud storage cp map.jpg "gs://$BUCKET_NAME/map.jpg" ;;
    gsutil)         gsutil cp map.jpg "gs://$BUCKET_NAME/map.jpg" ;;
    rest)           curl -sf -X POST -H "Authorization: Bearer $(access_token)" \
                       -H "Content-Type: image/jpeg" --data-binary @map.jpg \
                       "https://storage.googleapis.com/upload/storage/v1/b/$BUCKET_NAME/o?uploadType=media&name=map.jpg" >/dev/null ;;
  esac
  echo "Uploaded map.jpg. Waiting for $THUMBNAIL (up to 3 minutes)..."
  THUMB_OK=0
  for i in $(seq 1 12); do
    if object_exists "$THUMBNAIL"; then
      THUMB_OK=1
      echo "Thumbnail created: gs://$BUCKET_NAME/$THUMBNAIL"
      break
    fi
    echo "Poll $i/12: thumbnail not there yet..."
    sleep 15
  done
  if [[ "$THUMB_OK" -ne 1 ]]; then
    warn "Thumbnail did not appear within 3 minutes. The lab lets you click Check my progress without waiting, but inspect the diagnostics below."
    print_function_diagnostics
  fi
fi

# ---------------------------------------------------------------------------
# Task 4: remove the previous cloud engineer. Runtime-validate first:
# list the Viewer members and every role Username 2 holds, remove them
# all, then read the policy back. This is the final task, so no earlier
# check depends on the binding and no pause is needed.
# ---------------------------------------------------------------------------
step "Task 4: removing $USERNAME_2 from the project"

echo "Current Viewer members:"
gcloud projects get-iam-policy "$PROJECT_ID" \
  --flatten='bindings[].members' \
  --filter='bindings.role=roles/viewer' \
  --format='value(bindings.members)' 2>/dev/null || true

# Parse the policy as JSON so conditional bindings are removed with their
# exact condition expression (a plain remove fails the same non-interactive
# condition check as add). One output line per binding: role<TAB>expression,
# expression empty for unconditional bindings. Duplicate roles carrying
# different conditions stay separate lines and are removed individually.
POLICY_JSON="$(gcloud projects get-iam-policy "$PROJECT_ID" --format=json)"
BINDINGS_TO_REMOVE="$(printf '%s' "$POLICY_JSON" | USERNAME_2="$USERNAME_2" python3 -c '
import json, os, sys
member = "user:" + os.environ["USERNAME_2"]
policy = json.load(sys.stdin)
for binding in policy.get("bindings", []):
    if member in binding.get("members", []):
        expression = (binding.get("condition") or {}).get("expression", "")
        print(binding.get("role", "") + "\t" + expression)
')"

if [[ -z "$BINDINGS_TO_REMOVE" ]]; then
  echo "Resuming: $USERNAME_2 holds no roles on this project (already removed, or check the spelling against the Viewer list above)."
else
  echo "Bindings held by $USERNAME_2 (role / condition):"
  echo "$BINDINGS_TO_REMOVE"
  while IFS=$'\t' read -r role condition_expr; do
    [[ -n "$role" ]] || continue
    if [[ -n "$condition_expr" ]]; then
      echo "Removing $role (condition: $condition_expr) from $USERNAME_2..."
      gcloud projects remove-iam-policy-binding "$PROJECT_ID" \
        --member="user:$USERNAME_2" --role="$role" \
        --condition="$condition_expr" --quiet >/dev/null
    else
      echo "Removing $role (unconditional) from $USERNAME_2..."
      gcloud projects remove-iam-policy-binding "$PROJECT_ID" \
        --member="user:$USERNAME_2" --role="$role" \
        --condition=None --quiet >/dev/null
    fi
  done <<<"$BINDINGS_TO_REMOVE"
fi

REMAINING_ROLES="$(gcloud projects get-iam-policy "$PROJECT_ID" \
  --flatten='bindings[].members' \
  --filter="bindings.members=user:$USERNAME_2" \
  --format='value(bindings.role)' 2>/dev/null || true)"
if [[ -n "$REMAINING_ROLES" ]]; then
  die "$USERNAME_2 still holds roles after removal: $REMAINING_ROLES"
fi
echo "Verified: $USERNAME_2 no longer appears in the project IAM policy."

# ---------------------------------------------------------------------------
step "Done"
echo "Task 1: bucket gs://$BUCKET_NAME (Regional, $REGION)"
echo "Task 2: topic $TOPIC_NAME"
echo "Task 3: function $FUNCTION_NAME (Gen2, Node.js 22, Storage trigger on gs://$BUCKET_NAME)"
echo "Task 4: $USERNAME_2 removed from the project"
echo ""
echo "Now click 'Check my progress' for every task in the lab panel."
echo "If the thumbnail was still pending, refresh the bucket in the Console; rerunning this script is safe and resumes where it left off."
