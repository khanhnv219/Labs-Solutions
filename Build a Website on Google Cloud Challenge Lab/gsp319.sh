#!/usr/bin/env bash
# GSP319 Build a Website on Google Cloud: Challenge Lab
# marker: fix1-2026-12-14
# Course 638. Manual last updated 2026-08-04 (skills.google/focuses/11765).
#
# Panel values randomised per lab instance (prompted, copy from YOUR task text):
#   zone, cluster name, and the container/deployment names for the monolith,
#   Orders, Products and Frontend (naming standard: team-resource, e.g.
#   fancystore-orderservice1). Image version 1.0.0 and ports are fixed.
# Images go to Artifact Registry (the lab text still prints gcr.io paths;
# gcr.io is retired, so this script builds/pushes/deploys from
# <region>-docker.pkg.dev/<project>/<repo>/<name>:1.0.0 instead).
# Cluster right-sized per current lab: zonal, 3 nodes, e2-medium.
set -uo pipefail

MARKER="fix1-2026-12-14"
echo "=== GSP319 script marker: $MARKER ==="

die()  { echo "ERROR: $*" >&2; exit 1; }
info() { echo "[gsp319] $*"; }
warn() { echo "WARN: $*" >&2; }

# ---------------------------------------------------------------- project
PROJECT_ID="$(gcloud config get-value project 2>/dev/null | tr -d '[:space:]')"
[ -z "$PROJECT_ID" ] || [ "$PROJECT_ID" = "(unset)" ] && PROJECT_ID="${GOOGLE_CLOUD_PROJECT:-}"
if [ -z "$PROJECT_ID" ]; then
  read -r -p "Could not auto-detect the project. Enter your lab Project ID: " PROJECT_ID
  [ -n "$PROJECT_ID" ] || die "Project ID is required."
  gcloud config set project "$PROJECT_ID" >/dev/null 2>&1 || true
fi
info "Project ID (auto-detected): $PROJECT_ID"
export GOOGLE_CLOUD_PROJECT="$PROJECT_ID"

# ------------------------------------------------------------ CLI checks
# Verify subcommands exist in the installed CLI before relying on them;
# print the route used and fall back to REST where a command is missing.
check_cmd() { # label test-command...
  local label="$1"; shift
  if "$@" >/dev/null 2>&1; then info "CLI route OK: $label"; return 0; fi
  warn "CLI route missing: $label"; return 1
}
check_cmd "gcloud builds submit"        gcloud builds submit --help        || die "gcloud builds submit unavailable."
check_cmd "gcloud container clusters"   gcloud container clusters --help   || die "gcloud container unavailable."
AR_ROUTE="cli"
check_cmd "gcloud artifacts repositories" gcloud artifacts repositories --help || AR_ROUTE="rest"
[ "$AR_ROUTE" = "rest" ] && warn "Artifact Registry CLI missing; will use the Artifact Registry REST API."
check_cmd "kubectl" kubectl version --client || die "kubectl unavailable in this shell."

# ------------------------------------------------- APIs: check-first, warn
for api in cloudbuild.googleapis.com container.googleapis.com artifactregistry.googleapis.com; do
  if gcloud services list --enabled --project "$PROJECT_ID" \
       --filter="config.name=$api" --format="value(config.name)" 2>/dev/null | grep -q "$api"; then
    info "API already enabled: $api"
  else
    info "API not listed as enabled, attempting enable: $api"
    gcloud services enable "$api" --project "$PROJECT_ID" >/dev/null 2>&1 \
      || warn "Could not enable $api (student accounts often lack permission). Continuing; the API usually already works."
  fi
done

# ------------------------------------------- prompted panel values (only)
prompt_value() { # varname label regex hint
  local var="$1" label="$2" regex="$3" hint="$4" val=""
  while [ -z "$val" ]; do
    read -r -p "$label (copy it exactly from your task text; $hint): " val
    val="$(echo "$val" | tr -d '[:space:]')"
    if ! echo "$val" | grep -Eq "$regex"; then
      warn "Value '$val' does not match the expected format. Try again."
      val=""
    fi
  done
  eval "$var=\"\$val\""
}
K8S_RE='^[a-z0-9]([-a-z0-9]*[a-z0-9])?$'
prompt_value ZONE          "Cluster zone (Task 2)"            '^[a-z]+-[a-z]+[0-9]+-[a-z]$' "e.g. us-central1-a"
prompt_value CLUSTER_NAME  "Cluster name (Task 2)"            "$K8S_RE" "team-resource naming"
prompt_value MONOLITH_NAME "Monolith container name (Task 1)" "$K8S_RE" "image + deployment name"
prompt_value ORDERS_NAME   "Orders container name (Task 3)"   "$K8S_RE" "image + deployment name"
prompt_value PRODUCTS_NAME "Products container name (Task 3)" "$K8S_RE" "image + deployment name"
prompt_value FRONTEND_NAME "Frontend container name (Task 6)" "$K8S_RE" "image + deployment name"
REGION="$(echo "$ZONE" | sed 's/-[a-z]$//')"
info "Zone=$ZONE region=$REGION cluster=$CLUSTER_NAME"
info "Names: monolith=$MONOLITH_NAME orders=$ORDERS_NAME products=$PRODUCTS_NAME frontend=$FRONTEND_NAME"

