#!/bin/bash
# GSP321 - Develop your Google Cloud Network: Challenge Lab
# Course: Develop Your Google Cloud Network (course_templates/625)
# Lab page: https://www.skills.google/focuses/10603
#           (Manual Last Updated November 18, 2026; Lab Last Tested September 08, 2026)
# Version marker: fix1-2026-12-14
#
# Task 1: griffin-dev-vpc + griffin-dev-wp 192.168.16.0/20 + griffin-dev-mgmt 192.168.32.0/20
# Task 2: griffin-prod-vpc + griffin-prod-wp 192.168.48.0/20 + griffin-prod-mgmt 192.168.64.0/20
#         (created manually - the old Deployment Manager route is gone from the lab)
# Task 3: bastion with two NICs (griffin-dev-mgmt + griffin-prod-mgmt), SSH-able
# Task 4: MySQL Cloud SQL griffin-dev-db, database wordpress, user wp_user
# Task 5: GKE cluster griffin-dev (2 nodes, e2-standard-4) in griffin-dev-wp
# Task 6: files from gs://spls/gsp321/wp-k8s, wp-env.yaml secrets/volume,
#         cloud-sql-proxy service account key secret
# Task 7: WordPress deployment (YOUR_SQL_INSTANCE -> connection name) + service
# Task 8: uptime check for the WordPress site
# Task 9: grant Monitoring Editor (roles/monitoring.editor) to the second
#         lab user (the additional engineer), with --condition=None
#
# Fixed names/CIDRs/passwords below come from the current lab text. The only
# per-instance values are region/zone (and, only if IAM auto-detection finds
# zero or several candidates, the additional engineer's email): the script
# tries env vars, gcloud config, and existing resources first, and prompts
# with read -p only when detection fails. Project ID is auto-detected and
# printed. Reruns are resume-safe: finished tasks are verified and skipped.

MARKER="fix1-2026-12-14"
set -uo pipefail

# ---------- fixed values from the current lab text ----------
DEV_VPC="griffin-dev-vpc"
DEV_WP_SUBNET="griffin-dev-wp"
DEV_WP_CIDR="192.168.16.0/20"
DEV_MGMT_SUBNET="griffin-dev-mgmt"
DEV_MGMT_CIDR="192.168.32.0/20"
PROD_VPC="griffin-prod-vpc"
PROD_WP_SUBNET="griffin-prod-wp"
PROD_WP_CIDR="192.168.48.0/20"
PROD_MGMT_SUBNET="griffin-prod-mgmt"
PROD_MGMT_CIDR="192.168.64.0/20"
BASTION_NAME="bastion"
BASTION_MACHINE_TYPE="e2-medium"
BASTION_TAG="ssh"
FW_SSH_DEV="fw-ssh-dev"
FW_SSH_PROD="fw-ssh-prod"
SQL_INSTANCE="griffin-dev-db"
SQL_DATABASE="wordpress"
SQL_USER="wp_user"
SQL_PASSWORD="stormwind_rules"
CLUSTER_NAME="griffin-dev"
CLUSTER_MACHINE_TYPE="e2-standard-4"
CLUSTER_NODES=2
WP_BUCKET="gs://spls/gsp321/wp-k8s"
SA_NAME="cloud-sql-proxy"
UPTIME_DISPLAY_NAME="Wordpress Uptime"
ENGINEER_ROLE="roles/monitoring.editor"

# ---------- poll tuning (overridable for tests) ----------
POLL_INTERVAL="${POLL_INTERVAL:-20}"
RUNNING_TIMEOUT="${RUNNING_TIMEOUT:-300}"
SQL_TIMEOUT="${SQL_TIMEOUT:-900}"
CLUSTER_TIMEOUT="${CLUSTER_TIMEOUT:-900}"
ROLLOUT_TIMEOUT="${ROLLOUT_TIMEOUT:-600}"
LB_TIMEOUT="${LB_TIMEOUT:-600}"
HTTP_TIMEOUT="${HTTP_TIMEOUT:-300}"

PROJECT_ID=""
REGION=""
ZONE=""
WORKDIR=""
CONNECTION_NAME=""
LB_IP=""
LAST_HTTP_CODE="000"
LAST_HTTP_BODY=""
LAST_SSH_OUTPUT=""

log()  { echo "[gsp321 $MARKER] $*"; }
warn() { echo "[gsp321 $MARKER] WARNING: $*" >&2; }
die()  { echo "[gsp321 $MARKER] ERROR: $*" >&2; exit 1; }

# ---------- CLI capability checks + REST fallback ----------
have_subcommand() { # have_subcommand <gcloud words...>
  gcloud "$@" --help >/dev/null 2>&1
}

help_contains() { # help_contains <flag> <gcloud words...>
  local flag="$1"; shift
  gcloud "$@" --help 2>/dev/null | grep -q -- "$flag"
}

rest_request() { # rest_request <method> <url> [json-body]
  local method="$1" url="$2" body="${3:-}" token
  token="$(gcloud auth print-access-token 2>/dev/null)" || return 1
  if [[ -n "$body" ]]; then
    curl -sS -m 60 -X "$method" "$url" \
      -H "Authorization: Bearer $token" -H "Content-Type: application/json" -d "$body"
  else
    curl -sS -m 60 -X "$method" "$url" -H "Authorization: Bearer $token"
  fi
}

