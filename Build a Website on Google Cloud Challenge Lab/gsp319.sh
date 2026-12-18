#!/usr/bin/env bash
# GSP319 Build a Website on Google Cloud: Challenge Lab
# marker: fix5-2026-12-18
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

MARKER="fix5-2026-12-18"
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
  # Capture first, then match: grep -q in a pipeline under pipefail can
  # SIGPIPE the producer and flip a match into a false "not enabled".
  enabled_list="$(gcloud services list --enabled --project "$PROJECT_ID" \
       --filter="config.name=$api" --format="value(config.name)" 2>/dev/null || true)"
  if grep -qx "$api" <<<"$enabled_list"; then
    info "API already enabled: $api"
  else
    info "API not listed as enabled, attempting enable: $api"
    gcloud services enable "$api" --project "$PROJECT_ID" >/dev/null 2>&1 \
      || warn "Could not enable $api (student accounts often lack permission). Continuing; the API usually already works."
  fi
done

# ------------------------------------------- prompted panel values (only)
# Panel values persist across reruns; env/state presets are validated
# before use. EOF dies instead of looping forever on an empty value.
STATE_FILE="$HOME/.gsp319-state.env"
[ -f "$STATE_FILE" ] && { # shellcheck disable=SC1090
  . "$STATE_FILE" 2>/dev/null || warn "State file $STATE_FILE unreadable; values will be re-prompted."
}
prompt_value() { # varname label regex hint
  local var="$1" label="$2" regex="$3" hint="$4" val=""
  val="${!var:-}"
  val="$(printf '%s' "$val" | tr -d '[:space:]')"
  if [[ "$val" =~ $regex ]]; then
    info "$var=$val (from env/state; validated)"
    printf -v "$var" '%s' "$val"
    return 0
  fi
  [ -n "$val" ] && warn "Preset $var='$val' failed validation; prompting instead."
  while true; do
    if ! read -r -p "$label (copy it exactly from your task text; $hint): " val; then
      die "Input ended (EOF) while waiting for $var. Re-run interactively and copy the value from your task text."
    fi
    val="$(printf '%s' "$val" | tr -d '[:space:]')"
    if [[ "$val" =~ $regex ]]; then break; fi
    warn "Value '$val' does not match the expected format. Try again."
  done
  printf -v "$var" '%s' "$val"
}
save_state() {
  {
    printf 'ZONE=%q\n' "${ZONE:-}"
    printf 'CLUSTER_NAME=%q\n' "${CLUSTER_NAME:-}"
    printf 'MONOLITH_NAME=%q\n' "${MONOLITH_NAME:-}"
    printf 'ORDERS_NAME=%q\n' "${ORDERS_NAME:-}"
    printf 'PRODUCTS_NAME=%q\n' "${PRODUCTS_NAME:-}"
    printf 'FRONTEND_NAME=%q\n' "${FRONTEND_NAME:-}"
  } > "$STATE_FILE"
}

norm_state() {
  local v="$1"
  v="$(printf '%s' "$v" | tr -d '[:space:]' | tr '[:lower:]' '[:upper:]')"
  v="${v#JOB_STATE_}"; v="${v#STATE_}"
  printf '%s' "$v"
}

