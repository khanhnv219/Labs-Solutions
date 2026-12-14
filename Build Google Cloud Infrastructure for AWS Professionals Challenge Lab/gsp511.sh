#!/bin/bash
# GSP511 - Build Google Cloud Infrastructure for AWS Professionals: Challenge Lab
# Version marker: fix1-2026-12-14
# Lab: https://www.skills.google/focuses/60389?parent=catalog (course 687)
# Manual last updated 2026-11-18, lab last tested 2026-09-07 (checked 2026-12-14).
#
# Tasks 1-9, run straight through, resume-safe:
#   1-2. griffin-dev-vpc / griffin-prod-vpc (custom) + 2 subnets each + SSH firewalls
#   3.   Bastion griffin-bastion (e2-medium) with NICs in both mgmt subnets
#   4.   Cloud SQL MySQL griffin-dev-db + wordpress DB + wp_user (stormwind_rules)
#   5.   GKE griffin-dev (2 x e2-standard-4) in griffin-dev-wp
#   6.   wp-k8s files: wp-env.yaml secrets/volume + cloudsql-instance-credentials
#   7.   WordPress deployment + service; poll rollout, LB IP and HTTP installer
#   8.   Monitoring uptime check for the WordPress site (CLI or REST fallback)
#   9.   Grant roles/monitoring.editor to the second (additional engineer) user
#
# Fixed lab values are hardcoded. PROJECT_ID / REGION / ZONE are auto-detected
# (printed). Prompts are used only for panel values that cannot be detected
# (region/zone fallback, second-engineer email when IAM detection is ambiguous).

set -uo pipefail

MARKER="fix1-2026-12-14"
POLL_INTERVAL="${POLL_INTERVAL:-20}"
DEV_VPC="griffin-dev-vpc";  DEV_WP="griffin-dev-wp";    DEV_WP_RANGE="192.168.16.0/20"
DEV_MGMT="griffin-dev-mgmt"; DEV_MGMT_RANGE="192.168.32.0/20"
PROD_VPC="griffin-prod-vpc"; PROD_WP="griffin-prod-wp";  PROD_WP_RANGE="192.168.48.0/20"
PROD_MGMT="griffin-prod-mgmt"; PROD_MGMT_RANGE="192.168.64.0/20"
BASTION="griffin-bastion"
SQL_INSTANCE="griffin-dev-db"
CLUSTER="griffin-dev"
WP_USER="wp_user"; WP_PASSWORD="stormwind_rules"; WP_DB="wordpress"

echo "=== GSP511 solution ${MARKER} ==="

log()  { echo "[gsp511] $*"; }
warn() { echo "[gsp511][WARN] $*" >&2; }
die()  { echo "[gsp511][ERROR] $*" >&2; exit 1; }

prompt_value() {
  local label="$1" regex="$2" value=""
  while true; do
    read -r -p "Enter ${label} (copy it from your lab panel/task text): " value
    if [[ "$value" =~ $regex ]]; then echo "$value"; return 0; fi
    warn "Value '${value}' does not look valid for ${label}; try again."
  done
}

ensure_api() {
  local api="$1"
  if gcloud services list --enabled --project="$PROJECT_ID" \
       --filter="config.name=${api}" --format="value(config.name)" 2>/dev/null | grep -qx "$api"; then
    log "API already enabled: ${api}"; return 0
  fi
  log "Enabling API: ${api}"
  if gcloud services enable "$api" --project="$PROJECT_ID" 2>/tmp/gsp511-api.err; then
    log "API enabled: ${api}"
  else
    warn "Could not enable ${api} (continuing; it may already work): $(tail -n 2 /tmp/gsp511-api.err 2>/dev/null)"
  fi
}

cli_has() {
  local cmd="$1" needle="${2:-}"
  if [ -n "$needle" ]; then $cmd --help 2>/dev/null | grep -q -- "$needle"; else $cmd --help >/dev/null 2>&1; fi
}

# ---------- project / region / zone ----------
PROJECT_ID="$(gcloud config get-value project 2>/dev/null || true)"
if [ -z "$PROJECT_ID" ] || [ "$PROJECT_ID" = "(unset)" ]; then
  PROJECT_ID="$(prompt_value 'Project ID' '^[a-z][a-z0-9-]{4,28}[a-z0-9]$')"
