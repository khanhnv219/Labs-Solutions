# Configure Secure RDP using a Windows Bastion Host: Challenge Lab || [GSP303](https://www.skills.google/focuses/1737?parent=catalog) ||

Cloud Architecture: Design, Implement, and Manage (course 640) — challenge lab 2 of 6. All 6 challenge labs must score 100% for the skill badge.

Script marker: `fix2-2026-12-15` (Manual Last Updated November 7, 2026)

## Tasks

1. Create the VPC network `securenetwork`, a subnet in the lab region, and a firewall rule allowing inbound RDP (tcp:3389) from the internet to the bastion host, applied with network tags.
2. Deploy Windows 2016 (Server with Desktop Experience) instances `vm-securehost` (NIC1 internal-only on the new subnet, NIC2 internal-only on the default network) and `vm-bastionhost` (NIC1 on the new subnet with an ephemeral external NAT address, NIC2 internal-only on the default network); create user `app_admin` and reset the Windows passwords on both.
3. Configure Internet Information Server (Web Server role) on `vm-securehost`.

## Run in Cloud Shell

The lab region/zone are randomised per instance. The script auto-detects the Project ID, reuses an existing lab VM's zone or your `gcloud config` zone when available, and otherwise prompts you to copy the zone from your lab text (validated before use; the region is derived from the zone).

```bash
curl -LO "https://raw.githubusercontent.com/khanhnv219/Labs-Solutions/64e54a0ff42814dc0a12e15fa643f5a4510d5df4/Configure%20Secure%20RDP%20using%20a%20Windows%20Bastion%20Host%20Challenge%20Lab/gsp303.sh?v=fix2-2026-12-15"
grep -n "fix2-2026-12-15" gsp303.sh
chmod +x gsp303.sh
./gsp303.sh
```

Only run the script if the `grep` shows the marker `fix2-2026-12-15` — that guards against a stale cached copy.

## What the script does

- Checks `compute.googleapis.com` first; an enable-permission error is a warning and the script continues.
- Runtime-lists networks and subnets before use: it validates that the pre-provisioned `default` VPC and a default subnet exist in the lab region, and stops with a clear message if they do not (both VMs need a second NIC there).
- Checks the installed CLI at runtime; if `gcloud compute instances create` lacks `--network-interface` support it falls back to the Compute REST API (`instances.insert`) and prints the route used.
- Resolves the Windows image at runtime: family `windows-2016` in `windows-cloud`, or the newest `windows-server-2016-dc` image from a runtime list if the family cannot be resolved.
- Task 1: creates `securenetwork` (custom subnet mode) and subnet `securenetwork-subnet` (`10.10.0.0/24`) if missing, then three tag-scoped firewall rules, each read back after creation:
  - `rdp-bastion-ingress` — tcp:3389 from 0.0.0.0/0 to tag `bastion-rdp` (the lab objective);
  - `rdp-internal-to-secure` — tcp:3389 from tag `bastion-rdp` to tag `secure-rdp` (the bastion → secure-host RDP hop inside the VPC);
  - `http-internal-secure` — tcp:80 from the subnet CIDR to tag `secure-rdp` (IIS verification path inside the VPC).
- Task 2: creates `vm-securehost` (both NICs internal-only, tag `secure-rdp`) and `vm-bastionhost` (external NAT on NIC1, tag `bastion-rdp`), e2-medium with a 100 GB boot disk. Existing instances are reused; a missing tag is added, and a secure host missing the IIS startup script gets the metadata plus a reset so it runs. It polls both instances to `RUNNING` (bounded, with describe diagnostics on timeout), then runs `reset-windows-password` for user `app_admin` on both hosts with bounded retries and prints both credential blocks — **copy them**.
- Task 3: installs IIS automatically via a `windows-startup-script-ps1` metadata script (`Install-WindowsFeature Web-Server`, starts W3SVC, prints `IIS_INSTALLED_OK`) and polls the secure host's serial console for that marker (bounded, 15 minutes, diagnostics on timeout).

## Pause

One pause, only if the automated IIS install cannot be confirmed: the script prints the manual RDP route (RDP to the bastion's external IP as `app_admin`, then `mstsc.exe` from inside the bastion to the secure host's internal IP, then Server Manager → Add roles and features → Web Server (IIS)) and waits for Enter. If the marker is seen, there is no pause. Afterwards click **Check my progress** for every objective in Tasks 1–3.

## Reruns

Resume-safe: network, subnet, firewall rules and instances already in their finished state are detected and skipped. Note that a rerun resets the Windows passwords again — use the newest printed credentials.

### Congratulations 🎉 for Completing the Lab !

## fix2 notes (2026-12-15 audit)

- The IIS startup script now stops on error and prints `IIS_INSTALLED_OK` only after the Web-Server feature, W3SVC and a localhost HTTP 200 all verify (fix1 printed the marker even when the feature install failed).
- VPC subnet-mode, subnet range, firewall attributes and both VMs' NIC topology/tags/machine type/IIS metadata are verified from JSON read-backs; a bastion NIC without an external IP is repaired, other topology mismatches stop with a clear message.
- Password-reset failures are reported in the final summary; the manual-IIS pause dies on EOF instead of falling through to a false "Done".
- Align on lab open: VPC/subnet names + CIDR, firewall names/tags, machine type, Windows image and user `app_admin` — printed at script start.
