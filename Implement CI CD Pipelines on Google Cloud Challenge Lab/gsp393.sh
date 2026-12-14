#!/bin/bash
# GSP393 Implement CI/CD Pipelines on Google Cloud: Challenge Lab
# VERSION: fix2-2026-12-14
# Aligned with focuses/52826 (crawled 2026-12-14): Cloud Build builds leeroy-web/leeroy-app
# (no local skaffold binary), Cloud Deploy releases use --source web/ --images, Task 6
# edits app.go to v2 and tags leeroy-app:v2, Task 7 rolls staging back to web-app-001.
set -uo pipefail

VERSION_MARKER="fix2-2026-12-14"
log()  { echo "[gsp393] $*"; }
warn() { echo "[gsp393][WARN] $*" >&2; }
die()  { echo "[gsp393][ERROR] $*" >&2; exit 1; }

# ---------- detection helpers ----------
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
  if [ -z "${REGION:-}" ]; then
    REGION="$(gcloud compute project-info describe --format='value(commonInstanceMetadata.items[google-compute-default-region])' 2>/dev/null || true)"
  fi
  if [ -z "${ZONE:-}" ]; then
    ZONE="$(gcloud compute project-info describe --format='value(commonInstanceMetadata.items[google-compute-default-zone])' 2>/dev/null || true)"
  fi
  [ -z "${REGION:-}" ] && [ -n "${ZONE:-}" ] && REGION="${ZONE%-*}"
  if [ -z "${REGION:-}" ]; then
    read -r -p "Region not auto-detected. Copy the region from your lab panel/task text: " REGION
  fi
  if [ -z "${ZONE:-}" ]; then
    read -r -p "Zone not auto-detected. Copy the zone from your lab panel/task text: " ZONE
  fi
  [[ "$REGION" =~ ^[a-z]+-[a-z]+[0-9]+$ ]] || die "Invalid region: '$REGION'"
  [[ "$ZONE" =~ ^[a-z]+-[a-z]+[0-9]+-[a-z]$ ]] || die "Invalid zone: '$ZONE'"
  export REGION ZONE
  gcloud config set compute/region "$REGION" >/dev/null 2>&1 || warn "Could not set compute/region"
  gcloud config set compute/zone "$ZONE" >/dev/null 2>&1 || warn "Could not set compute/zone"
  log "REGION=$REGION ZONE=$ZONE"
}

# Check-first API enable: student accounts often cannot enable APIs; warn and continue.
ensure_api() {
  local api="$1"
  if gcloud services list --enabled --filter="name:$api" --format='value(name)' 2>/dev/null | grep -qx "$api"; then
    log "API already enabled: $api"
    return 0
  fi
  log "Enabling API: $api"
  if ! gcloud services enable "$api" 2>/dev/null; then
    warn "Could not enable $api (may already work or permission is limited). Continuing; later calls will surface any real error."
  fi
}

# CLI existence check with printed REST fallback route.
cli_has() { # cli_has "gcloud deploy" "help-grep-pattern"
  local cmd="$1" pat="${2:-}"
  if [ -n "$pat" ]; then
    $cmd --help 2>/dev/null | grep -q "$pat"
  else
    $cmd --help >/dev/null 2>&1
  fi
}

select_deploy_cmd() {
  if cli_has "gcloud deploy" "delivery-pipelines"; then
    DEPLOY=(gcloud deploy); log "Cloud Deploy route: CLI 'gcloud deploy'"
  elif cli_has "gcloud beta deploy" "delivery-pipelines"; then
    DEPLOY=(gcloud beta deploy); log "Cloud Deploy route: CLI 'gcloud beta deploy' (GA group missing)"
  else
    DEPLOY=()
    warn "No gcloud deploy CLI found. REST fallback: https://clouddeploy.googleapis.com/v1/projects/$PROJECT_ID/locations/$REGION/deliveryPipelines"
    die "Cloud Deploy CLI unavailable; cannot apply pipeline/targets safely from this script."
  fi
  export DEPLOY
}

