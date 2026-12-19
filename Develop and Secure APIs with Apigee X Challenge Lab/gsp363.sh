#!/usr/bin/env bash
# GSP363 Develop and Secure APIs with Apigee X: Challenge Lab (course 714)
# SCRIPT_MARKER=fix17-2026-12-19
# fix5 (2026-12-18 sweep vs GSP399/GSP322 live error classes): every JSON
# consumer normalises list-wrapped payloads ([{...}]); the prompted Project
# ID is persisted into gcloud config (the CLI ignores GOOGLE_CLOUD_PROJECT,
# so the prompt path ran later gcloud calls against an unset project);
# ssh gets a gated ConnectTimeout and the remote curl a -m cap so a hung
# connect fails into the poll counters instead of stalling the poll.
set -u
MARKER="fix17-2026-12-19"

# ---------- globals (initialised before first use; set -u safe) ----------
PROJECT_ID=""; PROJECT_NUMBER=""; INSTANCE_NAME=""; ENV_NAME="eval"; SA=""
ENVGROUP_NAME=""; HOSTNAME_EVAL=""; REV=""; LATEST=""; KEY=""
API_CODE=""; API_BODY=""; API_ERR=""
VM_CODE=""; VM_BODY=""; VM_ERR=""; VM_RC=0
WORK=""; TEST_ZONE=""; SKIP_DEPLOY=0

die() { echo "ERROR: $*" >&2; exit 1; }
elapsed_since() { echo $(( $(date +%s) - $1 )); }

# ---------- pure parsers (mock-tested; stdin JSON -> stdout) ----------
normalize_state() { # trim, uppercase, strip enum prefixes
  local s=""
  s=$(printf %s "${1:-}" | tr 'a-z' 'A-Z' | tr -d ' \t\r\n')
  s=${s#JOB_STATE_}; s=${s#STATE_}
  printf %s "$s"
}

classify_http() { # $1=code $2=body ; echoes PASS/RETRY/IAM/APP404/FAIL
  local code="${1:-000}"; local body="${2:-}"
  case "$code" in
    200) echo PASS ;;
    401|403) echo IAM ;;
    429) echo RETRY ;;
    404)
      if printf %s "$body" | grep -qi "Cannot GET\|Cannot POST"; then echo APP404
      elif printf %s "$body" | grep -qi "Unable to identify proxy"; then echo RETRY
      elif printf %s "$body" | grep -qi "faultstring"; then echo FAIL
      else echo RETRY; fi ;;
    500|502|503|504|000) echo RETRY ;;
    *) echo FAIL ;;
  esac
}

pick_instance_name() { # stdin: instances list JSON -> short name (may be empty); rc2 parse, rc3 error-obj
  python3 -c '
import json,sys
raw=sys.stdin.read()
try: d=json.loads(raw)
except Exception as e: print("PARSE_FAIL "+str(e),file=sys.stderr); sys.exit(2)
if isinstance(d,dict) and "error" in d: print("ERROR_OBJ "+json.dumps(d["error"])[:300],file=sys.stderr); sys.exit(3)
if isinstance(d,list): d=d[0] if d and isinstance(d[0],dict) and "instances" in d[0] else {"instances":d}
insts=d.get("instances",[]) if isinstance(d,dict) else []
cands=[]
for i in insts:
    if not isinstance(i,dict): continue
    n=str(i.get("name","")).strip()
    if not n: continue
    short=n.rstrip("/").split("/")[-1]
    st=str(i.get("state","")).strip().upper()
    cands.append((short,st))
if not cands: sys.exit(0)
cands.sort(key=lambda c:(0 if c[1]=="ACTIVE" else 1, 0 if "eval" in c[0] else 1))
print(cands[0][0])
'
}

instance_state_of() { # stdin: single instance JSON -> "STATE LOCATION" normalised state
  python3 -c '
import json,sys
raw=sys.stdin.read()
try: d=json.loads(raw)
except Exception as e: print("PARSE_FAIL "+str(e),file=sys.stderr); sys.exit(2)
if isinstance(d,dict) and "error" in d: print("ERROR_OBJ "+json.dumps(d["error"])[:300],file=sys.stderr); sys.exit(3)
if isinstance(d,list): d=d[0] if d and isinstance(d[0],dict) else {}
st=str(d.get("state","")).strip().upper().replace("STATE_","")
print((st or "EMPTY")+" "+str(d.get("location","")))
'
}

parse_env_names() { # stdin: environments list JSON (strings, objects, or dict) -> space-joined names
  python3 -c '
import json,sys
raw=sys.stdin.read()
try: d=json.loads(raw)
except Exception as e: print("PARSE_FAIL "+str(e),file=sys.stderr); sys.exit(2)
if isinstance(d,dict) and "error" in d: print("ERROR_OBJ "+json.dumps(d["error"])[:300],file=sys.stderr); sys.exit(3)
if isinstance(d,list) and d and isinstance(d[0],dict) and "environments" in d[0]: d=d[0]
items=d if isinstance(d,list) else (d.get("environments",[]) if isinstance(d,dict) else [])
names=[]
for it in items:
    if isinstance(it,str): names.append(it.strip().rstrip("/").split("/")[-1])
    elif isinstance(it,dict):
        n=str(it.get("name","")).strip()
        if n: names.append(n.rstrip("/").split("/")[-1])
print(" ".join(x for x in names if x))
'
}

parse_policy_names() { # stdin: policies list JSON (bare list, {"policy":[...]}, {"policies":[...]}; strings or objects) -> space-joined names
  python3 -c '
import json,sys
raw=sys.stdin.read()
try: d=json.loads(raw)
except Exception as e: print("PARSE_FAIL "+str(e),file=sys.stderr); sys.exit(2)
if isinstance(d,dict) and "error" in d: print("ERROR_OBJ "+json.dumps(d["error"])[:300],file=sys.stderr); sys.exit(3)
if isinstance(d,list) and d and isinstance(d[0],dict) and ("policy" in d[0] or "policies" in d[0]): d=d[0]
if isinstance(d,list): items=d
elif isinstance(d,dict): items=d.get("policy") or d.get("policies") or []
else: items=[]
names=[]
for it in items:
    if isinstance(it,str): names.append(it.strip().rstrip("/").split("/")[-1])
    elif isinstance(it,dict):
        n=str(it.get("name","")).strip()
        if n: names.append(n.rstrip("/").split("/")[-1])
print(" ".join(x for x in names if x))
'
}

env_state_of() { # stdin: single environment JSON -> normalised state
  python3 -c '
import json,sys
raw=sys.stdin.read()
try: d=json.loads(raw)
except Exception as e: print("PARSE_FAIL "+str(e),file=sys.stderr); sys.exit(2)
if isinstance(d,dict) and "error" in d: print("ERROR_OBJ "+json.dumps(d["error"])[:300],file=sys.stderr); sys.exit(3)
if isinstance(d,list): d=d[0] if d and isinstance(d[0],dict) else {}
st=str(d.get("state","")).strip().upper().replace("STATE_","")
print(st or "EMPTY")
'
}

pick_envgroup() { # stdin: envgroups list JSON -> "GROUP HOSTNAME STATE" (prefer ACTIVE + eval.example.com)
  python3 -c '
import json,sys
raw=sys.stdin.read()
try: d=json.loads(raw)
except Exception as e: print("PARSE_FAIL "+str(e),file=sys.stderr); sys.exit(2)
if isinstance(d,dict) and "error" in d: print("ERROR_OBJ "+json.dumps(d["error"])[:300],file=sys.stderr); sys.exit(3)
if isinstance(d,list) and d and isinstance(d[0],dict) and "environmentGroups" in d[0]: d=d[0]
if isinstance(d,dict) and "hostnames" in d: groups=[d]
elif isinstance(d,dict): groups=d.get("environmentGroups",[])
elif isinstance(d,list): groups=d
else: groups=[]
cands=[]
for g in groups:
    if not isinstance(g,dict): continue
    name=str(g.get("name","")).strip().rstrip("/").split("/")[-1]
    hosts=[str(h).strip() for h in g.get("hostnames",[]) if str(h).strip()]
    st=str(g.get("state","")).strip().upper().replace("STATE_","")
    if not name or not hosts: continue
    host="eval.example.com" if "eval.example.com" in hosts else hosts[0]
    cands.append((name,host,st))
if not cands: sys.exit(0)
cands.sort(key=lambda c:(0 if c[2]=="ACTIVE" else 1, 0 if c[1]=="eval.example.com" else 1))
print(cands[0][0]+" "+cands[0][1]+" "+(cands[0][2] or "EMPTY"))
'
}

attachment_envs() { # stdin: attachments JSON -> space-joined env short names
  python3 -c '
import json,sys
raw=sys.stdin.read()
try: d=json.loads(raw)
except Exception as e: print("PARSE_FAIL "+str(e),file=sys.stderr); sys.exit(2)
if isinstance(d,dict) and "error" in d: print("ERROR_OBJ "+json.dumps(d["error"])[:300],file=sys.stderr); sys.exit(3)
if isinstance(d,list): d=d[0] if d and isinstance(d[0],dict) and "attachments" in d[0] else {"attachments":d}
atts=d.get("attachments",[]) if isinstance(d,dict) else []
names=[]
for a in atts:
    if isinstance(a,dict):
        e=str(a.get("environment","")).strip()
        if e: names.append(e.rstrip("/").split("/")[-1])
print(" ".join(names))
'
}

deployment_verdict() { # stdin: deployment(s) JSON -> READY/ERROR/IN_PROGRESS/EMPTY/ERROR_OBJ; aggregates all entries
  python3 -c '
import json,sys
raw=sys.stdin.read()
try: d=json.loads(raw)
except Exception as e: print("PARSE_FAIL"); sys.exit(2)
if isinstance(d,dict) and "error" in d: print("ERROR_OBJ"); sys.exit(0)
if isinstance(d,list) and d and isinstance(d[0],dict) and "deployments" in d[0]: d=d[0]
def norm(s):
    s=str(s).strip().upper().replace("STATE_","").replace("JOB_STATE_","")
    return s
states=[]
if isinstance(d,dict) and isinstance(d.get("deployments"),list):
    states=[norm(x.get("state","")) for x in d["deployments"] if isinstance(x,dict)]
elif isinstance(d,dict) and "state" in d:
    states=[norm(d.get("state",""))]
elif isinstance(d,list):
    states=[norm(x.get("state","")) for x in d if isinstance(x,dict)]
states=[s for s in states if s]
if not states: print("EMPTY"); sys.exit(0)
if any(s in ("ERROR","FAILED","FAILURE") for s in states): print("ERROR"); sys.exit(0)
if all(s=="READY" for s in states): print("READY"); sys.exit(0)
print("IN_PROGRESS")
'
}

