#!/usr/bin/env bash
#
# tools/reseed-root-keys.sh — set the root SSH key seed of an image that is
# already built.
#
#   reseed-root-keys.sh --keys FILE --root DIR      rewrite one mounted root tree
#   reseed-root-keys.sh --keys FILE --image RAW     rewrite both root slots of a
#                                                   raw disk image (needs root)
#   reseed-root-keys.sh --show (--root DIR | --image RAW)
#                                                   print what each slot would
#                                                   seed, change nothing
#
# First-boot hardening (ceralive-ssh-firstboot) links root's ~/.ssh/authorized_keys
# to the store on /data on every boot, so a key written into a root slot at
# /root/.ssh/authorized_keys is replaced before sshd ever reads it. The only
# image path that reaches the store is the seed file that
# ceralive-ssh-key-seed.service appends once per device:
# /usr/share/ceralive/ssh/root_authorized_keys.seed. A fresh build sets it from
# CERALIVE_SSH_ROOT_KEYS_FILE; this tool sets it on an image that is already
# built, for example when a bench image is assembled from a release image.
#
# --keys replaces the seed with exactly the given keys (same checks as the build:
# plain public keys only, no options, no "ceralive-ci-" comment, RSA >= 3072
# bits, at most 16). It installs the seeder and enables it when the slot lacks
# them, and removes a regular /root/.ssh/authorized_keys file, which first boot
# would discard. Nothing else in the slot changes.
#
# --image wants exactly one A and one B slot by GPT label (rootfs_a/rootfs_b, or
# the bench overlay's xrootfs_a/xrootfs_b) and checks both read-only before it
# writes either, with each slot mounted where only root can reach it. --root
# refuses a tree that other users could change while the tool works on it.
# The image root is untrusted: a symlink on any path the tool
# reads or writes, or a file where a directory belongs (and the reverse), is
# refused before anything is written, so nothing outside the slot is touched.
#
# shellcheck shell=bash

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIPELINE_DIR="$(cd "${HERE}/.." && pwd)"
REMOTE_ACCESS_SRC="${PIPELINE_DIR}/mkosi/runtime/remote-access"
# shellcheck source=../lib/release-remote-access.sh
source "${PIPELINE_DIR}/lib/release-remote-access.sh"

SEED_REL=usr/share/ceralive/ssh/root_authorized_keys.seed
SEEDER_REL=usr/local/sbin/ceralive-ssh-key-seed
UNIT_REL=etc/systemd/system/ceralive-ssh-key-seed.service
WANTS_REL=etc/systemd/system/multi-user.target.wants/ceralive-ssh-key-seed.service
FIRSTBOOT_REL=usr/local/sbin/ceralive-ssh-firstboot
BAKED_REL=root/.ssh/authorized_keys
KEY_ONLY_REL=etc/ssh/sshd_config.d/05-ceralive-key-only.conf

die() { printf 'reseed-root-keys: %s\n' "$*" >&2; exit 1; }
say() { printf '%s\n' "$*"; }

usage() {
  sed -n '3,11p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

# Fingerprints of a key file, one per line, or "none".
fingerprints() {
  local file="$1"
  if [[ -s "${file}" ]]; then
    ssh-keygen -l -f "${file}" | awk '{print $1, $2, $NF}'
  else
    echo none
  fi
}

# The image root is untrusted input to a root-run tool: an absolute symlink
# inside it (root/.ssh -> /root) would send a read, write or rm to the host,
# and a file where a directory belongs (or the reverse) would fail or misplace
# a write halfway. check_shape refuses both before anything is written: every
# existing parent component must be a real directory, and an existing last
# component must be of the expected kind. Tests use [[ ! -L ]] before any
# test that follows links.
#   kind: file (regular file), link (symlink), link-or-file
check_shape() {
  local root="$1" rel="$2" kind="$3" part="" comp rest="$2" leaf
  while [[ "${rest}" == */* ]]; do
    comp="${rest%%/*}"; rest="${rest#*/}"
    part="${part:+${part}/}${comp}"
    if [[ -L "${root}/${part}" ]]; then
      die "refusing /${rel}: /${part} is a symlink inside the image root"
    fi
    [[ -e "${root}/${part}" ]] || return 0
    [[ -d "${root}/${part}" ]] || die "refusing /${rel}: /${part} is not a directory"
  done
  leaf="${root}/${rel}"
  [[ -L "${leaf}" || -e "${leaf}" ]] || return 0
  case "${kind}" in
    file) [[ ! -L "${leaf}" && -f "${leaf}" ]] || die "refusing /${rel}: not a regular file" ;;
    link) [[ -L "${leaf}" ]] || die "refusing /${rel}: not a symlink" ;;
    link-or-file) [[ -L "${leaf}" ]] || [[ -f "${leaf}" ]] || die "refusing /${rel}: neither a symlink nor a regular file" ;;
  esac
}

