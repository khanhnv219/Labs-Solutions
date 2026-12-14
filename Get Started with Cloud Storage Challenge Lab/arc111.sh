#!/bin/bash
# ARC111 - Implement Cloud Storage and Data Protection Solutions: Challenge Lab
# Version marker: fix1-2026-12-14
#
# gsutil has been migrated to `gcloud storage`. Every operation first checks
# that the installed gcloud supports the needed subcommand/flag (by reading
# --help output); if it does not, the script falls back to the Cloud Storage
# JSON REST API and prints which route it used.
#
# The script runs straight through all tasks. It pauses nowhere: the only
# delete (Form 2, replacing sample.txt) is part of that task itself and the
# object is re-uploaded immediately, so no earlier task check is blocked.
# Reruns are resume-safe: finished steps are detected and skipped.

set -u
set -o pipefail

MARKER="fix1-2026-12-14"
echo "ARC111 solution version: ${MARKER}"

POLL_ATTEMPTS="${ARC111_POLL_ATTEMPTS:-12}"
POLL_DELAY="${ARC111_POLL_DELAY:-10}"

PROJECT_ID=""
REGION=""
ACCOUNT_EMAIL=""
FORM_NUMBER=""
BUCKET_1="${BUCKET_1:-}"
BUCKET_2="${BUCKET_2:-}"
BUCKET_3="${BUCKET_3:-}"
TASK1_CLASS=""
USER_EMAIL="${USER_EMAIL:-}"

HAS_GCLOUD_STORAGE=0
HAS_RETENTION_FLAG=0
HAS_ACL_GRANT_FLAG=0
HAS_LABELS_FLAG=0
HAS_DEFAULT_CLASS_FLAG=0
HAS_UBLA_FLAG=0
HAS_PAP_FLAG=0

die() {
  echo "ERROR: $*" >&2
  exit 1
}

trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

normalize_bucket() {
  local b
  b="$(trim "$1")"
  b="${b#gs://}"
  b="${b%/}"
  printf '%s' "$b"
}

valid_bucket_name() {
  [[ "$1" =~ ^[a-z0-9][a-z0-9._-]{1,61}[a-z0-9]$ ]]
}

prompt_bucket() {
  # $1 = variable label shown to user (Bucket1/Bucket2/Bucket3), $2 = current value
  local label="$1" current="$2" value=""
  if [ -n "$current" ]; then
    value="$(normalize_bucket "$current")"
    if valid_bucket_name "$value"; then
      echo "Using ${label} from environment: ${value}" >&2
      printf '%s' "$value"
      return 0
    fi
    echo "Environment value for ${label} ('${current}') is not a valid bucket name; prompting instead." >&2
  fi
  while true; do
    read -p "Copy ${label} exactly from the left panel of your lab instructions (bucket name only, no gs://): " value
    value="$(normalize_bucket "$value")"
    if valid_bucket_name "$value"; then
      printf '%s' "$value"
      return 0
    fi
    echo "Invalid bucket name '${value}'. Bucket names are lowercase letters, digits, hyphens, underscores or dots. Try again." >&2
  done
}

# ---------------------------------------------------------------------------
# Environment detection
# ---------------------------------------------------------------------------

detect_project() {
  PROJECT_ID="$(gcloud config get-value project 2>/dev/null | tr -d '[:space:]')"
  if [ -z "$PROJECT_ID" ] || [ "$PROJECT_ID" = "(unset)" ]; then
    while true; do
      read -p "Could not auto-detect the Project ID. Copy the Project ID from your lab panel: " PROJECT_ID
      PROJECT_ID="$(trim "$PROJECT_ID")"
      if [[ "$PROJECT_ID" =~ ^[a-z][a-z0-9-]{4,28}[a-z0-9]$ ]]; then
        break
      fi
      echo "That does not look like a Project ID. Try again." >&2
    done
    gcloud config set project "$PROJECT_ID" >/dev/null 2>&1 || true
  fi
  echo "Project ID (auto-detected from gcloud config): ${PROJECT_ID}"
}

