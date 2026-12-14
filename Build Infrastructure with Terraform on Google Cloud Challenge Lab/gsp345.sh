#!/usr/bin/env bash
# GSP345 Build Infrastructure with Terraform on Google Cloud: Challenge Lab
# marker: fix1-2026-12-14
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

MARKER="fix1-2026-12-14"
echo "=== GSP345 script marker: $MARKER ==="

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
gcloud storage ls --help >/dev/null 2>&1 && info "CLI route: gcloud storage" \
  || warn "gcloud storage not found; will try gsutil for backend verification."

list_instances() {
  if [ "$USE_REST" = "0" ]; then
    gcloud compute instances list --project "$PROJECT_ID" \
      --format="value(name,zone.basename(),machineType.basename(),id,status)" 2>/dev/null
  else
    local tok
    tok="$(gcloud auth print-access-token 2>/dev/null)" || return 1
    curl -s -H "Authorization: Bearer $tok" \
      "https://compute.googleapis.com/compute/v1/projects/$PROJECT_ID/aggregated/instances" \
      | python3 -c 'import json,sys
d=json.load(sys.stdin)
for scope,v in d.get("items",{}).items():
  for i in v.get("instances",[]):
    print(i["name"], i["zone"].rsplit("/",1)[-1], i["machineType"].rsplit("/",1)[-1], i["id"], i["status"])'
  fi
}

describe_field() { # name zone format
  gcloud compute instances describe "$1" --zone "$2" --project "$PROJECT_ID" \
    --format="value($3)" 2>/dev/null
}

# ------------------------------------------------- APIs: check-first, warn
for api in compute.googleapis.com storage.googleapis.com; do
  if gcloud services list --enabled --project "$PROJECT_ID" \
       --filter="config.name=$api" --format="value(config.name)" 2>/dev/null | grep -q "$api"; then
    info "API already enabled: $api"
  else
    info "API not listed as enabled, attempting enable: $api"
    gcloud services enable "$api" --project "$PROJECT_ID" >/dev/null 2>&1 \
      || warn "Could not enable $api (student accounts often lack permission). Continuing; the API usually already works."
  fi
done

# ---------------------------------------------------------- Terraform CLI
if ! command -v terraform >/dev/null 2>&1; then
  info "Terraform not found. Installing per lab prerequisites (HashiCorp apt repo, persisted via ~/.customize_environment)..."
  cat > ~/.customize_environment <<'EOF'
wget -O - https://apt.releases.hashicorp.com/gpg | sudo gpg --dearmor -o /usr/share/keyrings/hashicorp-archive-keyring.gpg
echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/hashicorp-archive-keyring.gpg] https://apt.releases.hashicorp.com $(grep -oP '(?<=UBUNTU_CODENAME=).*' /etc/os-release || lsb_release -cs) main" | sudo tee /etc/apt/sources.list.d/hashicorp.list
sudo apt update && sudo apt install -y terraform
EOF
  bash ~/.customize_environment || die "Terraform install failed. Run the lab prerequisite commands manually, then rerun this script."
fi
command -v terraform >/dev/null 2>&1 || die "terraform still not on PATH after install attempt."
info "Terraform version: $(terraform version | head -1)"

# ------------------------------------- runtime-validate pre-provisioned VMs
info "Listing live instances (guide names are examples until this list confirms them)..."
INSTANCES="$(list_instances)" || die "Could not list instances via CLI or REST."
echo "$INSTANCES"
for n in tf-instance-1 tf-instance-2; do
  echo "$INSTANCES" | awk '{print $1}' | grep -qx "$n" \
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

# Boot image + network from the live instance (match the real resource).
SRC_IMG="$(describe_field tf-instance-1 "$ZONE" 'disks[0].initializeParams.sourceImage')"
case "$SRC_IMG" in
  *debian-12*) BOOT_IMAGE="debian-cloud/debian-12" ;;
  *debian-11*) BOOT_IMAGE="debian-cloud/debian-11" ;;
  "")          BOOT_IMAGE="debian-cloud/debian-12"; warn "Boot image not detected; defaulting to $BOOT_IMAGE (lab text specifies the Debian image ID)." ;;
  *)           BOOT_IMAGE="$SRC_IMG" ;;
