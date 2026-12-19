#!/usr/bin/env bash
#
# shared/slot-region.sh — land a finished rootfs slot image in a disk image.
#
# Sourced by both assemblers (lib/disk/slot.sh for RK3588, lib/assemble-disk-x86.sh
# for x86), never executed. Needs the SECTOR contract constant from the caller.
#
# shellcheck shell=bash
# shellcheck disable=SC2154

# write_slot_region <slot-img> <img> <start_sector> <size_bytes> — land a finished
# slot image at its partition offset. The slot image is mostly zeros, and a plain
# dd would allocate all 4096 MiB of them in the .raw (8 GiB per A/B image). Punch
# the slot's range back to a hole first (dropping the metadata systemd-repart's own
# format left there), then let dd seek over zero blocks: the result reads back
# byte-identical to a full dd. Where the filesystem cannot punch holes, fall back
# to the full write so no stale repart bytes survive under the new filesystem.
write_slot_region() {
  local src="$1" img="$2" start_sector="$3" size_bytes="$4"
  [[ "$(stat -c '%s' "${src}")" -eq "${size_bytes}" ]] || return 1
  if fallocate --punch-hole --offset "$(( start_sector * SECTOR ))" \
      --length "${size_bytes}" "${img}" 2>/dev/null; then
    dd if="${src}" of="${img}" bs="${SECTOR}" seek="${start_sector}" \
      conv=notrunc,sparse status=none
  else
    dd if="${src}" of="${img}" bs="${SECTOR}" seek="${start_sector}" \
      conv=notrunc status=none
  fi
}