detect_region() {
  REGION="$(gcloud config get-value compute/region 2>/dev/null | tr -d '[:space:]')"
  if [ -z "$REGION" ] || [ "$REGION" = "(unset)" ]; then
    while true; do
      read -p "Copy the region from the 'Set the region' command in your lab instructions (for example us-east1): " REGION
      REGION="$(trim "$REGION")"
      if [[ "$REGION" =~ ^[a-z]+-[a-z]+[0-9]+$ ]]; then
        break
      fi
      echo "That does not look like a region. Try again." >&2
    done
  fi
  gcloud config set compute/region "$REGION" >/dev/null 2>&1 || true
  echo "Region: ${REGION}"
}

detect_account() {
  if [ -n "$USER_EMAIL" ]; then
    ACCOUNT_EMAIL="$USER_EMAIL"
    echo "User email (from USER_EMAIL environment): ${ACCOUNT_EMAIL}"
    return 0
  fi
  ACCOUNT_EMAIL="$(gcloud config get-value account 2>/dev/null | tr -d '[:space:]')"
  if [ -z "$ACCOUNT_EMAIL" ] || [ "$ACCOUNT_EMAIL" = "(unset)" ]; then
    while true; do
      read -p "Copy the student account email from your lab panel: " ACCOUNT_EMAIL
      ACCOUNT_EMAIL="$(trim "$ACCOUNT_EMAIL")"
      if [[ "$ACCOUNT_EMAIL" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]]; then
        break
      fi
      echo "That does not look like an email address. Try again." >&2
    done
  fi
  echo "Student account email: ${ACCOUNT_EMAIL}"
}

# ---------------------------------------------------------------------------
# CLI capability checks + REST fallback plumbing
# ---------------------------------------------------------------------------

cli_help_has() {
  # $1..$n-1 = command, last arg = pattern
  local pattern="${@: -1}"
  local cmd=("${@:1:$#-1}")
  "${cmd[@]}" --help 2>/dev/null | grep -q -- "$pattern"
}

check_cli_capabilities() {
  command -v gcloud >/dev/null 2>&1 || die "gcloud is not installed or not on PATH."
  if gcloud storage --help >/dev/null 2>&1; then
    HAS_GCLOUD_STORAGE=1
  else
    HAS_GCLOUD_STORAGE=0
  fi
  if [ "$HAS_GCLOUD_STORAGE" -eq 1 ]; then
    cli_help_has gcloud storage buckets update -- "--retention-period" && HAS_RETENTION_FLAG=1
    cli_help_has gcloud storage buckets update -- "--add-acl-grant" && HAS_ACL_GRANT_FLAG=1
    cli_help_has gcloud storage buckets update -- "--update-labels" && HAS_LABELS_FLAG=1
    cli_help_has gcloud storage buckets update -- "--default-storage-class" && HAS_DEFAULT_CLASS_FLAG=1
    cli_help_has gcloud storage buckets update -- "--uniform-bucket-level-access" && HAS_UBLA_FLAG=1
    cli_help_has gcloud storage buckets update -- "--public-access-prevention" && HAS_PAP_FLAG=1
  fi
  if [ "$HAS_GCLOUD_STORAGE" -eq 1 ] && [ "$HAS_RETENTION_FLAG" -eq 1 ] && [ "$HAS_ACL_GRANT_FLAG" -eq 1 ]; then
    echo "Route: gcloud storage (installed CLI supports the needed subcommands and flags)."
  else
    echo "Route: Cloud Storage JSON REST API fallback for operations the installed gcloud lacks (gcloud storage present=${HAS_GCLOUD_STORAGE}, retention flag=${HAS_RETENTION_FLAG}, acl-grant flag=${HAS_ACL_GRANT_FLAG})."
  fi
}

ensure_storage_api() {
  local enabled
  enabled="$(gcloud services list --enabled --filter='name:storage.googleapis.com' --format='value(name)' 2>/dev/null | head -n 1)"
  if [ -n "$enabled" ]; then
    echo "API check: storage.googleapis.com is already enabled."
    return 0
  fi
  echo "API check: storage.googleapis.com not listed as enabled; attempting to enable (student accounts often cannot, this is only a warning if it fails)."
  if gcloud services enable storage.googleapis.com >/dev/null 2>&1; then
    echo "API check: storage.googleapis.com enabled."
  else
    echo "WARNING: could not enable storage.googleapis.com (permission). Continuing - the API is normally pre-enabled in lab projects."
  fi
}