fi
export PROJECT_ID GOOGLE_CLOUD_PROJECT="$PROJECT_ID"
log "PROJECT_ID=${PROJECT_ID}"

REGION="$(gcloud config get-value compute/region 2>/dev/null || true)"
if [ -z "$REGION" ] || [ "$REGION" = "(unset)" ]; then
  REGION="$(prompt_value 'region (panel value, e.g. us-east1)' '^[a-z]+-[a-z]+[0-9]+[a-z]?$')"
fi
ZONE="$(gcloud config get-value compute/zone 2>/dev/null || true)"
if [ -z "$ZONE" ] || [ "$ZONE" = "(unset)" ]; then
  ZONE="$(prompt_value 'zone (panel value, e.g. us-east1-b)' '^[a-z]+-[a-z]+[0-9]+-[a-z]$')"
fi
export REGION ZONE
log "REGION=${REGION} ZONE=${ZONE}"
gcloud config set compute/region "$REGION" >/dev/null 2>&1 || true
gcloud config set compute/zone "$ZONE" >/dev/null 2>&1 || true

# ---------- CLI capability checks ----------
cli_has "gcloud compute networks create" "--subnet-mode" && log "CLI route: gcloud compute networks available." || warn "gcloud compute networks flags differ; documented flags will still be tried."
cli_has "gcloud container clusters create" "--machine-type" && log "CLI route: gcloud container clusters available." || warn "gcloud container clusters flags differ; documented flags will still be tried."
cli_has "gcloud sql instances create" "--database-version" && log "CLI route: gcloud sql instances available." || warn "gcloud sql flags differ; documented flags will still be tried."
if cli_has "gcloud monitoring uptime create"; then
  UPTIME_ROUTE="cli"; log "CLI route: gcloud monitoring uptime create available."
else
  UPTIME_ROUTE="rest"; log "CLI route: gcloud monitoring uptime create NOT available; Task 8 will use the Monitoring REST API fallback."
fi
if command -v kubectl >/dev/null 2>&1; then
  log "kubectl found: $(command -v kubectl)"
else
  warn "kubectl not found; trying gcloud components install kubectl."
  gcloud components install kubectl -q || die "kubectl is required for Tasks 6-7 and could not be installed."
fi

for api in compute.googleapis.com container.googleapis.com sqladmin.googleapis.com \
           monitoring.googleapis.com iam.googleapis.com servicenetworking.googleapis.com; do
  ensure_api "$api"
done

# ---------- Tasks 1-2: VPCs + subnets + SSH firewalls ----------
ensure_vpc() {
  local vpc="$1" wp="$2" wp_range="$3" mgmt="$4" mgmt_range="$5"
  if gcloud compute networks describe "$vpc" --format="value(name)" >/dev/null 2>&1; then
    log "Resume: VPC already exists: ${vpc}"
  else
    log "Creating VPC ${vpc} (custom subnet mode)"
    gcloud compute networks create "$vpc" --subnet-mode=custom --project="$PROJECT_ID" \
      || die "VPC creation failed: ${vpc}"
  fi
  local subnet range existing
  for pair in "${wp}:${wp_range}" "${mgmt}:${mgmt_range}"; do
    subnet="${pair%%:*}"; range="${pair##*:}"
    existing="$(gcloud compute networks subnets describe "$subnet" --region="$REGION" --format="value(ipCidrRange)" 2>/dev/null || true)"
    if [ -n "$existing" ]; then
      if [ "$existing" = "$range" ]; then
        log "Resume: subnet ${subnet} already exists with ${range}."
      else
        die "Subnet ${subnet} exists with range ${existing}, expected ${range}. Fix it in the console (delete/recreate would break later checks) and re-run."
      fi
    else
      log "Creating subnet ${subnet} ${range} in ${REGION}"
      gcloud compute networks subnets create "$subnet" --network="$vpc" \
        --region="$REGION" --range="$range" --project="$PROJECT_ID" \
        || die "Subnet creation failed: ${subnet}"
    fi
  done
  local fw="${vpc}-allow-ssh"
  if gcloud compute firewall-rules describe "$fw" --format="value(name)" >/dev/null 2>&1; then
    log "Resume: firewall already exists: ${fw}"
  else
    log "Creating firewall ${fw} (tcp:22 to tag 'bastion')"
    gcloud compute firewall-rules create "$fw" --network="$vpc" \
      --allow=tcp:22 --source-ranges=0.0.0.0/0 --target-tags=bastion \
      --project="$PROJECT_ID" || die "Firewall creation failed: ${fw}"
  fi
  gcloud compute networks subnets list --network="$vpc" --format="table(name,region,ipCidrRange)" | sed 's/^/    /'
}

