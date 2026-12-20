#!/usr/bin/env bash
# shellcheck disable=SC2016  # bash -c bodies expand in the child shell, by design
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "${HERE}/.." && pwd)"
# shellcheck source=tests/lib/assertions.sh
source "${HERE}/lib/assertions.sh"
unset CI GITHUB_ACTIONS CERALIVE_BUILD_MODE
WORK="$(mktemp -d "${TMPDIR:-/tmp}/first-party-override-XXXXXX")"
trap 'rm -rf "${WORK}"' EXIT
for tool in dpkg-deb python3 sha256sum; do
  command -v "${tool}" >/dev/null 2>&1 || { bad "missing ${tool}"; exit 1; }
done

make_deb() {
  local pkg="$1" version="$2" arch="$3" dest="$4" stage="${WORK}/package"
  rm -rf "${stage}"
  mkdir -p "${stage}/DEBIAN" "${stage}/usr/share/ceralive"
  printf 'Package: %s\nVersion: %s\nArchitecture: %s\nMaintainer: Fixture <test@example.com>\nDescription: Local test package\n' \
    "${pkg}" "${version}" "${arch}" >"${stage}/DEBIAN/control"
  printf 'payload\n' >"${stage}/usr/share/ceralive/fixture"
  # Modes a umask-022 build would give, whatever the caller's umask (dpkg-deb wants DEBIAN 0755..0775).
  chmod -R u+rwX,go+rX "${stage}"
  dpkg-deb -b "${stage}" "${dest}" >/dev/null
}

mkdir -p "${WORK}/overrides" "${WORK}/cache"
make_deb ceralive-device 99.2 arm64 "${WORK}/overrides/local.deb"
# Every local override needs its reviewed sha256 row. list_reviewed writes one for each given deb.
list_reviewed() {
  local out="$1" deb; shift
  for deb in "$@"; do
    printf '%s  %s_%s_%s.deb\n' "$(sha256sum "${deb}" | cut -d' ' -f1)" "$(dpkg-deb -f "${deb}" Package)" \
      "$(dpkg-deb -f "${deb}" Version)" "$(dpkg-deb -f "${deb}" Architecture)"
  done >"${out}"
}
export FIRST_PARTY_LOCAL_SHA256_FILE="${WORK}/reviewed-sha"
list_reviewed "${FIRST_PARTY_LOCAL_SHA256_FILE}" "${WORK}/overrides/local.deb"
export TEST_PINS="${WORK}/pins" TEST_OVERRIDE="${WORK}/overrides" TEST_ROOT="${WORK}"
# The shipped reviewed Debian rebuild manifest requires its arm64 debs in every override
# directory; the cases that are not about it run without rebuild rows.
: >"${WORK}/no-debian-rebuilds"
export DEBIAN_REBUILD_DEBS_FILE="${WORK}/no-debian-rebuilds"
# The required rebuild names (lib/fetch-debs.sh) are fixed to the shipped manifest's; these cases
# require none, and the rebuild cases below name their own fixture packages.
export DEBIAN_REBUILD_REQUIRED=""
printf 'ceralive-device=1.0\nceralive-modem-support=1.0\n' >"${TEST_PINS}"
export APT_GPG_PUBLIC_B64
APT_GPG_PUBLIC_B64="$(printf key | base64 -w0)"

fetch_case() {
  local dest="$1"; shift
  mkdir -p "${dest}/debs"
  env DEST="${dest}" CERALIVE_DEBCACHE_DIR="${WORK}/cache" "$@" \
    bash -c 'source "$1"; FIRST_PARTY_APT_PKGS=(ceralive-device); FIRST_PARTY_DEB_VERSIONS_FILE="$TEST_PINS"; fetch_first_party "$DEST/debs"' \
    _ "${ROOT}/lib/fetch-debs.sh"
}

if fetch_case "${WORK}/accepted" CERALIVE_BUILD_MODE=development \
    CERALIVE_FIRST_PARTY_LOCAL_DEBS_DIR="${TEST_OVERRIDE}" >"${WORK}/accepted.log" 2>&1; then
  ok 'development override passes staged identity validation against its own version 99.2 (pin is 1.0)'
else
  bad "development override rejected: $(<"${WORK}/accepted.log")"
fi
sha="$(sha256sum "${TEST_OVERRIDE}/local.deb" | cut -d' ' -f1)"
if python3 - "${WORK}/accepted/first-party-local-override.json" "${sha}" <<'PY'
import json, sys
with open(sys.argv[1], encoding='utf-8') as source:
    rows = json.load(source)
assert rows == [{'package': 'ceralive-device', 'version': '99.2', 'arch': 'arm64',
                 'sha256': sys.argv[2], 'filename': 'ceralive-device_99.2_arm64.deb'}]
PY
then ok 'manifest has exact control identity, digest and staged filename'; else bad 'manifest shape/content'; fi
# The app layer pins what this record names; its reader takes only this writer's shape.
rows="$(bash -c 'eval "$(perl -0777 -ne '"'"'print $1 if /(^local_override_rows\(\) \{.*?^\})/ms'"'"' "$1")"; local_override_rows "$2"' \
  _ "${ROOT}/mkosi/mkosi.images/app/mkosi.postinst.chroot" "${WORK}/accepted/first-party-local-override.json" 2>&1)"
if [[ "${rows}" == $'ceralive-device\t99.2\tarm64' ]]; then
  ok "the app layer's local override reader parses the fetch record"
else
  bad "app layer reader on the fetch record: ${rows}"
fi
staged="${WORK}/accepted/debs/ceralive-device_99.2_arm64.deb"
if [[ -f "${staged}" && "$(stat -c %a "${staged}")" == 644 ]]; then
  ok 'local bytes stage atomically as mode 0644'
else
  bad 'staged file/mode'
fi
if [[ -z "$(ls -A "${WORK}/cache")" ]]; then ok 'local .deb never enters verified .debcache'; else bad 'cache changed'; fi
if [[ "$(grep -Fc 'FIRST-PARTY LOCAL OVERRIDE (bench only): ceralive-device=99.2 sha256=' "${WORK}/accepted.log")" == 1 ]]; then
  ok 'exactly one override warning emitted'
else
  bad 'override warning count'
fi

make_deb ceralive-modem-support 1.0 all "${WORK}/pinned.deb"
export TEST_PINNED_DEB="${WORK}/pinned.deb" TEST_APT_ARGS="${WORK}/apt-args"
if env DEST="${WORK}/partial" CERALIVE_DEBCACHE=0 \
    CERALIVE_FIRST_PARTY_LOCAL_DEBS_DIR="${TEST_OVERRIDE}" bash -c '
      source "$1"
      FIRST_PARTY_APT_PKGS=(ceralive-device ceralive-modem-support)
      FIRST_PARTY_DEB_VERSIONS_FILE="$TEST_PINS"
      mkdir -p "$DEST/debs"
      apt-get() {
        case " $* " in
          *" download "*) printf "%s\n" "$*" >"$TEST_APT_ARGS"; cp "$TEST_PINNED_DEB" ./ceralive-modem-support_1.0_all.deb ;;
        esac
      }
      fetch_first_party "$DEST/debs"
    ' _ "${ROOT}/lib/fetch-debs.sh" >"${WORK}/partial.log" 2>&1; then
  ok 'mixed local + pinned fetch validates both packages'
