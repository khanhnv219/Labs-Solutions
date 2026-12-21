#!/bin/bash
# GSP393 Implement CI/CD Pipelines on Google Cloud: Challenge Lab
# VERSION: fix12-2026-12-21
# Aligned with focuses/52826 (crawled 2026-12-14): Cloud Build builds leeroy-web/leeroy-app
# (no local skaffold binary), Cloud Deploy releases use --source web/ --images, Task 6
# edits app.go to v2 and tags leeroy-app:v2, Task 7 rolls staging back to web-app-001.
# fix3 (2026-12-15 audit): enforced read-backs (pipeline stages, target cluster/approval,
# deployment availability + exact image tags), renderState gate with delete/recreate on
# FAILED render, newest-by-createTime rollout selection with priority fallback, FAILED
# rollout re-creation (rollouts create / promote --to-target), hash-keyed image resume,
# exact-tag registry checks, --region on every deploy call (runtime-detected), service
# identity + IAM propagation read-backs, canonical YAML/app.go edits with parse tests,
# pause EOF dies, rollback-already-done resume, sparse clone.
# fix4 (2026-12-17 audit): ANSI-stripped help capture, capture-first kubectl
# context check (no producer|grep -q under pipefail), APPROVAL_REJECTED is a
# terminal rollout failure, deployment gate requires full rollout completion
# (updated==available==replicas, observedGeneration) plus tag-or-digest image
# match and Ready-pod imageID verification (spec-tag + avail>=1 false-passed
# mid-rollout and false-failed digest-pinned renders), release image read-back
# before rollout, full-completion rerun short-circuits after rollback, bare
# promote never used for staging retries, mid-poll correctives/strikes
# (rollout no-match recreate, build/cluster unknown-state strikes, cluster
# absent grace, ImagePullBackOff reader grant + pod recycle, CrashLoop
# fail-fast), namespace Active poll, prompt/env normalisation, gcloud project
# config guard, build-id UUID extraction, renderState artifact fallback.
# fix5 (2026-12-18 sweep vs live error classes from GSP399/GSP322):
# (A) every JSON parser normalises list-wrapped describe output [{...}]
# (GSP399 fix9 lesson) and guards null/non-dict items, so a list-wrapped
# payload can no longer crash .get() into a false verdict; repo read-back
# moved to a mock-tested parser (repo_attrs). (C) --region for deploy is
# gated on releases create + rollouts list + apply help (was sampled from
# releases create only, then applied to every subcommand); cluster describe
# calls branch --zone/--region by the cluster's real location instead of
# assuming --zone=$ZONE. (D) transient rollouts-list failure in
# ensure_rollout retries once then dies with stderr instead of being read
# as "no rollout yet" and creating a duplicate; main cluster-location loop
# checks list rc; parse/mismatch dies print the raw payload tail;
# printf|grep -q replaced with herestrings (no producer pipe under
# pipefail). (B) audited clean: all polls use SECONDS-start with start
# initialised, no pipeline-subshell assignments, no top-level local.
# fix6 (2026-12-19 audit): (P0) watch-items log moved after
# detect_region_zone ($REGION was read before assignment under set -u)
# and detect globals pre-initialised; release_images_ok normalises the
# documented buildArtifacts.tag shapes (bare tag / full URI / digest)
# instead of false-failing a correct release into delete+recreate;
# task-state routing (rolled_back / task6_done / normal) runs BEFORE the
# Task 4/5 verifies so a rerun after Task 6 reaches the Task 7 pause
# instead of dying on the staging :v1 verify, and app.go is restored
# from c3cae80 before the v1 builds so :v1 is never rebuilt from v2
# source. (P1) deployment digests re-resolve every poll round (release
# buildArtifacts digest preferred) and rc2 only fails after two
# resolved-digest mismatch rounds; --region is gated per deploy
# subcommand with an arg-error flip to the config route
# (deploy_capture); image_tag_exists falls through to the images-list
# fallback on a tags-list shape miss and post-build gates poll 90s;
# IAM grants re-grant once mid-poll and repo/pipeline/target read-backs
# retry 3x. (P2) structural YAML canonicalisation (PyYAML, regex
# fallback), duplicate-key parse test, run_capture timeout + stdin
# /dev/null, epoch rollout-time ordering, promote-first for the first
# prod rollout, render fallback requires targetArtifacts, rollout
# unknown-state strikes, app.go comment-line skip, envsubst template
# var pre-check, release delete poll-until-gone, partial-clone
# recovery, kubectl --request-timeout, combined-output ALREADY_EXISTS.
# fix10 (2026-12-19 live Task 3, supersedes live fix9 8494bcf6): fix9 preferred
# the regional cluster but resumed on rollouts that SUCCEEDED against the old
# zonal cluster, so its deployment verify polls an empty regional cluster for
# 300s and dies; it also skipped regional creation when only a zonal cluster
# existed, and its push zeroed the guide again. fix10 adds the repoint refresh
# below, creates the regional cluster when only zonal exists, and restores the
# guide. Checker scored Task 3 10/20 "Please create
# the 'cd-staging' target" although the target existed and read back clean.
# Root cause: the lab text creates the clusters with --node-locations only
# (regional cluster, single-zone nodes), while fix8 created ZONAL clusters
# (--zone), so the target cluster path carried locations/<zone> and the
# checker (which builds the expected path from the lab region) rejected it.
# fix10 creates REGIONAL clusters (--region + --node-locations=$ZONE),
# prefers the regional entry when a same-name zonal cluster from an earlier
# run coexists, polls the regional cluster specifically, repoints the
# targets, forces fresh rollouts when a target cluster path changed (old
# SUCCEEDED rollouts deployed to the old cluster and prove nothing about
# the new one), and deletes the leftover same-name zonal clusters once the
# regional targets verify. Also restores the guide zeroed by the fix8 push.
set -uo pipefail

VERSION_MARKER="fix12-2026-12-21"
# Detect globals pre-initialised (preset env values preserved): no code
# path may expand REGION/ZONE/PROJECT_ID before detect_* assigns them.
# fix11 (live 19/12/2026 evening): the lab GA gcloud has NO
# `rollouts create` subcommand (Invalid choice), so fresh-rollout creation
# falls back to the Cloud Deploy REST API (proven live: rescue rollouts
# created + SUCCEEDED via REST); approve_rollout confirms
# PENDING_APPROVAL by fresh describe before approving (approving a
# not-yet-pending rollout terminal-rejects it: APPROVAL_REJECTED live);
# Task 3 convergence now also polls the pipeline Targets linkage and
# prints when Task 3 is safe to check; leftover zonal clusters are
# polled until actually gone before the Task 7 pause.
PROJECT_ID="${PROJECT_ID:-}"; REGION="${REGION:-}"; ZONE="${ZONE:-}"
PROJECT_NUMBER=""; REPO_PATH=""
log()  { echo "[gsp393] $*"; }
warn() { echo "[gsp393][WARN] $*" >&2; }
die()  { echo "[gsp393][ERROR] $*" >&2; exit 1; }

# Capture globals for run_capture. Helpers that set globals are ALWAYS called
# plainly (never inside $(...)): command substitution runs in a subshell, so
# globals set there never reach the caller and set -u kills the script.
CAP_OUT=""; CAP_ERR=""; CAP_RC=0
run_capture() { # command...  (plain call only; sets CAP_OUT/CAP_ERR/CAP_RC)
  # stdin is /dev/null and a timeout bounds every call: a gcloud/kubectl/
  # git call that prompts or hangs must never stall the lab clock in
  # silence (fix6 R8). RUN_CAPTURE_TIMEOUT overrides the 180s default.
  local of ef tmo="${RUN_CAPTURE_TIMEOUT:-180}"
  of="$(mktemp)"; ef="$(mktemp)"
  if command -v timeout >/dev/null 2>&1; then
    timeout "$tmo" "$@" </dev/null >"$of" 2>"$ef"; CAP_RC=$?
  else
    "$@" </dev/null >"$of" 2>"$ef"; CAP_RC=$?
  fi
  CAP_OUT="$(cat "$of")"; CAP_ERR="$(cat "$ef")"
  rm -f "$of" "$ef"
}
run_capture_t() { # timeout_s command... (plain call only; sets CAP_*)
  local RUN_CAPTURE_TIMEOUT="$1"; shift
  run_capture "$@"
}
arg_error()  { grep -qiE 'unrecognized arguments|no such option|unknown flag|invalid choice|unknown command' <<<"${1:-}"; }
not_found()  { grep -qiE 'not[ _-]?found|does not exist|NOT_FOUND|404' <<<"${1:-}"; }
already_exists() { grep -qiE 'ALREADY_EXISTS|already exists' <<<"${1:-}"; }

# Prompt that dies on EOF (a closed stdin must never fall through to the
# destructive/next step the prompt guards). Usage: prompt_required VAR "text"
normalize_value() { # strip backticks/quotes/whitespace a natural copy-paste carries
  local v="${1:-}"
  v="${v//\`/}"; v="${v//\"/}"; v="${v//\'/}"
  v="$(printf '%s' "$v" | tr -d '[:space:]')"
  v="${v%/}"
  printf '%s' "$v"
}
prompt_required() {
  local var="$1" text="$2" val="" norm=""
  if ! read -r -p "$text" val; then
    die "EOF at prompt ('$text'). Stopping instead of guessing; rerun in an interactive Cloud Shell."
  fi
  norm="$(normalize_value "$val")"
  [ -n "$norm" ] || die "Empty answer at prompt ('$text')."
  [ "$norm" != "$val" ] && log "Prompt answer normalised: '$val' -> '$norm'"
  printf -v "$var" '%s' "$norm"
}

# ---------- state normalization + classifiers ----------
norm_state() { # trim, uppercase, spaces/hyphens -> _, strip enum prefixes
  local s="${1:-}"
  s="$(printf '%s' "$s" | tr '[:lower:]' '[:upper:]' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//; s/[[:space:]-]+/_/g')"
  s="${s#JOB_STATE_}"; s="${s#ROLLOUT_STATE_}"; s="${s#STATE_}"
  printf '%s' "$s"
}
rollout_class() { # ok | fail | approval | active
  case "$(norm_state "${1:-}")" in
    SUCCEEDED) echo ok ;;
    FAILED|CANCELLED|CANCELED|HALTED|APPROVAL_REJECTED) echo fail ;;
    PENDING_APPROVAL) echo approval ;;
    *) echo active ;;
  esac
}
build_class() { # ok | fail | active
  case "$(norm_state "${1:-}")" in
    SUCCESS|SUCCEEDED) echo ok ;;
    FAILURE|FAILED|INTERNAL_ERROR|TIMEOUT|CANCELLED|CANCELED|EXPIRED) echo fail ;;
    *) echo active ;;
  esac
}
cluster_class() { # ok | fail | active
  case "$(norm_state "${1:-}")" in
    RUNNING) echo ok ;;
    ERROR|STOPPING) echo fail ;;
    *) echo active ;;
  esac
}
render_class() { # ok | fail | active
  case "$(norm_state "${1:-}")" in
    SUCCEEDED) echo ok ;;
    FAILED) echo fail ;;
    *) echo active ;;
  esac
}

# ---------- CLI help / flag detection (whole-token, plural-safe) ----------
help_has_flag() { # help_text flag  -> whole token: --tag must not match --tags
  local text="$1" flag="$2"
  grep -qE "(^|[^A-Za-z0-9-])${flag}([]=[:space:],]|$)" <<<"$text"
}
help_has_word() { # help_text word
  grep -qw -- "$2" <<<"$1"
}
strip_ansi() { # stdin -> stdout without ANSI colour codes
  sed -E 's/\x1b\[[0-9;]*[A-Za-z]//g; s/\x1b\][^\x07]*\x07//g'
}
cmd_help() { # command... -> echoes combined help text (safe in $(...): echoes only)
  local of ef out
  of="$(mktemp)"; ef="$(mktemp)"
  if command -v timeout >/dev/null 2>&1; then timeout 30 "$@" --help </dev/null >"$of" 2>"$ef" || true; else "$@" --help </dev/null >"$of" 2>"$ef" || true; fi
  out="$(cat "$of" "$ef" | strip_ansi)"
  rm -f "$of" "$ef"
  printf '%s' "$out"
}

# ---------- pure parsers (stdin in, verdict out; mock-tested) ----------
# pick_rollout TARGET [EXCLUDE_NAME]: stdin CSV name,targetId,state,createTime.
# Prints "shortname NORMALIZED_STATE createTime" for the authoritative rollout:
# newest createTime wins; rows without a time fall back to priority
# active > fail > ok (an old SUCCEEDED never masks a newer active/failed one).
pick_rollout() {
  local _data; _data="$(cat)"
  _DATA="$_data" python3 - "$1" "${2:-}" <<'PYEOF'
import csv, io, os, re, sys
from datetime import datetime, timezone
target, exclude = sys.argv[1], sys.argv[2]
def norm(s):
    s = (s or "").strip().upper().replace(" ", "_").replace("-", "_")
    for p in ("JOB_STATE_", "ROLLOUT_STATE_", "STATE_"):
        if s.startswith(p):
            s = s[len(p):]
    return s
def prio(s):
    if s == "SUCCEEDED":
        return 1
    if s in ("FAILED", "CANCELLED", "CANCELED", "HALTED", "APPROVAL_REJECTED"):
        return 2
    return 3
def epoch(s):
    # RFC 3339 -> epoch seconds. String order misorders mixed fractional
    # forms within one second (fix6 R6); unparseable times are oldest.
    s = (s or "").strip()
    if not s:
        return None
    s2 = re.sub(r"(\.\d{6})\d+", r"\1", s.replace("Z", "+00:00").replace("z", "+00:00"))
    try:
        dt = datetime.fromisoformat(s2)
    except Exception:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return dt.timestamp()
best = None
for idx, row in enumerate(csv.reader(io.StringIO(os.environ.get("_DATA", "")))):
    if len(row) < 3:
        continue
    name = row[0].strip().rsplit("/", 1)[-1]
    tid = row[1].strip()
    state = norm(row[2])
    ctime = row[3].strip() if len(row) > 3 else ""
    if tid != target or not name or name == exclude:
        continue
    ep = epoch(ctime)
    key = (1 if ep is not None else 0, ep if ep is not None else 0.0, prio(state), idx)
    if best is None or key > best[0]:
        best = (key, name, state, ctime)
if best:
    print(best[1], best[2], best[3])
PYEOF
}
# cluster_from_list NAME: stdin = gcloud container clusters list --format=json.
# Prints "location STATUS" or nothing when absent. Matches short and full names.
# When a same-name ZONAL cluster (fix8 or earlier) coexists with the REGIONAL
# one the lab/checker expects, the regional entry (location == $REGION) wins:
# list order must never hand back the zonal cluster (fix9).
cluster_from_list() {
  local _data; _data="$(cat)"
  _DATA="$_data" _REGION="${REGION:-}" python3 - "$1" <<'PYEOF'
import json, os, sys
want = sys.argv[1]
region = os.environ.get("_REGION", "")
try:
    items = json.loads(os.environ.get("_DATA", ""))
except Exception:
    sys.exit(0)
if isinstance(items, dict):
    items = items.get("clusters", []) or []
if isinstance(items, list) and len(items) == 1 and isinstance(items[0], dict) and "clusters" in items[0]:
    items = items[0].get("clusters", []) or []
if not isinstance(items, list):
    sys.exit(0)
first = None
for it in items:
    if not isinstance(it, dict):
        continue
    name = str(it.get("name", ""))
    if name == want or name.rsplit("/", 1)[-1] == want:
        loc = str(it.get("location", "") or it.get("zone", ""))
        entry = (loc, str(it.get("status", "")).strip().upper())
        if region and loc == region:
            print(entry[0], entry[1])
            sys.exit(0)
        if first is None:
            first = entry
if first is not None:
    print(first[0], first[1])
PYEOF
}

# iam_has_role MEMBER ROLE: stdin = get-iam-policy --format=json. Exact member
# match only (a substring member must never count as a grant).
iam_has_role() {
  local _data; _data="$(cat)"
  _DATA="$_data" python3 - "$1" "$2" <<'PYEOF'
import json, os, sys
member, role = sys.argv[1], sys.argv[2]
try:
    pol = json.loads(os.environ.get("_DATA", ""))
except Exception:
    sys.exit(1)
if isinstance(pol, list):
    pol = pol[0] if pol and isinstance(pol[0], dict) else {}
if not isinstance(pol, dict):
    sys.exit(1)
for b in pol.get("bindings", []) or []:
    if isinstance(b, dict) and b.get("role") == role and member in (b.get("members") or []):
        sys.exit(0)
sys.exit(1)
PYEOF
}

# parse_tags_value NAME TAG: stdin lines "package,tag1,tag2" from
# artifacts docker images list --format='value(package,tags)'. Exact package
# basename + exact tag (v1 must not match v10).
parse_tags_value() {
  local _data; _data="$(cat)"
  _DATA="$_data" python3 - "$1" "$2" <<'PYEOF'
import os, sys
name, tag = sys.argv[1], sys.argv[2]
for line in os.environ.get("_DATA", "").splitlines():
    line = line.strip()
    if not line:
        continue
    parts = line.split(",")
    pkg = parts[0].strip().rsplit("/", 1)[-1]
    def norm_tag(s):
        s = s.strip()
        if "/tags/" in s:
            s = s.rsplit("/tags/", 1)[-1]
        elif "/" in s:
            s = s.rsplit("/", 1)[-1]
        if "@" in s:
            return ""
        return s.rsplit(":", 1)[-1] if ":" in s else s
    tags = [norm_tag(p) for p in parts[1:]]
    # value(package,tags) may space-join tags in one field on some builds.
    if len(tags) == 1:
        tags = tags[0].split()
    if pkg == name and tag in tags:
        sys.exit(0)
sys.exit(1)
PYEOF
}

# image_ref_has_tag REF TAG: exact tag match on a full image reference.
image_ref_has_tag() {
  python3 - "$1" "$2" <<'PYEOF'
import sys
ref, tag = sys.argv[1], sys.argv[2]
if "@" in ref:
    sys.exit(1)  # digest form carries no tag to verify
last = ref.rsplit("/", 1)[-1]
if ":" not in last:
    sys.exit(1)
sys.exit(0 if last.rsplit(":", 1)[-1] == tag else 1)
PYEOF
}

# release_render_state: stdin = releases describe --format=json.
# Prints renderState, or nothing when the field is absent (parser failure).
release_render_state() {
  local _data; _data="$(cat)"
  _DATA="$_data" python3 - <<'PYEOF'
import json, os, sys
try:
    d = json.loads(os.environ.get("_DATA", ""))
except Exception:
    sys.exit(0)
if isinstance(d, list):
    d = d[0] if d and isinstance(d[0], dict) else {}
if not isinstance(d, dict):
    sys.exit(0)
v = d.get("renderState", "")
if v:
    print(str(v).strip().upper())
PYEOF
}

