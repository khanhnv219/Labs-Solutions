#!/bin/bash
# GSP303 - Configure Secure RDP using a Windows Bastion Host: Challenge Lab
# Cloud Architecture: Design, Implement, and Manage (course 640), challenge lab 2 of 6.
# Marker: fix3-2026-12-16
# Tasks (skills.google/focuses/1737, Manual Last Updated November 7, 2026):
#   1. Create VPC `securenetwork`, a subnet in the lab region, and an inbound
#      RDP (tcp:3389) firewall rule from the internet to the bastion host,
#      applied with network tags.
#   2. Deploy Windows 2016 (Desktop Experience) `vm-securehost` (NIC1 internal
#      on the new subnet, NIC2 internal on default) and `vm-bastionhost`
#      (NIC1 on the new subnet with ephemeral external NAT, NIC2 internal on
#      default); reset Windows passwords (user app_admin) on both.
#   3. Configure IIS (Web Server role) on vm-securehost. The lab expects a
#      manual RDP-through-bastion install; this script automates the same
#      role install with a Windows startup script and only pauses for the
#      manual RDP route if the automated install cannot be confirmed.
# Resume-safe: rerunning detects finished tasks and skips them.
# fix2 (2026-12-15 audit): prompt EOF dies instead of looping / silently
# finishing; ALREADY_EXISTS = resume on every create; VPC subnet-mode,
# subnet network/range, firewall attributes and both VMs' NIC topology,
# tags, machine type and IIS metadata are verified from describe JSON and
# repaired or hard-failed (was print-only / substring-matched); REST create
# checks HTTP status + error body with a JSON-encoded body and read-back
# gate; instance poll normalizes state and fails fast on TERMINATED and
# describe argument errors; IIS PowerShell now stops on error and only
# prints IIS_INSTALLED_OK after the feature, W3SVC and a local HTTP 200 all
# verify (the old script printed the marker even when Install-WindowsFeature
# failed); IIS poll is 15s with serial diagnostics midway; password-reset
# failures are surfaced in the final summary instead of swallowed.
# Align-on-lab-open: VPC/subnet names + CIDR, firewall rule names/tags,
# machine type, Windows image and user app_admin come from the lab text -
# stop and report if your lab text names different values.

set -uo pipefail

SCRIPT_MARKER="fix3-2026-12-16"
LAB_CODE="GSP303"
VPC="securenetwork"
SUBNET="securenetwork-subnet"
SUBNET_CIDR="10.10.0.0/24"
BASTION="vm-bastionhost"
SECURE="vm-securehost"
BASTION_TAG="bastion-rdp"
SECURE_TAG="secure-rdp"
MACHINE_TYPE="e2-medium"
WIN_USER="app_admin"
IIS_PS='$ErrorActionPreference="Stop"; try { Install-WindowsFeature -Name Web-Server -IncludeManagementTools | Out-Null; if ((Get-WindowsFeature Web-Server).InstallState -ne "Installed") { throw "Web-Server not Installed" }; Set-Service W3SVC -StartupType Automatic; Start-Service W3SVC; if ((Get-Service W3SVC).Status -ne "Running") { throw "W3SVC not Running" }; $r = Invoke-WebRequest -UseBasicParsing -Uri "http://localhost/" -TimeoutSec 30; if ($r.StatusCode -ne 200) { throw "localhost HTTP $($r.StatusCode)" }; Write-Host "IIS_INSTALLED_OK" } catch { Write-Host "IIS_INSTALL_FAILED: $($_.Exception.Message)"; exit 1 }'

log()  { echo "[${LAB_CODE}] $*"; }
warn() { echo "[${LAB_CODE}][WARN] $*" >&2; }
die()  { echo "[${LAB_CODE}][ERROR] $*" >&2; exit 1; }

# ---------------------------------------------------------------- helpers ---
normalize_state() {
  local s="${1:-}"
  s="$(printf '%s' "${s}" | tr -d '[:space:]' | tr '[:lower:]' '[:upper:]')"
  s="${s#JOB_STATE_}"; s="${s#STATE_}"
  printf '%s' "${s}"
}

prompt_required() {
  local __var="$1" __prompt="$2" __val=""
  if ! read -r -p "${__prompt}" __val; then
    die "Input ended (EOF) while waiting for: ${__prompt} Rerun interactively."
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
  local needle="${!#}"
  local cmd=("${@:1:$#-1}")
  # SIGPIPE-safe (sweep 2026-12-16): capture help first; '--help | grep -q' under pipefail false-negatives.
  local help; help="$("${cmd[@]}" --help 2>/dev/null)" || true
  grep -qE -- "${needle}([= ,\\]]|$)" <<<"$help"
}

