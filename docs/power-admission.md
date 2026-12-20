# Power admission: deliberate power-off and reboot

A deliberate power-off or reboot goes through one admission path,
`ceralive-power`, and then through logind. It may end a stream on purpose, but it
never cuts a running system write. Every other shutdown waits for running writes
too, through `ceralive-write-drain.service`. That wait is bounded: a write to the
inactive slot that makes no progress for 10 minutes is let go, and 2 hours after
a shutdown starts the power target forces it ("How long a shutdown waits").
The broker holds a deliberate request for 15 minutes at most (2 hours for a
package install it can see only through dpkg's lock); then it goes on to logind
and the shutdown's own wait takes over ("How long a deliberate request waits").

## Who may ask

| Origin | How the broker knows | What it may ask | Its intent |
| --- | --- | --- | --- |
| Power button, completed 3 s hold (only with `--hold-poweroff`, off by default) | peer is root in exactly `ceralive-button.service` | power-off | the physical hold |
| CeraUI, after its own checks and dialog | peer is root in exactly `ceralive.service` | power-off, reboot | CeraUI's gate and the dialog's confirm |
| Operator at a terminal: `ceralive-poweroff`, `ceralive-reboot` | root, or a member of `ceralive-power` (`ceralive`, and `ceralive-tailscale` on remote-access images) | power-off, reboot | a word typed on their own terminal |

The broker reads the caller from the socket: `SO_PEERCRED` and the socket-bound
peer pidfd (`SO_PEERPIDFD`), never from what the client sends. Without a peer pidfd
the request is refused. `/proc` reads are bracketed by that pidfd so they can't
describe a recycled PID. The unit is the caller's cgroup directly under
`/system.slice`; user units, nested scopes and similarly named units don't match.

**Operator confirmation.** The broker finds the caller's controlling terminal in
`/proc/<pid>/stat`. It must be in the system's mount namespace, and the caller must
be in that terminal's foreground process group. The broker opens the device itself
(no symlinks, verified with `fstat`: character device, same device number, owned
by the caller). It discards anything typed earlier, prints what will happen and
reads one line within 60 s. Only the exact word (`poweroff` or `reboot`) admits the
request. Before accepting, the broker checks again that the caller, its terminal,
session and foreground group are unchanged.

`sudo ceralive-poweroff` works with Debian's default `use_pty`: sudo runs the
command on its own root-owned pseudo-terminal that relays the person's terminal, so
the prompt and the typed word pass through it. Without `use_pty`, root would sit on
the login user's terminal and is refused; log in as the operator instead.

Refused: no terminal (`ssh box ceralive-poweroff`, cron, services), a piped answer,
a terminal owned by another account, a second prompt on the same
terminal, a timeout, a wrong word, or a caller that exits or hangs up. Nothing is
cached: every request asks again. Automation that drives a terminal and types the
word is deliberate automation. Release images have no passwords
(`passwd -l ceralive root`), which is why this is a typed word and not a polkit
password prompt.

## One commit at a time

Only one action is committed. A matching second request reports `PENDING` and
follows it; a conflicting one is refused. An operator's request is looked up
and joined under one lock, and joining never creates a request: if nothing is
pending, the operator goes through the typed-word prompt. Only the button,
CeraUI, or an operator whose word was checked on their own terminal can create
one. A client that disconnects after
admission does not cancel or resubmit anything. Up to 32 connections and 4
operator prompts are served at once; the button and CeraUI are still accepted
when operators fill the socket.

## Waiting for writes, then logind

An admitted request is held in the broker, upstream of logind, until the writers
have settled. A separate thread does this, so slow checks never delay admission
or a terminal prompt.

1. The broker's power fence `/run/ceralive-power/fence.d/broker` is written
   first. RAUC's pre-install handler (`/usr/lib/rauc/ceralive-pre-install`, set
   in every `system.conf` the image can carry, the inline fallback in
   `mkosi.postinst.chroot` included) refuses an install while any fence exists in
   `fence.d`. RAUC runs that
   handler in its install worker after mounting the bundle and before writing
   any slot, whoever started the install: the CLI, a direct D-Bus call or the
   hawkBit updater. An install either became visible to the checks below or is
   refused before writing. If the fence can't be written (a full or read-only
   `/run`), the broker takes no lock, waits on `install fence (<error>)` like a
   writer and tries again each second.
