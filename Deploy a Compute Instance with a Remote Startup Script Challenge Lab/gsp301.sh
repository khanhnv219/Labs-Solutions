#!/bin/bash
# GSP301 - Deploy a Compute Instance with a Remote Startup Script: Challenge Lab
# Cloud Architecture: Design, Implement, and Manage (course 640), challenge lab 1 of 6.
# Marker: fix2-2026-12-14
# Tasks (skills.google/focuses/1735, Manual Last Updated November 30, 2026):
#   1. Create a storage bucket and copy the startup script
#   2. Create a VM instance with a remote startup script
#   3. Create a firewall rule to allow traffic (80/tcp)
#   4. Test that the VM is serving web content
# Resume-safe: rerunning detects finished tasks and skips them.
# No pauses: this lab has no check-blocking delete and no manual console step.

set -uo pipefail

SCRIPT_MARKER="fix2-2026-12-14"
LAB_CODE="GSP301"
VM_NAME="web-server-vm"
FW_RULE="allow-http-80"
SRC_OBJECT="gs://spls/gsp301/install-web.sh"
OBJECT_NAME="install-web.sh"

log()  { echo "[${LAB_CODE}] $*"; }
warn() { echo "[${LAB_CODE}][WARN] $*" >&2; }
die()  { echo "[${LAB_CODE}][ERROR] $*" >&2; exit 1; }

# ---------------------------------------------------------------- helpers ---
detect_project() {
  PROJECT_ID="$(gcloud config get-value project 2>/dev/null | tr -d '[:space:]')"
  if [[ -z "${PROJECT_ID}" || "${PROJECT_ID}" == "(unset)" ]]; then
    PROJECT_ID="${DEVSHELL_PROJECT_ID:-}"
  fi
  if [[ -z "${PROJECT_ID}" ]]; then
    read -r -p "Project ID could not be auto-detected. Enter the lab Project ID: " PROJECT_ID
  fi
  [[ -n "${PROJECT_ID}" ]] || die "No Project ID available."
  log "Project ID (auto-detected): ${PROJECT_ID}"
  gcloud config set project "${PROJECT_ID}" >/dev/null 2>&1 || true
}

api_check() {
  # Check first; student accounts often cannot enable APIs. Warn and continue.
  local svc="$1" enabled
  enabled="$(gcloud services list --enabled --project="${PROJECT_ID}" \
    --filter="config.name=${svc}" --format='value(config.name)' 2>/dev/null || true)"
  if [[ "${enabled}" == "${svc}" ]]; then
    log "API already enabled: ${svc}"
    return 0
  fi
  log "API not listed as enabled: ${svc} - attempting enable (may warn and continue)"
  if gcloud services enable "${svc}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
    log "API enabled: ${svc}"
  else
    warn "Could not enable ${svc} (student accounts often lack serviceusage.services.enable). Continuing - the API usually already works in lab projects."
  fi
}

cli_help_has() {
  # $1..n-1 = command words, last arg = text that must appear in --help output
  local needle="${!#}"
  local cmd=("${@:1:$#-1}")
  "${cmd[@]}" --help 2>/dev/null | grep -qi -- "${needle}"
}

grant_with_condition_fallback() {
  # fix2 (IAM-condition audit): $1 = label, rest = gcloud
  # add-iam-policy-binding command (without --condition). Tries
  # --condition=None first (required non-interactively when the policy
  # already holds conditional bindings); only an unrecognized-flag stderr
  # triggers one flag-less retry. Prints real stderr for every failed
  # attempt and which route succeeded.
  local label="$1"; shift
  local grant_err=""
  if grant_err="$("$@" --condition=None 2>&1 >/dev/null)"; then
    log "${label}: granted (--condition=None route)."
    return 0
  fi
  warn "${label}: attempt with --condition=None failed. gcloud stderr:"
  echo "${grant_err}" >&2
  if grep -qiE 'unrecognized arguments|no such option|no such flag|unknown flag|invalid choice.*--condition|--condition.*(not|invalid)' <<<"${grant_err}"; then
    warn "${label}: installed gcloud rejects --condition; retrying once without the flag..."
    if grant_err="$("$@" 2>&1 >/dev/null)"; then
      log "${label}: granted (fallback route without --condition)."
      return 0
    fi
    warn "${label}: flag-less retry also failed. gcloud stderr:"
    echo "${grant_err}" >&2
  fi
  return 1
}

