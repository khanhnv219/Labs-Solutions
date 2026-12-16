#!/usr/bin/env bash
# GSP304 - Build and Deploy a Docker Image to a Kubernetes Cluster: Challenge Lab
# Cloud Architecture: Design, Implement, and Manage (course 640), lab 3 of 6
# Marker: fix3-2026-12-16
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
# fix2 (2026-12-15 audit): cluster resume now verifies status/location/
# machine type/node count from describe JSON and resizes a wrong node count
# (was existence-only); cluster poll normalizes state, fails fast on ERROR
# and describe argument errors, prints elapsed; REST cluster create checks
# HTTP status + error body with a JSON-encoded body (was bare curl -s whose
# HTTP 400 fell through to a 600s poll); ALREADY_EXISTS = resume on cluster
# create; kubectl apply rc is checked and the deployment/service are read
# back and verified (image, containerPort, LB type, 80->8000, selector);
# readiness requires HTTP 200 with a non-empty body (404+Ready no longer
# passes - the echo app serves / with 200, so a 404 means the wrong thing
# answered); http_code double-000 fixed; deployment_ready numeric-guarded;
# prompts die on EOF; gsutil presence checked; Dockerfile picked shallowest.
# Align-on-lab-open: cluster/deployment/image names, machine type, node
# count, ports and the gcr.io registry come from the lab text - stop and
# report if your lab text names different values (newer lab versions may
# use Artifact Registry instead of gcr.io).

set -uo pipefail

SCRIPT_MARKER="fix3-2026-12-16"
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
SERVICE_IP=""

