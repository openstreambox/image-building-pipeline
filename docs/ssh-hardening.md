# First-boot SSH hardening

CeraLive images ship with a one-shot first-boot hardening service that brings SSH
to a safe baseline before sshd accepts its first connection. This page is the
source of truth for the **default-credentials and forced-password-change
behaviour** that the device-facing FIRST-BOOT guide (Task 17) presents to
operators.

## What runs, and when

| Artifact | Installed to | Role |
|----------|--------------|------|
| `ceralive-ssh-firstboot.sh` | `/usr/local/sbin/ceralive-ssh-firstboot` | the hardening script |
| `ceralive-ssh-firstboot.service` | `/etc/systemd/system/` | one-shot unit, `Before=ssh.service ssh.socket ceralive.service` |
| `ceralive-sshd-runtime.conf` | `/etc/ssh/sshd_config.d/00-ceralive-runtime.conf` | sshd's first drop-in: reads per-boot settings from `/run/ceralive-ssh/sshd_config.d/` |
| `ceralive-ci-uart-bootstrap.sh` | `/usr/local/sbin/ceralive-ci-uart-bootstrap` | data-only release-gate key bootstrap |
| `ceralive-ci-uart-bootstrap.service` | `/etc/systemd/system/` | opt-in 180-second UART oneshot |
| `ceralive-ci-uart-bootstrap-public.pem` | `/etc/ceralive/uart-bootstrap-public.pem` | public verifier for host-signed bootstrap requests |

Canonical sources live under `mkosi/runtime/`; they are installed (not
inlined) by `postinst-lib.sh::setup_ssh_firstboot`, enabled through the
services-enablement path. The unit is ordered **before** sshd so the first
inbound connection already sees a per-device host key and root-password login
already disabled. It is also ordered before the backend (`ceralive.service`),
which sets the default user's password at its start (see below).

Both SSH-gate units carry **`DefaultDependencies=no`** paired with an explicit
**`After=sysinit.target`**. `ssh.socket` is ordered `Before=sockets.target`
(early boot, before `basic.target`), so a unit that is `Before=ssh.socket` must
not inherit the implicit `After=basic.target` — that closes an `ssh.socket →
guard → basic.target → sockets.target → ssh.socket` ordering cycle and systemd
deletes `ssh.socket`'s start job, so SSH never comes up on any boot. But
`DefaultDependencies=no` also drops the implicit `After=sysinit.target`, and this
script does sysinit-phase-dependent work (`ssh-keygen -A` needs the seeded RNG;
the authorized-key store resolves the `ceralive` user/group and chowns to it;
`sshd -t` needs runtime paths). proof-11 proved that without `After=sysinit.target`
the unit races ahead of `systemd-sysusers`/`systemd-tmpfiles`/udev and fails under
`set -euo pipefail` — SSH down with **zero** ordering cycles. So each guard
re-adds `After=sysinit.target` by hand (the safe half of the default deps;
`sysinit.target` is ordered before `sockets.target`, so it never re-closes the
loop) but NEVER `After=basic.target`. The offline regression guard,
`tests/systemd-ordering-cycle.test.sh`, asserts BOTH zero cycles AND that each
guard is transitively ordered after `systemd-sysusers`/`systemd-tmpfiles`.

The script also **creates `/run/sshd` (mode `0755`) before its final `sshd -t`**.
`sshd -t` refuses to run without the privilege-separation directory `/run/sshd`,
exiting 255 with `Missing privilege separation directory: /run/sshd`. On a fresh
boot that directory does not exist yet — nothing in the image ships a `tmpfiles.d`
entry for it, so its only creator is `ssh.service`'s `RuntimeDirectory=sshd`, which
runs **after** this `Before=ssh.service` guard. Without pre-creating it, `sshd -t`
exits 255, `set -euo pipefail` fails the unit, and both `ssh.service` (the LAN sshd
on :22) and `ssh.socket` DEPEND-fail through their `RequiredBy=`, closing port 22 on
every boot — with **zero** ordering cycles and a healthy rest-of-system (proof-13
real-HW UART, 2026-07-16). This is a runtime failure inside the guard's script, not
a dependency-graph defect, so `systemd-ordering-cycle.test.sh` cannot see it; the
dedicated guard is `tests/ssh-firstboot-privsep.test.sh`, which asserts the
`/run/sshd` creation precedes `sshd -t` in the script (static) and reproduces the
empty-`/run` first boot end-to-end in a rootless namespace (runtime).

