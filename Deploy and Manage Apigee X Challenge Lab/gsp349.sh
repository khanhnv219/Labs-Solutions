#!/bin/bash
# GSP349 - Deploy and Manage Apigee X: Challenge Lab
# Hybrid flow:
#   Task 1  staging environment + staging-group     (Apigee API, idempotent)
#   Task 2  access routing                          (MANUAL provisioning wizard)
#   Task 3  NAT address apigee-nat-ip + activate    (Apigee API, polled)
#   Task 4  Cloud Armor protect-apigee, RCE rule    (gcloud, idempotent)
#   Task 5  attach staging to runtime instance      (Apigee API, polled)
# fix2/fix3: instance auto-detected via REST API (gcloud has no apigee instances command) from Apigee API and validated.
#       api-portal in the lab text is only a naming example, not a real instance.
set -Eeuo pipefail
trap 'echo "ERROR: script stopped at line $LINENO: $BASH_COMMAND" >&2' ERR

echo "=== GSP349 solution fix3-2026-12-12 ==="
echo "Values that only appear after Start Lab are asked with read -p below."
echo "Press Enter to accept a detected default shown in [brackets]."
echo "Watch the lab timer: org provisioning and Task 5 attachment are slow."
echo

step() { echo; echo ">>> $1"; echo; }
warn() { echo "WARNING: $1" >&2; }
check_marker() { echo; echo ">>> Check my progress: $1 <<<"; echo; }

# ---------- Prompts ----------
DEF_PROJECT="$(gcloud config get-value project 2>/dev/null || true)"
[ "$DEF_PROJECT" = "(unset)" ] && DEF_PROJECT=""
read -rp "Project ID [$DEF_PROJECT]: " PROJECT_ID || true
PROJECT_ID="${PROJECT_ID:-$DEF_PROJECT}"
[ -n "$PROJECT_ID" ] || { echo "Project ID is required." >&2; exit 1; }
gcloud config set project "$PROJECT_ID" >/dev/null
echo "Project / Apigee org: $PROJECT_ID"

DEF_REGION="$(gcloud config get-value compute/region 2>/dev/null || true)"
[ "$DEF_REGION" = "(unset)" ] && DEF_REGION=""
read -rp "Region shown on lab page (org/instance region) [$DEF_REGION]: " REGION || true
REGION="${REGION:-$DEF_REGION}"
echo "Region: ${REGION:-<not set - only used for display/backend lookup>}"

# Instance NOT prompted here: fix1 prompt had no validation, so a name
# from the lab naming example (api-portal) could 404 every Task 3/5 call.
# Real instance is auto-detected below; env preset honoured only if validated.
INSTANCE_NAME="${INSTANCE_NAME:-}"

# ---------- APIs: check first, never stop on enable permission ----------
step "Checking APIs (Qwiklabs usually pre-enables these)"
REQUIRED_APIS="apigee.googleapis.com compute.googleapis.com servicenetworking.googleapis.com cloudkms.googleapis.com"
ENABLED_APIS="$(gcloud services list --enabled --project="$PROJECT_ID" --format='value(config.name)' 2>/dev/null || true)"
MISSING_APIS=""
for api in $REQUIRED_APIS; do
  if printf '%s\n' "$ENABLED_APIS" | grep -qx "$api"; then
    echo "Already enabled: $api"
  else
    MISSING_APIS="$MISSING_APIS $api"
  fi
done
if [ -n "$MISSING_APIS" ]; then
  echo "Trying to enable:$MISSING_APIS"
  # Student accounts usually lack serviceusage.services.enable; that is
  # expected in Qwiklabs and must not stop the script.
  gcloud services enable $MISSING_APIS --project="$PROJECT_ID" \
    || warn "Could not enable APIs (no permission?). Continuing - lab APIs are usually pre-enabled."
else
  echo "All required APIs are already enabled."
fi
echo "API step done."

# ---------- Apigee API helpers ----------
APIGEE="https://apigee.googleapis.com/v1/organizations/$PROJECT_ID"
RESP_FILE="$(mktemp /tmp/gsp349_resp.XXXXXX.json)"
trap 'rm -f "$RESP_FILE"' EXIT

