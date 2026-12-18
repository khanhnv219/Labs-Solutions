#!/usr/bin/env bash
# GSP345 Build Infrastructure with Terraform on Google Cloud: Challenge Lab
# marker: fix8-2026-12-18
# fix5 (2026-12-18 sweep vs GSP399/GSP322 live error classes): describe
# --format=json consumers (subnet, firewall) normalise list-wrapped
# [{...}] payloads and report a non-empty verdict tail; the gsutil
# fallback promised since fix4 now exists (storage_ls/bucket_location),
# with tool failure distinguished from an empty listing; the REST
# instance parser tolerates rows with missing keys instead of KeyError.
# fix4 (audit 2026-12-17): top-level `local` removed (set -u landmine at
# stage 5), stage-5 destroy confirmation requires a successful instance
# list, stage-3 resume-after-migration guard, workdir project guard
# (fresh lab = fresh state), remaining echo|grep -q pipelines converted
# to herestrings, subnet/network kept as full selfLinks, google-beta
# provider declared for network module 10.0.0, FETCH_ERROR fail-fast.
# Course 636. Manual last updated 2026-11-02 (skills.google/focuses/42740).
#
# Panel values randomised per lab instance (prompted, copy from YOUR task text):
#   - Cloud Storage bucket name        (Task 3, pattern tf-bucket-<digits>)
#   - Third instance name              (Task 4, pattern tf-instance-<digits>)
#   - VPC name                         (Task 6, pattern tf-vpc-<digits>)
# Region/zone/machine type/boot image/network of the two pre-provisioned
# instances are detected at run time from the live instances, never guessed.
# Fixed lab values hardcoded: provider ~> 6.0, network module 10.0.0,
# subnet-01 10.10.10.0/24, subnet-02 10.10.20.0/24, backend prefix
# terraform/state, e2-standard-2 (Task 4), firewall tf-firewall tcp/80.
set -uo pipefail

MARKER="fix8-2026-12-18"
echo "=== GSP345 script marker: $MARKER ==="
echo "ALIGN-ON-LAB-OPEN: provider ~> 6.0 + network module 10.0.0, bucket location US, backend prefix terraform/state, subnet-01 10.10.10.0/24, subnet-02 10.10.20.0/24, e2-standard-2, tf-firewall tcp/80 from 0.0.0.0/0 come from the lab text; if your panel differs, stop and align."
echo "ALIGN-ON-LAB-OPEN: network module 10.0.0 declares google provider >= 3.83, < 7 (registry, checked 2026-12-15), so ~> 6.0 resolves; the script prints the resolved provider + module versions after every init and warns on drift."

die()  { echo "ERROR: $*" >&2; exit 1; }
info() { echo "[gsp345] $*"; }
warn() { echo "WARN: $*" >&2; }

# ---------------------------------------------------------------- project
PROJECT_ID="$(gcloud config get-value project 2>/dev/null | tr -d '[:space:]')"
if [ -z "$PROJECT_ID" ] || [ "$PROJECT_ID" = "(unset)" ]; then
  PROJECT_ID="${GOOGLE_CLOUD_PROJECT:-}"
fi
if [ -z "$PROJECT_ID" ]; then
  read -r -p "Could not auto-detect the project. Enter your lab Project ID: " PROJECT_ID
  [ -n "$PROJECT_ID" ] || die "Project ID is required."
  gcloud config set project "$PROJECT_ID" >/dev/null 2>&1 || true
fi
info "Project ID (auto-detected): $PROJECT_ID"
export GOOGLE_CLOUD_PROJECT="$PROJECT_ID"

# ------------------------------------------------------------ CLI checks
# Verify each CLI/subcommand exists in the installed version before relying
# on it; fall back to the Compute Engine REST API for instance listing.
USE_REST=0
if gcloud compute instances list --help >/dev/null 2>&1; then
  info "CLI route: gcloud compute instances"
else
  warn "gcloud compute instances unavailable; falling back to Compute REST API."
  USE_REST=1
fi
STORAGE_CLI=""
if gcloud storage ls --help >/dev/null 2>&1; then
  STORAGE_CLI="gcloud"; info "CLI route: gcloud storage"
elif command -v gsutil >/dev/null 2>&1; then
  STORAGE_CLI="gsutil"; info "CLI route: gsutil (gcloud storage absent in this build)"
else
  warn "Neither gcloud storage nor gsutil found; backend-state verification will fail loudly at stage 3."
fi

storage_ls() { # gs://bucket/prefix/ -> listing on stdout; rc 127 only when no listing tool exists (an empty prefix is a normal empty listing, not a tool failure)
  case "$STORAGE_CLI" in
    gcloud) gcloud storage ls "$1" --project "$PROJECT_ID" 2>/dev/null ;;
    gsutil) gsutil ls "$1" 2>/dev/null || true ;; # gsutil exits 1 on an empty prefix; that is an empty listing, not a tool failure
    *) return 127 ;;
  esac
}

bucket_location() { # -> location string on stdout; rc 127 when no storage tool exists
  case "$STORAGE_CLI" in
    gcloud) gcloud storage buckets describe "gs://$BUCKET_NAME" --project "$PROJECT_ID" --format='value(location)' 2>/dev/null ;;
    gsutil) gsutil ls -L -b "gs://$BUCKET_NAME" 2>/dev/null | sed -n 's/^[[:space:]]*Location constraint:[[:space:]]*//p' | head -1 ;;
    *) return 127 ;;
  esac
}

list_instances() {
  if [ "$USE_REST" = "0" ]; then
    gcloud compute instances list --project "$PROJECT_ID" \
      --format="value(name,zone.basename(),machineType.basename(),id,status)" 2>/tmp/gsp345-list.err || {
        warn "instances list failed: $(tail -n 2 /tmp/gsp345-list.err 2>/dev/null | tr '\n' ' ')"
        return 1
      }
  else
    local tok out code body
    tok="$(gcloud auth print-access-token 2>/dev/null)" || return 1
    out="$(curl -sS -m 60 -w $'\n%{http_code}' -H "Authorization: Bearer $tok" \
      "https://compute.googleapis.com/compute/v1/projects/$PROJECT_ID/aggregated/instances" 2>/dev/null)" || true
    code="$(printf '%s' "$out" | tail -n 1)"
    body="$(printf '%s' "$out" | sed '$d')"
    case "$code" in
      2*) ;;
      *) warn "REST instances list: HTTP $code - $(printf '%s' "$body" | head -c 200)"; return 1 ;;
    esac
    printf '%s' "$body" | python3 -c 'import json,sys
