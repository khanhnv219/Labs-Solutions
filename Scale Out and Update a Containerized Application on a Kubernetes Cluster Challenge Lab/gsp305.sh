#!/usr/bin/env bash
# GSP305 - Scale Out and Update a Containerized Application on a Kubernetes Cluster: Challenge Lab
# Cloud Architecture: Design, Implement, and Manage (course 640), lab 4 of 6
# Marker: fix1-2026-12-14
# Official lab page: https://www.skills.google/focuses/1739 (Manual Last Updated July 27, 2026)
#
# Pre-provisioned by the lab: GKE cluster "echo-cluster" (panel zone) and a project
# bucket containing echo-web-v2.tar.gz. Scenario setup (done by this script):
# deploy echo-app v1 (gcr.io/qwiklabs-resources/echo-app:v1) as deployment
# "echo-web" and expose it on port 80 -> 8000.
#
# Tasks (all required for 100%):
#   Task 1: Build the updated application with the v2 tag from echo-web-v2.tar.gz
#   Task 2: Push gcr.io/<PROJECT>/echo-app:v2 to the Container Registry
#   Task 3: Deploy the updated (v2) application to the cluster, exposed on port 80
#   Task 4: Scale out to 2 replicas
#   Task 5: Confirm the application is running and responding (v2 output)
#
# Behaviour: fixed lab values hardcoded; Project ID auto-detected and printed;
# the cluster zone is read back from the pre-provisioned cluster at run time
# (validated prompt only if the cluster cannot be listed). Runs straight
# through, resume-safe: finished tasks are detected and skipped on a rerun.
# No destructive step, so no pause.

set -uo pipefail

MARKER="fix1-2026-12-14"
CLUSTER_NAME="echo-cluster"
DEPLOYMENT_NAME="echo-web"
IMAGE_NAME="echo-app"
V1_IMAGE="gcr.io/qwiklabs-resources/echo-app:v1"
V2_TAG="v2"
TARGET_REPLICAS="2"
SERVICE_PORT="80"
APP_PORT="8000"
ARCHIVE_NAME="echo-web-v2.tar.gz"
WORK_DIR="${HOME}/gsp305-echo-web-v2"

