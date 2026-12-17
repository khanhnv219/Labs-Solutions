#!/bin/bash
# GSP367 - Automate Data Capture at Scale with Document AI: Challenge Lab
# Version marker: fix3-2026-12-17
# Lab: https://www.skills.google/focuses/34185?parent=catalog (course 674)
# Manual last updated 2026-11-17, lab last tested 2026-11-21 (checked 2026-12-14).
#
# What this script does (Tasks 1-5, run straight through, resume-safe):
#   1. Enables/checks APIs and copies gs://spls/gsp367/* to ~/document-ai-challenge
#   2. Creates/reuses the Document AI Form Parser processor "finance-processor" (US)
#      via the Document AI REST API and polls its state until ENABLED
#   3. Creates the input/output/archived buckets, BigQuery dataset + table
#   4. Grants the two IAM bindings from the lab text and deploys the Gen2
#      Cloud Run function "process-invoices" (python313, entry process_invoice)
#   5. Uploads the sample invoices and polls BigQuery until rows appear
#
# Fixed lab values are hardcoded. PROJECT_ID and REGION are auto-detected
# (printed). A prompt is used only for a panel value that cannot be detected.

set -uo pipefail

MARKER="fix3-2026-12-17"
PROCESSOR_NAME="finance-processor"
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
# Sets the named variable in the CURRENT shell (printf -v): a $() subshell
# would swallow die() and EOF would loop forever on an empty value.
prompt_into() { # varname label regex
  local var="$1" label="$2" regex="$3" value=""
  while true; do
    if ! read -r -p "Enter ${label} (copy it from your lab panel/task text): " value; then
      die "Input ended (EOF) while waiting for ${label}. Re-run interactively and copy the value from your lab panel."
    fi
    if [[ "$value" =~ $regex ]]; then
      printf -v "$var" '%s' "$value"; return 0
    fi
    warn "Value '${value}' does not look valid for ${label}; try again."
  done
}

# Normalize a state string: trim, uppercase, strip enum prefixes so human
# forms (Done, Enabled) and enum forms (JOB_STATE_DONE) compare equal.
norm_state() {
  local v="$1"
  v="$(printf '%s' "$v" | tr -d '[:space:]' | tr '[:lower:]' '[:upper:]')"
  v="${v#JOB_STATE_}"; v="${v#STATE_}"
  printf '%s' "$v"
}

# Run a create command; ALREADY_EXISTS / "already exists" / HTTP 409 is a
# resume success, never fatal. Real stderr is printed on any other failure.
run_create_or_exists() { # label command...
  local label="$1"; shift
  local err=""
  if err="$("$@" 2>&1 >/dev/null)"; then
    log "${label}: created."
    return 0
  fi
  if printf '%s' "$err" | grep -qiE 'ALREADY_EXISTS|already exists|status code 409|409 Conflict'; then
    log "${label}: already exists (resume); continuing to read-back verification."
    return 0
  fi
  warn "${label}: create FAILED. stderr:"
  printf '%s\n' "$err" >&2
  return 1
}

# REST helper: captures HTTP status + body in CURRENT-shell globals.
# curl exits 0 on HTTP 400, so status and the error object are checked
# explicitly; a failed create must never fall through to polling.
REST_CODE=""; REST_BODY=""
rest_request() { # method url [json-body]
  local method="$1" url="$2" body="${3:-}"
  local tmp; tmp="$(mktemp)"
  if [ -n "$body" ]; then
    REST_CODE="$(curl -s -o "$tmp" -w '%{http_code}' -X "$method" -H "Authorization: Bearer ${ACCESS_TOKEN}" -H "Content-Type: application/json" -d "$body" "$url" || echo "000")"
  else
    REST_CODE="$(curl -s -o "$tmp" -w '%{http_code}' -X "$method" -H "Authorization: Bearer ${ACCESS_TOKEN}" "$url" || echo "000")"
  fi
  REST_BODY="$(cat "$tmp")"; rm -f "$tmp"
  case "$REST_CODE" in 2*) return 0;; esac
  return 1
}
rest_error_summary() {
  printf '%s' "$REST_BODY" | python3 -c '
import json,sys
try:
    d=json.load(sys.stdin); e=d.get("error",{})
    print(e.get("status",""), e.get("message","")[:300])
except Exception:
    print("(unparseable body)")
' 2>/dev/null || printf '(no body)'
}
refresh_access_token() {
  ACCESS_TOKEN="$(gcloud auth print-access-token 2>/dev/null || true)"
  [ -n "$ACCESS_TOKEN" ] || die "Could not get an access token (gcloud auth print-access-token)."
}

