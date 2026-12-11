# SysHealthBar

Minimal, low-overhead native macOS menu bar system health indicator written in single-file Swift + AppKit (zero third-party dependencies, ~13 MB Physical Footprint, ~0.0% idle CPU).

## Features

- **Optically Balanced 3-State Monochrome Icons** (`isTemplate = true`, adapts to Dark & Light menu bars):
  - **Normal**: Pulse ring (circle + calm heartbeat waveform)
  - **Warning**: Circle + exclamation mark
  - **Critical**: Solid rounded triangle + knocked-out exclamation mark
- **Hybrid Low-Overhead Sampling**:
  - Event-driven kernel memory pressure (`DispatchSourceMemoryPressure`) and `ProcessInfo.thermalState`
  - Single 5-second timer (`tolerance = 1.5s`) for Swap usage (`vm.swapusage`) and sustained CPU load (`HOST_CPU_LOAD_INFO`)
- **On-Demand Process Inspection**: Runs `/bin/ps` only when the menu is opened (0 background overhead), listing up to 3 notable processes (`CPU ≥ 50%` or `RAM ≥ 1.0 GB`).
- **Menu Bar Only (`LSUIElement = true`)**: Displays an app icon in Finder / Spotlight without cluttering the Dock.

## Default Thresholds

Defined in `Config` at the top of `Sources/main.swift`:

| Metric | Warning | Critical |
|---|---|---|
| Kernel Memory Pressure | `warning` | `critical` |
| Swap Usage | ≥ 4.0 GB | ≥ 8.0 GB |
| Thermal State | `fair` | `serious` / `critical` |
| Total CPU Load (debounced) | ≥ 85% for 15s | ≥ 95% for 30s |

## Build & Install

```bash
git clone https://github.com/chescheswu/sys-health-bar.git
cd sys-health-bar
./build.sh
```

`build.sh` compiles `/Applications/SysHealthBar.app` with `swiftc -O`, generates `AppIcon.icns`, ad-hoc signs the bundle, registers `~/Library/LaunchAgents/com.syshealthbar.app.plist`, and launches the app.

## Uninstall

1. Click the menu bar icon and choose **退出**.
2. Move `/Applications/SysHealthBar.app` and `~/Library/LaunchAgents/com.syshealthbar.app.plist` to Trash.

## License

MIT
