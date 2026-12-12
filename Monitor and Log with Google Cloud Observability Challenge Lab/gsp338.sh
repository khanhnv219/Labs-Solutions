#!/bin/bash
# GSP338 - Monitor and Log with Google Cloud Observability: Challenge Lab
# Version marker: fix2-2026-12-12
# Runs straight through Tasks 1-5 (no pause after each task). The only
# prompts are at the start, for values that are only visible after
# Start Lab (log-based metric name, alert threshold). Press Enter to
# accept auto-detected defaults where offered.

echo "=== GSP338 Monitor and Log with Google Cloud Observability: Challenge Lab ==="
echo "Version: fix2-2026-12-12"

set -Ee -o pipefail
trap 'echo "ERROR at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

step() { echo ""; echo ">>> $*"; }
warn() { echo "WARNING: $*" >&2; }
die()  { echo "ERROR: $*" >&2; exit 1; }

prompt_default() {
  # prompt_default VARNAME "Label" "default"
  local varname="$1" label="$2" def="$3" val=""
  read -r -p "$label [$def]: " val || true
  val="${val:-$def}"
  printf -v "$varname" '%s' "$val"
}

# ---------------------------------------------------------------- inputs
step "Inputs (read Task 3 and Task 5 in your lab tab first)"

DETECTED_PROJECT="${DEVSHELL_PROJECT_ID:-${GOOGLE_CLOUD_PROJECT:-}}"
if [[ -z "$DETECTED_PROJECT" ]]; then
  DETECTED_PROJECT="$(gcloud config get-value project 2>/dev/null || true)"
fi
[[ "$DETECTED_PROJECT" == "(unset)" ]] && DETECTED_PROJECT=""
prompt_default PROJECT_ID "Project ID" "$DETECTED_PROJECT"
[[ -n "$PROJECT_ID" ]] || die "Project ID is empty. Start the lab, open Cloud Shell in the lab project, and re-run."
gcloud config set project "$PROJECT_ID" --quiet >/dev/null 2>&1 || warn "Could not set gcloud project config; continuing with --project flags where needed."
export PROJECT_ID

# Metric name and threshold are randomised per lab session (public copies
# show e.g. large_video_upload_rate / huge_video_upload_rate and different
# thresholds), so there is no safe default: copy them from YOUR lab text.
METRIC_NAME=""
while [[ -z "$METRIC_NAME" ]]; do
  read -r -p "Log-based metric name from Task 3 / Tip 5 (copy exactly, e.g. large_video_upload_rate): " METRIC_NAME || true
  if [[ ! "$METRIC_NAME" =~ ^[A-Za-z][A-Za-z0-9_.-]*$ ]]; then
    warn "Metric name must start with a letter and contain only letters, digits, _ . - . Try again."
    METRIC_NAME=""
  fi
done