rest_token() {
  gcloud auth print-access-token 2>/dev/null
}

rest_get_bucket() {
  # $1 bucket; prints JSON on success
  local token
  token="$(rest_token)" || return 1
  curl -fsS -H "Authorization: Bearer ${token}" \
    "https://storage.googleapis.com/storage/v1/b/$1" 2>/dev/null
}

rest_bucket_field() {
  # $1 bucket, $2 python expression over dict d, prints value or empty
  rest_get_bucket "$1" | python3 -c "import sys,json
try:
    d=json.load(sys.stdin)
    v=$2
    print('' if v is None else v)
except Exception:
    print('')" 2>/dev/null
}

rest_create_bucket() {
  # $1 bucket, $2 storage class
  local token
  token="$(rest_token)" || return 1
  curl -fsS -X POST -H "Authorization: Bearer ${token}" -H "Content-Type: application/json" \
    "https://storage.googleapis.com/storage/v1/b?project=${PROJECT_ID}" \
    -d "{\"name\":\"$1\",\"storageClass\":\"$2\",\"location\":\"${REGION}\"}" >/dev/null
}

rest_patch_bucket() {
  # $1 bucket, $2 JSON body
  local token
  token="$(rest_token)" || return 1
  curl -fsS -X PATCH -H "Authorization: Bearer ${token}" -H "Content-Type: application/json" \
    "https://storage.googleapis.com/storage/v1/b/$1" -d "$2" >/dev/null
}

rest_upload_object() {
  # $1 bucket, $2 object name, $3 local file
  local token
  token="$(rest_token)" || return 1
  curl -fsS -X POST -H "Authorization: Bearer ${token}" -H "Content-Type: text/plain" \
    --data-binary "@$3" \
    "https://storage.googleapis.com/upload/storage/v1/b/$1/o?uploadType=media&name=$2" >/dev/null
}

rest_delete_object() {
  local token
  token="$(rest_token)" || return 1
  curl -fsS -X DELETE -H "Authorization: Bearer ${token}" \
    "https://storage.googleapis.com/storage/v1/b/$1/o/$2" >/dev/null
}

rest_add_acl() {
  # $1 = buckets|objects resource URL suffix, $2 entity, $3 role
  # Reads current ACL, appends the grant if missing, PATCHes it back.
  local token
  token="$(rest_token)" || return 1
  TOKEN="$token" RESOURCE="$1" ENTITY="$2" ROLE="$3" python3 - <<'PYEOF'
import json, os, urllib.request

token = os.environ["TOKEN"]
resource = os.environ["RESOURCE"]
entity = os.environ["ENTITY"]
role = os.environ["ROLE"]
base = "https://storage.googleapis.com/storage/v1/" + resource

def call(method, url, body=None):
    req = urllib.request.Request(url, method=method)
    req.add_header("Authorization", "Bearer " + token)
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        req.add_header("Content-Type", "application/json")
    with urllib.request.urlopen(req, data=data) as resp:
        raw = resp.read()
    return json.loads(raw) if raw else {}

current = call("GET", base)
acl = current.get("acl", [])
if any(e.get("entity") == entity and e.get("role") == role for e in acl):
    print("ACL grant already present (REST).")
    raise SystemExit(0)
acl.append({"entity": entity, "role": role})
call("PATCH", base, {"acl": acl})
print("ACL grant added (REST).")
PYEOF
}

# ---------------------------------------------------------------------------
# Bucket / object helpers (gcloud first, REST fallback, read-back printed)
# ---------------------------------------------------------------------------

bucket_exists() {
  if [ "$HAS_GCLOUD_STORAGE" -eq 1 ]; then
    gcloud storage buckets describe "gs://$1" --format='value(name)' >/dev/null 2>&1
  else
    rest_get_bucket "$1" >/dev/null 2>&1
  fi
}

list_buckets() {
  if [ "$HAS_GCLOUD_STORAGE" -eq 1 ]; then
    gcloud storage buckets list --format='value(name)' 2>/dev/null
  else
    local token
    token="$(rest_token)" || return 1
    curl -fsS -H "Authorization: Bearer ${token}" \
      "https://storage.googleapis.com/storage/v1/b?project=${PROJECT_ID}" 2>/dev/null \
      | python3 -c "import sys,json
try:
    d=json.load(sys.stdin)
    print('\n'.join(i.get('name','') for i in d.get('items',[])))
except Exception:
    pass" 2>/dev/null
  fi
}

