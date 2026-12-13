#!/usr/bin/env bash
# GSP328 - Develop Serverless Applications on Cloud Run: Challenge Lab
# fix2-2026-12-13
#
# Current lab version (manual last updated 2026-11-20):
# - Starter files come from gs://<PROJECT_ID>-assets/pet-theory (public
#   pet-theory repo is only a fallback if that download fails).
# - Service-account names are pre-provisioned: the script UPDATES their
#   display names (create is only a fallback if a name is not found).
# - No run/platform config (fully managed is the default now).
# - Images stay on gcr.io, as the lab tables require.
#
# fix2 (13 Dec 2026): prod-api-billing has NO GET / route (commented out in
# index.js; routes are POST /, GET /billing, GET /billing/:ref), so polling
# GET / returns Express 404 "Cannot GET /" on a healthy service. Task 5
# readiness now polls authenticated GET /billing and accepts Ready=True plus
# any authenticated app response that is not 401/403. Re-runs detect the
# Task 3 end-state (private service exists, public service deleted) and
# resume at Task 4 without the pause or redeploys.
#
# Pause policy (12 Dec 2026 rule): this script runs straight through and
# pauses exactly ONCE - before Task 3 deletes the public billing service,
# because Task 1 cannot be checked after that deletion. Every other task
# is checked at the end (see the final summary).

set -Eeuo pipefail
trap 'echo "ERROR at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

echo "GSP328 fix2-2026-12-13"
echo "Develop Serverless Applications on Cloud Run: Challenge Lab"

log() { echo; echo "== $* =="; }
die() { echo "ERROR: $*" >&2; exit 1; }

ask() {
  # ask "Prompt" "default" -> echoes answer (Enter accepts the default)
  local prompt="$1" default="$2" ans=""
  read -r -p "$prompt [$default]: " ans
  echo "${ans:-$default}"
}

valid_service_name() {
  [[ "$1" =~ ^[a-z][a-z0-9-]{0,62}$ ]]
}

valid_sa_id() {
  [[ "$1" =~ ^[a-z][a-z0-9-]{4,28}[a-z0-9]$ ]]
}

service_exists() {
  local name="$1" list=""
  list="$(gcloud run services list --project "$PROJECT_ID" --region "$REGION" \
    --format='value(metadata.name)' 2>/dev/null || true)"
  grep -qx "$name" <<<"$list"
}

service_url() {
  gcloud run services describe "$1" --project "$PROJECT_ID" --region "$REGION" \
    --format='value(status.url)'
}

identity_token() {
  local url="$1"
  gcloud auth print-identity-token --audiences="$url" 2>/dev/null \
    || gcloud auth print-identity-token
}

wait_http() {
  # wait_http URL AUTH(yes|no) LABEL TIMEOUT_SECONDS ; returns 0 on HTTP 200
  local url="$1" auth="$2" label="$3" timeout_s="$4"
  local start=$SECONDS code="" token=""
  while (( SECONDS - start < timeout_s )); do
    if [[ "$auth" == "yes" ]]; then
      token="$(identity_token "$url" || true)"
      code="$(curl -s -o /tmp/gsp328-curl.out -w '%{http_code}' \
        -H "Authorization: Bearer $token" "$url" || true)"
    else
      code="$(curl -s -o /tmp/gsp328-curl.out -w '%{http_code}' "$url" || true)"
    fi
    if [[ "$code" == "200" ]]; then
      echo "$label responded HTTP 200 after $((SECONDS - start))s: $url"
      head -c 300 /tmp/gsp328-curl.out || true
      echo
      return 0
    fi
    echo "$label not ready yet (HTTP ${code:-none}, elapsed $((SECONDS - start))s)..."
    sleep 10
  done
  echo "WARN: $label did not return HTTP 200 within ${timeout_s}s (last HTTP ${code:-none})." >&2
  return 1
}

