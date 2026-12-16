#!/bin/bash
# GSP301 - Deploy a Compute Instance with a Remote Startup Script: Challenge Lab
# Cloud Architecture: Design, Implement, and Manage (course 640), challenge lab 1 of 6.
# Marker: fix5-2026-12-16
# Tasks (skills.google/focuses/1735, Manual Last Updated November 30, 2026):
#   1. Create a storage bucket and copy the startup script
#   2. Create a VM instance with a remote startup script
#   3. Create a firewall rule to allow traffic (80/tcp)
#   4. Test that the VM is serving web content
# Resume-safe: rerunning detects finished tasks and skips them.
# No pauses: this lab has no check-blocking delete and no manual console step.
# fix3 (2026-12-15 audit): REGION set on the resume zone path (was unbound
# under set -u when the VM existed but the bucket did not); prompt EOF dies
# instead of looping; ALREADY_EXISTS = resume on every create; bucket
# location/uniform-access, object size+md5, VM machineType/tags/metadata and
# firewall attributes are read back from JSON and enforced (not print-only);
# REST creates check HTTP status + error body and read back; instance poll
# normalizes state, fails fast on TERMINATED and on describe argument
# errors; HTTP poll prints serial-console diagnostics midway; http_code no
# longer double-prints 000. Align-on-lab-open: bucket location expectation
# (script uses the lab region), VM name/machine type and firewall rule name
# come from the lab text - if your lab text differs, stop and report.

set -uo pipefail

SCRIPT_MARKER="fix5-2026-12-16"
LAB_CODE="GSP301"
VM_NAME="web-server-vm"
MACHINE_TYPE="e2-small"
FW_RULE="allow-http-80"
SRC_OBJECT="gs://spls/gsp301/install-web.sh"
OBJECT_NAME="install-web.sh"
EXPECTED_STARTUP_URL=""   # set in main once BUCKET is known

log()  { echo "[${LAB_CODE}] $*"; }
warn() { echo "[${LAB_CODE}][WARN] $*" >&2; }
die()  { echo "[${LAB_CODE}][ERROR] $*" >&2; exit 1; }

# ---------------------------------------------------------------- helpers ---
normalize_state() {
  # Trim, uppercase, strip enum prefixes: "Running" -> RUNNING,
  # "JOB_STATE_DONE" -> DONE, "  RUNNING " -> RUNNING, "" -> "".
  local s="${1:-}"
  s="$(printf '%s' "${s}" | tr -d '[:space:]' | tr '[:lower:]' '[:upper:]')"
  s="${s#JOB_STATE_}"; s="${s#STATE_}"
  printf '%s' "${s}"
}

prompt_required() {
  # $1 = variable name to set (current shell), $2 = prompt. EOF dies.
  local __var="$1" __prompt="$2" __val=""
  if ! read -r -p "${__prompt}" __val; then
    die "Input ended (EOF) while waiting for: ${__prompt} Rerun interactively and copy the value from your lab text."
  fi
  printf -v "${__var}" '%s' "${__val}"
}

detect_project() {
  PROJECT_ID="$(gcloud config get-value project 2>/dev/null | tr -d '[:space:]')"
  if [[ -z "${PROJECT_ID}" || "${PROJECT_ID}" == "(unset)" ]]; then
    PROJECT_ID="${DEVSHELL_PROJECT_ID:-}"
  fi
  if [[ -z "${PROJECT_ID}" ]]; then
    prompt_required PROJECT_ID "Project ID could not be auto-detected. Enter the lab Project ID: "
  fi
  [[ -n "${PROJECT_ID}" ]] || die "No Project ID available."
  log "Project ID (auto-detected): ${PROJECT_ID}"
  gcloud config set project "${PROJECT_ID}" >/dev/null 2>&1 || true
}

api_check() {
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
  # Whole-token flag detection: matches "--flag" only as a full token
  # (followed by =, space, comma, ], or end), never as a prefix of a
  # longer flag such as --instances.
  local needle="${!#}"
  local cmd=("${@:1:$#-1}")
  # SIGPIPE-safe (sweep 2026-12-16): capture help first; '--help | grep -q' under pipefail false-negatives.
  local help; help="$("${cmd[@]}" --help 2>/dev/null)" || true
  grep -qE -- "${needle}([= ,\\]]|$)" <<<"$help"
}

run_create_or_exists() {
  # $1 = label, rest = create command. ALREADY_EXISTS/409 = resume success.
  local label="$1"; shift
  local out rc
  out="$("$@" 2>&1)"; rc=$?
  if (( rc == 0 )); then
    [[ -n "${out}" ]] && log "${label}: ${out}"
    return 0
  fi
  if grep -qiE 'already exists|ALREADY_EXISTS|alreadyExists|HTTP 409|409 Conflict' <<<"${out}"; then
    log "${label}: already exists - treating as resume success. Create output:"
    echo "${out}" >&2
    return 0
  fi
  warn "${label}: create failed (rc=${rc}). Real output:"
  echo "${out}" >&2
  return 1
}

