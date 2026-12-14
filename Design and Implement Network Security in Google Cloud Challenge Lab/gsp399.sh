#!/usr/bin/env bash
# GSP399 Design and Implement Network Security in Google Cloud: Challenge Lab (course 1736)
# SCRIPT_MARKER=fix1-2026-12-14
set -u
MARKER="fix1-2026-12-14"
echo "=== GSP399 marker=$MARKER ==="

classify_curl() { # code body -> PASS/RETRY/BLOCKED/FAIL
  case "$1" in
    200|301|302) echo PASS ;;
    000) echo BLOCKED ;;
    403) echo BLOCKED ;;
    502|503) echo RETRY ;;
    *) echo FAIL ;;
  esac
}
check_api() {
  if gcloud services list --enabled --format="value(config.name)" 2>/dev/null | grep -qx "$1"; then echo "API $1 enabled";
  else echo "WARN $1 not enabled; trying enable (warn-continue)"; gcloud services enable "$1" 2>&1 | tail -1 || echo "WARN enable $1 failed - continuing"; fi
}
# CLI capability checks (runtime help)
for c in "beta compute firewall-rules migrate" "compute network-firewall-policies associations create" "resource-manager tags keys create" "compute routers nats update"; do
  if gcloud $c --help >/dev/null 2>&1; then echo "CLI ok: gcloud $c"; else echo "WARN CLI missing: gcloud $c (check gcloud version; REST fallback for firewall policies: compute.googleapis.com/v1/projects/$PROJECT_ID/global/firewallPolicies)"; fi
done

PROJECT_ID=$(gcloud config get-value project 2>/dev/null)
if [ -z "$PROJECT_ID" ] || [ "$PROJECT_ID" = "(unset)" ]; then
  while :; do read -p "Copy PROJECT_ID from lab panel: " PROJECT_ID; echo "$PROJECT_ID" | grep -Eq '^[a-z][a-z0-9-]{4,28}[a-z0-9]$' && break; echo invalid; done
fi
export PROJECT_ID; echo "PROJECT_ID=$PROJECT_ID"
check_api compute.googleapis.com; check_api cloudresourcemanager.googleapis.com

# ---------- Runtime discovery (never trust guide names blindly) ----------
echo "Networks:"; gcloud compute networks list --format="value(name)"
NETWORK=""
if gcloud compute networks list --format="value(name)" | grep -qx unified-vpc; then NETWORK=unified-vpc;
elif gcloud compute networks list --format="value(name)" | grep -qx unified-network; then NETWORK=unified-network; echo "NOTE: lab text says unified-vpc but runtime network is unified-network; using runtime name"; fi
if [ -z "$NETWORK" ]; then
  echo "ERROR: unified-vpc not in runtime list above."
  while :; do read -p "Type the exact VPC name from the list above: " NETWORK; gcloud compute networks describe "$NETWORK" >/dev/null 2>&1 && break; echo "not found, retry"; done
