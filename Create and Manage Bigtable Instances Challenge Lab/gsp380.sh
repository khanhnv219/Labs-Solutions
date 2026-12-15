#!/bin/bash
# GSP380 Create and Manage Bigtable Instances: Challenge Lab
# marker: fix6-2026-12-14
# Tasks: 1 instance+autoscaling | 2 tables+Dataflow imports+questions |
#        3 replication cluster c2 | 4 backup+restore | 5 delete all
# Resume-safe: rerun skips finished steps. Pauses once before Task 5 deletes.
set -u

INSTANCE="ecommerce-recommendations"
C1="ecommerce-recommendations-c1"
C2="ecommerce-recommendations-c2"
SRC_SESSIONS="gs://spls/gsp380/retail-engagements-sales-00000-of-00001"
SRC_RECS="gs://spls/gsp380/retail-recommendations-00000-of-00001"
BACKUP="PersonalizedProducts_7"
RESTORED="PersonalizedProducts_7_restored"

log()  { echo "[gsp380] $*"; }
warn() { echo "[gsp380][WARN] $*" >&2; }
die()  { echo "[gsp380][ERROR] $*" >&2; exit 1; }
# fix3: an already-existing resource is a resume success, never a fatal error
# (live failure 14/12: tables create returned ALREADY_EXISTS for SessionHistory
# on rerun and the script died). Every create captures stderr; ALREADY_EXISTS
# is printed and treated as "already there, continue".
is_already_exists() { # $1 = stderr file
  grep -qiE 'ALREADY_EXISTS|already exists' "$1"
}
show_stderr() { # $1 = stderr file
  [ -s "$1" ] && sed 's/^/ /' "$1" >&2
  return 0
}
# fix4: state strings vary by output format (live failure 14/12: `dataflow jobs
# list --format='value(state)'` returns human states like Done/Running while the
# script compared against JOB_STATE_DONE, so the poll loop never exited on a
# finished job). Normalize every state before comparing: trim, uppercase, strip
# any JOB_STATE_ prefix, so Done, DONE and JOB_STATE_DONE all match DONE.
norm_state() { # $1 raw state -> normalized state
  local v="$1"
  v="$(printf '%s' "$v" | tr -d '[:space:]' | tr '[:lower:]' '[:upper:]')"
  v="${v#JOB_STATE_}"
  printf '%s' "$v"
}

# ---------- CLI capability checks (subcommands/flags vary by SDK version) ----------
help_has() { # $1..$n-1 = command words, $n = flag/subcommand string to grep
  local needle="${!#}"; local cmd=("${@:1:$#-1}")
  "${cmd[@]}" --help 2>/dev/null | grep -q -- "$needle"
}
# fix2: some SDK versions spell the instance flag --instances on list commands
# (live failure 14/12: `instances tables list --instance=` rejected). Detect the
# spelling each subcommand actually accepts from its --help text.
detect_instance_flag() { # $@ = subcommand words; echoes --instances or --instance
  local help_out
  help_out="$("$@" --help 2>/dev/null)"
  if printf '%s' "$help_out" | grep -qE -- '--instances([^a-zA-Z0-9_-]|$)'; then echo "--instances"
  elif printf '%s' "$help_out" | grep -qE -- '--instance([^a-zA-Z0-9_-]|$)'; then echo "--instance"
  else echo "--instance"; fi
}
detect_all_instance_flags() {
  TABLES_LIST_FLAG="$(detect_instance_flag gcloud bigtable instances tables list)"
  TABLES_DESCRIBE_FLAG="$(detect_instance_flag gcloud bigtable instances tables describe)"
  TABLES_CREATE_FLAG="$(detect_instance_flag gcloud bigtable instances tables create)"
  TABLES_DELETE_FLAG="$(detect_instance_flag gcloud bigtable instances tables delete)"
  CLUSTERS_LIST_FLAG="$(detect_instance_flag gcloud bigtable clusters list)"
  CLUSTERS_DESCRIBE_FLAG="$(detect_instance_flag gcloud bigtable clusters describe)"
  CLUSTERS_CREATE_FLAG="$(detect_instance_flag gcloud bigtable clusters create)"
  CLUSTERS_UPDATE_FLAG="$(detect_instance_flag gcloud bigtable clusters update)"
  BACKUPS_DESCRIBE_FLAG="$(detect_instance_flag gcloud bigtable backups describe)"
  BACKUPS_CREATE_FLAG="$(detect_instance_flag gcloud bigtable backups create)"
  BACKUPS_DELETE_FLAG="$(detect_instance_flag gcloud bigtable backups delete)"
  log "CLI instance-flag spellings: tables-list=${TABLES_LIST_FLAG} tables-describe=${TABLES_DESCRIBE_FLAG} tables-create=${TABLES_CREATE_FLAG} tables-delete=${TABLES_DELETE_FLAG} clusters-list=${CLUSTERS_LIST_FLAG} clusters-describe=${CLUSTERS_DESCRIBE_FLAG} clusters-create=${CLUSTERS_CREATE_FLAG} clusters-update=${CLUSTERS_UPDATE_FLAG} backups-describe=${BACKUPS_DESCRIBE_FLAG} backups-create=${BACKUPS_CREATE_FLAG} backups-delete=${BACKUPS_DELETE_FLAG}"
}
check_cli() {
  command -v gcloud >/dev/null || die "gcloud not found. Run this in Cloud Shell."
  local ok=1
  for sub in "bigtable instances create" "bigtable instances describe" \
             "bigtable clusters create" "bigtable clusters update" \
             "bigtable instances tables create" "bigtable backups create" \
             "bigtable instances tables restore" "dataflow jobs run" \
             "dataflow jobs describe" "dataflow jobs list"; do
    if gcloud $sub --help >/dev/null 2>&1; then log "CLI OK: gcloud $sub";
    else warn "CLI MISSING: gcloud $sub"; ok=0; fi
  done
  if help_has gcloud bigtable instances create --edition; then
    EDITION_FLAG="--edition=ENTERPRISE"; log "CLI route: gcloud (with --edition=ENTERPRISE)"
  else
    EDITION_FLAG=""; warn "gcloud lacks --edition; creating without it (default edition)."
    warn "REST fallback if edition is rejected: POST https://bigtableadmin.googleapis.com/v2/projects/\$PROJECT_ID/instances with edition=ENTERPRISE, clusters[0].defaultStorageType=SSD (Authorization: Bearer \$(gcloud auth print-access-token))"
  fi
  [ "$ok" = "1" ] || warn "Some gcloud subcommands missing; script will stop at the first one it needs. REST base: https://bigtableadmin.googleapis.com/v2/projects/\$PROJECT_ID/instances/$INSTANCE"
  detect_all_instance_flags
}