run_create_or_exists() {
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

# REST helper: globals set in the CURRENT shell; call plainly, never in $(...).
REST_CODE="000"; REST_BODY=""
rest_request() {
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
  [[ "${REST_CODE}" == 2* ]] || return 0
  python3 -c 'import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    sys.exit(1)
sys.exit(0 if isinstance(d,dict) and "error" in d else 1)' <<<"${REST_BODY}"
}

detect_zone() {
  local existing cfg name zerr
  for name in "${BASTION}" "${SECURE}"; do
    existing="$(gcloud compute instances list --project="${PROJECT_ID}" \
      --filter="name=${name}" --format='value(zone)' 2>/dev/null | head -n1)"
    if [[ -n "${existing}" ]]; then
      ZONE="${existing##*/}"
      log "Resume: existing ${name} found in zone ${ZONE}"
      REGION="${ZONE%-*}"
      if ! zerr="$(gcloud compute zones describe "${ZONE}" --project="${PROJECT_ID}" 2>&1 >/dev/null)"; then
        warn "Zone validation stderr: ${zerr}"
        die "Zone '${ZONE}' could not be validated in project ${PROJECT_ID}."
      fi
      log "Zone validated: ${ZONE} (region ${REGION})"
      return 0
    fi
  done
  cfg="$(gcloud config get-value compute/zone 2>/dev/null | tr -d '[:space:]')"
  if [[ -n "${cfg}" && "${cfg}" != "(unset)" ]]; then
    ZONE="${cfg}"
    log "Zone from gcloud config: ${ZONE} (verify it matches your lab text)"
  else
    while true; do
      prompt_required ZONE "Enter the zone stated in your lab text (e.g. us-east4-c): "
      if [[ "${ZONE}" =~ ^[a-z]+-[a-z]+[0-9]+-[a-z]$ ]]; then break; fi
      warn "That does not look like a zone (expected form like us-east4-c). Try again."
    done
  fi
  REGION="${ZONE%-*}"
  if ! zerr="$(gcloud compute zones describe "${ZONE}" --project="${PROJECT_ID}" 2>&1 >/dev/null)"; then
    warn "Zone validation stderr: ${zerr}"
    die "Zone '${ZONE}' could not be validated in project ${PROJECT_ID}. Copy the exact zone from your lab text and rerun."
  fi
  log "Zone validated: ${ZONE} (region ${REGION})"
}

validate_default_network() {
  local out err
  log "Runtime list of networks:"
  if out="$(gcloud compute networks list --project="${PROJECT_ID}" --format='value(name)' 2>&1)"; then
    printf '%s\n' "${out}" | sed 's/^/  network: /'
  else
    warn "Networks list failed: ${out}"
  fi
  if ! err="$(gcloud compute networks describe default --project="${PROJECT_ID}" 2>&1 >/dev/null)"; then
    warn "Default network describe stderr: ${err}"
    die "The pre-provisioned 'default' VPC was not found. This lab expects it; check you are in the lab project."
  fi
  log "Runtime list of subnets in ${REGION}:"
  if out="$(gcloud compute networks subnets list --project="${PROJECT_ID}" --regions="${REGION}" \
      --format='value(name,network,ipCidrRange)' 2>&1)"; then
    printf '%s\n' "${out}" | sed 's/^/  subnet: /'
  else
    warn "Subnets list failed: ${out}"; die "Could not list subnets in ${REGION}."
  fi
  DEFAULT_SUBNET="$(gcloud compute networks subnets list --project="${PROJECT_ID}" --regions="${REGION}" \
    --filter="network~default AND name=default" --format='value(name)' 2>/dev/null | head -n1)"
  if [[ -z "${DEFAULT_SUBNET}" ]]; then
    # Fall back to any subnet whose network URL ends in /default (exact
    # suffix parse, not a substring grep that could match another VPC).
    DEFAULT_SUBNET="$(gcloud compute networks subnets list --project="${PROJECT_ID}" --regions="${REGION}" \
      --format=json 2>/dev/null | python3 -c 'import json,sys
try:
    arr=json.load(sys.stdin)
except Exception:
    arr=[]
for s in arr if isinstance(arr,list) else []:
    if (s.get("network") or "").endswith("/default"):
        print(s.get("name","")); break' || true)"
  fi
  [[ -n "${DEFAULT_SUBNET}" ]] || die "No subnet of the default VPC found in region ${REGION}. The second NIC cannot be attached."
  log "Default VPC subnet for second NICs: ${DEFAULT_SUBNET}"
}

resolve_windows_image() {
  local err img
  if err="$(gcloud compute images describe-from-family windows-2016 \
       --project=windows-cloud --format='value(name)' 2>&1 >/dev/null)"; then
    WIN_IMAGE_ARGS=(--image-family=windows-2016 --image-project=windows-cloud)
    WIN_IMAGE_REST="projects/windows-cloud/global/images/family/windows-2016"
    log "Windows image route: family windows-2016 (windows-cloud), validated at runtime"
    return 0
  fi
  warn "Image family windows-2016 not resolvable (${err}); listing windows-2016 images instead."
  img="$(gcloud compute images list --project=windows-cloud \
    --filter="name~windows-server-2016-dc" --sort-by=~creationTimestamp \
    --format='value(name)' 2>/dev/null | head -n1)"
  [[ -n "${img}" ]] || die "No Windows Server 2016 image found in windows-cloud. Cannot create the lab VMs."
  WIN_IMAGE_ARGS=(--image="${img}" --image-project=windows-cloud)
  WIN_IMAGE_REST="projects/windows-cloud/global/images/${img}"
  log "Windows image route: ${img} (newest windows-server-2016-dc image, runtime-listed)"
}

# Instance JSON fetch. Returns 1 only on a real not-found; other describe
# failures die with the stderr (an auth/zone error must not look like
# "instance absent" and trigger a doomed create).
instance_json() {
  local name="$1" out err
  if out="$(gcloud compute instances describe "${name}" --zone="${ZONE}" --project="${PROJECT_ID}" --format=json 2>/tmp/gsp303-err.$$)"; then
    rm -f /tmp/gsp303-err.$$; printf '%s' "${out}"; return 0
  fi
  err="$(cat /tmp/gsp303-err.$$ 2>/dev/null)"; rm -f /tmp/gsp303-err.$$
  if grep -qiE 'not found|NOT_FOUND|404' <<<"${err}"; then
    return 1
  fi
  warn "Instance ${name} describe failed (not a plain not-found): ${err}"
  die "Cannot determine whether ${name} exists. Fix the error above and rerun."
}

instance_field() {
  local name="$1" field="$2" out
  out="$(gcloud compute instances describe "${name}" --zone="${ZONE}" --project="${PROJECT_ID}" \
    --format="value(${field})" 2>/dev/null || true)"
  printf '%s' "${out}"
}

# VM topology verdict from describe JSON.
# Args: expected tag, nic1_no_address(yes/no), with_iis(yes/no).
# Prints: OK / NO_TAG / WRONG_MACHINE / NIC_COUNT / NIC1_SUBNET / NIC1_EXTERNAL /
#         NIC2_SUBNET / NIC2_EXTERNAL / NO_IIS_SCRIPT / PARSE_FAIL
vm_verdict() {
  local tag="$1" nic1_noaddr="$2" with_iis="$3"
  TAG="${tag}" NIC1_NOADDR="${nic1_noaddr}" WITH_IIS="${with_iis}" \
  SUBNET="${SUBNET}" DEFAULT_SUBNET="${DEFAULT_SUBNET:-}" MACHINE_TYPE="${MACHINE_TYPE}" \
  python3 -c 'import json,os,sys
try:
    d=json.load(sys.stdin)
except Exception:
    print("PARSE_FAIL"); sys.exit(0)
if not isinstance(d,dict) or not d.get("name"):
    print("PARSE_FAIL"); sys.exit(0)
mt=(d.get("machineType") or "").rsplit("/",1)[-1]
if mt and mt!=os.environ["MACHINE_TYPE"]:
    print("WRONG_MACHINE"); sys.exit(0)
tags=((d.get("tags") or {}).get("items") or [])
if os.environ["TAG"] not in tags:
    print("NO_TAG"); sys.exit(0)
nics=d.get("networkInterfaces") or []
if len(nics)!=2:
    print("NIC_COUNT"); sys.exit(0)
def subnet_of(nic):
    return (nic.get("subnetwork") or "").rsplit("/",1)[-1]
def has_ext(nic):
    return bool(nic.get("accessConfigs"))
if subnet_of(nics[0])!=os.environ["SUBNET"]:
    print("NIC1_SUBNET"); sys.exit(0)
want_ext = os.environ["NIC1_NOADDR"]!="yes"
if has_ext(nics[0])!=want_ext:
    print("NIC1_EXTERNAL"); sys.exit(0)
if os.environ["DEFAULT_SUBNET"] and subnet_of(nics[1])!=os.environ["DEFAULT_SUBNET"]:
    print("NIC2_SUBNET"); sys.exit(0)
if has_ext(nics[1]):
    print("NIC2_EXTERNAL"); sys.exit(0)
if os.environ["WITH_IIS"]=="yes":
    items=((d.get("metadata") or {}).get("items") or [])
    val=""
    for it in items:
        if it.get("key")=="windows-startup-script-ps1":
            val=it.get("value","") or ""
    if "Install-WindowsFeature" not in val or "IIS_INSTALLED_OK" not in val:
        print("NO_IIS_SCRIPT"); sys.exit(0)
print("OK")' 2>/dev/null || echo "PARSE_FAIL"
}

wait_for_running() {
  local name="$1" timeout_s="$2" waited=0 status="" raw err fails=0
  while (( waited < timeout_s )); do
    if raw="$(gcloud compute instances describe "${name}" --zone="${ZONE}" \
        --project="${PROJECT_ID}" --format='value(status)' 2>/tmp/gsp303-err.$$)"; then
      status="$(normalize_state "${raw}")"
    else
      err="$(cat /tmp/gsp303-err.$$ 2>/dev/null)"; rm -f /tmp/gsp303-err.$$
      fails=$(( fails + 1 ))
      warn "Instance ${name} describe failed (${fails}): ${err}"
      if grep -qiE 'unrecognized arguments|invalid choice|no such flag' <<<"${err}"; then
        die "Describe hit a CLI argument error - not polling further."
      fi
      (( fails >= 3 )) && die "Instance ${name} describe failed 3 times in a row. See stderr above."
      status=""
    fi
    rm -f /tmp/gsp303-err.$$
    log "Instance ${name} status: ${status:-unknown} (waited ${waited}s/${timeout_s}s)"
    [[ "${status}" == "RUNNING" ]] && return 0
    case "${status}" in
      TERMINATED|STOPPING|SUSPENDED)
        die "Instance ${name} is ${status} - it will not reach RUNNING by polling. Start it or rerun after fixing the cause." ;;
    esac
    sleep 15; waited=$(( waited + 15 ))
  done
  warn "Instance ${name} did not reach RUNNING within ${timeout_s}s. Last status: ${status}"
  return 1
}

