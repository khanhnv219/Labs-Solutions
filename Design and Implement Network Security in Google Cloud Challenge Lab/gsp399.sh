#!/usr/bin/env bash
# GSP399 Design and Implement Network Security in Google Cloud: Challenge Lab (course 1736)
# SCRIPT_MARKER=fix9-2026-12-18
set -uo pipefail
MARKER="fix9-2026-12-18"
echo "=== GSP399 marker=$MARKER ==="
echo "ALIGN-ON-LAB-OPEN: policy unified-fw-policy, tag key vpc-tags, baseline *egress* rules kept (per lab text), containment-deny-http + allow-forensics-ssh at priority 1000, NAT remap to the private-instance subnet. If your panel differs, stop and align."
echo "ALIGN-ON-LAB-OPEN: allow-forensics-ssh sources = bastion external /32 AND bastion internal /32 (intra-VPC traffic arrives from the internal IP; the lab panel names the external one)."

PROJECT_ID=""
POLL_INTERVAL="${POLL_INTERVAL:-10}"

log()  { echo "[gsp399 $MARKER] $*"; }
warn() { echo "[gsp399 $MARKER] WARNING: $*" >&2; }
die()  { echo "[gsp399 $MARKER] ERROR: $*" >&2; exit 1; }
# err_tail <file> [n]: last n lines of an error capture with warning
# noise removed — a bare tail -n 2 can hide the real error behind
# warning lines (GSP323 fix6 lesson).
err_tail() {
  local f="$1" n="${2:-10}"
  { grep -v -iE 'urllib3|RequestsDependencyWarning|warnings\.warn' "$f" 2>/dev/null || true; } | tail -n "$n"
}

# Containment verdict: only a connection that never completes (000) proves
# the DENY works. Any HTTP status - including 403/404 from the compromised
# server itself - means traffic reached it.
classify_curl() { # code -> BLOCKED/RETRY/REACHABLE
  case "$1" in
    000) echo BLOCKED ;;
    502|503) echo RETRY ;;
    *) echo REACHABLE ;;
  esac
}

# count_lines <file>: grep -c prints 0 AND exits 1 on zero matches, so
# "$(grep -c . f || echo 0)" yields "0\n0" and breaks integer tests.
count_lines() {
  local n
  n="$(grep -c . "$1" 2>/dev/null || true)"
  n="$(printf '%s' "$n" | tr -d '[:space:]')"
  printf '%s' "${n:-0}"
}

# has_line <text> <exact-line>: newline-wrapped case match, no pipeline,
# so pipefail/SIGPIPE can never turn a present line into a false negative.
has_line() {
  case $'\n'"$1"$'\n' in
    *$'\n'"$2"$'\n'*) return 0 ;;
    *) return 1 ;;
  esac
}

normalize_state() {
  local s="$1"
  s="$(printf '%s' "$s" | tr -d '[:space:]' | tr '[:lower:]' '[:upper:]')"
  s="${s#STATE_}"
  printf '%s' "$s"
}

# prompt_required <varname> <prompt> <regex> <hint>: EOF dies, never spins.
prompt_required() {
  local varname="$1" prompt="$2" regex="$3" hint="$4" value="" tries=0
  while [ "$tries" -lt 3 ]; do
    if ! read -r -p "$prompt" value; then
      die "Input closed (EOF) while waiting for: $hint. Rerun interactively."
    fi
    if [[ "$value" =~ $regex ]]; then
      printf -v "$varname" '%s' "$value"
      return 0
    fi
    warn "That does not match the expected shape ($hint)."
    tries=$((tries+1))
  done
  die "No valid value given for: $hint"
}

# run_create_or_exists <label> <cmd...>: ALREADY_EXISTS is a resume success.
run_create_or_exists() {
  local label="$1"; shift
  local out rc
  out="$("$@" 2>&1)"; rc=$?
  if [ "$rc" = "0" ]; then
    [ -n "$out" ] && printf '%s\n' "$out" | sed 's/^/  /'
    return 0
  fi
  if [[ "$out" =~ [Aa]lready\ exists|ALREADY_EXISTS ]]; then
    log "$label: already exists - treating as resume; read-back will verify."
    return 0
  fi
  warn "$label failed (rc=$rc):"
  printf '%s\n' "$out" | tail -n 10 | sed 's/^/  /'
  return 1
}

# fw399_verdict <name> <action> <proto:port> <sources-csv> <tag>:
# MATCH | MISMATCH:<fields> | ABSENT | PARSE_ERROR. Checker attributes:
# network, INGRESS, enabled, action list exact, sourceRanges exact set,
# target tag present, priority 1000. Any mismatch recreates (update cannot
# change action - firewall-rules update reference).
fw399_verdict() {
  local name="$1" action="$2" rules="$3" sources="$4" tag="$5" json rc
  json="$(gcloud compute firewall-rules describe "$name" --project="$PROJECT_ID" --format=json 2>/tmp/gsp399-fw.err)"; rc=$?
  if [ "$rc" != "0" ]; then
    if grep -qi 'not found\|404' /tmp/gsp399-fw.err 2>/dev/null; then echo "ABSENT"; else echo "PARSE_ERROR"; fi
    return 0
  fi
  printf '%s' "$json" | ACTION="$action" RULES="$rules" SOURCES="$sources" TAG="$tag" NETWORK="$NETWORK" python3 -c '
import json, os, sys
try:
    r = json.load(sys.stdin)
    if isinstance(r, list): r = r[0] if r else {}
except Exception:
    print("PARSE_ERROR"); sys.exit(0)
bad = []
net = (r.get("network") or "").rstrip("/").split("/")[-1]
if net != os.environ["NETWORK"]: bad.append("network=" + (net or "?"))
if (r.get("direction") or "INGRESS") != "INGRESS": bad.append("direction")
if r.get("disabled"): bad.append("disabled")
proto, _, port = os.environ["RULES"].partition(":")
lst = r.get("allowed") if os.environ["ACTION"] == "ALLOW" else r.get("denied")
other = r.get("denied") if os.environ["ACTION"] == "ALLOW" else r.get("allowed")
exact = isinstance(lst, list) and len(lst) == 1 and (lst[0].get("IPProtocol") or "").lower() == proto and [str(p) for p in (lst[0].get("ports") or [])] == [port]
if not exact: bad.append("rules")
if other: bad.append("opposite-list-present")
if sorted(r.get("sourceRanges") or []) != sorted(os.environ["SOURCES"].split(",")): bad.append("sourceRanges")
if os.environ["TAG"] not in (r.get("targetTags") or []): bad.append("targetTags")
if r.get("priority") not in (1000, "1000"): bad.append("priority")
print("MATCH" if not bad else "MISMATCH:" + ",".join(bad))
' 2>/dev/null || echo "PARSE_ERROR"
}

fw399_create() { # fw399_create <name> <action> <rules> <sources-csv> <tag>
  run_create_or_exists "create firewall $1" gcloud compute firewall-rules create "$1" --project="$PROJECT_ID" \
    --network="$NETWORK" --direction=INGRESS --action="$2" --rules="$3" \
    --source-ranges="$4" --target-tags="$5" --priority=1000
}

ensure_fw399() { # ensure_fw399 <name> <action> <rules> <sources-csv> <tag>
  local name="$1" action="$2" rules="$3" sources="$4" tag="$5" verdict
  verdict="$(fw399_verdict "$name" "$action" "$rules" "$sources" "$tag")"
  case "$verdict" in
    MATCH) echo "RESUME: $name already matches exactly" ;;
    ABSENT) fw399_create "$name" "$action" "$rules" "$sources" "$tag" || die "Failed to create $name." ;;
    MISMATCH:*)
      echo "$name differs (${verdict#MISMATCH:}) - deleting and recreating in the exact checker form."
      gcloud compute firewall-rules delete "$name" --project="$PROJECT_ID" -q || die "Failed to delete mismatched $name."
      fw399_create "$name" "$action" "$rules" "$sources" "$tag" || die "Failed to recreate $name."
      ;;
    *) die "Could not read firewall rule $name (verdict=$verdict). Describe error: $(err_tail /tmp/gsp399-fw.err 8 | tr '\n' ' ')" ;;
  esac
  verdict="$(fw399_verdict "$name" "$action" "$rules" "$sources" "$tag")"
  [ "$verdict" = "MATCH" ] || die "Read-back: $name verdict is $verdict, not MATCH. The Task 3 checker would fail - fix the rule and rerun."
  echo "Read-back verified: $name $action $rules from $sources tag $tag (enabled, priority 1000)."
}

