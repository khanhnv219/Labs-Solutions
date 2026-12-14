#!/bin/bash
# GSP322 - Build a Secure Google Cloud Network: Challenge Lab
# Course: Build a Secure Google Cloud Network (course_templates/654)
# Lab page: https://www.skills.google/focuses/12068
#           (Manual Last Updated November 7, 2026; Lab Last Tested November 7, 2026)
# Version marker: fix1-2026-12-14
#
# Task 1: remove the overly permissive firewall rules on acme-vpc
# Task 2: start the bastion host instance (it must have no public IP)
# Task 3: firewall rule allowing SSH (tcp/22) from the IAP service
#         (35.235.240.0/20), enabled on bastion via the Task 3 network tag
# Task 4: firewall rule allowing HTTP (tcp/80) from any address, enabled on
#         juice-shop via the Task 4 network tag
# Task 5: firewall rule allowing SSH (tcp/22) from the acme-mgmt-subnet
#         network address, enabled on juice-shop via the Task 5 network tag
# Task 6: SSH to bastion via IAP, then SSH from bastion to juice-shop
#
# The three network tags are randomised per lab instance (they are printed in
# the Task 3/4/5 text of your lab panel and cannot be detected from the
# environment), so the script prompts for them with read -p unless you export
# IAP_NET_TAG / HTTP_NET_TAG / INT_NET_TAG first. Everything else is detected
# at run time: Project ID from gcloud config, instance zones from the
# instance list, and the acme-mgmt-subnet CIDR from the subnet list.
# Reruns are resume-safe: existing correct rules/tags are verified and
# skipped, mismatched rules are updated in place, nothing healthy is deleted.

MARKER="fix1-2026-12-14"
set -uo pipefail

# ---------- fixed values from the current lab text ----------
VPC_NAME="acme-vpc"
MGMT_SUBNET_NAME="acme-mgmt-subnet"
BASTION_NAME="bastion"
JUICE_NAME="juice-shop"
IAP_SOURCE_RANGE="35.235.240.0/20"
FW_SSH_IAP="ssh-ingress"
FW_HTTP="http-ingress"
FW_SSH_INTERNAL="internal-ssh-ingress"

# ---------- poll tuning (overridable for tests) ----------
POLL_INTERVAL="${POLL_INTERVAL:-15}"
RUNNING_TIMEOUT="${RUNNING_TIMEOUT:-300}"
HTTP_TIMEOUT="${HTTP_TIMEOUT:-300}"
SSH_TIMEOUT="${SSH_TIMEOUT:-420}"

PROJECT_ID=""
BASTION_ZONE=""
JUICE_ZONE=""
MGMT_SUBNET_CIDR=""
MGMT_SUBNET_REGION=""
IAP_TAG=""
HTTP_TAG=""
INT_TAG=""
LAST_HTTP_CODE="000"
LAST_HTTP_BODY=""
LAST_SSH_OUTPUT=""

log()  { echo "[gsp322 $MARKER] $*"; }
warn() { echo "[gsp322 $MARKER] WARNING: $*" >&2; }
die()  { echo "[gsp322 $MARKER] ERROR: $*" >&2; exit 1; }

# ---------- CLI capability checks + REST fallback ----------
have_compute_subcommand() { # have_compute_subcommand <words...>
  gcloud compute "$@" --help >/dev/null 2>&1
}

rest_request() { # rest_request <method> <url> [json-body]
  local method="$1" url="$2" body="${3:-}" token
  token="$(gcloud auth print-access-token 2>/dev/null)" || return 1
  if [[ -n "$body" ]]; then
    curl -sS -m 60 -X "$method" "$url" \
      -H "Authorization: Bearer $token" -H "Content-Type: application/json" -d "$body"
  else
    curl -sS -m 60 -X "$method" "$url" -H "Authorization: Bearer $token"
  fi
}

verify_cli_surface() {
  local missing=0 sub
  for sub in "instances list" "instances describe" "instances start" \
             "instances add-tags" "instances add-metadata" \
             "instances delete-access-config" "instances get-serial-port-output" \
             "networks list" "networks subnets list" \
             "firewall-rules list" "firewall-rules describe" \
             "firewall-rules create" "firewall-rules delete" "ssh" "scp"; do
    # shellcheck disable=SC2086
    if have_compute_subcommand $sub; then
      log "CLI check OK: gcloud compute $sub"
    else
      warn "CLI check MISSING: gcloud compute $sub (REST fallback will be used where available)"
      missing=1
    fi
  done
  if have_compute_subcommand firewall-rules update; then
    log "CLI check OK: gcloud compute firewall-rules update (mismatched rules are updated in place)"
  else
    warn "gcloud compute firewall-rules update missing - mismatched rules will use the REST PATCH fallback"
  fi
  [[ "$missing" == "0" ]] || warn "Some gcloud compute subcommands are missing in this CLI version; continuing with fallbacks."
}