# IAM: exact same-binding role+member parse (separate greps false-positive
# when the role and member sit in different bindings).
iam_has_exact() { # role member
  gcloud projects get-iam-policy "$PROJECT_ID" --format=json 2>/dev/null | python3 -c '
import json,sys
role, member = sys.argv[1], sys.argv[2]
try:
    d=json.load(sys.stdin)
except Exception:
    sys.exit(1)
for b in d.get("bindings",[]):
    if b.get("role")==role and member in b.get("members",[]):
        sys.exit(0)
sys.exit(1)
' "$1" "$2"
}
grant_project_role() { # role member
  local role="$1" member="$2" err=""
  if iam_has_exact "$role" "$member"; then
    log "Resume: IAM binding already present: ${member} -> ${role}"
    return 0
  fi
  if err="$(gcloud projects add-iam-policy-binding "$PROJECT_ID" --member="$member" --role="$role" --condition=None 2>&1 >/dev/null)"; then
    log "IAM granted (--condition=None route): ${member} -> ${role}"
  elif printf '%s' "$err" | grep -qiE 'unrecognized arguments|no such option|unknown flag'; then
    log "Installed gcloud rejects --condition; retrying without the flag..."
    gcloud projects add-iam-policy-binding "$PROJECT_ID" --member="$member" --role="$role" >/dev/null       || die "IAM grant failed for ${member} -> ${role} (fallback route)."
    log "IAM granted (fallback route): ${member} -> ${role}"
  else
    printf '%s\n' "$err" >&2
    die "IAM grant failed for ${member} -> ${role}."
  fi
  # Propagation read-back: the binding must be visible before we build on it.
  local start=$SECONDS
  while [ $((SECONDS - start)) -lt 120 ]; do
    iam_has_exact "$role" "$member" && { log "IAM read-back confirmed after $((SECONDS-start))s: ${member} -> ${role}"; return 0; }
    sleep 10
  done
  die "IAM binding ${member} -> ${role} not visible after 120s propagation poll."
}

# Service identity: GA track may lack the command; try beta, alpha, GA.
ensure_service_identity() { # service
  local svc="$1" track err=""
  for track in beta alpha ""; do
    if err="$(gcloud $track services identity create --service="$svc" --project="$PROJECT_ID" 2>&1 >/dev/null)"; then
      log "Service identity ensured for ${svc} (track: ${track:-GA})."
      return 0
    fi
    if printf '%s' "$err" | grep -qiE 'ALREADY_EXISTS|already exists'; then
      log "Service identity already exists for ${svc} (track: ${track:-GA})."
      return 0
    fi
    if printf '%s' "$err" | grep -qiE 'Invalid choice|unrecognized|no such command'; then
      continue
    fi
    warn "Service identity create for ${svc} (track ${track:-GA}) failed: $(printf '%s' "$err" | tail -n 2)"
    return 1
  done
  warn "No gcloud track could create the service identity for ${svc}."
  return 1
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
  # Whole-token match: a substring grep reports the singular spelling when
  # only the plural exists (and vice versa), so anchor on token boundaries.
  local cmd="$1" needle="${2:-}"
  if [ -n "$needle" ]; then
    $cmd --help 2>/dev/null | grep -Eq "(^|[[:space:],])${needle}([=[:space:],]|$)"
  else
    $cmd --help >/dev/null 2>&1
  fi
}

# ---------- project / region (auto-detect, print) ----------
PROJECT_ID="$(gcloud config get-value project 2>/dev/null || true)"
if [ -z "$PROJECT_ID" ] || [ "$PROJECT_ID" = "(unset)" ]; then
  prompt_into PROJECT_ID 'Project ID' '^[a-z][a-z0-9-]{4,28}[a-z0-9]$'
fi
export PROJECT_ID
log "PROJECT_ID=${PROJECT_ID}"

REGION="$(gcloud config get-value compute/region 2>/dev/null || true)"
if [ -z "$REGION" ] || [ "$REGION" = "(unset)" ]; then
  prompt_into REGION 'default region (panel value, e.g. us-east4)' '^[a-z]+-[a-z]+[0-9]+[a-z]?$'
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
refresh_access_token
# Documented regional endpoint form: <location>-documentai.googleapis.com
DOCAI_BASE="https://${PARSER_LOCATION}-documentai.googleapis.com/v1/projects/${PROJECT_ID}/locations/${PARSER_LOCATION}"