fi
echo "NETWORK=$NETWORK"
echo "Instances:"; gcloud compute instances list --format="table(name,zone,status,networkInterfaces[0].network,networkInterfaces[0].subnetwork,networkInterfaces[0].accessConfigs[0].natIP,tags.items)"
inst_field() { gcloud compute instances describe "$1" --zone="$2" --format="value($3)" 2>/dev/null; }
find_vm() { gcloud compute instances list --filter="name=$1" --format="value(name,zone)" | head -1; }
PRIV=$(find_vm private-instance); COMP=$(find_vm compromised-vm)
[ -z "$PRIV" ] && { echo "ERROR: private-instance missing from runtime list"; exit 1; }
[ -z "$COMP" ] && { echo "ERROR: compromised-vm missing from runtime list"; exit 1; }
PRIV_ZONE=$(echo "$PRIV"|awk '{print $2}'); COMP_ZONE=$(echo "$COMP"|awk '{print $2}')
PRIV_SUBNET=$(inst_field private-instance "$PRIV_ZONE" "networkInterfaces[0].subnetwork" | awk -F/ '{print $NF}')
COMP_SUBNET=$(inst_field compromised-vm "$COMP_ZONE" "networkInterfaces[0].subnetwork" | awk -F/ '{print $NF}')
PRIV_REGION=$(echo "$PRIV_ZONE" | sed 's/-[a-z]$//'); COMP_REGION=$(echo "$COMP_ZONE" | sed 's/-[a-z]$//')
COMP_IP=$(inst_field compromised-vm "$COMP_ZONE" "networkInterfaces[0].networkIP")
COMP_EXT=$(inst_field compromised-vm "$COMP_ZONE" "networkInterfaces[0].accessConfigs[0].natIP")
echo "private-instance zone=$PRIV_ZONE region=$PRIV_REGION subnet=$PRIV_SUBNET"
echo "compromised-vm zone=$COMP_ZONE region=$COMP_REGION subnet=$COMP_SUBNET ip=$COMP_IP ext=${COMP_EXT:-none}"
BASTION_LINE=$(gcloud compute instances list --filter="name~bastion" --format="value(name,zone,networkInterfaces[0].accessConfigs[0].natIP)" | head -1)
BASTION_NAME=""; BASTION_ZONE=""; BASTION_IP=""
if [ -n "$BASTION_LINE" ]; then BASTION_NAME=$(echo "$BASTION_LINE"|awk '{print $1}'); BASTION_ZONE=$(echo "$BASTION_LINE"|awk '{print $2}'); BASTION_IP=$(echo "$BASTION_LINE"|awk '{print $3}'); fi
if [ -z "$BASTION_IP" ]; then
  echo "Bastion external IP not auto-detected from runtime list."
  while :; do read -p "Copy bastion host external IP from lab panel/instance list: " BASTION_IP; echo "$BASTION_IP" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$' && break; echo invalid IPv4; done
fi
echo "BASTION name=${BASTION_NAME:-unknown} zone=${BASTION_ZONE:-unknown} ip=$BASTION_IP"

# ---------- Task 1: migrate legacy -> global policy unified-fw-policy ----------
echo "=== Task 1 ==="
gcloud compute firewall-rules list --filter="network:$NETWORK" --format="table(name,direction,priority,disabled,targetTags,sourceTags,allowed)"
LEGACY_JSON=$(gcloud compute firewall-rules list --filter="network:$NETWORK" --format=json)
echo "$LEGACY_JSON" > /tmp/gsp399-legacy.json
python3 - <<'PY'
import json
rules=json.load(open('/tmp/gsp399-legacy.json'))
tagged=[]; untagged=[]; egress=[]
for r in rules:
    n=r['name']
    if 'egress' in n: egress.append(n); continue
    if n in ('containment-deny-http','allow-forensics-ssh','allow-iap-ssh'): continue
    (tagged if (r.get('targetTags') or r.get('sourceTags')) else untagged).append(n)
open('/tmp/gsp399-exclude.txt','w').write('\n'.join(tagged+egress+['.*egress.*'])+'\n')
open('/tmp/gsp399-legacy-names.txt','w').write('\n'.join(tagged+untagged)+'\n')
tags=sorted({t for r in rules for t in (r.get('targetTags') or [])+(r.get('sourceTags') or [])})
open('/tmp/gsp399-tags.txt','w').write('\n'.join(tags)+'\n')
print('tagged:',tagged); print('untagged:',untagged); print('egress-baseline(excluded,kept):',egress); print('legacy tags:',tags)
PY
POLICY=unified-fw-policy
if gcloud compute network-firewall-policies describe "$POLICY" --global-firewall-policy >/dev/null 2>&1; then
  echo "RESUME: $POLICY exists; skipping phase-1 migrate"
else
  echo "Phase 1: migrate untagged (exclude tagged + *egress*)..."
  gcloud beta compute firewall-rules migrate --source-network="$NETWORK" --target-firewall-policy="$POLICY" --force --exclusion-patterns-file=/tmp/gsp399-exclude.txt || { echo "Phase1 migrate failed; diagnostics:"; gcloud compute firewall-rules list --filter="network:$NETWORK"; exit 1; }