detect_zone() {
  # Zone is randomised per lab instance (the lab text states it). Prefer, in
  # order: zone of an existing VM from a previous run, gcloud config zone,
  # then prompt the user to copy the zone from their lab text.
  local existing cfg
  existing="$(gcloud compute instances list --project="${PROJECT_ID}" \
    --filter="name=${VM_NAME}" --format='value(zone)' 2>/dev/null | head -n1)"
  if [[ -n "${existing}" ]]; then
    ZONE="${existing##*/}"
    log "Resume: existing ${VM_NAME} found in zone ${ZONE}"
    return 0
  fi
  cfg="$(gcloud config get-value compute/zone 2>/dev/null | tr -d '[:space:]')"
  if [[ -n "${cfg}" && "${cfg}" != "(unset)" ]]; then
    ZONE="${cfg}"
    log "Zone from gcloud config: ${ZONE} (verify it matches your lab text)"
  else
    while true; do
      read -r -p "Enter the zone stated in your lab text (e.g. us-west1-a): " ZONE
      if [[ "${ZONE}" =~ ^[a-z]+-[a-z]+[0-9]+-[a-z]$ ]]; then break; fi
      warn "That does not look like a zone (expected form like us-west1-a). Try again."
    done
  fi
  if ! gcloud compute zones describe "${ZONE}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
    die "Zone '${ZONE}' could not be validated in project ${PROJECT_ID}. Copy the exact zone from your lab text and rerun."
  fi
  REGION="${ZONE%-*}"
  log "Zone validated: ${ZONE} (region ${REGION})"
}

# Storage route: prefer `gcloud storage`, fall back to gsutil, else REST note.
select_storage_cli() {
  if gcloud storage --help >/dev/null 2>&1 && cli_help_has gcloud storage buckets create "buckets"; then
    STORAGE_CLI="gcloud-storage"
  elif command -v gsutil >/dev/null 2>&1; then
    STORAGE_CLI="gsutil"
  else
    STORAGE_CLI="rest"
  fi
  log "Storage route: ${STORAGE_CLI}"
}

bucket_exists() {
  case "${STORAGE_CLI}" in
    gcloud-storage) gcloud storage buckets describe "gs://${BUCKET}" >/dev/null 2>&1 ;;
    gsutil)         gsutil ls -b "gs://${BUCKET}" >/dev/null 2>&1 ;;
    *)              curl -sf -H "Authorization: Bearer $(gcloud auth print-access-token)" \
                      "https://storage.googleapis.com/storage/v1/b/${BUCKET}" >/dev/null 2>&1 ;;
  esac
}

object_exists() {
  case "${STORAGE_CLI}" in
    gcloud-storage) gcloud storage ls "gs://${BUCKET}/${OBJECT_NAME}" >/dev/null 2>&1 ;;
    gsutil)         gsutil ls "gs://${BUCKET}/${OBJECT_NAME}" >/dev/null 2>&1 ;;
    *)              curl -sf -H "Authorization: Bearer $(gcloud auth print-access-token)" \
                      "https://storage.googleapis.com/storage/v1/b/${BUCKET}/o/${OBJECT_NAME}" >/dev/null 2>&1 ;;
  esac
}

list_buckets() {
  log "Existing buckets in project (runtime list):"
  case "${STORAGE_CLI}" in
    gcloud-storage) gcloud storage buckets list --project="${PROJECT_ID}" --format='value(name)' 2>/dev/null || true ;;
    gsutil)         gsutil ls -p "${PROJECT_ID}" 2>/dev/null || true ;;
    *)              curl -s -H "Authorization: Bearer $(gcloud auth print-access-token)" \
                      "https://storage.googleapis.com/storage/v1/b?project=${PROJECT_ID}" 2>/dev/null | grep -o '"name": "[^"]*"' || true ;;
  esac
}

# HTTP readiness: poll the real Apache root route. 200 = serving.
http_code() {
  curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$1" 2>/dev/null || echo "000"
}

wait_for_http() {
  # $1=url $2=timeout_seconds $3=interval_seconds ; returns 0 on HTTP 200
  local url="$1" timeout_s="$2" interval_s="$3" waited=0 code=""
  while (( waited < timeout_s )); do
    code="$(http_code "${url}")"
    log "HTTP poll ${url} -> ${code} (waited ${waited}s/${timeout_s}s)"
    if [[ "${code}" == "200" ]]; then return 0; fi
    sleep "${interval_s}"
    waited=$(( waited + interval_s ))
  done
  warn "HTTP poll timed out. Last status code: ${code}"
  return 1
}