extract_consumer_key() { # stdin: developer app JSON -> approved key for translate-product (or empty)
  python3 -c '
import json,sys
raw=sys.stdin.read()
try: d=json.loads(raw)
except Exception: sys.exit(2)
if isinstance(d,dict) and "error" in d: sys.exit(3)
if isinstance(d,list): d=d[0] if d and isinstance(d[0],dict) else {}
for c in d.get("credentials",[]) if isinstance(d,dict) else []:
    if not isinstance(c,dict): continue
    if str(c.get("status","approved")).strip().lower() not in ("approved",""): continue
    for p in c.get("apiProducts",[]):
        pname=p.get("apiproduct","") if isinstance(p,dict) else str(p)
        pstat=str(p.get("status","approved")).strip().lower() if isinstance(p,dict) else "approved"
        if pname=="translate-product" and pstat=="approved":
            k=str(c.get("consumerKey","")).strip()
            if k: print(k); sys.exit(0)
sys.exit(0)
'
}

product_verdict() { # stdin: apiproduct JSON -> OK, or MISMATCH lines; rc1 on mismatch
  python3 -c '
import json,sys
raw=sys.stdin.read()
try: d=json.loads(raw)
except Exception as e: print("MISMATCH unparseable: "+str(e)); sys.exit(1)
if isinstance(d,dict) and "error" in d: print("MISMATCH error object: "+json.dumps(d["error"])[:200]); sys.exit(1)
if isinstance(d,list): d=d[0] if d and isinstance(d[0],dict) else {}
bad=[]
def chk(cond,msg):
    if not cond: bad.append(msg)
chk(d.get("name")=="translate-product","name=%r"%d.get("name"))
chk(d.get("approvalType")=="auto","approvalType=%r"%d.get("approvalType"))
chk("eval" in (d.get("environments") or []),"environments=%r"%d.get("environments"))
attrs={a.get("name"):a.get("value") for a in (d.get("attributes") or []) if isinstance(a,dict)}
chk(attrs.get("access")=="public","access attr=%r"%attrs.get("access"))
chk(d.get("quotaCounterScope")=="PROXY","quotaCounterScope=%r"%d.get("quotaCounterScope"))
def quota_ok(q):
    return isinstance(q,dict) and str(q.get("limit"))=="10" and str(q.get("interval"))=="1" and str(q.get("timeUnit")).lower()=="minute"
found=False
og=d.get("operationGroup") or {}
for oc in og.get("operationConfigs") or []:
    if not isinstance(oc,dict) or oc.get("apiSource")!="translate-v1": continue
    for op in oc.get("operations") or []:
        if not isinstance(op,dict): continue
        methods=[str(m).upper() for m in (op.get("methods") or [])]
        if op.get("resource")=="/" and "GET" in methods and "POST" in methods and (quota_ok(op.get("quota")) or quota_ok(oc.get("quota"))):
            found=True
chk(found,"no translate-v1 operation resource=/ GET+POST with quota 10/1/minute")
if bad:
    for b in bad: print("MISMATCH "+b)
    sys.exit(1)
print("OK")
'
}

iam_member_present() { # stdin: policy JSON; $1=role $2=member -> rc0 present, rc1 absent, rc2 parse
  local role="$1"; local member="$2"
  python3 -c '
import json,sys
role, member = sys.argv[1], sys.argv[2]
try: d=json.load(sys.stdin)
except Exception: sys.exit(2)
if isinstance(d,list): d=d[0] if d and isinstance(d[0],dict) else {}
for b in d.get("bindings",[]) if isinstance(d,dict) else []:
    if isinstance(b,dict) and b.get("role")==role and member in (b.get("members") or []): sys.exit(0)
sys.exit(1)
' "$role" "$member"
}

zone_basename() { # $1=zone value (short or full URL, maybe multi-line) -> first basename
  local z=""
  z=$(printf %s "${1:-}" | head -1 | tr -d ' \t\r')
  z=${z%/}
  printf %s "${z##*/}"
}

flag_present() { # stdin: help text; $1=flag -> rc0 if whole token present (plural-safe; ANSI colour codes stripped first: a bold flag is preceded by the letter m of ESC[1m, which defeats the boundary match)
  local flag="$1"
  sed $'s/\x1b\\[[0-9;]*m//g' | grep -Eq "(^|[^A-Za-z0-9_-])${flag}([^A-Za-z0-9_-]|\$)"
}

api_error_msg() { # stdin: body -> error message or empty
  python3 -c '
import json,sys
raw=sys.stdin.read()
try: d=json.loads(raw)
except Exception: sys.exit(0)
if isinstance(d,list): d=d[0] if d and isinstance(d[0],dict) else {}
if isinstance(d,dict) and isinstance(d.get("error"),dict):
    e=d["error"]; print(str(e.get("code",""))+" "+str(e.get("message",""))[:300])
'
}

set_gcloud_project() { # the gcloud CLI reads its config project, NOT GOOGLE_CLOUD_PROJECT; without this the prompt path leaves every later gcloud call without --project running against an unset project
  gcloud config set project "$PROJECT_ID" >/dev/null 2>&1 || die "cannot set gcloud config project to $PROJECT_ID; later gcloud calls without --project would run against the wrong/unset project"
}

prompt_project_id() { # validated prompt; EOF dies; diagnostics to stderr, value to stdout
  local v=""
  while :; do
    if ! read -p "Project ID not auto-detected. Copy PROJECT_ID from lab panel: " v; then
      echo "ERROR: EOF on stdin while prompting for Project ID (non-interactive run?). Set gcloud project and rerun." >&2
      return 1
    fi
    v=$(printf %s "$v" | sed -e 's/^[[:space:]`"'\''"]*//' -e 's/[[:space:]`"'\''"]*$//')
    case "$v" in
      ""|PROJECT_ID|YOUR_*|*__*|*"<"*|*">"*|*" "*) echo "Placeholder/invalid value, retry" >&2; continue ;;
    esac
    if printf %s "$v" | grep -Eq '^[a-z][a-z0-9-]{4,28}[a-z0-9]$'; then printf %s "$v"; return 0; fi
    echo "Invalid format, retry" >&2
  done
}

# ---------- REST layer (plain calls only: sets globals in current shell) ----------
api_call() { # method path [datafile] [content-type] ; sets API_CODE/API_BODY/API_ERR; never call inside $(...)
  local method="$1"; local path="$2"; local datafile="${3:-}"; local ct="${4:-application/json}"
  local tok=""; local errf=""; local out=""; local rc=0
  API_CODE=""; API_BODY=""; API_ERR=""
  errf=$(mktemp) || { API_CODE="000"; API_ERR="mktemp failed"; return 0; }
  tok=$(gcloud auth print-access-token 2>"$errf") || rc=$?
  if [ -z "$tok" ]; then
    API_CODE="000"; API_ERR="gcloud auth print-access-token failed: $(cat "$errf")"; rm -f "$errf"; return 0
  fi
  rc=0
  if [ -n "$datafile" ]; then
    out=$(curl -sS -X "$method" -H "Authorization: Bearer $tok" -H "Content-Type: $ct" --data-binary @"$datafile" -w $'\n__HTTP__%{http_code}' "https://apigee.googleapis.com/v1$path" 2>"$errf") || rc=$?
  else
    out=$(curl -sS -X "$method" -H "Authorization: Bearer $tok" -w $'\n__HTTP__%{http_code}' "https://apigee.googleapis.com/v1$path" 2>"$errf") || rc=$?
  fi
  API_ERR=$(cat "$errf"); rm -f "$errf"
  API_CODE=$(printf %s "$out" | sed -n 's/^__HTTP__//p' | tail -1)
  if [ -n "$API_CODE" ]; then
    API_BODY=$(printf %s "$out" | sed '$d')
  else
    API_CODE="000"; API_BODY="$out"
  fi
  if [ "$rc" != 0 ] && [ "$API_CODE" = "000" ]; then API_ERR="curl rc=$rc $API_ERR"; fi
  return 0
}

api_expect() { # label expected-codes... ; rc1 (with body printed) on wrong code or error object
  local label="$1"; shift
  local ok=0; local c=""
  for c in "$@"; do [ "$API_CODE" = "$c" ] && ok=1; done
  local emsg=""; emsg=$(printf %s "$API_BODY" | api_error_msg)
  if [ "$ok" != 1 ] || [ -n "$emsg" ]; then
    echo "API FAIL [$label] http=$API_CODE expected=$* error=[$emsg] stderr=[$API_ERR]" >&2
    echo " body: $(printf %s "$API_BODY" | head -c 600)" >&2
    return 1
  fi
  return 0
}

# ---------- gcloud helpers ----------
check_api() { # service: check-first, warn-continue, read-back (stderr captured, never masked by a pipe)
  local svc="$1"; local out=""; local errf=""; local rc=0
  errf=$(mktemp)
  out=$(gcloud services list --enabled --format="value(config.name)" 2>"$errf") || rc=$?
  if [ "$rc" != 0 ]; then echo "WARN: services list failed for $svc check: $(cat "$errf")" >&2; fi
  rm -f "$errf"
  if printf %s "$out" | grep -qxF "$svc"; then echo "API $svc already enabled"; return 0; fi
  echo "API $svc not listed enabled; trying enable (student may lack permission)..."
  errf=$(mktemp); rc=0
  out=$(gcloud services enable "$svc" 2>"$errf") || rc=$?
  if [ "$rc" != 0 ]; then
    echo "WARN: enable $svc failed rc=$rc: $(cat "$errf" | tail -3) - continuing; runtime calls will tell" >&2
    rm -f "$errf"; return 0
  fi
  rm -f "$errf"
  errf=$(mktemp); out=$(gcloud services list --enabled --format="value(config.name)" 2>"$errf") || { echo "WARN: read-back list failed: $(cat "$errf" | tail -2)" >&2; out=""; }; rm -f "$errf"
  if printf %s "$out" | grep -qxF "$svc"; then echo "API $svc enabled (read-back OK)"; else echo "WARN: $svc enable returned 0 but read-back does not list it yet (propagation?) - continuing" >&2; fi
}