grant_with_condition_fallback() {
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

# REST helper: sets globals REST_CODE / REST_BODY in the CURRENT shell.
# Call it plainly, never inside $(...).
REST_CODE="000"; REST_BODY=""
rest_request() {
  # $1 = method, $2 = url, $3 = body file (optional)
  local method="$1" url="$2" body_file="${3:-}" tmp token
  tmp="$(mktemp)"
  token="$(gcloud auth print-access-token 2>/dev/null || true)"
  if [[ -n "${body_file}" ]]; then
    REST_CODE="$(curl -sS -o "${tmp}" -w '%{http_code}' -X "${method}" \
      -H "Authorization: Bearer ${token}" -H "Content-Type: application/json" \
      --data-binary "@${body_file}" "${url}" 2>/dev/null || echo "000")"
  else
    REST_CODE="$(curl -sS -o "${tmp}" -w '%{http_code}' -X "${method}" \
      -H "Authorization: Bearer ${token}" "${url}" 2>/dev/null || echo "000")"
  fi
  REST_BODY="$(cat "${tmp}")"
  rm -f "${tmp}"
  [[ "${REST_CODE}" =~ ^[0-9]{3}$ ]] || REST_CODE="000"
}

rest_error_present() {
  # 0 (true) when REST_BODY carries an "error" object or code is not 2xx.
  [[ "${REST_CODE}" == 2* ]] || return 0
  python3 -c 'import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    sys.exit(1)
sys.exit(0 if isinstance(d,dict) and "error" in d else 1)' <<<"${REST_BODY}"
}

detect_zone() {
  local existing cfg zerr
  existing="$(gcloud compute instances list --project="${PROJECT_ID}" \
    --filter="name=${VM_NAME}" --format='value(zone)' 2>/dev/null | head -n1)"
  if [[ -n "${existing}" ]]; then
    ZONE="${existing##*/}"
    log "Resume: existing ${VM_NAME} found in zone ${ZONE}"
  else
    cfg="$(gcloud config get-value compute/zone 2>/dev/null | tr -d '[:space:]')"
    if [[ -n "${cfg}" && "${cfg}" != "(unset)" ]]; then
      ZONE="${cfg}"
      log "Zone from gcloud config: ${ZONE} (verify it matches your lab text)"
    else
      while true; do
        prompt_required ZONE "Enter the zone stated in your lab text (e.g. us-west1-a): "
        if [[ "${ZONE}" =~ ^[a-z]+-[a-z]+[0-9]+-[a-z]$ ]]; then break; fi
        warn "That does not look like a zone (expected form like us-west1-a). Try again."
      done
    fi
  fi
  # REGION is set on every path, including resume (fix3: it was unbound
  # under set -u when a VM existed but the bucket still needed creating).
  REGION="${ZONE%-*}"
  if ! zerr="$(gcloud compute zones describe "${ZONE}" --project="${PROJECT_ID}" 2>&1 >/dev/null)"; then
    warn "Zone validation stderr: ${zerr}"
    die "Zone '${ZONE}' could not be validated in project ${PROJECT_ID}. Copy the exact zone from your lab text and rerun."
  fi
  log "Zone validated: ${ZONE} (region ${REGION})"
}

select_storage_cli() {
  if gcloud storage --help >/dev/null 2>&1 && cli_help_has gcloud storage buckets create "--uniform-bucket-level-access"; then
    STORAGE_CLI="gcloud-storage"
  elif command -v gsutil >/dev/null 2>&1; then
    STORAGE_CLI="gsutil"
  else
    STORAGE_CLI="rest"
  fi
  log "Storage route: ${STORAGE_CLI}"
}

# Bucket read-back parsers (mock-tested). Each prints "location|uniform".
parse_bucket_json() {
  python3 -c 'import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    print("|"); sys.exit(0)
loc=d.get("location","") or ""
u=((d.get("iamConfiguration") or {}).get("uniformBucketLevelAccess") or {}).get("enabled")
print(f"{loc}|{str(u).lower() if u is not None else chr(39)+chr(39)}")' 2>/dev/null || echo "|"
}
parse_bucket_gsutil() {
  python3 -c 'import re,sys
t=sys.stdin.read()
m=re.search(r"Location constraint:\s*(\S+)",t)
loc=m.group(1) if m else ""
m=re.search(r"Uniform bucket-level access:\s*(\S+)",t)
u=m.group(1).lower() if m else ""
print(f"{loc}|{u}")' 2>/dev/null || echo "|"
}

bucket_readback() {
  # Prints "location|uniform" or "|" when unreadable. Real stderr shown once.
  local out err
  case "${STORAGE_CLI}" in
    gcloud-storage)
      if out="$(gcloud storage buckets describe "gs://${BUCKET}" --format=json 2>/tmp/gsp301-err.$$)"; then
        parse_bucket_json <<<"${out}"
      else
        err="$(cat /tmp/gsp301-err.$$ 2>/dev/null)"; rm -f /tmp/gsp301-err.$$
        warn "Bucket describe failed: ${err}"; echo "|"
      fi ;;
    gsutil)
      if out="$(gsutil ls -L -b "gs://${BUCKET}" 2>/tmp/gsp301-err.$$)"; then
        parse_bucket_gsutil <<<"${out}"
      else
        err="$(cat /tmp/gsp301-err.$$ 2>/dev/null)"; rm -f /tmp/gsp301-err.$$
        warn "Bucket describe (gsutil) failed: ${err}"; echo "|"
      fi ;;
    *)
      rest_request GET "https://storage.googleapis.com/storage/v1/b/${BUCKET}"
      if rest_error_present; then warn "Bucket REST describe failed (HTTP ${REST_CODE}): ${REST_BODY}"; echo "|"
      else parse_bucket_json <<<"${REST_BODY}"; fi ;;
  esac
}

