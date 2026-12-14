#!/bin/bash
# GSP303 - Configure Secure RDP using a Windows Bastion Host: Challenge Lab
# Cloud Architecture: Design, Implement, and Manage (course 640), challenge lab 2 of 6.
# Marker: fix1-2026-12-14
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

set -uo pipefail

SCRIPT_MARKER="fix1-2026-12-14"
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
  "${cmd[@]}" --help 2>/dev/null | grep -qi -- "${needle}"
}

detect_zone() {
  # Region/zone are randomised per lab instance (stated in the lab text).
  # Prefer an existing lab VM's zone, then gcloud config, then prompt.
  local existing cfg name
  for name in "${BASTION}" "${SECURE}"; do
    existing="$(gcloud compute instances list --project="${PROJECT_ID}" \
      --filter="name=${name}" --format='value(zone)' 2>/dev/null | head -n1)"
    if [[ -n "${existing}" ]]; then
      ZONE="${existing##*/}"
      log "Resume: existing ${name} found in zone ${ZONE}"
      REGION="${ZONE%-*}"
      return 0
    fi
  done
  cfg="$(gcloud config get-value compute/zone 2>/dev/null | tr -d '[:space:]')"
  if [[ -n "${cfg}" && "${cfg}" != "(unset)" ]]; then
    ZONE="${cfg}"
    log "Zone from gcloud config: ${ZONE} (verify it matches your lab text)"
  else
    while true; do
      read -r -p "Enter the zone stated in your lab text (e.g. us-east4-c): " ZONE
      if [[ "${ZONE}" =~ ^[a-z]+-[a-z]+[0-9]+-[a-z]$ ]]; then break; fi
      warn "That does not look like a zone (expected form like us-east4-c). Try again."
    done
  fi
  if ! gcloud compute zones describe "${ZONE}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
    die "Zone '${ZONE}' could not be validated in project ${PROJECT_ID}. Copy the exact zone from your lab text and rerun."
  fi
  REGION="${ZONE%-*}"
  log "Zone validated: ${ZONE} (region ${REGION})"
}

validate_default_network() {
  # Both VMs need a second NIC on the default VPC. Runtime-list before use.
  log "Runtime list of networks:"
  gcloud compute networks list --project="${PROJECT_ID}" --format='value(name)' 2>/dev/null | sed 's/^/  network: /'
  if ! gcloud compute networks describe default --project="${PROJECT_ID}" >/dev/null 2>&1; then
    die "The pre-provisioned 'default' VPC was not found. This lab expects it; check you are in the lab project."
  fi
  log "Runtime list of subnets in ${REGION}:"
  gcloud compute networks subnets list --project="${PROJECT_ID}" --regions="${REGION}" \
    --format='value(name,network,ipCidrRange)' 2>/dev/null | sed 's/^/  subnet: /'
  DEFAULT_SUBNET="$(gcloud compute networks subnets list --project="${PROJECT_ID}" --regions="${REGION}" \
    --filter="network~default AND name=default" --format='value(name)' 2>/dev/null | head -n1)"
  if [[ -z "${DEFAULT_SUBNET}" ]]; then
    DEFAULT_SUBNET="$(gcloud compute networks subnets list --project="${PROJECT_ID}" --regions="${REGION}" \
      --filter="network~default" --format='value(name)' 2>/dev/null | head -n1)"
  fi
  [[ -n "${DEFAULT_SUBNET}" ]] || die "No subnet of the default VPC found in region ${REGION}. The second NIC cannot be attached."
  log "Default VPC subnet for second NICs: ${DEFAULT_SUBNET}"
}

resolve_windows_image() {
  # Windows Server 2016, Desktop Experience. Runtime-validate the family;
  # if the family is gone, list images and pick the newest 2016 DC image.
  if gcloud compute images describe-from-family windows-2016 \
       --project=windows-cloud --format='value(name)' >/dev/null 2>&1; then
    WIN_IMAGE_ARGS=(--image-family=windows-2016 --image-project=windows-cloud)
    WIN_IMAGE_REST="projects/windows-cloud/global/images/family/windows-2016"
    log "Windows image route: family windows-2016 (windows-cloud), validated at runtime"
    return 0
  fi
  warn "Image family windows-2016 not resolvable; listing windows-2016 images instead."
  local img
  img="$(gcloud compute images list --project=windows-cloud \
    --filter="name~windows-server-2016-dc" --sort-by=~creationTimestamp \
    --format='value(name)' 2>/dev/null | head -n1)"
  [[ -n "${img}" ]] || die "No Windows Server 2016 image found in windows-cloud. Cannot create the lab VMs."
  WIN_IMAGE_ARGS=(--image="${img}" --image-project=windows-cloud)
  WIN_IMAGE_REST="projects/windows-cloud/global/images/${img}"
  log "Windows image route: ${img} (newest windows-server-2016-dc image, runtime-listed)"
}