# ---------- project / zone (panel values are authoritative) ----------
detect_project() {
  PROJECT_ID="$(gcloud config get-value project 2>/dev/null)"
  [ -z "$PROJECT_ID" ] && PROJECT_ID="${DEVSHELL_PROJECT_ID:-}"
  if [ -z "$PROJECT_ID" ]; then
    read -p "Project ID not detected. Copy it from the lab panel: " PROJECT_ID
  fi
  [ -n "$PROJECT_ID" ] || die "No project ID."
  gcloud config set project "$PROJECT_ID" >/dev/null 2>&1 || true
  log "Project ID: $PROJECT_ID"
}
valid_zone() { [[ "$1" =~ ^[a-z]+-[a-z]+[0-9]+-[a-z]$ ]]; }
detect_zone() {
  local detected
  detected="$(gcloud config get-value compute/zone 2>/dev/null)"
  [ -z "$detected" ] && detected="$(gcloud compute project-info describe --format='value(commonInstanceMetadata.items[google-compute-default-zone])' 2>/dev/null | tail -n1)"
  log "Detected zone: ${detected:-<none>}  <-- compare with Task 1 Region/Zone in the lab panel"
  while :; do
    read -p "Zone for cluster c1 (copy from Task 1 table; Enter = use detected '${detected:-none}'): " ZONE
    [ -z "$ZONE" ] && ZONE="$detected"
    valid_zone "$ZONE" && break
    warn "Zone must look like us-east1-c. Try again."
  done
  REGION="${ZONE%-*}"
  log "Using ZONE=$ZONE REGION=$REGION (panel Region must match $REGION)"
}
pick_zone2() {
  local picked=""
  picked="$(gcloud compute zones list --filter="region=($REGION) AND -name=($ZONE) AND status=UP" --format='value(name)' 2>/dev/null | head -n1)"
  log "Task 3 allows any available zone. Auto-picked replica zone: ${picked:-<none found>}"
  while :; do
    read -p "Zone for cluster c2 (Enter = use '${picked:-none}', or type another available zone): " ZONE2
    [ -z "$ZONE2" ] && ZONE2="$picked"
    if valid_zone "$ZONE2" && [ "$ZONE2" != "$ZONE" ]; then break; fi
    warn "Enter a valid zone different from $ZONE."
  done
  log "Using ZONE2=$ZONE2"
}

# ---------- APIs: check first, warn-and-continue on permission errors ----------
ensure_api() { # $1 = api
  if gcloud services list --enabled --filter="name:$1" --format='value(name)' 2>/dev/null | grep -q "$1"; then
    log "API already enabled: $1"; return 0
  fi
  log "Enabling API: $1"
  gcloud services enable "$1" --quiet 2>&1 | tail -n2 || warn "Could not enable $1 (student accounts often lack permission); continuing - it may already work."
}
restart_dataflow_api() {
  warn "Dataflow launch failed; restarting Dataflow API once (lab note) and retrying."
  gcloud services disable dataflow.googleapis.com --force --quiet 2>/dev/null || warn "disable failed; continuing"
  sleep 15
  gcloud services enable dataflow.googleapis.com --quiet 2>/dev/null || warn "enable failed; continuing"
  sleep 10
}

