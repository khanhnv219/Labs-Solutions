#!/bin/bash
# GENAI160 Govern Agent Access with Gemini Agent Platform: Challenge Lab
# Course 1983, lab https://www.skills.google/course_templates/1983/labs/693089
# Manual Last Updated December 10, 2026; Lab Last Tested December 10, 2026.
# Version marker: fix5-2026-12-15
#
# Aligned to the live lab text:
#   Task 1: download bigquery_agent_installer from the lab storage
#           bucket, pip install requirements, write bigquery_agent/.env
#           (GOOGLE_GENAI_USE_VERTEXAI=TRUE, project, location global,
#           MODEL from the panel).
#   Task 2: fill deploy.py placeholders (AGENT_NAME, STAGING_BUCKET_NAME,
#           MODEL_VERSION, PROJECT_ID, REGION, IDENTITY_TYPE =
#           types.IdentityType.AGENT_IDENTITY) and run python3 deploy.py.
#   Task 3: grant BigQuery Data Editor + BigQuery User to the agent's
#           individual principal://agents.global.org-<ORG>/.../
#           reasoningEngines/<id> identity (never the principalSet row).
#   Task 4: manual Playground prompts (script pauses and prints them).
#
# Project ID auto-detected; REGION auto-detected or prompted. Panel
# values (storage bucket, model id, agent name, staging bucket) are
# prompted with no default and validated. Reruns resume via state file.

MARKER="fix5-2026-12-15"
set -uo pipefail

echo "=== GENAI160 Govern Agent Access ($MARKER) ==="

die()  { echo "[ERROR] $*" >&2; exit 1; }
warn() { echo "[WARN] $*" >&2; }
info() { echo "    $*"; }
step() { echo; echo "==> $*"; }

PROJECT_ID="$(gcloud config get-value project 2>/dev/null | tr -d '[:space:]')"
[ -n "$PROJECT_ID" ] && [ "$PROJECT_ID" != "(unset)" ] || PROJECT_ID="${DEVSHELL_PROJECT_ID:-}"
[ -n "$PROJECT_ID" ] || die "Could not auto-detect the Project ID. Start the lab and run this in its Cloud Shell."
export PROJECT_ID
gcloud config set project "$PROJECT_ID" --quiet >/dev/null 2>&1 || true
info "Project ID (auto-detected): $PROJECT_ID"
PROJECT_NUMBER="$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)' 2>/dev/null)"
info "Project number: ${PROJECT_NUMBER:-unknown}"

REGION="${REGION:-$(gcloud config get-value compute/region 2>/dev/null | tr -d '[:space:]')}"
if [[ ! "$REGION" =~ ^[a-z]{2,}-[a-z]+[0-9]+[a-z]?$ ]]; then
  while true; do
    read -r -p "Enter Region (copy from your lab panel, e.g. us-central1): " REGION
    [[ "$REGION" =~ ^[a-z]{2,}-[a-z]+[0-9]+[a-z]?$ ]] && break
    echo "  Value '$REGION' does not look like a region; copy it exactly from the lab panel."
  done
fi
export REGION
info "Region: $REGION"

prompt_value() {
  local var="$1" label="$2" pattern="$3" val=""
  while true; do
    read -r -p "Enter $label (copy exactly from your lab panel): " val
    if [[ "$val" =~ $pattern ]]; then printf -v "$var" '%s' "$val"; return 0; fi
    echo "  Value '$val' does not match the expected format; copy it exactly from the lab panel."
  done
}

INSTALLER_DIR="$HOME/bigquery_agent_installer"
STATE_FILE="$HOME/.genai160-state"

# ---------- Task 1: download + install + .env ----------
step "Task 1: download the BigQuery agent installer"
if [ -f "$INSTALLER_DIR/deploy.py" ]; then
  info "Installer already present (resume)."
else
  prompt_value STORAGE_BUCKET "Storage Bucket (the gs:// bucket from Task 1 step 3, without the trailing /bigquery_agent_installer)" '^(gs://)?[a-z0-9][a-z0-9._-]{1,61}[a-z0-9]$'
  STORAGE_BUCKET="${STORAGE_BUCKET#gs://}"
  cd "$HOME" || die "Cannot cd to home."
  gcloud storage cp -r "gs://${STORAGE_BUCKET}/bigquery_agent_installer" . \
    || die "Download failed from gs://${STORAGE_BUCKET}/bigquery_agent_installer. Check the bucket name from the lab panel."
