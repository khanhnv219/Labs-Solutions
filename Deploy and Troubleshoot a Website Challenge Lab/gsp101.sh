#!/bin/bash
# GSP101 Deploy and Troubleshoot a Website: Challenge Lab
# Marker: fix1-2026-12-14
# Matched to lab manual last updated November 7, 2026 (focuses/1734).
# Tasks: 1 create Linux VM (panel name/zone), 2 enable public HTTP
# access (tag + firewall), 3 run Apache2, 4 test server serves the
# "Hello World!" page on its external IP.
# Instance name and zone are randomised per lab instance and stated in
# Task 1 text, so the script prompts for them (validated, no defaults).
set -uo pipefail

MARKER="fix1-2026-12-14"
FW_RULE="allow-http"
HTTP_TAG="http-server"

log()  { echo "[gsp101 ${MARKER}] $*"; }
warn() { echo "[gsp101 ${MARKER}] WARN: $*" >&2; }
die()  { echo "[gsp101 ${MARKER}] ERROR: $*" >&2; exit 1; }

# --- readiness classifier (mock-tested outside the lab) ------------------
# classify_http <http_code> <body_file>
# Echoes: PASS, WRONG_CONTENT, RETRY, FAIL
classify_http() {
  local code="$1" body_file="$2"
  case "$code" in
    200)
      if [[ -f "$body_file" ]] && grep -q "Hello World!" "$body_file"; then
        echo "PASS"
      else
        echo "WRONG_CONTENT"
      fi
      ;;
    000|502|503|504) echo "RETRY" ;;
    401|403) echo "FAIL" ;;
    *) echo "FAIL" ;;
  esac
}

prompt_instance_zone() {
  if [[ -z "${INSTANCE:-}" ]]; then
    read -r -p "Enter the VM instance name exactly as written in Task 1 of your lab (e.g. prd-fin-a4s): " INSTANCE
  fi
  [[ "$INSTANCE" =~ ^[a-z]([-a-z0-9]{0,61}[a-z0-9])?$ ]] \
    || die "Invalid instance name '${INSTANCE}'. Copy it exactly from Task 1 (lowercase letters, digits, hyphens; starts with a letter)."
  if [[ -z "${ZONE:-}" ]]; then
    read -r -p "Enter the zone exactly as written in Task 1 of your lab (e.g. us-east1-c): " ZONE
  fi
  [[ "$ZONE" =~ ^[a-z]+-[a-z0-9]+-[a-z]$ ]] \
    || die "Invalid zone '${ZONE}'. Copy it exactly from Task 1 (form like us-east1-c)."
  REGION="${ZONE%-*}"
  log "Panel values: INSTANCE=${INSTANCE} ZONE=${ZONE} REGION=${REGION}"
}

detect_project() {
  PROJECT="$(gcloud config get-value project 2>/dev/null | tr -d '[:space:]')"
  if [[ -z "${PROJECT}" || "${PROJECT}" == "(unset)" ]]; then
    PROJECT="${DEVSHELL_PROJECT_ID:-}"
  fi
  if [[ -z "${PROJECT}" ]]; then
    read -r -p "Project ID auto-detection failed. Enter the Project ID from your lab panel: " PROJECT
    [[ "$PROJECT" =~ ^[a-z][a-z0-9-]{4,28}[a-z0-9]$ ]] || die "Invalid Project ID: ${PROJECT}"
  fi
  log "Project: ${PROJECT}"
  gcloud config set project "$PROJECT" >/dev/null 2>&1 || warn "Could not set gcloud project config; continuing with --project flags."
}

ensure_api() {
  local api="$1"
  if gcloud services list --enabled --project="$PROJECT" --format="value(config.name)" 2>/dev/null | grep -qx "$api"; then
    log "API already enabled: ${api}"
    return 0
  fi
  log "API not listed as enabled, attempting enable: ${api}"
  if gcloud services enable "$api" --project="$PROJECT" >/dev/null 2>&1; then
    log "API enabled: ${api}"
  else
    warn "Could not enable ${api} (lab accounts often lack serviceusage.services.enable). Continuing; later calls will show whether the API works."
  fi
}

cli_route() {
  local name="$1"; shift
  if gcloud "$@" --help >/dev/null 2>&1; then
    log "CLI route available: gcloud $*"
    eval "ROUTE_${name}=CLI"
  else
    warn "CLI subcommand missing in installed gcloud: gcloud $* -> REST fallback will be used where implemented."
    eval "ROUTE_${name}=REST"
  fi
}

