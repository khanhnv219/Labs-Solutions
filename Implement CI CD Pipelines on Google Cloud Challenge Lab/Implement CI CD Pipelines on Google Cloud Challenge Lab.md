# Implement CI/CD Pipelines on Google Cloud: Challenge Lab || [GSP393](https://www.skills.google/focuses/52826?parent=catalog) ||

Version: `fix4-2026-12-17` — aligned with the current lab text (Cloud Build builds `leeroy-web`/`leeroy-app`, no local `skaffold` binary; releases use `--source web/ --images`; Task 6 tags `leeroy-app:v2`). fix3 adds enforced read-backs (pipeline stages, target cluster/approval, deployment availability + exact image tags), a release render gate, hash-keyed image resume, and rollback-already-done resume.

## Panel values (no manual exports needed)

The script auto-detects and prints these; it only prompts if detection fails (EOF at a prompt stops the script instead of guessing).

| Value | Source |
|---|---|
| Project ID / Project Number | `gcloud config` / project describe (printed; missing project number is fatal) |
| Region / Zone | `gcloud config` or project default-region/zone metadata (printed) |
| Artifact Registry repo | `cicd-challenge` → `$REGION-docker.pkg.dev/$PROJECT_ID/cicd-challenge` (format + location read back and enforced) |
| Clusters | `cd-staging`, `cd-production` (single zone, 1 node; runtime location decides `--zone` vs `--region`) |
| Images | `leeroy-web:v1`, `leeroy-app:v1`, then `leeroy-app:v2` (exact-tag registry checks; rebuilds when the source hash changed) |
| Pipeline / releases | `web-app` / `web-app-001`, `web-app-002` (renderState gated; FAILED render deletes + recreates once) |

## Run in Cloud Shell

```bash
curl -fsSL "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Implement%20CI%20CD%20Pipelines%20on%20Google%20Cloud%20Challenge%20Lab/gsp393.sh?v=fix4-2026-12-17" -o gsp393.sh
grep -q "fix4-2026-12-17" gsp393.sh && echo "marker OK" || { echo "stale copy - re-download"; }
chmod +x gsp393.sh
./gsp393.sh
```

## Task mapping

| Lab task | Script behaviour |
|---|---|
| 1. Prework | Check-first API enable with read-back (warn-continue), Cloud Deploy service identity (beta/alpha/GA), IAM `clouddeploy.jobRunner` + `container.developer` on the compute SA with propagation read-back (fatal if unfixable), `artifactregistry.writer` for compute/Cloud Build SAs, bucket `gs://$PROJECT_ID_cloudbuild` with location read-back, repo `cicd-challenge` (DOCKER + region enforced), clusters `cd-staging`/`cd-production` (list-first, ALREADY_EXISTS-safe) |
| 2. Build images | Sparse clone `cloud-deploy-tutorials` @ `c3cae80` (full-clone fallback), `envsubst` with leftover/empty-substitution gates → `web/skaffold.yaml` (YAML parse test, artifact keys `leeroy-web`/`leeroy-app` enforced), Cloud Build `leeroy-web:v1` + `leeroy-app:v1` (async submit with stderr capture, bounded status poll, post-build registry gate, source-hash resume) |
| 3. Pipeline + targets | Canonical YAML edits (stage-block removal of `test`, wholesale targetId renames; parse-tested), `gcloud deploy apply --region` (beta fallback printed), pipeline stages read back as exactly `cd-staging,cd-production`, cluster RUNNING poll with elapsed prints, per-cluster contexts from runtime location, `web-app` namespace Active enforced, targets pinned to runtime cluster paths with prod `requireApproval: true` read back |
| 4. Release 001 | `releases create web-app-001 --source web/ --images leeroy-web=...:v1,leeroy-app=...:v1`, renderState gate, rollout driven to SUCCEEDED (FAILED rollouts re-created, approval handled), staging deployments verified available with exact `:v1` images |
| 5. Promote | Fresh rollout to `cd-production` (promote / rollouts create), `PENDING_APPROVAL` approved, SUCCEEDED polled, production deployments verified |
| 6. v2 redeploy | `web/leeroy-app/app.go` canonicalised to `leeroooooy app v2!!` on every path (gofmt parse when available), rebuild `leeroy-app:v2` (hash-keyed), create `web-app-002` with `leeroy-web:v1` + `leeroy-app:v2`, staging verified on `:v2` |
| 7. Rollback | Detects an already-completed rollback and skips; otherwise **pauses first** (EOF aborts safely) so you can click *Check my progress* for Task 6, then `targets rollback cd-staging --release=web-app-001` (flag runtime-detected; rollback creates a new rollout of the previous release, no rebuild), polls the new rollout, verifies staging back on `:v1` |

## Pause / manual steps

- One pause only: before the Task 7 rollback. Click *Check my progress* for Tasks 1–6, then press Enter. Closing stdin (EOF) aborts before rollback rather than falling through.
- No other manual steps. Rerunning the script is resume-safe: existing repo/clusters/images/releases/rollouts are detected; FAILED rollouts are re-created; an already-rolled-back staging is recognised by rollout timestamps.

## Live watch items (printed at script start)

- Images go to Artifact Registry, not gcr.io — if your lab text names gcr.io, stop and report.
- Cloud Build bucket location is read back and printed; a checker expecting a different location will be visible there.
- Task 7 rollback targets `cd-staging` only, per lab text (QA bug was in the staging release).
- `gcloud deploy` vs `gcloud beta deploy` track and flag routes (`--region`, `--release`, `--to-target`, `rollouts create`) are detected from runtime help and printed.
- Rollout/release field shapes (`name,targetId,state,createTime`, `renderState`) are parsed defensively with raw-output diagnostics on mismatch; first live run is the real test.
- Cluster machine type uses the gcloud default; the checker is assumed to inspect deployments/rollouts, not node shape.

## fix4-2026-12-17 (batch push 2026-12-18)

Pushed in the single 2026-12-18 batch commit; guide URL tracks `main`, the run command's marker grep (`fix4-2026-12-17`) is the version guard.