else
  bad "mixed fetch failed: $(<"${WORK}/partial.log")"
fi
if [[ -s "${TEST_APT_ARGS}" && "$(<"${TEST_APT_ARGS}")" == *'ceralive-modem-support=1.0'* \
   && "$(<"${TEST_APT_ARGS}")" != *'ceralive-device='* ]]; then
  ok 'overridden package excluded from normal apt download list'
else
  bad 'apt download list contains override or omits pinned package'
fi
mkdir -p "${WORK}/empty" "${WORK}/empty-run/debs" "${WORK}/unset-run/debs"
for case_name in empty unset; do
  if [[ "${case_name}" == empty ]]; then
    case_env=(CERALIVE_FIRST_PARTY_LOCAL_DEBS_DIR="${WORK}/empty")
  else
    case_env=()
  fi
  if env DEST="${WORK}/${case_name}-run" "${case_env[@]}" bash -c '
    source "$1"
    FIRST_PARTY_APT_PKGS=(ceralive-modem-support)
    FIRST_PARTY_DEB_VERSIONS_FILE="$TEST_PINS"
    apt-get() { case " $* " in *" download "*) cp "$TEST_PINNED_DEB" ./ceralive-modem-support_1.0_all.deb ;; esac; }
    fetch_first_party "$DEST/debs"
  ' _ "${ROOT}/lib/fetch-debs.sh" >"${WORK}/${case_name}.log" 2>&1 \
    && [[ "$(<"${WORK}/${case_name}-run/first-party-local-override.json")" == '[]' ]]; then
    ok "${case_name} override writes an empty JSON array"
  else
    bad "${case_name} override manifest missing/invalid: $(<"${WORK}/${case_name}.log")"
  fi
done

reject() {
  local title="$1" expected="$2"; shift 2
  if fetch_case "${WORK}/rejected-${title}" "$@" >"${WORK}/rejected.log" 2>&1; then
    bad "${title}: override accepted"
  elif grep -Fq "${expected}" "${WORK}/rejected.log"; then
    ok "${title}: refused before accepting override"
  else
    bad "${title}: wrong refusal: $(<"${WORK}/rejected.log")"
  fi
}
reject production 'refused in production mode' CERALIVE_BUILD_MODE=production CERALIVE_FIRST_PARTY_LOCAL_DEBS_DIR="${TEST_OVERRIDE}"
reject actions 'refused in GitHub Actions' CI=true GITHUB_ACTIONS=true CERALIVE_BUILD_MODE=development CERALIVE_FIRST_PARTY_LOCAL_DEBS_DIR="${TEST_OVERRIDE}"
make_deb wrong-name 99.2 arm64 "${TEST_OVERRIDE}/local.deb"
reject unknown 'unknown first-party local override package' CERALIVE_FIRST_PARTY_LOCAL_DEBS_DIR="${TEST_OVERRIDE}"
make_deb ceralive-device 99.2 arm64 "${TEST_OVERRIDE}/local.deb"
list_reviewed "${FIRST_PARTY_LOCAL_SHA256_FILE}" "${TEST_OVERRIDE}/local.deb"
cp "${TEST_OVERRIDE}/local.deb" "${TEST_OVERRIDE}/duplicate.deb"
reject duplicate 'duplicate first-party local override package' CERALIVE_FIRST_PARTY_LOCAL_DEBS_DIR="${TEST_OVERRIDE}"
rm "${TEST_OVERRIDE}/duplicate.deb"
make_deb ceralive-device 99.2 amd64 "${TEST_OVERRIDE}/local.deb"
reject architecture 'architecture/identity mismatch' CERALIVE_FIRST_PARTY_LOCAL_DEBS_DIR="${TEST_OVERRIDE}"
make_deb ceralive-device 99.2 all "${TEST_OVERRIDE}/local.deb"
reject arch-all-disallowed 'architecture/identity mismatch' CERALIVE_FIRST_PARTY_LOCAL_DEBS_DIR="${TEST_OVERRIDE}"
make_deb ceralive-modem-support 99.2 all "${TEST_OVERRIDE}/local.deb"
list_reviewed "${FIRST_PARTY_LOCAL_SHA256_FILE}" "${TEST_OVERRIDE}/local.deb"
if env DEST="${WORK}/arch-all" CERALIVE_FIRST_PARTY_LOCAL_DEBS_DIR="${TEST_OVERRIDE}" \
    bash -c 'source "$1"; FIRST_PARTY_APT_PKGS=(ceralive-modem-support); FIRST_PARTY_DEB_VERSIONS_FILE="$TEST_PINS"; mkdir -p "$DEST/debs"; fetch_first_party "$DEST/debs"' \
      _ "${ROOT}/lib/fetch-debs.sh" >"${WORK}/arch-all.log" 2>&1; then
  ok 'arch-all allowlisted companion accepts Architecture: all'
else
  bad "arch-all companion rejected: $(<"${WORK}/arch-all.log")"
fi

# Captured once from the pre-change fetch_first_party with the same deterministic
# logger and fixed DEST; keep its pins fixed too, so later image releases do not
# change the subject of this local-override regression.
cat >"${WORK}/golden-versions.yaml" <<'PINS'
srt:
  pin: srt-v1.5.7+ceralive.2
cerastream:
  pin: v2026.9.6
CeraUI:
  pin: v2026.9.3
srtla:
  pin: v4.1.0
modem-stack:
  pin: v1.4.0