# ---------- project + API ----------
detect_project() {
  PROJECT_ID="$(gcloud config get-value project 2>/dev/null || true)"
  [[ "$PROJECT_ID" == "(unset)" ]] && PROJECT_ID=""
  if [[ -z "$PROJECT_ID" ]]; then
    PROJECT_ID="${DEVSHELL_PROJECT_ID:-${GOOGLE_CLOUD_PROJECT:-}}"
  fi
  if [[ -z "$PROJECT_ID" ]]; then
    local tries=0
    while [[ -z "$PROJECT_ID" && "$tries" -lt 3 ]]; do
      read -r -p "Project ID could not be auto-detected. Copy it from your lab panel: " PROJECT_ID
      [[ "$PROJECT_ID" =~ ^[a-z][a-z0-9-]{4,28}[a-z0-9]$ ]] || { warn "That does not look like a project ID."; PROJECT_ID=""; }
      tries=$((tries+1))
    done
  fi
  [[ -n "$PROJECT_ID" ]] || die "No Project ID. Set it with: gcloud config set project <PROJECT_ID>"
  gcloud config set project "$PROJECT_ID" >/dev/null 2>&1 || true
  log "Project ID (auto-detected): $PROJECT_ID"
}

check_api() { # check_api <service>
  local svc="$1" enabled
  enabled="$(gcloud services list --enabled --project="$PROJECT_ID" \
    --filter="config.name=$svc" --format='value(config.name)' 2>/dev/null || true)"
  if [[ -n "$enabled" ]]; then
    log "API already enabled: $svc"
    return 0
  fi
  log "API $svc not listed as enabled - trying to enable it (check-first)..."
  if gcloud services enable "$svc" --project="$PROJECT_ID" >/dev/null 2>&1; then
    log "API enabled: $svc"
  else
    warn "Could not enable $svc (lab student accounts often lack this permission). Continuing - the API usually already works."
  fi
}

# ---------- runtime inventory ----------
instance_zone() { # instance_zone <name>
  gcloud compute instances list --project="$PROJECT_ID" \
    --filter="name=$1" --format='value(zone.basename())' 2>/dev/null | head -n 1
}

inventory() {
  log "Listing instances in $PROJECT_ID (runtime inventory before any change):"
  gcloud compute instances list --project="$PROJECT_ID" \
    --format='table(name,zone.basename(),status,networkInterfaces[0].network.basename(),networkInterfaces[0].networkIP)' 2>/dev/null \
    || die "Could not list instances. Wrong project, or Compute API not ready?"
  BASTION_ZONE="$(instance_zone "$BASTION_NAME")"
  JUICE_ZONE="$(instance_zone "$JUICE_NAME")"
  [[ -n "$BASTION_ZONE" ]] || die "Instance '$BASTION_NAME' not found. The lab pre-provisions it - check you are in the lab project ($PROJECT_ID)."
  [[ -n "$JUICE_ZONE" ]] || die "Instance '$JUICE_NAME' not found. The lab pre-provisions it - check you are in the lab project ($PROJECT_ID)."
  log "Detected: $BASTION_NAME in zone $BASTION_ZONE; $JUICE_NAME in zone $JUICE_ZONE"

  log "Listing networks:"
  gcloud compute networks list --project="$PROJECT_ID" --format='table(name,subnetMode)' 2>/dev/null || true
  if ! gcloud compute networks describe "$VPC_NAME" --project="$PROJECT_ID" >/dev/null 2>&1; then
    die "Network '$VPC_NAME' not found. Networks present are listed above - the lab should pre-provision $VPC_NAME."
  fi
  log "Validated pre-provisioned network: $VPC_NAME"

  log "Listing subnets of $VPC_NAME:"
  gcloud compute networks subnets list --project="$PROJECT_ID" \
    --filter="network.basename()=$VPC_NAME" \
    --format='table(name,region.basename(),ipCidrRange)' 2>/dev/null || true
  MGMT_SUBNET_CIDR="$(gcloud compute networks subnets list --project="$PROJECT_ID" \
    --filter="network.basename()=$VPC_NAME AND name=$MGMT_SUBNET_NAME" \
    --format='value(ipCidrRange)' 2>/dev/null | head -n 1)"
  MGMT_SUBNET_REGION="$(gcloud compute networks subnets list --project="$PROJECT_ID" \
    --filter="network.basename()=$VPC_NAME AND name=$MGMT_SUBNET_NAME" \
    --format='value(region.basename())' 2>/dev/null | head -n 1)"
  if [[ -z "$MGMT_SUBNET_CIDR" ]]; then
    local candidates count chosen
    candidates="$(gcloud compute networks subnets list --project="$PROJECT_ID" \
      --filter="network.basename()=$VPC_NAME" --format='value(name)' 2>/dev/null)"
    count="$(printf '%s\n' "$candidates" | grep -c . || true)"
    if [[ "$count" == "1" ]]; then
      MGMT_SUBNET_NAME="$(printf '%s\n' "$candidates" | head -n 1)"
      warn "Subnet acme-mgmt-subnet not found; using the only subnet on $VPC_NAME: $MGMT_SUBNET_NAME"
    elif [[ "$count" -gt 1 ]]; then
      warn "Subnet acme-mgmt-subnet not found and $VPC_NAME has several subnets:"
      printf '%s\n' "$candidates" | sed 's/^/  candidate subnet: /'
      local tries=0
      chosen=""
      while [[ -z "$chosen" && "$tries" -lt 3 ]]; do
        read -r -p "Type the management subnet name (the one the bastion is in, from the list above): " chosen
        printf '%s\n' "$candidates" | grep -qx "$chosen" || { warn "'$chosen' is not in the subnet list."; chosen=""; }
        tries=$((tries+1))
      done
      [[ -n "$chosen" ]] || die "No valid management subnet chosen."
      MGMT_SUBNET_NAME="$chosen"
    else
      die "No subnets found on $VPC_NAME. The lab should pre-provision $MGMT_SUBNET_NAME."
    fi
    MGMT_SUBNET_CIDR="$(gcloud compute networks subnets list --project="$PROJECT_ID" \
      --filter="network.basename()=$VPC_NAME AND name=$MGMT_SUBNET_NAME" \
      --format='value(ipCidrRange)' 2>/dev/null | head -n 1)"
    MGMT_SUBNET_REGION="$(gcloud compute networks subnets list --project="$PROJECT_ID" \
      --filter="network.basename()=$VPC_NAME AND name=$MGMT_SUBNET_NAME" \
      --format='value(region.basename())' 2>/dev/null | head -n 1)"
  fi
  [[ -n "$MGMT_SUBNET_CIDR" ]] || die "Could not read the CIDR of subnet $MGMT_SUBNET_NAME."
  log "Validated management subnet: $MGMT_SUBNET_NAME ($MGMT_SUBNET_CIDR, region $MGMT_SUBNET_REGION) - Task 5 will use this detected CIDR as the SSH source range."
}