fi
[ -f "$INSTALLER_DIR/deploy.py" ] || die "deploy.py not found in $INSTALLER_DIR. Listing:"$'\n'"$(find "$INSTALLER_DIR" -maxdepth 2 | head -n 30)"

step "Task 1 (cont.): install requirements"
export PATH="$PATH:/home/${USER}/.local/bin"
python3 -m pip install -q -r "$INSTALLER_DIR/requirements.txt" \
  || die "pip install of requirements.txt failed."

step "Task 1 (cont.): write bigquery_agent/.env"
prompt_value MODEL_ID "Model ID (the gemini_flash_model_id value from your lab panel)" '^[A-Za-z0-9._-]+$'
mkdir -p "$INSTALLER_DIR/bigquery_agent"
cat > "$INSTALLER_DIR/bigquery_agent/.env" <<EOF
GOOGLE_GENAI_USE_VERTEXAI=TRUE
GOOGLE_CLOUD_PROJECT=$PROJECT_ID
GOOGLE_CLOUD_LOCATION=global
MODEL=$MODEL_ID
EOF
info ".env written with MODEL=$MODEL_ID"

# ---------- Task 2: fill deploy.py + deploy ----------
step "Task 2: fill deploy.py placeholders"
prompt_value AGENT_NAME "Agent Name (from your lab panel)" '^[A-Za-z0-9 _-]+$'
prompt_value STAGING_BUCKET_NAME "Agent Bucket Name (staging bucket from your lab panel, without gs://)" '^[a-z0-9][a-z0-9._-]{1,61}[a-z0-9]$'

python3 - "$INSTALLER_DIR/deploy.py" "$AGENT_NAME" "$STAGING_BUCKET_NAME" "$MODEL_ID" "$PROJECT_ID" "$REGION" <<'PYEOF'
import re, sys
path, agent_name, bucket, model, project, region = sys.argv[1:7]
src = open(path).read()
orig = src

# The starter deploy.py uses bare placeholder tokens as defaults:
#   os.environ.get("GOOGLE_CLOUD_PROJECT", PROJECT_ID)
#   DISPLAY_NAME = os.environ.get("DISPLAY_NAME", AGENT_NAME)
#   STAGING_BUCKET = "STAGING_BUCKET_NAME"
#   "identity_type": IDENTITY_TYPE
#   os.environ.get("MODEL", MODEL_VERSION)
replacements = [
    (r'os\.environ\.get\("GOOGLE_CLOUD_PROJECT", PROJECT_ID\)',
     f'os.environ.get("GOOGLE_CLOUD_PROJECT", "{project}")'),
    (r'os\.environ\.get\("GOOGLE_CLOUD_REGION", REGION\)',
     f'os.environ.get("GOOGLE_CLOUD_REGION", "{region}")'),
    (r'os\.environ\.get\("DISPLAY_NAME", AGENT_NAME\)',
     f'os.environ.get("DISPLAY_NAME", "{agent_name}")'),
    (r'STAGING_BUCKET = "STAGING_BUCKET_NAME"',
     f'STAGING_BUCKET = "gs://{bucket}"'),
    (r'"identity_type": IDENTITY_TYPE',
     '"identity_type": types.IdentityType.AGENT_IDENTITY'),
    (r'os\.environ\.get\("MODEL", MODEL_VERSION\)',
     f'os.environ.get("MODEL", "{model}")'),
]
missing = []
for pat, repl in replacements:
    src2, n = re.subn(pat, repl, src, count=1)
    if n == 0:
        # Already patched in an earlier run? Accept the filled form.
        if repl not in src:
            missing.append(pat)
    src = src2

if missing:
    print("PATCH_FAIL: placeholder patterns not found in deploy.py:")
    for pat in missing:
        print("  " + pat)
    print("Relevant lines:")
    for line in orig.splitlines():
        if any(t in line for t in ("PROJECT_ID", "REGION", "AGENT_NAME", "STAGING_BUCKET", "IDENTITY_TYPE", "MODEL_VERSION")):
            print("  " + line)
    sys.exit(2)

if src != orig:
    open(path, 'w').write(src)
print("deploy.py placeholders filled (bare-token form).")
PYEOF'
import re, sys
path, agent_name, bucket, model, project, region = sys.argv[1:7]
src = open(path).read()
orig = src

