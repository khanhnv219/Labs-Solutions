# Implement DevOps Workflows in Google Cloud: Challenge Lab || [GSP330](https://www.skills.google/focuses/13287?parent=catalog) ||

Version: `fix5-2026-12-18` (gsp330-1.sh) + `fix4-2026-12-18` (gsp330-2.sh) — aligned with the current lab text (Manual Last Updated November 20, 2026): dedicated Gitea git-server VM (no GitHub account needed), Cloud Build triggers created via CLI.

## Panel values (auto-detected and printed)

| Value | Source |
|---|---|
| Project ID / Number | `gcloud config` (printed; prompt only if detection fails, EOF aborts) |
| Region / Zone | `gcloud config` or project defaults (printed; full-path forms normalised) |
| Git server IP | Runtime JSON list lookup of the pre-provisioned `git-server` VM external IP (any NIC) |
| Artifact Registry repo | `my-repository` (verified at runtime; gcr.io config form kept + flagged if the repo is absent) |
| Cluster / namespaces | `hello-cluster` (location list-detected, zonal or regional) / `prod`, `dev` |
| Git repo | `giteaadmin/sample-app` on the git server, branches `master` + `dev` (`main` fallback) |
| Triggers | `sample-app-prod-deploy` (`cloudbuild.yaml`), `sample-app-dev-deploy` (`cloudbuild-dev.yaml`) |
| Images | derived at runtime from the build configs (`hello-cloudbuild`, `hello-cloudbuild-dev`), tags `v1.0` → `v2.0`; the original prod v1 reference + pod imageID are recorded for the rollback |

## Run in Cloud Shell — Part 1 (Tasks 1–3)

```bash
curl -fsSL "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/__SCRIPT_COMMIT__/Implement%20DevOps%20Workflows%20in%20Google%20Cloud%20Challenge%20Lab/gsp330-1.sh?v=fix5-2026-12-18" -o gsp330-1.sh
grep -q "fix5-2026-12-18" gsp330-1.sh && echo "marker OK" || { echo "stale copy - re-download"; }
chmod +x gsp330-1.sh
./gsp330-1.sh
```

Then click *Check my progress* for Tasks 1–3.

## Run in Cloud Shell — Part 2 (Tasks 4–6)

```bash
curl -fsSL "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/__SCRIPT_COMMIT__/Implement%20DevOps%20Workflows%20in%20Google%20Cloud%20Challenge%20Lab/gsp330-2.sh?v=fix4-2026-12-18" -o gsp330-2.sh
grep -q "fix4-2026-12-18" gsp330-2.sh && echo "marker OK" || { echo "stale copy - re-download"; }
chmod +x gsp330-2.sh
./gsp330-2.sh
```

The first output lines print the same marker plus ALIGN live-watch banners (registry form and Cloud Build regional/global mode are detected at runtime, never assumed).

## Task mapping

| Lab task | Script behaviour |
|---|---|
| 1. Lab resources | Check-first APIs, Cloud Build SA `container.developer`, git identity `Student`, repo `my-repository`, `hello-cluster` per spec table (list-first), namespaces `prod`/`dev` |
| 2. Git server repo | Runtime-validates `git-server` VM + IP, copies `gs://spls/gsp330/sample-app`, replaces `<your-region>/<your-zone>/<your-version>` → `v1.0`, creates the Gitea repo via API if absent, pushes `master` + `dev` |
| 3. Triggers | `gcloud builds triggers create manual` for both triggers (CLI checked at runtime; REST fallback printed/attempted), list-verified |
| 4. First versions | Per branch: canonical v1 source (no `/red` handler), image `v1.0` set in build config + `deployment.yaml` (runtime-derived names, placeholders canonicalised, formats preserved), commit/push, Cloud Build (in-flight builds reused, SUCCESS read back, artifact tag read back), deployment image enforced (apply / set-image correctives), lean rollout poll, LoadBalancer service shape enforced (type/port/targetPort/selector), **both** routes gated: `/blue` 200 and `/red` 404 |
| 5. Second versions | Canonical v2 source (exactly one `/red` registration + handler, imports fixed, gofmt-checked), images bumped to `v2.0`, dev + prod rebuilt, **both** routes gated: `/blue` 200 and `/red` 200 |
| 6. Rollback | **Pauses** for the Task 5 check (EOF aborts instead of rolling back blind), then rolls prod back to the **original v1 artifact**: `rollout undo --to-revision=N` to the v1 ReplicaSet revision, else `kubectl set image` to the recorded v1 reference (route printed). Real state is then verified — deployment image/tag, rollout readiness, all pods Running+Ready, live `/blue` 200 + `/red` 404, latest build status — and the script **exits successfully when that state is correct**, because the Task 6 checker is known to lag/flake. Only a wrong real state triggers one corrective v1.0 rebuild |

