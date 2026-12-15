# Deploy and Troubleshoot a Website: Challenge Lab || [GSP101](https://www.skills.google/focuses/1734?parent=catalog) ||

Marker: `fix2-2026-12-15` — matched to lab manual last updated **November 7, 2026**.
Script: `gsp101.sh` in this folder. Runs straight through Tasks 1–4, resume-safe, no pauses (no deletes/manual steps).

## Panel values to copy

| Value | Where | Script behaviour |
|---|---|---|
| VM instance name | Task 1 text: "name it …" (randomised per instance, e.g. `prd-fin-a4s`) | **Prompted** with `read -p`, validated (lowercase/hyphens), no default. Copy exactly from Task 1. You may also pre-set `export INSTANCE=...`. |
| Zone | Task 1 text: "specify the zone as …" (e.g. `us-east1-c`) | **Prompted** with `read -p`, validated (`us-east1-c` form), no default. Copy exactly from Task 1. You may also pre-set `export ZONE=...`. |
| Project ID | Lab panel (student project) | Auto-detected from `gcloud config`, printed. Prompted only if auto-detection fails. |

## Run in Cloud Shell

```bash
curl -fsSL "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/64e54a0ff42814dc0a12e15fa643f5a4510d5df4/Deploy%20and%20Troubleshoot%20a%20Website%20Challenge%20Lab/gsp101.sh" -o gsp101.sh
grep -n "fix2-2026-12-15" gsp101.sh || { echo "STALE COPY - do not run; re-download or use the commit-pinned URL from the chat report"; }
chmod +x gsp101.sh
./gsp101.sh
```

The script will ask for the instance name and zone from Task 1. If the grep marker check fails, do not run the file: replace `main` in the URL with the exact commit SHA from the chat report (commit-pinned raw URL) and download again.

## What the script does (task → route)

| Task | Checker (lab text) | Script route |
|---|---|---|
| 1. Create Linux VM | Combined Tasks 1–2: "Create a Compute Engine instance, add necessary firewall rules" | Runtime-validates `default` network + image family (`debian-12`, fallbacks `debian-11`/`ubuntu-2204-lts`), API check-first warn-continue, CLI `gcloud compute instances create` (e2-medium, tag `http-server`, startup script via `--metadata-from-file`; REST compute fallback if CLI subcommand missing — route printed). Bounded RUNNING + external-IP poll. Resume: existing instance reused (started if TERMINATED); same name in a different zone stops with instructions instead of deleting. |
| 2. Enable public access | (same combined check) | Runtime-lists firewall rules: reuses any rule already allowing tcp:80 from `0.0.0.0/0` to tag `http-server`; otherwise creates `allow-http` (CLI or REST fallback). Ensures the instance carries the `http-server` tag. Read-back prints matching rules. |
| 3. Apache2 web server | "Add Apache2 HTTP Server to your instance" | Startup script installs `apache2`, writes `Hello World!` to `/var/www/html/index.html`, enables + restarts Apache. If the HTTP poll shows wrong content/timeout, the script repairs over SSH (reinstall, rewrite page, restart) and polls again. |
| 4. Test your server | "Test your server" — expect the "Hello World!" page | Bounded HTTP poll of `http://<external-IP>/` (real route `/`, method GET): 200 + `Hello World!` = pass; 200 with Apache default page = wrong-content → SSH repair; 401/403 = fail; timeout/refused = retry then diagnostics (instance status/tags, firewall list, Apache status, port-80 listener, local curl, error-log tail). Open `http://<external-IP>/` (http, not https) to confirm visually. |

Pauses: none. Click "Check my progress" for Tasks 1–4 at the end (the script also reminds you after Task 2).

## Known variants / notes

- Instance name/zone are randomised per instance — always copy from your Task 1 text, never reuse another run's values.
- The old solution pinned image `debian-12-bookworm-v20240312` and `f1-micro`; this version uses the `debian-12` image family (runtime-validated) and `e2-medium`, and writes the `Hello World!` page Task 4 expects (the old script left the Apache default page).
- Troubleshooting per lab text: connection refused usually means missing `http-server` tag/firewall rule; also make sure you open `http://` not `https://`. The script's diagnostics distinguish firewall vs Apache blockers (local curl vs external curl).

## Unverified (needs the live lab session)

- Whether the Task 4 checker requires the exact `Hello World!` body or only HTTP 200 from Apache (script satisfies both).
- Whether the checker expects a specific firewall rule name (script reuses any matching rule, else creates `allow-http`).
- Startup-script duration in the lab zone (poll allows ~6 min, then SSH repair + ~5 min more).
- Whether `e2-medium` is offered in the panel zone (if create fails on machine type, the error is printed; rerun after adjusting is resume-safe).

## fix2-2026-12-15 audit changes (local patch, pending push)

- REST fallbacks capture HTTP status + body (409 = resume); operation polling treats DONE+`error` as failure, dies on a missing `selfLink` instead of silently succeeding, and fail-fasts after 3 unparseable polls. Payloads are encoder-built and parse-tested.
- Instance handling parses describe JSON (status/IP/tags/machine type); tag membership is exact (no `value(tags.items[])` separator guessing); TERMINATED gets one corrective start, then fail-fast. Creates classify ALREADY_EXISTS as resume; a same-name instance in the panel zone resumes instead of dying. Machine type falls back e2-medium → e2-small → e2-micro only on zone-availability errors.
- Firewall: the named `allow-http` rule is enforced by read-back (direction, disabled, sourceRanges, targetTags, allowed tcp:80, no denied tcp:80). Action/direction/disabled mismatches delete+recreate (update cannot change action); `--no-disabled` is help-detected. Other matching rules no longer substitute for the named rule.
- `--network-interface` is help-detected (whole-token), else `--network/--subnet`. HTTP poll prints elapsed time and checks startup-script serial output at 150s, moving to SSH repair early on startup failure. SSH repair enforces the local Hello World! check on the VM.
- Prompts die explicitly on EOF; pre-set `INSTANCE`/`ZONE` env values are still regex-validated.
- Align-on-lab-open: whether Task 1 states a machine type (script prints the assumption and falls back only on availability errors), firewall rule-name sensitivity, exact Hello World! body requirement.
