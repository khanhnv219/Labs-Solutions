# Implement CI/CD Pipelines on Google Cloud: Challenge Lab || [GSP393](https://www.skills.google/focuses/52826?parent=catalog) ||

Version: `fix11-2026-12-19` — aligned with the current lab text (Cloud Build builds `leeroy-web`/`leeroy-app`, no local `skaffold` binary; releases use `--source web/ --images`; Task 6 tags `leeroy-app:v2`). fix9 (live Task 3, 19/12/2026): clusters are REGIONAL with single-zone nodes (`--region` + `--node-locations`), matching the lab text create route — a zonal cluster makes the target path `locations/<zone>/clusters/...` and the Task 3 checker reports the target as not created (10/20) even though it exists. Reruns prefer the regional cluster when a same-name zonal cluster coexists, repoint the targets, force fresh rollouts after a repoint, and delete the leftover zonal clusters once the regional targets verify. fix11 (live evening 19/12/2026): the lab GA gcloud has no `rollouts create` subcommand, so fresh-rollout creation falls back to the Cloud Deploy REST API (proven live with rescue rollouts); approvals confirm `PENDING_APPROVAL` by fresh describe before approving (an early approve terminal-rejects the rollout); Task 3 convergence also polls the pipeline Targets linkage and prints when Task 3 is safe to check; leftover zonal clusters are polled until actually gone before the Task 7 pause. fix8's pipeline describe parser (wrapped `Delivery Pipeline` key) and fix7's explicit API enable are retained. fix4 hardens the deployment gate (full rollout completion + tag-or-digest image match + Ready-pod imageID proof, so a mid-rollout old pod can no longer false-pass and a digest-pinned render no longer false-fails), adds release image read-back, full-completion rerun short-circuit, ANSI-safe help detection, terminal `APPROVAL_REJECTED` handling, and mid-poll correctives/strikes. fix3's enforced read-backs, render gate, and hash-keyed resume are retained.

## Panel values (no manual exports needed)

The script auto-detects and prints these; it only prompts if detection fails (EOF at a prompt stops the script instead of guessing).

| Value | Source |
|---|---|
| Project ID / Project Number | `gcloud config` / project describe (printed; missing project number is fatal) |
| Region / Zone | `gcloud config` or project default-region/zone metadata (printed) |
| Artifact Registry repo | `cicd-challenge` → `$REGION-docker.pkg.dev/$PROJECT_ID/cicd-challenge` (format + location read back and enforced) |
| Clusters | `cd-staging`, `cd-production` (REGIONAL, nodes in the lab zone, 1 node; target paths `locations/$REGION/clusters/...` as the Task 3 checker expects) |
| Images | `leeroy-web:v1`, `leeroy-app:v1`, then `leeroy-app:v2` (exact-tag registry checks; rebuilds when the source hash changed) |
| Pipeline / releases | `web-app` / `web-app-001`, `web-app-002` (renderState gated; FAILED render deletes + recreates once) |

## Run in Cloud Shell

```bash
curl -fsSL "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Implement%20CI%20CD%20Pipelines%20on%20Google%20Cloud%20Challenge%20Lab/gsp393.sh?v=fix11-2026-12-19" -o gsp393.sh
grep -q "fix11-2026-12-19" gsp393.sh && echo "marker OK" || { echo "stale copy - re-download"; }
chmod +x gsp393.sh
./gsp393.sh
```

## Task mapping

