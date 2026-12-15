# Accelerate Development with Antigravity — Challenge Lab Guide

- Course 1984 "Develop and Validate Agents with Google Antigravity" (GEAR)
- Script marker: `fix2-2026-12-15` (banner first line must show this marker; if it shows `fix1-2026-12-14`, you have the old copy — re-fetch)
- Repo path (after parent pushes): `Accelerate Development with Antigravity Challenge Lab/Accelerate Development with Antigravity Challenge Lab.sh`
- Fetch by exact commit (parent fills `__COMMIT__` at push time), then grep the marker before running:
  `grep -m1 'Version marker' "Accelerate Development with Antigravity Challenge Lab.sh"`

## Before you run — report these from the lab page

The lab code and task text are not publicly confirmed. On lab open, report:

1. The **lab code** shown on the lab page.
2. Exact task values: **region**, **agent/project name**, **MCP server name**, MCP **transport** (stdio command or HTTP URL ending `/mcp`), **skill name**, and the **test query**.
3. Whether the lab pre-provisions a workspace/starter files (the script prints which workspace it detected — report that line).

## Run

```bash
bash "Accelerate Development with Antigravity Challenge Lab.sh"
```

Project ID is auto-detected from `gcloud config` (printed for verification against the panel; prompted only if auto-detect fails). Reruns are resume-safe: prompt answers are saved to `~/.antigravity-lab/.lab-script-state.env`, finished phases are skipped, and a healthy deployed engine is never redeployed.

## Prompts (copy exactly from the lab task text/panel)

| Prompt | What to enter |
|---|---|
| Region | e.g. `us-central1` |
| ADK agent / project name | kebab-case, e.g. `customer-support-agent` |
| MCP server name | exactly as named in the task text |
| Custom agent skill name | kebab-case |
| Test query | the query the task tells you to send the agent |
| MCP transport | `stdio` or `http` |
| MCP server launch command (stdio) | e.g. `uv run python mcp_server.py` |
| MCP server URL (http) | Streamable HTTP endpoint, ends with `/mcp` |

Every prompt dies cleanly on stdin EOF (no loop); set the variable in the environment instead if you run non-interactively.

## Mandatory IDE pause points (script cannot do these)

- **MANUAL-1..4** (after workspace files are written): open Antigravity IDE, sign in with the lab account, open the printed workspace folder, confirm the MCP server shows connected, the skill is listed, and `GEMINI.md` rules are active; run the task prompt(s) in the IDE agent panel and approve artifacts. Press Enter to continue.
- **MANUAL-5** (after the local run, before deployment): click **Check my progress** for the local-prototype / IDE task(s) while the local agent still exists — the next phase enhances the scaffold and removes local files. Press Enter to continue.

`SKIP_PAUSES=1` skips pauses (only if you have already done the manual steps).

## Expected duration

- Setup + workspace files + scaffold + local validation: ~5-10 minutes (plus your IDE time at MANUAL-1..4).
- Agent Runtime deploy: ~5-10 minutes; readiness poll checks every 15s for up to 600s and prints elapsed time.
- Total script time excluding IDE pauses: roughly 15-25 minutes.

## Finish

The script ends with the Agent Runtime ID and a Console Playground URL. Open the Playground, send the test query, confirm the MCP tool call and a grounded answer, then click **Check my progress** for every remaining task. If the script dies, rerun it — it resumes; report the last 20 lines and any "help-detected args" line if a CLI step fails.

## Run commands (pin after push)

Fetch by exact commit and grep the marker before running. `9d53d7537ddf1408366932d793f88164e5a6764c`
is replaced with the script commit SHA at push time (script commit first, then
this guide is pinned and pushed):

```bash
curl -sL "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/9d53d7537ddf1408366932d793f88164e5a6764c/Accelerate%20Development%20with%20Antigravity%20Challenge%20Lab/Accelerate%20Development%20with%20Antigravity%20Challenge%20Lab.sh" -o "Accelerate Development with Antigravity Challenge Lab.sh"
grep -n "fix2-2026-12-15" "Accelerate Development with Antigravity Challenge Lab.sh"
bash "Accelerate Development with Antigravity Challenge Lab.sh"
```

If the startup banner does not show `fix2-2026-12-15`, you fetched a stale copy — stop and re-fetch.
