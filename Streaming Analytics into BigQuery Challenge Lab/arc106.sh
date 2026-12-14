#!/usr/bin/env bash
# ARC106 — Streaming Analytics into BigQuery: Challenge Lab
# Version marker: fix1-2026-12-14
#
# Updated 2026-12-14 against the current lab guide (manual last updated
# May 18, 2026; course https://www.skills.google/course_templates/752,
# challenge lab focuses/61948). Five tasks:
#   1. Create a Cloud Storage bucket named after the Project ID.
#   2. Create a BigQuery dataset (US multi-region) and a table with one
#      STRING column named `data`.
#   3. Create a Pub/Sub topic (with a default subscription).
#   4. Run a Dataflow job from the Custom Template
#      gs://dataflow-templates-<region>/latest/PubSub_to_BigQuery
#      streaming the topic into the table, bucket as temp location.
#   5. Publish {"data": "73.4 F"} and validate rows land in BigQuery.
#
# Fixed lab facts are hardcoded (bucket = Project ID, dataset location
# US, column data:STRING, test message). The Project ID is auto-detected
# from gcloud config and printed. Only the instance-randomised values
# that cannot be detected are prompted with read -p (validated, no
# default): DATASET, TABLE, TOPIC, JOB — copy them from your lab panel.
# REGION is auto-detected from gcloud config when set, printed, and
# re-prompted if the Dataflow template bucket for it does not exist.
# Preset any of REGION/DATASET/TABLE/TOPIC/JOB in the environment to
# skip its prompt (handy on reruns).
#
# The script runs straight through with no pauses except one: if the
# table already exists with a schema other than data:STRING it stops and
# asks before deleting/recreating it, because deleting is destructive
# and Task 2's check depends on that table. Every step is resume-safe:
# existing bucket/dataset/table/topic/subscription and an already
# running Dataflow job with the lab job name are detected and reused.
# APIs are checked first and enabling is warn-and-continue (student
# accounts usually cannot enable APIs; the lab pre-enables them).
#
# Dataflow template risk (the reason for the runtime checks): the lab
# text names the classic template latest/PubSub_to_BigQuery. At runtime
# the script stats that object and the flex template
# latest/flex/PubSub_to_BigQuery_Flex in the region's template bucket,
# prints which template + parameters it uses, and falls back in this
# order: classic template via `gcloud dataflow jobs run` (the lab-text
# route) -> flex template via `gcloud dataflow flex-template run` if the
# classic object is gone -> Dataflow REST templates:launch if the gcloud
# dataflow CLI subcommands are missing. Pub/Sub and BigQuery creation
# likewise check the CLI first and print a REST route if used.
#
# Readiness is verified the way the services actually report it: the
# Dataflow job state is polled (bounded) until RUNNING, then a test
# message is published and BigQuery is polled with SELECT COUNT(*)
# until rows land (bounded, republishing periodically). On timeout the
# script prints the job state, recent job logs, the topic's
# subscriptions and the table description instead of failing silently.
# The job is left RUNNING at the end — Tasks 4 and 5 check it.

set -u

SCRIPT_VERSION="fix1-2026-12-14"

# Bounded-poll knobs (overridable for tests).
JOB_POLL_INTERVAL="${ARC106_JOB_POLL_INTERVAL:-20}"
JOB_POLL_TIMEOUT="${ARC106_JOB_POLL_TIMEOUT:-900}"
BQ_POLL_INTERVAL="${ARC106_BQ_POLL_INTERVAL:-15}"
BQ_POLL_TIMEOUT="${ARC106_BQ_POLL_TIMEOUT:-600}"
REPUBLISH_INTERVAL="${ARC106_REPUBLISH_INTERVAL:-120}"