# pipeline_stage_ids: stdin = delivery-pipelines describe --format=json.
# Prints comma-joined stage targetIds in order.
pipeline_stage_ids() {
  local _data; _data="$(cat)"
  _DATA="$_data" python3 - <<'PYEOF'
import json, os, sys
try:
    d = json.loads(os.environ.get("_DATA", ""))
except Exception:
    sys.exit(0)
if isinstance(d, list):
    d = d[0] if d and isinstance(d[0], dict) else {}
if not isinstance(d, dict):
    sys.exit(0)
if not d.get("serialPipeline"):
    for _v in d.values():
        if isinstance(_v, dict) and _v.get("serialPipeline"):
            d = _v
            break
stages = ((d.get("serialPipeline") or {}).get("stages")) or d.get("stages") or []
ids = [str(s.get("targetId", "")) for s in stages if isinstance(s, dict)]
print(",".join(ids))
PYEOF
}

# target_attrs: stdin = targets describe --format=json.
# Prints "cluster_path requireApproval" (requireApproval true|false|absent).
target_attrs() {
  local _data; _data="$(cat)"
  _DATA="$_data" python3 - <<'PYEOF'
import json, os, sys
try:
    d = json.loads(os.environ.get("_DATA", ""))
except Exception:
    print(" absent"); sys.exit(0)
if isinstance(d, list):
    d = d[0] if d and isinstance(d[0], dict) else {}
if not isinstance(d, dict):
    print(" absent"); sys.exit(0)
if not d.get("gke"):
    for _v in d.values():
        if isinstance(_v, dict) and _v.get("gke"):
            d = _v
            break
cluster = str(((d.get("gke") or {}).get("cluster")) or "")
ra = d.get("requireApproval")
ra_s = "absent" if ra is None else ("true" if ra else "false")
print(cluster, ra_s)
PYEOF
}

# pipeline_target_names: stdin = delivery-pipelines describe --format=json.
# Prints sorted comma-joined short targetIds from the pipeline Targets
# linkage array (gcloud wraps describe as {"Delivery Pipeline": {...},
# "Targets": [{"Target": "projects/.../targets/cd-staging", ...}]}; the
# plain REST shape {"targets": [...]} is tolerated too).
pipeline_target_names() {
  local _data; _data="$(cat)"
  _DATA="$_data" python3 - <<'PYEOF'
import json, os, sys
try:
    d = json.loads(os.environ.get("_DATA", ""))
except Exception:
    sys.exit(0)
if isinstance(d, list):
    d = d[0] if d and isinstance(d[0], dict) else {}
if not isinstance(d, dict):
    sys.exit(0)
arr = d.get("Targets")
if arr is None:
    arr = d.get("targets")
ids = []
for e in arr or []:
    if not isinstance(e, dict):
        continue
    name = str(e.get("Target") or e.get("target") or e.get("name") or e.get("targetId") or "")
    short = name.rsplit("/", 1)[-1].strip()
    if short:
        ids.append(short)
print(",".join(sorted(set(ids))))
PYEOF
}

# rollout_approve_action STATE -> approve|wait|done|fail. Approving a
# rollout that is not yet PENDING_APPROVAL can terminal-reject it
# (APPROVAL_REJECTED, live 19/12/2026), so approval waits for the state.
rollout_approve_action() {
  case "$(norm_state "${1:-}")" in
    PENDING_APPROVAL) echo approve ;;
    SUCCEEDED) echo done ;;
    FAILED|CANCELLED|CANCELED|HALTED|APPROVAL_REJECTED) echo fail ;;
    *) echo wait ;;
  esac
}

# rest_create_verdict: stdin = Cloud Deploy REST create-rollout response.
# Prints ok (operation accepted), exists (ALREADY_EXISTS/409), or error.
rest_create_verdict() {
  local _data; _data="$(cat)"
  _DATA="$_data" python3 - <<'PYEOF'
import json, os, sys
try:
    d = json.loads(os.environ.get("_DATA", ""))
except Exception:
    print("error"); sys.exit(0)
if not isinstance(d, dict):
    print("error"); sys.exit(0)
err = d.get("error")
if isinstance(err, dict):
    status = str(err.get("status", "")).upper()
    code = err.get("code")
    msg = str(err.get("message", "")).lower()
    if status == "ALREADY_EXISTS" or code == 409 or "already exists" in msg:
        print("exists")
    else:
        print("error")
    sys.exit(0)
name = str(d.get("name", ""))
meta = d.get("metadata") if isinstance(d.get("metadata"), dict) else {}
if "/operations/" in name or str(meta.get("verb", "")).lower() == "create" or "/rollouts/" in name:
    print("ok")
else:
    print("error")
PYEOF
}

# rest_rollout_url RELEASE ROLLOUT_ID -> Cloud Deploy v1 create URL.
rest_rollout_url() {
  printf 'https://clouddeploy.googleapis.com/v1/projects/%s/locations/%s/deliveryPipelines/web-app/releases/%s/rollouts?rolloutId=%s' \
    "$PROJECT_ID" "$REGION" "$1" "$2"
}

# zonal_leftovers ZONE: stdin = clusters list --format=json. Prints sorted
# comma-joined cd-staging/cd-production names still present in ZONE.
zonal_leftovers() {
  local _data; _data="$(cat)"
  _DATA="$_data" python3 - "$1" <<'PYEOF'
import json, os, sys
zone = sys.argv[1]
try:
    items = json.loads(os.environ.get("_DATA", ""))
except Exception:
    sys.exit(0)
if isinstance(items, dict):
    items = items.get("clusters", []) or []
if isinstance(items, list) and len(items) == 1 and isinstance(items[0], dict) and "clusters" in items[0]:
    items = items[0].get("clusters", []) or []
if not isinstance(items, list):
    sys.exit(0)
names = []
for it in items:
    if not isinstance(it, dict):
        continue
    name = str(it.get("name", "")).rsplit("/", 1)[-1]
    loc = str(it.get("location", "") or it.get("zone", ""))
    if name in ("cd-staging", "cd-production") and loc == zone:
        names.append(name)
print(",".join(sorted(set(names))))
PYEOF
}

# deployment_check APP_TAG [WEB_DIGEST] [APP_DIGEST]:
# stdin = kubectl get deployments -o json.
# Exit 0 fully rolled out + images match; 1 not ready yet; 2 fully rolled
# out but image mismatch. A deployment counts ready only when
# updatedReplicas == availableReplicas == spec.replicas, unavailable == 0
# and observedGeneration >= generation: spec image + avail>=1 false-passes
# mid-rollout while old pods still serve. Image match accepts the exact tag
# OR the registry digest for that tag (skaffold renders may pin digests).
deployment_check() {
  local _data; _data="$(cat)"
  _DATA="$_data" python3 - "$1" "${2:-}" "${3:-}" <<'PYEOF'
import json, os, sys
app_tag, web_digest, app_digest = sys.argv[1], sys.argv[2], sys.argv[3]
def tag_of(ref):
    if "@" in ref:
        return ""
    last = ref.rsplit("/", 1)[-1]
    return last.rsplit(":", 1)[-1] if ":" in last else ""
def digest_of(ref):
    return ref.rsplit("@", 1)[-1] if "@" in ref else ""
def image_ok(ref, want_tag, want_digest):
    if tag_of(ref) == want_tag:
        return True
    d = digest_of(ref)
    return bool(d and want_digest and d == want_digest)
try:
    d = json.loads(os.environ.get("_DATA", ""))
except Exception as e:
    print(f"parse-error {e}"); sys.exit(1)
# kubectl -o json is {"items":[...]}, but a list-wrapped payload
# ([{...}] or a bare item list) must not crash .get() into an empty verdict.
if isinstance(d, list):
    if d and isinstance(d[0], dict) and "items" in d[0]:
        d = d[0]
    else:
        d = {"items": d}
if not isinstance(d, dict):
    print("parse-error top-level JSON is not an object"); sys.exit(1)
items = {}
for i in d.get("items") or []:
    if isinstance(i, dict):
        items[str((i.get("metadata") or {}).get("name", ""))] = i
rc = 0
for name, want, want_digest in (("leeroy-web", "v1", web_digest), ("leeroy-app", app_tag, app_digest)):
    dep = items.get(name)
    if dep is None:
        print(f"{name} missing"); rc = max(rc, 1); continue
    spec = dep.get("spec") or {}
    status = dep.get("status") or {}
    replicas = spec.get("replicas") or 1
    updated = status.get("updatedReplicas") or 0
    avail = status.get("availableReplicas") or 0
    unavail = status.get("unavailableReplicas") or 0
    gen = (dep.get("metadata") or {}).get("generation") or 0
    ogen = status.get("observedGeneration") or 0
    imgs = []
    for c in (((spec.get("template") or {}).get("spec") or {}).get("containers") or []):
        if isinstance(c, dict):
            imgs.append(str(c.get("image", "")))
    rolled = (replicas > 0 and updated >= replicas and avail >= replicas
              and unavail == 0 and ogen >= gen)
    if not rolled:
        print(f"{name} rolling updated={updated}/{replicas} avail={avail} unavail={unavail} gen={ogen}/{gen} images={imgs}")
        rc = max(rc, 1); continue
    bad = [i for i in imgs if not image_ok(i, want, want_digest)]
    if bad or not imgs:
        print(f"{name} image-mismatch want=:{want} digest={want_digest or 'unresolved'} images={imgs}")
        rc = max(rc, 2); continue
    print(f"{name} ok updated={updated}/{replicas} avail={avail} images={imgs}")
sys.exit(rc)
PYEOF
}

# pod_ready_check APP_TAG [WEB_DIGEST] [APP_DIGEST]:
# stdin = kubectl get pods -o json. Exit 0 when each deployment has at
# least one Ready pod (owner ReplicaSet of that deployment) whose
# container imageID/image matches tag-or-digest; 1 otherwise. This proves
# the new revision is actually serving, not only declared in the spec.
pod_ready_check() {
  local _data; _data="$(cat)"
  _DATA="$_data" python3 - "$1" "${2:-}" "${3:-}" <<'PYEOF'
import json, os, sys
app_tag, web_digest, app_digest = sys.argv[1], sys.argv[2], sys.argv[3]
def tag_of(ref):
    if "@" in ref:
        return ""
    last = ref.rsplit("/", 1)[-1]
    return last.rsplit(":", 1)[-1] if ":" in last else ""
def digest_of(ref):
    return ref.rsplit("@", 1)[-1] if "@" in ref else ""
def image_ok(ref, want_tag, want_digest):
    if tag_of(ref) == want_tag:
        return True
    d = digest_of(ref)
    return bool(d and want_digest and d == want_digest)
try:
    d = json.loads(os.environ.get("_DATA", ""))
except Exception as e:
    print(f"parse-error {e}"); sys.exit(1)
if isinstance(d, list):
    if d and isinstance(d[0], dict) and "items" in d[0]:
        d = d[0]
    else:
        d = {"items": d}
if not isinstance(d, dict):
    print("parse-error top-level JSON is not an object"); sys.exit(1)
wants = {"leeroy-web": ("v1", web_digest), "leeroy-app": (app_tag, app_digest)}
found = {k: 0 for k in wants}
detail = []
for pod in d.get("items") or []:
    if not isinstance(pod, dict):
        continue
    meta = pod.get("metadata") or {}
    owners = meta.get("ownerReferences") or []
    rs = ""
    for o in owners:
        if isinstance(o, dict) and o.get("kind") == "ReplicaSet":
            rs = str(o.get("name", ""))
    dep = ""
    for name in wants:
        if rs.startswith(name + "-") or str(meta.get("name", "")).startswith(name + "-"):
            dep = name
    if not dep:
        continue
    want, want_digest = wants[dep]
    ready = False
    imgs = []
    for cs in ((pod.get("status") or {}).get("containerStatuses") or []):
        if not isinstance(cs, dict):
            continue
        imgs.append(str(cs.get("imageID", "") or cs.get("image", "")))
        if cs.get("ready"):
            ready = True
    phase = str((pod.get("status") or {}).get("phase", ""))
    ok = ready and phase == "Running" and imgs and all(image_ok(i, want, want_digest) for i in imgs)
    detail.append(f"{meta.get('name','?')} dep={dep} phase={phase} ready={ready} images={imgs}")
    if ok:
        found[dep] += 1
for line in detail:
    print(line)
missing = [k for k, v in found.items() if v < 1]
if missing:
    print(f"no-ready-pod-with-expected-image: {','.join(missing)}")
    sys.exit(1)
print("ready pods with expected images present for leeroy-web and leeroy-app")
PYEOF
}

# pod_waiting_reasons: stdin = kubectl get pods -o json.
# Prints one waiting reason per line (e.g. ImagePullBackOff).
pod_waiting_reasons() {
  local _data; _data="$(cat)"
  _DATA="$_data" python3 - <<'PYEOF'
import json, os, sys
try:
    d = json.loads(os.environ.get("_DATA", ""))
except Exception:
    sys.exit(0)
if isinstance(d, list):
    if d and isinstance(d[0], dict) and "items" in d[0]:
        d = d[0]
    else:
        d = {"items": d}
if not isinstance(d, dict):
    sys.exit(0)
for pod in d.get("items") or []:
    if not isinstance(pod, dict):
        continue
    for cs in ((pod.get("status") or {}).get("containerStatuses") or []):
        if not isinstance(cs, dict):
            continue
        w = ((cs.get("state") or {}).get("waiting") or {})
        if w.get("reason"):
            print(str(w["reason"]))
PYEOF
}

# release_images_ok APP_TAG [WEB_DIGEST] [APP_DIGEST]: stdin = releases describe --format=json.
# Exit 0 expected images present; 1 present-but-wrong; 2 no parseable
# buildArtifacts (parser failure: caller warns and relies on later gates).
release_images_ok() {
  local _data; _data="$(cat)"
  _DATA="$_data" python3 - "$1" "${2:-}" "${3:-}" <<'PYEOF'
import json, os, sys
app_tag, web_digest, app_digest = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    d = json.loads(os.environ.get("_DATA", ""))
except Exception:
    sys.exit(2)
if isinstance(d, list):
    d = d[0] if d and isinstance(d[0], dict) else {}
if not isinstance(d, dict):
    sys.exit(2)
arts = d.get("buildArtifacts") or []
if not arts:
    sys.exit(2)
def split_ref(ref):
    # -> (basename, bare_tag, digest) for bare-tag / full-URI / digest refs.
    ref = (ref or "").strip()
    digest = ""
    if "@" in ref:
        ref, digest = ref.rsplit("@", 1)
        digest = digest.strip()
    last = ref.rsplit("/", 1)[-1]
    base, tag = last, ""
    if ":" in last:
        base, tag = last.rsplit(":", 1)
    return base, tag, digest
found = {}
for a in arts:
    if not isinstance(a, dict):
        continue
    img = str(a.get("image", ""))
    tagf = str(a.get("tag", ""))
    # Cloud Deploy defines tag as the full image path (fix6 C2): it may be
    # a bare tag, a full URI with :tag, or a digest form with @sha256:.
    ibase, itag, idigest = split_ref(img)
    if tagf and not any(c in tagf for c in "/:@"):
        # Bare-tag form: the tag field is just the tag; the image name
        # carries the basename.
        base, tag, digest = ibase, tagf.strip(), ""
    else:
        base, tag, digest = split_ref(tagf)
        if not tag and not digest:
            tag, digest = itag, idigest
        if not base:
            base = ibase
    if base:
        found[base] = (tag, digest)
print("release buildArtifacts:", found)
def image_ok(name, want_tag, want_digest):
    got = found.get(name)
    if got is None:
        return False
    tag, digest = got
    if tag:
        return tag == want_tag
    if digest:
        # Digest form: exact when the registry digest for the wanted tag
        # is known; otherwise basename+digest presence, with the later
        # deployment digest gates arbitrating the exact digest.
        return (digest == want_digest) if want_digest else True
    return False
ok = image_ok("leeroy-web", "v1", web_digest) and image_ok("leeroy-app", app_tag, app_digest)
sys.exit(0 if ok else 1)
PYEOF
}
REL_DIGEST_WEB=""; REL_DIGEST_APP=""
# release_artifact_digests RELEASE: plain call only; sets REL_DIGEST_* from
# the release buildArtifacts (render-time truth, preferred over the current
# registry tag digest so a moved tag cannot poison the deployment gate).
release_artifact_digests() {
  REL_DIGEST_WEB=""; REL_DIGEST_APP=""
  deploy_capture releases describe "$1" --delivery-pipeline=web-app --format=json
  [ $CAP_RC -eq 0 ] || return 0
  local _d
  _d="$(printf '%s' "$CAP_OUT" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("- -"); sys.exit(0)
if isinstance(d, list):
    d = d[0] if d and isinstance(d[0], dict) else {}
out = {"leeroy-web": "-", "leeroy-app": "-"}
for a in (d.get("buildArtifacts") or []) if isinstance(d, dict) else []:
    if not isinstance(a, dict):
        continue
    for ref in (str(a.get("tag", "")), str(a.get("image", ""))):
        if "@" in ref:
            base = ref.rsplit("@", 1)[0].rsplit("/", 1)[-1].split(":")[0]
            dig = ref.rsplit("@", 1)[-1].strip()
            if base in out and dig.startswith("sha256:"):
                out[base] = dig
            break
print(out["leeroy-web"], out["leeroy-app"])
' 2>/dev/null || echo "- -")"
  REL_DIGEST_WEB="${_d%% *}"; REL_DIGEST_APP="${_d##* }"
  [ "$REL_DIGEST_WEB" = "-" ] && REL_DIGEST_WEB=""
  [ "$REL_DIGEST_APP" = "-" ] && REL_DIGEST_APP=""
  [ "$REL_DIGEST_APP" = "$_d" ] && REL_DIGEST_APP=""
  return 0
}
# repo_attrs: stdin = artifacts repositories describe --format=json.
# Prints "format location" (either may be empty on parse failure; the
# caller prints the raw payload before dying). List-wrapped describe
# output ([{...}]) is normalised like every other parser (fix5).
repo_attrs() {
  local _data; _data="$(cat)"
  _DATA="$_data" python3 - <<'PYEOF'
import json, os, sys
try:
    d = json.loads(os.environ.get("_DATA", ""))
except Exception:
    print(" "); sys.exit(0)
if isinstance(d, list):
    d = d[0] if d and isinstance(d[0], dict) else {}
if not isinstance(d, dict):
    print(" "); sys.exit(0)
fmt = str(d.get("format", "") or "")
name = str(d.get("name", "") or "")
loc = name.split("/locations/")[-1].split("/")[0] if "/locations/" in name else ""
print(fmt, loc)
PYEOF
}

