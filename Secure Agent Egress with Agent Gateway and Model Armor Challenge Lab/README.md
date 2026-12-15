# GSP542 - Secure Agent Egress with Agent Gateway and Model Armor: Challenge Lab

Course 1841. Lab: https://www.skills.google/course_templates/1841/labs/650317
(Manual Last Updated November 10, 2026; Lab Last Tested November 10, 2026).

Script version marker: **fix3-2026-12-15**.

## Run

Start the lab first (the assets bucket and pre-deployed VPC/Cloud Run
only exist after Start), open Cloud Shell, then:

```bash
curl -LO "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/eb8a7e5ed046d3d3b263a2c0fabff6eace02e959/Secure%20Agent%20Egress%20with%20Agent%20Gateway%20and%20Model%20Armor%20Challenge%20Lab/gsp542.sh"
grep -n "fix3-2026-12-15" gsp542.sh
chmod +x gsp542.sh
./gsp542.sh
```

Do not run the script if the `grep` finds no `fix3-2026-12-15` marker —
that means a stale cached copy.

## What it does

The lab is Terraform-based: the starter `main.tf` in
`gs://<PROJECT_ID>-assets` carries TODO sections for Tasks 2–4.

- Task 1: downloads the assets to `~/agent-security-lab`, installs
  Terraform 1.9.0 if missing, verifies the pre-deployed `agent-vpc`
  and `mcp-legacy-db`.
- Task 2: sets `governed_access_path = "AGENT_TO_ANYWHERE"` on
  `google_network_services_agent_gateway` (`agent-egress-gateway`),
  prints the diff, validates, applies (retries on the lab's
  "service account does not exist" note).
- Task 3: uncomments the Model Armor section, sets the
  prompt-injection/jailbreak `filter_enforcement = "ENABLED"` on
  `agent-safety-template`, maps `model-armor-policy` target to the
  gateway and its custom provider to `model-armor-extension`,
  applies (retries on `generic::aborted` gateway-provisioning).
- Task 4: uncomments the IAM/Auth Manager section, sets
  `roles/aiplatform.user` (Agent Principal) and
  `roles/modelarmor.user` (gateway service-extensions SA), maps the
  `iap-policy` target to the gateway, applies.
- Task 5: installs `google-cloud-aiplatform[agent_engines]>=1.149.0`
  in a venv, runs `deploy_agent.py` (retries permission errors after
  60s), writes `agent_engine_resource_name` into `terraform.tfvars`,
  re-applies, pauses for the manual Playground prompt-injection
  test, then verifies a Model Armor `BLOCKED` event in Cloud
  Logging (`protoPayload.serviceName="modelarmor.googleapis.com"`).

Project ID is auto-detected; REGION is auto-detected from gcloud
config or prompted. Every patch prints a diff and `terraform
validate` runs before each apply; if a TODO shape is not recognised
the script stops and prints the section for alignment. Reruns
resume: patched sections, Terraform state, and a deployed agent are
detected and skipped.
