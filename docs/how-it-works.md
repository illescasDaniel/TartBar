# How TartBar measures a VM

## Architecture

| Piece | Role |
|---|---|
| `TartClient` / `CLITartClient` | Wraps the `tart` CLI (list, get, ip, run, stop) behind a `CommandRunner`, so it is testable. |
| `MetricsSampler` / `SystemMetricsSampler` | Returns cumulative counters (`RawSample`) for one VM. |
| `MetricsCalculator` | Pure function turning two `RawSample`s into rates (`VMMetrics`). |
| `CredentialsStore` | Per-VM VNC login in the Keychain (service `dev.tartbar.vnc`). |
| `VMListViewModel` | `@Observable` model that polls, keeps sparkline history and runs actions. Everything is injected. |

## Where each number comes from (investigated on Tart 2.43.0, macOS 27)

A running VM consists of three processes: `tart run <vm>`, an XPC helper
`com.apple.Virtualization.VirtualMachine` (parent is launchd, **not** `tart`) and a small `Identity.Virtio` plugin.

- **Finding the VM process:** `tart` processes are found with `proc_listallpids`; the VM name is the first positional argument after `run` in their argv (`KERN_PROCARGS2`).
- **Pairing with the XPC helper:** the guest runs in `com.apple.Virtualization.VirtualMachine`. Its parent is launchd. Its *responsible* pid (`responsibility_get_pid_responsible_for_pid`, private libsystem symbol via `dlsym`) is `tart` only for some launch paths; when `tart` is started from a shell (`nohup tart run … &`) it is the app that owns the shell instead, so that link alone is unreliable. `ProcessPairing` therefore (1) uses the responsible-pid match when it exists, (2) otherwise pairs by closest process start time within 10 s (tart spawns its helper immediately), (3) otherwise pairs the single remaining `tart` and helper. If still ambiguous, no metrics are shown rather than wrong ones.
- **CPU / memory / disk:** `proc_pid_rusage(RUSAGE_INFO_V4)`. CPU = Δ(user+system time of `tart` + helper) / Δwall; shown as **% of all vCPUs** (100% = every vCPU busy; e.g. 3 busy guest cores on a 6-vCPU VM = 50%). Memory is the helper's `phys_footprint` (guest RAM lives there). Disk is read/written bytes of both processes.
- **GPU:** per-process GPU time from the IORegistry (`IOAccelerator` → `AGXDeviceUserClient`, `IOUserClientCreator = "pid N, name"`, `AppUsage[].accumulatedGPUTime` in ns). Guest Metal work is **not** billed to the VM helper: every guest process that uses the GPU gets a host-side `com.apple.gpusw.ParavirtualizedGraphicsGPUTask` XPC service which owns the GPU client. Those services have no link to a particular VM (parent launchd, responsible pid = whatever launched Tart). TartBar therefore sums the deltas of all `gpusw` services (plus the VM's own processes) and attributes them to the VM **only when exactly one VM is running**; with several running VMs GPU shows "–". Deltas are tracked per pid, because the services come and go with the guest's processes. GPU % = GPU busy time / wall time (can't exceed 100%).
- **Network:** with shared networking each VM gets a `vmenetN` port on `bridge100`. The VM's MAC (from `tart get`) is matched against the bridge's "Address cache" (`ifconfig -v bridgeN`, refreshed every 30 s) to find `vmenetN`. Byte counters come from the routing socket (`NET_RT_IFLIST2`), which is 64-bit (`getifaddrs` counters wrap at 4 GB). On `vmenet`, *input* is what the guest sent and *output* what it received.
- **Rejected:** `getifaddrs` (32-bit counters), `bridge100` totals (shared by all VMs), `tart exec` (needs a guest agent).

## Verification status

Verified against a live VM (Tart 2.43.0, started from a shell) with real guest load, comparing TartBar to what the guest was doing: 3 busy guest cores → CPU 50% of 6 vCPUs; a 10 s Metal compute loop (guest reported ~99% GPU) → GPU 76–93%; a 1.5 GB `dd` → disk write 500–670 MB/s; a 100 MB download → network ↓ ~84 MB/s. Not verified: several VMs at once, bridged networking.

## Privacy and security

No credentials are stored in preferences. A saved password is placed in the `vnc://user:password@ip` URL handed to Screen Sharing, so it is briefly visible in that process's arguments.