service_ready() {
  # service_ready NAME -> 0 if Cloud Run Ready condition is True
  local name="$1" json=""
  json="$(gcloud run services describe "$name" --project "$PROJECT_ID" \
    --region "$REGION" --format=json 2>/dev/null || true)"
  [[ -n "$json" ]] || return 1
  python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    conds = d.get("status", {}).get("conditions", [])
    ready = [c for c in conds if c.get("type") == "Ready"]
    sys.exit(0 if ready and ready[0].get("status") == "True" else 1)
except Exception:
    sys.exit(1)
' <<<"$json"
}

service_image() {
  gcloud run services describe "$1" --project "$PROJECT_ID" --region "$REGION" \
    --format='value(spec.template.spec.containers[0].image)' 2>/dev/null || true
}

dump_service_debug() {
  # dump_service_debug NAME
  local name="$1"
  echo "--- IAM policy for $name ---"
  gcloud run services get-iam-policy "$name" --project "$PROJECT_ID" \
    --region "$REGION" 2>/dev/null || echo "(could not read IAM policy)"
  echo "--- Last 20 log lines for $name ---"
  gcloud run services logs read "$name" --project "$PROJECT_ID" \
    --region "$REGION" --limit 20 2>/dev/null || echo "(could not read logs)"
}

wait_billing_prod() {
  # wait_billing_prod URL LABEL TIMEOUT_SECONDS
  # prod-api-billing routes: POST /, GET /billing, GET /billing/:ref.
  # GET / is commented out in index.js, so GET / returns Express 404 on a
  # healthy service. Pass on: authenticated GET /billing == 200, OR service
  # Ready=True and an authenticated app response that is not 401/403.
  local url="$1" label="$2" timeout_s="$3"
  local start=$SECONDS code="" token=""
  while (( SECONDS - start < timeout_s )); do
    token="$(identity_token "$url")"
    code="$(curl -s -o /tmp/gsp328-curl.out -w '%{http_code}' \
      -H "Authorization: Bearer $token" "$url/billing" || true)"
    if [[ "$code" == "200" ]]; then
      echo "$label responded HTTP 200 on GET /billing after $((SECONDS - start))s: $url/billing"
      head -c 300 /tmp/gsp328-curl.out || true
      echo
      return 0
    fi
    if [[ "$code" != "401" && "$code" != "403" && "$code" != "000" && -n "$code" ]] \
       && service_ready "$BILLING_PROD_SERVICE"; then
      echo "$label is Ready=True and the app answered authenticated GET /billing with HTTP $code"
      echo "(app is serving; a non-401/403 app response counts as ready for this service)."
      head -c 300 /tmp/gsp328-curl.out || true
      echo
      return 0
    fi
    echo "$label not ready yet (GET /billing HTTP ${code:-none}, elapsed $((SECONDS - start))s)..."
    sleep 10
  done
  echo "WARN: $label did not become ready within ${timeout_s}s (last GET /billing HTTP ${code:-none})." >&2
  return 1
}

build_image() {
  # build_image DIR TAG  (TAG like billing-staging-api:0.1)
  local dir="$1" tag="$2" start=$SECONDS
  [[ -d "$dir" ]] || die "code directory not found: $dir"
  echo "Building gcr.io/$PROJECT_ID/$tag from $dir (Cloud Build, this takes a few minutes)..."
  (cd "$dir" && gcloud builds submit --project "$PROJECT_ID" \
    --tag "gcr.io/$PROJECT_ID/$tag")
  echo "Build finished in $((SECONDS - start))s: gcr.io/$PROJECT_ID/$tag"
}