access_token() { gcloud auth print-access-token 2>/dev/null || true; }

# IAM grant with --condition=None first (required in non-interactive mode
# when the project policy already contains conditional bindings); if the
# installed gcloud rejects that flag, retry once without it. Real stderr
# is captured and printed per failed attempt; prints which route
# succeeded. Returns non-zero on failure so callers keep warn-and-continue.
grant_with_condition_fallback() { # label command...
  local label="$1"; shift
  local grant_err=""
  if grant_err="$("$@" --condition=None 2>&1 >/dev/null)"; then
    log "$label: granted (--condition=None route)."
    return 0
  fi
  if grep -qiE 'unrecognized arguments|no such option|unknown flag|invalid choice.*--condition|--condition.*(not|invalid)' <<<"$grant_err"; then
    log "$label: installed gcloud rejects --condition; retrying without the flag..."
    if grant_err="$("$@" 2>&1 >/dev/null)"; then
      log "$label: granted (fallback route without --condition)."
      return 0
    fi
  fi
  warn "$label: grant FAILED. gcloud stderr:"
  echo "$grant_err" >&2
  return 1
}

# ---------- bounded polls with diagnostics ----------
poll_cluster() { # name timeout_s
  local name="$1" timeout="${2:-900}" deadline=$((SECONDS + ${2:-900})) status=""
  while [ $SECONDS -lt $deadline ]; do
    status="$(gcloud container clusters describe "$name" --zone="$ZONE" --format='value(status)' 2>/dev/null || \
              gcloud container clusters describe "$name" --region="$REGION" --format='value(status)' 2>/dev/null || true)"
    log "Cluster $name status: ${status:-unknown}"
    [ "$status" = "RUNNING" ] && return 0
    [ "$status" = "ERROR" ] && break
    sleep 15
  done
  warn "Cluster $name did not reach RUNNING (last status: ${status:-unknown}). Diagnostics:"
  gcloud container clusters describe "$name" --zone="$ZONE" 2>&1 | head -n 60 || true
  gcloud container clusters list --format='table(name,location,status)' 2>&1 | head -n 20 || true
  return 1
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
  warn "Build $id did not succeed (last status: ${status:-unknown}). Diagnostics:"
  gcloud builds describe "$id" --region="$REGION" --format='value(logUrl,statusDetail)' 2>&1 | head -n 10 || true
  gcloud builds log "$id" --region="$REGION" 2>&1 | tail -n 50 || true
  return 1
}

# Rollout state for one target of one release; prints "name state" of the newest match.
rollout_for_target() { # release target
  "${DEPLOY[@]}" rollouts list --delivery-pipeline=web-app --release="$1" \
    --format='csv[no-heading](name,targetId,state,createTime)' 2>/dev/null \
    | awk -F, -v t="$2" '$2==t {n=$1; sub(/.*\//,"",n); print n, $3}' | tail -n 1
}

poll_rollout() { # release target timeout_s [exclude_name]
  local release="$1" target="$2" timeout="${3:-1200}" exclude="${4:-}"
  local deadline=$((SECONDS + timeout)) line name state
  while [ $SECONDS -lt $deadline ]; do
    line="$(rollout_for_target "$release" "$target")"
    name="${line%% *}"; state="${line##* }"
    if [ -n "$exclude" ] && [ "$name" = "$exclude" ]; then
      log "Rollout $release->$target: waiting for a new rollout (still seeing $name)"
    else
      log "Rollout $release->$target: ${name:-none} state=${state:-none}"
      case "$state" in
        SUCCEEDED) return 0 ;;
        FAILED|CANCELLED) break ;;
        PENDING_APPROVAL) log "Rollout is PENDING_APPROVAL (approval step handles this state)"; return 2 ;;
      esac
    fi
    sleep 15
  done
  warn "Rollout $release->$target did not succeed. Diagnostics:"
  "${DEPLOY[@]}" rollouts list --delivery-pipeline=web-app --release="$release" 2>&1 | head -n 30 || true
  [ -n "${name:-}" ] && "${DEPLOY[@]}" rollouts describe "$name" --delivery-pipeline=web-app --release="$release" 2>&1 | head -n 80 || true
  kubectl --context "$target" get pods -n web-app 2>&1 | head -n 20 || true
  return 1
}

