#!/bin/bash
# GSP393 Implement CI/CD Pipelines on Google Cloud: Challenge Lab
# VERSION: fix5-2026-12-18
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
set -uo pipefail

VERSION_MARKER="fix5-2026-12-18"
log()  { echo "[gsp393] $*"; }
warn() { echo "[gsp393][WARN] $*" >&2; }
die()  { echo "[gsp393][ERROR] $*" >&2; exit 1; }

# Capture globals for run_capture. Helpers that set globals are ALWAYS called
# plainly (never inside $(...)): command substitution runs in a subshell, so
# globals set there never reach the caller and set -u kills the script.
CAP_OUT=""; CAP_ERR=""; CAP_RC=0
run_capture() { # command...  (plain call only; sets CAP_OUT/CAP_ERR/CAP_RC)
  local of ef
  of="$(mktemp)"; ef="$(mktemp)"
  "$@" >"$of" 2>"$ef"; CAP_RC=$?
  CAP_OUT="$(cat "$of")"; CAP_ERR="$(cat "$ef")"
  rm -f "$of" "$ef"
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
  "$@" --help >"$of" 2>"$ef" || true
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
import csv, io, os, sys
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
    key = (1 if ctime else 0, ctime, prio(state), idx)
    if best is None or key > best[0]:
        best = (key, name, state, ctime)
if best:
    print(best[1], best[2], best[3])
PYEOF
}