deploy_service() {
  # deploy_service NAME TAG AUTH_FLAG [extra gcloud run deploy args...]
  local name="$1" tag="$2" auth_flag="$3"
  shift 3
  local start=$SECONDS
  echo "Deploying Cloud Run service $name ($auth_flag)..."
  gcloud run deploy "$name" --project "$PROJECT_ID" --region "$REGION" \
    --image "gcr.io/$PROJECT_ID/$tag" "$auth_flag" --quiet "$@"
  service_exists "$name" || die "service $name not found in 'gcloud run services list' after deploy"
  echo "Deployed $name in $((SECONDS - start))s: $(service_url "$name")"
}

ensure_sa() {
  # ensure_sa SA_ID "Display Name" ; sets SA_EMAIL
  local sa_id="$1" display="$2"
  SA_EMAIL="${sa_id}@${PROJECT_ID}.iam.gserviceaccount.com"
  local list="" start=$SECONDS current=""
  list="$(gcloud iam service-accounts list --project "$PROJECT_ID" \
    --format='value(email)' 2>/dev/null || true)"
  if grep -qx "$SA_EMAIL" <<<"$list"; then
    echo "Service account $SA_EMAIL exists (pre-provisioned); updating display name to '$display'."
    gcloud iam service-accounts update "$SA_EMAIL" --project "$PROJECT_ID" \
      --display-name "$display"
  else
    echo "WARN: $SA_EMAIL not in service-accounts list; creating it (fallback for non-pre-provisioned variant)."
    gcloud iam service-accounts create "$sa_id" --project "$PROJECT_ID" \
      --display-name "$display"
  fi
  while (( SECONDS - start < 120 )); do
    current="$(gcloud iam service-accounts describe "$SA_EMAIL" --project "$PROJECT_ID" \
      --format='value(displayName)' 2>/dev/null || true)"
    [[ "$current" == "$display" ]] && break
    echo "Waiting for display name '$display' on $SA_EMAIL (elapsed $((SECONDS - start))s)..."
    sleep 5
  done
  if [[ "$current" != "$display" ]]; then
    echo "WARN: display name of $SA_EMAIL is '${current:-unknown}', expected '$display'. Continuing; re-run if the check fails." >&2
  else
    echo "Service account ready: $SA_EMAIL ($display)"
  fi
}

# ---------------------------------------------------------------- inputs
log "Lab inputs (copy the EXACT randomised names from your lab tables)"
echo "Defaults below are the base names WITHOUT the random suffix."
echo "Type the full name from the lab table (e.g. public-billing-service-461),"
echo "or press Enter only if your table shows the base name unchanged."

DETECTED_PROJECT="$(gcloud projects list --format='value(PROJECT_ID)' \
  --filter='qwiklabs-gcp' 2>/dev/null | head -n 1 || true)"
[[ -n "$DETECTED_PROJECT" ]] || DETECTED_PROJECT="$(gcloud config get-value project 2>/dev/null || true)"
PROJECT_ID="$(ask 'Project ID' "${DETECTED_PROJECT:-}")"
[[ -n "$PROJECT_ID" ]] || die "Project ID is empty - start the lab first, then re-run."

DETECTED_REGION="$(gcloud compute project-info describe --project "$PROJECT_ID" \
  --format='value(commonInstanceMetadata.items[google-compute-default-region])' 2>/dev/null || true)"
[[ -n "$DETECTED_REGION" ]] || DETECTED_REGION="$(gcloud config get-value run/region 2>/dev/null || true)"
REGION="$(ask 'Region (from the lab panel)' "${DETECTED_REGION:-us-central1}")"
[[ -n "$REGION" ]] || die "Region is empty."

PUBLIC_BILLING_SERVICE="$(ask 'Task 1 Billing Service' 'public-billing-service')"
FRONTEND_STAGING_SERVICE="$(ask 'Task 2 Service Name' 'frontend-staging-service')"
PRIVATE_BILLING_SERVICE="$(ask 'Task 3 Service Name' 'private-billing-service')"
BILLING_SA="$(ask 'Task 4 Service Account' 'billing-service-sa')"
BILLING_PROD_SERVICE="$(ask 'Task 5 Service Name' 'billing-prod-service')"
FRONTEND_SA="$(ask 'Task 6 Service Account' 'frontend-service-sa')"
FRONTEND_PROD_SERVICE="$(ask 'Task 7 Service Name' 'frontend-prod-service')"