verify_cli_surface() {
  local sub
  for sub in "compute networks create" "compute networks subnets create" \
             "compute instances create" "compute firewall-rules create" \
             "compute ssh" "sql instances create" "sql databases create" \
             "sql users create" "sql users set-password" \
             "container clusters create" "container clusters get-credentials" \
             "iam service-accounts keys create" "projects get-iam-policy" \
             "projects add-iam-policy-binding"; do
    # shellcheck disable=SC2086
    if have_subcommand $sub; then
      log "CLI check OK: gcloud $sub"
    else
      warn "CLI check MISSING: gcloud $sub in this CLI version"
    fi
  done
  if have_subcommand monitoring uptime create; then
    log "CLI check OK: gcloud monitoring uptime create (Task 8 tries the CLI first, REST fallback on failure)"
  else
    warn "gcloud monitoring uptime create missing - Task 8 will use the Monitoring REST API route"
  fi
  command -v kubectl >/dev/null 2>&1 || die "kubectl not found. Run this in Cloud Shell (kubectl is preinstalled there)."
  command -v gsutil >/dev/null 2>&1 || warn "gsutil not found - Task 6 will fall back to gcloud storage cp."
}

# ---------- project, region/zone, APIs ----------
detect_project() {
  PROJECT_ID="$(gcloud config get-value project 2>/dev/null || true)"
  [[ "$PROJECT_ID" == "(unset)" ]] && PROJECT_ID=""
  if [[ -z "$PROJECT_ID" ]]; then
    PROJECT_ID="${DEVSHELL_PROJECT_ID:-${GOOGLE_CLOUD_PROJECT:-}}"
  fi
  if [[ -z "$PROJECT_ID" ]]; then
    local tries=0
    while [[ -z "$PROJECT_ID" && "$tries" -lt 3 ]]; do
      read -r -p "Project ID could not be auto-detected. Copy it from your lab panel: " PROJECT_ID
      [[ "$PROJECT_ID" =~ ^[a-z][a-z0-9-]{4,28}[a-z0-9]$ ]] || { warn "That does not look like a project ID."; PROJECT_ID=""; }
      tries=$((tries+1))
    done
  fi
  [[ -n "$PROJECT_ID" ]] || die "No Project ID. Set it with: gcloud config set project <PROJECT_ID>"
  gcloud config set project "$PROJECT_ID" >/dev/null 2>&1 || true
  log "Project ID (auto-detected): $PROJECT_ID"
}

detect_region_zone() {
  ZONE="${ZONE:-}"
  REGION="${REGION:-}"
  if [[ -z "$ZONE" ]]; then
    ZONE="$(gcloud config get-value compute/zone 2>/dev/null || true)"
    [[ "$ZONE" == "(unset)" ]] && ZONE=""
    [[ -n "$ZONE" ]] && log "Zone detected from gcloud config: $ZONE"
  fi
  if [[ -z "$ZONE" ]]; then
    ZONE="$(gcloud container clusters list --project="$PROJECT_ID" \
      --filter="name=$CLUSTER_NAME" --format='value(location)' 2>/dev/null | head -n 1)"
    [[ -n "$ZONE" ]] && log "Zone detected from the existing $CLUSTER_NAME cluster (rerun): $ZONE"
  fi
  if [[ -z "$ZONE" ]]; then
    ZONE="$(gcloud compute instances list --project="$PROJECT_ID" \
      --filter="name=$BASTION_NAME" --format='value(zone.basename())' 2>/dev/null | head -n 1)"
    [[ -n "$ZONE" ]] && log "Zone detected from the existing $BASTION_NAME instance (rerun): $ZONE"
  fi
  if [[ -z "$ZONE" ]]; then
    local tries=0
    while [[ -z "$ZONE" && "$tries" -lt 3 ]]; do
      read -r -p "Copy the Zone from your lab panel (the lab region/zone are randomised per instance, e.g. us-central1-a): " ZONE
      [[ "$ZONE" =~ ^[a-z]+-[a-z]+[0-9]+-[a-z]$ ]] || { warn "That does not look like a zone (expected shape: us-central1-a)."; ZONE=""; }
      tries=$((tries+1))
    done
  fi
  [[ -n "$ZONE" ]] || die "No zone given. Rerun and copy the zone from your lab panel, or export ZONE first."
  if [[ -z "$REGION" ]]; then
    REGION="$(gcloud config get-value compute/region 2>/dev/null || true)"
    [[ "$REGION" == "(unset)" ]] && REGION=""
  fi
  [[ -n "$REGION" ]] || REGION="${ZONE%-*}"
  log "Region: $REGION  Zone: $ZONE"
  log "If these differ from your lab panel, press Ctrl+C now, export REGION/ZONE from the panel, and rerun."
  gcloud compute zones describe "$ZONE" --project="$PROJECT_ID" >/dev/null 2>&1 \
    || warn "Zone $ZONE did not verify via gcloud compute zones describe - double-check it against your lab panel."
}

check_api() { # check_api <service>
  local svc="$1" enabled
  enabled="$(gcloud services list --enabled --project="$PROJECT_ID" \
    --filter="config.name=$svc" --format='value(config.name)' 2>/dev/null || true)"
  if [[ -n "$enabled" ]]; then
    log "API already enabled: $svc"
    return 0
  fi
  log "API $svc not listed as enabled - trying to enable it (check-first)..."
  if gcloud services enable "$svc" --project="$PROJECT_ID" >/dev/null 2>&1; then
    log "API enabled: $svc"
  else
    warn "Could not enable $svc (lab student accounts often lack this permission). Continuing - the API usually already works."
  fi
}

# ---------- probes (overridden by the mock test) ----------
fetch_instance_status() { # fetch_instance_status <name> <zone>
  gcloud compute instances describe "$1" --zone="$2" --project="$PROJECT_ID" \
    --format='value(status)' 2>/dev/null || echo "UNKNOWN"
}

fetch_sql_state() {
  gcloud sql instances describe "$SQL_INSTANCE" --project="$PROJECT_ID" \
    --format='value(state)' 2>/dev/null || echo "UNKNOWN"
}

fetch_cluster_status() {
  gcloud container clusters describe "$CLUSTER_NAME" --zone="$ZONE" --project="$PROJECT_ID" \
    --format='value(status)' 2>/dev/null || echo "UNKNOWN"
}

