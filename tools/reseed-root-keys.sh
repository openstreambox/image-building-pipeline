#!/usr/bin/env bash
#
# tools/reseed-root-keys.sh — set the root SSH key seed of an image that is
# already built.
#
#   reseed-root-keys.sh --keys FILE --root DIR      rewrite one root tree the
#                                                   caller owns (not as root)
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
# writes either, with each slot mounted where only root can reach it; the
# partitions must not overlap and each slot must be ext4 with an internal
# journal. Mounting an image as root still trusts the kernel's ext4 code with
# its content, and a process that already holds the image file open for
# writing is not something the tool can revoke. --root
# never runs as root: a tree handed in by path stays reachable by other users.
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
  sed -n '3,12p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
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

# A symlink's target exactly, into LINK_TARGET (a variable, because any
# $(...) around it would strip trailing newlines again).
LINK_TARGET=""
link_target() {
  LINK_TARGET="$(readlink -- "$1"; printf .)"
  LINK_TARGET="${LINK_TARGET%$'\n.'}"
}

# Owner execute bit from the mode, not [[ -x ]]: slots are mounted noexec,
# and access() would call every file there non-executable.
owner_executable() {
  local mode
  mode="$(stat -c %a -- "$1")" || return 1
  (( (8#${mode} & 8#100) != 0 ))
}

seeder_enabled() {
  local root="$1"
  [[ -f "${root}/${SEEDER_REL}" && -f "${root}/${UNIT_REL}" && -L "${root}/${WANTS_REL}" ]] || return 1
  owner_executable "${root}/${SEEDER_REL}" || return 1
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

  if [[ ! -f "${root}/${SEEDER_REL}" ]] || ! owner_executable "${root}/${SEEDER_REL}"; then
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
# trap still sees them after run_image returns. The mount point sits in a
# 0700 directory under /run (root-owned, writable by root only), so no other
# local user can reach a mounted slot or move the directory between the
# checks and the writes.
IMAGE_LOOP=""
IMAGE_DIR=""
IMAGE_MNT=""
IMAGE_FD=""
cleanup_image() {
  if [[ -n "${IMAGE_MNT}" ]]; then
    if mountpoint -q "${IMAGE_MNT}" 2>/dev/null; then umount "${IMAGE_MNT}" || true; fi
    rmdir "${IMAGE_MNT}" 2>/dev/null || true
  fi
  if [[ -n "${IMAGE_DIR}" ]]; then rmdir "${IMAGE_DIR}" 2>/dev/null || true; fi
  if [[ -n "${IMAGE_LOOP}" ]]; then losetup -d "${IMAGE_LOOP}" || true; fi
  if [[ -n "${IMAGE_FD}" ]]; then exec {IMAGE_FD}>&- || true; fi
}

# Partition extents (start size, in sectors) as the kernel exposes them must
# be disjoint, or a write to a root slot could land in another partition.
extents_disjoint() {
  local -a starts=() sizes=()
  local a b i j
  while read -r a b; do starts+=("${a}"); sizes+=("${b}"); done
  for ((i = 0; i < ${#starts[@]}; i++)); do
    for ((j = i + 1; j < ${#starts[@]}; j++)); do
      if (( starts[i] < starts[j] + sizes[j] && starts[j] < starts[i] + sizes[i] )); then
        return 1
      fi
    done
  done
}

part_extents() {
  local dev="$1" part name
  for part in "${dev}"p*; do
    [[ -b "${part}" ]] || continue
    name="$(basename -- "${part}")"
    printf '%s %s\n' "$(<"/sys/class/block/${name}/start")" "$(<"/sys/class/block/${name}/size")"
  done
}

# A slot must be plain ext4 with its journal inside it: an external journal
# would make the read-write mount open another block device.
check_slot_fs() {
  local part="$1" label="$2" type header
  type="$(blkid -p -s TYPE -o value "${part}" 2>/dev/null || true)"
  [[ "${type}" == ext4 ]] || die "${label}: not ext4 (${type:-unknown})"
  header="$(dumpe2fs -h "${part}" 2>/dev/null)" || die "${label}: cannot read the ext4 superblock"
  if grep -qE '^Journal (device|UUID):' <<<"${header}"; then
    die "${label}: uses an external journal; refusing to mount it read-write"
  fi
}

run_image() {
  local image="$1" keys="$2" mode="$3" mnt part label out labels uid perm
  local -a parts=() names=()
  [[ ${EUID} -eq 0 ]] || die "--image needs root (loop devices and mounts)"
  [[ -f "${image}" && ! -L "${image}" ]] || die "not a regular file: ${image}"
  trap cleanup_image EXIT
  # Open the image once and attach that file, so renaming or replacing the
  # path afterwards changes nothing. It must belong to root or the invoking
  # user and not be writable by anyone else.
  if [[ "${mode}" == show ]]; then exec {IMAGE_FD}<"${image}"; else exec {IMAGE_FD}<>"${image}"; fi
  read -r uid perm < <(stat -L -c '%u %a' "/proc/self/fd/${IMAGE_FD}")
  [[ "${uid}" == 0 || "${uid}" == "${SUDO_UID:-0}" ]] || die "image belongs to uid ${uid}"
  (( (8#${perm} & 8#022) == 0 )) || die "image is writable by other users"
  [[ -f "/proc/self/fd/${IMAGE_FD}" ]] || die "not a regular file: ${image}"
  read -r uid perm < <(stat -c '%u %a' /run)
  if [[ "${uid}" != 0 ]] || (( (8#${perm} & 8#022) != 0 )); then die "/run is not root-only; refusing"; fi
  IMAGE_DIR="$(mktemp -d -p /run reseed-root-keys.XXXXXX)"
  chmod 0700 "${IMAGE_DIR}"
  IMAGE_MNT="${IMAGE_DIR}/slot"
  mkdir -m 0700 "${IMAGE_MNT}"
  mnt="${IMAGE_MNT}"
  if [[ "${mode}" == show ]]; then
    IMAGE_LOOP="$(losetup --find --show --read-only --partscan "/proc/self/fd/${IMAGE_FD}")"
  else
    IMAGE_LOOP="$(losetup --find --show --partscan "/proc/self/fd/${IMAGE_FD}")"
  fi
  udevadm settle 2>/dev/null || true
  part_extents "${IMAGE_LOOP}" | extents_disjoint || die "partitions overlap; refusing"
  while read -r part label; do
    parts+=("${part}"); names+=("${label}")
  done < <(image_root_parts "${IMAGE_LOOP}")
  # Exactly one A and one B slot, both production or both bench labels.
  labels="$(printf '%s\n' "${names[@]}" | LC_ALL=C sort | tr '\n' ' ')"
  case "${labels}" in
    "rootfs_a rootfs_b " | "xrootfs_a xrootfs_b ") ;;
    *) die "expected one A and one B root slot (rootfs_a/rootfs_b or xrootfs_a/xrootfs_b), found: ${labels:-none}" ;;
  esac
  local i opts=nodev,nosuid,noexec
  for i in "${!parts[@]}"; do check_slot_fs "${parts[i]}" "${names[i]}"; done
  if [[ "${mode}" == show ]]; then
    for i in "${!parts[@]}"; do
      mount -t ext4 -o "ro,noload,${opts}" "${parts[i]}" "${mnt}"
      show_root "${mnt}" "${names[i]}"
      umount "${mnt}"
    done
    return 0
  fi
  # Check every slot read-only first, so a refusal leaves the image untouched.
  for i in "${!parts[@]}"; do
    mount -t ext4 -o "ro,noload,${opts}" "${parts[i]}" "${mnt}"
    check_root "${mnt}" "${names[i]}"
    umount "${mnt}"
  done
  for i in "${!parts[@]}"; do
    mount -t ext4 -o "${opts}" "${parts[i]}" "${mnt}"
    reseed_root "${mnt}" "${keys}" "${names[i]}"
    umount "${mnt}"
    out="$(e2fsck -fn "${parts[i]}" 2>&1)" \
      || { printf '%s\n' "${out}" >&2; die "${names[i]}: e2fsck reports errors after the change"; }
  done
  sync -f "/proc/self/fd/${IMAGE_FD}"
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
    # A tree handed in by path can be reached, and changed, by other local
    # users while the tool works on it, which no check here can rule out. So
    # --root runs only with the caller's own rights; as root, use --image,
    # which mounts each slot where only root can reach it.
    [[ ${EUID} -ne 0 ]] || die "--root does not run as root; use --image, which mounts each slot privately"
    [[ "${root}" == /* ]] || root="./${root}"   # never read as an option
    if [[ "${mode}" == show ]]; then show_root "${root}" root; else reseed_root "${root}" "${keys}" root; fi
  else
    run_image "${image}" "${keys}" "${mode}"
  fi
}

# Sourced (tests), only the functions load.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