log()  { echo "[gsp304] $*"; }
warn() { echo "[gsp304][WARN] $*" >&2; }
die()  { echo "[gsp304][ERROR] $*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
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

# ---------------------------------------------------------------------------
# Readiness classification (mock-tested).
# Real route polled: GET / on the LoadBalancer external IP. The echo app
# serves its page at the root with HTTP 200, so only 200 + non-empty body
# passes. A 404 means something answered but not the echo app page (wrong
# image/path) - keep polling until timeout, then diagnostics; never pass.
#   200 + body        -> pass
#   200 + empty body  -> fail (keep polling)
#   404/401/403/other -> fail (keep polling; diagnostics at timeout)
# ---------------------------------------------------------------------------
classify_http() {
  # $1 = code, $2 = body non-empty (true/false)
  local code="$1" body_ok="$2"
  if [[ "${code}" == "200" && "${body_ok}" == "true" ]]; then
    echo "pass"; return 0
  fi
  echo "fail"; return 0
}

deployment_ready() {
  local avail
  avail="$(kubectl get deployment "${DEPLOYMENT_NAME}" -o jsonpath='{.status.availableReplicas}' 2>/dev/null || true)"
  avail="$(printf '%s' "${avail}" | tr -d '[:space:]')"
  [[ "${avail}" =~ ^[0-9]+$ ]] || return 1
  (( avail >= 1 ))
}

print_service_diagnostics() {
  echo "----- diagnostics: deployment / pods / service -----"
  kubectl get deployment "${DEPLOYMENT_NAME}" -o wide 2>&1 || true
  kubectl get pods -l "app=${DEPLOYMENT_NAME}" -o wide 2>&1 || true
  kubectl get service "${DEPLOYMENT_NAME}" -o wide 2>&1 || true
  echo "----- diagnostics: describe deployment -----"
  kubectl describe deployment "${DEPLOYMENT_NAME}" 2>&1 | tail -n 40 || true
  echo "----- diagnostics: last 20 log lines -----"
  kubectl logs -l "app=${DEPLOYMENT_NAME}" --tail=20 2>&1 || true
  echo "----- diagnostics: recent events -----"
  kubectl get events --sort-by=.lastTimestamp 2>&1 | tail -n 20 || true
}

poll_service() {
  local timeout_secs="${1:-300}" elapsed=0 ip="" code="" body_file result body_ok diag_done=0 nf_strikes=0 auth_strikes=0
  body_file="$(mktemp)"
  log "Polling service ${DEPLOYMENT_NAME} for an external IP and HTTP 200 (timeout ${timeout_secs}s)..."
  while (( elapsed < timeout_secs )); do
    ip="$(kubectl get service "${DEPLOYMENT_NAME}" -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
    if [[ -n "${ip}" ]]; then
      code="$(curl -s -o "${body_file}" -w '%{http_code}' --max-time 10 "http://${ip}/" 2>/dev/null || true)"
      [[ "${code}" =~ ^[0-9]{3}$ ]] || code="000"
      if [[ -s "${body_file}" ]]; then body_ok="true"; else body_ok="false"; fi
      result="$(classify_http "${code}" "${body_ok}")"
      log "  http://${ip}/ -> HTTP ${code} (body_nonempty=${body_ok}) => ${result} (waited ${elapsed}s/${timeout_secs}s)"
      if [[ "${result}" == "pass" ]]; then
        echo "----- response body (first 20 lines) -----"
        head -n 20 "${body_file}" || true
        echo "-------------------------------------------"
        rm -f "${body_file}"
        SERVICE_IP="${ip}"
        return 0
      fi
      # Readiness classification (sweep 2026-12-16, GSP541 class): Ready+404
      # means the request reached the app and the route/image is wrong - that
      # never heals by polling. 401/403 = auth layer blocks before the app.
      if [[ "${code}" == "404" ]]; then
        warn "  HTTP 404: a server answered but not the echo page at /. Deployment ready: $(deployment_ready && echo true || echo false). Continuing to poll; if this persists the image/path is wrong."
        if deployment_ready; then nf_strikes=$((nf_strikes + 1)); else nf_strikes=0; fi
        if (( nf_strikes >= 3 )); then
          warn "Deployment is Ready but / returns 404 ${nf_strikes} polls in a row - the app was reached and the route/image is wrong, not a startup delay. Stopping early; diagnostics:"
          head -c 300 "${body_file}" || true; echo
          print_service_diagnostics
          rm -f "${body_file}"
          return 1
        fi
      else
        nf_strikes=0
      fi
      case "${code}" in
        401|403)
          auth_strikes=$((auth_strikes + 1))
          if (( auth_strikes >= 3 )); then
            warn "HTTP ${code} persisted ${auth_strikes} polls - an auth/IAM layer blocks the request before the app. Stopping early; diagnostics:"
            print_service_diagnostics
            rm -f "${body_file}"
            return 1
          fi ;;
        *) auth_strikes=0 ;;
      esac
    else
      log "  external IP not assigned yet... (waited ${elapsed}s/${timeout_secs}s)"
    fi
    if (( diag_done == 0 && elapsed >= 150 )); then
      diag_done=1
      warn "Midway check at ${elapsed}s: rollout + pod state:"
      kubectl rollout status "deployment/${DEPLOYMENT_NAME}" --timeout=5s 2>&1 || true
      kubectl get pods -l "app=${DEPLOYMENT_NAME}" -o wide 2>&1 || true
    fi
    sleep 10; elapsed=$((elapsed + 10))
  done
  warn "Service did not become ready within ${timeout_secs}s. Last IP='${ip}' last HTTP='${code}'."
  print_service_diagnostics
  rm -f "${body_file}"
  return 1
}

# ---------------------------------------------------------------------------
# API check-first
# ---------------------------------------------------------------------------
ensure_api() {
  local api="$1"
  # SIGPIPE-safe (sweep 2026-12-16): capture the list first; 'list | grep -qx' under pipefail false-negatives.
  local enabled; enabled="$(gcloud services list --enabled --format='value(config.name)' 2>/dev/null)" || true
  if grep -qx "${api}" <<<"${enabled}"; then
    log "API already enabled: ${api}"
    return 0
  fi
  log "API not listed as enabled, trying to enable: ${api}"
  if gcloud services enable "${api}" 2>&1; then
    log "API enabled: ${api}"
  else
    warn "Could not enable ${api} (permission?). Continuing - the lab usually has it enabled already."
  fi
}

