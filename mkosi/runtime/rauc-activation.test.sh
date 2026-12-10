#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="${ROOT}/mkosi/runtime/ceralive-rauc-activate.sh"
UNIT="${ROOT}/mkosi/runtime/ceralive-rauc-activate.service"
ARM_UNIT="${ROOT}/mkosi/runtime/ceralive-rauc-arm@.service"
INSTALLER="${ROOT}/mkosi/customize/postinst.d/services.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail() { printf 'rauc activation: FAIL %s\n' "$*" >&2; exit 1; }
ok() { printf 'rauc activation: PASS %s\n' "$*"; }

mkdir -p "$TMP/bin" "$TMP/state" "$TMP/run" "$TMP/root/etc/systemd/system" "$TMP/root/usr/lib/systemd/system"
mkdir -p "$TMP/root/bin"
cp /bin/true "$TMP/root/bin/true"
cp -a /usr/lib/systemd/system/. "$TMP/root/usr/lib/systemd/system/"
cat >"$TMP/root/etc/systemd/system/rauc.service" <<'EOF'
[Unit]
Description=RAUC fixture
[Service]
ExecStart=/bin/true
EOF
cat >"$TMP/bin/id" <<'EOF'
#!/bin/sh
printf '0\n'
EOF
cat >"$TMP/bin/dpkg" <<'EOF'
#!/bin/sh
[ "$*" = '--print-architecture' ] || exit 9
printf '%s\n' "$FIXTURE_ARCH"
EOF
cat >"$TMP/bin/busctl" <<'EOF'
#!/bin/sh
[ "$*" = 'get-property de.pengutronix.rauc / de.pengutronix.rauc.Installer Operation' ] || exit 9
printf 's "%s"\n' "${RAUC_OPERATION_FIXTURE:-idle}"
EOF
cat >"$TMP/bin/rauc" <<'EOF'
#!/bin/sh
case "$*" in
  'status --detailed --output-format=shell') cat "$FIXTURE_STATUS" ;;
  'status mark-active other')
    [ "${RAUC_REFUSE_MARK:-0}" != 1 ] || exit 9
    printf '%s\n' "$*" >>"$RAUC_CALLS" ;;
  *) exit 9 ;;
esac
EOF
chmod +x "$TMP/bin/id" "$TMP/bin/rauc" "$TMP/bin/dpkg" "$TMP/bin/busctl"
export PATH="$TMP/bin:$PATH" RAUC_CALLS="$TMP/calls" FIXTURE_STATUS="$TMP/status"
export CERALIVE_ACTIVATION_STATE_DIR="$TMP/state" CERALIVE_STREAMING_MARKER="$TMP/run/streaming"
export CERALIVE_ACTIVATION_LOCK="$TMP/activation.lock"
: >"$RAUC_CALLS"
pending_status() {
  cat >"$FIXTURE_STATUS" <<'EOF'
RAUC_SYSTEM_BOOTED_BOOTNAME='A'
RAUC_BOOT_PRIMARY='rootfs.0'
RAUC_SLOTS='1 2'
RAUC_SLOT_BOOTNAME_1='A'
RAUC_SLOT_STATE_1='booted'
RAUC_SLOT_BOOTNAME_2='B'
RAUC_SLOT_STATE_2='inactive'
RAUC_SLOT_BOOT_STATUS_2='bad'
RAUC_SLOT_STATUS_BUNDLE_DESCRIPTION_2='A quoted '\''bundle'\'' label'
EOF
  {
    printf "RAUC_SYSTEM_SLOTS='rootfs.0 %s'\n" "${target_slot:-rootfs.1}"
    printf "RAUC_SLOT_STATUS_INSTALLED_TIMESTAMP_2='%s'\n" "${installed_at:-2026-09-23T12:00:00Z}"
    printf "RAUC_SLOT_STATUS_ACTIVATED_TIMESTAMP_2='%s'\n" "${activated_at:-2026-09-22T12:00:00Z}"
    printf "RAUC_SLOT_STATUS_BUNDLE_VERSION_2='%s'\n" "${bundle_version:-2026.9.23}"
    if [[ ${install_count-4} != missing ]]; then
      printf "RAUC_SLOT_STATUS_INSTALLED_COUNT_2='%s'\n" "${install_count-4}"
    fi
    if [[ ${install_result-ok} != missing ]]; then
      printf "RAUC_SLOT_STATUS_STATUS_2='%s'\n" "${install_result-ok}"
    fi
  } >>"$FIXTURE_STATUS"
}
count_calls() { [[ "$(wc -l <"$RAUC_CALLS")" -eq "$1" ]] || fail "expected $1 mark-active calls"; }

