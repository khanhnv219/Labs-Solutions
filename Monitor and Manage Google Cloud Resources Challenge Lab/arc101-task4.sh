#!/bin/bash
# ARC101 Task 4 only: alerting policy "Active Cloud Run Function Instances"
# Marker: task4-fix2-2026-12-15
# Standalone extract of arc101.sh Task 4 (same logic), for rerunning just
# the alerting-policy task when Tasks 1-3 are already done.
# Resume-safe: existing channel/policy are detected and skipped.
set -u
MARKER="task4-fix2-2026-12-15"
echo "=== ARC101 Task 4 only ($MARKER) ==="

log()  { echo "[arc101-t4] $*"; }
warn() { echo "[arc101-t4][WARN] $*" >&2; }
die()  { echo "[arc101-t4][ERROR] $*" >&2; exit 1; }

poll_until() { # timeout_s interval_s label cmd...
  local timeout="$1" interval="$2" label="$3"; shift 3
  local start=$SECONDS
  while true; do
    if "$@"; then log "$label: OK (elapsed $((SECONDS-start))s)"; return 0; fi
    if [ $((SECONDS-start)) -ge "$timeout" ]; then
      warn "$label: not ready after ${timeout}s"; return 1
    fi
    log "$label: waiting... elapsed $((SECONDS-start))s / ${timeout}s"
    sleep "$interval"
  done
}

create_or_exists() { # label cmd... ; ALREADY_EXISTS = resume success
  local label="$1"; shift
  local out rc
  out="$("$@" 2>&1)"; rc=$?
  if [ "$rc" -eq 0 ]; then return 0; fi
  echo "$out" >&2
  if printf '%s' "$out" | grep -qiE 'ALREADY_EXISTS|already exists'; then
    log "$label: ALREADY_EXISTS -- treating as resume success."; return 0
  fi
  return 1
}

# ---------- Project auto-detect ----------
PROJECT_ID="$(gcloud config get-value project 2>/dev/null | tr -d '[:space:]')"
if [ -z "$PROJECT_ID" ] || [ "$PROJECT_ID" = "(unset)" ]; then
  PROJECT_ID="${DEVSHELL_PROJECT_ID:-${GOOGLE_CLOUD_PROJECT:-}}"
fi
if [ -z "$PROJECT_ID" ]; then
  read -p "Project ID auto-detection failed. Copy your Project ID from the lab panel: " PROJECT_ID
fi
[ -n "$PROJECT_ID" ] || die "no Project ID."
echo "Project ID: $PROJECT_ID"
gcloud config set project "$PROJECT_ID" >/dev/null 2>&1 || true

# ---------- Panel values ----------
read -p "Copy PERSONAL_EMAIL from your lab Task 4 text: " PERSONAL_EMAIL
[ -n "$PERSONAL_EMAIL" ] || die "PERSONAL_EMAIL is empty; copy it from the lab text and rerun."
read -p "Copy BUCKET_NAME from your lab panel (used to re-upload travel.jpg so the metric gets a fresh execution; press Enter to skip): " BUCKET_NAME

# ---------- Monitoring API (check-first) ----------
if gcloud services list --enabled --project="$PROJECT_ID" --format='value(config.name)' 2>/dev/null | grep -qx "monitoring.googleapis.com"; then
  log "Already enabled: monitoring.googleapis.com"
else
  gcloud services enable monitoring.googleapis.com --project="$PROJECT_ID" 2>&1 | tail -2 || warn "monitoring API enable failed; continuing (it is usually pre-enabled)."
fi

# ---------- Route detection: alpha monitoring CLI vs REST ----------
if gcloud alpha monitoring policies list --help >/dev/null 2>&1; then
  MONITORING_ROUTE="cli"
else
  MONITORING_ROUTE="rest"
fi
log "Monitoring route: $MONITORING_ROUTE"

# Optional fresh execution so active_instances metric has data
if [ -n "$BUCKET_NAME" ]; then
  if [ ! -f travel.jpg ]; then
    curl -fsSL -o travel.jpg "https://storage.googleapis.com/cloud-training/arc101/travel.jpg" \
      || wget -q -O travel.jpg "https://storage.googleapis.com/cloud-training/arc101/travel.jpg" \
      || warn "could not download travel.jpg; skipping re-upload."
  fi
  if [ -f travel.jpg ]; then
    gcloud storage cp travel.jpg "gs://$BUCKET_NAME/travel.jpg" --project="$PROJECT_ID" >/dev/null 2>&1 \
      && log "Re-uploaded travel.jpg to gs://$BUCKET_NAME/ (fresh function execution for the metric)." \
      || warn "re-upload failed; continuing with policy creation."
  fi