try:
    d=json.load(sys.stdin)
except Exception as e:
    print("PARSE_ERROR", e, file=sys.stderr); sys.exit(2)
if isinstance(d,list): d=d[0] if d and isinstance(d[0],dict) else {}
if not isinstance(d,dict):
    print("PARSE_ERROR top-level is not an object", file=sys.stderr); sys.exit(2)
if "error" in d:
    print("API_ERROR", d["error"], file=sys.stderr); sys.exit(3)
for scope,v in (d.get("items") or {}).items():
  if not isinstance(v,dict): continue
  for i in v.get("instances",[]) or []:
    if not isinstance(i,dict) or not i.get("name"): continue
    print(i.get("name",""), str(i.get("zone","")).rsplit("/",1)[-1], str(i.get("machineType","")).rsplit("/",1)[-1], i.get("id",""), i.get("status",""))'
  fi
}

# describe_field <name> <zone> <format>: one retry, real stderr on failure.
# A silently empty field once defaulted the boot image/network guesses.
describe_field() {
  local out rc
  out="$(gcloud compute instances describe "$1" --zone "$2" --project "$PROJECT_ID" \
    --format="value($3)" 2>/tmp/gsp345-desc.err)"; rc=$?
  if [ "$rc" != "0" ]; then
    sleep 3
    out="$(gcloud compute instances describe "$1" --zone "$2" --project "$PROJECT_ID" \
      --format="value($3)" 2>/tmp/gsp345-desc.err)"; rc=$?
  fi
  if [ "$rc" != "0" ]; then
    warn "describe $1 field $3 failed: $(tail -n 2 /tmp/gsp345-desc.err 2>/dev/null | tr '\n' ' ')"
    return 1
  fi
  printf '%s' "$out"
}

# ------------------------------------------------- APIs: check-first, warn
for api in compute.googleapis.com storage.googleapis.com; do
  # SIGPIPE-safe (sweep 2026-12-16): capture the list first; 'list | grep -q' under pipefail false-negatives.
  enabled_list="$(gcloud services list --enabled --project "$PROJECT_ID" \
       --filter="config.name=$api" --format="value(config.name)" 2>/dev/null)" || true
  if grep -q "$api" <<<"$enabled_list"; then
    info "API already enabled: $api"
  else
    info "API not listed as enabled, attempting enable: $api"
    gcloud services enable "$api" --project "$PROJECT_ID" >/dev/null 2>&1 \
      || warn "Could not enable $api (student accounts often lack permission). Continuing; the API usually already works."
  fi
done

# ---------------------------------------------------------- Terraform CLI
# Cloud Shell ships a `terraform` STUB that prints install instructions and
# exits 0 - `command -v terraform` succeeds on it, and `terraform plan`
# "succeeds" with no changes (live 2026-12-18: bucket never created, plan
# rc=0). Gate on a REAL version banner, never on command presence.
tf_real() { terraform version 2>/dev/null | head -1 | grep -q '^Terraform v'; }
if ! tf_real; then
  info "Real Terraform binary not found (Cloud Shell stub or missing). Installing Terraform 1.9.8 into ~/bin..."
  mkdir -p "$HOME/bin"
  if curl -fsSL "https://releases.hashicorp.com/terraform/1.9.8/terraform_1.9.8_linux_amd64.zip" -o /tmp/gsp345-tf.zip \
     && (cd /tmp && unzip -o -q gsp345-tf.zip terraform) && mv /tmp/terraform "$HOME/bin/terraform" && chmod +x "$HOME/bin/terraform"; then
    export PATH="$HOME/bin:$PATH"
    info "Terraform installed to ~/bin."
  else
    warn "Zip install failed; falling back to the HashiCorp apt repo route."
    cat > ~/.customize_environment <<'EOF'
wget -O - https://apt.releases.hashicorp.com/gpg | sudo gpg --dearmor -o /usr/share/keyrings/hashicorp-archive-keyring.gpg
echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/hashicorp-archive-keyring.gpg] https://apt.releases.hashicorp.com $(grep -oP '(?<=UBUNTU_CODENAME=).*' /etc/os-release || lsb_release -cs) main" | sudo tee /etc/apt/sources.list.d/hashicorp.list
sudo apt update && sudo apt install -y terraform
EOF
    bash ~/.customize_environment || die "Terraform install failed. Run the lab prerequisite commands manually, then rerun this script."
  fi
fi
tf_real || die "terraform still not a real binary after install attempt (version banner missing). Install manually, then rerun."
info "Terraform version: $(terraform version | head -1)"

# ------------------------------------- runtime-validate pre-provisioned VMs
info "Listing live instances (guide names are examples until this list confirms them)..."
INSTANCES="$(list_instances)" || die "Could not list instances via CLI or REST."
echo "$INSTANCES"
INST_NAMES="$(printf '%s\n' "$INSTANCES" | awk '{print $1}')"
for n in tf-instance-1 tf-instance-2; do
  grep -qx "$n" <<<"$INST_NAMES" \
    || die "Pre-provisioned instance $n not found in the live list above. Check the lab panel / console, then rerun."
done
ZONE="$(echo "$INSTANCES" | awk '$1=="tf-instance-1"{print $2}')"
[ -n "$ZONE" ] || die "Could not determine zone of tf-instance-1."
REGION="$(echo "$ZONE" | sed 's/-[a-z]$//')"
MT1="$(echo "$INSTANCES" | awk '$1=="tf-instance-1"{print $3}')"
MT2="$(echo "$INSTANCES" | awk '$1=="tf-instance-2"{print $3}')"
ID1="$(echo "$INSTANCES" | awk '$1=="tf-instance-1"{print $4}')"
ID2="$(echo "$INSTANCES" | awk '$1=="tf-instance-2"{print $4}')"
info "Detected: zone=$ZONE region=$REGION machine1=$MT1 machine2=$MT2"

# Boot image + network from the live instances (match the real resources).
# The image is the EXACT sourceImage self-link: after import, state holds
# the specific image URL, and a family shorthand (debian-cloud/debian-12)
# can diff against it and force instance replacement at the alignment
# apply. Per-instance subnet/NAT: instance-2's wiring is not instance-1's.
SRC_IMG="$(describe_field tf-instance-1 "$ZONE" 'disks[0].initializeParams.sourceImage')" || die "Could not read tf-instance-1 boot image."
SRC_IMG2="$(describe_field tf-instance-2 "$ZONE" 'disks[0].initializeParams.sourceImage')" || die "Could not read tf-instance-2 boot image."
case "$SRC_IMG" in
  "") BOOT_IMAGE="debian-cloud/debian-12"; warn "Boot image empty; defaulting to $BOOT_IMAGE (lab text specifies the Debian image ID). The stage-2 destroy guard will stop the run if this would replace the imported instances." ;;
  *)  BOOT_IMAGE="$SRC_IMG" ;;