log "--- Task 1: development VPC ---"
ensure_vpc "$DEV_VPC" "$DEV_WP" "$DEV_WP_RANGE" "$DEV_MGMT" "$DEV_MGMT_RANGE"
echo ">>> Task 1 ready: click 'Check my progress' for 'Create development VPC manually'."
log "--- Task 2: production VPC ---"
ensure_vpc "$PROD_VPC" "$PROD_WP" "$PROD_WP_RANGE" "$PROD_MGMT" "$PROD_MGMT_RANGE"
echo ">>> Task 2 ready: click 'Check my progress' for 'Create production VPC manually'."

# ---------- Task 3: bastion ----------
log "--- Task 3: bastion host ${BASTION} ---"
get_instance_status() {
  gcloud compute instances describe "$BASTION" --zone="$ZONE" --format="value(status)" 2>/dev/null || echo "NOT_FOUND"
}
poll_instance_running() {
  local max_attempts="${1:-30}" attempt=1 status=""
  while [ "$attempt" -le "$max_attempts" ]; do
    status="$(get_instance_status)"
    log "Bastion status poll ${attempt}/${max_attempts}: ${status}"
    [ "$status" = "RUNNING" ] && return 0
    sleep "$POLL_INTERVAL"; attempt=$((attempt+1))
  done
  warn "Bastion did not reach RUNNING. Diagnostics:"
  gcloud compute instances describe "$BASTION" --zone="$ZONE" 2>&1 | head -n 60
  return 1
}
if [ "$(get_instance_status)" != "NOT_FOUND" ]; then
  log "Resume: bastion already exists; validating NICs."
  gcloud compute instances describe "$BASTION" --zone="$ZONE" \
    --format="value(networkInterfaces[].subnetwork)" | sed 's/^/    NIC subnets: /'
else
  log "Creating bastion ${BASTION} (e2-medium, ${ZONE}, NICs: ${DEV_MGMT} + ${PROD_MGMT})"
  gcloud compute instances create "$BASTION" \
    --zone="$ZONE" --machine-type=e2-medium \
    --image-family=debian-12 --image-project=debian-cloud \
    --network-interface="subnet=${DEV_MGMT}" \
    --network-interface="subnet=${PROD_MGMT},no-address" \
    --tags=bastion --project="$PROJECT_ID" \
    || die "Bastion creation failed."
fi
poll_instance_running 30 || die "Bastion is not RUNNING; see diagnostics above."
BASTION_IP="$(gcloud compute instances describe "$BASTION" --zone="$ZONE" --format="value(networkInterfaces[0].accessConfigs[0].natIP)" 2>/dev/null || true)"
log "Bastion external IP: ${BASTION_IP:-none}"
log "Testing SSH (bounded, non-interactive)..."
if timeout 120 gcloud compute ssh "$BASTION" --zone="$ZONE" --command="echo bastion-ssh-ok; hostname" \
     --ssh-flag="-o StrictHostKeyChecking=no" --ssh-flag="-o BatchMode=yes" 2>/tmp/gsp511-ssh.err | tee /tmp/gsp511-ssh.out | grep -q "bastion-ssh-ok"; then
  log "SSH test passed."
else
  warn "SSH test did not confirm yet (instance may still be booting SSH): $(tail -n 3 /tmp/gsp511-ssh.err 2>/dev/null). The NIC/firewall setup above is what the checker needs; retry SSH in a minute."
fi
echo ">>> Task 3 ready: click 'Check my progress' for 'Create bastion host'."