check_shapes() {
  local root="$1"
  check_shape "${root}" "${SEED_REL}" file
  check_shape "${root}" "${SEEDER_REL}" file
  check_shape "${root}" "${UNIT_REL}" file
  check_shape "${root}" "${WANTS_REL}" link
  check_shape "${root}" "${FIRSTBOOT_REL}" file
  check_shape "${root}" "${BAKED_REL}" link-or-file
  check_shape "${root}" "${KEY_ONLY_REL}" file
}

# --root works on a tree the caller hands in, not on a private mount, so the
# checks above only hold if nobody else can change the tree between check and
# use. Walk from / down to every directory on a touched path. Each must belong
# to root or the caller. Until a directory that also shuts out everyone else
# (no group or other search bit) has been passed, an ancestor of the tree may
# be writable by others only with the sticky bit and root ownership (as /tmp
# is), and a directory inside the tree may not be writable by others at all.
# Below such a shielding directory nobody else can reach anything.
check_private_tree() {
  local root="$1" real dir rel part comp rest
  local -a dirs=() parents=()
  real="$(realpath -e -- "${root}")" || die "cannot resolve ${root}"
  dir="${real}"
  while [[ "${dir}" != / ]]; do dir="$(dirname -- "${dir}")"; parents=("${dir}" "${parents[@]}"); done
  for rel in "" "${SEED_REL}" "${SEEDER_REL}" "${UNIT_REL}" "${WANTS_REL}" "${FIRSTBOOT_REL}" \
      "${BAKED_REL}" "${KEY_ONLY_REL}"; do
    part=""; rest="${rel}"
    while :; do
      dir="${real}${part:+/${part}}"
      [[ -d "${dir}" && ! -L "${dir}" ]] || break
      dirs+=("${dir}")
      [[ "${rest}" == */* ]] || break
      comp="${rest%%/*}"; rest="${rest#*/}"
      part="${part:+${part}/}${comp}"
    done
  done
  private_walk ancestor "${parents[@]}" || return 0
  local d shield covered
  local -a sorted=() shields=()
  # Sorted, so each directory comes after its parents; a shielding directory
  # covers its own subtree only.
  mapfile -t sorted < <(printf '%s\n' "${dirs[@]}" | LC_ALL=C sort -u)
  for d in "${sorted[@]}"; do
    covered=0
    for shield in "${shields[@]}"; do
      [[ "${d}" == "${shield}" || "${d}" == "${shield}/"* ]] && { covered=1; break; }
    done
    (( covered )) && continue
    private_dir_ok "${d}" inside "${root}" || shields+=("${d}")
  done
}

# Returns 1 once a shielding directory is found (callers stop checking).
private_walk() {
  local kind="$1" d; shift
  for d in "$@"; do private_dir_ok "${d}" "${kind}" "${d}" || return 1; done
}

private_dir_ok() {
  local dir="$1" kind="$2" name="$3" uid mode
  read -r uid mode < <(stat -c '%u %a' -- "${dir}")
  [[ "${uid}" == 0 || "${uid}" == "${EUID}" ]] || die "refusing ${name}: ${dir} belongs to uid ${uid}"
  (( (8#${mode} & 8#011) == 0 )) && return 1
  if (( (8#${mode} & 8#022) != 0 )); then
    if [[ "${kind}" == ancestor ]] && (( (8#${mode} & 8#1000) != 0 && uid == 0 )); then return 0; fi
    die "refusing ${name}: ${dir} is writable by other users; use --image, which mounts the slot privately"
  fi
  return 0
}

# A symlink's target exactly, into LINK_TARGET (a variable, because any
# $(...) around it would strip trailing newlines again).
LINK_TARGET=""
link_target() {
  LINK_TARGET="$(readlink -- "$1"; printf .)"
  LINK_TARGET="${LINK_TARGET%$'\n.'}"
}

seeder_enabled() {
  local root="$1"
  [[ -f "${root}/${SEEDER_REL}" && -x "${root}/${SEEDER_REL}" && -f "${root}/${UNIT_REL}" \
    && -L "${root}/${WANTS_REL}" ]] || return 1
  link_target "${root}/${WANTS_REL}"
  [[ "${LINK_TARGET}" == "/${UNIT_REL}" || "${LINK_TARGET}" == ../ceralive-ssh-key-seed.service ]]
}

show_root() {
  local root="$1" label="$2" baked
  [[ -d "${root}" ]] || die "not a directory: ${root}"
  check_shapes "${root}"
  say "${label}: seed:"
  fingerprints "${root}/${SEED_REL}" | sed 's/^/  /'
  if seeder_enabled "${root}"; then
    say "${label}: seeder: enabled"
  else
    say "${label}: seeder: missing or not enabled"
  fi
  if [[ -L "${root}/${BAKED_REL}" ]]; then
    link_target "${root}/${BAKED_REL}"
    baked="link to ${LINK_TARGET@Q}"
  elif [[ -e "${root}/${BAKED_REL}" ]]; then
    baked="regular file (replaced at first boot, never read)"
  else
    baked=absent
  fi
  say "${label}: /${BAKED_REL}: ${baked}"
  # Reported as what the slot carries, not as effective sshd policy (another
  # drop-in could override it): the first-boot check proves the behaviour.
  if [[ ! -e "${root}/${KEY_ONLY_REL}" ]]; then
    say "${label}: sshd: no key-only drop-in"
  elif cmp -s "${REMOTE_ACCESS_SRC}/05-ceralive-key-only.conf" "${root}/${KEY_ONLY_REL}"; then
    say "${label}: sshd: key-only drop-in as built"
  else
    say "${label}: sshd: key-only drop-in differs from the build's"
  fi
}

# Everything that can refuse a slot, without writing. Run for every slot
# before any slot is changed.
check_root() {
  local root="$1" label="$2"
  [[ -d "${root}" ]] || die "not a directory: ${root}"
  check_shapes "${root}"
  # The store the seeder writes to is created by first-boot hardening; a slot
  # without it would never link root's authorized_keys to the store.
  [[ -f "${root}/${FIRSTBOOT_REL}" ]] \
    || die "${label}: no ${FIRSTBOOT_REL}; this is not a CeraLive root with the /data key store"
}

write_seed() {
  local root="$1" keys="$2" tmp
  install -d -m 0755 "${root}/usr/share/ceralive/ssh"
  tmp="$(mktemp "${root}/usr/share/ceralive/ssh/.root_authorized_keys.seed.XXXXXX")"
  if ! { cat -- "${keys}" >"${tmp}" && chmod 0644 "${tmp}" \
      && { chown 0:0 "${tmp}" 2>/dev/null || true; } && sync "${tmp}" \
      && mv -f -- "${tmp}" "${root}/${SEED_REL}"; }; then
    rm -f -- "${tmp}"
    die "could not write ${SEED_REL}"
  fi
}

reseed_root() {
  local root="$1" keys="$2" label="$3"
  check_root "${root}" "${label}"
  write_seed "${root}" "${keys}"

  if [[ ! -f "${root}/${SEEDER_REL}" || ! -x "${root}/${SEEDER_REL}" ]]; then
    install -D -m 0755 "${REMOTE_ACCESS_SRC}/ceralive-ssh-key-seed.sh" "${root}/${SEEDER_REL}"
    say "${label}: installed the seeder"
  fi
  if [[ ! -f "${root}/${UNIT_REL}" ]]; then
    install -D -m 0644 "${REMOTE_ACCESS_SRC}/ceralive-ssh-key-seed.service" "${root}/${UNIT_REL}"
  fi
  if ! seeder_enabled "${root}"; then
    install -d -m 0755 "$(dirname "${root}/${WANTS_REL}")"
    ln -sfn "/${UNIT_REL}" "${root}/${WANTS_REL}"
    say "${label}: enabled ceralive-ssh-key-seed.service"
  fi
  if [[ ! -L "${root}/${BAKED_REL}" && -f "${root}/${BAKED_REL}" ]]; then
    rm -f -- "${root}/${BAKED_REL}"
    say "${label}: removed a regular /${BAKED_REL} (first boot replaces it with the store link)"
  fi
  show_root "${root}" "${label}"
}

# Root slots of a partitioned loop device, by GPT partition label: the
# production names or the bench overlay's x-prefixed twins (lib/common.sh).
image_root_parts() {
  local dev="$1" part label
  for part in "${dev}"p*; do
    [[ -b "${part}" ]] || continue
    label="$(blkid -s PARTLABEL -o value "${part}" 2>/dev/null || true)"
    case "${label}" in rootfs_a | rootfs_b | xrootfs_a | xrootfs_b) printf '%s %s\n' "${part}" "${label}" ;; esac
  done
}

# Loop device and mount point of the image being changed; globals so the EXIT
# trap still sees them after run_image returns. The mount point sits inside a
# 0700 root-owned directory: a mounted slot's own directory modes would
# otherwise let other local users change it between the checks and the writes.
IMAGE_LOOP=""
IMAGE_DIR=""
IMAGE_MNT=""
cleanup_image() {
  if [[ -n "${IMAGE_MNT}" ]]; then
    if mountpoint -q "${IMAGE_MNT}" 2>/dev/null; then umount "${IMAGE_MNT}" || true; fi
    rmdir "${IMAGE_MNT}" 2>/dev/null || true
  fi
  if [[ -n "${IMAGE_DIR}" ]]; then rmdir "${IMAGE_DIR}" 2>/dev/null || true; fi
  if [[ -n "${IMAGE_LOOP}" ]]; then losetup -d "${IMAGE_LOOP}" || true; fi
}

run_image() {
  local image="$1" keys="$2" mode="$3" mnt part label out labels
  local -a parts=() names=()
  [[ ${EUID} -eq 0 ]] || die "--image needs root (loop devices and mounts)"
  [[ -f "${image}" && ! -L "${image}" ]] || die "not a regular file: ${image}"
  trap cleanup_image EXIT
  IMAGE_DIR="$(mktemp -d)"
  chmod 0700 "${IMAGE_DIR}"
  IMAGE_MNT="${IMAGE_DIR}/slot"
  mkdir -m 0700 "${IMAGE_MNT}"
  mnt="${IMAGE_MNT}"
  if [[ "${mode}" == show ]]; then
    IMAGE_LOOP="$(losetup --find --show --read-only --partscan "${image}")"
  else
    IMAGE_LOOP="$(losetup --find --show --partscan "${image}")"
  fi
  udevadm settle 2>/dev/null || true
  while read -r part label; do
    parts+=("${part}"); names+=("${label}")
  done < <(image_root_parts "${IMAGE_LOOP}")
  # Exactly one A and one B slot, both production or both bench labels.
  labels="$(printf '%s\n' "${names[@]}" | LC_ALL=C sort | tr '\n' ' ')"
  case "${labels}" in
    "rootfs_a rootfs_b " | "xrootfs_a xrootfs_b ") ;;
    *) die "expected one A and one B root slot (rootfs_a/rootfs_b or xrootfs_a/xrootfs_b), found: ${labels:-none}" ;;
  esac
  local i
  if [[ "${mode}" == show ]]; then
    for i in "${!parts[@]}"; do
      mount -o ro,noload "${parts[i]}" "${mnt}"
      show_root "${mnt}" "${names[i]}"
      umount "${mnt}"
    done
    return 0
  fi
  # Check every slot read-only first, so a refusal leaves the image untouched.
  for i in "${!parts[@]}"; do
    mount -o ro,noload "${parts[i]}" "${mnt}"
    check_root "${mnt}" "${names[i]}"
    umount "${mnt}"
  done
  for i in "${!parts[@]}"; do
    mount "${parts[i]}" "${mnt}"
    reseed_root "${mnt}" "${keys}" "${names[i]}"
    umount "${mnt}"
    out="$(e2fsck -fn "${parts[i]}" 2>&1)" \
      || { printf '%s\n' "${out}" >&2; die "${names[i]}: e2fsck reports errors after the change"; }
  done
  sync -f "${image}"
}

main() {
  local keys="" root="" image="" mode=write
  while (($#)); do
    case "$1" in
      --keys | --root | --image)
        (($# >= 2)) || die "missing value for $1"
        case "$1" in --keys) keys="$2" ;; --root) root="$2" ;; --image) image="$2" ;; esac
        shift 2 ;;
      --show) mode=show; shift ;;
      -h | --help) usage; exit 0 ;;
      *) die "unknown argument: $1" ;;
    esac
  done
  [[ -n "${root}" || -n "${image}" ]] || { usage >&2; die "give --root or --image"; }
  [[ -z "${root}" || -z "${image}" ]] || die "give --root or --image, not both"
  if [[ "${mode}" == show ]]; then
    [[ -z "${keys}" ]] || die "--show changes nothing; drop --keys"
  else
    [[ -n "${keys}" ]] || die "give --keys FILE (or --show)"
    release_remote_access_check_keys "${keys}" || exit 1
  fi
  if [[ -n "${root}" ]]; then
    # Work on the resolved path that was checked, not on a name that could be
    # re-pointed afterwards.
    root="$(realpath -e -- "${root}")" || die "cannot resolve ${root}"
    check_private_tree "${root}"
    if [[ "${mode}" == show ]]; then show_root "${root}" root; else reseed_root "${root}" "${keys}" root; fi
  else
    run_image "${image}" "${keys}" "${mode}"
  fi
}

main "$@"
