# PiStomp Companion dev loops. `just --list` to see everything.
#
# ── How this file is organised ────────────────────────────────────────────────
#
# Recipes come in four layers, and each layer does only its own job:
#
#   build    compiles into the build tree. Touches nothing outside it.
#   install  copies build output into system paths. Needs sudo. Never restarts.
#   control  restarts, drops the shm region, reports health. Never installs.
#   loop     what you actually type. Composes the three layers above.
#
# One rule keeps them composable:
#
#   install never restarts, control never installs.
#
# That is what lets you chain any number of installs and then restart exactly
# once. Two recipes that each restart cannot be chained — see the ordering
# constraint below for why the second restart is actively harmful.
#
# ── The one ordering constraint ───────────────────────────────────────────────
#
#   install  →  unlink-shm  →  restart
#
# Always in that order. The HAL driver creates the /JackBridge shm region in
# _HW_Open, and _HW_Open runs only when coreaudiod loads the plug-in. So the
# unlink has to land after the new binaries are in place and before the
# restart that loads them. Unlink *after* the restart and the name stays gone:
# nothing recreates it, and JackBridged crash-loops on ENOENT until the next
# coreaudiod bounce.
#
# ── Two loops ─────────────────────────────────────────────────────────────────
#
#   inner  `just reload`        edit C++ or a helper → swap → bounce
#   outer  `just pkg-install`   the authoritative install path, sudo
#
# The engine installs to system paths and is a coreaudiod plug-in, so any
# recipe touching /Library needs sudo. The app is a normal binary — run it
# from the build tree, no install.

version        := "0.3.0"
pi             := env_var_or_default("JACKBRIDGE_PI", "pistomp@pistomp.local")
jack_prefix    := env_var_or_default("JACK_PREFIX", "/usr/local")
archs          := "arm64"
proj           := "jackbridge/driver/JackBridgePlugIn.xcodeproj"
engine_out     := "jackbridge/driver/build/Release"
app_out        := "app/build/Release"
sys_support    := "/Library/Application Support/JackBridge"
sys_hal        := "/Library/Audio/Plug-Ins/HAL"
gui            := "gui/" + `id -u`
pkg            := "jackbridge/installer/build/PiStompCompanion-" + version + ".pkg"

# Default: rebuild the engine and bounce it live.
default: reload

# ── build ─────────────────────────────────────────────────────────────────────
# Compile only. No sudo, no system paths, no services touched.

# Build the HAL driver target only.
driver:
    xcodebuild -project {{proj}} -target JackBridgePlugIn -configuration Release \
        ARCHS={{archs}} ONLY_ACTIVE_ARCH=NO "JACK_PREFIX={{jack_prefix}}" | tail -3

# Build the daemon target only.
daemon:
    xcodebuild -project {{proj}} -target JackBridged -configuration Release \
        ARCHS={{archs}} ONLY_ACTIVE_ARCH=NO "JACK_PREFIX={{jack_prefix}}" | tail -3

# Build both engine targets plus jb-rmshm.
engine: driver daemon
    clang -O2 -o "{{engine_out}}/jb-rmshm" jackbridge/tools/rmshm.c
    @echo "engine built → {{engine_out}}"

# Fail if the app's protocol constant has drifted from the C++ contract.
#
# ShmReader.swift hard-codes both the protocol version and every field offset,
# because the Swift app cannot include JackBridge.h. That constant is a
# deliberate tripwire: it exists so a layout change cannot slip past the app
# and be read at stale offsets. But nothing enforced it, so a bump to the
# header alone left the app quietly expecting the old protocol and painting the
# menu bar red -- with the engine perfectly healthy and `just reload-all`
# reporting success, which sends you looking at the install rather than at the
# app.
#
# This does NOT sync the two. Syncing would defeat the tripwire: the point is
# that a human re-checks the hand-copied offsets against JB_OFF_* before
# changing the number.
protocol-check:
    #!/usr/bin/env bash
    set -euo pipefail
    hdr=$(sed -n 's/^#define JACKBRIDGE_PROTOCOL_VERSION[[:space:]]*\([0-9][0-9]*\).*/\1/p' \
          jackbridge/shared/JackBridge.h | head -1)
    swift=$(sed -n 's/.*expectedProtocolVersion: UInt64 = \([0-9][0-9]*\).*/\1/p' \
            app/PiStompCompanion/ShmReader.swift | head -1)
    if [ -z "$hdr" ] || [ -z "$swift" ]; then
        echo "protocol-check: could not read one of the two constants" >&2
        echo "  header=${hdr:-<not found>} swift=${swift:-<not found>}" >&2
        exit 1
    fi
    if [ "$hdr" != "$swift" ]; then
        echo "protocol-check: PROTOCOL VERSION MISMATCH" >&2
        echo "  jackbridge/shared/JackBridge.h      JACKBRIDGE_PROTOCOL_VERSION = $hdr" >&2
        echo "  app/PiStompCompanion/ShmReader.swift expectedProtocolVersion    = $swift" >&2
        echo "" >&2
        echo "  The app would attach to a protocol-$hdr region expecting $swift and go red." >&2
        echo "  Re-verify every field(0x...) literal in ShmReader.swift against the" >&2
        echo "  JB_OFF_* defines in JackBridge.h, THEN set expectedProtocolVersion = $hdr." >&2
        exit 1
    fi
    echo "protocol-check: both sides agree on protocol $hdr"