check_cli() {
  command -v gcloud >/dev/null 2>&1 || die "gcloud CLI not found in this session."
  command -v kubectl >/dev/null 2>&1 || die "kubectl not found in this session."
  command -v python3 >/dev/null 2>&1 || die "python3 not found (needed for JSON read-backs). Run this in Cloud Shell."
  if cli_help_has gcloud container clusters create "--num-nodes" \
     && cli_help_has gcloud container clusters create "--machine-type"; then
    CLUSTER_CREATE_ROUTE="gcloud-cli"
  else
    CLUSTER_CREATE_ROUTE="rest-api"
    warn "gcloud container clusters create lacks expected flags; will use the GKE REST API fallback."
  fi
  if gcloud builds submit --help >/dev/null 2>&1; then
    BUILD_ROUTE="cloud-build"
  else
    BUILD_ROUTE="docker"
    warn "gcloud builds submit not available; will use local docker build/push."
  fi
  log "Cluster create route: ${CLUSTER_CREATE_ROUTE}; image build route: ${BUILD_ROUTE}"
}

# Cluster verdict from describe JSON. Prints:
# OK / WRONG_MACHINE / WRONG_NODES / WRONG_LOCATION / STATUS_ERROR / NOT_RUNNING / PARSE_FAIL
cluster_verdict() {
  ZONE="${ZONE}" MACHINE_TYPE="${MACHINE_TYPE}" NUM_NODES="${NUM_NODES}" python3 -c 'import json,os,sys
try:
    d=json.load(sys.stdin)
except Exception:
    print("PARSE_FAIL"); sys.exit(0)
if not isinstance(d,dict) or not d.get("name"):
    print("PARSE_FAIL"); sys.exit(0)
status=(d.get("status") or "").upper()
if status=="ERROR":
    print("STATUS_ERROR"); sys.exit(0)
loc=d.get("location") or d.get("zone") or ""
if loc and loc!=os.environ["ZONE"]:
    print("WRONG_LOCATION"); sys.exit(0)
mt=""
pools=d.get("nodePools") or []
if pools:
    mt=((pools[0].get("config") or {}).get("machineType") or "")
if not mt:
    mt=((d.get("nodeConfig") or {}).get("machineType") or "")
if mt and mt!=os.environ["MACHINE_TYPE"]:
    print("WRONG_MACHINE"); sys.exit(0)
count=d.get("currentNodeCount")
if count is None and pools:
    count=sum(int(p.get("initialNodeCount") or 0) for p in pools)
try:
    count=int(count)
except Exception:
    count=None
if count is not None and count!=int(os.environ["NUM_NODES"]):
    print("WRONG_NODES"); sys.exit(0)
if status and status!="RUNNING":
    print("NOT_RUNNING"); sys.exit(0)
print("OK")' 2>/dev/null || echo "PARSE_FAIL"
}

cluster_json() {
  local out err
  if out="$(gcloud container clusters describe "${CLUSTER_NAME}" --zone "${ZONE}" --format=json 2>/tmp/gsp304-err.$$)"; then
    rm -f /tmp/gsp304-err.$$; printf '%s' "${out}"; return 0
  fi
  err="$(cat /tmp/gsp304-err.$$ 2>/dev/null)"; rm -f /tmp/gsp304-err.$$
  if grep -qiE 'not found|NOT_FOUND|404' <<<"${err}"; then
    return 1
  fi
  warn "Cluster describe failed (not a plain not-found): ${err}"
  die "Cannot determine whether cluster ${CLUSTER_NAME} exists. Fix the error above and rerun."
}

