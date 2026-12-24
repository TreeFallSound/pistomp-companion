# Changelog
Notable user visible changes to this project will be documented in this file.

The format is based on [Keep a Changelog](http://keepachangelog.com/en/1.0.0/)
and this project adheres to [Semantic Versioning](http://semver.org/spec/v2.0.0.html).

## [Unreleased]
### Changed
- **Breaking:** the input channels of the pi-Stomp device are swapped. Inputs 1–2 are now Wet L / Wet R (the pi-Stomp output), and inputs 3–4 are Dry L / Dry R (the pi-Stomp input). A 2-channel application, such as Audacity, now records the processed signal. An existing DAW project that records inputs 3–4 as its wet track now records the dry guitar: move those tracks to inputs 1–2. The pi side is unchanged.
- The channel names in the DAW are now Wet L, Wet R, Dry L, Dry R (before: In1, In2, ModOut1, ModOut2).
- A manual `jack_disconnect` of a default connection now stays in place. Before, the daemon connected it again immediately. The default connections come back when the pi-Stomp connects again (replug, reboot) or when you select Reset Audio Connections.
- The Companion no longer tries to restart the pi-Stomp's audio service while all of the pi-Stomp's ports are present. A restart could not change anything in that state.
- Protocol 14. Install the whole package, so that the driver, the daemon and the app agree.

### Added
- **Routing** submenu in the Companion menu. It shows which pi-Stomp signal each channel pair carries, and marks a pair "changed" when its connections are not the default.
- **Reset Audio Connections** in the Routing submenu. It puts the default connections back. It is available only when the connections are not the default. It does not restart the audio, so the DAW keeps the device.
- `jackbridge-ctl rewire`: the same reset from a terminal.
- `just shm` prints `wiringDeviation` and `slavePortsPresent`.

## [v0.0.1-testing] - 2026-09-05
### Added
- First testing pre-release of PiStomp Companion: the menu-bar app, the JackBridge HAL driver and daemon, and the pi-Stomp debs (requires pi-Stomp v3.3.1 or later).

## [v0.2.0] - 2026-06-28
Released as JackBridge, before the rename to PiStomp Companion. [Release page](https://github.com/sastraxi/JackRouter/releases/tag/v0.2.0).

First release with the netJACK2 multicast-interface pin. Required for the direct-cable pi-Stomp setup. Install `jack2-1.9.22+sastraxi.5.pkg` first, then `JackBridge-0.2.0.pkg`.

### Added
- jack2 fork (on top of v1.9.22, with a WAF backport from 1.9.23): netadapter PI-controller integrator reset on ringbuffer reset (`3a2f2488`); `IP_ADD_MEMBERSHIP` / `IP_BOUND_IF` pin on the master's multicast join via `JACK_NETJACK_MULTICAST_IF` (`719d833a`); the same pin on the slave's multicast `sendto()` (`b3bfc408`).
- `jb-is-wifi-iface`: one source of truth for Wi-Fi classification, used by `jb-detect-net-iface` and the route watcher.
- `jack-rebuild-mac.sh`: rebuild jack2 from the fork and install it over `/usr/local`.
- `build-pkg.sh`: `ARCHS` environment variable for a single-architecture build.

### Changed
- `jackd-launch` reads `JACK_NETJACK_MULTICAST_IF` from `/var/run/jackbridge-route.iface`.
- The route watcher manages the two LaunchAgents itself (bootout and disable on disconnect, enable and bootstrap on wired), instead of `KeepAlive` + `PathState`.
- LaunchAgent plists: `KeepAlive=true`, `ThrottleInterval=2`, `WatchPaths` on `config.plist`, no `RunAtLoad`.

### Fixed
- `jackbridge-pi-up` used a hardcoded `eth0` on boards with more than one wired NIC. It now reads `/run/jackbridge.iface`, then `$JACKBRIDGE_IFACE`, then `eth0`.
- `jackbridge-pi-down` stops every `netadapter*` client, so stale instances from failed runs do not accumulate and stall the audio thread.
- Discovery timed out on a Mac with both Wi-Fi and a direct-cable NIC (upstream `INADDR_ANY` behaviour).

### Known issues
- Apple Silicon (`arm64`) only.
- Unsigned and not notarized: right-click > Open the `.pkg` the first time.

## v0.1.x and earlier
The `madhatter68/JackRouter` upstream, with no jack2 fork. Discovery worked over Wi-Fi, and only on a Mac with one NIC. The direct-cable pi-Stomp setup starts at v0.2.0.

[Unreleased]: https://github.com/TreeFallSound/pistomp-companion/compare/v0.0.1-testing...HEAD
[v0.0.1-testing]: https://github.com/TreeFallSound/pistomp-companion/releases/tag/v0.0.1-testing
[v0.2.0]: https://github.com/sastraxi/JackRouter/releases/tag/v0.2.0