esac
BOOT_IMAGE2="${SRC_IMG2:-$BOOT_IMAGE}"
[ "$BOOT_IMAGE2" = "$BOOT_IMAGE" ] || warn "tf-instance-2 boot image differs ($BOOT_IMAGE2); each instance keeps its own image in config."
# Keep network/subnetwork as full selfLinks (fix4): state after import holds
# selfLinks; bare names rely on provider diff-suppression, selfLinks match
# exactly and can never force a replacement diff.
NET0="$(describe_field tf-instance-1 "$ZONE" 'networkInterfaces[0].network')" || die "Could not read tf-instance-1 network."
[ -n "$NET0" ] || NET0="default"
NET2="$(describe_field tf-instance-2 "$ZONE" 'networkInterfaces[0].network')" || NET2=""
[ -n "$NET2" ] && [ "$NET2" != "$NET0" ] && warn "tf-instance-2 network ($NET2) differs from tf-instance-1 ($NET0); config wires both to $NET0 - the stage-2 destroy guard will stop the run if that would replace instance-2."
SUB1="$(describe_field tf-instance-1 "$ZONE" 'networkInterfaces[0].subnetwork')" || SUB1=""
SUB2="$(describe_field tf-instance-2 "$ZONE" 'networkInterfaces[0].subnetwork')" || SUB2=""
NATIP1="$(describe_field tf-instance-1 "$ZONE" 'networkInterfaces[0].accessConfigs[0].natIP')" || NATIP1=""
NATIP2="$(describe_field tf-instance-2 "$ZONE" 'networkInterfaces[0].accessConfigs[0].natIP')" || NATIP2=""
info "Detected boot image: $BOOT_IMAGE ; network: $NET0 ; subnets: ${SUB1:-<none>}/${SUB2:-<none>} ; external IPs: ${NATIP1:-<none>}/${NATIP2:-<none>}"

# ---------------------------------------------------------------- workdir
WORKDIR="${GSP345_WORKDIR:-$HOME/gsp345-tf}"
mkdir -p "$WORKDIR/modules/instances" "$WORKDIR/modules/storage"
cd "$WORKDIR" || die "Cannot cd to $WORKDIR"
info "Working directory: $WORKDIR"
# Project guard (fix4): the workdir carries Terraform state + panel values.
# A fresh lab instance runs in a NEW project; reusing the old workdir would
# point Terraform at the previous project's resources. Archive and restart.
PROJECT_FILE="$WORKDIR/.gsp345-project"
if [ -f "$PROJECT_FILE" ]; then
  _saved_project="$(tr -d '[:space:]' < "$PROJECT_FILE")"
  if [ -n "$_saved_project" ] && [ "$_saved_project" != "$PROJECT_ID" ]; then
    _bak="${WORKDIR}.bak-$(date +%Y%m%d%H%M%S)"
    warn "Workdir belongs to project $_saved_project, current project is $PROJECT_ID (fresh lab?). Archiving old workdir to $_bak and starting clean."
    cd "$HOME" || die "Cannot cd home for workdir archive."
    mv "$WORKDIR" "$_bak" || die "Could not archive stale workdir."
    mkdir -p "$WORKDIR/modules/instances" "$WORKDIR/modules/storage"
    cd "$WORKDIR" || die "Cannot cd to fresh $WORKDIR"
  fi
fi
printf '%s\n' "$PROJECT_ID" > "$PROJECT_FILE"

# ------------------------------------------- prompted panel values (only)
# Panel values persist across reruns (printf %q state file): re-prompting
# every run invites a typo'd bucket name mid-migration. Env presets win,
# then the saved file, then a validated prompt. EOF dies, never spins.
PANEL_FILE="$WORKDIR/.gsp345-panel"
BUCKET_NAME="${BUCKET_NAME:-}"; INSTANCE3_NAME="${INSTANCE3_NAME:-}"; VPC_NAME="${VPC_NAME:-}"
if [ -f "$PANEL_FILE" ]; then
  _env_bucket="$BUCKET_NAME"; _env_inst3="$INSTANCE3_NAME"; _env_vpc="$VPC_NAME"
  # shellcheck disable=SC1090
  . "$PANEL_FILE" 2>/dev/null || warn "Panel state file unreadable; will prompt."
  [ -n "$_env_bucket" ] && BUCKET_NAME="$_env_bucket"
  [ -n "$_env_inst3" ] && INSTANCE3_NAME="$_env_inst3"
  [ -n "$_env_vpc" ] && VPC_NAME="$_env_vpc"
  [ -n "$BUCKET_NAME" ] && info "Panel values restored from $PANEL_FILE (delete it to re-enter; env presets win)."
fi
prompt_value() { # varname label pattern-hint
  local var="$1" label="$2" hint="$3" val="" tries=0
  val="$(printf '%s' "${!var:-}")"
  if [ -n "$val" ]; then
    grep -Eq '^[a-z0-9][a-z0-9._-]{1,61}[a-z0-9]$' <<<"$val" || die "Pre-set $var='$val' is not a valid Google Cloud name."
    info "Using pre-set $var: $val"
    return 0
  fi
  while [ "$tries" -lt 3 ]; do
    if ! read -r -p "$label (copy it exactly from your task text; $hint): " val; then
      die "Input closed (EOF) while waiting for $label. Rerun interactively, or export $var first."
    fi
    val="$(echo "$val" | tr -d '[:space:]')"
    if grep -Eq '^[a-z0-9][a-z0-9._-]{1,61}[a-z0-9]$' <<<"$val"; then
      printf -v "$var" '%s' "$val"
      return 0
    fi
    warn "Value '$val' does not look like a valid Google Cloud name. Try again."
    tries=$((tries+1))
  done
  die "No valid value given for $label."
}
prompt_value BUCKET_NAME    "Task 3 bucket name"        "pattern tf-bucket-<digits>"
prompt_value INSTANCE3_NAME "Task 4 third instance name" "pattern tf-instance-<digits>"
prompt_value VPC_NAME       "Task 6 VPC name"            "pattern tf-vpc-<digits>"
printf 'BUCKET_NAME=%q\nINSTANCE3_NAME=%q\nVPC_NAME=%q\n' "$BUCKET_NAME" "$INSTANCE3_NAME" "$VPC_NAME" > "$PANEL_FILE"
info "Panel values: bucket=$BUCKET_NAME instance3=$INSTANCE3_NAME vpc=$VPC_NAME"
STAGE_FILE="$WORKDIR/.gsp345-stage"
STAGE=0
[ -f "$STAGE_FILE" ] && STAGE="$(cat "$STAGE_FILE" 2>/dev/null || echo 0)"
case "$STAGE" in ''|*[!0-9]*) STAGE=0 ;; esac

