#!/usr/bin/env bash
# GSP342 - Implement Cloud Security Fundamentals on Google Cloud: Challenge Lab
# Marker: fix1-2026-12-12
# Lab guide version: Manual Last Updated November 9, 2026 (skills.google GSP342)
# NOTE (current lab): custom role and service account are PRE-CREATED at lab
# startup. Do NOT run `gcloud iam roles create` or
# `gcloud iam service-accounts create`. Task 1/2 only review/verify them.
set -Eeuo pipefail

MARKER="fix1-2026-12-12"
echo "=== GSP342 solution marker: ${MARKER} ==="

err_trap() {
  local rc=$?
  echo "ERROR (exit ${rc}) at line ${BASH_LINENO[0]}: ${BASH_COMMAND}" >&2
  echo "Fix the cause above, then re-run this script (it is idempotent)." >&2
  exit "${rc}"
}
trap err_trap ERR

step() { echo; echo ">>> $*"; }
warn() { echo "WARNING: $*" >&2; }

# ---------------------------------------------------------------------------
# Inputs: auto-detect what Cloud Shell / the project already knows, prompt
# (read -p) only for Start-Lab values. Press Enter to accept a detected value.
# ---------------------------------------------------------------------------
PROJECT_ID="$(gcloud config get-value project 2>/dev/null || true)"
if [[ -z "${PROJECT_ID}" || "${PROJECT_ID}" == "(unset)" ]]; then
  read -r -p "Project ID: " PROJECT_ID
fi
[[ -n "${PROJECT_ID}" ]] || { echo "Project ID is required." >&2; exit 1; }
echo "Project: ${PROJECT_ID}"

# Zone/region: detect from the pre-created orca-jumphost instance if present.
DETECTED_ZONE="$(gcloud compute instances list --project="${PROJECT_ID}" \
  --filter="name=orca-jumphost" --format="value(zone)" 2>/dev/null | head -n1 || true)"
DETECTED_ZONE="${DETECTED_ZONE##*/}"
CFG_ZONE="$(gcloud config get-value compute/zone 2>/dev/null || true)"
[[ "${CFG_ZONE}" == "(unset)" ]] && CFG_ZONE=""
DEFAULT_ZONE="${DETECTED_ZONE:-${CFG_ZONE}}"
read -r -p "Zone [${DEFAULT_ZONE:-enter zone from lab panel}]: " ZONE
ZONE="${ZONE:-${DEFAULT_ZONE}}"
[[ -n "${ZONE}" ]] || { echo "Zone is required (see lab panel)." >&2; exit 1; }
REGION="${ZONE%-*}"
echo "Zone: ${ZONE}  Region: ${REGION}"

# Custom role: list project custom roles and pick the orca* one if unique.
ROLE_LIST="$(gcloud iam roles list --project="${PROJECT_ID}" \
  --format="value(name)" 2>/dev/null || true)"
DETECTED_ROLE="$(printf '%s\n' "${ROLE_LIST}" | sed 's#.*/roles/##' | grep -i '^orca' | head -n1 || true)"
if [[ -z "${DETECTED_ROLE}" ]]; then
  DETECTED_ROLE="$(printf '%s\n' "${ROLE_LIST}" | sed 's#.*/roles/##' | head -n1 || true)"
fi
read -r -p "Custom security role ID (Task 1, pre-created) [${DETECTED_ROLE}]: " CUSTOM_ROLE
CUSTOM_ROLE="${CUSTOM_ROLE:-${DETECTED_ROLE}}"
[[ -n "${CUSTOM_ROLE}" ]] || { echo "Custom role ID is required (see lab panel)." >&2; exit 1; }
# Validate against the actual list; fail loudly instead of polling a 404.
if [[ -n "${ROLE_LIST}" ]] && ! printf '%s\n' "${ROLE_LIST}" | sed 's#.*/roles/##' | grep -qx "${CUSTOM_ROLE}"; then
  echo "Role '${CUSTOM_ROLE}' not found in project custom roles:" >&2
  printf '%s\n' "${ROLE_LIST}" >&2
  exit 1
fi

# Service account: list SAs and pick the orca* one if present.
SA_LIST="$(gcloud iam service-accounts list --project="${PROJECT_ID}" \
  --format="value(email)" 2>/dev/null || true)"
DETECTED_SA="$(printf '%s\n' "${SA_LIST}" | grep -i '^orca' | head -n1 || true)"
DETECTED_SA_ID="${DETECTED_SA%%@*}"
read -r -p "Service account ID (Task 2, pre-created, without @...) [${DETECTED_SA_ID}]: " SA_ID
SA_ID="${SA_ID:-${DETECTED_SA_ID}}"
SA_ID="${SA_ID%%@*}"
[[ -n "${SA_ID}" ]] || { echo "Service account ID is required (see lab panel)." >&2; exit 1; }
SA_EMAIL="${SA_ID}@${PROJECT_ID}.iam.gserviceaccount.com"
if [[ -n "${SA_LIST}" ]] && ! printf '%s\n' "${SA_LIST}" | grep -qx "${SA_EMAIL}"; then
  echo "Service account '${SA_EMAIL}' not found. Existing service accounts:" >&2
  printf '%s\n' "${SA_LIST}" >&2
  exit 1
