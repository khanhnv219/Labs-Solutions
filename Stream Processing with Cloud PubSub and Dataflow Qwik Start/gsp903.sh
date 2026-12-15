#!/bin/bash
# GSP903 - Stream Processing with Cloud Pub/Sub and Dataflow: Qwik Start
# Course: Create a Streaming Data Lake on Cloud Storage (course_templates/705)
# Lab guide: https://www.skills.google/focuses/18457 (Manual Last Updated
# November 24, 2026; Lab Last Tested April 15, 2026)
# Version marker: fix2-2026-12-15
#
# Task map (current guide):
#   Setup checkpoint: disable (--force) then enable the Dataflow API.
#   Task 1: bucket ${PROJECT_ID}-bucket, topic my-id, App Engine app,
#           scheduler publisher-job "* * * * *" message "Hello!",
#           run the scheduler job, sparse-clone python-docs-samples
#           pubsub/streaming-analytics, pip install in a venv.
#   Task 3: PubSubToGCS.py on DataflowRunner, window_size 2,
#           num_shards 2, worker_disk_type full pd-standard resource,
#           worker_machine_type e2-standard-2.
#   Task 4: observe the job; output files under gs://<bucket>/samples/.
#   Task 5 (cleanup): delete scheduler job, cancel Dataflow job,
#           delete topic, remove samples/temp files, delete bucket.
#           The script pauses before cleanup so Tasks 1-4 can be checked.
#
# Fixed lab values are hardcoded; Project ID is auto-detected; only
# REGION and ZONE are prompted (lab panel values). Reruns are
# resume-safe: existing resources are detected and skipped, an active
# Dataflow job is reused, and the Dataflow API bounce runs once.

MARKER="fix2-2026-12-15"
set -uo pipefail

echo "=== GSP903 Stream Processing with Cloud Pub/Sub and Dataflow ($MARKER) ==="

die()  { echo "[ERROR] $*" >&2; exit 1; }
warn() { echo "[WARN] $*" >&2; }
info() { echo "    $*"; }
step() { echo; echo "==> $*"; }

prompt_validated() {
  local var="$1" label="$2" regex="$3" example="$4" val=""
  while true; do
    read -r -p "Enter $label (copy from your lab panel, e.g. $example): " val
    if [[ "$val" =~ $regex ]]; then printf -v "$var" '%s' "$val"; export "$var"; return 0; fi
    echo "  Value '$val' does not match the expected format; copy it exactly from the lab panel."
  done
}

create_or_exists() {
  local label="$1"; shift
  local out rc
  out="$("$@" 2>&1)"; rc=$?
  if [ "$rc" -eq 0 ]; then info "$label: created."; return 0; fi
  if printf '%s' "$out" | grep -qi 'already exists\|ALREADY_EXISTS\|already a job\|409'; then
    info "$label: already exists (resume)."; return 0
  fi
  echo "$out" >&2
  return 1
}

normalize_state() {
  printf '%s' "$1" | head -n 1 | tr -d '[:space:]' | tr '[:lower:]' '[:upper:]' | sed 's/^JOB_STATE_//'
}

is_active_state() {
  case "$(normalize_state "$1")" in
    RUNNING|PENDING|QUEUED|UPDATING) return 0 ;;
    *) return 1 ;;
  esac
}

# ---------- project / panel values ----------
PROJECT_ID="$(gcloud config get-value project 2>/dev/null)"
[ -n "$PROJECT_ID" ] || PROJECT_ID="${DEVSHELL_PROJECT_ID:-}"
[ -n "$PROJECT_ID" ] || die "Could not auto-detect the Project ID. Run this in the lab Cloud Shell."
export PROJECT_ID
gcloud config set project "$PROJECT_ID" --quiet >/dev/null 2>&1 || true
info "Project ID (auto-detected): $PROJECT_ID"