# cluster_from_list NAME: stdin = gcloud container clusters list --format=json.
# Prints "location STATUS" or nothing when absent. Matches short and full names.
cluster_from_list() {
  local _data; _data="$(cat)"
  _DATA="$_data" python3 - "$1" <<'PYEOF'
import json, os, sys
want = sys.argv[1]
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
for it in items:
    if not isinstance(it, dict):
        continue
    name = str(it.get("name", ""))
    if name == want or name.rsplit("/", 1)[-1] == want:
        loc = str(it.get("location", "") or it.get("zone", ""))
        print(loc, str(it.get("status", "")).strip().upper())
        break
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
    tags = [p.strip() for p in parts[1:]]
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
cluster = str(((d.get("gke") or {}).get("cluster")) or "")
ra = d.get("requireApproval")
ra_s = "absent" if ra is None else ("true" if ra else "false")
print(cluster, ra_s)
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
    replicas = spec.get("replicas", 1)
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

# release_images_ok APP_TAG: stdin = releases describe --format=json.
# Exit 0 expected images present; 1 present-but-wrong; 2 no parseable
# buildArtifacts (parser failure: caller warns and relies on later gates).
release_images_ok() {
  local _data; _data="$(cat)"
  _DATA="$_data" python3 - "$1" <<'PYEOF'
import json, os, sys
app_tag = sys.argv[1]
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
pairs = []
for a in arts:
    if isinstance(a, dict):
        img = str(a.get("image", ""))
        tag = str(a.get("tag", ""))
        base = img.rsplit("/", 1)[-1].split(":")[0].split("@")[0]
        if tag:
            pairs.append((base, tag))
        elif ":" in img.rsplit("/", 1)[-1]:
            pairs.append((base, img.rsplit(":", 1)[-1]))
print("release buildArtifacts:", pairs)
ok = ("leeroy-web", "v1") in pairs and ("leeroy-app", app_tag) in pairs
sys.exit(0 if ok else 1)
PYEOF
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
rollback_already_done() {
  [ "$(norm_state "${2:-}")" = "SUCCEEDED" ] && [ -n "${1:-}" ] && [ -n "${3:-}" ] && [[ "$1" > "$3" ]]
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
yaml.safe_load(open(sys.argv[1]))
print("yaml-parse ok (PyYAML)")
PYEOF
  else
    grep -q '^apiVersion:' "$f" && grep -q '^kind:' "$f" || { echo "yaml-parse FAILED (structural: apiVersion/kind missing)"; return 1; }
    if grep -Pq '\t' "$f"; then echo "yaml-parse FAILED (structural: tab indentation)"; return 1; fi
    echo "yaml-parse ok (structural fallback; PyYAML unavailable)"
  fi
}

envsubst_checked() { # template out
  local tmpl="$1" out="$2"
  command -v envsubst >/dev/null 2>&1 || die "envsubst not found; install gettext or run in Cloud Shell."
  [ -f "$tmpl" ] || die "Template missing: $tmpl (source layout changed)"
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
import re, sys
p = sys.argv[1]
lines = open(p).read().splitlines()
out, i = [], 0
stage_re = re.compile(r"^(\s*)-\s*targetId:\s*(\S+)\s*$")
rename = {"staging": "cd-staging", "prod": "cd-production"}
while i < len(lines):
    m = stage_re.match(lines[i])
    if m:
        indent, val = m.group(1), m.group(2)
        # collect this stage block: following lines indented deeper than '-'
        j = i + 1
        while j < len(lines):
            ln = lines[j]
            if ln.strip() and (len(ln) - len(ln.lstrip())) <= len(indent):
                break
            j += 1
        if val == "test":
            i = j
            continue
        out.append(f"{indent}- targetId: {rename.get(val, val)}")
        out.extend(lines[i + 1:j])
        i = j
        continue
    out.append(lines[i])
    i += 1
open(p, "w").write("\n".join(out) + "\n")
print("pipeline canonicalised")
PYEOF
}

# canonicalise_target FILE NAME CLUSTER_PATH REQUIRE_APPROVAL(true|false):
# replaces the metadata name value wholesale (sed s/staging/cd-staging/ turns
# an existing cd-staging into cd-cd-staging), pins the GKE cluster path to the
# runtime cluster location, and sets requireApproval explicitly.
canonicalise_target() {
  python3 - "$1" "$2" "$3" "$4" <<'PYEOF'
import re, sys
p, name, cluster, approval = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
lines = open(p).read().splitlines()
done_name = done_cluster = done_approval = False
out = []
for ln in lines:
    m = re.match(r"^(\s*)name:\s*\S+\s*$", ln)
    if m and not done_name:
        out.append(f"{m.group(1)}name: {name}"); done_name = True; continue
    m = re.match(r"^(\s*)cluster:\s*\S+\s*$", ln)
    if m and not done_cluster:
        out.append(f"{m.group(1)}cluster: {cluster}"); done_cluster = True; continue
    m = re.match(r"^(\s*)requireApproval:\s*\S+\s*$", ln)
    if m and not done_approval:
        out.append(f"{m.group(1)}requireApproval: {approval}"); done_approval = True; continue
    out.append(ln)
if not done_name:
    sys.exit("metadata name line not found")
if not done_cluster:
    sys.exit("gke cluster line not found")
if not done_approval:
    out.append(f"requireApproval: {approval}")
open(p, "w").write("\n".join(out) + "\n")
print(f"target canonicalised: name={name} cluster={cluster} requireApproval={approval}")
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
hits = [i for i, l in enumerate(lines) if "Fprintf" in l and "leeroooooy app" in l]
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
  n="$(grep -c 'fmt.Fprintf(w, "leeroooooy app v2!!\\n")' "$1" 2>/dev/null || true)"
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
  local api="$1" rc=0
  api_enabled "$api" || rc=$?
  if [ $rc -eq 0 ]; then log "API already enabled: $api"; return 0; fi
  if [ $rc -eq 2 ]; then warn "services list failed for $api check. stderr:"; echo "$CAP_ERR" >&2; fi
  log "Enabling API: $api"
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
    sleep 10
  done
  warn "IAM read-back: $role -> $member not visible after ${timeout}s"
  return 1
}

ensure_role() { # member role fatal(0/1)
  local member="$1" role="$2" fatal="${3:-0}"
  run_capture gcloud projects get-iam-policy "$PROJECT_ID" --format=json
  if [ $CAP_RC -eq 0 ] && printf '%s' "$CAP_OUT" | iam_has_role "$member" "$role"; then
    log "IAM ok (already bound): $role -> $member"
    return 0
  fi
  if [ $CAP_RC -ne 0 ]; then warn "get-iam-policy failed while checking $role. stderr:"; echo "$CAP_ERR" >&2; fi
  grant_role "$member" "$role" || true
  if poll_iam_role "$member" "$role" 120; then return 0; fi
  if [ "$fatal" = "1" ]; then
    die "Required IAM binding missing and could not be added: $role -> $member. Cloud Deploy execution would fail later; fix IAM and rerun."
  fi
  warn "Continuing without confirmed $role -> $member (build/deploy steps will surface any real denial)."
}

# ---------- Cloud Deploy CLI selection + flag routes ----------
DEPLOY=(); DEPLOY_REGION_ARGS=(); ROLLBACK_RELEASE_ARGS=(); PROMOTE_TO_TARGET=0; ROLLOUTS_CREATE=0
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
  gcloud config set deploy/region "$REGION" >/dev/null 2>&1 || warn "Could not set deploy/region (explicit --region flags still used where supported)"
  # DEPLOY_REGION_ARGS is applied to EVERY deploy subcommand (apply,
  # describe, rollouts list/approve, promote, rollback, delete), so sampling
  # releases create alone assumes a flag variant the other subcommands may
  # not share (GSP399 scope-flag lesson). Require --region on three
  # representative subcommands; otherwise use the deploy/region config
  # route set above, which every subcommand honours.
  local h_create h_list h_apply region_ok=1 region_missing=""
  h_create="$(cmd_help "${DEPLOY[@]}" releases create)"
  h_list="$(cmd_help "${DEPLOY[@]}" rollouts list)"
  h_apply="$(cmd_help "${DEPLOY[@]}" apply)"
  help_has_flag "$h_create" "--region" || { region_ok=0; region_missing="$region_missing releases-create"; }
  help_has_flag "$h_list" "--region" || { region_ok=0; region_missing="$region_missing rollouts-list"; }
  help_has_flag "$h_apply" "--region" || { region_ok=0; region_missing="$region_missing apply"; }
  if [ $region_ok -eq 1 ]; then
    DEPLOY_REGION_ARGS=(--region="$REGION"); log "Deploy flag route: explicit --region=$REGION (verified on releases create + rollouts list + apply)"
  else
    DEPLOY_REGION_ARGS=(); log "Deploy flag route: --region missing on:$region_missing; relying on deploy/region config for all subcommands"
  fi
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
  run_capture "${DEPLOY[@]}" rollouts list --delivery-pipeline=web-app --release="$1" \
    "${DEPLOY_REGION_ARGS[@]}" --format='csv[no-heading](name,targetId,state,createTime)'
  ROLLOUTS_RAW="$CAP_OUT"; ROLLOUTS_ERR="$CAP_ERR"; ROLLOUTS_RC=$CAP_RC
}

# poll_rollout RELEASE TARGET TIMEOUT [EXCLUDE_NAME]
# returns 0 SUCCEEDED, 2 PENDING_APPROVAL, 1 failed/timeout.
poll_rollout() {
  local release="$1" target="$2" timeout="${3:-1200}" exclude="${4:-}"
  local start=$SECONDS shown=0 raw_shown=0 line name state ctime corrected=0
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
            create_new_rollout "$release" "$target" || warn "Mid-poll rollout creation failed; continuing to poll for an externally created rollout"
          else
            warn "Release $release render not SUCCEEDED (rc=$rrc); no rollout can appear until render succeeds"
          fi
        fi
      else
        name="$(printf '%s' "$line" | awk '{print $1}')"
        state="$(printf '%s' "$line" | awk '{print $2}')"
        ctime="$(printf '%s' "$line" | awk '{print $3}')"
        log "Rollout $release->$target: $name state=$(norm_state "$state") createTime=${ctime:-unknown} elapsed=$((SECONDS-start))s"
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
  "${DEPLOY[@]}" rollouts list --delivery-pipeline=web-app --release="$release" "${DEPLOY_REGION_ARGS[@]}" 2>&1 | head -n 30 || true
  [ -n "${name:-}" ] && "${DEPLOY[@]}" rollouts describe "$name" --delivery-pipeline=web-app --release="$release" "${DEPLOY_REGION_ARGS[@]}" 2>&1 | head -n 80 || true
  return 1
}

approve_rollout() { # rollout_name release
  local name="$1" rel="$2"
  log "Approving rollout $name (release $rel)"
  run_capture "${DEPLOY[@]}" rollouts approve "$name" --delivery-pipeline=web-app --release="$rel" "${DEPLOY_REGION_ARGS[@]}" --quiet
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
create_new_rollout() { # release target
  local rel="$1" target="$2" rid
  if [ $ROLLOUTS_CREATE -eq 1 ]; then
    rid="retry-$(date +%s)"
    log "Creating new rollout $rid: $rel -> $target"
    run_capture "${DEPLOY[@]}" rollouts create "$rid" --delivery-pipeline=web-app --release="$rel" \
      --to-target="$target" "${DEPLOY_REGION_ARGS[@]}"
    if [ $CAP_RC -eq 0 ]; then return 0; fi
    warn "rollouts create failed (rc=$CAP_RC). stderr:"; echo "$CAP_ERR" >&2
    if already_exists "$CAP_ERR"; then
      rid="retry-$(date +%s)-b"
      run_capture "${DEPLOY[@]}" rollouts create "$rid" --delivery-pipeline=web-app --release="$rel" \
        --to-target="$target" "${DEPLOY_REGION_ARGS[@]}"
      [ $CAP_RC -eq 0 ] && return 0
      warn "rollouts create retry failed. stderr:"; echo "$CAP_ERR" >&2
    fi
    log "Falling back to releases promote for $rel -> $target"
  fi
  if [ $PROMOTE_TO_TARGET -eq 1 ]; then
    run_capture "${DEPLOY[@]}" releases promote --delivery-pipeline=web-app --release="$rel" \
      --to-target="$target" "${DEPLOY_REGION_ARGS[@]}" --quiet
  elif [ "$target" = "cd-production" ]; then
    # Bare promote advances to the NEXT pipeline target: correct only for
    # staging -> production. For a staging retry it would deploy to prod.
    run_capture "${DEPLOY[@]}" releases promote --delivery-pipeline=web-app --release="$rel" \
      "${DEPLOY_REGION_ARGS[@]}" --quiet
  else
    warn "No rollouts-create or promote --to-target route for $rel -> $target; bare promote would wrongly advance to cd-production."
    return 1
  fi
  if [ $CAP_RC -eq 0 ]; then log "Promote ok: $rel -> $target"; return 0; fi
  warn "Promote failed. stderr:"; echo "$CAP_ERR" >&2
  return 1
}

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
      log "Resume: $rel already SUCCEEDED on $target ($name)"
      return 0 ;;
    approval)
      approve_rollout "$name" "$rel" || die "Approve failed for $rel->$target"
      approvals=$((approvals+1)) ;;
    active)
      if [ -n "$name" ]; then log "Resume: $rel->$target rollout $name active (state=$state); polling"
      else log "No rollout yet for $rel->$target; creating one"; create_new_rollout "$rel" "$target" || die "Could not create rollout $rel->$target"; fi ;;
    fail)
      warn "Previous rollout $name for $rel->$target failed (state=$state); creating a fresh rollout"
      create_new_rollout "$rel" "$target" || die "Could not re-create rollout $rel->$target" ;;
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
  local rel="$1" timeout="${2:-300}" start=$SECONDS shown=0 state json_out=""
  while [ $((SECONDS - start)) -lt "$timeout" ]; do
    run_capture "${DEPLOY[@]}" releases describe "$rel" --delivery-pipeline=web-app "${DEPLOY_REGION_ARGS[@]}" --format=json
    if [ $CAP_RC -ne 0 ]; then
      if arg_error "$CAP_ERR"; then warn "releases describe argument error. stderr:"; echo "$CAP_ERR" >&2; return 1; fi
      if [ $shown -eq 0 ]; then warn "releases describe failed. stderr:"; echo "$CAP_ERR" >&2; shown=1; fi
    else
      json_out="$CAP_OUT"
      state="$(printf '%s' "$CAP_OUT" | release_render_state)"
      if [ -z "$state" ]; then
        # Empty parse = parser failure, not a verdict: retry the named field.
        run_capture "${DEPLOY[@]}" releases describe "$rel" --delivery-pipeline=web-app "${DEPLOY_REGION_ARGS[@]}" --format='value(renderState)'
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
        # renderState absent in this API shape: rendered target artifacts
        # are the observable proof rendering finished.
        run_capture "${DEPLOY[@]}" releases describe "$rel" --delivery-pipeline=web-app "${DEPLOY_REGION_ARGS[@]}" --format=json
        if [ $CAP_RC -eq 0 ] && printf '%s' "$CAP_OUT" | python3 -c 'import json,sys; d=json.load(sys.stdin); d=d[0] if isinstance(d,list) and d and isinstance(d[0],dict) else d; sys.exit(0 if isinstance(d,dict) and (d.get("targetArtifacts") or d.get("buildArtifacts")) else 1)' 2>/dev/null; then
          log "Release $rel: renderState field absent but target/build artifacts present; treating render as SUCCEEDED"
          return 0
        fi
      fi
    fi
    sleep 15
  done
  return 1
}

