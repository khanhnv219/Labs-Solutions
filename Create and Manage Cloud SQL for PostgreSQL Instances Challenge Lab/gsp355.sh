#!/bin/bash
# GSP355 - Create and Manage Cloud SQL for PostgreSQL Instances: Challenge Lab
# Hybrid flow: script prepares source VM (Task 1 prep), pauses for the
# Database Migration Service job + promote in Console (Tasks 1-2), then
# patches IAM auth / authorized network / PITR and clones (Tasks 3-4).
set -Eeuo pipefail
trap 'echo "ERROR: script stopped at line $LINENO: $BASH_COMMAND" >&2' ERR

echo "=== GSP355 solution fix2-2026-12-12 ==="
echo "Values that only appear after Start Lab are asked with read -p below."
echo "Press Enter to accept a detected default shown in [brackets]."
echo

step() { echo; echo ">>> $1"; echo; }
warn() { echo "WARNING: $1" >&2; }

# ---------- Prompts: project / migration user ----------
DEF_PROJECT="$(gcloud config get-value project 2>/dev/null || true)"
read -rp "Project ID [$DEF_PROJECT]: " PROJECT_ID || true
PROJECT_ID="${PROJECT_ID:-$DEF_PROJECT}"
[ -n "$PROJECT_ID" ] || { echo "Project ID is required." >&2; exit 1; }
gcloud config set project "$PROJECT_ID" >/dev/null
echo "Project: $PROJECT_ID"

read -rp "Migration user name shown on lab page (Task 1): " MIGRATION_USER || true
[ -n "${MIGRATION_USER:-}" ] || { echo "Migration user name is required (see lab page)." >&2; exit 1; }
read -rsp "Migration user password shown on lab page (input hidden): " MIGRATION_PASSWORD || true
echo
[ -n "${MIGRATION_PASSWORD:-}" ] || { echo "Migration user password is required (see lab page)." >&2; exit 1; }
echo "Migration user: $MIGRATION_USER"

# ---------- APIs: check first, never stop on enable permission ----------
step "Checking APIs (Qwiklabs usually pre-enables these)"
REQUIRED_APIS="datamigration.googleapis.com servicenetworking.googleapis.com sqladmin.googleapis.com compute.googleapis.com"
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
    || warn "Could not enable APIs (no permission?). Continuing - lab APIs are usually pre-enabled; if a later step fails with API-not-enabled, enable it in Console."
else
  echo "All required APIs are already enabled."
fi
echo "API step done. Continuing to Task 1 source preparation..."

# ---------- Detect source VM ----------
step "Detecting source VM postgres-vm"
VM_NAME="$(gcloud compute instances list --project="$PROJECT_ID" --format='value(name)' 2>/dev/null | grep -ix 'postgres-vm' | head -n 1 || true)"
if [ -z "$VM_NAME" ]; then
  VM_NAME="$(gcloud compute instances list --project="$PROJECT_ID" --format='value(name)' 2>/dev/null | grep -i postgres | head -n 1 || true)"
fi
[ -n "$VM_NAME" ] || { echo "No postgres VM found in project $PROJECT_ID. Did the lab finish provisioning?" >&2; exit 1; }
ZONE="$(gcloud compute instances list --project="$PROJECT_ID" --filter="name=$VM_NAME" --format='value(zone)' | head -n 1)"
REGION="${ZONE%-*}"
INTERNAL_IP="$(gcloud compute instances describe "$VM_NAME" --project="$PROJECT_ID" --zone="$ZONE" --format='value(networkInterfaces[0].networkIP)')"
EXTERNAL_IP="$(gcloud compute instances describe "$VM_NAME" --project="$PROJECT_ID" --zone="$ZONE" --format='value(networkInterfaces[0].accessConfigs[0].natIP)')"
echo "VM: $VM_NAME  Zone: $ZONE  Region: $REGION"
echo "Internal IP: $INTERNAL_IP"
echo "External IP: $EXTERNAL_IP"

read -rp "Region shown on lab page for connection profile / destination [$REGION]: " LAB_REGION || true
LAB_REGION="${LAB_REGION:-$REGION}"
echo "Lab region: $LAB_REGION"

