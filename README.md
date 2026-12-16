# ThermoMonitor

A small macOS menu bar app that records and shows fan speeds, CPU and GPU
temperature, system power draw and memory use, with history views of 1 day,
1 month and 1 year. Read-only, local-only: no root, no network, no telemetry,
no fan control. Implemented from `Temperature & Fan App Specification.md`
(version 1.0).

## OS requirements

- macOS 15 or later, **arm64 only** (Apple Silicon). Developed and verified on
  an M1 Max MacBook Pro (MacBookPro18,2) running macOS 15.4.
- Toolchain: Zig **0.17.1** and a Swift 6 toolchain (Xcode command line
  tools). No third-party dependencies; the app links the system SQLite
  (`-lsqlite3`) and the system IOKit/CoreFoundation frameworks. The required
  Zig version is declared in `build.zig.zon` (`minimum_zig_version`) and
  checked in `build.zig`, so an older compiler stops with a clear error.
  The Swift package, `Info.plist` and Zig core all target macOS 15.0. The Zig
  core defaults to `ReleaseSafe`; use `-Doptimize=Debug` for a debug core.

## Languages

- **Zig 0.17.1** — the core (`core/`): SMC and VM sensor reading, the
  write buffer, SQLite persistence, rollups, tiered queries, gap detection,
  and the synthetic mock source. Builds to a static library with a C ABI.
- **Swift 6** — the shell (`app/`): AppKit status item and popover, the one
  sampling timer, sleep/wake handling, and the SwiftUI list/detail UI with
  charts.
- **Make** — one entry point for building, testing, assembling and signing.

## How to run

```sh
make            # zig build + swift build + assemble + ad-hoc codesign
                # -> dist/ThermoMonitor.app
open dist/ThermoMonitor.app
```

The app lives in the menu bar only (`LSUIElement`, no Dock icon). Click the
status item to open the popover; use the status item's menu to quit.

Other targets:

```sh
make run        # build, then run with synthetic sensors (THERMO_MOCK=1)
make test       # Zig unit tests (24 tests)
make probe      # milestone M0: build + run ./zig-out/bin/sensor-probe
make clean      # remove every build product
CONFIG=debug make   # debug Swift package instead of release
ZIG=/path/to/zig make            # use a specific Zig compiler
ZIG_FLAGS=-Doptimize=Debug make  # debug Zig core instead of ReleaseSafe
```

**Mock mode:** `THERMO_MOCK=1` makes the core generate synthetic sensor data
(48 h one-time backfill into a fresh database, fake sleep gaps every 45 min,
a 5-minute outage every 3 h), so the UI and database can be exercised without
hardware. Mock runs write to their own `history-mock.sqlite` (same directory),
so `make run` never mixes synthetic rows into real history.

**Data:** `~/Library/Application Support/ThermoMonitor/history.sqlite`
(WAL). Created on first run; if it fails `quick_check` it is renamed to
`history.corrupt-<unix>.sqlite` and replaced, and the app keeps running.

## Architecture

One process, two parts (spec section 2):

- **Core (Zig, `libcore.a`)** — owns sensors, the ring write buffer
  (at most ~60 s of samples in RAM), SQLite, rollups (`raw`/`min1`/`hour1`),
  retention and queries. No threads, no timers; internally synchronized by
  one mutex behind a small C ABI (`core/include/core.h`, mirrored into
  `app/Sources/CCore/include/core.h`): `core_init`, `core_tick`,
  `core_flush`, `core_query`, `core_snapshot`, `core_gaps`, `core_shutdown`.
- **Shell (Swift, AppKit + SwiftUI)** — `NSStatusItem` + `NSPopover`
  (`.transient`), a single `DispatchSourceTimer` on a background queue
  calling `core_tick` every 10 s (30 s in Low Power Mode), flush every 60 s
  and on will-sleep/quit, and SwiftUI views hosted only while the popover is
  open. No external images — icons are from the Apple's San Francisco Symbols library.

Build layout:


* `core/`    Zig:
  * `include/core.h` — API/ABI contract
  * `core`:
    * `smc.zig` — SMC sensor access via the AppleSMC IOKit service. extern instead of @Import. Meaning of SMC keys such as `TCMz` or `Tg` is discovered by community, not documented by Apple. 
    * `vm.zig` — reading memory using `host_statistics64`. The formula is the copy of Apples' **Memory Used** in Activity Monitor. Access Mach microkernel inter-process communication port to ask for host statistics and then mach_port_deallocate to release it. Mach ports are conceptually similar to Unix pipes, sockets or message queues: using ports, tasks (and the kernel) can send each other messages.
    * `core.zig` — timing constants. Mock data for 48 hours. Debug mode. `os_unfair_lock` is a low-level lock from the `os` library of the Darwin API: Each `core_*` function acquires this lock at the beginning and releases it at the end (defers the release) — **mutex** (short for mutual exclusion). This ensures that if Swift calls `core_tick` and `core_query` simultaneously from different threads, the database data and the ring buffer will not be corrupted.
    * `sqlite.zig` — SQLite wrappers.
    * `store.zig` — Data Access Layer. Opens and configures database connection. Creates four tables: `raw`, `min1`, `hour1`, and `events`, without rowid. Data aggregation: takes raw data from the past minute and compresses it into a single line for that minute.
  * build.zig, src/{smc,vm,sqlite,store,core}.zig, 
