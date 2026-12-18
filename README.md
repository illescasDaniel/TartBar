<p align="center"><img src="assets/icon.svg" width="128" alt="TartBar icon: a box with an activity line"></p>

# TartBar

<p align="center">
  <a href="https://github.com/illescasDaniel/TartBar/actions/workflows/ci.yml"><img src="https://github.com/illescasDaniel/TartBar/actions/workflows/ci.yml/badge.svg" alt="CI status"></a>
  <img src="https://img.shields.io/badge/license-MIT-green" alt="MIT license">
  <img src="https://img.shields.io/badge/macOS-14%2B-blue" alt="Requires macOS 14 or later">
  <img src="https://img.shields.io/badge/Swift-6-orange" alt="Swift 6">
</p>

A macOS menu bar app that shows the live status of your [Tart](https://tart.run) virtual machines: CPU, memory, network and disk activity with sparklines, the VM's IP, and one-click **Open VNC**.

<p align="center"><img src="docs/screenshot.png" width="360" alt="TartBar popover for a running VM under load: CPU 67% of 6 cores, memory, GPU 84%, network, disk, each with a sparkline, plus Open VNC and Stop buttons"></p>

<sub>Real data from a VM under synthetic load (the VM name is shortened for the screenshot).</sub>

- Menu bar icon is filled when at least one VM runs, outlined otherwise, with an optional live CPU % readout.
- Per running VM: CPU (% of all its vCPUs), memory, GPU, network ↓/↑, disk read/write, IP address.
- **Open VNC** opens Screen Sharing. Credentials are optional and kept per VM in the **Keychain**; without them Screen Sharing asks.
- **Start** (`tart run --no-graphics`, detached) and **Stop** (`tart stop`), plus **Launch at login**.
- Polls every 1 s while the popover is open and every 5 s otherwise. No third-party dependencies.

## Install

Requires macOS 14+ and the `tart` CLI in `/opt/homebrew/bin` or `/usr/local/bin`.

**Download:** grab `TartBar-<version>.zip` from the [Releases](https://github.com/illescasDaniel/TartBar/releases) page (built by GitHub Actions, with a SHA-256 next to it), unzip and move `TartBar.app` to `/Applications` (needed for *Launch at login*).

**The app is unsigned** (no Apple Developer ID), so Gatekeeper blocks the first launch. Either right-click the app → **Open** → **Open**, or run:

```bash
xattr -dr com.apple.quarantine /Applications/TartBar.app
```

**Build from source** (Xcode 26+):

```bash
xcodebuild -project TartBar.xcodeproj -scheme TartBar -configuration Release -derivedDataPath build CODE_SIGNING_ALLOWED=NO build
open build/Build/Products/Release/TartBar.app
```

The app is not sandboxed (it inspects other processes and runs `tart`). It lives in the menu bar only (no Dock icon).

## How the numbers are measured

Summary (details in [docs/how-it-works.md](docs/how-it-works.md)):

| Metric | Source |
|---|---|
| VM list, vCPUs, RAM, MAC | `tart list --format json`, `tart get <vm> --format json` |
| IP | `tart ip <vm>` |
| CPU, memory, disk | `proc_pid_rusage` on the `tart run` process **and** its Virtualization.framework XPC helper (paired by responsible pid, else by start time) |
| GPU | IORegistry per-process `accumulatedGPUTime` of the guest's host-side GPU services (single running VM only) |
| Network | 64-bit byte counters of the VM's `vmenetN` interface (matched by the VM's MAC) |

## Tests

```bash
xcodebuild -project TartBar.xcodeproj -scheme TartBar -derivedDataPath build test
```

30 Swift Testing tests (also run in CI on every push and pull request) cover CLI parsing, metric deltas, process pairing, GPU accounting, interface/argv parsing, VNC URLs, the CLI client and the view model, all against mocks (no Tart required).
`TartBar --snapshot out.png` renders the popover with live data and exits (used for the screenshot above).

## Limits

- Memory is the host-side footprint of the VM (includes guest RAM and overhead), not guest-internal usage.
- Network needs Tart's default shared (NAT) networking; bridged VMs show "–".
- *Start* does not pass extra options such as `--dir`; VMs started from a script with those flags keep running untouched.
- GPU is attributed only while exactly one VM runs (guest GPU services can't be tied to a VM); otherwise it shows "–".
- Only tested with Tart 2.43.0 and a single running VM.

## License

[MIT](LICENSE) © Daniel Illescas Romero