instance_exists() {
  gcloud compute instances describe "$1" --zone="${ZONE}" --project="${PROJECT_ID}" >/dev/null 2>&1
}

instance_field() {
  gcloud compute instances describe "$1" --zone="${ZONE}" --project="${PROJECT_ID}" \
    --format="value($2)" 2>/dev/null || true
}

wait_for_running() {
  # $1=instance $2=timeout_seconds
  local name="$1" timeout_s="$2" waited=0 status=""
  while (( waited < timeout_s )); do
    status="$(instance_field "${name}" "status")"
    log "Instance ${name} status: ${status:-unknown} (waited ${waited}s/${timeout_s}s)"
    [[ "${status}" == "RUNNING" ]] && return 0
    sleep 20; waited=$(( waited + 20 ))
  done
  warn "Instance ${name} did not reach RUNNING within ${timeout_s}s. Last status: ${status}"
  return 1
}

# Poll the secure host's serial console for the IIS install marker that the
# Windows startup script prints. Bounded; prints diagnostics on timeout.
wait_for_iis_marker() {
  local timeout_s=900 waited=0 out=""
  while (( waited < timeout_s )); do
    out="$(gcloud compute instances get-serial-port-output "${SECURE}" \
      --zone="${ZONE}" --project="${PROJECT_ID}" 2>/dev/null || true)"
    if [[ "${out}" == *"IIS_INSTALLED_OK"* ]]; then
      log "IIS marker IIS_INSTALLED_OK seen in ${SECURE} serial console output."
      return 0
    fi
    log "Waiting for IIS install on ${SECURE} (waited ${waited}s/${timeout_s}s)"
    sleep 30; waited=$(( waited + 30 ))
  done
  warn "IIS marker not seen within ${timeout_s}s. Last serial console lines:"
  echo "${out}" | tail -n 30
  return 1
}

ensure_firewall() {
  # $1=name, rest = create args
  local name="$1"; shift
  if gcloud compute firewall-rules describe "${name}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
    log "Resume: firewall rule ${name} already exists - skipping create."
  else
    gcloud compute firewall-rules create "${name}" --project="${PROJECT_ID}" "$@" \
      || die "Firewall rule ${name} create failed."
  fi
  gcloud compute firewall-rules describe "${name}" --project="${PROJECT_ID}" \
    --format='value(name,allowed[].map().firewall_rule().list(),targetTags.list())' | sed 's/^/[GSP303] Read-back firewall: /'
}

# REST fallback for instance creation if the installed gcloud lacks
# --network-interface support.
create_instance_rest() {
  # $1=name $2=tag $3=nic1_no_address(yes/no) $4=with_iis_script(yes/no)
  local name="$1" tag="$2" nic1_noaddr="$3" with_iis="$4" token nic1_access metadata=""
  log "Route: Compute Engine REST API (instances.insert) for ${name}"
  if [[ "${nic1_noaddr}" == "yes" ]]; then nic1_access=""; else nic1_access=', "accessConfigs": [{"type": "ONE_TO_ONE_NAT", "name": "External NAT"}]'; fi
  if [[ "${with_iis}" == "yes" ]]; then
    metadata=', "metadata": {"items": [{"key": "windows-startup-script-ps1", "value": "Install-WindowsFeature -Name Web-Server -IncludeManagementTools; Set-Service W3SVC -StartupType Automatic; Start-Service W3SVC; Write-Host IIS_INSTALLED_OK"}]}'
  fi
  token="$(gcloud auth print-access-token)"
  curl -sf -X POST \
    -H "Authorization: Bearer ${token}" -H "Content-Type: application/json" \
    "https://compute.googleapis.com/compute/v1/projects/${PROJECT_ID}/zones/${ZONE}/instances" \
    -d "{
      \"name\": \"${name}\",
      \"machineType\": \"zones/${ZONE}/machineTypes/${MACHINE_TYPE}\",
      \"tags\": {\"items\": [\"${tag}\"]},
      \"disks\": [{\"boot\": true, \"autoDelete\": true,
        \"initializeParams\": {\"sourceImage\": \"${WIN_IMAGE_REST}\", \"diskSizeGb\": \"100\", \"diskType\": \"zones/${ZONE}/diskTypes/pd-balanced\"}}],
      \"networkInterfaces\": [
        {\"subnetwork\": \"regions/${REGION}/subnetworks/${SUBNET}\"${nic1_access}},
        {\"subnetwork\": \"regions/${REGION}/subnetworks/${DEFAULT_SUBNET}\"}
      ]${metadata}
    }" >/dev/null
}