bucket_field() {
  # $1 bucket, $2 gcloud format value(...) inner, $3 python expr for REST
  local out=""
  if [ "$HAS_GCLOUD_STORAGE" -eq 1 ]; then
    out="$(gcloud storage buckets describe "gs://$1" --format="value($2)" 2>/dev/null | head -n 1)"
  fi
  if [ -z "$out" ]; then
    out="$(rest_bucket_field "$1" "$3")"
  fi
  printf '%s' "$out"
}

poll_bucket_exists() {
  # $1 bucket, $2 label (for messages). Retries while lab provisioning lags.
  local bucket="$1" label="$2" attempt=1 last_err=""
  while [ "$attempt" -le "$POLL_ATTEMPTS" ]; do
    if bucket_exists "$bucket"; then
      echo "${label} validated at runtime: gs://${bucket} exists."
      return 0
    fi
    if [ "$HAS_GCLOUD_STORAGE" -eq 1 ]; then
      last_err="$(gcloud storage buckets describe "gs://${bucket}" 2>&1 | tail -n 3)"
    fi
    echo "Waiting for pre-provisioned ${label} gs://${bucket} (attempt ${attempt}/${POLL_ATTEMPTS})..."
    attempt=$((attempt + 1))
    [ "$attempt" -le "$POLL_ATTEMPTS" ] && sleep "$POLL_DELAY"
  done
  echo "ERROR: pre-provisioned ${label} gs://${bucket} was not found after ${POLL_ATTEMPTS} attempts." >&2
  echo "Diagnostics:" >&2
  echo "  Project: ${PROJECT_ID}  Region: ${REGION}" >&2
  echo "  Last describe output: ${last_err}" >&2
  echo "  Buckets currently visible in the project:" >&2
  list_buckets | sed 's/^/    /' >&2
  echo "  The lab note says resources may still be provisioning: refresh the lab page, wait a few minutes, confirm ${label} in the left panel, then rerun this script (it is resume-safe)." >&2
  return 1
}

create_bucket_if_needed() {
  # $1 bucket, $2 storage class (uppercase)
  local bucket="$1" class="$2" current=""
  if bucket_exists "$bucket"; then
    current="$(bucket_field "$bucket" "storageClass" "d.get('storageClass','')")"
    echo "Resume: gs://${bucket} already exists (storage class: ${current:-unknown})."
    if [ "$current" = "$class" ]; then
      echo "Resume: storage class already ${class}; skipping creation."
      return 0
    fi
    echo "Existing bucket class is '${current:-unknown}', task needs ${class}; updating default storage class instead of recreating."
    set_default_storage_class "$bucket" "$class"
    return $?
  fi
  echo "Creating bucket gs://${bucket} with ${class} storage class in ${REGION}..."
  if [ "$HAS_GCLOUD_STORAGE" -eq 1 ]; then
    gcloud storage buckets create "gs://${bucket}" --location="${REGION}" --default-storage-class="${class}" --project="${PROJECT_ID}" || return 1
  else
    echo "Route: REST bucket insert (gcloud storage unavailable)."
    rest_create_bucket "$bucket" "$class" || return 1
  fi
  current="$(bucket_field "$bucket" "storageClass" "d.get('storageClass','')")"
  echo "Read-back: gs://${bucket} storage class = ${current}"
  [ "$current" = "$class" ] || echo "WARNING: read-back class '${current}' does not match requested '${class}' yet; the checker may need a moment, rerun the script if Task 1 stays red."
}

set_default_storage_class() {
  # $1 bucket, $2 class
  local bucket="$1" class="$2" current=""
  current="$(bucket_field "$bucket" "storageClass" "d.get('storageClass','')")"
  if [ "$current" = "$class" ]; then
    echo "Resume: gs://${bucket} default storage class already ${class}; skipping."
    return 0
  fi
  if [ "$HAS_GCLOUD_STORAGE" -eq 1 ] && [ "$HAS_DEFAULT_CLASS_FLAG" -eq 1 ]; then
    gcloud storage buckets update "gs://${bucket}" --default-storage-class="${class}" || return 1
  else
    echo "Route: REST bucket patch for default storage class."
    rest_patch_bucket "$bucket" "{\"storageClass\":\"${class}\"}" || return 1
  fi
  current="$(bucket_field "$bucket" "storageClass" "d.get('storageClass','')")"
  echo "Read-back: gs://${bucket} storage class = ${current}"
}