image_exists() { # full image ref repo path e.g. leeroy-web:v1 -> checks tag
  local img="$1" tag="${1##*:}" name="${1%:*}"
  gcloud artifacts docker images list "$REPO_PATH" --format='value(package,tags)' 2>/dev/null \
    | grep -q "${name##*/}.*${tag}" || \
  gcloud artifacts docker tags list "$REPO_PATH/${name##*/}" --format='value(tag)' 2>/dev/null | grep -qx "$tag"
}

build_image() { # context_dir image_ref
  local ctx="$1" ref="$2" id=""
  if image_exists "$ref"; then
    log "Resume: image already in Artifact Registry, skipping build: $ref"
    return 0
  fi
  log "Building $ref from $ctx with Cloud Build"
  id="$(gcloud builds submit "$ctx" --tag="$ref" --region="$REGION" --async --format='value(id)' 2>/dev/null || true)"
  if [ -z "$id" ]; then
    warn "Async submit returned no build id; retrying synchronous submit (REST fallback: https://cloudbuild.googleapis.com/v1/projects/$PROJECT_ID/builds)"
    gcloud builds submit "$ctx" --tag="$ref" --region="$REGION" || die "Cloud Build submit failed for $ref"
    return 0
  fi
  log "Build id: $id"
  poll_build "$id" 1200 || die "Build failed for $ref"
}

release_exists() { # release
  "${DEPLOY[@]}" releases describe "$1" --delivery-pipeline=web-app >/dev/null 2>&1
}

create_release() { # release leeroy_app_tag
  local rel="$1" app_tag="$2"
  if release_exists "$rel"; then
    log "Resume: release $rel already exists, skipping create"
    return 0
  fi
  log "Creating release $rel (leeroy-web:v1, leeroy-app:$app_tag)"
  "${DEPLOY[@]}" releases create "$rel" --delivery-pipeline=web-app --source=web/ \
    --images="leeroy-web=$REPO_PATH/leeroy-web:v1,leeroy-app=$REPO_PATH/leeroy-app:$app_tag" \
    || die "Release create failed: $rel"
}

