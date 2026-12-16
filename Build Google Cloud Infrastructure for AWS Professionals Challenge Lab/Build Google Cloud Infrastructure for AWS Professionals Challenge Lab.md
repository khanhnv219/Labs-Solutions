# Build Google Cloud Infrastructure for AWS Professionals: Challenge Lab || [GSP511](https://www.skills.google/focuses/60389?parent=catalog) ||

Course 687. Manual last updated 2026-11-18, lab last tested 2026-09-07 (verified 2026-12-14).
Solution version marker: `fix2-2026-12-15`

## What the script does

Runs Tasks 1–9 straight through and is resume-safe (existing resources are validated and reused, never rebuilt):

1. **Dev VPC** `griffin-dev-vpc` (custom): `griffin-dev-wp` `192.168.16.0/20`, `griffin-dev-mgmt` `192.168.32.0/20`, plus an SSH firewall (`tcp:22`, target tag `bastion`).
2. **Prod VPC** `griffin-prod-vpc` (custom): `griffin-prod-wp` `192.168.48.0/20`, `griffin-prod-mgmt` `192.168.64.0/20`, plus the same SSH firewall.
3. **Bastion** `griffin-bastion` (`e2-medium`, Debian 12) with two NICs — `griffin-dev-mgmt` and `griffin-prod-mgmt` — polled to `RUNNING`, then a bounded SSH smoke test.
4. **Cloud SQL** MySQL `griffin-dev-db` (`MYSQL_8_0`, `db-n1-standard-1`) polled to `RUNNABLE`; database `wordpress` and user `wp_user`@`%` / `stormwind_rules` created via the Cloud SQL Admin API (equivalent to the lab SQL) and read back.
5. **GKE** `griffin-dev` (2 nodes, `e2-standard-4`) in `griffin-dev-wp`, polled to `RUNNING`; credentials fetched.
6. Copies `gs://spls/gsp511/wp-k8s`, fills `wp-env.yaml` with `wp_user` / `stormwind_rules` (validates, pauses for a manual edit only if placeholders differ), applies it, then creates the `cloudsql-instance-credentials` secret from a `cloud-sql-proxy@<PROJECT>.iam.gserviceaccount.com` key (local `key.json` deleted afterwards).
7. Replaces `YOUR_SQL_INSTANCE` in `wp-deployment.yaml` with the real connection name, applies deployment + service, polls rollout, LoadBalancer IP, and HTTP `200/301/302` from the WordPress installer (pod/service/log diagnostics on timeout).
8. Creates a Monitoring **uptime check** for the WordPress IP — `gcloud monitoring uptime` when available, otherwise the Monitoring REST API (the script prints which route it used).
9. Grants `roles/monitoring.editor` to the additional engineer: auto-detected as the other `user:` member in project IAM, otherwise prompts for the second lab user's email from the panel.

`PROJECT_ID`, `REGION` and `ZONE` are auto-detected from `gcloud config` and printed; prompts appear only when detection fails or the engineer email is ambiguous.

## Run in Cloud Shell

```bash
curl -LO "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/83229c4d933af8026964c7c6d8c211715d0aedc8/Build%20Google%20Cloud%20Infrastructure%20for%20AWS%20Professionals%20Challenge%20Lab/gsp511.sh"
grep -m1 "fix2-2026-12-15" gsp511.sh   # must print the marker; if not, you have a stale copy
chmod +x gsp511.sh
./gsp511.sh
```

Then click **Check my progress** for each task. The script prints a `>>> Task N ready` line at each checkpoint. Expect ~25–40 minutes total (Cloud SQL + GKE provisioning dominate).

## Notes / unverified in this update

- Region/zone come from the lab panel via `gcloud config`; if your Cloud Shell defaults differ, the script prompts — copy the panel values.
- The lab text says "three subnets" in the scenario summary but Tasks 1–2 list exactly two subnets per VPC ("with the following subnets only"); the script creates the two listed per VPC.
- Bastion name `griffin-bastion` follows the lab naming standard (*team-resource*). Cloud SQL tier/version are cost-effective defaults; the checker-relevant state is the instance, `wordpress` DB and `wp_user`.
- `wp-env.yaml` placeholder spellings are handled for common variants and validated by grep before applying; if your lab variant differs, the script pauses with the file printed so you can edit it once.