# rollback_already_done T001 S001 T002: true when the newest SUCCEEDED staging
# rollout of web-app-001 is newer than the newest staging rollout of 002.
epoch_of() { # RFC3339 -> epoch seconds (echoes only); empty when unparseable
  python3 - "${1:-}" <<'PYEOF'
import re, sys
from datetime import datetime, timezone
s = (sys.argv[1] or "").strip()
if not s:
    sys.exit(0)
s2 = re.sub(r"(\.\d{6})\d+", r"\1", s.replace("Z", "+00:00").replace("z", "+00:00"))
try:
    dt = datetime.fromisoformat(s2)
except Exception:
    sys.exit(0)
if dt.tzinfo is None:
    dt = dt.replace(tzinfo=timezone.utc)
print(dt.timestamp())
PYEOF
}
time_newer() { # A B -> 0 when epoch(A) > epoch(B); unparseable counts oldest
  local ea eb
  ea="$(epoch_of "${1:-}")"; eb="$(epoch_of "${2:-}")"
  [ -n "$ea" ] || return 1
  [ -n "$eb" ] || return 0
  python3 -c 'import sys; sys.exit(0 if float(sys.argv[1]) > float(sys.argv[2]) else 1)' "$ea" "$eb"
}
rollback_already_done() {
  [ "$(norm_state "${2:-}")" = "SUCCEEDED" ] && [ -n "${1:-}" ] && [ -n "${3:-}" ] && time_newer "$1" "$3"
}
# task_state S001 T001 S002 T002 -> rolled_back | task6_done | normal.
# Computed BEFORE the Task 4/5 verifies (fix6 C3): task6_done means
# staging correctly serves :v2 and the run must route to the Task 7
# pause instead of verifying staging against :v1.
task_state() {
  if rollback_already_done "$2" "$1" "$4"; then echo rolled_back; return 0; fi
  if [ "$(norm_state "${3:-}")" = "SUCCEEDED" ] && { [ -z "${2:-}" ] || time_newer "$4" "$2"; }; then echo task6_done; return 0; fi
  echo normal
}
# skaffold_artifact_images: stdin = skaffold.yaml; prints artifact image names.
skaffold_artifact_images() {
  local _data; _data="$(cat)"
  _DATA="$_data" python3 - <<'PYEOF'
import os, re, sys
for line in os.environ.get("_DATA", "").splitlines():
    m = re.match(r"\s*-\s*image:\s*(\S+)\s*$", line) or re.match(r"\s*image:\s*(\S+)\s*$", line)
    if m:
        print(m.group(1).strip("'\""))
PYEOF
}

# ---------- YAML / source canonicalisation (parse-tested on every path) ----------
yaml_parse_test() { # file -> 0 ok; prints route used
  local f="$1"
  if python3 -c 'import yaml' >/dev/null 2>&1; then
    python3 - "$f" <<'PYEOF'
import sys, yaml
class UniqueLoader(yaml.SafeLoader):
    pass
def construct_mapping(loader, node, deep=False):
    seen = []
    for key_node, _value_node in node.value:
        key = loader.construct_object(key_node, deep=deep)
        if key in seen:
            raise ValueError(f"duplicate YAML key: {key!r}")
        seen.append(key)
    return yaml.SafeLoader.construct_mapping(loader, node, deep=deep)
UniqueLoader.add_constructor(yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, construct_mapping)
yaml.load(open(sys.argv[1]), Loader=UniqueLoader)
print("yaml-parse ok (PyYAML, duplicate keys rejected)")
PYEOF
  else
    grep -q '^apiVersion:' "$f" && grep -q '^kind:' "$f" || { echo "yaml-parse FAILED (structural: apiVersion/kind missing)"; return 1; }
    if grep -Pq '\t' "$f"; then echo "yaml-parse FAILED (structural: tab indentation)"; return 1; fi
    local _dup
    _dup="$(grep -c '^requireApproval:' "$f" 2>/dev/null || true)"; _dup="$(printf '%s' "$_dup" | tr -d '[:space:]')"
    if [ "${_dup:-0}" -gt 1 ] 2>/dev/null; then echo "yaml-parse FAILED (structural: duplicate requireApproval key)"; return 1; fi
    echo "yaml-parse ok (structural fallback; PyYAML unavailable)"
  fi
}
envsubst_checked() { # template out
  local tmpl="$1" out="$2"
  command -v envsubst >/dev/null 2>&1 || die "envsubst not found; install gettext or run in Cloud Shell."
  [ -f "$tmpl" ] || die "Template missing: $tmpl (source layout changed)"
  # envsubst silently empties unset vars (fix6 R4): pre-check every
  # $VAR/${VAR} the template names against the exported environment.
  local vars v missing=""
  vars="$(grep -oE '\$\{?[A-Za-z_][A-Za-z0-9_]*\}?' "$tmpl" | tr -d '${}' | sort -u || true)"
  for v in $vars; do
    [ -n "$(printenv "$v" 2>/dev/null)" ] || missing="$missing $v"
  done
  [ -z "$missing" ] || die "Template $tmpl references unset/empty variable(s):$missing (envsubst would silently empty them)"
  envsubst < "$tmpl" > "$out" || die "envsubst failed: $tmpl"
  if grep -qE '\$\{?[A-Za-z_]' "$out"; then
    grep -nE '\$\{?[A-Za-z_]' "$out" >&2 || true
    die "Unsubstituted variable left in $out (envsubst emptied or missed a value)"
  fi
  if grep -q 'docker.pkg.dev//' "$out"; then
    die "Empty substitution in $out (docker.pkg.dev//): PROJECT_ID/REGION not exported?"
  fi
}
# canonicalise_pipeline FILE: rename staging/prod targetIds wholesale and drop
# the whole test stage block (deleting only its targetId line orphans the
# block). Idempotent: a second run changes nothing.
canonicalise_pipeline() {
  python3 - "$1" <<'PYEOF'
import os, re, sys
p = sys.argv[1]
rename = {"staging": "cd-staging", "prod": "cd-production"}
def structural():
    import yaml
    doc = yaml.safe_load(open(p))
    if not isinstance(doc, dict):
        raise ValueError("pipeline YAML is not a mapping")
    sp = doc.get("serialPipeline")
    if not isinstance(sp, dict):
        raise ValueError("serialPipeline missing")
    kept = []
    for s in sp.get("stages") or []:
        if isinstance(s, dict):
            tid = str(s.get("targetId", ""))
            if tid == "test":
                continue
            if tid in rename:
                s["targetId"] = rename[tid]
        kept.append(s)
    sp["stages"] = kept
    with open(p, "w") as f:
        yaml.safe_dump(doc, f, sort_keys=False)
    print("pipeline canonicalised (structural YAML)")
def fallback():
    lines = open(p).read().splitlines()
    tid_re = re.compile(r"^(\s*(?:-\s*)?targetId:\s*)['\"]?([^'\"\s#]+)['\"]?(\s*(?:#.*)?)$")
    stages_idx = None
    for i, ln in enumerate(lines):
        if re.match(r"^\s*stages:\s*$", ln):
            stages_idx = i
            break
    if stages_idx is None:
        sys.exit("stages list not found")
    stages_indent = len(lines[stages_idx]) - len(lines[stages_idx].lstrip())
    dash_indent = None
    for ln in lines[stages_idx + 1:]:
        m = re.match(r"^(\s*)-\s", ln) or re.match(r"^(\s*)-$", ln)
        if m:
            dash_indent = len(m.group(1))
            break
        if ln.strip() and (len(ln) - len(ln.lstrip())) <= stages_indent:
            break
    if dash_indent is None:
        sys.exit("stages list has no stage entries")
    def is_dash(ln):
        m = re.match(r"^(\s*)-\s", ln) or re.match(r"^(\s*)-$", ln)
        return bool(m) and len(m.group(1)) == dash_indent
    out = lines[:stages_idx + 1]
    i = stages_idx + 1
    while i < len(lines):
        ln = lines[i]
        if ln.strip() and not is_dash(ln) and (len(ln) - len(ln.lstrip())) <= stages_indent:
            out.extend(lines[i:])
            break
        if is_dash(ln):
            j = i + 1
            while j < len(lines) and not is_dash(lines[j]) and not (lines[j].strip() and (len(lines[j]) - len(lines[j].lstrip())) <= stages_indent):
                j += 1
            block = lines[i:j]
            tid_val = None
            tid_at = None
            for k, bl in enumerate(block):
                m = tid_re.match(bl)
                if m:
                    tid_val, tid_at = m.group(2), k
                    break
            if tid_val == "test":
                i = j
                continue
            if tid_at is not None and tid_val in rename:
                m = tid_re.match(block[tid_at])
                block[tid_at] = f"{m.group(1)}{rename[tid_val]}{m.group(3)}"
            out.extend(block)
            i = j
            continue
        out.append(ln)
        i += 1
    open(p, "w").write("\n".join(out) + "\n")
    print("pipeline canonicalised (regex fallback)")
if os.environ.get("GSP393_FORCE_YAML_FALLBACK"):
    fallback()
else:
    try:
        structural()
    except Exception as e:
        print(f"structural pipeline canonicalisation failed ({e}); using regex fallback")
        fallback()
PYEOF
}
# canonicalise_target FILE NAME CLUSTER_PATH REQUIRE_APPROVAL(true|false):
# replaces the metadata name value wholesale (sed s/staging/cd-staging/ turns
# an existing cd-staging into cd-cd-staging), pins the GKE cluster path to the
# runtime cluster location, and sets requireApproval explicitly.
canonicalise_target() {
  python3 - "$1" "$2" "$3" "$4" <<'PYEOF'
import os, re, sys
p, name, cluster, approval = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
def structural():
    import yaml
    doc = yaml.safe_load(open(p))
    if not isinstance(doc, dict):
        raise ValueError("target YAML is not a mapping")
    meta = doc.get("metadata")
    if not isinstance(meta, dict) or "name" not in meta:
        raise ValueError("metadata name not found")
    gke = doc.get("gke")
    if not isinstance(gke, dict) or "cluster" not in gke:
        raise ValueError("gke cluster not found")
    meta["name"] = name
    gke["cluster"] = cluster
    doc["requireApproval"] = (approval == "true")
    # Checker compares the target description: lab-expected form is
    # "<target> cluster" (template "staging cluster"/"prod cluster" with
    # the target rename applied to the description line too).
    doc["description"] = f"{name} cluster"
    with open(p, "w") as f:
        yaml.safe_dump(doc, f, sort_keys=False)
    print(f"target canonicalised (structural YAML): name={name} cluster={cluster} requireApproval={approval}")
def fallback():
    lines = open(p).read().splitlines()
    done_name = done_cluster = done_approval = False
    out = []
    for ln in lines:
        m = re.match(r"^(\s*)name:\s*['\"]?[^'\"\s#]+['\"]?(\s*(?:#.*)?)$", ln)
        if m and not done_name:
            out.append(f"{m.group(1)}name: {name}{m.group(2)}"); done_name = True; continue
        m = re.match(r"^(\s*)cluster:\s*['\"]?[^'\"\s#]+['\"]?(\s*(?:#.*)?)$", ln)
        if m and not done_cluster:
            out.append(f"{m.group(1)}cluster: {cluster}{m.group(2)}"); done_cluster = True; continue
        m = re.match(r"^(\s*)requireApproval:\s*['\"]?[^'\"\s#]+['\"]?(\s*(?:#.*)?)$", ln)
        if m:
            if done_approval:
                continue  # drop duplicate requireApproval keys, never append a second one
            out.append(f"{m.group(1)}requireApproval: {approval}{m.group(2)}"); done_approval = True; continue
        out.append(ln)
    if not done_name:
        sys.exit("metadata name line not found")
    if not done_cluster:
        sys.exit("gke cluster line not found")
    if not done_approval:
        out.append(f"requireApproval: {approval}")
    open(p, "w").write("\n".join(out) + "\n")
    print(f"target canonicalised (regex fallback): name={name} cluster={cluster} requireApproval={approval}")
if os.environ.get("GSP393_FORCE_YAML_FALLBACK"):
    fallback()
else:
    try:
        structural()
    except Exception as e:
        print(f"structural target canonicalisation failed ({e}); using regex fallback")
        fallback()
PYEOF
}
# canonicalise_appgo FILE: recognise original / correct / broken v2 forms and
# rewrite the Fprintf line to the canonical v2 line on EVERY path, then
# parse-check (gofmt when available). Presence of the v2 string alone never
# proves the file is valid.
canonicalise_appgo() {
  python3 - "$1" <<'PYEOF'
import sys
p = sys.argv[1]
lines = open(p).read().splitlines()
canon = 'fmt.Fprintf(w, "leeroooooy app v2!!\\n")'
# Comment lines are never rewritten or counted (fix6 R3): a commented
# example line must not become a second live canonical line.
hits = [i for i, l in enumerate(lines) if "Fprintf" in l and "leeroooooy app" in l and not l.lstrip().startswith("//")]
if not hits:
    sys.exit("Fprintf leeroooooy line not found")
for i in hits:
    indent = lines[i][: len(lines[i]) - len(lines[i].lstrip())]
    lines[i] = indent + canon
open(p, "w").write("\n".join(lines) + "\n")
print(f"app.go canonicalised ({len(hits)} Fprintf line(s))")
PYEOF
  local rc=$?
  [ $rc -eq 0 ] || return $rc
  local n
  n="$(python3 - "$1" <<'PYEOF'
import sys
canon = 'fmt.Fprintf(w, "leeroooooy app v2!!\\n")'
n = sum(1 for l in open(sys.argv[1]) if canon in l and not l.lstrip().startswith("//"))
print(n)
PYEOF
)"
  n="$(printf '%s' "$n" | tr -d '[:space:]')"; [ -n "$n" ] || n=0
  [ "$n" = "1" ] || { echo "app.go canonical line count=$n (want 1)"; return 1; }
  if command -v gofmt >/dev/null 2>&1; then
    gofmt -e "$1" >/dev/null || { echo "gofmt parse FAILED for $1"; return 1; }
    echo "app.go gofmt parse ok"
  else
    echo "app.go parse: gofmt unavailable; canonical-line check only (Cloud Build compiles it)"
  fi
}
# ---------- environment detection ----------
detect_project() {
  PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null || true)}"
  [ -z "${PROJECT_ID:-}" ] && PROJECT_ID="${DEVSHELL_PROJECT_ID:-${GOOGLE_CLOUD_PROJECT:-}}"
  PROJECT_ID="$(normalize_value "${PROJECT_ID:-}")"
  if [ -z "${PROJECT_ID:-}" ]; then
    prompt_required PROJECT_ID "Project ID not auto-detected. Copy the Project ID from your lab panel: "
  fi
  [[ "$PROJECT_ID" =~ ^[a-z][a-z0-9-]*[a-z0-9]$ ]] || die "Invalid Project ID: '$PROJECT_ID'"
  export PROJECT_ID
  # Project guard: gcloud calls without --project follow the config project.
  # A preset PROJECT_ID that differs from config would split resources
  # across two projects (repo path from env, creates in config project).
  run_capture gcloud config set project "$PROJECT_ID"
  run_capture gcloud config get-value project
  local cfg_project
  cfg_project="$(normalize_value "$CAP_OUT")"
  [ "$cfg_project" = "$PROJECT_ID" ] || die "gcloud config project is '${cfg_project:-empty}', expected $PROJECT_ID. Refusing to split resources across projects."
  log "gcloud config project verified: $cfg_project"
  run_capture gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)'
  PROJECT_NUMBER="$(printf '%s' "$CAP_OUT" | tr -d '[:space:]')"
  if [ -z "$PROJECT_NUMBER" ]; then
    warn "projects describe returned no projectNumber (rc=$CAP_RC). stderr:"; echo "$CAP_ERR" >&2
    die "Cannot determine project number; service-account names would be wrong. Fix project access and rerun."
  fi
  export PROJECT_NUMBER
  log "PROJECT_ID=$PROJECT_ID PROJECT_NUMBER=$PROJECT_NUMBER"
}

detect_region_zone() {
  REGION="${REGION:-$(gcloud config get-value compute/region 2>/dev/null || true)}"
  ZONE="${ZONE:-$(gcloud config get-value compute/zone 2>/dev/null || true)}"
  if [ -z "${REGION:-}" ]; then
    REGION="$(gcloud compute project-info describe --format='value(commonInstanceMetadata.items[google-compute-default-region])' 2>/dev/null || true)"
  fi
  if [ -z "${ZONE:-}" ]; then
    ZONE="$(gcloud compute project-info describe --format='value(commonInstanceMetadata.items[google-compute-default-zone])' 2>/dev/null || true)"
  fi
  REGION="$(normalize_value "${REGION:-}")"; ZONE="$(normalize_value "${ZONE:-}")"
  [ -z "${REGION:-}" ] && [ -n "${ZONE:-}" ] && REGION="${ZONE%-*}"
  if [ -z "${REGION:-}" ]; then
    prompt_required REGION "Region not auto-detected. Copy the region from your lab panel/task text: "
  fi
  if [ -z "${ZONE:-}" ]; then
    prompt_required ZONE "Zone not auto-detected. Copy the zone from your lab panel/task text: "
  fi
  [[ "$REGION" =~ ^[a-z]+-[a-z]+[0-9]+$ ]] || die "Invalid region: '$REGION'"
  [[ "$ZONE" =~ ^[a-z]+-[a-z]+[0-9]+-[a-z]$ ]] || die "Invalid zone: '$ZONE'"
  export REGION ZONE
  gcloud config set compute/region "$REGION" >/dev/null 2>&1 || warn "Could not set compute/region"
  gcloud config set compute/zone "$ZONE" >/dev/null 2>&1 || warn "Could not set compute/zone"
  log "REGION=$REGION ZONE=$ZONE"
}

# ---------- APIs + IAM ----------
api_enabled() { # exact config.name match (value(name) is a full resource path)
  run_capture gcloud services list --enabled --format='value(config.name)'
  [ $CAP_RC -eq 0 ] || return 2
  grep -qx "$1" <<<"$CAP_OUT"
}
ensure_api() {
  # fix7 (live lesson GSP330 2026-12-19): a lab-pre-enabled API passes
  # `services list --enabled` yet the Task 1 checker still reports
  # "Please enable required ... APIs" until an explicit
  # `gcloud services enable` runs. Always issue the explicit enable
  # (idempotent); warn-continue when the student lacks permission.
  local api="$1" rc=0
  api_enabled "$api" || rc=$?
  if [ $rc -eq 0 ]; then log "API listed enabled: $api (explicit enable still issued for the Task 1 checker)"; fi
  if [ $rc -eq 2 ]; then warn "services list failed for $api check. stderr:"; echo "$CAP_ERR" >&2; fi
  log "Enabling API (explicit): $api"
  run_capture gcloud services enable "$api"
  if [ $CAP_RC -ne 0 ]; then
    warn "services enable $api failed (rc=$CAP_RC). stderr:"; echo "$CAP_ERR" >&2
    warn "Continuing: student accounts often cannot enable APIs; later calls surface any real error."
    return 0
  fi
  local start=$SECONDS
  while [ $((SECONDS - start)) -lt 120 ]; do
    if api_enabled "$api"; then log "API enabled (read-back ok after $((SECONDS-start))s): $api"; return 0; fi
    sleep 10
  done
  warn "API $api not visible as enabled after 120s; continuing, later calls will surface any real error."
}

