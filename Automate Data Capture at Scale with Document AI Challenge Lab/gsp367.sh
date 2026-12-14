#!/bin/bash
# GSP367 - Automate Data Capture at Scale with Document AI: Challenge Lab
# Version marker: fix1-2026-12-14
# Lab: https://www.skills.google/focuses/34185?parent=catalog (course 674)
# Manual last updated 2026-11-17, lab last tested 2026-11-21 (checked 2026-12-14).
#
# What this script does (Tasks 1-5, run straight through, resume-safe):
#   1. Enables/checks APIs and copies gs://spls/gsp367/* to ~/document-ai-challenge
#   2. Creates/reuses the Document AI Form Parser processor "form-processor" (US)
#      via the Document AI REST API and polls its state until ENABLED
#   3. Creates the input/output/archived buckets, BigQuery dataset + table
#   4. Grants the two IAM bindings from the lab text and deploys the Gen2
#      Cloud Run function "process-invoices" (python313, entry process_invoice)
#   5. Uploads the sample invoices and polls BigQuery until rows appear
#
# Fixed lab values are hardcoded. PROJECT_ID and REGION are auto-detected
# (printed). A prompt is used only for a panel value that cannot be detected.

set -uo pipefail

MARKER="fix1-2026-12-14"
PROCESSOR_NAME="form-processor"
PROCESSOR_TYPE="FORM_PARSER_PROCESSOR"
PARSER_LOCATION="us"
DATASET="invoice_parser_results"
TABLE="doc_ai_extracted_entities"
FUNCTION_NAME="process-invoices"
POLL_INTERVAL="${POLL_INTERVAL:-15}"

echo "=== GSP367 solution ${MARKER} ==="

# ---------- helpers ----------
log()  { echo "[gsp367] $*"; }
warn() { echo "[gsp367][WARN] $*" >&2; }
die()  { echo "[gsp367][ERROR] $*" >&2; exit 1; }

# Prompt only for an instance-randomised / panel value that cannot be detected.
prompt_value() {
  local label="$1" regex="$2" value=""
  while true; do
    read -r -p "Enter ${label} (copy it from your lab panel/task text): " value
    if [[ "$value" =~ $regex ]]; then
      echo "$value"; return 0
    fi
    warn "Value '${value}' does not look valid for ${label}; try again."
  done
}

# Check-first API enable: warn and continue on permission errors (student
# accounts often cannot enable APIs that are already working).
ensure_api() {
  local api="$1"
  if gcloud services list --enabled --project="$PROJECT_ID" \
       --filter="config.name=${api}" --format="value(config.name)" 2>/dev/null | grep -qx "$api"; then
    log "API already enabled: ${api}"
    return 0
  fi
  log "Enabling API: ${api}"
  if gcloud services enable "$api" --project="$PROJECT_ID" 2>/tmp/gsp367-api.err; then
    log "API enabled: ${api}"
  else
    warn "Could not enable ${api} (continuing; it may already work): $(tail -n 2 /tmp/gsp367-api.err 2>/dev/null)"
  fi
}

# Verify a CLI subcommand exists in the installed gcloud before relying on it.
cli_has() {
  # usage: cli_has "gcloud functions deploy" "--gen2"
  local cmd="$1" needle="${2:-}"
  if [ -n "$needle" ]; then
    $cmd --help 2>/dev/null | grep -q -- "$needle"
  else
    $cmd --help >/dev/null 2>&1
  fi
}

# ---------- project / region (auto-detect, print) ----------
PROJECT_ID="$(gcloud config get-value project 2>/dev/null || true)"
if [ -z "$PROJECT_ID" ] || [ "$PROJECT_ID" = "(unset)" ]; then
  PROJECT_ID="$(prompt_value 'Project ID' '^[a-z][a-z0-9-]{4,28}[a-z0-9]$')"
fi
export PROJECT_ID
log "PROJECT_ID=${PROJECT_ID}"

REGION="$(gcloud config get-value compute/region 2>/dev/null || true)"
if [ -z "$REGION" ] || [ "$REGION" = "(unset)" ]; then
  REGION="$(prompt_value 'default region (panel value, e.g. us-east4)' '^[a-z]+-[a-z]+[0-9]+[a-z]?$')"
fi
export REGION
log "REGION=${REGION} (bucket + function region; PARSER_LOCATION=${PARSER_LOCATION})"

PROJECT_NUMBER="$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)' 2>/dev/null || true)"
[ -n "$PROJECT_NUMBER" ] || die "Could not read project number for ${PROJECT_ID}."
log "PROJECT_NUMBER=${PROJECT_NUMBER}"

