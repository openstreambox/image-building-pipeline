#!/usr/bin/env bash
#
# runtime-watchdog.test.sh — the image must hand the hardware watchdog to systemd,
# so a box that hangs during boot or shutdown resets itself instead of waiting for
# hands.
#
# THE FAULT. A field box was rebooted remotely after an update and did not come
# back: no network contact for about 25 minutes, until someone power-cycled it at
# the bench. The image ran with RuntimeWatchdogUSec=0, so nothing reset the SoC.
# The kernel adopts a watchdog the bootloader armed and feeds it from a workqueue
# (CONFIG_WATCHDOG_HANDLE_BOOT_ENABLED, see manifests/kernel/rk3588-edge.fragment),
# which keeps a hung userspace alive rather than resetting it.
#
# THE CONTRACT. A systemd manager drop-in (etc/systemd/system.conf.d/*.conf,
# section [Manager]) that some image writer installs, with:
#   * RuntimeWatchdogSec set and not 0/off/infinity, so PID 1 opens and feeds
#     /dev/watchdog and a hung manager resets the board;
#   * RebootWatchdogSec set and not 0/off, so a hung reboot or shutdown resets too
#     (the failure in the field was a reboot that never finished).
# Both values must be in a range the RK3588 DesignWare watchdog can hold
# (dw_wdt max timeout is well above 30 s, and systemd clamps to it).
# The writer that installs it must run in the runtime image, and both boot
# scripts must pass watchdog.open_timeout, which bounds how long the kernel
# feeds a bootloader-armed watchdog before PID 1 takes it over.
#
# This suite fails until that drop-in exists. It reads the source tree only.
#
# PROFILE: contract-test (docs/shell-profiles.md).
#
# shellcheck shell=bash

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/.." && pwd)"
# shellcheck source=tests/lib/assertions.sh
source "${ROOT}/tests/lib/assertions.sh"

finish() {
  printf ' RESULT: %d passed, %d failed\n' "${PASS}" "${FAIL}"
  [[ "${FAIL}" -eq 0 ]]
}
trap 'finish; exit $?' EXIT

# setting_of FILE KEY: last value of KEY= in the [Manager] section of FILE.
setting_of() {
  awk -v key="$2" '
    /^[[:space:]]*\[/ { in_mgr = ($0 ~ /^[[:space:]]*\[Manager\]/) ; next }
    in_mgr && $0 ~ "^[[:space:]]*" key "[[:space:]]*=" {
      sub("^[[:space:]]*" key "[[:space:]]*=[[:space:]]*", ""); v = $0
    }
    END { print v }
  ' "$1"
}

# seconds_of VALUE: a systemd time span in whole seconds; empty when it disables
# the watchdog or does not parse.
seconds_of() {
  local v="${1,,}" total=0 n u
  case "${v}" in ''|0|off|infinity|default) return 0 ;; esac
  while [[ "${v}" =~ ^[[:space:]]*([0-9]+)[[:space:]]*(sec|min|s|m|h)?(.*)$ ]]; do
    n="${BASH_REMATCH[1]}" u="${BASH_REMATCH[2]:-s}" v="${BASH_REMATCH[3]}"
    case "${u}" in s|sec) total=$((total + n)) ;; m|min) total=$((total + n * 60)) ;; h) total=$((total + n * 3600)) ;; esac
  done
  [[ -z "${v//[[:space:]]/}" && "${total}" -gt 0 ]] && printf '%s\n' "${total}"
}

echo " time-span parser"
# Negative control on the parser: a drop-in that disables the watchdog must not
# count as one.
for off in 0 off infinity ''; do
  if [[ -z "$(seconds_of "${off}")" ]]; then
    ok "'${off:-<empty>}' counts as no watchdog"
  else
    bad "'${off:-<empty>}' was read as a watchdog span"
  fi
done
if [[ "$(seconds_of '1min 30s')" == 90 ]]; then
  ok "'1min 30s' reads as 90 s"
else
  bad "'1min 30s' misread as '$(seconds_of '1min 30s')'"
fi

echo " systemd hardware watchdog — mkosi/"

# Candidate drop-ins: any tracked file under mkosi/ with a [Manager] section that
# sets RuntimeWatchdogSec.
mapfile -t CANDIDATES < <(
  cd "${ROOT}" && git ls-files -z mkosi | xargs -0 grep -l -E '^[[:space:]]*RuntimeWatchdogSec[[:space:]]*=' 2>/dev/null \
    | while read -r f; do grep -q '^[[:space:]]*\[Manager\]' "${f}" && printf '%s\n' "${f}"; done
)

if [[ "${#CANDIDATES[@]}" -eq 0 ]]; then
  bad "no [Manager] drop-in under mkosi/ sets RuntimeWatchdogSec (images run with RuntimeWatchdogUSec=0)"
  exit 1