pending_status
"$SCRIPT" --arm
[[ -f "$TMP/state/activation-armed" ]] || fail 'arm did not persist'
grep -Fxq 'rootfs.1 2026-09-23T12:00:00Z 4' "$TMP/state/activation-armed" || fail 'marker lost install identity'
"$SCRIPT"
count_calls 1
[[ ! -e "$TMP/state/activation-armed" ]] || fail 'successful activation did not disarm'
ok 'armed and pending: one activation, consumed marker'

"$SCRIPT"
count_calls 1
ok 'unarmed: no-op'

"$SCRIPT" --arm
touch "$TMP/run/streaming"
"$SCRIPT"
count_calls 1
[[ -e "$TMP/state/activation-armed" ]] || fail 'streaming lost the armed marker'
if "$SCRIPT" --now; then fail '--now activated during streaming'; fi
count_calls 1
rm "$TMP/run/streaming"
"$SCRIPT" --disarm
ok 'streaming: no activation, marker retained, explicit disarm'

activated_at=2026-09-24T12:00:00Z pending_status
touch "$TMP/state/activation-armed"
"$SCRIPT"
count_calls 1
[[ -e "$TMP/state/activation-armed" ]] || fail 'nothing pending consumed marker'
ok 'no pending installation: no-op'

pending_status
"$SCRIPT" --arm
"$SCRIPT" --now
count_calls 2
[[ ! -e "$TMP/state/activation-armed" ]] || fail '--now left armed marker'
ok '--now: immediate guarded activation without reboot'

pending_status
"$SCRIPT" --arm
export RAUC_REFUSE_MARK=1
if "$SCRIPT" --now; then fail 'RAUC failure reported as success'; fi
count_calls 2
[[ -e "$TMP/state/activation-armed" ]] || fail 'RAUC failure discarded armed marker'
unset RAUC_REFUSE_MARK
"$SCRIPT" --disarm
ok 'RAUC failure retains marker for a future clean shutdown'

# An install timestamp also exists on failed and interrupted RAUC writes.
for result in failed pending update unknown '' missing; do
  install_result="$result" pending_status
  if "$SCRIPT" --arm; then fail "--arm accepted install result '$result'"; fi
  [[ ! -e "$TMP/state/activation-armed" ]] || fail 'refused install created an armed marker'
done
ok 'failed, incomplete, unknown and missing install results cannot arm'

for action in --now --stop; do
  pending_status
  "$SCRIPT" --arm
  install_result=failed pending_status
  if [[ "$action" == --stop ]]; then
    if "$SCRIPT"; then fail 'shutdown accepted a failed install after arming'; fi
  elif "$SCRIPT" "$action"; then
    fail 'immediate activation accepted a failed install after arming'
  fi
  count_calls 2
  [[ -f "$TMP/state/activation-armed" ]] || fail 'failed activation discarded the armed marker'
  "$SCRIPT" --disarm
done
ok 'immediate activation and shutdown recheck the installed result'

pending_status
"$SCRIPT" --arm
install_result=failed pending_status
if "$SCRIPT"; then fail 'shutdown accepted failed write'; fi
for replacement in timestamp count target; do
  case "$replacement" in
    timestamp) installed_at=2026-09-24T12:00:00Z pending_status ;;
    count) install_count=6 pending_status ;;
    target) target_slot=rootfs.2 pending_status ;;
  esac
  for action in --stop --now; do
    if "$SCRIPT" "$action"; then fail "$action reused an arm after the $replacement changed"; fi
    count_calls 2
  done
done
installed_at=2026-09-24T12:00:00Z install_count=6 pending_status
"$SCRIPT" --arm
"$SCRIPT"
count_calls 3
ok 'a replacement install requires its own arm, including with an identical timestamp'

pending_status
: >"$TMP/state/activation-armed"
for action in --stop --now; do
  if "$SCRIPT" "$action"; then fail "$action used an empty legacy marker for a rootfs"; fi
  count_calls 3
done
"$SCRIPT" --arm
"$SCRIPT" --now
count_calls 4
ok 'an empty legacy rootfs marker requires an explicit re-arm'

