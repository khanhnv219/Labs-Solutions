# Migrate a MySQL Database to Google Cloud SQL: Challenge Lab || [GSP306](https://www.skills.google/focuses/1740?parent=catalog) ||

Marker: `fix2-2026-12-15` — matched to lab manual last updated **October 27, 2026**.
Script: `gsp306.sh` in this folder. Runs straight through Tasks 1–5, resume-safe, no pauses (no deletes/manual steps; `wp-config.php` is edited only after the Cloud SQL import is verified, with a backup at `wp-config.php.bak-gsp306-fix1` on the blog VM).

## Panel values to copy / compare

| Value | Where | Script behaviour |
|---|---|---|
| Project ID | Lab panel (student project) | Auto-detected from `gcloud config`, printed. Prompted only if auto-detection fails. |
| Zone / Region | Lab text: "Use the following values for the zone and region" | Auto-detected from the pre-provisioned `blog` instance (runtime list) and printed. **Compare with your panel** — the script prints both zone and region and tells you to stop if they differ. No prompt needed when `blog` is found. |
| Cloud SQL instance name | Not named in lab text | Fixed `wordpress` (MySQL 8.0). |
| Database / user / password | Lab text | Fixed: database `wordpress`, user `blogadmin`, password `Password1*` (also set as Cloud SQL root password). |
| WordPress path | Lab text | Fixed `/var/www/html/wordpress`, config `/var/www/html/wordpress/wp-config.php`. |

## Run in Cloud Shell

```bash
curl -fsSL "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/64e54a0ff42814dc0a12e15fa643f5a4510d5df4/Migrate%20a%20MySQL%20Database%20to%20Google%20Cloud%20SQL%20Challenge%20Lab/gsp306.sh" -o gsp306.sh
grep -n "fix2-2026-12-15" gsp306.sh || { echo "STALE COPY - do not run; re-download or use the commit-pinned URL from the chat report"; }
chmod +x gsp306.sh
./gsp306.sh
```

If the grep marker check fails, do not run the file: replace `main` in the URL with the exact commit SHA from the chat report (commit-pinned raw URL) and download again.

## What the script does (task → route)

| Task | Checker (lab text) | Script route |
|---|---|---|
| 1. Create Cloud SQL instance | "Check that there is a Cloud SQL instance" | Runtime-lists `blog` first (zone/region/IP), API check-first warn-continue, CLI `gcloud sql instances create wordpress --database-version=MYSQL_8_0` (tier `db-n1-standard-1`, fallback `db-custom-1-3840`; REST sqladmin fallback if CLI subcommand missing — route printed), bounded RUNNABLE poll with operations diagnostics. |
| 2. Configure new database | "Check that there is a user database" | Sets root password, creates database `wordpress` (idempotent list check); `blogadmin` user + grant applied from the blog VM over the authorized MySQL connection. Read-back lists databases. |
| 3. Dump + import | "Check that the blog instance is authorized to access Cloud SQL" | Merges blog external IP `/32` into authorized networks (existing networks preserved; REST PATCH fallback), SSH poll, then on blog: installs MySQL client if missing, counts local `wp_posts`, dumps as `blogadmin` (retry with `--column-statistics=0 --set-gtid-purged=OFF`), validates dump, imports as root, verifies remote `wp_posts` count. Skips dump/import on rerun when Cloud SQL already holds the data. |
| 4. Reconfigure WordPress | "Check that wp-config.php points to the Cloud SQL instance" | Only after import verification: backs up `wp-config.php` once, rewrites `DB_NAME/DB_USER/DB_PASSWORD/DB_HOST` (regex-tolerant of spacing), read-back grep confirms `DB_HOST` = Cloud SQL primary IP, restarts Apache. |
| 5. Validate | "Check that the blog still responds" | Bounded HTTP poll of `http://<blog-IP>/` (+ `/wordpress/`): 200 with WordPress markers or redirect to WordPress = pass; "Error establishing a database connection" = fail-fast with diagnostics (wp-config lines, Apache status/error log tail, Cloud SQL connectivity count). |

Pauses: none. The script prints "click Check my progress" reminders after Tasks 1, 2, 3–4, and at the end; click them when convenient — earlier checks are not invalidated by later steps.

## Known variants / notes

- Zone/region differ per lab instance; handled by runtime discovery of `blog`, not by hardcoding.
- Local MySQL flavour/version on `blog` is printed at runtime (`mysql --version`); dump flags adapt on retry.
- `wp-config.php` spacing variants (`define('DB_HOST', ...)` vs `define( 'DB_HOST', ... )`) are handled by regex replacement.

## Unverified (needs the live lab session)

- Whether the checker requires a specific Cloud SQL instance name or tier (lab text names neither; `wordpress` + MySQL 8.0 chosen).
- Local MySQL version/flavour on `blog` and whether `blogadmin` connects via socket vs `127.0.0.1` (script tries both and prints counts).
- Whether the blog root URL `/` serves WordPress directly or redirects to `/wordpress/` (poll accepts both; both are printed).
- Cloud SQL creation time in the lab region (poll allows ~30 min with diagnostics).

## fix2-2026-12-15 audit changes (local patch, pending push)

- Cloud SQL poll: 15s interval, 900s create / 300s patch budgets (was 90×20s blind), stderr captured with 3-strike fail-fast, state normalized (FAILED/SUSPENDED fail fast), operations printed as a corrective check at 180s.
- REST fallbacks capture HTTP status + body (409 = resume, error objects die fast with the real response); payloads are encoder-built and parse-tested. CLI create classifies ALREADY_EXISTS as resume and only falls back tiers on tier-shaped errors.
- Blog discovery parses instance JSON (no whitespace field-shift when the external IP is empty) and re-reads the IP after any start (ephemeral IPs can change).
- Task 2 now also ensures `blogadmin`@% through the API (`users create`/`set-password`) and enforces database + user read-backs. Task 1 enforces `databaseVersion` MYSQL_8_0 and region by read-back. Authorized-networks read-back is enforced with one corrective re-patch; parse failures die instead of reading as "no networks".
- Remote script: quote-tolerant wp-config edits (single/double quotes), DB_NAME/DB_USER/DB_HOST read-backs enforced, `php -l` when available, backup at `wp-config.php.bak-gsp306-original` (legacy `.bak-gsp306-fix1` accepted), enforced local blog check with one corrective Apache restart.
- Task 5: one request captures status+redirect together; redirects are followed and enforced, `/wordpress/` is enforced (not just logged), title-only 200 no longer passes, corrective Apache restart + DB count at ~2 min.
- Align-on-lab-open: instance name/tier checker sensitivity, Task 2 checker route, blog root vs `/wordpress/`, local MySQL flavour.