THRESHOLD=""
while [[ -z "$THRESHOLD" ]]; do
  read -r -p "Alert threshold from Task 5 (uploads per second, e.g. 5): " THRESHOLD || true
  if [[ ! "$THRESHOLD" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
    warn "Threshold must be a number (e.g. 5 or 0.5). Try again."
    THRESHOLD=""
  fi
done

prompt_default INSTANCE_NAME "Compute instance name" "video-queue-monitor"
prompt_default ALERT_NAME "Alert policy name" "High resolution video upload rate alert"

DETECTED_EMAIL="$(gcloud config get-value account 2>/dev/null || true)"
[[ "$DETECTED_EMAIL" == "(unset)" ]] && DETECTED_EMAIL=""
prompt_default NOTIFY_EMAIL "Notification email for the alert (type 'none' to skip)" "$DETECTED_EMAIL"

QUEUE_METRIC_TYPE="custom.googleapis.com/opencensus/my.videoservice.org/measure/input_queue_size"
LOG_METRIC_TYPE="logging.googleapis.com/user/$METRIC_NAME"
LOG_FILTER='textPayload=~"file_format\: ([4,8]K).*"'
WORKDIR="$(mktemp -d)"
echo "Project:        $PROJECT_ID"
echo "Instance:       $INSTANCE_NAME"
echo "Log metric:     $LOG_METRIC_TYPE"
echo "Threshold:      > $THRESHOLD /sec"
echo "Work dir:       $WORKDIR"

# ---------------------------------------------------------------- helpers
ENABLED_APIS=""
refresh_enabled_apis() {
  ENABLED_APIS="$(gcloud services list --enabled --project="$PROJECT_ID" --format='value(config.name)' 2>/dev/null || true)"
}
enable_api() {
  local api="$1"
  if grep -qx "$api" <<<"$ENABLED_APIS"; then
    echo "API already enabled: $api"
    return 0
  fi
  echo "Enabling API: $api"
  if ! gcloud services enable "$api" --project="$PROJECT_ID" --quiet 2>"$WORKDIR/api-err.txt"; then
    warn "Could not enable $api (student accounts often lack serviceusage.services.enable). Continuing anyway:"
    sed 's/^/    /' "$WORKDIR/api-err.txt" >&2 || true
    return 0
  fi
  refresh_enabled_apis
  grep -qx "$api" <<<"$ENABLED_APIS" || warn "$api still not shown as enabled; continuing (lab setup usually pre-enables it)."
}

wait_instance_status() {
  # wait_instance_status ZONE WANTED TIMEOUT_SECONDS
  local zone="$1" wanted="$2" timeout="$3" elapsed=0 status=""
  while (( elapsed < timeout )); do
    status="$(gcloud compute instances describe "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$zone" --format='value(status)' 2>/dev/null || true)"
    echo "  instance status: ${status:-unknown} (elapsed ${elapsed}s, waiting for $wanted)"
    [[ "$status" == "$wanted" ]] && return 0
    sleep 15
    elapsed=$((elapsed + 15))
  done
  warn "Instance did not reach $wanted within ${timeout}s (last status: ${status:-unknown}). Continuing."
  return 0
}

access_token() { gcloud auth print-access-token 2>/dev/null; }

# ---------------------------------------------------------------- Task 1
step "Task 1. Configure Cloud Monitoring"
refresh_enabled_apis
enable_api monitoring.googleapis.com
enable_api logging.googleapis.com
enable_api compute.googleapis.com

TOKEN="$(access_token || true)"
if [[ -n "$TOKEN" ]]; then
  curl -s -H "Authorization: Bearer $TOKEN" \
    "https://monitoring.googleapis.com/v1/projects/$PROJECT_ID/dashboards" \
    -o "$WORKDIR/dashboards.json" || true
  python3 - "$WORKDIR/dashboards.json" <<'PYEOF' || warn "Could not list dashboards yet (Monitoring may still be initialising)."
import json, sys
try:
    data = json.load(open(sys.argv[1]))
except Exception as e:
    print(f"dashboard list unreadable: {e}"); sys.exit(1)
names = [d.get("displayName", "?") for d in data.get("dashboards", [])]
print("Dashboards visible:", names if names else "(none yet)")
if any("media" in n.lower() for n in names):
    print("Media_Dashboard found.")
else:
    print("Media_Dashboard not visible yet; Task 4 step will create/find it.")
PYEOF
fi
echo "Monitoring console: https://console.cloud.google.com/monitoring?project=$PROJECT_ID"
echo "If Task 1 check still fails at the end, open that Monitoring page once in the Console, then re-check."

# ---------------------------------------------------------------- Task 2
step "Task 2. Configure $INSTANCE_NAME to generate custom metrics ($QUEUE_METRIC_TYPE)"

gcloud compute instances list --project="$PROJECT_ID" --format=json > "$WORKDIR/instances.json" \
  || die "Could not list Compute instances. Is the lab started and Compute API available?"

# Validate the instance name against the real list (guide names can differ).
python3 - "$WORKDIR/instances.json" "$INSTANCE_NAME" "$WORKDIR/instance.env" <<'PYEOF' || die "Instance lookup failed."
import json, sys
instances = json.load(open(sys.argv[1]))
wanted = sys.argv[2]
names = [i.get("name", "") for i in instances]
match = next((i for i in instances if i.get("name") == wanted), None)
if match is None:
    match = next((i for i in instances if "video" in i.get("name", "") and "queue" in i.get("name", "")), None)
if match is None:
    print("Instances found:", names)
    sys.exit(f"No instance named {wanted!r} (and no video-queue* instance). Re-run and enter the real instance name.")
zone = match.get("zone", "").rstrip("/").split("/")[-1]
sa = (match.get("serviceAccounts") or [{}])[0]
with open(sys.argv[3], "w") as f:
    f.write(f"FOUND_NAME={match.get('name','')}\n")
    f.write(f"FOUND_ZONE={zone}\n")
    f.write(f"FOUND_ID={match.get('id','')}\n")
    f.write(f"FOUND_STATUS={match.get('status','')}\n")
    f.write(f"SA_EMAIL={sa.get('email','')}\n")
    f.write(f"SA_SCOPES={','.join(sa.get('scopes', []))}\n")
print(f"Found instance {match.get('name')} zone={zone} id={match.get('id')} status={match.get('status')}")
PYEOF
# shellcheck disable=SC1090
source "$WORKDIR/instance.env"
INSTANCE_NAME="$FOUND_NAME"
INSTANCE_ID="$FOUND_ID"
prompt_default ZONE "Zone for $INSTANCE_NAME" "$FOUND_ZONE"
gcloud compute instances describe "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" --format=json > "$WORKDIR/instance.json" \
  || die "Instance $INSTANCE_NAME not found in zone $ZONE. Re-run with the zone from: gcloud compute instances list"
INSTANCE_ID="$(python3 -c "import json;print(json.load(open('$WORKDIR/instance.json')).get('id',''))")"
[[ -n "$INSTANCE_ID" ]] || die "Could not read numeric instance ID for $INSTANCE_NAME."
REGION="${ZONE%-*}"
echo "Instance ID: $INSTANCE_ID  Zone: $ZONE  Region: $REGION  Service account: ${SA_EMAIL:-none}"

# Extract the existing startup script (key is startup-script, lab Tip 1
# calls it startup_script - accept either and write back to both).
python3 - "$WORKDIR/instance.json" "$WORKDIR/original-startup.sh" "$WORKDIR/startup-key.txt" <<'PYEOF'
import json, sys
inst = json.load(open(sys.argv[1]))
items = {i.get("key"): i.get("value", "") for i in inst.get("metadata", {}).get("items", [])}
key = next((k for k in ("startup-script", "startup_script", "startupScript") if k in items), "")
open(sys.argv[2], "w").write(items.get(key, "") if key else "")
open(sys.argv[3], "w").write(key)
print("Metadata keys:", sorted(items.keys()))
print("Startup script key:", key or "(none found)")
PYEOF
STARTUP_KEY="$(cat "$WORKDIR/startup-key.txt")"
echo "Original startup script: $(wc -l < "$WORKDIR/original-startup.sh") lines"
grep -nE 'MY_PROJECT_ID|MY_GCE_INSTANCE|PROJECT_ID=|INSTANCE_ID=|ZONE=' "$WORKDIR/original-startup.sh" || echo "(no env-var lines found in original script)"

# Patch: fill project/instance/zone env vars, ensure Ops Agent, keep the
# rest of the lab's script (Go install + app) untouched.
python3 - "$WORKDIR/original-startup.sh" "$WORKDIR/patched-startup.sh" "$PROJECT_ID" "$INSTANCE_ID" "$ZONE" <<'PYEOF'
import re, sys
src_path, out_path = sys.argv[1], sys.argv[2]
project, instance_id, zone = sys.argv[3], sys.argv[4], sys.argv[5]
src = open(src_path).read()
if not src.strip():
    open(out_path, "w").write("")  # signal: use fallback script
    sys.exit(0)

# 1) Literal placeholders only -- never rewrite other lines.
src = src.replace("[REPLACE-WITH-PROJECT_ID]", project)
src = src.replace("[REPLACE-WITH-INSTANCE-ID]", instance_id)
src = src.replace("[REPLACE-WITH-ZONE]", zone)

# 2) MY_* single-line assignments: rewrite the value only when the line is a
#    simple assignment (no command substitution, no line continuation).
#    Generic PROJECT_ID=/ZONE= lines are left untouched: the lab script
#    computes them itself, and ZONE= is a multi-line $(...) whose first
#    line must never be replaced on its own (that orphaned its --format
#    continuation line and broke bash -n in fix1).
my_values = {
    "MY_PROJECT_ID": project,
    "MY_GCE_INSTANCE_ID": instance_id,
    "MY_GCE_INSTANCE_ZONE": zone,
}
lines = src.split("\n")
for i, line in enumerate(lines):
    m = re.match(r'^(\s*export\s+)(MY_PROJECT_ID|MY_GCE_INSTANCE_ID|MY_GCE_INSTANCE_ZONE)=(.*)$', line)
    if not m:
        continue
    rest = m.group(3)
    if "$(" in rest or rest.rstrip().endswith("\\"):
        continue  # not a simple assignment; leave byte-identical
    lines[i] = f'{m.group(1)}{m.group(2)}="{my_values[m.group(2)]}"'
src = "\n".join(lines)

# 3) Ops Agent block, inserted once, right before the 'go run' line.
block = f'''
# --- GSP338 fix2-2026-12-12: env vars + Ops Agent for custom metrics ---
export MY_PROJECT_ID="{project}"
export MY_GCE_INSTANCE_ID="{instance_id}"
export MY_GCE_INSTANCE_ZONE="{zone}"
export GOOGLE_CLOUD_PROJECT="{project}"
if ! systemctl is-active --quiet google-cloud-ops-agent 2>/dev/null; then
  curl -sSO https://dl.google.com/cloudagents/add-google-cloud-ops-agent-repo.sh || true
  bash add-google-cloud-ops-agent-repo.sh --also-install || true
fi
systemctl start google-cloud-ops-agent 2>/dev/null || service google-cloud-ops-agent start 2>/dev/null || true
# --- end GSP338 fix ---
'''
if "GSP338 fix2-2026-12-12" not in src:
    m = re.search(r'(?m)^.*\bgo\s+run\b.*$', src)
    if m:
        src = src[:m.start()] + block + src[m.start():]
        print(f"Ops Agent block inserted before line: {m.group(0).strip()}")
    else:
        src = src.rstrip() + "\n" + block + '''
# Fallback run (original script had no 'go run' line)
mkdir -p /work/go/video /work/go/cache
export GOPATH=/work/go GOCACHE=/work/go/cache
export PATH=$PATH:/usr/local/go/bin
if [ ! -f /work/go/video/main.go ]; then
  gsutil cp gs://spls/gsp338/video_queue/main.go /work/go/video/main.go || true
fi
if [ -f /work/go/video/main.go ]; then
  cd /work/go/video && go mod init videoqueue 2>/dev/null || true
  go mod tidy || true
  go run main.go
fi
'''
        print("No 'go run' anchor found; Ops Agent block + fallback run appended.")
else:
    print("Ops Agent block already present (rerun); skipping insertion.")

if not src.startswith("#!"):
    src = "#!/bin/bash\n" + src
if "[REPLACE-WITH-" in src:
    print("ERROR: unreplaced placeholder remains in patched script.", file=sys.stderr)
    sys.exit(1)
open(out_path, "w").write(src)
print("Patched startup script written.")
PYEOF

echo "--- Diff original vs patched startup script (intended changes only) ---"
diff -u "$WORKDIR/original-startup.sh" "$WORKDIR/patched-startup.sh" | head -80 || true
echo "--- end diff ---"

if [[ ! -s "$WORKDIR/patched-startup.sh" ]]; then
  warn "No usable original startup script; building a full replacement."
  cat > "$WORKDIR/patched-startup.sh" <<'EOF_START'
#!/bin/bash
export MY_PROJECT_ID="__PROJECT_ID__"
export MY_GCE_INSTANCE_ID="__INSTANCE_ID__"
export MY_GCE_INSTANCE_ZONE="__ZONE__"
export PROJECT_ID="__PROJECT_ID__"
export GOOGLE_CLOUD_PROJECT="__PROJECT_ID__"
export INSTANCE_ID="__INSTANCE_ID__"
export ZONE="__ZONE__"
apt-get update -y || true
apt-get install -y wget git curl || true
if ! command -v go >/dev/null 2>&1; then
  wget -q https://go.dev/dl/go1.22.8.linux-amd64.tar.gz -O /tmp/go.tgz
  tar -C /usr/local -xzf /tmp/go.tgz
fi
export PATH=$PATH:/usr/local/go/bin
if ! systemctl is-active --quiet google-cloud-ops-agent 2>/dev/null; then
  curl -sSO https://dl.google.com/cloudagents/add-google-cloud-ops-agent-repo.sh || true
  bash add-google-cloud-ops-agent-repo.sh --also-install || true
fi
systemctl start google-cloud-ops-agent 2>/dev/null || service google-cloud-ops-agent start 2>/dev/null || true
mkdir -p /work/go/video /work/go/cache
export GOPATH=/work/go GOCACHE=/work/go/cache
gsutil cp gs://spls/gsp338/video_queue/main.go /work/go/video/main.go
cd /work/go/video
go mod init videoqueue 2>/dev/null || true
go mod tidy
go run main.go
EOF_START
  python3 - "$WORKDIR/patched-startup.sh" "$PROJECT_ID" "$INSTANCE_ID" "$ZONE" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p).read().replace("__PROJECT_ID__", sys.argv[2]).replace("__INSTANCE_ID__", sys.argv[3]).replace("__ZONE__", sys.argv[4])
open(p, "w").write(s)
PYEOF
fi
if ! bash -n "$WORKDIR/patched-startup.sh"; then
  echo "First 10 lines of patched startup script:"
  head -10 "$WORKDIR/patched-startup.sh" | cat -n
  die "Patched startup script has a bash syntax error; not applying it."
fi
grep -nE 'MY_PROJECT_ID=|MY_GCE_INSTANCE_ID=|MY_GCE_INSTANCE_ZONE=' "$WORKDIR/patched-startup.sh" | head -5 || true

STATUS="$(gcloud compute instances describe "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" --format='value(status)' 2>/dev/null || true)"
if [[ "$STATUS" == "RUNNING" ]]; then
  echo "Stopping $INSTANCE_NAME to update metadata/scopes..."
  gcloud compute instances stop "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" --quiet
  wait_instance_status "$ZONE" "TERMINATED" 300
fi

# The VM's service account needs monitoring write access for OpenCensus.
if [[ -n "${SA_EMAIL:-}" ]]; then
  if [[ "$SA_SCOPES" != *"cloud-platform"* && "$SA_SCOPES" != *"monitoring.write"* ]]; then
    echo "Adding monitoring/logging scopes to service account $SA_EMAIL"
    NEW_SCOPES="${SA_SCOPES:+$SA_SCOPES,}https://www.googleapis.com/auth/monitoring.write,https://www.googleapis.com/auth/logging.write"
    gcloud compute instances set-service-account "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
      --service-account="$SA_EMAIL" --scopes="$NEW_SCOPES" --quiet \
      || warn "set-service-account failed; continuing (IAM binding below may still be enough)."
  else
    echo "Service account scopes already allow monitoring writes."
  fi
  for ROLE in roles/monitoring.metricWriter roles/logging.logWriter; do
    gcloud projects add-iam-policy-binding "$PROJECT_ID" \
      --member="serviceAccount:$SA_EMAIL" --role="$ROLE" --condition=None --quiet >/dev/null 2>&1 \
      && echo "IAM: $ROLE granted to $SA_EMAIL" \
      || warn "Could not grant $ROLE to $SA_EMAIL (may already be granted or permission denied); continuing."
  done
fi

if [[ -n "$STARTUP_KEY" && "$STARTUP_KEY" != "startup-script" ]]; then
  gcloud compute instances add-metadata "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
    --metadata-from-file="startup-script=$WORKDIR/patched-startup.sh,$STARTUP_KEY=$WORKDIR/patched-startup.sh" --quiet
else
  gcloud compute instances add-metadata "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" \
    --metadata-from-file="startup-script=$WORKDIR/patched-startup.sh" --quiet
fi
echo "Startup script metadata updated."

echo "Starting $INSTANCE_NAME..."
gcloud compute instances start "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" --quiet
wait_instance_status "$ZONE" "RUNNING" 300

echo "Waiting for custom metric $QUEUE_METRIC_TYPE (Go app + Ops Agent install can take a few minutes)..."
METRIC_FOUND=0
ELAPSED=0
while (( ELAPSED < 480 )); do
  TOKEN="$(access_token || true)"
  if [[ -n "$TOKEN" ]]; then
    curl -s -H "Authorization: Bearer $TOKEN" \
      "https://monitoring.googleapis.com/v3/projects/$PROJECT_ID/metricDescriptors?filter=metric.type%3D%22custom.googleapis.com%2Fopencensus%2Fmy.videoservice.org%2Fmeasure%2Finput_queue_size%22" \
      -o "$WORKDIR/descriptor.json" || true
    if grep -q "input_queue_size" "$WORKDIR/descriptor.json" 2>/dev/null; then
      METRIC_FOUND=1
      echo "Custom metric descriptor found after ${ELAPSED}s."
      break
    fi
  fi
  echo "  metric not visible yet (elapsed ${ELAPSED}s)..."
  sleep 30
  ELAPSED=$((ELAPSED + 30))
done
if [[ "$METRIC_FOUND" != "1" ]]; then
  warn "input_queue_size not visible after 8 minutes. Continuing with Tasks 3-5; check serial output below and re-check Task 2 later (metric data can lag)."
  gcloud compute instances get-serial-port-output "$INSTANCE_NAME" --project="$PROJECT_ID" --zone="$ZONE" 2>/dev/null | tail -n 50 || true
fi

# ---------------------------------------------------------------- Task 3
step "Task 3. Create log-based metric $METRIC_NAME"

echo "Sample high-resolution upload logs (may be empty if the function/logs lag):"
gcloud logging read 'textPayload=~"file_format: ([48]K)"' --project="$PROJECT_ID" \
  --limit=3 --format='value(textPayload)' 2>/dev/null | head -n 3 \
  || warn "No matching logs readable yet; creating the metric anyway (it matches future logs)."

if gcloud logging metrics describe "$METRIC_NAME" --project="$PROJECT_ID" > "$WORKDIR/metric-describe.txt" 2>/dev/null; then
  echo "Log-based metric $METRIC_NAME already exists:"
  cat "$WORKDIR/metric-describe.txt"
  if grep -q "file_format" "$WORKDIR/metric-describe.txt"; then
    echo "Existing filter mentions file_format; keeping it."
  else
    echo "Existing filter does not mention file_format; updating it to the lab filter."
    gcloud logging metrics update "$METRIC_NAME" --project="$PROJECT_ID" --log-filter="$LOG_FILTER" \
      || warn "Metric update failed; delete it in Console > Logging > Log-based metrics and re-run if Task 3 fails."
  fi
else
  gcloud logging metrics create "$METRIC_NAME" --project="$PROJECT_ID" \
    --description="Rate of high resolution (4K/8K) video uploads" \
    --log-filter="$LOG_FILTER"
  echo "Created log-based metric $METRIC_NAME"
fi
gcloud logging metrics describe "$METRIC_NAME" --project="$PROJECT_ID" || warn "Could not describe $METRIC_NAME after creation."

# ---------------------------------------------------------------- Task 4
step "Task 4. Add both custom metrics to Media_Dashboard"

TOKEN="$(access_token || true)"
[[ -n "$TOKEN" ]] || die "Could not get an access token for the Monitoring API. Run: gcloud auth login"
export TOKEN PROJECT_ID QUEUE_METRIC_TYPE LOG_METRIC_TYPE METRIC_NAME WORKDIR
DASH_RC=0
python3 - <<'PYEOF' || DASH_RC=$?
import json, os, sys, urllib.request, urllib.error, urllib.parse

project = os.environ["PROJECT_ID"]
token = os.environ["TOKEN"]
queue_type = os.environ["QUEUE_METRIC_TYPE"]
log_type = os.environ["LOG_METRIC_TYPE"]
metric_name = os.environ["METRIC_NAME"]
workdir = os.environ["WORKDIR"]

def call(method, url, body=None):
    req = urllib.request.Request(url, method=method)
    req.add_header("Authorization", f"Bearer {token}")
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, data=data) as r:
            return json.loads(r.read().decode() or "{}")
    except urllib.error.HTTPError as e:
        print(f"{method} {url} -> HTTP {e.code}: {e.read().decode()[:500]}", file=sys.stderr)
        raise