# ---------- Task 4: Cloud SQL ----------
log "--- Task 4: Cloud SQL ${SQL_INSTANCE} ---"
get_sql_state() {
  gcloud sql instances describe "$SQL_INSTANCE" --format="value(state)" 2>/dev/null || echo "NOT_FOUND"
}
poll_sql_runnable() {
  local max_attempts="${1:-45}" attempt=1 state=""
  while [ "$attempt" -le "$max_attempts" ]; do
    state="$(get_sql_state)"
    log "Cloud SQL state poll ${attempt}/${max_attempts}: ${state}"
    [ "$state" = "RUNNABLE" ] && return 0
    sleep "$POLL_INTERVAL"; attempt=$((attempt+1))
  done
  warn "Cloud SQL did not reach RUNNABLE. Diagnostics:"
  gcloud sql instances describe "$SQL_INSTANCE" 2>&1 | head -n 60
  gcloud sql operations list --instance="$SQL_INSTANCE" --limit=5 2>&1 | head -n 20
  return 1
}
if [ "$(get_sql_state)" != "NOT_FOUND" ]; then
  log "Resume: Cloud SQL instance already exists: ${SQL_INSTANCE}"
else
  log "Creating MySQL instance ${SQL_INSTANCE} in ${REGION} (MYSQL_8_0, db-n1-standard-1)"
  gcloud sql instances create "$SQL_INSTANCE" \
    --database-version=MYSQL_8_0 --tier=db-n1-standard-1 \
    --region="$REGION" --project="$PROJECT_ID" \
    || die "Cloud SQL creation failed."
fi
poll_sql_runnable 45 || die "Cloud SQL is not RUNNABLE; see diagnostics above."
SQL_CONNECTION="$(gcloud sql instances describe "$SQL_INSTANCE" --format="value(connectionName)")"
log "Instance connection name: ${SQL_CONNECTION}"

# Equivalent of the lab SQL (CREATE DATABASE / CREATE USER ...@% / GRANT) via
# the Cloud SQL Admin API; read back after each change.
if gcloud sql databases list --instance="$SQL_INSTANCE" --format="value(name)" 2>/dev/null | grep -qx "$WP_DB"; then
  log "Resume: database '${WP_DB}' already exists."
else
  gcloud sql databases create "$WP_DB" --instance="$SQL_INSTANCE" || die "Database creation failed."
fi
if gcloud sql users list --instance="$SQL_INSTANCE" --format="value(name)" 2>/dev/null | grep -qx "$WP_USER"; then
  log "Resume: user '${WP_USER}' already exists."
else
  gcloud sql users create "$WP_USER" --instance="$SQL_INSTANCE" --host="%" --password="$WP_PASSWORD" \
    || die "User creation failed."
fi
log "Databases:"; gcloud sql databases list --instance="$SQL_INSTANCE" --format="value(name)" | sed 's/^/    /'
log "Users:"; gcloud sql users list --instance="$SQL_INSTANCE" --format="table(name,host)" | sed 's/^/    /'
echo ">>> Task 4 ready: click 'Check my progress' for 'Create and configure Cloud SQL Instance'."

# ---------- Task 5: GKE cluster ----------
log "--- Task 5: GKE cluster ${CLUSTER} ---"
get_cluster_status() {
  gcloud container clusters describe "$CLUSTER" --zone="$ZONE" --format="value(status)" 2>/dev/null || echo "NOT_FOUND"
}
poll_cluster_running() {
  local max_attempts="${1:-45}" attempt=1 status=""
  while [ "$attempt" -le "$max_attempts" ]; do
    status="$(get_cluster_status)"
    log "Cluster status poll ${attempt}/${max_attempts}: ${status}"
    [ "$status" = "RUNNING" ] && return 0
    sleep "$POLL_INTERVAL"; attempt=$((attempt+1))
  done
  warn "Cluster did not reach RUNNING. Diagnostics:"
  gcloud container clusters describe "$CLUSTER" --zone="$ZONE" 2>&1 | head -n 60
  gcloud container operations list --zone="$ZONE" --limit=5 2>&1 | head -n 20
  return 1
}
if [ "$(get_cluster_status)" != "NOT_FOUND" ]; then
  log "Resume: cluster already exists: ${CLUSTER}"