fi
# Secure IAM tags
echo "Exporting tag mapping..."
gcloud beta compute firewall-rules migrate --source-network="$NETWORK" --export-tag-mapping --tag-mapping-file=/tmp/gsp399-tag-map.json || echo "WARN export-tag-mapping failed (may already be migrated); continuing with runtime tags"
[ -f /tmp/gsp399-tag-map.json ] && { echo "tag_map.json:"; head -c 1500 /tmp/gsp399-tag-map.json; echo; }
if gcloud resource-manager tags keys describe "$PROJECT_ID/vpc-tags" >/dev/null 2>&1; then echo "tag key vpc-tags exists"; else
  gcloud resource-manager tags keys create vpc-tags --parent="projects/$PROJECT_ID" --purpose=GCE_FIREWALL --purpose-data="network=$PROJECT_ID/$NETWORK" || echo "WARN tag key create failed (may exist under different parent; check output)"
fi
while read -r TAG; do [ -z "$TAG" ] && continue
  if gcloud resource-manager tags values describe "$PROJECT_ID/vpc-tags/$TAG" >/dev/null 2>&1; then echo "tag value $TAG exists"; else gcloud resource-manager tags values create "$TAG" --parent="$PROJECT_ID/vpc-tags" || echo "WARN value $TAG create failed"; fi
done < /tmp/gsp399-tags.txt
# Fill tag_map.json: {"<network-tag>": "tagValues/<numeric>", "sa:<email>": "tagValues/<numeric>"}
if [ -f /tmp/gsp399-tag-map.json ]; then
python3 - <<'PY'
import json, subprocess, os, re
P=os.environ['PROJECT_ID']
m=json.load(open('/tmp/gsp399-tag-map.json'))
def valname(k):
    if k.startswith('sa:'): return 'sa-'+re.sub(r'[^a-z0-9-]','-',k[3:].split('@')[0].lower())
    return k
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
json.dump(m,open('/tmp/gsp399-tag-map.json','w'),indent=2)
PY
echo "Filled tag_map.json:"; cat /tmp/gsp399-tag-map.json
echo "Binding secure tags to instances via migration tool..."
gcloud beta compute firewall-rules migrate --source-network="$NETWORK" --tag-mapping-file=/tmp/gsp399-tag-map.json --bind-tags-to-instances --force || echo "WARN bind-tags-to-instances failed; manual bindings next"
fi
# Bind secure tags to VMs carrying matching legacy tags (idempotent)
gcloud compute instances list --format=json > /tmp/gsp399-vms.json
python3 - <<'PY' > /tmp/gsp399-bind.sh
import json
vms=json.load(open('/tmp/gsp399-vms.json')); tags=[t.strip() for t in open('/tmp/gsp399-tags.txt') if t.strip()]
for vm in vms:
    zone=vm['zone'].split('/')[-1]; name=vm['name']
    for t in (vm.get('tags',{}).get('items') or []):
        if t in tags:
            print(f'gcloud resource-manager tags bindings create --tag-value="$PROJECT_ID/vpc-tags/{t}" --parent="//compute.googleapis.com/projects/$PROJECT_ID/zones/{zone}/instances/{name}" 2>/dev/null || echo "bind {t}->{name} exists/failed (continuing)"')
PY
bash /tmp/gsp399-bind.sh
echo "Phase 2: migrate tagged rules with IAM tag mapping..."
if [ -f /tmp/gsp399-tag-map.json ]; then
  gcloud beta compute firewall-rules migrate --source-network="$NETWORK" --target-firewall-policy="$POLICY" --force --tag-mapping-file=/tmp/gsp399-tag-map.json || { echo "Phase2 with tag-mapping-file failed; retrying plain migrate (secure tags now exist/bound)..."; gcloud beta compute firewall-rules migrate --source-network="$NETWORK" --target-firewall-policy="$POLICY" --force || echo "WARN phase2 migrate failed; inspect policy rules below"; }
else
  gcloud beta compute firewall-rules migrate --source-network="$NETWORK" --target-firewall-policy="$POLICY" --force || echo "WARN phase2 migrate failed"
fi
# Poll policy rules + association + enforcement (bounded)
START=$(date +%s); WANT=$(grep -c . /tmp/gsp399-legacy-names.txt || echo 0)
while :; do
  GOT=$(gcloud compute network-firewall-policies rules list --firewall-policy="$POLICY" --global-firewall-policy --format="value(priority)" 2>/dev/null | grep -c . || echo 0)
  ELAPSED=$(( $(date +%s)-START )); echo " policy rules=$GOT want>=$WANT elapsed=${ELAPSED}s"
  [ "$GOT" -ge "$WANT" ] && break
  [ "$ELAPSED" -ge 300 ] && { echo "WARN policy rule count below legacy count after 300s; continuing to association (checker may still pass phase checks). Rules:"; gcloud compute network-firewall-policies rules list --firewall-policy="$POLICY" --global-firewall-policy; break; }
  sleep 10