# ---------- CLI capability checks (print the route used) ----------
if cli_has "gcloud functions deploy" "--gen2"; then
  log "CLI route: gcloud functions deploy --gen2 available."
else
  warn "gcloud functions deploy --gen2 not found in help; deployment may fail. Update gcloud components if Task 4 errors."
fi
if cli_has "gcloud storage buckets create" "--uniform-bucket-level-access"; then
  log "CLI route: gcloud storage buckets create available."
else
  warn "gcloud storage buckets create flags differ; script will still try the documented flags."
fi
log "CLI route: Document AI processors are managed via REST API (no gcloud processor-create command is relied on)."

# ---------- Task 1: APIs + source files ----------
log "--- Task 1: Enable APIs and copy lab source files ---"
for api in documentai.googleapis.com cloudfunctions.googleapis.com \
           cloudbuild.googleapis.com run.googleapis.com \
           eventarc.googleapis.com pubsub.googleapis.com \
           storage.googleapis.com bigquery.googleapis.com \
           artifactregistry.googleapis.com logging.googleapis.com; do
  ensure_api "$api"
done

WORKDIR="$HOME/document-ai-challenge"
mkdir -p "$WORKDIR"
if [ -f "$WORKDIR/scripts/table-schema/doc_ai_extracted_entities.json" ] && \
   [ -d "$WORKDIR/scripts/cloud-functions/process-invoices" ] && \
   [ -d "$WORKDIR/invoices" ]; then
  log "Resume: lab source files already present in ${WORKDIR}; skipping copy."
else
  log "Copying gs://spls/gsp367/* to ${WORKDIR}/"
  if ! gcloud storage cp -r "gs://spls/gsp367/*" "$WORKDIR/" 2>/tmp/gsp367-cp.err; then
    warn "gcloud storage cp failed, falling back to gsutil: $(tail -n 2 /tmp/gsp367-cp.err 2>/dev/null)"
    gsutil -m cp -r "gs://spls/gsp367/*" "$WORKDIR/" || die "Could not copy lab source files from gs://spls/gsp367/."
  fi
fi
# Runtime-validate the pre-provisioned source layout before building on it.
[ -f "$WORKDIR/scripts/table-schema/doc_ai_extracted_entities.json" ] || die "Missing $WORKDIR/scripts/table-schema/doc_ai_extracted_entities.json after copy."
[ -d "$WORKDIR/scripts/cloud-functions/process-invoices" ] || die "Missing $WORKDIR/scripts/cloud-functions/process-invoices after copy."
ls "$WORKDIR/invoices" >/dev/null 2>&1 || die "Missing $WORKDIR/invoices after copy."
log "Source layout OK: $(find "$WORKDIR" -maxdepth 2 -type d | sort | tr '\n' ' ')"

# ---------- Task 2: Form Parser processor (REST, poll state) ----------
log "--- Task 2: Create/reuse Form Parser processor '${PROCESSOR_NAME}' ---"
ACCESS_TOKEN="$(gcloud auth print-access-token 2>/dev/null || true)"
[ -n "$ACCESS_TOKEN" ] || die "Could not get an access token (gcloud auth print-access-token)."
DOCAI_BASE="https://documentai.googleapis.com/v1/projects/${PROJECT_ID}/locations/${PARSER_LOCATION}"

docai_list_processors() {
  curl -s -H "Authorization: Bearer ${ACCESS_TOKEN}" "${DOCAI_BASE}/processors"
}
# Print "name<TAB>state<TAB>type" lines for existing processors.
docai_processor_lines() {
  docai_list_processors | python3 -c '
import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    sys.exit(0)
for p in d.get("processors",[]):
    print("\t".join([p.get("name",""), p.get("state",""), p.get("type",""), p.get("displayName","")]))
'
}
get_processor_state() {
  # $1 = full processor resource name; echoes state (ENABLED/DISABLED/...)
  curl -s -H "Authorization: Bearer ${ACCESS_TOKEN}" \
    "https://documentai.googleapis.com/v1/$1" | python3 -c '
import json,sys
try:
    print(json.load(sys.stdin).get("state","UNKNOWN"))
except Exception:
    print("UNKNOWN")
'
}