# ---------- bounded polls with diagnostics ----------
poll_instance_ready() { # $1 timeout secs
  local start=$SECONDS deadline=$((SECONDS + $1)) state=""
  while [ $SECONDS -lt $deadline ]; do
    state="$(gcloud bigtable instances describe "$INSTANCE" --format='value(state)' 2>/dev/null)"
    log "instance state: ${state:-<unknown>} (elapsed $((SECONDS-start))s, timeout $1s)"
    [ "$(norm_state "$state")" = "READY" ] && return 0
    sleep 15
  done
  warn "Instance not READY in $1s. Diagnostics:"
  gcloud bigtable instances describe "$INSTANCE" 2>&1 | tail -n 30
  gcloud bigtable clusters list "${CLUSTERS_LIST_FLAG}=$INSTANCE" 2>&1 | tail -n 20
  return 1
}
poll_cluster_ready() { # $1 cluster, $2 timeout
  local start=$SECONDS deadline=$((SECONDS + $2)) state=""
  while [ $SECONDS -lt $deadline ]; do
    state="$(gcloud bigtable clusters describe "$1" "${CLUSTERS_DESCRIBE_FLAG}=$INSTANCE" --format='value(state)' 2>/dev/null)"
    log "cluster $1 state: ${state:-<unknown>} (elapsed $((SECONDS-start))s, timeout $2s)"
    [ "$(norm_state "$state")" = "READY" ] && return 0
    sleep 15
  done
  warn "Cluster $1 not READY in $2s. Diagnostics:"
  gcloud bigtable clusters describe "$1" "${CLUSTERS_DESCRIBE_FLAG}=$INSTANCE" 2>&1 | tail -n 30
  return 1
}
job_state() { # $1 job name -> normalized state; reruns can leave several jobs
  # with the same name, so aggregate by priority instead of trusting list order:
  # any active job wins (wait for the newest import), then DONE, then failures.
  local states st
  states="$(gcloud dataflow jobs list --region="$REGION" --filter="name=$1" --format='value(state)' 2>/dev/null)"
  [ -z "$states" ] && return 0
  for st in $states; do
    case "$(norm_state "$st")" in
      RUNNING|PENDING|QUEUED|DRAINING|UPDATING) norm_state "$st"; return 0 ;;
    esac
  done
  for st in $states; do
    [ "$(norm_state "$st")" = "DONE" ] && { printf 'DONE'; return 0; }
  done
  norm_state "$(printf '%s' "$states" | head -n1)"
}
poll_job() { # $1 job name, $2 timeout
  local start=$SECONDS deadline=$((SECONDS + $2)) state=""
  while [ $SECONDS -lt $deadline ]; do
    state="$(job_state "$1")"
    log "job $1 state: ${state:-<not listed yet>} (elapsed $((SECONDS-start))s, timeout $2s)"
    case "$state" in
      DONE) log "job $1 DONE after $((SECONDS-start))s"; return 0 ;;
      FAILED|CANCELLED|DRAINED|STOPPED)
        warn "Job $1 ended as $state. Diagnostics:"
        gcloud dataflow jobs list --region="$REGION" --filter="name=$1" 2>&1 | tail -n 10
        warn "Open Dataflow > Jobs in Console for the error, fix, then rerun this script (resume-safe)."
        return 1 ;;
    esac
    sleep 30
  done
  warn "Job $1 not DONE in $2s (last state: ${state:-unknown}). Diagnostics:"
  gcloud dataflow jobs list --region="$REGION" --filter="name=$1" 2>&1 | tail -n 10
  return 1
}
poll_backup_ready() { # $1 timeout
  local start=$SECONDS deadline=$((SECONDS + $1)) state=""
  while [ $SECONDS -lt $deadline ]; do
    state="$(gcloud bigtable backups describe "$BACKUP" "${BACKUPS_DESCRIBE_FLAG}=$INSTANCE" --cluster="$C1" --format='value(state)' 2>/dev/null)"
    log "backup state: ${state:-<unknown>} (elapsed $((SECONDS-start))s, timeout $1s)"
    [ "$(norm_state "$state")" = "READY" ] && return 0
    sleep 15
  done
  warn "Backup not READY in $1s. Diagnostics:"
  gcloud bigtable backups describe "$BACKUP" "${BACKUPS_DESCRIBE_FLAG}=$INSTANCE" --cluster="$C1" 2>&1 | tail -n 20
  return 1
}
table_list_has() { # $1 = list output, $2 = table; accept full path or short name
  printf '%s\n' "$1" | grep -qxE "(projects/$PROJECT_ID/instances/$INSTANCE/tables/$2|$2)"
}
table_exists() { # $1 table; 0 = exists, 1 = not yet. CLI argument errors fail fast:
  # print real stderr, flip the list flag spelling once, then describe fallback.
  local out err rc
  err="$(mktemp)"
  if out="$(gcloud bigtable instances tables list "${TABLES_LIST_FLAG}=$INSTANCE" --format='value(name)' 2>"$err")"; then
    table_list_has "$out" "$1"; rc=$?
    rm -f "$err"; return $rc
  fi
  warn "tables list failed (flag ${TABLES_LIST_FLAG}); stderr:"; sed 's/^/ /' "$err" >&2
  if grep -qi 'unrecognized arguments' "$err"; then
    if [ "$TABLES_LIST_FLAG" = "--instances" ]; then TABLES_LIST_FLAG="--instance"; else TABLES_LIST_FLAG="--instances"; fi
    warn "switching tables-list flag to ${TABLES_LIST_FLAG} and retrying immediately (no 300s poll on a CLI error)"
    if out="$(gcloud bigtable instances tables list "${TABLES_LIST_FLAG}=$INSTANCE" --format='value(name)' 2>"$err")"; then
      table_list_has "$out" "$1"; rc=$?
      rm -f "$err"; return $rc
    fi
    warn "tables list still failing; stderr:"; sed 's/^/ /' "$err" >&2
  fi
  if gcloud bigtable instances tables describe "$1" "${TABLES_DESCRIBE_FLAG}=$INSTANCE" >/dev/null 2>"$err"; then
    log "table $1 exists (tables-describe fallback route)"
    rm -f "$err"; return 0
  fi
  if grep -qi 'unrecognized arguments' "$err"; then
    warn "tables describe also rejected flag ${TABLES_DESCRIBE_FLAG}; stderr:"; sed 's/^/ /' "$err" >&2
    rm -f "$err"
    die "cannot verify table $1: gcloud rejected both flag spellings (see stderr above)"
  fi
  rm -f "$err"; return 1
}
poll_table() { # $1 table, $2 timeout (genuine propagation delay only; CLI errors fail fast in table_exists)
  local start=$SECONDS deadline=$((SECONDS + $2))
  while [ $SECONDS -lt $deadline ]; do
    table_exists "$1" && { log "table $1 exists"; return 0; }
    log "table $1 not visible yet (elapsed $((SECONDS-start))s, timeout $2s)"
    sleep 15
  done
  warn "Table $1 did not appear in $2s. Current tables:"
  gcloud bigtable instances tables list "${TABLES_LIST_FLAG}=$INSTANCE" 2>&1 | tail -n 10
  return 1
}

