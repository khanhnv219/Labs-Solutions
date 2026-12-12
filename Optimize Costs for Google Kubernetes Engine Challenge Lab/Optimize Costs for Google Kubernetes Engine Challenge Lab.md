# Optimize Costs for Google Kubernetes Engine: Challenge Lab || [GSP343](https://www.skills.google/course_templates/655/labs/598645) ||

Created 2026-12-12 (`fix1-2026-12-12`) against the current lab guide
(manual last updated / lab last tested October 26, 2026). No previous
solution for GSP343 existed in this repo.

Tasks: (1) create zonal cluster + deploy OnlineBoutique to `dev`,
(2) migrate to an optimized node pool, (3) frontend PDB + image update,
(4) HPA + cluster autoscaler + `recommendationservice` HPA,
(5) optional only — not scripted.

**Per-instance values (unverified placeholders):** the public guide
blanks out the zone, cluster name, optimized pool name, and frontend
HPA max replicas — these are generated per lab instance and shown on
your lab page after **Start Lab** (naming scheme
`team-resource-number`, e.g. `onlineboutique-cluster-123`,
`optimized-pool-123`). The script asks for Project ID, zone, cluster
name, pool name, and frontend max replicas with `read -p` at runtime —
copy them exactly from the lab page; nothing to edit before running.
Fixed lab values: initial machine `e2-standard-2`, 2 nodes, `rapid`
release channel, namespaces `dev` + `prod`, optimized machine
`e2-custom-2-3584`, 2 nodes, PDB `onlineboutique-frontend-pdb`
min-availability 1, image
`gcr.io/qwiklabs-resources/onlineboutique-frontend:v2.1` with
ImagePullPolicy `Always`, HPA CPU 50%, cluster autoscaler 1–6 nodes,
`recommendationservice` HPA 1–5.

### Run in Cloud Shell

```bash
curl -fsSL -o gsp343.sh "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Optimize%20Costs%20for%20Google%20Kubernetes%20Engine%20Challenge%20Lab/gsp343.sh?v=$(date +%s)"
grep -n "fix1-2026" gsp343.sh
chmod +x gsp343.sh
./gsp343.sh
```

> GitHub raw can serve a cached copy for a few minutes after a push.
> If `grep` does not show `fix1-2026-12-12`, wait or download from the
> commit-specific URL given when this solution was reported.

### Flow (script pauses at each check marker)

- **APIs first:** checks `container` + `compute` via
  `gcloud services list --enabled`; enabling is warn-and-continue
  because Qwiklabs student accounts usually lack
  `serviceusage.services.enable` and the APIs are pre-enabled.
- **Task 1:** creates the cluster only if the exact name+zone is absent
  from `gcloud container clusters list` (`e2-standard-2`, 2 nodes,
  `--release-channel=rapid`), gets credentials, ensures namespaces
  `dev`/`prod`, clones `GoogleCloudPlatform/microservices-demo` (reused
  if present), applies `release/kubernetes-manifests.yaml` to `dev`,
  waits for deployments and prints the `frontend-external` IP.
  `>>> Check my progress: Task 1 <<<`
- **Task 2:** creates the optimized pool (`e2-custom-2-3584`, 2 nodes)
  if absent from the node-pool list, waits for its nodes Ready, then
  cordons + drains `default-pool` (`--ignore-daemonsets
  --delete-emptydir-data --force`), waits for deployments, deletes
  `default-pool`. Skipped cleanly if already migrated.
  `>>> Check my progress: Task 2 <<<`
- **Task 3:** validates `deployment/frontend` exists in `dev` (lists
  real deployments and stops if not), applies PDB
  `onlineboutique-frontend-pdb` (`policy/v1`, `minAvailable: 1`,
  selector `app: frontend`), patches the frontend container image to
  `gcr.io/qwiklabs-resources/onlineboutique-frontend:v2.1` and
  `imagePullPolicy: Always`, waits for rollout.
  `>>> Check my progress: Task 3 <<<`
- **Task 4:** applies HPA `frontend` (`autoscaling/v2`, CPU 50%,
  min 1, max = value from your lab page), enables cluster autoscaler
  on the optimized pool (min 1, max 6 nodes).
  `>>> Check my progress: Task 4 <<<`
  Then asks whether to run the guide's 8000-user load test from the
  `loadgenerator` pod — **optional/observational, default No**; the
  guide command runs locust headless with no time limit, so if you run
  it, stop with Ctrl+C and re-run the script to finish. Finally applies
  HPA `recommendationservice` (CPU 50%, 1–5).
  `>>> Check my progress: Task 4 (final) <<<`
- **Task 5 (optional):** optimize other services / Node Auto
  Provisioning — not scripted, no check required for 100%.

### Notes

- Script is idempotent/re-runnable: existing cluster, pool, namespaces,
  PDB, and HPAs are detected/applied in place; `default-pool` deletion
  is skipped once gone.
- Long waits are normal: cluster creation, pool creation, drain,
  rollout, load-balancer IP. The script polls/waits with progress
  echoes and timeouts instead of failing early — if a check is not
  green immediately, wait a couple of minutes, re-check, re-run.
- If the frontend max replicas or any name was typed wrong, re-run the
  script with the correct lab-page values; HPA/cluster steps repair in
  place (a wrong cluster/pool name creates a second resource — delete
  the wrong one in Console if that happens).