# api METHOD PATH [JSON_BODY] -> prints HTTP code, body in $RESP_FILE
api() {
  local method="$1" path="$2" body="${3:-}"
  local token
  token="$(gcloud auth print-access-token)"
  if [ -n "$body" ]; then
    curl -sS -o "$RESP_FILE" -w '%{http_code}' -X "$method" \
      -H "Authorization: Bearer $token" -H "Content-Type: application/json" \
      "$APIGEE$path" -d "$body" || echo "000"
  else
    curl -sS -o "$RESP_FILE" -w '%{http_code}' -X "$method" \
      -H "Authorization: Bearer $token" \
      "$APIGEE$path" || echo "000"
  fi
}

# json_get FILE dotted.path -> value or empty
json_get() {
  python3 - "$1" "$2" <<'PY' 2>/dev/null || true
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(0)
cur = d
for part in sys.argv[2].split('.'):
    if isinstance(cur, dict) and part in cur:
        cur = cur[part]
    else:
        sys.exit(0)
if isinstance(cur, (dict, list)):
    print(json.dumps(cur))
elif cur is not None:
    print(cur)
PY
}

show_resp() { head -c 600 "$RESP_FILE" 2>/dev/null; echo; }

# list_instance_names: one name per line via GET /organizations/{org}/instances
list_instance_names() {
  local code
  code="$(api GET "/instances")"
  if [ "$code" != "200" ]; then
    echo "WARNING: list instances -> HTTP $code" >&2
    show_resp >&2
    return 1
  fi
  python3 - "$RESP_FILE" <<'PYEOF' 2>/dev/null || true
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(0)
items = d.get("instances", []) if isinstance(d, dict) else []
for it in items:
    if isinstance(it, dict) and it.get("name"):
        print(str(it["name"]).rsplit("/", 1)[-1])
PYEOF
}

# resolve_instance: validated INSTANCE_NAME.
# 1 instance -> auto; multiple -> prefer eval-instance else validated prompt;
# preset honoured only if in real list; none yet -> return 1.
resolve_instance() {
  local names count chosen
  names="$(list_instance_names || true)"
  names="$(printf '%s\n' "$names" | sed '/^[[:space:]]*$/d')"
  [ -z "$names" ] && return 1
  echo "Apigee instances in org $PROJECT_ID:"
  printf '%s\n' "$names" | sed 's/^/  - /'
  count="$(printf '%s\n' "$names" | wc -l | tr -d ' ')"
  if [ -n "${INSTANCE_NAME:-}" ]; then
    if printf '%s\n' "$names" | grep -qx "$INSTANCE_NAME"; then
      echo "Instance (validated): $INSTANCE_NAME"; return 0
    fi
    warn "Instance '$INSTANCE_NAME' does NOT exist in this org (see list above). Ignoring it."
    INSTANCE_NAME=""
  fi
  if [ "$count" = "1" ]; then
    INSTANCE_NAME="$names"; echo "Instance auto-detected (only one): $INSTANCE_NAME"; return 0
  fi
  if printf '%s\n' "$names" | grep -qx "eval-instance"; then
    INSTANCE_NAME="eval-instance"; echo "Instance auto-detected (preferred): $INSTANCE_NAME"; return 0
  fi
  while true; do
    read -rp "Runtime instance name (must be one of the list above): " chosen || true
    if printf '%s\n' "$names" | grep -qx "$chosen"; then
      INSTANCE_NAME="$chosen"; echo "Instance (validated): $INSTANCE_NAME"; return 0
    fi
    echo "ERROR: '$chosen' is not in the instance list above. Try again." >&2
  done
}

# require_instance: before Tasks 3/5, abort clearly if none exists.
require_instance() {
  if [ -n "${INSTANCE_NAME:-}" ]; then
    local code
    code="$(api GET "/instances/$INSTANCE_NAME")"
    [ "$code" = "200" ] && return 0
    warn "Instance '$INSTANCE_NAME' check -> HTTP $code; re-detecting from API..."
    INSTANCE_NAME=""
  fi
  resolve_instance && return 0
  echo "ERROR: no Apigee runtime instance found in org $PROJECT_ID yet." >&2
  echo "Eval org/instance may still be provisioning (wizard step 3). Wait, then:" >&2
  echo "  curl -s -H \"Authorization: Bearer \$(gcloud auth print-access-token)\" https://apigee.googleapis.com/v1/organizations/$PROJECT_ID/instances" >&2
  echo "then re-run this script (idempotent; Tasks 1-2 skipped if done)." >&2
  exit 1
}