set_retention_30s() {
  # $1 bucket
  local bucket="$1" current=""
  current="$(bucket_field "$bucket" "retentionPolicy.retentionPeriod" "d.get('retentionPolicy',{}).get('retentionPeriod','')")"
  if [ "$current" = "30" ]; then
    echo "Resume: gs://${bucket} retention period already 30 seconds; skipping."
    return 0
  fi
  echo "Setting 30-second retention policy on gs://${bucket}..."
  if [ "$HAS_GCLOUD_STORAGE" -eq 1 ] && [ "$HAS_RETENTION_FLAG" -eq 1 ]; then
    if ! gcloud storage buckets update "gs://${bucket}" --retention-period=30s; then
      echo "gcloud rejected --retention-period=30s; falling back to REST retention patch."
      rest_patch_bucket "$bucket" '{"retentionPolicy":{"retentionPeriod":"30"}}' || return 1
    fi
  else
    echo "Route: REST bucket patch for retention policy."
    rest_patch_bucket "$bucket" '{"retentionPolicy":{"retentionPeriod":"30"}}' || return 1
  fi
  current="$(bucket_field "$bucket" "retentionPolicy.retentionPeriod" "d.get('retentionPolicy',{}).get('retentionPeriod','')")"
  echo "Read-back: gs://${bucket} retentionPeriod = ${current} (seconds)"
  [ "$current" = "30" ] || die "Retention read-back is '${current}', expected 30. Rerun the script; if it persists, report the Form ID and Task 2."
}

object_exists() {
  if [ "$HAS_GCLOUD_STORAGE" -eq 1 ]; then
    gcloud storage objects describe "gs://$1/$2" --format='value(name)' >/dev/null 2>&1
  else
    local token
    token="$(rest_token)" || return 1
    curl -fsS -H "Authorization: Bearer ${token}" \
      "https://storage.googleapis.com/storage/v1/b/$1/o/$2" >/dev/null 2>&1
  fi
}

object_content() {
  if [ "$HAS_GCLOUD_STORAGE" -eq 1 ]; then
    gcloud storage cat "gs://$1/$2" 2>/dev/null
  else
    local token
    token="$(rest_token)" || return 1
    curl -fsS -H "Authorization: Bearer ${token}" \
      "https://storage.googleapis.com/download/storage/v1/b/$1/o/$2?alt=media" 2>/dev/null
  fi
}

upload_sample() {
  # $1 bucket, $2 exact file content (single line)
  local bucket="$1" content="$2" tmpfile existing=""
  if object_exists "$bucket" "sample.txt"; then
    existing="$(object_content "$bucket" "sample.txt")"
    if [ "$existing" = "$content" ]; then
      echo "Resume: gs://${bucket}/sample.txt already has the expected content; skipping upload."
      return 0
    fi
  fi
  tmpfile="$(mktemp)"
  printf '%s\n' "$content" > "$tmpfile"
  echo "Uploading sample.txt to gs://${bucket}/sample.txt..."
  if [ "$HAS_GCLOUD_STORAGE" -eq 1 ]; then
    gcloud storage cp "$tmpfile" "gs://${bucket}/sample.txt" || { rm -f "$tmpfile"; return 1; }
  else
    echo "Route: REST media upload."
    rest_upload_object "$bucket" "sample.txt" "$tmpfile" || { rm -f "$tmpfile"; return 1; }
  fi
  rm -f "$tmpfile"
  existing="$(object_content "$bucket" "sample.txt")"
  echo "Read-back: gs://${bucket}/sample.txt content = '${existing}'"
  [ "$existing" = "$content" ] || die "Uploaded sample.txt content read-back mismatch on gs://${bucket}."
}