ensure_iap_rule() {
  # The IAP rule targets all instances (no target tag), so it gets its own
  # create-or-verify instead of the tagged-rule verdict.
  if gcloud compute firewall-rules describe allow-iap-ssh --project="$PROJECT_ID" >/dev/null 2>&1; then
    local src
    src="$(gcloud compute firewall-rules describe allow-iap-ssh --project="$PROJECT_ID" --format='value(sourceRanges.list())' 2>/dev/null || true)"
    case "$src" in *35.235.240.0/20*)
      echo "allow-iap-ssh exists with the IAP range"
      return 0
      ;;
    esac
    warn "allow-iap-ssh exists but sourceRanges=$src - recreating with the IAP range."
    gcloud compute firewall-rules delete allow-iap-ssh --project="$PROJECT_ID" -q || die "Could not delete mismatched allow-iap-ssh."
  fi
  run_create_or_exists "create allow-iap-ssh" gcloud compute firewall-rules create allow-iap-ssh --project="$PROJECT_ID" \
    --network="$NETWORK" --direction=INGRESS --action=ALLOW --rules=tcp:22 \
    --source-ranges=35.235.240.0/20 --priority=1000 \
    || die "Failed to create allow-iap-ssh."
}

check_api() {
  local svc="$1" out rc
  local svcs
  svcs="$(gcloud services list --enabled --format="value(config.name)" 2>/dev/null || true)"
  if has_line "$svcs" "$svc"; then
    echo "API $svc enabled"
    return 0
  fi
  echo "WARN $svc not listed as enabled; trying enable (check-first)..."
  out="$(gcloud services enable "$svc" 2>&1)"; rc=$?
  if [ "$rc" = "0" ]; then
    echo "API enabled: $svc"
  else
    warn "Could not enable $svc: $(printf '%s' "$out" | grep -v -iE 'urllib3|RequestsDependencyWarning|warnings\.warn' | tail -n 8 | tr '\n' ' ')"
    warn "Continuing - the API usually already works; later calls fail fast with real errors if not."
  fi
}

