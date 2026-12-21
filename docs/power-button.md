# Power button gestures (draft, not board-qualified)

The image ignores a short power-key press at logind. The button service reads
KEY_POWER (116) without grabbing the input device. It offers:

| Gesture | Result |
| --- | --- |
| Tap under 500 ms | Status hook only |
| Two taps, the second pressed 130 to 380 ms after the first release, or 100 to 130 ms if both taps last 150 ms or more | One confirmation, only for an active request |
| Hold of any length (default) | Nothing in software: the press ends as a `cancel`. The PMIC's hardware hold below still applies |
| With `--hold-poweroff` only: continuous hold for 3 s, then release before 10 s | Power-off on the release, through the power admission broker (`power-admission.md`): passes CeraUI's stream lock, waits for a running update; release before 3 s cancels, and a key still down at 10 s is ignored until released (a key really held that long has already met the 6 s hardware hold). A refused or unanswered request is logged and shown as `failed`; the daemon keeps running and the next hold asks again |
| Hardware hold, 6 s on ROCK 5B+ | The RK806 cuts power by itself: a hard off with no clean shutdown, whatever Linux is doing. Existing PMIC behaviour; no registers or firmware changed (below) |

The software hold is **off by default** (see "Why the hold is off by default"
below). Without `--hold-poweroff`, while the daemon owns the key, the button has
no software shutdown path at any length, live or not. The box is powered off
with CeraUI's power-off (after its own dialog), `ceralive-poweroff` on a
terminal (`power-admission.md`), or, as a last resort, the 6 s hardware hold.
With the switch on, the same full three-second hold, ended by its release, is
required whether live or not; there is no shorter shutdown path. Once the
daemon has handed the key back, logind's fallback below applies. Repeat events do not extend a
hold. Lost events cancel it and require release before rearming. Unplugging the
input device fails the service, so systemd retries discovery. The timer uses a
monotonic clock. Evdev is explicitly switched to CLOCK_MONOTONIC; physical
event timestamps bound the double window even when events are queued. Events
from before request admission cannot confirm a new request. A very late event-loop wake
cancels hold tracking if service observations are more than 250 ms apart and
requires release before rearming. A delayed press starts its hold countdown at
observation time, never in the past. Immediately before shutdown the service
drains all pending batches (bounded to 256 reads), requires a complete decoder
and a positive EVIOCGKEY KEY_POWER state. Read/ioctl uncertainty denies the hold.

The double-tap window is measured from the first release to the second press,
130 to 380 ms. It was set from the key edges recorded on three ROCK 5B+ boards:

| Recorded | Gap |
| --- | --- |
| Double clicks, fast or "normal" | 123 to 363 ms |
| Separate quick clicks | 386 ms and more |
| One press split by its own contact | 115 ms (70 ms down, 115 ms up, 125 ms down) |

The lower bound is there because a switch contact can open for longer than the
PMIC's 20 ms debounce in the middle of one press, which a window starting at
zero would accept as a confirmation. The shortest double click and the split
press are only 8 ms apart, so the gap alone cannot separate them. A gap of 100
to 130 ms therefore counts only between two presses of at least 150 ms each:
a split shares one press between its pieces, a double click has two whole ones.
A split with such a short opening passes only if the whole press lasts 0.4 s or
more and opens near its middle; the longest recorded click is 371 ms. From 130
to 380 ms the press lengths do not count, so one press whose contact opens for
that long would confirm. The one split on record opened for 115 ms.

The upper bound stays below the shortest gap between separate clicks. 500 ms
would turn each recorded pair of separate quick clicks into an approval and
would not add a single recorded double click. A refused pair costs little: the
request stays open, the fast blink goes on, and the next tap can pair with the
last one.

The margins are small, so timing alone does not prove intent: treat the double
tap as presence on the box, not as the only check on a handover.
`test_recorded_traces` replays every recorded pair under the previous rule
(130 to 350 ms) and this one.

A kernel that reports the PMIC's long-press interrupt does so as a key of its
own (KEY_VENDOR, 360). The service reads only KEY_POWER, so that key neither
counts as a tap nor breaks a pair, and the press it belongs to is too long to
be a tap.

### Why the hold is off by default

The checks in this section narrow the ways a lost release can fake a hold,
but they cannot exclude one (the merged pair below). The daemon therefore acts
on a hold only when started with `--hold-poweroff`; without it a press never
arms, at any length, and nothing below authorizes or validates a hold. The
edge watch still samples the counters and logs a drift, but only as a
diagnostic. Turn the switch on only
once the box has a held-key signal of its own, or for a bench test.

