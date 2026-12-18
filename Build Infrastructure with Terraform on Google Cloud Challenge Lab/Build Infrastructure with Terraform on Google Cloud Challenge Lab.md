# Build Infrastructure with Terraform on Google Cloud: Challenge Lab (GSP345)

Course 636 · 5 credits · Manual last updated 2026-11-02 · Script marker: `fix6-2026-12-18`

## Run

In Cloud Shell (after starting the lab):

```bash
curl -LO "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/1c450f1d2d7339119d128a446a5fe16f5373cc15/Build%20Infrastructure%20with%20Terraform%20on%20Google%20Cloud%20Challenge%20Lab/gsp345.sh"
grep "fix6-2026-12-18" gsp345.sh
bash gsp345.sh
```

The URL above is pinned to commit `83229c4d933af8026964c7c6d8c211715d0aedc8` (commit-pinned URL avoids stale cache; the grep must print the marker line before you run).

## What the script asks you

Only values randomised per lab instance, copied from **your** task text:

| Prompt | Where in the lab text | Pattern |
|---|---|---|
| Task 3 bucket name | Task 3 step 1 | `tf-bucket-<digits>` |
| Task 4 third instance name | Task 4 step 3 | `tf-instance-<digits>` |
| Task 6 VPC name | Task 6 step 2 | `tf-vpc-<digits>` |

Project ID is auto-detected from `gcloud config` and printed. Region, zone, machine types, boot image and current network of `tf-instance-1`/`tf-instance-2` are detected at run time from the live instances (the script lists them first and stops if either is missing).

## What it does, task by task

1. **Task 1** – Installs Terraform if missing (HashiCorp apt repo persisted via `~/.customize_environment`, per lab prerequisites), creates `main.tf`, `variables.tf`, `modules/instances/`, `modules/storage/` with `region`/`zone`/`project_id` variables, Google provider pinned `~> 6.0` with `project`/`region`/`zone`, then `terraform init`. The resolved provider version from `.terraform.lock.hcl` is printed and checked to be 6.x.
2. **Task 2** – Writes minimal `google_compute_instance` configs matching the live instances (detected machine type/image/network, `metadata_startup_script` and `allow_stopping_for_update = true` per lab text), imports both into `module.instances` (canonical ID `projects/<p>/zones/<z>/instances/<name>`, numeric-ID fallback), applies the in-place alignment, waits for RUNNING.
3. **Task 3** – Creates the bucket (`location = "US"`, `force_destroy = true`, `uniform_bucket_level_access = true`) via the storage module, adds the `gcs` backend with prefix `terraform/state`, migrates state (`init -migrate-state -force-copy`) and confirms the state object exists.
4. **Task 4** – Sets all instances to `e2-standard-2`, adds the third instance, applies. **Pauses** so you click *Check my progress* before Task 5 destroys it.
5. **Task 5** – Removes the third instance block, applies (destroy), confirms it is gone. **Pauses** for the Task 5 check before Task 6 recreates the two remaining instances.
6. **Task 6** – Adds registry module `terraform-google-modules/network/google` version `10.0.0`, GLOBAL routing, `subnet-01` `10.10.10.0/24`, `subnet-02` `10.10.20.0/24`; verifies both subnets via `gcloud`, then moves `tf-instance-1` → `subnet-01`, `tf-instance-2` → `subnet-02` and applies.
7. **Task 7** – Creates firewall `tf-firewall` on the new VPC (`projects/<p>/global/networks/<vpc>`), ingress tcp/80 from `0.0.0.0/0`, applies, then prints live verification (state list, instance status/machine/subnet, firewall rule, internal IPs).

## Resume safety

Progress is tracked in `~/gsp345-tf/.gsp345-stage` and inferred from Terraform state if that file is lost. A rerun skips finished stages: it never re-imports instances already in state, never re-adds the destroyed third instance, and applies only when `terraform plan -detailed-exitcode` shows changes. Destroy happens only by removing the resource block in Task 5, after the Task 4 check pause.

## Panel values (fixed by the lab)

- Provider: `hashicorp/google ~> 6.0`; network module `10.0.0`
- Subnets: `subnet-01` = `10.10.10.0/24`, `subnet-02` = `10.10.20.0/24`
- Backend prefix: `terraform/state`; bucket location `US`
- Task 4 machine type: `e2-standard-2` (all three instances)
- Firewall: `tf-firewall`, tcp/80, source `0.0.0.0/0`

## Known variants / notes

- Region/zone differ per instance (seen `us-east1-d`, `europe-west1-b`); the script derives them from the live instances, so do not hardcode them.
- Boot image is the Debian image ID from the panel; the script maps the live instance's source image to `debian-cloud/debian-12` or `debian-cloud/debian-11`.
- APIs are check-first: if `compute`/`storage` enable fails with a permission error, the script warns and continues.

## Unverified (needs a live lab run)

- Network module 10.0.0 compatibility with the resolved google provider 6.x in the current lab image.
- Whether the checker accepts the module-variable wiring (`var.network`, subnet ternaries) — cloud state matches the lab text either way.
- Terraform install path in the current Cloud Shell image.

## fix3-2026-12-16 audit notes

- Task 6 wiring now uses module outputs (`module.network.network_self_link`, `module.network.subnets["<region>/subnet-01"].self_link`) so Terraform orders subnet creation before the instance move; the firewall uses the module self-link too.
- Import alignment uses each instance's exact boot-image self-link, and applies run from a saved plan with a destroy guard: a plan that would replace tf-instance-1/2 outside Task 6 stops the run with the diff shown.
- Provider/module resolution is printed after every init (network module 10.0.0 allows google < 7, so ~> 6.0 resolves). Panel values persist across reruns; check pauses happen before the stage is saved; final verification is a hard gate. Mock tests: 21/21 (stubbed terraform/gcloud). Not yet run live.

## fix6-2026-12-18 sweep notes

Sweep against the GSP399/GSP322 live error classes: subnet/firewall describe consumers normalise list-wrapped `[{...}]` JSON and always print a non-empty verdict tail; the gsutil fallback promised since fix4 now exists (`storage_ls`/`bucket_location`), with a missing listing tool reported distinctly from an empty listing; the REST instance parser tolerates rows with missing keys.

## fix4-2026-12-17 audit notes

- Top-level `local` removed (stage 5 `gone` was unset under `set -u`).
- Stage 5 destroy confirmation now requires a successful instance list;
  a failed list is a strike, never "destroyed".
- Stage 3 detects an already-migrated remote state and verifies instead
  of re-migrating (resume after a mid-stage-3 stop).
- Workdir project guard: a fresh lab project archives the old
  `~/gsp345-tf` instead of reusing its state/panel values.
- Network/subnetwork wired as full selfLinks (exact state match, no
  replacement diff); google-beta provider declared for network module
  10.0.0 (registry requires google + google-beta >= 4.64, < 7).
- Task 4 machine type e2-standard-2 applies to all three instances
  (official lab text).
