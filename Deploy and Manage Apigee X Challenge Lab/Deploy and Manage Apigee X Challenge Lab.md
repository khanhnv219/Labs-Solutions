# Deploy and Manage Apigee X: Challenge Lab || [GSP349](https://www.skills.google/course_templates/661/labs/613017) ||

Created 2026-12-12 (`fix3-2026-12-12`) against the current lab guide
(manual last updated July 30, 2026): 5 tasks — (1) add `staging`
environment + `staging-group`, (2) access routing via provisioning
wizard, (3) NAT address `apigee-nat-ip`, (4) Cloud Armor policy
`protect-apigee`, (5) attach `staging` to the runtime instance.

Setup already done for you in the lab: APIs enabled, VPC `api-vpc`,
subnet `api-subnet`, wizard step 3 (evaluation org) started — org
provisioning may still be running when you start. There is no API proxy
to build in this lab; `hello-world` in `eval` is pre-deployed.

Values that only appear after **Start Lab** (Project ID, region) are
asked by the script with `read -p` at runtime — nothing to edit before
running. Fixed lab names: `eval` / `eval-group` (existing), `staging` /
`staging-group`, hostname `staging.example.com`, runtime instance (auto-detected from the Apigee API; usually
`eval-instance` — note `api-portal` in the lab text is only a naming
example, not a real instance), NAT `apigee-nat-ip`, policy `protect-apigee`.

### Run in Cloud Shell

```bash
curl -fsSL -o gsp349.sh "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Deploy%20and%20Manage%20Apigee%20X%20Challenge%20Lab/gsp349.sh?v=$(date +%s)"
grep -n "fix3-2026" gsp349.sh
chmod +x gsp349.sh
./gsp349.sh
```

> GitHub raw can serve a cached copy for a few minutes after a push.
> If `grep` does not show `fix3-2026-12-12`, wait or download from the
> commit-specific URL given when the update was reported.

### Hybrid flow

**Phase 1 (automatic) — wait for provisioning + Task 1**

- Checks APIs first (`apigee`, `compute`, `servicenetworking`,
  `cloudkms`); enabling is warn-and-continue because Qwiklabs student
  accounts usually lack `serviceusage.services.enable` and the APIs are
  pre-enabled.
- Polls the Apigee org every 30s and auto-detects/validates the runtime instance from the API (one instance = used automatically; never type a name like `api-portal` from the naming example) with elapsed time
  (provisioning can take a long while; watch the lab timer).
- Task 1 via Apigee API (idempotent — detects existing resources):
  environment `staging` with `apiProxyType=PROGRAMMABLE`,
  `deploymentType=PROXY`; env group `staging-group` with hostname
  `staging.example.com`; attaches `staging` into `staging-group`,
  retrying while new resources register.
  The lab text says use the Apigee UI for Task 1; the script creates
  the same resources via API. UI alternative if you prefer / if a check
  complains: Apigee UI > Admin > Environments > Overview >
  **+Environment** (`staging`, programmable proxy, proxy deployment),
  then Groups > **+Environment Group** (`staging-group`, hostname
  `staging.example.com`), edit the group and add `staging`.
  `>>> Check my progress: Task 1 <<<`

**Manual in Console — Task 2 access routing (wizard only)**

1. Open the Apigee X provisioning wizard from the lab Task 2 link.
   If wizard step 3 is still running, wait for it to complete first.
2. Step 4: enable internet access, subnetwork **`api-subnet`**,
   DNS = default wildcard **`nip.io`**. Finish the wizard; wait for
   the global load balancer / backend service to appear.
   `eval-group` hostname becomes `<runtime-IP>.nip.io`.
3. Optional test: `curl -i https://<runtime-IP>.nip.io/hello-world`
   `>>> Check my progress: Task 2 <<<`
4. Wrong subnet/DNS? Per the lab note: Network services > Load
   balancing, delete the load balancer, refresh the wizard, redo step 4.
5. Press **Enter** in Cloud Shell to continue. The script then detects
   the backend service (prefers `apigee-proxy-backend`).

**Phase 2 (automatic) — Tasks 3, 4, 5**

- Task 3: creates NAT address **`apigee-nat-ip`** on the auto-detected runtime instance (re-validated before Task 3; a 404 instance stops immediately instead of polling)
  via the Apigee API if missing, polls until it has an IP, activates
  it (`:activate`), polls until state `ACTIVE`.
  `>>> Check my progress: Task 3 <<<`
- Task 4: Cloud Armor policy **`protect-apigee`**, default rule allow
  all, rule priority **1000** = `evaluatePreconfiguredExpr('rce-stable')`
  (stable RCE rule) with action **deny-403**; attaches the policy to
  the global backend service from Task 2. If current Cloud Armor
  rejects the old expression name, the script falls back to
  `evaluatePreconfiguredWaf('rce-v422-stable')` and prints a note —
  report which expression was used if the Task 4 check fails.
  Optional live test via the eval-group nip.io hostname:
  `curl -i https://<IP>.nip.io/hello-world?doc=/bin/ls` should return
  403 once rules propagate (a few minutes; not required for the check).
  `>>> Check my progress: Task 4 <<<`
- Task 5: attaches **`staging`** to the same validated runtime instance via the Apigee API
  if not already attached, polls the long-running operation and then
  the attachment list (can take several minutes).
  `>>> Check my progress: Task 5 <<<`

### Notes

- Script is re-runnable: existing environment/env group/NAT/policy/
  rule/attachments are detected and skipped or repaired (missing
  hostname, wrong rule 1000 expression).
- Long waits are normal in this lab: org provisioning (wizard step 3),
  load balancer creation (Task 2), NAT activation, Cloud Armor
  propagation, and environment attachment (Task 5). The script polls
  with progress echoes instead of failing early — do not restart the
  lab just because a check is not green immediately; wait, re-check,
  and re-run the script if needed.
- If Task 4 has no backend service, Task 2 was not finished — complete
  the wizard first, then re-run the script.