# Test that the pi xrun watcher reads both jack2 log formats.
test-watcher:
    python3 "{{justfile_directory()}}/jackbridge/pi/xrun_watcher_test.py"

# Unit test the ring-projector math (cursor, target, error, resync window).
# Pure C++, no JACK, no shm, no Xcode — runs anywhere the daemon compiles.
test-projector:
    clang++ -O2 -Wall -Werror -o "{{justfile_directory()}}/build/RingProjector_test" \
        jackbridge/daemon/RingProjector_test.cpp
    "{{justfile_directory()}}/build/RingProjector_test"

# Build the menu-bar app (no install; it reads shm live).
app: protocol-check
    xcodebuild -project app/PiStompCompanion.xcodeproj -target PiStompCompanion \
        -configuration Release ARCHS={{archs}} ONLY_ACTIVE_ARCH=NO | tail -3
    @echo "app built → {{app_out}}/PiStompCompanion.app"

# ── install ───────────────────────────────────────────────────────────────────
# Copy into system paths. sudo. None of these restart anything — that is what
# makes them safe to chain. Follow with `just restart` (or use a loop recipe).

# Copy the built driver, daemon and jb-rmshm into place. No restart.
#
# Replace the inode; never write through it. `cp` onto an existing Mach-O
# overwrites the file's contents in place and keeps the inode, and when that
# inode is still mapped by the running plug-in host the kernel's cached
# code-signing mtime for the vnode goes stale against the new file mtime.
# Every page then fails validation:
#
#   CODE SIGNING: rejecting invalid page ... (cs_mtime:… != mtime:…) tainted:1
#   Error loading driver bundle JackBridgePlugIn.driver
#     Couldn't communicate with a helper application.
#
# The helper is killed the instant it maps the binary, so coreaudiod comes up
# with no JackBridge plug-in at all: no _HW_Open, no /JackBridge region, no
# device, and JackBridged crash-looping on ENOENT. The state looks exactly
# like a botched unlink-shm ordering and is not that.
#
# rm-then-copy gives the new binary a fresh inode, which carries no stale
# cs_mtime. The gap where the bundle is absent is harmless: nothing loads it
# until `restart`, which is a separate recipe by design.
install-engine: engine
    sudo rm -rf "{{sys_hal}}/JackBridgePlugIn.driver"
    sudo cp -R "{{engine_out}}/JackBridgePlugIn.driver" "{{sys_hal}}/"
    # Same hazard, and here mv makes it atomic: unlink the old name, install
    # under a temp name on the same filesystem, rename over. A running
    # JackBridged keeps its own (now unlinked) inode until it exits.
    for f in JackBridged jb-rmshm; do \
        sudo cp "{{engine_out}}/$f" "{{sys_support}}/.$f.new"; \
        sudo mv -f "{{sys_support}}/.$f.new" "{{sys_support}}/$f"; \
    done