fetch_lb_ip() {
  kubectl get service wordpress -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true
}

http_probe() { # http_probe <ip> ; sets LAST_HTTP_CODE / LAST_HTTP_BODY
  local ip="$1" out
  out="$(curl -sS -m 10 -w $'\n%{http_code}' "http://$ip/" 2>/dev/null || true)"
  LAST_HTTP_CODE="$(printf '%s' "$out" | tail -n 1)"
  LAST_HTTP_BODY="$(printf '%s' "$out" | sed '$d' | head -c 600)"
  [[ "$LAST_HTTP_CODE" =~ ^[0-9]{3}$ ]] || LAST_HTTP_CODE="000"
}

ssh_probe_bastion() {
  LAST_SSH_OUTPUT="$(gcloud compute ssh "$BASTION_NAME" --zone="$ZONE" \
    --project="$PROJECT_ID" --quiet --command="echo BASTION_OK" 2>&1)" \
    && printf '%s' "$LAST_SSH_OUTPUT" | grep -q BASTION_OK
}

# ---------- bounded polls with diagnostics ----------
poll_until() { # poll_until <label> <timeout> <probe-fn> <success-value...>
  local label="$1" timeout="$2" probe="$3"; shift 3
  local start now value ok
  start="$(date +%s)"
  while :; do
    value="$("$probe")"
    now="$(date +%s)"
    log "$label: $value (elapsed $((now-start))s / ${timeout}s)"
    ok=0
    local want
    for want in "$@"; do [[ "$value" == "$want" ]] && ok=1; done
    [[ "$ok" == "1" ]] && return 0
    if [[ $((now-start)) -ge "$timeout" ]]; then
      warn "Timeout waiting for $label to reach: $*"
      return 1
    fi
    sleep "$POLL_INTERVAL"
  done
}

poll_bastion_ssh() {
  local start now
  start="$(date +%s)"
  while :; do
    if ssh_probe_bastion; then
      log "SSH to bastion works."
      return 0
    fi
    now="$(date +%s)"
    warn "SSH to bastion not yet working (elapsed $((now-start))s / ${RUNNING_TIMEOUT}s). Last output: $(printf '%s' "$LAST_SSH_OUTPUT" | tail -n 3)"
    if [[ $((now-start)) -ge "$RUNNING_TIMEOUT" ]]; then
      warn "Diagnostics:"
      gcloud compute instances describe "$BASTION_NAME" --zone="$ZONE" --project="$PROJECT_ID" \
        --format='yaml(status,tags.items,networkInterfaces)' 2>/dev/null | sed 's/^/  /' || true
      gcloud compute firewall-rules list --project="$PROJECT_ID" \
        --format='table(name,network.basename(),sourceRanges.list(),targetTags.list())' 2>/dev/null | sed 's/^/  /' || true
      return 1
    fi
    sleep "$POLL_INTERVAL"
  done
}

poll_wordpress_http() { # poll_wordpress_http <ip>
  local ip="$1" start now
  start="$(date +%s)"
  while :; do
    http_probe "$ip"
    now="$(date +%s)"
    log "HTTP probe http://$ip/ -> $LAST_HTTP_CODE (elapsed $((now-start))s / ${HTTP_TIMEOUT}s)"
    if [[ "$LAST_HTTP_CODE" == "200" || "$LAST_HTTP_CODE" == "302" ]]; then
      if printf '%s' "$LAST_HTTP_BODY" | grep -qi wordpress; then
        log "WordPress site responds (installer page). Body starts: $(printf '%s' "$LAST_HTTP_BODY" | head -c 120)"
        return 0
      fi
      warn "HTTP $LAST_HTTP_CODE but the body does not mention WordPress yet - the app may still be starting."
    fi
    if [[ $((now-start)) -ge "$HTTP_TIMEOUT" ]]; then
      warn "Timeout waiting for the WordPress site. Diagnostics:"
      warn "  last HTTP code: $LAST_HTTP_CODE; body snippet: $(printf '%s' "$LAST_HTTP_BODY" | head -c 200)"
      kubectl get pods -o wide 2>/dev/null | sed 's/^/  /' || true
      kubectl describe pod -l app=wordpress 2>/dev/null | tail -n 30 | sed 's/^/  /' || true
      kubectl logs -l app=wordpress -c wordpress --tail=20 2>/dev/null | sed 's/^/  wordpress log: /' || true
      kubectl logs -l app=wordpress -c cloudsql-proxy --tail=20 2>/dev/null | sed 's/^/  cloudsql-proxy log: /' || true
      kubectl get service wordpress -o yaml 2>/dev/null | sed 's/^/  /' || true
      return 1
    fi
    sleep "$POLL_INTERVAL"
  done
}

# ---------- Tasks 1-2: VPCs and subnets ----------
ensure_network() { # ensure_network <name>
  local name="$1"
  if gcloud compute networks describe "$name" --project="$PROJECT_ID" >/dev/null 2>&1; then
    log "Network $name already exists - skipping create."
  else
    log "Creating network $name (custom subnet mode)..."
    gcloud compute networks create "$name" --project="$PROJECT_ID" --subnet-mode=custom \
      || die "Failed to create network $name."
  fi
  gcloud compute networks describe "$name" --project="$PROJECT_ID" \
    --format='value(name,subnetMode)' 2>/dev/null | sed 's/^/  read-back network: /' || true
}

