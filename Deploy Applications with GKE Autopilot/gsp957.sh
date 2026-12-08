#!/bin/bash
# GSP957 - Deploy Applications with GKE Autopilot (lab 2026-12-05)
# CP1 Deploy voting app (40) | CP2 Test voting app (30) | CP3 Delete app (30)

BLACK=`tput setaf 0`
RED=`tput setaf 1`
GREEN=`tput setaf 2`
YELLOW=`tput setaf 3`
BLUE=`tput setaf 4`
MAGENTA=`tput setaf 5`
CYAN=`tput setaf 6`
WHITE=`tput setaf 7`

BG_BLACK=`tput setab 0`
BG_RED=`tput setab 1`
BG_GREEN=`tput setab 2`
BG_YELLOW=`tput setab 3`
BG_BLUE=`tput setab 4`
BG_MAGENTA=`tput setab 5`
BG_CYAN=`tput setab 6`
BG_WHITE=`tput setab 7`

BOLD=`tput bold`
RESET=`tput sgr0`
#----------------------------------------------------start--------------------------------------------------#

echo "${YELLOW}${BOLD}Starting${RESET}" "${GREEN}${BOLD}Execution${RESET}"

ok()   { echo "${GREEN}${BOLD}[OK]${RESET} $1"; }
fail() { echo "${RED}${BOLD}[FAIL]${RESET} $1"; }
info() { echo "${CYAN}[..]${RESET} $1"; }

export PROJECT_ID=$(gcloud config get-value project 2>/dev/null)
export DEVSHELL_PROJECT_ID="${DEVSHELL_PROJECT_ID:-$PROJECT_ID}"
info "PROJECT_ID=${PROJECT_ID}"

REGION=$(gcloud compute project-info describe \
  --format="value(commonInstanceMetadata.items[google-compute-default-region])" 2>/dev/null || true)
if [ -z "${REGION:-}" ] || [ "${REGION}" = "(unset)" ]; then
  REGION=$(gcloud compute regions list --format='value(name)' --limit=1 2>/dev/null || true)
fi
info "REGION=${REGION}"
gcloud config set compute/region "${REGION}" --quiet >/dev/null 2>&1 || true

CLUSTER="dev-cluster"

# ---- Task 1: Download sample app from pre-provisioned GCS bucket ----
info "Discovering assets bucket (voting-demo.tar.gz)..."
ASSETS_BUCKET=""
for b in $(gcloud storage buckets list --format='value(name)' 2>/dev/null); do
  if gcloud storage objects describe "gs://${b}/voting-demo.tar.gz" >/dev/null 2>&1; then
    ASSETS_BUCKET="${b}"
    break
  fi
done
if [ -z "${ASSETS_BUCKET}" ]; then
  # fallback: any object named voting-demo.tar.gz in project
  ASSETS_BUCKET=$(gcloud storage ls --recursive --format='value(bucket)' 2>/dev/null \
    | grep -E '.' | head -1 || true)
  # last resort: search all buckets for the object name
  if [ -z "${ASSETS_BUCKET}" ]; then
    for b in $(gcloud storage buckets list --format='value(name)' 2>/dev/null); do
      if gcloud storage ls "gs://${b}/" 2>/dev/null | grep -q 'voting-demo.tar.gz'; then
        ASSETS_BUCKET="${b}"
        break
      fi
    done
  fi
fi

if [ -n "${ASSETS_BUCKET}" ]; then
  ok "Assets bucket: gs://${ASSETS_BUCKET}"
  mkdir -p ~/voting-demo
  gcloud storage cp "gs://${ASSETS_BUCKET}/voting-demo.tar.gz" ~/voting-demo/ \
    && ok "Downloaded voting-demo.tar.gz" \
    || fail "download archive"
  tar -xzf ~/voting-demo/voting-demo.tar.gz -C ~/voting-demo \
    && ok "Extracted to ~/voting-demo" \
    || fail "extract archive"
else
  fail "Could not find bucket with voting-demo.tar.gz"
  echo "  List buckets: gcloud storage buckets list"
  echo "  Then: gcloud storage cp gs://BUCKET/voting-demo.tar.gz ~/voting-demo/"
  exit 1
fi

cd ~/voting-demo/v2 || exit 1
info "Contents:"; ls kubernetes src 2>/dev/null || true

# ---- Task 2: Connect to pre-provisioned Autopilot cluster ----
info "Getting credentials for ${CLUSTER}..."
if gcloud container clusters get-credentials "${CLUSTER}" --region "${REGION}"; then
  ok "kubeconfig -> ${CLUSTER}"
else
  fail "get-credentials ${CLUSTER} --region ${REGION}"
  exit 1
fi
kubectl get namespaces >/dev/null && ok "kubectl connectivity OK" || fail "kubectl get namespaces"

# ---- Task 3: Build images with Cloud Build -> Artifact Registry ----
REPO="${REGION}-docker.pkg.dev/${PROJECT_ID}/voting-app"
# Prefer pre-provisioned repo name if present
AR_NAME=$(gcloud artifacts repositories list \
  --format='value(name)' 2>/dev/null | grep -i 'voting-app' | head -1 || true)