wait_for_instance_running() {
  local timeout_s=300 waited=0 status=""
  while (( waited < timeout_s )); do
    status="$(gcloud compute instances describe "${VM_NAME}" --zone="${ZONE}" \
      --project="${PROJECT_ID}" --format='value(status)' 2>/dev/null || echo "")"
    log "Instance ${VM_NAME} status: ${status:-unknown} (waited ${waited}s/${timeout_s}s)"
    [[ "${status}" == "RUNNING" ]] && return 0
    sleep 15; waited=$(( waited + 15 ))
  done
  warn "Instance did not reach RUNNING within ${timeout_s}s. Last status: ${status}"
  return 1
}

print_diagnostics() {
  warn "--- Diagnostics ---"
  gcloud compute instances describe "${VM_NAME}" --zone="${ZONE}" --project="${PROJECT_ID}" \
    --format='yaml(status,networkInterfaces[0].accessConfigs[0].natIP,tags.items,metadata.items)' 2>&1 | head -n 40 || true
  warn "Firewall rules on default network:"
  gcloud compute firewall-rules list --project="${PROJECT_ID}" \
    --filter="network~default" --format='table(name,allowed[].map().firewall_rule().list(),targetTags.list())' 2>&1 | head -n 20 || true
  warn "Bucket objects:"
  case "${STORAGE_CLI}" in
    gcloud-storage) gcloud storage ls "gs://${BUCKET}/" 2>&1 | head -n 10 || true ;;
    gsutil)         gsutil ls "gs://${BUCKET}/" 2>&1 | head -n 10 || true ;;
  esac
  warn "Last serial console lines (startup script execution):"
  gcloud compute instances get-serial-port-output "${VM_NAME}" --zone="${ZONE}" \
    --project="${PROJECT_ID}" 2>/dev/null | tail -n 30 || true
}

# REST fallback for instance creation if the installed gcloud lacks the flags.
create_instance_rest() {
  log "Route: Compute Engine REST API (instances.insert)"
  local token
  token="$(gcloud auth print-access-token)"
  curl -sf -X POST \
    -H "Authorization: Bearer ${token}" -H "Content-Type: application/json" \
    "https://compute.googleapis.com/compute/v1/projects/${PROJECT_ID}/zones/${ZONE}/instances" \
    -d "{
      \"name\": \"${VM_NAME}\",
      \"machineType\": \"zones/${ZONE}/machineTypes/e2-small\",
      \"tags\": {\"items\": [\"http-server\"]},
      \"disks\": [{\"boot\": true, \"autoDelete\": true,
        \"initializeParams\": {\"sourceImage\": \"projects/debian-cloud/global/images/family/debian-12\"}}],
      \"networkInterfaces\": [{\"network\": \"global/networks/default\",
        \"accessConfigs\": [{\"type\": \"ONE_TO_ONE_NAT\", \"name\": \"External NAT\"}]}],
      \"metadata\": {\"items\": [{\"key\": \"startup-script-url\",
        \"value\": \"gs://${BUCKET}/${OBJECT_NAME}\"}]},
      \"serviceAccounts\": [{\"email\": \"default\",
        \"scopes\": [\"https://www.googleapis.com/auth/devstorage.read_only\",
                    \"https://www.googleapis.com/auth/logging.write\",
                    \"https://www.googleapis.com/auth/monitoring.write\"]}]
    }" >/dev/null
}