REST_CODE=""; REST_BODY=""
rest_request() { # method url [json-body]
  local method="$1" url="$2" body="${3:-}" tok=""
  tok="$(gcloud auth print-access-token 2>/dev/null)" || { REST_CODE="000"; REST_BODY=""; return 1; }
  local tmp; tmp="$(mktemp)"
  if [ -n "$body" ]; then
    REST_CODE="$(curl -s -o "$tmp" -w '%{http_code}' -X "$method" -H "Authorization: Bearer $tok" -H "Content-Type: application/json" -d "$body" "$url" || true)"
  else
    REST_CODE="$(curl -s -o "$tmp" -w '%{http_code}' -X "$method" -H "Authorization: Bearer $tok" "$url" || true)"
  fi
  # curl -w already prints 000 on transport failure; never append a
  # second one (000000 breaks code comparisons and diagnostics).
  REST_CODE="${REST_CODE: -3}"; [ -n "$REST_CODE" ] || REST_CODE="000"
  REST_BODY="$(cat "$tmp")"; rm -f "$tmp"
  case "$REST_CODE" in 2*) return 0;; esac
  return 1
}
rest_error_summary() {
  printf '%s' "$REST_BODY" | python3 -c '
import json,sys
try:
    d=json.load(sys.stdin); e=d.get("error",{})
    print(e.get("status",""), e.get("message","")[:300])
except Exception:
    print("(unparseable body)")
' 2>/dev/null || printf '(no body)'
}
K8S_RE='^[a-z0-9]([-a-z0-9]*[a-z0-9])?$'
prompt_value ZONE          "Cluster zone (Task 2)"            '^[a-z]+-[a-z]+[0-9]+-[a-z]$' "e.g. us-central1-a"
prompt_value CLUSTER_NAME  "Cluster name (Task 2)"            "$K8S_RE" "team-resource naming"
prompt_value MONOLITH_NAME "Monolith container name (Task 1)" "$K8S_RE" "image + deployment name"
prompt_value ORDERS_NAME   "Orders container name (Task 3)"   "$K8S_RE" "image + deployment name"
prompt_value PRODUCTS_NAME "Products container name (Task 3)" "$K8S_RE" "image + deployment name"
prompt_value FRONTEND_NAME "Frontend container name (Task 6)" "$K8S_RE" "image + deployment name"
save_state
REGION="$(echo "$ZONE" | sed 's/-[a-z]$//')"
info "Zone=$ZONE region=$REGION cluster=$CLUSTER_NAME"
info "Names: monolith=$MONOLITH_NAME orders=$ORDERS_NAME products=$PRODUCTS_NAME frontend=$FRONTEND_NAME"

# ------------------------------------------------------- Artifact Registry
AR_REPO="fancystore"
AR_HOST="$REGION-docker.pkg.dev"
img() { echo "$AR_HOST/$PROJECT_ID/$AR_REPO/$1:1.0.0"; }
gcr_img() { echo "gcr.io/$PROJECT_ID/$1:1.0.0"; }
# The lab text names gcr.io as the repo. Primary builds go to Artifact
# Registry (gcr.io is retired/redirected), then a best-effort retag
# publishes the same image at the lab's gcr.io path. Deployments use
# the gcr.io ref when the alias landed (checker forms that compare the
# image string or registry existence then match the lab text exactly),
# and fall back to the AR ref if the alias push or its rollout fails.
img_deploy() { # name
  if [ -f "$REPO_DIR/.gsp319-gcr-$1" ]; then gcr_img "$1"; else img "$1"; fi
}
alias_gcr() { # name — warn-only, never fatal
  local name="$1" ar_ref gcr_ref cfg
  ar_ref="$(img "$name")"; gcr_ref="$(gcr_img "$name")"
  [ -f "$REPO_DIR/.gsp319-gcr-$name" ] && return 0
  cfg="/tmp/gsp319-alias-$name.yaml"
  cat > "$cfg" <<EOF
steps:
- name: 'gcr.io/cloud-builders/docker'
  args: ['pull', '$ar_ref']
- name: 'gcr.io/cloud-builders/docker'
  args: ['tag', '$ar_ref', '$gcr_ref']
- name: 'gcr.io/cloud-builders/docker'
  args: ['push', '$gcr_ref']
images: ['$gcr_ref']
EOF
  info "Publishing gcr.io alias $gcr_ref (best effort)..."
  if gcloud builds submit --config="$cfg" --no-source --project "$PROJECT_ID" >/tmp/gsp319-alias.log 2>&1; then
    touch "$REPO_DIR/.gsp319-gcr-$name"
    info "gcr.io alias published: $gcr_ref"
  else
    warn "gcr.io alias push failed for $name (continuing with the Artifact Registry ref). Last log lines:"
    tail -n 15 /tmp/gsp319-alias.log >&2 || true
  fi
}

