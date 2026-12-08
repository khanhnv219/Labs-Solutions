#!/bin/bash
# GSP1088 - Log Analytics on Google Cloud (lab 2026-08-06)
# CP1 Deploy application | CP2 Create a Log bucket | CP3 Create the log sink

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
skip() { echo "${YELLOW}[--]${RESET} $1"; }

export PROJECT_ID=$(gcloud config get-value project 2>/dev/null)
export DEVSHELL_PROJECT_ID="${DEVSHELL_PROJECT_ID:-$PROJECT_ID}"
info "PROJECT_ID=${PROJECT_ID}"

CLUSTER="day2-ops"
BUCKET_ID="day2ops-log"
BQ_DATASET="day2ops_log"
SINK_NAME="day2ops-sink"

# ---- Task 1: get-credentials (zone or region) ----
info "Discovering ${CLUSTER} location..."
CLUSTER_LOC=$(gcloud container clusters list \
  --filter="name=${CLUSTER}" \
  --format="value(location)" 2>/dev/null | head -1)

if [ -z "${CLUSTER_LOC}" ]; then
  fail "Cluster ${CLUSTER} not found. Wait for lab provisioning: gcloud container clusters list"
  exit 1
fi
info "LOCATION=${CLUSTER_LOC}"

if gcloud container clusters describe "${CLUSTER}" --region="${CLUSTER_LOC}" >/dev/null 2>&1; then
  gcloud config set compute/region "${CLUSTER_LOC}" --quiet >/dev/null 2>&1 || true
  gcloud container clusters get-credentials "${CLUSTER}" --region="${CLUSTER_LOC}" \
    && ok "kubeconfig (--region ${CLUSTER_LOC})" || fail "get-credentials --region"
elif gcloud container clusters describe "${CLUSTER}" --zone="${CLUSTER_LOC}" >/dev/null 2>&1; then
  gcloud config set compute/zone "${CLUSTER_LOC}" --quiet >/dev/null 2>&1 || true
  gcloud container clusters get-credentials "${CLUSTER}" --zone="${CLUSTER_LOC}" \
    && ok "kubeconfig (--zone ${CLUSTER_LOC})" || fail "get-credentials --zone"
else
  fail "Cannot describe ${CLUSTER} at ${CLUSTER_LOC}"
  exit 1
fi

info "Waiting for nodes Ready..."
kubectl wait --for=condition=Ready nodes --all --timeout=180s >/dev/null 2>&1 || true
kubectl get nodes 2>/dev/null || true

# ---- Task 2: Deploy Online Boutique ----
info "Cloning microservices-demo..."
if [ -d microservices-demo/.git ]; then
  skip "microservices-demo exists"
  cd microservices-demo || exit 1
  git pull --ff-only >/dev/null 2>&1 || true
else
  git clone https://github.com/GoogleCloudPlatform/microservices-demo.git \
    && ok "cloned" || { fail "git clone"; exit 1; }
  cd microservices-demo || exit 1
fi

info "kubectl apply -f release/kubernetes-manifests.yaml..."
kubectl apply -f release/kubernetes-manifests.yaml \
  && ok "manifests applied" || fail "kubectl apply"

info "Waiting for all pods Running/Ready (up to 10 min)..."
for i in $(seq 1 60); do
  not_ready=$(kubectl get pods --no-headers 2>/dev/null \
    | grep -vE 'Running|Completed' | wc -l | tr -d ' ')
  if [ "${not_ready:-1}" -eq 0 ]; then
    ok "All pods ready (${i}x10s)"
    break
  fi
  if [ $((i % 6)) -eq 0 ]; then
    info "  still ${not_ready} not ready... (${i}/60)"
  fi
  sleep 10
done
kubectl get pods 2>/dev/null || true

info "Waiting for frontend-external IP..."
EXTERNAL_IP=""
for i in $(seq 1 42); do
  EXTERNAL_IP=$(kubectl get service frontend-external \
    -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)
  [ -n "${EXTERNAL_IP}" ] && break
  sleep 10
done

if [ -z "${EXTERNAL_IP}" ]; then
  fail "No external IP for frontend-external yet"
else
  ok "EXTERNAL_IP=${EXTERNAL_IP}"
  info "Waiting HTTP 200 on app..."
  HTTP_CODE=000
  for i in $(seq 1 30); do
    HTTP_CODE=$(curl -o /dev/null -s -w '%{http_code}' --max-time 5 \
      "http://${EXTERNAL_IP}/" 2>/dev/null || echo 000)
    if [ "${HTTP_CODE}" = "200" ]; then
      break
    fi
    sleep 10
  done
  if [ "${HTTP_CODE}" = "200" ]; then
    ok "CP1 Deploy ready (HTTP 200) -> Check my progress"
  else
    fail "App HTTP=${HTTP_CODE} - open http://${EXTERNAL_IP} then re-check"
  fi
fi

# ---- Task 3a: Create log bucket day2ops-log + analytics + linked BQ dataset ----
info "Creating log bucket ${BUCKET_ID} (global)..."
if gcloud logging buckets describe "${BUCKET_ID}" --location=global >/dev/null 2>&1; then
  skip "bucket ${BUCKET_ID} exists"
