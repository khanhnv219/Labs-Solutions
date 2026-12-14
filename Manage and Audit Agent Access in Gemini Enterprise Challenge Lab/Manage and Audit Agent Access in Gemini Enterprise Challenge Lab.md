# Manage and Audit Agent Access in Gemini Enterprise: Challenge Lab || Course 1983 ||

Script version: `fix2-2026-12-14`. Run everything in **Cloud Shell**
inside the lab session.

## What is verified vs unverified

Verified from the course page
(https://www.skills.google/course_templates/1983), the Credly badge
criteria ("Successful completion of the hands-on challenge lab") and
the public challenge scenario:

- Scenario: cloud engineer for the **Cymbal Pools finance team**;
  deploy a BigQuery-enabled agent to Agent Runtime to process
  **invoice data** with natural language; you inherit an unsecured
  deployment.
- Tasks: configure the ADK and prepare the pre-written BigQuery agent
  code; deploy to Agent Runtime with a **dedicated SPIFFE Agent
  Identity**; identify the access failure (queries blocked before any
  grant); apply **least-privilege IAM roles** to the agent identity so
  it can safely **query and update** BigQuery; validate with
  natural-language queries in the Agent Runtime Playground.

Unverified (not visible on public pages; confirm from your logged-in
lab page and report back so this guide can be pinned):

- The lab code (GSP/GENAI/ARC number) and exact lab title.
- The exact display name the checker expects for the deployed agent
  (script default: `BigQuery Invoice Agent`; override with
  `AGENT_DISPLAY_NAME=...` if your task text names it).
- The exact dataset/table names (script auto-detects an `*invoice*`
  table at run time and prints what it picked).
- The exact update instruction and its values (script asks you to
  paste it from the task text at run time).
- Whether the checker reads project-level IAM bindings only. The
  script grants least-privilege first (project
  `roles/bigquery.jobUser` + dataset `roles/bigquery.dataEditor` +
  `roles/serviceusage.serviceUsageConsumer`), verifies by actually
  querying through the agent, and escalates to project-level
  `roles/bigquery.user`, then `roles/bigquery.dataEditor`, only if
  the agent is still blocked.

Panel values you may need to confirm/report: lab code + title,
default region, model id (only if the agent code reads `MODEL` from
`.env`), the agent-code bucket/folder (only if auto-discovery fails),
the staging bucket (only if `gs://<PROJECT_ID>-bucket` does not
exist), the exact update instruction, and the agent principal (only
if the API does not return `spec.effectiveIdentity` and the
constructed principal is rejected — copy it from Console > Agent
Runtime > your agent > **Identity** tab).

## Run

```
curl -LO https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/b3d3b69affde5e75bb0b705689982d639e8038f9/Manage%20and%20Audit%20Agent%20Access%20in%20Gemini%20Enterprise%20Challenge%20Lab/manage-and-audit-agent-access.sh
grep -n "fix2-2026-12-14" manage-and-audit-agent-access.sh
chmod +x manage-and-audit-agent-access.sh
./manage-and-audit-agent-access.sh
```

The `grep` must print the `fix2-2026-12-14` marker before you run
anything (guards against a stale cached copy). Optional self-test of
the readiness-poll logic with mocked HTTP codes:

```
./manage-and-audit-agent-access.sh --self-test
```

What the script does, in order:

1. Auto-detects and prints the Project ID; detects the region
   (prompts only if detection fails). Checks CLIs and APIs
   (check-first; API enabling is warn-and-continue because Qwiklabs
   students usually lack `serviceusage.services.enable`).
2. Locates the pre-written agent code (local `agent.py` with
   `BigQueryToolset`, else `gs://<PROJECT_ID>-bucket/**/agent.py`,
   else prompts for the path from your lab text), installs
   `requirements.txt`, writes `.env`, and patches the BigQuery
   toolset to `WriteMode.ALLOWED` so the agent can update data
   (backup `agent.py.bak-fix1`, diff printed; unrecognised code
   shapes pause with the exact manual edit).
3. Writes `.agent_engine_config.json`
   (`{"identity_type": "AGENT_IDENTITY"}`) so Agent Runtime
   provisions a dedicated SPIFFE identity, then deploys with
   `adk deploy agent_engine`. An existing engine with the same
   display name is reused (resume-safe; never redeploys a healthy
   agent, because a redeploy would mint a new identity and orphan
   the IAM grants).
4. Polls the real `GET reasoningEngines/{id}` endpoint and creates
   a session. HTTP 401/403 fails fast with diagnostics; a 404 after
   the engine reports Ready is treated as "request reached the
   agent", not as a broken service.
5. Reads the agent principal from `spec.effectiveIdentity`
   (documented fallback: `principal://agents.global.org-<ORG>.…` or
   `…proj-<PROJECT_NUMBER>…` trust domain), auto-detects the
   invoice dataset/table, and runs a schema query **before** any
   grant to identify the access failure (response saved to
   `~/agent-access-pre-grant.txt`).
6. Grants least-privilege IAM to the agent principal, reads the
   effective bindings back and prints them, then polls the agent
   schema query until it succeeds (IAM propagation), escalating
   only if still blocked.
7. Validates read access (schema + row-count questions through the
   agent, cross-checked with `bq query`), asks you to paste the
   exact update instruction from the task text, sends it through
   the agent, and verifies the affected record plus row counts
   before/after. Type `SKIP` at that prompt to do the update
   manually in the Playground instead (exact steps printed).
8. Prints a summary with the Playground URL and pauses once for the
   manual Playground pass + **Check my progress** clicks
   (`SKIP_PLAYGROUND_PAUSE=1` skips the pause).

The script prints `>>> Check my progress <<<` markers after the
deploy, IAM-grant and validation phases. Click the matching check
in the lab panel at each marker (or all of them at the end; the
state they verify persists).

## Manual Playground validation (do this even though the script queries via API)

1. Open the Playground URL printed in the summary (Console > Agent
   Runtime > your agent > **Playground**).
2. Ask: `What is the schema of the <TABLE> table in the <DATASET> dataset? List its columns and types.`
3. Ask: `How many rows are in the <DATASET>.<TABLE> table?`
4. Give the exact update instruction from your lab task text.
5. Ask the agent to display the affected record.
6. Click **Check my progress** for every task.

The API calls in the script run the same BigQuery jobs under the
agent identity, but repeating them in the Playground covers checkers
that look at table state produced from a Playground session.

## Troubleshooting

- **Agent still blocked after grants:** IAM propagation can take a
  few minutes; the script polls for up to ~4 minutes per escalation
  level and prints diagnostics (engine JSON, effective bindings,
  recent logs) before failing. Rerunning the script is resume-safe.
- **Principal rejected (`INVALID_ARGUMENT`):** copy the exact
  `principal://…` value from Console > Agent Runtime > your agent >
  **Identity** tab; the script prompts for it automatically when a
  grant fails this way. Note IAM bindings need the `principal://`
  form, not the raw `spiffe://` string.
- **Redeploy trap:** deleting and recreating the engine mints a new
  reasoning-engine ID and therefore a new agent identity; old
  grants do not carry over. The script avoids redeploys and always
  re-reads `spec.effectiveIdentity` from the live engine.
- **403 vs 404 while polling:** 401/403 means IAM/identity blocks
  the request (real problem); an app-level 404 after the engine is
  Ready means the request reached the agent. The script classifies
  these separately and never reports a Ready engine as broken on a
  404 alone.
- **Wrong table picked:** the script prints every candidate
  dataset/table and selects the first `*invoice*` table. If your
  lab uses a different name, rerun and answer the
  `DATASET.TABLE` prompt (delete `~/agent-access-lab-state.env`
  first if a wrong target was saved).
