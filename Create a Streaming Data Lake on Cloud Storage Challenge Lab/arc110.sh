#!/bin/bash
# ARC110 - Create a Streaming Data Lake on Cloud Storage: Challenge Lab
# Version marker: fix8-2026-12-15
#
# Flow (per lab text, Manual Last Updated May 18, 2026; Lab Last Tested April 15, 2026):
#   Task 1: create a Pub/Sub topic (name is randomised per lab instance -> prompted).
#   Task 2: create an App Engine app, then a Cloud Scheduler job publishing to the
#           topic every minute (message body is randomised per instance -> prompted),
#           then start (run) the scheduler job.
#   Task 3: create a Cloud Storage bucket (name is randomised per instance -> prompted;
#           in known instances it is "<PROJECT_ID>-bucket").
#   Task 4: run a Dataflow streaming pipeline (python-docs-samples PubSubToGCS.py)
#           from the topic to the bucket, fixed window 2 minutes,
#           workerDiskType=pd-standard, workerMachineType=e2-standard-2,
#           then check the output files written in Cloud Storage.
#   Lab note: disable and enable the Dataflow API before executing the pipeline.
#
# Fixed values hardcoded from the lab text: schedule "* * * * *", window 2 minutes,
# workerDiskType pd-standard, workerMachineType e2-standard-2, output prefix
# gs://<BUCKET>/samples/output, num_shards 2, scheduler job name "publisher-job"
# (the lab does not name the job; "publisher-job" matches the GSP903 guided lab).
# Project ID is auto-detected from gcloud config and printed.
# Prompted (instance-randomised, not reliably detectable): REGION, TOPIC, MESSAGE, BUCKET.
# You may preset any of REGION/TOPIC/MESSAGE/BUCKET as environment variables to skip prompts.
#
# Resume-safe: existing topic / App Engine app / scheduler job / bucket / running
# Dataflow job are detected and reused; nothing healthy is recreated.
# No pauses: this lab has no check-blocking delete and no manual console step,
# so the script runs straight through. It deliberately leaves the Dataflow job
# RUNNING and the scheduler job enabled so Task 4's check can pass.
#
# Sink is Cloud Storage (data lake), NOT BigQuery.
#
# fix2 (B3 audit, GSP380 lessons): Dataflow job states are normalised
# (trim/uppercase/strip JOB_STATE_) before every comparison, with
# STOPPED/DRAINED/DONE terminal in both polls; ALREADY_EXISTS on topic/
# bucket/app/scheduler create is a resume success (REST 409 likewise,
# real stderr printed); the Dataflow region-flag spelling is detected
# from --help (plural first) with an immediate flip retry; existing-job
# detection scans every job with the lab name and picks an active one
# (so the Dataflow API is never bounced under a running job); the
# submitter poll and both bounded polls print elapsed progress.
#
# fix3 (2026-12-15, ARC106 live lessons): the Dataflow service identity
# is created via the beta/alpha track (GA gcloud in labs rejects
# `services identity`), its serviceAgent binding is read back with a
# bounded propagation poll before submitting, the Beam submit passes
# --service_account_email explicitly (Compute default SA, verified
# exists and enabled), the job id is discovered via `jobs list` by
# name with real Beam log shapes as fallback (fix2 grepped
# 'job-[a-z0-9]+', which matches no Dataflow job id or Beam log line),
# a first FAILED job (the service-agent propagation race ARC106 hit:
# job FAILED in 18s, same launch succeeded minutes later) waits 90s
# and resubmits once automatically, and the lab-directed Dataflow API
# disable/enable cycle runs only on the first run (no job exists yet)
# so a rerun never resets agent propagation under a fresh job.

set -uo pipefail

MARKER="fix8-2026-12-15"
echo "=== ARC110 arc110.sh ${MARKER} ==="

# ---------------------------------------------------------------- helpers ---
die() { echo "ERROR: $*" >&2; exit 1; }
warn() { echo "WARNING: $*" >&2; }
step() { echo; echo "--- $* ---"; }

# === B3 helpers begin (mock-testable: extract this block and source it) ===
# Normalise a state string before comparing: trim, uppercase, strip the
# JOB_STATE_ enum prefix (gcloud value(state) returns human case like
# Running/Done while scripts compare JOB_STATE_RUNNING -- GSP380 fix4).
normalize_state() {
  printf '%s' "$1" | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' \
    | tr '[:lower:]' '[:upper:]' | sed 's/^JOB_STATE_//'
}
# is_active_state RAWSTATE : true for RUNNING/PENDING/QUEUED/UPDATING
# after normalisation (accepts both JOB_STATE_RUNNING and Running).
is_active_state() {
  case "$(normalize_state "$1")" in
    RUNNING|PENDING|QUEUED|UPDATING) return 0 ;;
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
    echo "$label: ALREADY_EXISTS -- treating as resume success, continuing."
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
        echo "$label: succeeded after flag-spelling flip."
        return 0
      fi
    fi
  fi
  return 1
}
# === B3 helpers end ===

# prompt_value VARNAME "label" "regex" "hint"
prompt_value() {
  local var="$1" label="$2" regex="$3" hint="$4" val=""
  if [ -n "${!var:-}" ]; then
    val="${!var}"
    echo "${var} preset from environment: ${val}"
  else
    echo "Copy ${label} exactly from your lab task text. ${hint}"
    while true; do
      read -r -p "Enter ${var}: " val || die "No input received for ${var}."
      [ -n "${val}" ] || { echo "Empty value, try again."; continue; }
      if [[ "${val}" =~ ${regex} ]]; then break; fi
      echo "Value '${val}' does not look valid for ${var}, try again."
    done
  fi
  [[ "${val}" =~ ${regex} ]] || die "${var}='${val}' failed validation."
  printf -v "${var}" '%s' "${val}"
  export "${var}"
}

# api_enabled SERVICE -> 0 if listed enabled
api_enabled() {
  gcloud services list --enabled --project="${PROJECT_ID}" \
    --format="value(config.name)" 2>/dev/null | grep -qx "$1"
}