# IIS marker classifier (mock-tested): OK / FAILED / PENDING.
iis_marker_state() {
  local out="${1:-}"
  if [[ "${out}" == *"IIS_INSTALLED_OK"* ]]; then echo "OK"; return 0; fi
  if [[ "${out}" == *"IIS_INSTALL_FAILED"* ]]; then echo "FAILED"; return 0; fi
  echo "PENDING"
}

wait_for_iis_marker() {
  local timeout_s=900 waited=0 out="" state err fails=0 diag_done=0
  while (( waited < timeout_s )); do
    if out="$(gcloud compute instances get-serial-port-output "${SECURE}" \
        --zone="${ZONE}" --project="${PROJECT_ID}" 2>/tmp/gsp303-err.$$)"; then
      fails=0
    else
      err="$(cat /tmp/gsp303-err.$$ 2>/dev/null)"; rm -f /tmp/gsp303-err.$$
      fails=$(( fails + 1 ))
      warn "Serial console read failed (${fails}): ${err}"
      (( fails >= 5 )) && { warn "Serial console unreadable 5 times in a row; treating IIS as unconfirmed."; return 1; }
      out=""
    fi
    rm -f /tmp/gsp303-err.$$
    state="$(iis_marker_state "${out}")"
    if [[ "${state}" == "OK" ]]; then
      log "IIS marker IIS_INSTALLED_OK seen in ${SECURE} serial console output (feature + W3SVC + localhost HTTP 200 verified by the startup script)."
      return 0
    fi
    if [[ "${state}" == "FAILED" ]]; then
      warn "Startup script reported IIS_INSTALL_FAILED. Last serial console lines:"
      printf '%s\n' "${out}" | tail -n 30
      return 1
    fi
    log "Waiting for IIS install on ${SECURE} (waited ${waited}s/${timeout_s}s)"
    if (( diag_done == 0 && waited >= 300 )); then
      diag_done=1
      warn "Midway check at ${waited}s: instance status + last serial lines:"
      gcloud compute instances describe "${SECURE}" --zone="${ZONE}" --project="${PROJECT_ID}" \
        --format='value(status)' 2>&1 | sed 's/^/[GSP303] status: /' || true
      printf '%s\n' "${out}" | tail -n 15
    fi
    sleep 15; waited=$(( waited + 15 ))
  done
  warn "IIS marker not seen within ${timeout_s}s. Last serial console lines:"
  printf '%s\n' "${out}" | tail -n 30
  return 1
}