## The five scoped actions (SC4, nothing more)

1. **Per-device SSH host keys.** The image bakes shared host keys, so every
   flashed unit would otherwise present an identical fingerprint (a MITM hazard).
   On the device's first boot the script regenerates the keys with `ssh-keygen -A`
   and persists them under `/data/ceralive/ssh/host-keys/` (falling back to
   `/etc/ceralive` on an image with no `/data`). Persisting on `/data` keeps the
   identity stable across reboots **and** A/B OTA slot swaps: a freshly-activated
   slot still carrying the baked shared keys has its real identity restored from
   the store.
2. **Root password login disabled.** The script writes
   `/etc/ssh/sshd_config.d/99-ceralive-hardening.conf` containing
   `PermitRootLogin prohibit-password`. Key-based root is retained for recovery;
   only password authentication for root is refused. This file is rewritten on
   every boot so a fresh OTA slot is always hardened.
3. **Password-expired mark for the default user.** On the first boot of a card
   (guarded by a flag at `<state>/ssh-firstboot.done`), and only while the
   account is locked, the script runs `chage -d 0 ceralive`, which marks the
   account's password as expired. Setting a password clears the mark (`passwd`
   records the day of the change). The backend sets the password at its first
   start, after this unit, so the mark does not last to the first login (see
   "Default user" below). The mark is never put on an account that has a
   password, since nothing would clear it again: not when action 5 has just put
   the backend's entry onto the slot, not on a slot's entry that was left for
   the console, and not by a second run in the same boot. In each of these
   cases the flag is written all the same, so no later boot makes up for the
   mark. A boot without the data partition cannot read the flag: it sets no
   mark and writes no flag.
4. **Persistent authorized-key paths.** The script creates empty ceralive and
   root stores at `/data/ceralive/ssh/{authorized_keys,root_authorized_keys}` with
   mode `0600`, then links each account's slot-local `authorized_keys` path to its
   store. Operator keys therefore survive an A/B slot change. The factory image
   contains no authorized key.
5. **The default user's password entry comes from the backend's settings.**
   `/etc` belongs to the slot and the slot mirror copies `/etc/shadow`, so a slot
   can come up holding an older password than the one the backend keeps and
   shows (for example one the owner has since replaced). The backend saves the
   password together with the `/etc/shadow` entry it made for it, on the data
   partition. The script puts that entry onto the booted slot before sshd. Where
   it cannot know the right entry it does not guess: the account is locked until
   the backend sets a password, or password login over SSH is off for that boot.
   See "The default user's password entry" below.

## The default user's password entry