| Lab task | Script behaviour |
|---|---|
| 1. Prework | Explicit API enable always issued even when listed enabled (GSP330 live lesson: checker does not credit lab-pre-enabled APIs), read-back warn-continue, Cloud Deploy service identity (beta/alpha/GA), IAM `clouddeploy.jobRunner` + `container.developer` on the compute SA with propagation read-back (fatal if unfixable), `artifactregistry.writer` for compute/Cloud Build SAs, bucket `gs://$PROJECT_ID_cloudbuild` with location read-back, repo `cicd-challenge` (DOCKER + region enforced), clusters `cd-staging`/`cd-production` created regional (`--region` + `--node-locations`, help-gated; list-first, regional preferred over a same-name zonal leftover, ALREADY_EXISTS-safe) |
| 2. Build images | Sparse clone `cloud-deploy-tutorials` @ `c3cae80` (full-clone fallback), `envsubst` with leftover/empty-substitution gates → `web/skaffold.yaml` (YAML parse test, artifact keys `leeroy-web`/`leeroy-app` enforced), Cloud Build `leeroy-web:v1` + `leeroy-app:v1` (async submit with stderr capture, bounded status poll, post-build registry gate, source-hash resume) |
| 3. Pipeline + targets | Canonical YAML edits (stage-block removal of `test`, wholesale targetId renames; parse-tested), `gcloud deploy apply --region` (beta fallback printed), pipeline stages read back as exactly `cd-staging,cd-production`, regional cluster RUNNING poll with elapsed prints (a zonal-only RUNNING never certifies), per-cluster contexts from the regional location, `web-app` namespace Active enforced, targets pinned to `locations/$REGION/clusters/...` paths with prod `requireApproval: true` read back; a target repointed from a zonal path forces fresh rollouts (old SUCCEEDED rollouts deployed to the old cluster), leftover zonal clusters are deleted async once the regional targets verify, the pipeline Targets linkage is polled until both targets show (bounded, non-fatal) and the run prints `Task 3 converged` when the state is safe to check, and zonal leftovers are confirmed gone before the Task 7 pause |
| 4. Release 001 | `releases create web-app-001 --source web/ --images leeroy-web=...:v1,leeroy-app=...:v1`, renderState gate (artifact fallback if the field is absent), release image read-back (wrong-image releases deleted + recreated once), rollout driven to SUCCEEDED (FAILED/`APPROVAL_REJECTED` rollouts re-created, approval handled, no-match rollout recreated once mid-poll), staging verified fully rolled out (`updated==available==replicas`) with tag-or-digest `:v1` images and Ready pods serving them |
| 5. Promote | Fresh rollout to `cd-production` (promote lab route first; CLI `rollouts create` only when the installed gcloud supports it; otherwise Cloud Deploy REST create, proven live), approval confirms `PENDING_APPROVAL` by fresh describe before approving (early approve terminal-rejects), SUCCEEDED polled, production deployments verified |
| 6. v2 redeploy | `web/leeroy-app/app.go` canonicalised to `leeroooooy app v2!!` on every path (gofmt parse when available), rebuild `leeroy-app:v2` (hash-keyed), create `web-app-002` with `leeroy-web:v1` + `leeroy-app:v2`, staging verified on `:v2` |
| 7. Rollback | Detects an already-completed rollback and skips (a full rerun after Task 7 verifies the final state and exits instead of re-checking staging on `:v2`); otherwise **pauses first** (EOF aborts safely) so you can click *Check my progress* for Task 6, then `targets rollback cd-staging --release=web-app-001` (flag runtime-detected; rollback creates a new rollout of the previous release, no rebuild), polls the new rollout, verifies staging back on `:v1` |

## Pause / manual steps

- One pause only: before the Task 7 rollback. Click *Check my progress* for Tasks 1–6, then press Enter. Closing stdin (EOF) aborts before rollback rather than falling through.
- No other manual steps. Rerunning the script is resume-safe: existing repo/clusters/images/releases/rollouts are detected; FAILED rollouts are re-created; an already-rolled-back staging is recognised by rollout timestamps, and a rerun after full completion verifies the final state and exits.

## Live watch items (printed at script start)

- Images go to Artifact Registry, not gcr.io — if your lab text names gcr.io, stop and report.
- Cloud Build bucket location is read back and printed; a checker expecting a different location will be visible there.
- Task 7 rollback targets `cd-staging` only, per lab text (QA bug was in the staging release).
- `gcloud deploy` vs `gcloud beta deploy` track and flag routes (`--region`, `--release`, `--to-target`, `rollouts create`) are detected from runtime help and printed.
- Rollout/release field shapes (`name,targetId,state,createTime`, `renderState`, `buildArtifacts`) are parsed defensively with raw-output diagnostics on mismatch; first live run is the real test.
- Deployment gates print resolved image digests (`leeroy-web:v1=sha256:...`). If a digest prints `unresolved`, the tag gate still applies — report the line so the digest field shape can be pinned.
- Cluster machine type uses the gcloud default; the checker is assumed to inspect deployments/rollouts, not node shape.

## Live rescue note (19/12/2026, Task 3 at 10/20)

If an earlier run created zonal clusters and Task 3 says "Please create the 'cd-staging' target" while the target read-back is clean: create the regional clusters (`gcloud container clusters create cd-staging --region=$REGION --node-locations=$ZONE --num-nodes=1 --async`, same for `cd-production`), stop any paused older script with Ctrl+C (the rollback has not run yet, so this is safe), then rerun fix11 — it repoints both targets to the regional paths, creates fresh rollouts of the existing releases (REST fallback included), deletes the zonal clusters and confirms they are gone before the pause. Check Tasks 1-6 at the rollback pause as usual.