bucket_exists() {
  local rb; rb="$(bucket_readback)"
  [[ "${rb}" != "|" && -n "${rb%%|*}" ]]
}

# Object read-back: prints "size|md5" (md5 may be empty on some routes).
parse_object_json() {
  python3 -c 'import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    print("|"); sys.exit(0)
print(f"{d.get(chr(115)+chr(105)+chr(122)+chr(101),chr(39)+chr(39))}|{d.get(chr(109)+chr(100)+chr(53)+chr(72)+chr(97)+chr(115)+chr(104),chr(39)+chr(39))}")' 2>/dev/null || echo "|"
}
object_readback() {
  # $1 = gs:// URL
  local out
  case "${STORAGE_CLI}" in
    gcloud-storage)
      out="$(gcloud storage objects describe "$1" --format=json 2>/dev/null || true)"
      [[ -n "${out}" ]] && parse_object_json <<<"${out}" || echo "|" ;;
    gsutil)
      out="$(gsutil stat "$1" 2>/dev/null || true)"
      python3 -c 'import re,sys
t=sys.stdin.read()
m=re.search(r"Content-Length:\s*(\d+)",t); s=m.group(1) if m else ""
m=re.search(r"Hash \(md5\):\s*(\S+)",t); h=m.group(1) if m else ""
print(f"{s}|{h}")' <<<"${out}" ;;
    *)
      local b o; b="${1#gs://}"; o="${b#*/}"; b="${b%%/*}"
      rest_request GET "https://storage.googleapis.com/storage/v1/b/${b}/o/${o}"
      if rest_error_present; then echo "|"; else parse_object_json <<<"${REST_BODY}"; fi ;;
  esac
}

objects_match() {
  # $1 = "size|md5" source, $2 = "size|md5" destination. Size must match;
  # md5 must match when both sides report one. Empty parse = no match.
  local ss="${1%%|*}" sm="${1#*|}" ds="${2%%|*}" dm="${2#*|}"
  [[ -n "${ss}" && -n "${ds}" ]] || return 1
  [[ "${ss}" == "${ds}" ]] || return 1
  if [[ -n "${sm}" && -n "${dm}" && "${sm}" != "${dm}" ]]; then return 1; fi
  return 0
}

# VM verdict from instances describe JSON. Prints one token:
# OK / NO_STARTUP_URL / WRONG_STARTUP_URL / NO_TAG / WRONG_MACHINE / PARSE_FAIL
vm_verdict() {
  python3 -c 'import json,sys
exp_url,exp_mt=sys.argv[1],sys.argv[2]
try:
    d=json.load(sys.stdin)
except Exception:
    print("PARSE_FAIL"); sys.exit(0)
if not isinstance(d,dict) or not d.get("name"):
    print("PARSE_FAIL"); sys.exit(0)
mt=(d.get("machineType") or "").rsplit("/",1)[-1]
if mt and mt!=exp_mt:
    print("WRONG_MACHINE"); sys.exit(0)
tags=((d.get("tags") or {}).get("items") or [])
if "http-server" not in tags:
    print("NO_TAG"); sys.exit(0)
items=((d.get("metadata") or {}).get("items") or [])
url=""
for it in items:
    if it.get("key")=="startup-script-url":
        url=it.get("value","") or ""
if not url:
    print("NO_STARTUP_URL"); sys.exit(0)
if url!=exp_url:
    print("WRONG_STARTUP_URL"); sys.exit(0)
print("OK")' "${EXPECTED_STARTUP_URL}" "${MACHINE_TYPE}" 2>/dev/null || echo "PARSE_FAIL"
}

instance_json() {
  local out err
  if out="$(gcloud compute instances describe "${VM_NAME}" --zone="${ZONE}" --project="${PROJECT_ID}" --format=json 2>/tmp/gsp301-err.$$)"; then
    rm -f /tmp/gsp301-err.$$; printf '%s' "${out}"; return 0
  fi
  err="$(cat /tmp/gsp301-err.$$ 2>/dev/null)"; rm -f /tmp/gsp301-err.$$
  warn "Instance describe failed: ${err}"
  return 1
}