pending_status
printf '%s\n' '{"schema":1,"channel":"stable","version":"2026.9.23","stagedAt":1234,"installedImage":{"slot":"rootfs.1","installedAt":"2026-09-23T12:00:00Z","installedCount":4}}' >"$TMP/state/os-staged.json"
printf '%s\n' '{"schema":1,"channel":"stable","version":"2026.9.23","stagedAt":1234,"serial":4,"origin":"owner"}' >"$TMP/state/os-taken-back.json"
"$SCRIPT" --arm
if RAUC_OPERATION_FIXTURE=installing "$SCRIPT" --take-back; then fail 'busy installer allowed take-back'; fi
[[ -f "$TMP/state/activation-armed" ]] || fail 'busy installer lost the arm'
"$SCRIPT" --take-back || fail 'take-back refused the current pending install'
"$SCRIPT" --take-back || fail 'retry refused the same cancellation'
grep -Fxq 'rootfs.1 2026-09-23T12:00:00Z 4' "$TMP/state/activation-taken-back" || fail 'take-back lost install identity'
[[ ! -e "$TMP/state/activation-armed" ]] || fail 'take-back left the shutdown arm in place'
if "$SCRIPT" --arm; then fail 'operator re-armed a taken-back install'; fi
"$SCRIPT"
count_calls 4
install_count=5 pending_status
"$SCRIPT" --arm || fail 'cancellation leaked into a later install with the same timestamp'
if "$SCRIPT" --take-back; then fail 'old intent cancelled a different install'; fi
grep -Fxq 'rootfs.1 2026-09-23T12:00:00Z 5' "$TMP/state/activation-armed" || fail 'old intent cleared the new arm'
printf '%s\n' '{"schema":1,"channel":"stable","version":"2026.9.23","stagedAt":1234}' >"$TMP/state/os-staged.json"
if "$SCRIPT" --take-back; then fail 'identity-less receipt allowed take-back without an install witness'; fi
printf '%s\n' '{"schema":1,"channel":"stable","version":"2026.9.23","stagedAt":1234,"serial":4,"origin":"owner","installKey":"rootfs.1 2026-09-23T12:00:00Z 5"}' >"$TMP/state/os-taken-back.json"
bundle_version=2026.9.24 install_count=5 pending_status
if "$SCRIPT" --take-back; then fail 'install witness allowed take-back of another version'; fi
install_count=5 pending_status
"$SCRIPT" --take-back || fail 'identity-less receipt refused a matching install witness'
[[ ! -e "$TMP/state/activation-armed" ]] || fail 'take-back of identity-less receipt left the arm'
ok 'take-back fences operator arm, persists the exact install and leaves later installs alone'

install_count=missing pending_status
if "$SCRIPT" --arm; then fail 'armed a rootfs with no install count'; fi
[[ ! -e "$TMP/state/activation-armed" ]] || fail 'incomplete identity created an arm'

[[ -f "$UNIT" && -f "$ARM_UNIT" && -f "$INSTALLER" ]] || fail 'missing unit or installer'
! grep -Eq '^DefaultDependencies=no$' "$UNIT" || fail 'shutdown service has no default dependencies'
grep -Fxq 'Wants=rauc.service' "$UNIT" || fail 'Wants=rauc.service missing'
grep -Fxq 'After=rauc.service dbus.service' "$UNIT" || fail 'RAUC/DBus ordering missing'
grep -Fxq 'RequiresMountsFor=/boot' "$UNIT" || fail 'RK3588 boot mount dependency missing'
grep -Fxq 'RequiresMountsFor=/data' "$UNIT" || fail 'armed state might unmount before shutdown hook'
grep -Fxq 'ExecStop=/usr/libexec/ceralive/ceralive-rauc-activate' "$UNIT" || fail 'shutdown hook missing'
grep -Fxq 'RemainAfterExit=yes' "$UNIT" || fail 'unit would not remain active at shutdown'
grep -Fq 'RequiresMountsFor=/boot/efi' "$INSTALLER" || fail 'x86 ESP mount substitution missing'
grep -Fxq 'ExecStart=/usr/libexec/ceralive/ceralive-rauc-activate --%i' "$ARM_UNIT" || fail 'template action is not narrowed'
ok 'unit properties and both boot mounts'