delete_sample_if_present() {
  local bucket="$1"
  if object_exists "$bucket" "sample.txt"; then
    echo "Deleting existing gs://${bucket}/sample.txt so it can be replaced (part of this task; re-upload follows immediately)."
    if [ "$HAS_GCLOUD_STORAGE" -eq 1 ]; then
      gcloud storage rm "gs://${bucket}/sample.txt" || return 1
    else
      echo "Route: REST object delete."
      rest_delete_object "$bucket" "sample.txt" || return 1
    fi
  else
    echo "No existing gs://${bucket}/sample.txt to delete."
  fi
}

disable_ubla() {
  local bucket="$1" current=""
  current="$(bucket_field "$bucket" "iamConfiguration.uniformBucketLevelAccess.enabled" "d.get('iamConfiguration',{}).get('uniformBucketLevelAccess',{}).get('enabled','')")"
  if [ "$current" = "false" ] || [ "$current" = "False" ]; then
    echo "Resume: uniform bucket-level access already disabled on gs://${bucket}; skipping."
    return 0
  fi
  echo "Disabling uniform bucket-level access on gs://${bucket} (needed for ACL grants)..."
  if [ "$HAS_GCLOUD_STORAGE" -eq 1 ] && [ "$HAS_UBLA_FLAG" -eq 1 ]; then
    gcloud storage buckets update "gs://${bucket}" --no-uniform-bucket-level-access || return 1
  else
    echo "Route: REST bucket patch for uniform bucket-level access."
    rest_patch_bucket "$bucket" '{"iamConfiguration":{"uniformBucketLevelAccess":{"enabled":false}}}' || return 1
  fi
  current="$(bucket_field "$bucket" "iamConfiguration.uniformBucketLevelAccess.enabled" "d.get('iamConfiguration',{}).get('uniformBucketLevelAccess',{}).get('enabled','')")"
  echo "Read-back: gs://${bucket} uniformBucketLevelAccess.enabled = ${current}"
}

bucket_acl_has() {
  # $1 bucket, $2 entity, $3 role
  local json=""
  if [ "$HAS_GCLOUD_STORAGE" -eq 1 ]; then
    json="$(gcloud storage buckets describe "gs://$1" --format='json(acl)' 2>/dev/null)"
  fi
  if [ -z "$json" ]; then
    json="$(rest_get_bucket "$1")"
  fi
  printf '%s' "$json" | grep -q "$2" && printf '%s' "$json" | grep -q "$3"
}

object_acl_has() {
  local json=""
  if [ "$HAS_GCLOUD_STORAGE" -eq 1 ]; then
    json="$(gcloud storage objects describe "gs://$1/$2" --format='json(acl)' 2>/dev/null)"
  fi
  if [ -z "$json" ]; then
    local token
    token="$(rest_token)" || return 1
    json="$(curl -fsS -H "Authorization: Bearer ${token}" "https://storage.googleapis.com/storage/v1/b/$1/o/$2" 2>/dev/null)"
  fi
  printf '%s' "$json" | grep -qi "$3" && printf '%s' "$json" | grep -q "$4"
}

grant_bucket_owner_acl() {
  local bucket="$1" entity="user-${ACCOUNT_EMAIL}"
  if bucket_acl_has "$bucket" "$entity" "OWNER"; then
    echo "Resume: bucket ACL already grants OWNER to ${entity}; skipping."
    return 0
  fi
  echo "Granting bucket ACL OWNER to ${entity} on gs://${bucket}..."
  if [ "$HAS_GCLOUD_STORAGE" -eq 1 ] && [ "$HAS_ACL_GRANT_FLAG" -eq 1 ]; then
    gcloud storage buckets update "gs://${bucket}" --add-acl-grant="entity=${entity},role=OWNER" || return 1
  else
    echo "Route: REST bucket ACL patch."
    rest_add_acl "b/${bucket}" "$entity" "OWNER" || return 1
  fi
  bucket_acl_has "$bucket" "$entity" "OWNER" || die "Bucket ACL read-back does not show OWNER for ${entity}."
  echo "Read-back: bucket ACL OWNER grant confirmed for ${entity}."
}