With the switch on, the power-off fires on the hold's release, not while the
key is down. The RK806 reports each edge of the key as its own interrupt (`rk805_pwrkey_fall`,
`rk805_pwrkey_rise`). On a marginal switch an edge can be missed before it
reaches the PMIC: one recorded round of about 15 clicks produced 8 falls and
10 rises. When a release is missed, the input core still thinks the key is
down, drops the next press as a repeat of that state, and EVIOCGKEY agrees.
Nothing in evdev tells such a key apart from a real hold, so a power-off fired
after 3 s of "down" would take the box off during an ordinary later click.

The daemon therefore arms after 3 s (light event `release`) and requests the
power-off only when all of these hold at the release:

- the press lasted at least 3 s and less than 10 s (`HOLD_MAX_S`). A key down
  for 10 s is almost certainly a lost release; that press is spent and its
  eventual release does nothing;
- the PMIC's interrupt counts in `/proc/interrupts` moved by exactly one rise
  and no fall since the press. A missed release followed by another press
  shows up there as a second fall even though the input core dropped the
  event; a release whose fall never latched shows up as a rise with no fall.
  The counts are compared per CPU, so a CPU that goes offline (its column
  leaves the table) makes the comparison unknown instead of hiding a fall.
  An unreadable, ambiguous or non-comparable table refuses the hold;
- the switch has not lost an edge on its own (below).

While the key is up and no key event arrived for a second, the daemon samples
the same counters every 0.5 s. Falls and rises since start should be equal. If
they stay unequal for a further second with no key event, the switch has lost
an edge before the PMIC: holds are refused (light event `failed`) until the
service restarts. A press latched but not yet decoded clears the drift, so a
normal click does not trip it. Taps and confirmations keep working.

A remaining case is not detectable on the box: when a release **and** the
next press are both lost before the PMIC, two presses merge into one longer
press with balanced counts. If it lasts 3 to 10 s it looks exactly like a
hold. In the recorded traces this happens for 3 of the 22 adjacent pairs on
one board (3.4 to 4.9 s merged) and for none on the other, whose one
candidate (3.002 s) ends before the hold arms
(`Replays.test_merged_presses_before_the_pmic`). Two of those three are
refused when the switch had already lost a single edge earlier with quiet
after it. Only the RK806's pin-level long-press interrupt closes the case;
until a kernel exposes it, this case is why the switch is off by default
(`Replays.test_switch_off_replays`: with the switch off no variant of either
board powers off, the merged pairs included).

`Replays.test_lost_release_replay` replays both recorded boards with each
release, each pair of consecutive releases, and each press removed, with the
switch on. Without the edge checks 5 of 23 single-loss variants of one board
and 5 of 8 of the other powered off; none do with them. Without the interrupt
counts, 3 and 0 of them still would. A real hold after a trace with one lost edge is refused.

A release queued while the service is stopped or not scheduled for more than
250 ms after the hold armed is not decoded as that hold's release: the hold is
cancelled before any queued event is read (`Socket.test_stall_after_arming`).

Costs with the switch on: the gesture is "hold 3 s, then let go", and a long
hold whose own release is lost has to be repeated. A release has to come
before the PMIC's 6 s hardware hold, which otherwise cuts power first, so the
usable window is 3 to 6 s, not 3 to 10 s. On a switch that has lost an edge, the
software hold stays off until the service restarts (`systemctl restart
ceralive-button` or a reboot); the error is logged once. The PMIC's hardware hold (above) is
untouched and still cuts power when Linux is stuck. A kernel change exposing
the RK806's own long-press interrupt (`PWRON_LP`, timed on the pin level by the
PMIC) would give the daemon the independent held-key signal that the default
waits for; it is not part of this image.
The final check is a userspace decision, not an atomic guarantee against a key
release or scheduler pause after that decision.

### Turning the hold on

The service is started without the switch. To turn the hold on, override the
command line with a drop-in and restart the service:

```ini
# /etc/systemd/system/ceralive-button.service.d/hold.conf
[Service]
ExecStart=
ExecStart=/usr/bin/python3 /usr/local/lib/ceralive-button/button.py --hold-poweroff
```

`/etc` belongs to the A/B slot (`ssh-hardening.md`), so the drop-in does not
follow an update to the other slot; the hold falls back to off there. The
daemon logs at start whether the hold is on.

### The hardware hold