done
if gcloud compute network-firewall-policies associations list --firewall-policy="$POLICY" --global-firewall-policy --format="value(attachmentTarget)" | grep -q "$NETWORK"; then echo "association exists"; else
  gcloud compute network-firewall-policies associations create --firewall-policy="$POLICY" --network="$NETWORK" --global-firewall-policy || echo "WARN association create failed (may exist)"
fi
START=$(date +%s)
while :; do
  if gcloud compute network-firewall-policies associations list --firewall-policy="$POLICY" --global-firewall-policy --format="value(attachmentTarget)" | grep -q "$NETWORK"; then echo "association confirmed"; break; fi
  ELAPSED=$(( $(date +%s)-START )); [ "$ELAPSED" -ge 180 ] && { echo "TIMEOUT association poll"; gcloud compute network-firewall-policies associations list --firewall-policy="$POLICY" --global-firewall-policy; break; }
  sleep 10
done
gcloud compute networks update "$NETWORK" --network-firewall-policy-enforcement-order=BEFORE_CLASSIC_FIREWALL
echo "Enforcement read-back:"; gcloud compute networks describe "$NETWORK" --format="value(networkFirewallPolicyEnforcementOrder)"
gcloud compute network-firewall-policies rules list --firewall-policy="$POLICY" --global-firewall-policy --format="table(priority,action,direction,match.layer4Configs,match.srcIpRanges,targetSecureTags)"

echo "PAUSE: click Check my progress for Task 1 (migration+association) now. Legacy rules still exist for that check."
read -p "Press Enter after Task 1 check to disable+delete legacy rules (baseline *egress* kept)..." _
while read -r R; do [ -z "$R" ] && continue
  case "$R" in *egress*) echo "keep baseline $R"; continue;; esac
  if gcloud compute firewall-rules describe "$R" >/dev/null 2>&1; then
    gcloud compute firewall-rules update "$R" --disabled || true
    gcloud compute firewall-rules delete "$R" -q && echo "deleted legacy $R"
  else echo "RESUME: legacy $R already gone"; fi
done < /tmp/gsp399-legacy-names.txt
echo "Remaining classic rules:"; gcloud compute firewall-rules list --filter="network:$NETWORK" --format="value(name)"

# ---------- Task 2: Cloud NAT remediation ----------
echo "=== Task 2 ==="
gcloud compute routers list --format="table(name,region,network,nats[].name)"
ROUTER=unified-router; NAT=unified-nat
if ! gcloud compute routers describe "$ROUTER" --region="$PRIV_REGION" >/dev/null 2>&1; then
  echo "unified-router not found in $PRIV_REGION; runtime routers above."
  ROUTER=$(gcloud compute routers list --filter="network:$NETWORK AND region:$PRIV_REGION" --format="value(name)" | head -1)
  [ -z "$ROUTER" ] && { echo "ERROR: no router for $NETWORK in $PRIV_REGION"; exit 1; }
  echo "Using runtime router=$ROUTER"