# ---------- Task 1 ----------
ensure_autoscaling() { # $1 cluster
  local cur
  cur="$(gcloud bigtable clusters describe "$1" "${CLUSTERS_DESCRIBE_FLAG}=$INSTANCE" --format='value(autoscalingConfig.autoscalingLimits.minNodes,autoscalingConfig.autoscalingLimits.maxNodes,autoscalingConfig.autoscalingTargets.cpuUtilizationPercent)' 2>/dev/null)"
  if [ "$cur" = "1	5	60" ] || [ "$cur" = "1 5 60" ]; then
    log "cluster $1 autoscaling already 1-5 nodes @60% CPU; skipping update"; return 0
  fi
  log "cluster $1 autoscaling now: '${cur:-none}' -> setting 1-5 @60"
  gcloud bigtable clusters update "$1" "${CLUSTERS_UPDATE_FLAG}=$INSTANCE" \
    --autoscaling-min-nodes=1 --autoscaling-max-nodes=5 --autoscaling-cpu-target=60 --quiet \
    || die "autoscaling update failed for $1"
  gcloud bigtable clusters describe "$1" "${CLUSTERS_DESCRIBE_FLAG}=$INSTANCE" \
    --format='value(autoscalingConfig.autoscalingLimits.minNodes,autoscalingConfig.autoscalingLimits.maxNodes,autoscalingConfig.autoscalingTargets.cpuUtilizationPercent)' \
    | sed 's/^/[gsp380] read-back min\/max\/cpu: /'
}
task1() {
  log "=== Task 1: instance $INSTANCE (Enterprise, SSD, cluster $C1 autoscaling 1-5 @60) ==="
  if gcloud bigtable instances describe "$INSTANCE" >/dev/null 2>&1; then
    log "instance exists; resuming (no recreate)"
  else
    local ierr; ierr="$(mktemp)"
    # shellcheck disable=SC2086
    if gcloud bigtable instances create "$INSTANCE" \
      --display-name="$INSTANCE" --cluster-storage-type=SSD $EDITION_FLAG \
      --cluster-config="id=$C1,zone=$ZONE" --quiet 2>"$ierr"; then
      log "instance $INSTANCE created"
    elif is_already_exists "$ierr"; then
      show_stderr "$ierr"; log "instance $INSTANCE already exists (ALREADY_EXISTS); resuming"
    else
      show_stderr "$ierr"; rm -f "$ierr"
      die "instance create failed (check Edition=Enterprise, zone $ZONE, quota). REST fallback printed above."
    fi
    rm -f "$ierr"
  fi
  poll_instance_ready 600 || die "instance not READY"
  poll_cluster_ready "$C1" 600 || die "cluster $C1 not READY"
  ensure_autoscaling "$C1"
  gcloud bigtable instances describe "$INSTANCE" --format='value(state,edition)' | sed 's/^/[gsp380] read-back instance state\/edition: /'
}