esac
NET0="$(describe_field tf-instance-1 "$ZONE" 'networkInterfaces[0].network')"
NET0="$(basename "${NET0:-default}")"
SUB0="$(describe_field tf-instance-1 "$ZONE" 'networkInterfaces[0].subnetwork')"
SUB0="$(basename "${SUB0:-}")"
NATIP="$(describe_field tf-instance-1 "$ZONE" 'networkInterfaces[0].accessConfigs[0].natIP')"
info "Detected boot image: $BOOT_IMAGE ; current network: $NET0 ; subnetwork: ${SUB0:-<none>} ; external IP: ${NATIP:-<none>}"

# ------------------------------------------- prompted panel values (only)
prompt_value() { # varname label pattern-hint
  local var="$1" label="$2" hint="$3" val=""
  while [ -z "$val" ]; do
    read -r -p "$label (copy it exactly from your task text; $hint): " val
    val="$(echo "$val" | tr -d '[:space:]')"
    if ! echo "$val" | grep -Eq '^[a-z0-9][a-z0-9._-]{1,61}[a-z0-9]$'; then
      warn "Value '$val' does not look like a valid Google Cloud name. Try again."
      val=""
    fi
  done
  eval "$var=\"\$val\""
}
prompt_value BUCKET_NAME    "Task 3 bucket name"        "pattern tf-bucket-<digits>"
prompt_value INSTANCE3_NAME "Task 4 third instance name" "pattern tf-instance-<digits>"
prompt_value VPC_NAME       "Task 6 VPC name"            "pattern tf-vpc-<digits>"
info "Panel values: bucket=$BUCKET_NAME instance3=$INSTANCE3_NAME vpc=$VPC_NAME"

# ---------------------------------------------------------------- workdir
WORKDIR="${GSP345_WORKDIR:-$HOME/gsp345-tf}"
mkdir -p "$WORKDIR/modules/instances" "$WORKDIR/modules/storage"
cd "$WORKDIR" || die "Cannot cd to $WORKDIR"
info "Working directory: $WORKDIR"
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
  echo "$st" | grep -q 'module.instances.google_compute_instance.tf-instance-1' && s=2
  echo "$st" | grep -q 'module.storage.google_storage_bucket' && s=3
  grep -q 'backend "gcs"' "$WORKDIR/main.tf" 2>/dev/null && [ "$s" -ge 3 ] && s=3
  echo "$st" | grep -q 'module.network.google_compute_network' && s=6
  echo "$st" | grep -q 'google_compute_firewall.tf_firewall' && s=7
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
  read -r -p ">>> Press Enter only after the check passes... " _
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

