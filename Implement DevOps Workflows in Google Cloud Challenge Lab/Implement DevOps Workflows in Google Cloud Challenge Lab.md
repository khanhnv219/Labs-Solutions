# Implement DevOps Workflows in Google Cloud: Challenge Lab || [GSP330](https://www.skills.google/focuses/13287?parent=catalog) ||

Version: `fix6-2026-12-19` (gsp330-1.sh) + `fix6-2026-12-19` (gsp330-2.sh) — aligned with the current lab text (Manual Last Updated November 20, 2026): dedicated Gitea git-server VM (no GitHub account needed), Cloud Build triggers created via CLI.

## Panel values (auto-detected and printed)

| Value | Source |
|---|---|
| Project ID / Number | `gcloud config` (printed; prompt only if detection fails, EOF aborts; a prompted ID is written back with `gcloud config set project` and read back) |
| Region / Zone | `gcloud config` or project defaults (printed; full-path forms normalised) |
| Git server IP | Runtime JSON list lookup of the pre-provisioned `git-server` VM external IP (any NIC) |
| Artifact Registry repo | `my-repository` (verified at runtime; gcr.io config form kept + flagged if the repo is absent) |
| Cluster / namespaces | `hello-cluster` (location list-detected, zonal or regional) / `prod`, `dev` |
| Git repo | `giteaadmin/sample-app` on the git server, branches `master` + `dev` (`main` fallback) |
| Triggers | `sample-app-prod-deploy` (`cloudbuild.yaml`), `sample-app-dev-deploy` (`cloudbuild-dev.yaml`) |
| Images | derived at runtime from the build configs (`hello-cloudbuild`, `hello-cloudbuild-dev`), tags `v1.0` → `v2.0`; the original prod v1 reference + pod imageID are recorded for the rollback |

## Run in Cloud Shell — Part 1 (Tasks 1–3)

```bash
curl -fsSL "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Implement%20DevOps%20Workflows%20in%20Google%20Cloud%20Challenge%20Lab/gsp330-1.sh?v=fix6-2026-12-19" -o gsp330-1.sh
grep -q "fix6-2026-12-19" gsp330-1.sh && echo "marker OK" || { echo "stale copy - re-download"; }
chmod +x gsp330-1.sh
./gsp330-1.sh
```

Then click *Check my progress* for Tasks 1–2. Task 3's checker asks for the first development deployment, which only exists after Part 2 Task 4 builds it — if Task 3 scores 0 here, recheck it after Part 2. Task 1's API sub-check can also lag: live on 19/12/2026 `gcloud services list --enabled` showed `container.googleapis.com` and `cloudbuild.googleapis.com` enabled while the checker still asked to enable them (15/20); recheck Task 1 after Part 2 before changing anything.

## Run in Cloud Shell — Part 2 (Tasks 4–6)

