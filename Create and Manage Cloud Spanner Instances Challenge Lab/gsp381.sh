#!/bin/bash
# GSP381 Create and Manage Cloud Spanner Instances: Challenge Lab
# Marker: fix2-2026-12-14
# fix2: runtime-detect the databases --instance/--instances flag spelling
#       from --help (plural checked first, GSP380 lesson); ALREADY_EXISTS on
#       any create/DDL is a resume success, never a die; instances create
#       falls back to --processing-units=1000 when --nodes is absent;
#       REST helper treats HTTP 409 / DDL already-exists as resume.
# Tasks: 1 instance, 2 database, 3 tables, 4 simple datasets,
#        5 Customer 500 rows (official gs://spls/gsp381 file, loaded with
#          idempotent INSERT OR UPDATE batches - lab text allows insert
#          statements instead of Dataflow), 6 add Category.MarketingBudget.
# Resume-safe: existing instance/database/tables/column/rows are detected
# and reused; rerunning never deletes or recreates a healthy resource.
set -uo pipefail

MARKER="fix2-2026-12-14"
INST_FLAG="instance"   # runtime-detected: "instance" or "instances" (fix2)
NODE_FLAG="--nodes=1"  # runtime-detected (fix2)
INSTANCE="banking-ops-instance"
DATABASE="banking-ops-db"
CSV_GS="gs://spls/gsp381/Customer_List_500.csv"
CSV_HTTPS="https://storage.googleapis.com/spls/gsp381/Customer_List_500.csv"
USE_REST_DML=0
USE_REST_ADMIN=0
REGION="${REGION:-}"
PROJECT_ID=""

log()  { echo "[gsp381 $MARKER] $*"; }
warn() { echo "[gsp381 $MARKER] WARNING: $*" >&2; }
die()  { echo "[gsp381 $MARKER] ERROR: $*" >&2; exit 1; }

# ---------- generic bounded poll (mock-testable: source this file, override
# the getter/diag functions, call poll_ready) ----------
poll_ready() { # label timeout_s interval_s getter_fn accept_regex diag_fn
  local label="$1" timeout_s="$2" interval_s="$3" getter="$4" accept="$5" diag="$6"
  local start=$SECONDS elapsed state
  while true; do
    state="$("$getter" 2>/dev/null || true)"
    elapsed=$((SECONDS - start))
    log "poll $label: state='${state:-<none>}' elapsed=${elapsed}s/${timeout_s}s"
    if [[ "$state" =~ $accept ]]; then
      log "$label is ready (state=$state, ${elapsed}s)."
      return 0
    fi
    if (( elapsed >= timeout_s )); then
      warn "$label not ready after ${timeout_s}s (last state='${state:-<none>}'). Diagnostics:"
      "$diag" || true
      return 1
    fi
    sleep "$interval_s"
  done
}