fi
NAT=$(gcloud compute routers describe "$ROUTER" --region="$PRIV_REGION" --format="value(nats[0].name)")
echo "ROUTER=$ROUTER NAT=$NAT (runtime-validated)"
gcloud compute routers nats describe "$NAT" --router="$ROUTER" --region="$PRIV_REGION" --format="yaml(name,sourceSubnetworkIpRangesToNat,subnetworks[].name)" || true
CUR_SUBS=$(gcloud compute routers nats describe "$NAT" --router="$ROUTER" --region="$PRIV_REGION" --format="value(subnetworks[].name)" 2>/dev/null)
MODE=$(gcloud compute routers nats describe "$NAT" --router="$ROUTER" --region="$PRIV_REGION" --format="value(sourceSubnetworkIpRangesToNat)" 2>/dev/null)
echo "NAT mode=$MODE subnetworks=[$CUR_SUBS] correct subnet=$PRIV_SUBNET"
if echo "$CUR_SUBS" | grep -q "$PRIV_SUBNET" && [ "$MODE" = "LIST_OF_SUBNETWORKS" ]; then echo "RESUME: NAT already maps correct subnet";
else
  gcloud compute routers nats update "$NAT" --router="$ROUTER" --region="$PRIV_REGION" --nat-custom-subnet-ip-ranges="${PRIV_SUBNET}:all" || { echo "NAT update failed; trying subnet self-link form..."; SUB_LINK=$(gcloud compute networks subnets describe "$PRIV_SUBNET" --region="$PRIV_REGION" --format="value(selfLink)"); gcloud compute routers nats update "$NAT" --router="$ROUTER" --region="$PRIV_REGION" --nat-custom-subnet-ip-ranges="${SUB_LINK}:all"; }
fi
START=$(date +%s)
while :; do
  NOW=$(gcloud compute routers nats describe "$NAT" --router="$ROUTER" --region="$PRIV_REGION" --format="value(subnetworks[].name,sourceSubnetworkIpRangesToNat)" 2>/dev/null)
  ELAPSED=$(( $(date +%s)-START )); echo " NAT now=[$NOW] elapsed=${ELAPSED}s"
  echo "$NOW" | grep -q "$PRIV_SUBNET" && break
  [ "$ELAPSED" -ge 180 ] && { echo "TIMEOUT NAT poll; diagnostics:"; gcloud compute routers nats describe "$NAT" --router="$ROUTER" --region="$PRIV_REGION"; break; }
  sleep 10
done
# Test outbound DNS from private-instance (IAP ssh; create IAP rule only if needed)
test_dns() { gcloud compute ssh private-instance --zone="$PRIV_ZONE" --tunnel-through-iap --force-key-file-overwrite --command="getent hosts example.com && curl -s -o /dev/null -w 'HTTP:%{http_code}' -m 10 https://example.com" 2>&1; }
echo "Testing outbound DNS/HTTPS from private-instance (bounded)..."
OUT=$(test_dns); echo "$OUT" | tail -5
if ! echo "$OUT" | grep -q "HTTP:200\|HTTP:301\|HTTP:302"; then
  echo "SSH/DNS test not clean; ensuring IAP SSH ingress (35.235.240.0/20) then retrying..."
  gcloud compute firewall-rules create allow-iap-ssh --network="$NETWORK" --direction=INGRESS --action=ALLOW --rules=tcp:22 --source-ranges=35.235.240.0/20 --priority=1000 2>/dev/null || echo "allow-iap-ssh exists"
  START=$(date +%s)
  while :; do OUT=$(test_dns); echo "$OUT" | tail -3; echo "$OUT" | grep -q "HTTP:200\|HTTP:301\|HTTP:302" && break
    ELAPSED=$(( $(date +%s)-START )); [ "$ELAPSED" -ge 240 ] && { echo "WARN DNS test still failing after 240s. NAT describe:"; gcloud compute routers nats describe "$NAT" --router="$ROUTER" --region="$PRIV_REGION"; echo "Routes:"; gcloud compute routes list --filter="network:$NETWORK" | head -20; break; }
    sleep 20; done
fi