# ---------- per-instance network tags (prompt only these) ----------
valid_tag() { [[ "$1" =~ ^[a-z][a-z0-9-]{0,62}$ ]]; }

prompt_tag() { # prompt_tag <env-value> <task-label> <varname>
  local preset="$1" label="$2" varname="$3" value="" tries=0
  if [[ -n "$preset" ]]; then
    valid_tag "$preset" || die "Pre-set $varname='$preset' is not a valid network tag (lowercase letters, numbers, hyphens; starts with a letter)."
    log "Using pre-set $varname from the environment: $preset"
    printf -v "$varname" '%s' "$preset"
    return 0
  fi
  while [[ -z "$value" && "$tries" -lt 3 ]]; do
    read -r -p "Copy the network tag from your lab panel $label exactly (it is randomised per lab instance): " value
    if ! valid_tag "$value"; then
      warn "That is not a valid network tag shape (e.g. allow-ssh-iap-ingress-ql-595). Copy it character for character."
      value=""
    fi
    tries=$((tries+1))
  done
  [[ -n "$value" ]] || die "No valid tag given for $label. Rerun and copy the tag from the task text, or export $varname first."
  printf -v "$varname" '%s' "$value"
}

collect_tags() {
  prompt_tag "${IAP_NET_TAG:-}" "Task 3 (SSH from IAP to bastion)" IAP_TAG
  prompt_tag "${HTTP_NET_TAG:-}" "Task 4 (HTTP to juice-shop)" HTTP_TAG
  prompt_tag "${INT_NET_TAG:-}" "Task 5 (SSH from bastion subnet to juice-shop)" INT_TAG
  if [[ "$IAP_TAG" == "$HTTP_TAG" || "$IAP_TAG" == "$INT_TAG" || "$HTTP_TAG" == "$INT_TAG" ]]; then
    die "The three tags must be different. Got IAP=$IAP_TAG HTTP=$HTTP_TAG INT=$INT_TAG - re-copy them from Tasks 3, 4 and 5."
  fi
  log "Network tags for this lab instance: IAP=$IAP_TAG HTTP=$HTTP_TAG INTERNAL=$INT_TAG"
}

# ---------- probes (overridden by the mock test) ----------
fetch_instance_status() { # fetch_instance_status <name> <zone>
  gcloud compute instances describe "$1" --zone="$2" --project="$PROJECT_ID" \
    --format='value(status)' 2>/dev/null || echo "UNKNOWN"
}

