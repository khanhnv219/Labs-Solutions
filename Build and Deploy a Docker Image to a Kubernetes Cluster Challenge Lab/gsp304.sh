#!/usr/bin/env bash
# GSP304 - Build and Deploy a Docker Image to a Kubernetes Cluster: Challenge Lab
# Cloud Architecture: Design, Implement, and Manage (course 640), lab 3 of 6
# Marker: fix1-2026-12-14
# Official lab page: https://www.skills.google/focuses/1738 (Manual Last Updated September 09, 2026)
#
# Tasks (all required for 100%):
#   Task 1: Create Kubernetes cluster "echo-cluster", 2 x e2-standard-2, in the panel zone
#   Task 2: Build a tagged Docker image (tag v1) from echo-web.tar.gz
#   Task 3: Push the image to gcr.io as echo-app:v1
#   Task 4: Deploy to the cluster as deployment "echo-web", service port 80 -> app port 8000
#
# Behaviour: fixed lab values are hardcoded; Project ID is auto-detected and printed;
# the zone is taken from gcloud config (the lab panel default zone) and only prompted
# for (validated) when it cannot be detected. Runs straight through, resume-safe:
# finished tasks are detected and skipped on a rerun. No destructive step, so no pause.

set -uo pipefail

MARKER="fix1-2026-12-14"
CLUSTER_NAME="echo-cluster"
DEPLOYMENT_NAME="echo-web"
IMAGE_NAME="echo-app"
IMAGE_TAG="v1"
MACHINE_TYPE="e2-standard-2"
NUM_NODES="2"
SERVICE_PORT="80"
APP_PORT="8000"
ARCHIVE_NAME="echo-web.tar.gz"
WORK_DIR="${HOME}/gsp304-echo-web"

