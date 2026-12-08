#!/bin/bash
# GSP087 - Autoscaling Managed Instance Groups with Custom Metrics
# bucket = project-id | copy gs://spls/gsp087/* | custom metric appdemo_queue_depth_01

BLACK=$(tput setaf 0); RED=$(tput setaf 1); GREEN=$(tput setaf 2)
YELLOW=$(tput setaf 3); BLUE=$(tput setaf 4); MAGENTA=$(tput setaf 5)
CYAN=$(tput setaf 6); WHITE=$(tput setaf 7)
BOLD=$(tput bold); RESET=$(tput sgr0)

ok()   { echo "${GREEN}${BOLD}[OK]${RESET} $1"; }
fail() { echo "${RED}${BOLD}[FAIL]${RESET} $1"; }
info() { echo "${CYAN}[..]${RESET} $1"; }
skip() { echo "${YELLOW}[--]${RESET} $1"; }

export PROJECT_ID=$(gcloud config get-value project 2>/dev/null)
export DEVSHELL_PROJECT_ID="${DEVSHELL_PROJECT_ID:-$PROJECT_ID}"
info "PROJECT_ID=${PROJECT_ID}"

export ZONE="${ZONE:-$(gcloud compute project-info describe \
  --format='value(commonInstanceMetadata.items[google-compute-default-zone])' 2>/dev/null)}"
if [ -z "${ZONE}" ] || [ "${ZONE}" = "(unset)" ]; then
  fail "ZONE not set. export ZONE=<lab-zone>"
  exit 1
fi
export REGION="${REGION:-${ZONE%-*}}"
info "ZONE=${ZONE} REGION=${REGION}"
gcloud config set compute/zone "${ZONE}" --quiet >/dev/null 2>&1 || true
gcloud config set compute/region "${REGION}" --quiet >/dev/null 2>&1 || true

BUCKET="${PROJECT_ID}"
TEMPLATE="autoscaling-instance01"
MIG="autoscaling-instance-group-1"

# ---- Task: bucket + assets ----
info "Ensuring bucket gs://${BUCKET}..."
if gcloud storage buckets describe "gs://${BUCKET}" >/dev/null 2>&1; then
  skip "bucket exists"
else
  gcloud storage buckets create "gs://${BUCKET}" --location="${REGION}" --quiet \
    && ok "bucket created" || fail "create bucket"
fi

info "Copying gs://spls/gsp087/* → gs://${BUCKET}/ ..."
if gcloud storage cp -r "gs://spls/gsp087/*" "gs://${BUCKET}/" --quiet; then
  ok "assets copied"
else
  gsutil -m cp -r "gs://spls/gsp087/*" "gs://${BUCKET}/" \
    && ok "assets copied (gsutil)" || fail "copy assets"
fi
gcloud storage ls "gs://${BUCKET}/" 2>/dev/null || gsutil ls "gs://${BUCKET}/" 2>/dev/null || true

# ---- Task: instance template ----
info "Ensuring instance template ${TEMPLATE}..."
if gcloud compute instance-templates describe "${TEMPLATE}" >/dev/null 2>&1; then
  skip "template exists"
else
  gcloud compute instance-templates create "${TEMPLATE}" \
    --metadata="startup-script-url=gs://${BUCKET}/startup.sh,gcs-bucket=gs://${BUCKET}" \
    --quiet \
    && ok "template ${TEMPLATE}" || fail "create template"
fi

# ---- Task: MIG + autoscaling on custom metric ----
info "Ensuring MIG ${MIG} (size=1)..."
if gcloud compute instance-groups managed describe "${MIG}" --zone="${ZONE}" >/dev/null 2>&1; then
  skip "MIG exists"
else
  gcloud compute instance-groups managed create "${MIG}" \
    --project="${PROJECT_ID}" \
    --base-instance-name="${MIG}" \
    --size=1 \
    --template="${TEMPLATE}" \
    --zone="${ZONE}" \
    --list-managed-instances-results=PAGELESS \
    --no-force-update-on-repair \
    --default-action-on-vm-failure=repair \
    --quiet \
    && ok "MIG ${MIG}" || fail "create MIG"
fi

info "Setting autoscaling: custom metric appdemo_queue_depth_01 target=150 gauge, CPU 0.6, 1-3..."
if gcloud compute instance-groups managed set-autoscaling "${MIG}" \
    --project="${PROJECT_ID}" \
    --zone="${ZONE}" \
    --cool-down-period=60 \
    --max-num-replicas=3 \
    --min-num-replicas=1 \
    --mode=on \
    --target-cpu-utilization=0.6 \
    --stackdriver-metric-filter='resource.type = "gce_instance"' \
    --update-stackdriver-metric='custom.googleapis.com/appdemo_queue_depth_01' \
    --stackdriver-metric-utilization-target=150.0 \
    --stackdriver-metric-utilization-target-type=gauge \
    --quiet; then
  ok "autoscaling policy applied"
else
  # beta fallback
  gcloud beta compute instance-groups managed set-autoscaling "${MIG}" \
    --project="${PROJECT_ID}" \
    --zone="${ZONE}" \
    --cool-down-period=60 \
    --max-num-replicas=3 \
    --min-num-replicas=1 \
    --mode=on \
    --target-cpu-utilization=0.6 \
    --stackdriver-metric-filter='resource.type = "gce_instance"' \
    --update-stackdriver-metric='custom.googleapis.com/appdemo_queue_depth_01' \
    --stackdriver-metric-utilization-target=150.0 \
    --stackdriver-metric-utilization-target-type=gauge \
    --quiet \
    && ok "autoscaling policy (beta)" || fail "set-autoscaling"
fi

info "Waiting for MIG size ≥1 RUNNING (30s)..."
for i in $(seq 1 12); do
  N=$(gcloud compute instance-groups managed list-instances "${MIG}" --zone="${ZONE}" \
    --format="value(name)" 2>/dev/null | wc -l | tr -d ' ')
  [ "${N:-0}" -ge 1 ] && break
  sleep 5
done
info "replicas=${N:-0}"

echo
echo "${YELLOW}${BOLD}==== Status ====${RESET}"
gcloud storage ls "gs://${BUCKET}/" 2>/dev/null || true
gcloud compute instance-templates describe "${TEMPLATE}" \
  --format="table(name)" 2>/dev/null || true
gcloud compute instance-groups managed describe "${MIG}" --zone="${ZONE}" \
  --format="table(name,status,targetSize)" 2>/dev/null || true
gcloud compute instance-groups managed describe-autoscaling "${MIG}" --zone="${ZONE}" \
  --format="yaml(name,autoscaler,autoscalingPolicy)" 2>/dev/null || true
echo
echo "${GREEN}${BOLD}Check: bucket assets, template, MIG, autoscaling custom metric target 150.${RESET}"
echo "${RED}${BOLD}Congratulations${RESET}" "${WHITE}${BOLD}for${RESET}" "${GREEN}${BOLD}Completing the Lab !!!${RESET}"

#-----------------------------------------------------end----------------------------------------------------------#
