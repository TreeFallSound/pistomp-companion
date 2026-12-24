# PiStomp Companion — Development Guide

PiStomp Companion is the macOS front end for the JackBridge audio engine.
The app shows status and controls. JackBridge supplies the virtual 4-in /
2-out CoreAudio device and the JACK bridge.

Use this file to work on the code. For users, `README.md`. For the design,
`docs/architecture.md`. For the rules that will surprise you,
`docs/idiosyncrasies.md`.

---

## 1. Build and run (most common tasks)

The command runner is [`just`](https://just.systems). Install it with
`brew install just`. Run `just --list` to see every command.

### The shape of the justfile

Recipes come in four layers. **Each layer does only its own job.**

| Layer | Does | Recipes |
|-------|------|---------|
| build | Compiles into the build tree. Touches nothing else. | `driver`, `daemon`, `engine`, `app` |
| install | Copies into system paths. Needs sudo. | `install-engine`, `install-scripts`, `install` |
| control | Acts on the running stack. | `restart`, `unlink-shm`, `status`, `logs`, `device-name` |
| loop | What you actually type. Composes the layers. | `reload`, `reload-all`, `reload-scripts`, `rmshm` |

One rule makes them composable:

> **install never restarts, and control never installs.**

Chain as many installs as you like, then restart exactly once. Never chain
two recipes that each restart — and not just for speed. See below.

### The one ordering constraint

    install  →  unlink-shm  →  restart

Always in that order. The HAL driver creates the `/JackBridge` shm region in
`_HW_Open`, and `_HW_Open` runs only when coreaudiod loads the plug-in. So the
unlink must land *after* the new binaries are in place and *before* the
restart that loads them.

Unlink after the restart instead and the name stays gone: nothing recreates
it, and `JackBridged` crash-loops on ENOENT until the next coreaudiod bounce.
This is also why chaining two restarting recipes is harmful — the second
`killall coreaudiod` lands after the region was rebuilt.

`restart` itself has two non-obvious steps for the same reason. It kills the
plug-in's host process (`Core Audio Driver (JackBridgePlugIn.driver)`), which
survives a coreaudiod bounce on its own, and it runs `system_profiler
SPAudioDataType` to force a device enumeration — coreaudiod respawns lazily
and will not load HAL plug-ins until something asks for a device.

### The loops

**Engine.** Edit C++ in `jackbridge/`, or any shell helper, then:

```sh
just reload       # build → install → unlink-shm → restart
```

Needs sudo for the copies and the `coreaudiod` kill. Verify with
`just device-name` and `just logs`.

**Shell helpers only.** The helpers in `jackbridge/installer/` ship only in
the `.pkg`, so changing one otherwise costs a full `just pkg-install` — four
xcodebuild runs, one of them a `clean build`, to deliver a text file. Instead:

```sh
just reload-scripts   # install-scripts → restart, no Xcode at all
```

It syntax-checks every helper with `sh -n` before overwriting anything: these
run under launchd, where a syntax error surfaces as a service that will not
stay up rather than as a parse error you can read.

**App.** Edit Swift in `app/`, then:

```sh
just app-restart          # kill the running app, rebuild Debug, relaunch
just app-restart Release  # any xcodebuild configuration
```

This wraps `./app-restart.sh`: `pkill` the old copy, rebuild, relaunch
detached through launchd. Build output is quiet on success and full on
failure; on failure there is no running app, never the old binary pretending
to be new.

**Everything.** `just reload-all` is `reload` plus the app, with the app
quit first (through AppleScript, so `applicationShouldTerminate` runs
`jackbridge-ctl stop`) and relaunched last.

### Individual pieces

```sh
just driver          # HAL driver only
just daemon          # daemon only
just app             # app only, no launch
just install         # install engine + helpers, no restart
just restart         # bounce the stack, no build, no install
just unlink-shm      # drop the shm region, no restart
just run-app         # build the app and open the build-tree copy
```

### Observe and recover

```sh
just device-name  # the CoreAudio device entry (name, channels, transport)
just status       # LaunchAgent health
just shm          # the shm control fields, raw (read-only, safe while live)
just watch        # shm + the pi's status, polled side by side (tuning loop)
just logs         # os_log stream, subsystem com.treefallsound.companion
just rmshm        # unlink-shm + restart (after a protocol bump)
```

`just shm` is the one to reach for when the link is up, the ports are wired,
and there is still silence. `status` and the menu bar both render an
*interpretation* of the shm state as a single colour; `shm` prints the values
they are interpreting — `driverStatus`, `syncMode`, the daemon heartbeat,
`slavePortsConnected`, the fault bits. A stack that looks entirely healthy and
is silent is usually one field disagreeing with another, and this is how you
see which. Note `syncMode`: it is 1, meaning the daemon owns the timeline and
the driver's `gDevice_*` anchor globals are dead code on that path.

It also prints `healthDeltaMax` and `healthSnaps` — the daemon's last timeline
window — and the netadapter pair with the one-way latency it produces. Check
the two health fields before and after any measurement: a diverged timeline
reports `STARTED`, no fault, a live heartbeat and 6 of 6 ports while the audio
is noise, and it silently voids whatever you were measuring.

`just watch` is `shm` on a timer with `jackbridge-ctl pi-status` beside it, and
it is the one to run while tuning `NetLatency`/`NetRing`. Both panes are needed
because the coupled failure is one-sided: a pair whose cushion overruns
(`NET_RING / 2` must exceed `NET_LATENCY * period`) xruns the *pi* while every
Mac-side field stays perfect, which reads as "the change did nothing" rather
than as a new fault. Read `netLatencyCycles`, `netRingFrames` and
`oneWayLatency` in the top pane against `xruns_1m` in the bottom one.

The pi is polled in a background job and its pane is stamped with the age of
the reading, because an unreachable pi costs ssh ~15 s to give up —
`ConnectTimeout` is per address and `pistomp.local` resolves to several — and
the Mac fields move at audio rate. A stale pi pane is a reading; a frozen Mac
pane is a broken tool.

`just logs` is the wrong instrument for this. It reports *transitions* —
attach, re-anchor, fault — and never the current value of anything, so a stack
that is quietly diverged looks identical to one that is holding.

This section says which command to run. **`docs/DEBUGGING.md` says how to read
what it prints** — every `just shm` field with its healthy value, the cadence
counters, the arithmetic that turns a counter delta into a duty cycle, and a
symptom index. Read it before you interpret a number, and especially before
you report one: the cadence counters are monotonic totals, so a raw value is
meaningless without a window and without the N/P ratio beside it.

### What the loops do *not* cover

The `.pkg` generates or templates four things, and no loop recipe touches
them, because a raw copy would write the wrong content:

- `jack-prefix` and `config.plist` — stamped with `JACK_PREFIX` at package time
- the two LaunchAgent plists and the LaunchDaemon plist — they carry a
  per-user path

Change any of those and you need `just pkg-install`.

---

## 2. Repo layout

```
app/                  menu-bar app and Xcode project
jackbridge/
  daemon/             JACK client + shm publisher
  driver/             AudioServerPlugIn HAL bundle + Xcode project
  installer/          build-pkg.sh, LaunchAgents, helpers, postinstall
  pi/                 systemd service + helpers for the pi side
  shared/             JackBridge.h IPC contract and logging
  tools/              jackbridge-ctl, rmshm.c
docs/                 architecture, setup, idiosyncrasies, spike results
```

Source of truth: `jackbridge/daemon/`,
`jackbridge/driver/JackBridge/Plug-In/`, `jackbridge/shared/`.

For a guided read: `docs/codebase-tour.md`.

---

## 3. Release builds

`just reload` copies binaries and helpers directly. For a real installer:

```sh
just pkg            # build the .pkg (unsigned local build by default)
just pkg-install    # build and install the .pkg (sudo)
```

Signing and notarization gate on `SIGN_APP_IDENTITY`,
`SIGN_INSTALLER_IDENTITY`, and `NOTARY_PROFILE`. Unset means an unsigned
local build.

### jack2 fork (machine prerequisite)

The engine builds against, and at run time dynamically loads, the
[`TreefallSound/jack2`](https://github.com/TreefallSound/jack2) fork — not
upstream `jackaudio/jack2`. The fork carries the netJACK2 slave reaping fix
(dead slave no longer freezes the audio thread permanently), the KillMaster
use-after-free fix, slave-name deduplication, and the multicast interface
pin. Without them, a pi-Stomp restart or unplug leaves the engine stuck:
each `_HW_GetZeroTimeStamp` waits for the netadapter that no longer exists.

The fork's `build-macos-pkg.sh` installs to `/usr/local` as
`libjack.{dylib,0.1.0.dylib}`. The daemon (`JackBridged`) links there (see
`otool -L`). The HAL driver does not — it is pure CoreAudio.

#### Verifying the installed fork — `just jack-verify`

**Never judge what is installed by file timestamps, and never compare a
binary's mtime against a git commit date.** You build before you commit, so
an artifact that is *older* than the commit is the normal, correct case. This
reasoning produced a confidently wrong "the rebuild never landed" diagnosis
that sent a working machine chasing a non-existent install problem.

Check for the code itself instead:

```sh
just jack-verify     # marker strings + mtimes for the artifacts that matter
```

netJACK2 lives in jackd's **loadable internal clients**, not in `jackd` and
not (for the master) in `libjackserver`. Grepping the wrong file is the
second half of the same mistake:

| Artifact | Source | Carries |
|----------|--------|---------|
| `/usr/local/lib/jack/netmanager.so` | `common/JackNetManager.cpp` | **master**: egress pin, ifindex latch, master dedupe/reaping |
| `/usr/local/lib/jack/netadapter.so` | `common/JackNetAdapter.cpp` | **slave**: reads `JACK_NETJACK_MULTICAST_IF` (runs on the pi, not the Mac) |
| `libjackserver.dylib`, `libjacknet.dylib` | `posix/JackNetUnixSocket.cpp` | socket layer: `SetMulticastIF`, `JoinMCastGroup` |
| `/usr/local/bin/jackd` | — | none of it. Its date proves nothing. |

With `JACK_NETJACK_MULTICAST_IF` set (jackd-launch always sets it), the master
pin takes the env branch and logs **nothing** on success — it logs only on
failure. Silence in the log is the healthy case, not evidence of no pin.

To install the fork on this machine from a side-by-side clone:

```sh
./jack-rebuild-mac.sh    # sudo; bounces the engine
```

The script warns if the fork's working tree is dirty, then builds the current
working tree including uncommitted changes.

For a bundled-jackd layout override at package time:

```sh
just --set jack_prefix /opt/homebrew engine
```

Why the fork exists and how to vendor it: `docs/vendor-jack2.md`.
How to ship a release: `docs/releases.md`.

---

## 4. Architecture in 30 seconds

```
JACK process callback                CoreAudio IO proc
        │                                    │
        ▼                                    ▼
   daemon writes/reads ──── shm ────► driver memcpy in/out
        │                                    │
        ▼                                    ▼
   jackd / netJACK2                  DAW / system audio
```

Two processes, one POSIX shared-memory region (`/JackBridge`), two ring
buffers. Both run in the same CoreAudio host-clock domain. netJACK2 does the
Pi↔Mac clock crossing. There is no SRC in JackBridge.

Full design and constraints: `docs/architecture.md`.

### The rules you must not break

1. **Bump `JACKBRIDGE_PROTOCOL_VERSION` on every shm layout change.** The
   handshake refuses to attach on mismatch, forcing a clean rebuild on both
   sides. The contract header is `jackbridge/shared/JackBridge.h`.
2. **No allocation, syscalls, logging, or locks in the audio paths.** The
   HAL IO proc and the daemon's JACK process callback do ring-buffer memcpy
   only. This is a realtime constraint.
3. **No SRC in JackBridge.** Both sides share the CoreAudio clock; netJACK2
   handles the cross-clock resampling. This is load-bearing.
4. **Fail loud, not silent.** Refuse to attach on protocol mismatch; refuse
   the wrong jackd backend; exit on a bad `jack_client_open`.
5. **shm sync uses `std::atomic<uint64_t>` with explicit acquire/release.**
   `static_assert`s pin size, alignment, and `is_always_lock_free`. Do not
   reintroduce `volatile`-as-synchronization.

6. **Every shm control field has exactly one writer.** The ownership table
   is at the top of `jackbridge/shared/JackBridge.h`. Writing another
   component's state field is how you get a stack that looks entirely
   healthy — link up, ports wired, packets flowing — and is silent: the
   daemon wrote `driverStatus = INIT` on its way out, and since only
   `_HW_StartIO` ever writes `STARTED` back, its own replacement then took
   the "driver isn't working" early return forever. To signal across the
   boundary, add a request field owned by the sender.

The full list with file/line citations: `docs/idiosyncrasies.md`.
Why the clock-domain rule holds: `docs/CLOCK_WARS.md` and `docs/architecture.md`.

---

## 4b. Who is asking — recovery has two audiences

Every recovery path in this repo exists at two altitudes, and answering at
the wrong one is worse than useless. Decide which question is being asked
before answering it.

**"What does a user do?"** — the answer is the menu bar, and nothing else.
End users have a cable, a pedal, and the Companion's menu. They do not have
a terminal, do not have `just`, do not have ssh to the pi, and have never
heard of netmanager, jackd, or shm. The only recovery verbs that exist for
them are:

| Symptom | User action |
|---------|-------------|
| Ports don't come back after a replug | Nothing — it should self-heal. Wait ~5 s. |
| Pedal turned on (or rebooted) after the Mac | Nothing — the Companion re-asks the pi. Wait ~10 s. |
| Still not green | **Restart JackBridge** |
| DAW silent after any of the above | Re-select the device in the DAW |

That last row is currently unavoidable: a stack bounce flips
`DeviceIsAlive` → 0, and a host that released the device does not re-acquire
it. A cable replug no longer bounces the stack, so it should not reach that
row at all — jackd, the daemon and the master all survive one
(`docs/idiosyncrasies.md`, "Replug recovery on the Mac"). Everything else in that table is a bug if a user ever has to do it after
a plain cable replug — the fork's self-healing is supposed to cover exactly
that. Fix it; do not write it up as a workaround.

Row 2 is `PiSlaveHealer` (`app/PiStompCompanion/PiSlaveHealer.swift`).
**The Mac is the source of truth for the pi's slave, always.** The pi's unit is
not enabled at boot and nothing on the pi starts it; `jackbridge-ctl start`
does, best-effort — and best-effort means it is allowed to silently skip an
unreachable pi, which is why a pedal switched on after the Mac used to sit
yellow forever. The healer makes that skip temporary: stack up, pi reachable,
`slavePortsConnected == 0` for 10 s → `jackbridge-ctl pi-start`, with backoff.
A live daemon heartbeat *is* the intent, so there is no separate flag to keep
in sync, and `stop` ends healing by definition.

`pi-start` is narrow on purpose — `systemctl start` over ssh, nothing else.
Never heal by kicking the agents: that flips `DeviceIsAlive` → 0 and bills the
user the device re-select in row 4 for a repair they never asked for.

**"What do I run to debug this?"** — that is the maintainer altitude:
`just`, `jackbridge-ctl`, ssh, the logs. Use it freely *here*, and never in
an answer about what a user should do.

The pi's ssh login is **`pistomp@pistomp.local`** — key-based, `BatchMode`
works. `cam@` does not exist; it fails with `Permission denied (publickey)`,
which reads like a missing key rather than a wrong user and will send you
chasing the wrong thing. `PI_USER` in `jackbridge/tools/jackbridge-ctl` is
the source of truth; `JACKBRIDGE_PI_HOST` overrides the host.
The systemd unit on the pi is `pi-stomp-jackbridge.service` (system, not
`--user`, so its journal needs `sudo journalctl -u`).

### The pi's tuning lives on the Mac

**The pi holds no setting of its own.** Every parameter that changes timing is
a key in `config.plist` on the Mac; `jackbridge-ctl` writes
`/etc/default/jackbridge` on the pi over ssh before each `systemctl start`
(`push_pi_config`, called from `start` and from `pi-start`), the unit reads it
with `EnvironmentFile=-`, and `jackbridge-pi-up` / `jackbridge-napi-rt` apply
it. A reimage of the pi therefore costs no configuration, and a measurement is
repeatable because the configuration is one file on one machine.

Do not hand-edit `/etc/default/jackbridge`. The next start overwrites it, and
a value that disappears when audio restarts is worse than no value.

| config.plist key | Variable | Applies | Default |
|------------------|----------|---------|---------|
| `NetLatency` | `JACKBRIDGE_NET_LATENCY` | netadapter `-l`, cycles of loop cushion | empty: automatic, `G/2/P - 1` (7 at P=64, 3 at P=128) |
| `NetRing` | `JACKBRIDGE_NET_RING` | netadapter `-g`, slip-ring frames | 1024 |
| `NetRtNapi` | `JACKBRIDGE_RT_NAPI` | `chrt -f` on `napi/$IFACE-*` | 72 |
| `NetRtIrq` | `JACKBRIDGE_RT_IRQ` | `chrt -f` on the eth interrupt thread | 73 |
| `NetCpuNet` | `JACKBRIDGE_CPU_NET` | `taskset` for NAPI + `smp_affinity_list` for the interrupt | empty |
| `NetCpuDsp` | `JACKBRIDGE_CPU_DSP` | `taskset` for mod-host | empty |
| `NetGovernor` | `JACKBRIDGE_GOVERNOR` | `scaling_governor` | empty |
| `NetQdisc` | `JACKBRIDGE_QDISC` | `tc qdisc replace` | empty |
| `NetEEE` | `JACKBRIDGE_EEE` | `ethtool --set-eee` | empty |
| `NetNicRing` | `JACKBRIDGE_NIC_RING` | `ethtool -G rx tx` | empty |
| `NetNicOffload` | `JACKBRIDGE_NIC_OFFLOAD` | `ethtool -K gro lro` | empty |

Empty means *do not touch that setting on the pi* — not "apply a default". A
value we never write is one a measurement does not have to account for. The
numeric defaults were the pi's pre-existing behaviour, so adopting this
mechanism changed no timing. `NetRtNapi` and `NetRtIrq` are the exception: they
were 60/50 for that reason and are now 72/73, which lifts the packet path above
the plugin graph. The rationale, and why both stay below jackd's 75, is in
Step 3 of `jackbridge/pi/bin/jackbridge-napi-rt`.

The user-facing path is the Settings window's **Pi tuning** section, then
Apply. The maintainer path is the same file plus:

    jackbridge-ctl restart                          # push + restart both ends
    .../jackbridge/jackbridge-pi-status             # xruns_1m must be 0

**They are coupled: `NET_RING / 2` must exceed `NET_LATENCY * period`.** The
resampler drives ring occupancy toward the midpoint, so cushion beyond it
overruns — `-l 6 -g 512` xruns the *pi* at ~2/s while every Mac-side metric
stays clean, which reads as "the fix did nothing" rather than as a new fault.
`jackbridge-pi-up` warns to the journal when the inequality fails.

Too small is the other failure: `-l 2` is 2.67 ms against a measured 7.5 ms
worst-case cable RTT (a USB NIC), which xruns the *Mac* — that is the crackle,
not the workgroup or the HAL. Each cycle costs monitoring latency, so use the
smallest pair that holds zero on both sides.

The advertised latency follows the pair automatically (protocol 10): the
daemon reads `NetLatency`/`NetRing` from `config.plist` and publishes them into
shm, and the HAL computes `kAudioDevicePropertyLatency` from the published
values. `jb_auto_net_latency_cycles()` and `JB_NETADAPTER_RING_FRAMES` in
`jackbridge/shared/JackBridge.h` are now only the fallback for a region no
daemon has attached to yet. `jackbridge-pi-up` has a copy of the automatic
formula: change both.
`just shm` prints the published pair and the one-way figure they produce.

Never name an internal shell function (`pi_service`, `bootstrap_agent`,
`wired_iface`) as though it were a thing anyone can invoke. They are private
to their scripts. `jackbridge-ctl` subcommands and `just` recipes are real
commands; the functions inside them are not.

## 5. Logging and diagnostics

Both engine targets log through `jackbridge/shared/jb_log.hpp` → `os_log`,
subsystem `com.treefallsound.companion`, categories `daemon` / `driver` /
`shm` / `jack`.

```sh
just logs
```

Use format-string literals only. Use `%{public}s` for caller-supplied
strings.

### Reading past logs — two traps

`just logs` streams from now. To read a session that already happened you
need `log show`, and both of these will otherwise waste your time:

```sh
/usr/bin/log show --last 20m --info --debug \
  --predicate 'subsystem == "com.treefallsound.companion" AND category == "driver"' \
  --style compact
```

- **`/usr/bin/log`, not `log`.** zsh has a `log` builtin. Calling the bare
  name gives `(eval):log:1: too many arguments`, which reads like a quoting
  mistake in your predicate rather than the wrong program.
- **`--info --debug`, always.** Every health line is `JB_LOG_INFO`, and
  `log show` drops info- and debug-level messages by default. Without the
  flags you get an empty result from a system that is logging normally, and
  an empty result is indistinguishable from a stack that never started.

### The driver health line

One line every 5 s, category `driver`, from the plug-in host process
(`Core Audio Driver (JackBridgePlugIn.driver)`), so it appears under
`com.apple.audio.Core-Audio-Driver-Service.helper`, not under `JackBridged`.

```
health cycles=3750 maxBurst=64 nearMiss=0 leadJitter=3850 daemonXruns=0 \
       starveBlocks=0 starveFrames=0 lead=192 recvLag=-192
```

| Field | Healthy | What a bad value means |
|-------|---------|------------------------|
| `cycles` | `f_s * 5 / N`, exactly, every window | Below it, the IO proc missed wakes. 3750 at N=64/48k. |
| `maxBurst` | `== N` | Above `N`, CoreAudio bunched. **It is the largest IO block in the window, not a stall depth.** J must cover the excess. |
| `nearMiss` | 0 | Cycles that came within 16 frames of the deadline. |
| `leadJitter` | ~1 frame per cycle | Σ abs(lead − nominal). Divide by `cycles` before you read it. |
| `daemonXruns` | 0 | Δ over the window. Derivative of a netmanager stall — see §4b before you blame the daemon. |
| `starveBlocks` | 0 | Capture blocks read before the daemon finished writing them. |
| `starveFrames` | 0 | Stale frames delivered to the DAW. **Non-zero means a take is suspect.** |
| `lead` | `block + JitterFrames` | Send-side occupancy. `block` is `max(N,P)`. Collapsing toward 0 is the starvation that `starve*` then records. |
| `recvLag` | `-(block + JitterFrames)` | Recv-side occupancy, same rule with the sign reversed. |

`lead` and `recvLag` are the **stocks**; everything else on the line is a
transition. A boundary holding with no margin and one holding comfortably
look identical in the transition counters and differ plainly in these two.
`just shm` prints the same pair as `sendLead`/`recvLag`, but it reads the
fields sequentially from another process, so its figures can skew by a
cycle. The driver's own numbers cannot. **Prefer the health line when the
two disagree.**

The daemon's own 5 s line is category `shm`. Both are `JB_LOG_INFO`, so both
need the flags above.

The menu-bar "Network Diagnostics…" collects probes into
`~/Library/Logs/JackBridge/`. Run it when the pi does not connect, and attach
the log to bug reports.

### The pi side

The pi's helpers have no `os_log`. They write to stderr, and systemd routes
stderr to the unit's journal. The unit is a system unit, so its journal needs
`sudo`:

```sh
ssh pistomp@pistomp.local 'sudo journalctl -u pi-stomp-jackbridge.service -n 200'
ssh pistomp@pistomp.local 'sudo journalctl -u pi-stomp-jackbridge.service -f'
```

Every helper prefixes its own name: `jackbridge-pi-up:`, `jackbridge-pi-down:`,
`jackbridge-napi-rt:`, `jackbridge-unpin-route:`, `jackbridge-xrun-watcher:`.
Grep the prefix to isolate one stage. Keep this format when you add a line.

`jackbridge-pi-up` logs the decisions of the start path, not its steps: the
interface and the source that chose it, each stale netadapter client it
unloads, the resolved `-l`/`-g` pair, the exact `jack_load` arguments, and the
result of all six connections. Two of those lines matter more than the rest:

- **A clamp warning.** The pi rewrites a `NetLatency` or `NetRing` value that
  is not a positive integer, and it caps `NetLatency` at 30. The Mac owns the
  pair, so a silent rewrite is a value the operator sets on one machine and
  can observe on neither. Every rewrite now says so.
- **A wiring warning.** Each `jack_connect` reports its result. A failed edge
  is invisible in `ports_wired`, because netadapter registers the ports
  whether or not anything connects to them — so the old silent `|| true` gave
  exactly the "6 of 6 ports, link up, and silence" shape with no evidence.

`jackbridge-xrun-watcher` logs a one-line summary for each minute that carried
xruns, and one line per netadapter link restart. It never logs per event: a
previous version wrote per xrun, pegged a core, starved jackd, and amplified
the rate it was measuring. Keep that rule when you add to it.

### The packet-path line

Beside the xrun summary, the watcher samples the packet path once a minute and
prints it only for a minute that went wrong — xruns, or a scheduling gap in its
own loop:

```
packet path: stall 1.0s napi 4% irq 45231 rx 45180 drop 0 err 0 fifo 0 dsp 210% \
             | quiet median over 10m: napi 3% irq 45012 rx 44980 dsp 208%
```

Everything left of the bar is the faulted minute; everything right of it is the
median of the last ten quiet minutes. **Never read the left half alone.** These
are rates on a machine whose normal rate you do not know by heart, and 45231
interrupts in a minute is either idle or a flood depending only on what the
other ten minutes did.

Read `stall` first. It is the gap between iterations of the watcher's own 1 Hz
loop, so it answers a different question from every other field: not "what ran"
but "was anything scheduled at all". It exists because the 20 s graph freeze of
2026-09-06 could not be attributed from the evidence that existed at the time.

| Shape | Reading |
|-------|---------|
| `napi`, `irq`, `rx` all far above the median | An RX flood. The packet path is doing real work and winning. |
| every counter at its median, `stall` seconds | Nothing ran. Look outside the scheduler — the firmware mailbox timed out in the 2026-09-06 window. |
| counters flat, `stall` ~1.0 s, `dsp` collapsed | RT contention. The graph was runnable and did not get a core. |

`dsp` is mod-host's whole thread pool, so it exceeds 100% on a healthy pi — the
figure to compare is against its own median, not against 100.

`napi n/a` means threaded NAPI is off or the kthreads were recreated inside the
window; it is not zero. A field that could not be read never prints as 0.

---

## 6. Platform constraints

- **Apple Silicon only.** The released packages and the default `just`
  builds are arm64. The jack2 fork does not yet build an x86_64 `libjack`,
  so the engine cannot link Intel. Revisit only if a user needs it.
- **Codesigning.** The driver and daemon run with the hardened runtime. The
  daemon carries `com.apple.security.cs.disable-library-validation` in
  `jackbridge/daemon/daemon.entitlements` to `dlopen` libjack.
- **Install paths.** Driver:
  `/Library/Audio/Plug-Ins/HAL/JackBridgePlugIn.driver`. Daemon and helpers:
  `/Library/Application Support/JackBridge/`. Postinstall restarts
  `coreaudiod` and bootstraps the services into the active GUI session.

Codesigning and notarization detail: `docs/macos-setup.md`.

---

## 7. Where to look next

Read these when you touch the matching area, not before:

| Topic | File |
|-------|------|
| Reading the diagnostics, field by field | `docs/DEBUGGING.md` |
| Architecture and clock domains | `docs/architecture.md` |
| Latency math and tunables | `docs/LATENCY-MODEL.md` |
| Jitter and crackle | `docs/JITTER.md` |
| Why one clock, the four options | `docs/CLOCK_WARS.md` |
| Surprising behaviors, with citations | `docs/idiosyncrasies.md` |
| Install, config, post-install | `docs/macos-setup.md` |
| The pi side | `docs/pi-stomp.md` |
| The jack2 fork | `docs/vendor-jack2.md` |
| Shipping a release | `docs/releases.md` |
| Release notes (add to `[Unreleased]` with each change) | `CHANGELOG.md` |
| Walkthrough of the source tree | `docs/codebase-tour.md` |
| Mac-authoritative tuning (plan) | `docs/plan-tuning.md` |
| Free-running read cursor (plan) | `docs/plan-free-running-cursor.md` |