http_probe() { # http_probe <ip> ; sets LAST_HTTP_CODE / LAST_HTTP_BODY
  local ip="$1" out
  out="$(curl -sS -m 10 -w $'\n%{http_code}' "http://$ip/" 2>/dev/null || true)"
  LAST_HTTP_CODE="$(printf '%s' "$out" | tail -n 1)"
  LAST_HTTP_BODY="$(printf '%s' "$out" | sed '$d' | head -c 300)"
  [[ "$LAST_HTTP_CODE" =~ ^[0-9]{3}$ ]] || LAST_HTTP_CODE="000"
}

ssh_probe_bastion() { # returns 0 when SSH via IAP to bastion works
  LAST_SSH_OUTPUT="$(gcloud compute ssh "$BASTION_NAME" --zone="$BASTION_ZONE" \
    --project="$PROJECT_ID" --tunnel-through-iap --quiet \
    --command="echo BASTION_OK" 2>&1)" && printf '%s' "$LAST_SSH_OUTPUT" | grep -q BASTION_OK
}

ssh_probe_juice_via_bastion() { # returns 0 when bastion can SSH to juice-shop
  LAST_SSH_OUTPUT="$(gcloud compute ssh "$BASTION_NAME" --zone="$BASTION_ZONE" \
    --project="$PROJECT_ID" --tunnel-through-iap --quiet \
    --command="gcloud compute ssh $JUICE_NAME --internal-ip --zone=$JUICE_ZONE --quiet --command='echo JUICE_OK'" 2>&1)" \
    && printf '%s' "$LAST_SSH_OUTPUT" | grep -q JUICE_OK
}

# ---------- bounded polls with diagnostics ----------
poll_instance_running() { # poll_instance_running <name> <zone>
  local name="$1" zone="$2" start now status
  start="$(date +%s)"
  while :; do
    status="$(fetch_instance_status "$name" "$zone")"
    now="$(date +%s)"
    log "Instance $name status: $status (elapsed $((now-start))s / ${RUNNING_TIMEOUT}s)"
    [[ "$status" == "RUNNING" ]] && return 0
    if [[ "$status" == "TERMINATED" || "$status" == "STOPPED" ]]; then
      log "Instance $name is $status - starting it..."
      gcloud compute instances start "$name" --zone="$zone" --project="$PROJECT_ID" --quiet \
        || warn "Start command for $name returned an error; will keep polling."
    fi
    if [[ $((now-start)) -ge "$RUNNING_TIMEOUT" ]]; then
      warn "Timeout waiting for $name to reach RUNNING. Diagnostics:"
      gcloud compute instances describe "$name" --zone="$zone" --project="$PROJECT_ID" \
        --format='yaml(status,statusMessage,networkInterfaces[0].networkIP,networkInterfaces[0].accessConfigs)' 2>/dev/null | sed 's/^/  /' || true
      gcloud compute instances get-serial-port-output "$name" --zone="$zone" --project="$PROJECT_ID" 2>/dev/null | tail -n 20 | sed 's/^/  serial: /' || true
      return 1
    fi
    sleep "$POLL_INTERVAL"
  done
}

poll_http_juice() { # poll_http_juice <ip>
  local ip="$1" start now
  start="$(date +%s)"
  while :; do
    http_probe "$ip"
    now="$(date +%s)"
    log "HTTP probe http://$ip/ -> $LAST_HTTP_CODE (elapsed $((now-start))s / ${HTTP_TIMEOUT}s)"
    if [[ "$LAST_HTTP_CODE" == "200" ]]; then
      log "juice-shop is serving HTTP 200. Body starts: $(printf '%s' "$LAST_HTTP_BODY" | head -c 120)"
      return 0
    fi
    if [[ $((now-start)) -ge "$HTTP_TIMEOUT" ]]; then
      warn "Timeout waiting for juice-shop HTTP 200. Diagnostics:"
      warn "  last HTTP code: $LAST_HTTP_CODE; body snippet: $(printf '%s' "$LAST_HTTP_BODY" | head -c 200)"
      gcloud compute firewall-rules list --project="$PROJECT_ID" \
        --filter="network.basename()=$VPC_NAME" \
        --format='table(name,sourceRanges.list(),allowed[].map().firewall_rule().list(),targetTags.list())' 2>/dev/null | sed 's/^/  /' || true
      gcloud compute instances describe "$JUICE_NAME" --zone="$JUICE_ZONE" --project="$PROJECT_ID" \
        --format='yaml(status,tags.items,networkInterfaces[0].accessConfigs[0].natIP)' 2>/dev/null | sed 's/^/  /' || true
      gcloud compute instances get-serial-port-output "$JUICE_NAME" --zone="$JUICE_ZONE" --project="$PROJECT_ID" 2>/dev/null | tail -n 20 | sed 's/^/  serial: /' || true
      return 1
    fi
    sleep "$POLL_INTERVAL"
  done
}