# ---------- fix2: flag-spelling detection + ALREADY_EXISTS tolerance ----------
# Mock-testable: source this file, point GCLOUD_BIN at a fake gcloud whose
# --help output you control, call detect_inst_flag / create_or_exists.
GCLOUD_BIN="${GCLOUD_BIN:-gcloud}"
detect_inst_flag() { # sets INST_FLAG from databases describe --help
  local help_out
  help_out="$("$GCLOUD_BIN" spanner databases describe --help 2>&1 || true)"
  # Plural first: "--instance" is a prefix of "--instances", so a naive
  # substring check for the singular matches the plural too (GSP380 lesson).
  if grep -qE -- '--instances([=[:space:]]|$)' <<<"$help_out"; then
    INST_FLAG="instances"
  elif grep -qE -- '--instance([=[:space:]]|$)' <<<"$help_out"; then
    INST_FLAG="instance"
  else
    warn "databases describe --help shows neither --instance nor --instances; keeping --$INST_FLAG and relying on the unrecognized-arguments retry."
  fi
  log "Flag detection: spanner databases commands use --$INST_FLAG (from --help)."
}
detect_node_flag() { # sets NODE_FLAG from instances create --help
  local help_out
  help_out="$("$GCLOUD_BIN" spanner instances create --help 2>&1 || true)"
  if grep -qE -- '--nodes([=[:space:]]|$)' <<<"$help_out"; then
    NODE_FLAG="--nodes=1"
  elif grep -qE -- '--processing-units([=[:space:]]|$)' <<<"$help_out"; then
    NODE_FLAG="--processing-units=1000"
  fi
  log "Flag detection: instances create uses $NODE_FLAG (from --help)."
}
create_or_exists() { # label command... ; ALREADY_EXISTS = resume success
  local label="$1"; shift
  local out rc
  out="$("$@" 2>&1)"; rc=$?
  if (( rc == 0 )); then
    [[ -n "$out" ]] && echo "$out"
    return 0
  fi
  echo "$out" >&2
  if grep -qiE 'ALREADY_EXISTS|already exists' <<<"$out"; then
    log "$label: ALREADY_EXISTS - treating as resume success, continuing."
    return 0
  fi
  if grep -qiE 'unrecognized arguments|no such option|unknown flag' <<<"$out" && [[ "$INST_FLAG" == "instance" ]]; then
    warn "$label: flag rejected (see stderr above). Retrying once immediately with --instances..."
    INST_FLAG="instances"
    # Rebuild the command with the flipped flag spelling.
    local -a cmd=("$@") i
    for i in "${!cmd[@]}"; do
      [[ "${cmd[$i]}" == --instance=* ]] && cmd[$i]="--instances=${cmd[$i]#--instance=}"
    done
    out="$("${cmd[@]}" 2>&1)"; rc=$?
    [[ -n "$out" ]] && echo "$out" >&2
    if (( rc == 0 )) || grep -qiE 'ALREADY_EXISTS|already exists' <<<"$out"; then
      log "$label: succeeded with --instances (flag spelling flipped at runtime)."
      return 0
    fi
  fi
  return 1
}