# ---------- Wait for org / instance provisioning ----------
step "Waiting for Apigee org provisioning + detecting runtime instance"
echo "A colleague started wizard step 3; provisioning may still be running."
echo "Polling every 30s (up to ~30 min). Do Task 2 wizard only after this."
START_TS=$(date +%s)
ORG_OK=""
for i in $(seq 1 60); do
  CODE="$(api GET "")"
  ORG_STATE="$(json_get "$RESP_FILE" state)"
  [ -z "$ORG_STATE" ] && ORG_STATE="$(json_get "$RESP_FILE" provisioningState)"
  INST_STATE="?"; CODE_I="?"
  [ -z "$INSTANCE_NAME" ] && { resolve_instance || true; }
  if [ -n "$INSTANCE_NAME" ]; then
    CODE_I="$(api GET "/instances/$INSTANCE_NAME")"
    INST_STATE="$(json_get "$RESP_FILE" state)"
  fi
  ELAPSED=$(( $(date +%s) - START_TS ))
  echo "  [$((ELAPSED/60))m$((ELAPSED%60))s] org http=$CODE state=${ORG_STATE:-?} instance=${INSTANCE_NAME:-<none yet>} http=$CODE_I state=${INST_STATE:-?}"
  if [ "$CODE" = "200" ] && [ -n "$INSTANCE_NAME" ] && { [ "$INST_STATE" = "ACTIVE" ] || [ "$ORG_STATE" = "ACTIVE" ]; }; then
    ORG_OK=1; echo "Org/instance is ACTIVE. Instance: $INSTANCE_NAME"; break
  fi
  if [ "$CODE" = "200" ] && [ -n "$INSTANCE_NAME" ] && [ "$i" -ge 4 ]; then
    ORG_OK=1
    warn "Org reachable but instance state=${INST_STATE:-unknown}; continuing to Task 1, will re-check before Tasks 3/5."
    break
  fi
  sleep 30
done
[ -n "$ORG_OK" ] || warn "Org/instance not confirmed ACTIVE yet; continuing anyway - Tasks 3/5 re-validate instance and abort clearly if none exists. If Task 1 fails, wait for wizard step 3 and re-run (idempotent)."

# ---------- Task 1: staging environment + staging-group ----------
step "Task 1: staging environment + staging-group (staging.example.com)"
echo "Lab says use the Apigee UI for this task; this script creates the same"
echo "resources via the Apigee API. If you already did it in the UI, the"
echo "checks below detect that and skip creation."

CODE="$(api GET "/environments/staging")"
if [ "$CODE" = "200" ]; then
  echo "Environment staging already exists:"
  echo "  apiProxyType=$(json_get "$RESP_FILE" apiProxyType) deploymentType=$(json_get "$RESP_FILE" deploymentType)"
else
  CODE="$(api POST "/environments" '{"name":"staging","displayName":"staging","apiProxyType":"PROGRAMMABLE","deploymentType":"PROXY"}')"
  echo "Create environment staging -> HTTP $CODE"; show_resp
  [ "$CODE" = "200" ] || [ "$CODE" = "201" ] || warn "Environment create did not return 2xx; verify in Apigee UI (Admin > Environments): staging, programmable proxy, proxy deployment."
fi

CODE="$(api GET "/envgroups/staging-group")"
if [ "$CODE" = "200" ]; then
  echo "Env group staging-group already exists, hostnames=$(json_get "$RESP_FILE" hostnames)"
  if ! grep -q 'staging.example.com' "$RESP_FILE"; then
    echo "Hostname staging.example.com missing; patching env group..."
    CODE="$(api PATCH "/envgroups/staging-group?updateMask=hostnames" '{"name":"staging-group","hostnames":["staging.example.com"]}')"
    echo "Patch env group -> HTTP $CODE"; show_resp
  fi
else
  CODE="$(api POST "/envgroups" '{"name":"staging-group","hostnames":["staging.example.com"]}')"
  echo "Create env group staging-group -> HTTP $CODE"; show_resp
fi

# Attach staging env to staging-group (retry: new resources take a moment)
ATTACHED=""
for i in $(seq 1 12); do
  CODE="$(api GET "/envgroups/staging-group/attachments")"
  if [ "$CODE" = "200" ] && grep -q '"staging"' "$RESP_FILE"; then
    ATTACHED=1; echo "staging already attached to staging-group."; break
  fi
  CODE="$(api POST "/envgroups/staging-group/attachments" '{"environment":"staging"}')"
  echo "Attach staging to staging-group (try $i) -> HTTP $CODE"
  if [ "$CODE" = "200" ] || [ "$CODE" = "201" ]; then ATTACHED=1; break; fi
  show_resp; sleep 15