grant_object_public_read() {
  local bucket="$1"
  if object_acl_has "$bucket" "sample.txt" "allUsers" "READER"; then
    echo "Resume: gs://${bucket}/sample.txt already grants READER to allUsers; skipping."
    return 0
  fi
  echo "Granting object ACL READER to allUsers on gs://${bucket}/sample.txt..."
  if [ "$HAS_GCLOUD_STORAGE" -eq 1 ] && [ "$HAS_ACL_GRANT_FLAG" -eq 1 ]; then
    if ! gcloud storage objects update "gs://${bucket}/sample.txt" --add-acl-grant="entity=allUsers,role=READER"; then
      echo "Public ACL grant failed; public access prevention may be enforced. Relaxing it on this bucket and retrying once."
      if [ "$HAS_PAP_FLAG" -eq 1 ]; then
        gcloud storage buckets update "gs://${bucket}" --no-public-access-prevention || return 1
      else
        rest_patch_bucket "$bucket" '{"iamConfiguration":{"publicAccessPrevention":"inherited"}}' || return 1
      fi
      gcloud storage objects update "gs://${bucket}/sample.txt" --add-acl-grant="entity=allUsers,role=READER" || return 1
    fi
  else
    echo "Route: REST object ACL patch."
    rest_add_acl "b/${bucket}/o/sample.txt" "allUsers" "READER" || return 1
  fi
  object_acl_has "$bucket" "sample.txt" "allUsers" "READER" || die "Object ACL read-back does not show allUsers READER."
  echo "Read-back: object ACL allUsers READER grant confirmed."
}

set_bucket_label() {
  local bucket="$1" current=""
  current="$(bucket_field "$bucket" "labels.key" "d.get('labels',{}).get('key','')")"
  if [ "$current" = "value" ]; then
    echo "Resume: gs://${bucket} already has label key=value; skipping."
    return 0
  fi
  echo "Setting label key=value on gs://${bucket}..."
  if [ "$HAS_GCLOUD_STORAGE" -eq 1 ] && [ "$HAS_LABELS_FLAG" -eq 1 ]; then
    gcloud storage buckets update "gs://${bucket}" --update-labels=key=value || return 1
  else
    echo "Route: REST bucket patch for labels."
    rest_patch_bucket "$bucket" '{"labels":{"key":"value"}}' || return 1
  fi
  current="$(bucket_field "$bucket" "labels.key" "d.get('labels',{}).get('key','')")"
  echo "Read-back: gs://${bucket} label key = ${current}"
  [ "$current" = "value" ] || die "Label read-back mismatch on gs://${bucket}."
}

# ---------------------------------------------------------------------------
# Form flows
# ---------------------------------------------------------------------------

run_form_1() {
  echo "=== Form 1 ==="
  echo "Task 1: create Bucket1 with the Task 1 storage class (${TASK1_CLASS})."
  create_bucket_if_needed "$BUCKET_1" "$TASK1_CLASS" || die "Task 1 failed."

  echo "Task 2: add a 30-second retention policy to pre-created Bucket2."
  poll_bucket_exists "$BUCKET_2" "Bucket2" || die "Task 2 cannot continue without Bucket2."
  set_retention_30s "$BUCKET_2" || die "Task 2 failed."

  echo "Task 3: add sample.txt to pre-created Bucket3."
  poll_bucket_exists "$BUCKET_3" "Bucket3" || die "Task 3 cannot continue without Bucket3."
  upload_sample "$BUCKET_3" "Awesome Lab" || die "Task 3 failed."
}

run_form_2() {
  echo "=== Form 2 ==="
  detect_account
  echo "Task 1: create Bucket1 with the Task 1 storage class (${TASK1_CLASS})."
  create_bucket_if_needed "$BUCKET_1" "$TASK1_CLASS" || die "Task 1 failed."

  echo "Task 2: bucket operations on pre-created Bucket2."
  poll_bucket_exists "$BUCKET_2" "Bucket2" || die "Task 2 cannot continue without Bucket2."
  disable_ubla "$BUCKET_2" || die "Task 2 (uniform bucket-level access) failed."
  grant_bucket_owner_acl "$BUCKET_2" || die "Task 2 (bucket ACL) failed."
  if object_exists "$BUCKET_2" "sample.txt" \
     && [ "$(object_content "$BUCKET_2" "sample.txt")" = "Awesome Lab" ] \
     && object_acl_has "$BUCKET_2" "sample.txt" "allUsers" "READER"; then
    echo "Resume: gs://${BUCKET_2}/sample.txt already replaced and public; skipping delete/re-upload."
  else
    delete_sample_if_present "$BUCKET_2" || die "Task 2 (delete sample.txt) failed."
    upload_sample "$BUCKET_2" "Awesome Lab" || die "Task 2 (upload sample.txt) failed."
    grant_object_public_read "$BUCKET_2" || die "Task 2 (public object ACL) failed."
  fi

  echo "Task 3: add label key=value to pre-created Bucket3."
  poll_bucket_exists "$BUCKET_3" "Bucket3" || die "Task 3 cannot continue without Bucket3."
  set_bucket_label "$BUCKET_3" || die "Task 3 failed."
}

