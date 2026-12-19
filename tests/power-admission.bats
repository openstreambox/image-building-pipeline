#!/usr/bin/env bats
# Power admission broker: installer, unit and rule contracts, and the broker's
# hardware-free socket/pty/lock contracts (tests/power-admission-contract.py).
setup() { ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"; P="$ROOT/mkosi/runtime/power"; }

@test "power admission: broker socket, terminal prompt, fencing, draining and logind submission" {
  # Its own TMPDIR, so whatever the contracts leave behind is visible, and a
  # long one (over 100 bytes), so no socket path may grow with it.
  scratch="$(mktemp -d)/tmpdir-padded-to-a-long-path-$(printf '%080d' 0)"
  mkdir "$scratch"
  run env TMPDIR="$scratch" timeout 180 python3 "$ROOT/tests/power-admission-contract.py"
  leftovers="$(ls -A "$scratch")"
  rm -rf "$(dirname "$scratch")"
  [ "$status" -eq 0 ]
  [ -z "$leftovers" ]
}

@test "power admission: installer stages broker, client, units, group and rule" {
  run bash -euc '
    source "$1/mkosi/customize/postinst.d/services.sh"
    CERALIVE_RUNTIME_SRC="$1/mkosi/runtime"; CERALIVE_POWER_ROOT="$2"
    enable_service() { echo "$1" >> "$CERALIVE_POWER_ROOT/enabled"; }
    setup_power_operators() { echo operators >> "$CERALIVE_POWER_ROOT/enabled"; }
    setup_power_admission
  ' _ "$ROOT" "$BATS_TEST_TMPDIR"
  [ "$status" -eq 0 ]
  local r="$BATS_TEST_TMPDIR"
  [ "$(stat -c %a "$r/usr/libexec/ceralive/ceralive-power-broker")" = 755 ]
  [ "$(stat -c %a "$r/usr/bin/ceralive-poweroff")" = 755 ]
  [ "$(readlink "$r/usr/bin/ceralive-reboot")" = ceralive-poweroff ]
  for unit in ceralive-power.socket ceralive-power.service ceralive-write-drain.service; do
    [ "$(stat -c %a "$r/etc/systemd/system/$unit")" = 644 ]
  done
  [ "$(stat -c %a "$r/etc/polkit-1/rules.d/60-ceralive-power-broker.rules")" = 644 ]
  [ "$(stat -c %a "$r/usr/lib/sysusers.d/ceralive-power.conf")" = 644 ]
  grep -qx operators "$r/enabled"
  grep -qx ceralive-power.socket "$r/enabled"
  grep -qx ceralive-power.service "$r/enabled"
  grep -qx ceralive-write-drain.service "$r/enabled"
}

@test "power admission: one broker instance on a root:ceralive-power 0660 socket" {
  grep -qx 'Accept=no' "$P/ceralive-power.socket"
  grep -qx 'ListenStream=/run/ceralive-power/request.sock' "$P/ceralive-power.socket"
  grep -qx 'SocketUser=root' "$P/ceralive-power.socket"
  grep -qx 'SocketGroup=ceralive-power' "$P/ceralive-power.socket"
  grep -qx 'SocketMode=0660' "$P/ceralive-power.socket"
  grep -qx 'ExecStart=/usr/bin/python3 -I /usr/libexec/ceralive/ceralive-power-broker' "$P/ceralive-power.service"
  grep -qx 'Restart=always' "$P/ceralive-power.service"
  grep -qx 'StartLimitIntervalSec=0' "$P/ceralive-power.service"
  ! grep -q '^User=' "$P/ceralive-power.service"
}

@test "power admission: only the broker's exact unit may skip block locks, and never for halt" {
  local rule="$P/60-ceralive-power-broker.rules"
  grep -Fq 'subject.user == "root" && subject.system_unit == "ceralive-power.service"' "$rule"
  [ "$(grep -c 'polkit.Result.YES' "$rule")" -eq 1 ]
  grep -Fq 'action.id != "org.freedesktop.login1.halt-ignore-inhibit")' "$rule"
  grep -Fq 'return polkit.Result.NO;' "$rule"
  [ "$(grep -oE '"org\.freedesktop\.[a-z0-9.-]+"' "$rule" | sort -u | tr -d '"' | tr '\n' ' ')" = \
    "org.freedesktop.login1.halt-ignore-inhibit org.freedesktop.login1.power-off-ignore-inhibit org.freedesktop.login1.reboot-ignore-inhibit " ]
  ! grep -Eq 'isInGroup|subject\.(local|active|session)' "$rule"
}

@test "power admission: the shutdown drain stops before writers and networking, with no stop timeout of its own" {
  local u="$P/ceralive-write-drain.service"
  for writer in rauc.service ceralive-slot-sync.service \
      NetworkManager.service ModemManager.service; do
    grep -E '^After=' "$u" | grep -qw "$writer"
  done
  # CeraUI's transient units (the OS-stage guard and the package-install unit)
  # order themselves Before= the drain. Naming one in any directive here pins
  # the stopped unit: it can't start again by its name in that boot.
  for transient in ceralive-os-stage-guard.service ceralive-software-update.service; do
    [ "$(grep -Ev '^[[:space:]]*([#;]|$)' "$u" | grep -cw "$transient")" -eq 0 ]
  done
  grep -qx 'TimeoutStopSec=infinity' "$u"
  grep -qx 'ExecStop=/usr/bin/python3 -I /usr/libexec/ceralive/ceralive-power-broker drain' "$u"
  grep -qx 'RemainAfterExit=yes' "$u"
}

@test "power admission: the shutdown drain starts early in boot, not after the boot health chain" {
  # A shutdown queued while the drain's start job still waits cancels that job,
  # and then no drain ExecStop runs. The drain's start may therefore wait only
  # for units that start quickly; boot-only oneshots (health check, mark-good,
  # boot.scr sync, dpkg recovery) finish before it could ever start, so an
  # ordering against them protects nothing and only delays it.
  run python3 - "$ROOT/mkosi" <<'PY'
import pathlib, sys
units = {}
for path in pathlib.Path(sys.argv[1]).rglob('*'):
    if path.suffix in ('.service', '.target') and path.is_file():
        units.setdefault(path.name, []).append(path)
def text(name):
    return '\n'.join(path.read_text() for path in units.get(name, []))
def after(name):
    return {dep for line in text(name).splitlines() if line.startswith('After=') for dep in line[6:].split()}
def at_boot(name):
    # Only units in the boot transaction delay a start; on-demand units (no
    # [Install], e.g. slot sync) and transient ones don't.
    return name.endswith('.target') or 'WantedBy=' in text(name)
seen, todo = set(), ['ceralive-write-drain.service']
while todo:
    for dep in after(todo.pop()) - seen:
        seen.add(dep)
        if at_boot(dep):
            todo.append(dep)
seen = {name for name in seen if at_boot(name)}
slow = {'ceralive-healthcheck.service', 'ceralive-mark-good.service', 'boot-complete.target',
        'ceralive-boot-script-sync.service', 'ceralive-dpkg-recover.service', 'ceralive.service'}
bad = sorted(seen & slow)
print(' '.join(bad))
sys.exit(1 if bad else 0)
PY
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "power admission: the broker never runs systemctl power verbs or starts a target" {
  local b="$P/ceralive-power-broker.py"
  # Target names may be read (the job queue); none is started or isolated.
  run grep -Eq "'(start|isolate)',[^]]*\.target'|'systemctl', *'(poweroff|reboot|halt|kexec)'|replace-irreversibly" "$b"
  [ "$status" -eq 1 ]
  grep -Fq "'PowerOffWithFlags'" "$b"
  grep -Fq "'RebootWithFlags'" "$b"
}

@test "power admission: operators are a group; the remote layer adds its user without creating accounts elsewhere" {
  grep -qx 'g ceralive-power -' "$P/ceralive-power.sysusers.conf"
  run grep -q '^m ' "$P/ceralive-power.sysusers.conf"
  [ "$status" -eq 1 ]
  grep -qx 'm ceralive-tailscale ceralive-power' "$ROOT/mkosi/runtime/remote-access/ceralive-tailscale.sysusers.conf"
  grep -q 'usermod -aG ceralive-power ceralive' "$ROOT/mkosi/customize/postinst.d/services.sh"
}

@test "power admission: RAUC refuses to start writing while a power-off is pending" {
  local h="$ROOT/mkosi/runtime/rauc/ceralive-pre-install"
  [ -x "$h" ]
  local d="$BATS_TEST_TMPDIR/fence.d"
  CERALIVE_POWER_FENCE_DIR="$d" run "$h"
  [ "$status" -eq 0 ]
  mkdir -p "$d"
  CERALIVE_POWER_FENCE_DIR="$d" run "$h"
  [ "$status" -eq 0 ]
  for owner in broker shutdown; do
    echo x > "$d/$owner"
    CERALIVE_POWER_FENCE_DIR="$d" run "$h"
    [ "$status" -ne 0 ]
    [[ "$output" == *"pending ($owner)"*"refused before writing"* ]]
    rm "$d/$owner"
  done
  # A fence being written (atomic rename pending) doesn't count on its own.
  echo x > "$d/broker.new"
  CERALIVE_POWER_FENCE_DIR="$d" run "$h"
  [ "$status" -eq 0 ]
  # Every place that writes RAUC's system.conf runs it, and installs it.
  for f in mkosi/platform/boot/install-boot.sh mkosi/customize/rauc-setup.sh \
      mkosi/platform/x86/install-x86-boot.sh mkosi/platform/x86/install-x86-grub.sh mkosi/runtime/rauc/system.conf; do
    grep -qx 'pre-install=/usr/lib/rauc/ceralive-pre-install' "$ROOT/$f"
  done
  for f in mkosi/platform/boot/install-boot.sh mkosi/customize/rauc-setup.sh \
      mkosi/platform/x86/install-x86-boot.sh mkosi/platform/x86/install-x86-grub.sh; do
    grep -q 'ceralive-pre-install" .*/usr/lib/rauc/ceralive-pre-install\|ceralive-pre-install" /usr/lib/rauc/ceralive-pre-install' "$ROOT/$f"
  done
}

@test "power admission: the power targets force the action only after a 2 h backstop" {
  local conf="$P/60-ceralive-wait-for-writes.conf"
  grep -qx 'JobTimeoutSec=2h' "$conf"
  # The installer appends each target's own forced action; the shared file names none.
  [ -z "$(grep -E '^JobTimeoutAction=' "$conf")" ]
  run bash -euc '
    source "$1/mkosi/customize/postinst.d/services.sh"
    CERALIVE_RUNTIME_SRC="$1/mkosi/runtime"; CERALIVE_POWER_ROOT="$2"
    enable_service() { :; }; setup_power_operators() { :; }
    setup_power_admission
  ' _ "$ROOT" "$BATS_TEST_TMPDIR"
  [ "$status" -eq 0 ]
  for t in poweroff reboot halt; do
    local got="$BATS_TEST_TMPDIR/etc/systemd/system/$t.target.d/60-ceralive-wait-for-writes.conf"
    [ "$(head -n "$(wc -l < "$conf")" "$got")" = "$(cat "$conf")" ]
    [ "$(tail -n 1 "$got")" = "JobTimeoutAction=$t-force" ]
    [ "$(grep -c '^JobTimeout' "$got")" -eq 2 ]
  done
  # The drain reads the writers' io.stat as progress: the units it measures
  # carry IO accounting, rauc.service through a drop-in.
  cmp "$P/60-ceralive-io-accounting.conf" "$BATS_TEST_TMPDIR/etc/systemd/system/rauc.service.d/60-ceralive-io-accounting.conf"
  grep -qx 'IOAccounting=yes' "$P/60-ceralive-io-accounting.conf"
  for unit in ceralive-slot-sync.service ceralive-boot-script-sync.service; do
    grep -qx 'IOAccounting=yes' "$ROOT/mkosi/runtime/$unit"
  done
}

@test "power admission: activation writers stop only after the drain; boot.scr sync is checked, not ordered" {
  grep -E '^After=' "$P/ceralive-write-drain.service" | grep -qw ceralive-rauc-activate.service
  # Boot-only: it has finished before the drain could start after it. The
  # broker and the drain still count it as a writer while it runs.
  [ -z "$(grep -E '^After=' "$P/ceralive-write-drain.service" | grep -w ceralive-boot-script-sync.service)" ]
  grep -Fq "'ceralive-boot-script-sync.service')" "$P/ceralive-power-broker.py"
  grep -qx 'Before=ceralive-write-drain.service' "$ROOT/mkosi/runtime/ceralive-rauc-arm@.service"
}

@test "power admission: every RAUC config source runs the pre-install fence, and every handler installer installs it" {
  cd "$ROOT"
  # Every tracked file outside tests and docs that configures the post-install
  # handler also configures the pre-install fence, right before it.
  local sources installers f
  sources="$(git grep -l -e 'post-install=/usr/lib/rauc/ceralive-post-install' -- ':!tests/*' ':!docs/*')"
  [ "$(printf '%s\n' "$sources" | grep -c .)" -ge 6 ]
  for f in $sources; do
    grep -B1 -x 'post-install=/usr/lib/rauc/ceralive-post-install' "$f" | grep -qx 'pre-install=/usr/lib/rauc/ceralive-pre-install' \
      || { echo "no pre-install fence in $f"; return 1; }
  done
  # Every place that installs the post-install handler installs the fence too.
  installers="$(git grep -l -E 'install .*ceralive-post-install' -- ':!tests/*' ':!docs/*')"
  [ "$(printf '%s\n' "$installers" | grep -c .)" -ge 5 ]
  for f in $installers; do
    grep -Eq 'install .*ceralive-pre-install' "$f" || { echo "pre-install handler not installed by $f"; return 1; }
  done
}

@test "power admission: a hung D-Bus daemon costs a property read 5 s, not get-property's 25 s" {
  # systemd 257's `busctl get-property` ignores --timeout and waits the 25 s
  # D-Bus default; `busctl call` ends at its --timeout. This busctl behaves so
  # for RAUC and logind both hung, and logs every call.
  bin="$BATS_TEST_TMPDIR/bin"; mkdir -p "$bin"
  cat >"$bin/busctl" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >>"${BUSCTL_LOG:?}"
for arg; do [ "$arg" = get-property ] && exec sleep 25; done
for arg; do case "$arg" in --timeout=*) timeout="${arg#--timeout=}" ;; esac; done
sleep "${timeout:-25}"
echo 'Call failed: Connection timed out' >&2
exit 1
SH
  printf '#!/bin/sh\necho running\n' >"$bin/systemctl"
  chmod +x "$bin/busctl" "$bin/systemctl"
  run env PATH="$bin:$PATH" BUSCTL_LOG="$BATS_TEST_TMPDIR/calls" CERALIVE_POWER_RUN_DIR="$BATS_TEST_TMPDIR/run" \
    python3 -I - "$P/ceralive-power-broker.py" <<'PY'
import importlib.util, sys, time
spec = importlib.util.spec_from_file_location('broker', sys.argv[1])
broker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(broker)
for name, read, unreadable in (('operation', broker.rauc_operation_busy, True),
                               ('progress', broker.rauc_progress, None),
                               ('logind', broker.shutdown_in_flight, ['(logind state unreadable)'])):
    started = time.monotonic()
    value = read()
    took = time.monotonic() - started
    print(f'{name} {took:.1f} s {value!r}')
    assert value == unreadable, (name, value)
    assert took < 8, (name, took)
PY
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(grep -c -- ' call de.pengutronix.rauc / org.freedesktop.DBus.Properties Get ss de.pengutronix.rauc.Installer ' "$BATS_TEST_TMPDIR/calls")" -eq 2 ]
  grep -q -- '--timeout=5 call org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.DBus.Properties Get ss org.freedesktop.login1.Manager PreparingForShutdown$' "$BATS_TEST_TMPDIR/calls"
  ! grep -q get-property "$BATS_TEST_TMPDIR/calls"
}

# A SIGSTOPped RAUC makes every Operation and Progress read end at its 5 s
# timeout, so a drain round takes about 11 s. The contract fakes those reads on
# a fake clock across several round phases.
@test "power admission: with RAUC hung the drain still prints a status line about every 30 s" {
  run env TMPDIR="$BATS_TEST_TMPDIR" timeout 60 python3 "$ROOT/tests/power-admission-contract.py" \
    DrainHungRauc.test_status_lines_come_about_every_30_s_with_11_s_rounds
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "power admission: with RAUC hung the drain cuts the stalled install 600 to 615 s after it starts" {
  run env TMPDIR="$BATS_TEST_TMPDIR" timeout 60 python3 "$ROOT/tests/power-admission-contract.py" \
    DrainHungRauc.test_a_hung_install_is_cut_within_615_s_of_the_drain_start
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "power admission: with RAUC hung a slot sync that writes during a hung read is not cut early" {
  run env TMPDIR="$BATS_TEST_TMPDIR" timeout 120 python3 "$ROOT/tests/power-admission-contract.py" \
    DrainHungRauc.test_a_slot_sync_that_writes_during_a_hung_read_keeps_its_window
  echo "$output"
  [ "$status" -eq 0 ]
}
