#!/bin/bash
# GSP323 Prepare Data for ML APIs on Google Cloud: Challenge Lab
# VERSION: fix2-2026-12-14
# Aligned with focuses/11044 (Manual Last Updated August 17, 2026): Dataflow
# GCS_Text_to_BigQuery from gs://spls/gsp323, Managed Apache Spark SparkPageRank,
# Speech-to-Text on task3.flac, Natural Language entities on the Odin sentence.
# Panel-randomised values (dataset/table/bucket/cluster/upload URIs) are prompted
# with validation; Project ID and region are auto-detected and printed.
set -uo pipefail

VERSION_MARKER="fix2-2026-12-14"
log()  { echo "[gsp323] $*"; }
warn() { echo "[gsp323][WARN] $*" >&2; }
die()  { echo "[gsp323][ERROR] $*" >&2; exit 1; }

detect_project() {
  PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null || true)}"
  [ -z "${PROJECT_ID:-}" ] && PROJECT_ID="${DEVSHELL_PROJECT_ID:-${GOOGLE_CLOUD_PROJECT:-}}"
  if [ -z "${PROJECT_ID:-}" ]; then
    read -r -p "Project ID not auto-detected. Copy the Project ID from your lab panel: " PROJECT_ID
  fi
  [[ "$PROJECT_ID" =~ ^[a-z][a-z0-9-]*[a-z0-9]$ ]] || die "Invalid Project ID: '$PROJECT_ID'"
  export PROJECT_ID
  PROJECT_NUMBER="$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)' 2>/dev/null || true)"
  export PROJECT_NUMBER
  log "PROJECT_ID=$PROJECT_ID PROJECT_NUMBER=${PROJECT_NUMBER:-unknown}"
}

detect_region() {
  REGION="${REGION:-$(gcloud config get-value compute/region 2>/dev/null || true)}"
  [ -z "${REGION:-}" ] && REGION="$(gcloud compute project-info describe --format='value(commonInstanceMetadata.items[google-compute-default-region])' 2>/dev/null || true)"
  if [ -z "${REGION:-}" ]; then
    local z
    z="$(gcloud config get-value compute/zone 2>/dev/null || true)"
    [ -n "$z" ] && REGION="${z%-*}"
  fi
  if [ -z "${REGION:-}" ]; then
    read -r -p "Region not auto-detected. Copy the region endpoint from Task 1 in your lab text: " REGION
  fi
  [[ "$REGION" =~ ^[a-z]+-[a-z]+[0-9]+$ ]] || die "Invalid region: '$REGION'"
  export REGION
  log "REGION=$REGION"
}

prompt_validated() { # varname prompt regex hint
  local var="$1" prompt="$2" regex="$3" hint="$4" val=""
  while true; do
    read -r -p "$prompt" val
    if [[ "$val" =~ $regex ]]; then break; fi
    warn "Invalid value '$val'. $hint"
  done
  export "$var=$val"
  log "$var=$val"
}

ensure_api() {
  local api="$1"
  if gcloud services list --enabled --filter="name:$api" --format='value(name)' 2>/dev/null | grep -qx "$api"; then
    log "API already enabled: $api"; return 0
  fi
  log "Enabling API: $api"
  gcloud services enable "$api" 2>/dev/null || warn "Could not enable $api (may already work or permission limited). Continuing."
}

cli_has() { local cmd="$1" pat="${2:-}"; if [ -n "$pat" ]; then $cmd --help 2>/dev/null | grep -q "$pat"; else $cmd --help >/dev/null 2>&1; fi; }

# IAM grant with --condition=None first (required in non-interactive mode
# when the project policy already contains conditional bindings); if the
# installed gcloud rejects that flag, retry once without it. Real stderr
# is captured and printed per failed attempt; prints which route
# succeeded. Returns non-zero on failure so callers keep warn-and-continue.
grant_with_condition_fallback() { # label command...
  local label="$1"; shift
  local grant_err=""
  if grant_err="$("$@" --condition=None 2>&1 >/dev/null)"; then
    log "$label: granted (--condition=None route)."
    return 0
  fi
  if grep -qiE 'unrecognized arguments|no such option|unknown flag|invalid choice.*--condition|--condition.*(not|invalid)' <<<"$grant_err"; then
    log "$label: installed gcloud rejects --condition; retrying without the flag..."
    if grant_err="$("$@" 2>&1 >/dev/null)"; then
      log "$label: granted (fallback route without --condition)."
      return 0
    fi
  fi
  warn "$label: grant FAILED. gcloud stderr:"
  echo "$grant_err" >&2
  return 1
}