# ------------------------------------------------------- Artifact Registry
AR_REPO="fancystore"
AR_HOST="$REGION-docker.pkg.dev"
img() { echo "$AR_HOST/$PROJECT_ID/$AR_REPO/$1:1.0.0"; }

ar_repo_exists() {
  if [ "$AR_ROUTE" = "cli" ]; then
    gcloud artifacts repositories describe "$AR_REPO" --location "$REGION" \
      --project "$PROJECT_ID" >/dev/null 2>&1
  else
    local tok; tok="$(gcloud auth print-access-token 2>/dev/null)" || return 1
    curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $tok" \
      "https://artifactregistry.googleapis.com/v1/projects/$PROJECT_ID/locations/$REGION/repositories/$AR_REPO" | grep -q '^200$'
  fi
}
ar_repo_create() {
  if [ "$AR_ROUTE" = "cli" ]; then
    gcloud artifacts repositories create "$AR_REPO" --repository-format=docker \
      --location "$REGION" --project "$PROJECT_ID" \
      --description="GSP319 FancyStore images" || die "Artifact Registry repo create failed."
  else
    local tok; tok="$(gcloud auth print-access-token)" || die "No access token for REST fallback."
    curl -s -X POST -H "Authorization: Bearer $tok" -H "Content-Type: application/json" \
      "https://artifactregistry.googleapis.com/v1/projects/$PROJECT_ID/locations/$REGION/repositories?repositoryId=$AR_REPO" \
      -d '{"format":"DOCKER","description":"GSP319 FancyStore images"}' >/dev/null \
      || die "Artifact Registry repo create (REST) failed."
  fi
}
if ar_repo_exists; then
  info "Artifact Registry repo exists: $AR_HOST/$PROJECT_ID/$AR_REPO (reusing)."
else
  info "Creating Artifact Registry docker repo: $AR_HOST/$PROJECT_ID/$AR_REPO"
  ar_repo_create
fi

image_exists() { # full image ref
  if [ "$AR_ROUTE" = "cli" ]; then
    gcloud artifacts docker images describe "$1" --project "$PROJECT_ID" >/dev/null 2>&1
  else
    return 1  # REST describe is awkward; rebuild is safe but slower
  fi
}

build_image() { # name dir
  local name="$1" dir="$2" ref
  ref="$(img "$name")"
  [ -d "$dir" ] || die "Build directory not found: $dir"
  [ -f "$dir/Dockerfile" ] || die "No Dockerfile in $dir (lab source layout changed? list the dir and check)."
  if image_exists "$ref"; then
    info "Image already in Artifact Registry, skipping build (resume-safe): $ref"
    return 0
  fi
  info "Cloud Build: $ref from $dir"
  ( cd "$dir" && gcloud builds submit --tag "$ref" --project "$PROJECT_ID" . ) \
    || die "Cloud Build failed for $name."
  image_exists "$ref" || warn "Build finished but image describe did not confirm $ref yet; continuing."
}

# ------------------------------------------------------------- source code
REPO_DIR="$HOME/monolith-to-microservices"
if [ ! -d "$REPO_DIR/.git" ]; then
  info "Cloning monolith-to-microservices..."
  git clone https://github.com/googlecodelabs/monolith-to-microservices.git "$REPO_DIR" \
    || die "git clone failed."
else
  info "Source already cloned: $REPO_DIR (reusing)."
fi
cd "$REPO_DIR" || die "Cannot cd to $REPO_DIR"
info "Working directory: $REPO_DIR"
ls -1

# Node: lab step 3 refreshes node via nvm; runtime-check instead of assuming.
if [ -s "$HOME/.nvm/nvm.sh" ]; then
  # shellcheck disable=SC1091
  . "$HOME/.nvm/nvm.sh"
fi
if ! command -v node >/dev/null 2>&1; then
  warn "node not on PATH. Trying nvm install --lts..."
  command -v nvm >/dev/null 2>&1 && nvm install --lts >/dev/null 2>&1 || true
fi
command -v node >/dev/null 2>&1 && info "Node: $(node -v)" \
  || warn "Node still unavailable; frontend rebuild (Task 5) will fail until node is installed (lab Task 1 step 3)."