# ---------- Task 2 ----------
# fix5: the Task 2 checker requires the staging bucket gs://<PROJECT_ID> to be
# MULTI-REGIONAL (live failure 14/12: checkpoint scored 10/20 with "Please
# create the multi-regional cloud storage bucket with name '<PROJECT_ID>'"
# because fix4 created it regional in $REGION). Create with --location=US,
# read back location+locationType, and if a regional bucket with that name
# already exists, delete it (it only holds Dataflow temp files) and recreate
# multi-regional -- the checker inspects the bucket itself, so this applies
# even on resume runs where the Dataflow jobs are already DONE.
bucket_location() { # prints "<location> <locationType>" (either may be empty)
  local out loc typ
  out="$(gcloud storage buckets describe "gs://$PROJECT_ID" --format='value(location,locationType)' 2>/dev/null)"
  loc="$(printf '%s' "$out" | awk '{print $1}')"
  typ="$(printf '%s' "$out" | awk '{print $2}')"
  if [ -z "$loc" ] && command -v gsutil >/dev/null 2>&1; then
    out="$(gsutil ls -b -L "gs://$PROJECT_ID" 2>/dev/null)"
    loc="$(printf '%s\n' "$out" | sed -n 's/.*Location constraint:[[:space:]]*//p' | head -n 1 | tr -d '[:space:]')"
    typ="$(printf '%s\n' "$out" | sed -n 's/.*Location type:[[:space:]]*//p' | head -n 1 | tr -d '[:space:]')"
  fi
  printf '%s %s' "$loc" "$typ"
}
bucket_is_multiregional() { # $1 location, $2 locationType
  local loc typ
  loc="$(printf '%s' "$1" | tr '[:lower:]' '[:upper:]')"
  typ="$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')"
  [ "$typ" = "multi-region" ] && return 0
  case "$loc" in US|EU|ASIA) return 0 ;; esac
  return 1
}
create_multiregional_bucket() {
  local berr; berr="$(mktemp)"
  if gcloud storage buckets create "gs://$PROJECT_ID" --location=US --quiet 2>"$berr"; then
    log "staging bucket created (multi-regional US): gs://$PROJECT_ID"; rm -f "$berr"; return 0
  fi
  show_stderr "$berr"
  if is_already_exists "$berr"; then
    log "staging bucket already exists (ALREADY_EXISTS); verifying location"; rm -f "$berr"; return 0
  fi
  if command -v gsutil >/dev/null 2>&1 && gsutil mb -l US "gs://$PROJECT_ID" 2>"$berr"; then
    log "staging bucket created via gsutil (multi-regional US): gs://$PROJECT_ID"; rm -f "$berr"; return 0
  fi
  show_stderr "$berr"; rm -f "$berr"
  return 1
}
ensure_bucket() {
  local loc typ
  if gcloud storage buckets describe "gs://$PROJECT_ID" >/dev/null 2>&1; then
    read -r loc typ <<< "$(bucket_location)"
    log "staging bucket exists: gs://$PROJECT_ID location=${loc:-<unknown>} locationType=${typ:-<unknown>}"
    if bucket_is_multiregional "$loc" "$typ"; then
      log "staging bucket is multi-regional; resuming"; return 0
    fi
    warn "staging bucket is NOT multi-regional (location=${loc:-<unknown>}); the Task 2 checker requires a multi-regional bucket named $PROJECT_ID. Deleting the regional bucket (Dataflow temp files only) and recreating it multi-regional."
    local derr; derr="$(mktemp)"
    if ! gcloud storage rm -r "gs://$PROJECT_ID" --quiet 2>"$derr"; then
      show_stderr "$derr"
      if command -v gsutil >/dev/null 2>&1; then
        gsutil -m rm -r "gs://$PROJECT_ID" 2>"$derr" || { show_stderr "$derr"; rm -f "$derr"; die "could not delete regional staging bucket gs://$PROJECT_ID; delete it in Console (Cloud Storage > Buckets) and rerun"; }
      else
        rm -f "$derr"; die "could not delete regional staging bucket gs://$PROJECT_ID; delete it in Console (Cloud Storage > Buckets) and rerun"
      fi
    fi
    rm -f "$derr"
    log "regional staging bucket deleted; recreating multi-regional"
  else
    log "creating staging bucket gs://$PROJECT_ID (multi-regional US)"
  fi
  create_multiregional_bucket || die "could not create multi-regional staging bucket gs://$PROJECT_ID"
  read -r loc typ <<< "$(bucket_location)"
  log "staging bucket read-back: gs://$PROJECT_ID location=${loc:-<unknown>} locationType=${typ:-<unknown>}"
  bucket_is_multiregional "$loc" "$typ" || die "staging bucket gs://$PROJECT_ID is not multi-regional after create (location=${loc:-<unknown>} locationType=${typ:-<unknown>}); Task 2 checker will fail -- delete the bucket and rerun"
}
verify_table_families() { # $1 table, $2 families csv
  local fams
  fams="$(gcloud bigtable instances tables describe "$1" "${TABLES_DESCRIBE_FLAG}=$INSTANCE" --format='value(columnFamilies)' 2>/dev/null)"
  log "table $1 columnFamilies read-back: ${fams:-<unreadable>}"
  local f; IFS=',' read -ra _f <<< "$2"
  for f in "${_f[@]}"; do
    echo "$fams" | grep -q "$f" || { warn "family $f missing on $1; trying cbt createfamily"; cbt -project="$PROJECT_ID" -instance="$INSTANCE" createfamily "$1" "$f" 2>/dev/null || warn "cbt unavailable/failed; add family $f in Console (Bigtable > $INSTANCE > $1)"; }
  done
}
ensure_table() { # $1 table, $2 families csv
  if table_exists "$1"; then
    log "table $1 already exists; resuming (skip create), verifying column families"
    verify_table_families "$1" "$2"
    return 0
  fi
  local terr; terr="$(mktemp)"
  if gcloud bigtable instances tables create "$1" "${TABLES_CREATE_FLAG}=$INSTANCE" --project="$PROJECT_ID" \
    --column-families="$2" --quiet 2>"$terr"; then
    rm -f "$terr"
    poll_table "$1" 300 || die "table $1 not visible after create"
    return 0
  fi
  show_stderr "$terr"
  if is_already_exists "$terr"; then
    rm -f "$terr"
    log "table $1 already exists (create returned ALREADY_EXISTS); resuming"
    poll_table "$1" 300 || die "table $1 reported ALREADY_EXISTS but not visible"
    verify_table_families "$1" "$2"
    return 0
  fi
  rm -f "$terr"
  die "table create failed: $1 (stderr above)"
}
check_source() { # $1 gs uri
  if gsutil stat "$1" >/dev/null 2>&1 || gcloud storage ls "$1" >/dev/null 2>&1; then
    log "source OK: $1"
  else
    warn "source not readable yet: $1 (listing parent for diagnostics; job launch will surface the real error)"
    gsutil ls "gs://spls/gsp380/" 2>&1 | head -n 10 || true
  fi
}
launch_job() { # $1 name, $2 table, $3 source, $4 extra params (may be empty)
  local st; st="$(job_state "$1")"
  case "$st" in
    DONE) log "job $1 already DONE; skipping launch"; return 0 ;;
    RUNNING|PENDING|QUEUED|DRAINING|UPDATING) log "job $1 already $st; will poll"; return 0 ;;
  esac
  local params="bigtableProject=$PROJECT_ID,bigtableInstanceId=$INSTANCE,bigtableTableId=$2,sourcePattern=$3"
  [ -n "$4" ] && params="$params,$4"
  log "launching Dataflow job $1 -> $2"
  local jerr; jerr="$(mktemp)"
  if gcloud dataflow jobs run "$1" \
      --gcs-location "gs://dataflow-templates-$REGION/latest/GCS_SequenceFile_to_Cloud_Bigtable" \
      --region "$REGION" --staging-location "gs://$PROJECT_ID/temp" \
      --parameters "$params" --quiet 2>"$jerr"; then
    rm -f "$jerr"; return 0
  fi
  show_stderr "$jerr"
  st="$(job_state "$1")"
  case "$st" in
    DONE) log "job $1 already DONE (name reuse); skipping launch"; rm -f "$jerr"; return 0 ;;
    RUNNING|PENDING|QUEUED|DRAINING|UPDATING) log "job $1 already $st (name reuse); will poll"; rm -f "$jerr"; return 0 ;;
  esac
  restart_dataflow_api
  if gcloud dataflow jobs run "$1" \
    --gcs-location "gs://dataflow-templates-$REGION/latest/GCS_SequenceFile_to_Cloud_Bigtable" \
    --region "$REGION" --staging-location "gs://$PROJECT_ID/temp" \
    --parameters "$params" --quiet 2>"$jerr"; then
    rm -f "$jerr"; return 0
  fi
  show_stderr "$jerr"
  st="$(job_state "$1")"
  case "$st" in
    DONE) log "job $1 already DONE after retry (name reuse); skipping launch"; rm -f "$jerr"; return 0 ;;
    RUNNING|PENDING|QUEUED|DRAINING|UPDATING) log "job $1 already $st after retry (name reuse); will poll"; rm -f "$jerr"; return 0 ;;
  esac
  rm -f "$jerr"
  die "Dataflow job $1 failed to launch twice (stderr above)"
}
task2_launch() {
  log "=== Task 2: tables + Dataflow imports ==="
  ensure_bucket
  ensure_table "SessionHistory" "Engagements,Sales"
  ensure_table "PersonalizedProducts" "Recommendations"
  check_source "$SRC_SESSIONS"
  check_source "$SRC_RECS"
  launch_job "import-sessions" "SessionHistory" "$SRC_SESSIONS" "mutationThrottleLatencyMs=0"
  launch_job "import-recommendations" "PersonalizedProducts" "$SRC_RECS" "mutationThrottleLatencyMs=0"
}
task2_verify() {
  poll_job "import-sessions" 1500 || die "import-sessions did not succeed"
  poll_job "import-recommendations" 1500 || die "import-recommendations did not succeed"
  if command -v cbt >/dev/null; then
    log "row counts (cbt):"
    cbt -project="$PROJECT_ID" -instance="$INSTANCE" count SessionHistory 2>&1 | tail -n1 | sed 's/^/[gsp380] SessionHistory rows: /' || true
    cbt -project="$PROJECT_ID" -instance="$INSTANCE" count PersonalizedProducts 2>&1 | tail -n1 | sed 's/^/[gsp380] PersonalizedProducts rows: /' || true
  else
    warn "cbt not installed; verify rows in Console (Bigtable > $INSTANCE > tables > Query) before answering Task 2 questions"
  fi
  cat <<'EOF'
[gsp380] Task 2 questions (answer in the lab UI; mirror-reported answers, UNVERIFIED - confirm with cbt):
[gsp380]   Q1 (user engagements): red_shoes
[gsp380]   Q2 (product recommendations): green_jacket and green_hat
[gsp380]   Verify e.g.: cbt -instance=ecommerce-recommendations read SessionHistory count=10
[gsp380]                cbt -instance=ecommerce-recommendations lookup PersonalizedProducts <user-row-key>
EOF
}