run_form_3() {
  echo "=== Form 3 ==="
  echo "Task 1: create Bucket1 with the Task 1 storage class (${TASK1_CLASS})."
  create_bucket_if_needed "$BUCKET_1" "$TASK1_CLASS" || die "Task 1 failed."

  echo "Task 2: write the edited sample.txt content into pre-created Bucket2."
  poll_bucket_exists "$BUCKET_2" "Bucket2" || die "Task 2 cannot continue without Bucket2."
  upload_sample "$BUCKET_2" "This is an example of editing the file content for cloud storage object" || die "Task 2 failed."

  echo "Task 3: set the default storage class of pre-created Bucket3 to ARCHIVE."
  poll_bucket_exists "$BUCKET_3" "Bucket3" || die "Task 3 cannot continue without Bucket3."
  set_default_storage_class "$BUCKET_3" "ARCHIVE" || die "Task 3 failed."
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

prompt_form_and_buckets() {
  while true; do
    read -p "Copy the Form number from the Form ID in your lab panel (form-1, form-2 or form-3 -> enter 1, 2 or 3): " FORM_NUMBER
    FORM_NUMBER="$(trim "$FORM_NUMBER")"
    case "$FORM_NUMBER" in
      1|2|3) break ;;
      *) echo "Invalid form number '${FORM_NUMBER}'. Enter 1, 2 or 3." >&2 ;;
    esac
  done

  BUCKET_1="$(prompt_bucket "Bucket1" "$BUCKET_1")"
  BUCKET_2="$(prompt_bucket "Bucket2" "$BUCKET_2")"
  BUCKET_3="$(prompt_bucket "Bucket3" "$BUCKET_3")"

  local class_input=""
  while true; do
    read -p "Copy the storage class word from Task 1 in your lab panel (Coldline, Nearline, Standard or Archive): " class_input
    class_input="$(trim "$class_input")"
    case "$(printf '%s' "$class_input" | tr '[:lower:]' '[:upper:]')" in
      COLDLINE) TASK1_CLASS="COLDLINE"; break ;;
      NEARLINE) TASK1_CLASS="NEARLINE"; break ;;
      STANDARD) TASK1_CLASS="STANDARD"; break ;;
      ARCHIVE) TASK1_CLASS="ARCHIVE"; break ;;
      *) echo "Invalid storage class '${class_input}'. Copy the exact class word from Task 1." >&2 ;;
    esac
  done
}

main() {
  check_cli_capabilities
  detect_project
  detect_region
  ensure_storage_api

  echo "Buckets currently visible in the project (runtime list):"
  list_buckets | sed 's/^/  /'

  prompt_form_and_buckets

  echo "Summary: Form=${FORM_NUMBER} Project=${PROJECT_ID} Region=${REGION}"
  echo "  Bucket1=${BUCKET_1} Bucket2=${BUCKET_2} Bucket3=${BUCKET_3} Task1Class=${TASK1_CLASS}"

  case "$FORM_NUMBER" in
    1) run_form_1 ;;
    2) run_form_2 ;;
    3) run_form_3 ;;
  esac

  echo "All tasks for Form ${FORM_NUMBER} are done. Click 'Check my progress' for Tasks 1-3 in the lab panel."
  echo "If a task stays red, rerun this script (resume-safe) and report the Form ID + Task Number with the output above."
}

if [ "${ARC111_SOURCE_ONLY:-0}" = "1" ]; then
  return 0 2>/dev/null || exit 0
fi

main "$@"
