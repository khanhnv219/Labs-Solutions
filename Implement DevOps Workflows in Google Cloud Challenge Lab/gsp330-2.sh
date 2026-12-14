#!/bin/bash
# GSP330 Implement DevOps Workflows in Google Cloud: Challenge Lab - Part 2 (Tasks 4-6)
# VERSION: fix1-2026-12-14
# Bounded Cloud Build status polls, GKE rollout status, LoadBalancer /blue & /red polls.
# Rollback: kubectl rollout undo to v1.0 PLUS a v1.0 rebuild through Cloud Build
# (lab hint: rebuild previous version from Build History), verifying /blue 200, /red 404.
set -uo pipefail

VERSION_MARKER="fix1-2026-12-14"
log()  { echo "[gsp330-2] $*"; }
warn() { echo "[gsp330-2][WARN] $*" >&2; }
die()  { echo "[gsp330-2][ERROR] $*" >&2; exit 1; }

detect_project() {
  PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null || true)}"
  [ -z "${PROJECT_ID:-}" ] && PROJECT_ID="${DEVSHELL_PROJECT_ID:-${GOOGLE_CLOUD_PROJECT:-}}"
  if [ -z "${PROJECT_ID:-}" ]; then
    read -r -p "Project ID not auto-detected. Copy the Project ID from your lab panel: " PROJECT_ID
  fi
  [[ "$PROJECT_ID" =~ ^[a-z][a-z0-9-]*[a-z0-9]$ ]] || die "Invalid Project ID: '$PROJECT_ID'"
  export PROJECT_ID
  PROJECT_NUMBER="$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)' 2>/dev/null || true)"
  export PROJECT_NUMBER
  log "PROJECT_ID=$PROJECT_ID PROJECT_NUMBER=${PROJECT_NUMBER:-unknown}"
}

detect_region_zone() {
  REGION="${REGION:-$(gcloud config get-value compute/region 2>/dev/null || true)}"
  ZONE="${ZONE:-$(gcloud config get-value compute/zone 2>/dev/null || true)}"
  [ -z "${REGION:-}" ] && REGION="$(gcloud compute project-info describe --format='value(commonInstanceMetadata.items[google-compute-default-region])' 2>/dev/null || true)"
  [ -z "${ZONE:-}" ] && ZONE="$(gcloud compute project-info describe --format='value(commonInstanceMetadata.items[google-compute-default-zone])' 2>/dev/null || true)"
  [ -z "${REGION:-}" ] && [ -n "${ZONE:-}" ] && REGION="${ZONE%-*}"
  if [ -z "${REGION:-}" ]; then read -r -p "Region not auto-detected. Copy the region from your lab panel/task text: " REGION; fi
  if [ -z "${ZONE:-}" ]; then read -r -p "Zone not auto-detected. Copy the zone from your lab panel/task text: " ZONE; fi
  [[ "$REGION" =~ ^[a-z]+-[a-z]+[0-9]+$ ]] || die "Invalid region: '$REGION'"
  [[ "$ZONE" =~ ^[a-z]+-[a-z]+[0-9]+-[a-z]$ ]] || die "Invalid zone: '$ZONE'"
  export REGION ZONE
  log "REGION=$REGION ZONE=$ZONE"
}

detect_git_server() {
  GIT_SERVER_IP="$(gcloud compute instances describe git-server --zone="$ZONE" --format='get(networkInterfaces[0].accessConfigs[0].natIP)' 2>/dev/null || true)"
  if [ -z "${GIT_SERVER_IP:-}" ]; then
    local z
    z="$(gcloud compute instances list --filter='name=git-server' --format='value(zone)' 2>/dev/null | head -n 1)"
    [ -n "$z" ] && GIT_SERVER_IP="$(gcloud compute instances describe git-server --zone="$z" --format='get(networkInterfaces[0].accessConfigs[0].natIP)' 2>/dev/null || true)"
  fi
  [ -n "${GIT_SERVER_IP:-}" ] || die "git-server VM not found. Run gsp330-1.sh first / check Task 1."
  export GIT_SERVER_IP
  log "GIT_SERVER_IP=$GIT_SERVER_IP"
}