done
[ -n "$ATTACHED" ] || warn "Could not confirm staging in staging-group; check Apigee UI Admin > Environments > Groups > staging-group, add staging + hostname staging.example.com manually."
check_marker "Task 1 - Add staging environment and environment group"

# ---------- Task 2: access routing (manual wizard) ----------
step "Task 2: access routing - MANUAL provisioning wizard"
BACKENDS="$(gcloud compute backend-services list --global --project="$PROJECT_ID" --format='value(name)' 2>/dev/null || true)"
echo "Global backend services currently visible:"
printf '%s\n' "${BACKENDS:-<none yet>}"
cat <<'EOF'

Do this in the browser now (script cannot do the wizard):
  1. Open the Apigee X provisioning wizard (link in the lab, Task 2).
     If wizard step 3 is still running, wait for it to finish first.
  2. Step 4 - Access routing: enable internet access.
  3. Subnetwork: api-subnet   (NOT any other subnet)
  4. DNS: default wildcard DNS service nip.io
     (eval-group hostname becomes <runtime-IP>.nip.io)
  5. Finish the wizard and wait for the load balancer to be created.
  6. Optional test:  curl -i https://<runtime-IP>.nip.io/hello-world

  If you picked the wrong subnet/DNS: Network services > Load balancing,
  delete the load balancer, refresh the wizard, redo step 4 (per lab note).

Then click Check my progress for Task 2 in the lab page.
EOF
check_marker "Task 2 - Set up access routing"
read -rp "Press Enter after Task 2 wizard is done (or if it was already done): " _ || true

# Detect backend service created by the wizard
BACKEND_SERVICE=""
for i in $(seq 1 20); do
  BACKENDS="$(gcloud compute backend-services list --global --project="$PROJECT_ID" --format='value(name)' 2>/dev/null || true)"
  BACKEND_SERVICE="$(printf '%s\n' "$BACKENDS" | grep -ix 'apigee-proxy-backend' | head -n 1 || true)"
  [ -z "$BACKEND_SERVICE" ] && BACKEND_SERVICE="$(printf '%s\n' "$BACKENDS" | grep -i apigee | head -n 1 || true)"
  [ -z "$BACKEND_SERVICE" ] && BACKEND_SERVICE="$(printf '%s\n' "$BACKENDS" | head -n 1 || true)"
  [ -n "$BACKEND_SERVICE" ] && break
  echo "  Backend service not visible yet ($i/20), waiting 30s for wizard/LB..."
  sleep 30
done
if [ -z "$BACKEND_SERVICE" ]; then
  read -rp "Backend service name for the Apigee load balancer (see Network services > Load balancing): " BACKEND_SERVICE || true
fi
echo "Backend service: ${BACKEND_SERVICE:-<unknown>}"

# ---------- Task 3: NAT address ----------
require_instance
step "Task 3: create + activate NAT address apigee-nat-ip on $INSTANCE_NAME"
CODE="$(api GET "/instances/$INSTANCE_NAME/natAddresses/apigee-nat-ip")"
if [ "$CODE" = "200" ]; then
  echo "NAT address already exists: state=$(json_get "$RESP_FILE" state) ip=$(json_get "$RESP_FILE" ipAddress)"
else
  CODE="$(api POST "/instances/$INSTANCE_NAME/natAddresses" '{"name":"apigee-nat-ip"}')"
  echo "Create NAT address -> HTTP $CODE"; show_resp
  if [ "$CODE" = "404" ]; then
    echo "ERROR: instance '$INSTANCE_NAME' not found (HTTP 404) - stopping, not polling." >&2
    echo "Actual instances:" >&2; list_instance_names >&2 || true
    echo "Re-run this script; it auto-detects the real instance (idempotent)." >&2
    exit 1
  fi
fi