rest_token() { gcloud auth print-access-token 2>/dev/null; }

# REST fallback helpers (compute v1). Poll the returned operation.
rest_poll_operation() {
  local op_url="$1" token i status
  token="$(rest_token)" || die "REST fallback needs an access token."
  for ((i=1; i<=60; i++)); do
    status="$(curl -fsS -H "Authorization: Bearer ${token}" "$op_url" 2>/dev/null \
      | python3 -c 'import json,sys; print(json.load(sys.stdin).get("status",""))' 2>/dev/null || echo "")"
    log "REST operation poll ${i}/60: status=${status:-<none>}"
    [[ "$status" == "DONE" ]] && return 0
    sleep 10
  done
  die "REST operation did not finish: ${op_url}"
}

rest_create_firewall() {
  local token resp op_url
  token="$(rest_token)" || die "REST fallback needs an access token."
  log "REST route: POST compute.googleapis.com/compute/v1/projects/${PROJECT}/global/firewalls"
  resp="$(curl -fsS -X POST -H "Authorization: Bearer ${token}" -H "Content-Type: application/json" \
    "https://compute.googleapis.com/compute/v1/projects/${PROJECT}/global/firewalls" \
    -d "{\"name\":\"${FW_RULE}\",\"network\":\"global/networks/default\",\"direction\":\"INGRESS\",\"priority\":1000,\"sourceRanges\":[\"0.0.0.0/0\"],\"targetTags\":[\"${HTTP_TAG}\"],\"allowed\":[{\"IPProtocol\":\"tcp\",\"ports\":[\"80\"]}]}")" \
    || die "REST firewall create failed."
  op_url="$(echo "$resp" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("selfLink",""))' 2>/dev/null)"
  [[ -n "$op_url" ]] && rest_poll_operation "$op_url"
}

rest_create_instance() {
  local token resp op_url startup_json
  token="$(rest_token)" || die "REST fallback needs an access token."
  startup_json="$(python3 -c 'import json,sys; print(json.dumps(open(sys.argv[1]).read()))' "$STARTUP_FILE")"
  log "REST route: POST compute.googleapis.com/compute/v1/projects/${PROJECT}/zones/${ZONE}/instances"
  resp="$(curl -fsS -X POST -H "Authorization: Bearer ${token}" -H "Content-Type: application/json" \
    "https://compute.googleapis.com/compute/v1/projects/${PROJECT}/zones/${ZONE}/instances" \
    -d "{\"name\":\"${INSTANCE}\",\"machineType\":\"zones/${ZONE}/machineTypes/e2-medium\",\"tags\":{\"items\":[\"${HTTP_TAG}\"]},\"disks\":[{\"boot\":true,\"autoDelete\":true,\"initializeParams\":{\"sourceImage\":\"projects/${IMAGE_PROJECT}/global/images/family/${IMAGE_FAMILY}\",\"diskSizeGb\":\"10\",\"diskType\":\"zones/${ZONE}/diskTypes/pd-balanced\"}}],\"networkInterfaces\":[{\"network\":\"global/networks/default\",\"accessConfigs\":[{\"name\":\"External NAT\",\"type\":\"ONE_TO_ONE_NAT\",\"networkTier\":\"PREMIUM\"}]}],\"metadata\":{\"items\":[{\"key\":\"startup-script\",\"value\":${startup_json}}]}}")" \
    || die "REST instance create failed."
  op_url="$(echo "$resp" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("selfLink",""))' 2>/dev/null)"
  [[ -n "$op_url" ]] && rest_poll_operation "$op_url"
}