# Service identity must exist before its serviceAgent grant can land. GA may
# lack the subcommand in lab builds: try beta, then alpha, then GA.
ensure_service_identity() { # service e.g. clouddeploy.googleapis.com
  local svc="$1" track
  for track in beta alpha ""; do
    if [ -n "$track" ]; then
      run_capture gcloud "$track" services identity create --service="$svc" --project="$PROJECT_ID"
    else
      run_capture gcloud services identity create --service="$svc" --project="$PROJECT_ID"
    fi
    if [ $CAP_RC -eq 0 ] || already_exists "$CAP_ERR$CAP_OUT"; then
      log "Service identity for $svc ensured (track: ${track:-GA})"
      return 0
    fi
    if arg_error "$CAP_ERR"; then continue; fi
    warn "services identity create $svc (track ${track:-GA}) failed. stderr:"; echo "$CAP_ERR" >&2
    return 1
  done
  warn "No gcloud track exposes 'services identity create'; relying on API-enable auto-creation for $svc."
  return 1
}

# IAM grant: detect --condition support from the subcommand help (whole
# token) instead of assuming; fall back once if rejected. Real stderr printed.
grant_role() { # member role
  local member="$1" role="$2" help_text
  help_text="$(cmd_help gcloud projects add-iam-policy-binding)"
  if help_has_flag "$help_text" "--condition"; then
    run_capture gcloud projects add-iam-policy-binding "$PROJECT_ID" --member="$member" --role="$role" --condition=None
    if [ $CAP_RC -eq 0 ]; then log "IAM grant ok (--condition=None): $role -> $member"; return 0; fi
    if arg_error "$CAP_ERR"; then
      log "Installed gcloud rejected --condition despite help text; retrying without it..."
    else
      warn "IAM grant failed: $role -> $member. stderr:"; echo "$CAP_ERR" >&2; return 1
    fi
  fi
  run_capture gcloud projects add-iam-policy-binding "$PROJECT_ID" --member="$member" --role="$role"
  if [ $CAP_RC -eq 0 ]; then log "IAM grant ok (no --condition route): $role -> $member"; return 0; fi
  warn "IAM grant failed: $role -> $member. stderr:"; echo "$CAP_ERR" >&2
  return 1
}

# Propagation read-back: the binding must be visible in the project policy.
poll_iam_role() { # member role timeout_s
  local member="$1" role="$2" timeout="${3:-120}" start=$SECONDS shown=0
  while [ $((SECONDS - start)) -lt "$timeout" ]; do
    run_capture gcloud projects get-iam-policy "$PROJECT_ID" --format=json
    if [ $CAP_RC -ne 0 ]; then
      if [ $shown -eq 0 ]; then warn "get-iam-policy failed. stderr:"; echo "$CAP_ERR" >&2; shown=1; fi
    elif printf '%s' "$CAP_OUT" | iam_has_role "$member" "$role"; then
      log "IAM read-back ok after $((SECONDS-start))s: $role -> $member"
      return 0
    fi
    log "IAM read-back pending: $role -> $member elapsed=$((SECONDS-start))s/${timeout}s"
    sleep 10
  done
  warn "IAM read-back: $role -> $member not visible after ${timeout}s"
  return 1
}

ensure_role() { # member role fatal(0/1)
  local member="$1" role="$2" fatal="${3:-0}" round=0
  run_capture gcloud projects get-iam-policy "$PROJECT_ID" --format=json
  if [ $CAP_RC -eq 0 ] && printf '%s' "$CAP_OUT" | iam_has_role "$member" "$role"; then
    log "IAM ok (already bound): $role -> $member"
    return 0
  fi
  if [ $CAP_RC -ne 0 ]; then warn "get-iam-policy failed while checking $role. stderr:"; echo "$CAP_ERR" >&2; fi
  # Two rounds of grant + 120s visibility poll (fix6 L4): IAM propagation
  # occasionally exceeds one 120s window, and a single-shot poll turned
  # that into a false die for the fatal roles. Corrective re-grant
  # between rounds; total propagation budget ~240s.
  while [ $round -lt 2 ]; do
    round=$((round+1))
    grant_role "$member" "$role" || true
    if poll_iam_role "$member" "$role" 120; then return 0; fi
    [ $round -lt 2 ] && log "IAM binding $role -> $member not visible after round $round; re-granting once (propagation corrective)"
  done
  if [ "$fatal" = "1" ]; then
    die "Required IAM binding missing and could not be added: $role -> $member. Cloud Deploy execution would fail later; fix IAM and rerun."
  fi
  warn "Continuing without confirmed $role -> $member (build/deploy steps will surface any real denial)."
}
# ---------- Cloud Deploy CLI selection + flag routes ----------
DEPLOY=(); DEPLOY_REGION_ARGS=(); ROLLBACK_RELEASE_ARGS=(); PROMOTE_TO_TARGET=0; ROLLOUTS_CREATE=0
declare -A DEPLOY_REGION_OK=()
select_deploy_cmd() {
  local h
  h="$(cmd_help gcloud deploy)"
  if help_has_word "$h" "delivery-pipelines"; then
    DEPLOY=(gcloud deploy); log "Cloud Deploy route: CLI 'gcloud deploy'"
  else
    h="$(cmd_help gcloud beta deploy)"
    if help_has_word "$h" "delivery-pipelines"; then
      DEPLOY=(gcloud beta deploy); log "Cloud Deploy route: CLI 'gcloud beta deploy' (GA group missing)"
    else
      warn "REST fallback route (not implemented by this script): https://clouddeploy.googleapis.com/v1/projects/$PROJECT_ID/locations/$REGION/deliveryPipelines"
      die "No gcloud deploy CLI found in this Cloud Shell. Update gcloud (gcloud components update) and rerun."
    fi
  fi
  gcloud config set deploy/region "$REGION" </dev/null >/dev/null 2>&1 || warn "Could not set deploy/region (explicit --region flags still used where supported)"
  # --region is gated PER SUBCOMMAND (fix6 L2): fix5 sampled three
  # subcommands and applied the result to all twelve. Every subcommand
  # this script calls gets its own help check; deploy_capture also flips
  # to the config route on an argument error, so one subcommand that
  # rejects --region can no longer stick the run.
  DEPLOY_REGION_ARGS=(--region="$REGION")
  local sub hsub region_summary=""
  for sub in "apply" "delivery-pipelines describe" "targets describe" "targets rollback" \
             "releases create" "releases describe" "releases delete" "releases promote" \
             "rollouts list" "rollouts describe" "rollouts create" "rollouts approve"; do
    hsub="$(cmd_help "${DEPLOY[@]}" $sub)"
    if help_has_flag "$hsub" "--region"; then
      DEPLOY_REGION_OK["$sub"]=1; region_summary="$region_summary $sub=region"
    else
      DEPLOY_REGION_OK["$sub"]=0; region_summary="$region_summary $sub=config"
    fi
  done
  log "Deploy flag route: --region gated per subcommand:$region_summary (deploy_capture flips to config route on arg error)"
  h="$(cmd_help "${DEPLOY[@]}" targets rollback)"
  if help_has_flag "$h" "--release"; then
    ROLLBACK_RELEASE_ARGS=(--release=web-app-001); log "Rollback route: explicit --release=web-app-001"
  else
    ROLLBACK_RELEASE_ARGS=(); log "Rollback route: no --release flag; rollback targets the previous release (web-app-001)"
  fi
  h="$(cmd_help "${DEPLOY[@]}" releases promote)"
  if help_has_flag "$h" "--to-target"; then PROMOTE_TO_TARGET=1; fi
  log "Promote route: --to-target $([ $PROMOTE_TO_TARGET -eq 1 ] && echo supported || echo unsupported)"
  h="$(cmd_help "${DEPLOY[@]}" rollouts create)"
  if help_has_flag "$h" "--to-target"; then ROLLOUTS_CREATE=1; fi
  log "Re-rollout route: rollouts create $([ $ROLLOUTS_CREATE -eq 1 ] && echo supported || echo unsupported)"
}
# deploy_capture DEPLOY-ARGS...: plain call only; sets CAP_*. Runs the
# deploy subcommand with --region when that subcommand's help verified
# it; on an argument error with --region in play, flips that subcommand
# to the deploy/region config route and retries once (fix6 L2).
deploy_capture() {
  local key="$1" use_region=0
  if [ $# -ge 2 ]; then
    case "$2" in -*) ;; *) key="$1 $2" ;; esac
  fi
  if [ "${DEPLOY_REGION_OK[$key]:-}" = "1" ]; then
    use_region=1
  elif [ "${DEPLOY_REGION_OK[$key]:-}" = "0" ]; then
    use_region=0
  elif [ ${#DEPLOY_REGION_ARGS[@]} -gt 0 ]; then
    use_region=1
  fi
  if [ $use_region -eq 1 ]; then
    run_capture "${DEPLOY[@]}" "$@" "${DEPLOY_REGION_ARGS[@]}"
    if [ $CAP_RC -ne 0 ] && arg_error "$CAP_ERR"; then
      warn "Deploy subcommand '$key' rejected an argument with --region in play; flipping to deploy/region config route and retrying once. stderr:"; echo "$CAP_ERR" >&2
      DEPLOY_REGION_OK["$key"]=0
      run_capture "${DEPLOY[@]}" "$@"
    fi
  else
    run_capture "${DEPLOY[@]}" "$@"
  fi
}
# ---------- polls (elapsed prints, stderr once, fail-fast on arg errors) ----------
poll_cluster() { # name timeout_s
  local name="$1" timeout="${2:-900}" start=$SECONDS shown=0 line loc status strikes=0
  while [ $((SECONDS - start)) -lt "$timeout" ]; do
    run_capture gcloud container clusters list --format=json
    if [ $CAP_RC -ne 0 ]; then
      if arg_error "$CAP_ERR"; then warn "clusters list argument error. stderr:"; echo "$CAP_ERR" >&2; return 1; fi
      if [ $shown -eq 0 ]; then warn "clusters list failed. stderr:"; echo "$CAP_ERR" >&2; shown=1; fi
    else
      line="$(printf '%s' "$CAP_OUT" | cluster_from_list "$name")"
      if [ -z "$line" ]; then
        # Async create can lag in list output; absent is only a verdict
        # after a grace window, not on the first poll iteration.
        if [ $((SECONDS-start)) -lt 60 ]; then
          log "Cluster $name not in list yet (create propagation grace) elapsed=$((SECONDS-start))s"
        else
          warn "Cluster $name absent from clusters list after 60s grace (create step must have failed). List:"
          printf '%s\n' "$CAP_OUT" | head -n 40 >&2
          return 1
        fi
      else
        loc="${line%% *}"; status="${line##* }"
        if [ -n "${REGION:-}" ] && [ "$loc" != "$REGION" ]; then
          # Only the zonal same-name cluster is visible so far; the lab
          # checker expects the REGIONAL cluster (fix9). Keep polling for
          # the regional one instead of certifying the zonal RUNNING.
          log "Cluster $name: only zonal location=$loc visible; waiting for regional $REGION elapsed=$((SECONDS-start))s"
          sleep 15
          continue
        fi
        log "Cluster $name location=$loc status=$(norm_state "$status") elapsed=$((SECONDS-start))s strikes=$strikes"
        case "$(cluster_class "$status")" in
          ok) return 0 ;;
          fail) warn "Cluster $name entered terminal state $status"; return 1 ;;
        esac
        if [ "$(norm_state "$status")" = "DEGRADED" ] || [ -z "$(norm_state "$status")" ]; then
          strikes=$((strikes+1))
          if [ $strikes -ge 3 ]; then
            warn "Cluster $name status '${status:-empty}' for $strikes consecutive polls; diagnosing instead of polling the full timeout:"
            # Describe with the cluster's real location scope: a regional
            # cluster described with --zone fails and hides the diagnosis.
            if [[ "$loc" =~ -[a-z]$ ]]; then
              gcloud container clusters describe "$name" --zone="$loc" 2>&1 | head -n 60 || true
            elif [ -n "$loc" ]; then
              gcloud container clusters describe "$name" --region="$loc" 2>&1 | head -n 60 || true
            else
              gcloud container clusters describe "$name" --zone="$ZONE" 2>&1 | head -n 60 || true
            fi
            return 1
          fi
        else
          strikes=0
        fi
      fi
    fi
    sleep 15
  done
  warn "Cluster $name did not reach RUNNING in ${timeout}s. Diagnostics:"
  gcloud container clusters list --format='table(name,location,status)' 2>&1 | head -n 20 || true
  return 1
}

BUILD_REGION_ARGS=()
poll_build() { # build_id timeout_s
  local id="$1" timeout="${2:-1200}" start=$SECONDS shown=0 status log_shown=0 strikes=0
  while [ $((SECONDS - start)) -lt "$timeout" ]; do
    run_capture gcloud builds describe "$id" "${BUILD_REGION_ARGS[@]}" --format='value(status)'
    if [ $CAP_RC -ne 0 ] && [ ${#BUILD_REGION_ARGS[@]} -gt 0 ] && { arg_error "$CAP_ERR" || not_found "$CAP_ERR $CAP_OUT"; }; then
      log "Build describe with --region failed; switching to global build route..."
      BUILD_REGION_ARGS=()
      run_capture gcloud builds describe "$id" --format='value(status)'
    fi
    if [ $CAP_RC -ne 0 ]; then
      if arg_error "$CAP_ERR"; then warn "builds describe argument error. stderr:"; echo "$CAP_ERR" >&2; return 1; fi
      if [ $shown -eq 0 ]; then warn "builds describe failed. stderr:"; echo "$CAP_ERR" >&2; shown=1; fi
    else
      status="$(printf '%s' "$CAP_OUT" | tr -d '[:space:]')"
      log "Build $id status=$(norm_state "$status") elapsed=$((SECONDS-start))s strikes=$strikes"
      if [ -z "$(norm_state "$status")" ] || [ "$(norm_state "$status")" = "STATUS_UNKNOWN" ]; then
        strikes=$((strikes+1))
        if [ $strikes -ge 3 ]; then
          warn "Build $id status '${status:-empty}' for $strikes consecutive polls (parser/state failure, not progress). Diagnostics:"
          gcloud builds describe "$id" "${BUILD_REGION_ARGS[@]}" --format=json 2>&1 | head -n 40 || true
          return 1
        fi
      else
        strikes=0
      fi
      if [ $log_shown -eq 0 ]; then
        run_capture gcloud builds describe "$id" "${BUILD_REGION_ARGS[@]}" --format='value(logUrl)'
        [ -n "$CAP_OUT" ] && log "Build log: $CAP_OUT"
        log_shown=1
      fi
      case "$(build_class "$status")" in
        ok) return 0 ;;
        fail) break ;;
      esac
    fi
    sleep 15
  done
  warn "Build $id did not succeed in ${timeout}s. Diagnostics:"
  gcloud builds describe "$id" "${BUILD_REGION_ARGS[@]}" --format='value(status,statusDetail,logUrl)' 2>&1 | head -n 10 || true
  gcloud builds log "$id" "${BUILD_REGION_ARGS[@]}" 2>&1 | tail -n 50 || true
  return 1
}

ROLLOUTS_RAW=""; ROLLOUTS_ERR=""; ROLLOUTS_RC=0
fetch_rollouts() { # release  (plain call only; sets ROLLOUTS_*)
  deploy_capture rollouts list --delivery-pipeline=web-app --release="$1" \
    --format='csv[no-heading](name,targetId,state,createTime)'
  ROLLOUTS_RAW="$CAP_OUT"; ROLLOUTS_ERR="$CAP_ERR"; ROLLOUTS_RC=$CAP_RC
}

# poll_rollout RELEASE TARGET TIMEOUT [EXCLUDE_NAME]
# returns 0 SUCCEEDED, 2 PENDING_APPROVAL, 1 failed/timeout.
poll_rollout() {
  local release="$1" target="$2" timeout="${3:-1200}" exclude="${4:-}"
  local start=$SECONDS shown=0 raw_shown=0 line="" name="" state="" ctime="" corrected=0 strikes=0
  while [ $((SECONDS - start)) -lt "$timeout" ]; do
    fetch_rollouts "$release"
    if [ $ROLLOUTS_RC -ne 0 ]; then
      if arg_error "$ROLLOUTS_ERR"; then warn "rollouts list argument error. stderr:"; echo "$ROLLOUTS_ERR" >&2; return 1; fi
      if not_found "$ROLLOUTS_ERR $ROLLOUTS_RAW"; then warn "Release $release not found during rollout poll. stderr:"; echo "$ROLLOUTS_ERR" >&2; return 1; fi
      if [ $shown -eq 0 ]; then warn "rollouts list failed. stderr:"; echo "$ROLLOUTS_ERR" >&2; shown=1; fi
    else
      line="$(printf '%s\n' "$ROLLOUTS_RAW" | pick_rollout "$target" "$exclude")"
      if [ -z "$line" ]; then
        log "Rollout $release->$target: no matching rollout yet elapsed=$((SECONDS-start))s"
        if [ $raw_shown -eq 0 ] && [ $((SECONDS-start)) -ge 120 ]; then
          warn "Raw rollouts list after 120s with no $target match:"; printf '%s\n' "$ROLLOUTS_RAW" >&2; raw_shown=1
        fi
        if [ $corrected -eq 0 ] && [ $((SECONDS-start)) -ge 180 ]; then
          corrected=1
          log "Corrective action after 180s with no rollout: re-checking render, then creating the rollout once"
          local rrc=0
          poll_release_render "$release" 60 || rrc=$?
          if [ $rrc -eq 0 ]; then
            create_new_rollout "$release" "$target" first || warn "Mid-poll rollout creation failed; continuing to poll for an externally created rollout"
          else
            warn "Release $release render not SUCCEEDED (rc=$rrc); no rollout can appear until render succeeds"
          fi
        fi
      else
        name="$(printf '%s' "$line" | awk '{print $1}')"
        state="$(printf '%s' "$line" | awk '{print $2}')"
        ctime="$(printf '%s' "$line" | awk '{print $3}')"
        log "Rollout $release->$target: $name state=$(norm_state "$state") createTime=${ctime:-unknown} elapsed=$((SECONDS-start))s strikes=$strikes"
        case "$(norm_state "$state")" in
          ""|UNSPECIFIED|STATE_UNSPECIFIED)
            # Unknown state is a parser/state failure, not progress
            # (fix6 R6): diagnose after 3 strikes instead of burning
            # the full 1200s budget.
            strikes=$((strikes+1))
            if [ $strikes -ge 3 ]; then
              warn "Rollout $name state '${state:-empty}' for $strikes consecutive polls; diagnosing instead of polling the full timeout:"
              deploy_capture rollouts describe "$name" --delivery-pipeline=web-app --release="$release"
              printf '%s\n' "$CAP_OUT" | head -n 80 >&2
              [ $CAP_RC -ne 0 ] && { warn "rollouts describe failed. stderr:"; echo "$CAP_ERR" >&2; }
              return 1
            fi
            ;;
          *) strikes=0 ;;
        esac
        case "$(rollout_class "$state")" in
          ok) return 0 ;;
          fail) warn "Rollout $name reached terminal failure state $state"; break ;;
          approval) return 2 ;;
        esac
      fi
    fi
    sleep 15
  done
  warn "Rollout $release->$target did not succeed in ${timeout}s. Diagnostics:"
  deploy_capture rollouts list --delivery-pipeline=web-app --release="$release"
  printf '%s\n' "$CAP_OUT" | head -n 30 >&2
  if [ -n "$name" ]; then
    deploy_capture rollouts describe "$name" --delivery-pipeline=web-app --release="$release"
    printf '%s\n' "$CAP_OUT" | head -n 80 >&2
  fi
  return 1
}
approve_rollout() { # rollout_name release
  local name="$1" rel="$2"
  # Confirm PENDING_APPROVAL by fresh describe first: approving a rollout
  # that has not reached the approval state yet terminal-rejects it
  # (APPROVAL_REJECTED, live 19/12/2026). A failed describe is not proof
  # of state either, so it only retries the read.
  local _astart=$SECONDS _astate="" _aaction=""
  while [ $((SECONDS - _astart)) -lt 90 ]; do
    deploy_capture rollouts describe "$name" --delivery-pipeline=web-app --release="$rel" --format='value(state)'
    if [ $CAP_RC -eq 0 ]; then
      _astate="$(printf '%s' "$CAP_OUT" | tr -d '[:space:]')"
      _aaction="$(rollout_approve_action "$_astate")"
      case "$_aaction" in
        approve) break ;;
        done) log "Rollout $name already SUCCEEDED; no approval needed"; return 0 ;;
        fail) warn "Rollout $name is in terminal state $_astate; cannot approve"; return 1 ;;
        *) log "Rollout $name state=$(norm_state "$_astate"); waiting for PENDING_APPROVAL before approving elapsed=$((SECONDS-_astart))s" ;;
      esac
    else
      warn "rollouts describe failed while confirming approval state for $name (retrying the read). stderr:"; echo "$CAP_ERR" >&2
    fi
    sleep 10
  done
  if [ "$_aaction" != "approve" ]; then
    warn "Rollout $name did not reach PENDING_APPROVAL in 90s (last state=${_astate:-unknown}); not approving blind, an early approve can terminal-reject the rollout"
    return 1
  fi
  log "Approving rollout $name (release $rel)"
  deploy_capture rollouts approve "$name" --delivery-pipeline=web-app --release="$rel" --quiet
  if [ $CAP_RC -eq 0 ]; then log "Rollout $name approved"; return 0; fi
  if grep -qiE 'not.*pending|already approved|approval.*not required' <<<"$CAP_ERR $CAP_OUT"; then
    log "Rollout $name no longer pending approval; continuing to poll"
    return 0
  fi
  warn "Rollout approve failed. stderr:"; echo "$CAP_ERR" >&2
  return 1
}

