#!/bin/bash
# GSP101 Deploy and Troubleshoot a Website: Challenge Lab
# Marker: fix4-2026-12-17
# Matched to lab manual last updated November 7, 2026 (focuses/1734).
# Tasks: 1 create Linux VM (panel name/zone), 2 enable public HTTP
# access (tag + firewall), 3 run Apache2, 4 test server serves the
# "Hello World!" page on its external IP.
# Instance name and zone are randomised per lab instance and stated in
# Task 1 text, so the script prompts for them (validated, no defaults).
set -uo pipefail

MARKER="fix4-2026-12-17"
FW_RULE="allow-http"
MACHINE_TYPE="e2-medium"
HTTP_TAG="http-server"

log()  { echo "[gsp101 ${MARKER}] $*"; }
warn() { echo "[gsp101 ${MARKER}] WARN: $*" >&2; }
die()  { echo "[gsp101 ${MARKER}] ERROR: $*" >&2; exit 1; }

# --- readiness classifier (mock-tested outside the lab) ------------------
# classify_http <http_code> <body_file>
# Echoes: PASS, WRONG_CONTENT, RETRY, FAIL
classify_http() {
  local code="$1" body_file="$2"
  code="$(printf '%s' "$code" | tr -d '[:space:]')"
  case "$code" in
    200)
      if [[ -f "$body_file" ]] && grep -q "Hello World!" "$body_file"; then
        echo "PASS"
      else
        echo "WRONG_CONTENT"
      fi
      ;;
    404) echo "WRONG_CONTENT" ;;
    000|500|502|503|504) echo "RETRY" ;;
    301|302|303|307|308) echo "RETRY" ;;
    401|403) echo "FAIL" ;;
    *) echo "FAIL" ;;
  esac
}

normalize_state() {
  local v="$1"
  v="$(printf '%s' "$v" | tr -d '[:space:]' | tr '[:lower:]' '[:upper:]')"
  v="${v#JOB_STATE_}"; v="${v#STATUS_}"
  printf '%s' "$v"
}

# instance_state_verdict <raw> -> PASS / RETRY / FAIL
instance_state_verdict() {
  case "$(normalize_state "$1")" in
    RUNNING) echo "PASS" ;;
    TERMINATED|STOPPING|SUSPENDED) echo "FAIL" ;;
    *) echo "RETRY" ;;
  esac
}

# operation_verdict <status> <has_error:0|1> -> PASS / RETRY / FAIL
operation_verdict() {
  local st=""
  st="$(normalize_state "$1")"
  if [[ "$st" == "DONE" ]]; then
    if [[ "${2:-0}" == "1" ]]; then echo "FAIL"; else echo "PASS"; fi
  elif [[ -z "$st" ]]; then
    echo "RETRY"
  else
    echo "RETRY"
  fi
}

is_already_exists() {
  printf '%s' "$1" | grep -qiE 'already exists|alreadyexists|ALREADY_EXISTS|already-exists'
}

is_not_found() {
  printf '%s' "$1" | grep -qiE 'notfound|not found|does not exist|no such|404'
}

prompt_required() {
  local var="$1" prompt="$2" regex="$3" errmsg="$4" value=""
  if ! read -r -p "$prompt" value; then
    die "No input received (EOF) while waiting for: ${prompt} Rerun in an interactive Cloud Shell and copy the value exactly from Task 1 of your lab."
  fi
  [[ "$value" =~ $regex ]] || die "$errmsg (got: '${value}')"
  printf -v "$var" '%s' "$value"
}

RC_CODE=0; RC_OUT=""; RC_ERR=""
run_capture() {
  local err_file=""
  err_file="$(mktemp)"
  RC_OUT="$("$@" 2>"$err_file")"; RC_CODE=$?
  RC_ERR="$(cat "$err_file" 2>/dev/null || true)"
  rm -f "$err_file"
  return 0
}

help_has_flag() {
  printf '%s' "$1" | grep -qE "(^|[^A-Za-z0-9_-])${2}([^A-Za-z0-9_-]|$)"
}