# Firewall verdict. Args: port, target tag, source mode (range:0.0.0.0/0 |
# tag:bastion-rdp | range:10.10.0.0/24). Prints OK / WRONG_PORT /
# WRONG_SOURCE / NO_TARGET_TAG / DISABLED / WRONG_NETWORK / PARSE_FAIL.
firewall_verdict() {
  local port="$1" ttag="$2" smode="$3"
  PORT="${port}" TTAG="${ttag}" SMODE="${smode}" VPC="${VPC}" python3 -c 'import json,os,sys
try:
    d=json.load(sys.stdin)
except Exception:
    print("PARSE_FAIL"); sys.exit(0)
if not isinstance(d,dict) or not d.get("name"):
    print("PARSE_FAIL"); sys.exit(0)
if d.get("disabled") is True:
    print("DISABLED"); sys.exit(0)
net=(d.get("network") or "")
if net and not net.endswith("/"+os.environ["VPC"]):
    print("WRONG_NETWORK"); sys.exit(0)
if (d.get("direction") or "INGRESS")!="INGRESS":
    print("WRONG_PORT"); sys.exit(0)
port=os.environ["PORT"]
ok=False
for a in (d.get("allowed") or []):
    if (a.get("IPProtocol") or "").lower()!="tcp":
        continue
    ports=a.get("ports") or []
    if not ports or port in ports or f"{port}-{port}" in ports:
        ok=True
if not ok:
    print("WRONG_PORT"); sys.exit(0)
smode=os.environ["SMODE"]
kind,_,val=smode.partition(":")
if kind=="range":
    if val not in (d.get("sourceRanges") or []):
        print("WRONG_SOURCE"); sys.exit(0)
else:
    if val not in (d.get("sourceTags") or []):
        print("WRONG_SOURCE"); sys.exit(0)
if os.environ["TTAG"] not in (d.get("targetTags") or []):
    print("NO_TARGET_TAG"); sys.exit(0)
print("OK")' 2>/dev/null || echo "PARSE_FAIL"
}

ensure_firewall() {
  # $1=name $2=port $3=target-tag $4=source-mode, rest = create args
  local name="$1" port="$2" ttag="$3" smode="$4"; shift 4
  local fjson verdict
  if fjson="$(gcloud compute firewall-rules describe "${name}" --project="${PROJECT_ID}" --format=json 2>/dev/null)"; then
    verdict="$(firewall_verdict "${port}" "${ttag}" "${smode}" <<<"${fjson}")"
    log "Existing firewall ${name} verdict: ${verdict}"
    if [[ "${verdict}" != "OK" ]]; then
      if [[ "${verdict}" == "WRONG_NETWORK" ]]; then
        die "Firewall rule ${name} exists on a different network. Delete it in the console and rerun (network cannot be changed by update)."
      fi
      warn "Repairing firewall rule ${name} (verdict: ${verdict}) via update."
      local upd=(gcloud compute firewall-rules update "${name}" --project="${PROJECT_ID}" --rules="tcp:${port}" --target-tags="${ttag}")
      case "${smode}" in
        range:*) upd+=(--source-ranges="${smode#range:}") ;;
        tag:*)   upd+=(--source-tags="${smode#tag:}") ;;
      esac
      if cli_help_has gcloud compute firewall-rules update "--no-disabled"; then upd+=(--no-disabled); fi
      "${upd[@]}" || die "Firewall rule ${name} update failed."
      fjson="$(gcloud compute firewall-rules describe "${name}" --project="${PROJECT_ID}" --format=json 2>/dev/null || true)"
      verdict="$(firewall_verdict "${port}" "${ttag}" "${smode}" <<<"${fjson}")"
      [[ "${verdict}" == "OK" ]] || die "Firewall rule ${name} still fails verification after update (verdict: ${verdict})."
    fi
    log "Read-back: firewall ${name} verified (tcp:${port}, target tag ${ttag}, source ${smode}, enabled)."
    return 0
  fi
  run_create_or_exists "Firewall ${name} create" gcloud compute firewall-rules create "${name}" --project="${PROJECT_ID}" "$@" \
    || die "Firewall rule ${name} create failed."
  fjson="$(gcloud compute firewall-rules describe "${name}" --project="${PROJECT_ID}" --format=json 2>/dev/null || true)"
  verdict="$(firewall_verdict "${port}" "${ttag}" "${smode}" <<<"${fjson}")"
  [[ "${verdict}" == "OK" ]] || die "Created firewall rule ${name} fails verification (verdict: ${verdict})."
  log "Read-back: firewall ${name} verified."
}

