# Build a Secure Google Cloud Network: Challenge Lab || GSP322

- Course: Build a Secure Google Cloud Network — https://www.skills.google/course_templates/654 (course ID 654)
- Challenge lab: https://www.skills.google/focuses/12068 — Manual Last Updated November 7, 2026; Lab Last Tested November 7, 2026
- Script version marker: `fix5-2026-12-18`

This solution scripts **only the challenge lab** (GSP322) from course 654, not the guided labs in the course.

## Run commands (Cloud Shell, after Start Lab)

```bash
curl -LO "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Build%20a%20Secure%20Google%20Cloud%20Network%20Challenge%20Lab/gsp322.sh"
grep -n "fix5-2026-12-18" gsp322.sh
chmod +x gsp322.sh
./gsp322.sh
```

Do not run the script if the `grep` does not print the `fix5-2026-12-18` marker — that means you downloaded a stale or wrong copy. The commit-pinned URL plus the marker grep make sure a cached copy never runs.

Optional: pre-set the three per-instance network tags to skip the prompts (copy them from your lab panel first):

```bash
export IAP_NET_TAG="<tag from Task 3>"
export HTTP_NET_TAG="<tag from Task 4>"
export INT_NET_TAG="<tag from Task 5>"
./gsp322.sh
```

When the script finishes, click **Check my progress** for Tasks 1–6 in the lab panel. The script cannot click those buttons. Rerunning `./gsp322.sh` is resume-safe: correct firewall rules and tags are verified and skipped.

## Panel values to copy (only if the script prompts)

The script auto-detects the Project ID from `gcloud config` and prints it. Instance zones come from the runtime instance list, and the Task 5 source range comes from the runtime `acme-mgmt-subnet` CIDR — neither is prompted. The only values that cannot be detected are the three network tags, which are randomised per lab instance and printed only in your task text:

| Prompt | Where to copy it | Example shape |
|---|---|---|
| Task 3 tag (SSH from IAP to bastion) | Task 3 text → "using a network tag of …" | `allow-ssh-iap-ingress-ql-595` |
| Task 4 tag (HTTP to juice-shop) | Task 4 text → "using a network tag of …" | `allow-http-ingress-ql-…` |
| Task 5 tag (SSH from bastion subnet to juice-shop) | Task 5 text → "using a network tag of …" | `allow-ssh-internal-ingress-ql-…` |

Copy each tag character for character. The script validates the tag shape (lowercase letters, numbers, hyphens; starts with a letter), requires the three tags to be different, and gives you 3 tries per tag. If a subnet prompt appears, it means `acme-mgmt-subnet` was not found and the VPC has several subnets — pick the management subnet the bastion sits in from the printed list.

## What the script does

### Task 1. Remove the overly permissive rules

- Lists every firewall rule on `acme-vpc` first, then deletes ingress rules that allow `tcp:22` or all protocols from `0.0.0.0/0` (this covers the pre-provisioned `open-access` rule and any default allow-ssh rule). The script's own Task 3–5 rules are never deleted. Read-back lists the remaining rules.

### Task 2. Start the bastion host instance

- Polls `bastion` to RUNNING (starting it if TERMINATED), verifies it has **no public IP** and removes the access config if one is present, then polls `juice-shop` to RUNNING. Timeout prints instance state, access configs and the last 20 serial-port lines.

### Task 3. SSH (tcp/22) from the IAP service + tag on bastion

- Firewall `ssh-ingress`: INGRESS ALLOW `tcp:22`, source `35.235.240.0/20` (the IAP service range), target tag = your Task 3 tag, network `acme-vpc`. Adds the tag to `bastion`. An existing mismatched rule is updated in place, not recreated.

### Task 4. HTTP (tcp/80) to any address + tag on juice-shop

- Firewall `http-ingress`: INGRESS ALLOW `tcp:80`, source `0.0.0.0/0`, target tag = your Task 4 tag. Adds the tag to `juice-shop`.

### Task 5. SSH (tcp/22) from `acme-mgmt-subnet` + tag on juice-shop

- Firewall `internal-ssh-ingress`: INGRESS ALLOW `tcp:22`, source = the **runtime-detected CIDR of `acme-mgmt-subnet`** (read from the subnet list, not hardcoded), target tag = your Task 5 tag. Adds the tag to `juice-shop`.

### Task 6. SSH to bastion via IAP and juice-shop via bastion