poll_ssh_path() {
  local start now
  start="$(date +%s)"
  while :; do
    now="$(date +%s)"
    if ssh_probe_bastion; then
      log "SSH via IAP to bastion works (elapsed $((now-start))s)."
      if ssh_probe_juice_via_bastion; then
        log "SSH from bastion to juice-shop works. Task 6 path verified end to end."
        return 0
      fi
      warn "Bastion reachable, but bastion -> juice-shop SSH not yet working. Last output: $(printf '%s' "$LAST_SSH_OUTPUT" | tail -n 3)"
    else
      warn "SSH via IAP to bastion not yet working. Last output: $(printf '%s' "$LAST_SSH_OUTPUT" | tail -n 3)"
    fi
    if [[ $((now-start)) -ge "$SSH_TIMEOUT" ]]; then
      warn "Timeout waiting for the SSH path. Diagnostics:"
      gcloud compute firewall-rules list --project="$PROJECT_ID" \
        --filter="network.basename()=$VPC_NAME" \
        --format='table(name,disabled,sourceRanges.list(),allowed[].map().firewall_rule().list(),targetTags.list())' 2>/dev/null | sed 's/^/  /' || true
      gcloud compute instances describe "$BASTION_NAME" --zone="$BASTION_ZONE" --project="$PROJECT_ID" \
        --format='yaml(status,tags.items,networkInterfaces[0].accessConfigs)' 2>/dev/null | sed 's/^/  bastion: /' || true
      gcloud compute instances describe "$JUICE_NAME" --zone="$JUICE_ZONE" --project="$PROJECT_ID" \
        --format='yaml(status,tags.items,networkInterfaces[0].networkIP)' 2>/dev/null | sed 's/^/  juice-shop: /' || true
      warn "Hint from the lab text: retry the IAP connection with the --troubleshoot flag, e.g. gcloud compute ssh $BASTION_NAME --zone=$BASTION_ZONE --tunnel-through-iap --troubleshoot"
      return 1
    fi
    sleep "$POLL_INTERVAL"
  done
}

# ---------- Task 1: remove overly permissive rules ----------
task1_remove_permissive() {
  log "=== Task 1: remove overly permissive firewall rules on $VPC_NAME ==="
  log "Current firewall rules on $VPC_NAME:"
  gcloud compute firewall-rules list --project="$PROJECT_ID" \
    --filter="network.basename()=$VPC_NAME" \
    --format='table(name,disabled,sourceRanges.list(),allowed[].map().firewall_rule().list(),targetTags.list())' 2>/dev/null || true

  local to_delete=""
  if command -v python3 >/dev/null 2>&1; then
    to_delete="$(gcloud compute firewall-rules list --project="$PROJECT_ID" \
      --filter="network.basename()=$VPC_NAME" --format=json 2>/dev/null | python3 -c '
import json, sys
try:
    rules = json.load(sys.stdin)
except Exception:
    rules = []
ours = {"ssh-ingress", "http-ingress", "internal-ssh-ingress"}
for r in rules:
    name = r.get("name", "")
    if name in ours:
        continue
    if r.get("direction", "INGRESS") != "INGRESS":
        continue
    sources = r.get("sourceRanges") or []
    if "0.0.0.0/0" not in sources and "::/0" not in sources:
        continue
    for a in r.get("allowed") or []:
        proto = (a.get("IPProtocol") or "").lower()
        ports = a.get("ports") or []
        if proto == "all" or (proto == "tcp" and (not ports or "22" in ports)):
            print(name)
            break
' 2>/dev/null || true)"
  else
    warn "python3 not found - falling back to deleting the known overly permissive rule name only."
    if gcloud compute firewall-rules describe open-access --project="$PROJECT_ID" >/dev/null 2>&1; then
      to_delete="open-access"
    fi
  fi

  if [[ -z "$to_delete" ]]; then
    log "No overly permissive ingress rules found (nothing allows tcp/22 or all protocols from 0.0.0.0/0). Task 1 already satisfied - skipping deletes."
  else
    local rule
    while IFS= read -r rule; do
      [[ -n "$rule" ]] || continue
      log "Deleting overly permissive rule: $rule"
      gcloud compute firewall-rules delete "$rule" --project="$PROJECT_ID" --quiet \
        || warn "Delete of $rule failed; check it manually in VPC network > Firewall."
    done <<< "$to_delete"
  fi
  log "Read-back - firewall rules on $VPC_NAME after Task 1:"
  gcloud compute firewall-rules list --project="$PROJECT_ID" \
    --filter="network.basename()=$VPC_NAME" --format='value(name)' 2>/dev/null | sed 's/^/  rule: /' || true
}