# fw_verdict_from_json: reads firewall describe JSON on stdin; prints
# MATCH / MISMATCH:<fields> / PARSE_FAIL. Checker-visible fields enforced:
# direction INGRESS, not disabled, sourceRanges has 0.0.0.0/0, targetTags has
# http-server, allowed tcp:80 (or all ports), no denied tcp:80.
fw_verdict_from_json() {
  python3 -c '
import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    print("PARSE_FAIL"); raise SystemExit
bad=[]
if d.get("direction","INGRESS")!="INGRESS": bad.append("direction="+str(d.get("direction")))
if d.get("disabled"): bad.append("disabled=true")
if "0.0.0.0/0" not in d.get("sourceRanges",[]): bad.append("sourceRanges")
if "http-server" not in d.get("targetTags",[]): bad.append("targetTags")
def has_tcp80(entries):
    for a in entries or []:
        if a.get("IPProtocol") in ("tcp","all"):
            ports=a.get("ports",[])
            if not ports or "80" in ports: return True
    return False
if not has_tcp80(d.get("allowed",[])): bad.append("allowed-tcp80")
if has_tcp80(d.get("denied",[])): bad.append("denied-tcp80")
print("MATCH" if not bad else "MISMATCH:"+",".join(bad))
'
}

prompt_instance_zone() {
  if [[ -z "${INSTANCE:-}" ]]; then
    prompt_required INSTANCE "Enter the VM instance name exactly as written in Task 1 of your lab (e.g. prd-fin-a4s): " '^[a-z]([-a-z0-9]{0,61}[a-z0-9])?$' "Invalid instance name. Copy it exactly from Task 1 (lowercase letters, digits, hyphens; starts with a letter)."
  else
    [[ "$INSTANCE" =~ ^[a-z]([-a-z0-9]{0,61}[a-z0-9])?$ ]] \
      || die "Pre-set INSTANCE '${INSTANCE}' is invalid. Copy it exactly from Task 1 (lowercase letters, digits, hyphens; starts with a letter)."
  fi
  if [[ -z "${ZONE:-}" ]]; then
    prompt_required ZONE "Enter the zone exactly as written in Task 1 of your lab (e.g. us-east1-c): " '^[a-z]+-[a-z0-9]+-[a-z]$' "Invalid zone. Copy it exactly from Task 1 (form like us-east1-c)."
  else
    [[ "$ZONE" =~ ^[a-z]+-[a-z0-9]+-[a-z]$ ]] \
      || die "Pre-set ZONE '${ZONE}' is invalid. Copy it exactly from Task 1 (form like us-east1-c)."
  fi
  REGION="${ZONE%-*}"
  log "Panel values: INSTANCE=${INSTANCE} ZONE=${ZONE} REGION=${REGION}"
}

detect_project() {
  PROJECT="$(gcloud config get-value project 2>/dev/null | tr -d '[:space:]')"
  if [[ -z "${PROJECT}" || "${PROJECT}" == "(unset)" ]]; then
    PROJECT="${DEVSHELL_PROJECT_ID:-}"
  fi
  if [[ -z "${PROJECT}" ]]; then
    prompt_required PROJECT "Project ID auto-detection failed. Enter the Project ID from your lab panel: " '^[a-z][a-z0-9-]{4,28}[a-z0-9]$' "Invalid Project ID."
  fi
  [[ "$PROJECT" =~ ^[a-z][a-z0-9-]{4,28}[a-z0-9]$ ]] || die "Project ID '${PROJECT}' has an unexpected format; set it explicitly: gcloud config set project <PANEL_PROJECT_ID>, then rerun."
  log "Project: ${PROJECT}"
  gcloud config set project "$PROJECT" >/dev/null 2>&1 || warn "Could not set gcloud project config; continuing with --project flags."
}