create_instance_rest() {
  local name="$1" tag="$2" nic1_noaddr="$3" with_iis="$4" body_file
  log "Route: Compute Engine REST API (instances.insert) for ${name}"
  body_file="$(mktemp)"
  NAME="${name}" TAG="${tag}" NIC1_NOADDR="${nic1_noaddr}" WITH_IIS="${with_iis}" \
  ZONE="${ZONE}" REGION="${REGION}" SUBNET="${SUBNET}" DEFAULT_SUBNET="${DEFAULT_SUBNET}" \
  MACHINE_TYPE="${MACHINE_TYPE}" WIN_IMAGE_REST="${WIN_IMAGE_REST}" IIS_PS="${IIS_PS}" \
  python3 -c 'import json,os,sys
nic1={"subnetwork": f"regions/{os.environ[chr(82)+chr(69)+chr(71)+chr(73)+chr(79)+chr(78)]}/subnetworks/{os.environ[chr(83)+chr(85)+chr(66)+chr(78)+chr(69)+chr(84)]}"}
if os.environ["NIC1_NOADDR"]!="yes":
    nic1["accessConfigs"]=[{"type": "ONE_TO_ONE_NAT", "name": "External NAT"}]
body={
 "name": os.environ["NAME"],
 "machineType": f"zones/{os.environ[chr(90)+chr(79)+chr(78)+chr(69)]}/machineTypes/{os.environ[chr(77)+chr(65)+chr(67)+chr(72)+chr(73)+chr(78)+chr(69)+chr(95)+chr(84)+chr(89)+chr(80)+chr(69)]}",
 "tags": {"items": [os.environ["TAG"]]},
 "disks": [{"boot": True, "autoDelete": True,
   "initializeParams": {"sourceImage": os.environ["WIN_IMAGE_REST"], "diskSizeGb": "100",
     "diskType": f"zones/{os.environ[chr(90)+chr(79)+chr(78)+chr(69)]}/diskTypes/pd-balanced"}}],
 "networkInterfaces": [nic1,
   {"subnetwork": f"regions/{os.environ[chr(82)+chr(69)+chr(71)+chr(73)+chr(79)+chr(78)]}/subnetworks/{os.environ[chr(68)+chr(69)+chr(70)+chr(65)+chr(85)+chr(76)+chr(84)+chr(95)+chr(83)+chr(85)+chr(66)+chr(78)+chr(69)+chr(84)]}"}]}
if os.environ["WITH_IIS"]=="yes":
    body["metadata"]={"items": [{"key": "windows-startup-script-ps1", "value": os.environ["IIS_PS"]}]}
json.dump(body, sys.stdout)' > "${body_file}" || { rm -f "${body_file}"; die "Could not build the REST instance body (python3 JSON encoder failed)."; }
  python3 -m json.tool "${body_file}" >/dev/null || { rm -f "${body_file}"; die "Generated REST body is not valid JSON."; }
  rest_request POST "https://compute.googleapis.com/compute/v1/projects/${PROJECT_ID}/zones/${ZONE}/instances" "${body_file}"
  rm -f "${body_file}"
  if rest_error_present; then
    if [[ "${REST_CODE}" == "409" ]] || grep -qi 'alreadyExists' <<<"${REST_BODY}"; then
      log "REST insert: ${name} already exists (HTTP ${REST_CODE}) - resume."
      return 0
    fi
    warn "REST insert for ${name} failed (HTTP ${REST_CODE}). Response:"
    echo "${REST_BODY}" >&2
    return 1
  fi
  log "REST insert accepted for ${name} (HTTP ${REST_CODE})."
  return 0
}

create_instance_gcloud() {
  local name="$1" tag="$2" nic1_noaddr="$3" with_iis="$4"
  local nic1="subnet=${SUBNET}" args=()
  [[ "${nic1_noaddr}" == "yes" ]] && nic1="subnet=${SUBNET},no-address"
  args=(
    --project="${PROJECT_ID}" --zone="${ZONE}"
    --machine-type="${MACHINE_TYPE}"
    "${WIN_IMAGE_ARGS[@]}"
    --boot-disk-size=100GB --boot-disk-type=pd-balanced
    --network-interface="${nic1}"
    --network-interface="subnet=${DEFAULT_SUBNET},no-address"
    --tags="${tag}"
  )
  if [[ "${with_iis}" == "yes" ]]; then
    args+=(--metadata "windows-startup-script-ps1=${IIS_PS}")
  fi
  run_create_or_exists "Create ${name}" gcloud compute instances create "${name}" "${args[@]}"
}