storage_cp() { # src dst [content-type]
  local src="$1" dst="$2" ct="${3:-}"
  if cli_has "gcloud storage cp"; then
    if [ -n "$ct" ]; then
      gcloud storage cp --content-type="$ct" "$src" "$dst"
    else
      gcloud storage cp "$src" "$dst"
    fi
  else
    log "Storage route: gsutil fallback"
    if [ -n "$ct" ]; then
      gsutil -h "Content-Type:$ct" cp "$src" "$dst"
    else
      gsutil cp "$src" "$dst"
    fi
  fi
}

bucket_exists() { # name without gs://
  if cli_has "gcloud storage buckets describe"; then
    gcloud storage buckets describe "gs://$1" >/dev/null 2>&1
  else
    gsutil ls "gs://$1" >/dev/null 2>&1
  fi
}

object_content_type() { # gs:// uri
  if cli_has "gcloud storage objects describe"; then
    gcloud storage objects describe "$1" --format='value(contentType)' 2>/dev/null || true
  else
    gsutil stat "$1" 2>/dev/null | awk -F': ' '/Content-Type/ {print $2}' | head -n 1
  fi
}

# ---------- bounded job polls ----------
poll_dataflow() { # job_id timeout_s
  local id="$1" timeout="${2:-1800}" deadline=$((SECONDS + ${2:-1800})) state=""
  while [ $SECONDS -lt $deadline ]; do
    state="$(gcloud dataflow jobs describe "$id" --region="$REGION" --format='value(currentState)' 2>/dev/null || true)"
    log "Dataflow job $id state: ${state:-unknown}"
    case "$state" in
      JOB_STATE_DONE) return 0 ;;
      JOB_STATE_FAILED|JOB_STATE_CANCELLED) break ;;
    esac
    sleep 20
  done
  warn "Dataflow job $id did not finish DONE (last: ${state:-unknown}). Diagnostics:"
  gcloud dataflow jobs describe "$id" --region="$REGION" 2>&1 | head -n 80 || true
  log "Console: https://console.cloud.google.com/dataflow/jobs/$REGION/$id?project=$PROJECT_ID"
  return 1
}

poll_dataproc_cluster() { # cluster timeout_s
  local c="$1" timeout="${2:-1200}" deadline=$((SECONDS + ${2:-1200})) state=""
  while [ $SECONDS -lt $deadline ]; do
    state="$(gcloud dataproc clusters describe "$c" --region="$REGION" --format='value(status.state)' 2>/dev/null || true)"
    log "Dataproc cluster $c state: ${state:-unknown}"
    [ "$state" = "RUNNING" ] && return 0
    [ "$state" = "ERROR" ] && break
    sleep 20
  done
  warn "Cluster $c did not reach RUNNING (last: ${state:-unknown}). Diagnostics:"
  gcloud dataproc clusters describe "$c" --region="$REGION" 2>&1 | head -n 80 || true
  return 1
}

poll_dataproc_job() { # job_id timeout_s
  local id="$1" timeout="${2:-1800}" deadline=$((SECONDS + ${2:-1800})) state=""
  while [ $SECONDS -lt $deadline ]; do
    state="$(gcloud dataproc jobs describe "$id" --region="$REGION" --format='value(status.state)' 2>/dev/null || true)"
    log "Dataproc job $id state: ${state:-unknown}"
    case "$state" in
      DONE) return 0 ;;
      ERROR|CANCELLED) break ;;
    esac
    sleep 20
  done
  warn "Dataproc job $id did not finish DONE (last: ${state:-unknown}). Diagnostics:"
  gcloud dataproc jobs describe "$id" --region="$REGION" 2>&1 | head -n 80 || true
  return 1
}

json_check() { # file python-expr-description
  python3 - "$1" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1]))
if isinstance(d, dict) and "error" in d:
    print("API error:", json.dumps(d["error"])[:500]); sys.exit(1)
print("JSON ok, top-level keys:", list(d.keys())[:8] if isinstance(d, dict) else type(d).__name__)
PYEOF
}