# These ship only in the .pkg, so a one-line change to any of them otherwise
# costs a full `just pkg-install`: four xcodebuild runs (one a `clean build`)
# plus pkgbuild and productbuild, to deliver a text file.
#
# `install -m 0755`, not `cp`: it stamps the mode explicitly. `cp` onto an
# existing file inherits that file's mode and is fine, but a helper not yet at
# the destination would take root's umask and can land non-executable — which
# launchd reports as a service that will not stay up, not as a permissions
# problem.
#
# NOT covered, because the .pkg generates or templates them and a raw copy
# would write the wrong thing: jack-prefix and config.plist (stamped with
# JACK_PREFIX at package time) and the LaunchAgent / LaunchDaemon plists
# (which carry a per-user path). Change one of those and you need
# `just pkg-install`.
#
# Copy the shell helpers into place. No build, no restart.
install-scripts:
    #!/usr/bin/env bash
    set -euo pipefail
    helpers=(
        jackd-launch jb-detect-net-iface jb-is-wifi-iface
        jackbridge-pin-route jackbridge-route-watcher
        jackbridge-jackd jackbridge-coordinator jack-prefix.sh
    )
    # Syntax-check before overwriting anything. These run under launchd, where
    # a syntax error surfaces as a service that will not stay up rather than
    # as a parse error you can read.
    for f in "${helpers[@]}"; do sh -n "jackbridge/installer/$f"; done
    sh -n jackbridge/tools/jackbridge-ctl
    for f in "${helpers[@]}"; do
        sudo install -m 0755 "jackbridge/installer/$f" "{{sys_support}}/$f"
    done
    sudo install -m 0755 jackbridge/tools/jackbridge-ctl "{{sys_support}}/jackbridge-ctl"
    echo "==> installed ${#helpers[@]} helpers + jackbridge-ctl"

# Install everything the .pkg would, except what it templates. No restart.
install: install-engine install-scripts

# ── control ───────────────────────────────────────────────────────────────────
# Act on the running stack. These never build and never install.

# Bounce coreaudiod, the plug-in host, and the two agents. No rebuild.
restart:
    #!/usr/bin/env bash
    set -euo pipefail
    # coreaudiod first, because the plug-in creates the shm region in _HW_Open
    # and _HW_Open runs only when the plug-in is loaded. coreaudiod respawns
    # lazily and does not load HAL plug-ins until something enumerates
    # devices — so `killall` alone leaves the region absent, and the
    # system_profiler call below is what actually forces it back into
    # existence. The plug-in's host process is killed too: it is a separate
    # helper that outlives a coreaudiod bounce, and a survivor holds a mapping
    # of the old region while never rebuilding the name.
    sudo killall coreaudiod || true
    sudo killall "Core Audio Driver (JackBridgePlugIn.driver)" || true
    sleep 2
    system_profiler SPAudioDataType >/dev/null 2>&1 || true
    # Then jackd before the daemon: JackBridged exits 1 on a failed
    # jack_client_open, and launchd answers that with ThrottleInterval, not
    # with a useful error.
    # Delegate to jackbridge-ctl rather than driving launchctl here. The stack
    # has two halves -- the Mac agents and the pi's netadapter -- and only
    # jackbridge-ctl knows about both. An earlier version of this recipe
    # kickstarted the two LaunchAgents directly. That had two faults, in
    # sequence:
    #
    #   1. `kickstart -k` only restarts an already-bootstrapped service, so
    #      running this with the app quit (which boots both agents out) failed
    #      with "Could not find service ... in domain for user gui: 501".
    #   2. Bootstrapping them here instead fixed that message and made it
    #      worse: the Mac half came up, the pi was never told to start, and the
    #      result LOOKS healthy -- agents running, netmanager loaded, ports
    #      registered -- with nothing on the far end to answer. Silent half-up
    #      beats a loud failure only in the sense that you stop noticing it.
    #
    # `jackbridge-ctl restart` is cmd_stop + cmd_start: it bootstraps the
    # agents idempotently AND runs pi_service on both edges. One code path,
    # both halves.
    "{{sys_support}}/jackbridge-ctl" restart

# Unlink the /JackBridge shm region. No restart — see the ordering constraint.
unlink-shm:
    #!/usr/bin/env bash
    set -euo pipefail
    # Prefer the installed helper. Before the first pkg install there isn't
    # one, so build the local copy — into the build tree, not /tmp: this runs
    # under sudo, and a root-run binary in a world-writable directory is a
    # handout. jb-rmshm always exits 0 (it ignores "no such shm"), so presence
    # is the only condition worth testing.
    if [ -x "{{sys_support}}/jb-rmshm" ]; then
        sudo "{{sys_support}}/jb-rmshm"
    else
        mkdir -p "{{engine_out}}"
        clang -O2 -o "{{engine_out}}/jb-rmshm" jackbridge/tools/rmshm.c
        sudo "{{engine_out}}/jb-rmshm"
    fi

# Show the CoreAudio device entry. Should read "pi-Stomp (<host>)".
device-name:
    @system_profiler SPAudioDataType 2>/dev/null | grep -A6 -i "stomp\|jackbridge" || \
     echo "not found — is the stack up? (just status)"

# Tail engine logs (ctrl-C to stop).
logs:
    log stream --predicate 'subsystem == "com.treefallsound.companion"' --info