export CERALIVE_RUNTIME_SRC="$ROOT/mkosi/runtime"
export CERALIVE_RAUC_ACTIVATE_UNIT_DIR="$TMP/root/etc/systemd/system"
export CERALIVE_LOGIND_CONF_DIR="$TMP/root/etc/systemd/logind.conf.d"
export CERALIVE_RAUC_ACTIVATE_HELPER_DIR="$TMP/root/usr/libexec/ceralive"
# shellcheck source=/dev/null
source "$INSTALLER"
enable_service() { [[ "$1" == ceralive-rauc-activate.service ]] || fail 'wrong unit enabled'; }
for fixture_arch in arm64 amd64; do
  export FIXTURE_ARCH="$fixture_arch"
  setup_rauc_activation
  grep -Fxq 1 "$CERALIVE_RAUC_ACTIVATE_HELPER_DIR/rauc-take-back-version" \
    || fail "$fixture_arch did not advertise the take-back helper"
  if [[ "$fixture_arch" == amd64 ]]; then boot_mount=/boot/efi; else boot_mount=/boot; fi
  grep -Fxq "RequiresMountsFor=$boot_mount" "$CERALIVE_RAUC_ACTIVATE_UNIT_DIR/ceralive-rauc-activate.service" \
    || fail "$fixture_arch rendered wrong boot mount"
  grep -Fxq "RequiresMountsFor=/data $boot_mount" "$CERALIVE_RAUC_ACTIVATE_UNIT_DIR/ceralive-rauc-arm@.service" \
    || fail "$fixture_arch arm template rendered wrong boot mount"
  systemd-analyze verify --root "$TMP/root" ceralive-rauc-activate.service ceralive-rauc-arm@arm.service ceralive-rauc-arm@take-back.service \
    >"$TMP/rendered-verify" 2>&1 || { command cat "$TMP/rendered-verify"; fail "$fixture_arch rendered verify"; }
done
ok 'actual installer renders and verifies arm64 /boot and amd64 /boot/efi'

cp "$UNIT" "$TMP/root/etc/systemd/system/ceralive-rauc-activate.service"
cp "$ARM_UNIT" "$TMP/root/etc/systemd/system/ceralive-rauc-arm@.service"
systemd-analyze verify --root "$TMP/root" ceralive-rauc-activate.service ceralive-rauc-arm@arm.service \
  >"$TMP/verify" 2>&1 || { command cat "$TMP/verify"; fail 'systemd-analyze verify'; }
if grep -Eq 'Found ordering cycle|deleted to break' "$TMP/verify"; then fail 'ordering cycle'; fi
ok 'systemd-analyze verify: both real units, no cycle'

if ! SYSTEMD_UNIT_PATH="$TMP/root/etc/systemd/system:$TMP/root/usr/lib/systemd/system" \
  /usr/lib/systemd/systemd --test --system --unit=ceralive-rauc-activate.service \
  --log-target=console >"$TMP/manager-dump" 2>&1; then
  command cat "$TMP/manager-dump"
  fail 'offline systemd manager dump'
fi
if ! grep -A 65 'ceralive-rauc-activate.service:' "$TMP/manager-dump" | grep -Fq 'Conflicts: shutdown.target'; then
  fail 'implicit Conflicts=shutdown.target not observed in offline manager dump'
fi
ok 'offline systemd manager: implicit Conflicts=shutdown.target'

# Match systemd-ordering-cycle.test.sh: a probe After=activate Before=rauc
# closes a cycle iff the shutdown unit is actually ordered after RAUC.
cat >"$TMP/root/etc/systemd/system/zz-activate-probe.service" <<'EOF'
[Unit]
Description=RAUC activation ordering probe
DefaultDependencies=no
After=ceralive-rauc-activate.service
Before=rauc.service
[Service]
Type=oneshot
ExecStart=/bin/true
[Install]
WantedBy=multi-user.target
EOF
mkdir -p "$TMP/root/etc/systemd/system/multi-user.target.wants"
ln -s ../ceralive-rauc-activate.service "$TMP/root/etc/systemd/system/multi-user.target.wants/ceralive-rauc-activate.service"
ln -s ../zz-activate-probe.service "$TMP/root/etc/systemd/system/multi-user.target.wants/zz-activate-probe.service"
# A cycle is the expected result here. Capture the diagnostic before matching:
# pipefail plus grep -q can otherwise reject the expected verifier failure or
# a producer SIGPIPE after grep exits early.
systemd-analyze verify --root "$TMP/root" multi-user.target >"$TMP/probe-verify" 2>&1 || true
if ! grep -Fq 'Found ordering cycle' "$TMP/probe-verify"; then
  command cat "$TMP/probe-verify"
  fail 'ordering probe did not observe activation After=rauc.service'
fi
# Removing the actual ordering edge must remove the probe cycle. This keeps
# an unrelated fixture cycle from satisfying the positive control above.
sed -i 's/^After=rauc.service dbus.service$/After=dbus.service/' \
  "$TMP/root/etc/systemd/system/ceralive-rauc-activate.service"
systemd-analyze verify --root "$TMP/root" multi-user.target >"$TMP/probe-negative" 2>&1 || true
if grep -Fq 'Found ordering cycle' "$TMP/probe-negative"; then
  command cat "$TMP/probe-negative"
  fail 'ordering probe still reports a cycle without activation After=rauc.service'
fi
ok 'dynamic ordering probe: activation is after RAUC'

printf 'rauc activation contract: PASS\n'