create_cluster_rest() {
  local body_file; body_file="$(mktemp)"
  CLUSTER_NAME="${CLUSTER_NAME}" NUM_NODES="${NUM_NODES}" MACHINE_TYPE="${MACHINE_TYPE}" \
  python3 -c 'import json,os,sys
json.dump({"cluster": {"name": os.environ["CLUSTER_NAME"],
  "initialNodeCount": int(os.environ["NUM_NODES"]),
  "nodeConfig": {"machineType": os.environ["MACHINE_TYPE"]}}}, sys.stdout)' > "${body_file}" \
    || { rm -f "${body_file}"; die "Could not build the REST cluster body (python3 JSON encoder failed)."; }
  python3 -m json.tool "${body_file}" >/dev/null || { rm -f "${body_file}"; die "Generated REST body is not valid JSON."; }
  rest_request POST "https://container.googleapis.com/v1/projects/${PROJECT_ID}/locations/${ZONE}/clusters" "${body_file}"
  rm -f "${body_file}"
  if rest_error_present; then
    if [[ "${REST_CODE}" == "409" ]] || grep -qi 'alreadyExists' <<<"${REST_BODY}"; then
      log "REST create: cluster already exists (HTTP ${REST_CODE}) - resume."
      return 0
    fi
    warn "REST cluster creation failed (HTTP ${REST_CODE}). Response:"
    echo "${REST_BODY}" >&2
    return 1
  fi
  log "REST cluster creation accepted (HTTP ${REST_CODE})."
  return 0
}

wait_cluster_running() {
  local timeout_secs=600 elapsed=0 status="" raw err fails=0
  log "Waiting for cluster ${CLUSTER_NAME} in ${ZONE} to reach RUNNING (timeout ${timeout_secs}s)..."
  while (( elapsed < timeout_secs )); do
    if raw="$(gcloud container clusters describe "${CLUSTER_NAME}" --zone "${ZONE}" --format='value(status)' 2>/tmp/gsp304-err.$$)"; then
      status="$(normalize_state "${raw}")"
    else
      err="$(cat /tmp/gsp304-err.$$ 2>/dev/null)"; rm -f /tmp/gsp304-err.$$
      fails=$(( fails + 1 ))
      warn "Cluster describe failed (${fails}): ${err}"
      if grep -qiE 'unrecognized arguments|invalid choice|no such flag' <<<"${err}"; then
        die "Describe hit a CLI argument error - not polling further."
      fi
      (( fails >= 3 )) && die "Cluster describe failed 3 times in a row. See stderr above."
      status=""
    fi
    rm -f /tmp/gsp304-err.$$
    log "  cluster status: ${status:-unknown} (waited ${elapsed}s/${timeout_secs}s)"
    [[ "${status}" == "RUNNING" ]] && return 0
    case "${status}" in
      ERROR|STOPPING)
        warn "Cluster entered ${status}. Describe output:"
        gcloud container clusters describe "${CLUSTER_NAME}" --zone "${ZONE}" 2>&1 | tail -n 40 || true
        die "Cluster ${CLUSTER_NAME} is ${status}; polling will not fix it. See statusMessage/conditions above." ;;
    esac
    sleep 15; elapsed=$((elapsed + 15))
  done
  warn "Cluster did not reach RUNNING within ${timeout_secs}s (last status: ${status})."
  gcloud container clusters describe "${CLUSTER_NAME}" --zone "${ZONE}" 2>&1 | tail -n 40 || true
  return 1
}

# Image existence: 0 = exists, 1 = plain not-found, 2 = real error (printed).
image_state() {
  local err
  if gcloud container images describe "gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${IMAGE_TAG}" >/dev/null 2>/tmp/gsp304-err.$$; then
    rm -f /tmp/gsp304-err.$$; return 0
  fi
  err="$(cat /tmp/gsp304-err.$$ 2>/dev/null)"; rm -f /tmp/gsp304-err.$$
  if grep -qiE 'not found|NOT_FOUND|404|manifest unknown|NAME_UNKNOWN' <<<"${err}"; then
    return 1
  fi
  warn "Image describe failed (not a plain not-found): ${err}"
  return 2
}

