#!/bin/bash
# Define color variables

BLACK=`tput setaf 0`
RED=`tput setaf 1`
GREEN=`tput setaf 2`
YELLOW=`tput setaf 3`
BLUE=`tput setaf 4`
MAGENTA=`tput setaf 5`
CYAN=`tput setaf 6`
WHITE=`tput setaf 7`

BG_BLACK=`tput setab 0`
BG_RED=`tput setab 1`
BG_GREEN=`tput setab 2`
BG_YELLOW=`tput setab 3`
BG_BLUE=`tput setab 4`
BG_MAGENTA=`tput setab 5`
BG_CYAN=`tput setab 6`
BG_WHITE=`tput setab 7`

BOLD=`tput bold`
RESET=`tput sgr0`
#----------------------------------------------------start--------------------------------------------------#

echo "${BG_MAGENTA}${BOLD}Starting Execution${RESET}"

export PROJECT_ID=$(gcloud config get-value project 2>/dev/null)

step() {
    echo
    echo "${BG_BLUE}${BOLD} $1 ${RESET}"
    echo
}

# =================================================================
# PHASE 1 - Task 1: Prepare source PostgreSQL (fully automatic)
# =================================================================
step "Phase 1: Enable APIs and prepare source PostgreSQL"

gcloud services enable \
    datamigration.googleapis.com \
    servicenetworking.googleapis.com \
    sqladmin.googleapis.com

VM_NAME=$(gcloud compute instances list --format='value(name)' 2>/dev/null | grep -i postgres | head -n 1)
ZONE=$(gcloud compute instances list --filter="name=$VM_NAME" --format='value(zone)' | head -n 1)
INTERNAL_IP=$(gcloud compute instances describe "$VM_NAME" --zone="$ZONE" --format='value(networkInterfaces[0].networkIP)')
EXTERNAL_IP=$(gcloud compute instances describe "$VM_NAME" --zone="$ZONE" --format='value(networkInterfaces[0].accessConfigs[0].natIP)')

echo "${CYAN}VM: $VM_NAME ($ZONE)${RESET}"
echo "${CYAN}Internal IP: $INTERNAL_IP${RESET}"
echo "${CYAN}External IP: $EXTERNAL_IP${RESET}"

echo "${YELLOW}Waiting for SSH...${RESET}"
until gcloud compute ssh "$VM_NAME" --zone="$ZONE" --quiet --command="echo ok" >/dev/null 2>&1; do
    sleep 5
done

cat > /tmp/setup_vm.sh <<'EOF_SETUP'
#!/bin/bash
set -e

PG_VERSION=$(ls /etc/postgresql/ | head -n1)
CONF_DIR=/etc/postgresql/$PG_VERSION/main
echo "PostgreSQL version: $PG_VERSION"

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq postgresql-${PG_VERSION}-pglogical

if ! grep -q "shared_preload_libraries" "$CONF_DIR/postgresql.conf"; then
cat >> "$CONF_DIR/postgresql.conf" <<EOF_CONF
shared_preload_libraries = 'pglogical'
output_plugin_libraries = 'pglogical_output'
wal_level = logical
max_worker_processes = 10
max_replication_slots = 10
max_wal_senders = 10
listen_addresses = '*'
EOF_CONF
fi

grep -q "^host all all 0.0.0.0/0 md5" "$CONF_DIR/pg_hba.conf" || \
    echo "host all all 0.0.0.0/0 md5" >> "$CONF_DIR/pg_hba.conf"
grep -q "^host replication all 0.0.0.0/0 md5" "$CONF_DIR/pg_hba.conf" || \
    echo "host replication all 0.0.0.0/0 md5" >> "$CONF_DIR/pg_hba.conf"

systemctl restart postgresql
sleep 3

sudo -u postgres psql <<'SQL_USERS'
DO $$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'import_admin') THEN
    CREATE USER import_admin PASSWORD 'DMS_1s_cool!';
  END IF;
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'migration_admin') THEN
    CREATE USER migration_admin PASSWORD 'DMS_1s_cool!';
  END IF;
END $$;
ALTER ROLE import_admin WITH REPLICATION;
ALTER ROLE migration_admin WITH REPLICATION;
SQL_USERS

for DB in $(sudo -u postgres psql -tAc "SELECT datname FROM pg_database WHERE NOT datistemplate"); do
  sudo -u postgres psql -d "$DB" >/dev/null <<SQL_EXT