# Create a fresh rollout for a target whose previous rollout failed (or never
# appeared): rollouts create --to-target when available, else promote.
promote_rollout() { # release target
  local rel="$1" target="$2"
  if [ $PROMOTE_TO_TARGET -eq 1 ]; then
    deploy_capture releases promote --delivery-pipeline=web-app --release="$rel" \
      --to-target="$target" --quiet
  elif [ "$target" = "cd-production" ]; then
    # Bare promote advances to the NEXT pipeline target: correct only for
    # staging -> production. For a staging retry it would deploy to prod.
    deploy_capture releases promote --delivery-pipeline=web-app --release="$rel" --quiet
  else
    warn "No promote --to-target route for $rel -> $target; bare promote would wrongly advance to cd-production."
    return 1
  fi
  if [ $CAP_RC -eq 0 ]; then log "Promote ok: $rel -> $target"; return 0; fi
  warn "Promote failed. stderr:"; echo "$CAP_ERR" >&2
  return 1
}
create_new_rollout() { # release target [first|retry]
  local rel="$1" target="$2" mode="${3:-retry}" rid
  if [ "$mode" = "first" ] && [ "$target" = "cd-production" ]; then
    # The lab's Task 5 route is promote (fix6 R7): use it for the first
    # prod rollout; rollouts create is the fallback, then the retry route.
    log "First prod rollout for $rel: using releases promote (lab route)"
    if promote_rollout "$rel" "$target"; then return 0; fi
    log "Promote-first failed for $rel->$target; falling back to rollouts create"
  fi
  if [ $ROLLOUTS_CREATE -eq 1 ]; then
    rid="retry-$(date +%s)"
    log "Creating new rollout $rid: $rel -> $target"
    deploy_capture rollouts create "$rid" --delivery-pipeline=web-app --release="$rel" \
      --to-target="$target"
    if [ $CAP_RC -eq 0 ]; then return 0; fi
    warn "rollouts create failed (rc=$CAP_RC). stderr:"; echo "$CAP_ERR" >&2
    if already_exists "$CAP_ERR$CAP_OUT"; then
      rid="retry-$(date +%s)-b"
      deploy_capture rollouts create "$rid" --delivery-pipeline=web-app --release="$rel" \
        --to-target="$target"
      [ $CAP_RC -eq 0 ] && return 0
      warn "rollouts create retry failed. stderr:"; echo "$CAP_ERR" >&2
    fi
    log "Falling back to Cloud Deploy REST rollout create for $rel -> $target"
  fi
  if rest_create_rollout "$rel" "$target"; then return 0; fi
  log "REST rollout create did not succeed; falling back to releases promote for $rel -> $target"
  promote_rollout "$rel" "$target"
}
# Create a rollout via the Cloud Deploy REST API. The lab GA gcloud has no
# `rollouts create` subcommand (Invalid choice, live 19/12/2026); the REST
# route is proven live (rescue rollouts created and SUCCEEDED). The caller
# polls the rollout afterwards, and approve_rollout confirms
# PENDING_APPROVAL before approving, so no early-approve race here.
rest_create_rollout() { # release target
  local rel="$1" target="$2" rid token body url verdict attempt
  run_capture gcloud auth print-access-token
  if [ $CAP_RC -ne 0 ]; then
    warn "REST rollout create: could not get an access token. stderr:"; echo "$CAP_ERR" >&2
    return 1
  fi
  token="$(printf '%s' "$CAP_OUT" | tr -d '[:space:]')"
  [ -n "$token" ] || { warn "REST rollout create: empty access token"; return 1; }
  body="$(python3 -c 'import json,sys; print(json.dumps({"targetId": sys.argv[1]}))' "$target")"
  for attempt in 1 2; do
    rid="retry-$(date +%s)"
    [ $attempt -eq 2 ] && rid="${rid}-b"
    url="$(rest_rollout_url "$rel" "$rid")"
    log "Creating rollout $rid via REST: $rel -> $target"
    run_capture curl -sS -X POST -H "Authorization: Bearer $token" -H "Content-Type: application/json" -d "$body" "$url"
    verdict="$(printf '%s' "$CAP_OUT" | rest_create_verdict)"
    case "$verdict" in
      ok) log "REST rollout $rid accepted for $rel -> $target"; return 0 ;;
      exists) log "REST rollout id $rid already exists; retrying with a fresh id" ;;
      *) warn "REST rollout create failed for $rel -> $target (verdict=$verdict). Response:"; printf '%s\n' "$CAP_OUT" | head -c 600 >&2; [ -n "$CAP_ERR" ] && { warn "curl stderr:"; echo "$CAP_ERR" >&2; }; return 1 ;;
    esac
  done
  warn "REST rollout create: rollout id collision persisted for $rel -> $target"
  return 1
}
# Target-repoint refresh (fix9): when this run repoints a target from a
# zonal to the regional cluster, rollouts that SUCCEEDED against the old
# cluster prove nothing about the new one. ensure_rollout creates one fresh
# rollout per release/target in that case instead of resuming on the old
# SUCCEEDED record. REPOINTED_TARGETS / REFRESHED_ROLLOUTS are set in main.
declare -A REPOINTED_TARGETS=() REFRESHED_ROLLOUTS=()
# ensure_rollout RELEASE TARGET: resume-safe drive to SUCCEEDED.
ensure_rollout() {
  local rel="$1" target="$2" line name state rc approvals=0
  fetch_rollouts "$rel"
  if [ $ROLLOUTS_RC -ne 0 ] && arg_error "$ROLLOUTS_ERR"; then
    warn "rollouts list argument error. stderr:"; echo "$ROLLOUTS_ERR" >&2
    die "Cannot read rollouts for $rel"
  fi
  if [ $ROLLOUTS_RC -ne 0 ] && not_found "$ROLLOUTS_ERR $ROLLOUTS_RAW"; then
    warn "Release $rel not found. stderr:"; echo "$ROLLOUTS_ERR" >&2
    die "Release $rel does not exist; the release create step must have failed"
  fi
  if [ $ROLLOUTS_RC -ne 0 ]; then
    # A transient list failure is NOT "no rollout yet": falling through
    # would pick an empty line and create a duplicate rollout. Retry the
    # read once, then die with the real stderr (rerun is resume-safe).
    warn "rollouts list failed transiently for $rel (rc=$ROLLOUTS_RC); retrying the read once. stderr:"; echo "$ROLLOUTS_ERR" >&2
    fetch_rollouts "$rel"
    if [ $ROLLOUTS_RC -ne 0 ]; then
      warn "rollouts list still failing for $rel. stderr:"; echo "$ROLLOUTS_ERR" >&2
      die "Cannot read rollouts for $rel; refusing to guess rollout state from a failed list"
    fi
  fi
  line="$(printf '%s\n' "$ROLLOUTS_RAW" | pick_rollout "$target")"
  name="$(printf '%s' "$line" | awk '{print $1}')"
  state="$(printf '%s' "$line" | awk '{print $2}')"
  case "$(rollout_class "$state")" in
    ok)
      local _rkey="$rel->$target"
      if [ -n "${REPOINTED_TARGETS[$target]:-}" ] && [ -z "${REFRESHED_ROLLOUTS[$_rkey]:-}" ]; then
        log "Target $target was repointed to the regional cluster this run; $rel rollout $name SUCCEEDED on the old cluster, creating a fresh rollout"
        REFRESHED_ROLLOUTS["$_rkey"]=1
        create_new_rollout "$rel" "$target" retry || die "Could not create fresh rollout $rel->$target after target repoint"
      else
        log "Resume: $rel already SUCCEEDED on $target ($name)"
        return 0
      fi ;;
    approval)
      approve_rollout "$name" "$rel" || die "Approve failed for $rel->$target"
      approvals=$((approvals+1)) ;;
    active)
      if [ -n "$name" ]; then log "Resume: $rel->$target rollout $name active (state=$state); polling"
      else log "No rollout yet for $rel->$target; creating one"; create_new_rollout "$rel" "$target" first || die "Could not create rollout $rel->$target"; fi ;;
    fail)
      warn "Previous rollout $name for $rel->$target failed (state=$state); creating a fresh rollout"
      create_new_rollout "$rel" "$target" retry || die "Could not re-create rollout $rel->$target" ;;
  esac
  while :; do
    rc=0
    poll_rollout "$rel" "$target" 1200 || rc=$?
    if [ $rc -eq 0 ]; then return 0; fi
    if [ $rc -eq 2 ] && [ $approvals -lt 2 ]; then
      fetch_rollouts "$rel"
      if [ $ROLLOUTS_RC -ne 0 ]; then warn "rollouts list failed while resolving approval for $rel. stderr:"; echo "$ROLLOUTS_ERR" >&2; fi
      name="$(printf '%s\n' "$ROLLOUTS_RAW" | pick_rollout "$target" | awk '{print $1}')"
      [ -n "$name" ] || die "PENDING_APPROVAL but rollout name not found for $rel->$target"
      approve_rollout "$name" "$rel" || die "Approve failed for $rel->$target"
      approvals=$((approvals+1))
      continue
    fi
    die "Rollout $rel->$target did not succeed"
  done
}

# Release render gate: a release whose render FAILED never produces a
# rollout; polling rollouts for it would burn the full timeout.
poll_release_render() { # release timeout_s -> 0 ok, 3 render FAILED, 1 timeout
  local rel="$1" timeout="${2:-300}" start=$SECONDS shown=0 state="" json_out=""
  while [ $((SECONDS - start)) -lt "$timeout" ]; do
    deploy_capture releases describe "$rel" --delivery-pipeline=web-app --format=json
    if [ $CAP_RC -ne 0 ]; then
      if arg_error "$CAP_ERR"; then warn "releases describe argument error. stderr:"; echo "$CAP_ERR" >&2; return 1; fi
      if [ $shown -eq 0 ]; then warn "releases describe failed. stderr:"; echo "$CAP_ERR" >&2; shown=1; fi
    else
      json_out="$CAP_OUT"
      state="$(printf '%s' "$CAP_OUT" | release_render_state)"
      if [ -z "$state" ]; then
        # Empty parse = parser failure, not a verdict: retry the named field.
        deploy_capture releases describe "$rel" --delivery-pipeline=web-app --format='value(renderState)'
        state="$(printf '%s' "$CAP_OUT" | tr -d '[:space:]')"
        if [ -z "$state" ] && [ $shown -eq 0 ]; then
          # Print the JSON payload saved before the value retry overwrote
          # CAP_OUT; printing CAP_OUT here showed the empty value output.
          warn "renderState parsed empty in both JSON and value formats; raw JSON describe follows:"; printf '%s\n' "$json_out" | head -n 40 >&2; shown=1
        fi
      fi
      log "Release $rel renderState=$(norm_state "$state") elapsed=$((SECONDS-start))s"
      case "$(render_class "$state")" in
        ok) return 0 ;;
        fail) return 3 ;;
      esac
      if [ -z "$state" ] && [ $((SECONDS-start)) -ge 60 ]; then
        # renderState absent in this API shape: non-empty targetArtifacts
        # (render output) is the proof rendering finished. buildArtifacts
        # is set at create time, before rendering, and proves nothing
        # (fix6 R5).
        deploy_capture releases describe "$rel" --delivery-pipeline=web-app --format=json
        if [ $CAP_RC -eq 0 ] && printf '%s' "$CAP_OUT" | python3 -c 'import json,sys; d=json.load(sys.stdin); d=d[0] if isinstance(d,list) and d and isinstance(d[0],dict) else d; ta=d.get("targetArtifacts") if isinstance(d,dict) else None; sys.exit(0 if (isinstance(ta,dict) and ta) or (isinstance(ta,list) and ta) else 1)' 2>/dev/null; then
          log "Release $rel: renderState field absent but targetArtifacts present; treating render as SUCCEEDED"
          return 0
        fi
      fi
    fi
    sleep 15
  done
  return 1
}
# poll_release_gone RELEASE: 0 when describe reports not-found within 60s.
poll_release_gone() {
  local rel="$1" start=$SECONDS
  while [ $((SECONDS - start)) -lt 60 ]; do
    deploy_capture releases describe "$rel" --delivery-pipeline=web-app --format=json
    if [ $CAP_RC -ne 0 ] && not_found "$CAP_ERR $CAP_OUT"; then
      log "Release $rel gone after delete (elapsed=$((SECONDS-start))s)"
      return 0
    fi
    log "Waiting for release $rel delete to propagate elapsed=$((SECONDS-start))s"
    sleep 10
  done
  warn "Release $rel still describable 60s after delete"
  return 1
}
create_release() { # release leeroy_app_tag
  local rel="$1" app_tag="$2" rc=0 recreated=0
  while :; do
    deploy_capture releases describe "$rel" --delivery-pipeline=web-app --format=json
    if [ $CAP_RC -eq 0 ]; then
      log "Resume: release $rel already exists"
    elif not_found "$CAP_ERR $CAP_OUT"; then
      log "Creating release $rel (leeroy-web:v1, leeroy-app:$app_tag)"
      deploy_capture releases create "$rel" --delivery-pipeline=web-app \
        --source=web/ --images="leeroy-web=$REPO_PATH/leeroy-web:v1,leeroy-app=$REPO_PATH/leeroy-app:$app_tag"
      if [ $CAP_RC -ne 0 ] && ! already_exists "$CAP_ERR$CAP_OUT"; then
        warn "Release create failed. stderr:"; echo "$CAP_ERR" >&2
        die "Release create failed: $rel"
      fi
      [ $CAP_RC -ne 0 ] && log "Release $rel already exists (create race); continuing to render gate"
    else
      warn "releases describe $rel failed. stderr:"; echo "$CAP_ERR" >&2
      die "Cannot determine whether release $rel exists"
    fi
    rc=0
    poll_release_render "$rel" 300 || rc=$?
    if [ $rc -eq 0 ]; then
      log "Release $rel render SUCCEEDED"
      deploy_capture releases describe "$rel" --delivery-pipeline=web-app --format=json
      local rel_json="$CAP_OUT" irc=0 _wd="" _ad=""
      # Registry digests let a digest-form buildArtifacts.tag compare
      # exactly; saved rel_json first because resolve overwrites CAP_*.
      _wd="$(resolve_image_digest "$REPO_PATH/leeroy-web:v1")"
      _ad="$(resolve_image_digest "$REPO_PATH/leeroy-app:$app_tag")"
      printf '%s' "$rel_json" | release_images_ok "$app_tag" "$_wd" "$_ad" || irc=$?
      if [ $irc -eq 0 ]; then
        log "Release $rel image read-back ok (leeroy-web:v1, leeroy-app:$app_tag)"
        return 0
      fi
      if [ $irc -eq 2 ]; then
        warn "Release $rel buildArtifacts not parseable in this API shape; relying on deployment image gates after rollout"
        return 0
      fi
      warn "Release $rel carries wrong images (expected leeroy-web:v1 + leeroy-app:$app_tag); a resumed release with stale images would deploy the wrong revision"
      if [ $recreated -eq 0 ]; then
        local h2
        h2="$(cmd_help "${DEPLOY[@]}" releases delete)"
        if help_has_word "$h2" "Usage" && help_has_flag "$h2" "--delivery-pipeline"; then
          log "Deleting wrong-image release $rel and recreating once..."
          deploy_capture releases delete "$rel" --delivery-pipeline=web-app --quiet
          if [ $CAP_RC -ne 0 ]; then warn "releases delete failed. stderr:"; echo "$CAP_ERR" >&2; die "Release $rel has wrong images and delete failed"; fi
          poll_release_gone "$rel" || die "Release $rel still present after delete; rerun (resume-safe)"
          recreated=1
          continue
        fi
      fi
      die "Release $rel has wrong images and could not be recreated; delete it manually and rerun"
    fi
    if [ $rc -eq 3 ] && [ $recreated -eq 0 ]; then
      warn "Release $rel render FAILED. Diagnostics:"
      deploy_capture releases describe "$rel" --delivery-pipeline=web-app
      printf '%s\n' "$CAP_OUT" | head -n 80 >&2
      local h
      h="$(cmd_help "${DEPLOY[@]}" releases delete)"
      if help_has_word "$h" "Usage" && help_has_flag "$h" "--delivery-pipeline"; then
        log "Deleting render-failed release $rel and recreating once..."
        deploy_capture releases delete "$rel" --delivery-pipeline=web-app --quiet
        if [ $CAP_RC -ne 0 ]; then warn "releases delete failed. stderr:"; echo "$CAP_ERR" >&2; die "Release $rel render FAILED and delete failed"; fi
        poll_release_gone "$rel" || die "Release $rel still present after delete; rerun (resume-safe)"
        recreated=1
        continue
      fi
      die "Release $rel render FAILED and this CLI has no releases delete; fix the render error above and rerun."
    fi
    die "Release $rel render did not succeed (rc=$rc)"
  done
}
# ---------- Artifact Registry images + Cloud Build ----------
# tag_list_has TAG: stdin = tags-list lines. Accepts bare tag, full path
# ending /tags/<tag>, and full image refs (fix6 L3).
tag_list_has() {
  local _data; _data="$(cat)"
  _DATA="$_data" python3 - "$1" <<'PYEOF'
import os, sys
want = sys.argv[1]
def norm_tag(line):
    s = line.strip().strip(",")
    if not s:
        return ""
    if "/tags/" in s:
        s = s.rsplit("/tags/", 1)[-1]
    elif "/" in s:
        s = s.rsplit("/", 1)[-1]
    if "@" in s:
        return ""
    return s.rsplit(":", 1)[-1] if ":" in s else s
for line in os.environ.get("_DATA", "").splitlines():
    if norm_tag(line) == want:
        sys.exit(0)
sys.exit(1)
PYEOF
}
image_tag_exists() { # full ref -> 0 when the exact tag exists in the registry
  local ref="$1" name tag
  name="${ref%:*}"; name="${name##*/}"; tag="${ref##*:}"
  run_capture gcloud artifacts docker tags list "$REPO_PATH/$name" --format='value(tag)'
  if [ $CAP_RC -eq 0 ]; then
    printf '%s\n' "$CAP_OUT" | tag_list_has "$tag" && return 0
    # rc0 with no normalised match is a shape miss until proven absent:
    # fall through to the images-list fallback instead of declaring the
    # tag missing (fix6 L3).
    log "Tag $tag not matched in tags-list output for $name; checking images-list fallback before declaring absent"
  elif not_found "$CAP_ERR $CAP_OUT"; then
    return 1
  else
    warn "artifacts docker tags list failed for $name. stderr:"; echo "$CAP_ERR" >&2
  fi
  run_capture gcloud artifacts docker images list "$REPO_PATH" --format='value(package,tags)'
  if [ $CAP_RC -eq 0 ]; then
    printf '%s\n' "$CAP_OUT" | parse_tags_value "$name" "$tag" && return 0
    return 1
  fi
  warn "artifacts docker images list fallback failed. stderr:"; echo "$CAP_ERR" >&2
  return 1
}
# poll_image_tag_exists REF [TIMEOUT]: post-build registry gate with
# push-propagation polling (fix6 L3); a single-shot read seconds after
# the push false-died "Build SUCCESS but image missing".
poll_image_tag_exists() {
  local ref="$1" timeout="${2:-90}" start=$SECONDS
  while :; do
    if image_tag_exists "$ref"; then
      log "Registry read-back ok: $ref (elapsed=$((SECONDS-start))s)"
      return 0
    fi
    [ $((SECONDS-start)) -ge "$timeout" ] && break
    log "Waiting for $ref to appear in Artifact Registry (push propagation) elapsed=$((SECONDS-start))s"
    sleep 10
  done
  warn "Image $ref not visible in Artifact Registry after ${timeout}s"
  return 1
}
context_hash() { # dir -> sha256 over sorted file contents (resume key)
  [ -d "$1" ] || { echo "context_hash: directory missing: $1" >&2; return 1; }
  (cd "$1" && find . -type f | LC_ALL=C sort | while IFS= read -r f; do sha256sum "$f"; done | sha256sum | awk '{print $1}')
}
HASH_STATE_FILE=""
recorded_hash() { # ref -> recorded hash or empty
  [ -n "$HASH_STATE_FILE" ] && [ -f "$HASH_STATE_FILE" ] || return 0
  awk -v r="$1" '$1==r {print $2}' "$HASH_STATE_FILE" | tail -n 1
}
record_hash() { # ref hash
  [ -n "$HASH_STATE_FILE" ] || return 0
  local tmp
  tmp="$(mktemp)"
  [ -f "$HASH_STATE_FILE" ] && awk -v r="$1" '$1!=r' "$HASH_STATE_FILE" > "$tmp" || true
  echo "$1 $2" >> "$tmp"
  mv "$tmp" "$HASH_STATE_FILE"
}