2. The broker takes `/run/lock/ceralive-update.lock`. The update units take it
   with `flock -n`, so a new RAUC staging, apt update, kernel stage or slot sync is
   refused. Only then does it take dpkg's frontend lock (`fcntl`, like apt). It
   keeps that one descriptor, and nothing in the broker opens the lock file again,
   because closing any descriptor on that file would drop the lock. It doesn't
   take dpkg while an update holds the update lock, so it never wedges an update
   between its apt phases. An update lock that can't be opened or taken for any
   reason other than another holder is waited on as `update lock (<error>)`,
   like a holder, and dpkg isn't taken without it. A
   dpkg lock that can't be opened or taken for any reason other than another
   holder is waited on as `package-install (dpkg lock: <error>)`, like dpkg.
3. It waits, for a bounded time (below), until no RAUC install runs and no
   writer is executing:
   - RAUC's `Installer.Operation` is `idle`, and nothing is mounted below RAUC's
     mount prefix in RAUC's own mount namespace. The packaged unit runs
     `rauc --mount=/run/rauc/mnt service` with `MountFlags=slave`, so its bundle
     mounts never show up in PID 1's mount table. The broker asks D-Bus for the
     owner of `de.pengutronix.rauc`, takes the prefix from that process's command
     line (else `mount-prefix=` in `system.conf`, else `/mnt/rauc`) and reads
     `/proc/<pid>/mountinfo`. The prefix itself is a mount point there
     (systemd binds the `RuntimeDirectory=` in) and doesn't count. `Operation`
     and the mount table are read between two owner lookups and count only when
     both found the same process (pid and start time). A changed owner is looked
     at again; one that never holds still counts as busy. Without a bus owner,
     `rauc.service` must be `inactive` or `failed`: a worker tearing down after
     its name is gone may still hold its bundle. A RAUC that starts after the
     fence can't write, because its install passes the pre-install handler
     after mounting. The mount check
     is the authoritative one: RAUC 1.15.2 reports `idle` after rejecting a
     competing install while the first one still runs, but that install keeps
     its bundle mounted until it has finished. An unreadable answer counts as
     busy.
   - No writer unit is executing: `ceralive-software-update`,
     `ceralive-os-stage-guard`, `ceralive-slot-sync`, `ceralive-boot-script-sync`,
     `ceralive-kernel-stage-*` and `ceralive-rauc-arm@*`. A unit kept active after
     it finished (`RemainAfterExit=yes`, sub-state `exited`) is a receipt, not work.
   - No slot activation holds its lock.
4. Once the writers have settled, or once the request has reached its bound, it
   records `submitting` first; if that can't be written, nothing is sent. Before
   the bound it tries again each second; at the bound such a request fails
   (`not submitted: the submission could not be recorded after waiting …`) and
   its fence and locks go, so it never reaches logind unrecorded. The bound
   counts from the admission whether or not writers remain, so writes that end
   at 899 s on a full `/run` don't make the request retry forever.
   Then it calls logind directly with `dbus-send`: `PowerOffWithFlags` or
   `RebootWithFlags` with `SD_LOGIND_SKIP_INHIBITORS`. There is no `systemctl` and
   no fallback to a direct target start. The D-Bus error name decides: a typed
   refusal (`AccessDenied`, `ServiceUnknown`, a masked unit, …) is `failed`, and
   the broker's fence goes (only its own; the drain's fence stays; a fence that
   can't be removed is logged and the refusal is still recorded). No reply, a
   timeout, a lost connection or an error without a name is `uncertain`: the
   fence and the update lock stay, nothing is retried, and nothing new is
   taken until the box restarts or an operator clears it (below).

The admission lock only guards the request record. The probes, the locks and
the logind call run outside it, so a slow check never holds up a new client.

**The record.** `/run/ceralive-power/state.json` is the broker's one persisted
state. The latest request sits at the top level (`state`, `id`, `action`,
`origin`, `detail`), and every request of this boot sits under `requests` by
id. One function writes it, under the broker's lock, as one atomic replacement
(temporary file, fsync, rename). Nothing changes in memory unless the rename
happened, so what a client is told and what a restarted broker reads always
agree:
- An admission is that one write. If it fails, the client gets `REFUSED` and
  the file is unchanged. Only after it does the id go back to the client
  (`ADMITTED poweroff <id>`).