# ensure_api SERVICE : check-first, warn-and-continue on permission errors
ensure_api() {
  local svc="$1"
  if api_enabled "${svc}"; then
    echo "API already enabled: ${svc}"
    return 0
  fi
  echo "Enabling API: ${svc}"
  if ! gcloud services enable "${svc}" --project="${PROJECT_ID}" --quiet 2>&1; then
    if api_enabled "${svc}"; then
      warn "Enable call for ${svc} errored but the API is enabled; continuing."
    else
      warn "Could not enable ${svc} (student accounts often lack permission). Continuing; later steps will surface a clear error if the API is truly off."
    fi
  fi
}


# === fix3 helpers begin (mock-testable) ===
# Dataflow service identity: in lab gcloud builds the GA track has no
# `services identity` command (ARC106 live, 2026-12-15: "Invalid choice:
# 'identity'" on GA, beta worked). Try beta, then alpha, then GA.
ensure_dataflow_identity() {
  local track out rc
  for track in beta alpha ""; do
    out="$(gcloud ${track} services identity create --service=dataflow.googleapis.com --project="${PROJECT_ID}" 2>&1)"; rc=$?
    if (( rc == 0 )); then
      echo "Dataflow service identity ensured (gcloud ${track:-GA} services identity create)."
      return 0
    fi
    if grep -qiE 'already exists|ALREADY_EXISTS' <<<"$out"; then
      echo "Dataflow service identity already exists (gcloud ${track:-GA})."
      return 0
    fi
    echo "gcloud ${track:-GA} services identity create failed: $(printf '%s' "$out" | head -n 2)" >&2
  done
  warn "Could not create the Dataflow service identity on any track; continuing (enabling the API usually auto-creates it)."
  return 1
}
# dataflow_agent_ready: true when the project policy shows the Dataflow
# service agent binding (Google auto-grants roles/dataflow.serviceAgent
# to service-<number>@dataflow-service-producer-prod... on identity
# creation; ARC106 live read-back showed exactly that binding).
dataflow_agent_ready() {
  # fix5: surface getIamPolicy failures once; a denied policy read is
  # "unknown", not "agent missing" (live 15 Dec 2026: binding never
  # visible across two runs while submits reached the Dataflow API).
  local out rc
  out="$(gcloud projects get-iam-policy "${PROJECT_ID}" --format='yaml(bindings)' 2>&1)"; rc=$?
  if [ "${rc}" -ne 0 ]; then
    if [ -z "${AGENT_POLICY_WARNED:-}" ]; then
      AGENT_POLICY_WARNED=1
      warn "Could not read the project IAM policy (rc=${rc}): $(printf '%s' "${out}" | head -n 2)"
      warn "Treating Dataflow service agent state as unknown; the submit + relaunch path covers propagation."
    fi
    return 2
  fi
  printf '%s' "${out}" | grep -q 'dataflow-service-producer-prod'
}
# poll_dataflow_agent TIMEOUT_S: bounded propagation wait, elapsed printed.
poll_dataflow_agent() {
  local timeout="${1:-120}" start=${SECONDS} rc
  while true; do
    dataflow_agent_ready; rc=$?
    if [ "${rc}" -eq 0 ]; then
      echo "Dataflow service agent binding visible (elapsed $((SECONDS-start))s)."
      return 0
    fi
    if [ "${rc}" -eq 2 ]; then
      echo "Dataflow service agent state unknown (policy unreadable); submitting without the propagation wait."
      return 0
    fi
    if (( SECONDS - start >= timeout )); then
      warn "Dataflow service agent binding not visible after ${timeout}s; submitting anyway (the FAILED-relaunch path covers slow propagation)."
      return 1
    fi
    echo "Waiting for Dataflow service agent propagation... elapsed=$((SECONDS-start))s/${timeout}s"
    sleep 10
  done
}
# parse_job_id_from_log FILE: Beam (Python) logs "Created job with id:
# [<id>]" and later "Job <id> is in state <state>"; Dataflow job ids look
# like 2026-12-15_05_42_07-142031893520004727. The fix2 pattern
# 'job-[a-z0-9]+' matches none of these (verified against Beam/Airflow
# JOB_ID_PATTERN, 2026-12-15), so parse all three real shapes.
parse_job_id_from_log() {
  local f="$1" id=""
  [ -f "$f" ] || return 1
  id="$(grep -oE 'Created job with id: \[[^]]+\]' "$f" 2>/dev/null | head -n1 | sed -E 's/.*\[([^]]+)\].*/\1/' || true)"
  [ -n "$id" ] && { printf '%s' "$id"; return 0; }
  id="$(grep -oE 'Job [0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9_]+-[0-9]+ is in state' "$f" 2>/dev/null | head -n1 | awk '{print $2}' || true)"
  [ -n "$id" ] && { printf '%s' "$id"; return 0; }
  id="$(grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}_[0-9]{2}_[0-9]{2}-[0-9]+' "$f" 2>/dev/null | head -n1 || true)"
  [ -n "$id" ] && { printf '%s' "$id"; return 0; }
  return 1
}
# find_job_id: primary route is the Dataflow API by job name (active job
# first, else newest by createTime); log parsing is only a fallback.
find_job_id() {
  # fix7 (live 15 Dec 2026): during a resubmit the old FAILED job was
  # returned instantly while the new submitter was still uploading, so
  # the script died on the stale job. With $1 = submit-start ISO time,
  # jobs created before it are ignored entirely.
  # fix8 (live 15 Dec 2026, GSP903): this gcloud's jobs list csv
  # returns an EMPTY createTime, so the fix7 time filter skipped
  # every row. Skip the filter when createTime is empty and exclude
  # the known previous job id ($2) instead.
  local min_time="${1:-}" exclude_id="${2:-}" rows rid rstate rtime best="" best_time=""
  if cli_has "gcloud dataflow jobs list" "region"; then
    rows="$(gcloud dataflow jobs list --project="${PROJECT_ID}" "${DF_REGION_FLAG}=${REGION}" \
      --filter="name=${JOB_NAME}" --format='csv[no-heading](id,state,createTime)' 2>/dev/null || true)"
    if [ -n "$rows" ]; then
      while IFS=, read -r rid rstate rtime; do
        [ -n "$rid" ] || continue
        [ -n "$exclude_id" ] && [ "$rid" = "$exclude_id" ] && continue
        if [ -n "$min_time" ] && [ -n "$rtime" ] && [[ "$rtime" < "$min_time" ]]; then continue; fi
        if is_active_state "$rstate"; then printf '%s' "$rid"; return 0; fi
        if [ -z "$best" ] || [[ "$rtime" > "$best_time" ]]; then best="$rid"; best_time="$rtime"; fi
      done <<<"$rows"
      [ -n "$best" ] && { printf '%s' "$best"; return 0; }
      [ -n "$min_time" ] && return 1
    fi
  fi
  parse_job_id_from_log "dataflow-submit.log"
}
# === fix3 helpers end ===