main() {
  log "GSP393 script $VERSION_MARKER"
  detect_project
  detect_region_zone
  REPO_PATH="$REGION-docker.pkg.dev/$PROJECT_ID/cicd-challenge"
  export REPO_PATH
  log "Artifact Registry repo path: $REPO_PATH"

  # ----- Task 1: APIs, IAM verify, bucket, repo, clusters -----
  for api in container.googleapis.com clouddeploy.googleapis.com artifactregistry.googleapis.com cloudbuild.googleapis.com; do
    ensure_api "$api"
  done

  local compute_sa="${PROJECT_NUMBER}-compute@developer.gserviceaccount.com"
  log "Verifying Cloud Deploy/GKE permissions for $compute_sa (pre-configured by lab)"
  local roles
  roles="$(gcloud projects get-iam-policy "$PROJECT_ID" --flatten='bindings[].members' \
    --filter="bindings.members:$compute_sa" --format='value(bindings.role)' 2>/dev/null || true)"
  for role in roles/clouddeploy.jobRunner roles/container.developer; do
    if echo "$roles" | grep -qx "$role"; then
      log "IAM ok: $role"
    else
      warn "IAM missing $role; attempting to add (warn-continue on permission error)"
      grant_with_condition_fallback "IAM grant $role" gcloud projects add-iam-policy-binding "$PROJECT_ID" --member="serviceAccount:$compute_sa" --role="$role" \
        || warn "Could not add $role; lab pre-configuration may still cover it. Continuing."
    fi
  done

  if cli_has "gcloud storage buckets" "create"; then
    log "Storage route: CLI 'gcloud storage'"
    if gcloud storage buckets describe "gs://${PROJECT_ID}_cloudbuild" >/dev/null 2>&1; then
      log "Resume: bucket gs://${PROJECT_ID}_cloudbuild exists"
    else
      gcloud storage buckets create --project="$PROJECT_ID" --location="$REGION" "gs://${PROJECT_ID}_cloudbuild" \
        || warn "Bucket create failed; Cloud Build may create/use it automatically. Continuing."
    fi
  else
    log "Storage route: gsutil fallback (gcloud storage missing)"
    gsutil ls "gs://${PROJECT_ID}_cloudbuild" >/dev/null 2>&1 || gsutil mb -p "$PROJECT_ID" -l "$REGION" "gs://${PROJECT_ID}_cloudbuild" \
      || warn "Bucket create via gsutil failed. Continuing."
  fi

  if gcloud artifacts repositories describe cicd-challenge --location="$REGION" >/dev/null 2>&1; then
    log "Resume: Artifact Registry repo cicd-challenge exists"
  else
    gcloud artifacts repositories create cicd-challenge \
      --description="Image registry for tutorial web app" \
      --repository-format=docker --location="$REGION" || die "Artifact Registry repo create failed"
  fi

  gcloud container clusters list --format='table(name,location,status)' 2>/dev/null || true
  for c in cd-staging cd-production; do
    if gcloud container clusters describe "$c" --zone="$ZONE" >/dev/null 2>&1 || \
       gcloud container clusters describe "$c" --region="$REGION" >/dev/null 2>&1; then
      log "Resume: cluster $c exists"
    else
      log "Creating cluster $c (single zone, 1 node)"
      gcloud container clusters create "$c" --zone="$ZONE" --num-nodes=1 --async || die "Cluster create failed: $c"
    fi
  done

  # ----- Task 2: source, skaffold.yaml, Cloud Build images v1 -----
  cd "$HOME" || die "Cannot cd to home"
  if [ -d cloud-deploy-tutorials/.git ]; then
    log "Resume: cloud-deploy-tutorials already cloned"
    cd cloud-deploy-tutorials || die "Cannot cd cloud-deploy-tutorials"
    git checkout c3cae80 --quiet 2>/dev/null || warn "git checkout c3cae80 failed; continuing with current checkout"
  else
    git clone https://github.com/GoogleCloudPlatform/cloud-deploy-tutorials.git || die "git clone failed"
    cd cloud-deploy-tutorials || die "Cannot cd cloud-deploy-tutorials"
    git checkout c3cae80 --quiet || die "git checkout c3cae80 failed"
  fi
  cd tutorials/base || die "tutorials/base not found; lab source layout changed"
  log "Working directory: $(pwd)"

  [ -f clouddeploy-config/skaffold.yaml.template ] || die "skaffold.yaml.template missing; source layout changed"
  envsubst < clouddeploy-config/skaffold.yaml.template > web/skaffold.yaml || die "envsubst skaffold failed"
  log "web/skaffold.yaml (server-side rendering config; no local skaffold binary is run):"
  cat web/skaffold.yaml
  grep -q "leeroy-web" web/skaffold.yaml && grep -q "leeroy-app" web/skaffold.yaml \
    || warn "skaffold.yaml does not mention leeroy-web/leeroy-app; --images keys may differ. Continuing with lab keys."

  build_image "web/leeroy-web" "$REPO_PATH/leeroy-web:v1"
  build_image "web/leeroy-app" "$REPO_PATH/leeroy-app:v1"

  # ----- Task 3: pipeline + targets -----
  select_deploy_cmd
  gcloud config set deploy/region "$REGION" >/dev/null 2>&1 || warn "Could not set deploy/region"

  cp clouddeploy-config/delivery-pipeline.yaml.template clouddeploy-config/delivery-pipeline.yaml
  sed -i "s/targetId: staging/targetId: cd-staging/" clouddeploy-config/delivery-pipeline.yaml
  sed -i "s/targetId: prod/targetId: cd-production/" clouddeploy-config/delivery-pipeline.yaml
  sed -i "/targetId: test/d" clouddeploy-config/delivery-pipeline.yaml
  grep -q "targetId: cd-staging" clouddeploy-config/delivery-pipeline.yaml || die "delivery-pipeline.yaml missing cd-staging targetId"
  grep -q "targetId: cd-production" clouddeploy-config/delivery-pipeline.yaml || die "delivery-pipeline.yaml missing cd-production targetId"
  if grep -q "targetId: test" clouddeploy-config/delivery-pipeline.yaml; then die "delivery-pipeline.yaml still contains test target"; fi
  log "delivery-pipeline.yaml targetIds verified"

  "${DEPLOY[@]}" apply --file=clouddeploy-config/delivery-pipeline.yaml || die "Pipeline apply failed"
  "${DEPLOY[@]}" delivery-pipelines describe web-app >/dev/null 2>&1 || die "Pipeline web-app not found after apply"
  log "Delivery pipeline web-app verified"

  poll_cluster cd-staging 900 || die "cd-staging not RUNNING"
  poll_cluster cd-production 900 || die "cd-production not RUNNING"

  for c in cd-staging cd-production; do
    local loc
    loc="$(gcloud container clusters describe "$c" --zone="$ZONE" --format='value(location)' 2>/dev/null || \
           gcloud container clusters describe "$c" --region="$REGION" --format='value(location)' 2>/dev/null || echo "$ZONE")"
    log "Cluster $c location: $loc"
    if [ "$loc" = "$REGION" ]; then
      gcloud container clusters get-credentials "$c" --region="$REGION" || die "get-credentials failed: $c"
    else
      gcloud container clusters get-credentials "$c" --zone="$loc" || die "get-credentials failed: $c"
    fi
    local cur
    cur="$(kubectl config current-context 2>/dev/null || true)"
    if [ "$cur" != "$c" ]; then
      kubectl config rename-context "$cur" "$c" 2>/dev/null || warn "Context rename $cur -> $c failed (may already exist)"
    fi
    kubectl --context "$c" apply -f kubernetes-config/web-app-namespace.yaml || die "Namespace apply failed: $c"
    kubectl --context "$c" get namespace web-app >/dev/null 2>&1 || die "Namespace web-app missing on $c"
  done

  envsubst < clouddeploy-config/target-staging.yaml.template > clouddeploy-config/target-cd-staging.yaml
  envsubst < clouddeploy-config/target-prod.yaml.template > clouddeploy-config/target-cd-production.yaml
  sed -i "s/staging/cd-staging/" clouddeploy-config/target-cd-staging.yaml
  sed -i "s/prod/cd-production/" clouddeploy-config/target-cd-production.yaml
  cat clouddeploy-config/target-cd-staging.yaml
  "${DEPLOY[@]}" apply --file=clouddeploy-config/target-cd-staging.yaml || die "Target apply failed: cd-staging"
  "${DEPLOY[@]}" apply --file=clouddeploy-config/target-cd-production.yaml || die "Target apply failed: cd-production"
  "${DEPLOY[@]}" targets describe cd-staging >/dev/null 2>&1 || die "Target cd-staging not found after apply"
  "${DEPLOY[@]}" targets describe cd-production >/dev/null 2>&1 || die "Target cd-production not found after apply"
  log "Targets cd-staging and cd-production verified"

  # ----- Task 4: release web-app-001 to staging -----
  create_release web-app-001 v1
  poll_rollout web-app-001 cd-staging 1200 || die "web-app-001 staging rollout failed"
  kubectl --context cd-staging get pods -n web-app || true

  # ----- Task 5: promote to production + approve -----
  local prod_line prod_state
  prod_line="$(rollout_for_target web-app-001 cd-production)"
  prod_state="${prod_line##* }"
  if [ "$prod_state" = "SUCCEEDED" ]; then
    log "Resume: web-app-001 already SUCCEEDED on cd-production"
  else
    if [ -z "${prod_line:-}" ] || [ "$prod_line" = " " ]; then
      log "Promoting web-app-001 to cd-production"
      "${DEPLOY[@]}" releases promote --delivery-pipeline=web-app --release=web-app-001 --quiet \
        || die "Promote failed"
    else
      log "Resume: production rollout already exists ($prod_line); skipping promote"
    fi
    local rc=0
    poll_rollout web-app-001 cd-production 1200 || rc=$?
    if [ $rc -eq 2 ]; then
      local rname
      rname="$(rollout_for_target web-app-001 cd-production | awk '{print $1}')"
      [ -n "$rname" ] || die "PENDING_APPROVAL but rollout name not found"
      log "Approving rollout $rname"
      "${DEPLOY[@]}" rollouts approve "$rname" --delivery-pipeline=web-app --release=web-app-001 --quiet \
        || die "Rollout approve failed"
      poll_rollout web-app-001 cd-production 1200 || die "Production rollout failed after approval"
    elif [ $rc -ne 0 ]; then
      die "Production rollout failed"
    fi
  fi
  kubectl --context cd-production get pods -n web-app || true

  # ----- Task 6: v2 change, rebuild leeroy-app:v2, release web-app-002 -----
  local appgo="web/leeroy-app/app.go"
  [ -f "$appgo" ] || die "$appgo missing; source layout changed"
  if grep -q 'leeroooooy app v2' "$appgo"; then
    log "Resume: app.go already contains v2 text"
  else
    python3 - "$appgo" <<'PYEOF'
import sys
p = sys.argv[1]
lines = open(p).read().splitlines()
done = False
# Lab says change line 24; prefer that line when it holds the Fprintf, else the matching line.
idxs = [23] + [i for i, l in enumerate(lines) if "leeroooooy app" in l]
for i in idxs:
    if 0 <= i < len(lines) and "Fprintf" in lines[i]:
        indent = lines[i][: len(lines[i]) - len(lines[i].lstrip())]
        lines[i] = indent + 'fmt.Fprintf(w, "leeroooooy app v2!!\\n")'
        done = True
        break
if not done:
    sys.exit("Fprintf leeroooooy line not found")
open(p, "w").write("\n".join(lines) + "\n")
print("app.go updated to v2")
PYEOF
    [ $? -eq 0 ] || die "app.go v2 edit failed"
  fi
  grep -n 'leeroooooy app v2' "$appgo" || die "app.go v2 text not verified"

  build_image "web/leeroy-app" "$REPO_PATH/leeroy-app:v2"
  create_release web-app-002 v2
  poll_rollout web-app-002 cd-staging 1200 || die "web-app-002 staging rollout failed"
  kubectl --context cd-staging get pods -n web-app || true

  # ----- Task 7: rollback staging to web-app-001 (pause: Task 6 check needs v2 staging) -----
  local before_name
  before_name="$(rollout_for_target web-app-001 cd-staging | awk '{print $1}')"
  local cur002
  cur002="$(rollout_for_target web-app-002 cd-staging | awk '{print $2}')"
  if [ "$cur002" != "SUCCEEDED" ]; then
    warn "web-app-002 staging state is ${cur002:-unknown}; rollback may be premature."
  fi
  echo
  log "PAUSE before rollback: click 'Check my progress' for Tasks 1-6 now (Task 6 needs v2 on staging)."
  log "After checking, press Enter to roll cd-staging back to web-app-001."
  read -r -p "Press Enter to continue with rollback: " _pause || true

  log "Rolling back cd-staging to web-app-001"
  "${DEPLOY[@]}" targets rollback cd-staging --delivery-pipeline=web-app --quiet || die "Rollback failed"
  poll_rollout web-app-001 cd-staging 1200 "$before_name" || die "Rollback rollout did not succeed"
  kubectl --context cd-staging get pods -n web-app || true
  kubectl --context cd-staging get pods -n web-app -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.spec.containers[*].image}{"\n"}{end}' 2>/dev/null || true

  log "GSP393 done ($VERSION_MARKER). Click 'Check my progress' for Task 7 / rollback verification."
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