poll_build() { # build_id timeout_s
  local id="$1" timeout="${2:-1200}" deadline=$((SECONDS + ${2:-1200})) status=""
  while [ $SECONDS -lt $deadline ]; do
    status="$(gcloud builds describe "$id" --region="$REGION" --format='value(status)' 2>/dev/null || \
              gcloud builds describe "$id" --format='value(status)' 2>/dev/null || true)"
    log "Build $id status: ${status:-unknown}"
    case "$status" in
      SUCCESS) return 0 ;;
      FAILURE|INTERNAL_ERROR|TIMEOUT|CANCELLED|EXPIRED) break ;;
    esac
    sleep 15
  done
  warn "Build $id did not succeed (last: ${status:-unknown}). Diagnostics:"
  gcloud builds describe "$id" --region="$REGION" --format='value(logUrl,statusDetail)' 2>&1 | head -n 10 || true
  gcloud builds log "$id" --region="$REGION" 2>&1 | tail -n 50 || true
  return 1
}

submit_build() { # config_file
  local cfg="$1" id=""
  log "Submitting build with $cfg"
  id="$(gcloud builds submit --config="$cfg" --region="$REGION" --async --format='value(id)' . 2>/dev/null || true)"
  if [ -z "$id" ]; then
    warn "Async submit returned no id; retrying synchronous (REST fallback: POST https://cloudbuild.googleapis.com/v1/projects/$PROJECT_ID/builds)"
    gcloud builds submit --config="$cfg" --region="$REGION" . || die "Build submit failed: $cfg"
    return 0
  fi
  log "Build id: $id"
  poll_build "$id" 1200 || die "Build failed: $cfg"
}

rollout_wait() { # namespace deployment timeout_s
  local ns="$1" dep="$2" timeout="${3:-600}"
  log "Waiting for rollout $ns/$dep"
  if kubectl -n "$ns" rollout status "deployment/$dep" --timeout="${timeout}s"; then
    return 0
  fi
  warn "Rollout $ns/$dep timed out. Diagnostics:"
  kubectl -n "$ns" describe deployment "$dep" 2>&1 | tail -n 60 || true
  kubectl -n "$ns" get pods 2>&1 | head -n 20 || true
  kubectl -n "$ns" get events --sort-by=.lastTimestamp 2>&1 | tail -n 20 || true
  return 1
}

lb_ip() { # namespace service
  kubectl -n "$1" get svc "$2" -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true
}

# wait_http namespace service path expected_code timeout_s
# Classification: expected code passes; 404 when 200 expected = app reached but route
# missing (retry briefly for LB propagation, then fail); connection errors retry.
wait_http() {
  local ns="$1" svc="$2" path="$3" expect="$4" timeout="${5:-600}"
  local deadline=$((SECONDS + timeout)) ip code
  while [ $SECONDS -lt $deadline ]; do
    ip="$(lb_ip "$ns" "$svc")"
    if [ -z "$ip" ]; then
      log "Waiting for LoadBalancer IP on $ns/$svc"
      sleep 15; continue
    fi
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://${ip}:8080${path}" 2>/dev/null || echo 000)"
    log "GET http://${ip}:8080${path} -> $code (expect $expect)"
    [ "$code" = "$expect" ] && { LAST_LB_IP="$ip"; export LAST_LB_IP; return 0; }
    sleep 15
  done
  warn "HTTP check failed: $ns/$svc $path expected $expect (last code ${code:-none}, ip ${ip:-none}). Diagnostics:"
  kubectl -n "$ns" get svc "$svc" 2>&1 | head -n 20 || true
  kubectl -n "$ns" get pods 2>&1 | head -n 20 || true
  [ -n "${ip:-}" ] && curl -s -I --max-time 10 "http://${ip}:8080/blue" 2>&1 | head -n 10 || true
  return 1
}

deployment_image() { # namespace deployment
  kubectl -n "$1" get deployment "$2" -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true
}

target_port() {
  local p
  p="$(grep -i '^EXPOSE' Dockerfile 2>/dev/null | awk '{print $2}' | head -n 1)"
  [[ "$p" =~ ^[0-9]+$ ]] && echo "$p" || echo 8080
}

ensure_service() { # namespace deployment service
  local ns="$1" dep="$2" svc="$3" tp
  tp="$(target_port)"
  if kubectl -n "$ns" get svc "$svc" >/dev/null 2>&1; then
    log "Resume: service $ns/$svc exists"
  else
    kubectl -n "$ns" expose deployment "$dep" --name="$svc" --type=LoadBalancer --port=8080 --target-port="$tp" \
      || die "Expose failed: $ns/$dep"
  fi
}

# Derive image name (last path component without tag) from a build config at runtime.
image_name_from_config() { # config_file
  grep -oE '[a-z0-9./_-]*hello-cloudbuild[a-z0-9-]*' "$1" | head -n 1 | awk -F/ '{print $NF}'
}