# cli_has "gcloud ..." "grep-pattern" : checks help output of a subcommand
cli_has() {
  local cmd="$1" pat="$2"
  # shellcheck disable=SC2086
  ${cmd} --help 2>/dev/null | grep -q -- "${pat}"
}

# ------------------------------------------------------------ project id ---
step "Project detection"
command -v gcloud >/dev/null 2>&1 || die "gcloud CLI not found. Run this in Cloud Shell."
PROJECT_ID="$(gcloud config get-value project 2>/dev/null | tr -d '[:space:]')"
[ -n "${PROJECT_ID}" ] || PROJECT_ID="${DEVSHELL_PROJECT_ID:-${GOOGLE_CLOUD_PROJECT:-}}"
if [ -z "${PROJECT_ID}" ]; then
  read -r -p "Project ID could not be auto-detected. Enter PROJECT_ID: " PROJECT_ID \
    || die "No project ID provided."
fi
[ -n "${PROJECT_ID}" ] || die "Project ID is empty."
export PROJECT_ID
gcloud config set project "${PROJECT_ID}" --quiet >/dev/null 2>&1 || true
echo "PROJECT_ID=${PROJECT_ID}"

# Region hint from project metadata (lab text wins if they differ)
META_ZONE="$(gcloud compute project-info describe --project="${PROJECT_ID}" \
  --format='value(commonInstanceMetadata.items[google-compute-default-zone])' 2>/dev/null || true)"
META_REGION=""
[ -n "${META_ZONE}" ] && META_REGION="$(echo "${META_ZONE}" | cut -d'-' -f1-2)"
[ -n "${META_REGION}" ] && echo "Project metadata default region (hint only): ${META_REGION}"

# --------------------------------------------------- instance-randomised ---
step "Lab-instance values (copy from your task text)"
prompt_value REGION "the region in 'Create all resources in the ___ region'" \
  '^[a-z]+-[a-z]+[0-9]+$' "Example seen in one instance: us-east4."
if [ -n "${META_REGION}" ] && [ "${META_REGION}" != "${REGION}" ]; then
  warn "Lab-text REGION (${REGION}) differs from project metadata region (${META_REGION}). Using the lab-text value."
fi
prompt_value TOPIC "the topic name in Task 1 ('create a Pub/Sub topic called ___')" \
  '^[A-Za-z][A-Za-z0-9._~+%-]{2,254}$' "Example seen in one instance: topic1."
prompt_value MESSAGE "the message body in Task 2 ('Message body: ___')" \
  '^.+$' "Example seen in one instance: Hello World!"
prompt_value BUCKET "the bucket name in Task 3 (without gs://)" \
  '^[a-z0-9][a-z0-9._-]{1,61}[a-z0-9]$' "In known instances it is ${PROJECT_ID}-bucket; copy the exact name from Task 3."
prompt_value ZONE "the zone in your lab setup panel" \
  '^[a-z]+-[a-z]+[0-9]+-[a-z]$' "Example seen in one instance: us-east4-c. Used to build the worker disk type resource Task 4 requires."
echo "REGION=${REGION} TOPIC=${TOPIC} BUCKET=${BUCKET}"
echo "MESSAGE=${MESSAGE}"

SCHEDULER_JOB="publisher-job"
SCHEDULE="* * * * *"
WINDOW_MINUTES=2
NUM_SHARDS=2
# fix6: Task 4 REQUIRES workerDiskType pd-standard + workerMachineType
# e2-standard-2 (lab text read live 15 Dec 2026), so both options are
# passed; the disk type uses the full Compute resource form because
# Dataflow v1b3 rejects the bare "pd-standard" prefix.
WORKER_MACHINE_TYPE="e2-standard-2"
WORKER_DISK_TYPE="compute.googleapis.com/projects/${PROJECT_ID}/zones/${ZONE}/diskTypes/pd-standard"
OUTPUT_PREFIX="gs://${BUCKET}/samples/output"
JOB_NAME="arc110-streaming"

# ------------------------------------------------------- CLI capability ---
step "CLI capability checks (REST fallback is printed when a route is missing)"
USE_GCLOUD_STORAGE=0
if cli_has "gcloud storage buckets create" "gs://"; then
  USE_GCLOUD_STORAGE=1; echo "Route: gcloud storage buckets create"
elif command -v gsutil >/dev/null 2>&1; then
  echo "Route: gsutil mb (gcloud storage buckets create not available in this CLI)"
else
  die "Neither 'gcloud storage buckets create' nor gsutil is available."
fi

USE_GCLOUD_PUBSUB=0
if cli_has "gcloud pubsub topics create" "TOPIC"; then
  USE_GCLOUD_PUBSUB=1; echo "Route: gcloud pubsub topics create"
else
  echo "Route: Pub/Sub REST API (gcloud pubsub topics create not available)"
fi

USE_GCLOUD_SCHEDULER=0
if cli_has "gcloud scheduler jobs create pubsub" "message-body"; then
  USE_GCLOUD_SCHEDULER=1; echo "Route: gcloud scheduler jobs create pubsub"
else
  echo "Route: Cloud Scheduler REST API (gcloud scheduler jobs create pubsub not available)"
fi

