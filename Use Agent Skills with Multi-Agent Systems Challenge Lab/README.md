# Use Agent Skills with Multi-Agent Systems: Challenge Lab || GSP541 ||

Created 2026-12-14 (`fix1-2026-12-14`) for the current lab version
(manual last updated 2026-12-08, lab last tested 2026-12-04;
focuses/164314, course 1842). This is the heaviest GEAR challenge
lab: one lab, 6 checkpoints, 4 ADK agents plus a frontend deployed
to Cloud Run. There was no previous GSP541 solution in this repo.

Nothing to edit before running. The script auto-detects and prints
the Project ID, then asks for the two instance values it cannot
detect — copy them from the lab panel/task text:

- `REGION` — the lab's default region value (`project_0.default_region`)
- `MODEL` — the Gemini Flash model ID (`project_0.startup_script.gemini_flash_model_id`)

Both prompts are validated and have no default. If you already
exported `REGION`/`MODEL` (e.g. you sourced a `.env` from a partial
manual run), the script reuses and prints them instead of prompting.

## Run in Cloud Shell

Start the lab, open Cloud Shell, then:

```
curl -LO https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/9d53d7537ddf1408366932d793f88164e5a6764c/Use%20Agent%20Skills%20with%20Multi-Agent%20Systems%20Challenge%20Lab/gsp541.sh
chmod +x gsp541.sh
grep -m1 "fix1-2026-12-14" gsp541.sh
bash gsp541.sh --self-test
./gsp541.sh
```

The grep must print the `fix1-2026-12-14` marker; if it prints
nothing you got a cached old copy — re-download with a cache-buster
(`?x=$RANDOM` appended to the URL). `--self-test` mock-tests the
readiness classifier (200 pass / 404+Ready pass / 403 fail) without
touching Google Cloud.

## Pause policy

Per the 12 Dec 2026 rule the script runs straight through and pauses
exactly **once**, in Task 5, while the local agents are running, so
you can do the manual Web Preview test (port 8080) the script cannot
do. No task deletes a resource an earlier checkpoint needs — Tasks
1–5 validate files in `gs://<PROJECT_ID>-agent-bucket`, which stay
uploaded — so all six checkpoints can be clicked at the end from the
script's final summary.

The script is resume-safe: re-running reuses the downloaded starter
tree, re-applies every code patch idempotently, re-uploads the
checkpoint files, reuses a still-running local simulation, and skips
each Cloud Run service that is already Ready with the expected env
config (it redeploys only on env drift).

## What the script does, task by task

Provisioning: prints the auto-detected Project ID, prompts for
`REGION` and `MODEL`, checks the CLI surface (`gcloud run deploy
--source`, `gcloud storage cp`; prints the Cloud Run Admin API v2
REST fallback route if the CLI lacks them), enables `run`,
`cloudbuild`, `artifactregistry`, `aiplatform` and `storage` APIs
only if not already enabled (warn-and-continue if enable is denied),
and runtime-validates the two pre-provisioned buckets before using
them: `gs://<PROJECT_ID>-assets` (starter prefix
`multi-agent-system-skills-starter`) and
`gs://<PROJECT_ID>-agent-bucket` (checkpoint uploads). It stops with
a clear message if either is missing.

### Task 1 — Define a tool-using agent using ADK