# Deployment/service verdict from kubectl -o json (two docs concatenated
# with a line containing only ---JSON---). Prints OK / WRONG_IMAGE /
# WRONG_CONTAINER_PORT / WRONG_SELECTOR / SVC_NOT_LB / WRONG_SVC_PORT /
# WRONG_TARGET_PORT / PARSE_FAIL.
workload_verdict() {
  IMAGE="gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${IMAGE_TAG}" DEPLOYMENT_NAME="${DEPLOYMENT_NAME}" \
  APP_PORT="${APP_PORT}" SERVICE_PORT="${SERVICE_PORT}" python3 -c 'import json,os,sys
raw=sys.stdin.read()
parts=raw.split("---JSON---")
if len(parts)!=2:
    print("PARSE_FAIL"); sys.exit(0)
try:
    dep=json.loads(parts[0]); svc=json.loads(parts[1])
except Exception:
    print("PARSE_FAIL"); sys.exit(0)
if not isinstance(dep,dict) or not isinstance(svc,dict):
    print("PARSE_FAIL"); sys.exit(0)
spec=dep.get("spec") or {}
tmpl=(spec.get("template") or {})
labels=((tmpl.get("metadata") or {}).get("labels") or {})
sel=((spec.get("selector") or {}).get("matchLabels") or {})
if labels.get("app")!=os.environ["DEPLOYMENT_NAME"] or sel.get("app")!=os.environ["DEPLOYMENT_NAME"]:
    print("WRONG_SELECTOR"); sys.exit(0)
containers=((tmpl.get("spec") or {}).get("containers") or [])
if not containers:
    print("PARSE_FAIL"); sys.exit(0)
c=containers[0]
if (c.get("image") or "")!=os.environ["IMAGE"]:
    print("WRONG_IMAGE"); sys.exit(0)
ports=c.get("ports") or []
if not any(int(p.get("containerPort") or 0)==int(os.environ["APP_PORT"]) for p in ports):
    print("WRONG_CONTAINER_PORT"); sys.exit(0)
sspec=svc.get("spec") or {}
if (sspec.get("type") or "")!="LoadBalancer":
    print("SVC_NOT_LB"); sys.exit(0)
if (sspec.get("selector") or {}).get("app")!=os.environ["DEPLOYMENT_NAME"]:
    print("WRONG_SELECTOR"); sys.exit(0)
sports=sspec.get("ports") or []
if not sports:
    print("PARSE_FAIL"); sys.exit(0)
sp=sports[0]
if int(sp.get("port") or 0)!=int(os.environ["SERVICE_PORT"]):
    print("WRONG_SVC_PORT"); sys.exit(0)
tp=sp.get("targetPort")
if tp is not None and str(tp)!=os.environ["APP_PORT"]:
    print("WRONG_TARGET_PORT"); sys.exit(0)
print("OK")' 2>/dev/null || echo "PARSE_FAIL"
}

