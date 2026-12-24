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
  # +osb3: the FM350-GL no longer stays registered without data after
  # +CME ERROR: 5847 on the attach context. +osb4: a corrected APN reaches a
  # module that a wrong one left detached, and no +COPS=0 holds its AT port for
  # 120 s in automatic mode. +osb5: a disconnect succeeds when the module has
  # already dropped its PDP context, so the next dial is not blocked.
  "modemmanager[arm64]|1.24.2-2~ceralive.3+osb5|FM350 cannot redial after it lost its PDP context"
  "libmm-glib0[arm64]|1.24.2-2~ceralive.3+osb5|libmm-glib0 must match the patched ModemManager"
  # 4.2.0+osb2: a stop or reload during uplink setup killed the sender by signal,
  # and a reload that added a link stalled every link on DNS. The rebuild on
  # 4.3.0 keeps both and judges a path that dies under a live link by its ACKs.
  "srtla[arm64]|4.3.0+git20261218.e4fa335.osb5|sender keeps using a dead path, stops during uplink setup"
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
# ModemManager rebuild before its floor or to CeraLive's released srtla 4.3.0,
# and one that lost a row.
echo " negative control"
SCRATCH="$(mktemp -d)"
trap 'rm -rf "${SCRATCH}"; finish; exit $?' EXIT
sed -e 's/^\(modemmanager\[arm64\]\)=.*/\1=1.24.2-2~ceralive.3+osb3/' \
    -e 's/^\(srtla\[arm64\]\)=.*/\1=4.3.0/' \
    -e '/^libmm-glib0\[arm64\]=/d' \
    "${MANIFEST}" >"${SCRATCH}/old.txt"
SAVED_PASS="${PASS}" SAVED_FAIL="${FAIL}"
if check_floors "${SCRATCH}/old.txt" >"${SCRATCH}/old.out"; then
  PASS="${SAVED_PASS}" FAIL="${SAVED_FAIL}"
  bad "an older manifest passed the floors"
else
  PASS="${SAVED_PASS}" FAIL="${SAVED_FAIL}"
  failed="$(grep -c '^  FAIL ' "${SCRATCH}/old.out")"
  if [[ "${failed}" -eq 3 ]]; then
    ok "an older manifest fails all three floors"
  else
    bad "an older manifest failed ${failed} of 3 floors"
  fi
fi