- `submitting` is written before logind is called; if that write fails, nothing
  is sent.
- A failure is let go only once it is recorded under its id. Until then the
  request stays (`failing`, retried each second) and nothing newer can replace
  it. Clients waiting on it get `FAILED … (not recorded yet …)` at once and are
  disconnected; new requests are refused with the reason ("refused by logind
  … could not be recorded yet"). The fence and the locks are already released,
  so updates aren't held. A failure that stays unrecordable (say `/run` is
  full) is repaired by freeing the space; a broker restarted meanwhile finds
  `submitting` and reports `uncertain` without resubmitting.
- A request that fails at its bound while its record still says `waiting` first
  creates an empty file, `/run/ceralive-power/failed.<id>`; an empty file still
  fits on a full `/run`. A restarted broker that finds `admitted`, `waiting` or
  `stuck` together with that file records the failure instead of resuming, so a
  request whose clients were told `FAILED` never reaches logind later. A mark
  that can't be looked up (an error other than a missing file) counts as one.
  The file goes once the failure is recorded. If even that file can't be
  created (say `/run` is out of inodes), it is tried again each second, and
  clients are told `UNCERTAIN … (neither the failure nor a mark could be
  recorded; a broker restart would resume the request)`, not `FAILED`.
- A finished request (`failed`, `submitted`) is kept for 24 hours of boot time
  (`CLOCK_BOOTTIME`, with the boot id; a wall-clock correction doesn't age it);
  anything else is never dropped. A reader that tracks an id, like CeraUI, reads
  `requests[<id>]`, so newer requests can't hide its result.

States: `admitted`, `waiting` (with what it waits for and `waited`, the
seconds since admission, recorded again at the first admission step at least
5 s after the last record of the same wait, and when a restarted broker resumes
it; a step with RAUC hung is a 5 s `Operation` read and a 1 s pause, so
`waited` then moves in steps of about 6 s), `submitting`,
`submitted`, `failed`, `uncertain`. A request that went ahead at the bound
carries `went_ahead` (what it still waited for), `waited` (seconds) and a
`detail` that says so in its `submitting` and `submitted` records. Brokers
before the bound wrote `stuck` after 15 minutes and kept waiting; a restarted
broker still reads a `stuck` record of the same boot as waiting. Such a record
carries no admission time, so its first restart starts the count and records
it, and a later restart keeps that count.

**Broker restart.** A restarted broker reads that file and keeps its
`requests`. A request that wasn't submitted yet keeps waiting. One that may
have reached logind is reported `uncertain`, keeps its fence and is never
submitted again.

Only a start with no record and no broker fence is idle. Lost evidence is not:
- A record that exists but can't be read is never written over.
- A broker fence that survived without a record of its request (or whose
  request isn't recorded as `failed`) means a request got past admission.

A record that parses but lacks what its state needs (a known `state`; for a
request, its id and action; `requests` as an object) counts as unreadable too.
In all these cases the broker keeps its fence and the update lock, restoring
them with backoff (1 s doubling to 30 s) until both hold. It reports
`uncertain` where it can write, and refuses new requests with the reason. A
quiet period proves nothing: logind may still be waiting for authorization of
the earlier call, which no visible property shows. So the broker never clears
this by itself.

**Explicit recovery.** An operator at their own terminal runs
`ceralive-poweroff --recover`. The broker prompts there, names the request (id
and action), says its outcome is unknown and that a shutdown may still be in
flight, and reads the typed word `recover`, under the same terminal checks as a
power-off. The confirmation clears only the request the prompt named: if that
one is gone or another took its place, it is refused ("the uncertain request
changed; run --recover again"). One recovery is checked at a time; another one
meanwhile is refused with a reason, and every operator gets an answer. It then
refuses if a shutdown is visibly under way: logind preparing for shutdown, a
shutdown job queued, or the manager not plainly `running` or `degraded`. Any
error or empty answer counts as under way. Otherwise it records the request as
`uncertain` and cleared, drops its fence and the locks, and takes requests
again. Nothing is resubmitted. The button and CeraUI can't recover. A reboot
also clears it (`/run` is per boot). While a request's outcome is unknown,
every other request, the same action included, is refused with these
instructions; none joins it. Only a record with exactly `"cleared": true` (and
the request's id) counts as recovered; any other `cleared` value makes the
record unreadable.

**Polkit.** The rule `60-ceralive-power-broker.rules` grants the power-off and
reboot `*-ignore-inhibit` actions only to root in exactly `ceralive-power.service`,
and answers `no` to everyone else for the three ignore-inhibit actions. So under
CeraUI's block lock, only the broker can skip it. `subject.system_unit` comes
from the D-Bus caller's pidfd: an ordinary process can't claim the broker's unit
by name, and a user service of the same name isn't that system unit. An
unrestricted root process that can manage systemd units or cgroups is outside
this boundary: it could run as the broker, or bypass logind entirely.

When no block lock is held, logind doesn't ask for the ignore-inhibit actions at
all, so raw root `systemctl poweroff -i` works through ordinary power
authorization. That's fine: nothing is protected then. The shutdown drain still
waits for running writes.

## Every shutdown waits for writes

`ceralive-write-drain.service` is active within seconds of boot and ordered after
`rauc.service`, the slot sync unit, slot activation, NetworkManager and
ModemManager. NetworkManager is itself ordered after ModemManager
(`NetworkManager.service.d/20-ceralive-after-modemmanager.conf`), so once the
drain is done a shutdown stops CeraUI, then NetworkManager, then ModemManager.
Its start waits for nothing slow: a shutdown queued while its start
job still waits would cancel that job, and then no `ExecStop` runs. The boot-only
oneshots (dpkg recovery, the health check, mark-good, boot-script sync) have
finished before anything ordered after them can start, so an ordering against
them would protect nothing and only leave the drain off for the whole boot health
chain. While they run, deliberate power-offs go through the broker's update and
dpkg locks and writer check; the drain still counts boot-script sync as a writer,
dpkg recovery is journaled and re-runs on the next boot, and the boot.scr sync
replaces its file atomically. Per-attempt units order themselves before it: CeraUI's
`ceralive-kernel-stage-<id>.service`, its transient `ceralive-os-stage-guard.service`
and `ceralive-software-update.service`, and the image's `ceralive-rauc-arm@.service`
carry `Before=ceralive-write-drain.service`. The drain never names a transient unit:
that reference would keep systemd from unloading it after it stops, and a unit by
that name couldn't start again until the next boot. Stop order is the reverse, so during
any shutdown its `ExecStop` runs first. It writes its own fence,
`fence.d/shutdown`. Until that write has succeeded the missing fence counts as a
writer and the drain retries it; like the other writers it may cut, it gives up
after 10 minutes (next section). It returns when no write runs (the same checks
as above, plus dpkg's lock holder), or when the only writers left are ones
it may cut and they have stalled (next section). That
covers paths that don't use the broker: logind's own power-key handling (the
daemon-down fallback, where a short tap powers off) and a plain root `poweroff` on
an idle box. Networking stays up meanwhile, which a streamed RAUC install needs.

### How long a shutdown waits

A box that never powers off is a worse failure in the field than a cut install,
but a cut package install on the running slot can leave it unbootable. So the
wait is bounded by progress for writes whose cut costs only a rewrite of the
inactive slot, and by a long backstop for everything else.

| Writer | Cut by the drain? | Why |
| --- | --- | --- |
| RAUC install (`os-install`) | after 10 min without progress | RAUC marks the target slot bad before it writes; a cut slot is never activated and the next install rewrites it |
| slot sync (`ceralive-slot-sync.service`) | after 10 min without progress | the target slot stays marked bad until a sync completes |
| boot.scr sync (`ceralive-boot-script-sync.service`) | after 10 min without progress; systemd stops it at shutdown start anyway | it writes a `.new` file and renames it |
| CeraUI's OS-stage lease (`ceralive-os-stage-guard.service`) | after 10 min without progress | it writes nothing itself (it is also let go earlier, above) |
| an install fence that can't be written (`install fence (...)`) | after 10 min | a shutdown that waits on a full or read-only `/run` would never end |
| dpkg/apt (`package-install`), `ceralive-software-update`, support packages (`ceralive-support-deb-*`), kernel staging, slot arming (`ceralive-rauc-arm@*`), slot activation (the activation lock is held), an unreadable unit state | never; only the 2 h backstop | they write the booted slot or its boot selection |

The boot.scr sync takes the activation lock while it replaces the file, so for
that time the drain also sees "slot activation", which it never cuts. That costs
little: the sync is a boot-only oneshot that isn't ordered against the drain, so
a shutdown's stop job for it runs at once, beside the drain, and is bounded by
its 90 s stop timeout. Shutdown activation itself
(`ceralive-rauc-activate.service`) stops after the drain has returned, with its
own 60 s stop timeout. Boot-time dpkg recovery (`ceralive-dpkg-recover`) bounds
its `dpkg --configure -a` at 600 s and re-runs on the next boot.

**Progress.** The drain samples once per round: its checks and readings, then a
1 s pause. With RAUC hung a round takes about 11 s (two 5 s property reads).
It journals what it waits for when that changes, and otherwise at the first
round at least 30 s after its last such line (about every 33 s with RAUC hung).
Progress is a writer of the
first five kinds that wasn't there before, a change in the summed `rbytes` and
`wbytes` of its cgroup's `io.stat` (rauc.service, the slot sync, the boot.scr sync),
or a change in RAUC's `Installer.Progress`. A writer is known by its name
without the detail in brackets, so a RAUC install whose status text changes is
not a new writer, and one that leaves and comes back is not new either (its
cgroup is read afresh). Reads count too: a streamed install
or an `e2fsck` reads for long stretches. The image turns on `IOAccounting=` for
those three units (a `rauc.service.d/60-ceralive-io-accounting.conf` drop-in and
the two unit files), so `io.stat` exists. A reading that can't be taken, or
one that appears for the first time, is not progress; the drain logs once per
unit that it can't see its I/O. A missed reading keeps the last good one, so
the next reading is compared with that. Without readings, a RAUC install is still seen
through its progress text, and the others are cut 10 minutes after they
appeared. That is the trade: a cut costs one more install or sync. The stall
clock starts when the drain starts: the writers it finds then are not
progress. Each round reads RAUC's progress first (5 s when RAUC hangs), then
takes the time, then reads the I/O counters, so a sync that writes during a
hung read is seen in that round. Progress counts from the end of the readings
that saw it.

**The rule.** The drain returns when nothing runs. It also returns when every
remaining item is cuttable and none has made progress for 600 s (`STALL_S`).
That is noticed at most one round late, and the last check below adds one unit
query, so a writer stalled since the drain started is let go 600 to about 611 s
after the drain starts with RAUC hung (11 s rounds on the bench). Slower rounds
move the bound by as much: a 15 s round with a 2 s unit query ends at 617 s.
Before it lets go it takes dpkg's frontend lock without waiting and checks the
writers once more. That check doesn't read RAUC while the drain's fence is in
place: no install can start writing then, so it costs no further 5 s read. It
reads the I/O counters again, and a writer that moved since the round's
readings keeps its window. A
package install that started during the last readings holds that lock or shows
up in the check, and the drain then waits for it. If the lock
can't be taken for another reason (an I/O error, a read-only file system), the
drain doesn't let go and tries again a second later (the 2 h backstop still
applies), so it never returns without the lock while dpkg could run; only with
no dpkg database at all does it go by
the usual read-only probe. A writer that first shows up in this check gets its
own 10-minute window. Otherwise the drain writes a wall message naming them,
releases the lock and returns, and systemd stops them like any other unit. For an
OS install or slot sync the message says that the other slot may be marked bad, and
that a stop during the bundle check leaves it as it was: a hung RAUC can't tell how
far it got. The
stall clock keeps running while a protected writer is busy, so a RAUC install
that stalled during a package install is let go as soon as dpkg is done, not 10
minutes later. A protected writer is never cut by the drain, however long it is
silent. Once the drain's fence is written it stays in place, so no new install
starts; while it can't be written, a new install that starts anyway is a new
writer with its own window. After 15 minutes the drain writes one wall message
naming the queued action (restart, power-off or halt, from systemd's job queue),
what it waits for and what happens next.

The broker and the drain read D-Bus properties (RAUC's `Operation` and
`Progress`, logind's `PreparingForShutdown`) as `busctl --timeout=5 call …
org.freedesktop.DBus.Properties Get`, not `busctl get-property`: on systemd 257
get-property ignores `--timeout` and waits the 25 s D-Bus default. The image
11 bench run on a ROCK 3 saw 25 s reads and drain rounds of about 50 s while
RAUC hung. A Properties.Get call ends at its 5 s timeout, so a read of a hung
daemon costs 5 s, inside the 10 s limit the broker puts on each property read,
and counts as unreadable. RAUC's `Operation` reads as idle when RAUC answers
`idle` or, among errors, only when RAUC is not on the bus; any other error, a
missing property included, counts as busy.
A `Progress` value that isn't `(isi) <percent> "<message>" <depth>` is no
sample.

**The backstop.** systemd's stock `poweroff`, `reboot` and `halt` targets force
the action after 30 minutes (`JobTimeoutSec=30min`, `JobTimeoutAction=*-force`).
`60-ceralive-wait-for-writes.conf` raises that to `JobTimeoutSec=2h`; the
installer appends the matching `JobTimeoutAction=poweroff-force`,
`reboot-force` or `halt-force` to each target's copy. Two hours covers a 1 GB
package download at 2 Mbit/s (about 70 minutes) with room to spare. A forced
action still kills processes and unmounts file systems; only the remaining unit
stop jobs are skipped. It is the only bound on a package install, and it also
covers a drain or another unit that hangs.

The drain itself has no stop timeout (`TimeoutStopSec=infinity`). It enforces
the stall rule itself, so there is nothing for systemd's timer to add. A
systemd timer extended through `sd_notify` would cut dpkg if a notification
were lost, which this rule forbids. Every other unit keeps its own stop timeout.
Holding the power button until the PMIC cuts power cuts at once: about 6 s on
ROCK 5B+ by its register default, not yet read on Orange Pi 5 Plus
(`power-button.md`, "The hardware hold").

**When the broker refuses.** While a failure can't be recorded, or while a
request's outcome is unknown (above), the broker refuses new requests, the
button's hold included (when switched on): the running button daemon sends its hold to the broker
and shows its usual refusal. CeraUI shows that the box was not shut down, and
the broker's `uncertain` notice when the record could be written. What works
then:
- `ceralive-poweroff --recover` at an operator's terminal, for an unknown
  outcome;
- logind's own key handling (the short tap) only applies once the button
  daemon is down and has handed the key back to logind. The shutdown then goes
  through the drain, which must first write its own fence (`fence.d/shutdown`).
  If storage also refuses that write, the drain keeps trying for 10 minutes
  (longer while a protected writer runs) and then lets the shutdown go on;
- root on the box (`systemctl poweroff`), which also goes through the drain;
- holding the power button until the PMIC cuts power, the last resort.

Only a system state that says the box is up (`running`, `degraded`, `starting`, …)
makes a manual `systemctl stop ceralive-write-drain` return at once. An empty or
unreadable state waits like a shutdown.

### How long a deliberate request waits

The broker waits for writers before logind so that the box stays fully up
meanwhile: CeraUI keeps showing why it hasn't shut down yet, and remote access
still works. That wait is bounded too. A request still waiting 15 minutes
(`ADMISSION_BOUND_S`, 900 s) after its admission goes on to logind anyway. The
shutdown then waits for the same writers through the drain, with the rules of
the previous section: the broker never cuts a write, and going ahead hands the
writers to the one place that decides which of them may be cut. So when only an
inactive-slot write still runs, a deliberate request reaches logind 15 minutes
after the button press or the click, and the drain then waits until that write
has gone 10 minutes without progress; a write that keeps progressing is waited
for up to the 2 h backstop. A package install from an update unit that never
ends holds the box for 15 minutes plus the 2 h backstop.

A package install the broker sees only through dpkg's lock is different. The
update lock is already the broker's then, so no update unit runs it: it is dpkg
run by hand in a login session, or boot-time dpkg recovery
(`ceralive-dpkg-recover`). Neither is ordered before the drain, so the shutdown
would stop it beside the drain, and going ahead at 15 minutes would cut it. Such
a wait goes ahead only after 2 hours (`PACKAGE_BOUND_S`, 7200 s), the window the
power targets' backstop gives every package install. A dpkg lock that can't be
opened or taken (a read-only `/var`, a lock error other than another holder)
counts the same, since whether dpkg runs is unknown. An update lock that can't
be opened or taken keeps the 15-minute bound: every unit that takes it is
ordered before the drain, which waits for it.

While the broker is held up before dpkg's lock (its fence can't be written, or
the update lock is held or can't be taken), it doesn't take dpkg's lock, but it
still looks for a holder: it finds the lock file's device and inode in the
kernel's lock table (`/proc/locks`) and reads each holder's cgroup. A holder
outside the update units (a system unit directly under `system.slice` with
one of the writer units' names or patterns; a user manager's unit of the same
name doesn't count, since it isn't ordered before the drain) adds
`package-install (dpkg, <unit>)` to the wait and gives the request the 2-hour
bound; apt run by an update unit keeps the 15-minute one, since the drain waits
for it. A lock file that exists but can't be examined, or a lock table that
can't be read, counts as a holder outside the update units.

A request that goes ahead after 2 hours says what the shutdown does next: such
a package install is stopped with its session or unit when the shutdown starts,
and the shutdown still waits for the update units' writes. Only the 15-minute
text mentions the drain's 10-minute stall rule and the 2 h forced action.

Why 15 minutes: it is the mark the broker already reported (`stuck`) and the
one CeraUI names ("Still waiting for the running update after 15 minutes"), and
the drain warns at the same mark. Most waits end long before it. A longer
write that keeps making progress, such as a streamed RAUC install on a slow
link, still finishes after the bound: the drain waits for it with networking up.
A shorter bound would only move those waits into the shutdown, where CeraUI has
stopped: networking stays up until the drain returns, but nothing shows the user
what the box waits for. A longer
one leaves a box the user believes is off running in the field.

The bound belongs to the one committed request, whatever its origin: the
button, CeraUI and operators share it, and a request that joins later (a second
press, another tab) doesn't restart it. It counts from the admission in
`CLOCK_BOOTTIME`, recorded as `admitted` with the boot id, so a broker that
restarts (the unit restarts it within a second) keeps counting from the original
admission. The live broker and a restarted one read the same clock, which
counts suspended time too. An admission time from another boot or one that isn't
a finite number starts the count again at the restart, and that restart records
its own. An unwritable broker fence is waited for
like a writer and goes ahead at the bound as well; the drain writes its own
fence at shutdown. A request that has reached `submitting` is never submitted
again, so the bound never resends an `uncertain` request. A request that can't
record `submitting` at its bound (say `/run` is full) fails rather than reaching
logind unrecorded; its fence and locks are released.

When a request goes ahead, the broker says why in its record (`went_ahead`,
`waited`, `detail`), in the journal, in the operator client's `SUBMITTING` and
`SUBMITTED` lines, and in one wall message naming the request, what it still
waited for and what the shutdown does with it. CeraUI shows "Shutting down." as
for any submitted request; it stops a few seconds later, when the shutdown
stops its unit.

## Outside the guarantee

- Root commands that bypass logind (`systemctl poweroff --force`, starting
  `poweroff.target` directly) and the PMIC hold cut whatever runs.
- The drain lets a stalled inactive-slot write go after 10 minutes, and the power
  targets force the action 2 hours after a shutdown starts, whatever still runs
  ("How long a shutdown waits").
- `systemctl stop ceralive` followed by plain `poweroff` remains a break-glass way
  to stop a stream; the drain still waits for writes.
- CeraUI's own configuration writes are atomic renames and aren't drained.
- dpkg run by hand in a login session, and boot-time dpkg recovery
  (`ceralive-dpkg-recover`), aren't ordered before the drain. A deliberate
  request waits for them for 2 hours at most (`PACKAGE_BOUND_S`); after that, as
  with a plain `poweroff`, the shutdown stops the session or the oneshot beside
  the drain.
  dpkg journals its state, and boot-time recovery re-runs on the next boot.

## Tests

- `tests/power-admission.bats` runs the hardware-free contracts
  (`tests/power-admission-contract.py`: real sockets and peer pidfds, a real
  pseudo-terminal, real locks) and checks the units, the rule, the target
  drop-ins (2 h, with each target's own `*-force` action), the IO accounting
  drop-in, the RAUC handler and the installer. The drain's bound runs on a fake
  clock with fake `io.stat` files (`DrainBound`): a stalled install let go at
  600 s, writes and reads that keep it waiting, RAUC's progress text as the only
  signal, a new writer getting its own window, dpkg and the other protected
  writers never cut (three hours of silence), a stalled install beside dpkg let
  go when dpkg ends, an unwritable fence, a package install that takes dpkg's
  lock during the last readings (waited for, also when the drain can't open the
  lock for writing), a lock that can't be taken (no cut until it can), no dpkg
  database (cut as usual), a writer that first shows up in that last check, a
  missed reading, a writer whose detail text changes, and a writer that leaves
  and comes back. The admission bound runs on the same fake clock
  (`AdmissionBound`): a button power-off and a CeraUI reboot still waiting at
  899 s and sent to logind at 900 s (record, wall and client lines say why), a
  joined request sharing the first one's bound, an unwritable broker fence
  (no lock taken, sent at the bound), a broker restart keeping the count from the
  admission, an admission time from another boot or of the wrong type restarting
  it, a restored `stuck` record without an admission time keeping its first
  restart's count, an `uncertain` request never resent, and a normal request
  unchanged (sent at once, or when its write ends before the bound, with no
  wall). Lock errors run on it too: an update lock that can't be opened sent at
  the bound without dpkg taken and without letting go of CeraUI's OS-stage lease
  (`StageLease`), an update lock whose `flock` fails sent at the bound without
  leaking a descriptor, and dpkg held outside the update units, a dpkg lock that
  can't be opened and one that can't be taken each still waiting at 900 s and
  sent at 7200 s (with the package-bound text). dpkg held outside the update
  units behind a held update lock or an unwritable fence also waits 7200 s,
  and so does one held by a user service named like an update unit; held by
  an update unit it keeps 900 s. A `submitting` record that can't be
  written at the bound fails the request with its locks released, also when
  the writes end at 899 s; a failure told before a broker restart is recorded,
  not submitted, after it, also when its mark can only be made on a retry or
  can't be looked up; a failure that can't even be marked is `UNCERTAIN` to
  clients and resumed after a restart; a refusal is recorded when the broker fence can't be
  removed; and the broker's default clock is `CLOCK_BOOTTIME`.
- `CERALIVE_POWER_TEST_CONTAINER=<name> tests/real-power-admission.sh [--shutdown]`
  runs against real systemd 257, logind, polkit, OpenSSH and RAUC in a disposable
  container. It covers every origin, the raw `-i` refusal, a missing logind or
  polkit, a finished unit kept active, a direct D-Bus install while the broker
  waits, and a RAUC install whose client was killed. With `--shutdown` it runs one
  real power-off with a 10 s forced target deadline (the install is cut), then one
  with the image's drop-ins (a 2 h deadline; the drain waits for the install).
- `CERALIVE_RAUC_TEST_CONTAINER=<name> tests/real-rauc-admission.sh` checks the
  RAUC side against the RAUC a container ships, started through its packaged unit
  (`--mount=/run/rauc/mnt`, `MountFlags=slave`). It uses the broker's own witness:
  it must see the bundle mount when RAUC reports `idle` after rejecting a
  competing install, while PID 1's mount table shows nothing. It also covers a
  fenced direct D-Bus install refused before writing, and the same install
  retried and succeeding once the fence is gone. Under qemu-user, systemd can't
  set up the unit's mount namespace (226/NAMESPACE), so run it natively: the
  image's `rauc-service` package with RAUC 1.15.2 built for the host from the
  same sources.
- Both enter the container only through `ci/container-engine.py`, so it needs
  `--cpus` and `--memory` caps and no passed-through devices; a privileged
  container is accepted. Files go in with `cp`, never on stdin. The engine hides
  output written to a terminal, so redirect or pipe the test's output.