fi

# Cluster name exists only in the lab panel (cluster is not created yet).
read -r -p "Cluster name (Task 4, from lab panel, e.g. orca-cluster): " CLUSTER_NAME
[[ -n "${CLUSTER_NAME}" ]] || { echo "Cluster name is required (see lab panel)." >&2; exit 1; }

NETWORK="orca-build-vpc"
SUBNET="orca-build-subnet"
JUMPHOST="orca-jumphost"
MASTER_CIDR="172.16.0.0/28"

gcloud config set project "${PROJECT_ID}" >/dev/null
gcloud config set compute/zone "${ZONE}" >/dev/null
gcloud config set compute/region "${REGION}" >/dev/null

# ---------------------------------------------------------------------------
# APIs: check first, enable only if missing, warn-and-continue on permission
# errors (student accounts often lack serviceusage.services.enable; the lab
# project normally has these APIs enabled already). Never stop here.
# ---------------------------------------------------------------------------
step "Checking required APIs (check-first, warn-continue)"
ENABLED_APIS="$(gcloud services list --enabled --project="${PROJECT_ID}" \
  --format="value(config.name)" 2>/dev/null || true)"
for api in container.googleapis.com compute.googleapis.com iam.googleapis.com; do
  if printf '%s\n' "${ENABLED_APIS}" | grep -qx "${api}"; then
    echo "  ${api}: already enabled"
  else
    echo "  ${api}: not listed as enabled, attempting enable..."
    if ! gcloud services enable "${api}" --project="${PROJECT_ID}" 2>/tmp/gsp342-api-err.log; then
      warn "could not enable ${api} (continuing; it is usually pre-enabled in the lab project):"
      sed 's/^/    /' /tmp/gsp342-api-err.log >&2 || true
    fi
  fi
done

# ---------------------------------------------------------------------------
# Task 1. Review the custom security role (pre-created; do NOT create it)
# ---------------------------------------------------------------------------
step "Task 1: Review pre-created custom security role '${CUSTOM_ROLE}'"
ROLE_JSON="$(gcloud iam roles describe "${CUSTOM_ROLE}" --project="${PROJECT_ID}" --format=json)"
echo "${ROLE_JSON}"
for perm in storage.buckets.get storage.objects.get storage.objects.list \
            storage.objects.update storage.objects.create; do
  if printf '%s' "${ROLE_JSON}" | grep -q "\"${perm}\""; then
    echo "  permission OK: ${perm}"
  else
    warn "permission missing from custom role: ${perm} (role is pre-created by the lab; re-check the role ID from the lab panel)"
  fi
done
CUSTOM_ROLE_PATH="projects/${PROJECT_ID}/roles/${CUSTOM_ROLE}"
echo "Custom role resource path for Task 3: ${CUSTOM_ROLE_PATH}"

# ---------------------------------------------------------------------------
# Task 2. Verify the cluster service account (pre-created; do NOT create it)
# ---------------------------------------------------------------------------
step "Task 2: Verify pre-created service account '${SA_EMAIL}'"
gcloud iam service-accounts describe "${SA_EMAIL}" --project="${PROJECT_ID}" \
  --format="table(email,displayName,disabled)"

# ---------------------------------------------------------------------------
# Task 3. Bind IAM roles to the cluster service account
# --condition=None is required: this project's IAM policy contains
# conditional bindings. Custom role uses the full projects/... path.
# add-iam-policy-binding is idempotent, so re-runs are safe.
# ---------------------------------------------------------------------------
step "Task 3: Bind 3 built-in roles + custom role to ${SA_EMAIL}"
for role in roles/monitoring.viewer roles/monitoring.metricWriter \
            roles/logging.logWriter "${CUSTOM_ROLE_PATH}"; do
  echo "  binding ${role} ..."
  gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
    --member="serviceAccount:${SA_EMAIL}" \
    --role="${role}" \
    --condition=None \
    --format="none"
done
echo "Task 3 bindings applied. Current bindings for the service account:"
gcloud projects get-iam-policy "${PROJECT_ID}" --format=json \
  | grep -A2 -B2 "${SA_EMAIL}" || true

# ---------------------------------------------------------------------------
# Task 4. Create the private GKE Standard cluster (zonal, 1 node,
# pd-standard 50GB to stay within lab quotas), master authorized networks
# limited to the orca-jumphost internal IP /32.
# ---------------------------------------------------------------------------
step "Task 4: Create private GKE cluster '${CLUSTER_NAME}' in ${ZONE}"

# Validate network/subnet/jumphost against actual resources (no 404 polling).
gcloud compute networks describe "${NETWORK}" --project="${PROJECT_ID}" \
  --format="value(name)" >/dev/null
gcloud compute networks subnets describe "${SUBNET}" --project="${PROJECT_ID}" \
  --region="${REGION}" --format="value(name)" >/dev/null
JUMPHOST_IP="$(gcloud compute instances describe "${JUMPHOST}" \
  --project="${PROJECT_ID}" --zone="${ZONE}" \
  --format="value(networkInterfaces[0].networkIP)")"
