<p align="center">
  <img src="icon/icon-256.png" width="128" alt="WattBar icon: a glassy orange power plug">
</p>

# WattBar

Replace your MacBook’s built-in menu bar battery meter with one that also shows live power draw. The fill tells you how much charge is left; the number tells you how many watts your Mac is using. Click the meter to see the current Energy Mode, which apps macOS flags for significant energy use, and where the watts are going.

WattBar exists mainly because iStat Menus can no longer read power sensors on M5-series Macs. It is inspired by iStat Menus and [mactop](https://github.com/context-labs/mactop), but lives in the menu bar instead of a terminal.

<p align="center">
  <img src="docs/battery-layouts.png" width="450" alt="Three menu bar layouts at 82% charge and 7 watts: 7W inside the battery, 7W beside a battery showing 82%, and 7W on its own.">
</p>

## Replace the built-in battery meter

1. Open WattBar, click the watt reading, and turn on **Show Battery Meter**.
2. Choose **Compact View** for watts inside the battery. For a separate watt reading, leave Compact View off, pick **Left** or **Right** under **Battery Position**, and optionally turn on **Percentage Inside Battery**.
3. Once you like the layout, hide Apple’s duplicate icon in **System Settings → Menu Bar → Battery**. On macOS 15, use **System Settings → Control Center → Battery → Show in Menu Bar** instead. You can turn Apple’s icon back on at any time.

The gauge turns amber at 20% and red at 10%. Hover for the exact charge in Compact View. Prefer just watts? Leave **Show Battery Meter** off. Macs without an internal battery show watts alone.

## What’s drawing power?

- **Apps Using Significant Energy** below the graph comes from the recent macOS battery-menu report. The separate **Apps** section ranks apps by what they use: **CPU** shows each app's CPU use with its estimated watts, and **RAM** shows its memory in GB. With a Docker engine running, a **Docker** tab lists the containers. **Energy Mode** shows Automatic, Low Power, or High Power for the current power source.
- **Live system power** in the menu bar (e.g. `22W`, or `22.5W` with decimals on). Pick a 1, 5, 10, 30, or 60 second update interval. WattBar samples power every second and shows the interval average. Turn on **Include Charging Power** to add watts flowing into the battery to the headline.
- **Component breakdown**: CPU, GPU, Neural Engine, Memory, Display, Media Engine, and Fabric & I/O power, with CPU/GPU die temperatures, plus a "Rest of System" residual (display backlight, SSD, radios, conversion losses)
- **Per-app CPU and memory**: the busiest apps by CPU use (percent of one core, as in Activity Monitor) or the largest by memory, switched with the **CPU** / **RAM** buttons. Helper processes roll up into their parent app.
- **Docker containers**: a **Docker** tab lists running containers with their CPU use and memory. It appears only while a Docker engine (OrbStack, Docker Desktop, Colima) is answering. Under OrbStack, containers also rank among the apps, marked with a box icon, and what is left of OrbStack shows as "OrbStack VM".
- **Per-app power estimates**: the activity-driven share of system power (CPU, memory, fabric, and load-dependent overhead) distributed across apps by their share of machine-wide CPU time, including short-lived child processes like compilers, which roll up into their parent app. Apps plus "System & Other" add up to the system total.
- **Last-hour history**: time-weighted average, peak, and a sparkline chart
- **Thermal pressure** indicator (Nominal / Fair / Serious / Critical)
- **Power source** rows: adapter draw and battery draw
- **Launch at login** (on by default, toggleable)

## Why no sudo?

Tools built on `powermetrics` need root. WattBar reads the same underlying data from sources that don't:

| Data | Source |
|---|---|
| System / adapter / battery power | SMC keys (`PSTR`, `PDTR`, `PPBR`) via IOKit |
| Battery charge / Energy Mode | IOKit power sources and the active power profile |
| Apps Using Significant Energy | macOS `libsystemstats` battery-menu report; if the report is unavailable, the panel says so |
| CPU / GPU / ANE / DRAM power | IOReport "Energy Model" energy counters |
| CPU / GPU temperature | SMC `Tp*` / `Te*` / `Tg*` sensor keys |
| Per-app attribution | `proc_pid_rusage` CPU time + child-reap counters, budgeted against the measured activity-driven power (CPU, memory, fabric, load-dependent overhead) |
| Per-app CPU / memory | `proc_pid_rusage` CPU time over the interval, and physical footprint |
| Per-container CPU / memory | The local Docker Engine API over its unix socket (`/containers/{id}/stats`), the source `docker stats` uses |

## Requirements

- Apple Silicon Mac
- macOS 15+
- Xcode tools are only needed to build from source (use full Xcode if the selected toolchain lacks the SwiftUI macros)

## Install

Download `WattBar-1.4.1.zip` from [this fork’s releases](https://github.com/manos/WattBar/releases/latest), unzip it, and move `WattBar.app` to `/Applications`. The app is ad-hoc signed, not notarized. If macOS blocks the first launch, use **System Settings → Privacy & Security → Open Anyway** after trying to open it.

## Build from source

```sh
./build.sh  # with full Xcode: DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer ./build.sh
open WattBar.app
```

## Debug CLI

The binary doubles as a command-line probe:

```sh
bin=WattBar.app/Contents/MacOS/WattBar
"$bin" --probe         # battery charge, Energy Mode, significant apps, and sensor readings
"$bin" --apps          # per-app CPU use and power estimate over 2 seconds, then memory and containers
"$bin" --components    # bucketed component breakdown, as shown in the panel
"$bin" --dump          # every raw SMC power sensor
"$bin" --login-status  # login item registration state
```

## Accuracy notes

- Per-app figures budget the **activity-driven share of system power**: CPU package, memory, and fabric power, plus the part of "Rest of System" above its idle floor (mostly power-conversion losses, which scale with load). The floor is estimated as a low percentile of the last hour of residuals.
- Memory, fabric, and overhead are split by CPU-time share, a proxy for the actual per-app traffic.
- GPU, Neural Engine, and Media Engine power has no per-app counter and stays in "System & Other", so GPU-heavy apps are underestimated.
- "System & Other" is the remainder against the system total: the fixed baseline (backlight, SSD, radios), unattributable component power, and CPU time from privileged system processes (Spotlight, WindowServer, security daemons) that can't be read without root. Apps plus this row account for system draw over the sampling interval; they exclude power going into the battery.
- An app is listed for its CPU use, so its watts are left blank when the estimate is under 0.01 W.
- RAM is each app's physical footprint, the figure in Activity Monitor's Memory column, summed over its processes. Only processes WattBar can read without root are counted, so privileged ones (WindowServer, system daemons) are absent.
- A container's CPU use and memory are measured inside the VM, as `docker stats` reports them, and are taken out of the host app's row. "OrbStack VM" is the rest: the VM's kernel and file caches and OrbStack's own processes, which is usually most of its memory. A container's watts are its share of the host app's estimate. Under other engines the containers appear only in the Docker tab, because their VM runs in a process WattBar cannot tie to them.
- Containers are read only while apps are being sampled: with the panel open, or in the background at update intervals of 5 seconds and up.
- E-core and P-core seconds are weighted equally, so light background apps are slightly overestimated relative to heavy P-core work.

## Credits

WattBar was vibecoded: the code was written by [Claude Fable 5](https://www.anthropic.com/news/claude-fable-5-mythos-5) (Anthropic) via Claude Code, with direction, testing, and product decisions by James Eunson. Commits carry a `Co-Authored-By: Claude Fable 5` trailer.

The approach to sudo-free power monitoring was informed by reading the [mactop](https://github.com/context-labs/mactop) source (MIT, Carsen Klock), and the per-app power feature takes its inspiration from iStat Menus.

## License

MIT