**Where it comes from.** `/data/ceralive/config.json`, the backend's settings
file (root's, mode `0600`). Two top-level strings matter: `ssh_pass`, the
password the backend shows in the SSH dialog, and `ssh_pass_hash`, the
`ceralive` password field of `/etc/shadow` as it was after the backend set that
password. The backend writes both in one atomic save. The script keeps no copy
of its own: there is no second file to go stale, and removing the settings
removes the entry with them.

**How it is read.** One `python3 -I` process opens the file once, read-only,
takes both fields from that one read, compares the entry with the slot's and
pipes it to `chpasswd -e`. The entry is a password hash: the script never holds
it in a shell variable, an argument, the environment or a file of its own, the
process prints nothing and can leave no core file (its own limit, and
`LimitCORE=0` on the unit), and the script switches shell tracing off as its
first command. `chpasswd` replaces `/etc/shadow` through its own temporary
file in `/etc`, with the owner and mode of `/etc/shadow`, and leaves the
previous content in `/etc/shadow-` (see Limits). The image installs no program
that collects core dumps; one that takes them through a pipe would not be held
back by the limit. **The script never writes, moves or removes the settings file.**

The file is read as strictly as the backend reads it: UTF-8 without a byte
order mark, one JSON object, no member named twice at any depth, no `NaN` or
`Infinity`. The backend sets a file aside that fails any of these and starts
without a password, so the script takes no entry from such a file either. The
file is opened as the backend opens it, with no link followed on any directory
of the path, and it is not used if its size, its modification time or its
change time differ before and after the read; the backend waits in both
cases, and for the script they are row 6. The backend's own check is the same
without the change time, so there the script is the stricter one for one boot.
In two more corners it is stricter and locks the account until the backend's
step, where the backend would read the file: nesting deeper than python's
limit, and a whole number of more than 4,300 digits. A file that is
well-formed JSON and fails the backend's settings schema is another case: the
backend replaces it, but carries both fields over into the new file, so the
script takes the entry from it and that entry stays the right one.

**Which entry is put on.** Only one that is exactly what this image's `passwd`
writes: yescrypt, 73 characters, `$y$`, the cost parameters (`j9T` as shipped;
`j75`, `j85`, `j7T`, `j8T` and `jAT` to `jFT` for the ten other cost factors
`passwd` can be set to), a salt of 22 characters and a hash of 43, in the
characters `./0-9A-Za-z`. Nothing stands in front of the `$y$` (so never a lock
mark `!` or `*`) and nothing behind the hash, and the entry counts only
together with a non-empty `ssh_pass`.

Two checks in the last layer of the image build, after every package is
installed, keep image and script together. `assert_ssh_password_scheme` stops
the build unless every `pam_unix.so` password line of
`/etc/pam.d/common-password` makes `passwd` write yescrypt (a comment does not
count, a second scheme beside it is refused). `assert_backend_ssh_settings`
stops it unless the packaged backend's settings schema holds `ssh_pass` and
`ssh_pass_hash` side by side. It reads the schema in the form the backend's
bundler writes it, so a change of that form stops a build as well, on purpose.
A renamed field or another scheme therefore fails a build and never locks
boxes in the field.

**At boot.** The password step is the first thing `ceralive-ssh-firstboot`
does, once per boot. It first switches password login over SSH off for the boot
(a file under `/run`, see below) and writes a flag under `/run`; only a settled
entry switches it back on. A step that is cut off by the unit's start timeout
therefore leaves password login off (and sshd does not start, since the unit
failed), and a second run in the same boot (a restart by hand, or
`systemctl start ssh` after the unit failed) never touches an account the
backend may have set since.

| # | The boot | What the script does | Password login over SSH |
|---|----------|----------------------|-------------------------|
| 1 | The slot has the settings' entry (the usual boot) | nothing | on |
| 2 | The slot has another entry: a slot written by an update, a mirrored slot with an older entry, or a password that was set on this slot and not saved | puts the settings' entry onto the slot (`chpasswd -e`) and reads it back | on, with the password the backend shows |
| 3 | The settings hold no password to put back: no `config.json` (the first boot of a card, wiped data), a file that is not the strict JSON described under "How it is read", no non-empty string `ssh_pass`, or no `ssh_pass_hash` in the form above | locks the account (`usermod -p '!'`, which also drops the slot's old hash; an entry that is already only a lock is left alone) | on; no password works until the backend has set one |
| 4 | The settings' entry cannot be put onto the slot: `chpasswd -e` fails or does not come back within 30 s, or the slot does not hold the entry afterwards | locks the account, as in row 3 | on; no password works until the backend has set it |
| 5 | Row 3 or 4, and the lock fails too | goes on with the rest of the hardening | **off for that boot** |
| 6 | Nobody can vouch for the settings: `config.json` is there and is a link or reached through one, not a plain file, not owned by root, writable by group or others, larger than 8 MiB, unreadable, changed while it was read, or on the slot's own file system; there is none and the place for it is on the slot's own file system (a data partition that went away after the mount check); `/etc/shadow` cannot be read; or `python3` does not start | leaves the slot's entry alone | **off for that boot** |
| 7 | Data partition not mounted, whatever `/etc/fstab` says | leaves the slot's entry alone and skips `chage -d 0` | **off for that boot** |
| 8 | Lab debug image | nothing; the injected password stays | on |

A password step that did not settle never leaves password login over SSH on
with the slot's older entry: a failed `chpasswd -e` is row 4 (locked), and a
lock that fails as well is row 5 (off). In rows 6 and 7 the slot's entry is
kept on purpose, for the console, and in row 5 it is still there because the
lock failed. In all three, password login over SSH is off instead.

**Without its data partition the box takes no password login over SSH.** That
is every boot in which `/data` is not mounted; every image built here has one,
and the script does not ask `/etc/fstab` whether this one should. A second
test stands behind the mount check: settings that lie on the same file system
as `/etc/shadow`, as a file under the mount point would, are never used, and
finding none in such a place is not taken for a box without a password (row
6). The lab debug image is the one exception: it keeps its injected password
on every boot (row 8). Key login
then goes by the fallback key stores under `/etc/ceralive` on the slot, since
the usual ones live on the data partition too (action 4). They hold a support
key if the image was built with one, and any key that was added during an
earlier boot without the data partition. Such a key still logs in; no other
does. The console takes the password this slot last had, and `sudo` works with
it. Nothing switches password login back on in that boot, also if the
partition is mounted later by hand.

**The file under `/run`.** `/run/ceralive-ssh/sshd_config.d/10-no-password-login.conf`
holds `PasswordAuthentication no` and `KbdInteractiveAuthentication no`. sshd
reads it through `/etc/ssh/sshd_config.d/00-ceralive-runtime.conf`, its first
drop-in, and keeps the first value it reads, so no later file switches password
login back on. `/run` is a tmpfs: the file needs no writable root and is gone
after a reboot. Before it finishes, the script reads sshd's effective settings
for a connection of the default user from the local host (`sshd -T -C`). If
password login must be off and sshd would still take a password or ask for one
keyboard-interactively, the unit fails and sshd does not start. That read is of
one connection: a `Match` block added by hand for other addresses is not seen
by it. The image ships none.

**When the root file system is full or read-only.** The password step does not
fail the unit: a failed `chpasswd` or `usermod` leaves `/etc/shadow` as it was
(both replace it by rename), which is row 4 or 5. The script's own writes under
`/etc` that follow (the hardening drop-in, host keys, key links) still fail the
unit as before, and sshd then does not start on that boot.

**Limits.**

- *A Reset whose save fails.* Reset sets the new password on the slot first and
  saves the settings after. If the save fails, the new password works for the
  rest of that boot, and the next boot puts the settings' entry back: the
  previous password logs in again and is the one the dialog shows. The backend
  reports the Reset as failed and does not undo it; a later save of the
  settings in the same boot stores the new password after all.
- *Settings from before `ssh_pass_hash` existed, or with an entry in another
  scheme.* They count as row 3: the account is locked at each boot until the
  backend's start step sets the stored password again (seconds; the whole boot,
  console included, if the backend does not start). This ends with the first
  save of the settings by a backend that writes the entry.
- *An emptied `ssh_pass`.* The account stays locked, at every boot, until the
  owner presses Reset in the SSH dialog. The backend makes no new password by
  itself for a field that is there and empty.
- *A settings file edited by hand so that the two fields disagree.* The entry
  is put on as it is. The password it stands for logs in and the one the dialog
  shows does not, until Reset. Only root can write the file.
- *The backend's own `passwd` failing at its start step.* That step only runs
  when the slot does not have the settings' entry, which after this script
  means rows 3 to 6. The backend reports the failure and goes on. After rows 3
  and 4 the worst state is a locked account: no password logs in, over SSH or
  at the console, and the dialog shows one that does not work, until a later
  start or a Reset succeeds. After rows 5 and 6 the slot's older entry is still
  there and logs in at the console; over SSH no password logs in, since
  password login stays off for that boot whatever the backend's step does.
- *A locked account and no backend.* On a boot that locks the account (rows 3
  and 4), the console has no password either until the backend has started, as
  on a fresh card.
- *An older password at the console.* On a boot of rows 6 and 7 (settings
  nobody can vouch for, or no data partition) the script leaves the entry this
  slot has. If that entry is a usable password, it may still log in at the
  console until the backend replaces it. On a slot that has not booted since
  the password was changed, that is the older one. It logs in at the console
  only, never over SSH. If the slot's entry is locked, it stays locked unless
  the backend sets a password. The stricter form, no password at the console in those two states
  either, is a `lock_default_user` call in front of the `return 1` in each of
  the two branches of `settle_password_entry` that log "keeps the entry this
  slot has, for the console". A box without its data partition would then have
  no password login at all until it boots with the partition again.
- *`/etc/shadow-`.* `passwd`, `chpasswd` and `usermod` leave the file's previous
  content there, root-only. The slot mirror copies it with the rest of `/etc`.
  Nothing reads it for a login, and the script leaves it alone.

Tests: `tests/ssh-firstboot-password-entry.test.sh` runs the unmodified script
through each row above in a rootless namespace (made-up entries, a settings
file in the form the backend writes, traced runs) and both build checks against
fixtures. CI sets `CERALIVE_RUN_SSH_GUARD_NAMESPACE_CONTRACT=required`, so a
runner that cannot make the namespace fails the job instead of skipping the
runs. One rule is pinned in the source only: a settings file that changes
while it is read cannot be staged without a race, so the test checks that the
script compares the file's size and times before and after the read. `tests/remote-access.bats` checks the `/run` file against the real sshd.

   Because the link is made on every boot, a key written into a root slot at
   `/root/.ssh/authorized_keys` is replaced before sshd reads it. Image keys
   reach the store only through the seed
   `/usr/share/ceralive/ssh/root_authorized_keys.seed`, which
   `ceralive-ssh-key-seed.service` appends once per device after this script
   has created the store. A build sets the seed from
   `CERALIVE_SSH_ROOT_KEYS_FILE`; for an image that is already built,
   `tools/reseed-root-keys.sh --keys FILE --image RAW` replaces it on both root
   slots (and `--show` prints what each slot would seed). The seed flag lives on
   `/data`, so a new seed takes effect on a freshly written card, not by OTA on
   a device that was already seeded.

The release gate adds `ceralive.ci_uart=1` for one boot. That condition starts a
non-restarting UART service with a device-enforced 180-second timeout. It accepts
one strict signed data record and verifies it with the baked public key, then
requires its fresh device-generated nonce, the candidate commit from
`/etc/ceralive/image-build-commit`, and an expiry no more than one hour after the
signed host epoch. Consumed nonces and a non-decreasing epoch floor persist under
`/data/ceralive/ssh`, preventing replay and clock rollback from restoring an
expired key. Only then does it write a restricted root key plus a fresh challenge
marker recording the challenge and candidate commit. It accepts no shell command.
The signing private key stays mode `0600` on the dedicated runner, is
preflight-matched to the baked public key, and is not an SSH credential. The
provisioning helper selects that key explicitly for SSH, verifies the same
challenge and commit over the network, then removes the exact key and marker
after the gate. Before every
planned RAUC reboot, the authenticated harness arms a one-use retention marker;
first-boot hardening consumes it before sshd starts. Any later boot without that
marker removes the CI key and access marker before sshd, so interrupted cleanup
and wall-clock rollback cannot revive expired access.

After applying the drop-in the script runs `sshd -t` to validate the resulting
config, so a malformed drop-in can never wedge sshd's startup.

## Default credentials operators must know

- **`ssh.service` is DISABLED by default on production images.** The systemd
  enablement of SSH is gated on `CERALIVE_DEBUG_IMAGE`
  (`postinst-lib.sh::configure_ssh_enablement`, called from `configure_services`).
  A production build (`CERALIVE_DEBUG_IMAGE=0`, the default) ships `ssh.service`
  **not enabled** — sshd does not start at boot. The operator turns SSH on from the
  CeraUI UI (Settings → Developer → "SSH Access"), which then shows the current
  plaintext SSH password. **This is not "the boot-generated password"** — CeraUI
  never mints exactly one password at boot and holds it in reserve for this
  moment. What the UI shows is whichever of three things produced the device's
  CURRENT `config.ssh_pass`: (a) a value already persisted from a previous boot
  (re-applied to the OS account on THIS boot if `/etc/shadow` drifted, never
  regenerated — `ensureSshPasswordSynced()`), (b) a fresh one minted
  unconditionally on the first boot that has never had one at all
  (`ensureSshPasswordProvisioned()`), or (c) a fresh one minted by an explicit
  operator "Reset SSH Password" action. All three go through the same
  `mintAndApplySshPassword()` path in CeraUI and land in `config.ssh_pass` as
  plaintext (see `CeraUI/docs/device-access-credentials.md` §3-4 for the full,
  source-verified lifecycle, boot-wiring order, and the OTA re-sync behavior).
  In practice, on a device's very first-ever boot the value an operator sees IS
  the boot-minted one — but describing that as "the" mechanism is wrong for
  every subsequent boot of the same device, where the UI is showing a
  persisted-and-restored credential, not a new boot-time mint. The base OS layer installs `openssh-server`, and Debian's postinst preset would enable
  `ssh.service`, so the production branch **actively disables** `ssh.service`/
  `ssh.socket` rather than merely skipping the enable — otherwise the base-layer
  preset would leave SSH enabled. A **debug** image (`CERALIVE_DEBUG_IMAGE=1`) keeps
  the historical **enabled-by-default** behavior, alongside its predefined debug
  password (below). `ceralive-ssh-firstboot.service` still runs its one-shot
  hardening pass whenever SSH is eventually started, on both image kinds.
- **Default user:** `ceralive` (member of `sudo` and the streaming hardware
  groups). The image ships it **password-locked** (`passwd -l`, set in
  `customize/users.sh`) — there is **no shipped default password**. `root` is
  password-locked too.
- Because the account is locked, password SSH login is impossible until a
  password is set. The backend sets one: at its first start it makes a random
  password on the device, applies it with `passwd` (on stdin) and shows it to the
  signed-in owner in the web interface's SSH dialog. At every later start it puts
  that stored password back whenever the account's entry differs from it (a
  locked account included). A password set by hand with `passwd` therefore lasts
  until the next backend start.