create_release() { # release leeroy_app_tag
  local rel="$1" app_tag="$2" rc=0 recreated=0
  while :; do
    run_capture "${DEPLOY[@]}" releases describe "$rel" --delivery-pipeline=web-app "${DEPLOY_REGION_ARGS[@]}" --format=json
    if [ $CAP_RC -eq 0 ]; then
      log "Resume: release $rel already exists"
    elif not_found "$CAP_ERR $CAP_OUT"; then
      log "Creating release $rel (leeroy-web:v1, leeroy-app:$app_tag)"
      run_capture "${DEPLOY[@]}" releases create "$rel" --delivery-pipeline=web-app "${DEPLOY_REGION_ARGS[@]}" \
        --source=web/ --images="leeroy-web=$REPO_PATH/leeroy-web:v1,leeroy-app=$REPO_PATH/leeroy-app:$app_tag"
      if [ $CAP_RC -ne 0 ] && ! already_exists "$CAP_ERR"; then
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
      run_capture "${DEPLOY[@]}" releases describe "$rel" --delivery-pipeline=web-app "${DEPLOY_REGION_ARGS[@]}" --format=json
      local irc=0
      printf '%s' "$CAP_OUT" | release_images_ok "$app_tag" || irc=$?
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
          run_capture "${DEPLOY[@]}" releases delete "$rel" --delivery-pipeline=web-app "${DEPLOY_REGION_ARGS[@]}" --quiet
          if [ $CAP_RC -ne 0 ]; then warn "releases delete failed. stderr:"; echo "$CAP_ERR" >&2; die "Release $rel has wrong images and delete failed"; fi
          recreated=1
          continue
        fi
      fi
      die "Release $rel has wrong images and could not be recreated; delete it manually and rerun"
    fi
    if [ $rc -eq 3 ] && [ $recreated -eq 0 ]; then
      warn "Release $rel render FAILED. Diagnostics:"
      "${DEPLOY[@]}" releases describe "$rel" --delivery-pipeline=web-app "${DEPLOY_REGION_ARGS[@]}" 2>&1 | head -n 80 || true
      local h
      h="$(cmd_help "${DEPLOY[@]}" releases delete)"
      if help_has_word "$h" "Usage" && help_has_flag "$h" "--delivery-pipeline"; then
        log "Deleting render-failed release $rel and recreating once..."
        run_capture "${DEPLOY[@]}" releases delete "$rel" --delivery-pipeline=web-app "${DEPLOY_REGION_ARGS[@]}" --quiet
        if [ $CAP_RC -ne 0 ]; then warn "releases delete failed. stderr:"; echo "$CAP_ERR" >&2; die "Release $rel render FAILED and delete failed"; fi
        recreated=1
        continue
      fi
      die "Release $rel render FAILED and this CLI has no releases delete; fix the render error above and rerun."
    fi
    die "Release $rel render did not succeed (rc=$rc)"
  done
}

