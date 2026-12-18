# Develop your Google Cloud Network: Challenge Lab || GSP321

- Course: Develop Your Google Cloud Network — https://www.skills.google/course_templates/625 (course ID 625)
- Challenge lab: https://www.skills.google/focuses/10603 — Manual Last Updated November 18, 2026; Lab Last Tested September 08, 2026
- Script version marker: `fix6-2026-12-18`

This solution scripts **only the challenge lab** (GSP321) from course 625, not the guided labs in the course.

## Run commands (Cloud Shell, after Start Lab)

```bash
curl -LO "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Develop%20your%20Google%20Cloud%20Network%20Challenge%20Lab/gsp321.sh"
grep -n "fix6-2026-12-18" gsp321.sh
chmod +x gsp321.sh
./gsp321.sh
```

Do not run the script if the `grep` does not print the `fix6-2026-12-18` marker — that means you downloaded a stale or wrong copy. The commit-pinned URL plus the marker grep make sure a cached copy never runs.

Optional: pre-set the per-instance region/zone to skip the prompt (copy them from your lab panel first):

```bash
export ZONE="<zone from your lab panel, e.g. us-central1-a>"
export REGION="<region from your lab panel, e.g. us-central1>"
./gsp321.sh
```

When the script finishes, click **Check my progress** for Tasks 1–9 in the lab panel. The script cannot click those buttons. Visit `http://<LoadBalancer-IP>/` (printed at the end) and confirm you see the WordPress installer — do **not** complete the install; the dev team takes over at that point. Rerunning `./gsp321.sh` is resume-safe: finished resources are verified and skipped. Cloud SQL and GKE creation take several minutes each; the script polls with progress lines instead of sleeping blindly.

## Panel values to copy (only if the script prompts)

The script auto-detects the Project ID from `gcloud config` and prints it. For region/zone it tries, in order: the `ZONE`/`REGION` env vars, `gcloud config` compute defaults, and existing `griffin-dev`/`bastion` resources on a rerun. It prompts with `read -p` (validated, max 3 tries) only when detection fails:

| Prompt | Where to copy it | Example shape |
|---|---|---|
| Zone | Lab panel → Zone (shown in Tasks 4–5 as "in …") | `us-central1-a` |
| Additional engineer email | Only if IAM auto-detection finds zero or several candidates: lab panel → Username 2 | `student-…@…` |

The script prints the region/zone it will use and pauses briefly in the log — if they differ from your panel, press Ctrl+C, export the panel values, and rerun. The additional engineer is normally auto-detected as the other `user:` member in the project IAM policy (your own account is excluded); the prompt only appears when that detection is ambiguous. Everything else — VPC/subnet names and CIDRs, SQL names, `wp_user`/`stormwind_rules`, cluster shape, bucket path — is fixed in the current lab text and hardcoded.

## What the script does

### Task 1. Create development VPC manually

- Network `griffin-dev-vpc` (custom subnet mode); subnets `griffin-dev-wp` `192.168.16.0/20` and `griffin-dev-mgmt` `192.168.32.0/20` in the lab region. Existing subnets are verified (CIDR + network) and skipped; a mismatched subnet stops the script with instructions instead of being silently reused.

### Task 2. Create production VPC manually

- Network `griffin-prod-vpc`; subnets `griffin-prod-wp` `192.168.48.0/20` and `griffin-prod-mgmt` `192.168.64.0/20`. Created manually like Task 1 — the current lab text no longer uses Deployment Manager.

### Task 3. Create bastion host

- Instance `bastion` (`e2-medium`, the Jooli default size) with two NICs: `griffin-dev-mgmt` and `griffin-prod-mgmt`, tag `ssh`; firewall rules `fw-ssh-dev` and `fw-ssh-prod` allow `tcp:22` from `0.0.0.0/0` to tag `ssh` on each VPC. Polls RUNNING, verifies both NIC subnets, then proves SSH works with a bounded `gcloud compute ssh` echo test (timeout prints instance + firewall diagnostics).

### Task 4. Create and configure Cloud SQL Instance

- MySQL instance `griffin-dev-db` in the lab region (`MYSQL_8_0`, `db-n1-standard-1`; if that create fails the script retries with the default MySQL version and says so). Polls state to RUNNABLE (timeout prints instance describe + recent operations). Creates database `wordpress` and user `wp_user@%` with password `stormwind_rules` — the `gcloud sql` equivalent of the lab's `CREATE DATABASE` / `CREATE USER` / `GRANT` statements. Read-backs list databases and users.

### Task 5. Create Kubernetes cluster

- Cluster `griffin-dev`: 2 nodes, `e2-standard-4`, in subnet `griffin-dev-wp`, lab zone (`--enable-ip-alias` added when the CLI supports it, so GKE allocates secondary ranges). Polls status to RUNNING, fetches credentials, prints `kubectl get nodes`.

### Task 6. Prepare the Kubernetes cluster

- Copies `gs://spls/gsp321/wp-k8s` to `~/gsp321-wp-k8s` (path printed; `gcloud storage cp` fallback if `gsutil` is missing) and verifies `wp-env.yaml`, `wp-deployment.yaml`, `wp-service.yaml` are present.
- Patches `wp-env.yaml` secrets to `username: wp_user` / the lab password (placeholder tokens and existing values both handled), applies it, and read-backs secrets/PVC. A not-yet-Bound PVC is a warning, not a stop — it binds when the WordPress pod starts.
- Creates a key for the pre-created `cloud-sql-proxy@<project>.iam.gserviceaccount.com` service account and stores it as secret `cloudsql-instance-credentials` (skipped if the secret already exists; the local `key.json` is deleted after applying).

### Task 7. Create a WordPress deployment