create_instance_gcloud() {
  # $1=name $2=tag $3=nic1_no_address(yes/no) $4=with_iis_script(yes/no)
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
    args+=(--metadata "windows-startup-script-ps1=Install-WindowsFeature -Name Web-Server -IncludeManagementTools; Set-Service W3SVC -StartupType Automatic; Start-Service W3SVC; Write-Host IIS_INSTALLED_OK")
  fi
  gcloud compute instances create "${name}" "${args[@]}"
}

ensure_instance() {
  # $1=name $2=tag $3=nic1_no_address $4=with_iis_script
  local name="$1" tag="$2" nic1_noaddr="$3" with_iis="$4" tags nic_count
  if instance_exists "${name}"; then
    tags="$(instance_field "${name}" "tags.items")"
    nic_count="$(gcloud compute instances describe "${name}" --zone="${ZONE}" --project="${PROJECT_ID}" \
      --format='value(networkInterfaces.len())' 2>/dev/null || echo "?")"
    log "Resume: ${name} exists (tags: ${tags}; NICs: ${nic_count}) - skipping create."
    if [[ "${tags}" != *"${tag}"* ]]; then
      warn "${name} is missing tag ${tag}; adding it so the firewall rules apply."
      gcloud compute instances add-tags "${name}" --zone="${ZONE}" --project="${PROJECT_ID}" \
        --tags="${tag}" || warn "add-tags failed for ${name}; check the instance manually."
    fi
    if [[ "${with_iis}" == "yes" ]]; then
      local meta
      meta="$(instance_field "${name}" "metadata.items")"
      if [[ "${meta}" != *"Web-Server"* ]]; then
        warn "${name} exists without the IIS startup script. Adding it and resetting so it runs."
        gcloud compute instances add-metadata "${name}" --zone="${ZONE}" --project="${PROJECT_ID}" \
          --metadata "windows-startup-script-ps1=Install-WindowsFeature -Name Web-Server -IncludeManagementTools; Set-Service W3SVC -StartupType Automatic; Start-Service W3SVC; Write-Host IIS_INSTALLED_OK" \
          || die "add-metadata failed for ${name}."
        gcloud compute instances reset "${name}" --zone="${ZONE}" --project="${PROJECT_ID}" --quiet \
          || die "reset failed for ${name}."
      fi
    fi
    return 0
  fi
  log "Creating ${name} in ${ZONE} (${MACHINE_TYPE}, Windows 2016, 2 NICs)"
  if [[ "${INSTANCE_ROUTE}" == "gcloud" ]]; then
    create_instance_gcloud "${name}" "${tag}" "${nic1_noaddr}" "${with_iis}" || die "Create ${name} failed."
  else
    create_instance_rest "${name}" "${tag}" "${nic1_noaddr}" "${with_iis}" || die "Create ${name} (REST) failed."
  fi
  gcloud compute instances describe "${name}" --zone="${ZONE}" --project="${PROJECT_ID}" \
    --format='value(name,status)' | sed 's/^/[GSP303] Read-back instance: /'
}