else
  log "Creating cluster ${CLUSTER} (2 x e2-standard-4, ${DEV_WP}, ${ZONE})"
  gcloud container clusters create "$CLUSTER" \
    --zone="$ZONE" --num-nodes=2 --machine-type=e2-standard-4 \
    --network="$DEV_VPC" --subnetwork="$DEV_WP" --enable-ip-alias \
    --project="$PROJECT_ID" || die "Cluster creation failed."
fi
poll_cluster_running 45 || die "Cluster is not RUNNING; see diagnostics above."
gcloud container clusters get-credentials "$CLUSTER" --zone="$ZONE" --project="$PROJECT_ID" \
  || die "get-credentials failed."
kubectl get nodes -o wide | sed 's/^/    /'
echo ">>> Task 5 ready: click 'Check my progress' for 'Create Kubernetes cluster'."

# ---------- Task 6: prepare cluster ----------
log "--- Task 6: prepare Kubernetes cluster (wp-k8s) ---"
WPDIR="$HOME/wp-k8s"
mkdir -p "$WPDIR"
if [ -f "$WPDIR/wp-env.yaml" ] && [ -f "$WPDIR/wp-deployment.yaml" ] && [ -f "$WPDIR/wp-service.yaml" ]; then
  log "Resume: wp-k8s files already present in ${WPDIR}; skipping copy."
else
  log "Copying gs://spls/gsp511/wp-k8s/* to ${WPDIR}/"
  if ! gcloud storage cp -r "gs://spls/gsp511/wp-k8s/*" "$WPDIR/" 2>/tmp/gsp511-cp.err; then
    warn "gcloud storage cp failed, falling back to gsutil: $(tail -n 2 /tmp/gsp511-cp.err 2>/dev/null)"
    gsutil -m cp -r "gs://spls/gsp511/wp-k8s/*" "$WPDIR/" || die "Could not copy wp-k8s files."
  fi
fi
log "wp-k8s files:"; ls -1 "$WPDIR" | sed 's/^/    /'
for f in wp-env.yaml wp-deployment.yaml wp-service.yaml; do
  [ -f "$WPDIR/$f" ] || die "Expected file missing after copy: $WPDIR/$f (runtime list above shows what the lab actually provided)."
done
cd "$WPDIR" || die "Cannot cd to $WPDIR"

log "wp-env.yaml placeholders before edit:"
grep -ni "username\|password\|wp_user\|stormwind" wp-env.yaml | sed 's/^/    /' || true
sed -i \
  -e "s/YOUR_USERNAME/${WP_USER}/g" -e "s/YOUR_PASSWORD/${WP_PASSWORD}/g" \
  -e "s/<username>/${WP_USER}/g" -e "s/<password>/${WP_PASSWORD}/g" \
  -e "s/USERNAME/${WP_USER}/g" -e "s/PASSWORD/${WP_PASSWORD}/g" \
  wp-env.yaml
if grep -q "$WP_USER" wp-env.yaml && grep -q "$WP_PASSWORD" wp-env.yaml; then
  log "wp-env.yaml now contains username=${WP_USER} and the lab password."
else
  warn "Could not auto-fill wp-env.yaml credentials. File content:"
  cat wp-env.yaml
  echo "Manual step: edit wp-env.yaml so username=${WP_USER} and password=${WP_PASSWORD}, then press Enter to continue."
  read -r -p "Press Enter after editing wp-env.yaml: " _
  grep -q "$WP_USER" wp-env.yaml && grep -q "$WP_PASSWORD" wp-env.yaml \
    || die "wp-env.yaml still does not contain ${WP_USER}/${WP_PASSWORD}."
fi
kubectl apply -f wp-env.yaml || die "kubectl apply wp-env.yaml failed."
kubectl get secrets,pvc 2>/dev/null | sed 's/^/    /' || true

PROXY_SA="cloud-sql-proxy@${PROJECT_ID}.iam.gserviceaccount.com"
if gcloud iam service-accounts describe "$PROXY_SA" --format="value(email)" >/dev/null 2>&1; then
  log "Pre-provisioned service account confirmed: ${PROXY_SA}"
else
  die "Service account ${PROXY_SA} not found. The lab says it was already set up; list accounts with: gcloud iam service-accounts list"