for svc in "$PUBLIC_BILLING_SERVICE" "$FRONTEND_STAGING_SERVICE" \
           "$PRIVATE_BILLING_SERVICE" "$BILLING_PROD_SERVICE" "$FRONTEND_PROD_SERVICE"; do
  valid_service_name "$svc" || die "invalid Cloud Run service name: '$svc' (lowercase letters, digits, hyphens)"
done
for sa in "$BILLING_SA" "$FRONTEND_SA"; do
  valid_sa_id "$sa" || die "invalid service account id: '$sa' (6-30 chars, lowercase, digits, hyphens)"
done

# ------------------------------------------------------------ provisioning
log "Provision the lab environment"
gcloud config set project "$PROJECT_ID"
gcloud config set run/region "$REGION"

REGIONS_LIST="$(gcloud run regions list --format='value(locationId)' 2>/dev/null || true)"
if [[ -n "$REGIONS_LIST" ]]; then
  grep -qx "$REGION" <<<"$REGIONS_LIST" \
    || die "region '$REGION' is not in 'gcloud run regions list' - use the region shown in your lab panel and re-run."
  echo "Region validated against gcloud run regions list: $REGION"
else
  echo "WARN: could not list Cloud Run regions; continuing with region $REGION."
fi

ENABLED_APIS="$(gcloud services list --enabled --project "$PROJECT_ID" \
  --format='value(config.name)' 2>/dev/null || true)"
for api in run.googleapis.com cloudbuild.googleapis.com iam.googleapis.com storage.googleapis.com; do
  if grep -qx "$api" <<<"$ENABLED_APIS"; then
    echo "API already enabled: $api"
  else
    echo "Enabling API: $api"
    gcloud services enable "$api" --project "$PROJECT_ID" \
      || echo "WARN: could not enable $api (serviceusage.services.enable may be denied); continuing."
  fi
done

# Resume detection: Task 3 end-state = private billing exists, public gone.
RESUME=0
if service_exists "$PRIVATE_BILLING_SERVICE" && ! service_exists "$PUBLIC_BILLING_SERVICE"; then
  RESUME=1
  echo "Resume mode: $PRIVATE_BILLING_SERVICE exists and $PUBLIC_BILLING_SERVICE is already deleted."
  echo "Tasks 1-3 were completed in an earlier run - skipping them (no pause, no redeploy)."
fi

log "Download the Pet Theory starter files"
cd "$HOME"
LAB07="$HOME/pet-theory/lab07"
have_code() {
  [[ -d "$LAB07/unit-api-billing" && -d "$LAB07/staging-frontend-billing" \
     && -d "$LAB07/staging-api-billing" && -d "$LAB07/prod-api-billing" \
     && -d "$LAB07/prod-frontend-billing" ]]
}
if have_code; then
  echo "Starter files already present in $LAB07 - reusing them."
else
  DL_DIR="$(mktemp -d "$HOME/.gsp328-dl.XXXXXX")"
  if gcloud storage cp -r "gs://${PROJECT_ID}-assets/pet-theory" "$DL_DIR" \
     && [[ -d "$DL_DIR/pet-theory/lab07" ]]; then
    echo "Downloaded gs://${PROJECT_ID}-assets/pet-theory"
    rm -rf "$HOME/pet-theory"
    mv "$DL_DIR/pet-theory" "$HOME/pet-theory"
  else
    echo "WARN: gs://${PROJECT_ID}-assets/pet-theory download failed; falling back to the public pet-theory repo."
    if [[ -d "$HOME/pet-theory/.git" ]]; then
      git -C "$HOME/pet-theory" pull --ff-only || echo "WARN: git pull failed; using existing checkout."
    else
      rm -rf "$HOME/pet-theory"
      git clone https://github.com/rosera/pet-theory.git "$HOME/pet-theory"
    fi
  fi
  rm -rf "$DL_DIR"