# ---------- Task 3 ----------
task3() {
  log "=== Task 3: replication cluster $C2 in $ZONE2, autoscaling matches c1 ==="
  if gcloud bigtable clusters describe "$C2" "${CLUSTERS_DESCRIBE_FLAG}=$INSTANCE" >/dev/null 2>&1; then
    log "cluster $C2 exists; resuming"
  else
    local cerr; cerr="$(mktemp)"
    if gcloud bigtable clusters create "$C2" "${CLUSTERS_CREATE_FLAG}=$INSTANCE" --zone="$ZONE2" --quiet 2>"$cerr"; then
      log "cluster $C2 created"
    elif is_already_exists "$cerr"; then
      show_stderr "$cerr"; log "cluster $C2 already exists (ALREADY_EXISTS); resuming"
    else
      show_stderr "$cerr"; rm -f "$cerr"
      die "cluster $C2 create failed (zone $ZONE2 available?)"
    fi
    rm -f "$cerr"
  fi
  poll_cluster_ready "$C2" 900 || die "cluster $C2 not READY"
  ensure_autoscaling "$C2"
}

# ---------- Task 4 ----------
task4() {
  log "=== Task 4: backup $BACKUP (7d) -> restore $RESTORED ==="
  if gcloud bigtable backups describe "$BACKUP" "${BACKUPS_DESCRIBE_FLAG}=$INSTANCE" --cluster="$C1" >/dev/null 2>&1; then
    log "backup $BACKUP exists; resuming"
  else
    local bkerr; bkerr="$(mktemp)"
    if gcloud bigtable backups create "$BACKUP" "${BACKUPS_CREATE_FLAG}=$INSTANCE" --cluster="$C1" \
      --table="PersonalizedProducts" --retention-period=7d --quiet 2>"$bkerr"; then
      log "backup $BACKUP created"
    elif is_already_exists "$bkerr"; then
      show_stderr "$bkerr"; log "backup $BACKUP already exists (ALREADY_EXISTS); resuming"
    else
      show_stderr "$bkerr"; rm -f "$bkerr"
      die "backup create failed (stderr above)"
    fi
    rm -f "$bkerr"
  fi
  poll_backup_ready 900 || die "backup not READY"
  gcloud bigtable backups describe "$BACKUP" "${BACKUPS_DESCRIBE_FLAG}=$INSTANCE" --cluster="$C1" \
    --format='value(state,expireTime)' | sed 's/^/[gsp380] read-back backup state\/expire: /'
  if table_exists "$RESTORED"; then
    log "restored table $RESTORED exists; skipping restore"
  else
    local rerr; rerr="$(mktemp)"
    if gcloud bigtable instances tables restore \
      --source="projects/$PROJECT_ID/instances/$INSTANCE/clusters/$C1/backups/$BACKUP" \
      --destination="$RESTORED" --destination-instance="$INSTANCE" \
      --project="$PROJECT_ID" --async --quiet 2>"$rerr"; then
      log "restore started for $RESTORED"
    elif is_already_exists "$rerr"; then
      show_stderr "$rerr"; log "restored table $RESTORED already exists (ALREADY_EXISTS); resuming"
    else
      show_stderr "$rerr"; rm -f "$rerr"
      die "restore failed to start (stderr above)"
    fi
    rm -f "$rerr"
    poll_table "$RESTORED" 900 || die "restored table did not appear"
  fi
}