main() {
PROJECT_ID=$(gcloud config get-value project 2>/dev/null || true)
if [ -z "$PROJECT_ID" ] || [ "$PROJECT_ID" = "(unset)" ]; then
  prompt_required PROJECT_ID "Copy PROJECT_ID from lab panel: " '^[a-z][a-z0-9-]{4,28}[a-z0-9]$' "Project ID"
fi
export PROJECT_ID; echo "PROJECT_ID=$PROJECT_ID"
check_api compute.googleapis.com; check_api cloudresourcemanager.googleapis.com

# CLI capability checks (runtime help). The migration tool is beta-only and
# has no REST equivalent; a missing migrate command is fatal, not a warn.
for c in "beta compute firewall-rules migrate" "compute network-firewall-policies associations create" "resource-manager tags keys create" "compute routers nats update"; do
  # shellcheck disable=SC2086
  if gcloud $c --help >/dev/null 2>&1; then echo "CLI ok: gcloud $c"; else echo "WARN CLI missing: gcloud $c (check gcloud version)"; fi
done
gcloud beta compute firewall-rules migrate --help >/dev/null 2>&1 \
  || die "gcloud beta compute firewall-rules migrate is unavailable in this CLI build. Task 1 cannot run without it - update gcloud (gcloud components update) and rerun."
# fix7: this gcloud build has NO "network-firewall-policies rules list" and
# "describe" rejects --global-firewall-policy (live 2026-12-18). Rules and
# associations are read from the policy describe JSON instead, and the
# --global-firewall-policy flag is gated per command family by its own help.
nfp_flag() { # $@ = command words; prints the global-scope flag its help lists
  # fix8: this build wants --global (live error: "Specify one of the
  # [--global, --region] flags"), older builds want --global-firewall-policy.
  local h
  h="$(gcloud "$@" --help 2>&1 | sed 's/\x1b\[[0-9;]*m//g')"
  if printf '%s' "$h" | grep -q -- '--global-firewall-policy'; then printf '%s' "--global-firewall-policy"; return 0; fi
  if printf '%s' "$h" | grep -Eq '(^|[[:space:],])--global([[:space:],]|$)'; then printf '%s' "--global"; return 0; fi
  printf '%s' ""
}
NFP_GLOBAL_DESCRIBE="$(nfp_flag compute network-firewall-policies describe)"
NFP_GLOBAL_LIST="$(nfp_flag compute network-firewall-policies list)"
NFP_GLOBAL_ASSOC="$(nfp_flag compute network-firewall-policies associations create)"
NFP_GLOBAL_RULECREATE="$(nfp_flag compute network-firewall-policies rules create)"
echo "[gsp399] network-firewall-policies flag gating: describe='${NFP_GLOBAL_DESCRIBE:-none}' list='${NFP_GLOBAL_LIST:-none}' assoc='${NFP_GLOBAL_ASSOC:-none}' rulecreate='${NFP_GLOBAL_RULECREATE:-none}'"
policy_describe_json() { # prints policy JSON; rc!=0 on failure (stderr in /tmp/gsp399-pdesc.err)
  gcloud compute network-firewall-policies describe "$POLICY" $NFP_GLOBAL_DESCRIBE --format=json 2>/tmp/gsp399-pdesc.err
}
print_policy_rules() {
  local pj
  pj="$(policy_describe_json)" || { echo "(policy describe failed: $(err_tail /tmp/gsp399-pdesc.err 3 | tr '\n' ' '))"; return 0; }
  printf '%s' "$pj" | python3 -c '
import json,sys
try: d=json.load(sys.stdin)
except Exception: print("(policy JSON did not parse)"); sys.exit(0)
if isinstance(d, list): d = d[0] if d else {}
for r in sorted(d.get("rules") or [], key=lambda x: x.get("priority",0)):
    m=r.get("match") or {}
    l4=",".join("%s:%s"%(c.get("ipProtocol",""),"/".join(str(p) for p in (c.get("ports") or []))) for c in (m.get("layer4Configs") or []))
    src=",".join(m.get("srcIpRanges") or [])
    tags=",".join(t.get("name") or t.get("tagValue") or "" for t in (r.get("targetSecureTags") or []))
    print("prio=%s action=%s dir=%s l4=%s src=%s tags=%s" % (r.get("priority"), r.get("action"), r.get("direction"), l4, src, tags))
'
}


# ---------- Runtime discovery (never trust guide names blindly) ----------
echo "Networks:"; gcloud compute networks list --format="value(name)"
NETWORK=""
NETS="$(gcloud compute networks list --format="value(name)" 2>/dev/null || true)"
if has_line "$NETS" unified-vpc; then NETWORK=unified-vpc;
elif has_line "$NETS" unified-network; then NETWORK=unified-network; echo "NOTE: lab text says unified-vpc but runtime network is unified-network; using runtime name"; fi
if [ -z "$NETWORK" ]; then
  echo "ERROR: unified-vpc not in runtime list above."
  local_tries=0
  while [ "$local_tries" -lt 3 ]; do
    if ! read -r -p "Type the exact VPC name from the list above: " NETWORK; then
      die "Input closed (EOF) while choosing the VPC name."
    fi
    gcloud compute networks describe "$NETWORK" >/dev/null 2>&1 && break
    echo "not found, retry"; NETWORK=""; local_tries=$((local_tries+1))
  done
  [ -n "$NETWORK" ] || die "No valid VPC name given."
fi
echo "NETWORK=$NETWORK"
echo "Instances:"; gcloud compute instances list --format="table(name,zone.basename(),status,networkInterfaces[0].network.basename(),networkInterfaces[0].subnetwork.basename(),networkInterfaces[0].accessConfigs[0].natIP,tags.items)"
inst_field() { gcloud compute instances describe "$1" --zone="$2" --format="value($3)" 2>/tmp/gsp399-inst.err || { warn "describe $1 field $3 failed: $(err_tail /tmp/gsp399-inst.err 8 | tr '\n' ' ')"; return 1; }; }
# value(zone) returns the full zone URL in some builds; basename() + a
# basename strip on the parsed field keep --zone/region derivation honest.
find_vm() { gcloud compute instances list --filter="name=$1" --format="value(name,zone.basename())" 2>/dev/null | head -1; }
PRIV=$(find_vm private-instance); COMP=$(find_vm compromised-vm)
[ -z "$PRIV" ] && die "private-instance missing from runtime list (see Instances above)."
[ -z "$COMP" ] && die "compromised-vm missing from runtime list (see Instances above)."
PRIV_ZONE=$(echo "$PRIV"|awk '{print $2}' | awk -F/ '{print $NF}'); COMP_ZONE=$(echo "$COMP"|awk '{print $2}' | awk -F/ '{print $NF}')
[[ "$PRIV_ZONE" =~ ^[a-z]+-[a-z]+[0-9]+-[a-z]$ ]] || die "private-instance zone '$PRIV_ZONE' is not a zone shape."
[[ "$COMP_ZONE" =~ ^[a-z]+-[a-z]+[0-9]+-[a-z]$ ]] || die "compromised-vm zone '$COMP_ZONE' is not a zone shape."
PRIV_SUBNET=$(inst_field private-instance "$PRIV_ZONE" "networkInterfaces[0].subnetwork" | awk -F/ '{print $NF}')
COMP_SUBNET=$(inst_field compromised-vm "$COMP_ZONE" "networkInterfaces[0].subnetwork" | awk -F/ '{print $NF}')
PRIV_REGION=$(echo "$PRIV_ZONE" | sed 's/-[a-z]$//'); COMP_REGION=$(echo "$COMP_ZONE" | sed 's/-[a-z]$//')
[ -n "$PRIV_SUBNET" ] || die "private-instance subnet came back empty (inst_field failed; see warning above). Refusing to remap NAT to an empty subnet."
[ -n "$COMP_SUBNET" ] || die "compromised-vm subnet came back empty (inst_field failed; see warning above)."
COMP_IP=$(inst_field compromised-vm "$COMP_ZONE" "networkInterfaces[0].networkIP")
[ -n "$COMP_IP" ] || die "compromised-vm internal IP came back empty (inst_field failed; see warning above). The forensics SSH test would be meaningless."
COMP_EXT=$(inst_field compromised-vm "$COMP_ZONE" "networkInterfaces[0].accessConfigs[0].natIP")
echo "private-instance zone=$PRIV_ZONE region=$PRIV_REGION subnet=$PRIV_SUBNET"
echo "compromised-vm zone=$COMP_ZONE region=$COMP_REGION subnet=$COMP_SUBNET ip=$COMP_IP ext=${COMP_EXT:-none}"
BASTION_LINE=$(gcloud compute instances list --filter="name=bastion" --format="value(name,zone.basename(),networkInterfaces[0].accessConfigs[0].natIP,networkInterfaces[0].networkIP)" 2>/dev/null | head -1)
[ -z "$BASTION_LINE" ] && BASTION_LINE=$(gcloud compute instances list --filter="name~bastion" --format="value(name,zone.basename(),networkInterfaces[0].accessConfigs[0].natIP,networkInterfaces[0].networkIP)" 2>/dev/null | head -1)
BASTION_NAME=""; BASTION_ZONE=""; BASTION_IP=""; BASTION_INTERNAL_IP=""
if [ -n "$BASTION_LINE" ]; then
  BASTION_NAME=$(echo "$BASTION_LINE"|awk '{print $1}')
  BASTION_ZONE=$(echo "$BASTION_LINE"|awk '{print $2}' | awk -F/ '{print $NF}')
  BASTION_IP=$(echo "$BASTION_LINE"|awk '{print $3}')
  BASTION_INTERNAL_IP=$(echo "$BASTION_LINE"|awk '{print $4}')
fi
if [ -z "$BASTION_IP" ]; then
  echo "Bastion external IP not auto-detected from runtime list."
  prompt_required BASTION_IP "Copy bastion host external IP from lab panel/instance list: " '^([0-9]{1,3}\.){3}[0-9]{1,3}$' "IPv4 address"
fi
echo "BASTION name=${BASTION_NAME:-unknown} zone=${BASTION_ZONE:-unknown} ext=$BASTION_IP internal=${BASTION_INTERNAL_IP:-unknown}"

# ---------- Task 1: migrate legacy -> global policy unified-fw-policy ----------
echo "=== Task 1 ==="
POLICY=unified-fw-policy
# Runtime discovery (fix4): if the lab instance pre-created its policy
# under a different name, migrating into a fresh unified-fw-policy
# would strand the checker's policy. Adopt the single existing global
# policy when unified-fw-policy is absent; when none exists, the
# migrate tool creates unified-fw-policy as the lab text names it.
EXISTING_POLICIES="$(gcloud compute network-firewall-policies list $NFP_GLOBAL_LIST --format="value(name)" 2>/dev/null || true)"
if [ -n "$EXISTING_POLICIES" ] && ! has_line "$EXISTING_POLICIES" "$POLICY"; then
  POLICY_COUNT="$(printf '%s\n' "$EXISTING_POLICIES" | grep -c . || true)"
  if [ "$POLICY_COUNT" = "1" ]; then
    POLICY="$(printf '%s' "$EXISTING_POLICIES" | head -n 1)"
    echo "NOTE: lab policy discovered at runtime as '$POLICY' (unified-fw-policy absent); using the runtime name."
  else
    echo "NOTE: multiple global policies exist and none is unified-fw-policy:"; printf '%s\n' "$EXISTING_POLICIES"
    prompt_required POLICY "Type the exact global firewall policy name from the list above: " '^[a-z]([-a-z0-9]*[a-z0-9])?$' "policy name"
  fi
fi
echo "Global firewall policy: $POLICY"
gcloud compute firewall-rules list --filter="network:$NETWORK" --format="table(name,direction,priority,disabled,targetTags,sourceTags,allowed)" || die "Could not list firewall rules on $NETWORK."
if ! gcloud compute firewall-rules list --filter="network:$NETWORK" --format=json > /tmp/gsp399-legacy.json 2>/tmp/gsp399-legacy.err; then
  die "Firewall rule list failed: $(err_tail /tmp/gsp399-legacy.err 8 | tr '\n' ' ')"
fi
python3 - <<'PY'
import json, sys
try:
    rules = json.load(open('/tmp/gsp399-legacy.json'))
except Exception as e:
    print("PARSE_ERROR", e, file=sys.stderr); sys.exit(2)
tagged=[]; untagged=[]; egress=[]
for r in rules:
    n=r['name']
    if n in ('containment-deny-http','allow-forensics-ssh','allow-iap-ssh'): continue
    # Baseline egress rules stay classic per the lab text (name or direction).
    if 'egress' in n or (r.get('direction') or 'INGRESS') == 'EGRESS': egress.append(n); continue
    (tagged if (r.get('targetTags') or r.get('sourceTags') or r.get('targetServiceAccounts') or r.get('sourceServiceAccounts')) else untagged).append(n)
open('/tmp/gsp399-exclude.txt','w').write('\n'.join(tagged+egress+['.*egress.*'])+'\n')
open('/tmp/gsp399-legacy-names.txt','w').write('\n'.join(tagged+untagged)+'\n')
tags=sorted({t for r in rules for t in (r.get('targetTags') or [])+(r.get('sourceTags') or [])})
open('/tmp/gsp399-tags.txt','w').write('\n'.join(tags)+'\n')
print('tagged:',tagged); print('untagged:',untagged); print('egress-baseline(excluded,kept):',egress); print('legacy tags:',tags)
PY
[ $? -eq 0 ] || die "Legacy rule JSON did not parse - refusing to migrate on a guessed classification."
WANT=$(count_lines /tmp/gsp399-legacy-names.txt)

policy_rule_count() {
  # -1 = the describe call itself failed (stderr in /tmp/gsp399-pdesc.err).
  # A failed read must never read as "0 rules" (fix4): the poll treats
  # -1 as UNKNOWN with its own strike limit and shows the real error.
  # fix7: count from describe JSON - this CLI build has no rules list.
  local pj n
  pj="$(policy_describe_json)" || { printf '%s' "-1"; return 0; }
  n="$(printf '%s' "$pj" | python3 -c '
import json,sys
try: d=json.load(sys.stdin)
except Exception: print(-1); sys.exit(0)
if isinstance(d, list): d = d[0] if d else {}
print(len(d.get("rules") or []))
' 2>/dev/null)"
  case "$n" in ''|*[!0-9-]*) printf '%s' "-1";; *) printf '%s' "$n";; esac
}
policy_associated() {
  local pj
  pj="$(policy_describe_json)" || return 1
  printf '%s' "$pj" | NETWORK="$NETWORK" python3 -c '
import json,os,sys
try: d=json.load(sys.stdin)
except Exception: sys.exit(1)
if isinstance(d, list): d = d[0] if d else {}
net=os.environ["NETWORK"]
for a in d.get("associations") or []:
    if (a.get("attachmentTarget") or "").endswith("/networks/"+net): sys.exit(0)
sys.exit(1)
'
}
enforcement_order() {
  local out
  out="$(gcloud compute networks describe "$NETWORK" --format="value(networkFirewallPolicyEnforcementOrder)" 2>/tmp/gsp399-enf.err)" || { sleep 5; out="$(gcloud compute networks describe "$NETWORK" --format="value(networkFirewallPolicyEnforcementOrder)" 2>/tmp/gsp399-enf.err || echo "")"; }
  printf '%s' "$out"
}