fi
have_code || die "starter code incomplete under $LAB07 (expected unit-api-billing, staging-frontend-billing, staging-api-billing, prod-api-billing, prod-frontend-billing)"

if [[ "$RESUME" == "1" ]]; then
  log "Tasks 1-3 already done (resume) - reusing existing services"
  FRONTEND_STAGING_URL=""
  if service_exists "$FRONTEND_STAGING_SERVICE"; then
    FRONTEND_STAGING_URL="$(service_url "$FRONTEND_STAGING_SERVICE")"
  fi
  BILLING_URL="$(service_url "$PRIVATE_BILLING_SERVICE")"
  SERVICE_URL="$BILLING_URL"
  export BILLING_URL SERVICE_URL
  echo "BILLING_URL=$BILLING_URL"
  service_ready "$PRIVATE_BILLING_SERVICE" \
    && echo "$PRIVATE_BILLING_SERVICE Ready=True." \
    || echo "WARN: $PRIVATE_BILLING_SERVICE Ready condition is not True yet; continuing."
else
# ------------------------------------------------------------------ Task 1
log "Task 1. Enable a public service ($PUBLIC_BILLING_SERVICE)"
build_image "$LAB07/unit-api-billing" "billing-staging-api:0.1"
deploy_service "$PUBLIC_BILLING_SERVICE" "billing-staging-api:0.1" --allow-unauthenticated
PUBLIC_BILLING_URL="$(service_url "$PUBLIC_BILLING_SERVICE")"
wait_http "$PUBLIC_BILLING_URL" no "Task 1 public billing service" 180 \
  || die "Task 1 service is deployed but not responding; check Cloud Run logs, then re-run (script is idempotent)."

# ------------------------------------------------------------------ Task 2
log "Task 2. Deploy a frontend service ($FRONTEND_STAGING_SERVICE)"
build_image "$LAB07/staging-frontend-billing" "frontend-staging:0.1"
deploy_service "$FRONTEND_STAGING_SERVICE" "frontend-staging:0.1" --allow-unauthenticated
FRONTEND_STAGING_URL="$(service_url "$FRONTEND_STAGING_SERVICE")"
wait_http "$FRONTEND_STAGING_URL" no "Task 2 staging frontend" 180 \
  || die "Task 2 service is deployed but not responding; check Cloud Run logs, then re-run (script is idempotent)."

# ------------------------------------------------- the one justified pause
log "PAUSE before Task 3 deletes the Task 1 service"
echo ">>> Task 3 deletes $PUBLIC_BILLING_SERVICE. After that, Task 1 can"
echo ">>> no longer be checked, so click 'Check my progress' for Task 1"
echo ">>> NOW (Task 2 can be checked at the same time). Wait ~30s and"
echo ">>> retry once if activity tracking has not registered yet."
read -r -p "Press Enter after Task 1 shows complete to continue with Task 3... " _

# ------------------------------------------------------------------ Task 3
log "Task 3. Deploy a private service ($PRIVATE_BILLING_SERVICE)"
if service_exists "$PUBLIC_BILLING_SERVICE"; then
  echo "Deleting existing billing service $PUBLIC_BILLING_SERVICE..."
  gcloud run services delete "$PUBLIC_BILLING_SERVICE" --project "$PROJECT_ID" \
    --region "$REGION" --quiet
  DEL_START=$SECONDS
  while service_exists "$PUBLIC_BILLING_SERVICE"; do
    (( SECONDS - DEL_START < 180 )) || die "$PUBLIC_BILLING_SERVICE still listed 180s after delete; re-run to retry."
    echo "Waiting for $PUBLIC_BILLING_SERVICE to disappear (elapsed $((SECONDS - DEL_START))s)..."
    sleep 5
  done
  echo "Deleted $PUBLIC_BILLING_SERVICE."