get_api_key() {
  if cli_has "gcloud services api-keys" "create"; then
    log "API key route: CLI 'gcloud services api-keys'"
    local name
    name="$(gcloud services api-keys list --filter='displayName=gsp323' --format='value(name)' 2>/dev/null | head -n 1)"
    if [ -z "$name" ]; then
      gcloud services api-keys create --display-name=gsp323 >/dev/null 2>&1 || die "API key create failed"
      name="$(gcloud services api-keys list --filter='displayName=gsp323' --format='value(name)' 2>/dev/null | head -n 1)"
    fi
    [ -n "$name" ] || die "API key name not found after create"
    API_KEY="$(gcloud services api-keys get-key-string "$name" --format='value(keyString)' 2>/dev/null || true)"
  else
    warn "CLI lacks 'gcloud services api-keys'. REST fallback: POST https://apikeys.googleapis.com/v2/projects/$PROJECT_NUMBER/locations/global/keys"
    API_KEY="$(python3 - <<'PYEOF'
import json, os, subprocess, time, urllib.request
token = subprocess.check_output(["gcloud", "auth", "print-access-token"]).decode().strip()
num = os.environ["PROJECT_NUMBER"]
def call(url, method="GET", body=None):
    req = urllib.request.Request(url, method=method,
        data=json.dumps(body).encode() if body is not None else None,
        headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"})
    return json.loads(urllib.request.urlopen(req).read().decode())
op = call(f"https://apikeys.googleapis.com/v2/projects/{num}/locations/global/keys", "POST", {"displayName": "gsp323"})
for _ in range(30):
    if op.get("done"): break
    time.sleep(2); op = call("https://apikeys.googleapis.com/v2/" + op["name"])
name = op["response"]["name"]
print(call(f"https://apikeys.googleapis.com/v2/{name}:getKeyString")["keyString"])
PYEOF
)"
  fi
  [ -n "${API_KEY:-}" ] || die "Could not obtain API key"
  export API_KEY
  log "API key obtained (hidden, ends ...${API_KEY: -4})"
}

