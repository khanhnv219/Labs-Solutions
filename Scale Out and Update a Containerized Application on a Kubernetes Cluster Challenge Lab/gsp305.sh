#!/usr/bin/env bash
# GSP305 - Scale Out and Update a Containerized Application on a Kubernetes Cluster: Challenge Lab
# Cloud Architecture: Design, Implement, and Manage (course 640), lab 4 of 6
# Marker: fix2-2026-12-15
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

MARKER="fix2-2026-12-15"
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
  code="$(printf '%s' "$code" | tr -d '[:space:]')"
  if [[ "$code" == "200" ]] && printf '%s' "$body" | grep -qiE '(^|[^a-z0-9])v2([^a-z0-9]|$)|2\.0\.0|version[^0-9]*2([^0-9]|$)'; then
    echo "pass"; return 0
  fi
  echo "fail"; return 0
}

# --- shared helpers (fix2) -------------------------------------------------
normalize_state() {
  local v="$1"
  v="$(printf '%s' "$v" | tr -d '[:space:]' | tr '[:lower:]' '[:upper:]')"
  v="${v#JOB_STATE_}"; v="${v#STATUS_}"
  printf '%s' "$v"
}

# cluster_state_verdict <raw> -> PASS / RETRY / FAIL
cluster_state_verdict() {
  case "$(normalize_state "$1")" in
    RUNNING) echo "PASS" ;;
    ERROR|STOPPING) echo "FAIL" ;;
    *) echo "RETRY" ;;
  esac
}

is_already_exists() {
  printf '%s' "$1" | grep -qiE 'already exists|alreadyexists|ALREADY_EXISTS|already-exists'
}

is_not_found() {
  printf '%s' "$1" | grep -qiE 'notfound|not found|does not exist|no such|404'
}

# prompt_required <VAR> <prompt> <regex> <errmsg>: EOF dies explicitly.
prompt_required() {
  local var="$1" prompt="$2" regex="$3" errmsg="$4" value=""
  if ! read -r -p "$prompt" value; then
    die "No input received (EOF) while waiting for: ${prompt} Rerun in an interactive Cloud Shell and copy the value from the lab panel/task text."
  fi
  [[ "$value" =~ $regex ]] || die "$errmsg (got: '${value}')"
  printf -v "$var" '%s' "$value"
}

# run_capture <cmd...>: plain-call helper; sets globals RC_CODE RC_OUT RC_ERR.
RC_CODE=0; RC_OUT=""; RC_ERR=""
run_capture() {
  local err_file=""
  err_file="$(mktemp)"
  RC_OUT="$("$@" 2>"$err_file")"; RC_CODE=$?
  RC_ERR="$(cat "$err_file" 2>/dev/null || true)"
  rm -f "$err_file"
  return 0
}