ensure_instance() {
  local name="$1" tag="$2" nic1_noaddr="$3" with_iis="$4" ijson verdict waited
  if ijson="$(instance_json "${name}")"; then
    verdict="$(vm_verdict "${tag}" "${nic1_noaddr}" "${with_iis}" <<<"${ijson}")"
    log "Existing ${name} verdict: ${verdict}"
    case "${verdict}" in
      OK) log "Resume: ${name} matches machine type, tag, NIC topology and metadata - skipping create." ;;
      NO_TAG)
        warn "${name} is missing tag ${tag}; adding it so the firewall rules apply."
        gcloud compute instances add-tags "${name}" --zone="${ZONE}" --project="${PROJECT_ID}" \
          --tags="${tag}" || die "add-tags failed for ${name}."
        ijson="$(instance_json "${name}")" || die "${name} unreadable after add-tags."
        verdict="$(vm_verdict "${tag}" "${nic1_noaddr}" "${with_iis}" <<<"${ijson}")"
        [[ "${verdict}" == "OK" ]] || die "${name} still fails verification after add-tags (verdict: ${verdict})." ;;
      NIC1_EXTERNAL)
        if [[ "${nic1_noaddr}" == "no" ]]; then
          warn "${name} NIC1 has no external IP; adding an ephemeral access config."
          gcloud compute instances add-access-config "${name}" --zone="${ZONE}" --project="${PROJECT_ID}" \
            --network-interface=nic0 --access-config-name="External NAT" || die "add-access-config failed for ${name}."
          ijson="$(instance_json "${name}")" || die "${name} unreadable after add-access-config."
          verdict="$(vm_verdict "${tag}" "${nic1_noaddr}" "${with_iis}" <<<"${ijson}")"
          [[ "${verdict}" == "OK" ]] || die "${name} still fails verification after add-access-config (verdict: ${verdict})."
        else
          die "${name} NIC1 has an external IP but this host must be internal-only. Remove the access config in the console (or report the lab text) and rerun."
        fi ;;
      NO_IIS_SCRIPT)
        warn "${name} exists without the verified IIS startup script. Adding it and resetting so it runs."
        gcloud compute instances add-metadata "${name}" --zone="${ZONE}" --project="${PROJECT_ID}" \
          --metadata "windows-startup-script-ps1=${IIS_PS}" || die "add-metadata failed for ${name}."
        gcloud compute instances reset "${name}" --zone="${ZONE}" --project="${PROJECT_ID}" --quiet \
          || die "reset failed for ${name}."
        ijson="$(instance_json "${name}")" || die "${name} unreadable after metadata fix."
        verdict="$(vm_verdict "${tag}" "${nic1_noaddr}" "${with_iis}" <<<"${ijson}")"
        [[ "${verdict}" == "OK" ]] || die "${name} still fails verification after metadata fix (verdict: ${verdict})." ;;
      WRONG_MACHINE)
        die "${name} exists with a different machine type than ${MACHINE_TYPE}. Delete it in the console (or report the lab-text machine type) and rerun." ;;
      NIC_COUNT|NIC1_SUBNET|NIC2_SUBNET|NIC2_EXTERNAL)
        die "${name} NIC topology does not match the lab (verdict: ${verdict}). NIC attachments cannot be reshaped safely by this script; delete the VM in the console and rerun." ;;
      *) die "Could not parse the existing ${name} describe output (verdict: ${verdict})." ;;
    esac
    return 0
  fi
  log "Creating ${name} in ${ZONE} (${MACHINE_TYPE}, Windows 2016, 2 NICs)"
  if [[ "${INSTANCE_ROUTE}" == "gcloud" ]]; then
    create_instance_gcloud "${name}" "${tag}" "${nic1_noaddr}" "${with_iis}" || die "Create ${name} failed."
  else
    create_instance_rest "${name}" "${tag}" "${nic1_noaddr}" "${with_iis}" || die "Create ${name} (REST) failed."
  fi
  waited=0; ijson=""
  while (( waited < 180 )); do
    if ijson="$(instance_json "${name}")"; then break; fi
    log "Waiting for ${name} to become readable (waited ${waited}s/180s)"
    sleep 10; waited=$(( waited + 10 ))
  done
  [[ -n "${ijson}" ]] || die "${name} still not readable after create."
  verdict="$(vm_verdict "${tag}" "${nic1_noaddr}" "${with_iis}" <<<"${ijson}")"
  [[ "${verdict}" == "OK" ]] || die "Created ${name} fails verification (verdict: ${verdict})."
  log "Read-back: ${name} verified (machine type, tag, NIC topology, metadata)."
}

reset_password() {
  local name="$1" attempt=1 max=10 out=""
  while (( attempt <= max )); do
    log "Resetting Windows password for ${name} (user ${WIN_USER}, attempt ${attempt}/${max})"
    if out="$(gcloud compute reset-windows-password "${name}" --user "${WIN_USER}" \
        --zone="${ZONE}" --project="${PROJECT_ID}" --quiet 2>&1)"; then
      echo "----- credentials for ${name} (copy these now) -----"
      echo "${out}"
      echo "-----------------------------------------------------"
      return 0
    fi
    warn "reset-windows-password for ${name} not ready yet: $(printf '%s' "${out}" | tail -n 2)"
    sleep 15; attempt=$(( attempt + 1 ))
  done
  warn "Password reset for ${name} failed after ${max} attempts. Use the Compute Engine console (VM instances -> ${name} -> Set Windows password) instead."
  return 1
}