PINS
cat >"${WORK}/golden-debs.txt" <<'PINS'
libsrt1.5-ceralive=1.5.7+ceralive.2
cerastream=2026.9.6
gstreamer1.0-libuvcsrc=2026.9.0
ceralive-device[amd64]=2026.9.3-20260920T155651.ec522ad
ceralive-device[arm64]=2026.9.3-20260920T155654.ec522ad
srtla=4.1.0
modemmanager=1.24.2-2~ceralive.3
libmm-glib0=1.24.2-2~ceralive.3
libmbim-glib4=1.34.0-1~ceralive.3
libmbim-proxy=1.34.0-1~ceralive.3
libmbim-utils=1.34.0-1~ceralive.3
libqmi-glib5=1.38.0-1~ceralive.3
libqmi-proxy=1.38.0-1~ceralive.3
libqmi-utils=1.38.0-1~ceralive.3
libqrtr-glib0=1.4.0-1~ceralive.3
ceralive-modem-support=1.4.0
ceralive-apt-credentials=1.0.0
PINS
plan() {
  DRY_RUN=1 DEST=/tmp/ceralive-task44-golden ARCH=arm64 CERALIVE_APT_PROXY=off \
    VERSIONS_YAML="${WORK}/golden-versions.yaml" FIRST_PARTY_DEB_VERSIONS_FILE="${WORK}/golden-debs.txt" \
    bash -c 'source "$1" >/dev/null; log_info() { printf "INFO %s\n" "$*"; }; log_warn() { printf "WARN %s\n" "$*"; }; log_success() { printf "OK %s\n" "$*"; }; fetch_first_party "${DEST}/debs"' _ "${ROOT}/lib/fetch-debs.sh"
}
read -r -d '' baseline <<'PLAN' || :
INFO first-party pins (versions.yaml):
INFO   srt = srt-v1.5.7+ceralive.2
INFO   cerastream = v2026.9.6
INFO   CeraUI = v2026.9.3
INFO   srtla = v4.1.0
INFO   modem-stack = v1.4.0
INFO first-party source: https://apt.ceralive.tv/dists/stable/binary-arm64/ (GPG Signed-By + mTLS)
INFO first-party packages: libsrt1.5-ceralive cerastream gstreamer1.0-libuvcsrc ceralive-device srtla modemmanager libmm-glib0 libmbim-glib4 libmbim-proxy libmbim-utils libqmi-glib5 libqmi-proxy libqmi-utils libqrtr-glib0 ceralive-modem-support ceralive-apt-credentials
INFO first-party apt specs: libsrt1.5-ceralive=1.5.7+ceralive.2 cerastream=2026.9.6 gstreamer1.0-libuvcsrc=2026.9.0 ceralive-device=2026.9.3-20260920T155654.ec522ad srtla=4.1.0 modemmanager=1.24.2-2~ceralive.3 libmm-glib0=1.24.2-2~ceralive.3 libmbim-glib4=1.34.0-1~ceralive.3 libmbim-proxy=1.34.0-1~ceralive.3 libmbim-utils=1.34.0-1~ceralive.3 libqmi-glib5=1.38.0-1~ceralive.3 libqmi-proxy=1.38.0-1~ceralive.3 libqmi-utils=1.38.0-1~ceralive.3 libqrtr-glib0=1.4.0-1~ceralive.3 ceralive-modem-support=1.4.0 ceralive-apt-credentials=1.0.0
INFO DRY-RUN would run: mkdir -p /tmp/ceralive-task44-golden/debs/.apt-state-firstparty/lists/partial /tmp/ceralive-task44-golden/debs/.apt-state-firstparty/cache/archives/partial /tmp/ceralive-task44-golden/debs/.apt-state-firstparty/certs
INFO DRY-RUN would write deb822 source -> /tmp/ceralive-task44-golden/debs/.apt-state-firstparty/ceralive.sources: Types=deb URIs=https://apt.ceralive.tv/dists/stable/binary-arm64/ Suites=./ Signed-By=/tmp/ceralive-task44-golden/debs/.apt-state-firstparty/ceralive-archive-keyring.gpg
INFO DRY-RUN: would install GPG keyring from APT_GPG_PUBLIC_B64 -> /tmp/ceralive-task44-golden/debs/.apt-state-firstparty/ceralive-archive-keyring.gpg
INFO DRY-RUN would run: apt-get -o Dir::Etc::SourceList=/tmp/ceralive-task44-golden/debs/.apt-state-firstparty/ceralive.sources -o Dir::Etc::SourceParts=- -o Dir::State::Lists=/tmp/ceralive-task44-golden/debs/.apt-state-firstparty/lists -o Dir::Cache=/tmp/ceralive-task44-golden/debs/.apt-state-firstparty/cache -o Dir::Cache::Archives=/tmp/ceralive-task44-golden/debs/.apt-state-firstparty/cache/archives -o APT::Architecture=arm64 update
INFO DRY-RUN would run: (cd /tmp/ceralive-task44-golden/debs && apt-get -o Dir::Etc::SourceList=/tmp/ceralive-task44-golden/debs/.apt-state-firstparty/ceralive.sources -o Dir::Etc::SourceParts=- -o Dir::State::Lists=/tmp/ceralive-task44-golden/debs/.apt-state-firstparty/lists -o Dir::Cache=/tmp/ceralive-task44-golden/debs/.apt-state-firstparty/cache -o Dir::Cache::Archives=/tmp/ceralive-task44-golden/debs/.apt-state-firstparty/cache/archives -o APT::Architecture=arm64 download libsrt1.5-ceralive=1.5.7+ceralive.2 cerastream=2026.9.6 gstreamer1.0-libuvcsrc=2026.9.0 ceralive-device=2026.9.3-20260920T155654.ec522ad srtla=4.1.0 modemmanager=1.24.2-2~ceralive.3 libmm-glib0=1.24.2-2~ceralive.3 libmbim-glib4=1.34.0-1~ceralive.3 libmbim-proxy=1.34.0-1~ceralive.3 libmbim-utils=1.34.0-1~ceralive.3 libqmi-glib5=1.38.0-1~ceralive.3 libqmi-proxy=1.38.0-1~ceralive.3 libqmi-utils=1.38.0-1~ceralive.3 libqrtr-glib0=1.4.0-1~ceralive.3 ceralive-modem-support=1.4.0 ceralive-apt-credentials=1.0.0)  # from https://apt.ceralive.tv/dists/stable/
PLAN
if [[ "$(plan 2>/dev/null)" == "${baseline%$'\n'}" ]]; then
  ok 'unset DRY_RUN plan byte-identical to the pre-change capture (fixed DEST/logger)'
else
  bad 'unset DRY_RUN plan differs from the pre-change capture'
fi