# Print the shm control fields: who owns the timeline, is the driver STARTED,
# is the heartbeat advancing, how many slave ports are live. Read-only and safe
# while audio runs -- it maps the region PROT_READ and touches nothing.
#
# Reach for this when the link is up, the ports are wired, and there is still
# silence. `just status` and the menu bar both render an interpretation; this
# shows the values they are interpreting. Offsets come from JackBridge.h, so a
# protocol bump cannot silently desync it.
shm instance="0":
    @clang++ -std=c++17 -O2 -I jackbridge/shared \
        -o "{{justfile_directory()}}/build/jbdump" jackbridge/tools/jbdump.cpp
    @"{{justfile_directory()}}/build/jbdump" {{instance}}

# One-line stack health from the installed ctl tool.
status:
    "{{sys_support}}/jackbridge-ctl" status || echo "jackbridge-ctl not installed — run just pkg-install first"

# Poll the shm fields and the pi's status side by side (ctrl-C to stop).
watch interval="2" instance="0":
    #!/usr/bin/env bash
    set -uo pipefail
    # Compile once, not once per tick -- `just shm` rebuilds every invocation,
    # which is right for a one-shot and wrong at 0.5 Hz.
    mkdir -p "{{justfile_directory()}}/build"
    clang++ -std=c++17 -O2 -I jackbridge/shared \
        -o "{{justfile_directory()}}/build/jbdump" jackbridge/tools/jbdump.cpp
    jbdump="{{justfile_directory()}}/build/jbdump"
    ctl="{{sys_support}}/jackbridge-ctl"

    pipane=$(mktemp -t jbwatch)
    trap 'rm -f "$pipane"; printf "\n"; exit 0' INT TERM EXIT
    # Always two lines: an epoch (or "-" for a reading that has not landed
    # yet) then the body. The renderer slices on that shape, so a placeholder
    # in any other shape draws an empty pane.
    printf -- '-\nwaiting for first poll...\n' > "$pipane"

    # One refresher at a time. Without the guard a pi that takes 15 s to time
    # out at a 2 s interval accumulates seven concurrent ssh attempts. Start it
    # empty, not 0: `kill -0 0` signals the whole process group and succeeds,
    # so a 0 here reads as "a refresher is already running" forever and the
    # first one never launches.
    pipid=""
    while :; do
        if [ -z "$pipid" ] || ! kill -0 "$pipid" 2>/dev/null; then
            {
                if [ -x "$ctl" ]; then
                    body=$("$ctl" pi-status 2>&1)
                else
                    body="jackbridge-ctl not installed — run just pkg-install first"
                fi
                printf '%s\n%s\n' "$(date +%s)" "$body" > "$pipane"
            } &
            pipid=$!
        fi

        mac=$("$jbdump" {{instance}} 2>&1)
        stamp=$(head -n1 "$pipane" 2>/dev/null)
        if [ "$stamp" = "-" ]; then age="not polled yet"
        else age="$(( $(date +%s) - stamp ))s ago"; fi

        # \033[H\033[2J in one write with the Mac pane: clearing separately
        # leaves the terminal blank between the two, which flickers.
        printf '\033[H\033[2J── mac ── %s\n%s\n\n── pi ── (%s)\n%s\n' \
            "$(date '+%H:%M:%S')" "$mac" "$age" "$(tail -n +2 "$pipane")"
        sleep {{interval}}
    done

# ── loops ─────────────────────────────────────────────────────────────────────
# Compositions of the layers above. Each restarts exactly once, at the end.

# Build, install, drop the shm, bounce. The engine inner loop.
reload: install unlink-shm
    just restart
    @echo "stack reloaded. give it ~3s, then: just device-name"

# Reload the engine and the menu-bar app together.
reload-all config="Release":
    #!/usr/bin/env bash
    set -euo pipefail
    # Quit through AppleScript, not pkill: applicationShouldTerminate shells
    # out to `jackbridge-ctl stop` and defers termination until it returns,
    # and SIGTERM does not reliably reach that path. The app is also what
    # brings the stack back up (`jackbridge-ctl start` on launch), so it goes
    # down first and comes up last.
    if pgrep -x PiStompCompanion >/dev/null; then
        echo "==> quitting PiStompCompanion"
        osascript -e 'quit app "PiStompCompanion"' || true
        for _ in $(seq 30); do
            pgrep -x PiStompCompanion >/dev/null || break
            sleep 0.2
        done
        pkill -9 -x PiStompCompanion 2>/dev/null || true
    fi
    just reload
    just app-restart "{{config}}"