ar_repo_exists() {
  if [ "$AR_ROUTE" = "cli" ]; then
    gcloud artifacts repositories describe "$AR_REPO" --location "$REGION" \
      --project "$PROJECT_ID" >/dev/null 2>&1
  else
    local tok; tok="$(gcloud auth print-access-token 2>/dev/null)" || return 1
    local http_code=""
    http_code="$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $tok" \
      "https://artifactregistry.googleapis.com/v1/projects/$PROJECT_ID/locations/$REGION/repositories/$AR_REPO" || true)"
    http_code="${http_code: -3}"
    [ "$http_code" = "200" ]
  fi
}
ar_repo_create() {
  if [ "$AR_ROUTE" = "cli" ]; then
    local err=""
    if err="$(gcloud artifacts repositories create "$AR_REPO" --repository-format=docker \
      --location "$REGION" --project "$PROJECT_ID" \
      --description="GSP319 FancyStore images" 2>&1 >/dev/null)"; then
      info "Artifact Registry repo created (CLI route)."
    elif grep -qiE 'ALREADY_EXISTS|already exists' <<<"$err"; then
      info "Artifact Registry repo already exists (resume)."
    else
      printf '%s\n' "$err" >&2
      die "Artifact Registry repo create failed."
    fi
  else
    # curl exits 0 on HTTP 400: status + error object checked explicitly,
    # then a read-back gate (a rejected create must not read as success).
    local body
    body="$(python3 -c 'import json; print(json.dumps({"format":"DOCKER","description":"GSP319 FancyStore images"}))')"
    printf '%s' "$body" | python3 -m json.tool >/dev/null || die "Internal error: AR repo JSON did not parse."
    if ! rest_request POST "https://artifactregistry.googleapis.com/v1/projects/$PROJECT_ID/locations/$REGION/repositories?repositoryId=$AR_REPO" "$body"; then
      if [ "$REST_CODE" = "409" ]; then
        info "Artifact Registry repo create returned 409 (already exists); verifying by read-back."
      else
        die "Artifact Registry repo create (REST) failed: HTTP $REST_CODE $(rest_error_summary)"
      fi
    fi
  fi
  # Read-back gate on both routes.
  local start=$SECONDS
  while ! ar_repo_exists; do
    [ $((SECONDS-start)) -gt 120 ] && die "Artifact Registry repo $AR_REPO not readable 120s after create."
    info "AR repo read-back poll (elapsed $((SECONDS-start))s/120s): not readable yet"
    sleep 10
  done
  info "Artifact Registry repo verified: $AR_HOST/$PROJECT_ID/$AR_REPO"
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
    # REST: list dockerImages and match image name + tag 1.0.0.
    rest_request GET "https://artifactregistry.googleapis.com/v1/projects/$PROJECT_ID/locations/$REGION/repositories/$AR_REPO/dockerImages" || return 1
    printf '%s' "$REST_BODY" | python3 -c '
import json,sys
ref = sys.argv[1]
name = ref.rsplit("/",1)[-1].split(":")[0]
tag = ref.rsplit(":",1)[-1]
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(1)
for img in d.get("dockerImages", []):
    iname = img.get("name","")
    if ("/dockerImages/" + name + "@") in iname and tag in img.get("tags", []):
        sys.exit(0)
sys.exit(1)
' "$1"
  fi
}

# Resume keyed on the deployable source hash: an existing tag built from
# older sources must rebuild, not silently ship stale code.
source_hash() { # dir
  ( cd "$1" && find . -type f -not -path './node_modules/*' -not -path './build/*' -print0 | sort -z | xargs -0 md5sum 2>/dev/null | md5sum | awk '{print $1}' )
}
build_image() { # name dir
  local name="$1" dir="$2" ref hash hash_file
  ref="$(img "$name")"
  [ -d "$dir" ] || die "Build directory not found: $dir"
  [ -f "$dir/Dockerfile" ] || die "No Dockerfile in $dir (lab source layout changed? list the dir and check)."
  hash="$(source_hash "$dir")"
  [ -n "$hash" ] || die "Could not hash sources in $dir."
  [ -n "${REPO_DIR:-}" ] || die "Internal error: REPO_DIR unset before build_image."
  hash_file="$REPO_DIR/.gsp319-hash-$name"
  if image_exists "$ref" && [ -f "$hash_file" ] && [ "$(cat "$hash_file")" = "$hash" ]; then
    info "Image $ref already built from the current sources (hash $hash); skipping build."
    alias_gcr "$name"
    return 0
  fi
  info "Cloud Build: $ref from $dir (source hash $hash)"
  ( cd "$dir" && gcloud builds submit --tag "$ref" --project "$PROJECT_ID" . ) \
    || die "Cloud Build failed for $name."
  # Read-back gate: the pushed image must be describable before deploy.
  local start=$SECONDS
  while ! image_exists "$ref"; do
    [ $((SECONDS-start)) -gt 120 ] && die "Cloud Build finished but image $ref is not readable back after 120s."
    info "Image read-back poll (elapsed $((SECONDS-start))s/120s): not visible yet"
    sleep 10
  done
  printf '%s' "$hash" > "$hash_file"
  info "Image verified in Artifact Registry: $ref"
  alias_gcr "$name"
}

