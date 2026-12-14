# Implement DevOps Workflows in Google Cloud: Challenge Lab || [GSP330](https://www.skills.google/focuses/13287?parent=catalog) ||

Version: `fix2-2026-12-14` (gsp330-1.sh; gsp330-2.sh remains `fix1-2026-12-14`) — aligned with the current lab text (Manual Last Updated November 20, 2026): dedicated Gitea git-server VM (no GitHub account needed), Cloud Build triggers created via CLI.

## Panel values (auto-detected and printed)

| Value | Source |
|---|---|
| Project ID / Number | `gcloud config` (printed; prompt only if detection fails) |
| Region / Zone | `gcloud config` or project defaults (printed) |
| Git server IP | Runtime lookup of the pre-provisioned `git-server` VM external IP |
| Artifact Registry repo | `my-repository` |
| Cluster / namespaces | `hello-cluster` (Regular, autoscaling 2–6, 3 nodes) / `prod`, `dev` |
| Git repo | `giteaadmin/sample-app` on the git server, branches `master` + `dev` |
| Triggers | `sample-app-prod-deploy` (`cloudbuild.yaml`), `sample-app-dev-deploy` (`cloudbuild-dev.yaml`) |
| Images | derived at runtime from the build configs (`hello-cloudbuild`, `hello-cloudbuild-dev`), tags `v1.0` → `v2.0` |

## Run in Cloud Shell — Part 1 (Tasks 1–3)

```bash
curl -fsSL "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/7e43d006f802619da10f5be592d655fff6ecd2e3/Implement%20DevOps%20Workflows%20in%20Google%20Cloud%20Challenge%20Lab/gsp330-1.sh?v=fix2-2026-12-14" -o gsp330-1.sh
grep -q "fix2-2026-12-14" gsp330-1.sh && echo "marker OK" || { echo "stale copy - re-download"; }
chmod +x gsp330-1.sh
./gsp330-1.sh
```

Then click *Check my progress* for Tasks 1–3.

## Run in Cloud Shell — Part 2 (Tasks 4–6)

```bash
curl -fsSL "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/7e43d006f802619da10f5be592d655fff6ecd2e3/Implement%20DevOps%20Workflows%20in%20Google%20Cloud%20Challenge%20Lab/gsp330-2.sh?v=fix1-2026-12-14" -o gsp330-2.sh
grep -q "fix1-2026-12-14" gsp330-2.sh && echo "marker OK" || { echo "stale copy - re-download"; }
chmod +x gsp330-2.sh
./gsp330-2.sh
```

## Task mapping

| Lab task | Script behaviour |
|---|---|
| 1. Lab resources | Check-first APIs, Cloud Build SA `container.developer`, git identity `Student`, repo `my-repository`, `hello-cluster` per spec table (list-first), namespaces `prod`/`dev` |
| 2. Git server repo | Runtime-validates `git-server` VM + IP, copies `gs://spls/gsp330/sample-app`, replaces `<your-region>/<your-zone>/<your-version>` → `v1.0`, creates the Gitea repo via API if absent, pushes `master` + `dev` |
| 3. Triggers | `gcloud builds triggers create manual` for both triggers (CLI checked at runtime; REST fallback printed/attempted), list-verified |
| 4. First versions | Per branch: set image `v1.0` in build config + `deployment.yaml` (runtime-derived image names, formats preserved), commit/push, async build + bounded status poll, rollout status, LoadBalancer expose (target port from Dockerfile), `/blue` must return 200 |
| 5. Second versions | Adds `/red` handler to `main.go` (idempotent), bumps images to `v2.0`, rebuilds dev + prod, `/red` must return 200 |
| 6. Rollback | **Pauses** for the Task 5 check, then `rollout undo` to v1.0 **and** a v1.0 rebuild through Cloud Build (lab hint), verifying prod `/blue` 200 and `/red` 404 |

## Pause / manual steps

- Between parts: click *Check my progress* for Tasks 1–3.
- Inside Part 2: one pause before the Task 6 rollback (Task 5 needs prod on v2.0).
- Both scripts are resume-safe: existing repo/cluster/namespaces/triggers/images/deployments are detected and skipped.

## Unverified (needs a live lab session)

- Whether `giteaadmin/sample-app` is pre-created on the git server (script creates it via the Gitea API if missing).
- Exact placeholder spellings in the sample build configs (script handles `<your-region>`, `<your-zone>`, `<your-version>` and prints any remaining `<...>` tokens).
- `triggers create manual --inline-config` semantics in the lab CLI version (checked at runtime; REST fallback included).
- Task 6 checker behaviour is reported flaky in lab reviews even for correct rollbacks; the script satisfies both readings (rollout undo to v1.0 and a successful v1.0 Cloud Build), but a stuck checker may need a retry of *Check my progress*.