DF_REGION_FLAG="--region"   # runtime-detected from --help (fix2)
if flag_present --regions gcloud dataflow jobs list; then DF_REGION_FLAG="--regions";
elif flag_present --region gcloud dataflow jobs list; then DF_REGION_FLAG="--region"; fi
cli_has "gcloud dataflow jobs list" "region" \
  && echo "Route: gcloud dataflow jobs list/describe for polling (region flag detected from --help: ${DF_REGION_FLAG})" \
  || warn "gcloud dataflow jobs commands look unavailable; polling will fall back to log + GCS output checks."

rest_token() { gcloud auth print-access-token 2>/dev/null; }

# ------------------------------------------------------------------ APIs ---
step "APIs (lab requires: disable then enable the Dataflow API before the pipeline)"
# Resume guard: never bounce the Dataflow API under a job that is already running.
EXISTING_JOB_ID=""
EXISTING_JOB_STATE=""
if cli_has "gcloud dataflow jobs list" "region"; then
  # Scan EVERY job with the lab name (fix2): the first row can be an old
  # terminal job while a newer RUNNING job exists, and the API must
  # never be bounced under a running job.
  EXISTING_ROWS="$(gcloud dataflow jobs list --project="${PROJECT_ID}" "${DF_REGION_FLAG}=${REGION}" \
    --filter="name=${JOB_NAME}" --format='csv[no-heading](id,state,createTime)' 2>/dev/null || true)"
  if [ -n "${EXISTING_ROWS}" ]; then
    echo "Existing Dataflow jobs named ${JOB_NAME} (id,state,createTime):"
    printf '%s\n' "${EXISTING_ROWS}" | sed 's/^/  /'
    EXISTING_JOB_TIME=""
    while IFS=, read -r rid rstate rtime; do
      [ -n "${rid}" ] || continue
      if is_active_state "${rstate}"; then
        EXISTING_JOB_ID="${rid}"; EXISTING_JOB_STATE="${rstate}"; EXISTING_JOB_TIME="${rtime}"
        break
      fi
      # No active job: keep the newest terminal one (aggregation lesson).
      if [ -z "${EXISTING_JOB_ID}" ] || [[ "${rtime}" > "${EXISTING_JOB_TIME}" ]]; then
        EXISTING_JOB_ID="${rid}"; EXISTING_JOB_STATE="${rstate}"; EXISTING_JOB_TIME="${rtime}"
      fi
    done <<<"${EXISTING_ROWS}"
    echo "Selected existing Dataflow job ${EXISTING_JOB_ID} state=${EXISTING_JOB_STATE:-unknown}"
  fi
fi

if [ -n "${EXISTING_JOB_ID}" ]; then
    echo "A Dataflow job already exists (${EXISTING_JOB_ID}, ${EXISTING_JOB_STATE:-unknown}); skipping the Dataflow API disable/enable cycle (fix3: bounce only on the first run, so a rerun never resets service-agent propagation)."
else
    if api_enabled dataflow.googleapis.com; then
      echo "Disabling dataflow.googleapis.com (lab-directed)..."
      gcloud services disable dataflow.googleapis.com --project="${PROJECT_ID}" --force --quiet 2>&1 \
        || warn "Disable call errored; continuing to the enable step."
      sleep 10
    else
      echo "dataflow.googleapis.com is not enabled yet; nothing to disable."
    fi
fi
ensure_api dataflow.googleapis.com
ensure_dataflow_identity || true
ensure_api pubsub.googleapis.com
ensure_api cloudscheduler.googleapis.com
ensure_api appengine.googleapis.com
ensure_api storage.googleapis.com

# ------------------------------------------------------------ Task 1 -------
step "Task 1: Pub/Sub topic '${TOPIC}'"
topic_exists() {
  gcloud pubsub topics describe "${TOPIC}" --project="${PROJECT_ID}" >/dev/null 2>&1
}
if topic_exists; then
  echo "Topic already exists (resume): projects/${PROJECT_ID}/topics/${TOPIC}"
elif [ "${USE_GCLOUD_PUBSUB}" -eq 1 ]; then
  create_or_exists "Topic ${TOPIC}" gcloud pubsub topics create "${TOPIC}" --project="${PROJECT_ID}" \
    || die "Failed to create Pub/Sub topic ${TOPIC} (see stderr above)."
else
  TOKEN="$(rest_token)"; [ -n "${TOKEN}" ] || die "Could not get an access token for the Pub/Sub REST fallback."
  RESP="$(curl -sS -X PUT -H "Authorization: Bearer ${TOKEN}" -H "Content-Type: application/json" -d '{}' \
    -w $'\n%{http_code}' \
    "https://pubsub.googleapis.com/v1/projects/${PROJECT_ID}/topics/${TOPIC}" 2>&1)" || die "Pub/Sub REST topic creation failed: ${RESP}"
  CODE="${RESP##*$'\n'}"
  case "${CODE}" in
    200|201) ;;
    409) echo "Topic ${TOPIC}: HTTP 409 ALREADY_EXISTS -- treating as resume success." ;;
    *) echo "${RESP}" >&2; die "Pub/Sub REST topic creation failed with HTTP ${CODE}." ;;
  esac
fi
gcloud pubsub topics describe "${TOPIC}" --project="${PROJECT_ID}" \
  --format='value(name)' 2>/dev/null | grep -q "${TOPIC}" \
  || die "Topic ${TOPIC} could not be read back after creation."
echo "Task 1 resource verified: projects/${PROJECT_ID}/topics/${TOPIC}"

# ------------------------------------------------------------ Task 3 -------
# Bucket before Task 2's scheduler run is harmless; Task 3 check only needs the bucket.
step "Task 3: Cloud Storage bucket 'gs://${BUCKET}' in ${REGION}"
bucket_exists() {
  if [ "${USE_GCLOUD_STORAGE}" -eq 1 ]; then
    gcloud storage buckets describe "gs://${BUCKET}" --project="${PROJECT_ID}" >/dev/null 2>&1
  else
    gsutil ls -b "gs://${BUCKET}" >/dev/null 2>&1
  fi
}
if bucket_exists; then
  echo "Bucket already exists (resume): gs://${BUCKET}"
elif [ "${USE_GCLOUD_STORAGE}" -eq 1 ]; then
  create_or_exists "Bucket gs://${BUCKET}" gcloud storage buckets create "gs://${BUCKET}" --project="${PROJECT_ID}" \
    --location="${REGION}" || die "Failed to create bucket gs://${BUCKET} (see stderr above)."