Downloads the starter to `~/multi-agent-system-skills-starter`, runs
`uv sync`, writes and sources `.env` (`GOOGLE_CLOUD_PROJECT`,
`GOOGLE_CLOUD_LOCATION=global`, `GOOGLE_GENAI_USE_VERTEXAI=true`,
`REGION`, `MODEL`). Appends the lab's four researcher rules to
`agents/researcher/skills/SKILL.md` (including "Do not call any
function named 'skills_search'"), replaces `tools=[None]` with
`tools=[researcher_toolset]` in `agents/researcher/agent.py`,
compile-checks it, and uploads both files to the agent bucket.

### Task 2 — Implement structured output validation

Verifies `JudgeFeedback(BaseModel)` declares `status` and `feedback`
fields in `agents/judge/agent.py`, sets
`output_schema=JudgeFeedback`, sets `disallow_transfer_to_parent`
and `disallow_transfer_to_peers` to `True`, compile-checks, uploads.

### Task 3 — Define the Content Builder agent

Rewrites `agents/content_builder/skills/scripts/check_format.py`
(keeping the starter's function name and signature, discovered at
run time) to return `{"success": bool, "message": str}`. The two
required headings are detected from heading literals in the starter
script/SKILL.md at run time; if none are found it falls back to
requiring an H1 plus an H2 markdown heading, and prints which route
it took. Appends the "run the `check_format` validation script tool
before finalizing" instruction to
`agents/content_builder/skills/SKILL.md`, replaces `tools=[None]`
with `tools=[content_builder_toolset]`, compile-checks, uploads all
three files.

### Task 4 — Configure remote connections and workflow

In `agents/orchestrator/agent.py`: sets the judge remote connection's
`after_agent_callback` to
`create_save_output_callback("judge_feedback")`, sets the
`EscalationChecker` event `actions` to
`EventActions(escalate=True)`, sets `research_loop` sub-agents to
`[researcher, judge, escalation_checker]` and `root_agent`
sub-agents to `[research_loop, content_builder]` (each replacement
is anchored to its variable name, so file order cannot swap them).
Compile-checks and uploads.

### Task 5 — Test the system locally

Patches `run_local.sh` placeholders: `YOUR_GCLOUD_COMMAND_HERE` →
`$(gcloud config get-value project)`, `YOUR_REGION_VARIABLE_HERE` →
`global`, `YOUR_LOCAL_JUDGE_URL` →
`http://localhost:8002/a2a/agent/.well-known/agent-card.json`,
`YOUR_LOCAL_CONTENT_BUILDER_URL` →
`http://localhost:8003/a2a/agent/.well-known/agent-card.json`;
fails loudly if any `YOUR_*` placeholder remains. Uploads
`run_local.sh`, starts the local simulation in the background
(log: `~/multi-agent-system-skills-starter/run_local.log`), and
polls — bounded — the Judge (8002) and Content Builder (8003) agent
cards, the Researcher card (8001, advisory only: the lab pins only
8002/8003), and the frontend on port 8080. Then the script's single
pause: you open Web Preview on port 8080, submit a topic (e.g.
"Create a course about the history of coffee."), confirm the
researcher → judge loop → content builder flow, and press Enter.
The script stops the local servers.

### Task 6 — Deploy the microservices to Cloud Run

Deploys `researcher`, `judge` and `content-builder` from
`agents/researcher/`, `agents/judge/`, `agents/content_builder/`
(`--allow-unauthenticated`, 512Mi, env
`GOOGLE_CLOUD_PROJECT`/`GOOGLE_CLOUD_LOCATION=global`/
`GOOGLE_GENAI_USE_VERTEXAI=true`/`MODEL`). Captures their URLs,
deploys `orchestrator` with `RESEARCHER_AGENT_CARD_URL`,
`JUDGE_AGENT_CARD_URL` and `CONTENT_BUILDER_AGENT_CARD_URL` pointing
at each service's `/a2a/agent/.well-known/agent-card.json`, then
deploys the `course-creator` frontend from `app` with
`AGENT_SERVER_URL` set to the orchestrator URL.

Readiness per service = Cloud Run Ready condition **plus** a poll of
the route the app really serves: the A2A agent-card path for the
four agents, `GET /` for the frontend (the lab opens the frontend
URL in a browser). Classification: HTTP 200 passes; an app-generated
404 with the service Ready passes (request reached the app); 401/403
fails (IAM still blocks). Polls are bounded (600s per deploy, 120s
on resume). On timeout the script prints diagnostics automatically:
service conditions, IAM policy, last HTTP status and body snippet,
and the last 20 log lines.

Final manual verification: open the printed `course-creator` URL,
enter a topic (e.g. "The history of cloud computing"), click
**Start Building**, and confirm a course module is generated.
Orchestrator logs:
`gcloud logging read "resource.type=cloud_run_revision AND resource.labels.service_name=orchestrator" --project=<PROJECT_ID> --limit 100 --order=asc --format="value(textPayload)"`.

## Known variants

- Single known variant (manual 2026-12-08). No randomised task
  variants are documented; only `REGION` and `MODEL` vary per
  instance. If a future instance shows different TODO text, service
  names, or ports, add support alongside this variant — do not
  replace it.

## Unverified (only the lab session can confirm)

- Exact starter file contents: the patcher targets the TODO
  patterns the lab text describes (`tools=[None]`,
  `output_schema=None`, `actions=None`, `[None]` sub-agent lists,
  `YOUR_*` placeholders in `run_local.sh`). If a pattern is absent
  the script stops and prints the file's first 40 lines instead of
  guessing.
- The two required headings for `check_format`: detected at run
  time from starter literals, with an H1+H2 fallback. Confirm the
  printed detection matches the starter SKILL.md on first run.
- Whether Task 5's checkpoint also requires evidence the local run
  happened, beyond the uploaded `run_local.sh`; the script runs the
  simulation and waits for your manual test either way.
- The Researcher agent-card route on local port 8001 (the lab pins
  only the 8002/8003 card URLs); treated as advisory.
- Lab credit cost: not shown in the fetched focuses page text.
- The `app` frontend's exact routes beyond `GET /` (the lab's own
  test step opens the service URL in a browser).