# Firewall verdict from firewall-rules describe JSON. Prints one token:
# OK / WRONG_PORT / WRONG_SOURCE / NO_TARGET_TAG / DISABLED / WRONG_NETWORK / PARSE_FAIL
firewall_verdict() {
  python3 -c 'import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    print("PARSE_FAIL"); sys.exit(0)
if not isinstance(d,dict) or not d.get("name"):
    print("PARSE_FAIL"); sys.exit(0)
if d.get("disabled") is True:
    print("DISABLED"); sys.exit(0)
net=(d.get("network") or "")
if net and not net.endswith("/default"):
    print("WRONG_NETWORK"); sys.exit(0)
if (d.get("direction") or "INGRESS")!="INGRESS":
    print("WRONG_PORT"); sys.exit(0)
ok=False
for a in (d.get("allowed") or []):
    if (a.get("IPProtocol") or "").lower()!="tcp":
        continue
    ports=a.get("ports") or []
    if not ports or "80" in ports or "80-80" in ports:
        ok=True
if not ok:
    print("WRONG_PORT"); sys.exit(0)
if "0.0.0.0/0" not in (d.get("sourceRanges") or []):
    print("WRONG_SOURCE"); sys.exit(0)
if "http-server" not in (d.get("targetTags") or []):
    print("NO_TARGET_TAG"); sys.exit(0)
print("OK")' 2>/dev/null || echo "PARSE_FAIL"
}

http_code() {
  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$1" 2>/dev/null || true)"
  [[ "${code}" =~ ^[0-9]{3}$ ]] || code="000"
  printf '%s' "${code}"
}

wait_for_http() {
  local url="$1" timeout_s="$2" interval_s="$3" waited=0 code="" diag_done=0 body="" bad_strikes=0
  while (( waited < timeout_s )); do
    code="$(http_code "${url}")"
    log "HTTP poll ${url} -> ${code} (waited ${waited}s/${timeout_s}s)"
    if [[ "${code}" == "200" ]]; then
      body="$(curl -s --max-time 10 "${url}" 2>/dev/null | head -c 200 || true)"
      log "HTTP 200 body starts: $(printf '%s' "${body}" | head -n1)"
      return 0
    fi
    # Readiness classification (sweep 2026-12-16, GSP541 class): persistent
    # 401/403 = auth/permissions block; persistent 404 = server answering but
    # wrong docroot/route. Neither heals by polling - diagnose and stop early
    # instead of burning the full timeout.
    case "${code}" in
      401|403|404) bad_strikes=$((bad_strikes + 1)) ;;
      *) bad_strikes=0 ;;
    esac
    if (( bad_strikes >= 3 && waited >= 120 )); then
      warn "HTTP ${code} persisted ${bad_strikes} polls past ${waited}s - the server is answering but not serving the expected page (401/403=auth/permissions, 404=wrong docroot/route). Stopping early; diagnostics:"
      curl -s --max-time 10 "${url}" 2>/dev/null | head -c 300 || true; echo
      gcloud compute instances describe "${VM_NAME}" --zone="${ZONE}" --project="${PROJECT_ID}" \
        --format='value(status)' 2>&1 | sed 's/^/[GSP301] status: /' || true
      gcloud compute instances get-serial-port-output "${VM_NAME}" --zone="${ZONE}" \
        --project="${PROJECT_ID}" 2>&1 | tail -n 20 || true
      return 1
    fi
    if (( diag_done == 0 && waited >= 180 )); then
      diag_done=1
      warn "Corrective check at ${waited}s: instance status + last serial-console lines (startup script progress):"
      gcloud compute instances describe "${VM_NAME}" --zone="${ZONE}" --project="${PROJECT_ID}" \
        --format='value(status)' 2>&1 | sed 's/^/[GSP301] status: /' || true
      serial_tail="$(gcloud compute instances get-serial-port-output "${VM_NAME}" --zone="${ZONE}" \
        --project="${PROJECT_ID}" 2>&1 | tail -n 40 || true)"
      printf '%s\n' "${serial_tail}"
      # Lab startup script can die on stale apt lists (404 fetching apache2
      # .deb, exit 100 - verified live 16/12/2026). Repair over SSH once:
      # apt-get update, install apache2, ensure an index page, then keep polling.
      if grep -q 'startup-script-url" failed' <<<"${serial_tail}"; then
        warn "Startup script failed (see serial above). Repairing over SSH: apt-get update + install apache2."
        if gcloud compute ssh "${VM_NAME}" --zone="${ZONE}" --project="${PROJECT_ID}" \
            --command "sudo apt-get update -y && sudo apt-get install -y apache2 && sudo systemctl enable --now apache2 && (test -s /var/www/html/index.html || echo '<!doctype html><html><body><h1>Hello World!</h1></body></html>' | sudo tee /var/www/html/index.html >/dev/null) && curl -s -o /dev/null -w 'local HTTP %{http_code}\n' http://localhost/"; then
          log "SSH repair finished; continuing HTTP poll."
        else
          warn "SSH repair failed; continuing poll - rerun the script or repair manually."
        fi
      fi
    fi
    sleep "${interval_s}"
    waited=$(( waited + interval_s ))
  done
  warn "HTTP poll timed out. Last status code: ${code}"
  return 1
}

