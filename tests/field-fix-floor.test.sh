#!/usr/bin/env bash
#
# field-fix-floor.test.sh — the arm64 pins must not fall below the first rebuild
# that carries a fix for a fault seen on a box in the field.
#
# Each floor below names the fault it guards. A composition that rebases the
# image line onto an older manifest, or that drops a downstream rebuild while
# re-pinning, would otherwise ship the old package again without any other suite
# noticing: the pin-currency guard checks that a pin is released, not that it is
# new enough to hold a fix.
#
# Raise a floor when a newer rebuild carries a further field fix; never lower one
# without a receipt in docs/first-party-pin-currency.md that says why.
#
# PROFILE: contract-test (docs/shell-profiles.md).
#
# shellcheck shell=bash

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/.." && pwd)"
# shellcheck source=tests/lib/assertions.sh
source "${ROOT}/tests/lib/assertions.sh"

MANIFEST="${ROOT}/manifests/first-party-deb-versions.txt"

# package-key  floor-version  fault it guards
FLOORS=(
  # FM350-GL that stays detached after a wrong APN is corrected (patch 0006), a
  # +COPS=0 that holds the AT port for two minutes (0007), and the earlier fixes
  # for +CME ERROR: 5847 (0005), extended +COPS answers (0003) and two-digit CREG
  # access technology (0004) all come with this rebuild.
  "modemmanager[arm64]|1.24.2-2~ceralive.3+osb4|FM350 stays offline after a wrong APN is corrected"
  "libmm-glib0[arm64]|1.24.2-2~ceralive.3+osb4|libmm-glib0 must match the patched ModemManager"
  # A stop or reload during uplink setup killed the sender by signal and left a
  # stale stats file; a reload that added a link stalled every link on DNS (both
  # since 4.2.0+osb2). A path that died while its link stayed associated kept its
  # share of the stream, and a fresh link could carry data before it delivered.
  "srtla[arm64]|4.3.0+git20261218.e4fa335.osb5|sender keeps a dead path in the bond, reload stalls on DNS"
  # A single link that came back after a short cut left the bitrate near the
  # floor, and HDMI sound stayed off after the source returned.
  "cerastream[arm64]|2026.9.8+osb4|bitrate stuck low after a link returns, HDMI sound lost"
)

# pin_of FILE KEY: the version a manifest pins KEY to, empty when it has no row.
pin_of() {
  awk -F= -v key="$2" '$1 == key { print substr($0, length(key) + 2); exit }' "$1"
}

# check_floors FILE: one ok/bad per floor; returns non-zero when any falls short.
check_floors() {
  local file="$1" row key floor why pin rc=0
  for row in "${FLOORS[@]}"; do
    IFS='|' read -r key floor why <<<"${row}"
    pin="$(pin_of "${file}" "${key}")"
    if [[ -z "${pin}" ]]; then
      bad "${key} has no pin (floor ${floor}: ${why})"
      rc=1
    elif dpkg --compare-versions "${pin}" ge "${floor}"; then
      ok "${key}=${pin} >= ${floor}"
    else
      bad "${key}=${pin} is below ${floor} (${why})"
      rc=1
    fi
  done
  return "${rc}"
}

finish() {
  printf ' RESULT: %d passed, %d failed\n' "${PASS}" "${FAIL}"
  [[ "${FAIL}" -eq 0 ]]
}
trap 'finish; exit $?' EXIT

command -v dpkg >/dev/null 2>&1 || { bad "dpkg is required for version comparison"; exit 1; }

echo " field-fix floors — ${MANIFEST#"${ROOT}/"}"
check_floors "${MANIFEST}"

# Negative control: the same check must refuse a manifest that went back to the
# rebuild before each fix, and one that lost a row.
echo " negative control"
SCRATCH="$(mktemp -d)"
trap 'rm -rf "${SCRATCH}"; finish; exit $?' EXIT
sed -e 's/^\(modemmanager\[arm64\]\)=.*/\1=1.24.2-2~ceralive.3+osb3/' \
    -e 's/^\(srtla\[arm64\]\)=.*/\1=4.2.0+osb2/' \
    -e 's/^\(cerastream\[arm64\]\)=.*/\1=2026.9.8+osb3/' \
    -e '/^libmm-glib0\[arm64\]=/d' \
    "${MANIFEST}" >"${SCRATCH}/old.txt"
SAVED_PASS="${PASS}" SAVED_FAIL="${FAIL}"
if check_floors "${SCRATCH}/old.txt" >"${SCRATCH}/old.out"; then
  PASS="${SAVED_PASS}" FAIL="${SAVED_FAIL}"
  bad "an older manifest passed the floors"
else
  PASS="${SAVED_PASS}" FAIL="${SAVED_FAIL}"
  failed="$(grep -c '^  FAIL ' "${SCRATCH}/old.out")"
  if [[ "${failed}" -eq 4 ]]; then
    ok "an older manifest fails all four floors"
  else
    bad "an older manifest failed ${failed} of 4 floors"
  fi
fi