echo "Waiting for SSH to $VM_NAME (up to ~5 minutes)..."
SSH_OK=""
for i in $(seq 1 60); do
  if gcloud compute ssh "$VM_NAME" --project="$PROJECT_ID" --zone="$ZONE" --quiet --command="echo ok" >/dev/null 2>&1; then
    SSH_OK=1; echo "SSH ready."; break
  fi
  echo "  SSH not ready yet ($i/60), waiting 5s..."
  sleep 5
done
[ -n "$SSH_OK" ] || { echo "SSH to $VM_NAME did not become ready in time." >&2; exit 1; }

# ---------- Prepare source PostgreSQL on the VM ----------
step "Task 1 prep: pglogical, config, migration user, grants, primary keys"
SETUP_FILE="$(mktemp /tmp/gsp355_setup_vm.XXXXXX.sh)"
cat > "$SETUP_FILE" <<'EOF_SETUP'
#!/bin/bash
set -Eeuo pipefail
trap 'echo "ERROR on VM at line $LINENO: $BASH_COMMAND" >&2' ERR
: "${MIGRATION_USER:?MIGRATION_USER not set}"
: "${MIGRATION_PASSWORD:?MIGRATION_PASSWORD not set}"

PG_VERSION="$(ls /etc/postgresql/ | sort -V | tail -n 1)"
CONF_DIR="/etc/postgresql/$PG_VERSION/main"
echo "PostgreSQL version: $PG_VERSION  Config dir: $CONF_DIR"

export DEBIAN_FRONTEND=noninteractive
if dpkg -s "postgresql-${PG_VERSION}-pglogical" >/dev/null 2>&1; then
  echo "pglogical package already installed."
else
  echo "Installing postgresql-${PG_VERSION}-pglogical ..."
  sudo apt-get update -qq
  sudo apt-get install -y -qq "postgresql-${PG_VERSION}-pglogical"
fi

# postgresql.conf: append a marked block once (idempotent on re-run).
if sudo grep -q 'gsp355 pglogical settings' "$CONF_DIR/postgresql.conf"; then
  echo "postgresql.conf already has gsp355 pglogical settings."
else
  sudo tee -a "$CONF_DIR/postgresql.conf" >/dev/null <<'EOF_CONF'

# gsp355 pglogical settings
shared_preload_libraries = 'pglogical'
wal_level = logical
max_worker_processes = 10
max_replication_slots = 10
max_wal_senders = 10
wal_sender_timeout = 0
listen_addresses = '*'
EOF_CONF
  echo "Appended pglogical settings to postgresql.conf."
fi

# pg_hba.conf: allow access from all hosts (lab requirement).
sudo grep -qE '^host[[:space:]]+all[[:space:]]+all[[:space:]]+0\.0\.0\.0/0' "$CONF_DIR/pg_hba.conf" \
  || echo "host all all 0.0.0.0/0 scram-sha-256" | sudo tee -a "$CONF_DIR/pg_hba.conf" >/dev/null
sudo grep -qE '^host[[:space:]]+replication[[:space:]]+all[[:space:]]+0\.0\.0\.0/0' "$CONF_DIR/pg_hba.conf" \
  || echo "host replication all 0.0.0.0/0 scram-sha-256" | sudo tee -a "$CONF_DIR/pg_hba.conf" >/dev/null
echo "pg_hba.conf allows all hosts."

echo "Restarting PostgreSQL..."
sudo systemctl restart postgresql || sudo systemctl restart "postgresql@${PG_VERSION}-main"
sleep 3
PRELOAD="$(sudo -u postgres psql -tAc "SHOW shared_preload_libraries")"
WAL_LEVEL="$(sudo -u postgres psql -tAc "SHOW wal_level")"
echo "shared_preload_libraries = $PRELOAD"
echo "wal_level = $WAL_LEVEL"
printf '%s' "$PRELOAD" | grep -q pglogical || { echo "FATAL: pglogical not loaded after restart" >&2; exit 1; }
[ "$WAL_LEVEL" = "logical" ] || { echo "FATAL: wal_level=$WAL_LEVEL, must be logical" >&2; exit 1; }
# PostgreSQL security releases (14.24+/15.19+/16.15+/17.11+/18.6+, CVE-2026-6471)
# add output_plugin_libraries, default 'pgoutput, test_decoding' only.
# pglogical_output is refused ("may not be used as an output plugin") unless
# listed. Parameter does not exist on older releases - setting it there
# stops the server starting, so only set it when the server knows it.
OUT_PLUGINS="$(sudo -u postgres psql -tAc "SELECT current_setting('output_plugin_libraries', true)" || true)"
echo "output_plugin_libraries = ${OUT_PLUGINS:-<parameter not present on this release>}"
if [ -n "$OUT_PLUGINS" ] && ! printf '%s' "$OUT_PLUGINS" | grep -q pglogical_output; then
  echo "Adding pglogical_output to output_plugin_libraries..."
  echo "output_plugin_libraries = 'pgoutput, test_decoding, pglogical_output'" | sudo tee -a "$CONF_DIR/postgresql.conf" >/dev/null
  sudo -u postgres psql -tAc "SELECT pg_reload_conf()" >/dev/null
  sleep 2
  OUT_PLUGINS="$(sudo -u postgres psql -tAc "SELECT current_setting('output_plugin_libraries', true)")"
  echo "output_plugin_libraries now = $OUT_PLUGINS"
  printf '%s' "$OUT_PLUGINS" | grep -q pglogical_output || { echo "FATAL: pglogical_output still not allowed" >&2; exit 1; }