- Setting a password clears the `chage -d 0` mark, and this unit is ordered
  before the backend, so the mark is always set first and cleared by the
  backend's step. The first password is never left expired: the first login with
  the shown password asks for no new one.
- **Lab-only debug images:** `CERALIVE_DEBUG_IMAGE=1` plus an encrypted
  `CERALIVE_DEBUG_PASSWORD_HASH` creates `/etc/ceralive/debug-image`, unlocks
  `ceralive`, retains that injected password across the first-boot service, **and
  enables `ssh.service` by default** (per the enablement gate above). The build
  rejects a hash without the lab flag, and production builds never receive either
  input. Do not use this mode for fleet artifacts.
- **The same flag also selects the package set** (todo 32): a debug image installs
  `manifests/packages/development.delta.list` on top of the production set —
  `python3`, `strace`, `tcpdump` and the fifteen `debug-toolset` diagnostics. That
  is a second reason this mode is bench-only: an image carrying an unlocked
  password, an enabled sshd AND a full diagnostic toolchain must never be
  published. The flag is normalized and validated in `lib/orchestrate.sh` before
  the package set is resolved, so an out-of-range value aborts the build rather
  than silently producing a production package set under a debug label.
- **On production, SSH is off until the operator enables it.** The device is still
  reachable on the LAN — CeraUI serves the control plane over HTTP/HTTPS and the
  appliance answers at its selected mDNS hostname after it joins a shared LAN:
  `ceralive.local`, then `ceralive2.local`, `ceralive3.local`, and so on when
  collisions exist. Once the operator enables SSH from the UI, root retains
  key-based access for recovery. The isolated setup AP address is not accepted as
  proof of LAN-visible mDNS ownership. **Debug images** leave SSH reachable from
  first boot.

## Idempotency

- Action (2) is deterministic and re-applied every boot (cheap, keeps every slot
  hardened).
- Actions (1) and (3) are once-only: the persisted host-key store and the
  `ssh-firstboot.done` flag make every subsequent boot a clean no-op.
- Action (4) is idempotent and keeps the same `/data` file across both slots.
- Action (5) runs once per boot (a flag under `/run`) and changes the account
  only when the slot's entry differs from the settings' or must not log in.

## Out of scope (deliberately)

No `fail2ban`, no UFW, no auditd, no key-only enforcement for the `ceralive`
user. SC4 locks the scope to exactly the five actions above.