# Print "name<TAB>state<TAB>type<TAB>displayName" lines; a failed list is a
# hard error (treating it as "no processors" would create a duplicate).
docai_processor_lines() {
  if ! rest_request GET "${DOCAI_BASE}/processors"; then
    warn "Processor list failed: HTTP ${REST_CODE} $(rest_error_summary)"
    return 1
  fi
  printf '%s' "$REST_BODY" | python3 -c '
import json,sys
d=json.load(sys.stdin)
for p in d.get("processors",[]):
    print("\t".join([p.get("name",""), p.get("state",""), p.get("type",""), p.get("displayName","")]))
'
}
# Sets PROC_STATE (normalized) and PROC_RAW in the current shell.
PROC_STATE=""; PROC_RAW=""
get_processor_state() { # full processor resource name
  PROC_RAW=""
  if ! rest_request GET "https://${PARSER_LOCATION}-documentai.googleapis.com/v1/$1"; then
    PROC_STATE="UNKNOWN"
    warn "Processor GET failed: HTTP ${REST_CODE} $(rest_error_summary)"
    return 1
  fi
  PROC_RAW="$REST_BODY"
  PROC_STATE="$(printf '%s' "$REST_BODY" | python3 -c '
import json,sys
try:
    print(json.load(sys.stdin).get("state",""))
except Exception:
    print("")
')"
  PROC_STATE="$(norm_state "$PROC_STATE")"
  [ -n "$PROC_STATE" ] || PROC_STATE="UNKNOWN"
  return 0
}

# Bounded poll of the real platform state; elapsed prints, fail-fast on
# repeated read failures, corrective :enable when DISABLED.
poll_processor_enabled() {
  local name="$1" max_attempts="${2:-20}" attempt=1 unknown_streak=0 start=$SECONDS
  while [ "$attempt" -le "$max_attempts" ]; do
    get_processor_state "$name" || true
    log "Processor state poll ${attempt}/${max_attempts} (elapsed $((SECONDS-start))s): ${PROC_STATE}"
    case "$PROC_STATE" in
      ENABLED) return 0 ;;
      DISABLED)
        warn "Processor is DISABLED; calling :enable and continuing the poll."
        rest_request POST "https://${PARSER_LOCATION}-documentai.googleapis.com/v1/${name}:enable" '{}' \
          || warn ":enable failed: HTTP ${REST_CODE} $(rest_error_summary)"
        ;;
      UNKNOWN)
        unknown_streak=$((unknown_streak+1))
        [ "$unknown_streak" -ge 3 ] && { warn "Processor state unreadable 3 times in a row; stopping the poll early."; break; }
        ;;
      *) unknown_streak=0 ;;
    esac
    sleep "$POLL_INTERVAL"; attempt=$((attempt+1))
  done
  warn "Processor did not reach ENABLED. Last GET body:"
  printf '%s\n' "${PROC_RAW:0:2000}"
  return 1
}

PROCESSOR_RESOURCE=""; TYPE_ONLY_MATCH=""
PROC_LINES="$(docai_processor_lines)" || die "Could not list Document AI processors; fix the API error above and re-run."
while IFS=$'\t' read -r p_name p_state p_type p_display; do
  [ -n "$p_name" ] || continue
  log "Existing processor: ${p_name} type=${p_type} state=${p_state} displayName=${p_display}"
  if [ "$p_display" = "$PROCESSOR_NAME" ]; then
    if [ "$p_type" != "$PROCESSOR_TYPE" ]; then
      die "Processor named '${PROCESSOR_NAME}' exists but has type ${p_type}, expected ${PROCESSOR_TYPE}. Delete or rename it in the console and re-run."
    fi
    PROCESSOR_RESOURCE="$p_name"
  elif [ "$p_type" = "$PROCESSOR_TYPE" ]; then
    TYPE_ONLY_MATCH="$p_name"
  fi
done <<EOF
$PROC_LINES
EOF

if [ -n "$PROCESSOR_RESOURCE" ]; then
  log "Resume: reusing existing processor ${PROCESSOR_RESOURCE}"