def chart(title, filt, aligner):
    return {
        "title": title,
        "xyChart": {
            "dataSets": [{
                "timeSeriesQuery": {"timeSeriesFilter": {
                    "filter": filt,
                    "aggregation": {"alignmentPeriod": "60s", "perSeriesAligner": aligner,
                                    "crossSeriesReducer": "REDUCE_NONE"},
                }},
                "plotType": "LINE",
                "targetAxis": "Y1",
            }],
            "timeshiftDuration": "0s",
            "yAxis": {"label": "y1Axis", "scale": "LINEAR"},
        },
    }

queue_chart = chart("Video input queue length",
                    f'resource.type="gce_instance" metric.type="{queue_type}"', "ALIGN_MEAN")
log_chart = chart(f"High resolution video upload rate ({metric_name})",
                  f'metric.type="{log_type}"', "ALIGN_RATE")

# List dashboards (follow pagination).
dashboards, page = [], ""
while True:
    url = f"https://monitoring.googleapis.com/v1/projects/{project}/dashboards"
    if page:
        url += "?pageToken=" + urllib.parse.quote(page)
    resp = call("GET", url)
    dashboards += resp.get("dashboards", [])
    page = resp.get("nextPageToken", "")
    if not page:
        break

def norm(s):
    return s.lower().replace("_", " ").replace("-", " ").strip()