main() {
  log "GSP304 solution ${SCRIPT_MARKER} starting."
  log "Align-on-lab-open: cluster ${CLUSTER_NAME} (${NUM_NODES} x ${MACHINE_TYPE}), image gcr.io/<PROJECT>/${IMAGE_NAME}:${IMAGE_TAG}, deployment/service ${DEPLOYMENT_NAME} ${SERVICE_PORT}->${APP_PORT} - stop and report if your lab text differs."

  check_cli

  PROJECT_ID="$(gcloud config get-value project 2>/dev/null | tr -d '[:space:]' || true)"
  if [[ -z "${PROJECT_ID}" || "${PROJECT_ID}" == "(unset)" ]]; then
    PROJECT_ID="${DEVSHELL_PROJECT_ID:-}"
  fi
  if [[ -z "${PROJECT_ID}" ]]; then
    local projects count
    projects="$(gcloud projects list --format='value(projectId)' 2>/dev/null || true)"
    count="$(printf '%s' "${projects}" | grep -c . || true)"
    if [[ "${count}" == "1" ]]; then
      PROJECT_ID="$(printf '%s' "${projects}" | head -n1)"
    else
      echo "Could not auto-detect a single project. Projects visible:"
      echo "${projects}"
      prompt_required PROJECT_ID "Enter the lab Project ID exactly as shown in the lab panel: "
      [[ "${PROJECT_ID}" =~ ^[a-z][a-z0-9-]{4,28}[a-z0-9]$ ]] || die "Invalid Project ID format: '${PROJECT_ID}'"
    fi
  fi
  log "Project ID: ${PROJECT_ID}"
  gcloud config set project "${PROJECT_ID}" >/dev/null 2>&1 || true

  ZONE="$(gcloud container clusters list --filter="name=${CLUSTER_NAME}" --format='value(location)' 2>/dev/null | head -n1 || true)"
  if [[ -n "${ZONE}" ]]; then
    log "Zone from existing ${CLUSTER_NAME}: ${ZONE}"
  else
    ZONE="$(gcloud config get-value compute/zone 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ -n "${ZONE}" && "${ZONE}" != "(unset)" ]]; then
      log "Zone from gcloud config (lab panel default zone): ${ZONE}"
    else
      prompt_required ZONE "Enter the zone shown in the lab panel (e.g. us-central1-a): "
      [[ "${ZONE}" =~ ^[a-z]+-[a-z]+[0-9]+-[a-z]$ ]] || die "Invalid zone format: '${ZONE}' (expected e.g. us-central1-a)"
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
  local cjson cverdict
  if cjson="$(cluster_json)"; then
    cverdict="$(cluster_verdict <<<"${cjson}")"
    log "Existing cluster verdict: ${cverdict}"
    case "${cverdict}" in
      OK|NOT_RUNNING) log "Resume: cluster ${CLUSTER_NAME} exists in ${ZONE} with the lab shape." ;;
      WRONG_NODES)
        warn "Cluster node count differs from ${NUM_NODES}; resizing the default pool."
        gcloud container clusters resize "${CLUSTER_NAME}" --zone "${ZONE}" --num-nodes "${NUM_NODES}" --quiet \
          || die "Cluster resize failed."
        cjson="$(cluster_json)" || die "Cluster unreadable after resize."
        cverdict="$(cluster_verdict <<<"${cjson}")"
        [[ "${cverdict}" == "OK" || "${cverdict}" == "NOT_RUNNING" ]] || die "Cluster still fails verification after resize (verdict: ${cverdict})." ;;
      WRONG_MACHINE)
        die "Cluster ${CLUSTER_NAME} exists with a different machine type than ${MACHINE_TYPE}. Delete it in the console (or report the lab-text machine type) and rerun." ;;
      WRONG_LOCATION)
        die "Cluster ${CLUSTER_NAME} exists in a different location than ${ZONE}. The grader checks the panel zone; delete that cluster or fix the zone, then rerun. This script will not delete it for you." ;;
      STATUS_ERROR)
        gcloud container clusters describe "${CLUSTER_NAME}" --zone "${ZONE}" 2>&1 | tail -n 40 || true
        die "Cluster ${CLUSTER_NAME} is in ERROR state. See statusMessage/conditions above." ;;
      *) die "Could not parse the existing cluster describe output (verdict: ${cverdict})." ;;
    esac
  else
    if [[ "${CLUSTER_CREATE_ROUTE}" == "gcloud-cli" ]]; then
      run_create_or_exists "Cluster create" gcloud container clusters create "${CLUSTER_NAME}" \
        --zone "${ZONE}" --machine-type "${MACHINE_TYPE}" --num-nodes "${NUM_NODES}" \
        || die "Cluster creation failed."
    else
      create_cluster_rest || die "Cluster creation (REST) failed."
    fi
    local waited=0; cjson=""
    while (( waited < 180 )); do
      if cjson="$(cluster_json)"; then break; fi
      log "Waiting for cluster to become readable (waited ${waited}s/180s)"
      sleep 10; waited=$(( waited + 10 ))
    done
    [[ -n "${cjson}" ]] || die "Cluster still not readable after create."
    cverdict="$(cluster_verdict <<<"${cjson}")"
    case "${cverdict}" in
      OK|NOT_RUNNING) log "Read-back: cluster created with the lab shape (verdict: ${cverdict})." ;;
      *) die "Created cluster fails verification (verdict: ${cverdict})." ;;
    esac
  fi
  wait_cluster_running || die "Cluster is not RUNNING; see diagnostics above."
  if ! gcloud container clusters get-credentials "${CLUSTER_NAME}" --zone "${ZONE}" 2>/tmp/gsp304-err.$$; then
    local gerr; gerr="$(cat /tmp/gsp304-err.$$ 2>/dev/null)"; rm -f /tmp/gsp304-err.$$
    warn "get-credentials --zone failed: ${gerr}"
    if grep -qiE 'unrecognized arguments|invalid choice|no such flag' <<<"${gerr}"; then
      warn "Retrying get-credentials with --location."
      gcloud container clusters get-credentials "${CLUSTER_NAME}" --location "${ZONE}" || die "get-credentials failed (both --zone and --location)."
    else
      die "get-credentials failed. See stderr above."
    fi
  fi
  rm -f /tmp/gsp304-err.$$
  local nodes_ready
  nodes_ready="$(kubectl get nodes -o json 2>/dev/null | python3 -c 'import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    print(0); sys.exit(0)