validate_network_and_image() {
  log "Runtime list: networks and image family ..."
  if ! gcloud compute networks list --project="$PROJECT" --format="value(name)" 2>/dev/null | grep -qx "default"; then
    gcloud compute networks list --project="$PROJECT" --format="value(name)" 2>/dev/null | sed 's/^/  network: /' || true
    die "Network 'default' not found. This lab expects the default VPC; confirm you are in the student project, then rerun."
  fi
  log "Network 'default' confirmed."
  IMAGE_PROJECT="debian-cloud"; IMAGE_FAMILY="debian-12"
  if gcloud compute images describe-from-family "$IMAGE_FAMILY" --project="$IMAGE_PROJECT" >/dev/null 2>&1; then
    log "Image family confirmed: ${IMAGE_PROJECT}/${IMAGE_FAMILY}"
  else
    warn "Image family debian-12 not resolvable; trying debian-11, then ubuntu-2204-lts."
    if gcloud compute images describe-from-family debian-11 --project=debian-cloud >/dev/null 2>&1; then
      IMAGE_FAMILY="debian-11"
    elif gcloud compute images describe-from-family ubuntu-2204-lts --project=ubuntu-os-cloud >/dev/null 2>&1; then
      IMAGE_PROJECT="ubuntu-os-cloud"; IMAGE_FAMILY="ubuntu-2204-lts"
    else
      die "No usable Debian/Ubuntu image family found via CLI. Check image availability, then rerun."
    fi
    log "Image family selected: ${IMAGE_PROJECT}/${IMAGE_FAMILY}"
  fi
}

write_startup_script() {
  STARTUP_FILE="$(mktemp /tmp/gsp101_startup.XXXXXX.sh)"
  cat > "$STARTUP_FILE" <<'STARTUP_EOF'
#!/bin/bash
export DEBIAN_FRONTEND=noninteractive
apt-get update -y
apt-get install -y apache2
echo "Hello World!" > /var/www/html/index.html
systemctl enable apache2 || true
systemctl restart apache2 || service apache2 restart
STARTUP_EOF
  log "Startup script written: installs apache2, writes Hello World! page, restarts apache2."
}

instance_field() {
  gcloud compute instances describe "$INSTANCE" --project="$PROJECT" --zone="$ZONE" --format="value($1)" 2>/dev/null
}

task1_create_vm() {
  log "Task 1: Create Linux VM '${INSTANCE}' in ${ZONE} ..."
  write_startup_script
  if gcloud compute instances describe "$INSTANCE" --project="$PROJECT" --zone="$ZONE" >/dev/null 2>&1; then
    local status
    status="$(instance_field status)"
    log "Resume: instance '${INSTANCE}' already exists in ${ZONE} (status=${status})."
    if [[ "$status" == "TERMINATED" ]]; then
      log "Starting terminated instance ..."
      gcloud compute instances start "$INSTANCE" --project="$PROJECT" --zone="$ZONE" --quiet \
        || die "Could not start instance ${INSTANCE}."
    fi
  else
    # Guard: same name in another zone would fail the checker (panel zone).
    local other_zone
    other_zone="$(gcloud compute instances list --project="$PROJECT" --filter="name=${INSTANCE}" --format="value(zone.basename())" 2>/dev/null | head -n1)"
    if [[ -n "$other_zone" ]]; then
      die "Instance '${INSTANCE}' exists in zone ${other_zone}, but Task 1 says zone ${ZONE}. Do not delete it yet: re-copy the zone from Task 1. If the panel zone really is ${ZONE}, delete the wrong-zone instance in the console, then rerun."
    fi
    if [[ "${ROUTE_INST_CREATE}" == "CLI" ]]; then
      log "CLI route: gcloud compute instances create ${INSTANCE}"
      gcloud compute instances create "$INSTANCE" \
        --project="$PROJECT" --zone="$ZONE" \
        --machine-type=e2-medium \
        --image-family="$IMAGE_FAMILY" --image-project="$IMAGE_PROJECT" \
        --boot-disk-size=10GB --boot-disk-type=pd-balanced \
        --network-interface="network=default,subnet=default" \
        --tags="$HTTP_TAG" \
        --metadata-from-file="startup-script=${STARTUP_FILE}" \
        --quiet \
        || die "Instance create failed. Read the error above, fix, and rerun (resume-safe)."
    else
      rest_create_instance
    fi
  fi
  # Poll RUNNING + external IP (platform state, bounded).
  local i status ip
  for ((i=1; i<=30; i++)); do
    status="$(instance_field status)"
    ip="$(instance_field 'networkInterfaces[0].accessConfigs[0].natIP')"
    log "Instance poll ${i}/30: status=${status:-<none>} externalIP=${ip:-<none>}"
    if [[ "$status" == "RUNNING" && -n "$ip" ]]; then
      EXTERNAL_IP="$ip"
      break
    fi
    sleep 10
  done
  [[ "${status:-}" == "RUNNING" && -n "${EXTERNAL_IP:-}" ]] || {
    gcloud compute instances describe "$INSTANCE" --project="$PROJECT" --zone="$ZONE" 2>/dev/null | head -n 40 || true
    die "Instance ${INSTANCE} did not reach RUNNING with an external IP."
  }
  # Ensure http-server tag (resume repair if created without it).
  if ! instance_field 'tags.items[]' | grep -qx "$HTTP_TAG"; then
    log "Adding missing tag ${HTTP_TAG} to instance ..."
    gcloud compute instances add-tags "$INSTANCE" --project="$PROJECT" --zone="$ZONE" --tags="$HTTP_TAG" --quiet \
      || die "Adding tag ${HTTP_TAG} failed."
  fi
  log "Task 1 read-back: name=${INSTANCE} zone=${ZONE} status=RUNNING externalIP=${EXTERNAL_IP} tags=$(instance_field 'tags.items[]' | tr '\n' ',' )"
}