ensure_subnet() { # ensure_subnet <name> <network> <cidr>
  local name="$1" network="$2" cidr="$3" existing_cidr existing_net
  if gcloud compute networks subnets describe "$name" --region="$REGION" --project="$PROJECT_ID" >/dev/null 2>&1; then
    existing_cidr="$(gcloud compute networks subnets describe "$name" --region="$REGION" --project="$PROJECT_ID" --format='value(ipCidrRange)' 2>/dev/null || true)"
    existing_net="$(gcloud compute networks subnets describe "$name" --region="$REGION" --project="$PROJECT_ID" --format='value(network.basename())' 2>/dev/null || true)"
    if [[ "$existing_cidr" == "$cidr" && "$existing_net" == "$network" ]]; then
      log "Subnet $name already exists with the correct CIDR/network - skipping."
    else
      die "Subnet $name exists but differs (CIDR $existing_cidr on $existing_net; lab needs $cidr on $network). Subnet CIDRs cannot be shrunk - delete that subnet in the Console and rerun."
    fi
  else
    log "Creating subnet $name ($cidr) on $network in $REGION..."
    gcloud compute networks subnets create "$name" --project="$PROJECT_ID" \
      --network="$network" --region="$REGION" --range="$cidr" \
      || die "Failed to create subnet $name."
  fi
  gcloud compute networks subnets describe "$name" --region="$REGION" --project="$PROJECT_ID" \
    --format='value(name,network.basename(),ipCidrRange,region.basename())' 2>/dev/null | sed 's/^/  read-back subnet: /' || true
}

task1_dev_vpc() {
  log "=== Task 1: create development VPC manually ==="
  ensure_network "$DEV_VPC"
  ensure_subnet "$DEV_WP_SUBNET" "$DEV_VPC" "$DEV_WP_CIDR"
  ensure_subnet "$DEV_MGMT_SUBNET" "$DEV_VPC" "$DEV_MGMT_CIDR"
}

task2_prod_vpc() {
  log "=== Task 2: create production VPC manually ==="
  ensure_network "$PROD_VPC"
  ensure_subnet "$PROD_WP_SUBNET" "$PROD_VPC" "$PROD_WP_CIDR"
  ensure_subnet "$PROD_MGMT_SUBNET" "$PROD_VPC" "$PROD_MGMT_CIDR"
}

# ---------- Task 3: bastion ----------
ensure_fw_ssh() { # ensure_fw_ssh <name> <network>
  local name="$1" network="$2"
  if gcloud compute firewall-rules describe "$name" --project="$PROJECT_ID" >/dev/null 2>&1; then
    log "Firewall rule $name already exists - skipping create."
  else
    log "Creating firewall rule $name (tcp:22 from 0.0.0.0/0, tag $BASTION_TAG, network $network)..."
    gcloud compute firewall-rules create "$name" --project="$PROJECT_ID" \
      --network="$network" --direction=INGRESS --action=ALLOW \
      --allow=tcp:22 --source-ranges=0.0.0.0/0 --target-tags="$BASTION_TAG" \
      || die "Failed to create firewall rule $name."
  fi
  gcloud compute firewall-rules describe "$name" --project="$PROJECT_ID" \
    --format='value(name,network.basename(),sourceRanges.list(),targetTags.list())' 2>/dev/null | sed 's/^/  read-back firewall: /' || true
}

task3_bastion() {
  log "=== Task 3: create bastion host (two NICs) ==="
  if gcloud compute instances describe "$BASTION_NAME" --zone="$ZONE" --project="$PROJECT_ID" >/dev/null 2>&1; then
    local subnets
    subnets="$(gcloud compute instances describe "$BASTION_NAME" --zone="$ZONE" --project="$PROJECT_ID" \
      --format='value(networkInterfaces[].subnetwork.basename().list())' 2>/dev/null || true)"
    log "Bastion already exists; its subnets: $subnets"
    if printf '%s' "$subnets" | grep -q "$DEV_MGMT_SUBNET" && printf '%s' "$subnets" | grep -q "$PROD_MGMT_SUBNET"; then
      log "Bastion already has both required NICs - skipping create."
    else
      die "Bastion exists but is not connected to both $DEV_MGMT_SUBNET and $PROD_MGMT_SUBNET (found: $subnets). NICs cannot be added to a running design here - delete the bastion in the Console and rerun."
    fi
  else
    log "Creating bastion ($BASTION_MACHINE_TYPE) with NICs on $DEV_MGMT_SUBNET and $PROD_MGMT_SUBNET..."
    gcloud compute instances create "$BASTION_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
      --machine-type="$BASTION_MACHINE_TYPE" --tags="$BASTION_TAG" \
      --network-interface="network=$DEV_VPC,subnet=$DEV_MGMT_SUBNET" \
      --network-interface="network=$PROD_VPC,subnet=$PROD_MGMT_SUBNET" \
      || die "Failed to create bastion."
  fi
  ensure_fw_ssh "$FW_SSH_DEV" "$DEV_VPC"
  ensure_fw_ssh "$FW_SSH_PROD" "$PROD_VPC"
  poll_until "bastion status" "$RUNNING_TIMEOUT" fetch_instance_status_bastion RUNNING \
    || die "Bastion did not reach RUNNING."
  gcloud compute instances describe "$BASTION_NAME" --zone="$ZONE" --project="$PROJECT_ID" \
    --format='value(name,status,networkInterfaces[].subnetwork.basename().list())' 2>/dev/null | sed 's/^/  read-back bastion: /' || true
  poll_bastion_ssh || die "Bastion is RUNNING but SSH does not work yet. See diagnostics above; rerun after a minute (resume-safe)."
}

fetch_instance_status_bastion() { fetch_instance_status "$BASTION_NAME" "$ZONE"; }

