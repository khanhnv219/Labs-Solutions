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

CLUSTER="dev-cluster"

# ---- Discover REGION from pre-provisioned cluster (lab example: us-east4) ----
info "Discovering ${CLUSTER} region..."
REGION=$(gcloud container clusters list \
  --filter="name:${CLUSTER}" \
  --format="value(location)" 2>/dev/null | head -1)
if [ -z "${REGION}" ]; then
  REGION=$(gcloud compute project-info describe \
    --format="value(commonInstanceMetadata.items[google-compute-default-region])" 2>/dev/null || true)
fi
if [ -z "${REGION}" ] || [ "${REGION}" = "(unset)" ]; then
  fail "Cannot find region for ${CLUSTER}. Set: export REGION=<lab-region>"
  exit 1
fi
info "REGION=${REGION} (from cluster)"
gcloud config set compute/region "${REGION}" --quiet >/dev/null 2>&1 || true

# ---- Task 1: Download sample app ----
# Lab pattern: gs://${PROJECT_ID}-assets/voting-demo.tar.gz
info "Resolving assets bucket..."
ASSETS_BUCKET=""
CANDIDATES="${PROJECT_ID}-assets"
for b in $(gcloud storage buckets list --format='value(name)' 2>/dev/null); do
  CANDIDATES="${CANDIDATES} ${b}"
done
for b in ${CANDIDATES}; do
  if gcloud storage objects describe "gs://${b}/voting-demo.tar.gz" >/dev/null 2>&1; then
    ASSETS_BUCKET="${b}"
    break
  fi
done

if [ -z "${ASSETS_BUCKET}" ]; then
  fail "No bucket with voting-demo.tar.gz. Try: gcloud storage buckets list"
  exit 1
fi
ok "Assets: gs://${ASSETS_BUCKET}/voting-demo.tar.gz"

mkdir -p ~/voting-demo
rm -f ~/voting-demo/voting-demo.tar.gz
gcloud storage cp "gs://${ASSETS_BUCKET}/voting-demo.tar.gz" ~/voting-demo/ \
  && ok "Downloaded" || { fail "download"; exit 1; }
tar -xzf ~/voting-demo/voting-demo.tar.gz -C ~/voting-demo \
  && ok "Extracted ~/voting-demo" || { fail "extract"; exit 1; }

cd ~/voting-demo/v2 || exit 1
info "Contents:"; ls kubernetes src 2>/dev/null || true

# ---- Task 2: Connect to Autopilot cluster ----
info "get-credentials ${CLUSTER} --region ${REGION}"
if gcloud container clusters get-credentials "${CLUSTER}" --region "${REGION}"; then
  ok "kubeconfig -> ${CLUSTER}"
else
  fail "get-credentials"
  exit 1
fi
kubectl get namespaces >/dev/null && ok "kubectl OK" || fail "kubectl get namespaces"

# ---- Task 3: Cloud Build -> Artifact Registry -> kubectl ----
# Lab: export REPO=${REGION}-docker.pkg.dev/${PROJECT_ID}/voting-app
REPO="${REGION}-docker.pkg.dev/${PROJECT_ID}/voting-app"
export REPO
info "REPO=${REPO}"

# Ensure Artifact Registry repo exists (lab pre-provisions; create if missing)
AR_REPO_NAME="voting-app"
AR_LOC="${REGION}"
if ! gcloud artifacts repositories describe "${AR_REPO_NAME}" \
    --location="${AR_LOC}" >/dev/null 2>&1; then
  info "Creating Artifact Registry ${AR_REPO_NAME}..."
  gcloud artifacts repositories create "${AR_REPO_NAME}" \
    --repository-format=docker \
    --location="${AR_LOC}" \
    --description="voting-app" >/dev/null 2>&1 || true
fi

info "Building web:v1..."
gcloud builds submit src/web --tag="${REPO}/web:v1" --quiet \
  && ok "web:v1 -> ${REPO}/web:v1" || { fail "build web"; exit 1; }

info "Building vote:v1..."
gcloud builds submit src/vote --tag="${REPO}/vote:v1" --quiet \
  && ok "vote:v1 -> ${REPO}/vote:v1" || { fail "build vote"; exit 1; }

# Lab sed: replace gcr.io/voting-app/{web,vote}
sed -i "s|gcr.io/voting-app/web|${REPO}/web:v1|g" kubernetes/web.yaml
sed -i "s|gcr.io/voting-app/vote|${REPO}/vote:v1|g" kubernetes/vote.yaml
# Also patch any gcr.io/... image refs if manifests differ
grep -n 'image:' kubernetes/web.yaml kubernetes/vote.yaml || true
ok "Manifests patched"