---

## fix update 2026-12-15 (audit notes)

# GSP541 Guide Notes (for the lab guide, fix2-2026-12-15)

Repo path for push: `Use Agent Skills with Multi-Agent Systems Challenge Lab/gsp541.sh`
(fetch by commit-pinned URL after push; grep `fix2-2026-12-15` before running —
the banner's first line prints `GSP541 fix2-2026-12-15`).

## Prompts (copy from the lab panel/task text)

- `REGION` — `project_0.default_region` value, e.g. `us-central1`
  (validated against a region pattern). Export `REGION=…` beforehand to skip.
- `MODEL` — `project_0.startup_script.gemini_flash_model_id` value
  (no spaces). Export `MODEL=…` beforehand to skip.
- `Project ID` — only prompted if `gcloud config get-value project` fails.
- All prompts die cleanly on stdin EOF; run in an interactive Cloud Shell.

## Pause points

- Exactly **one** pause, in Task 5: after the local agents and frontend
  answer, do Web Preview → port 8080, submit a topic, watch a course module
  generate, then press Enter. The script then stops the local simulation.
- On a rerun where `course-creator` is already deployed and Ready, the
  local retest and pause are skipped automatically.
- Final manual step (not a pause): open the printed course-creator URL,
  run a topic end-to-end, then click all six "Check my progress" buttons.

## Expected duration

- Tasks 1–4: a few minutes (starter download + `uv sync` dominate the first
  run; patches/uploads are seconds).
- Task 5: local startup typically 1–4 minutes (polls cap at 240/120/180s and
  print progress every 5s), plus your manual test time.
- Task 6: five source deploys; each includes a Cloud Build — budget roughly
  3–6 minutes per service on a cold run (15–30 minutes total), much less on
  a resume where healthy services are skipped. Polls print every 10s;
  terminal failures and dead describes now stop early with diagnostics
  instead of waiting out the 600s cap.

## What to watch on the first live run (fix2)

- Task 4 "Orchestrator wiring read-back": any `WARNING: …_AGENT_CARD_URL is
  not referenced` means the starter builds remote URLs differently — stop
  and inspect before Task 6.
- Task 6 polls print `card=ok` for each agent; `card=localhost` /
  `missing-fields` stops the script with the card detail — the deployed
  card endpoint must be the service's own `https://…run.app` URL.
- Each upload prints `Read-back OK: gs://… (N bytes)`; each deploy prints
  `IAM read-back OK: … allows allUsers run.invoker`.
- Reruns are safe: healthy services are skipped ("Resume: … skipping
  deploy"), env drift redeploys only that service.

## Checkpoint map (script prints these at the end)

1. Define a tool-using agent using ADK — researcher SKILL.md + agent.py
2. Implement structured output validation — judge agent.py
3. Define the Content Builder agent — check_format.py + SKILL.md + agent.py
4. Configure remote connections and workflow — orchestrator agent.py
5. Test the system locally — run_local.sh (+ your manual Web Preview test)
6. Deploy the microservices to Cloud Run — researcher, judge,
   content-builder, orchestrator, course-creator

## Run commands (pin after push)

Fetch by exact commit and grep the marker before running. `9d53d7537ddf1408366932d793f88164e5a6764c`
is replaced with the script commit SHA at push time (script commit first, then
this guide is pinned and pushed):

```bash
curl -sL "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/9d53d7537ddf1408366932d793f88164e5a6764c/Use%20Agent%20Skills%20with%20Multi-Agent%20Systems%20Challenge%20Lab/gsp541.sh" -o "gsp541.sh"
grep -n "fix2-2026-12-15" "gsp541.sh"
bash "gsp541.sh"
```

If the startup banner does not show `fix2-2026-12-15`, you fetched a stale copy — stop and re-fetch.