REGION="${REGION:-$(gcloud config get-value compute/region 2>/dev/null)}"
if [[ "$REGION" =~ ^[a-z]{2,}-[a-z]+[0-9]+[a-z]?$ ]]; then
  info "Region (auto-detected; preset REGION=... to override): $REGION"
else
  prompt_validated REGION "Region" '^[a-z]{2,}-[a-z]+[0-9]+[a-z]?$' "us-central1"
fi
export REGION

ZONE="${ZONE:-$(gcloud config get-value compute/zone 2>/dev/null)}"
if [[ "$ZONE" =~ ^[a-z]{2,}-[a-z]+[0-9]+-[a-z]$ ]]; then
  info "Zone (auto-detected; preset ZONE=... to override): $ZONE"
else
  prompt_validated ZONE "Zone" '^[a-z]{2,}-[a-z]+[0-9]+-[a-z]$' "us-central1-a"
fi
export ZONE

case "$REGION" in
  us-central1)  AE_REGION="us-central" ;;
  europe-west1) AE_REGION="europe-west" ;;
  *)            AE_REGION="$REGION" ;;
esac

BUCKET_NAME="${PROJECT_ID}-bucket"
TOPIC_ID="my-id"
SCHEDULER_JOB="publisher-job"
MESSAGE_BODY="Hello!"
JOB_NAME="gsp903-streaming"
WORK_DIR="$HOME/gsp903-work"
PIPELINE_DIR="$WORK_DIR/python-docs-samples/pubsub/streaming-analytics"
STATE_FILE="$WORK_DIR/.gsp903-state"
mkdir -p "$WORK_DIR"

info "Bucket: gs://$BUCKET_NAME  Topic: $TOPIC_ID  AE region: $AE_REGION"

# ---------- APIs (check-first) ----------
step "Checking APIs"
for api in dataflow.googleapis.com pubsub.googleapis.com storage.googleapis.com cloudscheduler.googleapis.com appengine.googleapis.com; do
  state="$(gcloud services list --enabled --project="$PROJECT_ID" --filter="config.name=$api" --format='value(config.name)' 2>/dev/null | head -n 1)"
  if [ -n "$state" ]; then
    info "Already enabled: $api"
  else
    gcloud services enable "$api" --project="$PROJECT_ID" >/dev/null 2>&1 \
      && info "Enabled: $api" \
      || warn "Could not enable $api (student may lack permission; continuing)."
  fi
done

# ---------- Setup checkpoint: Dataflow API bounce (once) ----------
if [ -f "$STATE_FILE" ] && grep -q '^api_bounced=1' "$STATE_FILE"; then
  info "Dataflow API bounce already done in an earlier run; skipping (resume)."
else
  step "Setup checkpoint: disable then enable the Dataflow API"
  gcloud services disable dataflow.googleapis.com --project="$PROJECT_ID" --force 2>&1 | tail -n 2 || warn "Disable reported an error (see above); continuing to enable."
  gcloud services enable dataflow.googleapis.com --project="$PROJECT_ID" 2>&1 | tail -n 2 || warn "Enable reported an error (see above); continuing."
  echo "api_bounced=1" >> "$STATE_FILE"
  info "Dataflow API bounced. You can click Check my progress for the setup objective now."
fi

# ---------- Task 1: project resources ----------
step "Task 1: bucket, topic, App Engine app, scheduler job"
create_or_exists "Bucket gs://$BUCKET_NAME" gcloud storage buckets create "gs://$BUCKET_NAME" --project="$PROJECT_ID" \
  || die "Bucket creation failed (see stderr above)."
create_or_exists "Topic $TOPIC_ID" gcloud pubsub topics create "$TOPIC_ID" --project="$PROJECT_ID" \
  || die "Topic creation failed (see stderr above)."

if gcloud app describe --project="$PROJECT_ID" >/dev/null 2>&1; then
  info "App Engine app: already exists (resume)."
else
  create_or_exists "App Engine app ($AE_REGION)" gcloud app create --region="$AE_REGION" --project="$PROJECT_ID" \
    || warn "App Engine app creation failed (see stderr above); scheduler creation may still work if an app exists."
