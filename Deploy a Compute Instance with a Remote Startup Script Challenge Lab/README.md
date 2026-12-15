# Deploy a Compute Instance with a Remote Startup Script: Challenge Lab || [GSP301](https://www.skills.google/focuses/1735?parent=catalog) ||

Cloud Architecture: Design, Implement, and Manage (course 640) — challenge lab 1 of 6. All 6 challenge labs must score 100% for the skill badge.

Script marker: `fix3-2026-12-15` (Manual Last Updated November 30, 2026)

## Tasks

1. Create a storage bucket and copy the startup script (`gs://spls/gsp301/install-web.sh`)
2. Create a VM instance with a remote startup script (`startup-script-url` metadata)
3. Create a firewall rule to allow traffic (80/tcp)
4. Test that the VM is serving web content

## Run in Cloud Shell

The lab zone is randomised per instance. The script auto-detects the Project ID, uses an existing VM's zone or your `gcloud config` zone when available, and otherwise prompts you to copy the zone from your lab text (validated before use).

```bash
curl -LO "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/64e54a0ff42814dc0a12e15fa643f5a4510d5df4/Deploy%20a%20Compute%20Instance%20with%20a%20Remote%20Startup%20Script%20Challenge%20Lab/gsp301.sh?v=fix3-2026-12-15"
grep -n "fix3-2026-12-15" gsp301.sh
chmod +x gsp301.sh
./gsp301.sh
```

Only run the script if the `grep` shows the marker `fix3-2026-12-15` — that guards against a stale cached copy.

## What the script does

- Checks `compute.googleapis.com` and `storage.googleapis.com` first; an enable-permission error is a warning and the script continues (lab APIs usually already work).
- Checks the installed CLI at runtime: prefers `gcloud storage`, falls back to `gsutil`, and uses the Compute REST API for instance creation if the installed `gcloud` lacks the expected flags. It prints which route it uses.
- Lists buckets at runtime before creating `gs://<PROJECT_ID>`; copies the provided `install-web.sh` only if the object is not already there; grants the default Compute service account `roles/storage.objectViewer` on the bucket (warn-and-continue) so the VM can fetch the script.
- Creates VM `web-server-vm` (e2-small, Debian 12, tag `http-server`) with `startup-script-url=gs://<PROJECT_ID>/install-web.sh`. If the VM already exists with the right metadata it is reused; if the metadata is wrong it is fixed and the VM reset so the script reruns.
- Creates firewall rule `allow-http-80` (ingress tcp:80, source 0.0.0.0/0, target tag `http-server`) if missing, and reads it back.
- Polls the instance until `RUNNING`, then polls the real Apache route `http://<EXTERNAL_IP>/` for HTTP 200 (bounded, 10 minutes). On timeout it prints the instance state, firewall rules, bucket objects and the last serial-console lines automatically.

## Pauses

None. The script runs straight through — this lab has no check-blocking delete and no manual console step. After it finishes, click **Check my progress** for Tasks 1–4.

## Reruns

Resume-safe: existing bucket/object/VM/firewall in their finished state are detected and skipped, so a rerun after a mid-lab stop costs nothing for tasks that already passed.

### Congratulations 🎉 for Completing the Lab !

## fix3 notes (2026-12-15 audit)

- Resume zone path now sets REGION (fix2 could crash with an unbound variable when the VM existed but the bucket did not).
- Bucket location/uniform-access, object size+md5, VM machine type/tag/startup-script-url and firewall attributes are verified from JSON read-backs and repaired where possible; ALREADY_EXISTS on any create is a resume success.
- REST creates check HTTP status and error body; polls fail fast on TERMINATED/describe argument errors and print serial-console diagnostics midway.
- Align on lab open: VM name/machine type, firewall rule name and bucket location expectation come from your lab text — the script prints them at start; stop and report if they differ.