grant_with_condition_fallback() { # label command... : --condition=None first, flag-less retry only on flag rejection
  local label="$1"; shift
  local grant_err=""
  if grant_err="$("$@" --condition=None 2>&1 >/dev/null)"; then
    echo "$label: granted (--condition=None route)."; return 0
  fi
  if printf %s "$grant_err" | grep -qiE 'unrecognized arguments|no such option|unknown flag|invalid choice.*--condition|--condition.*(not|invalid)'; then
    echo "$label: installed gcloud rejects --condition; retrying without the flag..."
    if grant_err="$("$@" 2>&1 >/dev/null)"; then
      echo "$label: granted (fallback route without --condition)."; return 0
    fi
  fi
  if printf %s "$grant_err" | grep -qiE 'already exists|already has|ALREADY_EXISTS'; then
    echo "$label: already granted (ALREADY_EXISTS treated as resume success)."; return 0
  fi
  echo "$label: grant FAILED. gcloud stderr:" >&2
  echo "$grant_err" >&2
  return 1
}

ensure_service_identity() { # beta -> alpha -> GA; ALREADY_EXISTS is success; prints the working track
  local track=""; local out=""; local rc=0
  for track in beta alpha ""; do
    rc=0
    if [ -n "$track" ]; then
      out=$(gcloud "$track" services identity create --service=apigee.googleapis.com --project "$PROJECT_ID" 2>&1) || rc=$?
    else
      out=$(gcloud services identity create --service=apigee.googleapis.com --project "$PROJECT_ID" 2>&1) || rc=$?
    fi
    if [ "$rc" = 0 ]; then echo "Apigee service identity ensured (track=${track:-ga}): $(printf %s "$out" | head -c 200)"; return 0; fi
    if printf %s "$out" | grep -qiE 'already exists|ALREADY_EXISTS'; then echo "Apigee service identity already exists (track=${track:-ga})"; return 0; fi
    echo " identity create track=${track:-ga} rc=$rc: $(printf %s "$out" | head -c 300)" >&2
  done
  echo "WARN: service identity create failed on all tracks; tokenCreator read-back below is the hard gate." >&2
  return 1
}

enforce_iam_member() { # label policy-cmd... -- role member : poll read-back 120s, re-grant once, die if absent
  local label="$1"; shift
  local role=""; local member=""
  # last two args are role and member; the rest is the get-policy command
  local n=$#
  local i=0; local cmd=()
  for a in "$@"; do i=$((i+1)); if [ "$i" -le $((n-2)) ]; then cmd+=("$a"); elif [ "$i" = $((n-1)) ]; then role="$a"; else member="$a"; fi; done
  local start=""; start=$(date +%s); local pol=""; local errf=""; local rc=0; local regranted=0; local perm_reads=0
  while :; do
    errf=$(mktemp); rc=0
    pol=$("${cmd[@]}" --format=json 2>"$errf") || rc=$?
    if [ "$rc" != 0 ]; then
      echo " $label read-back failed rc=$rc: $(cat "$errf" | tail -2)" >&2
      if grep -qiE 'PERMISSION_DENIED|permission denied|does not have permission' "$errf"; then
        perm_reads=$((perm_reads+1))
        if [ "$perm_reads" -ge 3 ]; then
          rm -f "$errf"
          echo "WARN: $label policy is unreadable for this student account (PERMISSION_DENIED x$perm_reads); treating the grant as warn-and-prove: the deploy/translate steps below are the hard gate." >&2
          return 0
        fi
      fi
    elif printf %s "$pol" | iam_member_present "$role" "$member"; then
      rm -f "$errf"; echo "$label: read-back OK ($role -> $member)"; return 0
    fi
    rm -f "$errf"
    local el=""; el=$(elapsed_since "$start")
    echo " $label not visible yet elapsed=${el}s"
    if [ "$el" -ge 60 ] && [ "$regranted" = 0 ]; then
      regranted=1; echo " $label: re-granting once (propagation corrective)..."
      if [ "$label" = "logWriter" ]; then
        grant_with_condition_fallback "logWriter grant (retry)" gcloud projects add-iam-policy-binding "$PROJECT_ID" --member="serviceAccount:$SA" --role="roles/logging.logWriter" || true
      else
        grant_with_condition_fallback "tokenCreator grant (retry)" gcloud iam service-accounts add-iam-policy-binding "$SA" --member="serviceAccount:service-${PROJECT_NUMBER}@gcp-sa-apigee.iam.gserviceaccount.com" --role="roles/iam.serviceAccountTokenCreator" || true
      fi
    fi
    [ "$el" -ge 120 ] && die "$label still absent after 120s read-back poll (role=$role member=$member). Last policy snippet: $(printf %s "$pol" | head -c 400)"
    sleep 10
  done
}

# ---------- JSON builders (real encoder + parse test; never hand-interpolated) ----------
build_product_json() { # $1=outfile
  python3 -c '
import json,sys
d={
 "name":"translate-product","displayName":"translate-product","approvalType":"auto",
 "attributes":[{"name":"access","value":"public"}],
 "environments":["eval"],
 "operationGroup":{"operationConfigType":"proxy","operationConfigs":[{
   "apiSource":"translate-v1",
   "operations":[
     {"resource":"/","methods":["GET","POST"]}
   ],
   "quota":{"limit":"10","interval":"1","timeUnit":"minute"}
 }]},
 "quotaCounterScope":"PROXY"
}
json.dump(d,open(sys.argv[1],"w"))
' "$1" && python3 -m json.tool "$1" >/dev/null || die "product JSON build/parse failed"
}
build_developer_json() { # $1=outfile
  python3 -c '
import json,sys
json.dump({"email":"joe@example.com","firstName":"Joe","lastName":"Example","userName":"joeexample"},open(sys.argv[1],"w"))
' "$1" && python3 -m json.tool "$1" >/dev/null || die "developer JSON build/parse failed"
}
build_app_json() { # $1=outfile
  python3 -c '
import json,sys
json.dump({"name":"translate-app","apiProducts":["translate-product"]},open(sys.argv[1],"w"))
' "$1" && python3 -m json.tool "$1" >/dev/null || die "app JSON build/parse failed"
}
build_deploy_json() { # $1=outfile $2=service account email
  python3 -c '
import json,sys
json.dump({"serviceAccount":sys.argv[2]},open(sys.argv[1],"w"))
' "$1" "$2" && python3 -m json.tool "$1" >/dev/null || die "deploy JSON build/parse failed"
}

# ---------- proxy bundle ----------
build_bundle() { # $1=workdir
  local W="$1"
  mkdir -p "$W/apiproxy/proxies" "$W/apiproxy/targets" "$W/apiproxy/policies" "$W/apiproxy/resources/properties" "$W/apiproxy/resources/jsc" || die "cannot create bundle dirs under $W"
  cat > "$W/apiproxy/translate-v1.xml" <<'XML'
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<APIProxy name="translate-v1"><Policies><Policy>AM-BuildTranslateRequest</Policy><Policy>AM-BuildTranslateResponse</Policy><Policy>AM-BuildLanguagesRequest</Policy><Policy>JS-BuildLanguagesResponse</Policy><Policy>VA-VerifyKey</Policy><Policy>Q-EnforceQuota</Policy><Policy>ML-LogTranslation</Policy><Policy>AM-BuildErrorResponse</Policy></Policies><ProxyEndpoints><ProxyEndpoint>default</ProxyEndpoint></ProxyEndpoints><Resources><Resource>properties://language.properties</Resource><Resource>jsc://JS-BuildLanguagesResponse.js</Resource></Resources><TargetEndpoints><TargetEndpoint>default</TargetEndpoint></TargetEndpoints></APIProxy>
XML
  cat > "$W/apiproxy/proxies/default.xml" <<'XML'
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<ProxyEndpoint name="default">
  <PreFlow name="PreFlow"><Request><Step><Name>VA-VerifyKey</Name></Step><Step><Name>Q-EnforceQuota</Name></Step></Request><Response/></PreFlow>
  <Flows>
    <Flow name="translate">
      <Request><Step><Name>AM-BuildTranslateRequest</Name></Step></Request>
      <Response><Step><Name>AM-BuildTranslateResponse</Name></Step><Step><Name>ML-LogTranslation</Name></Step></Response>
      <Condition>(proxy.pathsuffix MatchesPath "/") and (request.verb = "POST")</Condition>
    </Flow>
    <Flow name="getLanguages">
      <Request><Step><Name>AM-BuildLanguagesRequest</Name></Step></Request>
      <Response><Step><Name>JS-BuildLanguagesResponse</Name></Step></Response>
      <Condition>(proxy.pathsuffix MatchesPath "/languages")</Condition>
    </Flow>
  </Flows>
  <PostFlow name="PostFlow"><Request/><Response/></PostFlow>
  <HTTPProxyConnection><BasePath>/translate/v1</BasePath></HTTPProxyConnection>
  <RouteRule name="default"><TargetEndpoint>default</TargetEndpoint></RouteRule>
</ProxyEndpoint>
XML
  cat > "$W/apiproxy/targets/default.xml" <<'XML'
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<TargetEndpoint name="default">
  <FaultRules>
    <FaultRule name="BuildErrorResponse">
      <Step><Name>AM-BuildErrorResponse</Name></Step>
      <Condition>(fault.name = "ErrorResponseCode")</Condition>
    </FaultRule>
  </FaultRules>
  <PreFlow name="PreFlow"><Request/><Response/></PreFlow>
  <Flows/>
  <PostFlow name="PostFlow"><Request/><Response/></PostFlow>
  <HTTPTargetConnection>
    <URL>https://translation.googleapis.com/language/translate/v2</URL>
    <Authentication><GoogleAccessToken><Scopes><Scope>https://www.googleapis.com/auth/cloud-translation</Scope></Scopes></GoogleAccessToken></Authentication>
  </HTTPTargetConnection>
</TargetEndpoint>
XML
  printf 'output=es\ncaller=en\n' > "$W/apiproxy/resources/properties/language.properties"
  cat > "$W/apiproxy/resources/jsc/JS-BuildLanguagesResponse.js" <<'JS'
var payload = context.getVariable("response.content");
var payloadObj = JSON.parse(payload);
var newPayload = JSON.stringify(payloadObj.data.languages);
context.setVariable("response.content", newPayload);
JS
  cat > "$W/apiproxy/policies/AM-BuildTranslateRequest.xml" <<'XML'
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<AssignMessage continueOnError="false" enabled="true" name="AM-BuildTranslateRequest">
  <DisplayName>AM-BuildTranslateRequest</DisplayName>
  <AssignVariable>
    <Name>text</Name>
    <Template>{jsonPath($.text,request.content)}</Template>
  </AssignVariable>
  <AssignVariable>
    <Name>language</Name>
    <Template>{firstnonnull(request.queryparam.lang,propertyset.language.output)}</Template>
  </AssignVariable>
  <IgnoreUnresolvedVariables>true</IgnoreUnresolvedVariables>
  <Set>
    <Payload contentType="application/json">{"q":"{text}","target":"{language}"}</Payload>
    <Verb>POST</Verb>
  </Set>
  <AssignTo createNew="false"/>
</AssignMessage>
XML
  cat > "$W/apiproxy/policies/AM-BuildTranslateResponse.xml" <<'XML'
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<AssignMessage continueOnError="false" enabled="true" name="AM-BuildTranslateResponse">
  <DisplayName>AM-BuildTranslateResponse</DisplayName>
  <AssignVariable>
    <Name>translated</Name>
    <Template>{jsonPath($.data.translations[0].translatedText,response.content)}</Template>
  </AssignVariable>
  <IgnoreUnresolvedVariables>true</IgnoreUnresolvedVariables>
  <Set>
    <Payload contentType="application/json">{"translated":"{translated}"}</Payload>
  </Set>
  <AssignTo createNew="true" type="response"/>
</AssignMessage>
XML
  cat > "$W/apiproxy/policies/AM-BuildLanguagesRequest.xml" <<'XML'
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<AssignMessage continueOnError="false" enabled="true" name="AM-BuildLanguagesRequest">
  <DisplayName>AM-BuildLanguagesRequest</DisplayName>
  <IgnoreUnresolvedVariables>true</IgnoreUnresolvedVariables>
  <Set>
    <Verb>POST</Verb>
    <Headers><Header name="Content-Type">application/json</Header></Headers>
    <Payload contentType="application/json">{"target":"{propertyset.language.caller}"}</Payload>
  </Set>
  <AssignTo createNew="true" type="request"/>
</AssignMessage>
XML
  cat > "$W/apiproxy/policies/JS-BuildLanguagesResponse.xml" <<'XML'
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Javascript async="false" continueOnError="false" enabled="true" name="JS-BuildLanguagesResponse">
  <DisplayName>JS-BuildLanguagesResponse</DisplayName>
  <Properties/>
  <ResourceURL>jsc://JS-BuildLanguagesResponse.js</ResourceURL>
</Javascript>
XML
  cat > "$W/apiproxy/policies/VA-VerifyKey.xml" <<'XML'
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<VerifyAPIKey name="VA-VerifyKey"><APIKey ref="request.header.Key"/></VerifyAPIKey>
XML
  cat > "$W/apiproxy/policies/Q-EnforceQuota.xml" <<'XML'
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Quota name="Q-EnforceQuota" type="calendar">
  <Identifier ref="verifyapikey.VA-VerifyKey.client_id"/>
  <UseQuotaConfigInAPIProduct stepName="VA-VerifyKey"><DefaultConfig><Allow>5</Allow><Interval>1</Interval><TimeUnit>hour</TimeUnit></DefaultConfig></UseQuotaConfigInAPIProduct>
  <Distributed>true</Distributed>
  <Synchronous>true</Synchronous>
  <StartTime>2026-01-01 00:00:00</StartTime>
</Quota>
XML
  cat > "$W/apiproxy/policies/ML-LogTranslation.xml" <<'XML'
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<MessageLogging name="ML-LogTranslation">
  <CloudLogging>
    <LogName>projects/{organization.name}/logs/translate</LogName>
    <Message contentType="text/plain">{language}|{text}|{translated}</Message>
  </CloudLogging>
</MessageLogging>
XML
  cat > "$W/apiproxy/policies/AM-BuildErrorResponse.xml" <<'XML'
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<AssignMessage name="AM-BuildErrorResponse">
  <Set>
    <Payload contentType="application/json">{ "error": "Invalid request. Verify the lang query parameter." }</Payload>
  </Set>
</AssignMessage>
XML
}