fi
sudo -u postgres psql -c "SHOW max_replication_slots" -c "SHOW max_wal_senders" -c "SHOW max_worker_processes" -c "SHOW wal_sender_timeout"

# Migration user (create or update password), replication role.
sudo -u postgres psql -v ON_ERROR_STOP=1 \
  -v mig_user="$MIGRATION_USER" -v mig_pass="$MIGRATION_PASSWORD" <<'SQL_USER'
SELECT format('CREATE USER %I PASSWORD %L', :'mig_user', :'mig_pass')
WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = :'mig_user') \gexec
SELECT format('ALTER USER %I WITH PASSWORD %L LOGIN REPLICATION SUPERUSER', :'mig_user', :'mig_pass') \gexec
ALTER DATABASE orders OWNER TO :"mig_user";
SQL_USER
echo "Migration user $MIGRATION_USER ready (replication)."

# Extension + grants in EVERY non-template database. DMS migrates all
# databases except template0/template1 - configuring only postgres+orders
# fails with "failed to sync all databases" if the VM also has e.g.
# gmemegen_db (same VM image as the DMS lab GSP918).
ALL_DBS="$(sudo -u postgres psql -tAc "SELECT datname FROM pg_database WHERE datistemplate=false AND datallowconn ORDER BY datname")"
echo "Databases DMS will migrate:"; printf '  %s\n' $ALL_DBS
for DB in $ALL_DBS; do
  echo "Configuring database: $DB"
  sudo -u postgres psql -d "$DB" -v ON_ERROR_STOP=1 -v mig_user="$MIGRATION_USER" <<'SQL_GRANT'
CREATE EXTENSION IF NOT EXISTS pglogical;
GRANT USAGE ON SCHEMA public TO :"mig_user";
GRANT ALL ON SCHEMA public TO :"mig_user";
GRANT SELECT ON ALL TABLES IN SCHEMA public TO :"mig_user";
GRANT ALL ON ALL TABLES IN SCHEMA public TO :"mig_user";
GRANT SELECT ON ALL SEQUENCES IN SCHEMA public TO :"mig_user";
GRANT USAGE ON SCHEMA pglogical TO PUBLIC;
GRANT USAGE ON SCHEMA pglogical TO :"mig_user";
GRANT ALL ON ALL SEQUENCES IN SCHEMA public TO :"mig_user";
GRANT ALL ON SCHEMA pglogical TO :"mig_user";
GRANT SELECT ON ALL TABLES IN SCHEMA pglogical TO :"mig_user";
SQL_GRANT
done

# Table/sequence ownership in every migrated DB to the migration user.
for DB in $ALL_DBS; do
  for TBL in $(sudo -u postgres psql -d "$DB" -tAc "SELECT relname FROM pg_class WHERE relkind IN ('r','S') AND relnamespace='public'::regnamespace"); do
    echo "  owner: $DB.public.$TBL -> $MIGRATION_USER"
    sudo -u postgres psql -d "$DB" -v ON_ERROR_STOP=1 -c "ALTER TABLE public.\"$TBL\" OWNER TO \"$MIGRATION_USER\";" 2>/dev/null || sudo -u postgres psql -d "$DB" -v ON_ERROR_STOP=1 -c "ALTER SEQUENCE public.\"$TBL\" OWNER TO \"$MIGRATION_USER\";"
  done