# ------------------------------------------------------------- source code
REPO_DIR="$HOME/monolith-to-microservices"
if [ ! -d "$REPO_DIR/.git" ]; then
  if [ -d "$REPO_DIR" ] && [ -n "$(ls -A "$REPO_DIR" 2>/dev/null)" ]; then
    warn "Found a partial clone at $REPO_DIR (no .git); removing it before re-cloning."
    rm -rf "$REPO_DIR"
  fi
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
  # nvm.sh may reference unset vars; source it with nounset off, then restore.
  set +u
  # shellcheck disable=SC1091
  . "$HOME/.nvm/nvm.sh"
  set -u
fi
if ! command -v node >/dev/null 2>&1; then
  warn "node not on PATH. Trying nvm install --lts..."
  command -v nvm >/dev/null 2>&1 && nvm install --lts >/dev/null 2>&1 || true
fi
command -v node >/dev/null 2>&1 && info "Node: $(node -v)" \
  || warn "Node still unavailable; frontend rebuild (Task 5) will fail until node is installed (lab Task 1 step 3)."

if [ -f setup.sh ] && [ ! -f .gsp319-setup-done ]; then
  info "Running setup.sh (installs monolith dependencies)..."
  if bash setup.sh; then
    touch .gsp319-setup-done
  else
    warn "setup.sh exited non-zero; marker NOT written, so a rerun retries it. Continuing (builds may still work)."
  fi
else
  info "setup.sh already run (marker .gsp319-setup-done) or absent; skipping."
fi

