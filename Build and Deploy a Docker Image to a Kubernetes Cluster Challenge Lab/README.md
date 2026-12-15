# GSP304 — Build and Deploy a Docker Image to a Kubernetes Cluster: Challenge Lab

Cloud Architecture: Design, Implement, and Manage (course 640), lab 3 of 6. All 6 labs required at 100%.
Official page: https://www.skills.google/focuses/1738 (Manual Last Updated September 09, 2026; read 2026-12-14)

Marker: `fix2-2026-12-15` (audited 2026-12-15 against pushed fix1)

## Tasks (from the official lab page)

1. **Create a Kubernetes cluster** — `echo-cluster`, limited to two `e2-standard-2` instances, in the lab panel zone.
2. **Build a tagged Docker image** — sample app in `echo-web.tar.gz` in bucket `gs://[PROJECT_ID]`, tag `v1`, image name `echo-app`.
3. **Push the image to the Google Container Registry** — hostname `gcr.io`; app listens on TCP 8000. Check: "An application image with a v1 tag has been pushed to the gcr.io repository".
4. **Deploy the application to the Kubernetes cluster** — deployment `echo-web`; service must respond on port 80 (app on 8000). Two checks: deployment exists, and the service responds like the echo app.

Troubleshooting note on the official page: not receiving score for the last objectives usually means the cluster was created in a different zone than the lab expects. The script therefore prints its zone loudly and refuses to proceed past a same-named cluster in another zone.

## Run commands (fill in the commit SHA after push)

```bash
curl -fsSL "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/64e54a0ff42814dc0a12e15fa643f5a4510d5df4/Build%20and%20Deploy%20a%20Docker%20Image%20to%20a%20Kubernetes%20Cluster%20Challenge%20Lab/gsp304.sh" -o gsp304.sh
grep -q "fix2-2026-12-15" gsp304.sh && echo "marker OK" || { echo "STALE COPY - refetch"; exit 1; }
bash gsp304.sh
```

Then click **Check my progress** for Task 1, Task 3, and both Task 4 checks.

## Panel values

- **Project ID** — auto-detected from `gcloud config`, printed by the script. Prompted (validated) only if detection fails or several projects are visible.
- **Zone** — taken from an existing `echo-cluster` location, else `gcloud config compute/zone` (the panel default zone). Prompted (validated `^[a-z]+-[a-z]+[0-9]+-[a-z]$`) only if neither exists. The script prints the zone and how to correct it before creating anything.

Fixed values hardcoded: cluster `echo-cluster`, 2 × `e2-standard-2`, image `echo-app:v1` on `gcr.io`, deployment/service `echo-web`, service 80 → target 8000, archive `echo-web.tar.gz`.

## Script behaviour

- APIs (`container`, `compute`, `cloudbuild`) are check-first: enable only if missing; a permission error is a warning and the script continues.
- CLI existence is checked (`gcloud container clusters create --help`, `gcloud builds submit --help`); routes are printed. Fallbacks: GKE REST API cluster creation; local `docker build/push` if Cloud Build is unavailable or fails.
- The archive is runtime-validated: `gs://<PROJECT_ID>/echo-web.tar.gz` first, then every project bucket; clear stop if absent.
- Resume-safe: existing RUNNING cluster, already-pushed image, and an already-correct deployment/service are detected and skipped; the deployment/service are applied idempotently (`kubectl apply`), never rebuilt.
- Runs straight through; no pause (no destructive or manual step).
- Readiness: `kubectl rollout status` (300s), then poll `GET /` on the LoadBalancer IP (300s). 200 passes; a 404 with the deployment Ready passes (request reached the app); 401/403 fails. On timeout it prints deployment/pods/service, describe output, last 20 log lines, and recent events.

## Verified / unverified

Verified from the official lab page (2026-12-14): task list, names, machine type/node count, `gcr.io`, tag `v1`, ports 80→8000, bucket pattern, zone-mismatch troubleshooting.
Verified locally: `bash -n` syntax; mock tests of `classify_http` (200 pass, 404+Ready pass, 403 fail).
Unverified (needs the live lab session): the exact panel zone value for the instance; whether `gcloud builds submit --tag gcr.io/...` is accepted as-is in the current lab image; the echo app's exact root-route response body; the existing repo folder name/script/marker (GitHub 429 blocked the diff).

## Mock test used

```bash
source gsp304.sh
[[ "$(classify_http 200 false)" == pass ]] && echo ok1
[[ "$(classify_http 404 true)"  == pass ]] && echo ok2
[[ "$(classify_http 403 true)"  == fail ]] && echo ok3
```

## fix2 notes (2026-12-15 audit)

- Cluster resume verifies status/location/machine type/node count from JSON and resizes a wrong node count; the cluster poll fails fast on ERROR and describe argument errors.
- `kubectl apply` failures now stop the script, and the deployment/service are read back and verified (image, containerPort 8000, LoadBalancer 80→8000, selector).
- Readiness requires HTTP 200 with a non-empty body — a 404 no longer passes (the echo app serves `/` with 200).
- Align on lab open: names, machine type, node count, ports and the `gcr.io` registry (newer lab versions may use Artifact Registry) — printed at script start.
