# Design and Implement Network Security in Google Cloud: Challenge Lab || GSP399 (course 1736)

Marker: `fix10-2026-12-18` · Script commit: `2b2551fdd0eea7854ffae6be29cf48a738b1f4a8`

New solution (no previous repo solution for GSP399).

## Run (Cloud Shell)

```bash
curl -LO https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Design%20and%20Implement%20Network%20Security%20in%20Google%20Cloud%20Challenge%20Lab/gsp399.sh
grep -q 'SCRIPT_MARKER=fix10-2026-12-18' gsp399.sh && echo MARKER_OK || { echo STALE_STOP; exit 1; }
chmod +x gsp399.sh
./gsp399.sh
```

Panel values: none in the normal path — Project ID auto-detected/printed; VPC (`unified-vpc`), `private-instance`, `compromised-vm`, subnets/zones/regions, bastion name+external IP, router/NAT names all runtime-validated from live lists. Prompts (validated `read -p`) only if Project ID auto-detection fails, the VPC name is neither `unified-vpc` nor `unified-network`, or the bastion external IP cannot be auto-detected (copy it from the lab panel/instance list then).

## What the script does

- CLI capability checks via `--help` for migrate/associations/tags/NAT update; API check-first warn-continue (compute, cloudresourcemanager).
- Task 1 (phased migration to `unified-fw-policy`): lists legacy rules on the runtime VPC, classifies tagged vs untagged vs baseline `*egress*`. Phase 1 migrates untagged with an exclusion file (tagged names + `.*egress.*`, `--force`). Exports tag mapping, creates IAM tag key `vpc-tags` (purpose `GCE_FIREWALL`, purpose-data `network=<PROJECT>/<NETWORK>`) and a value per legacy tag, fills `tag_map.json` as `{"<tag>": "tagValues/<numeric>"}` (service-account keys `sa:<email>` mapped to `sa-<local>` values), binds via `--bind-tags-to-instances` plus direct bindings, Phase 2 migrates tagged rules with the mapping file. Polls policy rule count ≥ legacy non-egress count (bounded 300 s, elapsed printed), creates + polls the policy association (bounded 180 s), sets enforcement `BEFORE_CLASSIC_FIREWALL` with read-back. **Pauses** so you click Check my progress for Task 1 while legacy rules still exist, then disables+deletes legacy rules, keeping baseline `*egress*` rules intact.
- Task 2: runtime-validates router (`unified-router` or the runtime router for the VPC/region) and NAT name; reads current NAT mode/subnetworks; remaps with `--nat-custom-subnet-ip-ranges=<private-instance subnet>:all` (self-link fallback); polls the NAT describe until the correct subnet appears (bounded 180 s). Tests outbound DNS/HTTPS from `private-instance` via IAP SSH (`getent hosts example.com` + curl HTTPS); creates `allow-iap-ssh` (35.235.240.0/20 tcp:22) only if the first test is not clean, then retries bounded 240 s with NAT/route diagnostics on timeout.
- Task 3: target tag from `compromised-vm` runtime tags (adds tag `compromised-vm` only if none). Creates/updates `containment-deny-http` (INGRESS DENY tcp:80 from 0.0.0.0/0, priority 1000) and `allow-forensics-ssh` (ALLOW tcp:22 from `<bastion external IP>/32` only), each with describe read-back; also adds a global-policy deny at priority 100 when a secure tag value exists for the target tag (because `BEFORE_CLASSIC_FIREWALL` could otherwise let a migrated allow win over the classic deny). Enables VPC Flow Logs on the compromised VM's subnet and polls `logConfig.enable=True` (bounded 120 s). Traffic tests: HTTP to the compromised external IP (expect BLOCKED: code 000/403) and bastion→compromised TCP 22 port check.
- Resume-safe: existing policy skips Phase 1, existing tag key/values/association/rules/NAT mapping/flow logs are detected and skipped or updated in place; already-deleted legacy rules are skipped.

## Manual steps

1. At the script's PAUSE, click **Check my progress** for Task 1, then press Enter to let it delete legacy rules.
2. If an IAP SSH asks to Authorize, click Authorize once and re-run (resume-safe).
3. At the end, click **Check my progress** for Tasks 2–3.

## Grounding / variants

GSP399 lab text (focuses/158288, manual updated 2026-05-19) names `unified-vpc`, `unified-fw-policy`, `private-instance`, `unified-nat`, `unified-router`, `compromised-vm`, `containment-deny-http`, `allow-forensics-ssh`, and instructs keeping baseline `*egress*` rules (pass `--force` or exclude `*egress*`). Predecessor labs in course 1736 ground the mechanics: GSP738 (phased migrate, exclusion file, `vpc-tags` key/values web/ssh/external/internal, association, BEFORE_CLASSIC_FIREWALL, disable+delete cleanup) and GSP612 (deny tcp:80 target-tag rule, bastion-IP/32 SSH rule, `--enable-flow-logs`). Known variant: GSP738 calls the VPC `unified-network` — the script accepts either runtime name and prints which it used.

## Unverified (not run in a live lab)

- Exact pre-provisioned names/tags/subnets in the GSP399 instance (script discovers them at runtime; stops with a clear message if `private-instance`/`compromised-vm` are absent).
- Whether the checker wants the Task 3 rules as classic VPC rules only, global-policy rules only, or either — script creates the named classic rules (per GSP612 pattern) plus a global deny when possible.
- Whether `--nat-custom-subnet-ip-ranges=<subnet>:all` matches the checker's expected NAT shape vs `--nat-all-subnet-ip-ranges` (script chooses the explicit correct-subnet mapping the task text asks for).
- Whether the extra `allow-iap-ssh` classic rule (created only if SSH test fails) affects the Task 1 cleanup check.
- GSP399 credit cost (~5) unverified; lab rating/timing from the focuses page only.

## fix10-2026-12-18 audit notes

- Task 1 is gated end to end: tag bindings read back per VM, unresolved tag mappings stop the run, and enforcement switches to BEFORE_CLASSIC_FIREWALL only after the policy rule count reaches the legacy count. A completed Task 1 is detected and skipped (including its pause) on reruns; EOF at the pause no longer deletes legacy rules.
- NAT mapping is verified by JSON verdict (exact subnet tokens); allow-forensics-ssh now includes the bastion internal /32 alongside the external one; containment is proven only by a connection that never completes (HTTP 403 from the compromised server counts as reachable).
- Mock tests: 25/25. Not yet run live.

## fix10-2026-12-18 (batch push 2026-12-18)

Pushed in the single 2026-12-18 batch commit; guide URL tracks `main`, the run command's marker grep (`fix10-2026-12-18`) is the version guard.