# --------------------------------------------------------------- GKE cluster
cluster_exists() {
  gcloud container clusters describe "$CLUSTER_NAME" --zone "$ZONE" \
    --project "$PROJECT_ID" >/dev/null 2>&1
}
CLUSTER_STATE=""
get_cluster_state() {
  local err_file="/tmp/gsp319-cluster.err" out=""
  if out="$(gcloud container clusters describe "$CLUSTER_NAME" --zone "$ZONE" --project "$PROJECT_ID" --format="value(status)" 2>"$err_file")"; then
    CLUSTER_STATE="$(norm_state "$out")"
    [ -n "$CLUSTER_STATE" ] || CLUSTER_STATE="UNKNOWN"
    return 0
  fi
  if grep -qiE 'unrecognized arguments|invalid choice|unknown flag' "$err_file"; then
    cat "$err_file" >&2
    die "gcloud container clusters describe rejected its flags (see above)."
  fi
  if grep -qiE 'not found|NOT_FOUND|404' "$err_file"; then
    CLUSTER_STATE="NOT_FOUND"; return 0
  fi
  warn "Cluster describe failed: $(tail -n 2 "$err_file")"
  CLUSTER_STATE="UNKNOWN"; return 1
}
poll_cluster_running() {
  local budget="${1:-900}" start=$SECONDS unknown_streak=0
  while [ $((SECONDS-start)) -lt "$budget" ]; do
    get_cluster_state || true
    info "Cluster poll (elapsed $((SECONDS-start))s/${budget}s): $CLUSTER_STATE"
    [ "$CLUSTER_STATE" = "RUNNING" ] && return 0
    [ "$CLUSTER_STATE" = "ERROR" ] && { warn "Cluster reached ERROR; stopping early."; return 1; }
    if [ "$CLUSTER_STATE" = "UNKNOWN" ]; then
      unknown_streak=$((unknown_streak+1))
      [ "$unknown_streak" -ge 3 ] && { warn "Cluster state unreadable 3 times in a row; stopping early."; return 1; }
    else
      unknown_streak=0
    fi
    sleep 15
  done
  return 1
}
ensure_cluster() {
  get_cluster_state || true
  if [ "$CLUSTER_STATE" != "NOT_FOUND" ]; then
    info "Cluster $CLUSTER_NAME already exists in $ZONE (status $CLUSTER_STATE); reusing (resume-safe)."
  else
    info "Creating zonal cluster $CLUSTER_NAME (3 nodes, e2-medium) in $ZONE..."
    local err=""
    if err="$(gcloud container clusters create "$CLUSTER_NAME" --zone "$ZONE" \
      --num-nodes 3 --machine-type e2-medium --project "$PROJECT_ID" 2>&1 >/dev/null)"; then
      info "Cluster created."
    elif grep -qiE 'ALREADY_EXISTS|already exists' <<<"$err"; then
      info "Cluster already exists (resume)."
    else
      printf '%s\n' "$err" >&2
      die "Cluster creation failed."
    fi
  fi
  poll_cluster_running 900 || { gcloud container clusters describe "$CLUSTER_NAME" --zone "$ZONE" 2>&1 | head -n 40; die "Cluster is not RUNNING; see diagnostics above."; }
  # Enforce checker-visible shape: 3 nodes (repairable), e2-medium.
  gcloud container clusters describe "$CLUSTER_NAME" --zone "$ZONE" --format=json >/tmp/gsp319-cluster.json \
    || die "Cluster not readable."
  CLUSTER_VERDICT="$(python3 - <<'PYEOF'
import json
d = json.load(open("/tmp/gsp319-cluster.json"))
pools = d.get("nodePools", [])
mt = pools[0].get("config", {}).get("machineType", "") if pools else ""
print("NODES=" + str(d.get("currentNodeCount", 0)))
print("MT=" + mt)
PYEOF
)"
  printf '%s\n' "$CLUSTER_VERDICT" | sed 's/^/    /'
  NODE_COUNT="$(printf '%s' "$CLUSTER_VERDICT" | sed -n 's/^NODES=//p')"
  MTYPE="$(printf '%s' "$CLUSTER_VERDICT" | sed -n 's/^MT=//p')"
  if [ -z "$MTYPE" ]; then
    warn "Cluster machine type unreadable on first describe; re-reading once after 10s"
    sleep 10
    gcloud container clusters describe "$CLUSTER_NAME" --zone "$ZONE" --format=json >/tmp/gsp319-cluster.json \
      || die "Cluster not readable on re-describe."
    MTYPE="$(python3 -c 'import json; d=json.load(open("/tmp/gsp319-cluster.json")); p=d.get("nodePools",[]); print(p[0].get("config",{}).get("machineType","") if p else "")')"
    NODE_COUNT="$(python3 -c 'import json; print(json.load(open("/tmp/gsp319-cluster.json")).get("currentNodeCount",0))')"
  fi
  [ "$MTYPE" = "e2-medium" ] || die "Cluster machine type is '${MTYPE:-unreadable}', expected e2-medium. Fix it in the console and re-run."
  if [ "${NODE_COUNT:-0}" != "3" ]; then
    warn "Cluster has ${NODE_COUNT} node(s), expected 3; resizing."
    gcloud container clusters resize "$CLUSTER_NAME" --zone "$ZONE" --num-nodes 3 --quiet >/dev/null \
      || die "Cluster resize failed."
    poll_cluster_running 600 || die "Cluster not RUNNING after resize."
  fi
  info "Cluster shape verified: 3 nodes, e2-medium."
  gcloud container clusters get-credentials "$CLUSTER_NAME" --zone "$ZONE" \
    --project "$PROJECT_ID" || die "get-credentials failed."
  kubectl get nodes || die "kubectl cannot reach the cluster."
}