## Pause / manual steps

- Between parts: click *Check my progress* for Tasks 1–3.
- Inside Part 2: one pause before the Task 6 rollback (Task 5 needs prod on v2.0). Press Enter only after checking Task 5; closing stdin aborts safely.
- After Part 2: click *Check my progress* for Task 6 **once**. If it still fails while the script's verification shows prod on v1.0 with `/blue` 200 and `/red` 404, wait a few minutes and click once more — do not rebuild or redeploy chasing the checker.
- Both scripts are resume-safe: existing repo/cluster/namespaces/triggers/images/deployments/services are detected, verified, and skipped or repaired. A rerun after Task 6 verifies the final state without regressing prod to v2.0; a rerun mid-lab rebuilds only when the source actually changed.

## Unverified (needs a live lab session)

- Whether `giteaadmin/sample-app` is pre-created on the git server (script creates it via the Gitea API if missing).
- Exact placeholder spellings in the sample build configs (script canonicalises `<your-region>`, `<your-zone>`, `<your-version>`, `<your-project*>` and bare `PROJECT_ID`, and prints any remaining `<...>` tokens).
- `triggers create manual --inline-config` semantics in the lab CLI version (checked at runtime; REST fallback included).
- Registry expectation of the checker: the script uses Artifact Registry `my-repository` when the repo verifies, keeps a gcr.io config form otherwise, and prints the form used at every `set_image` — if a checkpoint fails on image location, that printed ref is the evidence.
- Task 6 checker behaviour is reported flaky in lab reviews even for correct rollbacks (prod v1.0, `/blue` 200, `/red` 404, pods Running, build SUCCESS, yet 80/100). The script proves the real state and preserves the original v1 artifact; if the checker still refuses after a wait and a second click, the lab hint's manual rebuild from Build History is the remaining lever (run it by hand in the console, then check once more).

## fix4/fix3 re-audit (2026-12-17, for the 18-19/12 runs)

Re-swept both scripts against the error classes proven live on 16-17/12. Part 1 (`fix5-2026-12-18`): ANSI-stripped help matching, combined stdout+stderr existence checks, prompt normalisation with basename + retry validation for region/zone, git-server auto-start on TERMINATED, Gitea serial-console diagnostics at 90s, bare `PROJECT_ID` and stale-project-literal canonicalisation with a bare-token placeholder gate, Gitea password via askpass (never in argv/URL), trigger service-account grants (`container.developer` + `artifactregistry.writer`, warn-and-prove), REST trigger 409 treated as exists. Part 2 (`fix4-2026-12-18`): ANSI-stripped help matching, combined-stream classifiers, state-file project guard (including legacy state inferred from the recorded v1 ref), project-info JSON parsing (the old `value()` projection returns empty), in-flight build reuse keyed on unchanged source, sync-submit verification via the newest build, UNKNOWN-status strikes in the build poll, rollout read-failure strikes, one corrective resubmit when the artifact tag is genuinely missing, HTTP 200 gated on `image/png` content-type, Task 6 verification recomputing all gates after an in-flight build finishes, and Cloud Build grants covering the compute default SA the triggers actually run as.
