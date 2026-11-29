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
# writes either. The image root is untrusted: a symlink on any path the tool
# reads or writes is refused, so nothing outside the slot is touched.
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
# inside it (root/.ssh -> /root) would send a read, write or rm to the host.
# Refuse any symlink among the existing components of a path we touch; the
# last component is checked too unless the caller allows a link there.
guard_path() {
  local root="$1" rel="$2" allow_last_link="${3:-0}" part="" comp rest="$2"
  while [[ -n "${rest}" ]]; do
    comp="${rest%%/*}"
    if [[ "${rest}" == */* ]]; then rest="${rest#*/}"; else rest=""; fi
    part="${part:+${part}/}${comp}"
    [[ -z "${rest}" && "${allow_last_link}" == 1 ]] && return 0
    if [[ -L "${root}/${part}" ]]; then
      die "refusing /${rel}: /${part} is a symlink inside the image root"
    fi
    [[ -e "${root}/${part}" ]] || return 0
  done
}

guard_paths() {
  local root="$1"
  guard_path "${root}" "${SEED_REL}"
  guard_path "${root}" "${SEEDER_REL}"
  guard_path "${root}" "${UNIT_REL}"
  guard_path "${root}" "${WANTS_REL}" 1
  guard_path "${root}" "${FIRSTBOOT_REL}"
  guard_path "${root}" "${BAKED_REL}" 1
  guard_path "${root}" "${KEY_ONLY_REL}"
}

seeder_enabled() {
  local root="$1" target
  [[ -f "${root}/${SEEDER_REL}" && -x "${root}/${SEEDER_REL}" && -f "${root}/${UNIT_REL}" \
    && -L "${root}/${WANTS_REL}" ]] || return 1
  target="$(readlink "${root}/${WANTS_REL}")"
  [[ "${target}" == "/${UNIT_REL}" || "${target}" == ../ceralive-ssh-key-seed.service ]]
}

show_root() {
  local root="$1" label="$2" baked
  [[ -d "${root}" ]] || die "not a directory: ${root}"
  guard_paths "${root}"
  say "${label}: seed:"
  fingerprints "${root}/${SEED_REL}" | sed 's/^/  /'
  if seeder_enabled "${root}"; then
    say "${label}: seeder: enabled"
  else
    say "${label}: seeder: missing or not enabled"
  fi
  if [[ -L "${root}/${BAKED_REL}" ]]; then
    baked="link to $(readlink "${root}/${BAKED_REL}")"
  elif [[ -e "${root}/${BAKED_REL}" ]]; then
    baked="regular file (replaced at first boot, never read)"
  else
    baked=absent
  fi
  say "${label}: /${BAKED_REL}: ${baked}"
  if [[ -f "${root}/${KEY_ONLY_REL}" ]] && grep -qix 'PasswordAuthentication no' "${root}/${KEY_ONLY_REL}"; then
    say "${label}: sshd: key only"
  else
    say "${label}: sshd: image default"
  fi
}

# Everything that can refuse a slot, without writing. Run for every slot
# before any slot is changed.
check_root() {
  local root="$1" label="$2"
  [[ -d "${root}" ]] || die "not a directory: ${root}"
  guard_paths "${root}"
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
  if [[ -f "${root}/${BAKED_REL}" && ! -L "${root}/${BAKED_REL}" ]]; then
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
# trap still sees them after run_image returns.
IMAGE_LOOP=""
IMAGE_MNT=""
cleanup_image() {
  if [[ -n "${IMAGE_MNT}" ]]; then
    if mountpoint -q "${IMAGE_MNT}" 2>/dev/null; then umount "${IMAGE_MNT}" || true; fi
    rmdir "${IMAGE_MNT}" 2>/dev/null || true
  fi
  if [[ -n "${IMAGE_LOOP}" ]]; then losetup -d "${IMAGE_LOOP}" || true; fi
}

run_image() {
  local image="$1" keys="$2" mode="$3" mnt part label out labels
  local -a parts=() names=()
  [[ ${EUID} -eq 0 ]] || die "--image needs root (loop devices and mounts)"
  [[ -f "${image}" && ! -L "${image}" ]] || die "not a regular file: ${image}"
  trap cleanup_image EXIT
  IMAGE_MNT="$(mktemp -d)"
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
    if [[ "${mode}" == show ]]; then show_root "${root}" root; else reseed_root "${root}" "${keys}" root; fi
  else
    run_image "${image}" "${keys}" "${mode}"
  fi
}

main "$@"