done

# Ensure every table in every migrated DB has a primary key (DMS requirement).
for DB in $ALL_DBS; do
echo "Primary keys in database: $DB"
sudo -u postgres psql -d "$DB" <<'SQL_PK'
DO $$
DECLARE
  tbl_rec RECORD;
  col_rec RECORD;
  ok BOOLEAN;
BEGIN
  FOR tbl_rec IN
    SELECT pc.relname AS tbl
    FROM pg_class pc
    JOIN pg_namespace pn ON pn.oid = pc.relnamespace
    WHERE pc.relkind = 'r' AND pn.nspname = 'public'
      AND NOT EXISTS (
        SELECT 1 FROM pg_constraint con
        WHERE con.conrelid = pc.oid AND con.contype = 'p')
  LOOP
    ok := false;
    FOR col_rec IN
      SELECT pa.attname
      FROM pg_attribute pa
      WHERE pa.attrelid = format('public.%I', tbl_rec.tbl)::regclass
        AND pa.attnum > 0 AND NOT pa.attisdropped
        AND pa.atttypid IN ('int2'::regtype,'int4'::regtype,'int8'::regtype,
                            'text'::regtype,'varchar'::regtype,'bpchar'::regtype)
      ORDER BY (pa.attname = 'id') DESC, pa.attname
    LOOP
      EXECUTE format('SELECT count(*) = count(DISTINCT %I) FROM public.%I',
                     col_rec.attname, tbl_rec.tbl) INTO ok;
      IF ok THEN
        BEGIN
          EXECUTE format('ALTER TABLE public.%I ADD PRIMARY KEY (%I)',
                         tbl_rec.tbl, col_rec.attname);
          RAISE NOTICE 'PK on %.%', tbl_rec.tbl, col_rec.attname;
        EXCEPTION WHEN others THEN ok := false;
        END;
        EXIT WHEN ok;
      END IF;
    END LOOP;
    IF NOT ok THEN
      BEGIN
        EXECUTE format('ALTER TABLE public.%I ADD COLUMN IF NOT EXISTS gsp_pk bigint GENERATED ALWAYS AS IDENTITY', tbl_rec.tbl);
        EXECUTE format('ALTER TABLE public.%I ADD PRIMARY KEY (gsp_pk)', tbl_rec.tbl);
        RAISE NOTICE 'PK on %.gsp_pk (surrogate)', tbl_rec.tbl;
      EXCEPTION WHEN others THEN
        RAISE NOTICE 'FAILED PK on %: %', tbl_rec.tbl, SQLERRM;
      END;
    END IF;
  END LOOP;
END $$;
SQL_PK
done

MISSING=""
for DB in $ALL_DBS; do
  M="$(sudo -u postgres psql -d "$DB" -tAc "
  SELECT string_agg(c.relname, ', ')
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE c.relkind='r' AND n.nspname='public'
    AND NOT EXISTS (SELECT 1 FROM pg_constraint con
                    WHERE con.conrelid=c.oid AND con.contype='p')")"
  [ -n "$M" ] && MISSING="$MISSING $DB:[$M]"
done
if [ -n "$MISSING" ]; then
  echo "FATAL: tables still without PK:$MISSING" >&2
  exit 1
fi
echo "All tables in all migrated databases have a primary key."
echo "=== Source verification (check before creating DMS job) ==="
sudo -u postgres psql -c "SELECT rolname, rolsuper, rolreplication, rolcanlogin FROM pg_roles WHERE rolname='$MIGRATION_USER'"
for DB in $ALL_DBS; do
  echo "-- $DB --"
  sudo -u postgres psql -d "$DB" -tAc "SELECT 'pglogical extension: ' || coalesce((SELECT extversion FROM pg_extension WHERE extname='pglogical'),'MISSING')"
done
sudo -u postgres psql -c "SELECT slot_name, plugin, active FROM pg_replication_slots"
echo "VM preparation done."
EOF_SETUP

gcloud compute scp "$SETUP_FILE" "$VM_NAME":/tmp/gsp355_setup_vm.sh \
  --project="$PROJECT_ID" --zone="$ZONE" --quiet