# ------------------------------------------------------------------- main ---
main() {
  echo "=================================================================="
  log "GSP301 Deploy a Compute Instance with a Remote Startup Script"
  log "Script marker: ${SCRIPT_MARKER}"
  echo "=================================================================="

  command -v gcloud >/dev/null 2>&1 || die "gcloud not found. Run this in Cloud Shell."
  detect_project

  # CLI capability checks (runtime, against the installed CLI version)
  if cli_help_has gcloud compute instances create "startup-script-url"; then
    INSTANCE_ROUTE="gcloud"
  else
    INSTANCE_ROUTE="rest"
    warn "Installed gcloud lacks expected instances-create flags; will use REST fallback."
  fi
  log "Instance create route: ${INSTANCE_ROUTE}"
  select_storage_cli

  api_check "compute.googleapis.com"
  api_check "storage.googleapis.com"

  detect_zone
  BUCKET="${PROJECT_ID}"
  log "Bucket name (project-named, the lab convention): gs://${BUCKET}"

  # ---- Task 1: bucket + copy startup script -------------------------------
  log "Task 1: storage bucket and startup script copy"
  list_buckets
  if bucket_exists; then
    log "Resume: bucket gs://${BUCKET} already exists - skipping create."
  else
    log "Creating bucket gs://${BUCKET} in ${REGION}"
    case "${STORAGE_CLI}" in
      gcloud-storage) gcloud storage buckets create "gs://${BUCKET}" --project="${PROJECT_ID}" --location="${REGION}" --uniform-bucket-level-access || die "Bucket create failed." ;;
      gsutil)         gsutil mb -p "${PROJECT_ID}" -l "${REGION}" -b on "gs://${BUCKET}" || die "Bucket create failed." ;;
      *)              curl -sf -X POST -H "Authorization: Bearer $(gcloud auth print-access-token)" -H "Content-Type: application/json" \
                        "https://storage.googleapis.com/storage/v1/b?project=${PROJECT_ID}" \
                        -d "{\"name\":\"${BUCKET}\",\"location\":\"${REGION}\"}" >/dev/null || die "Bucket create (REST) failed." ;;
    esac
  fi

  log "Validating provided startup script exists at ${SRC_OBJECT}"
  case "${STORAGE_CLI}" in
    gcloud-storage) gcloud storage ls "${SRC_OBJECT}" >/dev/null 2>&1 || die "Provided script ${SRC_OBJECT} not readable. Check the lab text / Student Resources." ;;
    gsutil)         gsutil ls "${SRC_OBJECT}" >/dev/null 2>&1 || die "Provided script ${SRC_OBJECT} not readable. Check the lab text / Student Resources." ;;
    *)              : ;;
  esac

  if object_exists; then
    log "Resume: gs://${BUCKET}/${OBJECT_NAME} already present - skipping copy."
  else
    log "Copying ${SRC_OBJECT} -> gs://${BUCKET}/${OBJECT_NAME}"
    case "${STORAGE_CLI}" in
      gcloud-storage) gcloud storage cp "${SRC_OBJECT}" "gs://${BUCKET}/${OBJECT_NAME}" || die "Script copy failed." ;;
      gsutil)         gsutil cp "${SRC_OBJECT}" "gs://${BUCKET}/${OBJECT_NAME}" || die "Script copy failed." ;;
      *)              die "No storage CLI available for the copy step." ;;
    esac
  fi
  object_exists || die "Object gs://${BUCKET}/${OBJECT_NAME} still not visible after copy."
  log "Read-back: object present at gs://${BUCKET}/${OBJECT_NAME}"

  # The VM's default service account must be able to read the script.
  local proj_number sa gsutil_err=""
  proj_number="$(gcloud projects describe "${PROJECT_ID}" --format='value(projectNumber)' 2>/dev/null || true)"
  if [[ -n "${proj_number}" ]]; then
    sa="${proj_number}-compute@developer.gserviceaccount.com"
    log "Granting roles/storage.objectViewer on the bucket to ${sa} (warn-and-continue)"
    case "${STORAGE_CLI}" in
      gcloud-storage) grant_with_condition_fallback "Bucket IAM grant (roles/storage.objectViewer for ${sa})" gcloud storage buckets add-iam-policy-binding "gs://${BUCKET}" --member="serviceAccount:${sa}" --role="roles/storage.objectViewer" || warn "IAM grant failed (see gcloud stderr above); continuing (lab default SA usually already has access)." ;;
      # gsutil iam ch has no --condition concept; capture and print its stderr on failure instead of discarding it.
      gsutil)         if ! gsutil_err="$(gsutil iam ch "serviceAccount:${sa}:objectViewer" "gs://${BUCKET}" 2>&1 >/dev/null)"; then warn "IAM grant failed; continuing (lab default SA usually already has access). gsutil stderr:"; echo "${gsutil_err}" >&2; fi ;;
      *)              warn "REST storage route: skipping bucket IAM grant for ${sa}; the lab default SA usually already has access." ;;
    esac
  fi

  # ---- Task 2: VM with remote startup script ------------------------------
  log "Task 2: VM instance with remote startup script"
  local existing_meta=""
  if gcloud compute instances describe "${VM_NAME}" --zone="${ZONE}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
    existing_meta="$(gcloud compute instances describe "${VM_NAME}" --zone="${ZONE}" --project="${PROJECT_ID}" \
      --format='value(metadata.items)' 2>/dev/null || true)"
    if [[ "${existing_meta}" == *"gs://${BUCKET}/${OBJECT_NAME}"* ]]; then
      log "Resume: ${VM_NAME} exists with the correct startup-script-url - skipping create."
    else
      warn "${VM_NAME} exists but its startup-script-url does not match. Updating metadata and resetting so the script reruns."
      gcloud compute instances add-metadata "${VM_NAME}" --zone="${ZONE}" --project="${PROJECT_ID}" \
        --metadata "startup-script-url=gs://${BUCKET}/${OBJECT_NAME}" || die "add-metadata failed."
      gcloud compute instances reset "${VM_NAME}" --zone="${ZONE}" --project="${PROJECT_ID}" --quiet || die "Instance reset failed."
    fi
  else
    log "Creating ${VM_NAME} in ${ZONE} (e2-small, Debian 12, tag http-server)"
    if [[ "${INSTANCE_ROUTE}" == "gcloud" ]]; then
      gcloud compute instances create "${VM_NAME}" \
        --project="${PROJECT_ID}" --zone="${ZONE}" \
        --machine-type=e2-small \
        --image-family=debian-12 --image-project=debian-cloud \
        --tags=http-server \
        --metadata "startup-script-url=gs://${BUCKET}/${OBJECT_NAME}" \
        --scopes=storage-ro,logging-write,monitoring-write \
        || die "Instance create failed."
    else
      create_instance_rest || die "Instance create (REST) failed."
    fi
  fi
  gcloud compute instances describe "${VM_NAME}" --zone="${ZONE}" --project="${PROJECT_ID}" \
    --format='value(name,status)' | sed 's/^/[GSP301] Read-back instance: /'

  # ---- Task 3: firewall 80/tcp --------------------------------------------
  log "Task 3: firewall rule for 80/tcp"
  if gcloud compute firewall-rules describe "${FW_RULE}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
    log "Resume: firewall rule ${FW_RULE} already exists - skipping create."
  else
    gcloud compute firewall-rules create "${FW_RULE}" \
      --project="${PROJECT_ID}" --network=default \
      --direction=INGRESS --action=ALLOW --rules=tcp:80 \
      --source-ranges=0.0.0.0/0 --target-tags=http-server \
      || die "Firewall rule create failed."
  fi
  gcloud compute firewall-rules describe "${FW_RULE}" --project="${PROJECT_ID}" \
    --format='value(name,allowed[].map().firewall_rule().list(),targetTags.list())' | sed 's/^/[GSP301] Read-back firewall: /'

  # ---- Task 4: test serving ------------------------------------------------
  log "Task 4: waiting for the VM to serve web content"
  wait_for_instance_running || { print_diagnostics; die "Instance not RUNNING. See diagnostics above."; }
  local ext_ip
  ext_ip="$(gcloud compute instances describe "${VM_NAME}" --zone="${ZONE}" --project="${PROJECT_ID}" \
    --format='value(networkInterfaces[0].accessConfigs[0].natIP)')"
  [[ -n "${ext_ip}" ]] || { print_diagnostics; die "No external IP on ${VM_NAME}."; }
  log "External IP: ${ext_ip} - polling http://${ext_ip}/ (Apache install via startup script can take a few minutes)"
  if wait_for_http "http://${ext_ip}/" 600 15; then
    log "SUCCESS: http://${ext_ip}/ returns HTTP 200."
  else
    print_diagnostics
    die "VM is not serving HTTP 200 yet. Check the serial console output above for startup-script errors, then rerun this script (it resumes safely)."
  fi

  echo "=================================================================="
  log "All scriptable tasks done. Click 'Check my progress' for Tasks 1-4."
  log "VM: ${VM_NAME} (${ZONE})  URL: http://${ext_ip}/"
  log "Bucket: gs://${BUCKET}/${OBJECT_NAME}"
  echo "=================================================================="
}

if [[ "${GSP301_LIB_ONLY:-0}" != "1" ]]; then
  main "$@"
fi