else
  create_or_exists "Bucket gs://${BUCKET}" gsutil mb -p "${PROJECT_ID}" -l "${REGION}" "gs://${BUCKET}" \
    || die "Failed to create bucket gs://${BUCKET} (see stderr above)."
fi
bucket_exists || die "Bucket gs://${BUCKET} could not be read back after creation."
echo "Task 3 resource verified: gs://${BUCKET}"

# ------------------------------------------------------------ Task 2 -------
step "Task 2: App Engine app + Cloud Scheduler job '${SCHEDULER_JOB}' (every minute)"
AE_LOCATION="$(gcloud app describe --project="${PROJECT_ID}" \
  --format='value(locationId)' 2>/dev/null || true)"
if [ -n "${AE_LOCATION}" ]; then
  echo "App Engine app already exists (resume), location=${AE_LOCATION}"
else
  case "${REGION}" in
    us-central1) AE_REGION="us-central" ;;
    europe-west1) AE_REGION="europe-west" ;;
    *) AE_REGION="${REGION}" ;;
  esac
  echo "Creating App Engine app in ${AE_REGION}..."
  create_or_exists "App Engine app" gcloud app create --project="${PROJECT_ID}" --region="${AE_REGION}" --quiet \
    || die "Failed to create the App Engine app (see stderr above)."
  AE_LOCATION="$(gcloud app describe --project="${PROJECT_ID}" \
    --format='value(locationId)' 2>/dev/null || true)"
  [ -n "${AE_LOCATION}" ] || AE_LOCATION="${AE_REGION}"
fi
# Cloud Scheduler jobs must live in the App Engine app's location.
SCHED_LOCATION="${AE_LOCATION}"
echo "Scheduler location (from App Engine app): ${SCHED_LOCATION}"

scheduler_describe() {
  gcloud scheduler jobs describe "${SCHEDULER_JOB}" --project="${PROJECT_ID}" \
    --location="${SCHED_LOCATION}" "$@" 2>/dev/null
}
if scheduler_describe >/dev/null; then
  echo "Scheduler job already exists (resume): ${SCHEDULER_JOB}"
  CURRENT_TOPIC="$(scheduler_describe --format='value(pubsubTarget.topicName)' || true)"
  CURRENT_BODY="$(scheduler_describe --format='value(pubsubTarget.data)' || true)"
  CURRENT_SCHEDULE="$(scheduler_describe --format='value(schedule)' || true)"
  echo "Existing job: schedule='${CURRENT_SCHEDULE}' topic='${CURRENT_TOPIC}'"
  EXPECTED_TOPIC="projects/${PROJECT_ID}/topics/${TOPIC}"
  # Accept both the full topic path and a bare topic name (fix2).
  TOPIC_OK=0
  case "${CURRENT_TOPIC}" in
    "${EXPECTED_TOPIC}"|"${TOPIC}"|*/topics/"${TOPIC}") TOPIC_OK=1 ;;
  esac
  if [ "${TOPIC_OK}" -ne 1 ] || [ "${CURRENT_SCHEDULE}" != "${SCHEDULE}" ]; then
    warn "Existing scheduler job does not match the lab values; updating it."
    gcloud scheduler jobs update pubsub "${SCHEDULER_JOB}" --project="${PROJECT_ID}" \
      --location="${SCHED_LOCATION}" --schedule="${SCHEDULE}" \
      --topic="${TOPIC}" --message-body="${MESSAGE}" --quiet \
      || die "Failed to update scheduler job ${SCHEDULER_JOB}."
  fi
  # Message body is base64 in the API; if the decoded body differs, update.
  DECODED_BODY="$(printf '%s' "${CURRENT_BODY}" | base64 -d 2>/dev/null || true)"
  if [ -n "${CURRENT_BODY}" ] && [ "${DECODED_BODY}" != "${MESSAGE}" ]; then
    warn "Existing scheduler message body differs from the lab text; updating it."
    gcloud scheduler jobs update pubsub "${SCHEDULER_JOB}" --project="${PROJECT_ID}" \
      --location="${SCHED_LOCATION}" --message-body="${MESSAGE}" --quiet \
      || die "Failed to update scheduler job message body."
  fi
elif [ "${USE_GCLOUD_SCHEDULER}" -eq 1 ]; then
  create_or_exists "Scheduler job ${SCHEDULER_JOB}" gcloud scheduler jobs create pubsub "${SCHEDULER_JOB}" --project="${PROJECT_ID}" \
    --location="${SCHED_LOCATION}" --schedule="${SCHEDULE}" \
    --topic="${TOPIC}" --message-body="${MESSAGE}" \
    || die "Failed to create scheduler job ${SCHEDULER_JOB} (see stderr above)."
else
  TOKEN="$(rest_token)"; [ -n "${TOKEN}" ] || die "Could not get an access token for the Scheduler REST fallback."
  BODY_B64="$(printf '%s' "${MESSAGE}" | base64 | tr -d '\n')"
  RESP="$(curl -sS -X POST -H "Authorization: Bearer ${TOKEN}" -H "Content-Type: application/json" \
    -w $'\n%{http_code}' \
    -d "{\"name\":\"projects/${PROJECT_ID}/locations/${SCHED_LOCATION}/jobs/${SCHEDULER_JOB}\",\"schedule\":\"${SCHEDULE}\",\"timeZone\":\"Etc/UTC\",\"pubsubTarget\":{\"topicName\":\"projects/${PROJECT_ID}/topics/${TOPIC}\",\"data\":\"${BODY_B64}\"}}" \
    "https://cloudscheduler.googleapis.com/v1/projects/${PROJECT_ID}/locations/${SCHED_LOCATION}/jobs" 2>&1)" || die "Scheduler REST job creation failed: ${RESP}"
  CODE="${RESP##*$'\n'}"
  case "${CODE}" in
    200|201) ;;
    409) echo "Scheduler job ${SCHEDULER_JOB}: HTTP 409 ALREADY_EXISTS -- treating as resume success." ;;
    *) echo "${RESP}" >&2; die "Scheduler REST job creation failed with HTTP ${CODE}." ;;
  esac