if grep -l 'CERALIVE_FIRST_PARTY_LOCAL_DEBS_DIR' "${ROOT}"/.github/workflows/*.yml >/dev/null; then
  bad 'a GitHub workflow sets the bench-only override variable'
else
  ok 'no GitHub workflow sets the bench-only override variable'
fi

make_deb ceralive-device 99.2 arm64 "${TEST_OVERRIDE}/local.deb"
list_reviewed "${FIRST_PARTY_LOCAL_SHA256_FILE}" "${TEST_OVERRIDE}/local.deb"
export TEST_LOCK_DEST="${WORK}/locked"
mkdir -p "${TEST_LOCK_DEST}/debs"
if env DEST="${TEST_LOCK_DEST}" CERALIVE_FIRST_PARTY_LOCAL_DEBS_DIR="${TEST_OVERRIDE}" bash -c '
  source "$1"
  FIRST_PARTY_APT_PKGS=(ceralive-device)
  FIRST_PARTY_DEB_VERSIONS_FILE="$TEST_PINS"
  fetch_first_party "$DEST/debs"
  fetch_lock_sidecar
' _ "${ROOT}/lib/fetch-debs.sh" >"${WORK}/locked.log" 2>&1; then
  if python3 - "${TEST_LOCK_DEST}" <<'PY'
import hashlib, json, pathlib, sys
dest = pathlib.Path(sys.argv[1])
override, = json.loads((dest / "first-party-local-override.json").read_text())
receipt, = [json.loads(line) for line in (dest / "packages-lock/fetch.jsonl").read_text().splitlines()]
assert receipt == {"name": override["package"], "version": override["version"],
                   "arch": override["arch"], "origin": "first-party-local-override",
                   "sha256": override["sha256"]}
assert override["sha256"] == hashlib.sha256((dest / "debs" / override["filename"]).read_bytes()).hexdigest()
PY
  then ok 'real fetch sidecar preserves local override origin and recorded sha256'; else bad 'local override lock receipt mismatch'; fi
else
  bad "real fetch sidecar rejected local override: $(<"${WORK}/locked.log")"
fi
python3 - "${TEST_LOCK_DEST}/first-party-local-override.json" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as source:
    rows = json.load(source)
rows[0]["sha256"] = "0" * 64
with open(sys.argv[1], "w", encoding="utf-8") as output:
    json.dump(rows, output)
PY
if env DEST="${TEST_LOCK_DEST}" bash -c '
  source "$1"
  FIRST_PARTY_APT_PKGS=(ceralive-device)
  fetch_lock_sidecar
' _ "${ROOT}/lib/fetch-debs.sh" >"${WORK}/tampered-lock.log" 2>&1; then
  bad 'sidecar accepted a local override with a tampered recorded sha256'
elif grep -Fq 'verified digest identity mismatch for ceralive-device=99.2/arm64' "${WORK}/tampered-lock.log"; then
  ok 'sidecar refuses tampered local override digest via identity check'
else
  bad "sidecar rejected tampering for the wrong reason: $(<"${WORK}/tampered-lock.log")"
fi
# Reviewed downstream rebuild: a package pinned to a version listed in the sha256 manifest
# accepts only that version and those bytes.
mkdir -p "${WORK}/rebuild" "${WORK}/rebuild-in"
make_deb modemmanager 1.0+osb1 arm64 "${WORK}/rebuild/reviewed.deb"
make_deb modemmanager 1.0 arm64 "${WORK}/rebuild/released.deb"
printf 'modemmanager[arm64]=1.0+osb1\nmodemmanager=1.0\n' >"${WORK}/rebuild-pins"
printf '# comment line\n%s  modemmanager_1.0+osb1_arm64.deb\n' \
  "$(sha256sum "${WORK}/rebuild/reviewed.deb" | cut -d' ' -f1)" >"${WORK}/rebuild-sha"
export TEST_REBUILD_PINS="${WORK}/rebuild-pins" TEST_REBUILD_SHA="${WORK}/rebuild-sha"
rebuild_case() {
  local name="$1" deb="$2" dest="${WORK}/rebuild-${1}"
  rm -rf "${WORK}/rebuild-in" && mkdir -p "${WORK}/rebuild-in" "${dest}/debs"
  [[ -z "${deb}" ]] || cp "${deb}" "${WORK}/rebuild-in/x.deb"
  env DEST="${dest}" ARCH=arm64 CERALIVE_DEBCACHE=0 CERALIVE_FIRST_PARTY_LOCAL_DEBS_DIR="${WORK}/rebuild-in" bash -c '
    source "$1"
    FIRST_PARTY_APT_PKGS=(modemmanager)
    FIRST_PARTY_DEB_VERSIONS_FILE="$TEST_REBUILD_PINS"
    FIRST_PARTY_LOCAL_SHA256_FILE="$TEST_REBUILD_SHA"
    fetch_first_party "$DEST/debs"
  ' _ "${ROOT}/lib/fetch-debs.sh" >"${WORK}/rebuild-${name}.log" 2>&1
}
if rebuild_case reviewed "${WORK}/rebuild/reviewed.deb"; then
  ok 'reviewed rebuild override with the listed version and sha256 is accepted'
else
  bad "reviewed rebuild override rejected: $(<"${WORK}/rebuild-reviewed.log")"
fi
if ! rebuild_case released "${WORK}/rebuild/released.deb" \
   && grep -Fq 'is not the reviewed rebuild modemmanager=1.0+osb1' "${WORK}/rebuild-released.log"; then
  ok 'override with the released version instead of the reviewed rebuild is refused'
else
  bad "released-version override not refused: $(<"${WORK}/rebuild-released.log")"
fi
dpkg-deb -R "${WORK}/rebuild/reviewed.deb" "${WORK}/rebuild-x2"
printf 'other\n' >"${WORK}/rebuild-x2/usr/share/ceralive/fixture"
dpkg-deb --root-owner-group -b "${WORK}/rebuild-x2" "${WORK}/rebuild/other.deb" >/dev/null 2>&1
if ! rebuild_case other-bytes "${WORK}/rebuild/other.deb" \
   && grep -Fq 'not the reviewed' "${WORK}/rebuild-other-bytes.log" \
   && grep -Fq 'has sha256' "${WORK}/rebuild-other-bytes.log"; then
  ok 'override with the reviewed version but other bytes is refused'
else
  bad "other-bytes override not refused: $(<"${WORK}/rebuild-other-bytes.log")"
fi

for broken in missing duplicate malformed; do
  case "${broken}" in
    missing) export TEST_REBUILD_SHA="${WORK}/no-such-sha256.txt" ;;
    duplicate) cat "${WORK}/rebuild-sha" "${WORK}/rebuild-sha" >"${WORK}/sha-${broken}.txt"
               export TEST_REBUILD_SHA="${WORK}/sha-${broken}.txt" ;;
    malformed) printf 'abc  modemmanager_1.0+osb1_arm64.deb\n' >"${WORK}/sha-${broken}.txt"
               export TEST_REBUILD_SHA="${WORK}/sha-${broken}.txt" ;;
  esac
  if ! rebuild_case "sha-${broken}" "${WORK}/rebuild/released.deb" \
     && ! rebuild_case "sha-${broken}-reviewed" "${WORK}/rebuild/reviewed.deb" \
     && grep -Fq 'no single reviewed sha256' "${WORK}/rebuild-sha-${broken}-reviewed.log"; then
    ok "${broken} reviewed sha256 row refuses every override of a +osb pin"
  else
    bad "${broken} reviewed sha256 row did not fail closed: $(<"${WORK}/rebuild-sha-${broken}.log")"
  fi
done
export TEST_REBUILD_SHA="${WORK}/rebuild-sha"

# A +osb pin with no local file is refused before any transport is asked for it, with an
# empty override directory and with no override directory at all. Both transports are
# stubs on PATH that only record a call, so a regression can never reach a real index.
STUB="${WORK}/transport-stub"; CALLS="${WORK}/transport-calls"
mkdir -p "${STUB}"
for tool in apt-get curl; do
  printf '#!/bin/sh\nprintf "%%s %%s\\n" "${0##*/}" "$*" >>"%s"\nexit 97\n' "${CALLS}" >"${STUB}/${tool}"
  chmod +x "${STUB}/${tool}"
done
rm -f "${CALLS}"
if ! PATH="${STUB}:${PATH}" rebuild_case no-local "" \
   && grep -Fq 'modemmanager=1.0+osb1 is a reviewed downstream rebuild' "${WORK}/rebuild-no-local.log" \
   && ! grep -Eq 'apt-get|curl' "${WORK}/rebuild-no-local.log" \
   && [[ ! -e "${CALLS}" ]]; then
  ok 'a +osb pin without its local file is refused before any download'
else
  bad "+osb pin without a local file was not refused up front: $(<"${WORK}/rebuild-no-local.log") $(cat "${CALLS}" 2>/dev/null)"
