# GSP305 — Scale Out and Update a Containerized Application on a Kubernetes Cluster: Challenge Lab

Cloud Architecture: Design, Implement, and Manage (course 640), lab 4 of 6. All 6 labs required at 100%.
Official page: https://www.skills.google/focuses/1739 (Manual Last Updated July 27, 2026; read 2026-12-14)

Marker: `fix1-2026-12-14` (first fix in this staging pass; verify against the existing repo folder before pushing — GitHub MCP returned HTTP 429 during preparation, so the pre-existing repo script/guide and its marker could not be diffed.)

## Scenario setup (pre-provisioned + first deploy)

The lab pre-provisions GKE cluster `echo-cluster` in the panel zone and a project bucket containing `echo-web-v2.tar.gz`. The scenario then has you deploy v1 first:

```bash
gcloud container clusters get-credentials echo-cluster --zone=<PANEL_ZONE>
kubectl create deployment echo-web --image=gcr.io/qwiklabs-resources/echo-app:v1
kubectl expose deployment echo-web --type=LoadBalancer --port 80 --target-port 8000
```

The script performs this setup idempotently (skips it on a rerun that is already on v2).

## Tasks (from the official lab page)

1. **Build and deploy the updated application with a new tag** — download `echo-web-v2.tar.gz`, build, tag `v2` (v2 adds a version number to the app output).
2. **Push the image to the Container Registry** — `gcr.io` hostname; check: a tagged image `echo-app:v2` exists in gcr.io.
3. **Deploy the updated application to the Kubernetes cluster** — deployment `echo-web`, exposed on port 80, accessible from outside.
4. **Scale out the application** — 2 replicas.
5. **Confirm the application is running** — test via the external IP; check: the service is responding correctly.

## Run commands (fill in the commit SHA after push)

```bash
curl -fsSL "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/c96b817c2b1f7623efdbeec15e4034cc238ad5af/Scale%20Out%20and%20Update%20a%20Containerized%20Application%20on%20a%20Kubernetes%20Cluster%20Challenge%20Lab/gsp305.sh" -o gsp305.sh
grep -q "fix1-2026-12-14" gsp305.sh && echo "marker OK" || { echo "STALE COPY - refetch"; exit 1; }
bash gsp305.sh
```

Then click **Check my progress** for Tasks 2, 3, 4 and 5.

## Panel values

- **Project ID** — auto-detected from `gcloud config`, printed. Prompted (validated) only if detection fails/ambiguous.
- **Zone** — read back at run time from the pre-provisioned `echo-cluster` location (`gcloud container clusters list`), so no prompt in the normal case. Falls back to `gcloud config compute/zone`, then a validated prompt, only if the cluster cannot be listed yet.
- **Bucket** — the page renders the bucket name from instance data; the script runtime-searches all project buckets for `echo-web-v2.tar.gz` (project-named bucket first) and stops with the bucket list if absent.

Fixed values hardcoded: cluster `echo-cluster`, deployment/service `echo-web`, v1 image `gcr.io/qwiklabs-resources/echo-app:v1`, v2 image `gcr.io/<PROJECT_ID>/echo-app:v2`, 2 replicas, service 80 → target 8000.

## Script behaviour

- APIs (`container`, `cloudbuild`) check-first with warn-and-continue on permission errors.
- CLI existence checked and routes printed; fallbacks: local `docker build/push` for the image build, `kubectl patch` for image update and for scaling if `kubectl set image` / `kubectl scale` are unavailable.
- The container name for the image update is read from the live deployment (not assumed), so the update works even if the container is not named `echo-app`.
- Resume-safe: existing v1/v2 deployment state, already-pushed v2 image, already-v2 deployment, and already-2 replicas are detected and skipped; the service spec is verified and corrected idempotently.
- Runs straight through; no pause (no destructive or manual step).
- Readiness: cluster RUNNING poll (600s, with describe diagnostics), `kubectl rollout status` (300s) after setup, update, and scale; ready-replica count must equal 2; final poll `GET /` on the LoadBalancer IP (300s) requires HTTP 200 **and** a v2 marker (`v2` / `2.0.0` / `version 2`) in the body, so a still-answering v1 pod does not pass Task 5 early. On timeout it prints deployment/pods/service, describe output, last 20 log lines, and recent events.

## Verified / unverified

Verified from the official lab page (2026-12-14): task list, setup commands, names, `gcr.io`, tags v1/v2, 2 replicas, ports 80→8000, v2 version-output behaviour.
Verified locally: `bash -n` syntax; mock tests of `classify_http` (200+v2 pass, 200+v1 fail, 403 fail).
Unverified (needs the live lab session): the exact v2 response body wording (the poll accepts `v2`, `2.0.0`, or `version 2` — if the body uses different wording the poll will time out with diagnostics showing the body snippet, and the pattern should be widened in a fix2); the exact bucket name for the instance; the existing repo folder name/script/marker (GitHub 429 blocked the diff).

## Mock test used

```bash
source gsp305.sh
[[ "$(classify_http 200 'Echo Test v2.0.0')" == pass ]] && echo ok1
[[ "$(classify_http 200 'Echo Test')"        == fail ]] && echo ok2
[[ "$(classify_http 403 'v2')"               == fail ]] && echo ok3
```