fi

for f in "${CANDIDATES[@]}"; do
  base="$(basename "${f}")"
  # The file must reach etc/systemd/system.conf.d/: either it sits in an extra tree
  # at that path, or a writer names it next to that directory.
  if [[ "${f}" == */etc/systemd/system.conf.d/*.conf ]] \
    || (cd "${ROOT}" && git ls-files -z mkosi lib | xargs -0 grep -l -F "${base}" 2>/dev/null \
          | xargs -r grep -l 'system\.conf\.d' >/dev/null 2>&1); then
    ok "${f} is installed into etc/systemd/system.conf.d/"
  else
    bad "${f} sets RuntimeWatchdogSec but nothing installs it into etc/systemd/system.conf.d/"
  fi

  rt="$(seconds_of "$(setting_of "${ROOT}/${f}" RuntimeWatchdogSec)")"
  if [[ -n "${rt}" && "${rt}" -ge 10 && "${rt}" -le 120 ]]; then
    ok "RuntimeWatchdogSec is ${rt}s (10–120 s)"
  else
    bad "RuntimeWatchdogSec in ${f} must be a span of 10–120 s, got '$(setting_of "${ROOT}/${f}" RuntimeWatchdogSec)'"
  fi

  rb="$(seconds_of "$(setting_of "${ROOT}/${f}" RebootWatchdogSec)")"
  if [[ -n "${rb}" ]]; then
    ok "RebootWatchdogSec is ${rb}s"
  else
    bad "RebootWatchdogSec in ${f} must be set and not 0/off, got '$(setting_of "${ROOT}/${f}" RebootWatchdogSec)'"
  fi
done

echo " installer: setup_hardware_watchdog"
# Run the real writer against a scratch directory and check the runtime image
# calls it, so the drop-in cannot sit in the tree unused.
SCRATCH="$(mktemp -d)"
trap 'rm -rf "${SCRATCH}"; finish; exit $?' EXIT
if (
  # shellcheck source=mkosi/customize/postinst.d/services.sh
  source "${ROOT}/mkosi/customize/postinst.d/services.sh"
  CERALIVE_RUNTIME_SRC="${ROOT}/mkosi/runtime" CERALIVE_SYSTEM_CONF_DIR="${SCRATCH}/system.conf.d" \
    setup_hardware_watchdog
) 2>/dev/null; then
  installed="${SCRATCH}/system.conf.d/60-ceralive-hardware-watchdog.conf"
  if [[ -f "${installed}" && "$(stat -c %a "${installed}")" == 644 ]] \
    && cmp -s "${installed}" "${ROOT}/mkosi/runtime/60-ceralive-hardware-watchdog.conf"; then
    ok "setup_hardware_watchdog installs the drop-in 0644 into system.conf.d"
  else
    bad "setup_hardware_watchdog did not install an identical 0644 drop-in"
  fi
else
  bad "setup_hardware_watchdog failed against the source tree"
fi
if (cd "${ROOT}/mkosi/customize/postinst.d" \
      && CERALIVE_RUNTIME_SRC="${SCRATCH}/missing" bash -c 'source ./services.sh; setup_hardware_watchdog' >/dev/null 2>&1); then
  bad "setup_hardware_watchdog succeeded without its source file"
else
  ok "setup_hardware_watchdog fails closed when the drop-in source is missing"
fi
if grep -Eq '^[[:space:]]*setup_hardware_watchdog([[:space:]]|$)' "${ROOT}/mkosi/mkosi.images/runtime/mkosi.postinst.chroot"; then
  ok "the runtime image postinst calls setup_hardware_watchdog"
else
  bad "mkosi.images/runtime/mkosi.postinst.chroot never calls setup_hardware_watchdog"
fi

echo " kernel command line: watchdog.open_timeout"
# A watchdog the bootloader armed is fed by the kernel until userspace opens it.
# open_timeout bounds that, so a boot that never reaches PID 1 still resets.
for script in boot.scr.cmd recovery.scr.cmd; do
  line="$(grep -E '^[[:space:]]*setenv bootargs "root=' "${ROOT}/mkosi/platform/boot/${script}")"
  if [[ "${line}" =~ [[:space:]]watchdog\.open_timeout=([0-9]+)[[:space:]\"] ]] \
    && (( BASH_REMATCH[1] >= 30 && BASH_REMATCH[1] <= 300 )); then
    ok "${script} passes watchdog.open_timeout=${BASH_REMATCH[1]} (30–300 s)"
  else
    bad "${script} base bootargs lack watchdog.open_timeout=<30–300>: ${line:-<no setenv bootargs line>}"
  fi
done