else
  [ -n "$TYPE_ONLY_MATCH" ] && warn "A ${PROCESSOR_TYPE} processor exists under a different displayName (${TYPE_ONLY_MATCH}); the lab names it '${PROCESSOR_NAME}', so creating the named processor."
  log "Creating processor via REST: type=${PROCESSOR_TYPE} displayName=${PROCESSOR_NAME} location=${PARSER_LOCATION}"
  CREATE_BODY="$(python3 -c '
import json,sys
print(json.dumps({"type": sys.argv[1], "displayName": sys.argv[2]}))
' "$PROCESSOR_TYPE" "$PROCESSOR_NAME")"
  printf '%s' "$CREATE_BODY" | python3 -m json.tool >/dev/null || die "Internal error: processor create JSON did not parse."
  if ! rest_request POST "${DOCAI_BASE}/processors" "$CREATE_BODY"; then
    warn "Processor create failed: HTTP ${REST_CODE} $(rest_error_summary)"
    die "Document AI processor creation failed. If the API returned a permission error, create the Form Parser processor in the console (Task 2) and re-run this script; it will reuse it."
  fi
  PROCESSOR_RESOURCE="$(printf '%s' "$REST_BODY" | python3 -c '
import json,sys
try:
    print(json.load(sys.stdin).get("name",""))
except Exception:
    print("")