# Poll until NAT address exists with an IP / non-creating state, then activate
for i in $(seq 1 40); do
  CODE="$(api GET "/instances/$INSTANCE_NAME/natAddresses/apigee-nat-ip")"
  NAT_STATE="$(json_get "$RESP_FILE" state)"
  NAT_IP="$(json_get "$RESP_FILE" ipAddress)"
  echo "  NAT poll $i: http=$CODE state=${NAT_STATE:-?} ip=${NAT_IP:-?}"
  if [ "$CODE" = "404" ]; then
    INST_CODE="$(api GET "/instances/$INSTANCE_NAME")"
    if [ "$INST_CODE" = "404" ]; then
      echo "ERROR: instance '$INSTANCE_NAME' not found (HTTP 404) - stopping NAT poll." >&2
      echo "Actual instances:" >&2; list_instance_names >&2 || true; exit 1
    fi
    echo "  NAT address not visible yet (instance exists), continuing to poll..."
  fi
  [ "$CODE" = "200" ] && [ -n "$NAT_IP" ] && break
  [ "$NAT_STATE" = "ACTIVE" ] && break
  sleep 15
done

CODE="$(api POST "/instances/$INSTANCE_NAME/natAddresses/apigee-nat-ip:activate" '{}')"
echo "Activate NAT address -> HTTP $CODE"; show_resp
for i in $(seq 1 40); do
  CODE="$(api GET "/instances/$INSTANCE_NAME/natAddresses/apigee-nat-ip")"
  NAT_STATE="$(json_get "$RESP_FILE" state)"
  NAT_IP="$(json_get "$RESP_FILE" ipAddress)"
  echo "  NAT activation poll $i: http=$CODE state=${NAT_STATE:-?} ip=${NAT_IP:-?}"
  if [ "$CODE" = "404" ]; then
    INST_CODE="$(api GET "/instances/$INSTANCE_NAME")"
    if [ "$INST_CODE" = "404" ]; then
      echo "ERROR: instance '$INSTANCE_NAME' not found (HTTP 404) - stopping." >&2
      list_instance_names >&2 || true; exit 1
    fi
  fi
  [ "$NAT_STATE" = "ACTIVE" ] && break
  sleep 15
done
[ "${NAT_STATE:-}" = "ACTIVE" ] || warn "NAT state is ${NAT_STATE:-unknown}, not ACTIVE yet. Wait a few minutes, re-run script (idempotent) or check via Apigee API get natAddresses/apigee-nat-ip before checking Task 3."
check_marker "Task 3 - Create and activate NAT address"

# ---------- Task 4: Cloud Armor ----------
step "Task 4: Cloud Armor policy protect-apigee (RCE stable, deny 403, priority 1000)"
if gcloud compute security-policies describe protect-apigee --project="$PROJECT_ID" >/dev/null 2>&1; then
  echo "Security policy protect-apigee already exists."
else
  gcloud compute security-policies create protect-apigee \
    --project="$PROJECT_ID" \
    --description "Protect Apigee from remote code execution" --quiet
  echo "Created security policy protect-apigee."
fi

# Default rule: allow all (lab: allow everything except RCE matches)
gcloud compute security-policies rules update 2147483647 \
  --project="$PROJECT_ID" --security-policy protect-apigee \
  --action allow --src-ip-ranges '*' --quiet \
  || warn "Could not update default rule to allow; check policy default action in Console (must allow all)."

RULE_OK=""
if gcloud compute security-policies rules describe 1000 \
     --project="$PROJECT_ID" --security-policy protect-apigee >/tmp/gsp349_rule.txt 2>/dev/null; then
  echo "Rule priority 1000 already exists:"
  cat /tmp/gsp349_rule.txt
  if grep -qi 'rce' /tmp/gsp349_rule.txt; then
    RULE_OK=1
  else
    echo "Existing rule 1000 is not an RCE rule; updating it..."
    gcloud compute security-policies rules update 1000 \
      --project="$PROJECT_ID" --security-policy protect-apigee \
      --expression "evaluatePreconfiguredExpr('rce-stable')" \
      --action deny-403 --quiet && RULE_OK=1 || true
  fi
fi
if [ -z "$RULE_OK" ]; then
  # Lab wording: stable version of the RCE rule. rce-stable is the name the
  # checker historically expects; fall back to the CRS v4.22 name if the
  # old expression is rejected by current Cloud Armor.
  if gcloud compute security-policies rules create 1000 \
       --project="$PROJECT_ID" --security-policy protect-apigee \
       --expression "evaluatePreconfiguredExpr('rce-stable')" \
       --action deny-403 \
       --description "Block remote code execution" --quiet; then
    RULE_OK=1; echo "Created RCE rule with evaluatePreconfiguredExpr('rce-stable')."
  else
    warn "rce-stable expression rejected; trying evaluatePreconfiguredWaf('rce-v422-stable')..."
    gcloud compute security-policies rules create 1000 \
      --project="$PROJECT_ID" --security-policy protect-apigee \
      --expression "evaluatePreconfiguredWaf('rce-v422-stable')" \
      --action deny-403 \
      --description "Block remote code execution" --quiet
    RULE_OK=1; echo "Created RCE rule with rce-v422-stable. NOTE: if Task 4 check fails on rule name, tell the assistant which expression was used."
  fi