fi
rm -f "${CALLS}"
mkdir -p "${WORK}/rebuild-unset/debs"
if ! env -u CERALIVE_FIRST_PARTY_LOCAL_DEBS_DIR PATH="${STUB}:${PATH}" DEST="${WORK}/rebuild-unset" ARCH=arm64 CERALIVE_DEBCACHE=0 bash -c '
    source "$1"
    FIRST_PARTY_APT_PKGS=(modemmanager)
    FIRST_PARTY_DEB_VERSIONS_FILE="$TEST_REBUILD_PINS"
    FIRST_PARTY_LOCAL_SHA256_FILE="$TEST_REBUILD_SHA"
    fetch_first_party "$DEST/debs"
  ' _ "${ROOT}/lib/fetch-debs.sh" >"${WORK}/rebuild-unset.log" 2>&1 \
   && grep -Fq 'is a reviewed downstream rebuild' "${WORK}/rebuild-unset.log" \
   && [[ ! -e "${CALLS}" ]]; then
  ok 'a +osb pin is refused when no local override directory is given'
else
  bad "+osb pin without an override directory was not refused: $(<"${WORK}/rebuild-unset.log") $(cat "${CALLS}" 2>/dev/null)"
fi

# A rebuild from a commit after the release (X.Y.Z+gitYYYYMMDD.<commit>.osbN) has no "+osb" in
# it but is the same kind of pin: only the reviewed bytes, and never fetched.
make_deb modemmanager 1.0+git20261218.e4fa335.osb1 arm64 "${WORK}/rebuild/git-reviewed.deb"
printf 'modemmanager[arm64]=1.0+git20261218.e4fa335.osb1\nmodemmanager=1.0\n' >"${WORK}/rebuild-git-pins"
printf '%s  modemmanager_1.0+git20261218.e4fa335.osb1_arm64.deb\n' \
  "$(sha256sum "${WORK}/rebuild/git-reviewed.deb" | cut -d' ' -f1)" >"${WORK}/rebuild-git-sha"
export TEST_REBUILD_PINS="${WORK}/rebuild-git-pins" TEST_REBUILD_SHA="${WORK}/rebuild-git-sha"
if rebuild_case git-reviewed "${WORK}/rebuild/git-reviewed.deb"; then
  ok 'reviewed +git….osbN rebuild with the listed version and sha256 is accepted'
else
  bad "reviewed +git….osbN rebuild rejected: $(<"${WORK}/rebuild-git-reviewed.log")"
fi
if ! rebuild_case git-released "${WORK}/rebuild/released.deb" \
   && grep -Fq 'is not the reviewed rebuild modemmanager=1.0+git20261218.e4fa335.osb1' "${WORK}/rebuild-git-released.log"; then
  ok 'a +git….osbN pin refuses the released version'
else
  bad "+git….osbN pin accepted the released version: $(<"${WORK}/rebuild-git-released.log")"
fi
printf '%s  modemmanager_1.0+git20261218.e4fa335.osb1_arm64.deb\n' \
  "$(sha256sum "${WORK}/rebuild/released.deb" | cut -d' ' -f1)" >"${WORK}/rebuild-git-sha-other"
export TEST_REBUILD_SHA="${WORK}/rebuild-git-sha-other"
if ! rebuild_case git-other-bytes "${WORK}/rebuild/git-reviewed.deb" \
   && grep -Fq 'has sha256' "${WORK}/rebuild-git-other-bytes.log"; then
  ok 'a +git….osbN pin refuses bytes other than the reviewed sha256'
else
  bad "+git….osbN pin accepted unreviewed bytes: $(<"${WORK}/rebuild-git-other-bytes.log")"
fi
export TEST_REBUILD_SHA="${WORK}/rebuild-git-sha"
rm -f "${CALLS}"
if ! PATH="${STUB}:${PATH}" rebuild_case git-no-local "" \
   && grep -Fq 'modemmanager=1.0+git20261218.e4fa335.osb1 is a reviewed downstream rebuild' "${WORK}/rebuild-git-no-local.log" \
   && [[ ! -e "${CALLS}" ]]; then
  ok 'a +git….osbN pin without its local file is refused before any download'
else
  bad "+git….osbN pin without a local file was not refused up front: $(<"${WORK}/rebuild-git-no-local.log") $(cat "${CALLS}" 2>/dev/null)"
fi

# A decorated rebuild pin (osbN followed by more) is refused outright: the fetch path would
# otherwise read it as a published release and ask a transport for it.
printf 'modemmanager[arm64]=1.0+osb1+abcdef0\nmodemmanager=1.0\n' >"${WORK}/rebuild-decorated-pins"
export TEST_REBUILD_PINS="${WORK}/rebuild-decorated-pins"
rm -f "${CALLS}"
if ! PATH="${STUB}:${PATH}" rebuild_case decorated "" \
   && grep -Fq 'pin 1.0+osb1+abcdef0 decorates a downstream rebuild' "${WORK}/rebuild-decorated.log" \
   && [[ ! -e "${CALLS}" ]]; then
  ok 'a decorated +osbN pin is refused before any download'
else
  bad "decorated +osbN pin was not refused: $(<"${WORK}/rebuild-decorated.log") $(cat "${CALLS}" 2>/dev/null)"
fi
export TEST_REBUILD_PINS="${WORK}/rebuild-git-pins"

# A sealed import trusts the signed index digest, so it must refuse a rebuild pin before it
# opens the sealed repository, as the online transport does.
rm -f "${CALLS}"
mkdir -p "${WORK}/rebuild-sealed/debs"
if ! env -u CERALIVE_FIRST_PARTY_LOCAL_DEBS_DIR PATH="${STUB}:${PATH}" DEST="${WORK}/rebuild-sealed" ARCH=arm64 CERALIVE_DEBCACHE=0 \
     CERALIVE_SEALED_INPUTS="${WORK}/no-such-sealed-inputs" bash -c '
    source "$1"
    FIRST_PARTY_APT_PKGS=(modemmanager)
    FIRST_PARTY_DEB_VERSIONS_FILE="$TEST_REBUILD_PINS"
    FIRST_PARTY_LOCAL_SHA256_FILE="$TEST_REBUILD_SHA"
    fetch_first_party "$DEST/debs"
  ' _ "${ROOT}/lib/fetch-debs.sh" >"${WORK}/rebuild-sealed.log" 2>&1 \
   && grep -Fq 'modemmanager=1.0+git20261218.e4fa335.osb1 is a reviewed downstream rebuild' "${WORK}/rebuild-sealed.log" \
   && [[ ! -e "${CALLS}" ]]; then
  ok 'a sealed import refuses a +git….osbN pin before staging'
else
  bad "sealed import did not refuse the rebuild pin first: $(<"${WORK}/rebuild-sealed.log") $(cat "${CALLS}" 2>/dev/null)"
fi
export TEST_REBUILD_PINS="${WORK}/rebuild-pins" TEST_REBUILD_SHA="${WORK}/rebuild-sha"