n=0
for item in d.get("items",[]):
    for c in ((item.get("status") or {}).get("conditions") or []):
        if c.get("type")=="Ready" and c.get("status")=="True":
            n+=1
print(n)' || echo 0)"
  log "Nodes Ready: ${nodes_ready} (expected ${NUM_NODES})"
  kubectl get nodes -o wide 2>&1 || true

  # ------------- Tasks 2+3: Build tagged image and push to gcr.io -------------
  log "Tasks 2-3: image gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${IMAGE_TAG}"
  local istate=0
  image_state; istate=$?
  if (( istate == 0 )); then
    local digest
    digest="$(gcloud container images describe "gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${IMAGE_TAG}" --format='value(image_summary.digest)' 2>/dev/null || true)"
    log "Resume: image already pushed (digest: ${digest:-unknown}); skipping build/push."
    warn "If this tag was pushed by an earlier wrong build, delete the tag in the registry and rerun to rebuild."
  else
    (( istate == 2 )) && warn "Image existence check hit a real error (above); proceeding to build/push, which will surface the real failure if the registry is unreachable."
    command -v gsutil >/dev/null 2>&1 || die "gsutil not found (needed to fetch ${ARCHIVE_NAME}). Run this in Cloud Shell."
    local archive_uri=""
    if gsutil -q stat "gs://${PROJECT_ID}/${ARCHIVE_NAME}" 2>/dev/null; then
      archive_uri="gs://${PROJECT_ID}/${ARCHIVE_NAME}"
    else
      warn "${ARCHIVE_NAME} not in gs://${PROJECT_ID}/; searching all project buckets..."
      local b
      while IFS= read -r b; do
        [[ -n "${b}" ]] || continue
        if gsutil -q stat "${b}${ARCHIVE_NAME}" 2>/dev/null; then archive_uri="${b}${ARCHIVE_NAME}"; break; fi
      done <<<"$(gsutil ls 2>/dev/null || true)"
    fi
    [[ -n "${archive_uri}" ]] || die "${ARCHIVE_NAME} not found in any project bucket. Buckets seen: $(gsutil ls 2>/dev/null | tr '\n' ' ')"
    log "Archive found: ${archive_uri}"

    rm -rf "${WORK_DIR}"; mkdir -p "${WORK_DIR}"
    gsutil cp "${archive_uri}" "${WORK_DIR}/" || die "Download of ${archive_uri} failed."
    (cd "${WORK_DIR}" && tar -xzf "${ARCHIVE_NAME}") || die "Extracting ${ARCHIVE_NAME} failed."
    local dockerfile_dir
    dockerfile_dir="$(find "${WORK_DIR}" -name Dockerfile -print 2>/dev/null | awk '{print gsub(/\//,"/"), $0}' | sort -n | head -n1 | cut -d' ' -f2-)"
    dockerfile_dir="$(dirname "${dockerfile_dir}")"
    [[ -n "${dockerfile_dir}" && -f "${dockerfile_dir}/Dockerfile" ]] || die "No Dockerfile found after extracting ${ARCHIVE_NAME} in ${WORK_DIR}."
    log "Build context (shallowest Dockerfile dir): ${dockerfile_dir}"
    grep -iE '^(FROM|ENTRYPOINT|EXPOSE)' "${dockerfile_dir}/Dockerfile" || true

    if [[ "${BUILD_ROUTE}" == "cloud-build" ]]; then
      log "Building and pushing with Cloud Build (route: cloud-build)..."
      if ! (cd "${dockerfile_dir}" && gcloud builds submit --tag "gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${IMAGE_TAG}" .); then
        warn "Cloud Build failed (output above); falling back to local docker build/push (route: docker)."
        BUILD_ROUTE="docker"
      fi
    fi
    if [[ "${BUILD_ROUTE}" == "docker" ]]; then
      command -v docker >/dev/null 2>&1 || die "docker CLI not available for the fallback build route."
      gcloud auth configure-docker gcr.io --quiet || warn "configure-docker reported an issue; continuing."
      (cd "${dockerfile_dir}" && docker build -t "gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${IMAGE_TAG}" . \
        && docker push "gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${IMAGE_TAG}") \
        || die "docker build/push failed."
    fi
    image_state; istate=$?
    (( istate == 0 )) || die "Image gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${IMAGE_TAG} still not visible after build/push (state=${istate})."
    log "Image pushed and verified: gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${IMAGE_TAG}"
  fi
  gcloud container images describe "gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${IMAGE_TAG}" --format='value(image_summary.digest)' 2>/dev/null | sed 's/^/Image digest: /' || true

  # ---------------- Task 4: Deploy the application ----------------
  log "Task 4: deployment ${DEPLOYMENT_NAME} + LoadBalancer service ${SERVICE_PORT} -> ${APP_PORT}"
  local apply_out
  if ! apply_out="$(kubectl apply -f - 2>&1 <<EOF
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
)"; then
    warn "kubectl apply failed:"
    echo "${apply_out}" >&2
    print_service_diagnostics
    die "kubectl apply failed. See output above."
  fi
  log "kubectl apply: ${apply_out}"

  local dep_json svc_json wverdict
  dep_json="$(kubectl get deployment "${DEPLOYMENT_NAME}" -o json 2>/dev/null || true)"
  svc_json="$(kubectl get service "${DEPLOYMENT_NAME}" -o json 2>/dev/null || true)"
  wverdict="$(printf '%s\n---JSON---\n%s\n' "${dep_json}" "${svc_json}" | workload_verdict)"
  log "Workload read-back verdict: ${wverdict}"
  [[ "${wverdict}" == "OK" ]] || { print_service_diagnostics; die "Deployment/service read-back fails verification (verdict: ${wverdict})."; }
  log "Read-back: deployment image/port/selector and LoadBalancer ${SERVICE_PORT}->${APP_PORT} verified."

  kubectl rollout status "deployment/${DEPLOYMENT_NAME}" --timeout=300s \
    || { print_service_diagnostics; die "Rollout did not complete within 300s."; }

  SERVICE_IP=""
  poll_service 300 || die "Service readiness poll failed; see diagnostics above."

  echo
  echo "==================== GSP304 ${SCRIPT_MARKER} COMPLETE ===================="
  echo "Cluster:    ${CLUSTER_NAME} in ${ZONE} (${NUM_NODES} x ${MACHINE_TYPE})"
  echo "Image:      gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${IMAGE_TAG}"
  echo "Deployment: ${DEPLOYMENT_NAME} (container ${IMAGE_NAME})"
  echo "Service:    http://${SERVICE_IP}/  (port ${SERVICE_PORT} -> ${APP_PORT})"
  kubectl get deployment,service,pods -o wide 2>&1 || true
  echo "Now click 'Check my progress' for Task 1, Task 3, and both Task 4 checks."
  echo "If Task 4 stays at 0 despite the service responding above, re-check that"
  echo "the cluster zone (${ZONE}) matches the zone in the lab panel exactly."
}

if [[ "${GSP304_LIB_ONLY:-0}" == "1" ]]; then
  :
elif [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