else
  echo "$PUBLIC_BILLING_SERVICE already absent - nothing to delete."
fi

build_image "$LAB07/staging-api-billing" "billing-staging-api:0.2"
deploy_service "$PRIVATE_BILLING_SERVICE" "billing-staging-api:0.2" --no-allow-unauthenticated
BILLING_URL="$(service_url "$PRIVATE_BILLING_SERVICE")"
SERVICE_URL="$BILLING_URL"
export BILLING_URL SERVICE_URL
echo "BILLING_URL=$BILLING_URL"
echo "SERVICE_URL=$SERVICE_URL"
wait_http "$BILLING_URL" yes "Task 3 private billing service" 180 \
  || die "Task 3 private service not responding to an authenticated request; check IAM/logs, then re-run."

fi

# ------------------------------------------------------------------ Task 4
log "Task 4. Create a billing service account ($BILLING_SA)"
ensure_sa "$BILLING_SA" "Billing Service Cloud Run"
BILLING_SA_EMAIL="$SA_EMAIL"

# ------------------------------------------------------------------ Task 5
log "Task 5. Deploy the billing service ($BILLING_PROD_SERVICE)"
if service_exists "$BILLING_PROD_SERVICE" && service_ready "$BILLING_PROD_SERVICE" \
   && [[ "$(service_image "$BILLING_PROD_SERVICE")" == *"billing-prod-api:0.1"* ]]; then
  echo "$BILLING_PROD_SERVICE already deployed (billing-prod-api:0.1) and Ready=True - skipping build/deploy."
else
  build_image "$LAB07/prod-api-billing" "billing-prod-api:0.1"
  deploy_service "$BILLING_PROD_SERVICE" "billing-prod-api:0.1" --no-allow-unauthenticated \
    --service-account "$BILLING_SA_EMAIL"
fi
PROD_BILLING_URL="$(service_url "$BILLING_PROD_SERVICE")"
export PROD_BILLING_URL
echo "PROD_BILLING_URL=$PROD_BILLING_URL"
if ! wait_billing_prod "$PROD_BILLING_URL" "Task 5 production billing service" 120; then
  dump_service_debug "$BILLING_PROD_SERVICE"
  die "Task 5 production billing service not ready (see IAM policy + logs above); fix, then re-run (script resumes)."
fi

# ------------------------------------------------------------------ Task 6
log "Task 6. Frontend service account ($FRONTEND_SA)"
ensure_sa "$FRONTEND_SA" "Billing Service Cloud Run Invoker"
FRONTEND_SA_EMAIL="$SA_EMAIL"
echo "Granting roles/run.invoker on $BILLING_PROD_SERVICE to $FRONTEND_SA_EMAIL..."
gcloud run services add-iam-policy-binding "$BILLING_PROD_SERVICE" \
  --project "$PROJECT_ID" --region "$REGION" \
  --member "serviceAccount:$FRONTEND_SA_EMAIL" --role roles/run.invoker
BIND_START=$SECONDS
while (( SECONDS - BIND_START < 120 )); do
  if gcloud run services get-iam-policy "$BILLING_PROD_SERVICE" \
       --project "$PROJECT_ID" --region "$REGION" --format=json 2>/dev/null \
       | grep -q "$FRONTEND_SA_EMAIL"; then
    echo "run.invoker binding visible on $BILLING_PROD_SERVICE."
    break
  fi
  echo "Waiting for IAM binding to propagate (elapsed $((SECONDS - BIND_START))s)..."
  sleep 5
done