validate_bundle() { # $1=workdir : XML well-formed, JS syntax (node if present), no placeholders, required files
  local W="$1"; local f=""
  for f in apiproxy/translate-v1.xml apiproxy/proxies/default.xml apiproxy/targets/default.xml \
           apiproxy/policies/AM-BuildTranslateRequest.xml apiproxy/policies/AM-BuildTranslateResponse.xml \
           apiproxy/policies/AM-BuildLanguagesRequest.xml apiproxy/policies/JS-BuildLanguagesResponse.xml \
           apiproxy/policies/VA-VerifyKey.xml apiproxy/policies/Q-EnforceQuota.xml \
           apiproxy/policies/ML-LogTranslation.xml apiproxy/policies/AM-BuildErrorResponse.xml \
           apiproxy/resources/properties/language.properties apiproxy/resources/jsc/JS-BuildLanguagesResponse.js; do
    [ -s "$W/$f" ] || die "bundle missing/empty: $f"
  done
  python3 -c '
import sys, xml.etree.ElementTree as ET, glob
bad=[]
for p in glob.glob(sys.argv[1]+"/apiproxy/**/*.xml", recursive=True):
    try: ET.parse(p)
    except Exception as e: bad.append(p+": "+str(e))
if bad: print("XML INVALID: "+" | ".join(bad), file=sys.stderr); sys.exit(1)
print("bundle XML: all well-formed")
' "$W" || die "bundle XML validation failed (see above)"
  if command -v node >/dev/null 2>&1; then
    node --check "$W/apiproxy/resources/jsc/JS-BuildLanguagesResponse.js" || die "JS syntax check failed"
    echo "bundle JS: node --check OK"
  else
    echo "WARN: node not found; JS syntax check skipped (XML + content markers still enforced)" >&2
  fi
  if grep -RInE 'YOUR_|__SCRIPT|__[A-Z_]+__|TODO|PROJECT_ID|REPLACE_ME' "$W/apiproxy" >/dev/null 2>&1; then
    grep -RInE 'YOUR_|__SCRIPT|__[A-Z_]+__|TODO|PROJECT_ID|REPLACE_ME' "$W/apiproxy" >&2
    die "bundle contains placeholder tokens (above)"
  fi
  echo "bundle placeholders: none"
}

make_bundle_zip() { # $1=workdir $2=zipfile : python zipfile (no zip-binary dependency), paths under apiproxy/
  python3 -c '
import sys, zipfile, os
w, out = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as z:
    for root, dirs, files in os.walk(os.path.join(w, "apiproxy")):
        for fn in sorted(files):
            p = os.path.join(root, fn)
            z.write(p, os.path.relpath(p, w))
names = zipfile.ZipFile(out).namelist()
need = ["apiproxy/proxies/default.xml", "apiproxy/targets/default.xml", "apiproxy/translate-v1.xml"]
missing = [n for n in need if n not in names]
if missing: print("ZIP MISSING " + ",".join(missing), file=sys.stderr); sys.exit(1)
print("bundle zip OK: %d entries" % len(names))
' "$1" "$2" || die "bundle zip build failed"
}

policy_marker_ok() { # $1=policy name $2=body -> rc0 if content markers present
  local name="$1"; local body="$2"
  case "$name" in
    AM-BuildTranslateRequest) printf %s "$body" | grep -qF "firstnonnull(request.queryparam.lang,propertyset.language.output)" && printf %s "$body" | grep -qF "jsonPath" ;;
    AM-BuildTranslateResponse) printf %s "$body" | grep -qF "translations[0].translatedText" ;;
    AM-BuildLanguagesRequest) printf %s "$body" | grep -qF "propertyset.language.caller" ;;
    JS-BuildLanguagesResponse) printf %s "$body" | grep -qF "jsc://JS-BuildLanguagesResponse.js" ;;
    VA-VerifyKey) printf %s "$body" | grep -qF "request.header.Key" ;;
    Q-EnforceQuota) printf %s "$body" | grep -qF "UseQuotaConfigInAPIProduct" && printf %s "$body" | grep -qF "VA-VerifyKey" ;;
    ML-LogTranslation) printf %s "$body" | grep -qF "logs/translate" && printf %s "$body" | grep -qF "CloudLogging" ;;
    AM-BuildErrorResponse) printf %s "$body" | grep -qF "Invalid request. Verify the lang query parameter." ;;
    *) return 1 ;;
  esac
}

# ---------- test-VM HTTP (plain calls only: sets VM_* globals) ----------
SSH_FLAGS=""
vm_http() { # $1=method $2=path+query $3=use-key(0/1) $4=json-body-or-empty ; sets VM_CODE/VM_BODY/VM_ERR/VM_RC
  local method="$1"; local pathq="$2"; local usekey="$3"; local jbody="${4:-}"
  VM_CODE="000"; VM_BODY=""; VM_ERR=""; VM_RC=0
  local remote="curl -s -k -m 20 -w '\n__HTTP__%{http_code}' -X $method 'https://${HOSTNAME_EVAL}${pathq}'"
  if [ -n "$jbody" ]; then remote="$remote -H 'Content-Type: application/json' --data-binary '$jbody'"; fi
  if [ "$usekey" = 1 ]; then remote="$remote -H 'Key: $KEY'"; fi
  local outf=""; local errf=""; outf=$(mktemp); errf=$(mktemp)
  # shellcheck disable=SC2086
  gcloud compute ssh apigeex-test-vm --zone="$TEST_ZONE" $SSH_FLAGS --command="$remote" >"$outf" 2>"$errf" || VM_RC=$?
  VM_ERR=$(cat "$errf")
  local out=""; out=$(cat "$outf"); rm -f "$outf" "$errf"
  VM_CODE=$(printf %s "$out" | sed -n 's/^__HTTP__//p' | tail -1)
  if [ -n "$VM_CODE" ]; then VM_BODY=$(printf %s "$out" | sed '$d'); else VM_CODE="000"; VM_BODY="$out"; fi
  # First IAP connect prints ssh-keygen banner lines into stdout ahead of the
  # curl body (live 2026-12-18: JSON parse died on "Generating public/private
  # rsa key pair"). Trim to the JSON body when one is present.
  if printf %s "$VM_BODY" | grep -q '^[\[{]'; then VM_BODY=$(printf %s "$VM_BODY" | sed -n '/^[{[]/,$p'); fi
  return 0
}