build_image() { # context_dir image_ref
  local ctx="$1" ref="$2" hash rec id
  [ -d "$ctx" ] || die "Build context directory missing: $ctx (source layout changed)"
  hash="$(context_hash "$ctx")" || die "context_hash failed for $ctx"
  rec="$(recorded_hash "$ref")"
  if image_tag_exists "$ref"; then
    if [ -n "$rec" ] && [ "$rec" = "$hash" ]; then
      log "Resume: $ref in registry and source hash unchanged ($hash); skipping build"
      return 0
    fi
    log "Image $ref exists but source hash changed or unrecorded (recorded=${rec:-none} current=$hash); rebuilding so the tag matches current source"
  fi
  log "Building $ref from $ctx with Cloud Build (source hash $hash)"
  BUILD_REGION_ARGS=(--region="$REGION")
  run_capture gcloud builds submit "$ctx" --tag="$ref" --region="$REGION" --async --format='value(id)'
  if [ $CAP_RC -ne 0 ] && arg_error "$CAP_ERR"; then
    warn "Async submit rejected an argument. stderr:"; echo "$CAP_ERR" >&2
    log "Retrying without --region..."
    BUILD_REGION_ARGS=()
    run_capture gcloud builds submit "$ctx" --tag="$ref" --async --format='value(id)'
    if [ $CAP_RC -ne 0 ] && arg_error "$CAP_ERR"; then
      warn "Async submit still rejected. stderr:"; echo "$CAP_ERR" >&2
      log "Falling back to synchronous submit..."
      run_capture_t 1800 gcloud builds submit "$ctx" --tag="$ref"
      if [ $CAP_RC -ne 0 ]; then warn "Sync submit failed. stderr:"; echo "$CAP_ERR" >&2; die "Cloud Build submit failed for $ref"; fi
      poll_image_tag_exists "$ref" 90 || die "Build reported success but $ref is not in Artifact Registry (phantom success gate)"
      record_hash "$ref" "$hash"
      log "Build ok (sync route): $ref"
      return 0
    fi
  fi
  if [ $CAP_RC -ne 0 ]; then
    warn "Build submit failed. stderr:"; echo "$CAP_ERR" >&2
    die "Cloud Build submit failed for $ref"
  fi
  id="$(printf '%s\n' "$CAP_OUT" | grep -oE '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}' | head -n 1 || true)"
  id="$(printf '%s' "$id" | tr -d '[:space:]')"
  if [ -z "$id" ]; then
    warn "Async submit returned no parseable build id. stdout:"; echo "$CAP_OUT" >&2
    warn "stderr:"; echo "$CAP_ERR" >&2
    die "Cannot poll build for $ref without a build id"
  fi
  log "Build id: $id"
  poll_build "$id" 1200 || die "Build failed for $ref"
  poll_image_tag_exists "$ref" 90 || die "Build $id SUCCESS but $ref missing from Artifact Registry (phantom success gate)"
  record_hash "$ref" "$hash"
  log "Build ok and image verified in registry: $ref"
}

# ---------- deployment verification (checker attributes, enforced) ----------
# resolve_image_digest REF: prints sha256:... digest for the exact tag, or
# empty when the registry shape cannot be parsed (caller falls back to
# tag-only matching with a warning). Plain call; echoes only.
resolve_image_digest() {
  local ref="$1" digest=""
  run_capture gcloud artifacts docker images describe "$ref" --format='value(image_summary.digest)'
  if [ $CAP_RC -eq 0 ]; then
    digest="$(printf '%s' "$CAP_OUT" | grep -oE 'sha256:[0-9a-fA-F]{64}' | head -n 1 || true)"
  fi
  if [ -z "$digest" ]; then
    run_capture gcloud artifacts docker images list "$REPO_PATH" --format='value(package,digest,tags)'
    if [ $CAP_RC -eq 0 ]; then
      digest="$(printf '%s\n' "$CAP_OUT" | REPO_REF="$ref" python3 -c '
import os, sys
ref = os.environ["REPO_REF"]
name = ref.rsplit("/", 1)[-1].split(":")[0]
tag = ref.rsplit(":", 1)[-1]
for line in sys.stdin:
    parts = [x.strip() for x in line.strip().split(",")]
    if len(parts) < 3:
        continue
    pkg = parts[0].rsplit("/", 1)[-1]
    tags = parts[2].split() if len(parts) == 3 else parts[2:]
    if pkg == name and tag in tags and parts[1].startswith("sha256:"):
        print(parts[1]); break
' 2>/dev/null || true)"
    fi
  fi
  printf '%s' "$digest"
}