# Install the shell helpers and bounce. Skips the Xcode builds entirely.
reload-scripts: install-scripts
    just restart


# Rebuild the current ../jack2 fork and install it directly into /usr/local.
# The helper warns before building a dirty fork tree, so uncommitted changes
# are included deliberately.
#
# Build + install only, per the layering rule. The helper boots the agents out
# first (libjackserver.so is "text file busy" otherwise), so the stack is down
# when this returns — bring it back with `just restart` or by launching the
# Companion.
jack-rebuild:
    ./jack-rebuild-mac.sh
    @echo "JACK rebuilt and installed. bring the stack back with: just restart"

# Which fork build is installed? (never judge this by timestamps)
jack-verify:
    #!/usr/bin/env bash
    set -uo pipefail
    # netJACK2 lives in the loadable internal clients. jackd itself carries
    # none of it, so its mtime is not evidence of anything.
    printf '%-46s %-22s %s\n' ARTIFACT MTIME MARKERS
    check() {
        f="$1"; shift
        [ -f "$f" ] || { printf '%-46s %-22s %s\n' "$f" "ABSENT" "-"; return; }
        m=$(stat -f '%Sm' -t '%Y-%m-%d %H:%M' "$f")
        out=""
        for s in "$@"; do
            if strings -a "$f" | grep -qF "$s"; then out="$out ok:$s"; else out="$out MISSING:$s"; fi
        done
        printf '%-46s %-22s %s\n' "$f" "$m" "$out"
    }
    check /usr/local/lib/jack/netmanager.so "pinning masters to ifindex" "JACK_NETJACK_MULTICAST_IF"
    check /usr/local/lib/libjackserver.0.dylib "SetMulticastIF: if_nametoindex"
    echo
    echo "running jackd (loads netmanager.so at jack_load time):"
    pgrep -lf 'bin/jackd' || echo "  not running"

# Drop a stale shm region and bounce. Recovery after a protocol bump.
rmshm: unlink-shm
    just restart

# ── package (outer loop) ──────────────────────────────────────────────────────

# Build a real installer package.
pkg: protocol-check
    ./jackbridge/installer/build-pkg.sh {{version}}

# Build and install the package (authoritative path).
pkg-install: pkg
    sudo installer -pkg "{{pkg}}" -target /
    @echo "installed. stack restarts via postinstall; verify with: just device-name"

# ── app ───────────────────────────────────────────────────────────────────────

# App inner loop: kill the running copy, rebuild, relaunch detached.
# protocol-check because this is the path `reload-all` takes: app-restart.sh
# calls xcodebuild directly and never goes through `just app`, so without the
# dependency here the guard misses the exact loop that hits it most.
app-restart config="Debug": protocol-check
    ./app-restart.sh "{{config}}"

# Run the app from its build tree (shares the live shm, no install).
run-app: app
    open "{{app_out}}/PiStompCompanion.app"

# The app owns the stack: launching it starts jackd + the daemon, quitting
# tears them down.
#
# Launch the installed menu-bar app (no rebuild).
open-app:
    open -a PiStompCompanion

# ── misc ──────────────────────────────────────────────────────────────────────

# ── pi (jackbridge pi-side scripts) ──────────────────────────────────────────

# Sync jackbridge/pi/ to the pi and run install.sh there. No restart.
# Override the target with: JACKBRIDGE_PI=pi@192.168.x.x just pi-install
pi-install:
    #!/usr/bin/env bash
    set -euo pipefail
    for f in jackbridge/pi/bin/*; do
        read -r shebang < "$f"
        case "$shebang" in
            *bash*)    bash -n "$f" ;;
            # compile() rather than py_compile: the latter writes a
            # __pycache__ beside the source, which `rsync -a --delete` would
            # then ship to the pi.
            *python3*) python3 -c 'import sys; compile(open(sys.argv[1]).read(), sys.argv[1], "exec")' "$f" ;;
        esac
    done
    rsync -a --delete jackbridge/pi/ {{pi}}:/tmp/jackbridge-pi/
    ssh {{pi}} 'sudo /tmp/jackbridge-pi/install.sh'

# Restart the pi-stomp-jackbridge unit. No install.
pi-restart:
    ssh {{pi}} 'sudo systemctl restart pi-stomp-jackbridge'

# Install pi scripts and restart the unit.
pi-reload: pi-install pi-restart

# Remove both build trees.
clean:
    rm -rf jackbridge/driver/build app/build jackbridge/installer/build
