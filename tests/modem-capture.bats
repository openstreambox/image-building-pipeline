#!/usr/bin/env bats

ROOT="${BATS_TEST_DIRNAME}/.."
RUNTIME="${ROOT}/mkosi/runtime"

@test "modem capture: triggers, ring, limits and redaction against fake mmcli, journal and sysfs" {
  run python3 "${BATS_TEST_DIRNAME}/modem-capture-test.py"
  [ "$status" -eq 0 ]
}

@test "modem capture: the oneshot runs idle, bounded and read only" {
  unit="${RUNTIME}/ceralive-modem-capture.service"
  grep -qx 'Type=oneshot' "$unit"
  grep -qx 'ExecStart=/usr/local/sbin/ceralive-modem-capture' "$unit"
  grep -qx 'RequiresMountsFor=/var/log' "$unit"
  grep -qx 'Nice=19' "$unit"
  grep -qx 'CPUWeight=idle' "$unit"
  grep -qx 'IOSchedulingClass=idle' "$unit"
  grep -qx 'MemoryMax=48M' "$unit"
  grep -qx 'TimeoutStartSec=45' "$unit"
  grep -qx 'RuntimeDirectory=ceralive/modem-capture' "$unit"
  grep -qx 'LogsDirectory=ceralive/modem-capture' "$unit"
  grep -qx 'ProtectSystem=strict' "$unit"
  grep -qx 'NoNewPrivileges=yes' "$unit"
  ! grep -q '^\[Install\]' "$unit"
  # Never an AT command: the script has no serial port code at all.
  ! grep -Eq 'termios|/dev/tty|AT\+|--command' "${RUNTIME}/ceralive-modem-capture.py"
}

@test "modem capture: the timer is monotonic and enabled through timers.target" {
  timer="${RUNTIME}/ceralive-modem-capture.timer"
  grep -qx 'OnBootSec=60s' "$timer"
  grep -qx 'OnUnitActiveSec=30s' "$timer"
  grep -qx 'WantedBy=timers.target' "$timer"
  ! grep -q '^OnCalendar=' "$timer"
  ! grep -q '^Persistent=' "$timer"
}

@test "modem capture: installed by both runtime writers into the admin tier and enabled" {
  grep -q '^  setup_modem_capture' "${ROOT}/mkosi/mkosi.images/runtime/mkosi.postinst.chroot"
  grep -q '^  setup_modem_capture' "${ROOT}/mkosi/customize/services.sh"
  grep -qx $'image\t/etc/systemd/system/ceralive-modem-capture.service' "${ROOT}/manifests/modem-support-ownership.txt"
  grep -qx $'image\t/etc/systemd/system/ceralive-modem-capture.timer' "${ROOT}/manifests/modem-support-ownership.txt"

  dest="${BATS_TEST_TMPDIR}/rootfs"
  run env CERALIVE_RUNTIME_SRC="${RUNTIME}" \
    MODEM_CAPTURE_SBIN_DIR="${dest}/usr/local/sbin" \
    MODEM_CAPTURE_UNIT_DIR="${dest}/etc/systemd/system" \
    bash -e -c '
      source "$1"
      test_root="$2"
      enable_service() { systemctl --root="$test_root" --no-reload --quiet enable "$1"; }
      setup_modem_capture
    ' _ "${ROOT}/mkosi/customize/postinst.d/networking.sh" "${dest}"
  [ "$status" -eq 0 ]
  [ "$(stat -c %a "${dest}/usr/local/sbin/ceralive-modem-capture")" = 755 ]
  [ "$(stat -c %a "${dest}/etc/systemd/system/ceralive-modem-capture.service")" = 644 ]
  [ "$(stat -c %a "${dest}/etc/systemd/system/ceralive-modem-capture.timer")" = 644 ]
  [ -L "${dest}/etc/systemd/system/timers.target.wants/ceralive-modem-capture.timer" ]
  head -1 "${dest}/usr/local/sbin/ceralive-modem-capture" | grep -qx '#!/usr/bin/python3'
}