build_ssh_flags() { # sets SSH_FLAGS from whole-token help checks; dies if IAP is unavailable in this gcloud build
  local ssh_help=""; ssh_help=$(gcloud compute ssh --help 2>&1) || ssh_help=""
  SSH_FLAGS=""
  if printf %s "$ssh_help" | flag_present "--tunnel-through-iap"; then SSH_FLAGS="--tunnel-through-iap"; else die "gcloud compute ssh lacks --tunnel-through-iap in this build; cannot reach the test VM via IAP"; fi
  if printf %s "$ssh_help" | flag_present "--force-key-file-overwrite"; then SSH_FLAGS="$SSH_FLAGS --force-key-file-overwrite"; echo "ssh route: IAP + --force-key-file-overwrite (both whole-token verified in help)"
  else echo "ssh route: IAP only (--force-key-file-overwrite absent in this gcloud build; dropped)"; fi
  if printf %s "$ssh_help" | flag_present "--quiet"; then SSH_FLAGS="$SSH_FLAGS --quiet"; echo "ssh route: + --quiet (suppresses first-connect prompts that would hang the poll)"
  else echo "ssh route: --quiet not listed in help; first IAP connect may prompt in Cloud Shell - answer it if the poll stalls"; fi
  if printf %s "$ssh_help" | flag_present "--ssh-flag"; then SSH_FLAGS="$SSH_FLAGS --ssh-flag=-oConnectTimeout=15"; echo "ssh route: + ConnectTimeout=15 (a hung connect fails into the ssh_fails counter instead of stalling the poll)"
  else echo "ssh route: --ssh-flag not listed in help; connect hangs rely on the remote curl -m 20 cap"; fi
}

vm_http_expect() { # label method pathq usekey jbody expect-code body-must-contain(F fixed, may be empty)
  local label="$1"; local method="$2"; local pathq="$3"; local usekey="$4"; local jbody="$5"; local expect="$6"; local must="${7:-}"
  local attempt=0
  while [ "$attempt" -lt 3 ]; do
    attempt=$((attempt+1))
    vm_http "$method" "$pathq" "$usekey" "$jbody"
    echo " [$label] attempt=$attempt http=$VM_CODE body=$(printf %s "$VM_BODY" | head -c 200)"
    if [ "$VM_CODE" = "$expect" ] && { [ -z "$must" ] || printf %s "$VM_BODY" | grep -qF "$must"; }; then
      echo " [$label] OK"; return 0
    fi
    if [ "$VM_CODE" = "000" ] && [ -n "$VM_ERR" ]; then echo " ssh stderr: $(printf %s "$VM_ERR" | tail -3)" >&2; fi
    sleep 10
  done
  echo "CHECK FAILED [$label]: expected http=$expect contain=[$must], last http=$VM_CODE body=$(printf %s "$VM_BODY" | head -c 400)" >&2
  return 1
}