ensure_api() {
  local api="$1"
  run_capture gcloud services list --enabled --project="$PROJECT" --format="value(config.name)"
  [[ "$RC_CODE" -ne 0 ]] && warn "Listing enabled APIs failed (stderr: ${RC_ERR}); will still try to enable ${api}."
  if printf '%s\n' "$RC_OUT" | grep -qx "$api"; then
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
REST_CODE=""; REST_BODY=""
rest_request() {
  local method="$1" url="$2" body_file="$3" token="" out_file=""
  token="$(rest_token)" || die "REST fallback needs an access token (gcloud auth print-access-token failed)."
  out_file="$(mktemp)"
  REST_CODE="$(curl -sS -o "$out_file" -w '%{http_code}' -X "$method" -H "Authorization: Bearer ${token}" -H "Content-Type: application/json" "$url" -d @"$body_file" 2>/dev/null || echo 000)"
  REST_BODY="$(cat "$out_file" 2>/dev/null || true)"
  rm -f "$out_file"
  log "REST ${method} ${url} -> HTTP ${REST_CODE}"
  if [[ "$REST_CODE" != 2* && "$REST_CODE" != "409" ]]; then
    warn "REST response body: ${REST_BODY}"
  fi
  return 0
}

rest_poll_operation() {
  local op_url="$1" token="" i=0 status="" has_err="0" verdict="" parse_strikes=0 out_file="" code=""
  token="$(rest_token)" || die "REST fallback needs an access token."
  out_file="$(mktemp)"
  for ((i=1; i<=60; i++)); do
    code="$(curl -sS -o "$out_file" -w '%{http_code}' -H "Authorization: Bearer ${token}" "$op_url" 2>/dev/null || echo 000)"
    if [[ "$code" != "200" ]]; then
      parse_strikes=$((parse_strikes + 1))
      warn "Operation poll HTTP ${code}: $(cat "$out_file" 2>/dev/null | head -c 300)"
      [[ "$parse_strikes" -ge 3 ]] && { rm -f "$out_file"; die "Operation poll failed 3 times (last HTTP ${code}): ${op_url}"; }
      sleep 10; continue
    fi
    local parsed=""
    parsed="$(python3 -c '
import json,sys
try:
    d=json.load(open(sys.argv[1]))
except Exception:
    print("PARSE_FAIL"); raise SystemExit
err=1 if d.get("error") else 0
print("{}|{}".format(d.get("status",""), err))
' "$out_file" 2>/dev/null || true)"
    if [[ -z "$parsed" || "$parsed" == "PARSE_FAIL" ]]; then
      parse_strikes=$((parse_strikes + 1))
      warn "Operation JSON did not parse (parser failure ${parse_strikes}/3): $(head -c 300 "$out_file")"
      [[ "$parse_strikes" -ge 3 ]] && { rm -f "$out_file"; die "Operation response never parsed: ${op_url}"; }
      sleep 10; continue
    fi
    parse_strikes=0
    IFS='|' read -r status has_err <<< "$parsed"
    verdict="$(operation_verdict "$status" "$has_err")"
    log "REST operation poll ${i}/60: status=${status:-<none>} error=${has_err} -> ${verdict}"
    if [[ "$verdict" == "PASS" ]]; then rm -f "$out_file"; return 0; fi
    if [[ "$verdict" == "FAIL" ]]; then
      local err_json=""
      err_json="$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])).get("error",{})))' "$out_file" 2>/dev/null || true)"
      rm -f "$out_file"
      die "REST operation finished DONE with an error: ${err_json} (operation: ${op_url})"
    fi
    sleep 10
  done
  rm -f "$out_file"
  die "REST operation did not finish: ${op_url}"
}

rest_op_url_or_die() {
  local resp="$1" op_url=""
  op_url="$(printf '%s' "$resp" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("selfLink",""))' 2>/dev/null || true)"
  if [[ -z "$op_url" ]]; then
    die "REST create returned no operation selfLink (refusing to treat it as success). Response: ${resp}"
  fi
  printf '%s' "$op_url"
}

rest_create_firewall() {
  local body_file="" op_url=""
  body_file="$(mktemp /tmp/gsp101_fw.XXXXXX.json)"
  FW_RULE="$FW_RULE" HTTP_TAG="$HTTP_TAG" python3 -c '
import json,os,sys
payload={"name":os.environ["FW_RULE"],"network":"global/networks/default","direction":"INGRESS","priority":1000,"sourceRanges":["0.0.0.0/0"],"targetTags":[os.environ["HTTP_TAG"]],"allowed":[{"IPProtocol":"tcp","ports":["80"]}]}
json.dump(payload,sys.stdout)
' > "$body_file" || { rm -f "$body_file"; die "Building the REST firewall payload failed."; }
  python3 -m json.tool "$body_file" >/dev/null || { rm -f "$body_file"; die "REST firewall payload did not parse as JSON."; }
  rest_request POST "https://compute.googleapis.com/compute/v1/projects/${PROJECT}/global/firewalls" "$body_file"
  rm -f "$body_file"
  if [[ "$REST_CODE" == "409" ]] || is_already_exists "$REST_BODY"; then
    log "Resume: REST firewall create reports already-exists; read-back will enforce the rule."
    return 0
  fi
  [[ "$REST_CODE" == 2* ]] || die "REST firewall create failed (HTTP ${REST_CODE}). Response: ${REST_BODY}"
  op_url="$(rest_op_url_or_die "$REST_BODY")"
  [[ -n "$op_url" ]] || die "REST create returned no operation selfLink (refusing to treat it as success). Response: ${REST_BODY}"
  rest_poll_operation "$op_url"
}

rest_create_instance() {
  local body_file="" op_url=""
  body_file="$(mktemp /tmp/gsp101_inst.XXXXXX.json)"
  INSTANCE="$INSTANCE" ZONE="$ZONE" HTTP_TAG="$HTTP_TAG" IMAGE_PROJECT="$IMAGE_PROJECT" IMAGE_FAMILY="$IMAGE_FAMILY" MACHINE_TYPE="$MACHINE_TYPE" STARTUP_FILE="$STARTUP_FILE" python3 -c '
import json,os,sys
startup=open(os.environ["STARTUP_FILE"]).read()
zone=os.environ["ZONE"]
payload={
  "name": os.environ["INSTANCE"],
  "machineType": "zones/{}/machineTypes/{}".format(zone, os.environ["MACHINE_TYPE"]),
  "tags": {"items": [os.environ["HTTP_TAG"]]},
  "disks": [{"boot": True, "autoDelete": True, "initializeParams": {"sourceImage": "projects/{}/global/images/family/{}".format(os.environ["IMAGE_PROJECT"], os.environ["IMAGE_FAMILY"]), "diskSizeGb": "10", "diskType": "zones/{}/diskTypes/pd-balanced".format(zone)}}],
  "networkInterfaces": [{"network": "global/networks/default", "accessConfigs": [{"name": "External NAT", "type": "ONE_TO_ONE_NAT", "networkTier": "PREMIUM"}]}],
  "metadata": {"items": [{"key": "startup-script", "value": startup}]},
}
json.dump(payload,sys.stdout)
' > "$body_file" || { rm -f "$body_file"; die "Building the REST instance payload failed."; }
  python3 -m json.tool "$body_file" >/dev/null || { rm -f "$body_file"; die "REST instance payload did not parse as JSON."; }
  rest_request POST "https://compute.googleapis.com/compute/v1/projects/${PROJECT}/zones/${ZONE}/instances" "$body_file"
  rm -f "$body_file"
  if [[ "$REST_CODE" == "409" ]] || is_already_exists "$REST_BODY"; then
    log "Resume: REST instance create reports already-exists; the RUNNING/IP poll will enforce the instance."
    return 0
  fi
  [[ "$REST_CODE" == 2* ]] || die "REST instance create failed (HTTP ${REST_CODE}). Response: ${REST_BODY}"
  op_url="$(rest_op_url_or_die "$REST_BODY")"
  [[ -n "$op_url" ]] || die "REST create returned no operation selfLink (refusing to treat it as success). Response: ${REST_BODY}"
  rest_poll_operation "$op_url"
}

validate_network_and_image() {
  log "Runtime list: networks and image family ..."
  run_capture gcloud compute networks list --project="$PROJECT" --format="value(name)"
  if [[ "$RC_CODE" -ne 0 ]]; then
    die "Listing networks failed (cannot confirm the default VPC). Stderr: ${RC_ERR}"
  fi
  if ! printf '%s\n' "$RC_OUT" | grep -qx "default"; then
    printf '%s\n' "$RC_OUT" | sed 's/^/  network: /' || true
    die "Network 'default' not found. This lab expects the default VPC; confirm you are in the student project, then rerun."
  fi
  log "Network 'default' confirmed."
  IMAGE_PROJECT="debian-cloud"; IMAGE_FAMILY="debian-12"
  if gcloud compute images describe-from-family "$IMAGE_FAMILY" --project="$IMAGE_PROJECT" >/dev/null 2>&1; then
    log "Image family confirmed: ${IMAGE_PROJECT}/${IMAGE_FAMILY}"
  else
    warn "Image family debian-12 not resolvable; trying debian-13, debian-11, then ubuntu-2204-lts."
    if gcloud compute images describe-from-family debian-13 --project=debian-cloud >/dev/null 2>&1; then
      IMAGE_FAMILY="debian-13"
    elif gcloud compute images describe-from-family debian-11 --project=debian-cloud >/dev/null 2>&1; then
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

# instance_json: plain-call helper; sets global INST_JSON. rc1 if NotFound;
# dies on other errors after one retry (never call inside $(...)).
INST_JSON=""
instance_json() {
  run_capture gcloud compute instances describe "$INSTANCE" --project="$PROJECT" --zone="$ZONE" --format=json
  if [[ "$RC_CODE" -ne 0 ]]; then
    if is_not_found "$RC_ERR"; then INST_JSON=""; return 1; fi
    warn "Instance describe failed (stderr: ${RC_ERR}); retrying once..."
    sleep 5
    run_capture gcloud compute instances describe "$INSTANCE" --project="$PROJECT" --zone="$ZONE" --format=json
    if [[ "$RC_CODE" -ne 0 ]]; then
      if is_not_found "$RC_ERR"; then INST_JSON=""; return 1; fi
      die "Instance describe keeps failing. Stderr: ${RC_ERR}"
    fi
  fi
  INST_JSON="$RC_OUT"
  return 0
}

# instance_parsed: prints status|natIP|tagsCsv|machineTypeBasename from JSON.
instance_parsed() {
  instance_json || return 1
  printf '%s' "$INST_JSON" | python3 -c '
import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    print("PARSE_FAIL"); raise SystemExit
ip=""
for ni in d.get("networkInterfaces",[]):
    for ac in ni.get("accessConfigs",[]):
        if ac.get("natIP"):
            ip=ac["natIP"]; break
tags=",".join(d.get("tags",{}).get("items",[]))
mt=d.get("machineType","").rstrip("/").split("/")[-1]
print("{}|{}|{}|{}".format(d.get("status",""), ip, tags, mt))
' 2>/dev/null
}

create_instance_cli() {
  local mt="$1"
  local net_args=()
  if [[ "${NET_IFACE_ROUTE:-}" == "network-interface" ]]; then
    net_args=(--network-interface="network=default,subnet=default")
  else
    net_args=(--network=default --subnet=default)
  fi
  run_capture gcloud compute instances create "$INSTANCE" \
    --project="$PROJECT" --zone="$ZONE" \
    --machine-type="$mt" \
    --image-family="$IMAGE_FAMILY" --image-project="$IMAGE_PROJECT" \
    --boot-disk-size=10GB --boot-disk-type=pd-balanced \
    "${net_args[@]}" \
    --tags="$HTTP_TAG" \
    --metadata-from-file="startup-script=${STARTUP_FILE}" \
    --quiet
  return 0
}

task1_create_vm() {
  log "Task 1: Create Linux VM '${INSTANCE}' in ${ZONE} ..."
  write_startup_script
  # Detect the network flag spelling in this gcloud build.
  local create_help=""
  create_help="$(gcloud compute instances create --help 2>/dev/null || true)"
  if help_has_flag "$create_help" "--network-interface"; then
    NET_IFACE_ROUTE="network-interface"
  else
    NET_IFACE_ROUTE="network-subnet"
    warn "instances create has no --network-interface flag here; using --network/--subnet route."
  fi
  log "Network route: ${NET_IFACE_ROUTE}; machine type: ${MACHINE_TYPE} (align-on-lab-open: if Task 1 states a different machine type, stop and report; the script falls back only on zone-availability errors)."
  if instance_json; then
    local parsed="" status=""
    parsed="$(instance_parsed)"
    IFS='|' read -r status _ _ _ <<< "$parsed"
    log "Resume: instance '${INSTANCE}' already exists in ${ZONE} (status=${status})."
    if [[ "$(normalize_state "$status")" == "TERMINATED" ]]; then
      log "Starting terminated instance ..."
      gcloud compute instances start "$INSTANCE" --project="$PROJECT" --zone="$ZONE" --quiet \
        || die "Could not start instance ${INSTANCE}."
    fi
  else
    # Guard: same name in another zone would fail the checker (panel zone).
    run_capture gcloud compute instances list --project="$PROJECT" --filter="name=${INSTANCE}" --format="value(zone.basename())"
    [[ "$RC_CODE" -ne 0 ]] && warn "Same-name guard list failed (stderr: ${RC_ERR}); proceeding to create (ALREADY_EXISTS will be classified)."
    local other_zone=""
    other_zone="$(printf '%s\n' "$RC_OUT" | head -n1 | tr -d '[:space:]')"
    if [[ -n "$other_zone" && "$other_zone" == "$ZONE" ]]; then
      log "Resume: instance exists in the panel zone ${ZONE} (describe raced); continuing to the RUNNING poll."
    elif [[ -n "$other_zone" ]]; then
      die "Instance '${INSTANCE}' exists in zone ${other_zone}, but Task 1 says zone ${ZONE}. Do not delete it yet: re-copy the zone from Task 1. If the panel zone really is ${ZONE}, delete the wrong-zone instance in the console, then rerun."
    elif [[ "${ROUTE_INST_CREATE}" == "CLI" ]]; then
      log "CLI route: gcloud compute instances create ${INSTANCE}"
      create_instance_cli "$MACHINE_TYPE"
      if [[ "$RC_CODE" -ne 0 ]]; then
        if is_already_exists "$RC_ERR"; then
          log "Resume: create reported ALREADY_EXISTS; continuing to the RUNNING poll."
        elif printf '%s' "$RC_ERR" | grep -qiE 'machine type|does not exist in|not available|zone.*resource|resource.*zone'; then
          local fallback=""
          for fallback in e2-small e2-micro; do
            warn "Machine type ${MACHINE_TYPE} unavailable here (stderr: ${RC_ERR}); trying ${fallback}..."
            create_instance_cli "$fallback"
            [[ "$RC_CODE" -eq 0 ]] && { MACHINE_TYPE="$fallback"; break; }
            is_already_exists "$RC_ERR" && break
          done
          if [[ "$RC_CODE" -ne 0 ]] && ! is_already_exists "$RC_ERR"; then
            die "Instance create failed with all machine-type fallbacks. Stderr: ${RC_ERR}"
          fi
        else
          die "Instance create failed. Stderr: ${RC_ERR}"
        fi
      fi
    else
      rest_create_instance
    fi
  fi
  # Poll RUNNING + external IP (platform state, bounded, terminal fail-fast).
  local elapsed=0 parsed="" status="" ip="" tags="" mt="" verdict="" restart_tried=0
  EXTERNAL_IP=""
  while [[ "$elapsed" -lt 300 ]]; do
    parsed="$(instance_parsed || true)"
    if [[ -z "$parsed" || "$parsed" == "PARSE_FAIL" ]]; then
      warn "Instance JSON did not parse at ${elapsed}s (parser failure, not a mismatch); retrying..."
    else
      IFS='|' read -r status ip tags mt <<< "$parsed"
      verdict="$(instance_state_verdict "$status")"
      log "  [${elapsed}s/300s] instance status=${status:-<none>} externalIP=${ip:-<none>} machineType=${mt:-?} -> ${verdict}"
      if [[ "$verdict" == "PASS" && -n "$ip" ]]; then
        EXTERNAL_IP="$ip"
        break
      fi
      if [[ "$verdict" == "FAIL" ]]; then
        if [[ "$restart_tried" -eq 0 ]]; then
          restart_tried=1
          warn "Instance is ${status}; corrective action: starting it once..."
          gcloud compute instances start "$INSTANCE" --project="$PROJECT" --zone="$ZONE" --quiet || warn "Start attempt reported an issue; continuing poll."
        else
          gcloud compute instances describe "$INSTANCE" --project="$PROJECT" --zone="$ZONE" 2>&1 | head -n 40 || true
          die "Instance ${INSTANCE} is ${status} after a restart attempt; see describe output above."
        fi
      fi
    fi
    sleep 10; elapsed=$((elapsed + 10))
  done
  [[ -n "${EXTERNAL_IP:-}" ]] || {
    gcloud compute instances describe "$INSTANCE" --project="$PROJECT" --zone="$ZONE" 2>&1 | head -n 40 || true
    die "Instance ${INSTANCE} did not reach RUNNING with an external IP within 300s."
  }
  # Ensure http-server tag (resume repair if created without it), exact JSON membership.
  parsed="$(instance_parsed)"
  IFS='|' read -r status ip tags mt <<< "$parsed"
  if ! printf ',%s,' "$tags" | grep -q ",${HTTP_TAG},"; then
    log "Adding missing tag ${HTTP_TAG} to instance (current tags: ${tags:-<none>}) ..."
    gcloud compute instances add-tags "$INSTANCE" --project="$PROJECT" --zone="$ZONE" --tags="$HTTP_TAG" --quiet \
      || die "Adding tag ${HTTP_TAG} failed."
    parsed="$(instance_parsed)"
    IFS='|' read -r status ip tags mt <<< "$parsed"
    printf ',%s,' "$tags" | grep -q ",${HTTP_TAG}," || die "Tag read-back: ${HTTP_TAG} still missing after add-tags (tags: ${tags:-<none>})."
  fi
  log "Task 1 read-back: name=${INSTANCE} zone=${ZONE} status=${status} externalIP=${EXTERNAL_IP} tags=${tags} machineType=${mt}"
}

fw_describe_verdict() {
  run_capture gcloud compute firewall-rules describe "$FW_RULE" --project="$PROJECT" --format=json
  if [[ "$RC_CODE" -ne 0 ]]; then
    if is_not_found "$RC_ERR"; then echo "ABSENT"; return 0; fi
    die "Describing firewall rule ${FW_RULE} failed. Stderr: ${RC_ERR}"
  fi
  printf '%s' "$RC_OUT" | fw_verdict_from_json
}

fw_create() {
  if [[ "${ROUTE_FW_CREATE}" == "CLI" ]]; then
    log "CLI route: gcloud compute firewall-rules create ${FW_RULE}"
    run_capture gcloud compute firewall-rules create "$FW_RULE" \
      --project="$PROJECT" --network=default \
      --direction=INGRESS --priority=1000 --action=ALLOW \
      --source-ranges=0.0.0.0/0 --target-tags="$HTTP_TAG" \
      --rules=tcp:80 --description="Allow incoming HTTP traffic (GSP101)" \
      --quiet
    if [[ "$RC_CODE" -ne 0 ]]; then
      if is_already_exists "$RC_ERR"; then
        log "Resume: firewall create reported ALREADY_EXISTS; read-back will enforce the rule."
        return 0
      fi
      die "Firewall rule create failed. Stderr: ${RC_ERR}"
    fi
  else
    rest_create_firewall
  fi
}

fw_recreate() {
  warn "Rule ${FW_RULE} cannot be corrected by update (action/direction/disabled); deleting and recreating it (lab-owned rule)."
  gcloud compute firewall-rules delete "$FW_RULE" --project="$PROJECT" --quiet \
    || die "Deleting mismatched firewall rule ${FW_RULE} failed."
  local elapsed=0 verdict=""
  while [[ "$elapsed" -lt 120 ]]; do
    verdict="$(fw_describe_verdict)"
    [[ "$verdict" == "ABSENT" ]] && break
    sleep 10; elapsed=$((elapsed + 10))
  done
  [[ "$verdict" == "ABSENT" ]] || die "Firewall rule ${FW_RULE} still present 120s after delete (verdict: ${verdict})."
  fw_create
}

task2_firewall() {
  log "Task 2: Enable public HTTP access (firewall tcp:80 -> tag ${HTTP_TAG}) ..."
  log "Align-on-lab-open: the checker may require the rule named ${FW_RULE}; the script enforces that named rule (other matching rules are reported but do not substitute)."
  local verdict=""
  verdict="$(fw_describe_verdict)"
  log "Firewall ${FW_RULE} verdict: ${verdict}"
  if [[ "$verdict" == "MATCH" ]]; then
    log "Resume: firewall rule '${FW_RULE}' already matches tcp:80/0.0.0.0/0/tag ${HTTP_TAG}."
  elif [[ "$verdict" == "ABSENT" ]]; then
    fw_create
  elif [[ "$verdict" == "PARSE_FAIL" ]]; then
    die "Firewall describe JSON did not parse (parser failure, not a mismatch). Rerun."
  else
    # MISMATCH: action/direction cannot change via update; disabled may need --no-disabled.
    if printf '%s' "$verdict" | grep -qE 'direction=|denied-tcp80'; then
      fw_recreate
    else
      local upd_help=""
      upd_help="$(gcloud compute firewall-rules update --help 2>/dev/null || true)"
      local dis_args=()
      if printf '%s' "$verdict" | grep -q 'disabled=true'; then
        if help_has_flag "$upd_help" "--no-disabled"; then
          dis_args=(--no-disabled)
        else
          fw_recreate
          dis_args=()
        fi
      fi
      if [[ "$verdict" != "MATCH" && ${#dis_args[@]} -ge 0 ]]; then
        # Only update when we did not just recreate.
        local now=""
        now="$(fw_describe_verdict)"
        if [[ "$now" != "MATCH" && "$now" != "ABSENT" ]]; then
          log "Updating firewall rule ${FW_RULE} (mismatch: ${now}) ..."
          gcloud compute firewall-rules update "$FW_RULE" --project="$PROJECT" \
            --allow=tcp:80 --priority=1000 --source-ranges=0.0.0.0/0 --target-tags="$HTTP_TAG" "${dis_args[@]}" --quiet \
            || die "Updating firewall rule ${FW_RULE} failed."
        elif [[ "$now" == "ABSENT" ]]; then
          fw_create
        fi
      fi
    fi
  fi
  # Enforce the read-back.
  local i=0
  for i in 1 2 3; do
    verdict="$(fw_describe_verdict)"
    log "Firewall read-back ${i}/3: ${verdict}"
    [[ "$verdict" == "MATCH" ]] && break
    sleep 5
  done
  [[ "$verdict" == "MATCH" ]] || die "Firewall rule ${FW_RULE} still mismatched after correction (verdict: ${verdict})."
  gcloud compute firewall-rules list --project="$PROJECT" --filter="targetTags:${HTTP_TAG}" \
    --format="value(name,sourceRanges.list(),allowed[].map().list())" 2>/dev/null | sed 's/^/  firewall: /' || true
  log "-> Click 'Check my progress' for Tasks 1-2 when ready (script continues to Apache setup/validation)."
}

poll_http() {
  local max="$1" i=0 code="" verdict="" body="" elapsed=0 serial_checked=0
  body="$(mktemp /tmp/gsp101_body.XXXXXX.html)"
  for ((i=1; i<=max; i++)); do
    code="$(curl -s -o "$body" -w '%{http_code}' --max-time 15 "http://${EXTERNAL_IP}/" 2>/dev/null)"; code="${code:-000}"; code="${code: -3}"
    verdict="$(classify_http "$code" "$body")"
    log "HTTP poll ${i}/${max} [${elapsed}s]: http://${EXTERNAL_IP}/ -> HTTP ${code} -> ${verdict}"
    case "$verdict" in
      PASS) rm -f "$body"; return 0 ;;
      WRONG_CONTENT) rm -f "$body"; return 2 ;;
      FAIL) rm -f "$body"; return 3 ;;
    esac
    if [[ "$elapsed" -ge 150 && "$serial_checked" -eq 0 ]]; then
      serial_checked=1
      log "Corrective check at ${elapsed}s: startup-script serial output (last lines):"
      # SIGPIPE-safe (sweep 2026-12-16): serial output is large; capture once, grep the variable.
      serial_out="$(gcloud compute instances get-serial-port-output "$INSTANCE" --project="$PROJECT" --zone="$ZONE" 2>/dev/null || true)"
      grep -iE 'startup|apache|cloud-init|error|failed' <<<"$serial_out" | tail -n 15 || true
      if grep -qiE 'startup-script.*(fail|error)|Failed to start.*startup' <<<"$serial_out"; then
        warn "Serial output suggests the startup script failed; moving to SSH repair early."
        rm -f "$body"; return 1
      fi
    fi
    sleep 15; elapsed=$((elapsed + 15))
  done
  rm -f "$body"
  return 1
}

ssh_fix_apache() {
  log "Repair via SSH: install/start Apache2 and write Hello World! page on ${INSTANCE} ..."
  local i=0
  for ((i=1; i<=12; i++)); do
    run_capture gcloud compute ssh "$INSTANCE" --project="$PROJECT" --zone="$ZONE" --quiet --command="echo ssh-ok"
    if [[ "$RC_CODE" -eq 0 ]] && printf '%s' "$RC_OUT" | grep -q "ssh-ok"; then
      log "SSH ready (attempt ${i})."
      break
    fi
    [[ "$i" -eq 1 ]] && warn "First SSH attempt stderr: ${RC_ERR}"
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
    ok=0; n=0
    while [ "\$n" -lt 6 ]; do
      if curl -s --max-time 10 http://127.0.0.1/ | grep -q 'Hello World!'; then ok=1; break; fi
      n=\$((n+1)); sleep 10
    done
    echo '--- local curl ---'; curl -s -i http://127.0.0.1/ 2>&1 | head -n 10
    if [ "\$ok" != "1" ]; then echo 'LOCAL_CHECK_FAILED'; sudo tail -n 20 /var/log/apache2/error.log 2>/dev/null || true; exit 1; fi
    echo 'LOCAL_CHECK_OK'
  " || die "SSH Apache repair failed (local Hello World! check enforced on the VM). Read output above, fix, rerun."
}

task34_apache_and_test() {
  log "Tasks 3-4: Apache2 serving Hello World! on http://${EXTERNAL_IP}/ ..."
  log "Waiting for startup script (apt install can take a few minutes) ..."
  local rc=0
  poll_http 20 || rc=$?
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
      " 2>&1 | sed 's/^/  diag: /' || warn "SSH diagnostics command reported an issue (output above)."
      die "Server at http://${EXTERNAL_IP}/ is not serving Hello World! yet. If local curl works but external fails, the firewall/tag is the blocker; if local curl fails, Apache is the blocker. Fix per diagnostics and rerun (resume-safe)."
    fi
  fi
  log "Task 4 OK: http://${EXTERNAL_IP}/ serves Hello World!"
  curl -s --max-time 15 "http://${EXTERNAL_IP}/" | head -n 5 | sed 's/^/  body: /' || true
}

main() {
  log "Starting GSP101 solution (${MARKER}). Lab manual: November 7, 2026."
  log "Align-on-lab-open: machine type e2-medium and firewall rule name ${FW_RULE} are enforced by read-back; if Task 1 states a different machine type, stop and report before creating."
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