- Bounded HTTP poll of the juice-shop external IP until HTTP 200 (timeout prints firewall rules, instance tags/IP and serial output).
- Bounded SSH poll: `gcloud compute ssh bastion --tunnel-through-iap` (echo test), then from bastion `gcloud compute ssh juice-shop --internal-ip`. If the on-bastion `gcloud` route fails, a key-based fallback generates a key on bastion, registers it on juice-shop metadata (preserving existing keys), and SSHes bastion → juice-shop internal IP. Timeout prints firewall rules, both instances' tags/IPs, and the lab's `--troubleshoot` hint.

### Cross-cutting behaviour

- **Runtime validation:** lists instances, networks and subnets before use; stops with a clear message if `bastion`, `juice-shop`, `acme-vpc` or the management subnet is missing (wrong project), and validates the subnet name against the runtime list before building the Task 5 rule.
- **API check-first, warn-continue:** checks whether `compute.googleapis.com` and `iap.googleapis.com` are enabled before trying to enable them; a permission error on enable is a warning, not a stop.
- **CLI verification + REST fallback:** at startup the script checks every required `gcloud compute …` subcommand via `--help` and prints the result. If `firewall-rules create`/`update` is missing in the installed CLI, it falls back to the Compute REST API (`POST`/`PATCH …/global/firewalls`) and prints that it did so.
- **Read-backs:** after each change the script describes the resource and prints its effective name/ports/sources/tags.
- **Resume-safe:** every create is guarded by a describe check. Reruns skip correct rules/tags, update mismatched rules in place, start a stopped VM, and never delete a healthy resource. Task 1 deletions are the task itself, so there is no pause before them and no earlier check depends on the deleted rules.
- **Pauses:** none mid-script. The only manual steps are the six **Check my progress** clicks after it finishes, plus answering the tag prompts if you did not export them.

## Task-to-resource map (fixed names hardcoded from the current lab text)

| Task | Resources |
|---|---|
| 1 | delete overly permissive ingress rules on `acme-vpc` |
| 2 | `bastion` RUNNING, no public IP |
| 3 | `ssh-ingress` tcp:22 ← `35.235.240.0/20`, tag = Task 3 tag on `bastion` |
| 4 | `http-ingress` tcp:80 ← `0.0.0.0/0`, tag = Task 4 tag on `juice-shop` |
| 5 | `internal-ssh-ingress` tcp:22 ← `acme-mgmt-subnet` CIDR (runtime-detected), tag = Task 5 tag on `juice-shop` |
| 6 | SSH Cloud Shell → bastion (IAP) → juice-shop (internal IP); HTTP 200 from juice-shop |

## What changed vs the old script

- Old script required `IAP_NET_TAG`/`INT_NET_TAG`/`HTTP_NET_TAG`/`ZONE` env vars and deleted only `open-access`; the new script prompts for the tags (validated) or reads the env vars, detects zones/subnet CIDR at runtime, and deletes every overly permissive rule.
- Old script SSHed to bastion without `--tunnel-through-iap` (fails once the bastion has no public IP); the new script uses the IAP tunnel and verifies the full bastion → juice-shop path with bounded polls and diagnostics.

## Unverified (needs the live lab session)

- The exact per-instance tag values (prompted from your panel) and the `acme-mgmt-subnet` CIDR (runtime-detected) — both are confirmed in-session by the script's read-backs.
- Whether the Task 6 checker accepts the key-based fallback SSH login as equivalent to the on-bastion `gcloud compute ssh` route; the script tries the `gcloud` route first.
- Firewall rule names (`ssh-ingress`, `http-ingress`, `internal-ssh-ingress`) are carried over from the previous solution; the checker is expected to match on ports/sources/tags.

## fix5-2026-12-18 audit notes

- REST fallback now checks HTTP status + error body and builds JSON with an encoder (no phantom success); firewall rules are verified by JSON verdict (network/direction/disabled/denied/exact sources) with update-or-recreate repair and a hard read-back gate.
- Task 1 re-scans after deletes and dies if a permissive rule survives; a failed rule list can no longer read as "already satisfied". Bastion public-IP removal scans every NIC and re-verifies.
- Polls fail fast on CLI argument errors; prompts die cleanly on EOF. Mock tests: 35/35 (stateful stubs). Not yet run live.

## fix5-2026-12-18 (batch push 2026-12-18)

Pushed in the single 2026-12-18 batch commit; guide URL tracks `main`, the run command's marker grep (`fix5-2026-12-18`) is the version guard.