# If the stage file was lost, infer progress from Terraform state so a rerun
# never reverts a finished stage (e.g. never re-adds the destroyed instance).
infer_stage_from_state() {
  [ -f "$WORKDIR/main.tf" ] || return 0
  local st
  st="$(terraform state list 2>/dev/null || true)"
  [ -n "$st" ] || return 0
  local s=0
  grep -q 'module.instances.google_compute_instance.tf-instance-1' <<<"$st" && s=2
  grep -q 'module.storage.google_storage_bucket' <<<"$st" && s=3
  # Stage 5 (third destroyed) inference: bucket in state + instance-1 already
  # e2-standard-2 in state + third instance absent from state. Without this,
  # a lost stage file after Task 5 would recreate the destroyed instance.
  if [ "$s" -ge 3 ] && ! grep -q "google_compute_instance.$INSTANCE3_NAME" <<<"$st"; then
    # SIGPIPE-safe (sweep 2026-12-16): capture state show first (large output).
    tf_show="$(terraform state show 'module.instances.google_compute_instance.tf-instance-1' 2>/dev/null)" || true
    if grep -Eq 'machine_type[[:space:]]*=[[:space:]]*"e2-standard-2"' <<<"$tf_show"; then
      s=5
    fi
  fi
  grep -q 'module.network.google_compute_network' <<<"$st" && s=6
  grep -q 'google_compute_firewall.tf_firewall' <<<"$st" && s=7
  if [ "$s" -gt "$STAGE" ]; then
    info "Stage file missing/stale; inferred completed stage $s from Terraform state."
    STAGE="$s"; echo "$STAGE" > "$STAGE_FILE"
  fi
}
save_stage() { STAGE="$1"; echo "$STAGE" > "$STAGE_FILE"; info "Stage $STAGE complete."; }

pause_for_check() { # task-label
  echo
  echo ">>> PAUSE: click \"Check my progress\" for $1 in the lab panel now."
  echo ">>> The next step changes/destroys resources that this check still needs."
  # EOF must die here: falling through would destroy the resource the
  # pending check still needs.
  if ! read -r -p ">>> Press Enter only after the check passes... " _; then
    die "Input closed (EOF) at the $1 check pause. Click Check my progress in the lab panel, then rerun - the stage was NOT saved, so this pause will repeat."
  fi
}

# ------------------------------------------------------------ file writers
write_variables() {
  local f
  for f in variables.tf modules/instances/variables.tf modules/storage/variables.tf; do
    cat > "$f" <<EOF
variable "region" {
  type    = string
  default = "$REGION"
}

variable "zone" {
  type    = string
  default = "$ZONE"
}

variable "project_id" {
  type    = string
  default = "$PROJECT_ID"
}
EOF
  done
  # instances module extra inputs (network wiring changes per stage)
  cat >> modules/instances/variables.tf <<'EOF'

variable "network" {
  type    = string
  default = "default"
}

variable "subnetwork_1" {
  type    = string
  default = ""
}

variable "subnetwork_2" {
  type    = string
  default = ""
}

variable "machine_type_1" {
  type    = string
  default = "e2-micro"
}

variable "machine_type_2" {
  type    = string
  default = "e2-micro"
}

variable "boot_image" {
  type    = string
  default = "debian-cloud/debian-12"
}

variable "boot_image_2" {
  type    = string
  default = "debian-cloud/debian-12"
}
EOF
  cat > modules/instances/outputs.tf <<'EOF'
output "instance_1_name" {
  value = google_compute_instance.tf-instance-1.name
}

output "instance_2_name" {
  value = google_compute_instance.tf-instance-2.name
}
EOF
  cat > modules/storage/outputs.tf <<'EOF'
output "bucket_name" {
  value = google_storage_bucket.tf_bucket.name
}
EOF
}

instance_block() { # resourcename instancename machinevar subnetvar imagevar natip
  cat <<EOF
resource "google_compute_instance" "$1" {
  name                      = "$2"
  machine_type              = $3
  zone                      = var.zone
  allow_stopping_for_update = true

  boot_disk {
    initialize_params {
      image = $5
    }
  }

  network_interface {
    network    = var.network
EOF
  if [ -n "$4" ]; then
    cat <<EOF
    subnetwork = $4
EOF
  fi
  if [ -n "$6" ]; then
    cat <<'EOF'
    access_config {}
EOF
  fi
  cat <<'EOF'
  }

  metadata_startup_script = <<-EOT
    #!/bin/bash
  EOT
}
EOF
}

write_instances_tf() { # with_third(0/1)
  {
    instance_block "tf-instance-1" "tf-instance-1" "var.machine_type_1" 'var.subnetwork_1 != "" ? var.subnetwork_1 : null' "var.boot_image" "$NATIP1"
    echo
    instance_block "tf-instance-2" "tf-instance-2" "var.machine_type_2" 'var.subnetwork_2 != "" ? var.subnetwork_2 : null' "var.boot_image_2" "$NATIP2"
    if [ "$1" = "1" ]; then
      echo
      # Third instance: created in Task 4, removed (destroyed) in Task 5.
      cat <<EOF
resource "google_compute_instance" "$INSTANCE3_NAME" {
  name                      = "$INSTANCE3_NAME"
  machine_type              = "e2-standard-2"
  zone                      = var.zone
  allow_stopping_for_update = true

  boot_disk {
    initialize_params {
      image = var.boot_image
    }
  }

  network_interface {
    network = var.network
EOF
      [ -n "$NATIP1" ] && echo "    access_config {}"
      cat <<'EOF'
  }

  metadata_startup_script = <<-EOT
    #!/bin/bash
  EOT
}
EOF
    fi
  } > modules/instances/instances.tf
}

write_storage_tf() { # create_bucket(0/1)
  if [ "$1" != "1" ]; then
    echo "# Bucket resource is added in Task 3 (stage 3)." > modules/storage/storage.tf
    cat > modules/storage/outputs.tf <<'EOF'
output "bucket_name" {
  value = ""
}
EOF
    return 0
  fi
  cat > modules/storage/storage.tf <<EOF
resource "google_storage_bucket" "tf_bucket" {
  name                        = "$BUCKET_NAME"
  location                    = "US"
  force_destroy               = true
  uniform_bucket_level_access = true
}
EOF
}

