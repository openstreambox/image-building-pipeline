#!/usr/bin/env bash
#
# runtime/regdb-upstream.sh: ship the upstream-signed wireless regulatory database.
#
# The device kernel is built with CONFIG_CFG80211_REQUIRE_SIGNED_REGDB=y and trusts
# only the upstream regdb keys (CONFIG_CFG80211_USE_KERNEL_REGDB_KEYS=y). Debian's
# wireless-regdb installs two copies of the same database behind one alternative:
#
#   regulatory.db -> regulatory.db-debian   priority 100, signed with Debian's key
#                 -> regulatory.db-upstream priority  50, signed with the upstream key
#   (regulatory.db.p7s follows as a slave link)
#
# Left on auto, the Debian pair wins. This kernel rejects its signature at boot
# ("loaded regulatory.db is malformed or signature is missing/invalid"), cfg80211
# keeps the world domain 00, and every `iw reg set` is silently ignored, so the
# operator's country setting never applies. The database files are identical; only
# the signature differs.
#
# regdb_select_upstream puts the alternative in MANUAL mode on the upstream pair.
# dpkg keeps a manual choice across package upgrades: wireless-regdb's prerm skips
# `update-alternatives --remove` on upgrade, and its postinst `--install` lines do
# not override a manual selection. regdb_verify_upstream is the build gate. It
# fails unless all of these hold:
#   * the alternative is manual and its value is the upstream database,
#   * /lib/firmware/regulatory.db{,.p7s} are the alternative links to the upstream pair,
#   * the selected signature verifies against the kernel's own regdb certificates
#     (runtime/regdb/kernel-regdb-certs.pem) and no certificate the file carries,
#   * no copy in a directory the firmware loader searches first (updates/,
#     updates/<kver>/, <kver>/) shadows that pair, unless it verifies the same way.
#
# Test hooks: REGDB_ROOT (default empty = the running root),
#             REGDB_CERTS (default: the certificate file beside this script).
#
# shellcheck shell=bash

if ! declare -F log >/dev/null 2>&1; then
  log() { printf '%s\n' "$*" >&2; }
fi

REGDB_ALTERNATIVE=regulatory.db
REGDB_UPSTREAM=/lib/firmware/regulatory.db-upstream
REGDB_UPSTREAM_P7S=/lib/firmware/regulatory.db.p7s-upstream
REGDB_CERTS_DEFAULT="$(dirname "${BASH_SOURCE[0]}")/regdb/kernel-regdb-certs.pem"

regdb_alternatives() {
  local root="${REGDB_ROOT:-}"
  if [[ -n "${root}" ]]; then
    update-alternatives --root "${root}" "$@"
  else
    update-alternatives "$@"
  fi
}

# regdb_signature_ok <db> <p7s>: the detached signature verifies with one of the
# kernel's regdb certificates. -nointern ignores any certificate embedded in the
# .p7s (Debian's carries its own signer), so only the kernel's keys can pass.
regdb_signature_ok() {
  local db="$1" p7s="$2" certs="${REGDB_CERTS:-${REGDB_CERTS_DEFAULT}}"
  [[ -f "${certs}" ]] || { log "regdb: certificate file missing: ${certs}"; return 1; }
  openssl smime -verify -binary -inform DER -in "${p7s}" -content "${db}" \
    -certfile "${certs}" -nointern -noverify -out /dev/null >/dev/null 2>&1
}

regdb_select_upstream() {
  local root="${REGDB_ROOT:-}"
  if [[ ! -f "${root}${REGDB_UPSTREAM}" || ! -f "${root}${REGDB_UPSTREAM_P7S}" ]]; then
    log "regdb: ${REGDB_UPSTREAM} or ${REGDB_UPSTREAM_P7S} is missing (is wireless-regdb installed?)"
    return 1
  fi
  log "regdb: selecting the upstream-signed regulatory.db (the kernel trusts only the upstream keys)"
  regdb_alternatives --set "${REGDB_ALTERNATIVE}" "${REGDB_UPSTREAM}" >/dev/null
}

regdb_verify_upstream() {
  local root="${REGDB_ROOT:-}" fw="${REGDB_ROOT:-}/lib/firmware"
  local query status value
  if ! query="$(regdb_alternatives --query "${REGDB_ALTERNATIVE}" 2>/dev/null)"; then
    log "regdb: FAIL: no ${REGDB_ALTERNATIVE} alternative is registered"
    return 1
  fi
  status="$(sed -n 's/^Status: //p' <<<"${query}")"
  value="$(sed -n 's/^Value: //p' <<<"${query}")"
  if [[ "${status}" != manual || "${value}" != "${REGDB_UPSTREAM}" ]]; then
    log "regdb: FAIL: ${REGDB_ALTERNATIVE} is '${status:-?}' on '${value:-?}', expected manual on ${REGDB_UPSTREAM}"
    return 1
  fi

  local name target want
  for name in regulatory.db regulatory.db.p7s; do
    want="${REGDB_UPSTREAM}"
    [[ "${name}" == regulatory.db.p7s ]] && want="${REGDB_UPSTREAM_P7S}"
    target="$(readlink "${fw}/${name}" || true)"
    if [[ "${target}" != "/etc/alternatives/${name}" ]]; then
      log "regdb: FAIL: /lib/firmware/${name} -> '${target}', expected the /etc/alternatives/${name} link"
      return 1
    fi
    target="$(readlink "${root}/etc/alternatives/${name}" || true)"
    if [[ "${target}" != "${want}" ]]; then
      log "regdb: FAIL: /etc/alternatives/${name} -> '${target}', expected ${want}"
      return 1
    fi
  done

  if ! regdb_signature_ok "${root}${REGDB_UPSTREAM}" "${root}${REGDB_UPSTREAM_P7S}"; then
    log "regdb: FAIL: ${REGDB_UPSTREAM_P7S} does not verify against the kernel's regdb certificates"
    return 1
  fi

  # The firmware loader tries updates/<kver>/, updates/ and <kver>/ before the
  # firmware root, and it looks up regulatory.db and regulatory.db.p7s separately.
  # <kver> is each installed kernel release; with none installed every
  # subdirectory counts, so the check never passes for want of a kernel.
  local dir kver
  local -a dirs=("${fw}/updates")
  for kver in "${root}"/lib/modules/*/; do
    [[ -d "${kver}" ]] || continue
    kver="$(basename "${kver}")"
    dirs+=("${fw}/updates/${kver}" "${fw}/${kver}")
  done
  if (( ${#dirs[@]} == 1 )); then
    dirs+=("${fw}"/updates/*/ "${fw}"/*/)
  fi
  for dir in "${dirs[@]}"; do
    dir="${dir%/}"
    [[ -d "${dir}" ]] || continue
    [[ -e "${dir}/regulatory.db" || -e "${dir}/regulatory.db.p7s" ]] || continue
    if [[ ! -f "${dir}/regulatory.db" || ! -f "${dir}/regulatory.db.p7s" ]] \
      || ! regdb_signature_ok "${dir}/regulatory.db" "${dir}/regulatory.db.p7s"; then
      log "regdb: FAIL: ${dir#"${root}"} holds a regulatory.db or .p7s that would shadow the upstream pair and does not verify as a pair"
      return 1
    fi
  done

  log "regdb: upstream-signed regulatory.db selected (manual) and verified against the kernel's regdb keys"
}