log()  { printf '\n==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '    [warn] %s\n' "$*" >&2; }
die()  { printf '\n[error] %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------- prompts
# prompt_validated VAR "label" "regex" "example"
# Uses the preset environment value when valid; otherwise read -p until
# a value matching the regex is typed. No default is ever accepted.
prompt_validated() {
  local var="$1" label="$2" regex="$3" example="$4" val=""
  val="${!var:-}"
  if [[ "$val" =~ $regex ]]; then
    info "$var preset from environment: $val"
    return 0
  fi
  if [[ -n "$val" ]]; then
    warn "$var preset '$val' does not look valid; asking instead."
  fi
  while true; do
    read -r -p "Enter $label (copy from your lab panel, e.g. $example): " val
    if [[ "$val" =~ $regex ]]; then
      printf -v "$var" '%s' "$val"
      return 0
    fi
    warn "'$val' is not a valid $label. Expected pattern: $regex"
  done
}

# ------------------------------------------------------------ CLI / REST
have_cmd() { command -v "$1" >/dev/null 2>&1; }

# cli_ok CMD... — true when the (sub)command exists in the installed CLI.
cli_ok() { "$@" --help >/dev/null 2>&1; }

rest_token() { gcloud auth print-access-token 2>/dev/null; }

# rest_call METHOD URL BODY — prints response body; returns non-zero on
# HTTP >= 400 (status printed to stderr).
rest_call() {
  local method="$1" url="$2" body="${3:-}" token resp code
  token="$(rest_token)"
  [[ -n "$token" ]] || { warn "REST fallback: could not get an access token"; return 1; }
  resp="$(curl -sS -X "$method" -H "Authorization: Bearer $token" \
    -H 'Content-Type: application/json' ${body:+-d "$body"} \
    -w $'\n%{http_code}' "$url" 2>/dev/null)" || return 1
  code="${resp##*$'\n'}"
  printf '%s' "${resp%$'\n'*}"
  if [[ "$code" =~ ^[0-9]+$ ]] && (( code >= 400 )); then
    warn "REST $method $url -> HTTP $code"
    return 1
  fi
  return 0
}

# ------------------------------------------------------------- API check
# check_api API — check-first; try to enable only if missing, and treat
# an enable failure as a warning (student accounts often lack
# serviceusage.services.enable while the API already works).
check_api() {
  local api="$1"
  if gcloud services list --enabled --project="$PROJECT_ID" \
       --filter="config.name=$api" --format='value(config.name)' 2>/dev/null \
       | grep -qx "$api"; then
    info "API already enabled: $api"
    return 0
  fi
  info "API not listed as enabled, attempting to enable: $api"
  if gcloud services enable "$api" --project="$PROJECT_ID" >/dev/null 2>&1; then
    info "API enabled: $api"
  else
    warn "Could not enable $api (student accounts often cannot). Continuing — the lab usually pre-enables it; the first real call will surface any problem."
  fi
}

# ------------------------------------------------------- state providers
# These two functions are the seams the poll loops read through, so the
# poll logic can be mock-tested outside a lab session.

# job_state JOB_ID — prints the Dataflow job state (e.g. Running).
job_state() {
  gcloud dataflow jobs list --region="$REGION" --project="$PROJECT_ID" \
    --filter="id=$1" --format='value(state)' 2>/dev/null | head -n 1
}

# bq_row_count — prints COUNT(*) of the lab table, or empty on error.
bq_row_count() {
  bq query --project_id="$PROJECT_ID" --nouse_legacy_sql --format=csv --quiet \
    "SELECT COUNT(*) FROM \`$PROJECT_ID.$DATASET.$TABLE\`" 2>/dev/null | tail -n 1
}

# publish_test_message — Task 5's message from the lab text.
publish_test_message() {
  gcloud pubsub topics publish "$TOPIC" --project="$PROJECT_ID" \
    --message='{"data": "73.4 F"}' >/dev/null 2>&1
}

print_job_diagnostics() {
  local job_id="$1"
  log "Diagnostics for Dataflow job $job_id"
  info "Job describe:"
  gcloud dataflow jobs describe "$job_id" --region="$REGION" \
    --project="$PROJECT_ID" 2>&1 | head -n 40
  info "Recent job log lines (last 20):"
  gcloud logging read \
    "resource.type=dataflow_step AND resource.labels.job_id=$job_id" \
    --project="$PROJECT_ID" --limit=20 \
    --format='value(timestamp,severity,textPayload)' 2>&1 | head -n 25
  info "Subscriptions on topic $TOPIC:"
  gcloud pubsub topics list-subscriptions "$TOPIC" \
    --project="$PROJECT_ID" 2>&1 | head -n 20
  info "BigQuery table:"
  bq show "$PROJECT_ID:$DATASET.$TABLE" 2>&1 | head -n 20
}

# ------------------------------------------------------------- poll loops
# poll_job_running JOB_ID — bounded wait for RUNNING. Returns 1 on a
# terminal failure state or timeout (diagnostics printed either way).
poll_job_running() {
  local job_id="$1" start now state upper
  start="$(date +%s)"
  while true; do
    state="$(job_state "$job_id")"
    upper="$(printf '%s' "$state" | tr '[:lower:]' '[:upper:]')"
    info "Dataflow job $job_id state: ${state:-<unknown>}"
    case "$upper" in
      *RUNNING*)
        info "Job is RUNNING."
        return 0
        ;;
      *FAILED*|*CANCELLED*|*DONE*|*DRAINED*)
        warn "Job reached terminal state: $state"
        print_job_diagnostics "$job_id"
        return 1
        ;;
    esac
    now="$(date +%s)"
    if (( now - start >= JOB_POLL_TIMEOUT )); then
      warn "Timed out after ${JOB_POLL_TIMEOUT}s waiting for RUNNING (last state: ${state:-<unknown>})."
      print_job_diagnostics "$job_id"
      return 1
    fi
    sleep "$JOB_POLL_INTERVAL"
  done
}

