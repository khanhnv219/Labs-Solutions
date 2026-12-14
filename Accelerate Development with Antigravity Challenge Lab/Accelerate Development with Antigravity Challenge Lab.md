# Accelerate Development with Antigravity: Challenge Lab — solution guide

- **Course:** 1984 "Develop and Validate Agents with Google Antigravity" (Gemini Enterprise Agent Ready / GEAR). The course has a single activity: this challenge lab.
- **Lab code (GSP):** not published in any public fetch as of 2026-12-14 (course page returned HTTP 403; Class Central and earner profiles do not list a GSP code). Confirm the code/credits/duration on your lab page before starting — see *Unverified* below.
- **Script version marker:** `fix1-2026-12-14`
- **Script commit:** `ad12d81c18acddf93251e3884118396a73c102d3`

This is the least scriptable lab in the GEAR set: Antigravity IDE interaction (sign-in, model choice, artifact approval) cannot be automated from a shell. The script therefore automates everything around the IDE — environment, workspace files, ADK scaffold, local validation, Agent Runtime deployment — and **pauses** at the exact points where you must act in the IDE. This guide splits the two clearly: **SCRIPTED** steps run by the script, **MANUAL** steps you do in the IDE/Console.

## What the lab asks (publicly confirmed)

From the skill-badge description and Class Central course summary:

1. Configure an AI agent development environment in Google Antigravity.
2. Integrate external APIs using a Model Context Protocol (MCP) server.
3. Author declarative agent skills and workspace rules.
4. Prototype with the Agents CLI (ADK agent scaffold).
5. Deploy the ADK agent to Google Cloud Agent Runtime and validate it.

## Panel values to copy before you run

Open the lab page and copy these exactly; the script prompts for them (no defaults) and validates the format:

| Value | Where | Script prompt |
|---|---|---|
| Project ID | Lab panel (script auto-detects from `gcloud config` and prints it — verify it matches the panel) | auto |
| Region | Lab panel / task text (usually `us-central1`) | `REGION` |
| Agent / project name | Task text (kebab-case) | `AGENT_NAME` |
| MCP server name | Task text | `MCP_NAME` |
| MCP transport + command or URL | Task text (`stdio` command, or Streamable HTTP URL ending `/mcp`) | `MCP_TRANSPORT`, `MCP_COMMAND` / `MCP_URL` |
| Skill name | Task text (kebab-case) | `SKILL_NAME` |
| Test query | Task text (the question the deployed agent must answer) | `TEST_QUERY` |
| Student username/password | Lab panel — **IDE sign-in only, never typed into the script** | manual |
| Assigned Gemini model | Task text / IDE picker | manual |

You can also preset any prompt via environment variables, e.g. `REGION=us-central1 AGENT_NAME=my-agent bash script.sh`.

## Run commands

Fetch the script at the exact commit (never a cached copy), verify the marker, then run it in Cloud Shell / the lab terminal:

```bash
curl -sL "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/ad12d81c18acddf93251e3884118396a73c102d3/Accelerate%20Development%20with%20Antigravity%20Challenge%20Lab/Accelerate%20Development%20with%20Antigravity%20Challenge%20Lab.sh" -o antigravity-lab.sh
grep -n "fix1-2026-12-14" antigravity-lab.sh   # must print the marker lines; if not, stop and re-fetch
bash antigravity-lab.sh --self-test            # mock readiness tests, no cloud needed
bash antigravity-lab.sh
```

Reruns are resume-safe: finished phases (workspace files, scaffold, healthy deployed engine) are detected and skipped, so after any stop just run `bash antigravity-lab.sh` again. Set `SKIP_PAUSES=1` only if you have already completed the manual IDE steps for this run.

## SCRIPTED steps (the script does these)

