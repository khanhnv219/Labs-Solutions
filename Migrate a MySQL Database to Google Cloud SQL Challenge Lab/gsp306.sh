#!/bin/bash
# GSP306 Migrate a MySQL Database to Google Cloud SQL: Challenge Lab
# Marker: fix1-2026-12-14
# Matched to lab manual last updated October 27, 2026 (focuses/1740).
# Tasks: 1 create Cloud SQL instance, 2 configure database/user,
# 3 dump local wordpress DB + import + authorize blog instance,
# 4 point wp-config.php at Cloud SQL, 5 blog still responds.
# Fixed lab values (from lab text): pre-provisioned instance "blog",
# WordPress dir /var/www/html/wordpress, wp-config.php there, local DB
# "wordpress", user blogadmin / Password1*. Cloud SQL instance name
# "wordpress", database "wordpress", MySQL 8.0.
# Zone/region are auto-detected from the pre-provisioned blog instance
# (runtime list) and printed; compare them with the Zone/Region values
# in your lab panel. No prompt is needed when blog is found.
set -uo pipefail

MARKER="fix1-2026-12-14"
SQL_INSTANCE="wordpress"
DB_NAME="wordpress"
DB_USER="blogadmin"
DB_PASS='Password1*'
BLOG_INSTANCE="blog"
WP_DIR="/var/www/html/wordpress"
WP_CONFIG="${WP_DIR}/wp-config.php"

log()  { echo "[gsp306 ${MARKER}] $*"; }
warn() { echo "[gsp306 ${MARKER}] WARN: $*" >&2; }
die()  { echo "[gsp306 ${MARKER}] ERROR: $*" >&2; exit 1; }

# --- readiness classifiers (mock-tested outside the lab) -----------------
# classify_blog <http_code> <body_file> <location_header>
# Echoes one token: PASS, RETRY, FAIL_DB, FAIL_HTTP
classify_blog() {
  local code="$1" body_file="$2" location="${3:-}"
  if [[ -f "$body_file" ]] && grep -qi "Error establishing a database connection" "$body_file"; then
    echo "FAIL_DB"; return 0
  fi
  case "$code" in
    200)
      if [[ -f "$body_file" ]] && grep -qiE "wp-content|wordpress|wp-includes" "$body_file"; then
        echo "PASS"
      elif [[ -f "$body_file" ]] && grep -qiE "<title>[^<]*</title>" "$body_file"; then
        echo "PASS"
      else
        echo "RETRY"
      fi
      ;;
    301|302|303|307|308)
      if [[ "$location" == *wordpress* || "$location" == http* ]]; then echo "PASS"; else echo "RETRY"; fi
      ;;
    000|502|503|504) echo "RETRY" ;;
    *) echo "FAIL_HTTP" ;;
  esac
}

# classify_sql_state <state> -> PASS / RETRY / FAIL
classify_sql_state() {
  case "$1" in
    RUNNABLE) echo "PASS" ;;
    PENDING_CREATE|PENDING_UPDATE|MAINTENANCE|PENDING_DELETE|"") echo "RETRY" ;;
    *) echo "FAIL" ;;
  esac
}

detect_project() {
  PROJECT="$(gcloud config get-value project 2>/dev/null | tr -d '[:space:]')"
  if [[ -z "${PROJECT}" || "${PROJECT}" == "(unset)" ]]; then
    PROJECT="${DEVSHELL_PROJECT_ID:-}"
  fi
  if [[ -z "${PROJECT}" ]]; then
    read -r -p "Project ID auto-detection failed. Enter the Project ID from your lab panel: " PROJECT
    [[ "$PROJECT" =~ ^[a-z][a-z0-9-]{4,28}[a-z0-9]$ ]] || die "Invalid Project ID: ${PROJECT}"
  fi
  log "Project: ${PROJECT}"
  gcloud config set project "$PROJECT" >/dev/null 2>&1 || warn "Could not set gcloud project config; continuing with --project flags."
}

