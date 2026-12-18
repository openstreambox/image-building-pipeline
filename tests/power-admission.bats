#!/usr/bin/env bats
# Power admission broker: installer, unit and rule contracts, and the broker's
# hardware-free socket/pty/lock contracts (tests/power-admission-contract.py).
setup() { ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"; P="$ROOT/mkosi/runtime/power"; }

write_bundle_manifest() {
  printf '[update]\nversion=%s\n\n[image.%s]\nfilename=payload\n' \
    "$1" "${2:-rootfs}" > "$RAUC_BUNDLE_MOUNT_POINT/manifest.raucm"
}

setup_rauc_handler() {
  handler="$ROOT/mkosi/runtime/rauc/ceralive-pre-install"
  export CERALIVE_POWER_FENCE_DIR="$BATS_TEST_TMPDIR/fence.d"
  export CERALIVE_RAUC_RUNTIME_DIR="$BATS_TEST_TMPDIR"
  export CERALIVE_OS_RELEASE_VERSION_FILE="$BATS_TEST_TMPDIR/os-release-version"
  export RAUC_BUNDLE_MOUNT_POINT="$BATS_TEST_TMPDIR/bundle"
  export RAUC_TARGET_SLOTS='1 2' RAUC_IMAGE_CLASS_1=rootfs
  unset RAUC_IMAGE_CLASS_2
  export RAUC_TRANSACTION_ID=66d93bf6-8783-4ba7-aba2-459c647dc74c
  permit="$CERALIVE_RAUC_RUNTIME_DIR/ceralive-rauc-downgrade-$RAUC_TRANSACTION_ID"
  mkdir "$RAUC_BUNDLE_MOUNT_POINT"
  printf '2031.10.12000\n' > "$CERALIVE_OS_RELEASE_VERSION_FILE"
  write_bundle_manifest 2031.10.12000
}

authorize_downgrade() {
  (umask 077; printf '%s %s\n' "$1" "$2" > "$permit")
}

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

@test "power admission: the shutdown drain stops before writers and networking, with no deadline" {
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
  ! grep -Eq "'(poweroff|reboot|halt)\.target'|'systemctl', *'(poweroff|reboot|halt)'|replace-irreversibly" "$b"
  grep -Fq "'PowerOffWithFlags'" "$b"
  grep -Fq "'RebootWithFlags'" "$b"
}

@test "power admission: operators are a group; the remote layer adds its user without creating accounts elsewhere" {
  grep -qx 'g ceralive-power -' "$P/ceralive-power.sysusers.conf"
  ! grep -q '^m ' "$P/ceralive-power.sysusers.conf"
  grep -qx 'm ceralive-tailscale ceralive-power' "$ROOT/mkosi/runtime/remote-access/ceralive-tailscale.sysusers.conf"
  grep -q 'usermod -aG ceralive-power ceralive' "$ROOT/mkosi/customize/postinst.d/services.sh"
}

@test "power admission: RAUC refuses to start writing while a power-off is pending" {
  setup_rauc_handler
  [ -x "$handler" ]
  local d="$CERALIVE_POWER_FENCE_DIR"
  run "$handler"
  [ "$status" -eq 0 ]
  mkdir -p "$d"
  run "$handler"
  [ "$status" -eq 0 ]
  for owner in broker shutdown; do
    echo x > "$d/$owner"
    run "$handler"
    [ "$status" -ne 0 ]
    [[ "$output" == *"pending ($owner)"*"refused before writing"* ]]
    rm "$d/$owner"
  done
  # A fence being written (atomic rename pending) doesn't count on its own.
  echo x > "$d/broker.new"
  run "$handler"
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

@test "RAUC version admission: newer builds and equal-version repairs are allowed" {
  setup_rauc_handler
  run "$handler"
  [ "$status" -eq 0 ]
  [[ "$output" != *os_downgrade_override* ]]
  write_bundle_manifest 2031.10.12030
  run "$handler"
  [ "$status" -eq 0 ]
  write_bundle_manifest 2032.1.1
  run "$handler"
  [ "$status" -eq 0 ]
}

@test "RAUC version admission: older month or patch is refused before writing" {
  setup_rauc_handler
  for older in 2031.9.99999 2031.10.999; do
    write_bundle_manifest "$older"
    run "$handler"
    [ "$status" -eq 1 ]
    [[ "$output" == *os_downgrade_refused*"$older"*2031.10.12000* ]]
  done
}

@test "RAUC version admission: a transaction and version bound downgrade override is logged and consumed once" {
  setup_rauc_handler
  write_bundle_manifest 2031.9.3000
  authorize_downgrade 2031.10.12000 2031.9.3001
  run "$handler"
  [ "$status" -eq 1 ]
  [ -f "$permit" ]
  authorize_downgrade 2031.10.12000 2031.9.3000
  RAUC_TRANSACTION_ID=66d93bf6-8783-4ba7-aba2-459c647dc74d run "$handler"
  [ "$status" -eq 1 ]
  chmod 0644 "$permit"
  run "$handler"
  [ "$status" -eq 1 ]
  chmod 0600 "$permit"
  mkdir "$CERALIVE_POWER_FENCE_DIR"
  touch "$CERALIVE_POWER_FENCE_DIR/shutdown"
  run "$handler"
  [ "$status" -eq 1 ]
  [[ "$output" == *"a power-off or reboot is pending"* ]]
  [ -f "$permit" ]
  mv "$CERALIVE_POWER_FENCE_DIR/shutdown" "$BATS_TEST_TMPDIR/cleared-fence"
  run "$handler"
  [ "$status" -eq 0 ]
  [[ "$output" == *os_downgrade_override*2031.10.12000*2031.9.3000*"$RAUC_TRANSACTION_ID"* ]]
  [ ! -e "$permit" ]
  run "$handler"
  [ "$status" -eq 1 ]
}

@test "RAUC version admission: missing and malformed versions fail closed even with an override" {
  setup_rauc_handler
  write_bundle_manifest 2031.9.3000
  authorize_downgrade 2031.10.12000 2031.9.3000
  CERALIVE_OS_RELEASE_VERSION_FILE="$BATS_TEST_TMPDIR/absent" run "$handler"
  [ "$status" -eq 1 ]
  [[ "$output" == *os_version_unreadable*"running OS"* ]]
  write_bundle_manifest 26f7c39
  run "$handler"
  [ "$status" -eq 1 ]
  [[ "$output" == *os_version_unreadable*"bundle version"* ]]
  RAUC_BUNDLE_MOUNT_POINT="$BATS_TEST_TMPDIR/absent" run "$handler"
  [ "$status" -eq 1 ]
  [[ "$output" == *os_version_unreadable*"bundle version"* ]]
  [ -f "$permit" ]
}

@test "RAUC version admission: only certificate-only writes bypass OS CalVer" {
  setup_rauc_handler
  write_bundle_manifest certrot-20320101 certs
  unset RAUC_IMAGE_CLASS_1
  export RAUC_IMAGE_CLASS_2=certs
  run "$handler"
  [ "$status" -eq 0 ]
  RAUC_IMAGE_CLASS_1=rootfs run "$handler"
  [ "$status" -eq 1 ]
  [[ "$output" == *os_version_unreadable* ]]
  mkdir "$CERALIVE_POWER_FENCE_DIR"
  touch "$CERALIVE_POWER_FENCE_DIR/broker"
  run "$handler"
  [ "$status" -eq 1 ]
  [[ "$output" == *"a power-off or reboot is pending"* ]]
}

@test "power admission: no power target forces the shutdown while a write runs" {
  local conf="$P/60-ceralive-wait-for-writes.conf"
  grep -qx 'JobTimeoutSec=infinity' "$conf"
  grep -qx 'JobTimeoutAction=none' "$conf"
  run bash -euc '
    source "$1/mkosi/customize/postinst.d/services.sh"
    CERALIVE_RUNTIME_SRC="$1/mkosi/runtime"; CERALIVE_POWER_ROOT="$2"
    enable_service() { :; }; setup_power_operators() { :; }
    setup_power_admission
  ' _ "$ROOT" "$BATS_TEST_TMPDIR"
  [ "$status" -eq 0 ]
  for t in poweroff reboot halt; do
    cmp "$conf" "$BATS_TEST_TMPDIR/etc/systemd/system/$t.target.d/60-ceralive-wait-for-writes.conf"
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