log()  { echo "[gsp305] $*"; }
warn() { echo "[gsp305][WARN] $*" >&2; }
die()  { echo "[gsp305][ERROR] $*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Readiness classification (unit-testable; see mock test in the guide).
# Real route polled: GET / on the LoadBalancer external IP. The v2 app adds a
# version number to its output, so Task 5 readiness requires HTTP 200 AND a
# v2 marker in the body.
#   200 + v2 marker in body      -> pass
#   200 without v2 marker        -> fail (old v1 pods still answering; keep polling)
#   404 + deployment Ready       -> fail for Task 5 (reached the app but cannot
#                                   confirm v2 output; keep polling, diagnostics on timeout)
#   401/403                      -> fail (identity/IAM still blocking)
# ---------------------------------------------------------------------------
classify_http() {
  local code="$1" body="$2"
  if [[ "$code" == "200" ]] && echo "$body" | grep -qiE 'v2|2\.0\.0|version[^0-9]*2'; then
    echo "pass"; return 0
  fi
  echo "fail"; return 0
}

print_diagnostics() {
  echo "----- diagnostics: deployment / pods / service -----"
  kubectl get deployment "$DEPLOYMENT_NAME" -o wide 2>&1 || true
  kubectl get pods -l "app=${DEPLOYMENT_NAME}" -o wide 2>&1 || true
  kubectl get pods -o wide 2>&1 || true
  kubectl get service "$DEPLOYMENT_NAME" -o wide 2>&1 || true
  echo "----- diagnostics: describe deployment -----"
  kubectl describe deployment "$DEPLOYMENT_NAME" 2>&1 | tail -n 40 || true
  echo "----- diagnostics: last 20 log lines -----"
  kubectl logs -l "app=${DEPLOYMENT_NAME}" --tail=20 2>&1 || true
  echo "----- diagnostics: recent events -----"
  kubectl get events --sort-by=.lastTimestamp 2>&1 | tail -n 20 || true
}

poll_service_v2() {
  local timeout_secs="${1:-300}" elapsed=0 ip="" code="" body="" result body_file
  body_file="$(mktemp)"
  log "Polling service ${DEPLOYMENT_NAME} for HTTP 200 with v2 output (timeout ${timeout_secs}s)..."
  while [[ "$elapsed" -lt "$timeout_secs" ]]; do
    ip="$(kubectl get service "$DEPLOYMENT_NAME" -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
    if [[ -n "$ip" ]]; then
      code="$(curl -s -o "$body_file" -w '%{http_code}' --max-time 10 "http://${ip}/" 2>/dev/null || echo 000)"
      body="$(cat "$body_file" 2>/dev/null || true)"
      result="$(classify_http "$code" "$body")"
      log "  http://${ip}/ -> HTTP ${code} => ${result}"
      if [[ "$result" == "pass" ]]; then
        echo "----- response body (first 20 lines) -----"
        head -n 20 "$body_file" || true
        echo "-------------------------------------------"
        rm -f "$body_file"
        SERVICE_IP="$ip"
        return 0
      fi
      if [[ "$code" == "200" ]]; then
        log "  (200 but no v2 marker yet - old pods may still be answering; body snippet: $(echo "$body" | head -c 120 | tr '\n' ' '))"
      fi
    else
      log "  external IP not assigned yet..."
    fi
    sleep 10; elapsed=$((elapsed + 10))
  done
  warn "Service did not return v2 output within ${timeout_secs}s. Last IP='${ip}' last HTTP='${code}'."
  print_diagnostics
  rm -f "$body_file"
  return 1
}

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

check_cli() {
  command -v gcloud >/dev/null 2>&1 || die "gcloud CLI not found in this session."
  command -v kubectl >/dev/null 2>&1 || die "kubectl not found in this session."
  if gcloud builds submit --help >/dev/null 2>&1; then
    BUILD_ROUTE="cloud-build"
  else
    BUILD_ROUTE="docker"
    warn "gcloud builds submit not available; will use local docker build/push."
  fi
  if kubectl scale --help >/dev/null 2>&1; then
    SCALE_ROUTE="kubectl-scale"
  else
    SCALE_ROUTE="kubectl-patch"
    warn "kubectl scale not available; will scale via kubectl patch (printed fallback route)."
  fi
  if kubectl set image --help >/dev/null 2>&1; then
    UPDATE_ROUTE="kubectl-set-image"
  else
    UPDATE_ROUTE="kubectl-patch"
    warn "kubectl set image not available; will update the image via kubectl patch (printed fallback route)."
  fi
  log "Build route: ${BUILD_ROUTE}; update route: ${UPDATE_ROUTE}; scale route: ${SCALE_ROUTE}"
}

wait_cluster_running() {
  local timeout_secs=600 elapsed=0 status=""
  log "Waiting for pre-provisioned cluster ${CLUSTER_NAME} in ${ZONE} to reach RUNNING (timeout ${timeout_secs}s)..."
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

v2_image_exists() {
  gcloud container images describe "gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${V2_TAG}" >/dev/null 2>&1
}

current_image() {
  kubectl get deployment "$DEPLOYMENT_NAME" -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true
}

current_container_name() {
  kubectl get deployment "$DEPLOYMENT_NAME" -o jsonpath='{.spec.template.spec.containers[0].name}' 2>/dev/null || true
}

ensure_service() {
  # Idempotent: create the LoadBalancer service if absent, verify/correct if present.
  if kubectl get service "$DEPLOYMENT_NAME" >/dev/null 2>&1; then
    local svc_type svc_port svc_target
    svc_type="$(kubectl get service "$DEPLOYMENT_NAME" -o jsonpath='{.spec.type}')"
    svc_port="$(kubectl get service "$DEPLOYMENT_NAME" -o jsonpath='{.spec.ports[0].port}')"
    svc_target="$(kubectl get service "$DEPLOYMENT_NAME" -o jsonpath='{.spec.ports[0].targetPort}')"
    log "Service ${DEPLOYMENT_NAME} exists: type=${svc_type} port=${svc_port} targetPort=${svc_target}"
    if [[ "$svc_type" == "LoadBalancer" && "$svc_port" == "$SERVICE_PORT" && "$svc_target" == "$APP_PORT" ]]; then
      log "Resume: service already correct; skipping."
      return 0
    fi
    warn "Service spec differs from ${SERVICE_PORT}->${APP_PORT} LoadBalancer; applying corrected spec."
  fi
  kubectl apply -f - <<EOF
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
}

main() {
  log "GSP305 solution ${MARKER} starting."
  check_cli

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

  ensure_api "container.googleapis.com"
  ensure_api "cloudbuild.googleapis.com"

  # Runtime-validate the pre-provisioned cluster and read its real zone.
  log "Locating pre-provisioned cluster ${CLUSTER_NAME}..."
  gcloud container clusters list --format='table(name,location,status)' 2>/dev/null || true
  ZONE="$(gcloud container clusters list --filter="name=${CLUSTER_NAME}" --format='value(location)' 2>/dev/null | head -n1 || true)"
  if [[ -z "$ZONE" ]]; then
    warn "Cluster ${CLUSTER_NAME} not listed yet (it may still be provisioning). Falling back to the panel zone."
    ZONE="$(gcloud config get-value compute/zone 2>/dev/null || true)"
    if [[ -z "$ZONE" || "$ZONE" == "(unset)" ]]; then
      read -r -p "Enter the zone shown in the lab panel (e.g. us-central1-a): " ZONE
      [[ "$ZONE" =~ ^[a-z]+-[a-z]+[0-9]+-[a-z]$ ]] || die "Invalid zone format: '${ZONE}' (expected e.g. us-central1-a)"
    fi
  fi
  log "Cluster zone (runtime): ${ZONE}"
  wait_cluster_running || die "Pre-provisioned cluster ${CLUSTER_NAME} is not RUNNING in ${ZONE}; see diagnostics above. If the lab panel shows a different zone, rerun after: gcloud config set compute/zone <PANEL_ZONE>"
  gcloud container clusters get-credentials "$CLUSTER_NAME" --zone "$ZONE" || die "get-credentials failed."
  kubectl get nodes -o wide || true

  # ------------- Scenario setup: deploy v1 (skip on resume past Task 3) -------------
  log "Scenario setup: deployment ${DEPLOYMENT_NAME} running ${IMAGE_NAME} v1"
  if kubectl get deployment "$DEPLOYMENT_NAME" >/dev/null 2>&1; then
    local img; img="$(current_image)"
    log "Deployment ${DEPLOYMENT_NAME} already exists with image: ${img}"
    if [[ "$img" == "gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${V2_TAG}" ]]; then
      log "Resume: deployment already on v2; skipping v1 setup."
    elif [[ "$img" == "$V1_IMAGE" ]]; then
      log "Resume: deployment already on v1; skipping creation."
    else
      warn "Deployment image is neither expected v1 nor v2 ('${img}'). Continuing; Task 3 will set it to v2."
    fi
  else
    kubectl create deployment "$DEPLOYMENT_NAME" --image="$V1_IMAGE" \
      || die "Creating the v1 deployment failed."
  fi
  ensure_service
  kubectl rollout status "deployment/${DEPLOYMENT_NAME}" --timeout=300s \
    || { print_diagnostics; die "Initial deployment rollout did not complete within 300s."; }

  # ------------- Tasks 1+2: Build v2 image and push to gcr.io -------------
  log "Tasks 1-2: image gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${V2_TAG}"
  if v2_image_exists; then
    log "Resume: image gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${V2_TAG} already pushed; skipping build/push."
  else
    # Runtime-validate the pre-provisioned archive across all project buckets.
    local archive_uri="" b
    if gsutil -q stat "gs://${PROJECT_ID}/${ARCHIVE_NAME}" 2>/dev/null; then
      archive_uri="gs://${PROJECT_ID}/${ARCHIVE_NAME}"
    else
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
      if ! (cd "$dockerfile_dir" && gcloud builds submit --tag "gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${V2_TAG}" .); then
        warn "Cloud Build failed; falling back to local docker build/push (route: docker)."
        BUILD_ROUTE="docker"
      fi
    fi
    if [[ "$BUILD_ROUTE" == "docker" ]]; then
      command -v docker >/dev/null 2>&1 || die "docker CLI not available for the fallback build route."
      gcloud auth configure-docker gcr.io --quiet || warn "configure-docker reported an issue; continuing."
      (cd "$dockerfile_dir" && docker build -t "gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${V2_TAG}" . \
        && docker push "gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${V2_TAG}") \
        || die "docker build/push failed."
    fi
    v2_image_exists || die "Image gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${V2_TAG} still not visible after build/push."
    log "Image pushed and verified: gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${V2_TAG}"
  fi
  gcloud container images describe "gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${V2_TAG}" --format='value(image_summary.digest)' 2>/dev/null | sed 's/^/Image digest: /' || true

  # ------------- Task 3: Deploy the updated application -------------
  log "Task 3: update deployment ${DEPLOYMENT_NAME} to ${IMAGE_NAME}:${V2_TAG}"
  local target_image="gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${V2_TAG}"
  if [[ "$(current_image)" == "$target_image" ]]; then
    log "Resume: deployment already runs ${target_image}; skipping update."
  else
    local cname; cname="$(current_container_name)"
    [[ -n "$cname" ]] || die "Could not read the container name from deployment ${DEPLOYMENT_NAME}."
    log "Container name (runtime): ${cname}; update route: ${UPDATE_ROUTE}"
    if [[ "$UPDATE_ROUTE" == "kubectl-set-image" ]]; then
      kubectl set image "deployment/${DEPLOYMENT_NAME}" "${cname}=${target_image}" \
        || die "kubectl set image failed."
    else
      kubectl patch deployment "$DEPLOYMENT_NAME" --type=strategic \
        -p "{\"spec\":{\"template\":{\"spec\":{\"containers\":[{\"name\":\"${cname}\",\"image\":\"${target_image}\"}]}}}}" \
        || die "kubectl patch (image update fallback) failed."
    fi
  fi
  ensure_service
  kubectl rollout status "deployment/${DEPLOYMENT_NAME}" --timeout=300s \
    || { print_diagnostics; die "v2 rollout did not complete within 300s."; }
  log "Deployment image now: $(current_image)"

  # ------------- Task 4: Scale out to 2 replicas -------------
  log "Task 4: scale deployment ${DEPLOYMENT_NAME} to ${TARGET_REPLICAS} replicas"
  local replicas
  replicas="$(kubectl get deployment "$DEPLOYMENT_NAME" -o jsonpath='{.spec.replicas}' 2>/dev/null || echo 0)"
  if [[ "$replicas" == "$TARGET_REPLICAS" ]]; then
    log "Resume: deployment already at ${TARGET_REPLICAS} replicas; skipping scale."
  else
    log "Current replicas: ${replicas}; scale route: ${SCALE_ROUTE}"
    if [[ "$SCALE_ROUTE" == "kubectl-scale" ]]; then
      kubectl scale deployment "$DEPLOYMENT_NAME" --replicas="$TARGET_REPLICAS" \
        || die "kubectl scale failed."
    else
      kubectl patch deployment "$DEPLOYMENT_NAME" --type=merge \
        -p "{\"spec\":{\"replicas\":${TARGET_REPLICAS}}}" \
        || die "kubectl patch (scale fallback) failed."
    fi
  fi
  kubectl rollout status "deployment/${DEPLOYMENT_NAME}" --timeout=300s \
    || { print_diagnostics; die "Scale-out rollout did not complete within 300s."; }
  local ready_replicas
  ready_replicas="$(kubectl get deployment "$DEPLOYMENT_NAME" -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo 0)"
  log "Ready replicas: ${ready_replicas}/${TARGET_REPLICAS}"
  [[ "$ready_replicas" == "$TARGET_REPLICAS" ]] || { print_diagnostics; die "Expected ${TARGET_REPLICAS} ready replicas, got ${ready_replicas}."; }

  # ------------- Task 5: Confirm the application is running -------------
  log "Task 5: confirm the service responds with the v2 application"
  SERVICE_IP=""
  poll_service_v2 300 || die "Service v2 readiness poll failed; see diagnostics above."

  echo
  echo "==================== GSP305 ${MARKER} COMPLETE ===================="
  echo "Cluster:    ${CLUSTER_NAME} in ${ZONE}"
  echo "Image:      gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${V2_TAG}"
  echo "Deployment: ${DEPLOYMENT_NAME} -> $(current_image), replicas ${TARGET_REPLICAS}"
  echo "Service:    http://${SERVICE_IP}/  (port ${SERVICE_PORT} -> ${APP_PORT})"
  kubectl get deployment,service,pods -o wide || true
  echo "Now click 'Check my progress' for Tasks 2, 3, 4 and 5."
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
