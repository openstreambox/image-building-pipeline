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
# The shipped drop-in pins RuntimeWatchdogSec=30s and RebootWatchdogSec=10min.
# Its writer is the platform layer (mkosi.images/platform/mkosi.postinst), which
# only runs its body on arm64: the runtime layer is shared with x86, whose
# watchdog hardware is not this one.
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
  if [[ -n "${rb}" && "${rb}" -ge 60 && "${rb}" -le 1800 ]]; then
    ok "RebootWatchdogSec is ${rb}s (60–1800 s)"
  else
    bad "RebootWatchdogSec in ${f} must be a span of 60–1800 s, got '$(setting_of "${ROOT}/${f}" RebootWatchdogSec)'"
  fi
done

DROPIN=mkosi/platform/rk3588/60-ceralive-hardware-watchdog.conf
echo " shipped values: ${DROPIN}"
if [[ "$(seconds_of "$(setting_of "${ROOT}/${DROPIN}" RuntimeWatchdogSec)")" == 30 ]]; then
  ok "RuntimeWatchdogSec is pinned at 30 s"
else
  bad "RuntimeWatchdogSec in ${DROPIN} is not 30 s"
fi
if [[ "$(seconds_of "$(setting_of "${ROOT}/${DROPIN}" RebootWatchdogSec)")" == 600 ]]; then
  ok "RebootWatchdogSec is pinned at 10 min"
else
  bad "RebootWatchdogSec in ${DROPIN} is not 10 min"
fi

echo " installer: platform layer"
# Run the real writer from the platform postinst against a scratch root, check
# the layer calls it on arm64, and run the whole postinst as amd64 to show x86
# images do not get the drop-in.
PLATFORM="${ROOT}/mkosi/mkosi.images/platform/mkosi.postinst"
SCRATCH="$(mktemp -d)" || { bad "mktemp -d failed"; exit 1; }
[[ -d "${SCRATCH}" ]] || { bad "mktemp -d returned no directory"; exit 1; }
trap 'rm -rf "${SCRATCH}"; finish; exit $?' EXIT
FN="$(awk '/^install_hardware_watchdog_dropin\(\) \{/,/^\}/' "${PLATFORM}")"
if [[ -z "${FN}" ]]; then
  bad "mkosi.images/platform/mkosi.postinst has no install_hardware_watchdog_dropin()"
else
  installed="${SCRATCH}/arm64/etc/systemd/system.conf.d/60-ceralive-hardware-watchdog.conf"
  # shellcheck disable=SC2329 # log is called by the eval'd writer
  if (log() { :; }; eval "${FN}"; BUILDROOT="${SCRATCH}/arm64" SRCDIR="${ROOT}/mkosi" install_hardware_watchdog_dropin) 2>/dev/null \
    && [[ -f "${installed}" && "$(stat -c %a "${installed}")" == 644 ]] \
    && cmp -s "${installed}" "${ROOT}/${DROPIN}"; then
    ok "install_hardware_watchdog_dropin installs the drop-in 0644 into etc/systemd/system.conf.d"
  else
    bad "install_hardware_watchdog_dropin did not install an identical 0644 drop-in"
  fi
  # shellcheck disable=SC2329 # log is called by the eval'd writer
  err="$( (log() { :; }; eval "${FN}"; BUILDROOT="${SCRATCH}/neg" SRCDIR="${SCRATCH}/missing" install_hardware_watchdog_dropin) 2>&1 >/dev/null)"
  rc=$?
  if [[ "${rc}" -ne 0 && "${err}" == *"60-ceralive-hardware-watchdog.conf"* && ! -e "${SCRATCH}/neg/etc/systemd/system.conf.d/60-ceralive-hardware-watchdog.conf" ]]; then
    ok "install_hardware_watchdog_dropin fails closed when the drop-in source is missing"
  else
    bad "install_hardware_watchdog_dropin with no source: rc=${rc}, stderr '${err}'"
  fi
fi
call_line="$(grep -nE '^install_hardware_watchdog_dropin[[:space:]]*$' "${PLATFORM}" | head -n1 | cut -d: -f1)"
gate_line="$(grep -nE '^if \[\[ "\$\{ARCH\}" != "arm64" \]\]; then' "${PLATFORM}" | head -n1 | cut -d: -f1)"
if [[ -n "${call_line}" && -n "${gate_line}" && "${call_line}" -gt "${gate_line}" ]]; then
  ok "the platform postinst calls the writer after its arm64-only gate"
else
  bad "the platform postinst must call install_hardware_watchdog_dropin after the ARCH != arm64 exit (call line '${call_line}', gate line '${gate_line}')"
fi
if (ARCH=amd64 BUILDROOT="${SCRATCH}/amd64" SRCDIR="${ROOT}/mkosi" bash "${PLATFORM}") >/dev/null 2>&1 \
  && [[ ! -e "${SCRATCH}/amd64/etc/systemd/system.conf.d/60-ceralive-hardware-watchdog.conf" ]]; then
  ok "an amd64 platform pass installs no hardware watchdog drop-in"
else
  bad "the amd64 platform pass failed or installed the hardware watchdog drop-in"
fi
mapfile -t WRITERS < <(cd "${ROOT}" && git ls-files mkosi lib | grep -vxF "${DROPIN}" \
  | xargs -r grep -l -F 60-ceralive-hardware-watchdog.conf 2>/dev/null)
if [[ "${#WRITERS[@]}" -eq 1 && "${WRITERS[0]}" == mkosi/mkosi.images/platform/mkosi.postinst ]]; then
  ok "only the platform layer names the drop-in (the shared runtime layer does not)"
else
  bad "files naming the drop-in other than the platform postinst: ${WRITERS[*]:-<none>}"
fi