# Set image ref in build config + deployment.yaml, preserving file formats.
set_image() { # config deployment_file image_name version
  local cfg="$1" depfile="$2" img="$3" ver="$4"
  local ref="$REGION-docker.pkg.dev/$PROJECT_ID/my-repository/$img:$ver"
  # Build config: replace any existing ref for this image (keeps surrounding YAML/args format).
  sed -i -E "s|[a-z0-9.-]+-docker\.pkg\.dev/[^'\" ]*/${img}:[^'\" ]*|${ref}|g" "$cfg"
  sed -i -E "s|(${img}:)[^'\" ]*|\1${ver}|g" "$cfg"
  # Deployment: replace the image: value only (covers <todo> and PROJECT_ID placeholders).
  sed -i -E "s|^([[:space:]]*image:).*|\1 ${ref}|" "$depfile"
  grep -q "$ref" "$cfg" || die "Image ref $ref not verified in $cfg"
  grep -q "$ref" "$depfile" || die "Image ref $ref not verified in $depfile"
  log "Image set: $ref (in $cfg and $depfile)"
  IMAGE_REF="$ref"
}

git_commit_push() { # branch message
  local branch="$1" msg="$2"
  git add .
  if git diff --cached --quiet; then
    log "No changes to commit on $branch"
  else
    git commit -m "$msg" || die "git commit failed on $branch"
  fi
  git push "http://giteaadmin:GiteaPassword123@${GIT_SERVER_IP}:3000/giteaadmin/sample-app.git" "$branch" \
    || die "git push failed: $branch"
}

add_red_handler() {
  if grep -q "redHandler" main.go && grep -q 'HandleFunc("/red"' main.go; then
    log "Resume: main.go already has /red handler"
    return 0
  fi
  python3 - <<'PYEOF' || die "main.go v2 edit failed"
src = open("main.go").read()
if 'HandleFunc("/red"' not in src:
    if 'HandleFunc("/blue"' not in src:
        raise SystemExit("blue HandleFunc not found in main.go")
    src = src.replace('http.HandleFunc("/blue", blueHandler)',
                      'http.HandleFunc("/blue", blueHandler)\n\thttp.HandleFunc("/red", redHandler)', 1)
if "func redHandler" not in src:
    src = src.rstrip() + """

func redHandler(w http.ResponseWriter, r *http.Request) {
\timg := image.NewRGBA(image.Rect(0, 0, 100, 100))
\tdraw.Draw(img, img.Bounds(), &image.Uniform{color.RGBA{255, 0, 0, 255}}, image.ZP, draw.Src)
\tw.Header().Set("Content-Type", "image/png")
\tpng.Encode(w, img)
}
"""
open("main.go", "w").write(src)
print("main.go updated with /red handler")
PYEOF
  grep -q 'HandleFunc("/red"' main.go && grep -q "func redHandler" main.go || die "main.go /red not verified"
  for imp in '"image"' '"image/color"' '"image/draw"' '"image/png"'; do
    grep -q "$imp" main.go || warn "main.go may be missing import $imp (blueHandler normally imports these); build will surface it."
  done
}

remove_red_handler() {
  python3 - <<'PYEOF' || die "main.go v1 revert failed"
import re
src = open("main.go").read()
src = src.replace('\n\thttp.HandleFunc("/red", redHandler)', "")
src = re.sub(r"\nfunc redHandler\(.*?\n\}\n", "\n", src, flags=re.S)
open("main.go", "w").write(src)
print("main.go reverted to v1 (no /red)")
PYEOF
  if grep -q "redHandler" main.go; then die "redHandler still present after revert"; fi
  log "main.go v1 verified (no redHandler)"
}

# deploy_phase branch config depfile ns dep svc version verify_path [v2]
deploy_phase() {
  local branch="$1" cfg="$2" depfile="$3" ns="$4" dep="$5" svc="$6" ver="$7" vpath="$8" v2="${9:-}"
  log "=== Phase: $branch $ver ($ns/$dep) ==="
  git checkout "$branch" || die "git checkout $branch failed"
  [ "$v2" = "v2" ] && add_red_handler
  local img ref cur
  img="$(image_name_from_config "$cfg")"
  [ -n "$img" ] || die "Could not derive image name from $cfg"
  set_image "$cfg" "$depfile" "$img" "$ver"; ref="$IMAGE_REF"
  git_commit_push "$branch" "Deploy $ver on $branch"
  cur="$(deployment_image "$ns" "$dep")"
  if [ "$cur" = "$ref" ]; then
    log "Resume: $ns/$dep already runs $ref; skipping build"
  else
    submit_build "$cfg"
    rollout_wait "$ns" "$dep" 600 || die "Rollout failed: $ns/$dep $ver"
  fi
  ensure_service "$ns" "$dep" "$svc"
  wait_http "$ns" "$svc" "$vpath" 200 600 || die "HTTP verify failed: $ns $vpath $ver"
  log "Phase ok: $ns/$dep $ver ($vpath 200)"
}