The RK806's `PWRON_KEY` register (0x76) sets the long-press behaviour. Read on
one ROCK 5B+ it held 0x86: the chip's reset value plus the on-time bit taken
from its OTP. The datasheet (Rev 1.2) decodes that as: a 1 s long-press
interrupt (`PWRON_LP`), a 20 ms debounce, and, after the key has been held low
for 6 s, the PMIC turns itself off (`PWRON_LP_ACT` 0, `PWRON_LP_OFF_TIME` 6 s)
and pulls RESETB low. Neither the mainline RK8xx driver nor the board's device
tree writes this register, and the image changes no PMIC setting, so the
6 s hold is the hardware default, not a configured choice. It is a hard off:
no clean shutdown and no write drain. The datasheet notes that with USB/VDC
present the PMIC may start again; whether a ROCK 5B+ on its supply stays off
after the hold, and the actual duration, are bench checks below. The Orange Pi
5 Plus register has not been read.

## logind and dependencies

`manifests/target-release.env` selects Debian 13. Its current systemd package is
[257.13-1~deb13u1](https://packages.debian.org/trixie/systemd), newer than the
251 minimum for `HandlePowerKeyLongPress`. Installation checks the actual image
binary and refuses versions below 251. The drop-in sets `HandlePowerKey=ignore`
and `HandlePowerKeyLongPress=poweroff`.

[systemd v257's source](https://github.com/systemd/systemd/blob/v257/src/login/logind-button.c)
uses a fixed five-second `LONG_PRESS_DURATION`; no logind hold-time option
exists there. The daemon starts a `systemd-inhibit --what=handle-power-key`
child and waits for its post-acquisition readiness before serving. Closing the
child's stdin and waiting for its exit releases ownership without stopping the
confirmation server. If it is absent, logind handles the key itself. Both drop-ins
are installed and `60-ceralive-power-key.conf` sorts after `60-ceralive-button.conf`,
so its `HandlePowerKey=poweroff`, `HandlePowerKeyLongPress=poweroff` and
`PowerKeyIgnoreInhibited=yes` win: while the daemon is down, a short tap powers the
box off (`systemd-analyze cat-config systemd/logind.conf` shows the order). That
is the current fallback, kept until the supervisor power-key design settles. That
shutdown still waits for running writes (`ceralive-write-drain.service`). No evdev exclusive grab is used. Behaviour across a
service crash or logind restart while a key is down requires a bench check.

The service uses Python's standard library only. `python3` moves from the debug
delta to the shared image list, because minimal Python alone does not supply
all socket modules. Measure image growth and free-slot reserve in the next
image build. This host-only change makes no image-size or boot qualification
claim. Neither CeraUI nor the existing heartbeat LED owner is modified here.

After three consecutive final-hold key-state query errors, the daemon latches
an input-failed state, logs an error, cancels any confirmation and releases its
inhibitor child. It never authorizes another hold or confirmation until an
administrator restarts it after fixing input. A successful query before the
threshold resets the count. Uncertain holds always remain denied. After the
handover, logind's fallback applies: with the shipped drop-ins a fresh short tap
powers the box off. Handing ownership back does not replay a press already in
progress, so release the key and press it again. The stock
logind handover and physical shutdown still need both-board qualification.
The host tests exercise synthetic input failures and inhibitor-child lifetime;
they do not emulate or qualify the real logind timer.

## Local client protocol, version 1

Connect to `/run/ceralive-button/control.sock` as root (directory 0700, socket
0600). Do not expose this socket directly to a browser or network. The host
application authenticates/authorizes its caller before opening a request.

- Send `CONFIRM N\n`, an integer timeout of 1–60 seconds. Receive `READY\n`
  before displaying the prompt. Exactly one client may hold a request; another
  receives `BUSY\n` and closes. The owner receives `CONFIRMED\n` or `TIMEOUT\n`,
  then EOF. Disconnect cancels. Each connection may request once; a fresh one
  needs two fresh taps. Both edges of each tap must follow admission. A press
  already down must release before two new taps can qualify. Requests expire
  against current service monotonic time before decoding and again at the final
  confirmation decision; queued on-time taps delivered after expiry yield TIMEOUT.
  These freshness checks preserve version 1 commands and replies.
- A request that ends without a confirmation (timeout, disconnect, input
  failure) starts a cooldown during which every `CONFIRM` receives `BUSY\n`:
  the time the request was open, raised to at least 5 s, then doubled once per
  unconfirmed request in the run, at most 300 s. The first cooldown is
  therefore at least 10 s, the second at least 20 s. A confirmation, or 300 s without
  requests after a cooldown ends, clears it. A client that re-asks after every
  timeout therefore holds an open request for a shrinking share of the time
  (`Replays.test_takeover_loop_cooldown`, from a recorded loop: 98 % before,
  under a third now), so a stray press is less likely to meet one. `BUSY` was
  already a valid version 1 reply. The cooldown is not per client: after a
  run of unanswered requests, a legitimate owner can also be refused for up
  to 300 s.
- While a request is open the daemon writes the attention condition
  `power-button-request` (`attention.md`) with the LED hint `request`: the
  status LED blinks fast (0.1 s on, 0.1 s off) and the attention page says a
  device is waiting for approval. It is removed when the request ends and
  expires by itself a few seconds after the request's timeout. The attention
  service polls about every 2 s, so a request shorter than that may never
  blink; it still counts towards the cooldown. `/run/ceralive/attention` is
  created by tmpfiles at boot, so the button never waits for the attention
  service before taking the key.
- `LIVE 1\n` or `LIVE 0\n` gets `OK\n` and EOF. This process-local flag is
  advisory: it cannot enable a shorter shutdown. Clients should republish their
  current state after service restart. Default is false; safety is identical
  in either state. No pairing or reset is performed by this service.
- `STATUS\n` returns `OK\n` or `FAILED INPUT\n`, then EOF. In the failed
  state CONFIRM and LIVE also return `FAILED INPUT\n`; an active confirmation
  receives that failure and closes. Existing clients treat it as unavailable,
  never confirmation. This is an additive version 1 status/failure reply.
- Malformed, pipelined or oversized commands receive `ERROR\n` and close.
  Idle handshakes expire in five seconds. At most 32 clients are admitted.
  Responses are small; disconnected or non-reading clients cannot block holds.

`light_stub(event, remaining)` is the integration hook: `status`, `countdown`
(remaining seconds), `release` (the hold is armed: let go to power off),
`cancel`, `shutdown`, `failed`. It currently logs non-countdown events
and performs no LED writes. The countdown hook is called at approximately 25 ms
intervals. A real light driver must be nonblocking and coordinate with the LED
owner. Do not ship user text promising visible feedback until it is wired.

Discovery accepts exactly one input name `rk805 pwrkey` or `rk806 pwrkey`.
Missing/ambiguous matches fail safely and retry. After measuring the actual
name, an administrator can override ExecStart with `--device /dev/input/...`
on the daemon command. Never assume `event0` numbering is stable.

## Bench check before release

Run separately on **ROCK 5B+** and **Orange Pi 5 Plus**, both without and with
any external power-board supervisor. This implementation cannot change the
supervisor's separate case-button firmware. Leave that path unqualified until
it forwards these gestures without cutting the supply early.

For each configuration record image SHA, systemd version, kernel/DTB, input
name, `/proc/bus/input/devices` entry, stable udev path and measured timings:

- [ ] Identify which `/dev/input/event*` exposes the RK806 power key. Record
  `evtest` KEY_POWER down/up/repeat events and any SYN_DROPPED; confirm discovery.
- [ ] With service stopped, confirm logind receives the key: with the current
  drop-in order a short tap cleanly powers off (`60-ceralive-power-key.conf`).
- [ ] With service running, verify the inhibitor is present; tap shows status
  after the light hook is wired and never shuts down. No duplicate logind action.
- [ ] Measure double-tap acceptance either side of 130 and 380 ms, with no client,
  pending client, expired request, disconnect and concurrent clients. Only the
  current owner gets one confirmation; no pairing/reset occurs by itself.
- [ ] Default (no switch): release at 0.5, 1, 3.5 and 5.5 s, idle and during a
  real test stream/recording; none powers off and the stream stays up.
- [ ] With `--hold-poweroff`: release at 0.5, 1, 2.9, 3.5 and 5.5 s. Cancelled
  holds keep the stream alive; only a release from 3 s requests a clean
  shutdown. Record light countdown timing.
- [ ] Compare `rk805_pwrkey_fall` and `rk805_pwrkey_rise` in `/proc/interrupts`
  with the evdev log over a round of clicks, with the switch on; a single lost
  release must not be followed by a power-off, and a lost edge must show
  `failed` on the next hold.
- [ ] Open a request and watch the status LED switch to the fast blink within
  two seconds and return when the request ends.
- [ ] Test key down across daemon crash/restart and logind restart; confirm no
  accidental tap shutdown and record the fallback deadline.
- [ ] Confirm the hardware long hold cuts power at about 6 s (from register
  0x76), including when Linux is stuck, and whether the box stays off or starts
  again with the supply still connected. Record actual duration and read 0x76
  on each board; don't infer them from the software tests. Use a disposable
  card and check the next boot.

Host contracts: `bats tests/power-button.bats`; included in default `./run-tests`.
Evdev is synthetic and shutdown/LED callbacks are faked. No host power command
is executed by these tests. Hardware timings above remain unmeasured.