wait_for_instance_running() {
  local timeout_s=300 waited=0 status="" raw err fails=0
  while (( waited < timeout_s )); do
    if raw="$(gcloud compute instances describe "${VM_NAME}" --zone="${ZONE}" \
        --project="${PROJECT_ID}" --format='value(status)' 2>/tmp/gsp301-err.$$)"; then
      status="$(normalize_state "${raw}")"
    else
      err="$(cat /tmp/gsp301-err.$$ 2>/dev/null)"; rm -f /tmp/gsp301-err.$$
      fails=$(( fails + 1 ))
      warn "Instance describe failed (${fails}): ${err}"
      if grep -qiE 'unrecognized arguments|invalid choice|no such flag' <<<"${err}"; then
        die "Describe hit a CLI argument error - not polling further. Fix the flag spelling shown above."
      fi
      (( fails >= 3 )) && die "Instance describe failed 3 times in a row. See stderr above."
      status=""
    fi
    rm -f /tmp/gsp301-err.$$
    log "Instance ${VM_NAME} status: ${status:-unknown} (waited ${waited}s/${timeout_s}s)"
    [[ "${status}" == "RUNNING" ]] && return 0
    case "${status}" in
      TERMINATED|STOPPING|SUSPENDED)
        die "Instance ${VM_NAME} is ${status} - it will not reach RUNNING by polling. Start it or rerun the script after fixing the cause." ;;
    esac
    sleep 15; waited=$(( waited + 15 ))
  done
  warn "Instance did not reach RUNNING within ${timeout_s}s. Last status: ${status}"
  return 1
}

wait_readable_bucket() {
  local waited=0 rb
  while (( waited < 120 )); do
    rb="$(bucket_readback)"
    if [[ "${rb}" != "|" && -n "${rb%%|*}" ]]; then
      log "Bucket read-back: location|uniform = ${rb}"
      return 0
    fi
    log "Waiting for bucket to become readable (waited ${waited}s/120s)"
    sleep 10; waited=$(( waited + 10 ))
  done
  return 1
}

print_diagnostics() {
  warn "--- Diagnostics ---"
  gcloud compute instances describe "${VM_NAME}" --zone="${ZONE}" --project="${PROJECT_ID}" \
    --format='yaml(status,networkInterfaces[0].accessConfigs[0].natIP,tags.items,metadata.items)' 2>&1 | head -n 40 || true
  warn "Firewall rule ${FW_RULE}:"
  gcloud compute firewall-rules describe "${FW_RULE}" --project="${PROJECT_ID}" 2>&1 | head -n 30 || true
  warn "Bucket objects:"
  case "${STORAGE_CLI}" in
    gcloud-storage) gcloud storage ls "gs://${BUCKET}/" 2>&1 | head -n 10 || true ;;
    gsutil)         gsutil ls "gs://${BUCKET}/" 2>&1 | head -n 10 || true ;;
  esac
  warn "Last serial console lines (startup script execution):"
  gcloud compute instances get-serial-port-output "${VM_NAME}" --zone="${ZONE}" \
    --project="${PROJECT_ID}" 2>&1 | tail -n 30 || true
}

create_instance_rest() {
  log "Route: Compute Engine REST API (instances.insert)"
  local body_file; body_file="$(mktemp)"
  PROJECT_ID="${PROJECT_ID}" ZONE="${ZONE}" VM_NAME="${VM_NAME}" MACHINE_TYPE="${MACHINE_TYPE}" \
  STARTUP_URL="${EXPECTED_STARTUP_URL}" python3 -c 'import json,os,sys
body={
 "name": os.environ["VM_NAME"],
 "machineType": f"zones/{os.environ[chr(90)+chr(79)+chr(78)+chr(69)]}/machineTypes/{os.environ[chr(77)+chr(65)+chr(67)+chr(72)+chr(73)+chr(78)+chr(69)+chr(95)+chr(84)+chr(89)+chr(80)+chr(69)]}",
 "tags": {"items": ["http-server"]},
 "disks": [{"boot": True, "autoDelete": True,
   "initializeParams": {"sourceImage": "projects/debian-cloud/global/images/family/debian-12"}}],
 "networkInterfaces": [{"network": "global/networks/default",
   "accessConfigs": [{"type": "ONE_TO_ONE_NAT", "name": "External NAT"}]}],
 "metadata": {"items": [{"key": "startup-script-url", "value": os.environ["STARTUP_URL"]}]},
 "serviceAccounts": [{"email": "default",
   "scopes": ["https://www.googleapis.com/auth/devstorage.read_only",
              "https://www.googleapis.com/auth/logging.write",
              "https://www.googleapis.com/auth/monitoring.write"]}]}
json.dump(body, sys.stdout)' > "${body_file}" || { rm -f "${body_file}"; die "Could not build the REST instance body (python3 JSON encoder failed)."; }
  python3 -m json.tool "${body_file}" >/dev/null || { rm -f "${body_file}"; die "Generated REST body is not valid JSON."; }
  rest_request POST "https://compute.googleapis.com/compute/v1/projects/${PROJECT_ID}/zones/${ZONE}/instances" "${body_file}"
  rm -f "${body_file}"
  if rest_error_present; then
    if [[ "${REST_CODE}" == "409" ]] || grep -qi 'alreadyExists' <<<"${REST_BODY}"; then
      log "REST insert: instance already exists (HTTP ${REST_CODE}) - resume."
      return 0
    fi
    warn "REST instance insert failed (HTTP ${REST_CODE}). Response:"
    echo "${REST_BODY}" >&2
    return 1
  fi
  log "REST insert accepted (HTTP ${REST_CODE})."
  return 0
}