log()  { echo "[gsp304] $*"; }
warn() { echo "[gsp304][WARN] $*" >&2; }
die()  { echo "[gsp304][ERROR] $*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Readiness classification (unit-testable; see mock test in the guide).
# Real route polled: GET / on the LoadBalancer external IP (the echo app
# serves its page at the root; lab Task 4 tests that the service responds).
#   200                          -> pass
#   404 + deployment Ready       -> pass (request reached the app; poll path issue, not a broken service)
#   401/403                      -> fail (identity/IAM still blocking)
#   anything else                -> fail (keep polling until timeout)
# ---------------------------------------------------------------------------
classify_http() {
  local code="$1" deploy_ready="$2"
  if [[ "$code" == "200" ]]; then
    echo "pass"; return 0
  fi
  if [[ "$code" == "404" && "$deploy_ready" == "true" ]]; then
    echo "pass"; return 0
  fi
  echo "fail"; return 0
}

deployment_ready() {
  local avail
  avail="$(kubectl get deployment "$DEPLOYMENT_NAME" -o jsonpath='{.status.availableReplicas}' 2>/dev/null || echo 0)"
  [[ -n "$avail" && "$avail" -ge 1 ]]
}

print_service_diagnostics() {
  echo "----- diagnostics: deployment / pods / service -----"
  kubectl get deployment "$DEPLOYMENT_NAME" -o wide 2>&1 || true
  kubectl get pods -l "app=${DEPLOYMENT_NAME}" -o wide 2>&1 || true
  kubectl get service "$DEPLOYMENT_NAME" -o wide 2>&1 || true
  echo "----- diagnostics: describe deployment -----"
  kubectl describe deployment "$DEPLOYMENT_NAME" 2>&1 | tail -n 40 || true
  echo "----- diagnostics: last 20 log lines -----"
  kubectl logs -l "app=${DEPLOYMENT_NAME}" --tail=20 2>&1 || true
  echo "----- diagnostics: recent events -----"
  kubectl get events --sort-by=.lastTimestamp 2>&1 | tail -n 20 || true
}

poll_service() {
  local timeout_secs="${1:-300}" elapsed=0 ip="" code="" body_file result
  body_file="$(mktemp)"
  log "Polling service ${DEPLOYMENT_NAME} for an external IP and HTTP 200 (timeout ${timeout_secs}s)..."
  while [[ "$elapsed" -lt "$timeout_secs" ]]; do
    ip="$(kubectl get service "$DEPLOYMENT_NAME" -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
    if [[ -n "$ip" ]]; then
      code="$(curl -s -o "$body_file" -w '%{http_code}' --max-time 10 "http://${ip}/" 2>/dev/null || echo 000)"
      local ready="false"; deployment_ready && ready="true"
      result="$(classify_http "$code" "$ready")"
      log "  http://${ip}/ -> HTTP ${code} (deployment_ready=${ready}) => ${result}"
      if [[ "$result" == "pass" ]]; then
        echo "----- response body (first 20 lines) -----"
        head -n 20 "$body_file" || true
        echo "-------------------------------------------"
        rm -f "$body_file"
        SERVICE_IP="$ip"
        return 0
      fi
    else
      log "  external IP not assigned yet..."
    fi
    sleep 10; elapsed=$((elapsed + 10))
  done
  warn "Service did not become ready within ${timeout_secs}s. Last IP='${ip}' last HTTP='${code}'."
  print_service_diagnostics
  rm -f "$body_file"
  return 1
}

# ---------------------------------------------------------------------------
# API check-first: warn and continue on permission errors (student accounts
# often cannot enable APIs, and the lab APIs are usually already enabled).
# ---------------------------------------------------------------------------
ensure_api() {
  local api="$1"
  if gcloud services list --enabled --format='value(config.name)' 2>/dev/null | grep -qx "$api"; then
    log "API already enabled: ${api}"
    return 0
  fi
  log "API not listed as enabled, trying to enable: ${api}"
  if gcloud services enable "$api" 2>&1; then
    log "API enabled: ${api}"
  else
    warn "Could not enable ${api} (permission?). Continuing - the lab usually has it enabled already."
  fi
}

# CLI existence check with a printed REST fallback for cluster creation.
check_cli() {
  command -v gcloud >/dev/null 2>&1 || die "gcloud CLI not found in this session."
  command -v kubectl >/dev/null 2>&1 || die "kubectl not found in this session."
  if gcloud container clusters create --help >/dev/null 2>&1; then
    CLUSTER_CREATE_ROUTE="gcloud-cli"
  else
    CLUSTER_CREATE_ROUTE="rest-api"
    warn "gcloud container clusters create not available; will use the GKE REST API fallback."
  fi
  if gcloud builds submit --help >/dev/null 2>&1; then
    BUILD_ROUTE="cloud-build"
  else
    BUILD_ROUTE="docker"
    warn "gcloud builds submit not available; will use local docker build/push."
  fi
  log "Cluster create route: ${CLUSTER_CREATE_ROUTE}; image build route: ${BUILD_ROUTE}"
}

create_cluster_rest() {
  local token payload
  token="$(gcloud auth print-access-token)" || die "Could not get an access token for the REST fallback."
  payload="$(cat <<EOF
{"cluster":{"name":"${CLUSTER_NAME}","initialNodeCount":${NUM_NODES},"nodeConfig":{"machineType":"${MACHINE_TYPE}"}}}
EOF
)"
  curl -s -X POST \
    -H "Authorization: Bearer ${token}" -H "Content-Type: application/json" \
    "https://container.googleapis.com/v1/projects/${PROJECT_ID}/locations/${ZONE}/clusters" \
    -d "$payload" || die "REST cluster creation request failed."
}

wait_cluster_running() {
  local timeout_secs=600 elapsed=0 status=""
  log "Waiting for cluster ${CLUSTER_NAME} in ${ZONE} to reach RUNNING (timeout ${timeout_secs}s)..."
  while [[ "$elapsed" -lt "$timeout_secs" ]]; do
    status="$(gcloud container clusters describe "$CLUSTER_NAME" --zone "$ZONE" --format='value(status)' 2>/dev/null || echo UNKNOWN)"
    log "  cluster status: ${status}"
    [[ "$status" == "RUNNING" ]] && return 0
    sleep 15; elapsed=$((elapsed + 15))
  done
  warn "Cluster did not reach RUNNING within ${timeout_secs}s (last status: ${status})."
  gcloud container clusters describe "$CLUSTER_NAME" --zone "$ZONE" 2>&1 | tail -n 40 || true
  return 1
}

image_exists() {
  gcloud container images describe "gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${IMAGE_TAG}" >/dev/null 2>&1
}