1. **Project + prompts.** Auto-detects Project ID from `gcloud config` (prints it), prompts only for the panel values above.
2. **APIs, check-first.** Lists enabled APIs (`aiplatform`, `run`, `cloudbuild`, `cloudtrace`, `artifactregistry`); enables only missing ones and treats a permission error as a warning and continues (student accounts often cannot enable APIs). Falls back to the Service Usage REST API if `gcloud services list` returns nothing, and prints which route it used.
3. **Toolchain checks.** Verifies `uv`, `agents-cli` (including `scaffold create/enhance`, `install`, `lint`, `run`, `deploy` via `--help`), and `agy`; installs what is missing.
4. **Workspace files** in `~/antigravity-lab` (or a runtime-detected lab starter folder):
   - `mcp_server.py` — FastMCP stdio server template (kept untouched if the lab provided one). Set `EXTERNAL_API_BASE_URL` if your task names a specific API.
   - `.agents/mcp_config.json` **and** `~/.gemini/config/mcp_config.json` — `{"mcpServers": {"<name>": {"command": ..., "args": [...]}}}` for stdio or `{"serverUrl": ...}` for HTTP. Merged, never clobbering other servers; JSON-validated.
   - `.agents/skills/<SKILL_NAME>/SKILL.md` — YAML frontmatter `name` + `description`, then procedure/validation sections. Frontmatter-validated.
   - `GEMINI.md` (always-on workspace rules) + `.agents/rules/agent-guardrails.md` (`trigger: always_on` frontmatter). Validated.
5. **ADK scaffold.** `agents-cli scaffold create <AGENT_NAME> --prototype --yes` (flag checked against installed CLI help first), then wires the MCP toolset into `app/agent.py` via `app/mcp_tools.py` (idempotent patch, scaffold structure preserved) and compiles the code.
6. **Local validation.** `agents-cli install`, `agents-cli lint`, `agents-cli run "<TEST_QUERY>"` — run **before** the destructive scaffold-enhance step, while the local agent still exists to be checked.
7. **Agent Runtime deploy.** `agents-cli scaffold enhance --deployment-target agent_runtime --yes` (skipped if already enhanced), `uv lock`, `agents-cli deploy --project <PROJECT> --region <REGION>`. Skipped entirely if `deployment_metadata.json` already points at a reachable engine.
8. **Readiness poll on the real route.** Polls `GET https://<REGION>-aiplatform.googleapis.com/v1/<reasoningEngine>` every 20s (max 30): HTTP 200 + `ACTIVE` passes; 401/403 fails as an IAM block with IAM diagnostics printed; an authenticated 404 is never treated as "service broken" when the platform reports the engine active. Timeout prints the last status, response body, and deploy log tail.
9. **Deployed validation.** `agents-cli run --url https://<REGION>-aiplatform.googleapis.com/v1/<RUNTIME_ID> --mode adk "<TEST_QUERY>"`, with a REST `:streamQuery` fallback. Prints the Console Playground URL.

## MANUAL steps (you do these; the script pauses for them)

- **MANUAL-1 — Antigravity sign-in.** Launch the Antigravity IDE (desktop app) or `agy` in the terminal if your task text says CLI. Sign in with the ephemeral student credentials from the lab panel. For Gemini Enterprise / Google Cloud accounts choose **Use Business Account** and select the lab project; otherwise use the Google Cloud project option and enter the lab Project ID.
- **MANUAL-2 — Model + workspace.** Select the Gemini model named in the task text. Open the workspace folder the script printed (`~/antigravity-lab` unless it detected a starter) and trust the folder when prompted.
- **MANUAL-3 — Verify MCP + skills + rules loaded.** Ask the agent *"What MCP servers do we have?"* and confirm your MCP server and its tools are listed; approve tool calls when asked. Run `/skills` (CLI) or check the skills panel (IDE) and confirm your skill is present. Ask the agent to summarize the workspace rules and confirm they match `GEMINI.md` / `.agents/rules/`. If a server/skill is missing, re-check the files the script wrote, then restart the IDE session so it re-reads `.agents/`.
- **MANUAL-4 — Run the task prompt(s).** Paste the exact prompt(s) from the task text into the Antigravity agent panel. Review the **Implementation Plan** artifact before approving, approve file/terminal actions the plan requires, and review the final **Walkthrough** artifact. If the task asks you to save or upload an artifact/summary (some GEAR labs use a grading bucket), do that now while the session is open.
- **MANUAL-5 — Checkpoint clicks.** When the script pauses after local validation, click **Check my progress** for the IDE/prototype task(s) in order. After deployment finishes, open the printed Console Playground link, send the test query, confirm the MCP tool call and a grounded answer, then click **Check my progress** for the remaining task(s). Click each checkpoint only after its evidence exists (files written, agent deployed, query answered) — checkers read live state.