print_manual_iis_steps() {
  local bastion_ip secure_ip
  bastion_ip="$(instance_field "${BASTION}" "networkInterfaces[0].accessConfigs[0].natIP")"
  secure_ip="$(instance_field "${SECURE}" "networkInterfaces[0].networkIP")"
  cat <<EOF
==================================================================
MANUAL IIS INSTALL (fallback - the automated install was not confirmed)
1. In the Google Cloud console go to Compute Engine -> VM instances and
   click RDP next to ${BASTION} (external IP: ${bastion_ip:-see console}).
   Sign in as ${WIN_USER} with the password printed above.
2. Inside the bastion desktop, open Remote Desktop Connection (mstsc.exe)
   and connect to the secure host internal IP: ${secure_ip:-see console}
   (${SECURE}, first NIC on ${VPC}). Sign in as ${WIN_USER}.
3. On ${SECURE}, open Server Manager -> Add roles and features ->
   Role-based or feature-based installation -> select Web Server (IIS) ->
   Install. Wait for the installation to finish.
4. Then click 'Check my progress' for: Configure the IIS web server software.
==================================================================
EOF
}

# ------------------------------------------------------------------- main ---
main() {
  echo "=================================================================="
  log "GSP303 Configure Secure RDP using a Windows Bastion Host"
  log "Script marker: ${SCRIPT_MARKER}"
  log "Align-on-lab-open: VPC ${VPC}, subnet ${SUBNET} ${SUBNET_CIDR}, tags ${BASTION_TAG}/${SECURE_TAG}, ${MACHINE_TYPE}, Windows 2016, user ${WIN_USER} - stop and report if your lab text differs."
  echo "=================================================================="

  command -v gcloud >/dev/null 2>&1 || die "gcloud not found. Run this in Cloud Shell."
  command -v python3 >/dev/null 2>&1 || die "python3 not found (needed for JSON read-backs). Run this in Cloud Shell."
  detect_project

  if cli_help_has gcloud compute instances create "--network-interface" \
     && cli_help_has gcloud compute reset-windows-password "--user"; then
    INSTANCE_ROUTE="gcloud"
  else
    INSTANCE_ROUTE="rest"
    warn "Installed gcloud lacks expected flags; instance creation will use the REST fallback."
  fi
  log "Instance create route: ${INSTANCE_ROUTE}"

  api_check "compute.googleapis.com"
  detect_zone
  validate_default_network
  resolve_windows_image

  # ---- Task 1: VPC, subnet, RDP firewall ----------------------------------
  log "Task 1: VPC network, subnet, RDP firewall"
  local njson auto
  if njson="$(gcloud compute networks describe "${VPC}" --project="${PROJECT_ID}" --format=json 2>/dev/null)"; then
    auto="$(python3 -c 'import json,sys
try:
    d=json.load(sys.stdin); print(str(d.get("autoCreateSubnetworks")).lower())
except Exception:
    print("parse-fail")' <<<"${njson}")"
    log "Existing network ${VPC}: autoCreateSubnetworks=${auto}"
    if [[ "${auto}" == "true" ]]; then
      die "Network ${VPC} exists in AUTO subnet mode; the lab expects custom mode. An auto-mode network can be switched to custom only if it has no auto subnets in use - delete ${VPC} in the console (if empty) and rerun."
    fi
    [[ "${auto}" == "false" ]] || die "Could not parse network ${VPC} describe output."
  else
    run_create_or_exists "Network create" gcloud compute networks create "${VPC}" --project="${PROJECT_ID}" --subnet-mode=custom \
      || die "Network create failed."
    njson="$(gcloud compute networks describe "${VPC}" --project="${PROJECT_ID}" --format=json 2>/dev/null || true)"
    auto="$(python3 -c 'import json,sys
try:
    d=json.load(sys.stdin); print(str(d.get("autoCreateSubnetworks")).lower())
except Exception:
    print("parse-fail")' <<<"${njson}")"
    [[ "${auto}" == "false" ]] || die "Created network ${VPC} is not custom-mode (autoCreateSubnetworks=${auto})."
    log "Read-back: network ${VPC} verified custom-mode."
  fi

  local sjson sverdict
  if sjson="$(gcloud compute networks subnets describe "${SUBNET}" --region="${REGION}" --project="${PROJECT_ID}" --format=json 2>/dev/null)"; then
    sverdict="$(SUBNET_CIDR="${SUBNET_CIDR}" VPC="${VPC}" python3 -c 'import json,os,sys
try:
    d=json.load(sys.stdin)
except Exception:
    print("PARSE_FAIL"); sys.exit(0)
if not isinstance(d,dict) or not d.get("name"):
    print("PARSE_FAIL"); sys.exit(0)
if not (d.get("network") or "").endswith("/"+os.environ["VPC"]):
    print("WRONG_NETWORK"); sys.exit(0)
if (d.get("ipCidrRange") or "")!=os.environ["SUBNET_CIDR"]:
    print("WRONG_RANGE"); sys.exit(0)
print("OK")' <<<"${sjson}")"
    log "Existing subnet ${SUBNET} verdict: ${sverdict}"
    [[ "${sverdict}" == "OK" ]] || die "Subnet ${SUBNET} does not match the lab (verdict: ${sverdict}, expected network ${VPC} range ${SUBNET_CIDR}). Subnet ranges cannot be shrunk safely here; delete the subnet in the console and rerun, or report the lab-text range."
  else
    run_create_or_exists "Subnet create" gcloud compute networks subnets create "${SUBNET}" --project="${PROJECT_ID}" \
      --network="${VPC}" --region="${REGION}" --range="${SUBNET_CIDR}" \
      || die "Subnet create failed."
    sjson="$(gcloud compute networks subnets describe "${SUBNET}" --region="${REGION}" --project="${PROJECT_ID}" --format=json 2>/dev/null || true)"
    sverdict="$(SUBNET_CIDR="${SUBNET_CIDR}" VPC="${VPC}" python3 -c 'import json,os,sys
try:
    d=json.load(sys.stdin)
except Exception:
    print("PARSE_FAIL"); sys.exit(0)
if not isinstance(d,dict) or not d.get("name"):
    print("PARSE_FAIL"); sys.exit(0)
if not (d.get("network") or "").endswith("/"+os.environ["VPC"]):
    print("WRONG_NETWORK"); sys.exit(0)
if (d.get("ipCidrRange") or "")!=os.environ["SUBNET_CIDR"]:
    print("WRONG_RANGE"); sys.exit(0)
print("OK")' <<<"${sjson}")"
    [[ "${sverdict}" == "OK" ]] || die "Created subnet ${SUBNET} fails verification (verdict: ${sverdict})."
    log "Read-back: subnet ${SUBNET} verified (${VPC}, ${SUBNET_CIDR}, ${REGION})."
  fi

  ensure_firewall "rdp-bastion-ingress" 3389 "${BASTION_TAG}" "range:0.0.0.0/0" \
    --network="${VPC}" --direction=INGRESS --action=ALLOW --rules=tcp:3389 \
    --source-ranges=0.0.0.0/0 --target-tags="${BASTION_TAG}"
  ensure_firewall "rdp-internal-to-secure" 3389 "${SECURE_TAG}" "tag:${BASTION_TAG}" \
    --network="${VPC}" --direction=INGRESS --action=ALLOW --rules=tcp:3389 \
    --source-tags="${BASTION_TAG}" --target-tags="${SECURE_TAG}"
  ensure_firewall "http-internal-secure" 80 "${SECURE_TAG}" "range:${SUBNET_CIDR}" \
    --network="${VPC}" --direction=INGRESS --action=ALLOW --rules=tcp:80 \
    --source-ranges="${SUBNET_CIDR}" --target-tags="${SECURE_TAG}"

  # ---- Task 2: Windows instances + passwords ------------------------------
  log "Task 2: Windows instances"
  ensure_instance "${SECURE}"  "${SECURE_TAG}"  "yes" "yes"
  ensure_instance "${BASTION}" "${BASTION_TAG}" "no"  "no"

  wait_for_running "${SECURE}" 600  || { gcloud compute instances describe "${SECURE}" --zone="${ZONE}" --project="${PROJECT_ID}" 2>&1 | head -n 30; die "${SECURE} not RUNNING."; }
  wait_for_running "${BASTION}" 600 || { gcloud compute instances describe "${BASTION}" --zone="${ZONE}" --project="${PROJECT_ID}" 2>&1 | head -n 30; die "${BASTION} not RUNNING."; }

  log "Task 2 (continued): Windows passwords - copy both credential blocks"
  local pw_bastion=1 pw_secure=1
  reset_password "${BASTION}" && pw_bastion=0
  reset_password "${SECURE}"  && pw_secure=0

  # ---- Task 3: IIS on the secure host -------------------------------------
  log "Task 3: IIS (Web Server role) on ${SECURE} via Windows startup script"
  if wait_for_iis_marker; then
    log "IIS install confirmed on ${SECURE}."
  else
    print_manual_iis_steps
    # Pause only here: the manual console/RDP step. EOF dies instead of
    # falling through to a false "Done".
    local _pause=""
    prompt_required _pause "Complete the manual IIS install above, then press Enter to finish: "
  fi

  local bastion_ip secure_ip secure_default_ip
  bastion_ip="$(instance_field "${BASTION}" "networkInterfaces[0].accessConfigs[0].natIP")"
  secure_ip="$(instance_field "${SECURE}" "networkInterfaces[0].networkIP")"
  secure_default_ip="$(instance_field "${SECURE}" "networkInterfaces[1].networkIP")"
  echo "=================================================================="
  log "Done. Click 'Check my progress' for every objective in Tasks 1-3."
  log "Bastion ${BASTION}: external IP ${bastion_ip:-n/a} (RDP from internet)"
  log "Secure host ${SECURE}: ${VPC} IP ${secure_ip:-n/a}, default-network IP ${secure_default_ip:-n/a} (no external IP)"
  log "Windows user on both hosts: ${WIN_USER}"
  if (( pw_bastion != 0 || pw_secure != 0 )); then
    warn "PASSWORD RESET INCOMPLETE: bastion rc=${pw_bastion}, secure rc=${pw_secure}. Set the missing Windows password(s) in the console (VM instances -> Set Windows password) before RDP; the lab checker does not need the password value, but you do for the manual RDP route."
  else
    log "Both Windows passwords were reset and printed above - copy them before closing this shell."
  fi
  echo "=================================================================="
}

if [[ "${GSP303_LIB_ONLY:-0}" != "1" ]]; then
  main "$@"
fi