# ---------- Task 2: start bastion, no public IP ----------
task2_start_bastion() {
  log "=== Task 2: start the bastion host (no public IP) ==="
  poll_instance_running "$BASTION_NAME" "$BASTION_ZONE" \
    || die "Bastion did not reach RUNNING. See diagnostics above, then rerun (resume-safe)."

  local nat_ip ac_name nic_name
  nat_ip="$(gcloud compute instances describe "$BASTION_NAME" --zone="$BASTION_ZONE" --project="$PROJECT_ID" \
    --format='value(networkInterfaces[0].accessConfigs[0].natIP)' 2>/dev/null || true)"
  if [[ -n "$nat_ip" ]]; then
    ac_name="$(gcloud compute instances describe "$BASTION_NAME" --zone="$BASTION_ZONE" --project="$PROJECT_ID" \
      --format='value(networkInterfaces[0].accessConfigs[0].name)' 2>/dev/null || true)"
    nic_name="$(gcloud compute instances describe "$BASTION_NAME" --zone="$BASTION_ZONE" --project="$PROJECT_ID" \
      --format='value(networkInterfaces[0].name)' 2>/dev/null || true)"
    warn "Bastion has a public IP ($nat_ip) - the lab requires none. Removing access config '$ac_name' on interface '$nic_name'..."
    gcloud compute instances delete-access-config "$BASTION_NAME" --zone="$BASTION_ZONE" --project="$PROJECT_ID" \
      --access-config-name="$ac_name" --network-interface="$nic_name" --quiet \
      || die "Could not remove the bastion public IP. Remove it in Compute Engine > bastion > Edit > Network interfaces."
  else
    log "Bastion has no public IP - as required."
  fi
  gcloud compute instances describe "$BASTION_NAME" --zone="$BASTION_ZONE" --project="$PROJECT_ID" \
    --format='value(name,status,networkInterfaces[0].networkIP)' 2>/dev/null | sed 's/^/  read-back bastion: /' || true

  poll_instance_running "$JUICE_NAME" "$JUICE_ZONE" \
    || die "juice-shop did not reach RUNNING. See diagnostics above, then rerun (resume-safe)."
}

# ---------- Tasks 3-5: firewall rules + tags ----------
fw_matches() { # fw_matches <name> <allow tcp:port> <source> <tag>
  local name="$1" allow="$2" source="$3" tag="$4" json
  json="$(gcloud compute firewall-rules describe "$name" --project="$PROJECT_ID" --format=json 2>/dev/null)" || return 1
  printf '%s' "$json" | python3 -c '
import json, sys
allow, source, tag = sys.argv[1], sys.argv[2], sys.argv[3]
proto, _, port = allow.partition(":")
try:
    r = json.load(sys.stdin)
except Exception:
    sys.exit(1)
if r.get("disabled"):
    sys.exit(1)
if source not in (r.get("sourceRanges") or []):
    sys.exit(1)
if tag not in (r.get("targetTags") or []):
    sys.exit(1)
ok = False
for a in r.get("allowed") or []:
    if (a.get("IPProtocol") or "").lower() == proto and port in (a.get("ports") or []):
        ok = True
sys.exit(0 if ok else 1)
' "$allow" "$source" "$tag" 2>/dev/null
}

ensure_fw() { # ensure_fw <name> <allow> <source> <tag> <label>
  local name="$1" allow="$2" source="$3" tag="$4" label="$5"
  if gcloud compute firewall-rules describe "$name" --project="$PROJECT_ID" >/dev/null 2>&1; then
    if command -v python3 >/dev/null 2>&1 && fw_matches "$name" "$allow" "$source" "$tag"; then
      log "$label: firewall rule $name already matches (allow $allow from $source, tag $tag) - skipping."
    elif have_compute_subcommand firewall-rules update; then
      log "$label: firewall rule $name exists but differs - updating via CLI route: gcloud compute firewall-rules update"
      gcloud compute firewall-rules update "$name" --project="$PROJECT_ID" \
        --allow="$allow" --source-ranges="$source" --target-tags="$tag" \
        || die "Failed to update firewall rule $name."
    else
      warn "$label: firewall-rules update missing in this CLI - using REST PATCH fallback for $name."
      local fp
      fp="$(rest_request GET "https://compute.googleapis.com/compute/v1/projects/$PROJECT_ID/global/firewalls/$name" 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("fingerprint",""))' 2>/dev/null || true)"
      local proto="${allow%%:*}" port="${allow##*:}"
      rest_request PATCH "https://compute.googleapis.com/compute/v1/projects/$PROJECT_ID/global/firewalls/$name" \
        "{\"fingerprint\":\"$fp\",\"allowed\":[{\"IPProtocol\":\"$proto\",\"ports\":[\"$port\"]}],\"sourceRanges\":[\"$source\"],\"targetTags\":[\"$tag\"],\"disabled\":false}" >/dev/null \
        || die "REST PATCH failed for firewall rule $name."
    fi
  else
    if have_compute_subcommand firewall-rules create; then
      log "$label: creating firewall rule $name via CLI route: gcloud compute firewall-rules create (allow $allow from $source, tag $tag, network $VPC_NAME)"
      gcloud compute firewall-rules create "$name" --project="$PROJECT_ID" \
        --network="$VPC_NAME" --direction=INGRESS --action=ALLOW --priority=1000 \
        --allow="$allow" --source-ranges="$source" --target-tags="$tag" \
        || die "Failed to create firewall rule $name."
    else
      warn "$label: firewall-rules create missing in this CLI - using REST fallback: POST global/firewalls"
      local proto="${allow%%:*}" port="${allow##*:}"
      rest_request POST "https://compute.googleapis.com/compute/v1/projects/$PROJECT_ID/global/firewalls" \
        "{\"name\":\"$name\",\"network\":\"projects/$PROJECT_ID/global/networks/$VPC_NAME\",\"direction\":\"INGRESS\",\"priority\":1000,\"allowed\":[{\"IPProtocol\":\"$proto\",\"ports\":[\"$port\"]}],\"sourceRanges\":[\"$source\"],\"targetTags\":[\"$tag\"]}" >/dev/null \
        || die "REST create failed for firewall rule $name."
    fi
  fi
  gcloud compute firewall-rules describe "$name" --project="$PROJECT_ID" \
    --format='value(name,sourceRanges.list(),allowed[].map().firewall_rule().list(),targetTags.list())' 2>/dev/null \
    | sed "s/^/  read-back $name: /" || true
}