# ---------- Task 5 (only after Tasks 1-4 checked green) ----------
task5() {
  log "=== Task 5: delete backups, tables, instance ==="
  if ! gcloud bigtable instances describe "$INSTANCE" >/dev/null 2>&1; then
    log "instance already gone; Task 5 already done"; return 0
  fi
  if gcloud bigtable backups describe "$BACKUP" "${BACKUPS_DESCRIBE_FLAG}=$INSTANCE" --cluster="$C1" >/dev/null 2>&1; then
    gcloud bigtable backups delete "$BACKUP" "${BACKUPS_DELETE_FLAG}=$INSTANCE" --cluster="$C1" --quiet \
      || warn "backup delete failed; instance delete will still remove it"
  else log "backup already gone"; fi
  local tables t
  tables="$(gcloud bigtable instances tables list "${TABLES_LIST_FLAG}=$INSTANCE" --format='value(name)' 2>/dev/null | sed 's|.*/tables/||')"
  for t in $tables; do
    log "deleting table $t"
    if help_has gcloud bigtable instances tables delete "$TABLES_DELETE_FLAG"; then
      gcloud bigtable instances tables delete "$t" "${TABLES_DELETE_FLAG}=$INSTANCE" --quiet 2>/dev/null \
        || { warn "gcloud table delete failed for $t; trying cbt"; cbt -project="$PROJECT_ID" -instance="$INSTANCE" deletetable "$t" 2>/dev/null || warn "table $t will be removed by instance delete"; }
    else
      cbt -project="$PROJECT_ID" -instance="$INSTANCE" deletetable "$t" 2>/dev/null || warn "no table-delete route for $t; instance delete will remove it"
    fi
  done
  gcloud bigtable instances delete "$INSTANCE" --quiet || die "instance delete failed"
  local deadline=$((SECONDS + 300))
  while [ $SECONDS -lt $deadline ]; do
    gcloud bigtable instances describe "$INSTANCE" >/dev/null 2>&1 || { log "instance deleted (describe no longer finds it)"; break; }
    sleep 10
  done
  gcloud bigtable instances list --format='value(name)' 2>/dev/null | sed 's/^/[gsp380] remaining instance: /' || true
  log "Task 5 done. Click Check my progress for Task 5."
}