fi

create_or_exists "Scheduler job $SCHEDULER_JOB" gcloud scheduler jobs create pubsub "$SCHEDULER_JOB" \
  --schedule="* * * * *" --topic="$TOPIC_ID" --message-body="$MESSAGE_BODY" \
  --location="$REGION" --project="$PROJECT_ID" \
  || die "Scheduler job creation failed (see stderr above)."

info "Running the scheduler job once (retrying on RESOURCE_EXHAUSTED)..."
attempt=0
until gcloud scheduler jobs run "$SCHEDULER_JOB" --location="$REGION" --project="$PROJECT_ID" >/dev/null 2>&1; do
  attempt=$((attempt+1))
  [ "$attempt" -ge 5 ] && die "Scheduler job run failed after 5 attempts."
  warn "Scheduler run attempt $attempt failed; retrying in 15s..."
  sleep 15
done
info "Scheduler job run triggered."

# ---------- Task 1 (cont.): sample code ----------
step "Task 1 (cont.): sparse-clone python-docs-samples and install Beam"
if [ -f "$PIPELINE_DIR/PubSubToGCS.py" ]; then
  info "Sample code already present (resume)."
else
  cd "$WORK_DIR" || die "Cannot cd to $WORK_DIR"
  git clone --depth 1 --filter=blob:none --sparse https://github.com/GoogleCloudPlatform/python-docs-samples.git \
    || die "git clone failed."
  cd python-docs-samples || die "Cannot cd to python-docs-samples"
  git sparse-checkout set pubsub/streaming-analytics || die "sparse-checkout failed."
fi
cd "$PIPELINE_DIR" || die "Cannot cd to $PIPELINE_DIR"
if [ ! -x df-env/bin/python ]; then
  python3 -m venv df-env || die "venv creation failed."
  ./df-env/bin/pip install -q -U pip || true
  ./df-env/bin/pip install -q -U -r requirements.txt || die "pip install failed."
fi
./df-env/bin/python -c 'import apache_beam; print("apache_beam", apache_beam.__version__)' || die "apache_beam import failed."

# ---------- Dataflow identity + worker SA ----------
step "Dataflow service identity and worker service account"
ensure_dataflow_identity() {
  local track out rc
  for track in beta alpha ""; do
    out="$(gcloud ${track} services identity create --service=dataflow.googleapis.com --project="$PROJECT_ID" 2>&1)"; rc=$?
    if [ "$rc" -eq 0 ]; then info "Dataflow service identity ensured (gcloud ${track:-GA})."; return 0; fi
    if printf '%s' "$out" | grep -qi 'already exists'; then info "Dataflow service identity already exists."; return 0; fi
  done
  warn "Could not create the Dataflow service identity on any track; continuing (enabling the API usually auto-creates it)."
  return 1
}
ensure_dataflow_identity || true

PROJECT_NUMBER="$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)' 2>/dev/null | tr -d '[:space:]')"
WORKER_SA=""
if [ -n "$PROJECT_NUMBER" ]; then
  candidate="${PROJECT_NUMBER}-compute@developer.gserviceaccount.com"
  if gcloud iam service-accounts describe "$candidate" --project="$PROJECT_ID" >/dev/null 2>&1; then
    WORKER_SA="$candidate"
    info "Worker service account: $WORKER_SA (exists)"
  else
    warn "Compute Engine default SA $candidate not found; submitting without an explicit worker SA."
  fi
fi
SA_ARGS=()
[ -n "$WORKER_SA" ] && SA_ARGS+=("--service_account_email=$WORKER_SA")

dataflow_agent_ready() {
  local out rc
  out="$(gcloud projects get-iam-policy "$PROJECT_ID" --format='yaml(bindings)' 2>&1)"; rc=$?
  if [ "$rc" -ne 0 ]; then
    if [ -z "${AGENT_POLICY_WARNED:-}" ]; then
      AGENT_POLICY_WARNED=1
      warn "Could not read the project IAM policy; treating service agent state as unknown."
    fi
    return 2
  fi
  printf '%s' "$out" | grep -q 'dataflow-service-producer-prod'
}