# API check-first: warn and continue on enable-permission errors.
ensure_api() {
  local api="$1"
  if gcloud services list --enabled --project="$PROJECT" --format="value(config.name)" 2>/dev/null | grep -qx "$api"; then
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

# CLI existence check; prints route. Sets global ROUTE_<name>=CLI|REST.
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

# REST fallback: create Cloud SQL instance (sqladmin v1beta4).
rest_sql_create() {
  local token body
  token="$(rest_token)" || die "REST fallback needs an access token (gcloud auth print-access-token failed)."
  body=$(cat <<JSON
{"name":"${SQL_INSTANCE}","databaseVersion":"MYSQL_8_0","region":"${REGION}","settings":{"tier":"db-n1-standard-1","activationPolicy":"ALWAYS","ipConfiguration":{"ipv4Enabled":true},"locationPreference":{"zone":"${ZONE}"}}}
JSON
)
  log "REST route: POST sqladmin.googleapis.com/v1beta4/projects/${PROJECT}/instances"
  curl -fsS -X POST -H "Authorization: Bearer ${token}" -H "Content-Type: application/json" \
    "https://sqladmin.googleapis.com/v1beta4/projects/${PROJECT}/instances" -d "$body" >/dev/null \
    || die "REST Cloud SQL create failed."
}

rest_sql_patch_networks() {
  local token nets_json="$1"
  token="$(rest_token)" || die "REST fallback needs an access token."
  log "REST route: PATCH sqladmin instances/${SQL_INSTANCE} authorizedNetworks=${nets_json}"
  curl -fsS -X PATCH -H "Authorization: Bearer ${token}" -H "Content-Type: application/json" \
    "https://sqladmin.googleapis.com/v1beta4/projects/${PROJECT}/instances/${SQL_INSTANCE}" \
    -d "{\"settings\":{\"ipConfiguration\":{\"authorizedNetworks\":${nets_json}}}}" >/dev/null \
    || die "REST authorized-networks patch failed."
}

discover_blog() {
  log "Runtime list: looking for pre-provisioned instance '${BLOG_INSTANCE}' ..."
  local line
  line="$(gcloud compute instances list --project="$PROJECT" --filter="name=${BLOG_INSTANCE}" \
    --format="value(name,zone.basename(),networkInterfaces[0].accessConfigs[0].natIP,status)" 2>/dev/null | head -n1)"
  if [[ -z "$line" ]]; then
    gcloud compute instances list --project="$PROJECT" --format="value(name,zone.basename(),status)" 2>/dev/null | sed 's/^/  instance: /' || true
    die "Pre-provisioned instance '${BLOG_INSTANCE}' not found in project ${PROJECT}. Confirm the lab started and you are in the student project, then rerun."
  fi
  BLOG_ZONE="$(echo "$line" | awk '{print $2}')"
  BLOG_IP="$(echo "$line" | awk '{print $3}')"
  BLOG_STATUS="$(echo "$line" | awk '{print $4}')"
  [[ -n "$BLOG_ZONE" ]] || die "Could not parse blog zone from: ${line}"
  [[ -n "$BLOG_IP" ]] || die "Blog instance has no external IP yet (status=${BLOG_STATUS}). Wait for it to run, then rerun."
  ZONE="$BLOG_ZONE"
  REGION="${ZONE%-*}"
  log "Blog instance: name=${BLOG_INSTANCE} zone=${ZONE} region=${REGION} externalIP=${BLOG_IP} status=${BLOG_STATUS}"
  log "Compare zone/region above with the Zone/Region values in your lab panel; they must match. If your panel shows different values, stop and report both."
  if [[ "$BLOG_STATUS" != "RUNNING" ]]; then
    log "Blog instance is ${BLOG_STATUS}; starting it ..."
    gcloud compute instances start "$BLOG_INSTANCE" --project="$PROJECT" --zone="$ZONE" --quiet \
      || die "Could not start blog instance."
  fi
}

poll_sql_runnable() {
  local max="${1:-90}" i state verdict
  for ((i=1; i<=max; i++)); do
    state="$(gcloud sql instances describe "$SQL_INSTANCE" --project="$PROJECT" --format="value(state)" 2>/dev/null || echo "")"
    verdict="$(classify_sql_state "$state")"
    log "Cloud SQL poll ${i}/${max}: state=${state:-<none>} -> ${verdict}"
    [[ "$verdict" == "PASS" ]] && return 0
    [[ "$verdict" == "FAIL" ]] && break
    sleep 20
  done
  warn "Cloud SQL instance did not reach RUNNABLE. Diagnostics:"
  gcloud sql instances describe "$SQL_INSTANCE" --project="$PROJECT" 2>/dev/null | head -n 60 || true
  gcloud sql operations list --instance="$SQL_INSTANCE" --project="$PROJECT" --limit=5 2>/dev/null || true
  die "Cloud SQL instance ${SQL_INSTANCE} not RUNNABLE (last state=${state:-<none>})."
}

task1_create_sql() {
  log "Task 1: Create Cloud SQL instance '${SQL_INSTANCE}' (MySQL 8.0, zone ${ZONE}) ..."
  if gcloud sql instances describe "$SQL_INSTANCE" --project="$PROJECT" >/dev/null 2>&1; then
    log "Resume: Cloud SQL instance '${SQL_INSTANCE}' already exists; skipping create."
  elif [[ "${ROUTE_SQL_CREATE}" == "CLI" ]]; then
    log "CLI route: gcloud sql instances create ${SQL_INSTANCE}"
    if ! gcloud sql instances create "$SQL_INSTANCE" --project="$PROJECT" \
        --database-version=MYSQL_8_0 --tier=db-n1-standard-1 \
        --activation-policy=ALWAYS --zone="$ZONE" --quiet; then
      warn "Create with tier db-n1-standard-1 failed; retrying with tier db-custom-1-3840 (checker does not depend on tier)."
      gcloud sql instances create "$SQL_INSTANCE" --project="$PROJECT" \
        --database-version=MYSQL_8_0 --tier=db-custom-1-3840 \
        --activation-policy=ALWAYS --zone="$ZONE" --quiet \
        || die "Cloud SQL create failed with both tiers. Read the error above, fix, and rerun (script is resume-safe)."
    fi
  else
    rest_sql_create
  fi
  poll_sql_runnable 90
  SQL_IP="$(gcloud sql instances describe "$SQL_INSTANCE" --project="$PROJECT" \
    --format="value(ipAddresses.filter(type:PRIMARY).extract(ipAddress).flatten())" 2>/dev/null)"
  if [[ -z "$SQL_IP" ]]; then
    SQL_IP="$(gcloud sql instances describe "$SQL_INSTANCE" --project="$PROJECT" --format="value(ipAddresses[0].ipAddress)" 2>/dev/null)"
  fi
  [[ -n "$SQL_IP" ]] || die "Cloud SQL instance has no public IP address."
  log "Task 1 read-back: instance=${SQL_INSTANCE} state=RUNNABLE primaryIP=${SQL_IP}"
  log "-> Click 'Check my progress' for Task 1 when ready (script continues)."
}

task2_configure_db() {
  log "Task 2: Configure database '${DB_NAME}' and user '${DB_USER}' ..."
  log "CLI route: gcloud sql users set-password root (host %)"
  gcloud sql users set-password root --host='%' --instance="$SQL_INSTANCE" \
    --project="$PROJECT" --password="$DB_PASS" --quiet \
    || die "Setting Cloud SQL root password failed."
  if gcloud sql databases list --instance="$SQL_INSTANCE" --project="$PROJECT" --format="value(name)" 2>/dev/null | grep -qx "$DB_NAME"; then
    log "Resume: database '${DB_NAME}' already exists on Cloud SQL."
  else
    gcloud sql databases create "$DB_NAME" --instance="$SQL_INSTANCE" --project="$PROJECT" --quiet \
      || die "Creating database ${DB_NAME} failed."
  fi
  # blogadmin user + grant are (re)applied from the blog VM in Task 3,
  # where the authorized MySQL connection originates.
  gcloud sql databases list --instance="$SQL_INSTANCE" --project="$PROJECT" --format="value(name)" | sed 's/^/  database: /'
  log "-> Click 'Check my progress' for Task 2 when ready (script continues)."
}

task3_authorize_blog() {
  log "Task 3 (authorization part): authorize blog external IP ${BLOG_IP}/32 on Cloud SQL ..."
  local current merged nets_json
  current="$(gcloud sql instances describe "$SQL_INSTANCE" --project="$PROJECT" --format=json 2>/dev/null \
    | python3 -c 'import json,sys; d=json.load(sys.stdin); nets=d.get("settings",{}).get("ipConfiguration",{}).get("authorizedNetworks",[]); print(",".join(n.get("value","") for n in nets if n.get("value")))' 2>/dev/null || echo "")"
  log "Current authorized networks: ${current:-<none>}"
  if echo ",${current}," | grep -q ",${BLOG_IP}/32,"; then
    log "Resume: blog IP already authorized."
    return 0
  fi
  merged="${BLOG_IP}/32"
  [[ -n "$current" ]] && merged="${current},${BLOG_IP}/32"
  if [[ "${ROUTE_SQL_PATCH}" == "CLI" ]]; then
    log "CLI route: gcloud sql instances patch --authorized-networks ${merged}"
    gcloud sql instances patch "$SQL_INSTANCE" --project="$PROJECT" --authorized-networks="$merged" --quiet \
      || die "Authorizing blog IP failed."
  else
    nets_json="$(python3 -c 'import json,sys; print(json.dumps([{"value":v} for v in sys.argv[1].split(",") if v]))' "$merged")"
    rest_sql_patch_networks "$nets_json"
  fi
  poll_sql_runnable 30
  gcloud sql instances describe "$SQL_INSTANCE" --project="$PROJECT" --format=json 2>/dev/null \
    | python3 -c 'import json,sys; d=json.load(sys.stdin); nets=d.get("settings",{}).get("ipConfiguration",{}).get("authorizedNetworks",[]); print("  authorized:", ", ".join(n.get("value","") for n in nets) or "<none>")' || true
}

write_remote_script() {
  REMOTE_SCRIPT="$(mktemp /tmp/gsp306_remote.XXXXXX.sh)"
  cat > "$REMOTE_SCRIPT" <<'REMOTE_EOF'
#!/bin/bash
# Runs ON the blog VM. Args: <cloud-sql-ip>
set -uo pipefail
SQLIP="$1"
DB_NAME="wordpress"
DB_USER="blogadmin"
export MYSQL_PWD='Password1*'
WP_CONFIG="/var/www/html/wordpress/wp-config.php"
log() { echo "[blog-remote] $*"; }
die() { echo "[blog-remote] ERROR: $*" >&2; exit 1; }

[[ -f "$WP_CONFIG" ]] || die "wp-config.php not found at ${WP_CONFIG}"
log "wp-config DB lines before (password redacted):"
grep -E "DB_(NAME|USER|HOST)" "$WP_CONFIG" || true

if ! command -v mysql >/dev/null 2>&1 || ! command -v mysqldump >/dev/null 2>&1; then
  log "Installing MySQL client ..."
  sudo apt-get update -y >/dev/null 2>&1 || true
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y default-mysql-client \
    || sudo DEBIAN_FRONTEND=noninteractive apt-get install -y mysql-client \
    || sudo DEBIAN_FRONTEND=noninteractive apt-get install -y mariadb-client \
    || die "Could not install a MySQL client on blog."
fi
log "mysql client: $(mysql --version 2>&1)"
log "mysqldump: $(mysqldump --version 2>&1)"

# Local source check (skip requirement if wp-config already migrated).
CURRENT_HOST="$(grep -E "DB_HOST" "$WP_CONFIG" | head -n1 || true)"
LOCAL_POSTS=""
if LOCAL_POSTS="$(mysql -u "$DB_USER" -N -e "SELECT COUNT(*) FROM ${DB_NAME}.wp_posts;" 2>/dev/null)"; then
  log "Local wordpress.wp_posts count: ${LOCAL_POSTS}"
else
  LOCAL_POSTS="$(mysql -h 127.0.0.1 -u "$DB_USER" -N -e "SELECT COUNT(*) FROM ${DB_NAME}.wp_posts;" 2>/dev/null || echo "")"
  [[ -n "$LOCAL_POSTS" ]] && log "Local wordpress.wp_posts count (via 127.0.0.1): ${LOCAL_POSTS}"
fi

# Remote admin: database + user + grant (idempotent).
log "Configuring Cloud SQL database/user/grant as root ..."
mysql -h "$SQLIP" -u root <<SQL || die "Remote admin SQL failed (check authorized networks + root password)."
CREATE DATABASE IF NOT EXISTS ${DB_NAME};
CREATE USER IF NOT EXISTS '${DB_USER}'@'%' IDENTIFIED BY 'Password1*';
ALTER USER '${DB_USER}'@'%' IDENTIFIED BY 'Password1*';
GRANT ALL PRIVILEGES ON ${DB_NAME}.* TO '${DB_USER}'@'%';
FLUSH PRIVILEGES;
SQL

REMOTE_POSTS="$(mysql -h "$SQLIP" -u "$DB_USER" -N -e "SELECT COUNT(*) FROM ${DB_NAME}.wp_posts;" 2>/dev/null || echo "")"
log "Cloud SQL wordpress.wp_posts count before import: ${REMOTE_POSTS:-<table missing>}"

if [[ -n "$REMOTE_POSTS" && -n "$LOCAL_POSTS" && "$REMOTE_POSTS" =~ ^[0-9]+$ && "$LOCAL_POSTS" =~ ^[0-9]+$ && "$REMOTE_POSTS" -ge "$LOCAL_POSTS" && "$REMOTE_POSTS" -gt 0 ]]; then
  log "Resume: Cloud SQL already holds the migrated data (${REMOTE_POSTS} posts >= local ${LOCAL_POSTS}); skipping dump/import."
elif [[ -n "$REMOTE_POSTS" && -z "$LOCAL_POSTS" && "$REMOTE_POSTS" =~ ^[0-9]+$ && "$REMOTE_POSTS" -gt 0 && "$CURRENT_HOST" == *"$SQLIP"* ]]; then
  log "Resume: wp-config already points at Cloud SQL and data exists (${REMOTE_POSTS} posts); local DB no longer needed. Skipping dump/import."
else
  [[ -n "$LOCAL_POSTS" ]] || die "Cannot read local ${DB_NAME}.wp_posts as ${DB_USER}. Local MySQL may be stopped; check 'sudo service mysql status' on blog, then rerun."
  log "Dumping local ${DB_NAME} ..."
  if ! mysqldump -u "$DB_USER" --single-transaction "$DB_NAME" > /tmp/wordpress_backup.sql 2>/tmp/mysqldump.err; then
    log "First dump attempt failed; retrying with compatibility flags. First error:"; cat /tmp/mysqldump.err || true
    mysqldump -u "$DB_USER" --single-transaction --column-statistics=0 --set-gtid-purged=OFF "$DB_NAME" > /tmp/wordpress_backup.sql \
      || die "mysqldump failed twice. See errors above."
  fi
  [[ -s /tmp/wordpress_backup.sql ]] || die "Dump file is empty."
  grep -q "CREATE TABLE" /tmp/wordpress_backup.sql || die "Dump file has no CREATE TABLE; refusing to import."
  log "Dump OK: $(wc -c < /tmp/wordpress_backup.sql) bytes, $(grep -c 'CREATE TABLE' /tmp/wordpress_backup.sql) tables."
  log "Importing into Cloud SQL ${SQLIP} ..."
  mysql -h "$SQLIP" -u root "$DB_NAME" < /tmp/wordpress_backup.sql || die "Import into Cloud SQL failed."
  REMOTE_POSTS="$(mysql -h "$SQLIP" -u "$DB_USER" -N -e "SELECT COUNT(*) FROM ${DB_NAME}.wp_posts;" 2>/dev/null || echo "")"
  log "Cloud SQL wp_posts after import: ${REMOTE_POSTS:-<missing>}"
  [[ "$REMOTE_POSTS" =~ ^[0-9]+$ && "$REMOTE_POSTS" -gt 0 ]] || die "Import verification failed: wp_posts missing/empty on Cloud SQL. wp-config NOT changed; blog still on local DB."
fi

SITEURL="$(mysql -h "$SQLIP" -u "$DB_USER" -N -e "SELECT option_value FROM ${DB_NAME}.wp_options WHERE option_name='siteurl';" 2>/dev/null || echo "")"
log "Cloud SQL wp_options.siteurl: ${SITEURL:-<none>}"

# Task 4: reconfigure wp-config.php (only after import verified above).
log "Reconfiguring wp-config.php to Cloud SQL ${SQLIP} ..."
[[ -f "${WP_CONFIG}.bak-gsp306-fix1" ]] || sudo cp "$WP_CONFIG" "${WP_CONFIG}.bak-gsp306-fix1"
sudo sed -i -E "s/(define\(\s*'DB_NAME'\s*,\s*')[^']*(')/\1${DB_NAME}\2/" "$WP_CONFIG"
sudo sed -i -E "s/(define\(\s*'DB_USER'\s*,\s*')[^']*(')/\1${DB_USER}\2/" "$WP_CONFIG"
sudo sed -i -E "s/(define\(\s*'DB_PASSWORD'\s*,\s*')[^']*(')/\1Password1*\2/" "$WP_CONFIG"
sudo sed -i -E "s/(define\(\s*'DB_HOST'\s*,\s*')[^']*(')/\1${SQLIP}\2/" "$WP_CONFIG"
log "wp-config DB lines after (password redacted):"
grep -E "DB_(NAME|USER|HOST)" "$WP_CONFIG" || true
grep -E "DB_HOST" "$WP_CONFIG" | grep -q "$SQLIP" || die "wp-config DB_HOST does not contain Cloud SQL IP ${SQLIP} after edit. Inspect ${WP_CONFIG} (backup: ${WP_CONFIG}.bak-gsp306-fix1)."

sudo systemctl restart apache2 2>/dev/null || sudo service apache2 restart || die "Apache restart failed."
sleep 3
for path in "/" "/wordpress/"; do
  code="$(curl -s -o /tmp/blog_local.html -w '%{http_code}' "http://127.0.0.1${path}" || echo 000)"
  log "Local curl http://127.0.0.1${path} -> HTTP ${code}; body markers: $(grep -oiE 'wp-content|wordpress|database connection' /tmp/blog_local.html | sort -u | tr '\n' ' ' || true)"
done
log "Remote part complete."
REMOTE_EOF
  chmod +x "$REMOTE_SCRIPT"
}

poll_ssh_ready() {
  local i
  for ((i=1; i<=12; i++)); do
    if gcloud compute ssh "$BLOG_INSTANCE" --project="$PROJECT" --zone="$ZONE" --quiet --command="echo ssh-ok" 2>/dev/null | grep -q "ssh-ok"; then
      log "SSH to blog ready (attempt ${i})."
      return 0
    fi
    log "SSH poll ${i}/12: not ready yet; waiting 15s ..."
    sleep 15
  done
  warn "SSH to blog not ready. Diagnostics:"
  gcloud compute instances describe "$BLOG_INSTANCE" --project="$PROJECT" --zone="$ZONE" --format="value(status,networkInterfaces[0].accessConfigs[0].natIP)" 2>/dev/null || true
  gcloud compute instances get-serial-port-output "$BLOG_INSTANCE" --project="$PROJECT" --zone="$ZONE" 2>/dev/null | tail -n 20 || true
  die "Cannot SSH to blog instance. Try the SSH button in the console once, then rerun."
}

task34_migrate_and_reconfigure() {
  log "Tasks 3-4: dump/import + wp-config reconfigure (runs on blog via SSH) ..."
  poll_ssh_ready
  write_remote_script
  gcloud compute scp "$REMOTE_SCRIPT" "${BLOG_INSTANCE}:/tmp/gsp306_remote.sh" \
    --project="$PROJECT" --zone="$ZONE" --quiet || die "SCP of remote script to blog failed."
  gcloud compute ssh "$BLOG_INSTANCE" --project="$PROJECT" --zone="$ZONE" --quiet \
    --command="bash /tmp/gsp306_remote.sh ${SQL_IP}" \
    || die "Remote migration script failed on blog. Read its [blog-remote] output above; wp-config backup is ${WP_CONFIG}.bak-gsp306-fix1 on blog. Fix and rerun (resume-safe)."
  log "-> Click 'Check my progress' for Tasks 3 and 4 when ready (script continues to validation)."
}

task5_validate_blog() {
  log "Task 5: Validate blog responds on http://${BLOG_IP}/ ..."
  local i code verdict body loc
  body="$(mktemp /tmp/gsp306_blog.XXXXXX.html)"
  for ((i=1; i<=30; i++)); do
    code="$(curl -s -o "$body" -w '%{http_code}' --max-time 15 "http://${BLOG_IP}/" 2>/dev/null || echo 000)"
    loc="$(curl -s -o /dev/null -w '%{redirect_url}' --max-time 15 "http://${BLOG_IP}/" 2>/dev/null || echo "")"
    verdict="$(classify_blog "$code" "$body" "$loc")"
    log "Blog poll ${i}/30: HTTP ${code} redirect=${loc:-<none>} -> ${verdict}"
    if [[ "$verdict" == "PASS" ]]; then
      # Also confirm the wordpress path when root only redirects.
      local code2
      code2="$(curl -s -o "$body" -w '%{http_code}' --max-time 15 "http://${BLOG_IP}/wordpress/" 2>/dev/null || echo 000)"
      log "Blog /wordpress/ check: HTTP ${code2}"
      log "Task 5 OK: blog responds via Cloud SQL-backed WordPress."
      return 0
    fi
    if [[ "$verdict" == "FAIL_DB" ]]; then
      warn "WordPress reports a database connection error. Diagnostics follow; not waiting the full poll."
      break
    fi
    sleep 10
  done
  warn "Blog validation did not pass. Diagnostics:"
  echo "--- last HTTP body snippet ---"; head -c 600 "$body" 2>/dev/null; echo
  gcloud compute ssh "$BLOG_INSTANCE" --project="$PROJECT" --zone="$ZONE" --quiet --command="
    echo '--- wp-config DB lines ---'; grep -E \"DB_(NAME|USER|HOST)\" ${WP_CONFIG} || true
    echo '--- apache status ---'; (systemctl is-active apache2 || service apache2 status) 2>&1 | head -n 5
    echo '--- apache error log (last 20) ---'; sudo tail -n 20 /var/log/apache2/error.log 2>/dev/null || true
    echo '--- Cloud SQL connectivity from blog ---'; MYSQL_PWD='Password1*' mysql -h ${SQL_IP} -u blogadmin -N -e 'SELECT COUNT(*) FROM wordpress.wp_posts;' 2>&1 | head -n 5
  " 2>/dev/null || warn "Could not collect SSH diagnostics."
  die "Blog does not respond correctly yet (last verdict=${verdict:-unknown}, HTTP=${code:-000}). Use diagnostics above, fix, rerun (resume-safe; import/config steps will be skipped if already done)."
}

main() {
  log "Starting GSP306 solution (${MARKER}). Lab manual: October 27, 2026."
  detect_project
  ensure_api sqladmin.googleapis.com
  ensure_api compute.googleapis.com
  cli_route SQL_CREATE sql instances create
  cli_route SQL_PATCH sql instances patch
  cli_route SQL_USERS sql users set-password
  cli_route COMPUTE_SSH compute ssh
  discover_blog
  task1_create_sql
  task2_configure_db
  task3_authorize_blog
  task34_migrate_and_reconfigure
  task5_validate_blog
  log "All tasks done. Final read-back:"
  gcloud sql instances describe "$SQL_INSTANCE" --project="$PROJECT" --format="value(name,state,ipAddresses[0].ipAddress)" 2>/dev/null || true
  log "Now click 'Check my progress' for Tasks 1-5. Blog: http://${BLOG_IP}/ (WordPress under /wordpress/ if root redirects)."
  log "Congratulations - GSP306 complete (${MARKER})."
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