# ---------- Artifact Registry images + Cloud Build ----------
image_tag_exists() { # full ref -> 0 when the exact tag exists in the registry
  local ref="$1" name tag
  name="${ref%:*}"; name="${name##*/}"; tag="${ref##*:}"
  run_capture gcloud artifacts docker tags list "$REPO_PATH/$name" --format='value(tag)'
  if [ $CAP_RC -eq 0 ]; then
    grep -qx "$tag" <<<"$CAP_OUT" && return 0
    return 1
  fi
  if not_found "$CAP_ERR $CAP_OUT"; then return 1; fi
  warn "artifacts docker tags list failed for $name. stderr:"; echo "$CAP_ERR" >&2
  run_capture gcloud artifacts docker images list "$REPO_PATH" --format='value(package,tags)'
  if [ $CAP_RC -eq 0 ]; then
    printf '%s\n' "$CAP_OUT" | parse_tags_value "$name" "$tag" && return 0
    return 1
  fi
  warn "artifacts docker images list fallback failed. stderr:"; echo "$CAP_ERR" >&2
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
      run_capture gcloud builds submit "$ctx" --tag="$ref"
      if [ $CAP_RC -ne 0 ]; then warn "Sync submit failed. stderr:"; echo "$CAP_ERR" >&2; die "Cloud Build submit failed for $ref"; fi
      image_tag_exists "$ref" || die "Build reported success but $ref is not in Artifact Registry (phantom success gate)"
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
  image_tag_exists "$ref" || die "Build $id SUCCESS but $ref missing from Artifact Registry (phantom success gate)"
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

verify_deployment() { # context expected_app_tag label
  local ctx="$1" app_tag="$2" label="$3" start=$SECONDS rc corrective=0 verdict pod_verdict
  local web_digest app_digest crash_strikes=0 reasons
  web_digest="$(resolve_image_digest "$REPO_PATH/leeroy-web:v1")"
  app_digest="$(resolve_image_digest "$REPO_PATH/leeroy-app:$app_tag")"
  log "Expected digests ($label): leeroy-web:v1=${web_digest:-unresolved} leeroy-app:$app_tag=${app_digest:-unresolved}"
  [ -n "$web_digest" ] && [ -n "$app_digest" ] || warn "Digest unresolved for at least one image; tag matching still enforced, digest-pinned renders may need the live digest shape checked"
  while [ $((SECONDS - start)) -lt 300 ]; do
    run_capture kubectl --context "$ctx" get deployments -n web-app -o json
    if [ $CAP_RC -ne 0 ]; then
      warn "kubectl get deployments failed ($label). stderr:"; echo "$CAP_ERR" >&2
    else
      rc=0
      verdict="$(printf '%s' "$CAP_OUT" | deployment_check "$app_tag" "$web_digest" "$app_digest")" || rc=$?
      log "Deployment check $label (app=:$app_tag) rc=$rc elapsed=$((SECONDS-start))s: $verdict"
      if [ $rc -eq 0 ]; then
        run_capture kubectl --context "$ctx" get pods -n web-app -o json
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
        warn "Deployment fully rolled out with wrong images on $label; this will not self-heal. Diagnostics:"
        kubectl --context "$ctx" get pods -n web-app -o wide 2>&1 | head -n 20 || true
        return 1
      fi
    fi
    # Mid-poll diagnosis + correction (never passive for the full budget).
    run_capture kubectl --context "$ctx" get pods -n web-app -o json
    if [ $CAP_RC -eq 0 ]; then
      reasons="$(printf '%s' "$CAP_OUT" | pod_waiting_reasons)"
      if grep -qx 'CrashLoopBackOff' <<<"$reasons"; then
        crash_strikes=$((crash_strikes+1))
        log "CrashLoopBackOff seen ($label) strikes=$crash_strikes elapsed=$((SECONDS-start))s"
        if [ $crash_strikes -ge 3 ]; then
          warn "Pods crash-looping on $label for $crash_strikes consecutive polls; failing fast with logs:"
          kubectl --context "$ctx" get pods -n web-app 2>&1 | head -n 20 || true
          kubectl --context "$ctx" logs -n web-app -l app=leeroy-app --tail=50 2>&1 | tail -n 50 || true
          kubectl --context "$ctx" get events -n web-app --sort-by=.lastTimestamp 2>&1 | tail -n 20 || true
          return 1
        fi
      else
        crash_strikes=0
      fi
      if [ $corrective -eq 0 ] && [ $((SECONDS-start)) -ge 120 ]; then
        corrective=1
        log "Corrective check after 120s: rollout status + pod states ($label)"
        kubectl --context "$ctx" rollout status deployment/leeroy-app -n web-app --timeout=30s 2>&1 | tail -n 5 || true
        kubectl --context "$ctx" get pods -n web-app 2>&1 | head -n 20 || true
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
          kubectl --context "$ctx" delete pods -n web-app --all --wait=false 2>&1 | head -n 10 || true
          log "Pods recycled; deployment will recreate them and retry the pull"
        fi
      fi
    fi
    sleep 15
  done
  warn "Deployment on $label not ready with app=:$app_tag in 300s. Diagnostics:"
  kubectl --context "$ctx" get pods -n web-app -o wide 2>&1 | head -n 20 || true
  kubectl --context "$ctx" get events -n web-app --sort-by=.lastTimestamp 2>&1 | tail -n 20 || true
  return 1
}

# ---------- main ----------
main() {
  log "GSP393 script $VERSION_MARKER"
  log "Live watch items: (1) images go to Artifact Registry ($REGION-docker.pkg.dev style path), not gcr.io - if your lab text names gcr.io, stop and report; (2) Cloud Build bucket location is read back and printed - a checker expecting a different location will be visible there; (3) Task 7 rollback targets cd-staging only, per lab text (QA bug in the staging release); (4) deploy CLI track and flag routes are detected at runtime and printed; (5) deployment gates accept tag-or-digest image matches and print resolved digests - if a digest prints 'unresolved', the tag gate still applies and the digest shape is the live item to report."
  detect_project
  detect_region_zone
  REPO_PATH="$REGION-docker.pkg.dev/$PROJECT_ID/cicd-challenge"
  export REPO_PATH
  HASH_STATE_FILE="$HOME/.gsp393-build-hashes"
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
    if [ $CAP_RC -eq 0 ] || already_exists "$CAP_ERR"; then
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
    if [ $CAP_RC -ne 0 ] && ! already_exists "$CAP_ERR"; then
      warn "Repo create failed. stderr:"; echo "$CAP_ERR" >&2
      die "Artifact Registry repo create failed"
    fi
  fi
  run_capture gcloud artifacts repositories describe cicd-challenge --location="$REGION" --format=json
  [ $CAP_RC -eq 0 ] || { warn "Repo read-back failed. stderr:"; echo "$CAP_ERR" >&2; die "Artifact Registry repo cicd-challenge not readable after create"; }
  local repo_fmt repo_loc repo_attrs_line repo_json=""
  repo_json="$CAP_OUT"
  repo_attrs_line="$(printf '%s' "$CAP_OUT" | repo_attrs)"
  repo_fmt="${repo_attrs_line%% *}"; repo_loc="${repo_attrs_line##* }"
  [ "$repo_loc" = "$repo_attrs_line" ] && repo_loc=""
  log "Repo read-back: format=${repo_fmt:-unknown} location=${repo_loc:-unknown}"
  if [ "$(norm_state "$repo_fmt")" != "DOCKER" ] || [ "$repo_loc" != "$REGION" ]; then
    warn "Repo read-back mismatch; raw describe payload follows:"; printf '%s\n' "$repo_json" | head -n 40 >&2
  fi
  [ "$(norm_state "$repo_fmt")" = "DOCKER" ] || die "Repo cicd-challenge format is '${repo_fmt:-unknown}', checker/builds need DOCKER"
  [ "$repo_loc" = "$REGION" ] || die "Repo cicd-challenge location is '${repo_loc:-unknown}', expected $REGION (repo path $REPO_PATH would be wrong)"

  local cluster_help num_nodes_args=()
  cluster_help="$(cmd_help gcloud container clusters create)"
  if help_has_flag "$cluster_help" "--num-nodes"; then num_nodes_args=(--num-nodes=1); else log "clusters create has no --num-nodes; using default node count"; fi
  for c in cd-staging cd-production; do
    run_capture gcloud container clusters list --format=json
    [ $CAP_RC -eq 0 ] || { warn "clusters list failed. stderr:"; echo "$CAP_ERR" >&2; die "Cannot list clusters"; }
    if [ -n "$(printf '%s' "$CAP_OUT" | cluster_from_list "$c")" ]; then
      log "Resume: cluster $c exists"
    else
      log "Creating cluster $c (single zone, 1 node)"
      run_capture gcloud container clusters create "$c" --zone="$ZONE" "${num_nodes_args[@]}" --async --quiet
      if [ $CAP_RC -ne 0 ] && ! already_exists "$CAP_ERR"; then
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
    log "Sparse-cloning cloud-deploy-tutorials (tutorials/base only)"
    run_capture git clone --filter=blob:none --sparse https://github.com/GoogleCloudPlatform/cloud-deploy-tutorials.git
    if [ $CAP_RC -eq 0 ]; then
      cd cloud-deploy-tutorials || die "Cannot cd cloud-deploy-tutorials"
      git sparse-checkout set tutorials/base || warn "sparse-checkout set failed; falling back to full checkout"
      git checkout c3cae80 --quiet || die "git checkout c3cae80 failed"
    else
      warn "Sparse clone failed. stderr:"; echo "$CAP_ERR" >&2
      warn "Falling back to full clone"
      git clone https://github.com/GoogleCloudPlatform/cloud-deploy-tutorials.git || die "git clone failed"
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

  run_capture "${DEPLOY[@]}" apply --file=clouddeploy-config/delivery-pipeline.yaml "${DEPLOY_REGION_ARGS[@]}"
  if [ $CAP_RC -ne 0 ]; then warn "Pipeline apply failed. stderr:"; echo "$CAP_ERR" >&2; die "Pipeline apply failed"; fi
  run_capture "${DEPLOY[@]}" delivery-pipelines describe web-app "${DEPLOY_REGION_ARGS[@]}" --format=json
  [ $CAP_RC -eq 0 ] || { warn "Pipeline read-back failed. stderr:"; echo "$CAP_ERR" >&2; die "Pipeline web-app not found after apply"; }
  local stages pipeline_json=""
  pipeline_json="$CAP_OUT"
  stages="$(printf '%s' "$CAP_OUT" | pipeline_stage_ids)"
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
    if [[ "$loc" =~ -[a-z]$ ]]; then
      run_capture gcloud container clusters get-credentials "$c" --zone="$loc"
    else
      run_capture gcloud container clusters get-credentials "$c" --region="$loc"
    fi
    if [ $CAP_RC -ne 0 ]; then warn "get-credentials failed for $c. stderr:"; echo "$CAP_ERR" >&2; die "get-credentials failed: $c"; fi
    local ctx="gke_${PROJECT_ID}_${loc}_${c}"
    run_capture kubectl config get-contexts -o name
    if [ $CAP_RC -ne 0 ]; then warn "kubectl config get-contexts failed. stderr:"; echo "$CAP_ERR" >&2; die "Cannot list kubectl contexts"; fi
    grep -qx "$ctx" <<<"$CAP_OUT" || { printf '%s\n' "$CAP_OUT" >&2; die "kubectl context $ctx not found after get-credentials"; }
    if [ "$c" = "cd-staging" ]; then CTX_STAGING="$ctx"; LOC_STAGING="$loc"; else CTX_PROD="$ctx"; LOC_PROD="$loc"; fi
    run_capture kubectl --context "$ctx" apply -f kubernetes-config/web-app-namespace.yaml
    if [ $CAP_RC -ne 0 ]; then warn "Namespace apply failed on $c. stderr:"; echo "$CAP_ERR" >&2; die "Namespace apply failed: $c"; fi
        local ns_start=$SECONDS ns_phase=""
    while [ $((SECONDS - ns_start)) -lt 60 ]; do
      run_capture kubectl --context "$ctx" get namespace web-app -o 'jsonpath={.status.phase}'
      ns_phase="$(printf '%s' "$CAP_OUT" | tr -d '[:space:]')"
      log "Namespace web-app on $c phase: ${ns_phase:-unknown} elapsed=$((SECONDS-ns_start))s"
      [ "$(norm_state "$ns_phase")" = "ACTIVE" ] && break
      sleep 5
    done
    [ "$(norm_state "$ns_phase")" = "ACTIVE" ] || die "Namespace web-app on $c is not Active after 60s (phase='${ns_phase:-empty}')"
  done

  envsubst_checked clouddeploy-config/target-staging.yaml.template clouddeploy-config/target-cd-staging.yaml
  envsubst_checked clouddeploy-config/target-prod.yaml.template clouddeploy-config/target-cd-production.yaml
  canonicalise_target clouddeploy-config/target-cd-staging.yaml cd-staging \
    "projects/$PROJECT_ID/locations/$LOC_STAGING/clusters/cd-staging" false || die "Target canonicalisation failed: cd-staging"
  canonicalise_target clouddeploy-config/target-cd-production.yaml cd-production \
    "projects/$PROJECT_ID/locations/$LOC_PROD/clusters/cd-production" true || die "Target canonicalisation failed: cd-production"
  yaml_parse_test clouddeploy-config/target-cd-staging.yaml || die "target-cd-staging.yaml failed parse test"
  yaml_parse_test clouddeploy-config/target-cd-production.yaml || die "target-cd-production.yaml failed parse test"
  cat clouddeploy-config/target-cd-staging.yaml
  run_capture "${DEPLOY[@]}" apply --file=clouddeploy-config/target-cd-staging.yaml "${DEPLOY_REGION_ARGS[@]}"
  if [ $CAP_RC -ne 0 ]; then warn "Target apply failed cd-staging. stderr:"; echo "$CAP_ERR" >&2; die "Target apply failed: cd-staging"; fi
  run_capture "${DEPLOY[@]}" apply --file=clouddeploy-config/target-cd-production.yaml "${DEPLOY_REGION_ARGS[@]}"
  if [ $CAP_RC -ne 0 ]; then warn "Target apply failed cd-production. stderr:"; echo "$CAP_ERR" >&2; die "Target apply failed: cd-production"; fi
  local tattrs tcluster tapproval
  run_capture "${DEPLOY[@]}" targets describe cd-staging "${DEPLOY_REGION_ARGS[@]}" --format=json
  [ $CAP_RC -eq 0 ] || { warn "Target read-back failed cd-staging. stderr:"; echo "$CAP_ERR" >&2; die "Target cd-staging not found after apply"; }
  tattrs="$(printf '%s' "$CAP_OUT" | target_attrs)"; tcluster="${tattrs%% *}"; tapproval="${tattrs##* }"
  log "Target cd-staging read-back: cluster=$tcluster requireApproval=$tapproval"
  if [ "$tcluster" != "projects/$PROJECT_ID/locations/$LOC_STAGING/clusters/cd-staging" ]; then
    warn "Target cd-staging cluster mismatch; raw describe payload follows:"; printf '%s\n' "$CAP_OUT" | head -n 40 >&2
    die "Target cd-staging cluster is '$tcluster', expected the runtime cd-staging cluster"
  fi
  run_capture "${DEPLOY[@]}" targets describe cd-production "${DEPLOY_REGION_ARGS[@]}" --format=json
  [ $CAP_RC -eq 0 ] || { warn "Target read-back failed cd-production. stderr:"; echo "$CAP_ERR" >&2; die "Target cd-production not found after apply"; }
  tattrs="$(printf '%s' "$CAP_OUT" | target_attrs)"; tcluster="${tattrs%% *}"; tapproval="${tattrs##* }"
  log "Target cd-production read-back: cluster=$tcluster requireApproval=$tapproval"
  if [ "$tcluster" != "projects/$PROJECT_ID/locations/$LOC_PROD/clusters/cd-production" ] || [ "$tapproval" != "true" ]; then
    warn "Target cd-production mismatch; raw describe payload follows:"; printf '%s\n' "$CAP_OUT" | head -n 40 >&2
  fi
  [ "$tcluster" = "projects/$PROJECT_ID/locations/$LOC_PROD/clusters/cd-production" ] || die "Target cd-production cluster is '$tcluster', expected the runtime cd-production cluster"
  [ "$tapproval" = "true" ] || die "Target cd-production requireApproval is '$tapproval'; Task 5 approval flow needs true"
  log "Targets cd-staging and cd-production verified (cluster + approval attributes enforced)"

  # ----- Task 4: release web-app-001 to staging -----
  create_release web-app-001 v1
  ensure_rollout web-app-001 cd-staging
  verify_deployment "$CTX_STAGING" v1 "cd-staging after web-app-001" || die "Staging deployment verification failed for web-app-001"

  # ----- Task 5: promote to production + approve -----
  ensure_rollout web-app-001 cd-production
  verify_deployment "$CTX_PROD" v1 "cd-production after web-app-001" || die "Production deployment verification failed for web-app-001"

  # ----- Full-completion resume: a rerun after Task 7 must not re-verify
  # staging on v2 (staging was rolled back to v1; the old order died there).
  fetch_rollouts web-app-001
  if [ $ROLLOUTS_RC -ne 0 ]; then warn "rollouts list failed at rollback-resume check (web-app-001). stderr:"; echo "$ROLLOUTS_ERR" >&2; die "Cannot determine rollback state from a failed rollouts list; rerun (resume-safe)"; fi
  local _l001 _s001 _t001 _l002 _t002
  _l001="$(printf '%s\n' "$ROLLOUTS_RAW" | pick_rollout cd-staging)"
  _s001="$(printf '%s' "$_l001" | awk '{print $2}')"
  _t001="$(printf '%s' "$_l001" | awk '{print $3}')"
  fetch_rollouts web-app-002
  if [ $ROLLOUTS_RC -ne 0 ] && ! not_found "$ROLLOUTS_ERR $ROLLOUTS_RAW"; then warn "rollouts list failed at rollback-resume check (web-app-002). stderr:"; echo "$ROLLOUTS_ERR" >&2; die "Cannot determine rollback state from a failed rollouts list; rerun (resume-safe)"; fi
  _l002="$(printf '%s\n' "$ROLLOUTS_RAW" | pick_rollout cd-staging)"
  _t002="$(printf '%s' "$_l002" | awk '{print $3}')"
  if rollback_already_done "$_t001" "$_s001" "$_t002"; then
    log "Resume: rollback already completed (web-app-001 staging rollout newer than web-app-002); verifying final state instead of redoing Task 6"
    verify_deployment "$CTX_STAGING" v1 "cd-staging final state (rolled back)" || die "Final-state staging verification failed"
    log "GSP393 done ($VERSION_MARKER, resumed final state). Click 'Check my progress' for Task 7 / rollback verification."
    return 0
  fi

  # ----- Task 6: v2 change, rebuild leeroy-app:v2, release web-app-002 -----
  local appgo="web/leeroy-app/app.go"
  canonicalise_appgo "$appgo" || die "app.go v2 canonicalisation failed"
  grep -n 'leeroooooy app v2' "$appgo" || die "app.go v2 text not verified"
  build_image "web/leeroy-app" "$REPO_PATH/leeroy-app:v2"
  create_release web-app-002 v2
  ensure_rollout web-app-002 cd-staging
  verify_deployment "$CTX_STAGING" v2 "cd-staging after web-app-002" || die "Staging deployment verification failed for web-app-002"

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
    run_capture "${DEPLOY[@]}" targets rollback cd-staging --delivery-pipeline=web-app "${DEPLOY_REGION_ARGS[@]}" "${ROLLBACK_RELEASE_ARGS[@]}" --quiet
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
  verify_deployment "$CTX_STAGING" v1 "cd-staging after rollback" || die "Staging deployment verification failed after rollback"

  log "GSP393 done ($VERSION_MARKER). Click 'Check my progress' for Task 7 / rollback verification."
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