fi
scheduler_describe --format='value(name,schedule,state)' \
  || die "Scheduler job ${SCHEDULER_JOB} could not be read back."

echo "Starting (running) the scheduler job..."
RUN_OK=0
for attempt in 1 2 3 4 5 6; do
  if gcloud scheduler jobs run "${SCHEDULER_JOB}" --project="${PROJECT_ID}" \
       --location="${SCHED_LOCATION}" --quiet 2>&1; then
    RUN_OK=1; echo "Scheduler job run triggered (attempt ${attempt})."; break
  fi
  echo "Scheduler run attempt ${attempt} failed; retrying in 10s..."
  sleep 10
done
[ "${RUN_OK}" -eq 1 ] || warn "Could not trigger the scheduler job manually; it still fires every minute on schedule."
echo "Task 2 resources verified: App Engine app (${AE_LOCATION}) + scheduler job ${SCHEDULER_JOB}"

# ------------------------------------------------------------ Task 4 -------
step "Task 4: Dataflow streaming pipeline Pub/Sub -> Cloud Storage"
WORK_DIR="${HOME}/arc110-work"
mkdir -p "${WORK_DIR}"
cd "${WORK_DIR}" || die "Cannot cd to ${WORK_DIR}."
SAMPLES_DIR="${WORK_DIR}/python-docs-samples"
PIPELINE_DIR="${SAMPLES_DIR}/pubsub/streaming-analytics"

if [ -d "${PIPELINE_DIR}" ]; then
  echo "Reusing existing python-docs-samples checkout (resume): ${SAMPLES_DIR}"
else
  echo "Cloning python-docs-samples (sparse: pubsub/streaming-analytics)..."
  if git clone --depth 1 --filter=blob:none --sparse \
       https://github.com/GoogleCloudPlatform/python-docs-samples.git "${SAMPLES_DIR}" 2>/dev/null; then
    git -C "${SAMPLES_DIR}" sparse-checkout set pubsub/streaming-analytics 2>/dev/null || true
  fi
  if [ ! -d "${PIPELINE_DIR}" ]; then
    echo "Sparse clone did not yield the pipeline dir; falling back to a full clone..."
    rm -rf "${SAMPLES_DIR}"
    git clone --depth 1 https://github.com/GoogleCloudPlatform/python-docs-samples.git "${SAMPLES_DIR}" \
      || die "Failed to clone python-docs-samples."
  fi
fi
cd "${PIPELINE_DIR}" || die "Pipeline dir not found: ${PIPELINE_DIR}"
echo "Working directory: $(pwd)"

[ -f PubSubToGCS.py ] || die "PubSubToGCS.py not found in ${PIPELINE_DIR}."
# Runtime-verify the sample's argument surface before relying on it.
for arg in input_topic output_path window_size num_shards; do
  grep -q -- "--${arg}" PubSubToGCS.py \
    || die "PubSubToGCS.py does not define --${arg}; the sample changed. Inspect the file before continuing."
done
echo "PubSubToGCS.py argument surface verified: --input_topic --output_path --window_size --num_shards"
[ -f requirements.txt ] || die "requirements.txt not found in ${PIPELINE_DIR}."
echo "requirements.txt:"; cat requirements.txt

command -v python3 >/dev/null 2>&1 || die "python3 not found. Run this in Cloud Shell."
python3 --version
if [ ! -x df-env/bin/python ]; then
  python3 -m venv df-env || die "Failed to create the Python venv."
fi
./df-env/bin/pip install -U -r requirements.txt \
  || die "pip install of requirements.txt failed."
./df-env/bin/python -c "import apache_beam; print('apache_beam', apache_beam.__version__)" \
  || die "apache_beam is not importable after pip install."

job_state() {
  local out rc
  out="$(gcloud dataflow jobs describe "${JOB_ID}" --project="${PROJECT_ID}" \
    "${DF_REGION_FLAG}=${REGION}" --format='value(currentState)' 2>&1)"; rc=$?
  if (( rc != 0 )); then
    if grep -qiE 'unrecognized arguments|no such option|unknown flag' <<<"${out}"; then
      warn "jobs describe rejected ${DF_REGION_FLAG} (stderr: ${out}). Flipping the spelling and retrying immediately..."
      if [ "${DF_REGION_FLAG}" = "--region" ]; then DF_REGION_FLAG="--regions"; else DF_REGION_FLAG="--region"; fi
      out="$(gcloud dataflow jobs describe "${JOB_ID}" --project="${PROJECT_ID}" \
        "${DF_REGION_FLAG}=${REGION}" --format='value(currentState)' 2>&1)"; rc=$?
    fi
    (( rc == 0 )) || { warn "jobs describe failed: ${out}"; printf ''; return 0; }
  fi
  printf '%s' "${out}" | head -n1
}

print_job_diagnostics() {
  echo "--- Dataflow job diagnostics (${JOB_ID}) ---"
  gcloud dataflow jobs describe "${JOB_ID}" --project="${PROJECT_ID}" \
    "${DF_REGION_FLAG}=${REGION}" 2>&1 | head -n 80 || true
  echo "--- dataflow-submit.log (tail 30) ---"
  tail -n 30 dataflow-submit.log 2>/dev/null || true
  echo "--- Scheduler job ---"
  scheduler_describe 2>&1 | head -n 40 || true
  echo "--- Bucket listing ---"
  if [ "${USE_GCLOUD_STORAGE}" -eq 1 ]; then
    gcloud storage ls -r "gs://${BUCKET}" 2>&1 | head -n 40 || true
  else
    gsutil ls -r "gs://${BUCKET}" 2>&1 | head -n 40 || true
  fi
}

