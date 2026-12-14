#!/bin/bash
# GSP330 Implement DevOps Workflows in Google Cloud: Challenge Lab - Part 1 (Tasks 1-3)
# VERSION: fix2-2026-12-14
# Aligned with focuses/13287 (Manual Last Updated November 20, 2026): dedicated Gitea
# git-server VM (no GitHub account), manual Cloud Build triggers created via CLI.
set -uo pipefail

VERSION_MARKER="fix2-2026-12-14"
log()  { echo "[gsp330-1] $*"; }
warn() { echo "[gsp330-1][WARN] $*" >&2; }
die()  { echo "[gsp330-1][ERROR] $*" >&2; exit 1; }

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
  gcloud config set compute/region "$REGION" >/dev/null 2>&1 || warn "Could not set compute/region"
  gcloud config set compute/zone "$ZONE" >/dev/null 2>&1 || warn "Could not set compute/zone"
  log "REGION=$REGION ZONE=$ZONE"
}

ensure_api() {
  local api="$1"
  if gcloud services list --enabled --filter="name:$api" --format='value(name)' 2>/dev/null | grep -qx "$api"; then
    log "API already enabled: $api"; return 0
  fi
  log "Enabling API: $api"
  gcloud services enable "$api" 2>/dev/null || warn "Could not enable $api (may already work or permission limited). Continuing."
}

cli_has() { local cmd="$1" pat="${2:-}"; if [ -n "$pat" ]; then $cmd --help 2>/dev/null | grep -q "$pat"; else $cmd --help >/dev/null 2>&1; fi; }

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

detect_git_server() {
  log "Runtime-validating pre-provisioned git-server VM"
  gcloud compute instances list --filter='name=git-server' --format='table(name,zone,status)' 2>/dev/null || true
  GIT_SERVER_IP="$(gcloud compute instances describe git-server --zone="$ZONE" --format='get(networkInterfaces[0].accessConfigs[0].natIP)' 2>/dev/null || true)"
  if [ -z "${GIT_SERVER_IP:-}" ]; then
    local z
    z="$(gcloud compute instances list --filter='name=git-server' --format='value(zone)' 2>/dev/null | head -n 1)"
    [ -n "$z" ] && GIT_SERVER_IP="$(gcloud compute instances describe git-server --zone="$z" --format='get(networkInterfaces[0].accessConfigs[0].natIP)' 2>/dev/null || true)"
  fi
  [ -n "${GIT_SERVER_IP:-}" ] || die "git-server VM not found or has no external IP. This lab version expects a pre-provisioned git-server; check Task 1 in your lab text."
  export GIT_SERVER_IP
  log "GIT_SERVER_IP=$GIT_SERVER_IP"
}

poll_cluster() { # name timeout_s
  local name="$1" timeout="${2:-900}" deadline=$((SECONDS + ${2:-900})) status=""
  while [ $SECONDS -lt $deadline ]; do
    status="$(gcloud container clusters describe "$name" --zone="$ZONE" --format='value(status)' 2>/dev/null || true)"
    log "Cluster $name status: ${status:-unknown}"
    [ "$status" = "RUNNING" ] && return 0
    [ "$status" = "ERROR" ] && break
    sleep 15
  done
  warn "Cluster $name did not reach RUNNING (last: ${status:-unknown}). Diagnostics:"
  gcloud container clusters describe "$name" --zone="$ZONE" 2>&1 | head -n 60 || true
  return 1
}

gitea_repo_exists() {
  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' "http://${GIT_SERVER_IP}:3000/giteaadmin/sample-app" 2>/dev/null || echo 000)"
  [ "$code" = "200" ]
}

ensure_gitea_repo() {
  if gitea_repo_exists; then
    log "Gitea repo giteaadmin/sample-app exists"
    return 0
  fi
  log "Gitea repo not found; creating via Gitea API (REST route: POST /api/v1/user/repos)"
  local code
  code="$(curl -s -o /tmp/gitea-create.json -w '%{http_code}' -u 'giteaadmin:GiteaPassword123' \
    -H 'Content-Type: application/json' -X POST "http://${GIT_SERVER_IP}:3000/api/v1/user/repos" \
    -d '{"name":"sample-app","private":false}' 2>/dev/null || echo 000)"
  log "Gitea create HTTP $code"
  cat /tmp/gitea-create.json 2>/dev/null | head -c 500; echo
  gitea_repo_exists || die "Could not create Gitea repo sample-app. Create it manually in the Gitea UI (user giteaadmin), then rerun this script."
}