')"
  [ -n "$PROCESSOR_RESOURCE" ] || die "Processor create returned HTTP ${REST_CODE} but no resource name: ${REST_BODY:0:500}"
  # Read-back gate: the created processor must be GET-able before we poll it.
  get_processor_state "$PROCESSOR_RESOURCE" || die "Created processor ${PROCESSOR_RESOURCE} is not readable back."
  log "Created processor: ${PROCESSOR_RESOURCE} (state ${PROC_STATE})"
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
# Read back and ENFORCE the checker-visible bucket attributes (location,
# storage class, uniform access). An empty wrong-shaped lab bucket is
# recreated in the correct form; a non-empty one stops with the mismatch.
enforce_bucket() { # bucket
  local bucket="$1" json loc cls ubla
  json="$(gcloud storage buckets describe "gs://${bucket}" --format=json 2>/dev/null)" \
    || die "Bucket gs://${bucket} not readable after create."
  loc="$(printf '%s' "$json" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("location",""))')"
  cls="$(printf '%s' "$json" | python3 -c '
import json,sys
d=json.load(sys.stdin)
def find(o,keys):
    if isinstance(o,dict):
        for k,v in o.items():
            if k.lower().replace("_","") in keys and not isinstance(v,(dict,list)):
                return v
        for v in o.values():
            r=find(v,keys)
            if r not in (None,""): return r
    return ""
print(find(d,{"storageclass","defaultstorageclass"}))')"
  ubla="$(printf '%s' "$json" | python3 -c '
import json,sys
d=json.load(sys.stdin)
def find(o):
    if isinstance(o,dict):
        for k,v in o.items():
            lk=k.lower().replace("_","")
            if lk=="uniformbucketlevelaccess":
                if isinstance(v,dict): return v.get("enabled","")
                return v
            if lk in ("uniformbucketlevelaccessenabled","ubla"): return v
        for v in o.values():
            r=find(v)
            if r not in (None,""): return r
    return ""
print(find(d))')"
  loc="$(norm_state "$loc")"; cls="$(norm_state "$cls")"
  local want_loc; want_loc="$(norm_state "$REGION")"
  log "Bucket gs://${bucket}: location=${loc} class=${cls} uniformAccess=${ubla}"
  ubla="$(printf '%s' "$ubla" | tr '[:upper:]' '[:lower:]')"
  if [ "$loc" = "$want_loc" ] && [ "$cls" = "STANDARD" ] && [ "$ubla" = "true" ]; then
    return 0
  fi
  if [ -z "$cls" ] || [ -z "$ubla" ]; then
    warn "Bucket gs://${bucket}: storage class / uniform-access not readable from describe JSON (class='${cls}' uniformAccess='${ubla}'); bucket was created with STANDARD + uniform access flags, continuing without recreate."
    return 0
  fi
  warn "Bucket gs://${bucket} shape mismatch (want location=${want_loc} class=STANDARD uniformAccess=True)."
  if gcloud storage ls "gs://${bucket}/" >/dev/null 2>&1 && [ -n "$(gcloud storage ls "gs://${bucket}/" 2>/dev/null | head -n 1)" ]; then
    die "Bucket gs://${bucket} has the wrong shape and is not empty; fix it in the console and re-run."
  fi
  log "Bucket is empty; recreating it in the correct form."
  gcloud storage buckets delete "gs://${bucket}" >/dev/null || die "Could not delete wrong-shaped bucket gs://${bucket}."
  local start=$SECONDS
  while gcloud storage buckets describe "gs://${bucket}" >/dev/null 2>&1; do
    [ $((SECONDS-start)) -gt 120 ] && die "Bucket gs://${bucket} deletion did not land within 120s."
    sleep 10
  done
  run_create_or_exists "Bucket gs://${bucket}" gcloud storage buckets create "gs://${bucket}" \
    --project="$PROJECT_ID" --location="$REGION" \
    --default-storage-class=STANDARD --uniform-bucket-level-access \
    || die "Bucket recreation failed for gs://${bucket}."
  json="$(gcloud storage buckets describe "gs://${bucket}" --format=json)" || die "Recreated bucket gs://${bucket} not readable."
  loc="$(norm_state "$(printf '%s' "$json" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("location",""))')")"
  [ "$loc" = "$want_loc" ] || die "Recreated bucket gs://${bucket} still has location ${loc}, expected ${want_loc}."
  log "Bucket gs://${bucket} recreated and verified (location=${loc})."
}
for bucket in "$INPUT_BUCKET" "$OUTPUT_BUCKET" "$ARCHIVED_BUCKET"; do
  if gcloud storage buckets describe "gs://${bucket}" --format="value(name)" >/dev/null 2>&1; then
    log "Resume: bucket already exists: gs://${bucket}"
  else
    log "Creating bucket gs://${bucket} (Standard, ${REGION}, uniform access)"
    run_create_or_exists "Bucket gs://${bucket}" gcloud storage buckets create "gs://${bucket}" \
      --project="$PROJECT_ID" --location="$REGION" \
      --default-storage-class=STANDARD --uniform-bucket-level-access \
      || die "Bucket creation failed for gs://${bucket}."
  fi
  enforce_bucket "$bucket"
done

if bq --project_id="$PROJECT_ID" show "${PROJECT_ID}:${DATASET}" >/dev/null 2>&1; then
  log "Resume: BigQuery dataset already exists: ${DATASET}"
else
  log "Creating BigQuery dataset ${DATASET} (US)"
  run_create_or_exists "Dataset ${DATASET}" bq --project_id="$PROJECT_ID" mk -d --location=US "$DATASET" \
    || die "Dataset creation failed."
fi
DS_LOCATION="$(bq --project_id="$PROJECT_ID" show --format=json "${PROJECT_ID}:${DATASET}" 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("location",""))' 2>/dev/null || true)"
[ "$(norm_state "$DS_LOCATION")" = "US" ] \
  || die "Dataset ${DATASET} location is '${DS_LOCATION:-unreadable}', expected US. Fix it in the console and re-run."
log "Dataset location verified: ${DS_LOCATION}"
SCHEMA_FILE="$WORKDIR/scripts/table-schema/doc_ai_extracted_entities.json"
if bq --project_id="$PROJECT_ID" show "${PROJECT_ID}:${DATASET}.${TABLE}" >/dev/null 2>&1; then
  log "Resume: BigQuery table already exists: ${DATASET}.${TABLE}"
else
  log "Creating table ${DATASET}.${TABLE} from ${SCHEMA_FILE}"
  run_create_or_exists "Table ${DATASET}.${TABLE}" bq --project_id="$PROJECT_ID" mk --table "${DATASET}.${TABLE}" "$SCHEMA_FILE" \
    || die "Table creation failed."
fi
# Schema read-back: field names/types must match the lab schema file.
bq --project_id="$PROJECT_ID" show --format=json "${PROJECT_ID}:${DATASET}.${TABLE}" > /tmp/gsp367-table.json \
  || die "Table ${DATASET}.${TABLE} not readable after create."
python3 - "$SCHEMA_FILE" /tmp/gsp367-table.json <<'PYEOF' || die "Table schema does not match ${SCHEMA_FILE}; see above."
import json, sys
want = json.load(open(sys.argv[1]))
if isinstance(want, dict):
    want = want.get("fields", [])
got = json.load(open(sys.argv[2])).get("schema", {}).get("fields", [])
def sig(fields):
    return sorted((f.get("name",""), f.get("type","")) for f in fields)
w, g = sig(want), sig(got)
print(f"Schema fields: want {len(w)}, got {len(g)}")
if w != g:
    print("want:", w); print("got: ", g); sys.exit(1)
print("Schema verified.")
PYEOF
echo ">>> Task 3 ready: click 'Check my progress' for 'Create Google Cloud resources' if you want the checkpoint now."

# ---------- Task 4: IAM + deploy function ----------
log "--- Task 4: IAM bindings and deploy ${FUNCTION_NAME} (Gen2) ---"
COMPUTE_SA="${PROJECT_NUMBER}-compute@developer.gserviceaccount.com"
# Create service identities early so propagation runs during later steps.
ensure_service_identity cloudfunctions.googleapis.com || warn "Cloud Functions service identity could not be confirmed; deploy will surface any real error."
ensure_service_identity eventarc.googleapis.com || warn "Eventarc service identity could not be confirmed; deploy will surface any real error."
grant_project_role "roles/eventarc.eventReceiver" "serviceAccount:${COMPUTE_SA}"

STORAGE_SA="$(gcloud storage service-agent --project="$PROJECT_ID" 2>/dev/null | tr -d '[:space:]')"
[ -n "$STORAGE_SA" ] || STORAGE_SA="service-${PROJECT_NUMBER}@gs-project-accounts.iam.gserviceaccount.com"
log "Storage service agent: ${STORAGE_SA}"
grant_project_role "roles/pubsub.publisher" "serviceAccount:${STORAGE_SA}"

cd "$WORKDIR/scripts" || die "Cannot cd to $WORKDIR/scripts"

# Sets FN_STATE (normalized) in the current shell; describe stderr is shown
# once, and a CLI argument error fails fast instead of looking like NOT_FOUND.
FN_STATE=""
function_state() {
  local err_file="/tmp/gsp367-fn.err" out=""
  if out="$(gcloud functions describe "$FUNCTION_NAME" --region="$REGION" --gen2 --format="value(state)" 2>"$err_file")"; then
    FN_STATE="$(norm_state "$out")"
    [ -n "$FN_STATE" ] || FN_STATE="UNKNOWN"
    return 0
  fi
  if grep -qiE 'unrecognized arguments|invalid choice|unknown flag' "$err_file"; then
    cat "$err_file" >&2
    die "gcloud functions describe rejected its flags (see above); fix the CLI route before continuing."
  fi
  if grep -qiE 'not found|NOT_FOUND|404' "$err_file"; then
    FN_STATE="NOT_FOUND"; return 0
  fi
  warn "Function describe failed: $(tail -n 2 "$err_file")"
  FN_STATE="UNKNOWN"; return 1
}
function_env_value() { # env var name -> value via JSON describe
  gcloud functions describe "$FUNCTION_NAME" --region="$REGION" --gen2 --format=json 2>/dev/null | python3 -c '
import json,sys
try:
    d=json.load(sys.stdin)
    print(d.get("serviceConfig",{}).get("environmentVariables",{}).get(sys.argv[1],""))
except Exception:
    print("")
' "$1"
}
poll_function_active() {
  local max_attempts="${1:-40}" attempt=1 start=$SECONDS unknown_streak=0
  while [ "$attempt" -le "$max_attempts" ]; do
    function_state || true
    log "Function state poll ${attempt}/${max_attempts} (elapsed $((SECONDS-start))s): ${FN_STATE}"
    case "$FN_STATE" in
      ACTIVE) return 0 ;;
      FAILED|ERROR) warn "Function reached terminal state ${FN_STATE}; stopping the poll early."; break ;;
      UNKNOWN)
        unknown_streak=$((unknown_streak+1))
        [ "$unknown_streak" -ge 3 ] && { warn "Function state unreadable 3 times in a row; stopping early."; break; }
        ;;
      *) unknown_streak=0 ;;
    esac
    sleep "$POLL_INTERVAL"; attempt=$((attempt+1))
  done
  warn "Function did not become ACTIVE. Diagnostics:"
  gcloud functions describe "$FUNCTION_NAME" --region="$REGION" --gen2 2>&1 | head -n 60
  gcloud functions logs read "$FUNCTION_NAME" --region="$REGION" --gen2 --limit=20 2>&1 | tail -n 30
  return 1
}