# Worker SA (fix3): Beam's DataflowRunner defaults to the Compute default
# SA implicitly; ARC106 failed with an implicit/default mismatch, so pass
# it explicitly after verifying it exists and is not disabled.
WORKER_SA=""
PROJECT_NUMBER="$(gcloud projects describe "${PROJECT_ID}" --format='value(projectNumber)' 2>/dev/null || true)"
if [ -n "${PROJECT_NUMBER}" ]; then
  CANDIDATE_SA="${PROJECT_NUMBER}-compute@developer.gserviceaccount.com"
  SA_DESC="$(gcloud iam service-accounts describe "${CANDIDATE_SA}" --project="${PROJECT_ID}" 2>&1 || true)"
  if grep -qiE 'disabled:[[:space:]]*true' <<<"${SA_DESC}"; then
    warn "Compute default SA ${CANDIDATE_SA} is disabled; submitting without an explicit worker SA."
  elif grep -q "${CANDIDATE_SA}" <<<"${SA_DESC}"; then
    WORKER_SA="${CANDIDATE_SA}"
    echo "Worker service account: ${WORKER_SA} (exists, enabled)"
  else
    warn "Could not verify worker SA ${CANDIDATE_SA} (describe output: $(printf '%s' "${SA_DESC}" | head -n 2)); submitting without an explicit worker SA."
  fi
else
  warn "Could not read the project number; submitting without an explicit worker SA."
fi
SA_ARGS=()
[ -n "${WORKER_SA}" ] && SA_ARGS+=("--service_account_email=${WORKER_SA}")

# submit_job: launch the Beam submitter in the background and discover the
# job id via the Dataflow API by name (log shapes as fallback). Sets the
# JOB_ID global; call it plainly, never inside $(...).
submit_job() {
  local prev_job_id="${JOB_ID:-}"
  JOB_ID=""
  echo "Submitting Dataflow job '${JOB_NAME}' (window=${WINDOW_MINUTES}min, disk=${WORKER_DISK_TYPE}, machine=${WORKER_MACHINE_TYPE}, worker SA: ${WORKER_SA:-default})..."
  # The sample's Pipeline context manager blocks on a streaming job, so submit
  # in the background and poll the Dataflow API + log for the job id/state.
  local submit_min_time
  submit_min_time="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  nohup ./df-env/bin/python PubSubToGCS.py \
    --project="${PROJECT_ID}" \
    --region="${REGION}" \
    --runner=DataflowRunner \
    --job_name="${JOB_NAME}" \
    --input_topic="projects/${PROJECT_ID}/topics/${TOPIC}" \
    --output_path="${OUTPUT_PREFIX}" \
    --window_size="${WINDOW_MINUTES}" \
    --num_shards="${NUM_SHARDS}" \
    --temp_location="gs://${BUCKET}/temp" \
    --staging_location="gs://${BUCKET}/staging" \
    --worker_disk_type="${WORKER_DISK_TYPE}" \
    --machine_type="${WORKER_MACHINE_TYPE}" \
    --disk_size_gb=30 \
    --max_num_workers=2 \
    ${SA_ARGS[@]+"${SA_ARGS[@]}"} \
    > dataflow-submit.log 2>&1 &
  SUBMIT_PID=$!
  echo "Submitter PID=${SUBMIT_PID}; log: ${PIPELINE_DIR}/dataflow-submit.log"
  local start=${SECONDS} deadline=$((SECONDS+300)) n=0
  while [ "${SECONDS}" -lt "${deadline}" ]; do
    n=$((n+1))
    JOB_ID="$(find_job_id "${submit_min_time}" "${prev_job_id}" || true)"
    [ -n "${JOB_ID}" ] && break
    echo "[${n}] waiting for the Dataflow job id (jobs list by name, log fallback)... elapsed=$((SECONDS-start))s/300s"
    if ! kill -0 "${SUBMIT_PID}" 2>/dev/null; then
      # Submitter exited: one last API check before giving up (fix3: an
      # exited submitter can still have created the job).
      JOB_ID="$(find_job_id "${submit_min_time}" "${prev_job_id}" || true)"
      [ -n "${JOB_ID}" ] && break
      echo "--- dataflow-submit.log (tail) ---"; tail -n 50 dataflow-submit.log || true
      echo "Dataflow submitter exited before a job id appeared. See the log above." >&2
      return 1
    fi
    sleep 10
  done
  if [ -z "${JOB_ID}" ]; then
    echo "--- dataflow-submit.log (tail) ---"; tail -n 50 dataflow-submit.log || true
    echo "No Dataflow job id appeared within 5 minutes." >&2
    return 1
  fi
  echo "Dataflow job submitted: ${JOB_ID}"
  return 0
}

# wait_running: poll until RUNNING (max ~10 min). Returns 0=RUNNING,
# 1=terminal state (LAST_STATE set), 2=timeout. Interval is overridable
# for mock tests via DF_POLL_INTERVAL.
LAST_STATE=""
wait_running() {
  local start=${SECONDS} deadline=$((SECONDS+600)) n=0 state norm
  while [ "${SECONDS}" -lt "${deadline}" ]; do
    n=$((n+1))
    state="$(job_state)"
    norm="$(normalize_state "${state}")"
    echo "[${n}] job ${JOB_ID} state=${state:-unknown} (normalised: ${norm:-none}) elapsed=$((SECONDS-start))s/600s"
    case "${norm}" in
      RUNNING) LAST_STATE="${state}"; return 0 ;;
      FAILED|CANCELLED|DRAINED|STOPPED|DONE) LAST_STATE="${state}"; return 1 ;;
    esac
    sleep "${DF_POLL_INTERVAL:-15}"
  done
  LAST_STATE="$(job_state)"
  return 2
}

# Resume: reuse an active job instead of submitting a duplicate.
JOB_ID="${EXISTING_JOB_ID}"
RELAUNCHED=0
if is_active_state "${EXISTING_JOB_STATE}"; then
    echo "Reusing active Dataflow job ${JOB_ID} (${EXISTING_JOB_STATE}); not submitting a duplicate (resume)."
else
    poll_dataflow_agent 120 || true
    if ! submit_job; then
      # fix5 (live 15 Dec 2026): submit died at workflow creation with
      # "Unable to get machine type information ... Http(403)" -- the
      # service agent's Compute permissions were still propagating.
      # Wait, re-ensure identity, and submit once more before dying.
      warn "First submission failed. Waiting 90s for service-agent propagation, then submitting once more..."
      sleep 90
      ensure_dataflow_identity || true
      poll_dataflow_agent 60 || true
      submit_job || die "Dataflow submission failed twice (see logs above)."
      RELAUNCHED=1
    fi