# CeraUI: the version pin stays a published release, so only the sha256 row names the build the
# image carries. The row holds it exactly as a +osbN pin holds the engine.
CU="${WORK}/ceraui"
mkdir -p "${CU}"
make_deb ceralive-device 1.1-train arm64 "${CU}/reviewed.deb"
make_deb ceralive-device 1.2-train arm64 "${CU}/other-version.deb"
make_deb ceralive-device 1.0 arm64 "${CU}/released.deb"
make_deb ceralive-device 1.0 amd64 "${CU}/amd64.deb"
make_deb srtla 9.9 arm64 "${CU}/unlisted.deb"
dpkg-deb -R "${CU}/reviewed.deb" "${CU}/x"
printf 'other\n' >"${CU}/x/usr/share/ceralive/fixture"
dpkg-deb --root-owner-group -b "${CU}/x" "${CU}/other-bytes.deb" >/dev/null 2>&1
printf 'ceralive-device=1.0\nsrtla=1.0\n' >"${CU}/pins"
list_reviewed "${CU}/sha" "${CU}/reviewed.deb"
list_reviewed "${CU}/sha-none" "${CU}/unlisted.deb"
cat "${CU}/sha" "${CU}/sha" >"${CU}/sha-duplicate"
# Two versions of one package: which one is reviewed is then unclear, so neither is.
list_reviewed "${CU}/sha-two-versions" "${CU}/reviewed.deb" "${CU}/other-version.deb"
sed 's/^...//' "${CU}/sha" >"${CU}/sha-malformed"
# ceraui_case <name> <arch> <sha manifest> <package> [deb]: without a deb no override directory is set.
# CU_ENV holds extra environment for the fetch.
CU_ENV=()
ceraui_case() {
  local name="$1" arch="$2" manifest="$3" pkg="$4" deb="${5:-}" dir=()
  rm -rf "${CU}/in" "${CU}/run-${name}" "${CALLS}" && mkdir -p "${CU}/in" "${CU}/run-${name}/debs"
  if [[ -n "${deb}" ]]; then
    cp "${CU}/${deb}" "${CU}/in/x.deb"
    dir=(CERALIVE_FIRST_PARTY_LOCAL_DEBS_DIR="${CU}/in")
  fi
  env -u CERALIVE_FIRST_PARTY_LOCAL_DEBS_DIR "${dir[@]}" "${CU_ENV[@]}" PATH="${STUB}:${PATH}" DEST="${CU}/run-${name}" ARCH="${arch}" \
    CERALIVE_DEBCACHE=0 FIRST_PARTY_LOCAL_SHA256_FILE="${CU}/${manifest}" TEST_PKG="${pkg}" TEST_CU_PINS="${CU}/pins" bash -c '
    source "$1"
    FIRST_PARTY_APT_PKGS=("$TEST_PKG")
    FIRST_PARTY_DEB_VERSIONS_FILE="$TEST_CU_PINS"
    fetch_first_party "$DEST/debs"
  ' _ "${ROOT}/lib/fetch-debs.sh" >"${CU}/${name}.log" 2>&1
}
ceraui_reject() {
  local name="$1" expected="$2"; shift 2
  if ceraui_case "${name}" "$@"; then
    bad "CeraUI ${name}: accepted"
  elif [[ -e "${CALLS}" ]]; then
    bad "CeraUI ${name}: reached a transport: $(<"${CALLS}")"
  elif grep -Fq "${expected}" "${CU}/${name}.log"; then
    ok "CeraUI ${name}: refused before any download"
  else
    bad "CeraUI ${name}: wrong refusal: $(<"${CU}/${name}.log")"
  fi
}
if ceraui_case reviewed arm64 sha ceralive-device reviewed.deb; then
  ok 'the reviewed CeraUI package is accepted on a released version pin'
else
  bad "reviewed CeraUI package rejected: $(<"${CU}/reviewed.log")"
fi
ceraui_reject other-bytes 'has sha256' arm64 sha ceralive-device other-bytes.deb
ceraui_reject other-version 'is not the reviewed ceralive-device_1.1-train_arm64.deb' arm64 sha ceralive-device other-version.deb
ceraui_reject released-version 'is not the reviewed ceralive-device_1.1-train_arm64.deb' arm64 sha ceralive-device released.deb
ceraui_reject not-supplied 'would replace the reviewed local file ceralive-device_1.1-train_arm64.deb' arm64 sha ceralive-device
ceraui_reject no-row 'no single reviewed sha256' arm64 sha-none ceralive-device reviewed.deb
ceraui_reject no-row-not-supplied 'has no row for ceralive-device (arm64), which must have one' arm64 sha-none ceralive-device
ceraui_reject no-manifest 'no single reviewed sha256' arm64 absent ceralive-device reviewed.deb
ceraui_reject no-manifest-not-supplied 'no single reviewed sha256' arm64 absent ceralive-device
for broken in duplicate two-versions malformed; do
  ceraui_reject "${broken}-row" 'no single reviewed sha256' arm64 "sha-${broken}" ceralive-device reviewed.deb
done
# The environment cannot switch the requirement off.
CU_ENV=(FIRST_PARTY_LOCAL_SHA256_REQUIRED=)
ceraui_reject no-row-cleared-requirement 'has no row for ceralive-device (arm64), which must have one' arm64 sha-none ceralive-device
# A row in the Debian rebuild manifest must not stand in for the CeraUI row, with or without one.
printf 'ceralive-device 1.0 arm64 %s\n' "$(sha256sum "${CU}/released.deb" | cut -d' ' -f1)" >"${CU}/debian-row"
CU_ENV=(DEBIAN_REBUILD_DEBS_FILE="${CU}/debian-row")
ceraui_reject debian-row 'lists the first-party package ceralive-device' arm64 sha ceralive-device released.deb
ceraui_reject debian-row-only 'lists the first-party package ceralive-device' arm64 sha-none ceralive-device released.deb
ceraui_reject debian-row-not-supplied 'lists the first-party package ceralive-device' arm64 sha ceralive-device
CU_ENV=()
# The rule is not a list of two packages: any other first-party override needs its row too.
ceraui_reject unlisted-package 'no single reviewed sha256' arm64 sha srtla unlisted.deb
# amd64 has no reviewed CeraUI and keeps the release: the fetch goes on to the transport.
if ! ceraui_case amd64-release amd64 sha ceralive-device && [[ -e "${CALLS}" ]]; then
  ok 'amd64 without a row still asks the transport for the released CeraUI'
else
  bad "amd64 release fetch was stopped: $(<"${CU}/amd64-release.log")"
fi

# Reviewed Debian rebuilds (manifests/debian-rebuild-debs.txt): Debian package names the
# override accepts only at the listed version and bytes, and requires for that architecture.
DR="${WORK}/debian-rebuild"
mkdir -p "${DR}/src"
make_deb network-manager 1.0-1+r.1 arm64 "${DR}/src/nm.deb"
make_deb wpasupplicant 2:1.0-1+r.1 arm64 "${DR}/src/wpa.deb"
make_deb wpasupplicant 2:1.0-1 arm64 "${DR}/src/wpa-stock.deb"
make_deb ceralive-device 99.2 arm64 "${DR}/src/device.deb"
make_deb network-manager 1.0-1+r.1 amd64 "${DR}/src/nm-amd64.deb"
make_deb ceralive-device 99.2 amd64 "${DR}/src/device-amd64.deb"
list_reviewed "${FIRST_PARTY_LOCAL_SHA256_FILE}" "${DR}/src/device.deb" "${DR}/src/device-amd64.deb"
# Same identity, other bytes.
rm -rf "${WORK}/package" && mkdir -p "${WORK}/package/DEBIAN" "${WORK}/package/usr/share/ceralive"
printf 'Package: network-manager\nVersion: 1.0-1+r.1\nArchitecture: arm64\nMaintainer: Fixture <test@example.com>\nDescription: Local test package\n' \
  >"${WORK}/package/DEBIAN/control"