* `app/` — Swift package:
  * `Sources/ThermoMonitor`:
    * `main.swift` — app entry point. Importing AppKit gives the code access to Apple’s native macOS user interface framework
    * `AppDelegate.swift` — glue at launch and quit: starts the runtime (core init + timer) and the status item; on terminate does the final flush so no buffered samples are lost.
    * `CoreRuntime.swift` — the shell's clock: the single sampling timer (10 s, 30 s in Low Power Mode), flush every 60 s, sleep/wake/power-off observers, and the database path choice (mock runs get `history-mock.sqlite`). All scheduling lives here because the core itself has no threads and no timers.
    * `Core.swift` — thin wrapper over the C ABI (`core.h`): converts C structs to Swift types and Dates to unix seconds, and allocates the buffers for `core_query`/`core_gaps` — no memory ever crosses the boundary out of the core.
    * `StatusItemController.swift` — the menu bar itself: left click opens the transient popover (created on open, released on close, so a closed popover does zero work), right click shows Quit and Launch at Login; while open it re-queries on every tick.
    * `MonitorViewModel.swift` — the model of MVVM: turns snapshots into list rows and detail data — runs the 1-day/month/year queries off the main thread, computes lowest/highest/average, splits points into gap-free chart segments.
    * `ContentView.swift` — popover root: switches between list and detail with a short animation; fixes the popover at 360×440 pt (spec 9).
    * `ListView.swift` — main screen: one row per series (icon, current value, capsule bars, chevron) plus the thermal-state footer; tapping a row opens the detail.
    * `DetailView.swift` — detail screen: back button, 1 Day / 1 Month / 1 Year segmented control, the chart and the lowest/highest/average stats row.
    * `ChartView.swift` — the chart itself: gradient area + catmull-rom line from Swift Charts, lines broken into segments at gaps, gray "Mac asleep"/"No data" bands, hover tooltip via `chartXSelection`.
* probe/   Zig CLIs: 'sensor-probe' (milestone M0, dumps SMC keys and values)
  and 'smoke' (drives the C ABI like the shell; installs as `zig-out/bin/smoke`)
* Makefile 'make' = zig build + swift build + assemble .app + ad-hoc codesign


## SMC keys (verified on the target machine — milestone M0)

All sensors except memory come from the `AppleSMC` IOKit service; memory is
read from `host_statistics64` (`vm`) and the total from `sysctlbyname
hw.memsize`. `sensor-probe` (no root needed) prints exactly this:

| Series | Key | Type | Verified value | Notes |
| --- | --- | --- | --- | --- |
| CPU_TEMP | `TCMz` | `flt` | 60.8 °C | little-endian f32, °C |
| GPU_TEMP | `Tg*` discovered | `flt` | `Tg04/05/0C/0D/0K/0L/0S/0T`, 39.8–49.7 °C | max over all discovered keys |
| POWER | `PSTR` | `flt` | 11.4 W | system total power, f32 watts |
| FAN_LEFT | `F0Ac` | `flt` | 0 RPM (fans idle) | 0 RPM at low load is valid |
| FAN_RIGHT | `F1Ac` | `flt` | 0 RPM | present on this machine |
| fan count | `FNum` | `ui8` | 2 | read once at startup |
| fan 0 max | `F0Mx` | `flt` | 5348 RPM | 100 % scale of the fan bar |
| fan 1 max | `F1Mx` | `flt` | 5776 RPM | read once at startup |
| enumeration | `#KEY` | `ui32` | 2138 keys | `Tg*` discovery |

Key names and FourCCs are packed most-significant-character first (a plain
`@bitCast` prints them reversed). Decoding supports `flt` (little-endian
f32), `ui8`, `ui16`, `ui32`, `sp78` and `fpe2` defensively; an unavailable
or implausible sensor is hidden, never stored as 0.

## Status / measured numbers

- Unit tests: 24/24 pass (`make test`), covering SMC struct size and
  decoding, rollups with weighted averages, write-buffer merge and dedup,
  retention, corrupt-database recovery, mock backfill and gap detection.
- Measured `footprint`: 11 MB cold, 30 MB after repeated popover cycles (peak 39 MB; measured before the ReleaseSafe default fix below).
- Smoke-tested with `THERMO_MOCK=1`: launch, status item present
  (layer-25 window), 10 s sampling of all six series, rollups updating,
  clean exit; last flush within the 60 s buffer budget.
- Not yet run: the 24 h soak test and App Nap check (milestone M5,
  interactive), and packaging via a Homebrew tap (M6, skipped).

## Toolchain upgrade: 0.17.0 → 0.17.1

The version is declared in `build.zig.zon` (`minimum_zig_version = "0.17.1"`)
and enforced by a `comptime` check at the top of `build.zig` (Zig 0.17 parses
`minimum_zig_version` for the root package but does not enforce it itself).
`make` uses `zig` from `PATH`; override it with `ZIG=/path/to/zig make`.

Measured on the same tree and host (M1 Max, native arm64, ReleaseSafe core,
Swift release app build):

| Artifact | 0.17.0 | 0.17.1 | Delta |
| --- | ---: | ---: | ---: |
| `libcore.a` | 2,574,608 B | 2,574,440 B | −168 B (−0.007%) |
| `sensor-probe` | 550,512 B | 550,512 B | 0 |
| `smoke` (mock driver) | 588,168 B | 588,168 B | 0 |
| `ThermoMonitor` executable | 1,132,752 B | 1,132,752 B | 0 |
| `.app` bundle (`du -sk`) | 1,120 KB | 1,120 KB | 0 |
| mock smoke CPU (9 runs) | 193 ms | 193 ms | 0 |
| mock smoke peak RSS (9 runs) | 7.0 MB | 7.1 MB | noise |

Conclusion: for this codebase the patch release is size- and
performance-neutral; the differences are below measurement noise. Byte counts
come from the A/B builds on the pre-pin `build.zig` (before the macOS 15.0
deployment-target pin). A fresh build of the current tree differs by a few
hundred bytes: `libcore.a` is 2,574,384 B, the app executable 1,132,432 B,
and the bundle is still 1,120 KiB.