# Pass lab values via a 600-perm env file on the VM, not in the process list.
ENV_FILE="$(mktemp /tmp/gsp355_env.XXXXXX)"
printf 'MIGRATION_USER=%q\nMIGRATION_PASSWORD=%q\n' "$MIGRATION_USER" "$MIGRATION_PASSWORD" > "$ENV_FILE"
chmod 600 "$ENV_FILE"
gcloud compute scp "$ENV_FILE" "$VM_NAME":/tmp/gsp355_env \
  --project="$PROJECT_ID" --zone="$ZONE" --quiet
rm -f "$ENV_FILE" "$SETUP_FILE"
gcloud compute ssh "$VM_NAME" --project="$PROJECT_ID" --zone="$ZONE" --quiet \
  --command="chmod 600 /tmp/gsp355_env && set -a && . /tmp/gsp355_env && set +a && bash /tmp/gsp355_setup_vm.sh; rc=\$?; rm -f /tmp/gsp355_env; exit \$rc"

echo
echo "Phase 1 complete - source orders DB on $VM_NAME is ready for DMS."
echo ">>> Check my progress: Task 1 (prepare source) sub-check, if shown separately <<<"

# ---------- Manual: DMS connection profile + continuous job + promote ----------
step "MANUAL in Console: Task 1 migration job, then Task 2 promote"
DEF_DEST="$(gcloud sql instances list --project="$PROJECT_ID" --format='value(name)' 2>/dev/null | grep -v pitr | head -n 1 || true)"
read -rp "Destination Cloud SQL instance ID shown on lab page (Existing instance) [$DEF_DEST]: " SQL_INSTANCE || true
SQL_INSTANCE="${SQL_INSTANCE:-$DEF_DEST}"
[ -n "$SQL_INSTANCE" ] || { echo "Destination instance ID is required (see lab page)." >&2; exit 1; }
echo "Destination instance: $SQL_INSTANCE"
cat <<EOF_MANUAL
  1. Console > Database Migration > Connection profiles > Create profile
     - Source type: PostgreSQL, Region: $LAB_REGION
     - Hostname/IP: $INTERNAL_IP   (internal IP of $VM_NAME)
     - Port: 5432, Username: $MIGRATION_USER
     - Password: the migration password from the lab page (entered above)
  2. Migration jobs > Create job
     - Job type: Continuous
     - Source: the connection profile above
     - Destination type: Existing instance
     - Destination Instance ID: $SQL_INSTANCE
       (wait while the private IP is allocated, then Create & Continue)
     - Connectivity method: VPC peering, VPC network: default
     - Test job, fix any errors, then Create & start job
  3. Wait until the job phase reaches CDC (initial dump done, replicating).
     >>> Check my progress: Task 1 <<<
  4. Promote the destination instance to stand-alone (Task 2).
     Wait until job status is Completed.
     >>> Check my progress: Task 2 <<<
EOF_MANUAL
read -rp "Press Enter when migration is promoted (Tasks 1-2 done)... " _ || true

# ---------- Task 3 + 4 prompts ----------
step "Task 3 IAM auth + Task 4 PITR: prompts"
DEF_EMAIL="$(gcloud auth list --filter=status:ACTIVE --format='value(account)' 2>/dev/null | head -n 1 || true)"
read -rp "Cloud SQL instance ID [$SQL_INSTANCE]: " _INST || true
SQL_INSTANCE="${_INST:-$SQL_INSTANCE}"
read -rp "Student email / lab student ID for Cloud IAM user [$DEF_EMAIL]: " STUDENT_EMAIL || true
STUDENT_EMAIL="${STUDENT_EMAIL:-$DEF_EMAIL}"
[ -n "$STUDENT_EMAIL" ] || { echo "Student email is required." >&2; exit 1; }
read -rp "Table name to GRANT SELECT on (shown on lab page, Task 3): " TABLE_NAME || true
[ -n "${TABLE_NAME:-}" ] || { echo "Table name is required (see lab page)." >&2; exit 1; }
read -rp "PITR retained transaction log days (shown on lab page, Task 4): " RETENTION_DAYS || true
[ -n "${RETENTION_DAYS:-}" ] || { echo "Retention days is required (see lab page)." >&2; exit 1; }
read -rsp "Cloud SQL postgres password shown on lab page (input hidden): " SQL_PASSWORD || true
echo
[ -n "${SQL_PASSWORD:-}" ] || { echo "Cloud SQL postgres password is required (see lab page)." >&2; exit 1; }
echo "Instance: $SQL_INSTANCE | IAM user: $STUDENT_EMAIL | Table: $TABLE_NAME | Retention: $RETENTION_DAYS days"