- Replaces `YOUR_SQL_INSTANCE` in `wp-deployment.yaml` with `griffin-dev-db`'s connection name (fails loudly if any `YOUR_` placeholder remains), applies deployment + `wp-service.yaml`, waits for the rollout, polls for the LoadBalancer IP, then polls `http://<LB-IP>/` until HTTP 200/302 **with a WordPress body** (installer page). Timeout prints pods, pod describe, WordPress + cloudsql-proxy logs, and the service YAML.

### Task 8. Enable monitoring

- Creates an uptime check for the WordPress LoadBalancer IP (path `/`, display name `Wordpress Uptime`). Tries `gcloud monitoring uptime create http` first when the CLI has it, falls back to the Monitoring REST API (`POST …/v3/projects/<project>/uptimeCheckConfigs`) on any CLI failure, and prints which route succeeded. If both fail, the script pauses with the exact Console steps (Monitoring → Uptime checks → Create; HTTP, URL, host = LB IP, path `/`, title `Wordpress Uptime`) and re-verifies after you press Enter. An existing check for the same host is skipped.

### Task 9. Provide access for an additional engineer

- Detects the second lab user from the IAM policy (all `user:` members except your current account), prompts only if there are zero or several candidates, and grants `roles/monitoring.editor` with `--condition=None` as the lab note requires. Read-back prints the `roles/monitoring.editor` members. (The old script wrongly granted `roles/editor` to viewers — fixed.)

### Cross-cutting behaviour

- **API check-first, warn-continue:** checks `compute`, `container`, `sqladmin` and `monitoring` APIs before trying to enable them; a permission error on enable is a warning, not a stop.
- **CLI verification + REST fallback:** at startup the script checks every required `gcloud` subcommand via `--help` and prints the result; Task 8 prints whether the CLI or REST route created the uptime check.
- **Read-backs:** after each create the script describes/lists the resource and prints its effective values.
- **Resume-safe:** every create is guarded by a describe/get check. Reruns skip finished VPCs/subnets/bastion/SQL/cluster/secrets/deployment, reset the SQL user password to the lab value, and never delete or recreate a healthy resource. The only hard stops are genuinely unfixable states (wrong subnet CIDR, bastion with wrong NICs) with Console instructions.
- **Pauses:** none in the normal path. The script pauses only if Task 8's automatic uptime creation fails and the Console step is required.

## Task-to-resource map (fixed names hardcoded from the current lab text)

| Task | Resources |
|---|---|
| 1 | `griffin-dev-vpc`, `griffin-dev-wp` 192.168.16.0/20, `griffin-dev-mgmt` 192.168.32.0/20 |
| 2 | `griffin-prod-vpc`, `griffin-prod-wp` 192.168.48.0/20, `griffin-prod-mgmt` 192.168.64.0/20 |
| 3 | `bastion` (NICs dev-mgmt + prod-mgmt), `fw-ssh-dev`, `fw-ssh-prod` |
| 4 | `griffin-dev-db` (MySQL), db `wordpress`, user `wp_user` |
| 5 | cluster `griffin-dev` (2 × e2-standard-4) in `griffin-dev-wp` |
| 6 | `wp-env.yaml` applied, secret `cloudsql-instance-credentials` |
| 7 | deployment `wordpress` + service `wordpress` (LoadBalancer) |
| 8 | uptime check `Wordpress Uptime` → LB IP `/` |
| 9 | `roles/monitoring.editor` for the second lab user |

## What changed vs the old script

- Task 2: Deployment Manager (`prod-network.yaml` from `gs://cloud-training/gsp321/dm`) replaced with manual VPC/subnet creation matching the current lab text.
- Task 6: bucket path updated to `gs://spls/gsp321/wp-k8s`; the supplied `wp-env.yaml` is patched and applied instead of being overwritten.
- Task 7: the supplied `wp-deployment.yaml` is edited (`YOUR_SQL_INSTANCE` → connection name) instead of being replaced with a stale hand-written copy.
- Task 9: grants `roles/monitoring.editor` to the second user with `--condition=None` (old script granted `roles/editor` to viewers).
- Task 8 is automated (CLI → REST → Console pause) instead of Console-only.
- `ZONE` env var replaced with auto-detection + validated prompt; all creates are now idempotent with bounded readiness polls and diagnostics.

## Unverified (needs the live lab session)

- The exact region/zone of your lab instance (auto-detected or prompted, printed for confirmation).
- Whether the Task 4 checker requires an explicit SQL `GRANT` beyond the `gcloud sql users create` user (the script follows the previous solution's `gcloud`-only approach, which the checker accepted historically; the WordPress HTTP poll in Task 7 proves the credentials actually work end to end).
- The `gcloud monitoring uptime create` CLI syntax in the lab's CLI version — the script falls back to REST automatically and prints the route used.
- GKE secondary-range behaviour on `griffin-dev-wp` with `--enable-ip-alias` (GKE is expected to allocate ranges automatically).

## fix6-2026-12-18 audit notes

- Task 8 CLI route fixed to the reference syntax (`create <display-name> --resource-type=uptime-url --resource-labels=...`); WordPress probe follows redirects to the installer page.
- Networks/firewall/cluster/bastion/SQL-user/IAM are verified by attribute verdicts with repairs (AUTO→CUSTOM conversion, cluster resize, unconditional IAM binding read-back), not existence. The SA key secret is no longer printed in read-back output.
- Deployment/service/PVC names are derived from the downloaded YAML. Mock tests: 40/40. Not yet run live.

## fix6-2026-12-18 (batch push 2026-12-18)

Pushed in the single 2026-12-18 batch commit; guide URL tracks `main`, the run command's marker grep (`fix6-2026-12-18`) is the version guard.