printf 'other payload\n' >"${WORK}/package/usr/share/ceralive/fixture"
dpkg-deb -b "${WORK}/package" "${DR}/src/nm-other.deb" >/dev/null
printf '# package  version  arch  sha256\nnetwork-manager  1.0-1+r.1  arm64  %s\nwpasupplicant  2:1.0-1+r.1  arm64  %s\n' \
  "$(sha256sum "${DR}/src/nm.deb" | cut -d' ' -f1)" "$(sha256sum "${DR}/src/wpa.deb" | cut -d' ' -f1)" >"${DR}/manifest.good"
cp "${DR}/manifest.good" "${DR}/manifest"
export TEST_DR_MANIFEST="${DR}/manifest" TEST_DR_REQUIRED="arm64:network-manager arm64:wpasupplicant"
debian_rebuild_case() {
  local name="$1" arch="$2" dest="${DR}/run-$1" deb; shift 2
  rm -rf "${DR}/in" "${dest}" && mkdir -p "${DR}/in" "${dest}/debs"
  for deb in "$@"; do cp "${DR}/src/${deb}" "${DR}/in/${deb}"; done
  env DEST="${dest}" ARCH="${arch}" CERALIVE_DEBCACHE=0 CERALIVE_FIRST_PARTY_LOCAL_DEBS_DIR="${DR}/in" \
    DEBIAN_REBUILD_DEBS_FILE="${TEST_DR_MANIFEST}" DEBIAN_REBUILD_REQUIRED="${TEST_DR_REQUIRED}" bash -c '
    source "$1"
    FIRST_PARTY_APT_PKGS=(ceralive-device)
    FIRST_PARTY_DEB_VERSIONS_FILE="$TEST_PINS"
    fetch_first_party "$DEST/debs" && fetch_lock_sidecar
  ' _ "${ROOT}/lib/fetch-debs.sh" >"${DR}/${name}.log" 2>&1
}
dr_reject() {
  local title="$1" expected="$2"; shift 2
  if debian_rebuild_case "${title}" "$@"; then
    bad "${title}: accepted"
  elif grep -Fq "${expected}" "${DR}/${title}.log"; then
    ok "${title}: refused"
  else
    bad "${title}: wrong refusal: $(<"${DR}/${title}.log")"
  fi
}
if debian_rebuild_case accepted arm64 device.deb nm.deb wpa.deb; then
  ok 'reviewed Debian rebuilds at the listed versions and bytes are accepted'
else
  bad "reviewed Debian rebuilds rejected: $(<"${DR}/accepted.log")"
fi
if python3 - "${DR}/run-accepted" <<'PY'
import hashlib, json, pathlib, sys
dest = pathlib.Path(sys.argv[1])
rows = {row["package"]: row for row in json.loads((dest / "first-party-local-override.json").read_text())}
assert sorted(rows) == ["ceralive-device", "network-manager", "wpasupplicant"], rows
# Debian file names leave out the epoch; the record keeps the full version.
assert rows["wpasupplicant"]["version"] == "2:1.0-1+r.1", rows
assert rows["wpasupplicant"]["filename"] == "wpasupplicant_1.0-1+r.1_arm64.deb", rows
receipts = {r["name"]: r for r in map(json.loads, (dest / "packages-lock/fetch.jsonl").read_text().splitlines())}
for name, row in rows.items():
    assert receipts[name]["origin"] == "first-party-local-override", receipts[name]
    assert receipts[name]["version"] == row["version"], receipts[name]
    assert receipts[name]["sha256"] == hashlib.sha256((dest / "debs" / row["filename"]).read_bytes()).hexdigest()
PY
then ok 'rebuilds stage under their Debian file name and lock as local overrides with their sha256'; else bad 'rebuild record, staged name or lock receipt'; fi
rows="$(bash -c 'eval "$(perl -0777 -ne '"'"'print $1 if /(^local_override_rows\(\) \{.*?^\})/ms'"'"' "$1")"; local_override_rows "$2"' \
  _ "${ROOT}/mkosi/mkosi.images/app/mkosi.postinst.chroot" "${DR}/run-accepted/first-party-local-override.json" 2>&1)"
if [[ "${rows}" == *$'wpasupplicant\t2:1.0-1+r.1\tarm64'* && "${rows}" == *$'network-manager\t1.0-1+r.1\tarm64'* ]]; then
  ok "the app layer's reader takes the rebuild rows, epoch included, so it pins them"
else
  bad "app layer reader on rebuild rows: ${rows}"
fi
dr_reject rebuild-missing 'reviewed Debian rebuild wpasupplicant=2:1.0-1+r.1 (arm64) is missing' arm64 device.deb nm.deb
dr_reject rebuild-stock-version 'is not the reviewed rebuild wpasupplicant=2:1.0-1+r.1' arm64 device.deb nm.deb wpa-stock.deb
dr_reject rebuild-other-bytes 'not the reviewed' arm64 device.deb nm-other.deb wpa.deb
# The rebuilds are required of every real fetch, not only of one that names an override directory:
# with none given, the image would otherwise keep the stock Debian packages. Every first-party pin
# here is a released one the transport serves, so nothing else stops the fetch.
no_directory_case() {
  local name="$1" arch="$2"; shift 2
  rm -rf "${DR}/run-${name}" "${CALLS}" && mkdir -p "${DR}/run-${name}/debs"
  env -u CERALIVE_FIRST_PARTY_LOCAL_DEBS_DIR DEST="${DR}/run-${name}" ARCH="${arch}" CERALIVE_DEBCACHE=0 \
    DEBIAN_REBUILD_DEBS_FILE="${TEST_DR_MANIFEST}" DEBIAN_REBUILD_REQUIRED="${TEST_DR_REQUIRED}" \
    TEST_CALLS="${CALLS}" "$@" bash -c '
    source "$1"
    FIRST_PARTY_APT_PKGS=(ceralive-modem-support)
    FIRST_PARTY_DEB_VERSIONS_FILE="$TEST_PINS"
    apt-get() {
      printf "%s\n" "$*" >>"$TEST_CALLS"
      case " $* " in *" download "*) cp "$TEST_PINNED_DEB" ./ceralive-modem-support_1.0_all.deb ;; esac
    }
    fetch_first_party "$DEST/debs"
  ' _ "${ROOT}/lib/fetch-debs.sh" >"${DR}/${name}.log" 2>&1
}
if no_directory_case rebuild-no-directory arm64; then
  bad 'a fetch without an override directory went on without the reviewed rebuilds'
elif grep -Fq 'network-manager=1.0-1+r.1' "${DR}/rebuild-no-directory.log" \
   && grep -Fq 'wpasupplicant=2:1.0-1+r.1' "${DR}/rebuild-no-directory.log" \
   && [[ ! -e "${CALLS}" ]]; then
  ok 'a fetch without an override directory names every missing rebuild before any transport'
else
  bad "fetch without an override directory: wrong refusal: $(<"${DR}/rebuild-no-directory.log") $(cat "${CALLS}" 2>/dev/null)"
fi
if no_directory_case rebuild-no-directory-no-manifest arm64 DEBIAN_REBUILD_DEBS_FILE="${DR}/absent-manifest"; then
  bad 'a fetch with neither an override directory nor the rebuild manifest was accepted'