# ---------- REST fallback helper (written at runtime, used only if the
# installed gcloud lacks a Spanner subcommand; route is printed) ----------
write_rest_helper() {
  cat > /tmp/gsp381_rest.py <<'PYEOF'
import json, subprocess, sys, time, urllib.request, urllib.error
PROJECT, INSTANCE, DATABASE = sys.argv[2], sys.argv[3], sys.argv[4]
BASE = "https://spanner.googleapis.com/v1"
def token():
    return subprocess.check_output(["gcloud", "auth", "print-access-token"], text=True).strip()
def req(method, url, body=None):
    r = urllib.request.Request(url, method=method,
        data=json.dumps(body).encode() if body is not None else None,
        headers={"Authorization": "Bearer " + token(), "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(r) as resp:
            return json.loads(resp.read() or b"{}")
    except urllib.error.HTTPError as e:
        body = e.read().decode()[:2000]
        print("REST %s %s -> HTTP %s: %s" % (method, url, e.code, body), file=sys.stderr)
        # fix2: ALREADY_EXISTS (409, or DDL 400 "already exists") is a resume
        # success for creates/DDL, not a failure.
        if e.code == 409 or "ALREADY_EXISTS" in body or "already exists" in body.lower():
            print("REST: ALREADY_EXISTS - treating as resume success.", file=sys.stderr)
            return {"_already_exists": True}
        sys.exit(1)
def wait_op(name, timeout=900):
    start = time.time()
    while time.time() - start < timeout:
        op = req("GET", BASE + "/" + name)
        if op.get("done"):
            if "error" in op: print("operation error: %s" % op["error"], file=sys.stderr); sys.exit(1)
            return op
        print("waiting operation %s elapsed=%ds" % (name, int(time.time()-start))); time.sleep(15)
    print("operation %s timed out" % name, file=sys.stderr); sys.exit(1)
def inst_path(): return "projects/%s/instances/%s" % (PROJECT, INSTANCE)
def db_path(): return inst_path() + "/databases/" + DATABASE
action = sys.argv[1]
if action == "get-instance-state":
    print(req("GET", BASE + "/" + inst_path()).get("state", ""))
elif action == "get-database-state":
    print(req("GET", BASE + "/" + db_path()).get("state", ""))
elif action == "query":
    resp = req("POST", BASE + "/" + db_path() + ":executeSql",
        {"sql": sys.argv[5], "singleUseTransaction": {"readOnly": {}}})
    for row in resp.get("rows", []):
        print(" ".join(str(v) for v in row))
elif action == "create-instance":
    region = sys.argv[5]
    op = req("POST", BASE + "/projects/%s/instances" % PROJECT,
        {"instanceId": INSTANCE, "instance": {"config": "projects/%s/instanceConfigs/regional-%s" % (PROJECT, region),
         "displayName": "Banking Operations", "nodeCount": 1}})
    if not op.get("_already_exists"): wait_op(op["name"])
elif action == "create-database":
    op = req("POST", BASE + "/" + inst_path() + "/databases",
        {"createStatement": "CREATE DATABASE `%s`" % DATABASE})
    if not op.get("_already_exists"): wait_op(op["name"])
elif action == "ddl":
    op = req("PATCH", BASE + "/" + db_path() + ":updateDatabaseDdl", {"statements": [sys.argv[5]]})
    if not op.get("_already_exists"): wait_op(op["name"])
elif action == "commit-fixed":
    muts = [
      {"insertOrUpdate": {"table": "Portfolio", "columns": ["PortfolioId","Name","ShortName","PortfolioInfo"], "values": [["1","Banking","Bnkg","All Banking Business"],["2","Asset Growth","AsstGrwth","All Asset Focused Products"],["3","Insurance","Insurance","All Insurance Focused Products"]]}},
      {"insertOrUpdate": {"table": "Category", "columns": ["CategoryId","PortfolioId","CategoryName"], "values": [["1","1","Cash"],["2","2","Investments - Short Return"],["3","2","Annuities"],["4","3","Life Insurance"]]}},
      {"insertOrUpdate": {"table": "Product", "columns": ["ProductId","CategoryId","PortfolioId","ProductName","ProductAssetCode","ProductClass"], "values": [["1","1","1","Checking Account","ChkAcct","Banking LOB"],["2","2","2","Mutual Fund Consumer Goods","MFundCG","Investment LOB"],["3","3","2","Annuity Early Retirement","AnnuFixed","Investment LOB"],["4","4","3","Term Life Insurance","TermLife","Insurance LOB"],["5","1","1","Savings Account","SavAcct","Banking LOB"],["6","1","1","Personal Loan","PersLn","Banking LOB"],["7","1","1","Auto Loan","AutLn","Banking LOB"],["8","4","3","Permanent Life Insurance","PermLife","Insurance LOB"],["9","2","2","US Savings Bonds","USSavBond","Investment LOB"]]}}]
    req("POST", BASE + "/" + db_path() + ":commit", {"mutations": muts, "singleUseTransaction": {"readWrite": {}}})
elif action == "commit-csv":
    import csv
    rows = list(csv.reader(open(sys.argv[5])))
    for i in range(0, len(rows), 100):
        chunk = rows[i:i+100]
        muts = [{"insertOrUpdate": {"table": "Customer", "columns": ["CustomerId","Name","Location"], "values": chunk}}]
        req("POST", BASE + "/" + db_path() + ":commit", {"mutations": muts, "singleUseTransaction": {"readWrite": {}}})
        print("REST commit batch %d-%d done" % (i+1, i+len(chunk)))
else:
    print("unknown action %s" % action, file=sys.stderr); sys.exit(2)
PYEOF
}
rest() { python3 /tmp/gsp381_rest.py "$1" "$PROJECT_ID" "$INSTANCE" "$DATABASE" "${2:-}"; }

# ---------- state getters / diagnostics ----------
get_instance_state() {
  # Normalize to uppercase before comparing (GSP380 fix4 lesson: state
  # strings can arrive human-cased like "Done" vs enum "JOB_STATE_DONE").
  if (( USE_REST_ADMIN )); then rest get-instance-state | tr '[:lower:]' '[:upper:]'; return; fi
  gcloud spanner instances describe "$INSTANCE" --project="$PROJECT_ID" --format='value(state)' 2>/dev/null | tr '[:lower:]' '[:upper:]'
}
get_database_state() {
  if (( USE_REST_ADMIN )); then rest get-database-state | tr '[:lower:]' '[:upper:]'; return; fi
  gcloud spanner databases describe "$DATABASE" --${INST_FLAG}="$INSTANCE" --project="$PROJECT_ID" --format='value(state)' 2>/dev/null | tr '[:lower:]' '[:upper:]'
}
diag_instance() {
  echo "--- instance describe ---"; gcloud spanner instances describe "$INSTANCE" --project="$PROJECT_ID" 2>&1 || true
  echo "--- instances list ---"; gcloud spanner instances list --project="$PROJECT_ID" 2>&1 || true
  echo "REST fallback: GET https://spanner.googleapis.com/v1/projects/$PROJECT_ID/instances/$INSTANCE"
}
diag_database() {
  echo "--- database describe ---"; gcloud spanner databases describe "$DATABASE" --${INST_FLAG}="$INSTANCE" --project="$PROJECT_ID" 2>&1 || true
  echo "--- databases list ---"; gcloud spanner databases list --${INST_FLAG}="$INSTANCE" --project="$PROJECT_ID" 2>&1 || true
  echo "REST fallback: GET https://spanner.googleapis.com/v1/projects/$PROJECT_ID/instances/$INSTANCE/databases/$DATABASE"
}

# ---------- SQL helpers ----------
sql_query() { # $1 = SQL, prints raw output; non-zero on failure
  if (( USE_REST_DML )); then rest query "$1" 2>&1; return; fi
  gcloud spanner databases execute-sql "$DATABASE" --${INST_FLAG}="$INSTANCE" --project="$PROJECT_ID" --sql="$1" 2>&1
}
get_count() { # $1 = table or full SELECT COUNT(*) query
  local q out
  if [[ "$1" == SELECT* ]]; then q="$1"; else q="SELECT COUNT(*) AS cnt FROM $1"; fi
  out="$(sql_query "$q")" || { echo ""; return 1; }
  echo "$out" | grep -Eo '[0-9]+' | tail -n 1
}
table_exists()  { [[ "$(get_count "SELECT COUNT(*) AS cnt FROM INFORMATION_SCHEMA.TABLES WHERE LOWER(table_name) = LOWER('$1')")" =~ ^[1-9] ]]; }
column_exists() { [[ "$(get_count "SELECT COUNT(*) AS cnt FROM INFORMATION_SCHEMA.COLUMNS WHERE LOWER(table_name) = LOWER('$1') AND LOWER(column_name) = LOWER('$2')")" =~ ^[1-9] ]]; }
run_ddl() { # $1 = DDL statement; "already exists" = resume success (fix2)
  log "DDL: $1"
  if (( USE_REST_ADMIN )); then rest ddl "$1" || die "REST DDL failed: $1"; return; fi
  local out rc
  out="$(gcloud spanner databases ddl update "$DATABASE" --${INST_FLAG}="$INSTANCE" --project="$PROJECT_ID" --ddl="$1" 2>&1)"; rc=$?
  [[ -n "$out" ]] && echo "$out" >&2
  if (( rc == 0 )); then return 0; fi
  if grep -qiE 'already exists|ALREADY_EXISTS' <<<"$out"; then
    log "DDL target already exists - treating as resume success: $1"
    return 0
  fi
  die "DDL failed: $1 (see output above; rerun is resume-safe)"
}
run_dml() { # $1 = DML statement (CLI route)
  gcloud spanner databases execute-sql "$DATABASE" --${INST_FLAG}="$INSTANCE" --project="$PROJECT_ID" --sql="$1" \
    || die "DML failed (see output above; rerun is resume-safe): ${1:0:120}..."
}

check_api() { # check-first, warn-and-continue (student may lack enable permission)
  local api="$1"
  if gcloud services list --enabled --project="$PROJECT_ID" --filter="config.name=$api" --format='value(config.name)' 2>/dev/null | grep -qx "$api"; then
    log "API already enabled: $api"
  else
    log "API not listed as enabled: $api - trying to enable (warning only if this fails)..."
    gcloud services enable "$api" --project="$PROJECT_ID" 2>&1 \
      || warn "could not enable $api (student accounts often cannot); continuing - the API may already work."
  fi
}

valid_region() { [[ "$1" =~ ^[a-z][a-z0-9-]*[0-9]$ && "$1" == *-* ]]; }

main() {
  log "Starting GSP381 solution, marker $MARKER"
  command -v gcloud >/dev/null 2>&1 || die "gcloud not found. Run this in Cloud Shell. REST fallback base: https://spanner.googleapis.com/v1/projects/<PROJECT>/instances/$INSTANCE/databases/$DATABASE"

  # Project: auto-detect, print; prompt only if detection fails.
  PROJECT_ID="$(gcloud config get-value project 2>/dev/null || true)"
  if [[ -z "$PROJECT_ID" || "$PROJECT_ID" == "(unset)" ]]; then
    read -p "Project ID auto-detection failed. Copy Project ID from the lab panel: " PROJECT_ID
    [[ "$PROJECT_ID" =~ ^[a-z][a-z0-9-]{4,28}[a-z0-9]$ ]] || die "Invalid Project ID: '$PROJECT_ID'"
  fi
  log "Project ID: $PROJECT_ID"

  # CLI existence check; REST fallback route printed and used when needed.
  write_rest_helper
  local missing=() cmd
  for cmd in "spanner instances create" "spanner instances describe" "spanner instances list" \
             "spanner instance-configs describe" "spanner databases create" "spanner databases describe" \
             "spanner databases list" "spanner databases ddl update" "spanner databases execute-sql"; do
    if gcloud $cmd --help >/dev/null 2>&1; then log "CLI OK: gcloud $cmd"; else missing+=("gcloud $cmd"); fi
  done
  if (( ${#missing[@]} )); then
    warn "Missing CLI subcommands: ${missing[*]}"
    warn "REST fallback route: https://spanner.googleapis.com/v1 (instances/databases CRUD, :updateDatabaseDdl, :commit mutations) via /tmp/gsp381_rest.py"
    for cmd in "${missing[@]}"; do
      [[ "$cmd" == *"execute-sql"* ]] && USE_REST_DML=1
      [[ "$cmd" == *"create"* || "$cmd" == *"ddl update"* || "$cmd" == *"describe"* ]] && USE_REST_ADMIN=1
    done
    log "Route: admin=$([[ $USE_REST_ADMIN == 1 ]] && echo REST || echo CLI), DML=$([[ $USE_REST_DML == 1 ]] && echo REST || echo CLI)"
    (( USE_REST_DML )) && ! command -v python3 >/dev/null 2>&1 && die "python3 needed for REST fallback but not found."
  else
    log "Route: gcloud CLI for all steps (REST fallback available at https://spanner.googleapis.com/v1 if a call fails)."
  fi

  # fix2: detect flag spellings from the installed gcloud's --help before use.
  detect_inst_flag
  detect_node_flag

  check_api spanner.googleapis.com
  check_api storage.googleapis.com

  # ---- Task 1: instance (runtime-list first; reuse if pre-provisioned) ----
  log "Task 1: listing existing Spanner instances..."
  gcloud spanner instances list --project="$PROJECT_ID" 2>&1 || warn "instances list failed (API may still be enabling); continuing to describe check."
  if [[ -n "$(get_instance_state)" ]]; then
    local cfg; cfg="$(gcloud spanner instances describe "$INSTANCE" --project="$PROJECT_ID" --format='value(config)' 2>/dev/null || true)"
    log "Instance $INSTANCE already exists (config: ${cfg:-unknown}) - resuming, skipping create."
    if [[ -n "$REGION" && -n "$cfg" && "$cfg" != *"regional-$REGION"* ]]; then
      die "Existing instance config '$cfg' does not match regional-$REGION from your REGION value. Delete/recreate manually in the Console if the lab region differs, then rerun."
    fi
    [[ "$cfg" == *regional-* ]] && REGION="${cfg##*regional-}"
  else
    if [[ -n "$REGION" ]] && ! valid_region "$REGION"; then warn "REGION='$REGION' looks invalid; ignoring it."; REGION=""; fi
    if [[ -z "$REGION" ]]; then
      REGION="$(gcloud config get-value compute/region 2>/dev/null || true)"
      if valid_region "$REGION"; then log "Region auto-detected from gcloud config: $REGION"; else REGION=""; fi
    fi
    if [[ -z "$REGION" ]]; then
      local tries=0
      while (( tries < 3 )); do
        read -p "Copy the Region value from Task 1 table in your lab (e.g. us-east1): " REGION
        valid_region "$REGION" && break
        warn "Invalid region format: '$REGION'"; REGION=""; tries=$((tries+1))
      done
      [[ -n "$REGION" ]] || die "No valid region given. Copy Region from Task 1 table and rerun (or: export REGION=<region>)."
    fi
    log "Validating instance config regional-$REGION ..."
    gcloud spanner instance-configs describe "regional-$REGION" --project="$PROJECT_ID" >/dev/null 2>&1 \
      || { gcloud spanner instance-configs list --project="$PROJECT_ID" 2>&1 | head -n 40; die "Instance config regional-$REGION not found. Copy Region exactly from Task 1 table and rerun."; }
    log "Creating instance $INSTANCE (regional-$REGION, 1 node)..."
    if (( USE_REST_ADMIN )); then
      rest create-instance "$REGION" || die "REST create-instance failed."
    else
      create_or_exists "instance $INSTANCE" gcloud spanner instances create "$INSTANCE" --config="regional-$REGION" --description="Banking Operations" "$NODE_FLAG" --project="$PROJECT_ID" \
        || die "Instance create failed (see output above). REST fallback: POST https://spanner.googleapis.com/v1/projects/$PROJECT_ID/instances"
    fi
  fi
  poll_ready "instance $INSTANCE" 900 15 get_instance_state '^READY$' diag_instance \
    || die "Instance did not reach READY. Fix per diagnostics above, then rerun (resume-safe)."
  gcloud spanner instances describe "$INSTANCE" --project="$PROJECT_ID" --format='value(name,config,nodeCount,state)' 2>&1 || true

  # ---- Task 2: database ----
  log "Task 2: listing databases in $INSTANCE..."
  gcloud spanner databases list --${INST_FLAG}="$INSTANCE" --project="$PROJECT_ID" 2>&1 || true
  if [[ -n "$(get_database_state)" ]]; then
    log "Database $DATABASE already exists - resuming, skipping create."
  else
    log "Creating database $DATABASE..."
    if (( USE_REST_ADMIN )); then
      rest create-database || die "REST create-database failed."
    else
      create_or_exists "database $DATABASE" gcloud spanner databases create "$DATABASE" --${INST_FLAG}="$INSTANCE" --project="$PROJECT_ID" \
        || die "Database create failed (see output above)."
    fi
  fi
  poll_ready "database $DATABASE" 600 10 get_database_state '^(READY|READY_OPTIMIZING)$' diag_database \
    || die "Database did not reach READY. Fix per diagnostics above, then rerun (resume-safe)."

  # ---- Task 3: tables (check-then-create, idempotent) ----
  log "Task 3: creating tables that do not exist yet..."
  table_exists Portfolio || run_ddl "CREATE TABLE Portfolio (PortfolioId INT64 NOT NULL, Name STRING(MAX), ShortName STRING(MAX), PortfolioInfo STRING(MAX)) PRIMARY KEY (PortfolioId)"
  table_exists Category  || run_ddl "CREATE TABLE Category (CategoryId INT64 NOT NULL, PortfolioId INT64 NOT NULL, CategoryName STRING(MAX), PortfolioInfo STRING(MAX)) PRIMARY KEY (CategoryId)"
  table_exists Product   || run_ddl "CREATE TABLE Product (ProductId INT64 NOT NULL, CategoryId INT64 NOT NULL, PortfolioId INT64 NOT NULL, ProductName STRING(MAX), ProductAssetCode STRING(25), ProductClass STRING(25)) PRIMARY KEY (ProductId)"
  table_exists Customer  || run_ddl "CREATE TABLE Customer (CustomerId STRING(36) NOT NULL, Name STRING(MAX) NOT NULL, Location STRING(MAX) NOT NULL) PRIMARY KEY (CustomerId)"
  log "Tables now:"; sql_query "SELECT table_name FROM INFORMATION_SCHEMA.TABLES ORDER BY table_name" || true

  # ---- Task 4: simple datasets (INSERT OR UPDATE = idempotent) ----
  log "Task 4: loading Portfolio/Category/Product (INSERT OR UPDATE)..."
  if (( USE_REST_DML )); then
    rest commit-fixed || die "REST commit of fixed datasets failed."
  else
    run_dml "INSERT OR UPDATE INTO Portfolio (PortfolioId, Name, ShortName, PortfolioInfo) VALUES (1, 'Banking', 'Bnkg', 'All Banking Business'), (2, 'Asset Growth', 'AsstGrwth', 'All Asset Focused Products'), (3, 'Insurance', 'Insurance', 'All Insurance Focused Products')"
    run_dml "INSERT OR UPDATE INTO Category (CategoryId, PortfolioId, CategoryName) VALUES (1, 1, 'Cash'), (2, 2, 'Investments - Short Return'), (3, 2, 'Annuities'), (4, 3, 'Life Insurance')"
    run_dml "INSERT OR UPDATE INTO Product (ProductId, CategoryId, PortfolioId, ProductName, ProductAssetCode, ProductClass) VALUES (1, 1, 1, 'Checking Account', 'ChkAcct', 'Banking LOB'), (2, 2, 2, 'Mutual Fund Consumer Goods', 'MFundCG', 'Investment LOB'), (3, 3, 2, 'Annuity Early Retirement', 'AnnuFixed', 'Investment LOB'), (4, 4, 3, 'Term Life Insurance', 'TermLife', 'Insurance LOB'), (5, 1, 1, 'Savings Account', 'SavAcct', 'Banking LOB'), (6, 1, 1, 'Personal Loan', 'PersLn', 'Banking LOB'), (7, 1, 1, 'Auto Loan', 'AutLn', 'Banking LOB'), (8, 4, 3, 'Permanent Life Insurance', 'PermLife', 'Insurance LOB'), (9, 2, 2, 'US Savings Bonds', 'USSavBond', 'Investment LOB')"
  fi
  log "Counts after Task 4: Portfolio=$(get_count Portfolio) Category=$(get_count Category) Product=$(get_count Product) (expect 3/4/9)"

  # ---- Task 5: Customer 500 rows from the official lab file ----
  local cust_count; cust_count="$(get_count Customer || echo 0)"
  if [[ "$cust_count" =~ ^[0-9]+$ ]] && (( cust_count >= 500 )); then
    log "Task 5: Customer already has $cust_count rows - resuming, skipping load."
  else
    log "Task 5: Customer has ${cust_count:-0} rows; downloading official file $CSV_GS ..."
    local workdir; workdir="$(mktemp -d /tmp/gsp381.XXXXXX)"; log "Workdir: $workdir"
    if command -v gsutil >/dev/null 2>&1 && gsutil cp "$CSV_GS" "$workdir/Customer_List_500.csv" 2>&1; then
      log "Download route: gsutil cp $CSV_GS"
    else
      warn "gsutil route failed/unavailable; falling back to HTTPS $CSV_HTTPS"
      curl -fsSL "$CSV_HTTPS" -o "$workdir/Customer_List_500.csv" || die "Download failed via both gsutil and HTTPS. Check network/API, then rerun."
    fi
    command -v python3 >/dev/null 2>&1 || die "python3 not found (needed to validate/convert the CSV). Cloud Shell normally provides it."
    python3 - "$workdir/Customer_List_500.csv" "$workdir" <<'PYEOF' || die "CSV validation failed (see above). Expected exactly 500 rows, 3 fields each, 36-char unique CustomerId."
import csv, os, sys
src, outdir = sys.argv[1], sys.argv[2]
rows = [r for r in csv.reader(open(src, newline='')) if r]
assert len(rows) == 500, "row count %d != 500" % len(rows)
assert all(len(r) == 3 for r in rows), "a row does not have 3 fields"
assert all(len(r[0]) == 36 and r[1] and r[2] for r in rows), "bad CustomerId/empty field"
assert len(set(r[0] for r in rows)) == 500, "duplicate CustomerId"
def esc(s): return s.replace("\\", "\\\\").replace("'", "\\'")
for i in range(0, 500, 100):
    chunk = rows[i:i+100]
    vals = ", ".join("('%s', '%s', '%s')" % (esc(r[0]), esc(r[1]), esc(r[2])) for r in chunk)
    with open(os.path.join(outdir, "batch_%d.sql" % (i//100)), "w") as f:
        f.write("INSERT OR UPDATE INTO Customer (CustomerId, Name, Location) VALUES " + vals)
print("CSV OK: 500 rows, 5 batches of 100 written")
PYEOF
    if (( USE_REST_DML )); then
      rest commit-csv "$workdir/Customer_List_500.csv" || die "REST Customer commit failed."
    else
      local b
      for b in 0 1 2 3 4; do
        log "Loading Customer batch $((b+1))/5 (rows $((b*100+1))-$((b*100+100)))..."
        run_dml "$(cat "$workdir/batch_$b.sql")"
      done
    fi
    cust_count="$(get_count Customer || echo 0)"
    log "Customer count after load: ${cust_count:-<unknown>} (expect 500)"
    [[ "$cust_count" =~ ^[0-9]+$ ]] && (( cust_count >= 500 )) \
      || die "Customer count is ${cust_count:-<unknown>}, expected 500. Rerun the script (INSERT OR UPDATE batches are resume-safe); workdir kept at $workdir"
  fi

  # ---- Task 6: add MarketingBudget column (check-then-add) ----
  log "Task 6: checking Category.MarketingBudget..."
  if column_exists Category MarketingBudget; then
    log "Column MarketingBudget already exists - resuming, skipping ALTER."
  else
    run_ddl "ALTER TABLE Category ADD COLUMN MarketingBudget INT64"
  fi
  log "Category columns now:"; sql_query "SELECT column_name, spanner_type FROM INFORMATION_SCHEMA.COLUMNS WHERE LOWER(table_name) = 'category' ORDER BY ordinal_position" || true

  # ---- Final verification (read back effective state) ----
  log "Final verification:"
  local p c pr cu
  p="$(get_count Portfolio)"; c="$(get_count Category)"; pr="$(get_count Product)"; cu="$(get_count Customer)"
  echo "  instance=$INSTANCE state=$(get_instance_state) region=${REGION:-<from instance config>}"
  echo "  database=$DATABASE state=$(get_database_state)"
  echo "  counts: Portfolio=$p (3) Category=$c (4) Product=$pr (9) Customer=$cu (500)"
  echo "  Category.MarketingBudget exists: $(column_exists Category MarketingBudget && echo yes || echo NO)"
  if [[ "$p" == 3 && "$c" == 4 && "$pr" == 9 && "$cu" == 500 ]] && column_exists Category MarketingBudget; then
    log "All script checks passed. Now click 'Check my progress' for Tasks 1-6 in the lab."
  else
    die "Final verification mismatch (see counts above). Rerun the script - it resumes and only redoes unfinished work."
  fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