# json_patch_file <python-expr-building-dict>: writes encoder-built JSON to a
# temp file, parse-tests it, prints the path. Caller removes the file.
make_json_file() {
  local py="$1" out=""
  out="$(mktemp /tmp/gsp305_patch.XXXXXX.json)"
  if ! python3 -c "$py" > "$out"; then rm -f "$out"; die "Building a JSON patch payload failed."; fi
  if ! python3 -m json.tool "$out" >/dev/null; then rm -f "$out"; die "Generated JSON patch payload did not parse."; fi
  printf '%s' "$out"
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
  local timeout_secs="${1:-300}" elapsed=0 ip="" code="" body="" result="" body_file="" err_strikes=0 forbidden_strikes=0 corrected=0
  body_file="$(mktemp)"
  log "Polling service ${DEPLOYMENT_NAME} for HTTP 200 with v2 output (timeout ${timeout_secs}s)..."
  while [[ "$elapsed" -lt "$timeout_secs" ]]; do
    run_capture kubectl get service "$DEPLOYMENT_NAME" -o jsonpath='{.status.loadBalancer.ingress[0].ip}'
    ip="$(printf '%s' "$RC_OUT" | tr -d '[:space:]')"
    if [[ "$RC_CODE" -ne 0 ]]; then
      err_strikes=$((err_strikes + 1))
      if [[ "$err_strikes" -eq 1 ]]; then warn "kubectl get service failed (stderr follows): ${RC_ERR}"; fi
      if printf '%s' "$RC_ERR" | grep -qiE 'unrecognized|unknown flag|unknown shorthand'; then
        rm -f "$body_file"; print_diagnostics; die "kubectl get service rejected its arguments (see stderr above); not polling blind."
      fi
      if [[ "$err_strikes" -ge 3 ]]; then
        rm -f "$body_file"; print_diagnostics; die "kubectl get service failed 3 times in a row; last stderr: ${RC_ERR}"
      fi
    else
      err_strikes=0
    fi
    if [[ -n "$ip" ]]; then
      code="$(curl -s -o "$body_file" -w '%{http_code}' --max-time 10 "http://${ip}/" 2>/dev/null || echo 000)"
      body="$(cat "$body_file" 2>/dev/null || true)"
      result="$(classify_http "$code" "$body")"
      log "  [${elapsed}s/${timeout_secs}s] http://${ip}/ -> HTTP ${code} => ${result}"
      if [[ "$result" == "pass" ]]; then
        echo "----- response body (first 20 lines) -----"
        head -n 20 "$body_file" || true
        echo "-------------------------------------------"
        rm -f "$body_file"
        SERVICE_IP="$ip"
        return 0
      fi
      if [[ "$code" == "401" || "$code" == "403" ]]; then
        forbidden_strikes=$((forbidden_strikes + 1))
        if [[ "$forbidden_strikes" -ge 3 ]]; then
          rm -f "$body_file"; print_diagnostics
          die "Service returned HTTP ${code} three times in a row (identity/IAM or app auth blocking); not waiting the full poll. See diagnostics above."
        fi
      else
        forbidden_strikes=0
      fi
      if [[ "$code" == "200" ]]; then
        log "  (200 but no v2 marker yet - old pods may still be answering; body snippet: $(printf '%s' "$body" | head -c 120 | tr '\n' ' '))"
      fi
    else
      log "  [${elapsed}s/${timeout_secs}s] external IP not assigned yet..."
    fi
    if [[ "$elapsed" -ge 120 && "$corrected" -eq 0 ]]; then
      corrected=1
      log "Corrective action at ${elapsed}s: re-verifying service spec and endpoints..."
      ensure_service || warn "ensure_service corrective pass reported an issue; continuing poll."
      kubectl get endpoints "$DEPLOYMENT_NAME" -o wide 2>&1 || true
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
  run_capture gcloud services list --enabled --format='value(config.name)'
  if [[ "$RC_CODE" -ne 0 ]]; then
    warn "Listing enabled APIs failed (stderr: ${RC_ERR}); will still try to enable ${api}."
  fi
  if printf '%s\n' "$RC_OUT" | grep -qx "$api"; then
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

# help_has_flag <help-text> <flag>: whole-token match (singular is a prefix of
# plural, so check the exact token, plural first where relevant).
help_has_flag() {
  printf '%s' "$1" | grep -qE "(^|[^A-Za-z0-9_-])${2}([^A-Za-z0-9_-]|$)"
}

check_cli() {
  command -v gcloud >/dev/null 2>&1 || die "gcloud CLI not found in this session."
  command -v kubectl >/dev/null 2>&1 || die "kubectl not found in this session."
  command -v gsutil >/dev/null 2>&1 || die "gsutil not found in this session (needed to fetch ${ARCHIVE_NAME}). Open Cloud Shell (gsutil is preinstalled) and rerun."
  command -v python3 >/dev/null 2>&1 || die "python3 not found in this session (needed for JSON parsing/payloads)."
  command -v curl >/dev/null 2>&1 || die "curl not found in this session."
  local builds_help=""
  builds_help="$(gcloud builds submit --help 2>/dev/null || true)"
  if [[ -n "$builds_help" ]] && help_has_flag "$builds_help" "--tag"; then
    BUILD_ROUTE="cloud-build"
  else
    BUILD_ROUTE="docker"
    warn "gcloud builds submit --tag not detected in this gcloud build; will use local docker build/push."
  fi
  local cred_help=""
  cred_help="$(gcloud container clusters get-credentials --help 2>/dev/null || true)"
  if help_has_flag "$cred_help" "--location"; then
    LOC_FLAG_NAME="--location"
  else
    LOC_FLAG_NAME=""
    warn "gcloud container clusters get-credentials has no --location flag in this build; will use --zone/--region by location shape."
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
  log "Build route: ${BUILD_ROUTE}; update route: ${UPDATE_ROUTE}; scale route: ${SCALE_ROUTE}; cluster location flag: ${LOC_FLAG_NAME:-<zone/region by shape>}"
}

# loc_args: sets LOC_ARGS array for the detected cluster location.
loc_args() {
  LOC_ARGS=()
  if [[ -n "${LOC_FLAG_NAME:-}" ]]; then
    LOC_ARGS=("$LOC_FLAG_NAME" "$ZONE")
  elif [[ "$ZONE" =~ -[a-z]$ ]]; then
    LOC_ARGS=(--zone "$ZONE")
  else
    LOC_ARGS=(--region "$ZONE")
  fi
}

wait_cluster_running() {
  local timeout_secs=600 elapsed=0 status="" verdict="" err_strikes=0 relisted=0
  loc_args
  log "Waiting for pre-provisioned cluster ${CLUSTER_NAME} at ${ZONE} to reach RUNNING (timeout ${timeout_secs}s)..."
  while [[ "$elapsed" -lt "$timeout_secs" ]]; do
    run_capture gcloud container clusters describe "$CLUSTER_NAME" "${LOC_ARGS[@]}" --format='value(status)'
    if [[ "$RC_CODE" -ne 0 ]]; then
      err_strikes=$((err_strikes + 1))
      if [[ "$err_strikes" -eq 1 ]]; then warn "Cluster describe failed (stderr follows): ${RC_ERR}"; fi
      if printf '%s' "$RC_ERR" | grep -qiE 'unrecognized arguments|unrecognized argument'; then
        warn "Describe rejected its location flag; flipping to --zone/--region by location shape and retrying once."
        LOC_FLAG_NAME=""; loc_args
        run_capture gcloud container clusters describe "$CLUSTER_NAME" "${LOC_ARGS[@]}" --format='value(status)'
        [[ "$RC_CODE" -eq 0 ]] || die "Cluster describe still failing after flag flip. Stderr: ${RC_ERR}"
        err_strikes=0
      elif [[ "$err_strikes" -ge 3 ]]; then
        die "Cluster describe failed 3 times in a row; not polling blind. Last stderr: ${RC_ERR}"
      fi
    else
      err_strikes=0
    fi
    status="$(printf '%s' "$RC_OUT" | head -n1)"
    verdict="$(cluster_state_verdict "$status")"
    log "  [${elapsed}s/${timeout_secs}s] cluster status: ${status:-<empty>} -> ${verdict}"
    [[ "$verdict" == "PASS" ]] && return 0
    if [[ "$verdict" == "FAIL" ]]; then
      gcloud container clusters describe "$CLUSTER_NAME" "${LOC_ARGS[@]}" 2>&1 | tail -n 40 || true
      die "Cluster ${CLUSTER_NAME} entered terminal state $(normalize_state "$status"); see describe output above."
    fi
    if [[ "$elapsed" -ge 180 && "$relisted" -eq 0 ]]; then
      relisted=1
      log "Corrective action at ${elapsed}s: re-listing clusters to confirm the location..."
      local reloc=""
      reloc="$(gcloud container clusters list --filter="name=${CLUSTER_NAME}" --format='value(location)' 2>/dev/null | head -n1 || true)"
      if [[ -n "$reloc" && "$reloc" != "$ZONE" ]]; then
        warn "Cluster location is actually ${reloc} (was polling ${ZONE}); switching."
        ZONE="$reloc"; loc_args
      fi
    fi
    sleep 15; elapsed=$((elapsed + 15))
  done
  warn "Cluster did not reach RUNNING within ${timeout_secs}s (last status: ${status})."
  gcloud container clusters describe "$CLUSTER_NAME" "${LOC_ARGS[@]}" 2>&1 | tail -n 40 || true
  return 1
}

IMG_ERR=""
# v2_image_exists: 0=exists, 1=absent (not-found), 2=unknown (other error; IMG_ERR set)
v2_image_exists() {
  run_capture gcloud container images describe "gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${V2_TAG}" --format='value(image_summary.digest)'
  IMG_ERR="$RC_ERR"
  if [[ "$RC_CODE" -eq 0 && -n "$(printf '%s' "$RC_OUT" | tr -d '[:space:]')" ]]; then
    IMG_DIGEST="$(printf '%s' "$RC_OUT" | head -n1 | tr -d '[:space:]')"
    return 0
  fi
  if is_not_found "$RC_ERR"; then return 1; fi
  if [[ "$RC_CODE" -eq 0 ]]; then return 1; fi
  return 2
}

# deployment_json: plain-call helper; sets global DEPLOY_JSON. rc1 if NotFound;
# dies on other errors after one retry (never call inside $(...) - die must
# reach the main shell).
DEPLOY_JSON=""
deployment_json() {
  run_capture kubectl get deployment "$DEPLOYMENT_NAME" -o json
  if [[ "$RC_CODE" -ne 0 ]]; then
    if is_not_found "$RC_ERR"; then DEPLOY_JSON=""; return 1; fi
    warn "kubectl get deployment failed (stderr: ${RC_ERR}); retrying once..."
    sleep 5
    run_capture kubectl get deployment "$DEPLOYMENT_NAME" -o json
    if [[ "$RC_CODE" -ne 0 ]]; then
      if is_not_found "$RC_ERR"; then DEPLOY_JSON=""; return 1; fi
      die "kubectl get deployment ${DEPLOYMENT_NAME} keeps failing. Stderr: ${RC_ERR}"
    fi
  fi
  DEPLOY_JSON="$RC_OUT"
  return 0
}

# deployment_field <python-expr-on-d>: parse a field from deployment JSON.
deployment_field() {
  deployment_json || return 1
  printf '%s' "$DEPLOY_JSON" | python3 -c "import json,sys; d=json.load(sys.stdin); print($1)"
}

current_image() {
  deployment_field 'd["spec"]["template"]["spec"]["containers"][0]["image"]' || true
}

current_container_name() {
  deployment_field 'd["spec"]["template"]["spec"]["containers"][0]["name"]' || true
}

# wait_rollout <timeout-secs>: own rollout poll (no reliance on rollout-status
# flags). Pass = ready==updated==spec replicas and no ProgressDeadlineExceeded.
wait_rollout() {
  local timeout_secs="${1:-300}" elapsed=0 json="" parsed="" spec_r="" ready_r="" upd_r="" prog="" err_strikes=0
  while [[ "$elapsed" -lt "$timeout_secs" ]]; do
    run_capture kubectl get deployment "$DEPLOYMENT_NAME" -o json
    if [[ "$RC_CODE" -ne 0 ]]; then
      err_strikes=$((err_strikes + 1))
      [[ "$err_strikes" -eq 1 ]] && warn "Rollout poll get failed (stderr: ${RC_ERR})"
      [[ "$err_strikes" -ge 3 ]] && { print_diagnostics; die "Rollout poll: kubectl get deployment failed 3 times. Last stderr: ${RC_ERR}"; }
    else
      err_strikes=0
      json="$RC_OUT"
      parsed="$(printf '%s' "$json" | python3 -c '
import json,sys
d=json.load(sys.stdin)
spec=d.get("spec",{}).get("replicas",1)
st=d.get("status",{})
ready=st.get("readyReplicas",0) or 0
upd=st.get("updatedReplicas",0) or 0
prog=""
for c in st.get("conditions",[]):
    if c.get("type")=="Progressing":
        prog=c.get("reason","")
print(f"{spec}|{ready}|{upd}|{prog}")
' 2>/dev/null || true)"
      if [[ -z "$parsed" ]]; then
        warn "Rollout poll: deployment JSON did not parse (parser failure, not a mismatch); retrying in JSON..."
      else
        IFS='|' read -r spec_r ready_r upd_r prog <<< "$parsed"
        log "  [${elapsed}s/${timeout_secs}s] rollout: ready=${ready_r}/${spec_r} updated=${upd_r}/${spec_r} progressing=${prog:-<none>}"
        if [[ "$prog" == "ProgressDeadlineExceeded" ]]; then
          print_diagnostics
          die "Deployment rollout hit ProgressDeadlineExceeded (new pods are not becoming ready); see diagnostics above."
        fi
        if [[ "$ready_r" == "$spec_r" && "$upd_r" == "$spec_r" && "$spec_r" != "0" ]]; then
          return 0
        fi
      fi
    fi
    sleep 10; elapsed=$((elapsed + 10))
  done
  print_diagnostics
  die "Deployment rollout did not complete within ${timeout_secs}s (ready=${ready_r:-?}/${spec_r:-?})."
}

# verify_service: enforce checker-visible service attributes; rc0 ok, rc1 mismatch/absent.
verify_service() {
  local parsed=""
  run_capture kubectl get service "$DEPLOYMENT_NAME" -o json
  if [[ "$RC_CODE" -ne 0 ]]; then
    if is_not_found "$RC_ERR"; then log "Service ${DEPLOYMENT_NAME} not present yet."; return 1; fi
    die "kubectl get service ${DEPLOYMENT_NAME} failed. Stderr: ${RC_ERR}"
  fi
  parsed="$(printf '%s' "$RC_OUT" | python3 -c '
import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    print("PARSE_FAIL"); raise SystemExit
spec=d.get("spec",{})
ports=spec.get("ports",[{}])
p=ports[0] if ports else {}
sel=spec.get("selector",{}).get("app","?")
print("{}|{}|{}|{}".format(spec.get("type","?"), p.get("port","?"), p.get("targetPort","?"), sel))
' 2>/dev/null || true)"
  if [[ -z "$parsed" || "$parsed" == "PARSE_FAIL" ]]; then
    warn "Service read-back did not parse (parser failure, not a mismatch)."
    return 1
  fi
  local svc_type="" svc_port="" svc_target="" svc_sel=""
  IFS='|' read -r svc_type svc_port svc_target svc_sel <<< "$parsed"
  log "Service read-back: type=${svc_type} port=${svc_port} targetPort=${svc_target} selector.app=${svc_sel}"
  if [[ "$svc_type" == "LoadBalancer" && "$svc_port" == "$SERVICE_PORT" && "$svc_target" == "$APP_PORT" && "$svc_sel" == "$DEPLOYMENT_NAME" ]]; then
    return 0
  fi
  return 1
}

ensure_service() {
  # Idempotent: create the LoadBalancer service if absent, verify/correct if present.
  if verify_service; then
    log "Resume: service already correct; skipping."
    return 0
  fi
  log "Applying service ${DEPLOYMENT_NAME} (${SERVICE_PORT} -> ${APP_PORT}, LoadBalancer)..."
  kubectl apply -f - <<EOF || die "Applying the service failed."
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
  # Read back and enforce the checker-visible attributes after the apply.
  local i=""
  for i in 1 2 3; do
    if verify_service; then
      log "Service verified after apply (type/port/targetPort/selector)."
      return 0
    fi
    sleep 5
  done
  print_diagnostics
  die "Service ${DEPLOYMENT_NAME} still does not match LoadBalancer ${SERVICE_PORT}->${APP_PORT} selector app=${DEPLOYMENT_NAME} after apply; see read-back above."
}

main() {
  log "GSP305 solution ${MARKER} starting."
  log "Align-on-lab-open: exact v2 response wording (poll accepts v2 / 2.0.0 / version 2), bucket name, and whether the checker inspects service selector/containerPort are verified live by the read-backs below; watch the first run."
  check_cli

  PROJECT_ID="$(gcloud config get-value project 2>/dev/null | tr -d '[:space:]' || true)"
  if [[ -z "$PROJECT_ID" || "$PROJECT_ID" == "(unset)" ]]; then
    local projects=""
    run_capture gcloud projects list --format='value(projectId)'
    [[ "$RC_CODE" -ne 0 ]] && warn "Listing projects failed (stderr: ${RC_ERR})"
    projects="$RC_OUT"
    if [[ "$(printf '%s\n' "$projects" | grep -c .)" -eq 1 ]]; then
      PROJECT_ID="$(printf '%s\n' "$projects" | head -n1)"
    else
      echo "Could not auto-detect a single project. Projects visible:"
      echo "$projects"
      prompt_required PROJECT_ID "Enter the lab Project ID exactly as shown in the lab panel: " '^[a-z][a-z0-9-]{4,28}[a-z0-9]$' "Invalid Project ID format."
    fi
  fi
  [[ "$PROJECT_ID" =~ ^[a-z][a-z0-9-]{4,28}[a-z0-9]$ ]] || die "Auto-detected Project ID '${PROJECT_ID}' has an unexpected format; set it explicitly: gcloud config set project <PANEL_PROJECT_ID>, then rerun."
  log "Project ID: ${PROJECT_ID}"
  gcloud config set project "$PROJECT_ID" >/dev/null

  ensure_api "container.googleapis.com"
  ensure_api "cloudbuild.googleapis.com"

  # Runtime-validate the pre-provisioned cluster and read its real zone.
  log "Locating pre-provisioned cluster ${CLUSTER_NAME}..."
  gcloud container clusters list --format='table(name,location,status)' 2>/dev/null || true
  run_capture gcloud container clusters list --filter="name=${CLUSTER_NAME}" --format='value(location)'
  [[ "$RC_CODE" -ne 0 ]] && warn "Listing clusters failed (stderr: ${RC_ERR})"
  ZONE="$(printf '%s\n' "$RC_OUT" | head -n1 | tr -d '[:space:]')"
  if [[ -z "$ZONE" ]]; then
    warn "Cluster ${CLUSTER_NAME} not listed yet (it may still be provisioning). Falling back to the panel location."
    ZONE="$(gcloud config get-value compute/zone 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ -z "$ZONE" || "$ZONE" == "(unset)" ]]; then
      ZONE="$(gcloud config get-value compute/region 2>/dev/null | tr -d '[:space:]' || true)"
    fi
    if [[ -z "$ZONE" || "$ZONE" == "(unset)" ]]; then
      prompt_required ZONE "Enter the zone/region shown in the lab panel (e.g. us-central1-a or us-central1): " '^[a-z]+-[a-z0-9]+(-[a-z])?$' "Invalid zone/region format (expected e.g. us-central1-a)."
    fi
  fi
  log "Cluster location (runtime): ${ZONE}"
  wait_cluster_running || die "Pre-provisioned cluster ${CLUSTER_NAME} is not RUNNING at ${ZONE}; see diagnostics above. If the lab panel shows a different location, rerun after: gcloud config set compute/zone <PANEL_ZONE>"
  loc_args
  gcloud container clusters get-credentials "$CLUSTER_NAME" "${LOC_ARGS[@]}" || die "get-credentials failed (location flag: ${LOC_ARGS[*]})."
  kubectl get nodes -o wide || true

  # ------------- Scenario setup: deploy v1 (skip on resume past Task 3) -------------
  log "Scenario setup: deployment ${DEPLOYMENT_NAME} running ${IMAGE_NAME} v1"
  if deployment_json; then
    local img=""; img="$(current_image)"
    log "Deployment ${DEPLOYMENT_NAME} already exists with image: ${img}"
    if [[ "$img" == "gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${V2_TAG}" ]]; then
      log "Resume: deployment already on v2; skipping v1 setup."
    elif [[ "$img" == "$V1_IMAGE" ]]; then
      log "Resume: deployment already on v1; skipping creation."
    else
      warn "Deployment image is neither expected v1 nor v2 ('${img}'). Continuing; Task 3 will set it to v2."
    fi
  else
    run_capture kubectl create deployment "$DEPLOYMENT_NAME" --image="$V1_IMAGE"
    if [[ "$RC_CODE" -ne 0 ]]; then
      if is_already_exists "$RC_ERR"; then
        log "Resume: create reported AlreadyExists; deployment exists (image: $(current_image)). Continuing."
      else
        die "Creating the v1 deployment failed. Stderr: ${RC_ERR}"
      fi
    fi
  fi
  ensure_service
  wait_rollout 300

  # ------------- Tasks 1+2: Build v2 image and push to gcr.io -------------
  log "Tasks 1-2: image gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${V2_TAG}"
  local img_rc=0
  v2_image_exists || img_rc=$?
  if [[ "$img_rc" -eq 0 ]]; then
    log "Resume: image gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${V2_TAG} already pushed (digest ${IMG_DIGEST:-?}); skipping build/push."
  else
    if [[ "$img_rc" -eq 2 ]]; then
      warn "Image existence check was inconclusive (stderr: ${IMG_ERR}); proceeding with build/push (idempotent)."
    fi
    # Runtime-validate the pre-provisioned archive across all project buckets.
    local archive_uri="" b=""
    run_capture gsutil ls
    [[ "$RC_CODE" -ne 0 ]] && die "gsutil ls failed, so the archive bucket cannot be searched. Stderr: ${RC_ERR}"
    local buckets="$RC_OUT"
    if gsutil -q stat "gs://${PROJECT_ID}/${ARCHIVE_NAME}" 2>/dev/null; then
      archive_uri="gs://${PROJECT_ID}/${ARCHIVE_NAME}"
    else
      for b in $buckets; do
        if gsutil -q stat "${b}${ARCHIVE_NAME}" 2>/dev/null; then archive_uri="${b}${ARCHIVE_NAME}"; break; fi
      done
    fi
    [[ -n "$archive_uri" ]] || die "${ARCHIVE_NAME} not found in any project bucket. Buckets seen: $(printf '%s' "$buckets" | tr '\n' ' ')"
    log "Archive found: ${archive_uri}"

    rm -rf "$WORK_DIR"; mkdir -p "$WORK_DIR"
    gsutil cp "$archive_uri" "$WORK_DIR/" || die "Download of ${archive_uri} failed."
    (cd "$WORK_DIR" && tar -xzf "$ARCHIVE_NAME") || die "Extracting ${ARCHIVE_NAME} failed."
    local dockerfile_dir=""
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
    local tries=0
    img_rc=1
    while [[ "$tries" -lt 3 ]]; do
      img_rc=0; v2_image_exists || img_rc=$?
      [[ "$img_rc" -eq 0 ]] && break
      tries=$((tries + 1)); sleep 10
    done
    [[ "$img_rc" -eq 0 ]] || die "Image gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${V2_TAG} still not visible after build/push (check rc=${img_rc}). Last describe stderr: ${IMG_ERR}"
    log "Image pushed and verified: gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${V2_TAG}"
  fi
  log "Image digest: ${IMG_DIGEST:-<not read>}"

  # ------------- Task 3: Deploy the updated application -------------
  log "Task 3: update deployment ${DEPLOYMENT_NAME} to ${IMAGE_NAME}:${V2_TAG}"
  local target_image="gcr.io/${PROJECT_ID}/${IMAGE_NAME}:${V2_TAG}"
  if [[ "$(current_image)" == "$target_image" ]]; then
    log "Resume: deployment already runs ${target_image}; skipping update."
  else
    local cname=""; cname="$(current_container_name)"
    [[ -n "$cname" ]] || die "Could not read the container name from deployment ${DEPLOYMENT_NAME}."
    log "Container name (runtime): ${cname}; update route: ${UPDATE_ROUTE}"
    if [[ "$UPDATE_ROUTE" == "kubectl-set-image" ]]; then
      kubectl set image "deployment/${DEPLOYMENT_NAME}" "${cname}=${target_image}" \
        || die "kubectl set image failed."
    else
      local patch_file=""
      patch_file="$(CNAME="$cname" TGT="$target_image" make_json_file "import json,os; print(json.dumps({'spec':{'template':{'spec':{'containers':[{'name':os.environ['CNAME'],'image':os.environ['TGT']}]}}}}))")"
      [[ -n "$patch_file" && -f "$patch_file" ]] || die "Building the image patch payload failed."
      kubectl patch deployment "$DEPLOYMENT_NAME" --type=strategic --patch-file "$patch_file" \
        || { rm -f "$patch_file"; die "kubectl patch (image update fallback) failed."; }
      rm -f "$patch_file"
    fi
  fi
  ensure_service
  wait_rollout 300
  local now_image=""; now_image="$(current_image)"
  log "Deployment image now: ${now_image}"
  [[ "$now_image" == "$target_image" ]] || { print_diagnostics; die "Deployment image read-back mismatch: expected ${target_image}, got '${now_image}'."; }

  # ------------- Task 4: Scale out to 2 replicas -------------
  log "Task 4: scale deployment ${DEPLOYMENT_NAME} to ${TARGET_REPLICAS} replicas"
  local replicas=""
  replicas="$(deployment_field 'd["spec"].get("replicas",1)' || true)"
  replicas="$(printf '%s' "$replicas" | tr -d '[:space:]')"; [[ -n "$replicas" ]] || replicas="0"
  if [[ "$replicas" == "$TARGET_REPLICAS" ]]; then
    log "Resume: deployment already at ${TARGET_REPLICAS} replicas; skipping scale."
  else
    log "Current replicas: ${replicas}; scale route: ${SCALE_ROUTE}"
    if [[ "$SCALE_ROUTE" == "kubectl-scale" ]]; then
      kubectl scale deployment "$DEPLOYMENT_NAME" --replicas="$TARGET_REPLICAS" \
        || die "kubectl scale failed."
    else
      local patch_file=""
      patch_file="$(REPL="$TARGET_REPLICAS" make_json_file "import json,os; print(json.dumps({'spec':{'replicas':int(os.environ['REPL'])}}))")"
      [[ -n "$patch_file" && -f "$patch_file" ]] || die "Building the scale patch payload failed."
      kubectl patch deployment "$DEPLOYMENT_NAME" --type=merge --patch-file "$patch_file" \
        || { rm -f "$patch_file"; die "kubectl patch (scale fallback) failed."; }
      rm -f "$patch_file"
    fi
  fi
  wait_rollout 300
  local ready_replicas=""
  ready_replicas="$(deployment_field 'd.get("status",{}).get("readyReplicas",0) or 0' || true)"
  ready_replicas="$(printf '%s' "$ready_replicas" | tr -d '[:space:]')"; [[ -n "$ready_replicas" ]] || ready_replicas="0"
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