fi
if kubectl get secret cloudsql-instance-credentials >/dev/null 2>&1; then
  log "Resume: secret cloudsql-instance-credentials already exists; skipping key creation."
else
  gcloud iam service-accounts keys create key.json --iam-account="$PROXY_SA" \
    || die "Service account key creation failed."
  kubectl create secret generic cloudsql-instance-credentials --from-file key.json \
    --dry-run=client -o yaml | kubectl apply -f - || die "Secret creation failed."
  rm -f key.json
  log "Secret cloudsql-instance-credentials created (local key.json removed)."
fi
echo ">>> Task 6 ready: click 'Check my progress' for 'Prepare the Kubernetes cluster'."

# ---------- Task 7: WordPress deployment ----------
log "--- Task 7: WordPress deployment ---"
if grep -q "YOUR_SQL_INSTANCE" wp-deployment.yaml; then
  sed -i "s/YOUR_SQL_INSTANCE/${SQL_CONNECTION}/g" wp-deployment.yaml
  log "Replaced YOUR_SQL_INSTANCE with ${SQL_CONNECTION}."
fi
grep -q "$SQL_CONNECTION" wp-deployment.yaml \
  || die "wp-deployment.yaml does not contain the connection name ${SQL_CONNECTION}; inspect the file and re-run."
kubectl apply -f wp-deployment.yaml || die "kubectl apply wp-deployment.yaml failed."
kubectl apply -f wp-service.yaml || die "kubectl apply wp-service.yaml failed."

get_lb_ip() {
  kubectl get svc -o jsonpath='{range .items[*]}{.status.loadBalancer.ingress[0].ip}{"\n"}{end}' 2>/dev/null | grep -v '^$' | head -n 1
}
get_http_code() {
  curl -s -o /dev/null -w "%{http_code}" --max-time 15 "http://$1/" 2>/dev/null || echo "000"
}
# WordPress installer answers 200 (or a redirect to install.php). A 403/404
# from the app still proves the LB reaches WordPress, but the checker wants
# the installer, so only 200/301/302 pass; diagnostics print on timeout.
poll_wordpress() {
  local max_attempts="${1:-40}" attempt=1 ip="" code=""
  while [ "$attempt" -le "$max_attempts" ]; do
    ip="$(get_lb_ip)"
    if [ -n "$ip" ]; then
      code="$(get_http_code "$ip")"
      log "WordPress poll ${attempt}/${max_attempts}: LB=${ip} HTTP=${code}"
      case "$code" in 200|301|302) LB_IP="$ip"; return 0;; esac
    else
      log "WordPress poll ${attempt}/${max_attempts}: LB IP not assigned yet"
    fi
    sleep "$POLL_INTERVAL"; attempt=$((attempt+1))
  done
  warn "WordPress installer did not answer 200/301/302. Diagnostics:"
  kubectl get pods,svc -o wide 2>&1 | head -n 30
  kubectl describe deployment 2>&1 | head -n 60
  local pod; pod="$(kubectl get pods -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
  [ -n "$pod" ] && kubectl logs "$pod" --tail=20 2>&1 | tail -n 25
  [ -n "$ip" ] && curl -s --max-time 15 "http://${ip}/" | head -c 800; echo
  return 1
}
log "Waiting for rollout..."
kubectl rollout status deployment --timeout=600s 2>&1 | tail -n 5 || warn "Rollout status did not confirm in time; continuing to HTTP poll."
LB_IP=""
poll_wordpress 40 || die "WordPress site is not serving the installer yet; see diagnostics above."
log "WordPress installer reachable at http://${LB_IP}/"
echo ">>> Task 7 ready: click 'Check my progress' for 'Create a WordPress deployment'."

# ---------- Task 8: uptime check ----------
log "--- Task 8: monitoring uptime check ---"
ACCESS_TOKEN="$(gcloud auth print-access-token 2>/dev/null || true)"
list_uptime_hosts() {
  curl -s -H "Authorization: Bearer ${ACCESS_TOKEN}" \
    "https://monitoring.googleapis.com/v3/projects/${PROJECT_ID}/uptimeCheckConfigs" | python3 -c '
import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    sys.exit(0)
for c in d.get("uptimeCheckConfigs",[]):
    labels=c.get("monitoredResource",{}).get("labels",{})
    print(c.get("displayName",""), labels.get("host",""))
'
}
if list_uptime_hosts | grep -q "$LB_IP"; then
  log "Resume: an uptime check already targets ${LB_IP}:"
  list_uptime_hosts | sed 's/^/    /'