wait_runnable() {
  local inst="$1" max="${2:-90}"
  echo "Waiting for $inst to be RUNNABLE (checking every 10s)..."
  for i in $(seq 1 "$max"); do
    STATE="$(gcloud sql instances describe "$inst" --project="$PROJECT_ID" --format='value(state)' 2>/dev/null || true)"
    echo "  $inst state: ${STATE:-unknown} ($i/$max)"
    [ "$STATE" = "RUNNABLE" ] && return 0
    sleep 10
  done
  warn "$inst not RUNNABLE after $((max*10))s; continuing, check Console if next steps fail."
  return 0
}

# Patch: IAM DB auth flag + authorized network (VM external IP, merged with
# existing networks so re-runs don't wipe them) + PITR with retention.
step "Patching $SQL_INSTANCE (IAM auth + authorized network $EXTERNAL_IP + PITR $RETENTION_DAYS days)"
EXISTING_NETS="$(gcloud sql instances describe "$SQL_INSTANCE" --project="$PROJECT_ID" \
  --format='value(settings.ipConfiguration.authorizedNetworks[].value)' 2>/dev/null | tr ';' ',' || true)"
AUTH_NETS="$EXTERNAL_IP"
if [ -n "$EXISTING_NETS" ]; then
  case ",$EXISTING_NETS," in
    *",$EXTERNAL_IP,"*) AUTH_NETS="$EXISTING_NETS" ;;
    *) AUTH_NETS="$EXISTING_NETS,$EXTERNAL_IP" ;;
  esac
fi
echo "Authorized networks after patch: $AUTH_NETS"
echo "Patch restarts the instance and can take several minutes..."
gcloud sql instances patch "$SQL_INSTANCE" --project="$PROJECT_ID" \
  --database-flags=cloudsql.iam_authentication=on \
  --authorized-networks="$AUTH_NETS" \
  --enable-point-in-time-recovery \
  --retained-transaction-log-days="$RETENTION_DAYS" \
  --quiet
wait_runnable "$SQL_INSTANCE" 90

step "Creating Cloud IAM user $STUDENT_EMAIL (idempotent)"
if gcloud sql users list --instance="$SQL_INSTANCE" --project="$PROJECT_ID" \
     --format='value(name)' 2>/dev/null | grep -qx "$STUDENT_EMAIL"; then
  echo "IAM user already exists."
else
  gcloud sql users create "$STUDENT_EMAIL" --instance="$SQL_INSTANCE" \
    --project="$PROJECT_ID" --type=CLOUD_IAM_USER \
    || warn "IAM user create failed (may already exist); check Console > Users."
fi

SQL_IP="$(gcloud sql instances describe "$SQL_INSTANCE" --project="$PROJECT_ID" \
  --format='value(ipAddresses[0].ipAddress)')"
echo "Cloud SQL public IP: $SQL_IP"

step "Granting SELECT on $TABLE_NAME to IAM user (as postgres, via $VM_NAME)"
GRANT_FILE="$(mktemp /tmp/gsp355_grant.XXXXXX.sql)"
cat > "$GRANT_FILE" <<EOF_SQL
GRANT SELECT ON "$TABLE_NAME" TO "$STUDENT_EMAIL";
SELECT has_table_privilege('$STUDENT_EMAIL', '$TABLE_NAME', 'SELECT') AS iam_user_can_select;
EOF_SQL
gcloud compute scp "$GRANT_FILE" "$VM_NAME":/tmp/gsp355_grant.sql \
  --project="$PROJECT_ID" --zone="$ZONE" --quiet
rm -f "$GRANT_FILE"
ENV_FILE="$(mktemp /tmp/gsp355_env.XXXXXX)"
printf 'PGPASSWORD=%q\n' "$SQL_PASSWORD" > "$ENV_FILE"; chmod 600 "$ENV_FILE"
gcloud compute scp "$ENV_FILE" "$VM_NAME":/tmp/gsp355_env \
  --project="$PROJECT_ID" --zone="$ZONE" --quiet
