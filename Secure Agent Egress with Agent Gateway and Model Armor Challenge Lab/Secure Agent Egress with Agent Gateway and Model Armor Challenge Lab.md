# GSP542 Secure Agent Egress with Agent Gateway and Model Armor: Challenge Lab

- Marker: `gsp542 fix1-2026-12-14`
- Course: 1841 (GEAR skill badge, single challenge lab, 5 credits per inventory — re-verify credits on the lab page before Start)
- Script: `gsp542.sh`

## Run commands

Run in Cloud Shell inside the lab session. Fetch by exact commit and grep the marker before running (the commit below is filled in after push; until then use the raw URL from the push report):

```bash
curl -sL "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/<COMMIT>/Secure%20Agent%20Egress%20with%20Agent%20Gateway%20and%20Model%20Armor%20Challenge%20Lab/gsp542.sh" -o gsp542.sh
grep -n "gsp542 fix1-2026-12-14" gsp542.sh
bash gsp542.sh
```

## Panel values to copy (script prompts, no defaults)

| Prompt | Where to copy from |
|---|---|
| Region | Task text / lab panel (e.g. `us-central1`) |
| Agent Gateway name | Task text, exact spelling |
| Model Armor template ID | Task text, exact spelling |

Project ID is auto-detected from `gcloud config` and printed; the script only prompts if detection fails.

## What the script does (task mapping)

| Script step | Resource | Notes |
|---|---|---|
| Task 1 | Model Armor template | PI/jailbreak enabled (`LOW_AND_ABOVE`), SDP basic enabled, malicious URI enabled, RAI filters (hate speech, harassment, sexually explicit, dangerous) at `HIGH`. Read-back via describe, then polls the real `POST :sanitizeUserPrompt` route. |
| Task 2 | Agent Gateway | `googleManaged`, `governedAccessPath: AGENT_TO_ANYWHERE`, protocols MCP+A2A, regional Agent Registry URI. Polls until `agentGatewayCard` (serviceExtensionsServiceAccount + mtlsEndpoint) is populated. |
| IAM | Gateway SA grants | `roles/modelarmor.calloutUser`, `roles/serviceusage.serviceUsageConsumer`, `roles/modelarmor.user` for the gateway tenant SA from the gateway card. |
| Task 3 | IAP `REQUEST_AUTHZ` | Extension `service: iap.googleapis.com`, `iapPolicyVersion: "V2"`, enforced (no DRY_RUN), policy targets the gateway. |
| Task 4 | Model Armor `CONTENT_AUTHZ` | Extension `service: modelarmor.<REGION>.rep.googleapis.com` with `model_armor_settings` pointing request+response to the template; policy `httpRules` match `application/json` / `text/` on prefix `/`. |
| Task 5 | Agent binding | Discovers reasoningEngines in the region; PATCHes `agentGatewayConfig.agentToAnywhereConfig.agentGateway`. Pauses with exact Console/SDK steps only if the PATCH fails. |
| Verify | Sanitize tests | Injection prompt must return `MATCH_FOUND`; benign prompt `NO_MATCH_FOUND`. |

Extension/policy names default to `<gateway>-iap-ext`, `<gateway>-iap-policy`, `<gateway>-ma-ext`, `<gateway>-ma-policy`. If your task text names them explicitly, edit the four variables at the top of the script before running.

## Readiness classification (mock-tested)

- Sanitize `200` → PASS (template serving).
- Sanitize `401/403` → FAIL_AUTH (IAM blocks; script prints diagnostics and stops).
- Sanitize `404` → FAIL_PATH (request reached Model Armor, template/region wrong).
- Gateway readiness = `agentGatewayCard.serviceExtensionsServiceAccount` non-empty **and** `mtlsEndpoint` present; bounded 600s poll with diagnostics on timeout. The script never assumes `GET /` returns 200.

## Routes printed at runtime

- Agent Gateway: `gcloud [beta|alpha] network-services agent-gateways import` (track probed at runtime) or REST `POST https://networkservices.googleapis.com/v1alpha1/projects/<P>/locations/<R>/agentGateways?agentGatewayId=<name>`.
- Authz extensions: `gcloud service-extensions authz-extensions import` or REST `POST .../v1alpha1/.../authzExtensions?authzExtensionId=<name>`.
- Authz policies: `gcloud network-security authz-policies import` or REST `POST https://networksecurity.googleapis.com/v1/.../authzPolicies?authzPolicyId=<name>`.
- Model Armor template: `gcloud model-armor templates create` (with regional endpoint override) or REST `POST https://modelarmor.<REGION>.rep.googleapis.com/v1/.../templates?templateId=<id>`.

## Pauses / manual steps

- Only one pause: if the agent-binding PATCH fails, the script prints exact Console and Python SDK steps and waits for Enter.
- If no agent exists yet and the lab expects an ADK deploy first, deploy the agent per the task text, then re-run the script (resume-safe).
- IAM UAP (`iap.resources.egressViaIAP`) creation for the agent identity is **not** automated: it needs the org ID and the exact agent principal from the live session. If a task check fails on egress authorization, create the IAM access policy per the task text (Console: IAM > Access policies, or `gcloud iam access-policies`), granting `iap.resources.egressViaIAP` to the agent identity on the destination resources, then re-run.

## Known variants

- None recorded yet. If the live task text differs (different filter confidence, DRY_RUN audit-only IAP mode, VPC egress with PSC network attachment, SGP policy), record the variant here and extend the script additively — do not replace the handling above.

## Unverified (manual not public at authoring time)

- Exact task count/order and checker-expected resource names in the live GSP542 manual (skills.google course 1841 publishes no public manual text; script prompts for region/gateway/template from the task text instead of guessing).
- Whether the checker requires an IAM UAP / `roles/iap.egressor` grant in addition to the IAP REQUEST_AUTHZ policy.
- Whether the agent-binding PATCH field (`agentGatewayConfig.agentToAnywhereConfig.agentGateway`) matches the live aiplatform v1beta1 schema — the script prints the PATCH result and falls back to manual steps.
- VPC-egress variant (PSC network attachment + ACT) is not scripted; the script covers internet egress (`googleManaged` without `networkConfig`).
- Credits (5) from the 14/12 inventory, spot-verified class; confirm on the lab page.