verify_deployment() { # context expected_app_tag label [release]
  local ctx="$1" app_tag="$2" label="$3" rel="${4:-}"
  local start=$SECONDS budget=300 rc=0 corrective=0 verdict="" pod_verdict="" reasons=""
  local web_digest="" app_digest="" prev_digests="" crash_strikes=0 mismatch_strikes=0
  local corrective_start=0 corrective_spent=0
  while [ $((SECONDS - start)) -lt "$budget" ]; do
    # Digests re-resolve EVERY round (fix6 L1): a digest frozen before
    # the loop turned one transient registry miss (or a moved tag) into
    # a permanent rc2 verdict on a correct deployment. The release
    # buildArtifacts digest (render-time truth) wins when present.
    web_digest="$(resolve_image_digest "$REPO_PATH/leeroy-web:v1")"
    app_digest="$(resolve_image_digest "$REPO_PATH/leeroy-app:$app_tag")"
    if [ -n "$rel" ]; then
      release_artifact_digests "$rel"
      [ -n "$REL_DIGEST_WEB" ] && web_digest="$REL_DIGEST_WEB"
      [ -n "$REL_DIGEST_APP" ] && app_digest="$REL_DIGEST_APP"
    fi
    if [ "$web_digest/$app_digest" != "$prev_digests" ]; then
      prev_digests="$web_digest/$app_digest"
      log "Expected digests ($label): leeroy-web:v1=${web_digest:-unresolved} leeroy-app:$app_tag=${app_digest:-unresolved} elapsed=$((SECONDS-start))s"
      [ -n "$web_digest" ] && [ -n "$app_digest" ] || warn "Digest unresolved for at least one image; tag matching still enforced and digests re-resolve next round"
    fi
    run_capture kubectl --context "$ctx" --request-timeout=30s get deployments -n web-app -o json
    if [ $CAP_RC -ne 0 ]; then
      warn "kubectl get deployments failed ($label). stderr:"; echo "$CAP_ERR" >&2
    else
      rc=0
      verdict="$(printf '%s' "$CAP_OUT" | deployment_check "$app_tag" "$web_digest" "$app_digest")" || rc=$?
      log "Deployment check $label (app=:$app_tag) rc=$rc elapsed=$((SECONDS-start))s: $verdict"
      if [ $rc -eq 0 ]; then
        mismatch_strikes=0
        run_capture kubectl --context "$ctx" --request-timeout=30s get pods -n web-app -o json
        if [ $CAP_RC -ne 0 ]; then
          warn "kubectl get pods failed ($label). stderr:"; echo "$CAP_ERR" >&2
        else
          pod_verdict="$(printf '%s' "$CAP_OUT" | pod_ready_check "$app_tag" "$web_digest" "$app_digest")" && {
            log "Pod check $label ok: $pod_verdict"
            return 0
          }
          log "Pod check $label not yet ok elapsed=$((SECONDS-start))s: $pod_verdict"
        fi
      elif [ $rc -eq 2 ]; then
        if [ -z "$web_digest" ] || [ -z "$app_digest" ]; then
          # rc2 with an unresolved digest is not a verdict (fix6 L1):
          # the spec may be digest-pinned and the registry read may
          # have missed. Re-resolve next round instead of dying.
          mismatch_strikes=0
          log "Deployment image-mismatch on $label with unresolved digest(s); re-resolving next round instead of failing elapsed=$((SECONDS-start))s"
        else
          mismatch_strikes=$((mismatch_strikes+1))
          if [ $mismatch_strikes -ge 2 ]; then
            warn "Deployment fully rolled out with wrong images on $label across $mismatch_strikes rounds with resolved digests; this will not self-heal. Diagnostics:"
            kubectl --context "$ctx" --request-timeout=30s get pods -n web-app -o wide </dev/null 2>&1 | head -n 20 || true
            return 1
          fi
          log "Deployment image-mismatch on $label (strike $mismatch_strikes/2 with resolved digests); re-resolving and confirming next round"
        fi
      else
        mismatch_strikes=0
      fi
    fi
    # Mid-poll diagnosis + correction (never passive for the full budget).
    run_capture kubectl --context "$ctx" --request-timeout=30s get pods -n web-app -o json
    if [ $CAP_RC -eq 0 ]; then
      reasons="$(printf '%s' "$CAP_OUT" | pod_waiting_reasons)"
      if grep -qx 'CrashLoopBackOff' <<<"$reasons"; then
        crash_strikes=$((crash_strikes+1))
        log "CrashLoopBackOff seen ($label) strikes=$crash_strikes elapsed=$((SECONDS-start))s"
        if [ $crash_strikes -ge 3 ]; then
          warn "Pods crash-looping on $label for $crash_strikes consecutive polls; failing fast with logs:"
          kubectl --context "$ctx" --request-timeout=30s get pods -n web-app </dev/null 2>&1 | head -n 20 || true
          kubectl --context "$ctx" --request-timeout=30s logs -n web-app -l app=leeroy-app --tail=50 </dev/null 2>&1 | tail -n 50 || true
          kubectl --context "$ctx" --request-timeout=30s get events -n web-app --sort-by=.lastTimestamp </dev/null 2>&1 | tail -n 20 || true
          return 1
        fi
      else
        crash_strikes=0
      fi
      if [ $corrective -eq 0 ] && [ $((SECONDS-start)) -ge 120 ]; then
        corrective=1
        corrective_start=$SECONDS
        log "Corrective check after 120s: rollout status + pod states ($label)"
        kubectl --context "$ctx" rollout status deployment/leeroy-app -n web-app --timeout=30s </dev/null 2>&1 | tail -n 5 || true
        kubectl --context "$ctx" --request-timeout=30s get pods -n web-app </dev/null 2>&1 | head -n 20 || true
        if grep -qE '^(ImagePullBackOff|ErrImagePull)$' <<<"$reasons"; then
          log "Image pull failure detected; ensuring node-SA Artifact Registry reader and recycling pods once"
          local node_sa="" cluster_name="" cluster_loc="" cluster_line=""
          cluster_name="$(printf '%s' "$ctx" | awk -F_ '{print $NF}')"
          # Scope the describe by the cluster's real location (a resumed
          # regional cluster described with --zone fails, node_sa stays
          # empty, and the reader grant lands on the wrong SA).
          run_capture gcloud container clusters list --format=json
          if [ $CAP_RC -eq 0 ]; then
            cluster_line="$(printf '%s' "$CAP_OUT" | cluster_from_list "$cluster_name")"
            cluster_loc="${cluster_line%% *}"
          fi
          if [[ "$cluster_loc" =~ -[a-z]$ ]]; then
            run_capture gcloud container clusters describe "$cluster_name" --zone="$cluster_loc" --format='value(nodeConfig.serviceAccount)'
          elif [ -n "$cluster_loc" ]; then
            run_capture gcloud container clusters describe "$cluster_name" --region="$cluster_loc" --format='value(nodeConfig.serviceAccount)'
          else
            run_capture gcloud container clusters describe "$cluster_name" --zone="$ZONE" --format='value(nodeConfig.serviceAccount)'
          fi
          if [ $CAP_RC -ne 0 ]; then warn "clusters describe $cluster_name failed; falling back to compute SA. stderr:"; echo "$CAP_ERR" >&2; fi
          [ $CAP_RC -eq 0 ] && node_sa="$(printf '%s' "$CAP_OUT" | tr -d '[:space:]')"
          if [ -n "$node_sa" ] && [ "$node_sa" != "default" ]; then
            ensure_role "serviceAccount:$node_sa" roles/artifactregistry.reader 0
          else
            ensure_role "serviceAccount:${PROJECT_NUMBER}-compute@developer.gserviceaccount.com" roles/artifactregistry.reader 0
          fi
          kubectl --context "$ctx" --request-timeout=30s delete pods -n web-app --all --wait=false </dev/null 2>&1 | head -n 10 || true
          log "Pods recycled; deployment will recreate them and retry the pull"
        fi
        # The corrective (IAM grant poll included) must not eat the
        # pull/rollout time it just bought (fix6 R9).
        corrective_spent=$((SECONDS-corrective_start))
        budget=$((budget+corrective_spent))
        log "Verify budget extended by ${corrective_spent}s corrective time (budget=${budget}s)"
      fi
    fi
    sleep 15
  done
  warn "Deployment on $label not ready with app=:$app_tag in ${budget}s. Diagnostics:"
  kubectl --context "$ctx" --request-timeout=30s get pods -n web-app -o wide </dev/null 2>&1 | head -n 20 || true
  kubectl --context "$ctx" --request-timeout=30s get events -n web-app --sort-by=.lastTimestamp </dev/null 2>&1 | tail -n 20 || true
  return 1
}
# ---------- main ----------
# ---------- read-back helpers (3-try propagation retries, fix6 L4) ----------
REPO_FMT=""; REPO_LOC=""; REPO_JSON=""; REPO_RC=0; REPO_ERR=""
repo_readback_ok() { # plain call only; sets REPO_*; 0 when DOCKER in $REGION
  run_capture gcloud artifacts repositories describe cicd-challenge --location="$REGION" --format=json
  REPO_RC=$CAP_RC; REPO_ERR="$CAP_ERR"; REPO_JSON="$CAP_OUT"; REPO_FMT=""; REPO_LOC=""
  [ $CAP_RC -eq 0 ] || return 1
  local line
  line="$(printf '%s' "$CAP_OUT" | repo_attrs)"
  REPO_FMT="${line%% *}"; REPO_LOC="${line##* }"
  [ "$REPO_LOC" = "$line" ] && REPO_LOC=""
  [ "$(norm_state "$REPO_FMT")" = "DOCKER" ] && [ "$REPO_LOC" = "$REGION" ]
}
PIPELINE_STAGES=""; PIPELINE_JSON=""; PIPELINE_RC=0; PIPELINE_ERR=""
pipeline_readback_ok() { # plain call only; sets PIPELINE_*; 0 on exact stages
  deploy_capture delivery-pipelines describe web-app --format=json
  PIPELINE_RC=$CAP_RC; PIPELINE_ERR="$CAP_ERR"; PIPELINE_JSON="$CAP_OUT"; PIPELINE_STAGES=""
  [ $CAP_RC -eq 0 ] || return 1
  PIPELINE_STAGES="$(printf '%s' "$CAP_OUT" | pipeline_stage_ids)"
  [ "$PIPELINE_STAGES" = "cd-staging,cd-production" ]
}
T_CLUSTER=""; T_APPROVAL=""; T_JSON=""; T_RC=0; T_ERR=""
target_readback_ok() { # name expected_cluster approval(true|any); plain call only
  deploy_capture targets describe "$1" --format=json
  T_RC=$CAP_RC; T_ERR="$CAP_ERR"; T_JSON="$CAP_OUT"; T_CLUSTER=""; T_APPROVAL=""
  [ $CAP_RC -eq 0 ] || return 1
  local attrs
  attrs="$(printf '%s' "$CAP_OUT" | target_attrs)"
  T_CLUSTER="${attrs%% *}"; T_APPROVAL="${attrs##* }"
  [ "$T_CLUSTER" = "$2" ] || return 1
  [ "$3" = "any" ] || [ "$T_APPROVAL" = "$3" ]
}
# restore_pristine_appgo PATH: v1 builds must always hash pristine v1
# source (fix6 C3); a rerun after Task 6 otherwise rebuilds :v1 from
# the v2-mutated app.go and moves the :v1 tag/digest.
restore_pristine_appgo() {
  run_capture git checkout -- "$1"
  if [ $CAP_RC -ne 0 ]; then warn "git checkout -- $1 failed. stderr:"; echo "$CAP_ERR" >&2; return 1; fi
  [ -f "$1" ] || { warn "app.go missing after restore: $1"; return 1; }
  log "Restored pristine $1 from c3cae80 before v1 builds"
}
# recover_partial_clone DIR: an interrupted clone leaves a dir without
# .git; move it aside and clone fresh instead of dying (fix6 R8).
recover_partial_clone() {
  if [ -d "$1" ] && [ ! -d "$1/.git" ]; then
    local aside="$1.partial-$(date +%s)"
    mv "$1" "$aside" || return 1
    log "Moved partial clone $1 aside to $aside (no .git); cloning fresh"
  fi
  return 0
}
main() {
  log "GSP393 script $VERSION_MARKER"
  detect_project
  detect_region_zone
  log "Live watch items: (1) images go to Artifact Registry ($REGION-docker.pkg.dev style path), not gcr.io - if your lab text names gcr.io, stop and report; (2) Cloud Build bucket location is read back and printed - a checker expecting a different location will be visible there; (3) Task 7 rollback targets cd-staging only, per lab text (QA bug in the staging release); (4) deploy CLI track and flag routes are detected at runtime and printed; (5) deployment gates accept tag-or-digest image matches and print resolved digests - if a digest prints 'unresolved', the tag gate still applies and the digest shape is the live item to report."
  REPO_PATH="$REGION-docker.pkg.dev/$PROJECT_ID/cicd-challenge"
  export REPO_PATH
  HASH_STATE_FILE="$HOME/.gsp393-build-hashes"
  export GIT_TERMINAL_PROMPT=0
  log "Artifact Registry repo path: $REPO_PATH"

  # ----- Task 1: APIs, IAM, bucket, repo, clusters -----
  for api in container.googleapis.com clouddeploy.googleapis.com artifactregistry.googleapis.com cloudbuild.googleapis.com iam.googleapis.com; do
    ensure_api "$api"
  done
  ensure_service_identity clouddeploy.googleapis.com || true

  local compute_sa="${PROJECT_NUMBER}-compute@developer.gserviceaccount.com"
  local deploy_agent="service-${PROJECT_NUMBER}@gcp-sa-clouddeploy.iam.gserviceaccount.com"
  log "Verifying IAM for Cloud Deploy execution SA $compute_sa"
  poll_iam_role "serviceAccount:$deploy_agent" roles/clouddeploy.serviceAgent 180 \
    || warn "clouddeploy.serviceAgent binding not confirmed for $deploy_agent; API-enable auto-grant may still be propagating."
  ensure_role "serviceAccount:$compute_sa" roles/clouddeploy.jobRunner 1
  ensure_role "serviceAccount:$compute_sa" roles/container.developer 1
  ensure_role "serviceAccount:$compute_sa" roles/artifactregistry.writer 0
  local build_sa="${PROJECT_NUMBER}@cloudbuild.gserviceaccount.com"
  run_capture gcloud iam service-accounts describe "$build_sa" --format='value(email)'
  if [ $CAP_RC -eq 0 ]; then
    ensure_role "serviceAccount:$build_sa" roles/artifactregistry.writer 0
  else
    log "Legacy Cloud Build SA $build_sa not present; builds run as the compute SA (writer ensured above)"
  fi

  local bucket="gs://${PROJECT_ID}_cloudbuild"
  run_capture gcloud storage buckets describe "$bucket" --format='value(location)'
  if [ $CAP_RC -eq 0 ]; then
    log "Resume: bucket $bucket exists (location: $CAP_OUT)"
  else
    run_capture gcloud storage buckets create --project="$PROJECT_ID" --location="$REGION" "$bucket"
    if [ $CAP_RC -eq 0 ] || already_exists "$CAP_ERR$CAP_OUT"; then
      run_capture gcloud storage buckets describe "$bucket" --format='value(location)'
      log "Bucket $bucket ready (read-back location: ${CAP_OUT:-unknown})"
    else
      warn "Bucket create failed. stderr:"; echo "$CAP_ERR" >&2
      warn "Continuing: Cloud Build creates/uses its staging bucket automatically; watch item (2) applies."
    fi
  fi

  run_capture gcloud artifacts repositories describe cicd-challenge --location="$REGION" --format=json
  if [ $CAP_RC -eq 0 ]; then
    log "Resume: Artifact Registry repo cicd-challenge exists"
  else
    run_capture gcloud artifacts repositories create cicd-challenge \
      --description="Image registry for tutorial web app" \
      --repository-format=docker --location="$REGION"
    if [ $CAP_RC -ne 0 ] && ! already_exists "$CAP_ERR$CAP_OUT"; then
      warn "Repo create failed. stderr:"; echo "$CAP_ERR" >&2
      die "Artifact Registry repo create failed"
    fi
  fi
  local repo_attempt=0 repo_start=$SECONDS
  while :; do
    repo_attempt=$((repo_attempt+1))
    if repo_readback_ok; then break; fi
    log "Repo read-back attempt $repo_attempt/3 not matching yet (rc=$REPO_RC format=${REPO_FMT:-unknown} location=${REPO_LOC:-unknown}) elapsed=$((SECONDS-repo_start))s"
    [ $repo_attempt -ge 3 ] && break
    sleep 15
  done
  if [ $REPO_RC -ne 0 ]; then warn "Repo read-back failed. stderr:"; echo "$REPO_ERR" >&2; die "Artifact Registry repo cicd-challenge not readable after create"; fi
  local repo_fmt="$REPO_FMT" repo_loc="$REPO_LOC" repo_json="$REPO_JSON"
  log "Repo read-back: format=${repo_fmt:-unknown} location=${repo_loc:-unknown}"
  if [ "$(norm_state "$repo_fmt")" != "DOCKER" ] || [ "$repo_loc" != "$REGION" ]; then
    warn "Repo read-back mismatch; raw describe payload follows:"; printf '%s\n' "$repo_json" | head -n 40 >&2
  fi
  [ "$(norm_state "$repo_fmt")" = "DOCKER" ] || die "Repo cicd-challenge format is '${repo_fmt:-unknown}', checker/builds need DOCKER"
  [ "$repo_loc" = "$REGION" ] || die "Repo cicd-challenge location is '${repo_loc:-unknown}', expected $REGION (repo path $REPO_PATH would be wrong)"

  local cluster_help num_nodes_args=() region_args=() node_loc_args=()
  cluster_help="$(cmd_help gcloud container clusters create)"
  if help_has_flag "$cluster_help" "--num-nodes"; then num_nodes_args=(--num-nodes=1); else log "clusters create has no --num-nodes; using default node count"; fi
  # Lab route (fix9): REGIONAL cluster with single-zone nodes. The lab text
  # creates with --node-locations=<zone> and no --zone, which yields a
  # regional cluster whose target path is locations/<region>/clusters/<name>
  # -- the exact path the Task 3 checker builds. A zonal cluster (--zone)
  # carries locations/<zone> and the checker reports the target as missing.
  if help_has_flag "$cluster_help" "--region"; then region_args=(--region="$REGION"); else log "clusters create has no --region; relying on compute/region config ($REGION)"; fi
  if help_has_flag "$cluster_help" "--node-locations"; then node_loc_args=(--node-locations="$ZONE"); else log "clusters create has no --node-locations; regional default node locations apply"; fi
  for c in cd-staging cd-production; do
    run_capture gcloud container clusters list --format=json
    [ $CAP_RC -eq 0 ] || { warn "clusters list failed. stderr:"; echo "$CAP_ERR" >&2; die "Cannot list clusters"; }
    local _cline _cloc
    _cline="$(printf '%s' "$CAP_OUT" | cluster_from_list "$c")"
    _cloc="${_cline%% *}"
    if [ -n "$_cline" ] && [ "$_cloc" = "$REGION" ]; then
      log "Resume: regional cluster $c exists in $REGION"
    else
      if [ -n "$_cline" ]; then
        log "Cluster $c exists only as zonal ($_cloc); creating the regional cluster the checker expects (zonal one is deleted after targets verify)"
      else
        log "Creating regional cluster $c in $REGION (nodes in $ZONE, 1 node)"
      fi
      run_capture gcloud container clusters create "$c" "${region_args[@]}" "${node_loc_args[@]}" "${num_nodes_args[@]}" --async --quiet
      if [ $CAP_RC -ne 0 ] && ! already_exists "$CAP_ERR$CAP_OUT"; then
        warn "Cluster create failed. stderr:"; echo "$CAP_ERR" >&2
        die "Cluster create failed: $c"
      fi
      [ $CAP_RC -ne 0 ] && log "Cluster $c already exists (create race); continuing"
    fi
  done

  # ----- Task 2: source, skaffold.yaml, Cloud Build images v1 -----
  cd "$HOME" || die "Cannot cd to home"
  if [ -d cloud-deploy-tutorials/.git ]; then
    log "Resume: cloud-deploy-tutorials already cloned"
    cd cloud-deploy-tutorials || die "Cannot cd cloud-deploy-tutorials"
    local head_sha
    head_sha="$(git rev-parse HEAD 2>/dev/null || true)"
    if [[ "$head_sha" != c3cae80* ]]; then
      run_capture git checkout c3cae80 --quiet
      head_sha="$(git rev-parse HEAD 2>/dev/null || true)"
      if [[ "$head_sha" != c3cae80* ]]; then
        warn "git checkout c3cae80 did not land (HEAD=${head_sha:-unknown}). stderr:"; echo "$CAP_ERR" >&2
        die "Source checkout is not at c3cae80; templates/Dockerfiles could differ from the lab version. Stash local changes or remove ~/cloud-deploy-tutorials and rerun."
      fi
      log "Source checkout verified at c3cae80 (HEAD=$head_sha)"
    fi
  else
    recover_partial_clone cloud-deploy-tutorials || die "Cannot move partial cloud-deploy-tutorials clone aside"
    log "Sparse-cloning cloud-deploy-tutorials (tutorials/base only)"
    run_capture_t 600 git clone --filter=blob:none --sparse https://github.com/GoogleCloudPlatform/cloud-deploy-tutorials.git
    if [ $CAP_RC -eq 0 ]; then
      cd cloud-deploy-tutorials || die "Cannot cd cloud-deploy-tutorials"
      git sparse-checkout set tutorials/base || warn "sparse-checkout set failed; falling back to full checkout"
      git checkout c3cae80 --quiet || die "git checkout c3cae80 failed"
    else
      warn "Sparse clone failed. stderr:"; echo "$CAP_ERR" >&2
      warn "Falling back to full clone"
      run_capture_t 600 git clone https://github.com/GoogleCloudPlatform/cloud-deploy-tutorials.git
      [ $CAP_RC -eq 0 ] || { warn "Full clone failed. stderr:"; echo "$CAP_ERR" >&2; die "git clone failed"; }
      cd cloud-deploy-tutorials || die "Cannot cd cloud-deploy-tutorials"
      git checkout c3cae80 --quiet || die "git checkout c3cae80 failed"
    fi
  fi
  cd tutorials/base || die "tutorials/base not found; lab source layout changed"
  log "Working directory: $(pwd)"
  for f in clouddeploy-config/skaffold.yaml.template clouddeploy-config/delivery-pipeline.yaml.template \
           clouddeploy-config/target-staging.yaml.template clouddeploy-config/target-prod.yaml.template \
           kubernetes-config/web-app-namespace.yaml web/leeroy-web/Dockerfile web/leeroy-app/Dockerfile web/leeroy-app/app.go; do
    [ -f "$f" ] || die "Required source file missing: $f (source layout changed)"
  done
  grep -q 'ENTRYPOINT' web/leeroy-web/Dockerfile && log "leeroy-web Dockerfile ENTRYPOINT preserved as shipped (not rewritten)"
  grep -q 'ENTRYPOINT' web/leeroy-app/Dockerfile && log "leeroy-app Dockerfile ENTRYPOINT preserved as shipped (not rewritten)"
  restore_pristine_appgo web/leeroy-app/app.go || die "Cannot restore pristine app.go before v1 builds"

  envsubst_checked clouddeploy-config/skaffold.yaml.template web/skaffold.yaml
  yaml_parse_test web/skaffold.yaml || die "web/skaffold.yaml failed parse test"
  log "web/skaffold.yaml (server-side rendering config; no local skaffold binary is run):"
  cat web/skaffold.yaml
  local artifacts
  artifacts="$(skaffold_artifact_images < web/skaffold.yaml)"
  log "Skaffold artifact images: $(printf '%s' "$artifacts" | tr '\n' ' ')"
  grep -qx "leeroy-web" <<<"$artifacts" || die "skaffold.yaml has no leeroy-web artifact; --images keys would not match"
  grep -qx "leeroy-app" <<<"$artifacts" || die "skaffold.yaml has no leeroy-app artifact; --images keys would not match"

  build_image "web/leeroy-web" "$REPO_PATH/leeroy-web:v1"
  build_image "web/leeroy-app" "$REPO_PATH/leeroy-app:v1"

  # ----- Task 3: pipeline + targets -----
  select_deploy_cmd

  cp clouddeploy-config/delivery-pipeline.yaml.template clouddeploy-config/delivery-pipeline.yaml || die "cp delivery-pipeline template failed"
  canonicalise_pipeline clouddeploy-config/delivery-pipeline.yaml || die "Pipeline canonicalisation failed"
  yaml_parse_test clouddeploy-config/delivery-pipeline.yaml || die "delivery-pipeline.yaml failed parse test"
  grep -qE '^\s*name:\s*web-app\s*$' clouddeploy-config/delivery-pipeline.yaml || die "delivery-pipeline.yaml metadata.name is not web-app"
  grep -q "targetId: cd-staging" clouddeploy-config/delivery-pipeline.yaml || die "delivery-pipeline.yaml missing cd-staging targetId"
  grep -q "targetId: cd-production" clouddeploy-config/delivery-pipeline.yaml || die "delivery-pipeline.yaml missing cd-production targetId"
  if grep -q "targetId: test" clouddeploy-config/delivery-pipeline.yaml; then die "delivery-pipeline.yaml still contains test target"; fi
  log "delivery-pipeline.yaml canonicalised and parse-tested"

  deploy_capture apply --file=clouddeploy-config/delivery-pipeline.yaml
  if [ $CAP_RC -ne 0 ]; then warn "Pipeline apply failed. stderr:"; echo "$CAP_ERR" >&2; die "Pipeline apply failed"; fi
  local pipe_attempt=0 pipe_start=$SECONDS
  while :; do
    pipe_attempt=$((pipe_attempt+1))
    if pipeline_readback_ok; then break; fi
    log "Pipeline read-back attempt $pipe_attempt/3 not matching yet (rc=$PIPELINE_RC stages=${PIPELINE_STAGES:-unknown}) elapsed=$((SECONDS-pipe_start))s"
    [ $pipe_attempt -ge 3 ] && break
    sleep 15
  done
  if [ $PIPELINE_RC -ne 0 ]; then warn "Pipeline read-back failed. stderr:"; echo "$PIPELINE_ERR" >&2; die "Pipeline web-app not found after apply"; fi
  local stages="$PIPELINE_STAGES" pipeline_json="$PIPELINE_JSON"
  log "Pipeline web-app stages read-back: $stages"
  if [ "$stages" != "cd-staging,cd-production" ]; then
    warn "Pipeline stage mismatch; raw describe payload follows:"; printf '%s\n' "$pipeline_json" | head -n 60 >&2
    die "Pipeline stages are '$stages', expected 'cd-staging,cd-production' (checker attribute)"
  fi
  log "Delivery pipeline web-app verified"

  poll_cluster cd-staging 900 || die "cd-staging not RUNNING"
  poll_cluster cd-production 900 || die "cd-production not RUNNING"

  local CTX_STAGING="" CTX_PROD="" LOC_STAGING="" LOC_PROD=""
  for c in cd-staging cd-production; do
    run_capture gcloud container clusters list --format=json
    if [ $CAP_RC -ne 0 ]; then warn "clusters list failed while resolving $c location. stderr:"; echo "$CAP_ERR" >&2; die "Cannot list clusters to resolve $c location (list failure is not 'cluster vanished')"; fi
    local line loc
    line="$(printf '%s' "$CAP_OUT" | cluster_from_list "$c")"
    if [ -z "$line" ]; then warn "Cluster $c absent from list output:"; printf '%s\n' "$CAP_OUT" | head -n 40 >&2; die "Cluster $c vanished from list"; fi
    loc="${line%% *}"
    log "Cluster $c location: $loc"
    if [ "$loc" != "$REGION" ]; then
      warn "Cluster $c resolved to location '$loc', not the regional $REGION the Task 3 checker expects. Clusters list:"
      printf '%s\n' "$CAP_OUT" | head -n 40 >&2
      die "Cluster $c is not regional ($loc != $REGION); rerun so the regional cluster is created/polled"
    fi
    if [[ "$loc" =~ -[a-z]$ ]]; then
      run_capture gcloud container clusters get-credentials "$c" --zone="$loc"
    else
      run_capture gcloud container clusters get-credentials "$c" --region="$loc"
    fi
    if [ $CAP_RC -ne 0 ]; then warn "get-credentials failed for $c. stderr:"; echo "$CAP_ERR" >&2; die "get-credentials failed: $c"; fi
    local ctx="gke_${PROJECT_ID}_${loc}_${c}"
    run_capture kubectl config get-contexts -o name
    if [ $CAP_RC -ne 0 ]; then warn "kubectl config get-contexts failed. stderr:"; echo "$CAP_ERR" >&2; die "Cannot list kubectl contexts"; fi
    if ! grep -qx "$ctx" <<<"$CAP_OUT"; then
      # gcloud context naming is stable today; if it ever changes, the
      # current context right after get-credentials is the robust route.
      local cur_ctx
      cur_ctx="$(kubectl config current-context </dev/null 2>/dev/null || true)"
      if [ -n "$cur_ctx" ] && grep -qx "$cur_ctx" <<<"$CAP_OUT"; then
        log "Constructed context $ctx not listed; using current context $cur_ctx after get-credentials"
        ctx="$cur_ctx"
      else
        printf '%s\n' "$CAP_OUT" >&2; die "kubectl context $ctx not found after get-credentials"
      fi
    fi
    if [ "$c" = "cd-staging" ]; then CTX_STAGING="$ctx"; LOC_STAGING="$loc"; else CTX_PROD="$ctx"; LOC_PROD="$loc"; fi
    run_capture kubectl --context "$ctx" --request-timeout=30s apply -f kubernetes-config/web-app-namespace.yaml
    if [ $CAP_RC -ne 0 ]; then warn "Namespace apply failed on $c. stderr:"; echo "$CAP_ERR" >&2; die "Namespace apply failed: $c"; fi
        local ns_start=$SECONDS ns_phase="" ns_shown=0
    while [ $((SECONDS - ns_start)) -lt 60 ]; do
      run_capture kubectl --context "$ctx" --request-timeout=30s get namespace web-app -o 'jsonpath={.status.phase}'
      if [ $CAP_RC -ne 0 ] && [ $ns_shown -eq 0 ]; then warn "kubectl get namespace failed on $c. stderr:"; echo "$CAP_ERR" >&2; ns_shown=1; fi
      ns_phase="$(printf '%s' "$CAP_OUT" | tr -d '[:space:]')"
      log "Namespace web-app on $c phase: ${ns_phase:-unknown} elapsed=$((SECONDS-ns_start))s"
      [ "$(norm_state "$ns_phase")" = "ACTIVE" ] && break
      sleep 5
    done
    [ "$(norm_state "$ns_phase")" = "ACTIVE" ] || die "Namespace web-app on $c is not Active after 60s (phase='${ns_phase:-empty}')"
  done

  # Record current target cluster paths BEFORE applying (fix9): if a target
  # still points at a zonal cluster, this run repoints it and old SUCCEEDED
  # rollouts must not be resumed on (see ensure_rollout).
  target_readback_ok cd-staging "projects/$PROJECT_ID/locations/$LOC_STAGING/clusters/cd-staging" any || true
  local _old_staging_cluster="$T_CLUSTER"
  target_readback_ok cd-production "projects/$PROJECT_ID/locations/$LOC_PROD/clusters/cd-production" true || true
  local _old_prod_cluster="$T_CLUSTER"
  if [ -n "$_old_staging_cluster" ] && [ "$_old_staging_cluster" != "projects/$PROJECT_ID/locations/$LOC_STAGING/clusters/cd-staging" ]; then
    REPOINTED_TARGETS[cd-staging]=1
    log "Target cd-staging currently points at $_old_staging_cluster; repointing to the regional cluster"
  fi
  if [ -n "$_old_prod_cluster" ] && [ "$_old_prod_cluster" != "projects/$PROJECT_ID/locations/$LOC_PROD/clusters/cd-production" ]; then
    REPOINTED_TARGETS[cd-production]=1
    log "Target cd-production currently points at $_old_prod_cluster; repointing to the regional cluster"
  fi

  envsubst_checked clouddeploy-config/target-staging.yaml.template clouddeploy-config/target-cd-staging.yaml
  envsubst_checked clouddeploy-config/target-prod.yaml.template clouddeploy-config/target-cd-production.yaml
  canonicalise_target clouddeploy-config/target-cd-staging.yaml cd-staging \
    "projects/$PROJECT_ID/locations/$LOC_STAGING/clusters/cd-staging" false || die "Target canonicalisation failed: cd-staging"
  canonicalise_target clouddeploy-config/target-cd-production.yaml cd-production \
    "projects/$PROJECT_ID/locations/$LOC_PROD/clusters/cd-production" true || die "Target canonicalisation failed: cd-production"
  yaml_parse_test clouddeploy-config/target-cd-staging.yaml || die "target-cd-staging.yaml failed parse test"
  yaml_parse_test clouddeploy-config/target-cd-production.yaml || die "target-cd-production.yaml failed parse test"
  cat clouddeploy-config/target-cd-staging.yaml
  deploy_capture apply --file=clouddeploy-config/target-cd-staging.yaml
  if [ $CAP_RC -ne 0 ]; then warn "Target apply failed cd-staging. stderr:"; echo "$CAP_ERR" >&2; die "Target apply failed: cd-staging"; fi
  deploy_capture apply --file=clouddeploy-config/target-cd-production.yaml
  if [ $CAP_RC -ne 0 ]; then warn "Target apply failed cd-production. stderr:"; echo "$CAP_ERR" >&2; die "Target apply failed: cd-production"; fi
  local t_attempt=0 t_start=$SECONDS
  while :; do
    t_attempt=$((t_attempt+1))
    if target_readback_ok cd-staging "projects/$PROJECT_ID/locations/$LOC_STAGING/clusters/cd-staging" any; then break; fi
    log "Target cd-staging read-back attempt $t_attempt/3 not matching yet (rc=$T_RC cluster=${T_CLUSTER:-unknown}) elapsed=$((SECONDS-t_start))s"
    [ $t_attempt -ge 3 ] && break
    sleep 15
  done
  if [ $T_RC -ne 0 ]; then warn "Target read-back failed cd-staging. stderr:"; echo "$T_ERR" >&2; die "Target cd-staging not found after apply"; fi
  log "Target cd-staging read-back: cluster=$T_CLUSTER requireApproval=$T_APPROVAL"
  if [ "$T_CLUSTER" != "projects/$PROJECT_ID/locations/$LOC_STAGING/clusters/cd-staging" ]; then
    warn "Target cd-staging cluster mismatch; raw describe payload follows:"; printf '%s\n' "$T_JSON" | head -n 40 >&2
    die "Target cd-staging cluster is '$T_CLUSTER', expected the runtime cd-staging cluster"
  fi
  t_attempt=0; t_start=$SECONDS
  while :; do
    t_attempt=$((t_attempt+1))
    if target_readback_ok cd-production "projects/$PROJECT_ID/locations/$LOC_PROD/clusters/cd-production" true; then break; fi
    log "Target cd-production read-back attempt $t_attempt/3 not matching yet (rc=$T_RC cluster=${T_CLUSTER:-unknown} requireApproval=${T_APPROVAL:-unknown}) elapsed=$((SECONDS-t_start))s"
    [ $t_attempt -ge 3 ] && break
    sleep 15
  done
  if [ $T_RC -ne 0 ]; then warn "Target read-back failed cd-production. stderr:"; echo "$T_ERR" >&2; die "Target cd-production not found after apply"; fi
  log "Target cd-production read-back: cluster=$T_CLUSTER requireApproval=$T_APPROVAL"
  if [ "$T_CLUSTER" != "projects/$PROJECT_ID/locations/$LOC_PROD/clusters/cd-production" ] || [ "$T_APPROVAL" != "true" ]; then
    warn "Target cd-production mismatch; raw describe payload follows:"; printf '%s\n' "$T_JSON" | head -n 40 >&2
  fi
  [ "$T_CLUSTER" = "projects/$PROJECT_ID/locations/$LOC_PROD/clusters/cd-production" ] || die "Target cd-production cluster is '$T_CLUSTER', expected the runtime cd-production cluster"
  [ "$T_APPROVAL" = "true" ] || die "Target cd-production requireApproval is '$T_APPROVAL'; Task 5 approval flow needs true"
  log "Targets cd-staging and cd-production verified (cluster + approval attributes enforced)"

  # Remove leftover same-name ZONAL clusters from earlier runs (fix9): the
  # lab state is exactly two regional clusters, and a zonal twin only
  # invites name-based lookups to land on the wrong cluster. Async and
  # non-fatal: the targets already point at the regional clusters.
  run_capture gcloud container clusters list --format=json
  if [ $CAP_RC -eq 0 ]; then
    local _zlist="$CAP_OUT"
    for c in cd-staging cd-production; do
      if printf '%s' "$_zlist" | python3 -c 'import json,sys; items=json.load(sys.stdin); items=items.get("clusters",[]) if isinstance(items,dict) else items; want=sys.argv[1]; zone=sys.argv[2]; sys.exit(0 if any(isinstance(i,dict) and str(i.get("name","")).rsplit("/",1)[-1]==want and str(i.get("location","") or i.get("zone",""))==zone for i in (items or [])) else 1)' "$c" "$ZONE" 2>/dev/null; then
        log "Deleting leftover zonal cluster $c in $ZONE (regional cluster in $REGION is the lab state)"
        run_capture gcloud container clusters delete "$c" --zone="$ZONE" --quiet --async
        if [ $CAP_RC -ne 0 ]; then warn "Zonal cluster delete failed for $c (continuing; regional targets are verified). stderr:"; echo "$CAP_ERR" >&2; fi
      fi
    done
  else
    warn "clusters list failed during zonal cleanup (continuing). stderr:"; echo "$CAP_ERR" >&2
  fi

  # Task 3 convergence: the pipeline Targets linkage updates
  # asynchronously after target apply. Poll it (bounded, non-fatal) so the
  # run prints the moment Task 3 state is fully converged, instead of the
  # user discovering a linkage lag at check time.
  local PIPELINE_TARGETS="" link_attempt=0 link_start=$SECONDS
  while :; do
    link_attempt=$((link_attempt+1))
    deploy_capture delivery-pipelines describe web-app --format=json
    if [ $CAP_RC -eq 0 ]; then
      PIPELINE_TARGETS="$(printf '%s' "$CAP_OUT" | pipeline_target_names)"
    else
      warn "Pipeline describe failed during linkage poll (attempt $link_attempt). stderr:"; echo "$CAP_ERR" >&2
    fi
    [ "$PIPELINE_TARGETS" = "cd-production,cd-staging" ] && break
    log "Pipeline target linkage attempt $link_attempt/12: linked=${PIPELINE_TARGETS:-none} elapsed=$((SECONDS-link_start))s"
    [ $link_attempt -ge 12 ] && break
    sleep 15
  done
  if [ "$PIPELINE_TARGETS" = "cd-production,cd-staging" ]; then
    log "Task 3 converged: regional targets verified and pipeline linkage shows both targets. Safe to Check Task 3 now; the script continues to Task 4."
  else
    warn "Pipeline linkage still shows '${PIPELINE_TARGETS:-none}' after $((SECONDS-link_start))s (non-fatal; linkage is eventually consistent and the targets themselves are verified regional). If a Task 3 check still fails at the pause, report the pipeline describe Targets array."
  fi

  # ----- Task 4: release web-app-001 to staging -----
  create_release web-app-001 v1

  # Task-state routing BEFORE the Task 4/5 verifies (fix6 C3): on a
  # rerun after Task 6, staging correctly serves :v2. The old order
  # verified staging against :v1 first and died there, so the Task 7
  # pause's own recovery path (rerun, press Enter) looped forever.
  local _l001 _s001 _t001 _l002 _s002 _t002 _state
  fetch_rollouts web-app-001
  if [ $ROLLOUTS_RC -ne 0 ]; then warn "rollouts list failed at task-state routing (web-app-001). stderr:"; echo "$ROLLOUTS_ERR" >&2; die "Cannot determine task state from a failed rollouts list; rerun (resume-safe)"; fi
  _l001="$(printf '%s\n' "$ROLLOUTS_RAW" | pick_rollout cd-staging)"
  _s001="$(printf '%s' "$_l001" | awk '{print $2}')"
  _t001="$(printf '%s' "$_l001" | awk '{print $3}')"
  fetch_rollouts web-app-002
  if [ $ROLLOUTS_RC -ne 0 ] && ! not_found "$ROLLOUTS_ERR $ROLLOUTS_RAW"; then warn "rollouts list failed at task-state routing (web-app-002). stderr:"; echo "$ROLLOUTS_ERR" >&2; die "Cannot determine task state from a failed rollouts list; rerun (resume-safe)"; fi
  _l002="$(printf '%s\n' "$ROLLOUTS_RAW" | pick_rollout cd-staging)"
  _s002="$(printf '%s' "$_l002" | awk '{print $2}')"
  _t002="$(printf '%s' "$_l002" | awk '{print $3}')"
  _state="$(task_state "$_s001" "$_t001" "$_s002" "$_t002")"
  log "Task-state routing: state=$_state (001 staging state=${_s001:-none} time=${_t001:-unknown}; 002 staging state=${_s002:-none} time=${_t002:-unknown})"
  if [ "$_state" = "rolled_back" ]; then
    log "Resume: rollback already completed (web-app-001 staging rollout newer than web-app-002); verifying final state instead of redoing Tasks 4-6"
    verify_deployment "$CTX_STAGING" v1 "cd-staging final state (rolled back)" web-app-001 || die "Final-state staging verification failed"
    verify_deployment "$CTX_PROD" v1 "cd-production final state" web-app-001 || die "Final-state production verification failed"
    log "GSP393 done ($VERSION_MARKER, resumed final state). Click 'Check my progress' for Task 7 / rollback verification."
    return 0
  fi

  if [ "$_state" = "task6_done" ]; then
    # Staging correctly serves :v2; verify prod on :v1 and staging on
    # :v2, then fall through to the Task 7 pause below.
    log "Resume: Task 6 already done (web-app-002 SUCCEEDED on cd-staging); staging expects :v2, routing to the Task 7 pause"
    ensure_rollout web-app-001 cd-production
    verify_deployment "$CTX_PROD" v1 "cd-production after web-app-001" web-app-001 || die "Production deployment verification failed for web-app-001"
    verify_deployment "$CTX_STAGING" v2 "cd-staging after web-app-002 (resumed)" web-app-002 || die "Staging deployment verification failed for web-app-002"
  else
    ensure_rollout web-app-001 cd-staging
    verify_deployment "$CTX_STAGING" v1 "cd-staging after web-app-001" web-app-001 || die "Staging deployment verification failed for web-app-001"

    # ----- Task 5: promote to production + approve -----
    ensure_rollout web-app-001 cd-production
    verify_deployment "$CTX_PROD" v1 "cd-production after web-app-001" web-app-001 || die "Production deployment verification failed for web-app-001"

    # ----- Task 6: v2 change, rebuild leeroy-app:v2, release web-app-002 -----
    local appgo="web/leeroy-app/app.go"
    canonicalise_appgo "$appgo" || die "app.go v2 canonicalisation failed"
    grep -n 'leeroooooy app v2' "$appgo" || die "app.go v2 text not verified"
    build_image "web/leeroy-app" "$REPO_PATH/leeroy-app:v2"
    create_release web-app-002 v2
    ensure_rollout web-app-002 cd-staging
    verify_deployment "$CTX_STAGING" v2 "cd-staging after web-app-002" web-app-002 || die "Staging deployment verification failed for web-app-002"
  fi

  # Leftover zonal clusters were deleted async after target verify;
  # confirm they are actually gone before the pause so the state the
  # checker sees at Check Tasks 1-6 is exactly two regional clusters
  # (a same-name zonal twin can win name-based lookups). Bounded and
  # non-fatal: targets already point at the regional clusters.
  local z_start=$SECONDS z_left=""
  while [ $((SECONDS - z_start)) -lt 240 ]; do
    run_capture gcloud container clusters list --format=json
    if [ $CAP_RC -ne 0 ]; then
      warn "clusters list failed during zonal-absence poll (continuing). stderr:"; echo "$CAP_ERR" >&2
      break
    fi
    z_left="$(printf '%s' "$CAP_OUT" | zonal_leftovers "$ZONE")"
    [ -z "$z_left" ] && break
    log "Zonal cluster(s) still deleting: $z_left elapsed=$((SECONDS-z_start))s"
    sleep 15
  done
  if [ -z "$z_left" ]; then
    log "Cluster state clean: no zonal cd-* clusters remain in $ZONE"
  else
    warn "Zonal cluster(s) $z_left still present after $((SECONDS-z_start))s (non-fatal; targets point regional). If Task 3 still fails at the pause, delete them, wait for the list to show only the two regional clusters, and recheck."
  fi

  # ----- Task 7: rollback staging to web-app-001 -----
  fetch_rollouts web-app-001
  if [ $ROLLOUTS_RC -ne 0 ]; then warn "rollouts list failed at Task 7 resume check (web-app-001). stderr:"; echo "$ROLLOUTS_ERR" >&2; die "Cannot determine rollback state from a failed rollouts list; rerun (resume-safe)"; fi
  local line001 name001 state001 time001 line002 time002
  line001="$(printf '%s\n' "$ROLLOUTS_RAW" | pick_rollout cd-staging)"
  name001="$(printf '%s' "$line001" | awk '{print $1}')"
  state001="$(printf '%s' "$line001" | awk '{print $2}')"
  time001="$(printf '%s' "$line001" | awk '{print $3}')"
  fetch_rollouts web-app-002
  if [ $ROLLOUTS_RC -ne 0 ] && ! not_found "$ROLLOUTS_ERR $ROLLOUTS_RAW"; then warn "rollouts list failed at Task 7 resume check (web-app-002). stderr:"; echo "$ROLLOUTS_ERR" >&2; die "Cannot determine rollback state from a failed rollouts list; rerun (resume-safe)"; fi
  line002="$(printf '%s\n' "$ROLLOUTS_RAW" | pick_rollout cd-staging)"
  time002="$(printf '%s' "$line002" | awk '{print $3}')"
  log "Rollback resume check: latest web-app-001 staging rollout=$name001 state=${state001:-none} time=${time001:-unknown}; latest web-app-002 staging time=${time002:-unknown}"
  if rollback_already_done "$time001" "$state001" "$time002"; then
    log "Resume: cd-staging already rolled back to web-app-001 (newer SUCCEEDED rollout); skipping pause and rollback"
  else
    echo
    log "PAUSE before rollback: click 'Check my progress' for Tasks 1-6 now (Task 6 needs v2 on staging)."
    local _pause=""
    if ! read -r -p "After checking Tasks 1-6, press Enter to roll cd-staging back to web-app-001: " _pause; then
      die "EOF at rollback pause. Rollback NOT performed. Check Tasks 1-6, then rerun and press Enter."
    fi
    log "Rolling back cd-staging to web-app-001 (creates a new rollout of the previous release; no rebuild)"
    deploy_capture targets rollback cd-staging --delivery-pipeline=web-app "${ROLLBACK_RELEASE_ARGS[@]}" --quiet
    if [ $CAP_RC -ne 0 ]; then warn "Rollback failed. stderr:"; echo "$CAP_ERR" >&2; die "Rollback failed"; fi
    local rc=0
    poll_rollout web-app-001 cd-staging 1200 "$name001" || rc=$?
    if [ $rc -eq 2 ]; then
      fetch_rollouts web-app-001
      local rb_name
      rb_name="$(printf '%s\n' "$ROLLOUTS_RAW" | pick_rollout cd-staging "$name001" | awk '{print $1}')"
      [ -n "$rb_name" ] || die "Rollback rollout PENDING_APPROVAL but name not found"
      approve_rollout "$rb_name" web-app-001 || die "Rollback rollout approve failed"
      poll_rollout web-app-001 cd-staging 1200 "$name001" || die "Rollback rollout did not succeed after approval"
    elif [ $rc -ne 0 ]; then
      die "Rollback rollout did not succeed"
    fi
  fi
  verify_deployment "$CTX_STAGING" v1 "cd-staging after rollback" web-app-001 || die "Staging deployment verification failed after rollback"

  log "GSP393 done ($VERSION_MARKER). Click 'Check my progress' for Task 7 / rollback verification."
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