if [ -f setup.sh ] && [ ! -f .gsp319-setup-done ]; then
  info "Running setup.sh (installs monolith dependencies)..."
  bash setup.sh || warn "setup.sh exited non-zero; continuing (builds may still work)."
  touch .gsp319-setup-done
else
  info "setup.sh already run (marker .gsp319-setup-done) or absent; skipping."
fi

# --------------------------------------------------------------- GKE cluster
cluster_exists() {
  gcloud container clusters describe "$CLUSTER_NAME" --zone "$ZONE" \
    --project "$PROJECT_ID" >/dev/null 2>&1
}
ensure_cluster() {
  if cluster_exists; then
    info "Cluster $CLUSTER_NAME already exists in $ZONE; reusing (resume-safe)."
  else
    info "Creating zonal cluster $CLUSTER_NAME (3 nodes, e2-medium) in $ZONE..."
    gcloud container clusters create "$CLUSTER_NAME" --zone "$ZONE" \
      --num-nodes 3 --machine-type e2-medium --project "$PROJECT_ID" \
      || die "Cluster creation failed."
  fi
  gcloud container clusters get-credentials "$CLUSTER_NAME" --zone "$ZONE" \
    --project "$PROJECT_ID" || die "get-credentials failed."
  kubectl get nodes || die "kubectl cannot reach the cluster."
}

# ------------------------------------------------------------ deploy helpers
deploy_service() { # name image targetport
  local name="$1" ref="$2" tport="$3"
  info "Deploying $name ($ref, container port $tport, service 80)..."
  kubectl create deployment "$name" --image="$ref" --dry-run=client -o yaml | kubectl apply -f - \
    || die "Deployment apply failed for $name."
  kubectl expose deployment "$name" --type=LoadBalancer --port 80 --target-port "$tport" \
    --dry-run=client -o yaml | kubectl apply -f - \
    || die "Service apply failed for $name."
  kubectl rollout status "deployment/$name" --timeout=300s \
    || { warn "Rollout not ready for $name. Diagnostics:"; kubectl get pods -o wide; kubectl describe "deployment/$name" | tail -30; }
}

svc_ip() { # name
  kubectl get service "$1" -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null
}

wait_http() { # name url marker-regex timeout-seconds
  local name="$1" url="$2" marker="$3" timeout="${4:-600}" waited=0 code body
  info "Polling $url (expect HTTP 200 + content marker /$marker/)..."
  while [ "$waited" -lt "$timeout" ]; do
    body="$(curl -s -m 10 -w $'\n%{http_code}' "$url" 2>/dev/null || true)"
    code="$(echo "$body" | tail -1)"
    if [ "$code" = "200" ] && echo "$body" | grep -Eqi "$marker"; then
      info "$name OK: HTTP 200 with expected content at $url"
      return 0
    fi
    sleep 15; waited=$((waited + 15))
  done
  warn "$name did not become ready at $url (last HTTP code: ${code:-none}). Diagnostics:"
  kubectl get pods,services -o wide || true
  kubectl describe service "$name" 2>/dev/null | tail -20 || true
  kubectl logs "deployment/$name" --tail=20 2>/dev/null || true
  echo "Last response body snippet:"; echo "$body" | head -20
  return 1
}

wait_lb_ip() { # name -> echoes IP
  local name="$1" ip="" i
  for i in $(seq 1 40); do
    ip="$(svc_ip "$name")"
    [ -n "$ip" ] && { echo "$ip"; return 0; }
    sleep 15
  done
  warn "No LoadBalancer IP for $name after timeout."
  kubectl get service "$name" -o wide || true
  return 1
}

# =================================================================== tasks
# Task 1: build monolith image
build_image "$MONOLITH_NAME" "$REPO_DIR/monolith"

# Task 2: cluster + deploy monolith (8080 -> 80)
ensure_cluster
deploy_service "$MONOLITH_NAME" "$(img "$MONOLITH_NAME")" 8080
MONO_IP="$(wait_lb_ip "$MONOLITH_NAME")" || die "Monolith service has no external IP."
info "Monolith external IP: $MONO_IP"
wait_http "$MONOLITH_NAME" "http://$MONO_IP/" 'fancy|store|products' 600 \
  || warn "Monolith page check failed; check the deployment before continuing to microservices."
echo ">>> Click Check my progress for Tasks 1-2, then let the script continue."

# Task 3: build Orders + Products images
build_image "$ORDERS_NAME"   "$REPO_DIR/microservices/src/orders"
build_image "$PRODUCTS_NAME" "$REPO_DIR/microservices/src/products"