elif grep -Fq 'reviewed Debian rebuild manifest is missing' "${DR}/rebuild-no-directory-no-manifest.log" \
   && [[ ! -e "${CALLS}" ]]; then
  ok 'a fetch without an override directory still needs the rebuild manifest'
else
  bad "missing manifest without an override directory: wrong refusal: $(<"${DR}/rebuild-no-directory-no-manifest.log")"
fi
if no_directory_case rebuild-no-directory-amd64 amd64; then
  ok 'an architecture without rebuild rows needs no override directory'
else
  bad "amd64 without an override directory refused: $(<"${DR}/rebuild-no-directory-amd64.log")"
fi
if no_directory_case rebuild-opt-out arm64 DEBIAN_REBUILD_REQUIRED= DEBIAN_REBUILD_DEBS_FILE=/dev/null \
   && [[ "$(<"${DR}/run-rebuild-opt-out/first-party-local-override.json")" == '[]' ]]; then
  ok 'an empty required set with an empty manifest builds on the stock Debian packages'
else
  bad "explicit opt-out refused: $(<"${DR}/rebuild-opt-out.log")"
fi
# The whole fetch refuses before its BSP and userspace stages, which would download first or fail
# first and hide the reason. The opt-out run shows that the stubbed stages are reached otherwise.
main_stages() {
  local name="$1"; shift
  rm -rf "${DR}/run-${name}" "${CALLS}"
  env -u CERALIVE_FIRST_PARTY_LOCAL_DEBS_DIR -u DRY_RUN -u CERALIVE_BUILD_MODE DEST="${DR}/run-${name}" \
    ARCH=arm64 APT_GPG_PUBLIC_B64=unused DEBIAN_REBUILD_DEBS_FILE="${TEST_DR_MANIFEST}" \
    DEBIAN_REBUILD_REQUIRED="${TEST_DR_REQUIRED}" TEST_CALLS="${CALLS}" "$@" bash -c '
    source "$1"
    fetch_bsp() { echo bsp >>"$TEST_CALLS"; }
    fetch_rk3588_userspace() { echo userspace >>"$TEST_CALLS"; }
    fetch_first_party() { echo first-party >>"$TEST_CALLS"; }
    fetch_lock_sidecar() { :; }
    main --family unused.yaml
  ' _ "${ROOT}/lib/fetch-debs.sh" >"${DR}/${name}.log" 2>&1
}
if main_stages main-no-directory; then
  bad 'the whole fetch went on without the reviewed rebuilds'
elif grep -Fq 'wpasupplicant=2:1.0-1+r.1' "${DR}/main-no-directory.log" && [[ ! -e "${CALLS}" ]]; then
  ok 'the whole fetch refuses missing rebuilds before its first stage'
else
  bad "whole fetch without the rebuilds: $(<"${DR}/main-no-directory.log") stages: $(cat "${CALLS}" 2>/dev/null)"
fi
if main_stages main-opt-out DEBIAN_REBUILD_REQUIRED= DEBIAN_REBUILD_DEBS_FILE=/dev/null \
   && [[ "$(<"${CALLS}")" == $'bsp\nuserspace\nfirst-party' ]]; then
  ok 'an opted-out fetch runs every stage'
else
  bad "opted-out whole fetch: $(<"${DR}/main-opt-out.log")"
fi
# An architecture without rows keeps the Debian packages: the names are not overridable there.
if debian_rebuild_case amd64-none amd64 device-amd64.deb; then
  ok 'an architecture without rebuild rows requires none'
else
  bad "amd64 without rebuild rows refused: $(<"${DR}/amd64-none.log")"
fi
dr_reject rebuild-unlisted-arch 'unknown first-party local override package: network-manager' amd64 device-amd64.deb nm-amd64.deb
printf 'network-manager  1.0-1+r.1  arm64\n' >>"${DR}/manifest"
dr_reject rebuild-malformed 'unreadable reviewed Debian rebuild manifest' arm64 device.deb nm.deb wpa.deb
{ cat "${DR}/manifest.good"; grep -v '^#' "${DR}/manifest.good" | head -1; } >"${DR}/manifest"
dr_reject rebuild-duplicate 'unreadable reviewed Debian rebuild manifest' arm64 device.deb nm.deb wpa.deb
cp "${DR}/manifest.good" "${DR}/manifest"
# A required name never depends on the manifest listing it: dropping its row together with its
# deb, or losing the whole manifest, must not leave the stock Debian package in the image.
grep -v '^wpasupplicant ' "${DR}/manifest.good" >"${DR}/manifest"
dr_reject rebuild-row-and-deb-missing 'has no row for required rebuild wpasupplicant (arm64)' arm64 device.deb nm.deb
TEST_DR_MANIFEST="${DR}/absent-manifest"
dr_reject rebuild-manifest-absent 'reviewed Debian rebuild manifest is missing' arm64 device.deb nm.deb wpa.deb
TEST_DR_MANIFEST="${DR}/manifest"
# Required names are per architecture: amd64 requires none even with the arm64 set in force.
cp "${DR}/manifest.good" "${DR}/manifest"
if debian_rebuild_case amd64-required-arm64 amd64 device-amd64.deb; then
  ok 'the arm64 required set requires nothing on amd64'
else
  bad "amd64 refused under the arm64 required set: $(<"${DR}/amd64-required-arm64.log")"
fi
# The shipped required set is the four image packages on arm64 and nothing else.
shipped_required="$(env -u DEBIAN_REBUILD_REQUIRED bash -c 'source "$1"; printf "%s" "${DEBIAN_REBUILD_REQUIRED}"' \
  _ "${ROOT}/lib/fetch-debs.sh" 2>&1)"
if [[ "${shipped_required}" == 'arm64:network-manager arm64:libnm0 arm64:wpasupplicant arm64:moblink-lend' ]]; then
  ok 'the shipped required set is network-manager, libnm0, wpasupplicant and moblink-lend on arm64'
else
  bad "shipped required rebuild set: ${shipped_required}"
fi
# The shipped manifest parses, for arm64, to exactly the four image packages.
real="$(env -u DEBIAN_REBUILD_REQUIRED DEBIAN_REBUILD_DEBS_FILE="${ROOT}/manifests/debian-rebuild-debs.txt" ARCH=arm64 DEST="${WORK}/real-manifest" \
  bash -c 'source "$1"; debian_rebuild_rows | cut -f1,2 | sort | tr "\t\n" "= "' _ "${ROOT}/lib/fetch-debs.sh" 2>&1)"
if [[ "${real}" == 'libnm0=1.52.1-1+ceralive.1 moblink-lend=1.1.0+git202612170157.c5e6aec2 network-manager=1.52.1-1+ceralive.1 wpasupplicant=2:2.10-24+deb13u2+ceralive.1 ' ]]; then
  ok 'the shipped manifest parses to network-manager, libnm0, wpasupplicant and moblink-lend on arm64'
else
  bad "shipped reviewed Debian rebuild manifest: ${real}"
fi

printf '\n== %d passed, %d failed\n' "${PASS}" "${FAIL}"
[[ "${FAIL}" -eq 0 ]]