# ---------- Task 4: Cloud SQL ----------
task4_sql() {
  log "=== Task 4: create and configure Cloud SQL instance ==="
  if gcloud sql instances describe "$SQL_INSTANCE" --project="$PROJECT_ID" >/dev/null 2>&1; then
    log "Cloud SQL instance $SQL_INSTANCE already exists - skipping create."
  else
    log "Creating MySQL Cloud SQL instance $SQL_INSTANCE in $REGION..."
    if ! gcloud sql instances create "$SQL_INSTANCE" --project="$PROJECT_ID" \
        --database-version=MYSQL_8_0 --region="$REGION" --tier=db-n1-standard-1 \
        --root-password="$SQL_PASSWORD" 2>/tmp/gsp321-sql-create.log; then
      warn "Create with MYSQL_8_0 failed (see /tmp/gsp321-sql-create.log) - retrying with the default MySQL version..."
      tail -n 5 /tmp/gsp321-sql-create.log | sed 's/^/  /' || true
      gcloud sql instances create "$SQL_INSTANCE" --project="$PROJECT_ID" \
        --region="$REGION" --tier=db-n1-standard-1 --root-password="$SQL_PASSWORD" \
        || die "Failed to create Cloud SQL instance $SQL_INSTANCE."
    fi
  fi
  poll_until "Cloud SQL $SQL_INSTANCE state" "$SQL_TIMEOUT" fetch_sql_state RUNNABLE || {
    warn "Diagnostics:"
    gcloud sql instances describe "$SQL_INSTANCE" --project="$PROJECT_ID" 2>/dev/null | tail -n 30 | sed 's/^/  /' || true
    gcloud sql operations list --instance="$SQL_INSTANCE" --project="$PROJECT_ID" --limit=5 2>/dev/null | sed 's/^/  /' || true
    die "Cloud SQL instance did not reach RUNNABLE. See diagnostics above; rerun (resume-safe)."
  }
  CONNECTION_NAME="$(gcloud sql instances describe "$SQL_INSTANCE" --project="$PROJECT_ID" --format='value(connectionName)' 2>/dev/null || true)"
  log "Cloud SQL connection name: $CONNECTION_NAME"

  if gcloud sql databases describe "$SQL_DATABASE" --instance="$SQL_INSTANCE" --project="$PROJECT_ID" >/dev/null 2>&1; then
    log "Database $SQL_DATABASE already exists - skipping create."
  else
    log "Creating database $SQL_DATABASE (equivalent of: CREATE DATABASE $SQL_DATABASE;)..."
    gcloud sql databases create "$SQL_DATABASE" --instance="$SQL_INSTANCE" --project="$PROJECT_ID" \
      || die "Failed to create database $SQL_DATABASE."
  fi

  local user_exists
  user_exists="$(gcloud sql users list --instance="$SQL_INSTANCE" --project="$PROJECT_ID" \
    --filter="name=$SQL_USER" --format='value(name,host)' 2>/dev/null || true)"
  if printf '%s' "$user_exists" | grep -q "$SQL_USER"; then
    log "SQL user $SQL_USER already exists - resetting its password to the lab value..."
    gcloud sql users set-password "$SQL_USER" --instance="$SQL_INSTANCE" --project="$PROJECT_ID" \
      --host='%' --password="$SQL_PASSWORD" \
      || warn "set-password for $SQL_USER failed; if WordPress cannot connect, reset it in the Console."
  else
    log "Creating SQL user $SQL_USER@% (equivalent of the lab CREATE USER + GRANT statements)..."
    gcloud sql users create "$SQL_USER" --instance="$SQL_INSTANCE" --project="$PROJECT_ID" \
      --host='%' --password="$SQL_PASSWORD" \
      || die "Failed to create SQL user $SQL_USER."
  fi
  log "Read-back - databases and users on $SQL_INSTANCE:"
  gcloud sql databases list --instance="$SQL_INSTANCE" --project="$PROJECT_ID" --format='value(name)' 2>/dev/null | sed 's/^/  database: /' || true
  gcloud sql users list --instance="$SQL_INSTANCE" --project="$PROJECT_ID" --format='value(name,host)' 2>/dev/null | sed 's/^/  user: /' || true
}

# ---------- Task 5: GKE cluster ----------
task5_cluster() {
  log "=== Task 5: create Kubernetes cluster ==="
  if gcloud container clusters describe "$CLUSTER_NAME" --zone="$ZONE" --project="$PROJECT_ID" >/dev/null 2>&1; then
    log "Cluster $CLUSTER_NAME already exists - skipping create."
  else
    local -a args=(--project="$PROJECT_ID" --zone="$ZONE" --network="$DEV_VPC"
      --subnetwork="$DEV_WP_SUBNET" --machine-type="$CLUSTER_MACHINE_TYPE"
      --num-nodes="$CLUSTER_NODES")
    if help_contains "--enable-ip-alias" container clusters create; then
      args+=(--enable-ip-alias)
      log "CLI supports --enable-ip-alias - creating a VPC-native cluster (GKE allocates secondary ranges on $DEV_WP_SUBNET)."
    fi
    log "Creating cluster $CLUSTER_NAME ($CLUSTER_NODES x $CLUSTER_MACHINE_TYPE) in $DEV_WP_SUBNET, zone $ZONE..."
    gcloud container clusters create "$CLUSTER_NAME" "${args[@]}" \
      || die "Failed to create cluster $CLUSTER_NAME."
  fi
  poll_until "cluster $CLUSTER_NAME status" "$CLUSTER_TIMEOUT" fetch_cluster_status RUNNING || {
    warn "Diagnostics:"
    gcloud container clusters describe "$CLUSTER_NAME" --zone="$ZONE" --project="$PROJECT_ID" 2>/dev/null | tail -n 30 | sed 's/^/  /' || true
    die "Cluster did not reach RUNNING. See diagnostics above; rerun (resume-safe)."
  }
  gcloud container clusters get-credentials "$CLUSTER_NAME" --zone="$ZONE" --project="$PROJECT_ID" \
    || die "Could not get cluster credentials."
  log "Read-back - cluster nodes:"
  kubectl get nodes 2>/dev/null | sed 's/^/  /' || warn "kubectl get nodes returned nothing yet."
}