# Bounded poll of the real platform state; diagnostics on timeout.
poll_processor_enabled() {
  local name="$1" max_attempts="${2:-20}" attempt=1 state=""
  while [ "$attempt" -le "$max_attempts" ]; do
    state="$(get_processor_state "$name")"
    log "Processor state poll ${attempt}/${max_attempts}: ${state}"
    [ "$state" = "ENABLED" ] && return 0
    [ "$state" = "DISABLED" ] && { warn "Processor is DISABLED; enabling is a console/API state change the lab does not expect - check the processor in the console."; return 1; }
    sleep "$POLL_INTERVAL"; attempt=$((attempt+1))
  done
  warn "Processor did not reach ENABLED. Diagnostics:"
  curl -s -H "Authorization: Bearer ${ACCESS_TOKEN}" "https://documentai.googleapis.com/v1/${name}" | head -c 2000; echo
  return 1
}

PROCESSOR_RESOURCE=""
while IFS=$'\t' read -r p_name p_state p_type p_display; do
  [ -n "$p_name" ] || continue
  log "Existing processor: ${p_name} type=${p_type} state=${p_state} displayName=${p_display}"
  if [ "$p_display" = "$PROCESSOR_NAME" ] || [ "$p_type" = "$PROCESSOR_TYPE" ]; then
    PROCESSOR_RESOURCE="$p_name"
  fi
done <<EOF
$(docai_processor_lines)
EOF

if [ -n "$PROCESSOR_RESOURCE" ]; then
  log "Resume: reusing existing processor ${PROCESSOR_RESOURCE}"
else
  log "Creating processor via REST: type=${PROCESSOR_TYPE} displayName=${PROCESSOR_NAME} location=${PARSER_LOCATION}"
  CREATE_RESP="$(curl -s -X POST -H "Authorization: Bearer ${ACCESS_TOKEN}" -H "Content-Type: application/json" \
    -d "{\"type\":\"${PROCESSOR_TYPE}\",\"displayName\":\"${PROCESSOR_NAME}\"}" \
    "${DOCAI_BASE}/processors")"
  PROCESSOR_RESOURCE="$(printf '%s' "$CREATE_RESP" | python3 -c '
import json,sys
try:
    print(json.load(sys.stdin).get("name",""))
except Exception:
    print("")
')"
  if [ -z "$PROCESSOR_RESOURCE" ]; then
    warn "Processor create response: $(printf '%s' "$CREATE_RESP" | head -c 1500)"
    die "Document AI processor creation failed. If the API returned a permission error, create the Form Parser processor in the console (Task 2) and re-run this script; it will reuse it."
  fi
  log "Created processor: ${PROCESSOR_RESOURCE}"
fi
poll_processor_enabled "$PROCESSOR_RESOURCE" 20 || die "Processor ${PROCESSOR_RESOURCE} is not ENABLED; fix it in the console and re-run (resume-safe)."
PROCESSOR_ID="${PROCESSOR_RESOURCE##*/}"
export PROCESSOR_ID
log "PROCESSOR_ID=${PROCESSOR_ID} PARSER_LOCATION=${PARSER_LOCATION}"
echo ">>> Task 2 ready: click 'Check my progress' for 'Create a form processor' if you want the checkpoint now."

# ---------- Task 3: buckets + BigQuery ----------
log "--- Task 3: Create buckets, dataset and table ---"
INPUT_BUCKET="${PROJECT_ID}-input-invoices"
OUTPUT_BUCKET="${PROJECT_ID}-output-invoices"
ARCHIVED_BUCKET="${PROJECT_ID}-archived-invoices"
for bucket in "$INPUT_BUCKET" "$OUTPUT_BUCKET" "$ARCHIVED_BUCKET"; do
  if gcloud storage buckets describe "gs://${bucket}" --format="value(name)" >/dev/null 2>&1; then
    log "Resume: bucket already exists: gs://${bucket}"
    gcloud storage buckets describe "gs://${bucket}" --format="value(location,storageClass)" | sed 's/^/    location\/class: /'
  else
    log "Creating bucket gs://${bucket} (Standard, ${REGION}, uniform access)"
    gcloud storage buckets create "gs://${bucket}" \
      --project="$PROJECT_ID" --location="$REGION" \
      --default-storage-class=STANDARD --uniform-bucket-level-access \
      || die "Bucket creation failed for gs://${bucket}."
  fi
done

if bq --project_id="$PROJECT_ID" show "${PROJECT_ID}:${DATASET}" >/dev/null 2>&1; then
  log "Resume: BigQuery dataset already exists: ${DATASET}"
else
  log "Creating BigQuery dataset ${DATASET} (US)"
  bq --project_id="$PROJECT_ID" mk -d --location=US "$DATASET" || die "Dataset creation failed."