task2_firewall() {
  log "Task 2: Enable public HTTP access (firewall tcp:80 -> tag ${HTTP_TAG}) ..."
  # Runtime list: is there already a rule allowing tcp:80 from 0.0.0.0/0 to the tag?
  local existing
  existing="$(gcloud compute firewall-rules list --project="$PROJECT" --format=json 2>/dev/null | python3 -c '
import json,sys
rules=json.load(sys.stdin)
for r in rules:
    if r.get("disabled"): continue
    if r.get("direction","INGRESS")!="INGRESS": continue
    src=r.get("sourceRanges",[])
    tags=r.get("targetTags",[])
    if "0.0.0.0/0" not in src: continue
    if "http-server" not in tags: continue
    for a in r.get("allowed",[]):
        if a.get("IPProtocol")=="tcp" and ("80" in a.get("ports",[]) or not a.get("ports")):
            print(r["name"]); break
' 2>/dev/null | head -n1)"
  if [[ -n "$existing" ]]; then
    log "Resume: firewall rule '${existing}' already allows tcp:80 to tag ${HTTP_TAG}."
  elif gcloud compute firewall-rules describe "$FW_RULE" --project="$PROJECT" >/dev/null 2>&1; then
    warn "Rule '${FW_RULE}' exists but does not match tcp:80/0.0.0.0/0/tag ${HTTP_TAG}. Updating it ..."
    gcloud compute firewall-rules update "$FW_RULE" --project="$PROJECT" \
      --allow=tcp:80 --source-ranges=0.0.0.0/0 --target-tags="$HTTP_TAG" --quiet \
      || die "Updating firewall rule ${FW_RULE} failed."
  elif [[ "${ROUTE_FW_CREATE}" == "CLI" ]]; then
    log "CLI route: gcloud compute firewall-rules create ${FW_RULE}"
    gcloud compute firewall-rules create "$FW_RULE" \
      --project="$PROJECT" --network=default \
      --direction=INGRESS --priority=1000 --action=ALLOW \
      --source-ranges=0.0.0.0/0 --target-tags="$HTTP_TAG" \
      --rules=tcp:80 --description="Allow incoming HTTP traffic (GSP101)" \
      --quiet \
      || die "Firewall rule create failed."
  else
    rest_create_firewall
  fi
  gcloud compute firewall-rules list --project="$PROJECT" --filter="targetTags:${HTTP_TAG}" \
    --format="value(name,sourceRanges.list(),allowed[].map().list())" 2>/dev/null | sed 's/^/  firewall: /' || true
  log "-> Click 'Check my progress' for Tasks 1-2 when ready (script continues to Apache setup/validation)."
}

poll_http() {
  local max="$1" i code verdict body
  body="$(mktemp /tmp/gsp101_body.XXXXXX.html)"
  for ((i=1; i<=max; i++)); do
    code="$(curl -s -o "$body" -w '%{http_code}' --max-time 15 "http://${EXTERNAL_IP}/" 2>/dev/null || echo 000)"
    verdict="$(classify_http "$code" "$body")"
    log "HTTP poll ${i}/${max}: http://${EXTERNAL_IP}/ -> HTTP ${code} -> ${verdict}"
    case "$verdict" in
      PASS) return 0 ;;
      WRONG_CONTENT) return 2 ;;
      FAIL) return 3 ;;
    esac
    sleep 15
  done
  return 1
}