# ------------------------------------------------------------------ Task 7
log "Task 7. Redeploy the frontend service ($FRONTEND_PROD_SERVICE)"
if service_exists "$FRONTEND_PROD_SERVICE" && service_ready "$FRONTEND_PROD_SERVICE" \
   && [[ "$(service_image "$FRONTEND_PROD_SERVICE")" == *"frontend-prod:0.1"* ]] \
   && gcloud run services describe "$FRONTEND_PROD_SERVICE" --project "$PROJECT_ID" \
        --region "$REGION" --format=json 2>/dev/null | grep -q "$PROD_BILLING_URL"; then
  echo "$FRONTEND_PROD_SERVICE already deployed (frontend-prod:0.1, BILLING_URL matches) and Ready=True - skipping build/deploy."
else
  build_image "$LAB07/prod-frontend-billing" "frontend-prod:0.1"
  # Table says unauthenticated (public UI); the frontend calls the private
  # billing service with its own service-account identity via BILLING_URL.
  deploy_service "$FRONTEND_PROD_SERVICE" "frontend-prod:0.1" --allow-unauthenticated \
    --service-account "$FRONTEND_SA_EMAIL" \
    --set-env-vars "BILLING_URL=$PROD_BILLING_URL"
fi
FRONTEND_PROD_URL="$(service_url "$FRONTEND_PROD_SERVICE")"
wait_http "$FRONTEND_PROD_URL" no "Task 7 production frontend" 180 \
  || die "Task 7 frontend not responding; check Cloud Run logs, then re-run."

echo "Testing the frontend -> private billing call (POST /)..."
POST_START=$SECONDS
POST_CODE=""
while (( SECONDS - POST_START < 120 )); do
  POST_CODE="$(curl -s -o /tmp/gsp328-post.out -w '%{http_code}' -X POST "$FRONTEND_PROD_URL/" || true)"
  [[ "$POST_CODE" == "200" ]] && break
  echo "POST / returned HTTP ${POST_CODE:-none}; IAM may still be propagating (elapsed $((SECONDS - POST_START))s)..."
  sleep 10
done
if [[ "$POST_CODE" == "200" ]]; then
  echo "Frontend successfully called the private billing service (HTTP 200)."
  head -c 300 /tmp/gsp328-post.out || true
  echo
else
  echo "WARN: POST / returned HTTP ${POST_CODE:-none}. Open $FRONTEND_PROD_URL in the browser;"
  echo "if billing data does not load, wait a minute and re-run this script (idempotent)."
fi

# ----------------------------------------------------------------- summary
log "Done - now click Check my progress in the lab panel"
cat <<EOF
Task 1  Deploy a Public Billing Service   - should already be checked (pause before Task 3)
Task 2  Deploy the Frontend Service       - $FRONTEND_STAGING_SERVICE  $FRONTEND_STAGING_URL
Task 3  Deploy a Private Billing Service  - $PRIVATE_BILLING_SERVICE  $BILLING_URL
Task 4  Create a Billing Service Account  - $BILLING_SA_EMAIL (Billing Service Cloud Run)
Task 5  Deploy the Billing Service        - $BILLING_PROD_SERVICE  $PROD_BILLING_URL
Task 6  Create the Frontend Service Account - $FRONTEND_SA_EMAIL (run.invoker on $BILLING_PROD_SERVICE)
Task 7  Deploy the Frontend Service       - $FRONTEND_PROD_SERVICE  $FRONTEND_PROD_URL

Open the production frontend in your browser: $FRONTEND_PROD_URL
It should display billing data fetched from the private billing service.

If a check fails, wait 30s and retry once (activity tracking lag), then
re-run ./gsp328.sh - it resumes: when the private billing service exists
and the public one is deleted, Tasks 1-3 and the pause are skipped, and
already-Ready Task 5/7 services are not redeployed.

For your own shell session, the lab's variables were:
  export BILLING_URL=$BILLING_URL
  export SERVICE_URL=$SERVICE_URL
  export PROD_BILLING_URL=$PROD_BILLING_URL
EOF