ensure_tag() { # ensure_tag <instance> <zone> <tag>
  local inst="$1" zone="$2" tag="$3" tags
  tags="$(gcloud compute instances describe "$inst" --zone="$zone" --project="$PROJECT_ID" \
    --format='value(tags.items.list())' 2>/dev/null || true)"
  if printf '%s' "$tags" | tr ',' '\n' | grep -qx "$tag"; then
    log "Instance $inst already has tag $tag - skipping."
  else
    log "Adding tag $tag to $inst..."
    gcloud compute instances add-tags "$inst" --zone="$zone" --project="$PROJECT_ID" --tags="$tag" \
      || die "Failed to add tag $tag to $inst."
  fi
  gcloud compute instances describe "$inst" --zone="$zone" --project="$PROJECT_ID" \
    --format='value(name,tags.items.list())' 2>/dev/null | sed 's/^/  read-back tags: /' || true
}

task345_rules() {
  log "=== Task 3: SSH from IAP to bastion (tag $IAP_TAG) ==="
  ensure_fw "$FW_SSH_IAP" "tcp:22" "$IAP_SOURCE_RANGE" "$IAP_TAG" "Task 3"
  ensure_tag "$BASTION_NAME" "$BASTION_ZONE" "$IAP_TAG"

  log "=== Task 4: HTTP to juice-shop (tag $HTTP_TAG) ==="
  ensure_fw "$FW_HTTP" "tcp:80" "0.0.0.0/0" "$HTTP_TAG" "Task 4"
  ensure_tag "$JUICE_NAME" "$JUICE_ZONE" "$HTTP_TAG"

  log "=== Task 5: SSH from $MGMT_SUBNET_NAME ($MGMT_SUBNET_CIDR) to juice-shop (tag $INT_TAG) ==="
  ensure_fw "$FW_SSH_INTERNAL" "tcp:22" "$MGMT_SUBNET_CIDR" "$INT_TAG" "Task 5"
  ensure_tag "$JUICE_NAME" "$JUICE_ZONE" "$INT_TAG"
}