# ---------- main ----------
main() {
  echo "=== GSP363 marker=$MARKER ==="
  echo "ALIGN (live watch items): checker acceptance of bundle XML details (firstnonnull/jsonPath forms, Quota DefaultConfig shape, product quota placement); whether Task 1 check expects pre-Task-3 state (this script deploys all tasks at once, final state satisfies every task text); eval hostname reachability + log ingestion delay in the live session; product operation /languages added beside the lab's / operation."
  echo "Route: Apigee REST https://apigee.googleapis.com/v1 (gcloud apigee subcommands may be absent in lab gcloud; REST is the printed route either way)."
  if gcloud apigee --help >/dev/null 2>&1; then echo "gcloud apigee present; still using REST route above"; else echo "gcloud apigee subcommands MISSING -> REST fallback route above"; fi

  # project (auto-detect, print; prompt only on failure, EOF dies)
  PROJECT_ID=$(gcloud config get-value project 2>/dev/null) || PROJECT_ID=""
  if [ -z "$PROJECT_ID" ] || [ "$PROJECT_ID" = "(unset)" ]; then
    PROJECT_ID=$(prompt_project_id) || die "Project ID prompt failed (EOF or invalid input)"
  fi
  export PROJECT_ID GOOGLE_CLOUD_PROJECT="$PROJECT_ID"
  set_gcloud_project
  echo "PROJECT_ID=$PROJECT_ID"
  local perr=""; perr=$(mktemp)
  PROJECT_NUMBER=$(gcloud projects describe "$PROJECT_ID" --format="value(projectNumber)" 2>"$perr") || PROJECT_NUMBER=""
  if ! printf %s "$PROJECT_NUMBER" | grep -Eq '^[0-9]+$'; then
    echo "projects describe stderr: $(cat "$perr")" >&2; rm -f "$perr"
    die "PROJECT_NUMBER not numeric (got [$PROJECT_NUMBER]); cannot build Apigee service-agent email"
  fi
  rm -f "$perr"
  echo "PROJECT_NUMBER=$PROJECT_NUMBER"
  SA="apigee-proxy@${PROJECT_ID}.iam.gserviceaccount.com"

  local s=""
  for s in translate.googleapis.com apigee.googleapis.com logging.googleapis.com compute.googleapis.com; do check_api "$s"; done

  # service identity early so propagation runs during later setup
  ensure_service_identity || true

  # Task 1a: service account (runtime list, ALREADY_EXISTS resume, read-back gate)
  echo "Validating pre-created service account $SA (runtime list)..."
  local sa_list=""; local sa_err=""; sa_err=$(mktemp); local sa_rc=0
  sa_list=$(gcloud iam service-accounts list --format="value(email)" 2>"$sa_err") || sa_rc=$?
  if [ "$sa_rc" != 0 ]; then echo "WARN: SA list failed rc=$sa_rc: $(cat "$sa_err" | tail -2); will try describe" >&2; fi
  rm -f "$sa_err"
  if printf %s "$sa_list" | grep -qxF "$SA"; then
    echo "SA exists (runtime list)"
  else
    echo "SA not in runtime list; creating apigee-proxy..."
    local sa_out=""; sa_rc=0
    sa_out=$(gcloud iam service-accounts create apigee-proxy --display-name="Apigee Proxy" 2>&1) || sa_rc=$?
    if [ "$sa_rc" != 0 ]; then
      if printf %s "$sa_out" | grep -qiE 'already exists|ALREADY_EXISTS'; then echo "SA create: ALREADY_EXISTS (resume success)"
      else echo "$sa_out" >&2; die "SA create failed rc=$sa_rc (stderr above)"; fi
    else echo "SA created"; fi
  fi
  local start=""; start=$(date +%s)
  while :; do
    local sa_derr=""; sa_derr=$(mktemp)
    if gcloud iam service-accounts describe "$SA" --format="value(email)" >/dev/null 2>"$sa_derr"; then rm -f "$sa_derr"; echo "SA read-back OK"; break; fi
    echo " SA describe stderr: $(cat "$sa_derr" | tail -2)" >&2; rm -f "$sa_derr"
    local el=""; el=$(elapsed_since "$start"); echo " SA describe not ready elapsed=${el}s"
    [ "$el" -ge 120 ] && die "SA $SA not describable after 120s (propagation or create failure)"
    sleep 10
  done

  grant_with_condition_fallback "logWriter grant" gcloud projects add-iam-policy-binding "$PROJECT_ID" --member="serviceAccount:$SA" --role="roles/logging.logWriter" || echo "WARN: logWriter grant returned failure; read-back poll decides" >&2
  enforce_iam_member "logWriter" gcloud projects get-iam-policy "$PROJECT_ID" "roles/logging.logWriter" "serviceAccount:$SA"

  grant_with_condition_fallback "Apigee Service Agent tokenCreator grant" gcloud iam service-accounts add-iam-policy-binding "$SA" --member="serviceAccount:service-${PROJECT_NUMBER}@gcp-sa-apigee.iam.gserviceaccount.com" --role="roles/iam.serviceAccountTokenCreator" || echo "WARN: tokenCreator grant returned failure; read-back poll decides" >&2
  enforce_iam_member "tokenCreator" gcloud iam service-accounts get-iam-policy "$SA" "roles/iam.serviceAccountTokenCreator" "serviceAccount:service-${PROJECT_NUMBER}@gcp-sa-apigee.iam.gserviceaccount.com"

  # Task 1b: discover the REAL instance via REST list (guide example names are NOT trusted), poll provisioning + ACTIVE
  echo "Discovering Apigee instance via REST list GET /organizations/$PROJECT_ID/instances ..."
  start=$(date +%s); local inst_strikes=0
  while :; do
    api_call GET "/organizations/$PROJECT_ID/instances"
    if [ "$API_CODE" = 401 ] || [ "$API_CODE" = 403 ]; then die "instance list http=$API_CODE (auth/IAM, not provisioning): $(printf %s "$API_BODY" | head -c 400)"; fi
    if [ "$API_CODE" != 200 ]; then
      inst_strikes=$((inst_strikes+1))
      echo " instance list http=$API_CODE (transient strike $inst_strikes/8) body=$(printf %s "$API_BODY" | head -c 200)" >&2
      [ "$inst_strikes" -ge 8 ] && die "instance list still http=$API_CODE after 8 strikes (not provisioning): $(printf %s "$API_BODY" | head -c 400)"
      sleep 15; continue
    fi
    inst_strikes=0
    local perrf=""; perrf=$(mktemp); local prc=0
    INSTANCE_NAME=$(printf %s "$API_BODY" | pick_instance_name 2>"$perrf") || prc=$?
    if [ "$prc" != 0 ]; then
      echo " instance list parse rc=$prc: $(cat "$perrf") body=$(printf %s "$API_BODY" | head -c 400)" >&2; rm -f "$perrf"
      die "cannot parse instance list (http=$API_CODE)"
    fi
    rm -f "$perrf"
    el=$(elapsed_since "$start")
    if [ -n "$INSTANCE_NAME" ]; then echo "INSTANCE_NAME=$INSTANCE_NAME (from REST list, elapsed=${el}s)"; break; fi
    echo " no instance listed yet (org still provisioning) elapsed=${el}s http=$API_CODE"
    [ "$el" -ge 1800 ] && die "no Apigee instance after 1800s. Last list body: $(printf %s "$API_BODY" | head -c 400)"
    sleep 15
  done

  start=$(date +%s)
  while :; do
    api_call GET "/organizations/$PROJECT_ID/instances/$INSTANCE_NAME"
    if [ "$API_CODE" = 404 ]; then die "instance $INSTANCE_NAME GET 404 right after list returned it: $(printf %s "$API_BODY" | head -c 300)"; fi
    local stline=""; local perrf2=""; perrf2=$(mktemp); local prc2=0
    stline=$(printf %s "$API_BODY" | instance_state_of 2>"$perrf2") || prc2=$?
    if [ "$prc2" != 0 ]; then echo " instance parse rc=$prc2: $(cat "$perrf2") body=$(printf %s "$API_BODY" | head -c 300)" >&2; rm -f "$perrf2"; die "cannot parse instance state (http=$API_CODE)"; fi
    rm -f "$perrf2"
    local istate=""; istate=$(normalize_state "$(printf %s "$stline" | awk '{print $1}')")
    el=$(elapsed_since "$start")
    echo " instance state=$istate location=$(printf %s "$stline" | awk '{print $2}') elapsed=${el}s"
    [ "$istate" = ACTIVE ] && break
    case "$istate" in FAILED|ERROR|DELETING) die "instance entered terminal state $istate: $(printf %s "$API_BODY" | head -c 400)" ;; esac
    [ "$el" -ge 1800 ] && die "TIMEOUT instance ACTIVE after 1800s. Last body: $(printf %s "$API_BODY" | head -c 400)"
    sleep 15
  done

  # environment eval: runtime list (both shapes), state ACTIVE poll, attachment poll
  start=$(date +%s); local env_strikes=0
  while :; do
    api_call GET "/organizations/$PROJECT_ID/environments"
    if ! api_expect "list environments" 200; then
      env_strikes=$((env_strikes+1))
      [ "$env_strikes" -ge 6 ] && die "environments list failed 6 times (above)"
      echo " environments list transient failure (strike $env_strikes/6); retrying" >&2
      sleep 15; continue
    fi
    env_strikes=0
    local envs=""; local perrf3=""; perrf3=$(mktemp); local prc3=0
    envs=$(printf %s "$API_BODY" | parse_env_names 2>"$perrf3") || prc3=$?
    [ "$prc3" != 0 ] && { echo " env parse rc=$prc3: $(cat "$perrf3")" >&2; rm -f "$perrf3"; die "cannot parse environments list"; }
    rm -f "$perrf3"
    el=$(elapsed_since "$start")
    echo " environments=[$envs] elapsed=${el}s"
    if printf %s "$envs" | grep -qw eval; then break; fi
    [ "$el" -ge 600 ] && die "eval environment not in REST list after 600s: [$envs]"
    sleep 15
  done
  start=$(date +%s); local envget_strikes=0
  while :; do
    api_call GET "/organizations/$PROJECT_ID/environments/$ENV_NAME"
    if ! api_expect "get environment" 200; then
      envget_strikes=$((envget_strikes+1))
      [ "$envget_strikes" -ge 6 ] && die "environment GET failed 6 times (above)"
      sleep 15; continue
    fi
    envget_strikes=0
    local estate=""; estate=$(printf %s "$API_BODY" | env_state_of) || die "cannot parse environment state: $(printf %s "$API_BODY" | head -c 300)"
    estate=$(normalize_state "$estate")
    el=$(elapsed_since "$start")
    echo " environment state=$estate elapsed=${el}s"
    [ "$estate" = ACTIVE ] && break
    case "$estate" in FAILED|ERROR) die "environment terminal state $estate" ;; esac
    [ "$el" -ge 600 ] && die "TIMEOUT environment ACTIVE after 600s (state=$estate)"
    sleep 15
  done
  WORK=$(mktemp -d) || die "mktemp -d failed"
  start=$(date +%s); local att_strikes=0; local att_posted=0
  while :; do
    api_call GET "/organizations/$PROJECT_ID/instances/$INSTANCE_NAME/attachments"
    if ! api_expect "list attachments" 200; then
      att_strikes=$((att_strikes+1))
      [ "$att_strikes" -ge 6 ] && die "attachments list failed 6 times (above)"
      sleep 15; continue
    fi
    att_strikes=0
    local att=""; att=$(printf %s "$API_BODY" | attachment_envs) || die "cannot parse attachments: $(printf %s "$API_BODY" | head -c 300)"
    el=$(elapsed_since "$start")
    echo " attachments=[$att] elapsed=${el}s"
    if printf %s "$att" | grep -qw "$ENV_NAME"; then break; fi
    if [ "$el" -ge 120 ] && [ "$att_posted" = 0 ]; then
      att_posted=1
      echo " corrective: $ENV_NAME not attached after 120s; POSTing the attachment once..."
      python3 -c 'import json,sys; json.dump({"environment":"eval"}, open(sys.argv[1],"w"))' "$WORK/attach.json" && python3 -m json.tool "$WORK/attach.json" >/dev/null || die "attachment JSON build failed"
      api_call POST "/organizations/$PROJECT_ID/instances/$INSTANCE_NAME/attachments" "$WORK/attach.json"
      api_expect "create attachment (corrective)" 200 201 || echo "WARN: corrective attachment POST failed (above); poll continues to deadline" >&2
    fi
    [ "$el" -ge 600 ] && die "TIMEOUT env attachment after 600s: [$att]"
    sleep 15
  done

  # envgroup hostname (runtime-discovered; tests use the discovered hostname, never a blind guess)
  api_call GET "/organizations/$PROJECT_ID/envgroups"
  api_expect "list envgroups" 200 || die "envgroups list failed (above)"
  local egline=""; egline=$(printf %s "$API_BODY" | pick_envgroup) || die "cannot parse envgroups: $(printf %s "$API_BODY" | head -c 400)"
  [ -z "$egline" ] && die "no envgroup with hostnames in REST list: $(printf %s "$API_BODY" | head -c 400)"
  ENVGROUP_NAME=$(printf %s "$egline" | awk '{print $1}')
  HOSTNAME_EVAL=$(printf %s "$egline" | awk '{print $2}')
  local egstate=""; egstate=$(normalize_state "$(printf %s "$egline" | awk '{print $3}')")
  echo "ENVGROUP=$ENVGROUP_NAME HOSTNAME=$HOSTNAME_EVAL state=$egstate"
  printf %s "$HOSTNAME_EVAL" | grep -Eq '^[a-z0-9][a-z0-9.-]*[a-z0-9]$' || die "discovered hostname has unexpected characters: [$HOSTNAME_EVAL]"
  start=$(date +%s)
  while [ "$egstate" != ACTIVE ]; do
    api_call GET "/organizations/$PROJECT_ID/envgroups/$ENVGROUP_NAME"
    api_expect "get envgroup" 200 || die "envgroup GET failed (above)"
    egline=$(printf %s "$API_BODY" | pick_envgroup) || die "cannot parse envgroup GET"
    egstate=$(normalize_state "$(printf %s "$egline" | awk '{print $3}')")
    el=$(elapsed_since "$start")
    echo " envgroup state=$egstate elapsed=${el}s"
    case "$egstate" in FAILED|ERROR) die "envgroup terminal state $egstate" ;; esac
    [ "$el" -ge 300 ] && die "TIMEOUT envgroup ACTIVE after 300s (state=$egstate)"
    sleep 15
  done
  echo "***ORG IS READY TO USE***"

  # build + validate bundle (fresh every run; resume is keyed on live content markers below, not on presence alone)
  [ -n "$WORK" ] || WORK=$(mktemp -d) || die "mktemp -d failed"
  echo "Bundle workdir: $WORK"
  build_bundle "$WORK"
  validate_bundle "$WORK"
  make_bundle_zip "$WORK" "$WORK/bundle.zip"

  # resume check: latest revision must carry every policy with content markers + endpoints + READY deployment
  local NEED_POLICIES="AM-BuildTranslateRequest AM-BuildTranslateResponse AM-BuildLanguagesRequest JS-BuildLanguagesResponse VA-VerifyKey Q-EnforceQuota ML-LogTranslation AM-BuildErrorResponse"
  api_call GET "/organizations/$PROJECT_ID/apis/translate-v1"
  if [ "$API_CODE" = 200 ]; then
    LATEST=$(printf %s "$API_BODY" | python3 -c "import json,sys; d=json.load(sys.stdin); d=d[0] if isinstance(d,list) and d and isinstance(d[0],dict) else d; r=d.get('revision',[]) if isinstance(d,dict) else []; r=r if isinstance(r,list) else [r]; print(r[-1] if r else '')" 2>/dev/null) || LATEST=""
  else
    echo " translate-v1 GET http=$API_CODE (fresh import path)"
    LATEST=""
  fi
  if [ -n "$LATEST" ]; then
    local ok=1; local p=""
    for p in $NEED_POLICIES; do
      api_call GET "/organizations/$PROJECT_ID/apis/translate-v1/revisions/$LATEST/policies/$p"
      if [ "$API_CODE" != 200 ] || ! policy_marker_ok "$p" "$API_BODY"; then
        echo " resume: policy $p missing/marker mismatch (http=$API_CODE)"; ok=0
      fi
    done
    api_call GET "/organizations/$PROJECT_ID/apis/translate-v1/revisions/$LATEST/resourcefiles/jsc/JS-BuildLanguagesResponse.js"
    if [ "$API_CODE" != 200 ] || ! printf %s "$API_BODY" | grep -qF "JSON.stringify(payloadObj.data.languages)"; then echo " resume: jsc resource missing/mismatch (http=$API_CODE)"; ok=0; fi
    api_call GET "/organizations/$PROJECT_ID/apis/translate-v1/revisions/$LATEST/proxies/default"
    if [ "$API_CODE" != 200 ] || ! printf %s "$API_BODY" | grep -qF "/translate/v1"; then echo " resume: proxy endpoint basepath mismatch (http=$API_CODE)"; ok=0; fi
    api_call GET "/organizations/$PROJECT_ID/apis/translate-v1/revisions/$LATEST/targets/default"
    if [ "$API_CODE" != 200 ] || ! printf %s "$API_BODY" | grep -qF "translation.googleapis.com/language/translate/v2"; then echo " resume: target endpoint mismatch (http=$API_CODE)"; ok=0; fi
    api_call GET "/organizations/$PROJECT_ID/environments/$ENV_NAME/apis/translate-v1/deployments"
    local verdict=""; verdict=$(printf %s "$API_BODY" | deployment_verdict) || verdict="PARSE_FAIL"
    echo "Existing revision=$LATEST content_ok=$ok deployment_verdict=$verdict"
    if [ "$ok" = 1 ] && [ "$verdict" = READY ]; then
      echo "RESUME: revision $LATEST content-verified and deployed READY; skipping import/deploy"
      SKIP_DEPLOY=1; REV="$LATEST"
    fi
  fi

  if [ "$SKIP_DEPLOY" = 0 ]; then
    echo "Importing translate-v1 bundle via REST..."
    api_call POST "/organizations/$PROJECT_ID/apis?action=import&name=translate-v1" "$WORK/bundle.zip" "application/zip"
    if ! api_expect "import bundle" 200 201; then
      echo " import with application/zip failed; retrying once with application/octet-stream..." >&2
      api_call POST "/organizations/$PROJECT_ID/apis?action=import&name=translate-v1" "$WORK/bundle.zip" "application/octet-stream"
      api_expect "import bundle (octet-stream retry)" 200 201 || die "IMPORT FAILED (both content types; bodies above)"
    fi
    REV=$(printf %s "$API_BODY" | python3 -c "import json,sys; d=json.load(sys.stdin); d=d[0] if isinstance(d,list) and d and isinstance(d[0],dict) else d; print(d.get('revision','') if isinstance(d,dict) else '')" 2>/dev/null) || REV=""
    [ -z "$REV" ] && die "IMPORT returned no revision: $(printf %s "$API_BODY" | head -c 400)"
    echo "Imported revision=$REV"
    # read-back gate: the imported revision must be readable with its policies before deploy
    api_call GET "/organizations/$PROJECT_ID/apis/translate-v1/revisions/$REV"
    api_expect "read back imported policies" 200 || die "imported revision $REV not readable (above)"
    local have=""; have=$(printf %s "$API_BODY" | parse_policy_names) || have=""
    local p2=""
    for p2 in $NEED_POLICIES; do
      printf %s "$have" | grep -qw "$p2" || die "imported revision $REV missing policy $p2 (policies=[$have])"
    done
    echo "Imported revision read-back OK (all 8 policies present)"
    build_deploy_json "$WORK/deploy.json" "$SA"
    echo "Deploying revision $REV to $ENV_NAME with service account $SA ..."
    api_call POST "/organizations/$PROJECT_ID/environments/$ENV_NAME/apis/translate-v1/revisions/$REV/deployments?override=true" "$WORK/deploy.json"
    api_expect "deploy revision" 200 201 || die "DEPLOY POST failed (above); not polling a deployment whose create failed"
    echo " deploy POST accepted: $(printf %s "$API_BODY" | head -c 300)"
    start=$(date +%s); local dep_strikes=0; local dep_reposted=0
    while :; do
      api_call GET "/organizations/$PROJECT_ID/environments/$ENV_NAME/apis/translate-v1/revisions/$REV/deployments"
      if [ "$API_CODE" != 200 ]; then
        echo " deployment GET http=$API_CODE body=$(printf %s "$API_BODY" | head -c 300)" >&2
        [ "$API_CODE" = 404 ] && die "deployment GET 404 after accepted deploy POST (above)"
        dep_strikes=$((dep_strikes+1))
        [ "$dep_strikes" -ge 6 ] && die "deployment GET failed 6 times (last http=$API_CODE, body above)"
        sleep 10; continue
      fi
      dep_strikes=0
      verdict=$(printf %s "$API_BODY" | deployment_verdict) || verdict="PARSE_FAIL"
      el=$(elapsed_since "$start")
      echo " deployment verdict=$verdict elapsed=${el}s"
      [ "$verdict" = READY ] && break
      [ "$verdict" = ERROR ] && die "deployment entered ERROR: $(printf %s "$API_BODY" | head -c 600)"
      if [ "$verdict" = PARSE_FAIL ]; then
        dep_strikes=$((dep_strikes+1))
        [ "$dep_strikes" -ge 3 ] && die "deployment response unparseable 3 times: $(printf %s "$API_BODY" | head -c 400)"
      fi
      if [ "$verdict" = EMPTY ] && [ "$el" -ge 180 ] && [ "$dep_reposted" = 0 ]; then
        dep_reposted=1
        echo " corrective: deployment still EMPTY after 180s; re-POSTing deploy once (override=true)..."
        api_call POST "/organizations/$PROJECT_ID/environments/$ENV_NAME/apis/translate-v1/revisions/$REV/deployments?override=true" "$WORK/deploy.json"
        api_expect "deploy revision (corrective re-POST)" 200 201 || echo "WARN: corrective deploy re-POST failed (above); poll continues to deadline" >&2
      fi
      [ "$el" -ge 600 ] && die "TIMEOUT deployment READY after 600s. Last body: $(printf %s "$API_BODY" | head -c 600)"
      sleep 10
    done
  fi

  # Task 3: product (get-or-create/update, enforced read-back)
  build_product_json "$WORK/product.json"
  api_call GET "/organizations/$PROJECT_ID/apiproducts/translate-product"
  if [ "$API_CODE" = 200 ]; then
    local pv=""; pv=$(printf %s "$API_BODY" | product_verdict) || pv="MISMATCH"
    if [ "$pv" = OK ]; then echo "translate-product exists and verdict OK; no update needed"
    else
      echo "translate-product exists but verdict: $pv -> updating via PUT"
      api_call PUT "/organizations/$PROJECT_ID/apiproducts/translate-product" "$WORK/product.json"
      api_expect "update product" 200 || die "product PUT failed (above)"
    fi
  elif [ "$API_CODE" = 404 ]; then
    api_call POST "/organizations/$PROJECT_ID/apiproducts" "$WORK/product.json"
    api_expect "create product" 200 201 || die "product POST failed (above)"
    echo "translate-product created"
  else
    die "product GET http=$API_CODE: $(printf %s "$API_BODY" | head -c 400)"
  fi
  start=$(date +%s)
  while :; do
    api_call GET "/organizations/$PROJECT_ID/apiproducts/translate-product"
    api_expect "read back product" 200 || die "product read-back GET failed (above)"
    pv=$(printf %s "$API_BODY" | product_verdict) || pv="MISMATCH"
    el=$(elapsed_since "$start")
    echo " product verdict=$pv elapsed=${el}s"
    [ "$pv" = OK ] && break
    [ "$el" -ge 120 ] && die "product read-back still mismatched after 120s: $pv body=$(printf %s "$API_BODY" | head -c 600)"
    sleep 10
  done

  # developer (get-or-create; 409 is resume)
  build_developer_json "$WORK/developer.json"
  api_call GET "/organizations/$PROJECT_ID/developers/joe@example.com"
  if [ "$API_CODE" = 200 ]; then
    echo "developer joe@example.com exists"
  elif [ "$API_CODE" = 404 ]; then
    api_call POST "/organizations/$PROJECT_ID/developers" "$WORK/developer.json"
    if [ "$API_CODE" = 409 ]; then echo "developer create 409 (already exists, resume)"
    else api_expect "create developer" 200 201 || die "developer POST failed (above)"; echo "developer created"; fi
  else
    die "developer GET http=$API_CODE: $(printf %s "$API_BODY" | head -c 400)"
  fi
  api_call GET "/organizations/$PROJECT_ID/developers/joe@example.com"
  api_expect "read back developer" 200 || die "developer read-back failed (above)"
  printf %s "$API_BODY" | python3 -c "