# ---------- Task 6: prepare the cluster ----------
task6_prepare() {
  log "=== Task 6: prepare the Kubernetes cluster ==="
  WORKDIR="$HOME/gsp321-wp-k8s"
  mkdir -p "$WORKDIR"
  log "Working directory: $WORKDIR"
  if [[ -f "$WORKDIR/wp-env.yaml" && -f "$WORKDIR/wp-deployment.yaml" && -f "$WORKDIR/wp-service.yaml" ]]; then
    log "WordPress files already downloaded - skipping copy."
  else
    log "Copying files from $WP_BUCKET ..."
    if command -v gsutil >/dev/null 2>&1; then
      gsutil -m cp -r "$WP_BUCKET/*" "$WORKDIR/" || die "gsutil copy from $WP_BUCKET failed."
    else
      warn "gsutil missing - using gcloud storage cp route."
      gcloud storage cp -r "$WP_BUCKET/*" "$WORKDIR/" || die "gcloud storage copy from $WP_BUCKET failed."
    fi
  fi
  local f
  for f in wp-env.yaml wp-deployment.yaml wp-service.yaml; do
    [[ -f "$WORKDIR/$f" ]] || die "Expected file $f not found in $WORKDIR after copying $WP_BUCKET. Files present: $(ls "$WORKDIR" 2>/dev/null | tr '\n' ' ')"
  done
  log "Supplied wp-env.yaml (before patching secrets):"
  sed 's/^/  /' "$WORKDIR/wp-env.yaml"

  log "Setting username=$SQL_USER and the lab password in wp-env.yaml..."
  if command -v python3 >/dev/null 2>&1; then
    WP_USER="$SQL_USER" WP_PASS="$SQL_PASSWORD" python3 - "$WORKDIR/wp-env.yaml" <<'PYEOF' || die "Failed to patch wp-env.yaml."
import os, re, sys
path = sys.argv[1]
text = open(path).read()
user = os.environ["WP_USER"]; pw = os.environ["WP_PASS"]
text = text.replace("YOUR_USERNAME", user).replace("YOUR_PASSWORD", pw)
text = re.sub(r"(?m)^(\s*username:\s*).*$", r"\g<1>" + user, text)
text = re.sub(r"(?m)^(\s*password:\s*).*$", r"\g<1>" + pw, text)
open(path, "w").write(text)
print("patched wp-env.yaml: username set, password set (value not printed)")
PYEOF
  else
    warn "python3 not found - patching wp-env.yaml with sed."
    sed -i "s/YOUR_USERNAME/$SQL_USER/g; s/YOUR_PASSWORD/$SQL_PASSWORD/g" "$WORKDIR/wp-env.yaml"
    sed -i "s/^\( *username:\).*/\1 $SQL_USER/; s/^\( *password:\).*/\1 $SQL_PASSWORD/" "$WORKDIR/wp-env.yaml"
  fi
  grep -n "username:" "$WORKDIR/wp-env.yaml" | sed 's/^/  read-back: /' || true
  if grep -q "YOUR_" "$WORKDIR/wp-env.yaml"; then
    die "wp-env.yaml still contains a YOUR_ placeholder after patching. Inspect $WORKDIR/wp-env.yaml."
  fi

  log "Applying wp-env.yaml (secrets + volume)..."
  kubectl apply -f "$WORKDIR/wp-env.yaml" || die "kubectl apply wp-env.yaml failed."
  log "Read-back - secrets and PVC:"
  kubectl get secrets 2>/dev/null | sed 's/^/  /' || true
  kubectl get pvc 2>/dev/null | sed 's/^/  /' || true
  local pvc_status
  pvc_status="$(kubectl get pvc wordpress-volumeclaim -o jsonpath='{.status.phase}' 2>/dev/null || true)"
  if [[ "$pvc_status" == "Bound" ]]; then
    log "PVC wordpress-volumeclaim is Bound."
  else
    warn "PVC wordpress-volumeclaim is '$pvc_status' (it usually binds once the WordPress pod starts in Task 7)."
  fi

  if kubectl get secret cloudsql-instance-credentials >/dev/null 2>&1; then
    log "Secret cloudsql-instance-credentials already exists - skipping key creation."
  else
    local sa_email="$SA_NAME@$PROJECT_ID.iam.gserviceaccount.com"
    gcloud iam service-accounts describe "$sa_email" --project="$PROJECT_ID" >/dev/null 2>&1 \
      || die "Service account $sa_email not found. The lab pre-creates it - check the project."
    log "Creating a key for $sa_email and storing it as secret cloudsql-instance-credentials..."
    gcloud iam service-accounts keys create "$WORKDIR/key.json" --iam-account="$sa_email" --project="$PROJECT_ID" \
      || die "Failed to create the service account key."
    chmod 600 "$WORKDIR/key.json" 2>/dev/null || true
    kubectl create secret generic cloudsql-instance-credentials --from-file="key.json=$WORKDIR/key.json" \
      --dry-run=client -o yaml | kubectl apply -f - \
      || die "Failed to create secret cloudsql-instance-credentials."
    rm -f "$WORKDIR/key.json"
    log "Local key.json deleted after storing it in the cluster secret."
  fi
  kubectl get secret cloudsql-instance-credentials -o jsonpath='{.metadata.name}{" keys: "}{.data}' 2>/dev/null | sed 's/^/  read-back secret: /' || true
  echo
}