# Resume detection: policy complete + associated + enforcement set + no
# legacy rules left to delete => Task 1 already done (incl. its pause).
LEGACY_LEFT=0
while read -r R; do
  [ -z "$R" ] && continue
  gcloud compute firewall-rules describe "$R" >/dev/null 2>&1 && LEGACY_LEFT=$((LEGACY_LEFT+1))
done < /tmp/gsp399-legacy-names.txt
if gcloud compute network-firewall-policies describe "$POLICY" $NFP_GLOBAL_DESCRIBE >/dev/null 2>&1 \
   && policy_associated && [ "$(enforcement_order)" = "BEFORE_CLASSIC_FIREWALL" ] && [ "$LEGACY_LEFT" = "0" ]; then
  echo "RESUME: Task 1 already complete (policy + association + BEFORE_CLASSIC_FIREWALL, legacy rules gone) - skipping migration and pause."
else
  if gcloud compute network-firewall-policies describe "$POLICY" $NFP_GLOBAL_DESCRIBE >/dev/null 2>&1; then
    echo "RESUME: $POLICY exists; phase-1 migrate skipped, phase 2 + gates will complete it."
  else
    echo "Phase 1: migrate untagged (exclude tagged + *egress*)..."
    gcloud beta compute firewall-rules migrate --source-network="$NETWORK" --target-firewall-policy="$POLICY" --force --exclusion-patterns-file=/tmp/gsp399-exclude.txt \
      || { echo "Phase1 migrate failed; diagnostics:"; gcloud compute firewall-rules list --filter="network:$NETWORK"; die "Phase 1 migration failed."; }
  fi
  # Secure IAM tags
  echo "Exporting tag mapping..."
  gcloud beta compute firewall-rules migrate --source-network="$NETWORK" --export-tag-mapping --tag-mapping-file=/tmp/gsp399-tag-map.json \
    || warn "export-tag-mapping failed (may already be migrated); continuing with runtime tags"
  [ -f /tmp/gsp399-tag-map.json ] && { echo "tag_map.json:"; head -c 1500 /tmp/gsp399-tag-map.json; echo; }
  if gcloud resource-manager tags keys describe "$PROJECT_ID/vpc-tags" >/dev/null 2>&1; then echo "tag key vpc-tags exists"; else
    run_create_or_exists "create tag key vpc-tags" gcloud resource-manager tags keys create vpc-tags --parent="projects/$PROJECT_ID" --purpose=GCE_FIREWALL --purpose-data="network=$PROJECT_ID/$NETWORK" \
      || die "Tag key vpc-tags could not be created or verified. Create it in IAM & Admin > Tags and rerun."
  fi
  while read -r TAG; do [ -z "$TAG" ] && continue
    if gcloud resource-manager tags values describe "$PROJECT_ID/vpc-tags/$TAG" >/dev/null 2>&1; then echo "tag value $TAG exists"; else
      run_create_or_exists "create tag value $TAG" gcloud resource-manager tags values create "$TAG" --parent="$PROJECT_ID/vpc-tags" \
        || die "Tag value $TAG could not be created or verified."
    fi
  done < /tmp/gsp399-tags.txt
  # Fill tag_map.json: {"<network-tag>": "tagValues/<numeric>", "sa:<email>": "tagValues/<numeric>"}
  if [ -f /tmp/gsp399-tag-map.json ]; then
  python3 - <<'PY'
import json, subprocess, os, re, sys
P=os.environ['PROJECT_ID']
try:
    m=json.load(open('/tmp/gsp399-tag-map.json'))
except Exception as e:
    print("PARSE_ERROR", e, file=sys.stderr); sys.exit(2)
def valname(k):
    if k.startswith('sa:'): return 'sa-'+re.sub(r'[^a-z0-9-]','-',k[3:].split('@')[0].lower())
    return k
unresolved=[]
for k in list(m.keys()):
    v=valname(k)
    r=subprocess.run(['gcloud','resource-manager','tags','values','describe',f'{P}/vpc-tags/{v}','--format=value(name)'],capture_output=True,text=True)
    name=r.stdout.strip()
    if not name:
        subprocess.run(['gcloud','resource-manager','tags','values','create',v,'--parent',f'{P}/vpc-tags'],capture_output=True,text=True)
        r=subprocess.run(['gcloud','resource-manager','tags','values','describe',f'{P}/vpc-tags/{v}','--format=value(name)'],capture_output=True,text=True)
        name=r.stdout.strip()
    m[k]=name or None
    print('map',k,'->',m[k])
    if not name: unresolved.append(k)
json.dump(m,open('/tmp/gsp399-tag-map.json','w'),indent=2)
if unresolved:
    print("UNRESOLVED", unresolved, file=sys.stderr); sys.exit(3)