else
  if [ "$UPTIME_ROUTE" = "cli" ]; then
    log "Creating uptime check via CLI for ${LB_IP}"
    gcloud monitoring uptime create "griffin-dev-wordpress-uptime" \
      --resource-type=uptime-url --resource-labels="host=${LB_IP},project_id=${PROJECT_ID}" \
      --protocol=http --port=80 --path="/" --period=5 --timeout=10 \
      --project="$PROJECT_ID" || warn "CLI uptime create failed; falling back to REST."
  fi
  if ! list_uptime_hosts | grep -q "$LB_IP"; then
    log "Creating uptime check via REST for ${LB_IP}"
    [ -n "$ACCESS_TOKEN" ] || die "No access token for Monitoring REST fallback."
    RESP="$(curl -s -X POST -H "Authorization: Bearer ${ACCESS_TOKEN}" -H "Content-Type: application/json" \
      -d "{\"displayName\":\"griffin-dev-wordpress-uptime\",\"monitoredResource\":{\"type\":\"uptime_url\",\"labels\":{\"host\":\"${LB_IP}\",\"project_id\":\"${PROJECT_ID}\"}},\"httpCheck\":{\"path\":\"/\",\"port\":80,\"useSsl\":false},\"period\":\"300s\",\"timeout\":\"10s\"}" \
      "https://monitoring.googleapis.com/v3/projects/${PROJECT_ID}/uptimeCheckConfigs")"
    printf '%s' "$RESP" | head -c 1000; echo
    list_uptime_hosts | grep -q "$LB_IP" || die "Uptime check creation could not be confirmed for ${LB_IP}."
  fi
  log "Uptime checks now:"; list_uptime_hosts | sed 's/^/    /'
fi
echo ">>> Task 8 ready: click 'Check my progress' for 'Enable monitoring'."

# ---------- Task 9: second engineer access ----------
log "--- Task 9: grant Monitoring Editor to the additional engineer ---"
CURRENT_ACCOUNT="$(gcloud config get-value account 2>/dev/null || true)"
log "Current account: ${CURRENT_ACCOUNT}"
CANDIDATES="$(gcloud projects get-iam-policy "$PROJECT_ID" --format=json 2>/dev/null | python3 -c '
import json,sys
users=set()
try:
    d=json.load(sys.stdin)
except Exception:
    sys.exit(0)
for b in d.get("bindings",[]):
    for m in b.get("members",[]):
        if m.startswith("user:"):
            users.add(m[5:])
for u in sorted(users):
    print(u)
' | grep -vx "$CURRENT_ACCOUNT" || true)"
CAND_COUNT="$(printf '%s\n' "$CANDIDATES" | grep -c . || true)"
log "Other user members found in project IAM: ${CAND_COUNT}"
printf '%s\n' "$CANDIDATES" | sed 's/^/    candidate: /'
if [ "$CAND_COUNT" = "1" ]; then
  ENGINEER="$CANDIDATES"
  log "Detected additional engineer: ${ENGINEER}"
else
  ENGINEER="$(prompt_value 'additional engineer email (second lab user, from the lab panel)' '^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$')"
fi
gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="user:${ENGINEER}" --role="roles/monitoring.editor" --condition=None \
  || die "IAM grant failed for ${ENGINEER}."
log "Readback (monitoring.editor members):"
gcloud projects get-iam-policy "$PROJECT_ID" --format=json | python3 -c '
import json,sys
d=json.load(sys.stdin)
for b in d.get("bindings",[]):
    if b.get("role")=="roles/monitoring.editor":
        print("    " + ", ".join(b.get("members",[])))
'
echo ">>> Task 9 ready: click 'Check my progress' for 'Provide access for an additional engineer'."
log "GSP511 ${MARKER} finished. PROJECT_ID=${PROJECT_ID} REGION=${REGION} ZONE=${ZONE} WP=http://${LB_IP}/ SQL=${SQL_CONNECTION}"
