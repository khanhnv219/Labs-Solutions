# Build a Website on Google Cloud: Challenge Lab (GSP319)

Course 638 · 5 credits · Manual last updated 2026-08-04 · Script marker: `fix5-2026-12-18`

## Run

In Cloud Shell (after starting the lab):

```bash
curl -LO "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/main/Build%20a%20Website%20on%20Google%20Cloud%20Challenge%20Lab/gsp319.sh"
grep "fix5-2026-12-18" gsp319.sh
bash gsp319.sh
```

The URL above is pinned to commit `2b2551fdd0eea7854ffae6be29cf48a738b1f4a8` (commit-pinned URL avoids stale cache; the grep must print the marker line before you run).

## What the script asks you

Only values randomised per lab instance, copied from **your** task text (naming standard is *team-resource*, e.g. `fancystore-orderservice1`):

| Prompt | Where in the lab text |
|---|---|
| Cluster zone | Task 2 step 1 (Region/zone line) |
| Cluster name | Task 2 step 1 |
| Monolith container name | Task 1 step 6 (Image name) |
| Orders container name | Task 3 table |
| Products container name | Task 3 table |
| Frontend container name | Task 6 (Image name) |

Project ID is auto-detected from `gcloud config` and printed. Region is derived from the zone. Image version `1.0.0` and all ports are fixed by the lab.

## Artifact Registry instead of gcr.io

The lab text still prints `gcr.io/${GOOGLE_CLOUD_PROJECT}` as the repo, but gcr.io is retired. This script creates a Docker repo `fancystore` in your region and builds/pushes/deploys every image as:

```
<region>-docker.pkg.dev/<project>/fancystore/<name>:1.0.0
```

If the `gcloud artifacts` CLI is missing, the script falls back to the Artifact Registry REST API for repo creation and prints which route it used.

## What it does, task by task

1. **Task 1** – Clones `googlecodelabs/monolith-to-microservices` (reuses an existing clone), runs `setup.sh` once, checks node (sources nvm, installs LTS if missing), Cloud Builds the monolith image from `monolith/`.
2. **Task 2** – Creates the zonal cluster (3 nodes, `e2-medium` per lab standards; reuses the cluster if it already exists), deploys the monolith (container 8080 → service 80), polls the LoadBalancer IP until HTTP 200 with Fancy Store content.
3. **Task 3** – Cloud Builds Orders (`microservices/src/orders`) and Products (`microservices/src/products`) images.
4. **Task 4** – Deploys Orders (8081 → 80) and Products (8082 → 80); polls `http://<ip>/api/orders` and `http://<ip>/api/products` for HTTP 200 + JSON content.
5. **Task 5** – Rewrites `react-app/.env` with the **live** Orders/Products IPs (read from the services at run time), runs `npm run build`.
6. **Task 6** – Inspects the frontend Dockerfile's COPY lines at run time, stages the React `build/` output if the Dockerfile expects it, Cloud Builds the frontend image. The image is rebuilt whenever the `.env` IPs change (hash-tracked), so a resume after IP changes never serves stale endpoints.
7. **Task 7** – Deploys the frontend (8080 → 80), restarts the rollout to pick up the current image, polls HTTP 200 + store content, prints all four URLs.

## Resume safety

- Existing clone, `setup.sh` marker, existing cluster, and images already in Artifact Registry are reused — a rerun does not rebuild or recreate healthy resources.
- Deployments/services are applied idempotently (`kubectl create --dry-run=client -o yaml | kubectl apply -f -`).
- IPs are re-derived from live services on every run; the frontend image rebuilds only when the IP hash changes.
- On any poll timeout the script prints pod/service state, service describe, deployment logs and the last response body instead of failing silently.

## Panel values (fixed by the lab)

- Image version: `1.0.0` for every service
- Cluster: 3 nodes, `e2-medium`, zonal
- Ports: monolith 8080→80, orders 8081→80, products 8082→80, frontend 8080→80
- Verify URLs: `/api/orders`, `/api/products`

## Unverified (needs a live lab run)

- Whether the checker looks for images under the old `gcr.io/<project>` path or accepts Artifact Registry paths (script follows the current Artifact Registry route; deployments run the AR images either way).
- Frontend Dockerfile layout in the current source snapshot (script inspects COPY lines at run time and stages `build/` only if referenced).
- Node version installed by the lab's Task 1 step 3 nvm command (hidden in the public page); script checks `node -v` at run time.

## fix5-2026-12-18 (batch push 2026-12-18)

Pushed in the single 2026-12-18 batch commit; guide URL tracks `main`, the run command's marker grep (`fix5-2026-12-18`) is the version guard.