# Task 4: deploy Orders (8081) + Products (8082), both exposed on 80
deploy_service "$ORDERS_NAME"   "$(img "$ORDERS_NAME")"   8081
deploy_service "$PRODUCTS_NAME" "$(img "$PRODUCTS_NAME")" 8082
ORDERS_IP="$(wait_lb_ip "$ORDERS_NAME")"     || die "Orders service has no external IP."
PRODUCTS_IP="$(wait_lb_ip "$PRODUCTS_NAME")" || die "Products service has no external IP."
info "Orders IP: $ORDERS_IP ; Products IP: $PRODUCTS_IP"
wait_http "$ORDERS_NAME"   "http://$ORDERS_IP/api/orders"     'order|\[|\{' 600 || true
wait_http "$PRODUCTS_NAME" "http://$PRODUCTS_IP/api/products" 'product|\[|\{' 600 || true
echo ">>> Click Check my progress for Tasks 3-4."

# Task 5: reconfigure frontend .env with live IPs, rebuild React app
REACT_DIR="$REPO_DIR/react-app"
[ -f "$REACT_DIR/.env" ] || die "react-app/.env not found at $REACT_DIR/.env (source layout changed?)."
info "Rewriting $REACT_DIR/.env with live microservice IPs..."
cat > "$REACT_DIR/.env" <<EOF
REACT_APP_ORDERS_URL=http://$ORDERS_IP/api/orders
REACT_APP_PRODUCTS_URL=http://$PRODUCTS_IP/api/products
EOF
cat "$REACT_DIR/.env"
ENV_HASH="$(md5sum "$REACT_DIR/.env" | awk '{print $1}')"
( cd "$REACT_DIR" && { [ -d node_modules ] || npm install; } && npm run build ) \
  || die "Frontend rebuild failed (npm run build). Check node version (lab Task 1 step 3) and rerun; the script resumes."

# Task 6: containerize frontend (rebuild image if the .env IPs changed)
FRONTEND_DIR="$REPO_DIR/microservices/src/frontend"
info "Frontend Dockerfile COPY lines (runtime layout check):"
grep -i '^COPY' "$FRONTEND_DIR/Dockerfile" || warn "No COPY lines found in frontend Dockerfile."
# If the Dockerfile expects a local build/ dir, stage the React build output.
if grep -Eqi '^COPY[[:space:]]+(\./)?build' "$FRONTEND_DIR/Dockerfile" && [ ! -d "$FRONTEND_DIR/build" ]; then
  info "Staging React build output into frontend build/ (Dockerfile expects it)..."
  cp -r "$REACT_DIR/build" "$FRONTEND_DIR/build" || die "Could not stage React build output."
fi
BUILT_HASH_FILE="$REPO_DIR/.gsp319-frontend-env-hash"
if [ -f "$BUILT_HASH_FILE" ] && [ "$(cat "$BUILT_HASH_FILE")" = "$ENV_HASH" ] && image_exists "$(img "$FRONTEND_NAME")"; then
  info "Frontend image already built for the current IPs; skipping build (resume-safe)."
else
  # Force a rebuild when IPs changed: delete the stale tag check by building anyway.
  info "Building frontend image for Orders=$ORDERS_IP Products=$PRODUCTS_IP..."
  ( cd "$FRONTEND_DIR" && gcloud builds submit --tag "$(img "$FRONTEND_NAME")" --project "$PROJECT_ID" . ) \
    || die "Frontend Cloud Build failed."
  echo "$ENV_HASH" > "$BUILT_HASH_FILE"
fi

# Task 7: deploy frontend (8080 -> 80)
deploy_service "$FRONTEND_NAME" "$(img "$FRONTEND_NAME")" 8080
# New image content under the same tag needs a restart to pick up new IPs.
kubectl rollout restart "deployment/$FRONTEND_NAME" >/dev/null 2>&1 || true
kubectl rollout status "deployment/$FRONTEND_NAME" --timeout=300s || warn "Frontend rollout slow; polling HTTP anyway."
FRONTEND_IP="$(wait_lb_ip "$FRONTEND_NAME")" || die "Frontend service has no external IP."
info "Frontend external IP: $FRONTEND_IP"
wait_http "$FRONTEND_NAME" "http://$FRONTEND_IP/" 'fancy|store|products|orders' 600 \
  || warn "Frontend page check failed; open http://$FRONTEND_IP/ manually and check pod logs."

# ------------------------------------------------------------ final verify
info "Final state:"
kubectl get deployments,services -o wide || true
echo "Monolith:  http://$MONO_IP/"
echo "Orders:    http://$ORDERS_IP/api/orders"
echo "Products:  http://$PRODUCTS_IP/api/products"
echo "Frontend:  http://$FRONTEND_IP/"
echo "=== GSP319 done (marker $MARKER). Click Check my progress for Tasks 5-7. ==="