ssh_fix_apache() {
  log "Repair via SSH: install/start Apache2 and write Hello World! page on ${INSTANCE} ..."
  local i
  for ((i=1; i<=12; i++)); do
    if gcloud compute ssh "$INSTANCE" --project="$PROJECT" --zone="$ZONE" --quiet --command="echo ssh-ok" 2>/dev/null | grep -q "ssh-ok"; then
      log "SSH ready (attempt ${i})."
      break
    fi
    log "SSH poll ${i}/12: not ready; waiting 15s ..."
    sleep 15
    [[ "$i" == "12" ]] && {
      gcloud compute instances get-serial-port-output "$INSTANCE" --project="$PROJECT" --zone="$ZONE" 2>/dev/null | tail -n 20 || true
      die "Cannot SSH to ${INSTANCE}. Try the SSH button in the console once, then rerun."
    }
  done
  gcloud compute ssh "$INSTANCE" --project="$PROJECT" --zone="$ZONE" --quiet --command="
    sudo DEBIAN_FRONTEND=noninteractive apt-get update -y
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y apache2
    echo 'Hello World!' | sudo tee /var/www/html/index.html >/dev/null
    sudo systemctl enable apache2 || true
    sudo systemctl restart apache2 || sudo service apache2 restart
    echo '--- apache status ---'; (systemctl is-active apache2 || service apache2 status) 2>&1 | head -n 5
    echo '--- local curl ---'; curl -s http://127.0.0.1/ | head -n 5
  " || die "SSH Apache repair failed. Read output above, fix, rerun."
}

task34_apache_and_test() {
  log "Tasks 3-4: Apache2 serving Hello World! on http://${EXTERNAL_IP}/ ..."
  log "Waiting for startup script (apt install can take a few minutes) ..."
  local rc=0
  poll_http 24 || rc=$?
  if [[ "$rc" == "0" ]]; then
    log "Apache already serving Hello World! (startup script finished)."
  else
    warn "First HTTP poll did not pass (rc=${rc}: 1=timeout, 2=wrong content, 3=HTTP fail). Running SSH repair, then polling again."
    ssh_fix_apache
    rc=0
    poll_http 20 || rc=$?
    if [[ "$rc" != "0" ]]; then
      warn "Blog/website validation still failing (rc=${rc}). Diagnostics:"
      gcloud compute instances describe "$INSTANCE" --project="$PROJECT" --zone="$ZONE" \
        --format="value(status,networkInterfaces[0].accessConfigs[0].natIP,tags.items.list())" 2>/dev/null || true
      gcloud compute firewall-rules list --project="$PROJECT" --filter="targetTags:${HTTP_TAG}" \
        --format="value(name,sourceRanges.list(),allowed[].map().list())" 2>/dev/null || true
      gcloud compute ssh "$INSTANCE" --project="$PROJECT" --zone="$ZONE" --quiet --command="
        echo '--- apache status ---'; (systemctl is-active apache2 || service apache2 status) 2>&1 | head -n 5
        echo '--- listening on 80 ---'; (sudo ss -ltnp 2>/dev/null || sudo netstat -ltnp 2>/dev/null) | grep ':80' || true
        echo '--- local curl ---'; curl -s -i http://127.0.0.1/ 2>&1 | head -n 10
        echo '--- apache error log (last 20) ---'; sudo tail -n 20 /var/log/apache2/error.log 2>/dev/null || true
      " 2>/dev/null || warn "Could not collect SSH diagnostics."
      die "Server at http://${EXTERNAL_IP}/ is not serving Hello World! yet. If local curl works but external fails, the firewall/tag is the blocker; if local curl fails, Apache is the blocker. Fix per diagnostics and rerun (resume-safe)."
    fi
  fi
  log "Task 4 OK: http://${EXTERNAL_IP}/ serves Hello World!"
  curl -s --max-time 15 "http://${EXTERNAL_IP}/" | head -n 5 | sed 's/^/  body: /' || true
}

main() {
  log "Starting GSP101 solution (${MARKER}). Lab manual: November 7, 2026."
  prompt_instance_zone
  detect_project
  ensure_api compute.googleapis.com
  cli_route INST_CREATE compute instances create
  cli_route FW_CREATE compute firewall-rules create
  cli_route COMPUTE_SSH compute ssh
  validate_network_and_image
  task1_create_vm
  task2_firewall
  task34_apache_and_test
  log "All tasks done. Open http://${EXTERNAL_IP}/ in your browser (http, not https) - you should see Hello World!"
  log "Now click 'Check my progress' for Tasks 1-4."
  log "Congratulations - GSP101 complete (${MARKER})."
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
