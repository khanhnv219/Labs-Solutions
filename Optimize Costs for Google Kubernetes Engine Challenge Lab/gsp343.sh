#!/bin/bash
# GSP343 - Optimize Costs for Google Kubernetes Engine: Challenge Lab
# Current guide checked 2026-12-12 (manual last updated October 26, 2026).
# Per-instance values (zone, cluster name, optimized pool name, frontend
# HPA max replicas) are blank placeholders in the public guide; they are
# shown on YOUR lab page after Start Lab and asked below with read -p.
# Nothing to edit before running.
set -Eeuo pipefail
trap 'echo "ERROR: script stopped at line $LINENO: $BASH_COMMAND" >&2' ERR

echo "=== GSP343 solution fix1-2026-12-12 ==="
echo "Values that only appear after Start Lab are asked with read -p below."
echo "Press Enter to accept a detected default shown in [brackets]."
echo "Copy zone / cluster name / pool name / frontend max replicas EXACTLY"
echo "from your lab page (naming scheme team-resource-number)."
echo

step() { echo; echo ">>> $1"; echo; }
warn() { echo "WARNING: $1" >&2; }
check_marker() {
  echo
  echo ">>> Check my progress: $1 <<<"
  read -rp "Click 'Check my progress' for $1 on the lab page, then press Enter to continue (Ctrl+C to stop here): " _ || true
}

# ---------- Prompts ----------
DEF_PROJECT="$(gcloud config get-value project 2>/dev/null || true)"
[ "$DEF_PROJECT" = "(unset)" ] && DEF_PROJECT=""
read -rp "Project ID [$DEF_PROJECT]: " PROJECT_ID || true
PROJECT_ID="${PROJECT_ID:-$DEF_PROJECT}"
[ -n "$PROJECT_ID" ] || { echo "Project ID is required." >&2; exit 1; }
gcloud config set project "$PROJECT_ID" >/dev/null
echo "Project: $PROJECT_ID"

DEF_ZONE="$(gcloud config get-value compute/zone 2>/dev/null || true)"
[ "$DEF_ZONE" = "(unset)" ] && DEF_ZONE=""
read -rp "Zone from lab page (e.g. us-central1-c) [$DEF_ZONE]: " ZONE || true
ZONE="${ZONE:-$DEF_ZONE}"
[ -n "$ZONE" ] || { echo "Zone is required - copy it from the lab page." >&2; exit 1; }
echo "Zone: $ZONE"

read -rp "Cluster name from lab Task 1 (e.g. onlineboutique-cluster-123): " CLUSTER || true
[ -n "$CLUSTER" ] || { echo "Cluster name is required - copy it from the lab page." >&2; exit 1; }
echo "Cluster: $CLUSTER"

read -rp "Optimized node pool name from lab Task 2 (e.g. optimized-pool-123): " POOL || true
[ -n "$POOL" ] || { echo "Pool name is required - copy it from the lab page." >&2; exit 1; }
echo "Optimized pool: $POOL"

read -rp "Frontend HPA MAX replicas from lab Task 4 (e.g. 10): " FRONTEND_MAX || true
case "$FRONTEND_MAX" in
  ''|*[!0-9]*) echo "Frontend max replicas must be a number from the lab page." >&2; exit 1 ;;
esac
[ "$FRONTEND_MAX" -ge 1 ] || { echo "Frontend max replicas must be >= 1." >&2; exit 1; }
echo "Frontend HPA: min 1, max $FRONTEND_MAX, CPU 50%"

# ---------- APIs: check first, never stop on enable permission ----------
step "Checking APIs (Qwiklabs usually pre-enables these)"
REQUIRED_APIS="container.googleapis.com compute.googleapis.com"
ENABLED_APIS="$(gcloud services list --enabled --project="$PROJECT_ID" --format='value(config.name)' 2>/dev/null || true)"
MISSING_APIS=""
for api in $REQUIRED_APIS; do
  if printf '%s\n' "$ENABLED_APIS" | grep -qx "$api"; then
    echo "Already enabled: $api"
  else
    MISSING_APIS="$MISSING_APIS $api"
  fi
done
if [ -n "$MISSING_APIS" ]; then
  echo "Trying to enable:$MISSING_APIS"
  # Student accounts usually lack serviceusage.services.enable; that is
  # expected in Qwiklabs and must not stop the script.
  # shellcheck disable=SC2086
  gcloud services enable $MISSING_APIS --project="$PROJECT_ID" \
    || warn "Could not enable APIs (no permission?). Continuing - lab APIs are usually pre-enabled."
else
  echo "All required APIs are already enabled."
fi
echo "API step done."