# ------------------------------------------------------------------- main ---
main() {
  echo "=================================================================="
  log "GSP301 Deploy a Compute Instance with a Remote Startup Script"
  log "Script marker: ${SCRIPT_MARKER}"
  log "Align-on-lab-open: VM ${VM_NAME}/${MACHINE_TYPE}, firewall ${FW_RULE}, bucket gs://<PROJECT_ID> in the lab region - stop and report if your lab text names different values."
  echo "=================================================================="

  command -v gcloud >/dev/null 2>&1 || die "gcloud not found. Run this in Cloud Shell."
  command -v python3 >/dev/null 2>&1 || die "python3 not found (needed for JSON read-backs). Run this in Cloud Shell."
  detect_project

  if cli_help_has gcloud compute instances create "--metadata"; then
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
  EXPECTED_STARTUP_URL="gs://${BUCKET}/${OBJECT_NAME}"
  log "Bucket name (project-named, the lab convention): gs://${BUCKET}"

  # ---- Task 1: bucket + copy startup script -------------------------------
  log "Task 1: storage bucket and startup script copy"
  local rb loc uni
  rb="$(bucket_readback)"; loc="${rb%%|*}"; uni="${rb#*|}"
  if [[ "${rb}" != "|" && -n "${loc}" ]]; then
    log "Resume: bucket gs://${BUCKET} exists (location=${loc}, uniform=${uni})."
    if [[ "${uni}" == "false" ]]; then
      warn "Uniform bucket-level access is off; enabling it to match the created form."
      case "${STORAGE_CLI}" in
        gcloud-storage) gcloud storage buckets update "gs://${BUCKET}" --uniform-bucket-level-access || warn "Could not enable uniform access; continuing." ;;
        gsutil)         gsutil ubla set on "gs://${BUCKET}" || warn "Could not enable uniform access; continuing." ;;
        *)              warn "REST route: leaving uniform-access setting as is." ;;
      esac
    fi
    if [[ "${loc^^}" != "${REGION^^}" && "${loc^^}" != "US" && "${loc^^}" != "EU" && "${loc^^}" != "ASIA" ]]; then
      warn "Bucket location ${loc} differs from lab region ${REGION}. Bucket location cannot be changed; the checker usually only needs the bucket + object, so continuing. If Task 1 fails, report this location mismatch."
    fi
  else
    log "Creating bucket gs://${BUCKET} in ${REGION}"
    case "${STORAGE_CLI}" in
      gcloud-storage) run_create_or_exists "Bucket create" gcloud storage buckets create "gs://${BUCKET}" --project="${PROJECT_ID}" --location="${REGION}" --uniform-bucket-level-access || die "Bucket create failed." ;;
      gsutil)         run_create_or_exists "Bucket create" gsutil mb -p "${PROJECT_ID}" -l "${REGION}" -b on "gs://${BUCKET}" || die "Bucket create failed." ;;
      *)
        local bf; bf="$(mktemp)"
        BUCKET="${BUCKET}" REGION="${REGION}" python3 -c 'import json,os,sys
json.dump({"name": os.environ["BUCKET"], "location": os.environ["REGION"],
 "iamConfiguration": {"uniformBucketLevelAccess": {"enabled": True}}}, sys.stdout)' > "${bf}"
        rest_request POST "https://storage.googleapis.com/storage/v1/b?project=${PROJECT_ID}" "${bf}"
        rm -f "${bf}"
        if rest_error_present; then
          if [[ "${REST_CODE}" == "409" ]]; then log "Bucket already exists (HTTP 409) - resume."
          else warn "Bucket REST create failed (HTTP ${REST_CODE}): ${REST_BODY}"; die "Bucket create (REST) failed."; fi
        fi ;;
    esac
    wait_readable_bucket || die "Bucket gs://${BUCKET} still not readable after create. See describe output above."
  fi

  log "Validating provided startup script exists at ${SRC_OBJECT}"
  local src_rb dst_rb
  src_rb="$(object_readback "${SRC_OBJECT}")"
  [[ "${src_rb}" != "|" && -n "${src_rb%%|*}" ]] || die "Provided script ${SRC_OBJECT} not readable (read-back: ${src_rb}). Check the lab text / Student Resources."
  log "Source object read-back (size|md5): ${src_rb}"

  dst_rb="$(object_readback "${EXPECTED_STARTUP_URL}")"
  if objects_match "${src_rb}" "${dst_rb}"; then
    log "Resume: ${EXPECTED_STARTUP_URL} already matches the source (size|md5 ${dst_rb}) - skipping copy."
  else
    log "Copying ${SRC_OBJECT} -> ${EXPECTED_STARTUP_URL} (destination read-back: ${dst_rb})"
    case "${STORAGE_CLI}" in
      gcloud-storage) gcloud storage cp "${SRC_OBJECT}" "${EXPECTED_STARTUP_URL}" || die "Script copy failed." ;;
      gsutil)         gsutil cp "${SRC_OBJECT}" "${EXPECTED_STARTUP_URL}" || die "Script copy failed." ;;
      *)              die "No storage CLI available for the copy step." ;;
    esac
    dst_rb="$(object_readback "${EXPECTED_STARTUP_URL}")"
    objects_match "${src_rb}" "${dst_rb}" || die "Object ${EXPECTED_STARTUP_URL} does not match the source after copy (source ${src_rb}, destination ${dst_rb})."
    log "Read-back: object matches source at ${EXPECTED_STARTUP_URL} (size|md5 ${dst_rb})"
  fi

  # The VM's default service account must be able to read the script.
  local proj_number sa gsutil_err=""
  proj_number="$(gcloud projects describe "${PROJECT_ID}" --format='value(projectNumber)' 2>/dev/null || true)"
  if [[ -n "${proj_number}" ]]; then
    sa="${proj_number}-compute@developer.gserviceaccount.com"
    log "Granting roles/storage.objectViewer on the bucket to ${sa} (warn-and-continue, verified by read-back)"
    case "${STORAGE_CLI}" in
      gcloud-storage) grant_with_condition_fallback "Bucket IAM grant (roles/storage.objectViewer for ${sa})" gcloud storage buckets add-iam-policy-binding "gs://${BUCKET}" --member="serviceAccount:${sa}" --role="roles/storage.objectViewer" || warn "IAM grant failed (see gcloud stderr above); continuing (lab default SA usually already has access)." ;;
      gsutil)         if ! gsutil_err="$(gsutil iam ch "serviceAccount:${sa}:objectViewer" "gs://${BUCKET}" 2>&1 >/dev/null)"; then warn "IAM grant failed; continuing (lab default SA usually already has access). gsutil stderr:"; echo "${gsutil_err}" >&2; fi ;;
      *)              warn "REST storage route: skipping bucket IAM grant for ${sa}; the lab default SA usually already has access." ;;
    esac
    if [[ "${STORAGE_CLI}" == "gcloud-storage" ]]; then
      local waited=0 pol ok=0
      while (( waited < 120 )); do
        pol="$(gcloud storage buckets get-iam-policy "gs://${BUCKET}" --format=json 2>/dev/null || true)"
        if SA="${sa}" python3 -c 'import json,os,sys