reset_password() {
  # Windows guest agent needs a few minutes after RUNNING; retry bounded.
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
    warn "reset-windows-password for ${name} not ready yet: $(echo "${out}" | tail -n 2)"
    sleep 30; attempt=$(( attempt + 1 ))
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
  echo "=================================================================="

  command -v gcloud >/dev/null 2>&1 || die "gcloud not found. Run this in Cloud Shell."
  detect_project

  if cli_help_has gcloud compute instances create "network-interface" \
     && cli_help_has gcloud compute reset-windows-password "user"; then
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
  if gcloud compute networks describe "${VPC}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
    log "Resume: network ${VPC} already exists - skipping create."
  else
    gcloud compute networks create "${VPC}" --project="${PROJECT_ID}" --subnet-mode=custom \
      || die "Network create failed."
  fi
  gcloud compute networks describe "${VPC}" --project="${PROJECT_ID}" \
    --format='value(name,autoCreateSubnetworks)' | sed 's/^/[GSP303] Read-back network: /'

  if gcloud compute networks subnets describe "${SUBNET}" --region="${REGION}" --project="${PROJECT_ID}" >/dev/null 2>&1; then
    log "Resume: subnet ${SUBNET} already exists - skipping create."
  else
    gcloud compute networks subnets create "${SUBNET}" --project="${PROJECT_ID}" \
      --network="${VPC}" --region="${REGION}" --range="${SUBNET_CIDR}" \
      || die "Subnet create failed."
  fi
  gcloud compute networks subnets describe "${SUBNET}" --region="${REGION}" --project="${PROJECT_ID}" \
    --format='value(name,ipCidrRange,region)' | sed 's/^/[GSP303] Read-back subnet: /'

  # Lab objective: inbound RDP from the internet to the bastion host, by tag.
  ensure_firewall "rdp-bastion-ingress" \
    --network="${VPC}" --direction=INGRESS --action=ALLOW --rules=tcp:3389 \
    --source-ranges=0.0.0.0/0 --target-tags="${BASTION_TAG}"
  # Needed for the bastion -> secure host RDP hop inside the VPC.
  ensure_firewall "rdp-internal-to-secure" \
    --network="${VPC}" --direction=INGRESS --action=ALLOW --rules=tcp:3389 \
    --source-tags="${BASTION_TAG}" --target-tags="${SECURE_TAG}"
  # HTTP to the secure host from inside the VPC (IIS verification path).
  ensure_firewall "http-internal-secure" \
    --network="${VPC}" --direction=INGRESS --action=ALLOW --rules=tcp:80 \
    --source-ranges="${SUBNET_CIDR}" --target-tags="${SECURE_TAG}"

  # ---- Task 2: Windows instances + passwords ------------------------------
  log "Task 2: Windows instances"
  ensure_instance "${SECURE}"  "${SECURE_TAG}"  "yes" "yes"
  ensure_instance "${BASTION}" "${BASTION_TAG}" "no"  "no"

  wait_for_running "${SECURE}" 600  || { gcloud compute instances describe "${SECURE}" --zone="${ZONE}" --project="${PROJECT_ID}" 2>&1 | head -n 30; die "${SECURE} not RUNNING."; }
  wait_for_running "${BASTION}" 600 || { gcloud compute instances describe "${BASTION}" --zone="${ZONE}" --project="${PROJECT_ID}" 2>&1 | head -n 30; die "${BASTION} not RUNNING."; }

  log "Task 2 (continued): Windows passwords - copy both credential blocks"
  reset_password "${BASTION}" || true
  reset_password "${SECURE}"  || true

  # ---- Task 3: IIS on the secure host -------------------------------------
  log "Task 3: IIS (Web Server role) on ${SECURE} via Windows startup script"
  if wait_for_iis_marker; then
    log "IIS install confirmed on ${SECURE}."
  else
    print_manual_iis_steps
    # Pause only here: this is the manual console/RDP step the script
    # could not confirm automatically.
    read -r -p "Complete the manual IIS install above, then press Enter to finish: " _
  fi

  local bastion_ip secure_ip secure_default_ip
  bastion_ip="$(instance_field "${BASTION}" "networkInterfaces[0].accessConfigs[0].natIP")"
  secure_ip="$(instance_field "${SECURE}" "networkInterfaces[0].networkIP")"
  secure_default_ip="$(instance_field "${SECURE}" "networkInterfaces[1].networkIP")"
  echo "=================================================================="
  log "Done. Click 'Check my progress' for every objective in Tasks 1-3."
  log "Bastion ${BASTION}: external IP ${bastion_ip:-n/a} (RDP from internet)"
  log "Secure host ${SECURE}: ${VPC} IP ${secure_ip:-n/a}, default-network IP ${secure_default_ip:-n/a} (no external IP)"
  log "Windows user on both hosts: ${WIN_USER} (passwords printed above)"
  echo "=================================================================="
}

if [[ "${GSP303_LIB_ONLY:-0}" != "1" ]]; then
  main "$@"
fi