CREATE EXTENSION IF NOT EXISTS pglogical;
SQL_EXT
  for U in import_admin migration_admin; do
    sudo -u postgres psql -d "$DB" >/dev/null <<SQL_GRANT
GRANT ALL ON SCHEMA public TO $U;
GRANT SELECT ON ALL TABLES IN SCHEMA public TO $U;
GRANT ALL ON ALL TABLES IN SCHEMA public TO $U;
GRANT USAGE ON SCHEMA pglogical TO $U;
GRANT ALL ON SCHEMA pglogical TO $U;
SQL_GRANT
  done
done

sudo -u postgres psql -d orders >/dev/null <<'SQL_PK'
DO $$
DECLARE
  r RECORD;
  col TEXT;
BEGIN
  FOR r IN
    SELECT c.relname AS tbl
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE c.relkind = 'r'
      AND n.nspname = 'public'
      AND NOT EXISTS (
        SELECT 1 FROM pg_constraint con
        WHERE con.conrelid = c.oid AND con.contype = 'p'
      )
  LOOP
    SELECT a.attname INTO col
    FROM pg_attribute a
    WHERE a.attrelid = format('public.%I', r.tbl)::regclass
      AND a.attnum > 0 AND NOT a.attisdropped
      AND a.attname IN (
        'id','order_id','user_id','product_id',
        'inventory_item_id','distribution_center_id'
      )
    LIMIT 1;

    IF col IS NULL THEN
      SELECT a.attname INTO col
      FROM pg_attribute a
      WHERE a.attrelid = format('public.%I', r.tbl)::regclass
        AND a.attnum > 0 AND NOT a.attisdropped
        AND a.atttypid IN ('int2'::regtype,'int4'::regtype,'int8'::regtype)
      LIMIT 1;
    END IF;

    IF col IS NOT NULL THEN
      EXECUTE format('ALTER TABLE public.%I ADD PRIMARY KEY (%I)', r.tbl, col);
      RAISE NOTICE 'Added PK on %.%', r.tbl, col;
    ELSE
      RAISE NOTICE 'SKIP %: no candidate PK column', r.tbl;
    END IF;
  END LOOP;
END $$;
SQL_PK

sudo -u postgres psql -d orders >/dev/null <<'SQL_OWNER'
ALTER DATABASE orders OWNER TO migration_admin;
ALTER TABLE public.distribution_centers OWNER TO migration_admin;
ALTER TABLE public.inventory_items OWNER TO migration_admin;
ALTER TABLE public.order_items OWNER TO migration_admin;
ALTER TABLE public.products OWNER TO migration_admin;
ALTER TABLE public.users OWNER TO migration_admin;
SQL_OWNER

echo "VM preparation done."
EOF_SETUP

gcloud compute scp /tmp/setup_vm.sh "$VM_NAME":/tmp/setup_vm.sh --zone="$ZONE" --quiet
gcloud compute ssh "$VM_NAME" --zone="$ZONE" --quiet --command="bash /tmp/setup_vm.sh"

echo
echo "${GREEN}${BOLD}Phase 1 complete - source DB is ready.${RESET}"
echo
echo "${YELLOW}${BOLD}MANUAL - Task 2 & Task 3 (Cloud Console):${RESET}"
echo "  1. Database Migration > Connection profiles > Create"
echo "     - Type: PostgreSQL, Role: Source"
echo "     - Host: ${INTERNAL_IP}, Port: 5432"
echo "     - Username: (the one shown in your lab - import_admin or migration_admin)"
echo "     - Password: DMS_1s_cool!"
echo "  2. Migration jobs > Create continuous job, destination Cloud SQL"
echo "     (name/password/region/machine shape per your lab sheet)"
echo "  3. Connectivity: VPC peering > default > Test > Create & start"
echo "  4. Wait for phase CDC, then Promote (Task 3)"
echo "  5. Click Check my progress for Tasks 1-3"
echo

read -rp "Press Enter when Tasks 2 & 3 are done... "

# =================================================================
# PHASE 2 - Task 4 & 5: IAM auth + PITR (automatic with defaults)
# =================================================================
step "Phase 2: IAM database authentication + Point-in-time recovery"

# Auto-detect values, allow override
DEF_INSTANCE=$(gcloud sql instances list --format='value(name)' 2>/dev/null | grep -v pitr | head -n 1)
DEF_EMAIL=$(gcloud auth list --filter=status:ACTIVE --format='value(account)' 2>/dev/null | head -n 1)