def set_var(src, name, value, quote=True):
    v = f'"{value}"' if quote else value
    # Replace the whole assignment line for this variable (any indent).
    pat = re.compile(r'^([ \t]*)' + re.escape(name) + r'[ \t]*=[ \t]*.*$', re.M)
    if pat.search(src):
        return pat.sub(lambda m: f"{m.group(1)}{name} = {v}", src, count=1), True
    return src, False

missing = []
for name, value in (("AGENT_NAME", agent_name), ("STAGING_BUCKET_NAME", bucket),
                    ("MODEL_VERSION", model), ("PROJECT_ID", project), ("REGION", region)):
    src, ok = set_var(src, name, value)
    if not ok:
        missing.append(name)

# IDENTITY_TYPE: use the Agent Identity enum member the file references.
m = re.search(r'types\.IdentityType\.([A-Z_]+)', src)
identity_value = "types.IdentityType.AGENT_IDENTITY"
src, ok = set_var(src, "IDENTITY_TYPE", identity_value, quote=False)
if not ok:
    # Fall back: replace a bare placeholder token on the IDENTITY_TYPE line.
    src2 = re.sub(r'(IDENTITY_TYPE[ \t]*=[ \t]*).*$', r'\1types.IdentityType.AGENT_IDENTITY', src, count=1, flags=re.M)
    ok = src2 != src
    src = src2
if not ok:
    missing.append("IDENTITY_TYPE")

if missing:
    print("PATCH_FAIL: placeholders not found in deploy.py:", ", ".join(missing))
    print("Lines mentioning the missing names:")
    for line in orig.splitlines():
        if any(n in line for n in missing):
            print("  " + line)
    sys.exit(2)

if src != orig:
    open(path, 'w').write(src)
print("deploy.py placeholders filled (IDENTITY_TYPE=types.IdentityType.AGENT_IDENTITY).")
PYEOF
rc=$?
[ "$rc" -eq 0 ] || die "deploy.py patch failed (see above). Send the deploy.py placeholder lines for alignment."
python3 -m py_compile "$INSTALLER_DIR/deploy.py" || die "deploy.py does not compile after patching."
grep -n "AGENT_NAME\|STAGING_BUCKET_NAME\|MODEL_VERSION\|PROJECT_ID\|REGION\|IDENTITY_TYPE" "$INSTALLER_DIR/deploy.py" | head -12

step "Task 2 (cont.): verify the IdentityType enum member"
python3 - <<'PYEOF' || die "types.IdentityType.AGENT_IDENTITY not available in the installed SDK; send the enum members printed above."
from vertexai._genai import types
members = [m.name for m in types.IdentityType]
print("IdentityType members:", members)
assert "AGENT_IDENTITY" in members
PYEOF

step "Task 2 (cont.): deploy the agent (5-10 minutes)"
ENGINE_NAME=""; PRINCIPAL=""
if [ -f "$STATE_FILE" ] && grep -q '^engine=' "$STATE_FILE"; then
  ENGINE_NAME="$(grep '^engine=' "$STATE_FILE" | tail -n 1 | cut -d= -f2-)"
  PRINCIPAL="$(grep '^principal=' "$STATE_FILE" | tail -n 1 | cut -d= -f2- || true)"
  info "Agent already deployed in an earlier run: $ENGINE_NAME (resume)."
else
  attempt=0
  while true; do
    attempt=$((attempt+1))
    info "Running deploy.py (attempt $attempt)..."
    DEPLOY_OUT="$(cd "$INSTALLER_DIR" && python3 deploy.py 2>&1)"; rc=$?
    printf '%s\n' "$DEPLOY_OUT" | tail -n 25
    ENGINE_NAME="$(printf '%s' "$DEPLOY_OUT" | grep -oE 'projects/[0-9]+/locations/[a-z0-9-]+/reasoningEngines/[0-9]+' | tail -n 1)"
    PRINCIPAL="$(printf '%s' "$DEPLOY_OUT" | grep -oE 'principal://agents\.global\.org-[0-9]+[^[:space:]"]+' | tail -n 1)"
    if [ "$rc" -eq 0 ] && [ -n "$ENGINE_NAME" ]; then break; fi
    [ "$attempt" -ge 3 ] && die "Deployment failed after $attempt attempts. Output above; fix the cause and re-run this script to resume."
    warn "Deployment attempt $attempt did not finish cleanly; waiting 60s and retrying..."
    sleep 60
  done
  { echo "engine=$ENGINE_NAME"; echo "principal=$PRINCIPAL"; } >> "$STATE_FILE"