fi

# Bounded poll: job must reach RUNNING (max ~10 min per attempt).
step "Polling Dataflow job until RUNNING (bounded, ~10 min)"
wait_running; WAIT_RC=$?
if [ "${WAIT_RC}" -eq 1 ] && [ "$(normalize_state "${LAST_STATE}")" = "FAILED" ] && [ "${RELAUNCHED}" -eq 0 ]; then
  # ARC106 race: a job launched seconds after identity creation FAILED
  # with "service agent cannot access the worker SA"; the identical
  # launch succeeded minutes later once propagation finished.
  print_job_diagnostics
  warn "First job FAILED (${LAST_STATE}). Waiting 90s for service-agent propagation, then resubmitting once (no API bounce)..."
  sleep 90
  ensure_dataflow_identity || true
  poll_dataflow_agent 60 || true
  submit_job || die "Dataflow resubmission failed (see log above)."
  RELAUNCHED=1
  wait_running; WAIT_RC=$?
fi
if [ "${WAIT_RC}" -ne 0 ]; then
  print_job_diagnostics
  die "Dataflow job did not reach RUNNING (last state: ${LAST_STATE:-unknown}). See diagnostics above; re-run this script to resume."
fi
echo "Dataflow job is RUNNING: ${JOB_ID}"

# Make sure fresh messages flow into the now-running pipeline.
gcloud scheduler jobs run "${SCHEDULER_JOB}" --project="${PROJECT_ID}" \
  --location="${SCHED_LOCATION}" --quiet >/dev/null 2>&1 \
  && echo "Triggered the scheduler job again so fresh messages enter the running pipeline." \
  || warn "Scheduler re-trigger failed; the per-minute schedule still applies."

# Bounded poll: output files must land in Cloud Storage (max ~12 min).
# Files are named <output_path>-HH:MM-HH:MM-<shard> by the sample's WriteToGCS.
step "Polling Cloud Storage for output files (bounded, ~12 min)"
count_outputs() {
  if [ "${USE_GCLOUD_STORAGE}" -eq 1 ]; then
    gcloud storage ls "gs://${BUCKET}/samples/" 2>/dev/null | grep -c 'output' || true
  else
    gsutil ls "gs://${BUCKET}/samples/" 2>/dev/null | grep -c 'output' || true
  fi
}
OUTPUT_COUNT=0
OUT_START=${SECONDS}
for i in $(seq 1 48); do
  OUTPUT_COUNT="$(count_outputs)"
  OUTPUT_COUNT="${OUTPUT_COUNT:-0}"
  echo "[${i}/48] output files under gs://${BUCKET}/samples/: ${OUTPUT_COUNT} elapsed=$((SECONDS-OUT_START))s/720s"
  [ "${OUTPUT_COUNT}" -ge 1 ] && break
  # Fail fast if the job dies while we wait for files.
  STATE="$(job_state)"
  case "$(normalize_state "${STATE}")" in
    FAILED)
      if [ "${RELAUNCHED}" -eq 0 ]; then
        print_job_diagnostics
        warn "Job FAILED while waiting for output files. Waiting 90s for propagation, resubmitting once..."
        sleep 90
        ensure_dataflow_identity || true
        poll_dataflow_agent 60 || true
        submit_job || die "Dataflow resubmission failed (see log above)."
        RELAUNCHED=1
        wait_running || { print_job_diagnostics; die "Resubmitted Dataflow job did not reach RUNNING (last state: ${LAST_STATE:-unknown})."; }
        gcloud scheduler jobs run "${SCHEDULER_JOB}" --project="${PROJECT_ID}" --location="${SCHED_LOCATION}" --quiet >/dev/null 2>&1 || true
        OUT_START=${SECONDS}
      else
        print_job_diagnostics
        die "Dataflow job died (${STATE}) while waiting for output files."
      fi
      ;;
    CANCELLED|DRAINED|STOPPED|DONE)
      print_job_diagnostics
      die "Dataflow job died (${STATE}) while waiting for output files."
      ;;
  esac
  sleep 15
done
if [ "${OUTPUT_COUNT}" -lt 1 ]; then
  print_job_diagnostics
  die "No output files appeared in gs://${BUCKET}/samples/ within ~12 minutes. The job is left RUNNING; re-run this script to resume polling, and check 'Check my progress' for Task 4 after files land."
fi

echo "Output files in Cloud Storage:"
if [ "${USE_GCLOUD_STORAGE}" -eq 1 ]; then
  gcloud storage ls -l "gs://${BUCKET}/samples/"
  FIRST_FILE="$(gcloud storage ls "gs://${BUCKET}/samples/" | grep 'output' | head -n1)"
  echo "First output file content (head):"
  gcloud storage cat "${FIRST_FILE}" 2>/dev/null | head -n 5 || true
else
  gsutil ls -l "gs://${BUCKET}/samples/"
  FIRST_FILE="$(gsutil ls "gs://${BUCKET}/samples/" | grep 'output' | head -n1)"
  echo "First output file content (head):"
  gsutil cat "${FIRST_FILE}" 2>/dev/null | head -n 5 || true
fi

# --------------------------------------------------------------- finish ----
step "Done (${MARKER})"
echo "Project:        ${PROJECT_ID}"
echo "Region:         ${REGION}"
echo "Task 1 topic:   projects/${PROJECT_ID}/topics/${TOPIC}"
echo "Task 2 job:     ${SCHEDULER_JOB} @ ${SCHED_LOCATION}, schedule '${SCHEDULE}', message '${MESSAGE}'"
echo "Task 3 bucket:  gs://${BUCKET}"
echo "Task 4 job:     ${JOB_ID} (RUNNING), output ${OUTPUT_PREFIX}*, files=${OUTPUT_COUNT}"
echo
echo "Now click 'Check my progress' for Tasks 1-4 in the lab panel."
echo "Do NOT cancel the Dataflow job or pause the scheduler before Task 4 passes;"
echo "the checker expects a running streaming job with output files in the bucket."
echo "If a check fails, re-run this script: it resumes and skips finished tasks."