# poll_bq_rows JOB_ID — bounded wait until COUNT(*) >= 1, republishing
# the test message every REPUBLISH_INTERVAL seconds (the lab text
# advises sending another message if none appears).
poll_bq_rows() {
  local job_id="$1" start now count last_publish
  start="$(date +%s)"
  last_publish="$start"
  while true; do
    count="$(bq_row_count)"
    info "Rows in $DATASET.$TABLE so far: ${count:-<query not ready>}"
    if [[ "$count" =~ ^[0-9]+$ ]] && (( count >= 1 )); then
      info "Streaming data validated: $count row(s) in BigQuery."
      return 0
    fi
    now="$(date +%s)"
    if (( now - start >= BQ_POLL_TIMEOUT )); then
      warn "Timed out after ${BQ_POLL_TIMEOUT}s waiting for rows in $DATASET.$TABLE."
      print_job_diagnostics "$job_id"
      return 1
    fi
    if (( now - last_publish >= REPUBLISH_INTERVAL )); then
      info "No rows yet — publishing another test message."
      publish_test_message || warn "Republish failed; will keep polling."
      last_publish="$now"
    fi
    sleep "$BQ_POLL_INTERVAL"
  done
}

# ------------------------------------------------------------- main flow
main() {
  log "ARC106 Streaming Analytics into BigQuery: Challenge Lab ($SCRIPT_VERSION)"

  have_cmd gcloud || die "gcloud not found. Run this in Cloud Shell."
  have_cmd bq     || warn "bq CLI not found; BigQuery steps will use the REST route."

  # Project ID: auto-detect and print (never prompted unless detection fails).
  PROJECT_ID="$(gcloud config get-value project 2>/dev/null)"
  [[ -n "$PROJECT_ID" ]] || PROJECT_ID="${DEVSHELL_PROJECT_ID:-}"
  if [[ -z "$PROJECT_ID" ]]; then
    read -r -p "Could not auto-detect the Project ID. Enter it: " PROJECT_ID
  fi
  [[ -n "$PROJECT_ID" ]] || die "No Project ID available."
  export PROJECT_ID
  info "Project ID (auto-detected): $PROJECT_ID"

  # Region: lab default_region. Auto-detect from gcloud config when set;
  # the template-bucket stat below re-prompts if the region is wrong.
  REGION="${REGION:-$(gcloud config get-value compute/region 2>/dev/null)}"
  if [[ "$REGION" =~ ^[a-z]{2,}-[a-z]+[0-9]+[a-z]?$ ]]; then
    info "Region (auto-detected; preset REGION=... to override): $REGION"
  else
    REGION=""
    prompt_validated REGION "Region" '^[a-z]{2,}-[a-z]+[0-9]+[a-z]?$' "us-central1"
  fi
  export REGION

  # Instance-randomised names from the lab panel (validated, no default).
  prompt_validated DATASET "BigQuery dataset name" '^[A-Za-z0-9_]+$' "sensors_164"
  prompt_validated TABLE   "BigQuery table name"   '^[A-Za-z0-9_]+$' "temperature_646"
  prompt_validated TOPIC   "Pub/Sub topic name"    '^[A-Za-z0-9._~%+-]+$' "sensors-temp-65367"
  prompt_validated JOB     "Dataflow job name"     '^[a-z]([-a-z0-9]*[a-z0-9])?$' "dfjob-46321"
  export DATASET TABLE TOPIC JOB

  log "Values in use"
  info "PROJECT_ID=$PROJECT_ID  REGION=$REGION"
  info "DATASET=$DATASET  TABLE=$TABLE  TOPIC=$TOPIC  JOB=$JOB"
  info "Bucket (Task 1, = Project ID): gs://$PROJECT_ID"
  info "Dataset location (Task 2, fixed): US (multi-region); column: data STRING"

  # APIs: check-first, warn-and-continue.
  log "Checking APIs"
  check_api dataflow.googleapis.com
  check_api pubsub.googleapis.com
  check_api bigquery.googleapis.com
  check_api storage.googleapis.com
  check_api compute.googleapis.com

  # CLI capability + route selection (printed).
  log "Selecting CLI / REST routes"
  PUBSUB_ROUTE="rest"
  if cli_ok gcloud pubsub topics create; then PUBSUB_ROUTE="cli"; fi
  info "Pub/Sub route: $PUBSUB_ROUTE (gcloud pubsub topics create)"

  BQ_ROUTE="rest"
  if have_cmd bq && bq version >/dev/null 2>&1; then BQ_ROUTE="cli"; fi
  info "BigQuery route: $BQ_ROUTE (bq CLI)"

  DATAFLOW_CLI_OK=0
  if cli_ok gcloud dataflow jobs run; then DATAFLOW_CLI_OK=1; fi
  info "Dataflow classic-launch CLI (gcloud dataflow jobs run): $([[ $DATAFLOW_CLI_OK == 1 ]] && echo available || echo MISSING)"

  FLEX_CLI_OK=0
  if cli_ok gcloud dataflow flex-template run; then FLEX_CLI_OK=1; fi
  info "Dataflow flex-launch CLI (gcloud dataflow flex-template run): $([[ $FLEX_CLI_OK == 1 ]] && echo available || echo MISSING)"

  # Template runtime validation. The lab text names the classic template
  # gs://dataflow-templates-<region>/latest/PubSub_to_BigQuery; verify
  # the object exists in this region before building the launch around
  # it. If neither template object exists here, the region is probably
  # wrong — re-prompt it from the lab text and check again (once).
  CLASSIC_TEMPLATE=""
  FLEX_TEMPLATE=""
  local attempt
  for attempt in 1 2; do
    CLASSIC_TEMPLATE="gs://dataflow-templates-$REGION/latest/PubSub_to_BigQuery"
    FLEX_TEMPLATE="gs://dataflow-templates-$REGION/latest/flex/PubSub_to_BigQuery_Flex"
    info "Statting classic template: $CLASSIC_TEMPLATE"
    if gsutil stat "$CLASSIC_TEMPLATE" >/dev/null 2>&1 \
       || gcloud storage ls "$CLASSIC_TEMPLATE" >/dev/null 2>&1; then
      CLASSIC_OK=1
    else
      CLASSIC_OK=0
    fi
    info "Statting flex template: $FLEX_TEMPLATE"
    if gsutil stat "$FLEX_TEMPLATE" >/dev/null 2>&1 \
       || gcloud storage ls "$FLEX_TEMPLATE" >/dev/null 2>&1; then
      FLEX_OK=1
    else
      FLEX_OK=0
    fi
    info "Template objects in region $REGION: classic=$CLASSIC_OK flex=$FLEX_OK"
    if (( CLASSIC_OK == 1 || FLEX_OK == 1 )); then break; fi
    if (( attempt == 1 )); then
      warn "No PubSub_to_BigQuery template found for region '$REGION'. The region is likely wrong."
      REGION=""
      prompt_validated REGION "Region (from the lab text / regional endpoint)" \
        '^[a-z]{2,}-[a-z]+[0-9]+[a-z]?$' "us-central1"
      export REGION
    fi
  done
  if (( CLASSIC_OK == 0 && FLEX_OK == 0 )); then
    die "Neither template object exists for region $REGION. Check the region in your lab text (Task 4 regional endpoint) and rerun with REGION=<region>."
  fi

  # Launch route: classic+CLI (lab-text route) > flex+CLI > classic REST.
  if (( CLASSIC_OK == 1 && DATAFLOW_CLI_OK == 1 )); then
    DATAFLOW_ROUTE="classic-cli"
  elif (( FLEX_OK == 1 && FLEX_CLI_OK == 1 )); then
    DATAFLOW_ROUTE="flex-cli"
  elif (( CLASSIC_OK == 1 )); then
    DATAFLOW_ROUTE="classic-rest"
  else
    die "Template exists but no usable launch route (gcloud dataflow CLI missing and no classic template for REST launch)."
  fi
  info "Dataflow launch route: $DATAFLOW_ROUTE"
  info "Template parameters: inputTopic=projects/$PROJECT_ID/topics/$TOPIC, outputTableSpec=$PROJECT_ID:$DATASET.$TABLE, temp/staging=gs://$PROJECT_ID/temp"

  # ---- Task 1: bucket named after the Project ID ----------------------
  log "Task 1: Cloud Storage bucket gs://$PROJECT_ID"
  if gcloud storage buckets describe "gs://$PROJECT_ID" --project="$PROJECT_ID" >/dev/null 2>&1 \
     || gsutil ls -b "gs://$PROJECT_ID" >/dev/null 2>&1; then
    info "Bucket already exists — resuming, skipping creation."
  else
    if cli_ok gcloud storage buckets create; then
      gcloud storage buckets create "gs://$PROJECT_ID" \
        --project="$PROJECT_ID" --location="$REGION" \
        || die "Bucket creation failed (gcloud storage route)."
    else
      info "gcloud storage CLI unavailable — using gsutil route."
      gsutil mb -p "$PROJECT_ID" -l "$REGION" "gs://$PROJECT_ID" \
        || die "Bucket creation failed (gsutil route)."
    fi
    gcloud storage buckets describe "gs://$PROJECT_ID" --project="$PROJECT_ID" >/dev/null 2>&1 \
      || gsutil ls -b "gs://$PROJECT_ID" >/dev/null 2>&1 \
      || die "Bucket gs://$PROJECT_ID not visible after creation."
    info "Bucket created: gs://$PROJECT_ID"
  fi

  # ---- Task 2: dataset (US) + table data:STRING -----------------------
  log "Task 2: BigQuery dataset $DATASET (US) and table $TABLE (data:STRING)"
  if [[ "$BQ_ROUTE" == "cli" ]]; then
    if bq show --project_id="$PROJECT_ID" "$PROJECT_ID:$DATASET" >/dev/null 2>&1; then
      info "Dataset already exists — resuming, skipping creation."
    else
      bq mk --project_id="$PROJECT_ID" --dataset --location=US "$PROJECT_ID:$DATASET" \
        || die "Dataset creation failed."
      info "Dataset created: $DATASET (location US)"
    fi
    if bq show --project_id="$PROJECT_ID" "$PROJECT_ID:$DATASET.$TABLE" >/dev/null 2>&1; then
      info "Table already exists — validating its schema."
      local schema_ok
      schema_ok="$(bq show --project_id="$PROJECT_ID" --format=json "$PROJECT_ID:$DATASET.$TABLE" 2>/dev/null \
        | python3 -c 'import sys,json
try:
    fields=json.load(sys.stdin)["schema"]["fields"]
    ok=len(fields)==1 and fields[0]["name"]=="data" and fields[0]["type"]=="STRING"
    print("OK" if ok else "MISMATCH:"+json.dumps(fields))
except Exception as e:
    print("UNPARSEABLE:"+str(e))' 2>/dev/null)"
      info "Existing table schema check: $schema_ok"
      if [[ "$schema_ok" != "OK" ]]; then
        warn "Table $DATASET.$TABLE exists but its schema is not exactly data:STRING, so Task 2's check would fail."
        warn "This is the script's only pause: recreating the table deletes it, and Task 2's check depends on it."
        local answer=""
        read -r -p "Type DELETE to delete and recreate the table with data:STRING, anything else to abort: " answer
        [[ "$answer" == "DELETE" ]] || die "Aborted by user. Fix the table schema manually, then rerun (the script resumes)."
        bq rm --project_id="$PROJECT_ID" -f -t "$PROJECT_ID:$DATASET.$TABLE" \
          || die "Table deletion failed."
        bq mk --project_id="$PROJECT_ID" --table "$PROJECT_ID:$DATASET.$TABLE" data:STRING \
          || die "Table recreation failed."
        info "Table recreated with data:STRING."
      else
        info "Schema is data:STRING — resuming, skipping creation."
      fi
    else
      bq mk --project_id="$PROJECT_ID" --table "$PROJECT_ID:$DATASET.$TABLE" data:STRING \
        || die "Table creation failed."
      info "Table created: $DATASET.$TABLE (data:STRING)"
    fi
  else
    info "BigQuery REST route: creating dataset/table if missing."
    rest_call GET "https://bigquery.googleapis.com/bigquery/v2/projects/$PROJECT_ID/datasets/$DATASET" >/dev/null \
      || rest_call POST "https://bigquery.googleapis.com/bigquery/v2/projects/$PROJECT_ID/datasets" \
           "{\"datasetReference\":{\"projectId\":\"$PROJECT_ID\",\"datasetId\":\"$DATASET\"},\"location\":\"US\"}" >/dev/null \
      || die "Dataset creation failed (REST route)."
    rest_call GET "https://bigquery.googleapis.com/bigquery/v2/projects/$PROJECT_ID/datasets/$DATASET/tables/$TABLE" >/dev/null \
      || rest_call POST "https://bigquery.googleapis.com/bigquery/v2/projects/$PROJECT_ID/datasets/$DATASET/tables" \
           "{\"tableReference\":{\"projectId\":\"$PROJECT_ID\",\"datasetId\":\"$DATASET\",\"tableId\":\"$TABLE\"},\"schema\":{\"fields\":[{\"name\":\"data\",\"type\":\"STRING\",\"mode\":\"NULLABLE\"}]}}" >/dev/null \
      || die "Table creation failed (REST route)."
    info "Dataset/table present via REST route (schema not re-validated on this route)."
  fi

  # ---- Task 3: Pub/Sub topic + default subscription -------------------
  log "Task 3: Pub/Sub topic $TOPIC"
  if gcloud pubsub topics describe "$TOPIC" --project="$PROJECT_ID" >/dev/null 2>&1; then
    info "Topic already exists — resuming, skipping creation."
  elif [[ "$PUBSUB_ROUTE" == "cli" ]]; then
    gcloud pubsub topics create "$TOPIC" --project="$PROJECT_ID" \
      || die "Topic creation failed (CLI route)."
    info "Topic created: $TOPIC"
  else
    info "Pub/Sub REST route: PUT topic."
    rest_call PUT "https://pubsub.googleapis.com/v1/projects/$PROJECT_ID/topics/$TOPIC" '{}' >/dev/null \
      || die "Topic creation failed (REST route)."
    info "Topic created via REST: $TOPIC"
  fi
  # The lab uses the console default "Add a default subscription".
  if gcloud pubsub subscriptions describe "$TOPIC-sub" --project="$PROJECT_ID" >/dev/null 2>&1; then
    info "Default subscription $TOPIC-sub already exists."
  else
    gcloud pubsub subscriptions create "$TOPIC-sub" --topic="$TOPIC" \
      --project="$PROJECT_ID" >/dev/null 2>&1 \
      && info "Default subscription created: $TOPIC-sub" \
      || warn "Could not create subscription $TOPIC-sub (Dataflow creates its own subscription from inputTopic; Task 3 checks the topic)."
  fi
  info "Subscriptions on topic now:"
  gcloud pubsub topics list-subscriptions "$TOPIC" --project="$PROJECT_ID" 2>&1 | head -n 10

  # ---- Task 4: Dataflow job -------------------------------------------
  log "Task 4: Dataflow job $JOB (route: $DATAFLOW_ROUTE)"
  local existing job_id="" existing_state=""
  existing="$(gcloud dataflow jobs list --region="$REGION" --project="$PROJECT_ID" \
    --filter="name=$JOB" --format='csv[no-heading](id,state)' 2>/dev/null | head -n 1)"
  if [[ -n "$existing" ]]; then
    job_id="${existing%%,*}"
    existing_state="${existing##*,}"
    info "Found existing job named $JOB: id=$job_id state=$existing_state"
  fi
  local existing_upper
  existing_upper="$(printf '%s' "$existing_state" | tr '[:lower:]' '[:upper:]')"
  if [[ "$existing_upper" == *RUNNING* || "$existing_upper" == *PENDING* || "$existing_upper" == *QUEUED* || "$existing_upper" == *UPDATING* ]]; then
    info "Job already active — resuming, skipping launch."
  else
    if [[ -n "$existing" ]]; then
      info "Existing job is in terminal state '$existing_state'; launching a fresh job with the lab name."
    fi
    case "$DATAFLOW_ROUTE" in
      classic-cli)
        info "Launching classic template: $CLASSIC_TEMPLATE"
        gcloud dataflow jobs run "$JOB" \
          --gcs-location "$CLASSIC_TEMPLATE" \
          --region="$REGION" --project="$PROJECT_ID" \
          --staging-location "gs://$PROJECT_ID/temp" \
          --parameters "inputTopic=projects/$PROJECT_ID/topics/$TOPIC,outputTableSpec=$PROJECT_ID:$DATASET.$TABLE" \
          || die "Dataflow launch failed (classic CLI route). See the error above; rerun to resume."
        ;;
      flex-cli)
        info "Launching flex template: $FLEX_TEMPLATE"
        gcloud dataflow flex-template run "$JOB" \
          --template-file-gcs-location "$FLEX_TEMPLATE" \
          --region="$REGION" --project="$PROJECT_ID" \
          --temp-location "gs://$PROJECT_ID/temp" \
          --parameters "inputTopic=projects/$PROJECT_ID/topics/$TOPIC,outputTableSpec=$PROJECT_ID:$DATASET.$TABLE" \
          || die "Dataflow launch failed (flex CLI route). See the error above; rerun to resume."
        ;;
      classic-rest)
        info "Launching classic template via REST templates:launch: $CLASSIC_TEMPLATE"
        rest_call POST \
          "https://dataflow.googleapis.com/v1b3/projects/$PROJECT_ID/locations/$REGION/templates:launch?gcsPath=$CLASSIC_TEMPLATE" \
          "{\"jobName\":\"$JOB\",\"parameters\":{\"inputTopic\":\"projects/$PROJECT_ID/topics/$TOPIC\",\"outputTableSpec\":\"$PROJECT_ID:$DATASET.$TABLE\"},\"environment\":{\"tempLocation\":\"gs://$PROJECT_ID/temp\"}}" \
          >/dev/null || die "Dataflow launch failed (REST route)."
        ;;
    esac
    job_id="$(gcloud dataflow jobs list --region="$REGION" --project="$PROJECT_ID" \
      --filter="name=$JOB" --format='value(id)' 2>/dev/null | head -n 1)"
    [[ -n "$job_id" ]] || die "Launch reported success but no job named $JOB was found in $REGION."
    info "Launched job id: $job_id"
  fi

  log "Waiting for the Dataflow job to reach RUNNING (bounded ${JOB_POLL_TIMEOUT}s)"
  poll_job_running "$job_id" \
    || die "Dataflow job did not reach RUNNING. Diagnostics are above; fix the cause and rerun — the script resumes."

  # ---- Task 5: publish + validate -------------------------------------
  log "Task 5: publish test message and validate BigQuery rows"
  publish_test_message || die "Publishing the test message failed."
  info "Published: {\"data\": \"73.4 F\"}"
  poll_bq_rows "$job_id" \
    || die "No rows landed in $DATASET.$TABLE within ${BQ_POLL_TIMEOUT}s. Diagnostics are above; the job is still running — rerun to resume polling."

  log "Validation query"
  bq query --project_id="$PROJECT_ID" --nouse_legacy_sql \
    "SELECT * FROM \`$PROJECT_ID.$DATASET.$TABLE\` LIMIT 5" || true

  log "Done ($SCRIPT_VERSION)"
  info "Bucket:  gs://$PROJECT_ID"
  info "Table:   $PROJECT_ID.$DATASET.$TABLE (data:STRING)"
  info "Topic:   projects/$PROJECT_ID/topics/$TOPIC"
  info "Job:     $JOB ($job_id) — left RUNNING on purpose; Tasks 4 and 5 check it."
  info "Now click 'Check my progress' for Tasks 1-5 in the lab panel."
}

# Run main only when executed, not when sourced (mock tests source this
# file and override the state-provider functions above).
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