main() {
  log "GSP323 script $VERSION_MARKER"
  detect_project
  detect_region

  prompt_validated DATASET "Copy the BigQuery dataset name from Task 1 in your lab text: " '^[A-Za-z_][A-Za-z0-9_]*$' "Dataset names use letters, numbers and underscores."
  prompt_validated TABLE "Copy the BigQuery table name from Task 1 in your lab text: " '^[A-Za-z_][A-Za-z0-9_]*$' "Table names use letters, numbers and underscores."
  prompt_validated BUCKET "Copy the Cloud Storage bucket name from Task 1 (name only, no gs://): " '^[a-z0-9][a-z0-9._-]*[a-z0-9]$' "Bucket names are lowercase letters, numbers, dots, dashes and underscores."
  prompt_validated CLUSTER_NAME "Task 2 cluster name (copy it if your lab text names one; otherwise type gsp323-cluster): " '^[a-z][a-z0-9-]*$' "Cluster names are lowercase letters, numbers and dashes."
  prompt_validated SPEECH_OUTPUT "Copy the Task 3 upload destination (full gs:// URI, e.g. gs://bucket/result.json): " '^gs://[^ ]+$' "Must start with gs:// and contain no spaces."
  prompt_validated NL_OUTPUT "Copy the Task 4 upload destination (full gs:// URI, e.g. gs://bucket/result.json): " '^gs://[^ ]+$' "Must start with gs:// and contain no spaces."
  case "$SPEECH_OUTPUT" in */) SPEECH_OUTPUT="${SPEECH_OUTPUT}speech-result.json" ;; *.json) : ;; *) SPEECH_OUTPUT="${SPEECH_OUTPUT}/speech-result.json" ;; esac
  case "$NL_OUTPUT" in */) NL_OUTPUT="${NL_OUTPUT}nl-result.json" ;; *.json) : ;; *) NL_OUTPUT="${NL_OUTPUT}/nl-result.json" ;; esac
  log "Speech upload -> $SPEECH_OUTPUT"
  log "Natural Language upload -> $NL_OUTPUT"

  for api in dataflow.googleapis.com dataproc.googleapis.com bigquery.googleapis.com storage.googleapis.com speech.googleapis.com language.googleapis.com apikeys.googleapis.com compute.googleapis.com; do
    ensure_api "$api"
  done

  # Compute SA storage.admin (lab setup check; add only if missing)
  local compute_sa="${PROJECT_NUMBER}-compute@developer.gserviceaccount.com"
  local roles
  roles="$(gcloud projects get-iam-policy "$PROJECT_ID" --flatten='bindings[].members' \
    --filter="bindings.members:$compute_sa" --format='value(bindings.role)' 2>/dev/null || true)"
  if echo "$roles" | grep -qx "roles/storage.admin"; then
    log "IAM ok: $compute_sa has roles/storage.admin"
  else
    warn "Compute SA lacks roles/storage.admin; attempting to add"
    grant_with_condition_fallback "IAM grant roles/storage.admin" gcloud projects add-iam-policy-binding "$PROJECT_ID" --member="serviceAccount:$compute_sa" --role="roles/storage.admin" \
      || warn "Could not add storage.admin. Continuing; Dataflow/Spark will surface any real error."
  fi

  # ----- Task 1: Dataflow GCS_Text_to_BigQuery -----
  log "=== Task 1: Dataflow job ==="
  if bq ls -d 2>/dev/null | grep -qw "$DATASET"; then
    log "Resume: dataset $DATASET exists"
  else
    bq mk --location="$REGION" "$DATASET" || die "Dataset create failed"
  fi
  if bucket_exists "$BUCKET"; then
    log "Resume: bucket gs://$BUCKET exists"
  else
    if cli_has "gcloud storage buckets create"; then
      gcloud storage buckets create --project="$PROJECT_ID" --location="$REGION" "gs://$BUCKET" || die "Bucket create failed"
    else
      gsutil mb -p "$PROJECT_ID" -l "$REGION" "gs://$BUCKET" || die "Bucket create failed"
    fi
  fi

  local workdir="$HOME/gsp323-work"
  mkdir -p "$workdir" && cd "$workdir" || die "Cannot create workdir"
  log "Working directory: $(pwd)"
  storage_cp "gs://spls/gsp323/lab.schema" "./lab.schema" || die "Schema download failed"
  log "lab.schema (used exactly as downloaded; checker parses this format):"
  cat lab.schema
  if bq show "$DATASET.$TABLE" >/dev/null 2>&1; then
    log "Resume: table $DATASET.$TABLE exists"
  else
    bq mk --table "$DATASET.$TABLE" lab.schema || die "Table create failed"
  fi
  bq show "$DATASET.$TABLE" | head -n 30 || true

  local rows job_id done_job
  rows="$(bq query --use_legacy_sql=false --format=csv "SELECT COUNT(*) FROM \`$PROJECT_ID.$DATASET.$TABLE\`" 2>/dev/null | tail -n 1 | tr -d ' ')"
  done_job="$(gcloud dataflow jobs list --region="$REGION" --format='value(id,name,currentState)' 2>/dev/null | awk '$2 ~ /^gsp323-dataflow/ && $3=="JOB_STATE_DONE" {print $1}' | head -n 1)"
  if [ -n "$done_job" ] && [[ "$rows" =~ ^[0-9]+$ ]] && [ "$rows" -gt 0 ]; then
    log "Resume: Dataflow job $done_job already DONE and table has $rows rows; skipping Task 1 job"
  else
    local job_name="gsp323-dataflow-$(date +%s)"
    if cli_has "gcloud dataflow jobs run" "gcs-location"; then
      log "Dataflow route: CLI 'gcloud dataflow jobs run'"
      job_id="$(gcloud dataflow jobs run "$job_name" \
        --gcs-location="gs://dataflow-templates-$REGION/latest/GCS_Text_to_BigQuery" \
        --region="$REGION" \
        --worker-machine-type=e2-standard-2 \
        --staging-location="gs://$BUCKET/temp" \
        --parameters="inputFilePattern=gs://spls/gsp323/lab.csv,JSONPath=gs://spls/gsp323/lab.schema,outputTable=$PROJECT_ID:$DATASET.$TABLE,bigQueryLoadingTemporaryDirectory=gs://$BUCKET/bigquery_temp,javascriptTextTransformGcsPath=gs://spls/gsp323/lab.js,javascriptTextTransformFunctionName=transform" \
        --format='value(job.id)' 2>/dev/null || true)"
      [ -n "$job_id" ] || die "Dataflow job submit returned no job id"
    else
      warn "CLI lacks 'dataflow jobs run --gcs-location'. REST fallback: POST https://dataflow.googleapis.com/v1b3/projects/$PROJECT_ID/locations/$REGION/templates:launch"
      job_id="$(python3 - <<'PYEOF'
import json, os, subprocess, urllib.request
token = subprocess.check_output(["gcloud", "auth", "print-access-token"]).decode().strip()
p, r, b = os.environ["PROJECT_ID"], os.environ["REGION"], os.environ["BUCKET"]
ds, tb = os.environ["DATASET"], os.environ["TABLE"]
body = {"jobName": "gsp323-dataflow-rest",
  "gcsPath": f"gs://dataflow-templates-{r}/latest/GCS_Text_to_BigQuery",
  "environment": {"tempLocation": f"gs://{b}/temp"},
  "parameters": {"inputFilePattern": "gs://spls/gsp323/lab.csv",
    "JSONPath": "gs://spls/gsp323/lab.schema",
    "outputTable": f"{p}:{ds}.{tb}",
    "bigQueryLoadingTemporaryDirectory": f"gs://{b}/bigquery_temp",
    "javascriptTextTransformGcsPath": "gs://spls/gsp323/lab.js",
    "javascriptTextTransformFunctionName": "transform"}}
req = urllib.request.Request(f"https://dataflow.googleapis.com/v1b3/projects/{p}/locations/{r}/templates:launch",
  data=json.dumps(body).encode(), method="POST",
  headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"})
print(json.loads(urllib.request.urlopen(req).read().decode())["job"]["id"])
PYEOF
)" || die "Dataflow REST launch failed"
    fi
    log "Dataflow job id: $job_id"
    poll_dataflow "$job_id" 1800 || die "Dataflow job failed"
    rows="$(bq query --use_legacy_sql=false --format=csv "SELECT COUNT(*) FROM \`$PROJECT_ID.$DATASET.$TABLE\`" 2>/dev/null | tail -n 1 | tr -d ' ')"
    log "Table $DATASET.$TABLE rows: ${rows:-unknown}"
    [[ "$rows" =~ ^[0-9]+$ ]] && [ "$rows" -gt 0 ] || warn "Table row count not verified > 0; check the Dataflow job in Console before checking progress."
  fi

  # ----- Task 2: Managed Apache Spark SparkPageRank -----
  log "=== Task 2: Managed Apache Spark job ==="
  gcloud dataproc clusters list --region="$REGION" --format='table(clusterName,status.state)' 2>/dev/null || true
  if gcloud dataproc clusters describe "$CLUSTER_NAME" --region="$REGION" >/dev/null 2>&1; then
    log "Resume: cluster $CLUSTER_NAME exists"
  else
    log "Creating cluster $CLUSTER_NAME (N2D n2d-standard-2, 2 workers, 100GB disks, external IPs allowed)"
    gcloud dataproc clusters create "$CLUSTER_NAME" --region="$REGION" \
      --master-machine-type=n2d-standard-2 --worker-machine-type=n2d-standard-2 \
      --num-workers=2 --master-boot-disk-size=100GB --worker-boot-disk-size=100GB \
      || die "Dataproc cluster create failed"
  fi
  poll_dataproc_cluster "$CLUSTER_NAME" 1200 || die "Dataproc cluster not RUNNING"

  local master master_zone
  master="$(gcloud dataproc clusters describe "$CLUSTER_NAME" --region="$REGION" --format='value(config.masterConfig.instanceNames[0])' 2>/dev/null || true)"
  [ -n "$master" ] || die "Master instance name not found for cluster $CLUSTER_NAME"
  master_zone="$(gcloud compute instances list --filter="name=$master" --format='value(zone)' 2>/dev/null | head -n 1)"
  [ -n "$master_zone" ] || die "Master zone not found for $master"
  log "Master: $master ($master_zone)"

  local hdfs_ok=0 attempt
  for attempt in 1 2 3 4 5; do
    log "HDFS copy attempt $attempt: hdfs dfs -cp gs://spls/gsp323/data.txt /data.txt"
    if gcloud compute ssh "$master" --zone="$master_zone" --command="hdfs dfs -cp gs://spls/gsp323/data.txt /data.txt && hdfs dfs -ls /data.txt" 2>&1 | tail -n 10; then
      hdfs_ok=1; break
    fi
    warn "SSH/HDFS attempt $attempt failed; retrying"
    sleep 20
  done
  [ "$hdfs_ok" = "1" ] || die "HDFS copy failed after retries. SSH to $master manually, run 'hdfs dfs -cp gs://spls/gsp323/data.txt /data.txt', then rerun this script."

  local spark_done
  spark_done="$(gcloud dataproc jobs list --region="$REGION" --format='value(reference.jobId,status.state,placement.clusterName)' 2>/dev/null | awk -v c="$CLUSTER_NAME" '$2=="DONE" && $3==c {print $1}' | head -n 1)"
  if [ -n "$spark_done" ]; then
    log "Resume: Spark job $spark_done already DONE on $CLUSTER_NAME; skipping submit"
  else
    local spark_args=(gcloud dataproc jobs submit spark --cluster="$CLUSTER_NAME" --region="$REGION"
      --class=org.apache.spark.examples.SparkPageRank
      --jars=file:///usr/lib/spark/examples/jars/spark-examples.jar)
    if cli_has "gcloud dataproc jobs submit spark" "max-failures-per-hour"; then
      spark_args+=(--max-failures-per-hour=1)
      log "Spark route: CLI with --max-failures-per-hour=1"
    else
      log "Spark route: CLI without max-failures flag (not in this CLI version; REST: POST https://dataproc.googleapis.com/v1/projects/$PROJECT_ID/regions/$REGION/jobs:submit)"
    fi
    local spark_id
    spark_id="$("${spark_args[@]}" --async --format='value(reference.jobId)' -- /data.txt 2>/dev/null || true)"
    [ -n "$spark_id" ] || die "Spark job submit returned no job id"
    log "Spark job id: $spark_id"
    poll_dataproc_job "$spark_id" 1800 || die "Spark job failed"
  fi

  # ----- Task 3: Speech-to-Text -----
  log "=== Task 3: Speech-to-Text API ==="
  get_api_key
  cat > speech-request.json <<'EOF'
{
  "config": {
      "encoding":"FLAC",
      "languageCode": "en-US"
  },
  "audio": {
      "uri":"gs://spls/gsp323/task3.flac"
  }
}
EOF
  curl -s -X POST -H "Content-Type: application/json" --data-binary @speech-request.json \
    "https://speech.googleapis.com/v1/speech:recognize?key=${API_KEY}" > speech-result.json \
    || die "Speech API request failed"
  json_check speech-result.json || { cat speech-result.json; die "Speech result invalid"; }
  python3 - <<'PYEOF' || die "Speech transcript not verified"
import json
d = json.load(open("speech-result.json"))
res = d.get("results") or []
assert res, "no results in speech response"
txt = res[0]["alternatives"][0]["transcript"]
print("Transcript:", txt[:200])
PYEOF
  storage_cp ./speech-result.json "$SPEECH_OUTPUT" "application/json" || die "Speech upload failed"
  log "Uploaded $SPEECH_OUTPUT contentType=$(object_content_type "$SPEECH_OUTPUT")"

  # ----- Task 4: Natural Language entities -----
  log "=== Task 4: Cloud Natural Language API ==="
  local odin="Old Norse texts portray Odin as one-eyed and long-bearded, frequently wielding a spear named Gungnir and wearing a cloak and a broad hat."
  if cli_has "gcloud ml language" "analyze-entities"; then
    log "NL route: CLI 'gcloud ml language analyze-entities'"
    gcloud ml language analyze-entities --content="$odin" --format=json > nl-result.json 2>/dev/null \
      || warn "gcloud ml language failed; falling back to REST"
  fi
  if [ ! -s nl-result.json ] || ! json_check nl-result.json >/dev/null 2>&1; then
    log "NL route: REST https://language.googleapis.com/v1/documents:analyzeEntities"
    local token
    token="$(gcloud auth print-access-token 2>/dev/null || true)"
    [ -n "$token" ] || die "No access token for NL REST call"
    python3 - "$odin" "$token" <<'PYEOF' || die "NL REST call failed"
import json, sys, urllib.request
text, token = sys.argv[1], sys.argv[2]
body = {"document": {"type": "PLAIN_TEXT", "content": text}, "encodingType": "UTF8"}
req = urllib.request.Request("https://language.googleapis.com/v1/documents:analyzeEntities",
  data=json.dumps(body).encode(), method="POST",
  headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"})
open("nl-result.json", "w").write(urllib.request.urlopen(req).read().decode())
print("NL REST ok")
PYEOF
  fi
  json_check nl-result.json || { cat nl-result.json; die "NL result invalid"; }
  python3 - <<'PYEOF' || die "NL entities not verified"
import json
d = json.load(open("nl-result.json"))
ents = d.get("entities") or []
names = [e.get("name") for e in ents]
print("Entities:", names[:10])
assert any("Odin" in (n or "") for n in names), "Odin entity missing"
PYEOF
  storage_cp ./nl-result.json "$NL_OUTPUT" "application/json" || die "NL upload failed"
  log "Uploaded $NL_OUTPUT contentType=$(object_content_type "$NL_OUTPUT")"

  log "GSP323 done ($VERSION_MARKER). Click 'Check my progress' for each task (Dataflow/Spark jobs must show finished)."
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