# write_main_tf <backend> <netmod> <fw> <machine1> <net-expr> <sub1-expr> <sub2-expr> [machine2]
# net/sub params are raw HCL expressions: quoted literals ("default") for
# early stages, module references (module.network.network_self_link) once
# the registry module exists - literal names create NO dependency edge, so
# Terraform could try to move instances before the subnets exist.
write_main_tf() {
  local backend="$1" netmod="$2" fw="$3" machine="$4" net="$5" sub1="$6" sub2="$7" machine2="${8:-$4}"
  {
    echo 'terraform {'
    if [ "$backend" = "1" ]; then
      cat <<EOF
  backend "gcs" {
    bucket = "$BUCKET_NAME"
    prefix = "terraform/state"
  }
EOF
    fi
    cat <<'EOF'
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 6.0"
    }
    # Network module 10.0.0 also requires google-beta >= 4.64, < 7
    # (registry-verified 2026-12-17); declare it explicitly so resolution
    # is pinned and the provider carries project/region like google.
    google-beta = {
      source  = "hashicorp/google-beta"
      version = "~> 6.0"
    }
  }
}

provider "google" {
  project = var.project_id
  region  = var.region
  zone    = var.zone
}

provider "google-beta" {
  project = var.project_id
  region  = var.region
  zone    = var.zone
}
EOF
    cat <<EOF

module "instances" {
  source         = "./modules/instances"
  project_id     = var.project_id
  region         = var.region
  zone           = var.zone
  network        = $net
  subnetwork_1   = $sub1
  subnetwork_2   = $sub2
  machine_type_1 = "$machine"
  machine_type_2 = "$machine2"
  boot_image     = "$BOOT_IMAGE"
  boot_image_2   = "$BOOT_IMAGE2"
}

module "storage" {
  source     = "./modules/storage"
  project_id = var.project_id
  region     = var.region
  zone       = var.zone
}
EOF
    if [ "$netmod" = "1" ]; then
      cat <<EOF

module "network" {
  source  = "terraform-google-modules/network/google"
  version = "10.0.0"

  project_id   = var.project_id
  network_name = "$VPC_NAME"
  routing_mode = "GLOBAL"

  subnets = [
    {
      subnet_name   = "subnet-01"
      subnet_ip     = "10.10.10.0/24"
      subnet_region = var.region
    },
    {
      subnet_name   = "subnet-02"
      subnet_ip     = "10.10.20.0/24"
      subnet_region = var.region
    },
  ]
}
EOF
    fi
    if [ "$fw" = "1" ]; then
      cat <<EOF

resource "google_compute_firewall" "tf_firewall" {
  name    = "tf-firewall"
  network = module.network.network_self_link

  allow {
    protocol = "tcp"
    ports    = ["80"]
  }

  source_ranges = ["0.0.0.0/0"]
}
EOF
    fi
  } > main.tf
}

tf_init() {
  terraform init -input=false || die "terraform init failed (see output above)."
  # Provider/module resolution check: lab pins provider ~> 6.0 and network
  # module 10.0.0 (module 10.0.0 declares google >= 3.83, < 7 per the
  # registry, checked 2026-12-15). Print what actually resolved; a drift
  # here is exactly the unverified-live risk this stage must surface.
  if [ -f .terraform.lock.hcl ]; then
    local pver
    pver="$(python3 -c '
import re
text = open(".terraform.lock.hcl").read()
m = re.search(r"provider \"registry\.terraform\.io/hashicorp/google\" \{(.*?)\n\}", text, re.S)
v = re.search(r"version\s*=\s*\"([^\"]+)\"", m.group(1)) if m else None
print(v.group(1) if v else "")
' 2>/dev/null)"
    info "Resolved google provider: ${pver:-unknown} (lab pin ~> 6.0)"
    case "$pver" in
      6.*) ;;
      "") warn "Could not parse the google provider version from .terraform.lock.hcl." ;;
      *) warn "Google provider resolved to $pver, not 6.x. The lab pins ~> 6.0; check module constraints before applying." ;;
    esac
  fi
  if [ -f .terraform/modules/modules.json ]; then
    local mver
    mver="$(python3 -c '
import json
d = json.load(open(".terraform/modules/modules.json"))
for m in d.get("Modules", []):
    if m.get("Key") == "network":
        print(m.get("Version", "")); break
' 2>/dev/null)"
    [ -n "$mver" ] && info "Resolved network module: $mver (lab pin 10.0.0)"
    [ -n "$mver" ] && [ "$mver" != "10.0.0" ] && warn "Network module resolved to $mver, not 10.0.0 - the lab text pins 10.0.0."
  fi
}

# tf_apply <label> [allow-destroy-instances 0/1]
# Plans to a saved plan file and applies THAT plan (no re-plan drift).
# Destroy guard: replacing tf-instance-1/2 outside the Task 6 move would
# silently recreate the pre-provisioned VMs (new IDs) - stop and show why.
tf_apply() {
  local label="$1" allow_destroy="${2:-0}"
  info "terraform plan ($label)..."
  terraform plan -input=false -detailed-exitcode -out=/tmp/gsp345.tfplan >/tmp/gsp345-plan.log 2>&1
  local rc=$?  # capture FIRST: any command between plan and here overwrites $? (fix7: fix6's stub guard sat here and rc read 0, skipping apply)
  if grep -q 'developer.hashicorp.com/terraform/install' /tmp/gsp345-plan.log; then
    die "terraform plan hit the Cloud Shell stub (install-instructions banner), not a real plan. Install a real Terraform binary and rerun."
  fi
  tail -30 /tmp/gsp345-plan.log
  if [ "$rc" = "1" ]; then die "terraform plan failed at $label. Full log: /tmp/gsp345-plan.log"; fi
  if [ "$rc" = "0" ]; then info "No changes needed at $label (already in desired state)."; return 0; fi
  if [ "$allow_destroy" != "1" ]; then
    if grep -Eq 'google_compute_instance\.tf-instance-[12].*(will be destroyed|must be replaced)' /tmp/gsp345-plan.log; then
      warn "Plan would DESTROY/REPLACE tf-instance-1 or tf-instance-2 at $label:"
      grep -B2 -A8 -E 'google_compute_instance\.tf-instance-[12].*(will be destroyed|must be replaced)' /tmp/gsp345-plan.log | head -40
      die "Refusing to replace the pre-provisioned instances at $label. The diff above names the attribute that forces replacement (commonly boot image or network form) - align the config with the live instance, then rerun."
    fi
  fi
  info "Applying saved plan ($label)..."
  terraform apply -input=false /tmp/gsp345.tfplan || die "terraform apply failed at $label."
}