import json,sys
d=json.load(sys.stdin)
if isinstance(d,list): d=d[0] if d and isinstance(d[0],dict) else {}
assert d.get('email')=='joe@example.com' and d.get('firstName')=='Joe' and d.get('lastName')=='Example', d
print('developer read-back OK')
" || die "developer read-back field mismatch: $(printf %s "$API_BODY" | head -c 400)"

  # app + key (strict approved-credential extraction, repair via PUT, enforced poll)
  build_app_json "$WORK/app.json"
  api_call GET "/organizations/$PROJECT_ID/developers/joe@example.com/apps/translate-app"
  if [ "$API_CODE" = 404 ]; then
    api_call POST "/organizations/$PROJECT_ID/developers/joe@example.com/apps" "$WORK/app.json"
    if [ "$API_CODE" = 409 ]; then echo "app create 409 (already exists, resume)"
    else api_expect "create app" 200 201 || die "app POST failed (above)"; echo "app created"; fi
  elif [ "$API_CODE" != 200 ]; then
    die "app GET http=$API_CODE: $(printf %s "$API_BODY" | head -c 400)"
  fi
  start=$(date +%s); local repaired=0
  while :; do
    api_call GET "/organizations/$PROJECT_ID/developers/joe@example.com/apps/translate-app"
    api_expect "read back app" 200 || die "app read-back GET failed (above)"
    local krc=0
    KEY=$(printf %s "$API_BODY" | extract_consumer_key) || krc=$?
    el=$(elapsed_since "$start")
    if [ -n "$KEY" ]; then echo "app read-back OK (approved credential for translate-product) elapsed=${el}s"; break; fi
    echo " no approved key yet (extract rc=$krc) elapsed=${el}s app=$(printf %s "$API_BODY" | head -c 300)"
    if [ "$el" -ge 60 ] && [ "$repaired" = 0 ]; then
      repaired=1; echo " repairing app product association via PUT..."
      api_call PUT "/organizations/$PROJECT_ID/developers/joe@example.com/apps/translate-app" "$WORK/app.json"
      api_expect "repair app" 200 || echo "WARN: app PUT repair failed (above); poll continues to deadline" >&2
    fi
    [ "$el" -ge 180 ] && die "no approved API key for translate-app after 180s. App body: $(printf %s "$API_BODY" | head -c 600)"
    sleep 10
  done
  printf %s "$KEY" | grep -Eq '^[A-Za-z0-9_-]+$' || die "consumer key has unexpected characters; refusing to embed it in a remote command"
  echo "KEY=$KEY  (copy this; panel value for tests)"

  # test VM (runtime list by exact short name; zone basename; start if TERMINATED)
  local vms=""; local verr=""; verr=$(mktemp); local vrc=0
  vms=$(gcloud compute instances list --format=json 2>"$verr") || vrc=$?
  [ "$vrc" != 0 ] && { echo "instances list stderr: $(cat "$verr")" >&2; rm -f "$verr"; die "compute instances list failed rc=$vrc"; }
  rm -f "$verr"
  local vmline=""
  vmline=$(printf %s "$vms" | python3 -c "
import json,sys
d=json.load(sys.stdin)
if isinstance(d,dict): d=d.get('items',[])
if not isinstance(d,list): d=[]
names=[]
for i in d:
    if not isinstance(i,dict): continue
    names.append(i.get('name',''))
    if i.get('name')=='apigeex-test-vm':
        print(i.get('zone','')+' '+i.get('status','')); sys.exit(0)
print('NOTFOUND '+' '.join(names))
") || die "cannot parse instances list"
  case "$vmline" in NOTFOUND*) die "apigeex-test-vm not found in runtime instance list: $vmline" ;; esac
  TEST_ZONE=$(zone_basename "$(printf %s "$vmline" | awk '{print $1}')")
  local vmstatus=""; vmstatus=$(normalize_state "$(printf %s "$vmline" | awk '{print $2}')")
  echo "TEST_VM_ZONE=$TEST_ZONE status=$vmstatus"
  [ -z "$TEST_ZONE" ] && die "could not derive test VM zone from: $vmline"
  if [ "$vmstatus" = TERMINATED ]; then
    echo "test VM TERMINATED; starting..."
    gcloud compute instances start apigeex-test-vm --zone="$TEST_ZONE" || die "VM start failed (stderr above)"
    vmstatus="STAGING"
  fi
  start=$(date +%s); local vm_restarted=0
  while [ "$vmstatus" != RUNNING ]; do
    local st=""; local sterr=""; sterr=$(mktemp); st=$(gcloud compute instances describe apigeex-test-vm --zone="$TEST_ZONE" --format="value(status)" 2>"$sterr") || { echo " vm describe stderr: $(cat "$sterr" | tail -2)" >&2; st=""; }; rm -f "$sterr"
    vmstatus=$(normalize_state "$st")
    el=$(elapsed_since "$start")
    echo " vm status=${vmstatus:-EMPTY} elapsed=${el}s"
    [ "$vmstatus" = RUNNING ] && break
    if [ "$vmstatus" = TERMINATED ] && [ "$vm_restarted" = 0 ]; then
      vm_restarted=1; echo " corrective: VM TERMINATED mid-poll; starting it once..."
      gcloud compute instances start apigeex-test-vm --zone="$TEST_ZONE" || die "VM start (corrective) failed (stderr above)"
    fi
    [ "$el" -ge 300 ] && die "TIMEOUT VM RUNNING after 300s (status=$vmstatus)"
    sleep 15
  done

  # ssh flag capability (whole-token help check; print the route used)
  build_ssh_flags

  # readiness: real route POST /translate/v1?lang=de with valid Key; lean 300s poll with corrective re-checks
  echo "Polling real route POST /translate/v1?lang=de on https://$HOSTNAME_EVAL with valid Key (300s cap)..."
  start=$(date +%s); local iam_checked=0; local ssh_fails=0; local code500_strikes=0
  while :; do
    vm_http POST "/translate/v1?lang=de" 1 '{"text":"Hello world!"}'
    local cls=""; cls=$(classify_http "$VM_CODE" "$VM_BODY")
    if [ "$VM_CODE" = 500 ]; then
      code500_strikes=$((code500_strikes+1))
      echo " target 500 strike $code500_strikes/5 (transient target errors retry; persistent 500 is a config fault)" >&2
      [ "$code500_strikes" -ge 5 ] && die "persistent HTTP 500 from the proxy target (5 strikes): $(printf %s "$VM_BODY" | head -c 400)"
    else
      code500_strikes=0
    fi
    el=$(elapsed_since "$start")
    echo " code=$VM_CODE class=$cls elapsed=${el}s body=$(printf %s "$VM_BODY" | head -c 160)"
    if [ "$VM_CODE" = 000 ]; then
      ssh_fails=$((ssh_fails+1))
      echo " ssh/transport failure #$ssh_fails stderr: $(printf %s "$VM_ERR" | tail -3)" >&2
      if printf %s "$VM_ERR" | grep -qiE 'permission denied|PERMISSION_DENIED|not authorized|Authorize'; then
        die "IAP SSH authorization problem (stderr above). Click Authorize in Cloud Shell if prompted, then rerun (resume-safe)."
      fi
      [ "$ssh_fails" -ge 4 ] && die "repeated ssh transport failures (stderr above); not burning the full poll blind"
    else
      ssh_fails=0
    fi
    [ "$cls" = PASS ] && break
    if [ "$cls" = FAIL ] || [ "$cls" = APP404 ]; then
      die "readiness got class=$cls http=$VM_CODE (config error, not propagation): $(printf %s "$VM_BODY" | head -c 400)"
    fi
    if [ "$cls" = IAM ]; then
      if [ "$iam_checked" = 0 ]; then
        iam_checked=1
        echo " 401/403 with a verified key: re-reading app credential status (corrective)..."
        api_call GET "/organizations/$PROJECT_ID/developers/joe@example.com/apps/translate-app"
        echo " app now: $(printf %s "$API_BODY" | head -c 300)"
      fi
      [ "$el" -ge 180 ] && die "persistent 401/403 for 180s with an approved key (key/product association problem, not app down). Last body: $(printf %s "$VM_BODY" | head -c 300)"
    fi
    if [ "$el" -ge 150 ] && [ "$el" -lt 165 ]; then
      api_call GET "/organizations/$PROJECT_ID/environments/$ENV_NAME/apis/translate-v1/revisions/$REV/deployments"
      echo " corrective deployment re-check verdict=$(printf %s "$API_BODY" | deployment_verdict)"
    fi
    if [ "$el" -ge 300 ]; then
      api_call GET "/organizations/$PROJECT_ID/environments/$ENV_NAME/apis/translate-v1/deployments"
      die "TIMEOUT readiness after 300s. Last body: $(printf %s "$VM_BODY" | head -c 300) Deployments: $(printf %s "$API_BODY" | head -c 400)"
    fi
    sleep 15
  done
  printf %s "$VM_BODY" | python3 -c "