# ------------------------------------------------------------ deploy helpers
deploy_service() { # name targetport
  local name="$1" tport="$2" ref ar_ref
  ref="$(img_deploy "$name")"; ar_ref="$(img "$name")"
  info "Deploying $name ($ref, container port $tport, service 80)..."
  kubectl create deployment "$name" --image="$ref" --dry-run=client -o yaml | kubectl apply -f - \
    || die "Deployment apply failed for $name."
  kubectl expose deployment "$name" --type=LoadBalancer --port 80 --target-port "$tport" \
    --dry-run=client -o yaml | kubectl apply -f - \
    || die "Service apply failed for $name."
  # Enforced read-back of what the checker sees: image, service type/ports.
  # Unreadable is not wrong: retry the reads, die only on a read value
  # that genuinely mismatches; rollout status is the stronger gate.
  local got_image="" got_type="" got_port="" got_tport="" rb_try
  for rb_try in 1 2 3; do
    got_image="$(kubectl get deployment "$name" -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || true)"
    got_type="$(kubectl get service "$name" -o jsonpath='{.spec.type}' 2>/dev/null || true)"
    got_port="$(kubectl get service "$name" -o jsonpath='{.spec.ports[0].port}' 2>/dev/null || true)"
    got_tport="$(kubectl get service "$name" -o jsonpath='{.spec.ports[0].targetPort}' 2>/dev/null || true)"
    [ -n "$got_image" ] && [ -n "$got_type" ] && [ -n "$got_port" ] && [ -n "$got_tport" ] && break
    warn "Read-back incomplete for $name (attempt $rb_try); retrying in 10s"
    sleep 10
  done
  if [ -n "$got_image" ] && [ "$got_image" != "$ref" ]; then
    die "Deployment $name image is '$got_image', expected $ref."
  fi
  if [ -n "$got_type" ] && { [ "$got_type" != "LoadBalancer" ] || [ "$got_port" != "80" ] || [ "$got_tport" != "$tport" ]; }; then
    die "Service $name is ${got_type}:${got_port}->${got_tport}, expected LoadBalancer:80->$tport."
  fi
  if [ -n "$got_image" ] && [ -n "$got_type" ]; then
    info "Deployment/service read-back verified for $name."
  else
    warn "Read-back still incomplete for $name; relying on rollout status as the gate."
  fi
  if ! kubectl rollout status "deployment/$name" --timeout=300s; then
    warn "Rollout not ready for $name; corrective restart, then one more wait."
    kubectl rollout restart "deployment/$name" >/dev/null 2>&1 || true
    if ! kubectl rollout status "deployment/$name" --timeout=300s; then
      if [ "$ref" != "$ar_ref" ]; then
        warn "Rollout failed with $ref; falling back to the Artifact Registry ref $ar_ref."
        kubectl set image "deployment/$name" "$name=$ar_ref" \
          || { kubectl get pods -o wide; kubectl describe "deployment/$name" | tail -30; die "Rollout failed for $name and AR fallback could not be applied."; }
        kubectl rollout status "deployment/$name" --timeout=300s \
          || { kubectl get pods -o wide; kubectl describe "deployment/$name" | tail -30; die "Rollout failed for $name (AR fallback too)."; }
        info "Deployment $name is running the AR ref after fallback."
      else
        kubectl get pods -o wide; kubectl describe "deployment/$name" | tail -30; die "Rollout failed for $name."
      fi
    fi
  fi
}

svc_ip() { # name
  kubectl get service "$1" -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null
}

wait_http() { # name url marker-regex timeout-seconds
  local name="$1" url="$2" marker="$3" timeout="${4:-600}" start=$SECONDS code="" body="" restarted=0 diagnosed=0
  info "Polling $url (expect HTTP 200 + content marker /$marker/)..."
  while [ $((SECONDS-start)) -lt "$timeout" ]; do
    body="$(curl -s -m 10 -w $'\n%{http_code}' "$url" 2>/dev/null || true)"
    code="$(printf '%s' "$body" | tail -1)"
    if [ "$code" = "200" ] && grep -Eqi "$marker" <<<"$body"; then
      info "$name OK: HTTP 200 with expected content at $url"
      return 0
    fi
    info "$name poll (elapsed $((SECONDS-start))s/${timeout}s): HTTP ${code:-none}"
    if [ "$restarted" = "0" ] && [ $((SECONDS-start)) -ge 180 ]; then
      warn "No healthy response after 180s; corrective action: rollout restart $name."
      kubectl rollout restart "deployment/$name" >/dev/null 2>&1 || true
      restarted=1
    fi
    if [ "$diagnosed" = "0" ] && [ $((SECONDS-start)) -ge 360 ]; then
      warn "Still unhealthy after 360s; mid-poll diagnostics + second restart for $name."
      kubectl get pods,endpoints -o wide >&2 || true
      kubectl rollout status "deployment/$name" --timeout=60s >&2 || true
      kubectl logs "deployment/$name" --tail=20 >&2 2>/dev/null || true
      kubectl rollout restart "deployment/$name" >/dev/null 2>&1 || true
      diagnosed=1
    fi
    sleep 15
  done
  warn "$name did not become ready at $url (last HTTP code: ${code:-none}). Diagnostics:"
  kubectl get pods,services -o wide || true
  kubectl describe service "$name" 2>/dev/null | tail -20 || true
  kubectl logs "deployment/$name" --tail=20 2>/dev/null || true
  echo "Last response body snippet:"; echo "$body" | head -20
  return 1
}