wait_instance_running() { # name
  local name="$1" i status started=0 fetch_strikes=0
  for i in $(seq 1 30); do
    status="$(describe_field "$name" "$ZONE" 'status')" || status="FETCH_ERROR"
    status="$(printf '%s' "$status" | tr -d '[:space:]' | tr '[:lower:]' '[:upper:]')"
    [ "$status" = "RUNNING" ] && { info "$name is RUNNING."; return 0; }
    if [ "$status" = "FETCH_ERROR" ]; then
      fetch_strikes=$((fetch_strikes+1))
      if [ "$fetch_strikes" -ge 3 ]; then
        warn "$name status unreadable 3 times in a row; stopping early instead of polling blind."
        gcloud compute instances describe "$name" --zone "$ZONE" --project "$PROJECT_ID" 2>&1 | head -40 || true
        return 1
      fi
    else
      fetch_strikes=0
    fi
    if [ "$status" = "TERMINATED" ] && [ "$started" = "0" ]; then
      warn "$name is TERMINATED after apply - starting it (corrective pass)..."
      gcloud compute instances start "$name" --zone "$ZONE" --project "$PROJECT_ID" --quiet || warn "Start of $name failed; continuing to poll."
      started=1
    fi
    info "Waiting for $name RUNNING (status=$status, attempt $i/30)..."
    sleep 10
  done
  warn "$name not RUNNING after timeout (last status: ${status:-unknown})."
  gcloud compute instances describe "$name" --zone "$ZONE" --project "$PROJECT_ID" 2>&1 | head -40 || true
  return 1
}

# verify_subnet <name> <cidr>: JSON gate on network + CIDR (describe by
# name+region alone can match another network's same-named subnet).
verify_subnet() {
  local name="$1" cidr="$2" json rc
  json="$(gcloud compute networks subnets describe "$name" --region "$REGION" --project "$PROJECT_ID" --format=json 2>/tmp/gsp345-subnet.err)"; rc=$?
  [ "$rc" = "0" ] || die "Subnet $name not readable after apply: $(tail -n 2 /tmp/gsp345-subnet.err 2>/dev/null | tr '\n' ' ')"
  printf '%s' "$json" | VPC="$VPC_NAME" CIDR="$cidr" python3 -c '
import json, os, sys
try:
    s = json.load(sys.stdin)
except Exception:
    print("PARSE_ERROR"); sys.exit(0)
if isinstance(s,list): s=s[0] if s and isinstance(s[0],dict) else {}
if not isinstance(s,dict): print("PARSE_ERROR top-level is not an object"); sys.exit(0)
net = (s.get("network") or "").rstrip("/").split("/")[-1]
if net != os.environ["VPC"]: print("MISMATCH network=" + (net or "?"))
elif s.get("ipCidrRange") != os.environ["CIDR"]: print("MISMATCH cidr=" + str(s.get("ipCidrRange")))
else: print("MATCH")
' > /tmp/gsp345-subnet.verdict 2>/dev/null || true
  local verdict
  verdict="$(cat /tmp/gsp345-subnet.verdict 2>/dev/null)"
  [ -n "$verdict" ] || verdict="EMPTY(no verdict printed)"
  [ "$verdict" = "MATCH" ] || die "Subnet $name verdict: $verdict (lab needs $cidr on $VPC_NAME). Describe head: $(printf '%s' "$json" | head -c 200). The Task 6 checker would fail - inspect the subnet and rerun."
  info "Read-back verified: $name = $cidr on $VPC_NAME."
}

# =================================================================== stages
infer_stage_from_state
info "Resuming at stage $STAGE (0=fresh). Stages: 1 files, 2 import, 3 backend, 4 modify, 5 destroy-third, 6 registry VPC, 7 firewall."

# --- Stage 1: configuration files (Task 1)
if [ "$STAGE" -lt 1 ]; then
  write_variables
  write_instances_tf 0
  write_storage_tf 0
  write_main_tf 0 0 0 "$MT1" "\"$NET0\"" "\"$SUB1\"" "\"$SUB2\"" "$MT2"
  terraform fmt -recursive >/dev/null 2>&1 || warn "terraform fmt reported issues (continuing)."
  tf_init
  save_stage 1
fi

# Stage-file trust guard (fix8): a stage file written while `terraform` was
# the Cloud Shell stub claims the import stage done with an empty state -
# stage 3 then tries to CREATE the pre-provisioned instances and dies 409
# (live 2026-12-18). Verify the instances are really in state; if not,
# rerun the import stage regardless of the stage file.
if [ "$STAGE" -ge 2 ]; then
  _st="$(terraform state list 2>/dev/null || true)"
  if ! grep -q 'module.instances.google_compute_instance.tf-instance-1' <<<"$_st"; then
    warn "Stage file says import done but tf-instance-1 is not in Terraform state - rerunning the import stage."
    STAGE=1
  fi
fi

# --- Stage 2: import existing instances (Task 2)
if [ "$STAGE" -lt 2 ]; then
  write_variables
  write_instances_tf 0
  write_storage_tf 0
  write_main_tf 0 0 0 "$MT1" "\"$NET0\"" "\"$SUB1\"" "\"$SUB2\"" "$MT2"
  tf_init
  STATE_LIST="$(terraform state list 2>/dev/null || true)"
  import_one() { # resourcename instancename numericid
    if grep -q "module.instances.google_compute_instance.$1" <<<"$STATE_LIST"; then
      info "$2 already in Terraform state; skipping import (resume-safe)."
      return 0
    fi
    info "Importing $2..."
    if ! terraform import "module.instances.google_compute_instance.$1" \
           "projects/$PROJECT_ID/zones/$ZONE/instances/$2"; then
      warn "Canonical import ID failed; retrying with the selfLink ID form."
      terraform import "module.instances.google_compute_instance.$1" \
           "https://www.googleapis.com/compute/v1/projects/$PROJECT_ID/zones/$ZONE/instances/$2" \
        || die "Import of $2 failed with both ID forms."
    fi
  }
  import_one "tf-instance-1" "tf-instance-1" "$ID1"
  import_one "tf-instance-2" "tf-instance-2" "$ID2"
  tf_apply "Task 2 import alignment (in-place update expected)"
  wait_instance_running tf-instance-1 || die "tf-instance-1 not RUNNING after import alignment. See diagnostics above; rerun (resume-safe)."
  wait_instance_running tf-instance-2 || die "tf-instance-2 not RUNNING after import alignment. See diagnostics above; rerun (resume-safe)."
  save_stage 2