import json,sys
d=json.load(sys.stdin)
if isinstance(d,list): d=d[0] if d and isinstance(d[0],dict) else {}
t=d.get('translated','')
assert t and t!='Hello world!', d
print('de translation OK:', t)
" || die "de response lacks a real translation: $(printf %s "$VM_BODY" | head -c 300)"

  echo "--- Enforced checks (Tasks 2/3/5 behaviour) ---"
  vm_http_expect "no-key rejected" POST "/translate/v1?lang=de" 0 '{"text":"Hello world!"}' 401 "" || die "VerifyAPIKey check failed: request without Key was not rejected with 401"
  vm_http_expect "languages array" GET "/translate/v1/languages" 1 "" 200 "" || die "languages check failed"
  printf %s "$VM_BODY" | python3 -c "
import json,sys
d=json.load(sys.stdin)
assert isinstance(d,list) and len(d)>0 and 'language' in d[0] and 'name' in d[0], str(d)[:200]
print('languages JSON array OK, entries:', len(d))
" || die "languages body is not a JSON array of {language,name}: $(printf %s "$VM_BODY" | head -c 300)"
  vm_http_expect "default lang es" POST "/translate/v1" 1 '{"text":"Hello world!"}' 200 "" || die "default-language check failed"
  printf %s "$VM_BODY" | python3 -c "
import json,sys
d=json.load(sys.stdin)
if isinstance(d,list): d=d[0] if d and isinstance(d[0],dict) else {}
t=d.get('translated','')
assert t and t!='Hello world!', d
print('default (es) translation OK:', t)
" || die "default-language response lacks a translation: $(printf %s "$VM_BODY" | head -c 300)"
  vm_http POST "/translate/v1?lang=invalid" 1 '{"text":"Hello world!"}'
  echo " [invalid lang] http=$VM_CODE body=$(printf %s "$VM_BODY" | head -c 200)"
  # Fault-rule propagation can lag the deployment READY verdict (live
  # 2026-12-19: raw backend 400 for the first minutes, rewritten later).
  # Poll up to 180s instead of dying on the second attempt.
  start=$(date +%s)
  while ! printf %s "$VM_BODY" | grep -qF "Invalid request. Verify the lang query parameter."; do
    el=$(elapsed_since "$start")
    [ "$el" -ge 180 ] && die "Task 5 fault rewrite not observed after 180s (expected the rewritten error body; got http=$VM_CODE $(printf %s "$VM_BODY" | head -c 300))"
    echo " [invalid lang] rewrite not propagated yet elapsed=${el}s; retrying in 15s"
    sleep 15
    vm_http POST "/translate/v1?lang=invalid" 1 '{"text":"Hello world!"}'
    echo " [invalid lang retry] http=$VM_CODE body=$(printf %s "$VM_BODY" | head -c 200)"
  done
  echo " [invalid lang] rewritten error observed"

  # Task 4 log: lean poll with a corrective re-invoke; absent log is not a false DONE
  echo "Polling Cloud Logging for the translate log (180s cap, corrective re-invoke at 90s)..."
  start=$(date +%s); local reinvoked=0; local log_ok=0
  while :; do
    local lout=""; local lerr=""; lerr=$(mktemp); local lrc=0
    lout=$(gcloud logging read 'logName : "translate"' --limit=5 --format=json 2>"$lerr") || lrc=$?
    if [ "$lrc" != 0 ]; then echo " logging read rc=$lrc: $(cat "$lerr" | tail -2)" >&2; fi
    rm -f "$lerr"
    if printf %s "$lout" | python3 -c "
import json,sys
try: d=json.load(sys.stdin)
except Exception: sys.exit(1)
entries=d if isinstance(d,list) else (d.get('entries',[]) if isinstance(d,dict) else [])
for e in entries:
    if not isinstance(e,dict): continue
    tp=str(e.get('textPayload',''))
    if '|Hello world!|' in tp: print('log entry OK:', tp[:120]); sys.exit(0)
sys.exit(1)
"; then log_ok=1; break; fi
    el=$(elapsed_since "$start")
    echo " log not visible yet elapsed=${el}s"
    if [ "$el" -ge 90 ] && [ "$reinvoked" = 0 ]; then
      reinvoked=1; echo " corrective: one more translate call to generate a fresh log entry..."
      vm_http POST "/translate/v1?lang=de" 1 '{"text":"Hello world!"}' || true
    fi
    [ "$el" -ge 180 ] && break
    sleep 15
  done
  [ "$log_ok" = 1 ] || die "Task 4 log entry not visible after 180s (ingestion delay or MessageLogging fault). Rerun this script in 1-2 minutes (resume-safe) or check: gcloud logging read 'logName : \"translate\"' --limit=5"

  echo "=== DONE marker=$MARKER revision=$REV KEY=$KEY ==="
  echo "All enforced checks passed (IAM read-backs, deployment READY, product verdict, approved key, de/es/languages/no-key/invalid-lang behaviour, Task 4 log entry)."
  echo "Now click Check my progress for Tasks 1-5."
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