read -rp "Cloud SQL instance ID [$DEF_INSTANCE]: " SQL_INSTANCE
SQL_INSTANCE=${SQL_INSTANCE:-$DEF_INSTANCE}

read -rp "Student email (Cloud IAM user) [$DEF_EMAIL]: " STUDENT_EMAIL
STUDENT_EMAIL=${STUDENT_EMAIL:-$DEF_EMAIL}

read -rp "Table to grant SELECT on [order_items]: " TABLE_NAME
TABLE_NAME=${TABLE_NAME:-order_items}

read -rp "PITR retained transaction log days [6]: " RETENTION_DAYS
RETENTION_DAYS=${RETENTION_DAYS:-6}

echo "${CYAN}Instance: $SQL_INSTANCE${RESET}"
echo "${CYAN}IAM user: $STUDENT_EMAIL${RESET}"
echo "${CYAN}Table: $TABLE_NAME | retention: $RETENTION_DAYS days${RESET}"

echo "${YELLOW}Patching instance (IAM auth + authorized network + PITR)..."
echo "${YELLOW}This restarts the DB and takes a few minutes...${RESET}"
gcloud sql instances patch "$SQL_INSTANCE" \
    --database-flags=cloudsql.iam_authentication=on \
    --authorized-networks="$EXTERNAL_IP" \
    --enable-point-in-time-recovery \
    --retained-transaction-log-days="$RETENTION_DAYS" \
    --quiet

echo "${YELLOW}Waiting for instance to be available...${RESET}"
until gcloud sql instances describe "$SQL_INSTANCE" --format='value(state)' 2>/dev/null | grep -q RUNNABLE; do
    sleep 10
done

echo "${CYAN}Creating Cloud IAM user...${RESET}"
gcloud sql users create "$STUDENT_EMAIL" \
    --instance="$SQL_INSTANCE" \
    --type=CLOUD_IAM_USER 2>/dev/null || true

SQL_IP=$(gcloud sql instances describe "$SQL_INSTANCE" --format='value(ipAddresses[0].ipAddress)')

echo "${CYAN}Granting SELECT on $TABLE_NAME via VM...${RESET}"
cat > /tmp/iam_grant.sql <<EOF_SQL
GRANT SELECT ON $TABLE_NAME TO "$STUDENT_EMAIL";
EOF_SQL

gcloud compute scp /tmp/iam_grant.sql "$VM_NAME":/tmp/iam_grant.sql --zone="$ZONE" --quiet
gcloud compute ssh "$VM_NAME" --zone="$ZONE" --quiet \
    --command="PGPASSWORD='supersecret!' psql -h $SQL_IP -U postgres -d orders -f /tmp/iam_grant.sql"

echo "${CYAN}Testing IAM user SELECT...${RESET}"
cat > /tmp/test_iam.sql <<EOF_SQL
SELECT COUNT(*) FROM $TABLE_NAME;
EOF_SQL
gcloud sql connect "$SQL_INSTANCE" --database=orders --user="$STUDENT_EMAIL" --quiet < /tmp/test_iam.sql || true

step "Phase 2b: Point-in-time recovery test"

TIME_STAMP=$(date -u --rfc-3339=ns | sed -r 's/ /T/; s/\.([0-9]{3}).*/\.\1Z/')
echo "${GREEN}PITR timestamp: $TIME_STAMP${RESET}"
sleep 10

cat > /tmp/insert_row.sql <<'EOF_SQL'
INSERT INTO distribution_centers VALUES(-80.1918,25.7617,'Miami FL',11);
EOF_SQL

echo "${CYAN}Inserting row after timestamp...${RESET}"
gcloud compute scp /tmp/insert_row.sql "$VM_NAME":/tmp/insert_row.sql --zone="$ZONE" --quiet
gcloud compute ssh "$VM_NAME" --zone="$ZONE" --quiet \
    --command="PGPASSWORD='supersecret!' psql -h $SQL_IP -U postgres -d orders -f /tmp/insert_row.sql"

echo "${CYAN}Cloning instance via PITR (this takes a while)...${RESET}"
gcloud sql instances clone "$SQL_INSTANCE" postgres-orders-pitr \
    --point-in-time="$TIME_STAMP" \
    --quiet

echo "${BG_RED}${BOLD}Congratulations For Completing The Lab !!!${RESET}"
echo "${YELLOW}Click Check my progress for Tasks 4 & 5.${RESET}"

#-----------------------------------------------------end----------------------------------------------------------#