else
  gcloud logging buckets create "${BUCKET_ID}" \
    --location=global \
    --description="day2ops log bucket" \
    && ok "bucket created" || fail "create bucket"
fi

info "Enabling Observability/Log Analytics on ${BUCKET_ID}..."
if gcloud logging buckets update "${BUCKET_ID}" \
    --location=global --enable-analytics 2>/dev/null; then
  ok "analytics enabled"
else
  # already enabled or flag differences
  skip "analytics update (may already be on)"
  gcloud logging buckets update "${BUCKET_ID}" \
    --location=global --enable-analytics || true
fi

info "Linking BigQuery dataset ${BQ_DATASET}..."
# Create dataset if missing, then link
if ! bq --project_id="${PROJECT_ID}" show "${PROJECT_ID}:${BQ_DATASET}" >/dev/null 2>&1; then
  bq --project_id="${PROJECT_ID}" mk --dataset \
    --location=global "${PROJECT_ID}:${BQ_DATASET}" >/dev/null 2>&1 \
    && ok "BQ dataset ${BQ_DATASET}" || skip "BQ dataset (may exist / link will create)"
fi
if gcloud logging buckets update "${BUCKET_ID}" \
    --location=global \
    --link-bigquery-dataset="${BQ_DATASET}" 2>/dev/null; then
  ok "linked BQ dataset ${BQ_DATASET}"
else
  skip "link BQ (already linked or will link via console)"
fi

# Also upgrade _Default (lab alternative path; harmless)
gcloud logging buckets update _Default \
  --location=global --enable-analytics >/dev/null 2>&1 || true

if gcloud logging buckets describe "${BUCKET_ID}" --location=global >/dev/null 2>&1; then
  ok "CP2 Log bucket ready -> Check my progress (Create a Log bucket)"
else
  fail "CP2 bucket missing"
fi

# ---- Task 3b: Log sink -> day2ops-log ----
SINK_DEST="logging.googleapis.com/projects/${PROJECT_ID}/locations/global/buckets/${BUCKET_ID}"

info "Creating log sink ${SINK_NAME}..."
if gcloud logging sinks describe "${SINK_NAME}" >/dev/null 2>&1; then
  skip "sink ${SINK_NAME} exists"
  # ensure destination correct
  CUR_DEST=$(gcloud logging sinks describe "${SINK_NAME}" --format="value(writerIdentity)" 2>/dev/null || true)
  info "writerIdentity=${CUR_DEST}"
else
  gcloud logging sinks create "${SINK_NAME}" \
    "${SINK_DEST}" \
    --log-filter='resource.type="k8s_container"' \
    --include-children \
    && ok "sink created" || {
      # retry without --include-children if unsupported
      gcloud logging sinks create "${SINK_NAME}" \
        "${SINK_DEST}" \
        --log-filter='resource.type="k8s_container"' \
        && ok "sink created (no include-children)" || fail "create sink"
    }
fi

# Grant sink writer permission on bucket (required for logs to land)
WRITER=$(gcloud logging sinks describe "${SINK_NAME}" \
  --format="value(writerIdentity)" 2>/dev/null || true)
if [ -n "${WRITER}" ]; then
  gcloud logging buckets add-iam-policy-binding "${BUCKET_ID}" \
    --location=global \
    --member="${WRITER}" \
    --role='roles/logging.bucketWriter' >/dev/null 2>&1 \
    && ok "bucketWriter -> ${WRITER}" \
    || skip "IAM binding (may already exist)"
fi

# Wait ~30s for sink propagation
sleep 15

if gcloud logging sinks describe "${SINK_NAME}" >/dev/null 2>&1 \
   && gcloud logging buckets describe "${BUCKET_ID}" --location=global >/dev/null 2>&1; then
  ok "CP3 Sink ready -> Check my progress (Create the log sink)"
else
  fail "CP3 sink/bucket incomplete"
fi

echo
echo "${YELLOW}${BOLD}==== Checkpoint status ====${RESET}"
echo "1. Deploy application:"
kubectl get svc frontend-external --no-headers 2>/dev/null || true
echo "   HTTP=${HTTP_CODE:-?} IP=${EXTERNAL_IP:-?}"
echo "2. Log bucket:"
gcloud logging buckets describe "${BUCKET_ID}" --location=global \
  --format="table(name,analyticsEnabled)" 2>/dev/null || true
bq --project_id="${PROJECT_ID}" ls --dataset_id="${BQ_DATASET}" 2>/dev/null || true
echo "3. Log sink:"
gcloud logging sinks list --format="table(name,destination)" 2>/dev/null \
  | grep -E "NAME|${SINK_NAME}" || true
echo
echo "${GREEN}${BOLD}Click Check my progress: Deploy -> Create Log bucket -> Create log sink.${RESET}"
echo "${CYAN}Log view (Task 4 SQL):${RESET}"
echo "  \`${PROJECT_ID}.global.${BUCKET_ID}._AllLogs\`"
echo
echo "${RED}${BOLD}Congratulations${RESET}" "${WHITE}${BOLD}for${RESET}" "${GREEN}${BOLD}Completing the Lab !!!${RESET}"

#-----------------------------------------------------end----------------------------------------------------------#
