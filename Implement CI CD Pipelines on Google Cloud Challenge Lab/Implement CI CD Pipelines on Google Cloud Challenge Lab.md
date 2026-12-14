# Implement CI/CD Pipelines on Google Cloud: Challenge Lab || [GSP393](https://www.skills.google/focuses/52826?parent=catalog) ||

Version: `fix2-2026-12-14` — aligned with the current lab text (Cloud Build builds `leeroy-web`/`leeroy-app`, no local `skaffold` binary; releases use `--source web/ --images`; Task 6 tags `leeroy-app:v2`).

## Panel values (no manual exports needed)

The script auto-detects and prints these; it only prompts if detection fails.

| Value | Source |
|---|---|
| Project ID / Project Number | `gcloud config` / project describe (printed) |
| Region / Zone | `gcloud config` or project default-region/zone metadata (printed) |
| Artifact Registry repo | `cicd-challenge` → `$REGION-docker.pkg.dev/$PROJECT_ID/cicd-challenge` |
| Clusters | `cd-staging`, `cd-production` (single zone, 1 node) |
| Images | `leeroy-web:v1`, `leeroy-app:v1`, then `leeroy-app:v2` |
| Pipeline / releases | `web-app` / `web-app-001`, `web-app-002` |

## Run in Cloud Shell

```bash
curl -fsSL "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/016ac11f36a3e3e754c47aba9ebd1bc8eb148123/Implement%20CI%20CD%20Pipelines%20on%20Google%20Cloud%20Challenge%20Lab/gsp393.sh?v=fix2-2026-12-14" -o gsp393.sh
grep -q "fix2-2026-12-14" gsp393.sh && echo "marker OK" || { echo "stale copy - re-download"; }
chmod +x gsp393.sh
./gsp393.sh
```

## Task mapping

| Lab task | Script behaviour |
|---|---|
| 1. Prework | Check-first API enable (warn-continue), verify `clouddeploy.jobRunner` + `container.developer` on the compute SA, create `gs://$PROJECT_ID_cloudbuild`, repo `cicd-challenge`, clusters `cd-staging`/`cd-production` (list-first, resume-safe) |
| 2. Build images | Clone `cloud-deploy-tutorials` @ `c3cae80`, `envsubst` → `web/skaffold.yaml`, Cloud Build `leeroy-web:v1` + `leeroy-app:v1` (async submit + bounded status poll; skips tags already in the registry) |
| 3. Pipeline + targets | Lab `sed` edits on `delivery-pipeline.yaml` (format preserved, targetIds verified), `gcloud deploy apply` (beta fallback printed), cluster RUNNING poll, per-cluster contexts from runtime location, `web-app` namespace, target applies + describe verify |
| 4. Release 001 | `releases create web-app-001 --source web/ --images leeroy-web=...:v1,leeroy-app=...:v1`, bounded rollout poll for `cd-staging` with diagnostics on timeout |
| 5. Promote | Promote to `cd-production`, poll `PENDING_APPROVAL`, approve the discovered rollout, poll `SUCCEEDED` |
| 6. v2 redeploy | Edit `web/leeroy-app/app.go` to `leeroooooy app v2!!`, rebuild `leeroy-app:v2`, create `web-app-002` with `leeroy-web:v1` + `leeroy-app:v2`, poll staging |
| 7. Rollback | **Pauses first** so you can click *Check my progress* for Task 6, then `targets rollback cd-staging`, polls for a new `web-app-001` staging rollout to succeed |

## Pause / manual steps

- One pause only: before the Task 7 rollback. Click *Check my progress* for Tasks 1–6, then press Enter.
- No other manual steps. Rerunning the script is resume-safe: existing repo/clusters/images/releases/rollouts are detected and skipped.

## Unverified (needs a live lab session)

- Exact `gcloud deploy` vs `gcloud beta deploy` availability in the lab CLI (script selects at runtime and prints the route).
- Rollout CSV field order for `rollouts list` in the lab CLI version (script parses `name,targetId,state` and prints diagnostics on mismatch).
- Whether the Task 7 checker expects the rollback on `cd-staging` only (lab text: QA bug was in the staging release; script rolls back `cd-staging` to `web-app-001`).
- Cluster location flag (`--zone` vs `--region`) — script reads the runtime cluster location and uses the matching flag.