poll_dataflow_agent() {
  local timeout="${1:-120}" start=$SECONDS rc
  while true; do
    dataflow_agent_ready; rc=$?
    if [ "$rc" -eq 0 ]; then info "Dataflow service agent binding visible (elapsed $((SECONDS-start))s)."; return 0; fi
    if [ "$rc" -eq 2 ]; then info "Service agent state unknown (policy unreadable); submitting without the propagation wait."; return 0; fi
    if (( SECONDS - start >= timeout )); then
      warn "Dataflow service agent binding not visible after ${timeout}s; submitting anyway (the FAILED-relaunch path covers slow propagation)."
      return 1
    fi
    info "Waiting for Dataflow service agent propagation... elapsed=$((SECONDS-start))s/${timeout}s"
    sleep 10
  done
}

# ---------- job discovery ----------
DF_REGION_FLAG="--region"
gcloud dataflow jobs list --help 2>&1 | grep -q -- '--region' || DF_REGION_FLAG="--location"

find_job_id() {
  # fix2 (live 15 Dec 2026): this gcloud's jobs list csv returns an
  # EMPTY createTime field, so comparing it against the submit-start
  # time skipped every row and the running job was never found. Skip
  # the time filter when createTime is empty, and exclude the known
  # previous job id ($2) so a stale FAILED job is still ignored.
  local min_time="${1:-}" exclude_id="${2:-}" rows rid rstate rtime best="" best_time=""
  rows="$(gcloud dataflow jobs list --project="$PROJECT_ID" "$DF_REGION_FLAG=$REGION" \
    --filter="name=$JOB_NAME" --format='csv[no-heading](id,state,createTime)' 2>/dev/null || true)"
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
  grep -oE 'Created job with id: \[[^]]+\]' dataflow-submit.log 2>/dev/null | tail -n 1 | sed 's/.*\[//; s/\]//'
}

job_state() {
  gcloud dataflow jobs describe "$1" "$DF_REGION_FLAG=$REGION" --project="$PROJECT_ID" \
    --format='value(currentState)' 2>/dev/null | head -n 1
}

print_job_diagnostics() {
  local jid="$1"
  echo "--- Dataflow job diagnostics ($jid) ---"
  gcloud dataflow jobs describe "$jid" "$DF_REGION_FLAG=$REGION" --project="$PROJECT_ID" 2>&1 | head -n 40
  echo "--- dataflow-submit.log (tail 30) ---"
  tail -n 30 dataflow-submit.log 2>/dev/null || true
  echo "--- Bucket listing ---"
  gcloud storage ls -r "gs://$BUCKET_NAME" 2>&1 | head -n 40 || true
}