# ---------- Task 7: WordPress deployment ----------
task7_wordpress() {
  log "=== Task 7: create a WordPress deployment ==="
  [[ -n "$CONNECTION_NAME" ]] || CONNECTION_NAME="$(gcloud sql instances describe "$SQL_INSTANCE" --project="$PROJECT_ID" --format='value(connectionName)' 2>/dev/null || true)"
  [[ -n "$CONNECTION_NAME" ]] || die "Could not read the Cloud SQL connection name for $SQL_INSTANCE."
  log "Replacing YOUR_SQL_INSTANCE with $CONNECTION_NAME in wp-deployment.yaml..."
  sed -i "s/YOUR_SQL_INSTANCE/$CONNECTION_NAME/g" "$WORKDIR/wp-deployment.yaml"
  if grep -q "YOUR_" "$WORKDIR/wp-deployment.yaml"; then
    die "wp-deployment.yaml still contains a YOUR_ placeholder: $(grep -o 'YOUR_[A-Z_]*' "$WORKDIR/wp-deployment.yaml" | sort -u | tr '\n' ' ')"
  fi
  grep -n "instances=" "$WORKDIR/wp-deployment.yaml" | sed 's/^/  read-back: /' || grep -n "$CONNECTION_NAME" "$WORKDIR/wp-deployment.yaml" | sed 's/^/  read-back: /' || true

  log "Applying wp-deployment.yaml and wp-service.yaml..."
  kubectl apply -f "$WORKDIR/wp-deployment.yaml" || die "kubectl apply wp-deployment.yaml failed."
  kubectl apply -f "$WORKDIR/wp-service.yaml" || die "kubectl apply wp-service.yaml failed."

  log "Waiting for the wordpress rollout (timeout ${ROLLOUT_TIMEOUT}s)..."
  if ! kubectl rollout status deployment/wordpress --timeout="${ROLLOUT_TIMEOUT}s"; then
    warn "Rollout did not complete in time. Diagnostics:"
    kubectl get pods -o wide 2>/dev/null | sed 's/^/  /' || true
    kubectl describe pod -l app=wordpress 2>/dev/null | tail -n 40 | sed 's/^/  /' || true
    kubectl logs -l app=wordpress -c cloudsql-proxy --tail=20 2>/dev/null | sed 's/^/  cloudsql-proxy log: /' || true
    die "WordPress rollout failed. See diagnostics above; fix and rerun (resume-safe)."
  fi

  local start now
  start="$(date +%s)"
  LB_IP=""
  while [[ -z "$LB_IP" ]]; do
    LB_IP="$(fetch_lb_ip)"
    now="$(date +%s)"
    [[ -n "$LB_IP" ]] && break
    log "Waiting for the LoadBalancer IP (elapsed $((now-start))s / ${LB_TIMEOUT}s)..."
    if [[ $((now-start)) -ge "$LB_TIMEOUT" ]]; then
      kubectl get service wordpress -o yaml 2>/dev/null | sed 's/^/  /' || true
      die "LoadBalancer IP was not assigned in time. See the service state above; rerun (resume-safe)."
    fi
    sleep "$POLL_INTERVAL"
  done
  log "WordPress LoadBalancer IP: $LB_IP"
  poll_wordpress_http "$LB_IP" \
    || die "WordPress site is not serving yet. See diagnostics above; rerun (resume-safe)."
  log "Visit http://$LB_IP/ - you should see the WordPress installer. The dev team completes the install; do not install it yourself."
}

# ---------- Task 8: uptime check ----------
uptime_exists_for_host() { # uptime_exists_for_host <host>
  local host="$1" list
  list="$(rest_request GET "https://monitoring.googleapis.com/v3/projects/$PROJECT_ID/uptimeCheckConfigs" 2>/dev/null || true)"
  printf '%s' "$list" | grep -q "\"host\": \"$host\"" || printf '%s' "$list" | grep -q "\"host\":\"$host\""
}

task8_uptime() {
  log "=== Task 8: enable monitoring (uptime check) ==="
  [[ -n "$LB_IP" ]] || LB_IP="$(fetch_lb_ip)"
  [[ -n "$LB_IP" ]] || die "No LoadBalancer IP available for the uptime check. Finish Task 7 first."
  if uptime_exists_for_host "$LB_IP"; then
    log "An uptime check for host $LB_IP already exists - skipping create."
    return 0
  fi
  local created=0
  if have_subcommand monitoring uptime create; then
    log "Trying the CLI route: gcloud monitoring uptime create http ..."
    if gcloud monitoring uptime create http wordpress-uptime-check --project="$PROJECT_ID" \
        --resource-labels="host=$LB_IP,project_id=$PROJECT_ID" --path="/" 2>/tmp/gsp321-uptime.log; then
      created=1
      log "Uptime check created via the CLI."
    else
      warn "CLI uptime create failed (syntax varies by CLI version) - falling back to the Monitoring REST API. CLI error:"
      tail -n 5 /tmp/gsp321-uptime.log | sed 's/^/  /' || true
    fi
  else
    warn "gcloud monitoring uptime create not available - using the Monitoring REST API route."
  fi
  if [[ "$created" != "1" ]]; then
    log "Creating the uptime check via REST: POST monitoring.googleapis.com/v3/projects/$PROJECT_ID/uptimeCheckConfigs (host $LB_IP, path /)..."
    local resp
    resp="$(rest_request POST "https://monitoring.googleapis.com/v3/projects/$PROJECT_ID/uptimeCheckConfigs" \
      "{\"displayName\":\"$UPTIME_DISPLAY_NAME\",\"monitoredResource\":{\"type\":\"uptime_url\",\"labels\":{\"host\":\"$LB_IP\",\"project_id\":\"$PROJECT_ID\"}},\"httpCheck\":{\"path\":\"/\",\"port\":80},\"period\":\"60s\",\"timeout\":\"10s\"}" 2>/dev/null || true)"
    if printf '%s' "$resp" | grep -q uptimeCheckConfigs; then
      created=1
      log "Uptime check created via REST."
    else
      warn "REST uptime create did not confirm. Response: $(printf '%s' "$resp" | head -c 300)"
    fi
  fi
  if [[ "$created" != "1" ]]; then
    warn "Automatic uptime check creation failed. Manual step (the script pauses here):"
    warn "  1. Open Monitoring > Uptime checks > Create uptime check"
    warn "  2. Protocol HTTP, Resource type URL, Hostname $LB_IP, Path /, Title: $UPTIME_DISPLAY_NAME"
    warn "  3. Create it, then come back here."
    read -r -p "Press Enter after creating the uptime check in the Console (or Ctrl+C to stop): " _
    uptime_exists_for_host "$LB_IP" || die "Still no uptime check for $LB_IP. Create it in Monitoring > Uptime checks and rerun (resume-safe)."
  fi
  log "Read-back - uptime checks:"
  rest_request GET "https://monitoring.googleapis.com/v3/projects/$PROJECT_ID/uptimeCheckConfigs" 2>/dev/null \
    | grep -oE '"displayName": *"[^"]*"|"host": *"[^"]*"' | sed 's/^/  /' || true
}