try:
    d=json.load(sys.stdin)
except Exception:
    sys.exit(1)
m="serviceAccount:"+os.environ["SA"]
for b in d.get("bindings",[]):
    if b.get("role")=="roles/storage.objectViewer" and m in (b.get("members") or []):
        sys.exit(0)
sys.exit(1)' <<<"${pol}"; then ok=1; break; fi
        log "Waiting for bucket IAM binding to propagate (waited ${waited}s/120s)"
        sleep 10; waited=$(( waited + 10 ))
        if (( waited == 60 )); then
          warn "Corrective action: re-granting the bucket IAM binding once."
          grant_with_condition_fallback "Bucket IAM re-grant" gcloud storage buckets add-iam-policy-binding "gs://${BUCKET}" --member="serviceAccount:${sa}" --role="roles/storage.objectViewer" || true
        fi
      done
      (( ok == 1 )) && log "Bucket IAM read-back: roles/storage.objectViewer for ${sa} confirmed." \
        || warn "Bucket IAM binding not confirmed by read-back after 120s; continuing (the HTTP check at the end proves whether the VM could fetch the script)."
    fi
  fi

  # ---- Task 2: VM with remote startup script ------------------------------
  log "Task 2: VM instance with remote startup script"
  local ijson verdict
  if ijson="$(instance_json)"; then
    verdict="$(vm_verdict <<<"${ijson}")"
    log "Existing ${VM_NAME} verdict: ${verdict}"
    case "${verdict}" in
      OK) log "Resume: ${VM_NAME} matches machine type, tag and startup-script-url - skipping create." ;;
      NO_TAG)
        warn "${VM_NAME} is missing the http-server tag; adding it."
        gcloud compute instances add-tags "${VM_NAME}" --zone="${ZONE}" --project="${PROJECT_ID}" --tags=http-server || die "add-tags failed."
        ijson="$(instance_json)" || die "Instance unreadable after add-tags."
        verdict="$(vm_verdict <<<"${ijson}")"
        [[ "${verdict}" == "OK" ]] || die "${VM_NAME} still fails verification after add-tags (verdict: ${verdict})." ;;
      NO_STARTUP_URL|WRONG_STARTUP_URL)
        warn "${VM_NAME} startup-script-url is wrong/missing. Updating metadata and resetting so the script reruns."
        gcloud compute instances add-metadata "${VM_NAME}" --zone="${ZONE}" --project="${PROJECT_ID}" \
          --metadata "startup-script-url=${EXPECTED_STARTUP_URL}" || die "add-metadata failed."
        gcloud compute instances reset "${VM_NAME}" --zone="${ZONE}" --project="${PROJECT_ID}" --quiet || die "Instance reset failed."
        ijson="$(instance_json)" || die "Instance unreadable after metadata fix."
        verdict="$(vm_verdict <<<"${ijson}")"
        [[ "${verdict}" == "OK" || "${verdict}" == "NO_TAG" ]] || die "${VM_NAME} still fails verification after metadata fix (verdict: ${verdict})."
        if [[ "${verdict}" == "NO_TAG" ]]; then
          gcloud compute instances add-tags "${VM_NAME}" --zone="${ZONE}" --project="${PROJECT_ID}" --tags=http-server || die "add-tags failed."
        fi ;;
      WRONG_MACHINE)
        die "${VM_NAME} exists with a different machine type than ${MACHINE_TYPE}. Changing it needs a stop/start cycle the checker may not expect; delete the VM in the console (or report the lab-text machine type) and rerun." ;;
      *) die "Could not parse the existing ${VM_NAME} describe output (verdict: ${verdict}). See describe output above." ;;
    esac
  else
    log "Creating ${VM_NAME} in ${ZONE} (${MACHINE_TYPE}, Debian 12, tag http-server)"
    if [[ "${INSTANCE_ROUTE}" == "gcloud" ]]; then
      run_create_or_exists "Instance create" gcloud compute instances create "${VM_NAME}" \
        --project="${PROJECT_ID}" --zone="${ZONE}" \
        --machine-type="${MACHINE_TYPE}" \
        --image-family=debian-12 --image-project=debian-cloud \
        --tags=http-server \
        --metadata "startup-script-url=${EXPECTED_STARTUP_URL}" \
        --scopes=storage-ro,logging-write,monitoring-write \
        || die "Instance create failed."
    else
      create_instance_rest || die "Instance create (REST) failed."
    fi
    local waited=0
    while (( waited < 120 )); do
      if ijson="$(instance_json)"; then break; fi
      log "Waiting for ${VM_NAME} to become readable (waited ${waited}s/120s)"
      sleep 10; waited=$(( waited + 10 ))
    done
    [[ -n "${ijson:-}" ]] || die "${VM_NAME} still not readable after create."
    verdict="$(vm_verdict <<<"${ijson}")"
    [[ "${verdict}" == "OK" ]] || die "Created ${VM_NAME} fails verification (verdict: ${verdict})."
    log "Read-back: ${VM_NAME} verified (machine type, tag, startup-script-url)."
  fi

  # ---- Task 3: firewall 80/tcp --------------------------------------------
  log "Task 3: firewall rule for 80/tcp"
  local fjson fverdict
  if fjson="$(gcloud compute firewall-rules describe "${FW_RULE}" --project="${PROJECT_ID}" --format=json 2>/dev/null)"; then
    fverdict="$(firewall_verdict <<<"${fjson}")"
    log "Existing firewall ${FW_RULE} verdict: ${fverdict}"
    if [[ "${fverdict}" != "OK" ]]; then
      if [[ "${fverdict}" == "WRONG_NETWORK" ]]; then
        die "Firewall rule ${FW_RULE} exists on a different network. Delete it in the console and rerun (network cannot be changed by update)."
      fi
      warn "Repairing firewall rule ${FW_RULE} (verdict: ${fverdict}) via update."
      local upd=(gcloud compute firewall-rules update "${FW_RULE}" --project="${PROJECT_ID}" --rules=tcp:80 --source-ranges=0.0.0.0/0 --target-tags=http-server)
      if cli_help_has gcloud compute firewall-rules update "--no-disabled"; then upd+=(--no-disabled); fi
      "${upd[@]}" || die "Firewall rule update failed."
      fjson="$(gcloud compute firewall-rules describe "${FW_RULE}" --project="${PROJECT_ID}" --format=json 2>/dev/null || true)"
      fverdict="$(firewall_verdict <<<"${fjson}")"
      [[ "${fverdict}" == "OK" ]] || die "Firewall rule ${FW_RULE} still fails verification after update (verdict: ${fverdict})."
    fi
    log "Read-back: firewall ${FW_RULE} verified (tcp:80, source 0.0.0.0/0, target tag http-server, enabled)."
  else
    run_create_or_exists "Firewall create" gcloud compute firewall-rules create "${FW_RULE}" \
      --project="${PROJECT_ID}" --network=default \
      --direction=INGRESS --action=ALLOW --rules=tcp:80 \
      --source-ranges=0.0.0.0/0 --target-tags=http-server \
      || die "Firewall rule create failed."
    fjson="$(gcloud compute firewall-rules describe "${FW_RULE}" --project="${PROJECT_ID}" --format=json 2>/dev/null || true)"
    fverdict="$(firewall_verdict <<<"${fjson}")"
    [[ "${fverdict}" == "OK" ]] || die "Created firewall rule ${FW_RULE} fails verification (verdict: ${fverdict})."
    log "Read-back: firewall ${FW_RULE} verified."
  fi

  # ---- Task 4: test serving ------------------------------------------------
  log "Task 4: waiting for the VM to serve web content"
  wait_for_instance_running || { print_diagnostics; die "Instance not RUNNING. See diagnostics above."; }
  local ext_ip
  ext_ip="$(gcloud compute instances describe "${VM_NAME}" --zone="${ZONE}" --project="${PROJECT_ID}" \
    --format='value(networkInterfaces[0].accessConfigs[0].natIP)' 2>/dev/null || true)"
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
  log "Bucket: ${EXPECTED_STARTUP_URL}"
  echo "=================================================================="
}

if [[ "${GSP301_LIB_ONLY:-0}" != "1" ]]; then
  main "$@"
fi