PY
  [ $? -eq 0 ] || die "Tag mapping has unresolved entries (see above). The migration tool would fail on null values - create the missing tag values and rerun."
  echo "Filled tag_map.json:"; cat /tmp/gsp399-tag-map.json
  echo "Binding secure tags to instances via migration tool..."
  gcloud beta compute firewall-rules migrate --source-network="$NETWORK" --tag-mapping-file=/tmp/gsp399-tag-map.json --bind-tags-to-instances --force \
    || warn "bind-tags-to-instances failed; direct bindings next"
  fi
  # Bind secure tags to VMs carrying matching legacy tags, then verify.
  # fix6: a resource holds ONE tag value per tag key. A VM with several mapped
  # legacy tags (live: compromised-vm carries ssh+web) gets exactly one binding:
  # the mapped tag carried by the fewest VMs (its role tag), never the shared
  # access tag. Bindings on instances are zonal: list/create/delete need
  # --location=<zone> and the numeric instance ID in the parent; a failed list
  # is an error to surface, never proof of "not bound" (fix5 read back empty
  # because --location was missing and stderr was swallowed).
  gcloud compute instances list --format=json > /tmp/gsp399-vms.json 2>/tmp/gsp399-vms.err \
    || die "Could not list instances for tag binding: $(err_tail /tmp/gsp399-vms.err 8 | tr '\n' ' ')"
  python3 - <<'PY' > /tmp/gsp399-bind-plan.txt
import json, sys
from collections import Counter
try:
    vms=json.load(open('/tmp/gsp399-vms.json'))
except Exception as e:
    print("PARSE_ERROR", e, file=sys.stderr); sys.exit(2)
tags=[t.strip() for t in open('/tmp/gsp399-tags.txt') if t.strip()]
mapped={vm['name']:[t for t in (vm.get('tags',{}).get('items') or []) if t in tags] for vm in vms}
counts=Counter(t for ts in mapped.values() for t in ts)
for vm in vms:
    ts=mapped[vm['name']]
    if not ts: continue
    intended=sorted(ts, key=lambda t:(counts[t], tags.index(t)))[0]
    zone=vm['zone'].split('/')[-1]
    print(f"{vm['name']}|{zone}|{vm['id']}|{intended}")