main() {
  echo "[gsp380] GSP380 fix6-2026-12-14 starting"
  check_cli
  detect_project
  detect_zone
  pick_zone2
  ensure_api bigtable.googleapis.com
  ensure_api bigtableadmin.googleapis.com
  ensure_api dataflow.googleapis.com
  ensure_api compute.googleapis.com
  task1
  task2_launch
  task3
  task2_verify
  task4
  cat <<'EOF'
[gsp380] ================= CHECKPOINT (only pause) =================
[gsp380] Click "Check my progress" for Tasks 1, 2 (both checks), 3, 4.
[gsp380] Answer the two Task 2 questions in the lab UI.
[gsp380] Task 5 deletes EVERYTHING Tasks 1-4 check, so continue only
[gsp380] when Tasks 1-4 are green (80/100). Rerunning later is safe.
EOF
  local ans=""
  while [ "$ans" != "Y" ]; do
    read -p "Type Y and press Enter ONLY when Tasks 1-4 are green: " ans
  done
  task5
  echo "[gsp380] Done. Final check: Task 5 green = 100/100."
}

# Allow mock tests to source functions without running the lab.
if [ "${GSP380_SOURCE_ONLY:-0}" = "1" ]; then return 0 2>/dev/null || exit 0; fi
main "$@"