# ---------- Task 6: SSH path + HTTP verification ----------
task6_verify() {
  log "=== Task 6: SSH to bastion via IAP, then to juice-shop; verify HTTP ==="
  local juice_ip
  juice_ip="$(gcloud compute instances describe "$JUICE_NAME" --zone="$JUICE_ZONE" --project="$PROJECT_ID" \
    --format='value(networkInterfaces[0].accessConfigs[0].natIP)' 2>/dev/null || true)"
  if [[ -n "$juice_ip" ]]; then
    poll_http_juice "$juice_ip" \
      || die "juice-shop HTTP check failed. See diagnostics above; fix and rerun (resume-safe)."
  else
    warn "juice-shop has no external IP yet - skipping the HTTP poll; the SSH path check below still runs."
  fi

  if poll_ssh_path; then
    return 0
  fi

  warn "The gcloud-on-bastion SSH route did not succeed. Trying the key-based fallback: generate a key on bastion, register it on juice-shop, then SSH bastion -> juice-shop."
  local bastion_user juice_internal pubkey existing_keys
  bastion_user="$(gcloud compute ssh "$BASTION_NAME" --zone="$BASTION_ZONE" --project="$PROJECT_ID" \
    --tunnel-through-iap --quiet --command='whoami' 2>/dev/null | tail -n 1)"
  juice_internal="$(gcloud compute instances describe "$JUICE_NAME" --zone="$JUICE_ZONE" --project="$PROJECT_ID" \
    --format='value(networkInterfaces[0].networkIP)' 2>/dev/null || true)"
  if [[ -z "$bastion_user" || -z "$juice_internal" ]]; then
    die "SSH path failed and the fallback could not read the bastion user / juice-shop internal IP. See diagnostics above; try the lab hint: gcloud compute ssh $BASTION_NAME --zone=$BASTION_ZONE --tunnel-through-iap --troubleshoot"
  fi
  pubkey="$(gcloud compute ssh "$BASTION_NAME" --zone="$BASTION_ZONE" --project="$PROJECT_ID" \
    --tunnel-through-iap --quiet \
    --command='test -f ~/.ssh/gsp322_key || ssh-keygen -t ed25519 -N "" -f ~/.ssh/gsp322_key >/dev/null 2>&1; cat ~/.ssh/gsp322_key.pub' 2>/dev/null | grep -E '^ssh-' | tail -n 1)"
  [[ -n "$pubkey" ]] || die "Fallback failed: could not get a public key from bastion."
  existing_keys="$(gcloud compute instances describe "$JUICE_NAME" --zone="$JUICE_ZONE" --project="$PROJECT_ID" \
    --format='value(metadata.items[ssh-keys])' 2>/dev/null || true)"
  if printf '%s' "$existing_keys" | grep -qF "$pubkey"; then
    log "Bastion key already registered on juice-shop - skipping metadata update."
  else
    local tmpkeys
    tmpkeys="$(mktemp)"
    if [[ -n "$existing_keys" ]]; then printf '%s\n' "$existing_keys" > "$tmpkeys"; fi
    printf '%s:%s\n' "$bastion_user" "$pubkey" >> "$tmpkeys"
    gcloud compute instances add-metadata "$JUICE_NAME" --zone="$JUICE_ZONE" --project="$PROJECT_ID" \
      --metadata-from-file="ssh-keys=$tmpkeys" >/dev/null \
      || { rm -f "$tmpkeys"; die "Fallback failed: could not register the bastion key on juice-shop."; }
    rm -f "$tmpkeys"
    log "Registered bastion SSH key on juice-shop for user $bastion_user; waiting for metadata to propagate..."
    sleep 20
  fi
  local start now
  start="$(date +%s)"
  while :; do
    LAST_SSH_OUTPUT="$(gcloud compute ssh "$BASTION_NAME" --zone="$BASTION_ZONE" --project="$PROJECT_ID" \
      --tunnel-through-iap --quiet \
      --command="ssh -i ~/.ssh/gsp322_key -o StrictHostKeyChecking=no -o ConnectTimeout=10 $bastion_user@$juice_internal 'echo JUICE_OK'" 2>&1)" || true
    if printf '%s' "$LAST_SSH_OUTPUT" | grep -q JUICE_OK; then
      log "Fallback SSH bastion -> juice-shop ($juice_internal) works. Task 6 path verified."
      return 0
    fi
    now="$(date +%s)"
    warn "Fallback SSH not yet working (elapsed $((now-start))s / ${SSH_TIMEOUT}s). Last output: $(printf '%s' "$LAST_SSH_OUTPUT" | tail -n 3)"
    [[ $((now-start)) -lt "$SSH_TIMEOUT" ]] || die "SSH path still failing after the fallback. Diagnostics were printed above; also try the Console SSH button on bastion, then SSH to $juice_internal, and click Check my progress."
    sleep "$POLL_INTERVAL"
  done
}

main() {
  log "Starting GSP322 solution ($MARKER)"
  command -v gcloud >/dev/null 2>&1 || die "gcloud not found. Run this in Cloud Shell."
  command -v curl >/dev/null 2>&1 || die "curl not found. Run this in Cloud Shell."

  detect_project
  check_api compute.googleapis.com
  check_api iap.googleapis.com
  verify_cli_surface
  inventory
  collect_tags

  task1_remove_permissive
  task2_start_bastion
  task345_rules
  task6_verify

  log "=== All tasks configured and verified ==="
  log "Final read-back - firewall rules on $VPC_NAME:"
  gcloud compute firewall-rules list --project="$PROJECT_ID" \
    --filter="network.basename()=$VPC_NAME" \
    --format='table(name,sourceRanges.list(),allowed[].map().firewall_rule().list(),targetTags.list())' 2>/dev/null || true
  log "Now click 'Check my progress' for Tasks 1-6 in the lab panel."
  log "Rerunning ./gsp322.sh is resume-safe: correct rules and tags are skipped."
}

if [[ "${GSP322_LIB_ONLY:-}" != "1" ]]; then
  main "$@"
fi
