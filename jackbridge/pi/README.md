# JackBridge — pi side

Turns the pi-stomp into a 4-in / 2-out audio interface for a Mac DAW over Ethernet (netJACK2). The performance-pedal stack (`jack.service` + `mod-host` + `mod-ui`) keeps running. This is a *second*, on-demand JACK client.

## Turning it on and off

**The Mac is the source of truth.** `jackbridge-ctl start` / `stop` on the Mac
drives this unit over ssh, and the Companion *keeps* driving it: whenever the
Mac stack is up and this slave is not, the Companion retries `jackbridge-ctl
pi-start` until the ports wire (`PiSlaveHealer.swift`). That is what makes a
pedal power-cycle, or a Mac that started before the pi finished booting,
recover on their own instead of needing **Restart JackBridge**.

The corollary: stopping the unit *on the pi* does not stick while the
Companion is running — it will be started again within ~10 s. Stop it from the
Mac. A shell here is for looking, not for deciding:

```sh
systemctl is-active   pi-stomp-jackbridge.service
sudo systemctl start  pi-stomp-jackbridge.service   # recording mode on
sudo systemctl stop   pi-stomp-jackbridge.service   # off (default state)
```

Intentionally **not** enabled at boot — netadapter's encode/decode is real CPU cost and isn't free for a performance pedal. It is started on demand, by the Mac.

## What the DAW sees

| DAW input      | Source on the pi                                            |
|----------------|-------------------------------------------------------------|
| ModOut1, ModOut2 (1–2) | Post-mod-host wet — same audio as the headphone jack (netadapter channels 3/4) |
| In1, In2 (3–4) | Raw hardware capture — guitar pre-pedalboard, reamp source (netadapter channels 1/2) |

The pi sends dry on its netadapter channels 1/2 and wet on 3/4; the Mac daemon's auto-wire puts wet on DAW inputs 1–2.

| DAW output | Goes to                                                    |
|------------|------------------------------------------------------------|
| Out1, Out2 | Summed into `system:playback_*` alongside mod-host         |

## When it doesn't work

```sh
sudo journalctl -u pi-stomp-jackbridge.service -f      # service's own log
sudo journalctl -u jack -f | grep RingBuffer            # live xruns
JACK_PROMISCUOUS_SERVER=jack jack_lsp -c | grep -E 'netadapter|system'
cat /run/jackbridge.iface; ip route get 225.3.19.154   # multicast pin
```

xrun history (the LCD's 1m/5m/15m counters read this — one Unix-epoch timestamp per line, capped to the last 15 min, atomic rewrite):

```sh
cat /tmp/pi-stomp-jackbridge.xruns
```

Link restarts (`<epoch_of_last_restart> <restarts_since_service_start>`, `0 0`
until the first one). netadapter restarts its network layer *in process* when
the stream dies, so the graph, the port count and the xrun rate all stay
healthy while no audio crosses the wire. This file is the only pi-side
evidence; `jackbridge-pi-status` turns it into `link=up|resyncing|unknown`
(resyncing = a restart in the last 20 s) and the LCD renders that instead of
the port count:

```sh
cat /tmp/pi-stomp-jackbridge.link
journalctl -u jack -n 40 -o cat | grep "NetAdapter is restarted"
```

Expected JACK graph once up: `netadapter:capture_{1,2}` (Mac → pi), `netadapter:playback_{1..4}` (pi → Mac), wired to `system:*` + `mod-monitor:*`.

If the Mac doesn't see the pi: it's almost always the multicast pin landing on the wrong NIC. Check `/run/jackbridge.iface`.

## Tunables

### Network interface (`JACKBRIDGE_IFACE`)

The service pins netJACK2's multicast group (`225.3.19.154`) to one NIC before loading netadapter. Detector preference:

1. `$JACKBRIDGE_IFACE` if wired and carrier=1.
2. A wired iface with a `169.254.0.0/16` address (direct Mac↔pi cable).
3. Any other wired iface with carrier + IPv4.

**Wired only** — there is no Wi-Fi fallback; 4ch/48k over wireless just produces mystery xruns. No wired iface = service start fails loudly.

Override:

```sh
# /etc/default/jackbridge
JACKBRIDGE_IFACE=eth1
```

Then `sudo systemctl restart pi-stomp-jackbridge.service`. The unit reads this via `EnvironmentFile=-/etc/default/jackbridge`.

### Sample rate / period / latency (not ours)

netadapter is an internal client of the stock pi-stomp `jackd` and inherits its rate, period, and clock. We don't set them. Image defaults are 48 kHz / 128 frames / 2 periods.

To change: edit `/lib/systemd/system/jack.service`'s `ExecStart=` line, then `systemctl daemon-reload && systemctl restart jack`, then restart this service. Raising the period for headroom raises it for the performance pedal too — that's how mod-host gets its audio.

Round-trip on direct Ethernet at 128/2/48k is ~20 ms — see `docs/spike-c-latency-results.md` for the full matrix (numbers there are authoritative).

### Channel wiring

`jackbridge-pi-up` does the post-load `jack_connect`s. Edit it if you want a different topology (e.g. send dry to `netadapter:playback_3`, or feed a specific `effect_NN:out` to ModOut1/2 via `netadapter:playback_3/4`) and `systemctl restart`. Which Mac input each netadapter channel lands on is the Mac daemon's auto-wire table (`kDefaultWiring`), not this script. The mod-host wet port name varies across builds (`mod-monitor:out_*` vs `mod-host:monitor-out_*`); first match wins, candidate list is at the top of `wire_wet`.

## Installed layout

```
/usr/lib/systemd/system/pi-stomp-jackbridge.service
/usr/local/libexec/jackbridge/jackbridge-pi-up          # ExecStart
/usr/local/libexec/jackbridge/jackbridge-pi-down        # ExecStop
/usr/local/libexec/jackbridge/jackbridge-xrun-watcher   # foreground process
/usr/local/libexec/jackbridge/jb-detect-net-iface
/usr/local/libexec/jackbridge/jackbridge-pin-route      # ExecStartPre=+
/usr/local/libexec/jackbridge/jackbridge-unpin-route    # ExecStopPost=+
/etc/default/jackbridge                                 # optional env file
/tmp/pi-stomp-jackbridge.xruns                          # runtime
/run/jackbridge.iface                                   # runtime
```

## Building / installing from source

```sh
git clone https://github.com/treefallsound/pistomp-companion
sudo bash pistomp-companion/jackbridge/pi/install.sh
```

Idempotent. Stages files only; does **not** enable the service. The pistomp-arch image build invokes this same script at bake time.

## Not covered here

- **netJACK2 on the wire.** Upstream JACK2 docs.
- **The Mac side.** Repo root `README.md`, `docs/macos-setup.md`.
- **The LCD code.** pi-stomp repo; menu integration spec lives at `../pi-stomp/JACKBRIDGE_RECORDING.md`.
- **Mac daemon ↔ HAL IPC.** `docs/architecture.md`. Not relevant to the pi side.