```bash
curl -fsSL "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Implement%20DevOps%20Workflows%20in%20Google%20Cloud%20Challenge%20Lab/gsp330-2.sh?v=fix6-2026-12-19" -o gsp330-2.sh
grep -q "fix6-2026-12-19" gsp330-2.sh && echo "marker OK" || { echo "stale copy - re-download"; }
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
| 4. First versions | Per branch: canonical v1 source (no `/red` handler), image `v1.0` set in build config + `deployment.yaml` (runtime-derived names, placeholders canonicalised, formats preserved), commit/push, Cloud Build (in-flight builds reused, SUCCESS read back, artifact tag read back), deployment image enforced (apply / set-image correctives), lean rollout poll gated on `observedGeneration` + per-pod images + two consecutive HTTP rounds, LoadBalancer service shape enforced (type/port/targetPort/selector), **both** routes gated: `/blue` 200 and `/red` 404. **Pauses** for the Task 4 check before Task 5 replaces the v1.0 state (EOF aborts) |
| 5. Second versions | Canonical v2 source (exactly one `/red` registration + handler, imports fixed, gofmt-checked), images bumped to `v2.0`, dev + prod rebuilt, **both** routes gated: `/blue` 200 and `/red` 200 |
| 6. Rollback | **Pauses** for the Task 5 check (EOF aborts instead of rolling back blind), then rolls prod back to the **original v1 artifact**: `rollout undo --to-revision=N` to the v1 ReplicaSet revision, else `kubectl set image` to the recorded v1 reference (route printed). Real state is then verified — deployment image/tag, rollout readiness, all pods Running+Ready, live `/blue` 200 + `/red` 404, latest build status — and the script **exits successfully when that state is correct**, because the Task 6 checker is known to lag/flake. Only a wrong real state triggers one corrective v1.0 rebuild |

## Pause / manual steps

- Between parts: click *Check my progress* for Tasks 1–2 (Task 3 and Task 1's API sub-check may only pass on a recheck after Part 2 — see Part 1 notes).
- Inside Part 2: **two pauses**. First after Task 4 (Task 4 needs dev+prod on v1.0; Task 5 is about to redeploy both to v2.0 — check Task 4, then press Enter). Second before the Task 6 rollback (Task 5 needs prod on v2.0 — check Task 5, then press Enter). Closing stdin at either pause aborts safely; a rerun resumes without regressing prod.
- After Part 2: click *Check my progress* for Task 6 **once**, and recheck Tasks 1 and 3 if they were partial. If Task 6 still fails while the script's verification shows prod on v1.0 with `/blue` 200 and `/red` 404, wait a few minutes and click once more — do not rebuild or redeploy chasing the checker.
- Both scripts are resume-safe: existing repo/cluster/namespaces/triggers/images/deployments/services are detected, verified, and skipped or repaired. A rerun after Task 6 verifies the final state without regressing prod to v2.0; a rerun mid-lab rebuilds only when the source actually changed.

## Unverified (needs a live lab session)

- Whether `giteaadmin/sample-app` is pre-created on the git server (script creates it via the Gitea API if missing).
- Exact placeholder spellings in the sample build configs (script canonicalises `<your-region>`, `<your-zone>`, `<your-version>`, `<your-project*>` and bare `PROJECT_ID`, and prints any remaining `<...>` tokens).
- `triggers create manual --inline-config` semantics in the lab CLI version (checked at runtime; REST fallback included).
- Registry expectation of the checker: the script uses Artifact Registry `my-repository` when the repo verifies, keeps a gcr.io config form otherwise, and prints the form used at every `set_image` — if a checkpoint fails on image location, that printed ref is the evidence.
- Task 6 checker behaviour is reported flaky in lab reviews even for correct rollbacks (prod v1.0, `/blue` 200, `/red` 404, pods Running, build SUCCESS, yet 80/100). The script proves the real state and preserves the original v1 artifact; if the checker still refuses after a wait and a second click, the lab hint's manual rebuild from Build History is the remaining lever (run it by hand in the console, then check once more).

## fix6 re-audit (2026-12-19, Sunday batch + live List fix)

Part 1 (`fix6-2026-12-19`): prompted Project ID now written to `gcloud config`; empty/garbled verdicts no longer fall into the delete-and-recreate branch for a healthy Artifact Registry repo; trigger verdict separates read errors from wrong attributes so a rerun never deletes a healthy trigger; uppercase/`YOUR_*` placeholders canonicalised; version gate survives a Part 1 rerun after Part 2; sample-app resume carries a project/region guard; confirm-gone poll after AR delete; cluster attribute poll after repair; node Ready gate; every image ref printed with an ALIGN warning if a gcr.io ref remains. Part 2 (`fix6-2026-12-19`): Task 4 check pause added before Task 5 replaces the v1.0 state; serving verdicts gated on `observedGeneration`, per-pod images and two consecutive HTTP pair rounds (the stale/mixed-state false-CORRECT behind the "Task 6 checker flaky" reports); resume gates never regress prod or skip a pause on unreadable state; per-SA IAM verdict (legacy and compute SAs each must hold both roles) with one propagation resubmit; service selector repair; `--tag=`/`-t=`-safe token regex; tag-aware build reuse; checked JSON parsing (parse failure exits 3, never becomes a tag compare); deployment name read from the depfile; source-hash phase resume. Live fix merged in: `discover_deployment` no longer reads an empty kubectl `List` result as one unnamed deployment (fallback now requires `kind != "List"` and a `metadata.name`, with an empty-name guard) — the bug that killed Part 2 at Task 4 on 19/12/2026 after the dev build had already succeeded.

## fix4/fix3 re-audit (2026-12-17, for the 18-19/12 runs)

Re-swept both scripts against the error classes proven live on 16-17/12. Part 1 (`fix5-2026-12-18`): ANSI-stripped help matching, combined stdout+stderr existence checks, prompt normalisation with basename + retry validation for region/zone, git-server auto-start on TERMINATED, Gitea serial-console diagnostics at 90s, bare `PROJECT_ID` and stale-project-literal canonicalisation with a bare-token placeholder gate, Gitea password via askpass (never in argv/URL), trigger service-account grants (`container.developer` + `artifactregistry.writer`, warn-and-prove), REST trigger 409 treated as exists. Part 2 (`fix5-2026-12-19`): ANSI-stripped help matching, combined-stream classifiers, state-file project guard (including legacy state inferred from the recorded v1 ref), project-info JSON parsing (the old `value()` projection returns empty), in-flight build reuse keyed on unchanged source, sync-submit verification via the newest build, UNKNOWN-status strikes in the build poll, rollout read-failure strikes, one corrective resubmit when the artifact tag is genuinely missing, HTTP 200 gated on `image/png` content-type, Task 6 verification recomputing all gates after an in-flight build finishes, and Cloud Build grants covering the compute default SA the triggers actually run as.