submit_job() {
  local prev_job_id="${JOB_ID:-}"
  JOB_ID=""
  local submit_min_time
  submit_min_time="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  info "Submitting Dataflow job '$JOB_NAME' (window=2min, disk=pd-standard full resource, machine=e2-standard-2, worker SA: ${WORKER_SA:-default})..."
  nohup ./df-env/bin/python PubSubToGCS.py \
    --project="$PROJECT_ID" \
    --region="$REGION" \
    --runner=DataflowRunner \
    --job_name="$JOB_NAME" \
    --input_topic="projects/$PROJECT_ID/topics/$TOPIC_ID" \
    --output_path="gs://$BUCKET_NAME/samples/output" \
    --window_size=2 \
    --num_shards=2 \
    --temp_location="gs://$BUCKET_NAME/temp" \
    --staging_location="gs://$BUCKET_NAME/staging" \
    --worker_disk_type="compute.googleapis.com/projects/$PROJECT_ID/zones/$ZONE/diskTypes/pd-standard" \
    --machine_type=e2-standard-2 \
    --disk_size_gb=30 \
    --max_num_workers=2 \
    ${SA_ARGS[@]+"${SA_ARGS[@]}"} \
    > dataflow-submit.log 2>&1 &
  local submit_pid=$! start=$SECONDS deadline=$((SECONDS+300)) n=0
  info "Submitter PID=$submit_pid; log: $PIPELINE_DIR/dataflow-submit.log"
  while [ "$SECONDS" -lt "$deadline" ]; do
    n=$((n+1))
    JOB_ID="$(find_job_id "$submit_min_time" "$prev_job_id" || true)"
    [ -n "$JOB_ID" ] && break
    info "[$n] waiting for the Dataflow job id... elapsed=$((SECONDS-start))s/300s"
    if ! kill -0 "$submit_pid" 2>/dev/null; then
      JOB_ID="$(find_job_id "$submit_min_time" "$prev_job_id" || true)"
      [ -n "$JOB_ID" ] && break
      echo "--- dataflow-submit.log (tail) ---"; tail -n 50 dataflow-submit.log || true
      echo "Dataflow submitter exited before a job id appeared. See the log above." >&2
      return 1
    fi
    sleep 10
  done
  [ -n "$JOB_ID" ] || { echo "No job id appeared within 300s." >&2; return 1; }
  info "Dataflow job submitted: $JOB_ID"
  return 0
}

wait_running() {
  local start=$SECONDS deadline=$((SECONDS+600)) n=0 state norm
  while [ "$SECONDS" -lt "$deadline" ]; do
    n=$((n+1))
    state="$(job_state "$JOB_ID")"
    norm="$(normalize_state "$state")"
    info "[$n] job $JOB_ID state=$state (normalised: $norm) elapsed=$((SECONDS-start))s/600s"
    case "$norm" in
      RUNNING) LAST_STATE="$state"; return 0 ;;
      FAILED|CANCELLED|DRAINED|STOPPED|DONE) LAST_STATE="$state"; return 1 ;;
    esac
    sleep 15
  done
  LAST_STATE="$(job_state "$JOB_ID")"
  return 2
}

# ---------- Task 3: start the pipeline ----------
step "Task 3: start the Dataflow pipeline"
EXISTING_JOB_ID="$(find_job_id || true)"
EXISTING_STATE=""
[ -n "$EXISTING_JOB_ID" ] && EXISTING_STATE="$(job_state "$EXISTING_JOB_ID")"
JOB_ID="$EXISTING_JOB_ID"
RELAUNCHED=0
if [ -n "$EXISTING_JOB_ID" ] && is_active_state "$EXISTING_STATE"; then
  info "Reusing active Dataflow job $JOB_ID ($EXISTING_STATE); not submitting a duplicate (resume)."
else
  poll_dataflow_agent 120 || true
  if ! submit_job; then
    warn "First submission failed. Waiting 90s for service-agent propagation, then submitting once more..."
    sleep 90
    ensure_dataflow_identity || true
    poll_dataflow_agent 60 || true
    submit_job || die "Dataflow submission failed twice (see logs above)."
    RELAUNCHED=1
  fi
fi

step "Polling Dataflow job until RUNNING (bounded, ~10 min)"
wait_running; WAIT_RC=$?
if [ "$WAIT_RC" -eq 1 ] && [ "$(normalize_state "$LAST_STATE")" = "FAILED" ] && [ "$RELAUNCHED" -eq 0 ]; then
  print_job_diagnostics "$JOB_ID"
  warn "First job FAILED. Waiting 90s for service-agent propagation, then resubmitting once (no API bounce)..."
  sleep 90
  ensure_dataflow_identity || true
  poll_dataflow_agent 60 || true
  submit_job || die "Dataflow resubmission failed (see log above)."
  RELAUNCHED=1
  wait_running; WAIT_RC=$?
