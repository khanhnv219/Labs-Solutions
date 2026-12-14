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
curl -LO https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/45cc3e3511372f9e67db84bebf6e4c3c90abf24c/Use%20Agent%20Skills%20with%20Multi-Agent%20Systems%20Challenge%20Lab/gsp541.sh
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