# Resume is keyed on the deployable source hash: a hand-fixed source file
# must force a redeploy even when the function is ACTIVE.
SOURCE_HASH="$(find cloud-functions/process-invoices -type f -print0 | sort -z | xargs -0 md5sum 2>/dev/null | md5sum | awk '{print $1}')"
[ -n "$SOURCE_HASH" ] || die "Could not hash the function source under cloud-functions/process-invoices."
log "Function source hash: ${SOURCE_HASH}"
function_state || true
CURRENT_PID=""; CURRENT_HASH=""
if [ "$FN_STATE" != "NOT_FOUND" ]; then
  CURRENT_PID="$(function_env_value PROCESSOR_ID)"
  CURRENT_HASH="$(function_env_value SOURCE_HASH)"
fi
if [ "$FN_STATE" = "ACTIVE" ] && [ "$CURRENT_PID" = "$PROCESSOR_ID" ] && [ "$CURRENT_HASH" = "$SOURCE_HASH" ]; then
  log "Resume: ${FUNCTION_NAME} already ACTIVE with PROCESSOR_ID=${PROCESSOR_ID} and matching source hash; skipping deploy."
else
  log "Deploying ${FUNCTION_NAME} (state=${FN_STATE}, current PROCESSOR_ID=${CURRENT_PID:-none}, source hash match: $([ "$CURRENT_HASH" = "$SOURCE_HASH" ] && echo yes || echo no))"
  # Gen2 storage trigger: prefer the documented --trigger-bucket form;
  # fall back to event-filters, then the legacy event/resource pair.
  TRIGGER_ARGS=()
  if cli_has "gcloud functions deploy" "--trigger-bucket"; then
    TRIGGER_ARGS=(--trigger-bucket="$INPUT_BUCKET" --trigger-location="$REGION")
    log "Trigger route: --trigger-bucket + --trigger-location"
  elif cli_has "gcloud functions deploy" "--trigger-event-filters"; then
    TRIGGER_ARGS=(--trigger-event-filters="type=google.cloud.storage.object.v1.finalized" --trigger-event-filters="bucket=${INPUT_BUCKET}" --trigger-location="$REGION")
    log "Trigger route: --trigger-event-filters (storage finalized)"
  else
    TRIGGER_ARGS=(--trigger-resource="gs://${INPUT_BUCKET}" --trigger-event=google.storage.object.finalize)
    log "Trigger route: legacy --trigger-event/--trigger-resource pair"
  fi
  deploy_once() {
    gcloud functions deploy "$FUNCTION_NAME" \
      --gen2 --region="$REGION" --entry-point=process_invoice --runtime=python313 \
      --service-account="$COMPUTE_SA" --source=cloud-functions/process-invoices \
      --timeout=400 --max-instances=4 \
      --set-env-vars="PROJECT_ID=${PROJECT_ID},GCP_PROJECT=${PROJECT_ID},GCS_OUTPUT_URI_PREFIX=processed,PROCESSOR_ID=${PROCESSOR_ID},PARSER_LOCATION=${PARSER_LOCATION},TIMEOUT=400,SOURCE_HASH=${SOURCE_HASH}" \
      "${TRIGGER_ARGS[@]}" \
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
# Enforced read-back of the deployed env + trigger (print-only is not proof).
RB_PID="$(function_env_value PROCESSOR_ID)"
RB_LOC="$(function_env_value PARSER_LOCATION)"
RB_HASH="$(function_env_value SOURCE_HASH)"
log "Function env readback: PROCESSOR_ID=${RB_PID} PARSER_LOCATION=${RB_LOC} SOURCE_HASH=${RB_HASH}"
[ "$RB_PID" = "$PROCESSOR_ID" ] || die "Deployed PROCESSOR_ID '${RB_PID}' != '${PROCESSOR_ID}'."
[ "$RB_LOC" = "$PARSER_LOCATION" ] || die "Deployed PARSER_LOCATION '${RB_LOC}' != '${PARSER_LOCATION}'."
[ "$RB_HASH" = "$SOURCE_HASH" ] || die "Deployed SOURCE_HASH '${RB_HASH}' != current source hash '${SOURCE_HASH}'; the deployed code is stale."
TRIGGER_TYPE="$(gcloud functions describe "$FUNCTION_NAME" --region="$REGION" --gen2 --format="value(eventTrigger.eventType)" 2>/dev/null || true)"
log "Function trigger eventType: ${TRIGGER_TYPE:-unreadable}"
printf '%s' "$TRIGGER_TYPE" | grep -qi 'storage' || die "Function trigger does not look like a Cloud Storage trigger (eventType='${TRIGGER_TYPE}')."
echo ">>> Task 4 ready: click 'Check my progress' for 'Deploy Document Processing Cloud Run functions' if you want the checkpoint now."

# ---------- Task 5: upload invoices + poll BigQuery ----------
log "--- Task 5: Upload invoices and validate end-to-end ---"
# rc contract: prints the count on success; a failed query retries 3x with
# the real stderr shown, then dies — a query error must never read as "0 rows".
BQ_ROWS=""
get_bq_row_count() {
  local attempt err_file="/tmp/gsp367-bq.err" out=""
  for attempt in 1 2 3; do
    if out="$(bq --project_id="$PROJECT_ID" query --use_legacy_sql=false --format=csv \
        "SELECT COUNT(*) AS c FROM \`${PROJECT_ID}.${DATASET}.${TABLE}\`" 2>"$err_file")"; then
      BQ_ROWS="$(printf '%s\n' "$out" | tail -n 1 | tr -d '[:space:]')"
      [[ "$BQ_ROWS" =~ ^[0-9]+$ ]] && return 0
      warn "BigQuery count parse failed (attempt ${attempt}); raw output: $(printf '%s' "$out" | head -c 200)"
    else
      warn "BigQuery count query failed (attempt ${attempt}): $(tail -n 2 "$err_file")"
    fi
    sleep 10
  done
  die "Could not read the BigQuery row count after 3 attempts; see stderr above."
}
upload_invoices() {
  log "Invoices to upload:"; ls -1 "$WORKDIR/invoices" | sed 's/^/    /'
  gcloud storage cp "$WORKDIR"/invoices/* "gs://${INPUT_BUCKET}/" \
    || die "Invoice upload failed."
}
# Lean verify poll: 120s rounds at 15s intervals, with a corrective
# re-upload (re-fires object-finalize) between rounds instead of one long
# passive wait. Total budget 3 rounds (~6 min).
poll_bq_rows() {
  local round attempt start=$SECONDS
  for round in 1 2 3; do
    for attempt in 1 2 3 4 5 6 7 8; do
      get_bq_row_count
      log "BigQuery rows poll round ${round} attempt ${attempt}/8 (elapsed $((SECONDS-start))s): ${BQ_ROWS}"
      [ "$BQ_ROWS" -gt 0 ] && return 0
      sleep 15
    done
    if [ "$round" -lt 3 ]; then
      warn "No rows after round ${round}; corrective action: re-uploading invoices to re-fire the trigger."
      upload_invoices
    fi
  done
  warn "No BigQuery rows after 3 rounds. Diagnostics:"
  log "Output bucket listing:"; gcloud storage ls "gs://${OUTPUT_BUCKET}/" 2>&1 | head -n 20
  log "Archived bucket listing:"; gcloud storage ls "gs://${ARCHIVED_BUCKET}/" 2>&1 | head -n 20
  log "Recent function logs:"; gcloud functions logs read "$FUNCTION_NAME" --region="$REGION" --gen2 --limit=20 2>&1 | tail -n 30
  refresh_access_token
  get_processor_state "$PROCESSOR_RESOURCE" || true
  log "Processor state: ${PROC_STATE}"
  return 1
}

get_bq_row_count
if [ "$BQ_ROWS" -gt 0 ]; then
  log "Resume: BigQuery already has ${BQ_ROWS} row(s); skipping invoice upload."
else
  upload_invoices
  log "Upload done. Waiting for the pipeline (Document AI -> BigQuery)..."
  poll_bq_rows || die "Pipeline produced no BigQuery rows within the poll window. Check the diagnostics above, verify PROCESSOR_ID/PARSER_LOCATION in the function env, then re-run (resume-safe)."
fi

log "Sample rows:"
bq --project_id="$PROJECT_ID" query --use_legacy_sql=false --format=pretty \
  "SELECT * FROM \`${PROJECT_ID}.${DATASET}.${TABLE}\` LIMIT 5" | head -n 40 \
  || die "Sample-row query failed; the pipeline result could not be verified."
get_bq_row_count
[ "$BQ_ROWS" -gt 0 ] || die "Final verification failed: BigQuery row count is ${BQ_ROWS}."
log "Final verification: ${BQ_ROWS} row(s) in ${DATASET}.${TABLE}."
echo ">>> Task 5 ready: click 'Check my progress' for 'Validate data processed by the pipeline'."
log "GSP367 ${MARKER} finished. PROJECT_ID=${PROJECT_ID} REGION=${REGION} PROCESSOR_ID=${PROCESSOR_ID}"
