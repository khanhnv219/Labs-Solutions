# Implement Load Balancing on Compute Engine: Challenge Lab || GSP313

- Course: Implementing Cloud Load Balancing for Compute Engine — https://www.skills.google/course_templates/648 (course ID 648; Required Labs progress 1/4 on the user dashboard, 14 Dec 2026)
- Challenge lab: https://www.skills.google/focuses/10258 — Manual Last Updated August 24, 2026; Lab Last Tested August 24, 2026
- Script version marker: `fix1-2026-12-14`
- Script commit: `d3e23dedca61712be71c176d295756d85662eb3e`

This solution scripts **only the challenge lab** (GSP313) from course 648, not the guided labs in the course.

## Run commands (Cloud Shell, after Start Lab)

```bash
curl -LO "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/d3e23dedca61712be71c176d295756d85662eb3e/Implement%20Load%20Balancing%20on%20Compute%20Engine%20Challenge%20Lab/gsp313.sh"
grep -n "fix1-2026-12-14" gsp313.sh
chmod +x gsp313.sh
./gsp313.sh
```

Do not run the script if the `grep` does not print the `fix1-2026-12-14` marker — that means you downloaded a stale or wrong copy. The raw URL is pinned to the script commit above so a cached `main` copy can never run.

Optional: pre-set the per-instance values to skip all prompts (copy them from your lab panel first):

```bash
export REGION="<region from Task 1 table>"
export ZONE="<zone from Task 1 table>"
export IMAGE_FAMILY="<image-family from Task 1 table, e.g. debian-12>"
./gsp313.sh
```

When the script finishes, click **Check my progress** for Task 1, Task 2 and Task 3 in the lab panel. The script cannot click those buttons. If Task 3 still fails, wait 3–5 minutes for the global load balancer to settle and click again; rerunning `./gsp313.sh` is resume-safe and skips finished work.

## Panel values to copy (only if the script prompts)

The script auto-detects the Project ID from `gcloud config` and prints it. For region / zone / image-family it tries, in order: environment variables, `gcloud config` compute defaults, project default-zone/region metadata, and the existing `web1` instance on a rerun. It prompts with `read -p` (validated, max 3 tries) only when detection fails. Copy these three values exactly from the **Task 1 table** in your lab panel:

| Prompt | Where to copy it | Example shape |
|---|---|---|
| Zone | Task 1 table → Zone | `us-central1-a` |
| Region | Task 1 table → Region (derived from zone if blank) | `us-central1` |
| image-family | Task 1 table → image-family | `debian-12` |

`image-project` is fixed to `debian-cloud` in the lab text and is hardcoded. The script verifies the family resolves via `gcloud compute images describe-from-family` before creating anything.

## What the script does

### Task 1. Create multiple web server instances

- Firewall `www-firewall-network-lb`: INGRESS ALLOW tcp:80, sources `0.0.0.0/0`, target tag `network-lb-tag`, network `default`.
- Instances `web1`, `web2`, `web3`: `e2-small` (E2 series), tag `network-lb-tag`, network `default`, lab image-family / `debian-cloud`, startup script installs Apache and writes `<h3>Web Server: webN</h3>` to `/var/www/html/index.html` (per-instance name, as the lab text requires).
- Verification (after Task 2 resources exist, so Apache has time to install): bounded poll of `http://<vm-ip>/` requiring HTTP 200 **and** body containing `Web Server: webN`. A 200 with the wrong body (Apache default page) does not pass; HTTP 403 fails fast as blocked, not as a readiness wait.

### Task 2. Configure the load balancing service

- Regional static IP `network-lb-ip-1` in the lab region.
- Legacy health check `basic-check` (port 80) — **created and attached to the target pool even though the Task 2 table omits it.** A Nov 2026 run of this exact lab version showed traffic distributing correctly yet the Task 2 check failing until `basic-check` was attached; after attaching, the check passed. Target pools only accept the legacy `httpHealthChecks` resource, so the script uses `gcloud compute http-health-checks create` here, not the new `health-checks` API.
- Target pool `www-pool` (created with `--http-health-check=basic-check` when the CLI supports it; on a rerun the script repairs a missing attachment with `target-pools add-health-checks`), members `web1,web2,web3` added only if missing (`--instances-zone` preferred, `--zone` fallback based on runtime `--help`).
- Forwarding rule `www-rule`: regional, TCP port 80, address `network-lb-ip-1`, target pool `www-pool`.
- Verification: bounded poll of `target-pools get-health` until 3 members are HEALTHY, then HTTP 200 from the NLB IP with a `Web Server: web…` body. Timeout prints diagnostics (pool health, pool config, firewall, instance list, last HTTP code/body).