fi

# ---------- Task 4: alerting policy ----------
log "Task 4: alerting policy 'Active Cloud Run Function Instances' (metric > 0, notify $PERSONAL_EMAIL)"
POLICY_NAME="Active Cloud Run Function Instances"
METRIC_FILTER='resource.type = \"cloud_function\" AND metric.type = \"cloudfunctions.googleapis.com/function/active_instances\"'

rest_token() { gcloud auth print-access-token 2>/dev/null; }

channel_name_existing() {
  if [ "$MONITORING_ROUTE" = "cli" ]; then
    gcloud alpha monitoring channels list --project="$PROJECT_ID" --format=json 2>/dev/null \
      | grep -B5 -A5 "$PERSONAL_EMAIL" | grep -o '"name": "[^"]*"' | head -n 1 | cut -d'"' -f4
  else
    curl -s -H "Authorization: Bearer $(rest_token)" \
      "https://monitoring.googleapis.com/v3/projects/$PROJECT_ID/notificationChannels" 2>/dev/null \
      | grep -B5 -A5 "$PERSONAL_EMAIL" | grep -o '"name": "[^"]*"' | head -n 1 | cut -d'"' -f4
  fi
}
CHANNEL_NAME="$(channel_name_existing || true)"
if [ -n "$CHANNEL_NAME" ]; then
  log "Resume: email notification channel already exists: $CHANNEL_NAME"
else
  if [ "$MONITORING_ROUTE" = "cli" ]; then
    chan_out="$(gcloud alpha monitoring channels create --project="$PROJECT_ID" \
      --display-name="ARC101 personal email" --type=email \
      --channel-labels="email_address=$PERSONAL_EMAIL" --format='value(name)' 2>&1)"; chan_rc=$?
    if [ "$chan_rc" -eq 0 ]; then
      CHANNEL_NAME="$(printf '%s' "$chan_out" | tail -n 1)"
    else
      echo "$chan_out" >&2
      if printf '%s' "$chan_out" | grep -qiE 'ALREADY_EXISTS|already exists'; then
        log "Notification channel: ALREADY_EXISTS -- treating as resume success, re-reading its name."
        CHANNEL_NAME="$(channel_name_existing || true)"
      elif printf '%s' "$chan_out" | grep -qiE 'unrecognized arguments|no such option|unknown flag'; then
        warn "Monitoring CLI flag rejected (see stderr above). Switching to the Monitoring REST route immediately..."
        MONITORING_ROUTE="rest"
        CHANNEL_NAME="$(curl -s -X POST -H "Authorization: Bearer $(rest_token)" -H 'Content-Type: application/json' \
          -d "{\"type\":\"email\",\"displayName\":\"ARC101 personal email\",\"labels\":{\"email_address\":\"$PERSONAL_EMAIL\"}}" \
          "https://monitoring.googleapis.com/v3/projects/$PROJECT_ID/notificationChannels" 2>/dev/null \
          | grep -o '"name": "[^"]*"' | head -n 1 | cut -d'"' -f4)"
      fi
    fi
  else
    CHANNEL_NAME="$(curl -s -X POST -H "Authorization: Bearer $(rest_token)" -H 'Content-Type: application/json' \
      -d "{\"type\":\"email\",\"displayName\":\"ARC101 personal email\",\"labels\":{\"email_address\":\"$PERSONAL_EMAIL\"}}" \
      "https://monitoring.googleapis.com/v3/projects/$PROJECT_ID/notificationChannels" 2>/dev/null \
      | grep -o '"name": "[^"]*"' | head -n 1 | cut -d'"' -f4)"
  fi
  if [ -n "$CHANNEL_NAME" ]; then
    log "Notification channel created: $CHANNEL_NAME"
  else
    warn "notification channel creation failed; policy will be created without a channel (add the email channel in Console > Monitoring > Alerting > Edit notification channels if the checker requires it)"
  fi
fi