fi

# --- Stage 3: storage bucket + remote backend (Task 3)
if [ "$STAGE" -lt 3 ]; then
  # Resume-after-migration guard (fix4): if a previous run migrated state
  # but died before save_stage 3, rewriting main.tf WITHOUT the backend and
  # running plain init would fail on the backend change. Detect the remote
  # state object first and take the verify-only path.
  _pre_ls="$(storage_ls "gs://$BUCKET_NAME/terraform/state/")" || true
  if grep -q tfstate <<<"$_pre_ls"; then
    info "Remote state already exists in gs://$BUCKET_NAME/terraform/state/ (previous run migrated). Verifying instead of re-migrating."
    write_storage_tf 1
    write_main_tf 1 0 0 "$MT1" "\"$NET0\"" "\"$SUB1\"" "\"$SUB2\"" "$MT2"
    tf_init
    _pre_state="$(terraform state list 2>/dev/null)" || true
    grep -q 'module.instances.google_compute_instance.tf-instance-1' <<<"$_pre_state" \
      || die "Remote state exists but does not contain the imported instances. Inspect: terraform state list"
    grep -q 'module.storage.google_storage_bucket' <<<"$_pre_state" \
      || die "Remote state exists but has no storage bucket. Inspect: terraform state list"
    info "Remote state verified (resume path): instances + bucket present."
    save_stage 3
  else
  write_storage_tf 1
  write_main_tf 0 0 0 "$MT1" "\"$NET0\"" "\"$SUB1\"" "\"$SUB2\"" "$MT2"
  tf_init
  tf_apply "Task 3 create backend bucket"
  info "Bucket check:"
  bucket_loc=""
  bucket_loc="$(bucket_location)" || bucket_loc=""
  [ -n "$bucket_loc" ] || die "Bucket gs://$BUCKET_NAME not readable after apply (storage CLI route: ${STORAGE_CLI:-none}). Check Cloud Storage in the Console, then rerun."
  info "Bucket gs://$BUCKET_NAME location: $bucket_loc (lab text: US)"
  [ "$bucket_loc" = "US" ] || warn "Bucket location is $bucket_loc, lab text says US - the checker may inspect it."
  write_main_tf 1 0 0 "$MT1" "\"$NET0\"" "\"$SUB1\"" "\"$SUB2\"" "$MT2"
  info "Migrating state to gs://$BUCKET_NAME/terraform/state ..."
  terraform init -migrate-state -force-copy -input=false \
    || die "State migration failed. If prompted interactively in your session, rerun: terraform init -migrate-state and answer yes."
  # SIGPIPE-safe (sweep 2026-12-16): capture listings first; 'ls | grep -q' under pipefail false-negatives.
  state_ls=""; state_ls_rc=0
  state_ls="$(storage_ls "gs://$BUCKET_NAME/terraform/state/")" || state_ls_rc=$?
  if grep -q tfstate <<<"$state_ls"; then
    info "Remote state object confirmed in gs://$BUCKET_NAME/terraform/state/."
  elif [ "$state_ls_rc" = "127" ]; then
    die "No storage listing tool (gcloud storage / gsutil) to verify the migrated state. Install one or verify manually in Cloud Storage; do not continue on unverified state."
  else
    die "State object not found in gs://$BUCKET_NAME/terraform/state/ after migration (listing was empty). Verify in Cloud Storage - do not continue on local state."
  fi
  remote_state="$(terraform state list 2>/dev/null)" || true
  grep -q 'module.instances.google_compute_instance.tf-instance-1' <<<"$remote_state" \
    || die "Remote state does not contain the imported instances after migration. Stop and inspect: terraform state list"
  info "Remote state verified: imported instances present."
  save_stage 3
  fi
fi

# --- Stage 4: e2-standard-2 everywhere + third instance (Task 4)
if [ "$STAGE" -lt 4 ]; then
  write_instances_tf 1
  write_main_tf 1 0 0 "e2-standard-2" "\"$NET0\"" "\"$SUB1\"" "\"$SUB2\""
  tf_init
  tf_apply "Task 4 modify + create $INSTANCE3_NAME"
  wait_instance_running "$INSTANCE3_NAME" || die "$INSTANCE3_NAME not RUNNING after Task 4 apply. See diagnostics above; rerun (resume-safe)."
  # Pause BEFORE saving the stage: if the run stops here, a rerun repeats
  # this pause instead of destroying the instance the check still needs.
  pause_for_check "Task 4. Modify and update infrastructure"
  save_stage 4
fi

# --- Stage 5: destroy the third instance (Task 5)
if [ "$STAGE" -lt 5 ]; then
  stage5_state="$(terraform state list 2>/dev/null)" || true
  if grep -q "google_compute_instance.$INSTANCE3_NAME" <<<"$stage5_state"; then
    info "Removing $INSTANCE3_NAME from configuration (Task 5 destroy)..."
  else
    info "$INSTANCE3_NAME not in state; Task 5 destroy already done (resume-safe)."
  fi
  write_instances_tf 0
  write_main_tf 1 0 0 "e2-standard-2" "\"$NET0\"" "\"$SUB1\"" "\"$SUB2\""
  tf_init
  tf_apply "Task 5 destroy $INSTANCE3_NAME"
  gone=0; i=0; list_strikes=0
  for i in $(seq 1 18); do
    if inst_list_raw="$(list_instances)"; then
      list_strikes=0
      inst_names="$(printf '%s\n' "$inst_list_raw" | awk '{print $1}')"
      if grep -qx "$INSTANCE3_NAME" <<<"$inst_names"; then
        info "$INSTANCE3_NAME still listed; destroy may still be finishing (attempt $i/18)..."
        sleep 10
      else
        gone=1; break
      fi
    else
      # A failed list must never read as "instance gone" (fix4).
      list_strikes=$((list_strikes+1))
      warn "Instance list failed (strike $list_strikes/3); not counting this as destroyed."
      [ "$list_strikes" -ge 3 ] && break
      sleep 10
    fi
  done
  [ "$gone" = "1" ] || die "$INSTANCE3_NAME still exists after the Task 5 destroy. The Task 5 checker would fail - delete it in Compute Engine and rerun."
  info "$INSTANCE3_NAME no longer exists."
  pause_for_check "Task 5. Destroy resources (next step recreates tf-instance-1/2 on the new VPC)"
  save_stage 5