if [ -n "${AR_NAME}" ]; then
  # name is like projects/P/locations/R/repositories/voting-app
  AR_LOC=$(echo "${AR_NAME}" | awk -F/ '{print $4}')
  AR_REPO=$(echo "${AR_NAME}" | awk -F/ '{print $6}')
  REPO="${AR_LOC}-docker.pkg.dev/${PROJECT_ID}/${AR_REPO}"
fi
export REPO
info "REPO=${REPO}"

info "Building web:v1 (Cloud Build)..."
if gcloud builds submit src/web --tag="${REPO}/web:v1" --quiet; then
  ok "web:v1 pushed"
else
  fail "build web"
  exit 1
fi

info "Building vote:v1 (Cloud Build)..."
if gcloud builds submit src/vote --tag="${REPO}/vote:v1" --quiet; then
  ok "vote:v1 pushed"
else
  fail "build vote"
  exit 1
fi

sed -i "s|gcr.io/voting-app/web|${REPO}/web:v1|g" kubernetes/web.yaml
sed -i "s|gcr.io/voting-app/vote|${REPO}/vote:v1|g" kubernetes/vote.yaml
ok "Manifests updated to Artifact Registry images"

info "Applying manifests (Autopilot provisions nodes, 2-4 min)..."
kubectl apply -f kubernetes/ || fail "kubectl apply"
kubectl rollout status deployment/database --timeout=5m
kubectl rollout status deployment/vote --timeout=5m
kubectl rollout status deployment/web --timeout=5m
kubectl get pods
ok "Deploy checkpoint ready -> click Check my progress (Deploy the voting application)"

# ---- Task 4: Wait for LoadBalancer IP + cast vote + /results ----
info "Waiting for web-external external IP..."
EXTERNAL_IP=""
for i in $(seq 1 36); do
  EXTERNAL_IP=$(kubectl get svc web-external -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)
  if [ -n "${EXTERNAL_IP}" ]; then
    break
  fi
  echo "  waiting IP (${i}/36)..."
  sleep 10
done

if [ -z "${EXTERNAL_IP}" ]; then
  fail "No external IP for web-external yet - re-check later"
else
  ok "http://${EXTERNAL_IP}"
  # Cast a vote (form field vote=a|b, cookie voter_id)
  info "Casting vote..."
  curl -s -o /tmp/vote_page.html -w 'POST / HTTP %{http_code}\n' \
    -X POST "http://${EXTERNAL_IP}/" \
    -d "vote=b" \
    -c /tmp/voting_cookies.txt \
    -b /tmp/voting_cookies.txt || true
  sleep 2
  RESULTS=$(curl -s "http://${EXTERNAL_IP}/results" || true)
  echo "  /results => ${RESULTS}"
  if echo "${RESULTS}" | grep -q '"success": *true'; then
    ok "Test checkpoint ready -> click Check my progress (Test the voting application)"
  else
    # try vote=a as fallback
    curl -s -o /dev/null -X POST "http://${EXTERNAL_IP}/" -d "vote=a" || true
    sleep 2
    RESULTS=$(curl -s "http://${EXTERNAL_IP}/results" || true)
    echo "  /results retry => ${RESULTS}"
    if echo "${RESULTS}" | grep -q '"success": *true'; then
      ok "Test checkpoint ready"
    else
      fail "Vote/results not success yet - open http://${EXTERNAL_IP} and click TABS/SPACES, then /results"
    fi
  fi
fi

echo
echo "${YELLOW}${BOLD}==== Status ====${RESET}"
echo "1. Deploy:  $(kubectl get deploy database,vote,web --no-headers 2>/dev/null | wc -l) deployments"
echo "2. Test:    http://${EXTERNAL_IP:-?}  results=${RESULTS:-n/a}"
echo "3. Delete:  pending (run after CP1+CP2 pass)"
echo
echo "${GREEN}${BOLD}Click Check my progress for Deploy + Test FIRST.${RESET}"

# ---- Task 5: Delete (checkpoint 3) ----
if [ "${AUTO_DELETE:-0}" = "1" ]; then
  DO_DELETE=1
else
  echo -ne "${YELLOW}${BOLD}After CP1+CP2 pass, delete app now? (Y/n): ${RESET}"
  read -r answer
  case "${answer}" in
    [Nn]|"") DO_DELETE=0 ;;
    *) DO_DELETE=1 ;;
  esac
fi

if [ "${DO_DELETE}" = "1" ]; then
  info "kubectl delete -f kubernetes/ ..."
  kubectl delete -f kubernetes/ --ignore-not-found=true
  kubectl get deployments || true
  ok "Delete checkpoint ready -> click Check my progress (Delete the application from the cluster)"
else
  echo "${YELLOW}Skipped delete. Run later:${RESET}"
  echo "  cd ~/voting-demo/v2 && kubectl delete -f kubernetes/"
fi

echo
echo "${RED}${BOLD}Congratulations${RESET}" "${WHITE}${BOLD}for${RESET}" "${GREEN}${BOLD}Completing the Lab !!!${RESET}"

#-----------------------------------------------------end----------------------------------------------------------#