PY
  [ $? -eq 0 ] || die "VM list JSON did not parse - refusing to guess tag bindings."
  echo "Intended secure-tag bindings (one value per key per VM):"; cat /tmp/gsp399-bind-plan.txt
  list_bindings() { # $1=zone $2=instance-id ; prints tagValues lines; rc!=0 on list failure
    local out rc
    out="$(gcloud resource-manager tags bindings list --parent="//compute.googleapis.com/projects/$PROJECT_ID/zones/$1/instances/$2" --location="$1" --format="value(tagValue)" 2>/tmp/gsp399-bindlist.err)"; rc=$?
    if [ $rc -ne 0 ]; then
      sleep 10
      out="$(gcloud resource-manager tags bindings list --parent="//compute.googleapis.com/projects/$PROJECT_ID/zones/$1/instances/$2" --location="$1" --format="value(tagValue)" 2>/tmp/gsp399-bindlist.err)"; rc=$?
    fi
    [ $rc -eq 0 ] || return 1
    printf '%s\n' "$out"
  }
  while IFS='|' read -r VM ZONE_T VM_ID TAG_T; do
    [ -z "$VM" ] && continue
    PARENT="//compute.googleapis.com/projects/$PROJECT_ID/zones/$ZONE_T/instances/$VM_ID"
    TV="$(gcloud resource-manager tags values describe "$PROJECT_ID/vpc-tags/$TAG_T" --format="value(name)" 2>/tmp/gsp399-tv.err)" \
      || die "Could not resolve tag value vpc-tags/$TAG_T: $(err_tail /tmp/gsp399-tv.err 5 | tr '\n' ' ')"
    [ -n "$TV" ] || die "Tag value vpc-tags/$TAG_T resolved empty - refusing to guess."
    BINDINGS="$(list_bindings "$ZONE_T" "$VM_ID")" \
      || die "Listing tag bindings for $VM failed (not the same as unbound): $(err_tail /tmp/gsp399-bindlist.err 5 | tr '\n' ' ')"
    if has_line "$BINDINGS" "$TV"; then
      echo "binding already present: $TAG_T ($TV) -> $VM"
    else
      # Remove any other vpc-tags value bound to this VM (one value per key).
      for OTHER in $BINDINGS; do
        case "$OTHER" in tagValues/*)
          echo "Removing conflicting binding $OTHER from $VM (one value per key; intended: $TAG_T)..."
          gcloud resource-manager tags bindings delete --tag-value="$OTHER" --parent="$PARENT" --location="$ZONE_T" --quiet 2>/tmp/gsp399-binddel.err \
            || die "Could not remove conflicting binding $OTHER from $VM: $(err_tail /tmp/gsp399-binddel.err 5 | tr '\n' ' ')"
          ;;
        esac
      done
      echo "Binding $TAG_T ($TV) -> $VM..."
      if ! gcloud resource-manager tags bindings create --tag-value="$TV" --parent="$PARENT" --location="$ZONE_T" 2>/tmp/gsp399-bindcreate.err; then
        if grep -qi "already exists" /tmp/gsp399-bindcreate.err; then
          echo "create reported already-exists; verifying by read-back"
        else
          die "Binding $TAG_T -> $VM failed: $(err_tail /tmp/gsp399-bindcreate.err 5 | tr '\n' ' ')"
        fi
      fi
    fi
    # Verify by read-back with propagation poll (bounded, elapsed printed).
    VERIFIED=0; ELAPSED=0
    while [ $ELAPSED -lt 120 ]; do
      BINDINGS="$(list_bindings "$ZONE_T" "$VM_ID")" \
        || die "Listing tag bindings for $VM failed during verify: $(err_tail /tmp/gsp399-bindlist.err 5 | tr '\n' ' ')"
      if has_line "$BINDINGS" "$TV"; then VERIFIED=1; break; fi
      echo "waiting for binding $TAG_T -> $VM to read back (${ELAPSED}s)..."
      sleep 10; ELAPSED=$((ELAPSED+10))
    done
    [ "$VERIFIED" = 1 ] || die "Secure tag binding $TAG_T ($TV) -> $VM still not readable after 120s. Current bindings: $(printf '%s' "$BINDINGS" | tr '\n' ' ')"
    echo "binding verified: $TAG_T ($TV) -> $VM"
  done < /tmp/gsp399-bind-plan.txt
  echo "Phase 2: migrate tagged rules with IAM tag mapping..."
  if [ -f /tmp/gsp399-tag-map.json ]; then
    gcloud beta compute firewall-rules migrate --source-network="$NETWORK" --target-firewall-policy="$POLICY" --force --tag-mapping-file=/tmp/gsp399-tag-map.json \
      || { echo "Phase2 with tag-mapping-file failed; retrying plain migrate (secure tags now exist/bound)..."; gcloud beta compute firewall-rules migrate --source-network="$NETWORK" --target-firewall-policy="$POLICY" --force || warn "phase2 migrate failed; the rule-count gate below decides"; }
  else
    gcloud beta compute firewall-rules migrate --source-network="$NETWORK" --target-firewall-policy="$POLICY" --force || warn "phase2 migrate failed; the rule-count gate below decides"
  fi
  # Poll policy rules (bounded) - hard gate before association/enforcement:
  # switching to BEFORE_CLASSIC_FIREWALL with an incomplete policy breaks
  # traffic the classic rules still allow.
  START=$(date +%s); MIGRATE_RETRIED=0; LIST_FAIL_STREAK=0
  while :; do
    GOT=$(policy_rule_count)
    ELAPSED=$(( $(date +%s)-START )); echo " policy rules=$GOT want>=$WANT elapsed=${ELAPSED}s"
    if [ "$GOT" = "-1" ]; then
      LIST_FAIL_STREAK=$((LIST_FAIL_STREAK+1))
      warn "Policy describe failed (streak $LIST_FAIL_STREAK): $(err_tail /tmp/gsp399-pdesc.err 5 | tr '\n' ' ')"
      [ "$LIST_FAIL_STREAK" -ge 3 ] && die "Policy describe failed 3 times in a row (see error above); refusing to guess the count."
      sleep "$POLL_INTERVAL"; continue
    fi
    LIST_FAIL_STREAK=0
    [ "$GOT" -ge "$WANT" ] && break
    if [ "$ELAPSED" -ge 120 ] && [ "$MIGRATE_RETRIED" = "0" ]; then
      warn "Policy rule count below legacy count after 120s - one corrective re-migrate..."
      gcloud beta compute firewall-rules migrate --source-network="$NETWORK" --target-firewall-policy="$POLICY" --force --tag-mapping-file=/tmp/gsp399-tag-map.json 2>/dev/null \
        || gcloud beta compute firewall-rules migrate --source-network="$NETWORK" --target-firewall-policy="$POLICY" --force || true
      MIGRATE_RETRIED=1
    fi
    [ "$ELAPSED" -ge 300 ] && { print_policy_rules; die "Policy holds $GOT rules, legacy had $WANT. Refusing to switch enforcement on an incomplete policy - inspect the rules above and rerun."; }
    sleep "$POLL_INTERVAL"
  done
  if policy_associated; then echo "association exists"; else
    run_create_or_exists "create policy association" gcloud compute network-firewall-policies associations create --firewall-policy="$POLICY" --network="$NETWORK" $NFP_GLOBAL_ASSOC \
      || die "Policy association could not be created or verified."
  fi
  START=$(date +%s); ASSOC_RETRIED=0
  while :; do
    if policy_associated; then echo "association confirmed"; break; fi
    ELAPSED=$(( $(date +%s)-START )); echo " association pending elapsed=${ELAPSED}s"
    if [ "$ELAPSED" -ge 90 ] && [ "$ASSOC_RETRIED" = "0" ]; then
      warn "Association not reading back after 90s - one corrective create-or-exists..."
      run_create_or_exists "create policy association (retry)" gcloud compute network-firewall-policies associations create --firewall-policy="$POLICY" --network="$NETWORK" $NFP_GLOBAL_ASSOC || true
      ASSOC_RETRIED=1
    fi
    [ "$ELAPSED" -ge 180 ] && { policy_describe_json | python3 -c 'import json,sys; d=json.load(sys.stdin); d=d[0] if isinstance(d,list) and d else (d if isinstance(d,dict) else {}); print(d.get("associations"))' 2>/dev/null || true; die "Association did not read back in 180s."; }
    sleep "$POLL_INTERVAL"
  done
  gcloud compute networks update "$NETWORK" --network-firewall-policy-enforcement-order=BEFORE_CLASSIC_FIREWALL \
    || die "Failed to set enforcement order BEFORE_CLASSIC_FIREWALL."
  ENF="$(enforcement_order)"
  echo "Enforcement read-back: $ENF"
  [ "$ENF" = "BEFORE_CLASSIC_FIREWALL" ] || die "Enforcement order is '${ENF:-unreadable}', not BEFORE_CLASSIC_FIREWALL. Describe error: $(err_tail /tmp/gsp399-enf.err 5 | tr '\n' ' '). The Task 1 checker would fail."
  print_policy_rules

  echo "PAUSE: click Check my progress for Task 1 (migration+association) now. Legacy rules still exist for that check."
  if ! read -r -p "Press Enter after Task 1 check to disable+delete legacy rules (baseline *egress* kept)..." _; then
    die "Input closed (EOF) at the Task 1 pause. Legacy rules were NOT deleted. Click Check my progress, then rerun (resume-safe)."
  fi
  while read -r R; do [ -z "$R" ] && continue
    case "$R" in *egress*) echo "keep baseline $R"; continue;; esac
    if gcloud compute firewall-rules describe "$R" >/dev/null 2>&1; then
      gcloud compute firewall-rules update "$R" --disabled || warn "disable of $R failed; attempting delete anyway"
      gcloud compute firewall-rules delete "$R" -q || die "Delete of legacy rule $R failed. Delete it in VPC network > Firewall and rerun."
      if gcloud compute firewall-rules describe "$R" >/dev/null 2>&1; then
        die "Legacy rule $R still exists after delete. Delete it in VPC network > Firewall and rerun."
      fi
      echo "deleted legacy $R (verified gone)"
    else echo "RESUME: legacy $R already gone"; fi
  done < /tmp/gsp399-legacy-names.txt
  echo "Remaining classic rules:"; gcloud compute firewall-rules list --filter="network:$NETWORK" --format="value(name)"
fi

# ---------- Task 2: Cloud NAT remediation ----------
echo "=== Task 2 ==="
gcloud compute routers list --format="table(name,region.basename(),network.basename(),nats[].name)"
ROUTER=unified-router; NAT=unified-nat
if ! gcloud compute routers describe "$ROUTER" --region="$PRIV_REGION" >/dev/null 2>&1; then
  echo "unified-router not found in $PRIV_REGION; runtime routers above."
  ROUTER=$(gcloud compute routers list --filter="network:$NETWORK AND region:$PRIV_REGION" --format="value(name)" 2>/dev/null | head -1)
  [ -z "$ROUTER" ] && die "No router for $NETWORK in $PRIV_REGION (see routers above)."
  echo "Using runtime router=$ROUTER"
fi
NAT=$(gcloud compute routers describe "$ROUTER" --region="$PRIV_REGION" --format="value(nats[0].name)" 2>/dev/null)
[ -n "$NAT" ] || die "Router $ROUTER has no NAT config (nats[0] empty). Create the NAT in Network Services > Cloud NAT and rerun."
echo "ROUTER=$ROUTER NAT=$NAT (runtime-validated)"

# nat_verdict: MATCH | MISMATCH:<detail> | PARSE_ERROR - JSON parse of mode
# + subnetwork basenames (exact tokens; value() forms vary by build).
nat_verdict() {
  local json rc
  json="$(gcloud compute routers nats describe "$NAT" --router="$ROUTER" --region="$PRIV_REGION" --format=json 2>/tmp/gsp399-nat.err)"; rc=$?
  [ "$rc" = "0" ] || { echo "PARSE_ERROR"; return 0; }
  printf '%s' "$json" | SUB="$PRIV_SUBNET" python3 -c '
import json, os, sys
try:
    n = json.load(sys.stdin)
    if isinstance(n, list): n = n[0] if n else {}
except Exception:
    print("PARSE_ERROR"); sys.exit(0)
mode = n.get("sourceSubnetworkIpRangesToNat") or ""
subs = [((s.get("name") or "").rstrip("/").split("/")[-1]) for s in (n.get("subnetworks") or [])]
if mode == "LIST_OF_SUBNETWORKS" and os.environ["SUB"] in subs: print("MATCH")
else: print("MISMATCH mode=%s subnets=%s" % (mode, ",".join(subs)))
' 2>/dev/null || echo "PARSE_ERROR"
}

NAT_VERDICT="$(nat_verdict)"
echo "NAT verdict: $NAT_VERDICT (correct subnet=$PRIV_SUBNET)"
if [ "$NAT_VERDICT" = "MATCH" ]; then
  echo "RESUME: NAT already maps the correct subnet"
else
  # Whole-token flag detection before relying on the spelling.
  HELP_RAW="$(gcloud compute routers nats update --help 2>/dev/null || true)"
  HELP_CLEAN="$(printf '%s' "$HELP_RAW" | sed 's/\x1b\[[0-9;]*m//g')"
  if [[ "$HELP_CLEAN" =~ (^|[^a-zA-Z0-9-])--nat-custom-subnet-ip-ranges([^a-zA-Z0-9-]|$) ]]; then
    echo "CLI supports --nat-custom-subnet-ip-ranges"
  else
    warn "--nat-custom-subnet-ip-ranges not found in nats update help; attempting it anyway and surfacing the real error."
  fi
  if ! gcloud compute routers nats update "$NAT" --router="$ROUTER" --region="$PRIV_REGION" --nat-custom-subnet-ip-ranges="${PRIV_SUBNET}:all" 2>/tmp/gsp399-natup.err; then
    warn "NAT update with subnet name failed: $(err_tail /tmp/gsp399-natup.err 8 | tr '\n' ' ') - trying subnet self-link form..."
    SUB_LINK=$(gcloud compute networks subnets describe "$PRIV_SUBNET" --region="$PRIV_REGION" --format="value(selfLink)" 2>/dev/null)
    [ -n "$SUB_LINK" ] || die "Could not read the self-link of subnet $PRIV_SUBNET."
    gcloud compute routers nats update "$NAT" --router="$ROUTER" --region="$PRIV_REGION" --nat-custom-subnet-ip-ranges="${SUB_LINK}:all" \
      || die "NAT update failed in both name and self-link forms. Remap $NAT to $PRIV_SUBNET in Network Services > Cloud NAT and rerun."
  fi
fi
START=$(date +%s); NAT_RETRIED=0
while :; do
  NAT_VERDICT="$(nat_verdict)"
  ELAPSED=$(( $(date +%s)-START )); echo " NAT verdict=[$NAT_VERDICT] elapsed=${ELAPSED}s"
  [ "$NAT_VERDICT" = "MATCH" ] && break
  if [ "$ELAPSED" -ge 90 ] && [ "$NAT_RETRIED" = "0" ]; then
    warn "NAT verdict still not MATCH after 90s - one corrective re-update..."
    gcloud compute routers nats update "$NAT" --router="$ROUTER" --region="$PRIV_REGION" --nat-custom-subnet-ip-ranges="${PRIV_SUBNET}:all" 2>/tmp/gsp399-natup2.err \
      || warn "corrective NAT re-update failed: $(err_tail /tmp/gsp399-natup2.err 8 | tr '\n' ' ')"
    NAT_RETRIED=1
  fi
  [ "$ELAPSED" -ge 180 ] && { gcloud compute routers nats describe "$NAT" --router="$ROUTER" --region="$PRIV_REGION"; die "NAT does not map $PRIV_SUBNET after update (verdict: $NAT_VERDICT)."; }
  sleep "$POLL_INTERVAL"
done
# Test outbound DNS from private-instance (IAP ssh; create IAP rule only if needed)
test_dns() { timeout 120 gcloud compute ssh private-instance --zone="$PRIV_ZONE" --tunnel-through-iap --force-key-file-overwrite --quiet --command="getent hosts example.com && curl -s -o /dev/null -w 'HTTP:%{http_code}' -m 10 https://example.com" 2>&1; }
dns_ok() { [[ "$1" =~ HTTP:(200|301|302) ]]; }
echo "Testing outbound DNS/HTTPS from private-instance (bounded)..."
OUT=$(test_dns); echo "$OUT" | tail -5
if ! dns_ok "$OUT"; then
  if [[ "$OUT" =~ [Pp]ermission\ denied|[Cc]onnection\ closed|[Tt]imed\ out|[Nn]o\ route ]]; then
    warn "The SSH leg itself looks broken (not just DNS) - ensuring the IAP rule, then retrying."
  fi
  echo "SSH/DNS test not clean; ensuring IAP SSH ingress (35.235.240.0/20) then retrying..."
  ensure_iap_rule
  START=$(date +%s)
  while :; do OUT=$(test_dns); echo "$OUT" | tail -3; dns_ok "$OUT" && break
    ELAPSED=$(( $(date +%s)-START ))
    [ "$ELAPSED" -ge 240 ] && { echo "NAT describe:"; gcloud compute routers nats describe "$NAT" --router="$ROUTER" --region="$PRIV_REGION"; echo "Routes:"; gcloud compute routes list --filter="network:$NETWORK" | head -20; die "Outbound DNS/HTTPS from private-instance still failing after 240s (NAT verdict was MATCH). See NAT/routes above; if SSH auth is the blocker, click Authorize once and rerun."; }
    sleep 15; done
fi
echo "Outbound DNS/HTTPS from private-instance verified."

echo "=== Task 3 ==="
# Target tag selection: prefer a tag naming the compromised VM, else the
# single tag, else prompt from the runtime list (items[0] is arbitrary).
COMP_TAGS_RAW="$(inst_field compromised-vm "$COMP_ZONE" "tags.items.list()")" || die "Could not read compromised-vm tags."
COMP_TAG=""
for t in $(printf '%s' "$COMP_TAGS_RAW" | tr ',' ' '); do
  case "$t" in *compromis*) COMP_TAG="$t" ;; esac
done
if [ -z "$COMP_TAG" ]; then
  TAG_COUNT=$(printf '%s' "$COMP_TAGS_RAW" | tr ',' '\n' | grep -c . || true)
  TAG_COUNT="$(printf '%s' "$TAG_COUNT" | tr -d '[:space:]')"; TAG_COUNT="${TAG_COUNT:-0}"
  if [ "$TAG_COUNT" = "1" ]; then
    COMP_TAG="$(printf '%s' "$COMP_TAGS_RAW" | tr ',' '\n' | head -1)"
  elif [ "$TAG_COUNT" -gt 1 ]; then
    echo "compromised-vm tags: $COMP_TAGS_RAW"
    local_tries=0
    while [ "$local_tries" -lt 3 ]; do
      if ! read -r -p "Type the network tag the Task 3 rules should target (from the list above): " COMP_TAG; then
        die "Input closed (EOF) while choosing the target tag."
      fi
      has_line "$(printf '%s' "$COMP_TAGS_RAW" | tr ',' '\n')" "$COMP_TAG" && break
      echo "not in list, retry"; COMP_TAG=""; local_tries=$((local_tries+1))
    done
    [ -n "$COMP_TAG" ] || die "No valid target tag chosen."
  else
    echo "compromised-vm has no network tag; adding tag compromised-vm"
    gcloud compute instances add-tags compromised-vm --zone="$COMP_ZONE" --tags=compromised-vm || die "Failed to add tag compromised-vm."
    COMP_TAG=compromised-vm
  fi
fi
echo "COMP_TAG=$COMP_TAG"
ensure_fw399 containment-deny-http DENY tcp:80 0.0.0.0/0 "$COMP_TAG"
FORENSICS_SOURCES="${BASTION_IP}/32"
[ -n "$BASTION_INTERNAL_IP" ] && FORENSICS_SOURCES="${BASTION_IP}/32,${BASTION_INTERNAL_IP}/32"
ensure_fw399 allow-forensics-ssh ALLOW tcp:22 "$FORENSICS_SOURCES" "$COMP_TAG"
# Also enforce deny in global policy (BEFORE_CLASSIC means a migrated allow-web could otherwise win)
TAGVAL=$(gcloud resource-manager tags values describe "$PROJECT_ID/vpc-tags/$COMP_TAG" --format="value(name)" 2>/dev/null || true)
if [ -z "$TAGVAL" ]; then
  run_create_or_exists "create tag value $COMP_TAG" gcloud resource-manager tags values create "$COMP_TAG" --parent="$PROJECT_ID/vpc-tags" || true
  TAGVAL=$(gcloud resource-manager tags values describe "$PROJECT_ID/vpc-tags/$COMP_TAG" --format="value(name)" 2>/dev/null || true)
fi
if [ -n "$TAGVAL" ]; then
  # Scan existing policy rules for an equivalent deny before creating one.
  GLOBAL_DENY=""
  RULES_JSON="$(policy_describe_json)" \
    || die "Could not describe global policy rules: $(err_tail /tmp/gsp399-pdesc.err 8 | tr '\n' ' ')"
  GLOBAL_DENY="$(printf '%s' "$RULES_JSON" | TAGVAL="$TAGVAL" python3 -c '
import json, os, sys
try:
    _d = json.load(sys.stdin)
    if isinstance(_d, list): _d = _d[0] if _d else {}
    rules = _d.get("rules") or [] if isinstance(_d, dict) else []
except Exception:
    print("PARSE_ERROR"); sys.exit(0)
tv = os.environ["TAGVAL"]
used = set()
for r in rules:
    used.add(r.get("priority"))
    if (r.get("action") or "").lower() != "deny": continue
    if (r.get("direction") or "INGRESS") != "INGRESS": continue
    m = r.get("match") or {}
    l4 = m.get("layer4Configs") or []
    tcp80 = any((c.get("ipProtocol") or "").lower() == "tcp" and "80" in [str(p) for p in (c.get("ports") or [])] for c in l4)
    tags = [t.get("name") or t.get("tagValue") or "" for t in (r.get("targetSecureTags") or [])]
    if tcp80 and tv in tags:
        print("EXISTS"); sys.exit(0)
for p in range(100, 121):
    if p not in used:
        print("FREE:%d" % p); sys.exit(0)
print("NONE")
' 2>/dev/null)"
  case "$GLOBAL_DENY" in
    EXISTS) echo "Global policy containment deny already present (verified equivalent)" ;;
    FREE:*)
      PRIO="${GLOBAL_DENY#FREE:}"
      gcloud compute network-firewall-policies rules create "$PRIO" --firewall-policy="$POLICY" $NFP_GLOBAL_RULECREATE --action=deny --direction=INGRESS --src-ip-ranges=0.0.0.0/0 --layer4-configs=tcp:80 --target-secure-tags="$TAGVAL" --description="containment-deny-http (global enforcement)" \
        || die "Global policy deny create at priority $PRIO failed. The classic containment rule exists, but BEFORE_CLASSIC_FIREWALL may let a migrated allow win - create the deny in VPC network > Firewall policies and rerun."
      echo "Global policy containment deny created at priority $PRIO"
      ;;
    *) die "Could not place the global containment deny (scan result: $GLOBAL_DENY). Inspect $POLICY rules and rerun." ;;
  esac
else
  warn "No secure tag value for $COMP_TAG; global deny skipped (classic rule created and verified). If the checker tests live HTTP through the global policy, bind the tag and rerun."
fi
# Flow logs: prefer an app-named subnet on the VPC, else the compromised subnet.
FLOW_SUBNET="$COMP_SUBNET"; FLOW_REGION="$COMP_REGION"
APP_SUBNET="$(gcloud compute networks subnets list --project="$PROJECT_ID" --format=json 2>/dev/null | NETWORK="$NETWORK" python3 -c '
import json, os, sys
try:
    subs = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for s in subs:
    net = (s.get("network") or "").rstrip("/").split("/")[-1]
    if net == os.environ["NETWORK"] and "app" in (s.get("name") or ""):
        print(s["name"] + "|" + (s.get("region") or "").rstrip("/").split("/")[-1]); break
' 2>/dev/null)"
if [ -n "$APP_SUBNET" ]; then
  FLOW_SUBNET="${APP_SUBNET%%|*}"; FLOW_REGION="${APP_SUBNET##*|}"
  echo "Flow-log subnet: $FLOW_SUBNET (app-named subnet on $NETWORK)"
else
  echo "Flow-log subnet: $FLOW_SUBNET (compromised-vm subnet; no app-named subnet found)"
fi
gcloud compute networks subnets update "$FLOW_SUBNET" --region="$FLOW_REGION" --enable-flow-logs \
  || die "Failed to enable flow logs on $FLOW_SUBNET."
START=$(date +%s); FLOW_RETRIED=0
while :; do
  EN=$(gcloud compute networks subnets describe "$FLOW_SUBNET" --region="$FLOW_REGION" --format="value(logConfig.enable)" 2>/dev/null || echo "")
  EN_NORM="$(normalize_state "$EN")"
  ELAPSED=$(( $(date +%s)-START )); echo " flowLogs enable=$EN elapsed=${ELAPSED}s"
  [ "$EN_NORM" = "TRUE" ] && break
  if [ "$ELAPSED" -ge 60 ] && [ "$FLOW_RETRIED" = "0" ]; then
    warn "Flow logs not reading back enabled after 60s - one corrective re-enable..."
    gcloud compute networks subnets update "$FLOW_SUBNET" --region="$FLOW_REGION" --enable-flow-logs \
      || warn "corrective flow-logs re-enable failed (poll continues to its bound)"
    FLOW_RETRIED=1
  fi
  [ "$ELAPSED" -ge 120 ] && { gcloud compute networks subnets describe "$FLOW_SUBNET" --region="$FLOW_REGION" --format="yaml(logConfig)"; die "Flow logs did not read back enabled on $FLOW_SUBNET. The Task 3 checker inspects this - enable VPC Flow Logs on the subnet and rerun."; }
  sleep "$POLL_INTERVAL"
done
echo "Flow logs verified enabled on $FLOW_SUBNET."
# Traffic tests (bounded, gated)
FAILURES=""
if [ -n "$COMP_EXT" ]; then
  echo "HTTP to compromised external IP (expect BLOCKED: connection never completes):"
  START=$(date +%s); HTTP_CLASS=""
  while :; do
    # curl prints 000 via -w AND exits nonzero on a blocked connection;
    # "|| echo 000" would concatenate to 000000 and classify as REACHABLE.
    CODE=$(curl -s -o /tmp/gsp399-http.out -w "%{http_code}" -m 8 "http://$COMP_EXT/" 2>/dev/null || true)
    CODE="$(printf '%s' "$CODE" | tr -d '[:space:]')"; [ -n "$CODE" ] || CODE=000
    HTTP_CLASS="$(classify_curl "$CODE")"
    ELAPSED=$(( $(date +%s)-START )); echo " code=$CODE class=$HTTP_CLASS elapsed=${ELAPSED}s"
    [ "$HTTP_CLASS" = "BLOCKED" ] && break
    [ "$ELAPSED" -ge 180 ] && break
    sleep "$POLL_INTERVAL"
  done
  if [ "$HTTP_CLASS" != "BLOCKED" ]; then
    FAILURES="$FAILURES http-reachable(code=$CODE)"
    warn "HTTP still reaches compromised-vm (class=$HTTP_CLASS). Containment verdicts above were MATCH - check for a higher-priority allow in $POLICY or a classic allow rule shadowing the deny."
    print_policy_rules | head -20 || true
  else
    echo "Containment verified live: HTTP to $COMP_EXT is blocked."
  fi
else
  warn "compromised-vm has no external IP; live HTTP containment test skipped (rule verdicts above are the evidence)."
fi
if [ -n "$BASTION_NAME" ]; then
  echo "SSH port check bastion -> compromised internal $COMP_IP:22 (expect open):"
  SSH_OUT="$(timeout 120 gcloud compute ssh "$BASTION_NAME" --zone="$BASTION_ZONE" --tunnel-through-iap --force-key-file-overwrite --quiet --command="timeout 6 bash -c '</dev/tcp/$COMP_IP/22' && echo SSH_PORT_OPEN || echo SSH_PORT_CLOSED" 2>&1 || true)"
  echo "$SSH_OUT" | tail -3
  case "$SSH_OUT" in *SSH_PORT_OPEN*)
    echo "Forensics path verified live: bastion can reach compromised-vm:22."
    ;;
  *)
    FAILURES="$FAILURES ssh-port-closed"
    warn "Bastion -> compromised:22 did not open. allow-forensics-ssh sources: $FORENSICS_SOURCES (bastion internal IP must be among them for intra-VPC traffic)."
    ;;
  esac
else
  warn "Bastion name not detected; SSH port test skipped (rule verdicts above are the evidence)."
fi
if [ -n "$FAILURES" ]; then
  die "Task 3 live verification FAILED:$FAILURES - see diagnostics above, fix, and rerun (resume-safe)."
fi
echo "=== DONE marker=$MARKER network=$NETWORK policy=$POLICY nat=$NAT bastion_ip=$BASTION_IP comp_subnet=$COMP_SUBNET flow_subnet=$FLOW_SUBNET ==="
echo "Click Check my progress for Tasks 1-3."
}

if [ "${GSP399_LIB_ONLY:-}" != "1" ]; then
  main "$@"
fi