fi

# --- Stage 6: registry network module + move instances (Task 6)
if [ "$STAGE" -lt 6 ]; then
  write_instances_tf 0
  write_main_tf 1 1 0 "e2-standard-2" "\"$NET0\"" "\"$SUB1\"" "\"$SUB2\""
  tf_init
  tf_apply "Task 6 create VPC $VPC_NAME + subnet-01/subnet-02"
  verify_subnet subnet-01 10.10.10.0/24
  verify_subnet subnet-02 10.10.20.0/24
  info "Moving tf-instance-1 -> subnet-01, tf-instance-2 -> subnet-02 (instances will be recreated; module-output wiring keeps creation order safe)..."
  write_main_tf 1 1 0 "e2-standard-2" "module.network.network_self_link" "module.network.subnets[\"${REGION}/subnet-01\"].self_link" "module.network.subnets[\"${REGION}/subnet-02\"].self_link"
  tf_init
  tf_apply "Task 6 attach instances to new subnets" 1
  wait_instance_running tf-instance-1 || die "tf-instance-1 not RUNNING after the subnet move. See diagnostics above; rerun (resume-safe)."
  wait_instance_running tf-instance-2 || die "tf-instance-2 not RUNNING after the subnet move. See diagnostics above; rerun (resume-safe)."
  save_stage 6
fi

# --- Stage 7: firewall (Task 7)
if [ "$STAGE" -lt 7 ]; then
  write_main_tf 1 1 1 "e2-standard-2" "module.network.network_self_link" "module.network.subnets[\"${REGION}/subnet-01\"].self_link" "module.network.subnets[\"${REGION}/subnet-02\"].self_link"
  tf_init
  tf_apply "Task 7 firewall tf-firewall"
  save_stage 7
fi

# ------------------------------------------------------------ final verify
info "Final verification (live resources, not guide text):"
FAILURES=""
STATE_LIST="$(terraform state list 2>/dev/null || true)"
echo "$STATE_LIST"
for want in 'module.instances.google_compute_instance.tf-instance-1' 'module.instances.google_compute_instance.tf-instance-2' 'module.storage.google_storage_bucket' 'module.network.google_compute_network' 'google_compute_firewall.tf_firewall'; do
  grep -q "$want" <<<"$STATE_LIST" || FAILURES="$FAILURES state-missing:$want"
done
grep -q "google_compute_instance.$INSTANCE3_NAME" <<<"$STATE_LIST" && FAILURES="$FAILURES third-instance-still-in-state"
check_instance() { # name subnet
  local row status mt subnet
  row="$(gcloud compute instances describe "$1" --zone "$ZONE" --project "$PROJECT_ID" \
    --format="value(status,machineType.basename(),networkInterfaces[0].subnetwork.basename())" 2>/dev/null || true)"
  echo "--- $1: $row"
  status="$(printf '%s' "$row" | awk '{print $1}')"
  mt="$(printf '%s' "$row" | awk '{print $2}')"
  subnet="$(printf '%s' "$row" | awk '{print $3}')"
  [ "$status" = "RUNNING" ] || FAILURES="$FAILURES $1-status=$status"
  [ "$mt" = "e2-standard-2" ] || FAILURES="$FAILURES $1-machine=$mt"
  [ "$subnet" = "$2" ] || FAILURES="$FAILURES $1-subnet=$subnet(want $2)"
}
check_instance tf-instance-1 subnet-01
check_instance tf-instance-2 subnet-02
fw_verdict() { # stdin: firewall-rules describe JSON -> MATCH/MISMATCH/PARSE_ERROR (list-wrapped [{...}] normalised)
  VPC="$VPC_NAME" python3 -c '
import json, os, sys
try:
    r = json.load(sys.stdin)
except Exception:
    print("PARSE_ERROR"); sys.exit(0)
if isinstance(r,list): r=r[0] if r and isinstance(r[0],dict) else {}
if not isinstance(r,dict): print("PARSE_ERROR top-level is not an object"); sys.exit(0)
net = (r.get("network") or "").rstrip("/").split("/")[-1]
allowed = r.get("allowed") or []
ok = net == os.environ["VPC"] and not r.get("disabled") and not r.get("denied") \
  and sorted(r.get("sourceRanges") or []) == ["0.0.0.0/0"] \
  and len(allowed) == 1 and isinstance(allowed[0],dict) and (allowed[0].get("IPProtocol") or "").lower() == "tcp" \
  and [str(p) for p in (allowed[0].get("ports") or [])] == ["80"]
print("MATCH" if ok else "MISMATCH")
'
}
FW_JSON="$(gcloud compute firewall-rules describe tf-firewall --project "$PROJECT_ID" --format=json 2>/tmp/gsp345-fw.err || true)"
FW_VERDICT="$(printf '%s' "$FW_JSON" | fw_verdict 2>/dev/null)"
[ -n "$FW_VERDICT" ] || FW_VERDICT="EMPTY(no verdict printed)"
echo "--- tf-firewall verdict: $FW_VERDICT"
[ "$FW_VERDICT" = "MATCH" ] || FAILURES="$FAILURES firewall=$FW_VERDICT(describe-stderr: $(tail -n 1 /tmp/gsp345-fw.err 2>/dev/null | tr '\n' ' ' | head -c 120))"
final_state_ls=""; final_ls_rc=0
final_state_ls="$(storage_ls "gs://$BUCKET_NAME/terraform/state/")" || final_ls_rc=$?
if [ "$final_ls_rc" = "127" ]; then
  FAILURES="$FAILURES remote-state-unverifiable(no storage listing tool)"
else
  grep -q tfstate <<<"$final_state_ls" \
    || FAILURES="$FAILURES remote-state-missing"
fi
IP1="$(describe_field tf-instance-1 "$ZONE" 'networkInterfaces[0].networkIP')"
IP2="$(describe_field tf-instance-2 "$ZONE" 'networkInterfaces[0].networkIP')"
info "Internal IPs: tf-instance-1=$IP1 tf-instance-2=$IP2 (firewall allows tcp/80 from 0.0.0.0/0 on $VPC_NAME)."
if [ -n "$FAILURES" ]; then
  die "Final verification FAILED:$FAILURES - fix the named item(s) and rerun (resume-safe, stages already saved are skipped)."
fi
info "Final verification passed: state, instances, subnets, firewall, remote state."
echo "=== GSP345 done (marker $MARKER). Click Check my progress for Tasks 6 and 7. ==="