fi

if [ -n "$BACKEND_SERVICE" ]; then
  gcloud compute backend-services update "$BACKEND_SERVICE" \
    --project="$PROJECT_ID" --global \
    --security-policy protect-apigee --quiet
  echo "Attached protect-apigee to backend service $BACKEND_SERVICE."
else
  warn "No backend service found - Task 2 wizard probably not finished. Finish Task 2, then re-run this script to attach the policy."
fi

# Optional live test via eval-group nip.io hostname
CODE="$(api GET "/envgroups/eval-group")"
EVAL_HOST="$(python3 - "$RESP_FILE" <<'PY' 2>/dev/null || true
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    for h in d.get("hostnames", []):
        if "nip.io" in h:
            print(h); break
except Exception:
    pass
PY
)"
if [ -n "$EVAL_HOST" ]; then
  echo "eval-group hostname: $EVAL_HOST"
  echo "Testing hello-world (Cloud Armor can take a few minutes to propagate):"
  curl -si "https://$EVAL_HOST/hello-world" | head -n 5 || true
  echo "Testing RCE pattern (expect 403 once propagated; not required for the check):"
  curl -si "https://$EVAL_HOST/hello-world?doc=/bin/ls" | head -n 5 || true
else
  echo "No nip.io hostname found on eval-group yet (Task 2 wizard sets it)."
fi
check_marker "Task 4 - Create and attach the Cloud Armor policy"

# ---------- Task 5: attach staging to instance ----------
require_instance
step "Task 5: attach staging environment to $INSTANCE_NAME"
CODE="$(api GET "/instances/$INSTANCE_NAME/attachments")"
if [ "$CODE" = "200" ] && grep -q '"staging"' "$RESP_FILE"; then
  echo "staging is already attached to $INSTANCE_NAME."
else
  CODE="$(api POST "/instances/$INSTANCE_NAME/attachments" '{"environment":"staging"}')"
  echo "Create instance attachment -> HTTP $CODE"; show_resp
  OP_NAME="$(json_get "$RESP_FILE" name)"
  if [ -n "$OP_NAME" ]; then
    echo "Operation: $OP_NAME"
    for i in $(seq 1 60); do
      # Operation resource: organizations/{org}/operations/{id}
      OP_PATH="/${OP_NAME#organizations/$PROJECT_ID/}"
      CODE_OP="$(api GET "$OP_PATH")"
      OP_DONE="$(json_get "$RESP_FILE" done)"
      OP_ERR="$(json_get "$RESP_FILE" error)"
      echo "  Attachment operation poll $i: http=$CODE_OP done=${OP_DONE:-?} ${OP_ERR:+error=$OP_ERR}"
      [ "$OP_DONE" = "True" ] || [ "$OP_DONE" = "true" ] && break
      sleep 20
    done
  fi
  for i in $(seq 1 45); do
    CODE="$(api GET "/instances/$INSTANCE_NAME/attachments")"
    if [ "$CODE" = "200" ] && grep -q '"staging"' "$RESP_FILE"; then
      echo "staging attachment is now listed on $INSTANCE_NAME."
      break
    fi
    echo "  Attachment list poll $i: staging not listed yet, waiting 20s (attachment can take several minutes)..."
    sleep 20
  done
fi
check_marker "Task 5 - Attach the environment to the runtime instance"

step "Done - summary"
echo "Task 1 staging + staging-group (staging.example.com): verify above, then Check."
echo "Task 2 access routing wizard (api-subnet + nip.io): manual, then Check."
echo "Task 3 NAT apigee-nat-ip state=${NAT_STATE:-?} ip=${NAT_IP:-?}: then Check."
echo "Task 4 protect-apigee on backend ${BACKEND_SERVICE:-?}: then Check."
echo "Task 5 staging attached to $INSTANCE_NAME: wait a few minutes if needed, then Check."
echo "Re-running this script is safe (idempotent) if any check is not green yet."