fi
SCHEMA_FILE="$WORKDIR/scripts/table-schema/doc_ai_extracted_entities.json"
if bq --project_id="$PROJECT_ID" show "${PROJECT_ID}:${DATASET}.${TABLE}" >/dev/null 2>&1; then
  log "Resume: BigQuery table already exists: ${DATASET}.${TABLE}"
else
  log "Creating table ${DATASET}.${TABLE} from ${SCHEMA_FILE}"
  bq --project_id="$PROJECT_ID" mk --table "${DATASET}.${TABLE}" "$SCHEMA_FILE" || die "Table creation failed."
fi
bq --project_id="$PROJECT_ID" show "${PROJECT_ID}:${DATASET}.${TABLE}" | head -n 30
echo ">>> Task 3 ready: click 'Check my progress' for 'Create Google Cloud resources' if you want the checkpoint now."

# ---------- Task 4: IAM + deploy function ----------
log "--- Task 4: IAM bindings and deploy ${FUNCTION_NAME} (Gen2) ---"
COMPUTE_SA="${PROJECT_NUMBER}-compute@developer.gserviceaccount.com"
POLICY_JSON="$(gcloud projects get-iam-policy "$PROJECT_ID" --format=json 2>/dev/null || echo '{}')"
iam_has() { printf '%s' "$POLICY_JSON" | grep -q "$1"; }

if iam_has "roles/eventarc.eventReceiver" && iam_has "$COMPUTE_SA"; then
  log "Resume: Eventarc Event Receiver binding already present for ${COMPUTE_SA}."
else
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
    --member="serviceAccount:${COMPUTE_SA}" \
    --role="roles/eventarc.eventReceiver" --condition=None \
    || warn "Eventarc binding command failed; continuing to deploy (re-run is safe)."
fi

gcloud beta services identity create --service=cloudfunctions.googleapis.com --project="$PROJECT_ID" 2>/dev/null || true

STORAGE_SA="$(gcloud storage service-agent --project="$PROJECT_ID" 2>/dev/null | tr -d '[:space:]')"
[ -n "$STORAGE_SA" ] || STORAGE_SA="service-${PROJECT_NUMBER}@gs-project-accounts.iam.gserviceaccount.com"
log "Storage service agent: ${STORAGE_SA}"
if iam_has "roles/pubsub.publisher" && iam_has "$STORAGE_SA"; then
  log "Resume: Pub/Sub Publisher binding already present for ${STORAGE_SA}."
else
  gcloud projects add-iam-policy-binding "$PROJECT_ID" \
    --member="serviceAccount:${STORAGE_SA}" \
    --role="roles/pubsub.publisher" --condition=None \
    || warn "Pub/Sub binding command failed; continuing to deploy (re-run is safe)."
fi

cd "$WORKDIR/scripts" || die "Cannot cd to $WORKDIR/scripts"

function_state() {
  gcloud functions describe "$FUNCTION_NAME" --region="$REGION" --gen2 \
    --format="value(state)" 2>/dev/null || echo "NOT_FOUND"
}
function_processor_id() {
  gcloud functions describe "$FUNCTION_NAME" --region="$REGION" --gen2 \
    --format="value(serviceConfig.environmentVariables.PROCESSOR_ID)" 2>/dev/null || echo ""
}
poll_function_active() {
  local max_attempts="${1:-40}" attempt=1 state=""
  while [ "$attempt" -le "$max_attempts" ]; do
    state="$(function_state)"
    log "Function state poll ${attempt}/${max_attempts}: ${state}"
    [ "$state" = "ACTIVE" ] && return 0
    sleep "$POLL_INTERVAL"; attempt=$((attempt+1))
  done
  warn "Function did not become ACTIVE. Diagnostics:"
  gcloud functions describe "$FUNCTION_NAME" --region="$REGION" --gen2 2>&1 | head -n 60
  gcloud functions logs read "$FUNCTION_NAME" --region="$REGION" --gen2 --limit=20 2>&1 | tail -n 30
  return 1
}

CURRENT_STATE="$(function_state)"
CURRENT_PID="$(function_processor_id)"
if [ "$CURRENT_STATE" = "ACTIVE" ] && [ "$CURRENT_PID" = "$PROCESSOR_ID" ]; then
  log "Resume: ${FUNCTION_NAME} already ACTIVE with PROCESSOR_ID=${PROCESSOR_ID}; skipping deploy."