fi
if [ "$WAIT_RC" -ne 0 ]; then
  print_job_diagnostics "$JOB_ID"
  die "Dataflow job did not reach RUNNING (last state: ${LAST_STATE:-unknown}). See diagnostics above; re-run this script to resume."
fi
info "Dataflow job is RUNNING: $JOB_ID"

gcloud scheduler jobs run "$SCHEDULER_JOB" --location="$REGION" --project="$PROJECT_ID" --quiet >/dev/null 2>&1 \
  && info "Triggered the scheduler job again so fresh messages enter the running pipeline." \
  || warn "Scheduler re-run failed; the every-minute schedule still publishes."

# ---------- Task 4: observe output ----------
step "Task 4: wait for output files under gs://$BUCKET_NAME/samples/"
OUT_START=$SECONDS
OUT_DEADLINE=$((SECONDS+420))
OUTPUT_COUNT=0
while [ "$SECONDS" -lt "$OUT_DEADLINE" ]; do
  OUTPUT_COUNT="$(gcloud storage ls "gs://$BUCKET_NAME/samples/" 2>/dev/null | grep -c 'output' || true)"
  info "Output files so far: $OUTPUT_COUNT elapsed=$((SECONDS-OUT_START))s/420s"
  [ "$OUTPUT_COUNT" -gt 0 ] && break
  sleep 15
done
if [ "$OUTPUT_COUNT" -eq 0 ]; then
  print_job_diagnostics "$JOB_ID"
  die "No output files appeared within 420s. The job is still running; re-run this script to resume polling."
fi
gcloud storage ls -l "gs://$BUCKET_NAME/samples/"
FIRST_FILE="$(gcloud storage ls "gs://$BUCKET_NAME/samples/" | grep 'output' | head -n1)"
[ -n "$FIRST_FILE" ] && { echo "--- first output file: $FIRST_FILE ---"; gcloud storage cat "$FIRST_FILE" 2>/dev/null | head -n 5 || true; }

echo
echo "=== GSP903 pipeline verified ($MARKER) ==="
echo "Job:    $JOB_ID (RUNNING)"
echo "Output: gs://$BUCKET_NAME/samples/output* ($OUTPUT_COUNT file(s))"
echo
echo "Now click Check my progress for: Disable and re-enable the Dataflow API,"
echo "Create Project Resources, Start the cloud scheduler job, and"
echo "Start the pipeline and launch dataflow job."
echo
read -r -p "Press Enter ONLY after those checks pass, to run Task 5 cleanup (deletes scheduler job, cancels the Dataflow job, deletes topic and bucket): " _
echo "Continuing to cleanup as instructed."

# ---------- Task 5: cleanup ----------
step "Task 5: cleanup"
gcloud scheduler jobs delete "$SCHEDULER_JOB" --location="$REGION" --project="$PROJECT_ID" --quiet \
  && info "Scheduler job deleted." || warn "Scheduler job delete failed (may already be gone)."
gcloud dataflow jobs cancel "$JOB_ID" "$DF_REGION_FLAG=$REGION" --project="$PROJECT_ID" --quiet \
  && info "Dataflow job cancel requested." || warn "Dataflow job cancel failed (may already be terminal)."
gcloud pubsub topics delete "$TOPIC_ID" --project="$PROJECT_ID" --quiet \
  && info "Topic deleted." || warn "Topic delete failed (may already be gone)."
gcloud storage rm -r "gs://$BUCKET_NAME/samples/output*" 2>/dev/null && info "Output files removed." || warn "Output removal reported an error (files may already be gone)."
gcloud storage rm -r "gs://$BUCKET_NAME/temp/*" 2>/dev/null && info "Temp files removed." || warn "Temp removal reported an error (files may already be gone)."
gcloud storage buckets delete "gs://$BUCKET_NAME" --project="$PROJECT_ID" \
  && info "Bucket deleted." || warn "Bucket delete failed; remove remaining objects then delete the bucket."

echo
echo "=== GSP903 done ($MARKER) ==="
echo "Cleanup finished. The lab should now be complete."