# ---------- Task 3: containment + forensics + flow logs ----------
echo "=== Task 3 ==="
COMP_TAG=$(inst_field compromised-vm "$COMP_ZONE" "tags.items[0]")
if [ -z "$COMP_TAG" ]; then echo "compromised-vm has no network tag; adding tag compromised-vm"; gcloud compute instances add-tags compromised-vm --zone="$COMP_ZONE" --tags=compromised-vm; COMP_TAG=compromised-vm; fi
echo "COMP_TAG=$COMP_TAG"
mk_rule() { # name action rules source
  if gcloud compute firewall-rules describe "$1" >/dev/null 2>&1; then
    echo "RESUME: $1 exists; updating fields"
    gcloud compute firewall-rules update "$1" --action="$2" --rules="$3" --source-ranges="$4" --target-tags="$COMP_TAG" --priority=1000 2>/dev/null || gcloud compute firewall-rules update "$1" --source-ranges="$4" --target-tags="$COMP_TAG" --priority=1000 || true
    gcloud compute firewall-rules update "$1" --no-disabled 2>/dev/null || true
    ACT=$(gcloud compute firewall-rules describe "$1" --format="value(action)" 2>/dev/null)
    if [ "$ACT" != "$2" ]; then echo "action mismatch ($ACT != $2); recreating $1"; gcloud compute firewall-rules delete "$1" -q; gcloud compute firewall-rules create "$1" --network="$NETWORK" --direction=INGRESS --action="$2" --rules="$3" --source-ranges="$4" --target-tags="$COMP_TAG" --priority=1000; fi
  else gcloud compute firewall-rules create "$1" --network="$NETWORK" --direction=INGRESS --action="$2" --rules="$3" --source-ranges="$4" --target-tags="$COMP_TAG" --priority=1000; fi
  gcloud compute firewall-rules describe "$1" --format="value(name,action,priority,targetTags,sourceRanges,allowed,denied)"
}
mk_rule containment-deny-http DENY tcp:80 0.0.0.0/0
mk_rule allow-forensics-ssh ALLOW tcp:22 "${BASTION_IP}/32"
# Also enforce deny in global policy (BEFORE_CLASSIC means a migrated allow-web could otherwise win)
if gcloud compute network-firewall-policies rules describe 100 --firewall-policy="$POLICY" --global-firewall-policy >/dev/null 2>&1; then echo "global policy priority 100 exists (check it is containment deny)";
else
  TAGVAL=$(gcloud resource-manager tags values describe "$PROJECT_ID/vpc-tags/$COMP_TAG" --format="value(name)" 2>/dev/null)
  if [ -n "$TAGVAL" ]; then
    gcloud compute network-firewall-policies rules create 100 --firewall-policy="$POLICY" --global-firewall-policy --action=deny --direction=INGRESS --src-ip-ranges=0.0.0.0/0 --layer4-configs=tcp:80 --target-secure-tags="$TAGVAL" --description="containment-deny-http (global enforcement)" || echo "WARN global deny create failed; classic containment-deny-http still in place"
  else echo "NOTE: no secure tag value for $COMP_TAG; global deny skipped (classic rule created). If checker tests live HTTP via global allow, bind tag and rerun."; fi
fi
# Flow logs on application subnet (compromised-vm subnet)
gcloud compute networks subnets update "$COMP_SUBNET" --region="$COMP_REGION" --enable-flow-logs
START=$(date +%s)
while :; do
  EN=$(gcloud compute networks subnets describe "$COMP_SUBNET" --region="$COMP_REGION" --format="value(logConfig.enable)" 2>/dev/null)
  ELAPSED=$(( $(date +%s)-START )); echo " flowLogs enable=$EN elapsed=${ELAPSED}s"
  [ "$EN" = "True" ] && break
  [ "$ELAPSED" -ge 120 ] && { echo "WARN flow log poll timeout"; gcloud compute networks subnets describe "$COMP_SUBNET" --region="$COMP_REGION" --format="yaml(logConfig)"; break; }
  sleep 10
done
# Traffic tests (bounded)
if [ -n "$COMP_EXT" ]; then
  echo "HTTP to compromised external IP (expect BLOCKED/timeout):"
  CODE=$(curl -s -o /tmp/gsp399-http.out -w "%{http_code}" -m 8 "http://$COMP_EXT/" || echo 000); echo " code=$CODE class=$(classify_curl "$CODE" '')"
fi
if [ -n "$BASTION_NAME" ]; then
  echo "SSH port check bastion -> compromised internal $COMP_IP:22 (expect open):"
  gcloud compute ssh "$BASTION_NAME" --zone="$BASTION_ZONE" --tunnel-through-iap --force-key-file-overwrite --command="timeout 6 bash -c '</dev/tcp/$COMP_IP/22' && echo SSH_PORT_OPEN || echo SSH_PORT_CLOSED" 2>&1 | tail -3 || echo "WARN bastion ssh test failed (IAP/auth); rules read-back above is the evidence"
fi
echo "=== DONE marker=$MARKER network=$NETWORK policy=$POLICY nat=$NAT bastion_ip=$BASTION_IP comp_subnet=$COMP_SUBNET ==="
echo "Click Check my progress for Tasks 1-3."