main() {
  log "GSP330 part 2 script $VERSION_MARKER (Tasks 4-6)"
  detect_project
  detect_region_zone
  detect_git_server

  cd "$HOME/sample-app" || die "~/sample-app missing. Run gsp330-1.sh first."
  [ -d .git ] || die "~/sample-app is not a git repo. Run gsp330-1.sh first."
  [ -f cloudbuild.yaml ] && [ -f cloudbuild-dev.yaml ] || die "Build configs missing in ~/sample-app"
  gcloud container clusters get-credentials hello-cluster --zone="$ZONE" || die "get-credentials failed"
  kubectl get namespace prod >/dev/null 2>&1 || die "Namespace prod missing; run part 1"
  kubectl get namespace dev >/dev/null 2>&1 || die "Namespace dev missing; run part 1"
  log "Target port from Dockerfile: $(target_port)"

  # ----- Task 4: v1.0 dev + prod -----
  deploy_phase dev cloudbuild-dev.yaml dev/deployment.yaml dev development-deployment dev-deployment-service v1.0 /blue
  deploy_phase master cloudbuild.yaml prod/deployment.yaml prod production-deployment prod-deployment-service v1.0 /blue

  # ----- Task 5: v2.0 dev + prod -----
  deploy_phase dev cloudbuild-dev.yaml dev/deployment.yaml dev development-deployment dev-deployment-service v2.0 /red v2
  deploy_phase master cloudbuild.yaml prod/deployment.yaml prod production-deployment prod-deployment-service v2.0 /red v2

  # ----- Task 6: rollback prod to v1.0 (pause: Task 5 check needs prod v2) -----
  local prod_img
  prod_img="$(deployment_image prod production-deployment)"
  log "Prod image before rollback: ${prod_img:-unknown}"
  echo
  log "PAUSE before rollback: click 'Check my progress' for Task 5 now (it needs prod on v2.0)."
  log "After checking, press Enter to roll prod back to v1.0."
  read -r -p "Press Enter to continue with rollback: " _pause || true

  if echo "$prod_img" | grep -q ":v1.0"; then
    log "Resume: prod already on v1.0; verifying rollback state"
  else
    log "Rolling back prod deployment (rollout undo)"
    kubectl -n prod rollout undo deployment/production-deployment || die "rollout undo failed"
    rollout_wait prod production-deployment 600 || die "Rollback rollout failed"
  fi
  prod_img="$(deployment_image prod production-deployment)"
  log "Prod image after undo: ${prod_img:-unknown}"
  wait_http prod prod-deployment-service /blue 200 600 || die "Prod /blue not 200 after rollback"
  wait_http prod prod-deployment-service /red 404 600 || die "Prod /red not 404 after rollback (still serving v2?)"

  log "Rebuilding v1.0 through Cloud Build (lab hint: rebuild previous version from Build History)"
  git checkout master || die "git checkout master failed"
  remove_red_handler
  local img ref
  img="$(image_name_from_config cloudbuild.yaml)"
  [ -n "$img" ] || die "Could not derive prod image name"
  set_image cloudbuild.yaml prod/deployment.yaml "$img" v1.0; ref="$IMAGE_REF"
  git_commit_push master "Rollback prod to v1.0"
  submit_build cloudbuild.yaml
  rollout_wait prod production-deployment 600 || die "Prod v1.0 rebuild rollout failed"
  prod_img="$(deployment_image prod production-deployment)"
  [ "$prod_img" = "$ref" ] || warn "Prod image is $prod_img, expected $ref"
  wait_http prod prod-deployment-service /blue 200 600 || die "Prod /blue not 200 after v1.0 rebuild"
  wait_http prod prod-deployment-service /red 404 600 || die "Prod /red not 404 after v1.0 rebuild"

  log "Final state:"
  kubectl -n prod get pods -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.spec.containers[0].image}{"\n"}{end}' || true
  kubectl -n dev get pods -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.spec.containers[0].image}{"\n"}{end}' || true
  log "GSP330 done ($VERSION_MARKER). Click 'Check my progress' for Task 6."
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