else
  log "Deploying ${FUNCTION_NAME} (state=${CURRENT_STATE}, current PROCESSOR_ID=${CURRENT_PID:-none})"
  deploy_once() {
    gcloud functions deploy "$FUNCTION_NAME" \
      --gen2 --region="$REGION" --entry-point=process_invoice --runtime=python313 \
      --service-account="$COMPUTE_SA" --source=cloud-functions/process-invoices \
      --timeout=400 --max-instances=4 \
      --set-env-vars="PROJECT_ID=${PROJECT_ID},GCP_PROJECT=${PROJECT_ID},GCS_OUTPUT_URI_PREFIX=processed,PROCESSOR_ID=${PROCESSOR_ID},PARSER_LOCATION=${PARSER_LOCATION},TIMEOUT=400" \
      --trigger-resource="gs://${INPUT_BUCKET}" \
      --trigger-event=google.storage.object.finalize \
      --allow-unauthenticated --quiet
  }
  attempt=1
  until deploy_once; do
    if [ "$attempt" -ge 3 ]; then
      die "Function deploy failed after ${attempt} attempts. Per the lab note, permission errors often clear after 2-3 minutes; re-run this script (resume-safe)."
    fi
    warn "Deploy attempt ${attempt} failed; waiting 60s and retrying (lab note: IAM propagation)."
    sleep 60; attempt=$((attempt+1))
  done
  poll_function_active 40 || die "Function deploy finished but state is not ACTIVE; see diagnostics above."
fi
log "Function env readback:"
gcloud functions describe "$FUNCTION_NAME" --region="$REGION" --gen2 \
  --format="value(serviceConfig.environmentVariables)" 2>/dev/null | tr ',' '\n' | sed 's/^/    /'
echo ">>> Task 4 ready: click 'Check my progress' for 'Deploy Document Processing Cloud Run functions' if you want the checkpoint now."

# ---------- Task 5: upload invoices + poll BigQuery ----------
log "--- Task 5: Upload invoices and validate end-to-end ---"
get_bq_row_count() {
  bq --project_id="$PROJECT_ID" query --use_legacy_sql=false --format=csv \
    "SELECT COUNT(*) AS c FROM \`${PROJECT_ID}.${DATASET}.${TABLE}\`" 2>/dev/null | tail -n 1 | tr -d '[:space:]'
}
poll_bq_rows() {
  local max_attempts="${1:-30}" attempt=1 count=""
  while [ "$attempt" -le "$max_attempts" ]; do
    count="$(get_bq_row_count)"
    log "BigQuery rows poll ${attempt}/${max_attempts}: ${count:-unknown}"
    if [ -n "$count" ] && [ "$count" -gt 0 ] 2>/dev/null; then
      return 0
    fi
    sleep 30; attempt=$((attempt+1))
  done
  warn "No BigQuery rows yet. Diagnostics:"
  log "Output bucket listing:"; gcloud storage ls "gs://${OUTPUT_BUCKET}/" 2>&1 | head -n 20
  log "Archived bucket listing:"; gcloud storage ls "gs://${ARCHIVED_BUCKET}/" 2>&1 | head -n 20
  log "Recent function logs:"; gcloud functions logs read "$FUNCTION_NAME" --region="$REGION" --gen2 --limit=20 2>&1 | tail -n 30
  log "Processor state: $(get_processor_state "$PROCESSOR_RESOURCE")"
  return 1
}

EXISTING_ROWS="$(get_bq_row_count)"
if [ -n "$EXISTING_ROWS" ] && [ "$EXISTING_ROWS" -gt 0 ] 2>/dev/null; then
  log "Resume: BigQuery already has ${EXISTING_ROWS} row(s); skipping invoice upload."
else
  log "Invoices to upload:"; ls -1 "$WORKDIR/invoices" | sed 's/^/    /'
  gcloud storage cp "$WORKDIR"/invoices/* "gs://${INPUT_BUCKET}/" \
    || die "Invoice upload failed."
  log "Upload done. Waiting for the pipeline (Document AI -> BigQuery)..."
  poll_bq_rows 30 || die "Pipeline produced no BigQuery rows within the poll window. Check the diagnostics above, verify PROCESSOR_ID/PARSER_LOCATION in the function env, then re-run (resume-safe)."
fi

log "Sample rows:"
bq --project_id="$PROJECT_ID" query --use_legacy_sql=false --format=pretty \
  "SELECT * FROM \`${PROJECT_ID}.${DATASET}.${TABLE}\` LIMIT 5" 2>/dev/null | head -n 40
echo ">>> Task 5 ready: click 'Check my progress' for 'Validate data processed by the pipeline'."
log "GSP367 ${MARKER} finished. PROJECT_ID=${PROJECT_ID} REGION=${REGION} PROCESSOR_ID=${PROCESSOR_ID}"