fi
info "Reasoning engine: $ENGINE_NAME"
info "Click Check my progress for 'Deploy an Agent with Agent Identity to Agent Runtime' now; the script continues."

# ---------- Task 3: grant BigQuery roles to the agent principal ----------
step "Task 3: grant BigQuery Data Editor + BigQuery User to the agent principal"
if [ -z "$PRINCIPAL" ]; then
  ORG_ID="$(gcloud organizations list --format='value(name)' 2>/dev/null | head -n 1 | sed 's|organizations/||')"
  ENGINE_ID="${ENGINE_NAME##*/}"
  if [ -n "$ORG_ID" ] && [ -n "$PROJECT_NUMBER" ]; then
    PRINCIPAL="principal://agents.global.org-${ORG_ID}.system.id.goog/resources/aiplatform/projects/${PROJECT_NUMBER}/locations/${REGION}/reasoningEngines/${ENGINE_ID}"
    info "Principal constructed from org/project/engine: $PRINCIPAL"
  else
    echo "The deploy output did not print the principal and the org id could not be read."
    echo "In the Console open Gemini Platform > Agents > Deployments > your agent > Identity tab (or Copy Identity)."
    while true; do
      read -r -p "Paste the Agent Principal (principal://agents.global.org-...): " PRINCIPAL
      [[ "$PRINCIPAL" == principal://agents.global.org-* ]] && break
      echo "  That does not look like an agent principal; copy it exactly from the Identity tab."
    done
  fi
fi
info "Agent principal: $PRINCIPAL"

grant_role() {
  local role="$1" out rc
  out="$(gcloud projects add-iam-policy-binding "$PROJECT_ID" --member="$PRINCIPAL" --role="$role" --condition=None 2>&1)"; rc=$?
  if [ "$rc" -ne 0 ]; then
    printf '%s\n' "$out" | tail -n 5
    out="$(gcloud projects add-iam-policy-binding "$PROJECT_ID" --member="$PRINCIPAL" --role="$role" 2>&1)"; rc=$?
  fi
  if [ "$rc" -eq 0 ]; then info "Granted $role."; else printf '%s\n' "$out" | tail -n 5; die "Grant of $role failed (see above)."; fi
}
grant_role "roles/bigquery.dataEditor"
grant_role "roles/bigquery.user"

step "Task 3 (cont.): read back the bindings"
for i in 1 2 3 4 5 6; do
  POLICY="$(gcloud projects get-iam-policy "$PROJECT_ID" --format=json 2>/dev/null)"
  FOUND="$(printf '%s' "$POLICY" | python3 -c "
import json,sys
p=json.load(sys.stdin)
want={'roles/bigquery.dataEditor','roles/bigquery.user'}
principal='$PRINCIPAL'
have={b['role'] for b in p.get('bindings',[]) if principal in b.get('members',[])}
print(' '.join(sorted(want & have)))
" 2>/dev/null)"
  info "Bindings visible for the principal: ${FOUND:-none yet} (check $i/6)"
  [ "$FOUND" = "roles/bigquery.dataEditor roles/bigquery.user" ] && break
  sleep 15
done
[ "$FOUND" = "roles/bigquery.dataEditor roles/bigquery.user" ] \
  || warn "Both bindings are not visible yet; IAM propagation can lag. Wait a minute and click Check my progress for 'Grant permissions to Agent'."
info "Click Check my progress for 'Grant permissions to Agent' now; the script continues."

# ---------- Task 4: Playground prompts (manual) ----------
echo
echo "=== Manual step: Task 4 Playground prompts ==="
echo "Open Gemini Platform > Agents > Deployments > $AGENT_NAME > Playground."
echo "Send each prompt and confirm the agent answers from BigQuery:"
echo "  1. What was the total sum of the invoice totals that arrived in April 2026? What invoices are not paid?"
echo "  2. What is the total number of unpaid invoices we currently have?"
echo "  3. What is the schema of the invoice table?"
echo "Expected: April 2026 total \$7672.85; 6 unpaid invoices; schema invoice_date, date_processed, invoice_id, vendor_name, invoice_total, payment_status."
echo
read -r -p "Press Enter after the agent has answered all three prompts: " _
echo "Continuing as instructed."

echo
echo "=== GENAI160 done ($MARKER) ==="
echo "Agent: $AGENT_NAME"
echo "Engine: $ENGINE_NAME"
echo "Principal: $PRINCIPAL"
echo "Now click Check my progress for 'Communicate with your Agent through the Playground'."