# ---------- Helpers ----------
cluster_exists() {
  gcloud container clusters list --project="$PROJECT_ID" \
    --format='value(name,location)' 2>/dev/null \
    | awk -v c="$CLUSTER" -v z="$ZONE" '$1==c && $2==z {found=1} END {exit !found}'
}
pool_exists() {
  gcloud container node-pools list --cluster="$CLUSTER" --zone="$ZONE" \
    --project="$PROJECT_ID" --format='value(name)' 2>/dev/null \
    | grep -qx "$1"
}
wait_frontend_ip() {
  local start=$SECONDS ip=""
  while [ $((SECONDS - start)) -lt 600 ]; do
    ip="$(kubectl get svc frontend-external -n dev \
      -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
    if [ -n "$ip" ]; then echo "$ip"; return 0; fi
    echo "Waiting for frontend-external IP... $((SECONDS - start))s elapsed" >&2
    sleep 20
  done
  return 1
}

# ---------- Task 1 ----------
step "Task 1: create cluster $CLUSTER in $ZONE (e2-standard-2, 2 nodes, rapid) and deploy OnlineBoutique to dev"
if cluster_exists; then
  echo "Cluster $CLUSTER already exists in $ZONE - reusing it."
else
  echo "Cluster not found in list - creating it (takes a few minutes)..."
  gcloud container clusters create "$CLUSTER" \
    --project="$PROJECT_ID" --zone="$ZONE" \
    --machine-type=e2-standard-2 --num-nodes=2 \
    --release-channel=rapid
fi
echo "Getting cluster credentials..."
gcloud container clusters get-credentials "$CLUSTER" \
  --zone="$ZONE" --project="$PROJECT_ID"
kubectl get nodes

for ns in dev prod; do
  echo "Ensuring namespace: $ns"
  kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply -f -
done

if [ -d microservices-demo/release ]; then
  echo "microservices-demo already cloned - reusing it."
else
  echo "Cloning GoogleCloudPlatform/microservices-demo..."
  git clone https://github.com/GoogleCloudPlatform/microservices-demo.git
fi
echo "Deploying OnlineBoutique manifests to namespace dev..."
kubectl apply -f ./microservices-demo/release/kubernetes-manifests.yaml --namespace dev

echo "Waiting for dev deployments to become available (up to 10 min)..."
kubectl wait --for=condition=available deployment --all -n dev --timeout=600s \
  || warn "Not all deployments reported available yet; check 'kubectl get pods -n dev'."
kubectl get pods -n dev || true
FRONTEND_IP="$(wait_frontend_ip || true)"
if [ -n "${FRONTEND_IP:-}" ]; then
  echo "OnlineBoutique frontend-external IP: $FRONTEND_IP (http://$FRONTEND_IP)"
else
  warn "frontend-external IP not ready after 10 min; check 'kubectl get svc -n dev'."
fi
check_marker "Task 1 - Create the cluster and deploy an app"

# ---------- Task 2 ----------
step "Task 2: create optimized pool $POOL (e2-custom-2-3584, 2 nodes), drain + delete default-pool"
if pool_exists "$POOL"; then
  echo "Node pool $POOL already exists - reusing it."
else
  echo "Creating node pool $POOL (takes a few minutes)..."
  gcloud container node-pools create "$POOL" \
    --cluster="$CLUSTER" --zone="$ZONE" --project="$PROJECT_ID" \
    --machine-type=e2-custom-2-3584 --num-nodes=2
fi
echo "Waiting for $POOL nodes to be Ready..."
kubectl wait --for=condition=Ready nodes \
  -l "cloud.google.com/gke-nodepool=$POOL" --timeout=600s \
  || warn "Pool nodes not all Ready yet; check 'kubectl get nodes'."
kubectl get nodes -L cloud.google.com/gke-nodepool || true

if pool_exists "default-pool"; then
  echo "Cordoning default-pool nodes..."
  kubectl cordon -l "cloud.google.com/gke-nodepool=default-pool" || true
  echo "Draining default-pool nodes (pods migrate to $POOL)..."
  kubectl drain -l "cloud.google.com/gke-nodepool=default-pool" \
    --ignore-daemonsets --delete-emptydir-data --force --timeout=600s \
    || warn "Drain reported issues; check 'kubectl get pods -n dev -o wide' before deleting default-pool."
  echo "Waiting for dev deployments after migration..."
  kubectl wait --for=condition=available deployment --all -n dev --timeout=600s \
    || warn "Deployments not all available after drain; check pods before continuing."
  echo "Deleting default-pool..."
  gcloud container node-pools delete default-pool \
    --cluster="$CLUSTER" --zone="$ZONE" --project="$PROJECT_ID" --quiet
else
  echo "default-pool already gone - migration already done."
fi
kubectl get nodes -L cloud.google.com/gke-nodepool || true
kubectl get pods -n dev || true
check_marker "Task 2 - Migrate to an optimized node pool"

# ---------- Task 3 ----------
step "Task 3: PDB onlineboutique-frontend-pdb (minAvailable 1) + frontend image v2.1, ImagePullPolicy Always"
# Validate the real deployment/container names before patching them.
if ! kubectl get deployment frontend -n dev >/dev/null 2>&1; then
  echo "ERROR: deployment/frontend not found in namespace dev. Actual deployments:" >&2
  kubectl get deployments -n dev >&2 || true
  exit 1
fi
CONTAINER0="$(kubectl get deployment frontend -n dev \
  -o jsonpath='{.spec.template.spec.containers[0].name}' 2>/dev/null || true)"