info "kubectl apply + rollout (2-4 min)..."
kubectl apply -f kubernetes/ || fail "kubectl apply"
kubectl rollout status deployment/database --timeout=5m
kubectl rollout status deployment/vote --timeout=5m
kubectl rollout status deployment/web --timeout=5m
kubectl get pods
DEPLOY_READY=$(kubectl get deploy database,vote,web --no-headers 2>/dev/null | wc -l)
if [ "${DEPLOY_READY}" -ge 3 ]; then
  ok "CP1 Deploy ready (${DEPLOY_READY}/3) -> Check my progress"
else
  fail "Deployments incomplete"
fi

# Verify images point at AR
echo "Images in use:"
kubectl get deploy database,vote,web -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.template.spec.containers[0].image}{"\n"}{end}' 2>/dev/null || true

# ---- Task 4: External IP + vote + /results ----
info "Waiting for web-external IP..."
EXTERNAL_IP=""
for i in $(seq 1 42); do
  EXTERNAL_IP=$(kubectl get svc web-external -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)
  [ -n "${EXTERNAL_IP}" ] && break
  echo "  waiting (${i}/42)..."
  sleep 10
done

RESULTS=""
if [ -z "${EXTERNAL_IP}" ]; then
  fail "No external IP yet"
else
  ok "http://${EXTERNAL_IP}"
  # Wait until HTTP responds (LB can take a few min)
  info "Waiting for HTTP 200 on LB..."
  for i in $(seq 1 30); do
    CODE=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://${EXTERNAL_IP}/" || echo 000)
    if [ "${CODE}" = "200" ]; then
      ok "GET / -> 200"
      break
    fi
    echo "  HTTP ${CODE} (${i}/30)..."
    sleep 10
  done

  info "Cast vote (POST form vote=b)..."
  curl -s -o /tmp/vote_page.html -w 'POST / -> %{http_code}\n' \
    -X POST "http://${EXTERNAL_IP}/" \
    -H 'Content-Type: application/x-www-form-urlencoded' \
    -d "vote=b" \
    -c /tmp/voting_cookies.txt || true
  sleep 3
  RESULTS=$(curl -s --max-time 10 "http://${EXTERNAL_IP}/results" || true)
  echo "  /results => ${RESULTS}"

  if ! echo "${RESULTS}" | grep -q '"success": *true'; then
    curl -s -o /dev/null -X POST "http://${EXTERNAL_IP}/" \
      -H 'Content-Type: application/x-www-form-urlencoded' \
      -d "vote=a" -c /tmp/voting_cookies.txt || true
    sleep 3
    RESULTS=$(curl -s --max-time 10 "http://${EXTERNAL_IP}/results" || true)
    echo "  /results retry => ${RESULTS}"
  fi

  if echo "${RESULTS}" | grep -q '"success": *true'; then
    ok "CP2 Test ready -> Check my progress"
  else
    fail "Open http://${EXTERNAL_IP} click TABS/SPACES then /results"
  fi
fi

echo
echo "${YELLOW}${BOLD}==== Status ====${RESET}"
echo "1. Deploy: $(kubectl get deploy database,vote,web --no-headers 2>/dev/null | wc -l)/3 ready"
echo "2. Test:   http://${EXTERNAL_IP:-?}"
echo "           ${RESULTS:-n/a}"
echo "3. Delete: after CP1+CP2 pass"
echo
echo "${GREEN}${BOLD}Order: Check Deploy -> Check Test -> then delete (CP3).${RESET}"

# ---- Task 5: Delete ----
if [ "${AUTO_DELETE:-0}" = "1" ]; then
  DO_DELETE=1
else
  echo -ne "${YELLOW}${BOLD}Delete app now for CP3? (Y/n): ${RESET}"
  read -r answer
  case "${answer}" in
    [Nn]|"") DO_DELETE=0 ;;
    *) DO_DELETE=1 ;;
  esac
fi

if [ "${DO_DELETE}" = "1" ]; then
  info "kubectl delete -f kubernetes/"
  kubectl delete -f kubernetes/ --ignore-not-found=true
  kubectl get deployments 2>/dev/null || true
  ok "CP3 Delete ready -> Check my progress"
else
  echo "${YELLOW}Skipped. Later:${RESET} cd ~/voting-demo/v2 && kubectl delete -f kubernetes/"
fi

echo
echo "${RED}${BOLD}Congratulations${RESET}" "${WHITE}${BOLD}for${RESET}" "${GREEN}${BOLD}Completing the Lab !!!${RESET}"

#-----------------------------------------------------end----------------------------------------------------------#