instance_block() { # resourcename instancename machinevar subnetvar
  cat <<EOF
resource "google_compute_instance" "$1" {
  name                      = "$2"
  machine_type              = $3
  zone                      = var.zone
  allow_stopping_for_update = true

  boot_disk {
    initialize_params {
      image = var.boot_image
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
  if [ -n "$NATIP" ]; then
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
    instance_block "tf-instance-1" "tf-instance-1" "var.machine_type_1" 'var.subnetwork_1 != "" ? var.subnetwork_1 : null'
    echo
    instance_block "tf-instance-2" "tf-instance-2" "var.machine_type_2" 'var.subnetwork_2 != "" ? var.subnetwork_2 : null'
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
      [ -n "$NATIP" ] && echo "    access_config {}"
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

write_main_tf() { # backend(0/1) network_module(0/1) firewall(0/1) machine1 net sub1 sub2 [machine2]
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
  }
}

provider "google" {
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
  network        = "$net"
  subnetwork_1   = "$sub1"
  subnetwork_2   = "$sub2"
  machine_type_1 = "$machine"
  machine_type_2 = "$machine2"
  boot_image     = "$BOOT_IMAGE"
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
  network = "projects/\${var.project_id}/global/networks/$VPC_NAME"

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
  # Provider-version risk check: lab pins ~> 6.0; verify what was resolved.
  if [ -f .terraform.lock.hcl ]; then
    info "Resolved provider versions (.terraform.lock.hcl):"
    grep -A1 'provider "registry.terraform.io/hashicorp/google"' .terraform.lock.hcl | head -4 || true
    grep -Eq 'version[[:space:]]*=[[:space:]]*"6\.' .terraform.lock.hcl \
      || warn "Google provider did not resolve to a 6.x version; lab requires ~> 6.0. Check network/module constraints above."
  fi
}

tf_apply() { # label
  info "terraform plan ($1)..."
  terraform plan -input=false -detailed-exitcode >/tmp/gsp345-plan.log 2>&1
  local rc=$?
  tail -30 /tmp/gsp345-plan.log
  if [ "$rc" = "1" ]; then die "terraform plan failed at $1. Full log: /tmp/gsp345-plan.log"; fi
  if [ "$rc" = "0" ]; then info "No changes needed at $1 (already in desired state)."; return 0; fi
  info "Applying changes ($1)..."
  terraform apply -input=false -auto-approve || die "terraform apply failed at $1."
}

wait_instance_running() { # name
  local name="$1" i status
  for i in $(seq 1 30); do
    status="$(describe_field "$name" "$ZONE" 'status')"
    [ "$status" = "RUNNING" ] && { info "$name is RUNNING."; return 0; }
    sleep 10
  done
  warn "$name not RUNNING after timeout (last status: ${status:-unknown})."
  gcloud compute instances describe "$name" --zone "$ZONE" --project "$PROJECT_ID" 2>&1 | head -40 || true
  return 1
}

# =================================================================== stages
infer_stage_from_state
info "Resuming at stage $STAGE (0=fresh). Stages: 1 files, 2 import, 3 backend, 4 modify, 5 destroy-third, 6 registry VPC, 7 firewall."

# --- Stage 1: configuration files (Task 1)
if [ "$STAGE" -lt 1 ]; then
  write_variables
  write_instances_tf 0
  write_storage_tf 0
  write_main_tf 0 0 0 "$MT1" "$NET0" "$SUB0" "$SUB0" "$MT2"
  terraform fmt -recursive >/dev/null 2>&1 || warn "terraform fmt reported issues (continuing)."
  tf_init
  save_stage 1
fi

# --- Stage 2: import existing instances (Task 2)
if [ "$STAGE" -lt 2 ]; then
  write_variables
  write_instances_tf 0
  write_storage_tf 0
  write_main_tf 0 0 0 "$MT1" "$NET0" "$SUB0" "$SUB0" "$MT2"
  tf_init
  STATE_LIST="$(terraform state list 2>/dev/null || true)"
  import_one() { # resourcename instancename numericid
    if echo "$STATE_LIST" | grep -q "module.instances.google_compute_instance.$1"; then
      info "$2 already in Terraform state; skipping import (resume-safe)."
      return 0
    fi
    info "Importing $2..."
    if ! terraform import "module.instances.google_compute_instance.$1" \
           "projects/$PROJECT_ID/zones/$ZONE/instances/$2"; then
      warn "Canonical import ID failed; retrying with numeric instance ID $3."
      terraform import "module.instances.google_compute_instance.$1" "$3" \
        || die "Import of $2 failed with both ID forms."
    fi
  }
  import_one "tf-instance-1" "tf-instance-1" "$ID1"
  import_one "tf-instance-2" "tf-instance-2" "$ID2"
  tf_apply "Task 2 import alignment (in-place update expected)"
  wait_instance_running tf-instance-1 || true
  wait_instance_running tf-instance-2 || true
  save_stage 2
fi

# --- Stage 3: storage bucket + remote backend (Task 3)
if [ "$STAGE" -lt 3 ]; then
  write_storage_tf 1
  write_main_tf 0 0 0 "$MT1" "$NET0" "$SUB0" "$SUB0" "$MT2"
  tf_init
  tf_apply "Task 3 create backend bucket"
  info "Bucket check:"
  gcloud storage ls "gs://$BUCKET_NAME" --project "$PROJECT_ID" >/dev/null 2>&1 \
    || gsutil ls "gs://$BUCKET_NAME" >/dev/null 2>&1 \
    || warn "Could not list gs://$BUCKET_NAME yet (may need a few seconds)."
  write_main_tf 1 0 0 "$MT1" "$NET0" "$SUB0" "$SUB0" "$MT2"
  info "Migrating state to gs://$BUCKET_NAME/terraform/state ..."
  terraform init -migrate-state -force-copy -input=false \
    || die "State migration failed. If prompted interactively in your session, rerun: terraform init -migrate-state and answer yes."
  if gcloud storage ls "gs://$BUCKET_NAME/terraform/state/" --project "$PROJECT_ID" 2>/dev/null | grep -q tfstate; then
    info "Remote state object confirmed in gs://$BUCKET_NAME/terraform/state/."
  else
    warn "State object not listed yet; verify with: gcloud storage ls gs://$BUCKET_NAME/terraform/state/"
  fi
  save_stage 3
fi

# --- Stage 4: e2-standard-2 everywhere + third instance (Task 4)
if [ "$STAGE" -lt 4 ]; then
  write_instances_tf 1
  write_main_tf 1 0 0 "e2-standard-2" "$NET0" "$SUB0" "$SUB0"
  tf_init
  tf_apply "Task 4 modify + create $INSTANCE3_NAME"
  wait_instance_running "$INSTANCE3_NAME" || true
  save_stage 4
  pause_for_check "Task 4. Modify and update infrastructure"
fi

# --- Stage 5: destroy the third instance (Task 5)
if [ "$STAGE" -lt 5 ]; then
  if terraform state list 2>/dev/null | grep -q "google_compute_instance.$INSTANCE3_NAME"; then
    info "Removing $INSTANCE3_NAME from configuration (Task 5 destroy)..."
  else
    info "$INSTANCE3_NAME not in state; Task 5 destroy already done (resume-safe)."
  fi
  write_instances_tf 0
  write_main_tf 1 0 0 "e2-standard-2" "$NET0" "$SUB0" "$SUB0"
  tf_init
  tf_apply "Task 5 destroy $INSTANCE3_NAME"
  if list_instances | awk '{print $1}' | grep -qx "$INSTANCE3_NAME"; then
    warn "$INSTANCE3_NAME still listed; destroy may still be finishing. Re-check before Task 6."
  else
    info "$INSTANCE3_NAME no longer exists."
  fi
  save_stage 5
  pause_for_check "Task 5. Destroy resources (next step recreates tf-instance-1/2 on the new VPC)"
fi

# --- Stage 6: registry network module + move instances (Task 6)
if [ "$STAGE" -lt 6 ]; then
  write_instances_tf 0
  write_main_tf 1 1 0 "e2-standard-2" "$NET0" "$SUB0" "$SUB0"
  tf_init
  tf_apply "Task 6 create VPC $VPC_NAME + subnet-01/subnet-02"
  gcloud compute networks subnets describe subnet-01 --region "$REGION" --project "$PROJECT_ID" \
    --format="value(name,ipCidrRange)" || die "subnet-01 not found after apply."
  gcloud compute networks subnets describe subnet-02 --region "$REGION" --project "$PROJECT_ID" \
    --format="value(name,ipCidrRange)" || die "subnet-02 not found after apply."
  info "Moving tf-instance-1 -> subnet-01, tf-instance-2 -> subnet-02 (instances will be recreated)..."
  write_main_tf 1 1 0 "e2-standard-2" "$VPC_NAME" "subnet-01" "subnet-02"
  tf_init
  tf_apply "Task 6 attach instances to new subnets"
  wait_instance_running tf-instance-1 || true
  wait_instance_running tf-instance-2 || true
  save_stage 6
fi

# --- Stage 7: firewall (Task 7)
if [ "$STAGE" -lt 7 ]; then
  write_main_tf 1 1 1 "e2-standard-2" "$VPC_NAME" "subnet-01" "subnet-02"
  tf_init
  tf_apply "Task 7 firewall tf-firewall"
  save_stage 7
fi

# ------------------------------------------------------------ final verify
info "Final verification (live resources, not guide text):"
terraform state list || true
for n in tf-instance-1 tf-instance-2; do
  echo "--- $n"
  gcloud compute instances describe "$n" --zone "$ZONE" --project "$PROJECT_ID" \
    --format="value(name,status,machineType.basename(),networkInterfaces[0].subnetwork.basename(),networkInterfaces[0].networkIP)" || true
done
gcloud compute firewall-rules describe tf-firewall --project "$PROJECT_ID" \
  --format="value(name,network.basename(),allowed[0].IPProtocol,allowed[0].ports,sourceRanges)" || true
IP1="$(describe_field tf-instance-1 "$ZONE" 'networkInterfaces[0].networkIP')"
IP2="$(describe_field tf-instance-2 "$ZONE" 'networkInterfaces[0].networkIP')"
info "Internal IPs: tf-instance-1=$IP1 tf-instance-2=$IP2 (firewall allows tcp/80 from 0.0.0.0/0 on $VPC_NAME)."
echo "=== GSP345 done (marker $MARKER). Click Check my progress for Tasks 6 and 7. ==="