echo "frontend deployment first container: ${CONTAINER0:-<unknown>}"
[ "$CONTAINER0" = "frontend" ] \
  || warn "First container is not named 'frontend'; image patch below targets containers[0] - verify with 'kubectl get deployment frontend -n dev -o yaml'."

kubectl apply -n dev -f - <<'YAML'
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: onlineboutique-frontend-pdb
spec:
  minAvailable: 1
  selector:
    matchLabels:
      app: frontend
YAML
kubectl get pdb onlineboutique-frontend-pdb -n dev

echo "Updating frontend image to gcr.io/qwiklabs-resources/onlineboutique-frontend:v2.1 ..."
kubectl patch deployment frontend -n dev --type=json -p '[
  {"op":"replace","path":"/spec/template/spec/containers/0/image","value":"gcr.io/qwiklabs-resources/onlineboutique-frontend:v2.1"},
  {"op":"replace","path":"/spec/template/spec/containers/0/imagePullPolicy","value":"Always"}
]'
echo "Waiting for frontend rollout..."
kubectl rollout status deployment/frontend -n dev --timeout=600s \
  || warn "Frontend rollout not finished; check 'kubectl get pods -n dev'."
kubectl get deployment frontend -n dev \
  -o jsonpath='image={.spec.template.spec.containers[0].image} pullPolicy={.spec.template.spec.containers[0].imagePullPolicy}{"\n"}' || true
check_marker "Task 3 - Apply a Frontend Update"

# ---------- Task 4 ----------
step "Task 4: HPA frontend (CPU 50%, 1-$FRONTEND_MAX) + cluster autoscaler (1-6 nodes on $POOL)"
apply_hpa() {
  local name="$1" max="$2"
  if ! kubectl get deployment "$name" -n dev >/dev/null 2>&1; then
    echo "ERROR: deployment/$name not found in namespace dev. Actual deployments:" >&2
    kubectl get deployments -n dev >&2 || true
    exit 1
  fi
  kubectl apply -n dev -f - <<YAML
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata:
  name: $name
spec:
  scaleTargetRef:
    apiVersion: apps/v1
    kind: Deployment
    name: $name
  minReplicas: 1
  maxReplicas: $max
  metrics:
    - type: Resource
      resource:
        name: cpu
        target:
          type: Utilization
          averageUtilization: 50
YAML
  kubectl get hpa "$name" -n dev || true
}
apply_hpa frontend "$FRONTEND_MAX"

echo "Enabling/updating cluster autoscaler on $POOL: min 1, max 6 nodes..."
gcloud container clusters update "$CLUSTER" \
  --zone="$ZONE" --project="$PROJECT_ID" \
  --enable-autoscaling --node-pool="$POOL" \
  --min-nodes=1 --max-nodes=6
gcloud container node-pools describe "$POOL" \
  --cluster="$CLUSTER" --zone="$ZONE" --project="$PROJECT_ID" \
  --format='yaml(autoscaling)' || true
check_marker "Task 4 - Autoscale from estimated traffic"

# Load test (lab steps 9-11) is observational and the guide command runs
# locust headless with no time limit, so it is opt-in here. The scored
# remainder is the recommendationservice HPA below.
read -rp "Run the optional 8000-user load test now? It runs until Ctrl+C. [y/N]: " RUN_LOAD || true
case "${RUN_LOAD:-}" in
  y|Y)
    FRONTEND_IP="$(kubectl get svc frontend-external -n dev \
      -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
    if [ -z "${FRONTEND_IP:-}" ]; then
      warn "No frontend-external IP yet - skipping load test."
    else
      LOAD_POD="$(kubectl get pods -n dev -l app=loadgenerator \
        -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
      if [ -z "${LOAD_POD:-}" ]; then
        warn "loadgenerator pod not found - skipping load test. Pods:"
        kubectl get pods -n dev || true
      else
        echo "Load testing http://$FRONTEND_IP from pod $LOAD_POD - press Ctrl+C to stop, then re-run this script to finish the last HPA."
        kubectl exec "$LOAD_POD" -it --namespace=dev -- \
          sh -c "export USERS=8000; locust --host=\"http://$FRONTEND_IP\" --headless -u \"8000\" 2>&1" \
          || warn "Load test ended (Ctrl+C or pod error) - continuing to recommendationservice HPA."
      fi
    fi
    ;;
  *)
    echo "Skipping load test (optional/observational). You can run it later from the guide."
    ;;
esac

step "Task 4 (cont.): HPA recommendationservice (CPU 50%, 1-5)"
apply_hpa recommendationservice 5
kubectl get hpa -n dev || true
kubectl get deployments,pods -n dev || true
check_marker "Task 4 (final) - Autoscale from estimated traffic"

echo
echo "=== GSP343 fix1-2026-12-12 done ==="
echo "Task 5 in the guide is OPTIONAL (optimize other services / Node Auto"
echo "Provisioning) and is not scripted. If a check is not green, wait a"
echo "couple of minutes (scaling/node provisioning), re-check, and re-run"
echo "this script - it is idempotent."