rm -f "$ENV_FILE"
gcloud compute ssh "$VM_NAME" --project="$PROJECT_ID" --zone="$ZONE" --quiet \
  --command="chmod 600 /tmp/gsp355_env && set -a && . /tmp/gsp355_env && set +a && \
    { psql 'host=$SQL_IP port=5432 dbname=orders user=postgres sslmode=require' -v ON_ERROR_STOP=1 -f /tmp/gsp355_grant.sql \
      || psql 'host=$SQL_IP port=5432 dbname=orders user=postgres sslmode=prefer' -v ON_ERROR_STOP=1 -f /tmp/gsp355_grant.sql; }; \
    rc=\$?; rm -f /tmp/gsp355_env; exit \$rc"

cat <<EOF_MANUAL

MANUAL - confirm Task 3 as the IAM user:
  1. Console > Cloud SQL > $SQL_INSTANCE > Overview > Open Cloud Shell
  2. Enter the Cloud SQL postgres password from the lab page, then: \\c orders;
     (enter the password again if asked)
  3. Run a SELECT on $TABLE_NAME as the IAM user, e.g.:
       SELECT COUNT(*) FROM $TABLE_NAME;
  >>> Check my progress: Task 3 <<<
EOF_MANUAL
read -rp "Press Enter when Task 3 is checked... " _ || true

# ---------- Task 4: PITR timestamp, change, clone ----------
step "Task 4: point-in-time recovery clone postgres-orders-pitr"
TIME_STAMP="$(date -u --rfc-3339=ns | sed -r 's/ /T/; s/\.([0-9]{3}).*/\.\1Z/')"
echo "PITR timestamp (UTC): $TIME_STAMP"
echo "Waiting 10s so the change below is clearly after the timestamp..."
sleep 10

INSERT_FILE="$(mktemp /tmp/gsp355_insert.XXXXXX.sql)"
cat > "$INSERT_FILE" <<'EOF_SQL'
DO $$
BEGIN
  INSERT INTO distribution_centers VALUES (-80.1918, 25.7617, 'Miami FL', 11);
EXCEPTION WHEN unique_violation THEN
  UPDATE distribution_centers SET name = 'Miami FL (updated)' WHERE id = 11;
END $$;
SELECT * FROM distribution_centers WHERE id = 11;
EOF_SQL
gcloud compute scp "$INSERT_FILE" "$VM_NAME":/tmp/gsp355_insert.sql \
  --project="$PROJECT_ID" --zone="$ZONE" --quiet
rm -f "$INSERT_FILE"
ENV_FILE="$(mktemp /tmp/gsp355_env.XXXXXX)"
printf 'PGPASSWORD=%q\n' "$SQL_PASSWORD" > "$ENV_FILE"; chmod 600 "$ENV_FILE"
gcloud compute scp "$ENV_FILE" "$VM_NAME":/tmp/gsp355_env \
  --project="$PROJECT_ID" --zone="$ZONE" --quiet
rm -f "$ENV_FILE"
echo "Inserting/updating a distribution_centers row after the timestamp..."
gcloud compute ssh "$VM_NAME" --project="$PROJECT_ID" --zone="$ZONE" --quiet \
  --command="chmod 600 /tmp/gsp355_env && set -a && . /tmp/gsp355_env && set +a && \
    { psql 'host=$SQL_IP port=5432 dbname=orders user=postgres sslmode=require' -v ON_ERROR_STOP=1 -f /tmp/gsp355_insert.sql \
      || psql 'host=$SQL_IP port=5432 dbname=orders user=postgres sslmode=prefer' -v ON_ERROR_STOP=1 -f /tmp/gsp355_insert.sql; }; \
    rc=\$?; rm -f /tmp/gsp355_env; exit \$rc"

if gcloud sql instances describe postgres-orders-pitr --project="$PROJECT_ID" >/dev/null 2>&1; then
  warn "Clone postgres-orders-pitr already exists; skipping clone (delete it in Console first if you need a fresh PITR clone)."
else
  echo "Cloning $SQL_INSTANCE -> postgres-orders-pitr at $TIME_STAMP (takes several minutes)..."
  gcloud sql instances clone "$SQL_INSTANCE" postgres-orders-pitr \
    --project="$PROJECT_ID" --point-in-time="$TIME_STAMP" --quiet
fi
wait_runnable postgres-orders-pitr 120

echo
echo "=== Done. Do NOT delete postgres-orders-pitr (checker needs it). ==="
echo ">>> Check my progress: Task 4 <<<"
echo ">>> Then re-check Tasks 1-3 if any marker was missed. <<<"
