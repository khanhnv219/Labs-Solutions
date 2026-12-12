# Create and Manage Cloud SQL for PostgreSQL Instances: Challenge Lab || [GSP355](https://www.skills.google/course_templates/652/labs/613053) ||

Updated 2026-12-12 (`fix1-2026-12-12`) against the current lab guide:
4 tasks — (1) DMS continuous migration with VPC peering to an **Existing**
Cloud SQL instance, (2) promote, (3) IAM DB authentication,
(4) point-in-time recovery clone `postgres-orders-pitr`.

Values that only appear after **Start Lab** (migration user name/password,
region, destination instance ID, student email, table name, retention days,
Cloud SQL postgres password) are asked by the script with `read -p` at
runtime — nothing to edit before running. Passwords are entered hidden and
are not stored in this repo.

### Run in Cloud Shell

```bash
curl -fsSL -o gsp355.sh "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Create%20and%20Manage%20Cloud%20SQL%20for%20PostgreSQL%20Instances%20Challenge%20Lab/gsp355.sh?v=$(date +%s)"
grep -n "fix1-2026" gsp355.sh
chmod +x gsp355.sh
./gsp355.sh
```

> GitHub raw can serve a cached copy for a few minutes after a push.
> If `grep` does not show `fix1-2026-12-12`, wait or download from the
> commit-specific URL given when the update was reported.

### Hybrid flow

**Phase 1 (automatic) — Task 1 preparation**

- Checks APIs first (`datamigration`, `servicenetworking`, `sqladmin`,
  `compute`); enabling is warn-and-continue because Qwiklabs student
  accounts usually lack `serviceusage.services.enable` and the APIs are
  pre-enabled.
- Detects `postgres-vm`, its zone/region, internal + external IPs.
- SSH into the VM: installs `postgresql-<version>-pglogical`, appends
  pglogical settings to `postgresql.conf` (marked block, idempotent),
  allows all hosts in `pg_hba.conf`, restarts PostgreSQL, verifies
  `shared_preload_libraries` / `wal_level`.
- Creates/updates the migration user from the lab page (replication role),
  `CREATE EXTENSION pglogical` in `postgres` + `orders`, grants, table
  ownership, and ensures every `orders` table has a primary key
  (`distribution_centers`, `inventory_items`, `order_items`, `products`,
  `users`).

**Manual in Console — Task 1 migration job + Task 2 promote**

1. Database Migration > Connection profiles > Create: PostgreSQL source,
   region from lab page, host = internal IP printed by the script,
   port 5432, migration user/password from lab page.
2. Migration jobs > Create: **Continuous**, destination type
   **Existing instance**, destination instance ID from lab page
   (wait for private IP allocation), connectivity **VPC peering** /
   `default` network. Test, then Create & start.
3. Wait for **CDC** phase.
   `>>> Check my progress: Task 1 <<<`
4. **Promote** the destination to stand-alone; wait for job **Completed**.
   `>>> Check my progress: Task 2 <<<`
5. Press **Enter** in Cloud Shell to continue.

**Phase 2 (automatic + one manual confirm) — Tasks 3 & 4**

- Prompts: instance ID, student email, table name, retention days,
  Cloud SQL postgres password (hidden input).
- Patches the instance: `cloudsql.iam_authentication=on`, adds the
  `postgres-vm` external IP to authorized networks (merged with existing),
  enables point-in-time recovery with the lab retention days.
  Waits/polls until `RUNNABLE`.
- Creates the Cloud IAM user (idempotent), grants `SELECT` on the lab
  table as `postgres` via the VM, verifies with `has_table_privilege`.
- Manual confirm: Cloud SQL > Overview > **Open Cloud Shell**, connect
  `\c orders;`, run `SELECT COUNT(*) FROM <table>;` as the IAM user.
  `>>> Check my progress: Task 3 <<<`
- Captures a UTC PITR timestamp, inserts/updates a
  `distribution_centers` row after it, clones to
  **`postgres-orders-pitr`** at that timestamp, polls until `RUNNABLE`.
  Do not delete the clone — the checker needs it.
  `>>> Check my progress: Task 4 <<<`

### Notes

- Script is re-runnable: already-exists cases (pglogical package, config
  block, migration/IAM users, PITR clone) are tolerated. If a fresh PITR
  clone is needed, delete `postgres-orders-pitr` in Console first.
- Cloud SQL patch/clone each take several minutes; the script polls with
  progress echoes instead of failing early. Watch the lab timer during
  the DMS CDC wait — that is usually the longest part.
