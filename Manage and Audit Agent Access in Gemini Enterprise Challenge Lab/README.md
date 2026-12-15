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
curl -LO https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/9d53d7537ddf1408366932d793f88164e5a6764c/Manage%20and%20Audit%20Agent%20Access%20in%20Gemini%20Enterprise%20Challenge%20Lab/manage-and-audit-agent-access.sh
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

---

## fix update 2026-12-15 (audit notes)

# Guide notes — Manage and Audit Agent Access in Gemini Enterprise (course 1983)

Script: `manage-and-audit-agent-access.sh` **fix3-2026-12-15** (banner,
header and this guide must all show fix3-2026-12-15; grep the marker after
fetching, before running).
Repo path: `Manage and Audit Agent Access in Gemini Enterprise Challenge Lab/manage-and-audit-agent-access.sh`

Run in Cloud Shell inside the lab session. Expected duration: ~12–20 min
total (pip install 1–3 min, `adk deploy` 4–8 min, IAM propagation 1–5 min,
agent queries 1–2 min each). Reruns are resume-safe and much faster
(deploy/IAM/update steps are detected and skipped).

## What the user must report on lab open (lab code not publicly confirmed)

Before running, report back:
1. The **lab code** shown in the panel (course 1983 challenge lab code).
2. **Task text deltas** vs the script's assumed flow, especially:
   - the exact **agent display name** the tasks require (script default:
     `BigQuery Invoice Agent`; it prompts on fresh deploy — paste the
     task-text name if different);
   - the exact **IAM roles** the grant task names, and whether dataEditor is
     expected at **dataset** or **project** level (script grants
     `roles/serviceusage.serviceUsageConsumer` + `roles/bigquery.jobUser`
     at project level and `roles/bigquery.dataEditor` on the dataset);
   - the **dataset/table names** (script auto-discovers an `*invoice*`
     table; report if the lab uses a different table);
   - the **exact update instruction** (invoice fields/values) for the final
     task;
   - any task that must be done in the **Playground** specifically (script
     validates via API and pauses for a Playground pass at the end).
3. If a "Check my progress" fails: which task, plus the script output
   around the matching `>>> Check my progress` marker.

## Prompts (exact panel values, in order of appearance)

The script prompts only for values it cannot detect:
1. **Project ID** — only if auto-detection fails; copy from the lab panel.
2. **Region** — only if no default region is detectable; copy the lab
   default region (e.g. `us-central1`).
3. **Agent code location** — only if no local `agent.py` with
   `BigQueryToolset` and no lab-bucket copy is found; paste the `gs://`
   path or local folder from the task text.
4. **Model ID** — only if the agent code reads `MODEL` from `.env`; copy
   the model id from the panel/task text.
5. **Agent display name** (fresh deploy only) — copy from the task text,
   or press Enter for `BigQuery Invoice Agent`.
6. **Staging bucket** — only if `gs://<project>-bucket` is not accessible;
   paste the bucket from the panel (must exist; the script re-checks).
7. **Constructed principal confirmation** — only if the API does not return
   `spec.effectiveIdentity` within 180s; verify in Console > Agent Runtime
   > your agent > Identity tab, press Enter to accept or paste the exact
   `principal://...` value.
8. **BigQuery target `DATASET.TABLE`** — only if discovery finds zero or
   multiple invoice tables; copy from the task text.
9. **Agent principal correction** — only if a grant fails with a
   principal/member error; paste the exact `principal://...` from the
   console Identity tab.
10. **ESCALATE confirmations** — only if least-privilege access stays
    blocked after the corrective round; type `ESCALATE` only if you accept
    broader project-level roles (may fail a least-privilege checker).
11. **Update instruction** — paste the exact update instruction from the
    task text, or type `SKIP` for manual Playground steps.
12. **REDO** — only on rerun after a completed update; press Enter to skip.

## Pause points (script stops and waits for you)

- Manual `agent.py` edit pause — only if the write-mode auto-patch meets an
  unrecognised code shape; instructions are printed, press Enter after
  editing (script re-verifies `WriteMode.ALLOWED`).
- Playground update pause — only on the `SKIP` path; press Enter after
  completing the update in the Playground.
- Final pause — after the summary; do the Playground pass + click every
  "Check my progress", then press Enter. (`SKIP_PLAYGROUND_PAUSE=1` skips it.)
- Hard stops (script exits with instructions): engine deployed without
  Agent Identity, or agent code changed while an old engine exists →
  delete the engine in Console > Agent Runtime and rerun (script redeploys
  and re-grants IAM to the new principal), or rerun with
  `FORCE_REDEPLOY=1` and delete the old engine afterwards.

## Checkpoints

The script prints `>>> Check my progress: ... <<<` markers after deploy,
after the pre-grant access-failure check, after IAM grants, after query
validation, and after the update. Click the matching lab check at each
marker (or all at the end — resources persist).

## Troubleshooting quick map

- `identityType=SERVICE_ACCOUNT` / SA effectiveIdentity → the deploy did
  not enable Agent Identity; delete the engine, rerun. Confirm
  `.agent_engine_config.json` in the agent folder contains
  `{"identity_type": "AGENT_IDENTITY"}`.
- Agent still blocked after grants → read the read-back output; confirm in
  Console > IAM the principal holds BigQuery Job User (project) and
  BigQuery Data Editor (dataset). IAM can take a few minutes; rerun is safe.
- Update blocked by write mode → deployed code predates the write-mode
  patch; delete engine + rerun (or `FORCE_REDEPLOY=1`).
- Any failure: rerun the script (resume-safe) and report the task name +
  output around the failure.

## Run commands (pin after push)

Fetch by exact commit and grep the marker before running. `9d53d7537ddf1408366932d793f88164e5a6764c`
is replaced with the script commit SHA at push time (script commit first, then
this guide is pinned and pushed):

```bash
curl -sL "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/9d53d7537ddf1408366932d793f88164e5a6764c/Manage%20and%20Audit%20Agent%20Access%20in%20Gemini%20Enterprise%20Challenge%20Lab/manage-and-audit-agent-access.sh" -o "manage-and-audit-agent-access.sh"
grep -n "fix3-2026-12-15" "manage-and-audit-agent-access.sh"
bash "manage-and-audit-agent-access.sh"
```

If the startup banner does not show `fix3-2026-12-15`, you fetched a stale copy — stop and re-fetch.