trigger_exists() { # name
  gcloud builds triggers list --region="$REGION" --format='value(name)' 2>/dev/null | grep -qx "$1" || \
  gcloud builds triggers list --format='value(name)' 2>/dev/null | grep -qx "$1"
}

create_trigger() { # name config_file
  local name="$1" cfg="$2"
  if trigger_exists "$name"; then
    log "Resume: trigger $name exists"
    return 0
  fi
  if cli_has "gcloud builds triggers create manual" "inline-config"; then
    log "Trigger route: CLI 'gcloud builds triggers create manual --inline-config'"
    gcloud builds triggers create manual \
      --name="$name" \
      --inline-config="$cfg" \
      --service-account="projects/${PROJECT_ID}/serviceAccounts/${PROJECT_NUMBER}-compute@developer.gserviceaccount.com" \
      --region="$REGION" || die "Trigger create failed: $name"
  else
    warn "CLI lacks 'triggers create manual --inline-config'. REST fallback: POST https://cloudbuild.googleapis.com/v1/projects/$PROJECT_ID/triggers"
    python3 - "$cfg" "$name" <<'PYEOF' || die "REST trigger create failed for $name; create it manually in Console > Cloud Build > Triggers with the values printed above, then rerun."
import json, subprocess, sys, urllib.request
cfg, name = sys.argv[1], sys.argv[2]
try:
    import yaml
except ImportError:
    sys.exit("PyYAML unavailable for REST fallback")
build = yaml.safe_load(open(cfg))
token = subprocess.check_output(["gcloud", "auth", "print-access-token"]).decode().strip()
import os
proj = os.environ["PROJECT_ID"]; num = os.environ["PROJECT_NUMBER"]
body = {"name": name, "build": build,
        "serviceAccount": f"projects/{proj}/serviceAccounts/{num}-compute@developer.gserviceaccount.com"}
req = urllib.request.Request(f"https://cloudbuild.googleapis.com/v1/projects/{proj}/triggers",
    data=json.dumps(body).encode(), method="POST",
    headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"})
print(urllib.request.urlopen(req).read().decode()[:500])
PYEOF
  fi
  trigger_exists "$name" || die "Trigger $name not found after create"
  log "Trigger verified: $name"
}

main() {
  log "GSP330 part 1 script $VERSION_MARKER (Tasks 1-3)"
  detect_project
  detect_region_zone
  detect_git_server

  # ----- Task 1: APIs, IAM, git config, repo, cluster, namespaces -----
  ensure_api container.googleapis.com
  ensure_api cloudbuild.googleapis.com

  local cb_sa="${PROJECT_NUMBER}@cloudbuild.gserviceaccount.com"
  local roles
  roles="$(gcloud projects get-iam-policy "$PROJECT_ID" --flatten='bindings[].members' \
    --filter="bindings.members:$cb_sa" --format='value(bindings.role)' 2>/dev/null || true)"
  if echo "$roles" | grep -qx "roles/container.developer"; then
    log "IAM ok: $cb_sa has roles/container.developer"
  else
    grant_with_condition_fallback "IAM grant roles/container.developer" gcloud projects add-iam-policy-binding "$PROJECT_ID" \
      --member="serviceAccount:$cb_sa" --role="roles/container.developer" \
      && log "IAM added: roles/container.developer for $cb_sa" \
      || warn "Could not add container.developer for $cb_sa. Continuing; builds will surface any real error."
  fi

  git config --global user.name "Student"
  git config --global user.email "student@qwiklabs.net"
  log "Git configured: Student <student@qwiklabs.net>"

  if gcloud artifacts repositories describe my-repository --location="$REGION" >/dev/null 2>&1; then
    log "Resume: Artifact Registry repo my-repository exists"
  else
    gcloud artifacts repositories create my-repository \
      --repository-format=docker --location="$REGION" --description="Awesome Lab" \
      || die "Artifact Registry repo create failed"
  fi

  if gcloud container clusters describe hello-cluster --zone="$ZONE" >/dev/null 2>&1; then
    log "Resume: cluster hello-cluster exists"
  else
    log "Creating hello-cluster (Regular channel, autoscaling 2-6, 3 nodes)"
    gcloud container clusters create hello-cluster --zone="$ZONE" \
      --release-channel=regular --num-nodes=3 \
      --enable-autoscaling --min-nodes=2 --max-nodes=6 \
      || die "Cluster create failed"
  fi
  poll_cluster hello-cluster 900 || die "hello-cluster not RUNNING"
  gcloud container clusters get-credentials hello-cluster --zone="$ZONE" || die "get-credentials failed"
  for ns in prod dev; do
    kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply -f - || die "Namespace create failed: $ns"
    kubectl get namespace "$ns" >/dev/null 2>&1 || die "Namespace $ns missing"
  done
  log "Namespaces prod and dev verified"

  # ----- Task 2: sample code -> git server (master + dev) -----
  cd "$HOME" || die "Cannot cd home"
  mkdir -p sample-app
  if [ -f sample-app/cloudbuild.yaml ] && [ -f sample-app/cloudbuild-dev.yaml ]; then
    log "Resume: sample-app code already present"
  else
    if cli_has "gcloud storage cp"; then
      log "Storage route: CLI 'gcloud storage cp'"
      gcloud storage cp -r "gs://spls/gsp330/sample-app/*" sample-app || die "Sample code copy failed"
    else
      log "Storage route: gsutil fallback"
      gsutil cp -r "gs://spls/gsp330/sample-app/*" sample-app || die "Sample code copy failed"
    fi
  fi
  [ -f sample-app/cloudbuild.yaml ] || die "sample-app/cloudbuild.yaml missing after copy"
  [ -f sample-app/cloudbuild-dev.yaml ] || die "sample-app/cloudbuild-dev.yaml missing after copy"

  for file in sample-app/cloudbuild-dev.yaml sample-app/cloudbuild.yaml; do
    sed -i "s/<your-region>/${REGION}/g" "$file"
    sed -i "s/<your-zone>/${ZONE}/g" "$file"
    sed -i "s/<your-version>/v1.0/g" "$file"
    sed -i "s/<version>/v1.0/g" "$file"
  done
  log "Placeholders remaining in build configs (should be none):"
  grep -n "<[^>]*>" sample-app/cloudbuild-dev.yaml sample-app/cloudbuild.yaml || log "none"
  log "cloudbuild.yaml:"; cat sample-app/cloudbuild.yaml
  log "cloudbuild-dev.yaml:"; cat sample-app/cloudbuild-dev.yaml

  ensure_gitea_repo
  cd "$HOME/sample-app" || die "Cannot cd sample-app"
  if [ -d .git ]; then
    log "Resume: git repo already initialized"
  else
    git init || die "git init failed"
  fi
  git remote get-url origin >/dev/null 2>&1 || git remote add origin "http://${GIT_SERVER_IP}:3000/giteaadmin/sample-app.git"
  git branch -m master 2>/dev/null || git checkout -B master || die "Cannot set master branch"
  git add .
  if git diff --cached --quiet; then
    log "No changes to commit on master"
  else
    git commit -m "initial commit" || die "git commit failed"
  fi
  git push -u "http://giteaadmin:GiteaPassword123@${GIT_SERVER_IP}:3000/giteaadmin/sample-app.git" master \
    || die "git push master failed"
  if git show-ref --verify --quiet refs/heads/dev; then
    git checkout dev || die "git checkout dev failed"
  else
    git checkout -b dev || die "git checkout -b dev failed"
  fi
  git push -u "http://giteaadmin:GiteaPassword123@${GIT_SERVER_IP}:3000/giteaadmin/sample-app.git" dev \
    || die "git push dev failed"
  log "Remote branches:"
  git ls-remote "http://${GIT_SERVER_IP}:3000/giteaadmin/sample-app.git" 2>/dev/null | head -n 10 || true

  # ----- Task 3: Cloud Build triggers -----
  cd "$HOME/sample-app" || die "Cannot cd sample-app"
  create_trigger sample-app-prod-deploy cloudbuild.yaml
  create_trigger sample-app-dev-deploy cloudbuild-dev.yaml
  log "Triggers:"
  gcloud builds triggers list --region="$REGION" 2>/dev/null || gcloud builds triggers list || true

  log "Part 1 done ($VERSION_MARKER). Click 'Check my progress' for Tasks 1-3, then run gsp330-2.sh."
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