[[ -n "${JUMPHOST_IP}" ]] || { echo "Could not get internal IP of ${JUMPHOST}." >&2; exit 1; }
echo "Jumphost ${JUMPHOST} internal IP: ${JUMPHOST_IP} (authorized as ${JUMPHOST_IP}/32)"

if gcloud container clusters describe "${CLUSTER_NAME}" \
     --project="${PROJECT_ID}" --zone="${ZONE}" --format="value(name)" >/dev/null 2>&1; then
  echo "Cluster '${CLUSTER_NAME}' already exists; verifying authorized networks..."
  gcloud container clusters update "${CLUSTER_NAME}" \
    --project="${PROJECT_ID}" --zone="${ZONE}" \
    --enable-master-authorized-networks \
    --master-authorized-networks="${JUMPHOST_IP}/32" \
    --format="none" || warn "cluster update failed; check the cluster config manually"
else
  gcloud container clusters create "${CLUSTER_NAME}" \
    --project="${PROJECT_ID}" \
    --zone="${ZONE}" \
    --num-nodes=1 \
    --disk-type=pd-standard \
    --disk-size=50 \
    --network="${NETWORK}" \
    --subnetwork="${SUBNET}" \
    --service-account="${SA_EMAIL}" \
    --enable-master-authorized-networks \
    --master-authorized-networks="${JUMPHOST_IP}/32" \
    --enable-ip-alias \
    --enable-private-nodes \
    --enable-private-endpoint \
    --master-ipv4-cidr="${MASTER_CIDR}" \
    --format="none"
fi

# Poll until RUNNING with progress (bounded; cluster creation takes minutes).
step "Waiting for cluster '${CLUSTER_NAME}' to reach RUNNING"
for i in $(seq 1 40); do
  STATUS="$(gcloud container clusters describe "${CLUSTER_NAME}" \
    --project="${PROJECT_ID}" --zone="${ZONE}" --format="value(status)" 2>/dev/null || echo UNKNOWN)"
  echo "  [${i}/40] cluster status: ${STATUS}"
  [[ "${STATUS}" == "RUNNING" ]] && break
  if [[ "${STATUS}" == "ERROR" || "${STATUS}" == "DEGRADED" ]]; then
    echo "Cluster entered ${STATUS}; inspect with: gcloud container clusters describe ${CLUSTER_NAME} --zone=${ZONE}" >&2
    exit 1
  fi
  sleep 30
done
[[ "${STATUS}" == "RUNNING" ]] || { echo "Cluster not RUNNING after polling; check status and re-run." >&2; exit 1; }
gcloud container clusters describe "${CLUSTER_NAME}" \
  --project="${PROJECT_ID}" --zone="${ZONE}" \
  --format="table(name,status,location,privateClusterConfig.enablePrivateEndpoint,privateClusterConfig.enablePrivateNodes,nodeConfig.serviceAccount)"

# ---------------------------------------------------------------------------
# Task 5. Deploy the test application from orca-jumphost (private endpoint:
# kubectl from Cloud Shell cannot reach the cluster). Runs over SSH using
# the VM's pre-configured credentials; do NOT gcloud auth login on the VM.
# No pause needed before this: earlier task checks stay valid (nothing is
# deleted or changed in a way that blocks checking Tasks 1-4).
# ---------------------------------------------------------------------------
step "Task 5: Deploy hello-server from ${JUMPHOST} via SSH"
REMOTE_CMD="set -e
export USE_GKE_GCLOUD_AUTH_PLUGIN=True
sudo apt-get update
sudo apt-get install -y kubectl google-cloud-cli-gke-gcloud-auth-plugin
gcloud container clusters get-credentials ${CLUSTER_NAME} --internal-ip --project=${PROJECT_ID} --zone ${ZONE}
if kubectl get deployment hello-server >/dev/null 2>&1; then
  echo 'deployment hello-server already exists'
else
  kubectl create deployment hello-server --image=gcr.io/google-samples/hello-app:1.0
fi
kubectl rollout status deployment/hello-server --timeout=300s
kubectl get deployments,pods,services"

gcloud compute ssh "${JUMPHOST}" \
  --project="${PROJECT_ID}" \
  --zone="${ZONE}" \
  --quiet \
  --command="${REMOTE_CMD}"

# ---------------------------------------------------------------------------
# Final summary: click "Check my progress" for every task in the lab panel.
# ---------------------------------------------------------------------------
step "Done (marker ${MARKER}). Now click 'Check my progress' for Tasks 1-5:"
cat <<EOF
  Task 1: custom role ${CUSTOM_ROLE_PATH} reviewed (5 storage permissions)
  Task 2: service account ${SA_EMAIL} verified
  Task 3: monitoring.viewer + monitoring.metricWriter + logging.logWriter
          + custom role bound to ${SA_EMAIL}
  Task 4: private cluster ${CLUSTER_NAME} (${ZONE}, 1 node, pd-standard 50GB,
          ${NETWORK}/${SUBNET}, authorized network ${JUMPHOST_IP}/32)
  Task 5: hello-server deployment running (deployed from ${JUMPHOST})
EOF