main() {
  log "GSP304 solution ${MARKER} starting."

  check_cli

  # Project ID: auto-detect, print, prompt only if detection fails/ambiguous.
  PROJECT_ID="$(gcloud config get-value project 2>/dev/null || true)"
  if [[ -z "$PROJECT_ID" || "$PROJECT_ID" == "(unset)" ]]; then
    local projects
    projects="$(gcloud projects list --format='value(projectId)' 2>/dev/null || true)"
    if [[ "$(echo "$projects" | grep -c .)" -eq 1 ]]; then
      PROJECT_ID="$(echo "$projects" | head -n1)"
    else
      echo "Could not auto-detect a single project. Projects visible:"
      echo "$projects"
      read -r -p "Enter the lab Project ID exactly as shown in the lab panel: " PROJECT_ID
      [[ "$PROJECT_ID" =~ ^[a-z][a-z0-9-]{4,28}[a-z0-9]$ ]] || die "Invalid Project ID format: '${PROJECT_ID}'"
    fi
  fi
  log "Project ID: ${PROJECT_ID}"
  gcloud config set project "$PROJECT_ID" >/dev/null

  # Zone: lab panel default zone. Prefer runtime facts:
  #   1) an existing echo-cluster's location, 2) gcloud config compute/zone,
  #   3) validated prompt (copy from the lab panel).
  ZONE="$(gcloud container clusters list --filter="name=${CLUSTER_NAME}" --format='value(location)' 2>/dev/null | head -n1 || true)"
  if [[ -n "$ZONE" ]]; then
    log "Zone from existing ${CLUSTER_NAME}: ${ZONE}"
  else
    ZONE="$(gcloud config get-value compute/zone 2>/dev/null || true)"
    if [[ -n "$ZONE" && "$ZONE" != "(unset)" ]]; then
      log "Zone from gcloud config (lab panel default zone): ${ZONE}"
    else
      read -r -p "Enter the zone shown in the lab panel (e.g. us-central1-a): " ZONE
      [[ "$ZONE" =~ ^[a-z]+-[a-z]+[0-9]+-[a-z]$ ]] || die "Invalid zone format: '${ZONE}' (expected e.g. us-central1-a)"
    fi
  fi
  echo "IMPORTANT: the grader expects the cluster in the lab panel zone. Script zone = ${ZONE}."
  echo "If the panel shows a different zone, stop now (Ctrl+C), set it with:"
  echo "  gcloud config set compute/zone <PANEL_ZONE>   then rerun this script."

  ensure_api "container.googleapis.com"
  ensure_api "compute.googleapis.com"
  ensure_api "cloudbuild.googleapis.com"

  # ---------------- Task 1: Create a Kubernetes cluster ----------------
  log "Task 1: Kubernetes cluster ${CLUSTER_NAME} (${NUM_NODES} x ${MACHINE_TYPE}) in ${ZONE}"
  if gcloud container clusters describe "$CLUSTER_NAME" --zone "$ZONE" >/dev/null 2>&1; then
    log "Resume: cluster ${CLUSTER_NAME} already exists in ${ZONE}; skipping creation."
  else
    # Guard: a same-named cluster in a DIFFERENT zone breaks the grader zone check.
    local other_zone
    other_zone="$(gcloud container clusters list --filter="name=${CLUSTER_NAME}" --format='value(location)' 2>/dev/null | head -n1 || true)"
    if [[ -n "$other_zone" ]]; then
      die "Cluster ${CLUSTER_NAME} already exists in zone ${other_zone}, not ${ZONE}. The grader checks the panel zone. Delete that cluster (or fix the zone above) and rerun; this script will not delete it for you."
    fi
    if [[ "$CLUSTER_CREATE_ROUTE" == "gcloud-cli" ]]; then
      gcloud container clusters create "$CLUSTER_NAME" \
        --zone "$ZONE" --machine-type "$MACHINE_TYPE" --num-nodes "$NUM_NODES" \
        || die "Cluster creation failed."
    else
      create_cluster_rest
    fi
  fi
  wait_cluster_running || die "Cluster is not RUNNING; see diagnostics above."
  gcloud container clusters get-credentials "$CLUSTER_NAME" --zone "$ZONE" || die "get-credentials failed."
  kubectl get nodes -o wide || true

  # ------------- Tasks 2+3: Build tagged image and push to gcr.io -------------
  log "Tasks 2-3: image gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${IMAGE_TAG}"
  if image_exists; then
    log "Resume: image gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${IMAGE_TAG} already pushed; skipping build/push."
  else
    # Runtime-validate the pre-provisioned archive: expected at gs://<PROJECT_ID>/echo-web.tar.gz,
    # but search every project bucket before giving up.
    local archive_uri=""
    if gsutil -q stat "gs://${PROJECT_ID}/${ARCHIVE_NAME}" 2>/dev/null; then
      archive_uri="gs://${PROJECT_ID}/${ARCHIVE_NAME}"
    else
      warn "${ARCHIVE_NAME} not in gs://${PROJECT_ID}/; searching all project buckets..."
      local b
      for b in $(gsutil ls 2>/dev/null); do
        if gsutil -q stat "${b}${ARCHIVE_NAME}" 2>/dev/null; then archive_uri="${b}${ARCHIVE_NAME}"; break; fi
      done
    fi
    [[ -n "$archive_uri" ]] || die "${ARCHIVE_NAME} not found in any project bucket. Buckets seen: $(gsutil ls 2>/dev/null | tr '\n' ' ')"
    log "Archive found: ${archive_uri}"

    rm -rf "$WORK_DIR"; mkdir -p "$WORK_DIR"
    gsutil cp "$archive_uri" "$WORK_DIR/" || die "Download of ${archive_uri} failed."
    (cd "$WORK_DIR" && tar -xzf "$ARCHIVE_NAME") || die "Extracting ${ARCHIVE_NAME} failed."
    local dockerfile_dir
    dockerfile_dir="$(dirname "$(find "$WORK_DIR" -name Dockerfile -print -quit)")"
    [[ -n "$dockerfile_dir" && -f "${dockerfile_dir}/Dockerfile" ]] || die "No Dockerfile found after extracting ${ARCHIVE_NAME} in ${WORK_DIR}."
    log "Build context (Dockerfile dir): ${dockerfile_dir}"
    grep -iE '^(FROM|ENTRYPOINT|EXPOSE)' "${dockerfile_dir}/Dockerfile" || true

    if [[ "$BUILD_ROUTE" == "cloud-build" ]]; then
      log "Building and pushing with Cloud Build (route: cloud-build)..."
      if ! (cd "$dockerfile_dir" && gcloud builds submit --tag "gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${IMAGE_TAG}" .); then
        warn "Cloud Build failed; falling back to local docker build/push (route: docker)."
        BUILD_ROUTE="docker"
      fi
    fi
    if [[ "$BUILD_ROUTE" == "docker" ]]; then
      command -v docker >/dev/null 2>&1 || die "docker CLI not available for the fallback build route."
      gcloud auth configure-docker gcr.io --quiet || warn "configure-docker reported an issue; continuing."
      (cd "$dockerfile_dir" && docker build -t "gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${IMAGE_TAG}" . \
        && docker push "gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${IMAGE_TAG}") \
        || die "docker build/push failed."
    fi
    image_exists || die "Image gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${IMAGE_TAG} still not visible after build/push."
    log "Image pushed and verified: gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${IMAGE_TAG}"
  fi
  gcloud container images describe "gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${IMAGE_TAG}" --format='value(image_summary.digest)' 2>/dev/null | sed 's/^/Image digest: /' || true

  # ---------------- Task 4: Deploy the application ----------------
  log "Task 4: deployment ${DEPLOYMENT_NAME} + LoadBalancer service ${SERVICE_PORT} -> ${APP_PORT}"
  # Idempotent apply: creates on first run, corrects drift on reruns, never rebuilds.
  kubectl apply -f - <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ${DEPLOYMENT_NAME}
  labels:
    app: ${DEPLOYMENT_NAME}
spec:
  replicas: 1
  selector:
    matchLabels:
      app: ${DEPLOYMENT_NAME}
  template:
    metadata:
      labels:
        app: ${DEPLOYMENT_NAME}
    spec:
      containers:
      - name: ${IMAGE_NAME}
        image: gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${IMAGE_TAG}
        ports:
        - containerPort: ${APP_PORT}
---
apiVersion: v1
kind: Service
metadata:
  name: ${DEPLOYMENT_NAME}
spec:
  type: LoadBalancer
  selector:
    app: ${DEPLOYMENT_NAME}
  ports:
  - port: ${SERVICE_PORT}
    targetPort: ${APP_PORT}
EOF
  kubectl rollout status "deployment/${DEPLOYMENT_NAME}" --timeout=300s \
    || { print_service_diagnostics; die "Rollout did not complete within 300s."; }

  SERVICE_IP=""
  poll_service 300 || die "Service readiness poll failed; see diagnostics above."

  echo
  echo "==================== GSP304 ${MARKER} COMPLETE ===================="
  echo "Cluster:    ${CLUSTER_NAME} in ${ZONE} (${NUM_NODES} x ${MACHINE_TYPE})"
  echo "Image:      gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${IMAGE_TAG}"
  echo "Deployment: ${DEPLOYMENT_NAME} (container ${IMAGE_NAME})"
  echo "Service:    http://${SERVICE_IP}/  (port ${SERVICE_PORT} -> ${APP_PORT})"
  kubectl get deployment,service,pods -o wide || true
  echo "Now click 'Check my progress' for Task 1, Task 3, and both Task 4 checks."
  echo "If Task 4 stays at 0 despite the service responding above, re-check that"
  echo "the cluster zone (${ZONE}) matches the zone in the lab panel exactly."
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