wait_lb_ip() { # name -> echoes IP (diagnostics go to stderr, never stdout)
  local name="$1" ip="" start=$SECONDS diagnosed=0
  while [ $((SECONDS-start)) -lt 600 ]; do
    ip="$(svc_ip "$name")"
    [ -n "$ip" ] && { echo "$ip"; return 0; }
    info "LB IP poll for $name (elapsed $((SECONDS-start))s/600s): not assigned yet" >&2
    if [ "$diagnosed" = "0" ] && [ $((SECONDS-start)) -ge 300 ]; then
      warn "No LB IP after 300s for $name; mid-poll service diagnostics:"
      kubectl describe service "$name" >&2 2>/dev/null | tail -30 || true
      kubectl get endpoints "$name" -o wide >&2 || true
      diagnosed=1
    fi
    sleep 15
  done
  warn "No LoadBalancer IP for $name after timeout."
  kubectl get service "$name" -o wide >&2 || true
  return 1
}

# =================================================================== tasks
# Task 1: build monolith image
build_image "$MONOLITH_NAME" "$REPO_DIR/monolith"

# Task 2: cluster + deploy monolith (8080 -> 80)
ensure_cluster
deploy_service "$MONOLITH_NAME" 8080
MONO_IP="$(wait_lb_ip "$MONOLITH_NAME")" || die "Monolith service has no external IP."
info "Monolith external IP: $MONO_IP"
wait_http "$MONOLITH_NAME" "http://$MONO_IP/" 'fancy|store|products' 600 \
  || die "Monolith page check failed; check the deployment before continuing to microservices."
echo ">>> Click Check my progress for Tasks 1-2, then let the script continue."

# Task 3: build Orders + Products images
build_image "$ORDERS_NAME"   "$REPO_DIR/microservices/src/orders"
build_image "$PRODUCTS_NAME" "$REPO_DIR/microservices/src/products"

# Task 4: deploy Orders (8081) + Products (8082), both exposed on 80
deploy_service "$ORDERS_NAME"   8081
deploy_service "$PRODUCTS_NAME" 8082
ORDERS_IP="$(wait_lb_ip "$ORDERS_NAME")"     || die "Orders service has no external IP."
PRODUCTS_IP="$(wait_lb_ip "$PRODUCTS_NAME")" || die "Products service has no external IP."
info "Orders IP: $ORDERS_IP ; Products IP: $PRODUCTS_IP"
wait_http "$ORDERS_NAME"   "http://$ORDERS_IP/api/orders"     'order|\[|\{' 600 || die "Orders API check failed."
wait_http "$PRODUCTS_NAME" "http://$PRODUCTS_IP/api/products" 'product|\[|\{' 600 || die "Products API check failed."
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
grep -qF "REACT_APP_ORDERS_URL=http://$ORDERS_IP/api/orders" "$REACT_DIR/.env" \
  && grep -qF "REACT_APP_PRODUCTS_URL=http://$PRODUCTS_IP/api/products" "$REACT_DIR/.env" \
  || die ".env does not contain the live microservice URLs after rewrite."
ENV_HASH="$(md5sum "$REACT_DIR/.env" | awk '{print $1}')"
if ! ( cd "$REACT_DIR" && { [ -d node_modules ] || npm install; } && npm run build ); then
  warn "npm run build failed; retrying with NODE_OPTIONS=--openssl-legacy-provider (newer Node vs old react-scripts)."
  ( cd "$REACT_DIR" && NODE_OPTIONS=--openssl-legacy-provider npm run build ) \
    || die "Frontend rebuild failed (npm run build). Check node version (lab Task 1 step 3) and rerun; the script resumes."
fi
# The built bundle must actually carry the live IPs (React inlines .env).
grep -rqF "$ORDERS_IP" "$REACT_DIR/build" && grep -rqF "$PRODUCTS_IP" "$REACT_DIR/build" \
  || die "Built frontend bundle does not contain the live Orders/Products IPs; the .env was not picked up."
info "Frontend bundle verified to contain both live IPs."