policy_exists() {
  if [ "$MONITORING_ROUTE" = "cli" ]; then
    local names
    names="$(gcloud alpha monitoring policies list --project="$PROJECT_ID" --format='value(displayName)' 2>/dev/null || true)"
    if printf '%s\n' "$names" | grep -qxF "$POLICY_NAME"; then return 0; fi
    log "Existing alert policies (displayName): ${names:-<none listed>}"
    return 1
  else
    local body
    body="$(curl -s -H "Authorization: Bearer $(rest_token)" \
      "https://monitoring.googleapis.com/v3/projects/$PROJECT_ID/alertPolicies" 2>/dev/null || true)"
    if printf '%s' "$body" | grep -qE "\"displayName\": ?\"$POLICY_NAME\""; then return 0; fi
    log "Existing alert policies (displayName values): $(printf '%s' "$body" | grep -oE '"displayName": ?"[^"]*"' | head -n 10)"
    return 1
  fi
}

if policy_exists; then
  log "Resume: alerting policy already exists, skipping creation"
else
  if [ -n "$CHANNEL_NAME" ]; then
    CHANNELS_JSON="\"$CHANNEL_NAME\""
  else
    CHANNELS_JSON=""
  fi
  cat > alert-policy.json <<EOF_POL
{
  "displayName": "$POLICY_NAME",
  "combiner": "OR",
  "enabled": true,
  "conditions": [
    {
      "displayName": "Cloud Function - Active instances",
      "conditionThreshold": {
        "filter": "$METRIC_FILTER",
        "aggregations": [
          { "alignmentPeriod": "60s", "perSeriesAligner": "ALIGN_MEAN", "crossSeriesReducer": "REDUCE_NONE" }
        ],
        "comparison": "COMPARISON_GT",
        "thresholdValue": 0,
        "duration": "0s",
        "trigger": { "count": 1 }
      }
    }
  ],
  "notificationChannels": [$CHANNELS_JSON],
  "alertStrategy": { "autoClose": "604800s" }
}
EOF_POL
  if [ "$MONITORING_ROUTE" = "cli" ]; then
    if create_or_exists "Alert policy $POLICY_NAME" gcloud alpha monitoring policies create --project="$PROJECT_ID" \
      --policy-from-file=alert-policy.json; then
      :
    elif policy_exists; then
      log "Alert policy present after CLI attempt -- continuing."
    else
      warn "CLI policy create failed (see stderr above). Trying the Monitoring REST route..."
      curl -s -X POST -H "Authorization: Bearer $(rest_token)" -H 'Content-Type: application/json' \
        -d @alert-policy.json \
        "https://monitoring.googleapis.com/v3/projects/$PROJECT_ID/alertPolicies" \
        | head -c 500; echo
      policy_exists || die "alert policy creation failed (CLI and REST routes)"
    fi
  else
    curl -s -X POST -H "Authorization: Bearer $(rest_token)" -H 'Content-Type: application/json' \
      -d @alert-policy.json \
      "https://monitoring.googleapis.com/v3/projects/$PROJECT_ID/alertPolicies" \
      | head -c 500; echo
    policy_exists || die "alert policy creation failed (REST route)"
  fi
fi
log "Alert policy read back:"
if [ "$MONITORING_ROUTE" = "cli" ]; then
  gcloud alpha monitoring policies list --project="$PROJECT_ID" \
    --format='table(displayName,enabled,conditions[0].conditionThreshold.filter,conditions[0].conditionThreshold.thresholdValue)' 2>/dev/null | head -n 10
else
  curl -s -H "Authorization: Bearer $(rest_token)" \
    "https://monitoring.googleapis.com/v3/projects/$PROJECT_ID/alertPolicies" 2>/dev/null \
    | grep -E 'displayName|thresholdValue|metric.type' | head -n 10
fi

metric_has_data() {
  local end start
  end="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  start="$(date -u -d '-30 minutes' +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u +%Y-%m-%dT%H:%M:%SZ)"
  curl -s -G -H "Authorization: Bearer $(rest_token)" \
    --data-urlencode "filter=metric.type=\"cloudfunctions.googleapis.com/function/active_instances\"" \
    --data-urlencode "interval.startTime=$start" \
    --data-urlencode "interval.endTime=$end" \
    "https://monitoring.googleapis.com/v3/projects/$PROJECT_ID/timeSeries" 2>/dev/null \
    | grep -q '"timeSeries"'
}
log "Polling for active-instances metric data (propagation can take a few minutes)..."
if poll_until 300 15 "Active-instances metric data visible" metric_has_data; then
  log "Metric data is flowing; Task 4 check should pass now."
else
  warn "metric data not visible yet. The policy is created; Cloud Monitoring metric ingestion can lag several minutes after the first execution. Wait a few minutes, then click Check my progress for Task 4. If it still fails after ~10 minutes, re-upload travel.jpg to generate a fresh execution and check again."
fi

echo
echo "=== ARC101 Task 4 done (marker $MARKER) ==="
echo "Now click Check my progress for Task 4 in the lab panel."