## Task-to-evidence map (use if a checkpoint fails)

| Lab requirement | Evidence the checker most likely reads | Where the script puts it |
|---|---|---|
| MCP server configured | `mcp_config.json` entry + server reachable | `.agents/mcp_config.json`, `~/.gemini/config/mcp_config.json`, `mcp_server.py` |
| Declarative skill authored | `.agents/skills/<name>/SKILL.md` frontmatter + body | workspace `.agents/skills/` |
| Workspace rules authored | `GEMINI.md` / `.agents/rules/*.md` with `trigger:` | workspace root + `.agents/rules/` |
| ADK agent prototyped | scaffold project + local run | `<AGENT_NAME>/app/agent.py` |
| Agent deployed to Agent Runtime | `reasoningEngines` resource ACTIVE + answers queries | `deployment_metadata.json` (`remote_agent_runtime_id`) |

If a checkpoint fails, read the failing evidence first (IDE MCP panel, `deployment_metadata.json`, the script's poll diagnostics) before changing anything; change one thing, then re-check.

## Known variants

- **Predecessor lab:** this lab replaced "Streamline Application Development with Gemini CLI: Challenge Lab" (partner path note). Gemini CLI-era instructions (extensions, `GEMINI.md` context, Cloud Run deploy) do **not** apply; the current lab is Antigravity IDE + Agents CLI + Agent Runtime.
- **IDE vs CLI surface:** some GEAR labs run in the desktop Antigravity IDE, others in Cloud Shell with `agy`. The script supports both (installs `agy`, writes files both surfaces read); follow whichever surface your task text names.
- **MCP transport:** stdio (local server command) vs Streamable HTTP (`serverUrl`). The script prompts and writes the matching config shape; do not mix them.
- **Scaffold template drift:** `agents-cli` versions differ (`--prototype` vs `--agent adk_python`, `agent_runtime_app.py` vs `reasoning_engine_adapter.py`). The script checks `--help` at runtime and accepts either enhance output.

## Unverified (confirm on your live lab page)

- Lab GSP code, credit cost, and time limit — not in public fetches (course page HTTP 403 on 2026-12-14).
- Exact task count, checkpoint wording/order, and scenario names (agent name, MCP server/API, skill name, region, assigned model). The script prompts for these instead of guessing.
- Whether the checker inspects IDE artifacts/conversation or a grading-bucket upload, in addition to files + the deployed engine.
- A "Cymbal Pools finance / BigQuery invoice agent" scenario appears on earner profiles next to this badge, but it matches the separate *Govern Agent Access* lab (SPIFFE identity, least-privilege IAM) and is **not** baked into this script. If your task text does name BigQuery/invoice data, set `EXTERNAL_API_BASE_URL`/MCP command accordingly and grant the engine's service account BigQuery access when the deploy output names it.
- Everything in the script beyond `--self-test` (mock readiness classification: 200 pass, 404+ACTIVE reached-app pass, 403/401 IAM fail — all passing) is verified only at runtime in your lab session: CLI subcommands, API state, scaffold output, and engine state are all checked live by the script itself.