# Task 6: containerize frontend (rebuild image if the .env IPs changed)
FRONTEND_DIR="$REPO_DIR/microservices/src/frontend"
info "Frontend Dockerfile COPY lines (runtime layout check):"
grep -i '^COPY' "$FRONTEND_DIR/Dockerfile" || warn "No COPY lines found in frontend Dockerfile."
# The frontend server.js serves express.static(public/) and the repo
# ships no public/ dir: the React build output MUST be staged into
# frontend/public before the image build, or the deployed frontend
# 500s on every request (fix4; fix3 staged build/ only when the
# Dockerfile named it, which COPY . . never does). Stage public/
# always; stage build/ too when the Dockerfile references it.
BUILT_HASH_FILE="$REPO_DIR/.gsp319-frontend-env-hash"
stage_frontend() { # destdir
  rm -rf "$1"
  cp -r "$REACT_DIR/build" "$1" || die "Could not stage React build output into $1."
  [ -f "$1/index.html" ] || die "Staged frontend dir $1 has no index.html."
  grep -rqF "$ORDERS_IP" "$1" && grep -rqF "$PRODUCTS_IP" "$1" \
    || die "Staged frontend dir $1 does not contain both live IPs."
}
if [ ! -f "$FRONTEND_DIR/public/index.html" ] || [ ! -f "$BUILT_HASH_FILE" ] || [ "$(cat "$BUILT_HASH_FILE")" != "$ENV_HASH" ]; then
  info "Staging React build output into frontend public/ (server.js serves public/)..."
  stage_frontend "$FRONTEND_DIR/public"
  if grep -Eqi '^COPY[[:space:]]+(\./)?build' "$FRONTEND_DIR/Dockerfile"; then
    stage_frontend "$FRONTEND_DIR/build"
  fi
  echo "$ENV_HASH" > "$BUILT_HASH_FILE"
else
  info "Frontend public/ already staged for the current IPs."
fi
# build_image hashes the frontend sources (public/ included), so an
# IP change rebuilds and an unchanged rerun skips — with read-back.
build_image "$FRONTEND_NAME" "$FRONTEND_DIR"

# Task 7: deploy frontend (8080 -> 80)
deploy_service "$FRONTEND_NAME" 8080
# New image content under the same tag needs a restart to pick up new IPs.
kubectl rollout restart "deployment/$FRONTEND_NAME" >/dev/null 2>&1 || true
kubectl rollout status "deployment/$FRONTEND_NAME" --timeout=300s || warn "Frontend rollout slow; polling HTTP anyway."
FRONTEND_IP="$(wait_lb_ip "$FRONTEND_NAME")" || die "Frontend service has no external IP."
info "Frontend external IP: $FRONTEND_IP"
wait_http "$FRONTEND_NAME" "http://$FRONTEND_IP/" 'fancy|store|products|orders' 600 \
  || die "Frontend page check failed; open http://$FRONTEND_IP/ manually and check pod logs."
# The served JS bundle must carry the live microservice IPs (React
# inlines .env at build time). A 200 page with localhost URLs inside
# would still fail the lab's intent, so verify the actual asset.
info "Verifying the served frontend bundle carries the live IPs..."
FE_INDEX="$(curl -s -m 10 "http://$FRONTEND_IP/" || true)"
FE_JS="$(printf '%s' "$FE_INDEX" | grep -oE 'src="[^"]*\.js"' | head -n 1 | sed 's/src="//; s/"$//')"
FE_BODY="$FE_INDEX"
if [ -n "$FE_JS" ]; then
  case "$FE_JS" in http*) FE_JS_URL="$FE_JS" ;; /*) FE_JS_URL="http://$FRONTEND_IP$FE_JS" ;; *) FE_JS_URL="http://$FRONTEND_IP/$FE_JS" ;; esac
  FE_BODY="$FE_BODY $(curl -s -m 15 "$FE_JS_URL" || true)"
fi
if [[ "$FE_BODY" == *"$ORDERS_IP"* && "$FE_BODY" == *"$PRODUCTS_IP"* ]]; then
  info "Served frontend bundle verified: contains Orders $ORDERS_IP and Products $PRODUCTS_IP."
else
  die "Served frontend bundle does not contain both live IPs (Orders=$ORDERS_IP Products=$PRODUCTS_IP). The image likely lacks the staged public/ build; check $FRONTEND_DIR/public and rerun."
fi

# ------------------------------------------------------------ final verify
info "Final state:"
kubectl get deployments,services -o wide || true
echo "Monolith:  http://$MONO_IP/"
echo "Orders:    http://$ORDERS_IP/api/orders"
echo "Products:  http://$PRODUCTS_IP/api/products"
echo "Frontend:  http://$FRONTEND_IP/"
echo "=== GSP319 done (marker $MARKER). Click Check my progress for Tasks 5-7. ==="