target = next((d for d in dashboards if norm(d.get("displayName", "")) == "media dashboard"), None)
if target is None:
    target = next((d for d in dashboards if "media" in norm(d.get("displayName", ""))), None)

def extract_widgets(dash):
    widgets = []
    def walk(node):
        if isinstance(node, dict):
            if "xyChart" in node or "scorecard" in node or "text" in node:
                widgets.append(node)
                return
            for v in node.values():
                walk(v)
        elif isinstance(node, list):
            for v in node:
                walk(v)
    for key in ("mosaicLayout", "gridLayout", "rowLayout", "columnLayout"):
        if key in dash:
            walk(dash[key])
    return widgets

if target is None:
    print("Media_Dashboard not found; creating it with both charts.")
    body = {"displayName": "Media_Dashboard",
            "mosaicLayout": {"columns": 12, "tiles": [
                {"xPos": 0, "yPos": 0, "width": 6, "height": 4, "widget": queue_chart},
                {"xPos": 6, "yPos": 0, "width": 6, "height": 4, "widget": log_chart},
            ]}}
    created = call("POST", f"https://monitoring.googleapis.com/v1/projects/{project}/dashboards", body)
    print("Created dashboard:", created.get("name"))
    target = created
else:
    name = target["name"]
    full = call("GET", f"https://monitoring.googleapis.com/v1/{name}")
    widgets = extract_widgets(full)
    blob = json.dumps(widgets)
    tiles, y = [], 0
    if "mosaicLayout" in full and full["mosaicLayout"].get("tiles"):
        tiles = full["mosaicLayout"]["tiles"]
        y = max((t.get("yPos", 0) + t.get("height", 4)) for t in tiles)
    else:
        for i, w in enumerate(widgets):
            tiles.append({"xPos": (i % 2) * 6, "yPos": (i // 2) * 4, "width": 6, "height": 4, "widget": w})
        y = ((len(widgets) + 1) // 2) * 4
    added = []
    if queue_type not in blob:
        tiles.append({"xPos": 0, "yPos": y, "width": 6, "height": 4, "widget": queue_chart}); added.append("queue")
    if log_type not in blob:
        x = 6 if queue_type not in blob else 0
        tiles.append({"xPos": x, "yPos": y, "width": 6, "height": 4, "widget": log_chart}); added.append("log")
    if not added:
        print("Both metrics already on the dashboard; nothing to add.")
    else:
        body = {"name": name, "displayName": full.get("displayName", "Media_Dashboard"),
                "mosaicLayout": {"columns": 12, "tiles": tiles}}
        if full.get("etag"):
            body["etag"] = full["etag"]
        json.dump(body, open(os.path.join(workdir, "dashboard.json"), "w"), indent=2)
        try:
            call("PATCH", f"https://monitoring.googleapis.com/v1/{name}?updateMask=mosaicLayout", body)
            print("Dashboard updated via PATCH; added:", ", ".join(added))
        except Exception:
            print("PATCH failed; script will fall back to gcloud dashboards update.", file=sys.stderr)
            sys.exit(3)
    target = full

# Verify both metric types are present on the dashboard now.
check = call("GET", f"https://monitoring.googleapis.com/v1/{target['name']}")
blob = json.dumps(check)
for label, mtype in (("queue", queue_type), ("log", log_type)):
    print(f"{label} metric on dashboard: {'YES' if mtype in blob else 'NO'} ({mtype})")
dash_id = target["name"].rstrip("/").split("/")[-1]
print(f"DASHBOARD_ID={dash_id}")
print(f"Dashboard URL: https://console.cloud.google.com/monitoring/dashboards/custom/{dash_id}?project={project}")
if queue_type not in blob or log_type not in blob:
    sys.exit("Dashboard verification failed: a metric type is missing.")
PYEOF
if [[ $DASH_RC -eq 3 && -f "$WORKDIR/dashboard.json" ]]; then
  warn "REST PATCH failed; trying gcloud monitoring dashboards update fallback."
  DASH_ID="$(python3 -c "import json;print(json.load(open('$WORKDIR/dashboard.json'))['name'].rstrip('/').split('/')[-1])")"
  gcloud monitoring dashboards update "$DASH_ID" --project="$PROJECT_ID" --config-from-file="$WORKDIR/dashboard.json" \
    || warn "gcloud dashboard update also failed. Add the two charts manually in Console > Monitoring > Dashboards > Media_Dashboard (see guide)."
elif [[ $DASH_RC -ne 0 ]]; then
  warn "Dashboard step hit an error (see above). Manual fallback is in the guide; continuing to Task 5."
fi
echo "Note: chart data can take 5-10 minutes to appear; the charts themselves exist now."

# ---------------------------------------------------------------- Task 5
step "Task 5. Create alert on $LOG_METRIC_TYPE > $THRESHOLD/sec"

CHANNEL_NAME=""
if [[ -n "$NOTIFY_EMAIL" && "$NOTIFY_EMAIL" != "none" ]]; then
  TOKEN="$(access_token || true)"
  export TOKEN NOTIFY_EMAIL
  CHANNEL_NAME="$(python3 - <<'PYEOF' || true
import json, os, urllib.request, urllib.error
project, token, email = os.environ["PROJECT_ID"], os.environ["TOKEN"], os.environ["NOTIFY_EMAIL"]
def call(method, url, body=None):
    req = urllib.request.Request(url, method=method)
    req.add_header("Authorization", f"Bearer {token}")
    data = json.dumps(body).encode() if body is not None else None
    if data: req.add_header("Content-Type", "application/json")
    with urllib.request.urlopen(req, data=data) as r:
        return json.loads(r.read().decode() or "{}")
resp = call("GET", f"https://monitoring.googleapis.com/v3/projects/{project}/notificationChannels")
for ch in resp.get("notificationChannels", []):
    if ch.get("type") == "email" and ch.get("labels", {}).get("email_address") == email:
        print(ch["name"]); raise SystemExit
created = call("POST", f"https://monitoring.googleapis.com/v3/projects/{project}/notificationChannels",
               {"type": "email", "displayName": "GSP338 alert email",
                "description": "High resolution video upload alerts",
                "labels": {"email_address": email}})
print(created["name"])
PYEOF
)"
  if [[ -n "$CHANNEL_NAME" ]]; then
    echo "Notification channel: $CHANNEL_NAME ($NOTIFY_EMAIL)"
  else
    warn "Could not create/find email notification channel; creating the alert without notifications (lab allows this)."
  fi
else
  echo "No notification email; alert will be created without a channel (lab allows this)."
fi

TOKEN="$(access_token || true)"
export TOKEN CHANNEL_NAME ALERT_NAME THRESHOLD
ALERT_RC=0
python3 - <<'PYEOF' || ALERT_RC=$?
import json, os, sys, urllib.request, urllib.error
project = os.environ["PROJECT_ID"]
token = os.environ["TOKEN"]
log_type = os.environ["LOG_METRIC_TYPE"]
threshold = float(os.environ["THRESHOLD"])
channel = os.environ.get("CHANNEL_NAME", "")
alert_name = os.environ["ALERT_NAME"]

def call(method, url, body=None):
    req = urllib.request.Request(url, method=method)
    req.add_header("Authorization", f"Bearer {token}")
    data = json.dumps(body).encode() if body is not None else None
    if data: req.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(req, data=data) as r:
            return json.loads(r.read().decode() or "{}")
    except urllib.error.HTTPError as e:
        print(f"{method} {url} -> HTTP {e.code}: {e.read().decode()[:500]}", file=sys.stderr)
        raise

resp = call("GET", f"https://monitoring.googleapis.com/v3/projects/{project}/alertPolicies")
for pol in resp.get("alertPolicies", []):
    for cond in pol.get("conditions", []):
        ct = cond.get("conditionThreshold", {})
        if log_type in ct.get("filter", "") and abs(float(ct.get("thresholdValue", -1)) - threshold) < 1e-9:
            print(f"Alert policy already exists: {pol.get('displayName')} ({pol.get('name')})")
            sys.exit(0)

body = {
    "displayName": alert_name,
    "combiner": "OR",
    "enabled": True,
    "conditions": [{
        "displayName": "High resolution video upload rate",
        "conditionThreshold": {
            "filter": f'metric.type="{log_type}"',
            "aggregations": [{"alignmentPeriod": "60s", "perSeriesAligner": "ALIGN_RATE",
                              "crossSeriesReducer": "REDUCE_NONE"}],
            "comparison": "COMPARISON_GT",
            "thresholdValue": threshold,
            "duration": "0s",
            "trigger": {"count": 1},
        },
    }],
    "alertStrategy": {"notificationPrompts": ["OPENED"]},
    "documentation": {"content": f"Triggers when the high resolution (4K/8K) video upload rate ({log_type}) exceeds {threshold} per second.",
                      "mimeType": "text/markdown"},
}
if channel:
    body["notificationChannels"] = [channel]
created = call("POST", f"https://monitoring.googleapis.com/v3/projects/{project}/alertPolicies", body)
print(f"Created alert policy: {created.get('displayName')} ({created.get('name')})")
PYEOF
[[ $ALERT_RC -eq 0 ]] || warn "Alert creation via REST failed. Manual fallback: Console > Logging > Log-based metrics > $METRIC_NAME > Create alert from metric (see guide)."

# ---------------------------------------------------------------- summary
step "Summary - now click Check my progress for each task"
cat <<EOF_SUMMARY
Task 1. Configure Cloud Monitoring
        monitoring.googleapis.com enable attempted/verified. If the check
        fails, open Monitoring in the Console once, then re-check:
        https://console.cloud.google.com/monitoring?project=$PROJECT_ID
Task 2. Custom queue metric
        $INSTANCE_NAME ($ZONE) startup script patched with project/instance/
        zone env vars + Ops Agent, instance restarted.
        Metric: $QUEUE_METRIC_TYPE
        If the check fails, wait a few minutes (app installs Go/Ops Agent
        on boot) and check Metrics Explorer for input_queue_size.
Task 3. Log-based metric
        $METRIC_NAME  filter: $LOG_FILTER
Task 4. Media_Dashboard charts
        Charts added for input_queue_size and $METRIC_NAME.
        Chart data can take 5-10 minutes to appear.
Task 5. Alert
        "$ALERT_NAME": $LOG_METRIC_TYPE rate > $THRESHOLD/sec
        (60s rolling window, ALIGN_RATE, any time series violates).

If a check fails, wait 5-10 minutes and re-check before changing
anything - Monitoring/log metric data lags behind resource creation.
Re-running this script is safe (idempotent).
EOF_SUMMARY
echo "=== GSP338 fix2-2026-12-12 done ==="