# ---------- Task 9: additional engineer ----------
task9_engineer() {
  log "=== Task 9: provide access for an additional engineer ==="
  local current_account policy candidates candidate_count engineer=""
  current_account="$(gcloud config get-value account 2>/dev/null || true)"
  log "Current lab account: ${current_account:-unknown}"
  policy="$(gcloud projects get-iam-policy "$PROJECT_ID" --format=json 2>/dev/null || true)"
  [[ -n "$policy" ]] || die "Could not read the project IAM policy."
  candidates="$(printf '%s' "$policy" | CURRENT_ACCOUNT="$current_account" python3 -c '
import json, os, sys
cur = os.environ.get("CURRENT_ACCOUNT", "")
try:
    p = json.load(sys.stdin)
except Exception:
    p = {}
users = []
for b in p.get("bindings", []):
    for m in b.get("members", []):
        if m.startswith("user:"):
            email = m[5:]
            if email != cur and email not in users:
                users.append(email)
for u in users:
    print(u)
' 2>/dev/null || true)"
  candidate_count="$(printf '%s\n' "$candidates" | grep -c . || true)"
  if [[ "$candidate_count" == "1" ]]; then
    engineer="$(printf '%s\n' "$candidates" | head -n 1)"
    log "Auto-detected the additional engineer (the other lab user): $engineer"
  elif [[ "$candidate_count" -gt 1 ]]; then
    warn "Several other user accounts are on the project:"
    printf '%s\n' "$candidates" | sed 's/^/  candidate: /'
    local tries=0
    while [[ -z "$engineer" && "$tries" -lt 3 ]]; do
      read -r -p "Type the additional engineer's email (the second lab user, from the list above): " engineer
      printf '%s\n' "$candidates" | grep -qx "$engineer" || { warn "'$engineer' is not in the candidate list."; engineer=""; }
      tries=$((tries+1))
    done
  else
    warn "No other user account found in the IAM policy yet."
    local tries=0
    while [[ -z "$engineer" && "$tries" -lt 3 ]]; do
      read -r -p "Copy the second lab user email from your lab panel (Username 2): " engineer
      [[ "$engineer" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] || { warn "That does not look like an email address."; engineer=""; }
      tries=$((tries+1))
    done
  fi
  [[ -n "$engineer" ]] || die "No additional engineer email identified. Rerun and copy Username 2 from your lab panel."

  if printf '%s' "$policy" | ENGINEER="$engineer" python3 -c '
import json, os, sys
eng = "user:" + os.environ["ENGINEER"]
p = json.load(sys.stdin)
for b in p.get("bindings", []):
    if b.get("role") == "roles/monitoring.editor" and eng in b.get("members", []):
        sys.exit(0)
sys.exit(1)
' 2>/dev/null; then
    log "$engineer already has $ENGINEER_ROLE - skipping grant."
  else
    log "Granting $ENGINEER_ROLE to $engineer (with --condition=None, as the lab note requires)..."
    gcloud projects add-iam-policy-binding "$PROJECT_ID" \
      --member="user:$engineer" --role="$ENGINEER_ROLE" --condition=None \
      || die "Failed to grant $ENGINEER_ROLE to $engineer."
  fi
  log "Read-back - $ENGINEER_ROLE binding:"
  gcloud projects get-iam-policy "$PROJECT_ID" --format=json 2>/dev/null | python3 -c '
import json, sys
p = json.load(sys.stdin)
for b in p.get("bindings", []):
    if b.get("role") == "roles/monitoring.editor":
        print("  members:", ", ".join(b.get("members", [])))
' 2>/dev/null || warn "Could not read back the IAM binding."
}

main() {
  log "Starting GSP321 solution ($MARKER)"
  command -v gcloud >/dev/null 2>&1 || die "gcloud not found. Run this in Cloud Shell."
  command -v curl >/dev/null 2>&1 || die "curl not found. Run this in Cloud Shell."

  detect_project
  check_api compute.googleapis.com
  check_api container.googleapis.com
  check_api sqladmin.googleapis.com
  check_api monitoring.googleapis.com
  verify_cli_surface
  detect_region_zone

  task1_dev_vpc
  task2_prod_vpc
  task3_bastion
  task4_sql
  task5_cluster
  task6_prepare
  task7_wordpress
  task8_uptime
  task9_engineer

  log "=== All tasks configured and verified ==="
  log "WordPress site: http://$LB_IP/ (installer page - the dev team finishes the install)"
  log "Now click 'Check my progress' for Tasks 1-9 in the lab panel."
  log "Rerunning ./gsp321.sh is resume-safe: finished resources are verified and skipped."
}

if [[ "${GSP321_LIB_ONLY:-}" != "1" ]]; then
  main "$@"
fi