### Task 3. Create an HTTP load balancer

- Instance template `lb-backend-template` (global): `e2-medium`, network `default`, tag `allow-health-check`, same image-family/image-project as Task 1, startup script installs Apache and writes `Page served from: <instance-name>` (name read from the metadata server, matching the lab's test text `Page served from: lb-backend-group-xxxx`).
- Managed instance group `lb-backend-group`: zonal in the lab zone, size 2, template `lb-backend-template`, named port `http:80` (repaired on rerun if missing; resized to 2 if a rerun finds a different target size).
- Firewall `fw-allow-health-check`: INGRESS ALLOW tcp:80, sources `130.211.0.0/22,35.191.0.0/16`, target tag `allow-health-check`.
- Health check `http-basic-check` via the **current** command `gcloud compute health-checks create http http-basic-check --port=80`.
- Global IPv4 address `lb-ipv4-1`.
- Backend service `web-backend-service`: global, HTTP, port-name `http`, health check `http-basic-check`, `--load-balancing-scheme=EXTERNAL` when the CLI supports it; MIG added as backend only if missing.
- URL map `web-map-http` (default service `web-backend-service`), target HTTP proxy `http-lb-proxy`, global forwarding rule `http-content-rule` (port 80, address `lb-ipv4-1`).
- Verification: bounded poll of `backend-services get-health` (per-instance HEALTHY counts printed with elapsed time) plus HTTP 200 from the global LB IP with body `Page served from:`. Full success needs 2 HEALTHY backends; if the bounded wait ends with ≥1 HEALTHY and the LB already serves HTTP 200, the script warns, prints diagnostics, and continues (the checker can pass while a second MIG instance finishes its startup script). Timeout with no healthy backend prints diagnostics: backend health JSON, MIG instance list, `fw-allow-health-check` config, template tags, last HTTP code/body.

### Cross-cutting behaviour

- **API check-first, warn-continue:** checks whether `compute.googleapis.com` is enabled before trying to enable it; a permission error on enable is a warning, not a stop (lab student accounts often cannot enable APIs, and Compute usually already works).
- **CLI verification + REST fallback:** at startup the script checks every required `gcloud compute …` subcommand via `--help` and prints which health-check route it will use. If `health-checks create http` or `http-health-checks create` is missing in the installed CLI, it falls back to the Compute REST API (`POST …/global/healthChecks` / `POST …/global/httpHealthChecks` with a `gcloud auth print-access-token` bearer token) and prints that it did so.
- **Runtime validation:** lists networks and instances before use; stops with a clear message if the `default` network is absent (wrong project) or if a Task 1 instance is missing before Task 2 membership.
- **Read-backs:** after each create, the script describes the resource and prints its effective name/ports/tags/links, so the lab session confirms parsed values.
- **Resume-safe:** every create is guarded by a describe check. Reruns skip finished resources, start a TERMINATED VM, add a missing tag, attach a missing pool health check, add missing pool members, fix named ports / MIG size / backend links, and never delete or recreate a healthy resource.
- **Pauses:** none mid-script. There is no destructive step (nothing is deleted or replaced), so the script runs straight through Tasks 1–3. The only manual steps are the three **Check my progress** clicks after it finishes, plus answering a prompt only if region/zone/image-family could not be detected.

## Task-to-resource map (fixed names hardcoded from the current lab text)

| Task | Resources |
|---|---|
| 1 | `web1`, `web2`, `web3` (`e2-small`, tag `network-lb-tag`), `www-firewall-network-lb` |
| 2 | `network-lb-ip-1`, `basic-check` (legacy, checker-required), `www-pool`, `www-rule` (80) |
| 3 | `lb-backend-template` (`e2-medium`, tag `allow-health-check`), `lb-backend-group` (size 2, `http:80`), `fw-allow-health-check` (`130.211.0.0/22,35.191.0.0/16`), `http-basic-check`, `lb-ipv4-1`, `web-backend-service`, `web-map-http`, `http-lb-proxy`, `http-content-rule` |

Only region, zone and image-family vary per lab instance. The backend service name (`web-backend-service`), forwarding-rule names (`www-rule`, `http-content-rule`), MIG size (2, zonal) and the MIG startup-script wording are not in the lab tables; they follow the guided-lab pattern and were confirmed by a Nov 2026 run of this lab version in which all three checks passed.

## Known variants (additive record — extend, do not overwrite)

- **Current variant (scripted, `fix1-2026-12-14`):** 3 tasks as above. Manual Aug 24, 2026. Task 1: `web1/2/3` + `www-firewall-network-lb`. Task 2: `network-lb-ip-1` + `www-pool` + port 80, with legacy `basic-check` required by the checker but absent from the table. Task 3: MIG-backed global HTTP LB with `http-basic-check` (new health-checks API). Randomised per instance: region, zone, image-family only.
- **Old repo variant (superseded, kept for recognition):** the previous `gsp313.sh` in this folder was a 2-task script for an older lab version — Task 1 "Create a project jumphost instance" (`$INSTANCE`/`$ZONE` env vars, `e2-micro`), Task 2 "Set up an HTTP load balancer" with `web-server-template`, `web-server-group` (regional MIG, size 2), `http-basic-check` via legacy `http-health-checks`, `web-server-backend`, `web-server-map`, `http-lb-proxy`, `http-content-rule`, nginx startup script. Nearly every resource name differs from the current lab; do not reuse it. The old guide asked the user to export `INSTANCE`/`FIREWALL`/`ZONE` by hand and fetched the script from unpinned `main`.
- **Ancient variant (for recognition only):** pre-2020 GSP313 "Create and Manage Cloud Resources" had jumphost + Kubernetes cluster + HTTP LB tasks. Not scripted here.
- If a future lab version renames resources or adds a variant (e.g. different MIG size, regional template, HTTPS), add support alongside the current handling and record the distinguishing values here instead of replacing this section.

## Troubleshooting

- **Script prompts for zone/region/image-family:** detection found nothing (fresh Cloud Shell without defaults). Copy the three values from the Task 1 table. A zone outside the region, or a family that does not resolve in `debian-cloud`, is rejected with a re-prompt.
- **Task 1 check fails but VMs are RUNNING:** Apache is probably still installing. The script already polls for the correct page body; if it timed out, wait a minute and rerun, or reset the VM as the lab text suggests, then rerun.
- **Task 2 check fails while the NLB IP serves traffic:** the classic cause is a missing legacy health check on the pool. This script always attaches `basic-check`; verify with `gcloud compute target-pools describe www-pool --region=<REGION>` (healthChecks must list `basic-check`) and `gcloud compute target-pools get-health www-pool --region=<REGION>`.
- **Task 3 check fails / LB IP returns 502:** backends are not HEALTHY yet. Check `gcloud compute backend-services get-health web-backend-service --global`. Usual causes: MIG instances still running startup scripts (wait), `fw-allow-health-check` source ranges or target tag wrong, template missing tag `allow-health-check`, or named port `http:80` missing. The script's timeout diagnostics print all four. The lab text says 3–5 minutes is normal for the global LB.
- **"Missing CLI subcommand" at startup:** the Cloud Shell gcloud is too old or partial. Update gcloud (`gcloud components update`) or open a fresh Cloud Shell, then rerun. Health-check creation alone can fall back to REST; the other subcommands cannot.
- **Rerun after a partial failure:** just run `./gsp313.sh` again. It detects finished resources and continues at the first unfinished step without recreating healthy ones.

## Verification status

- Verified before delivery (outside the lab): current lab text read from the official focuses page (Aug 24, 2026 manual); names/commands cross-checked against a Nov 2026 end-to-end run of this lab version (all checks passed, including the `basic-check` checker finding) and a second independent solution mirror; old repo script/guide diffed and recorded above as the superseded variant.
- Verified locally: `bash -n` clean; health-poll logic mock-tested (HEALTHY+HTTP 200 passes for pool and backend; unhealthy backend fails after the bounded timeout with diagnostics and elapsed progress; HTTP 403 fails fast; VM poll rejects a 200 with the wrong body and accepts the correct `Web Server: webN` body).
- Verified at runtime by the script in the lab session: project/region/zone/image detection, API state, CLI subcommand presence, `default` network existence, every resource read-back, per-instance health, and live HTTP 200 from both load balancer IPs.
- Not yet verified: a live run in a real GSP313 student session (lab not started, no credits claimed during preparation). First live run should watch the Task 2 pool-health poll and the Task 3 backend-health poll; report any checker mismatch with the script's diagnostic output.
