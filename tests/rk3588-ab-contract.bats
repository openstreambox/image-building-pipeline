#!/usr/bin/env bats
#
# Rock 5B+ production A/B contract. This suite is deliberately hardware-free:
# it proves the factory image shape that must exist before the real arm64 RAUC
# install/rollback run is allowed to touch a board.

setup() {
  TESTS_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  PIPELINE_DIR="$(cd "$TESTS_DIR/.." && pwd)"
  REPO_ROOT="${PIPELINE_DIR}"
  ASSEMBLE="$PIPELINE_DIR/lib/assemble-disk.sh"
  RESOLVE="$PIPELINE_DIR/lib/resolve.sh"
  PREFLASH="$TESTS_DIR/preflash-verify.sh"
  BOOT_DIR="$PIPELINE_DIR/mkosi/platform/boot"
}

require_disk_tools() {
  local tool
  for tool in sgdisk systemd-repart mkfs.ext4 debugfs mkfs.vfat mcopy mkimage dumpimage \
    fdtget fdtput sha256sum flock rauc dtc fdtdump cpio; do
    command -v "$tool" >/dev/null 2>&1 || {
      printf 'missing required contract-test tool: %s\n' "$tool" >&2
      return 1
    }
  done
}

part_field() {
  local image="$1" part="$2" key="$3"
  sgdisk -i "$part" "$image" 2>/dev/null |
    sed -n "s/.*${key}: \([0-9][0-9]*\).*/\1/p"
}

# write_small_repart_defs — despite the name (kept for call-site stability), the
# rootfs slots here are exactly the FROZEN 4096 MiB production size, not a scaled-
# down stand-in: lib/disk/slot-image.sh::make_slot_image unconditionally builds a
# 4096 MiB ext4 image regardless of caller, and lib/disk/slot.sh::populate_rootfs_slot
# hard-refuses to dd that into a partition whose own geometry is not exactly 4096
# MiB (task 22's frozen-slot-size guard). A smaller fixture partition would make
# every populate call in this file die before ever reaching the behavior under test.
write_small_repart_defs() {
  local defs="$1"
  mkdir -p "$defs"
  cp "$PIPELINE_DIR/mkosi/repart/10-boot.conf" "$defs/10-boot.conf"
  cat >"$defs/20-rootfs_a.conf" <<'EOF'
[Partition]
Type=linux-generic
Label=rootfs_a
Format=ext4
SizeMinBytes=4096M
SizeMaxBytes=4096M
GrowFileSystem=off
EOF
  cat >"$defs/30-rootfs_b.conf" <<'EOF'
[Partition]
Type=linux-generic
Label=rootfs_b
Format=ext4
SizeMinBytes=4096M
SizeMaxBytes=4096M
GrowFileSystem=off
EOF
  cat >"$defs/40-data.conf" <<'EOF'
[Partition]
Type=linux-generic
Label=data
Format=ext4
SizeMinBytes=16M
GrowFileSystem=off
EOF
}

make_rootfs_tree() {
  local tree="$1"
  mkdir -p "$tree/sbin" "$tree/etc/rauc" "$tree/boot/dtb/rockchip"
  printf '#!/bin/sh\nexit 0\n' >"$tree/sbin/init"
  chmod +x "$tree/sbin/init"
  printf 'factory-baseline\n' >"$tree/etc/ceralive-ab-baseline"
  cp "$PIPELINE_DIR/.dev-keys/dev-root-ca.pem" "$tree/etc/rauc/ceralive-keyring.pem"
  truncate -s 8M "$tree/boot/Image"
  printf '\x41\x52\x4d\x64' | dd of="$tree/boot/Image" bs=1 seek=56 conv=notrunc status=none
  printf '/dts-v1/; / { model = "Rock 5B+ contract fixture"; compatible = "radxa,rock-5b-plus"; };\n' \
    | dtc -I dts -O dtb -p 4096 -o "$tree/boot/dtb/rockchip/rk3588-rock-5b-plus.dtb"
  mkdir -p "$tree/.initrd-fixture"
  printf '#!/bin/sh\nexec /sbin/init\n' >"$tree/.initrd-fixture/init"
  chmod +x "$tree/.initrd-fixture/init"
  head -c 2097152 /dev/zero | openssl enc -aes-256-ctr \
    -K 0000000000000000000000000000000000000000000000000000000000000000 \
    -iv 00000000000000000000000000000000 >"$tree/.initrd-fixture/payload"
  (cd "$tree/.initrd-fixture" && find . -print0 | cpio --null -o -H newc 2>/dev/null | gzip -n >"../boot/initrd.img")
  rm -rf "$tree/.initrd-fixture"
}

# Rework a rootfs tree's /boot into the SYMLINK kernel-package layout that broke
# check_rootfs_populated: /boot/Image and /boot/dtb become symlinks, and the
# initrd exists ONLY under its versioned name (no bare /boot/initrd.img). The
# plain-file make_rootfs_tree never exercised this, so debugfs's terminal-symlink
# dump bug stayed invisible to the suite.
#
# The shape came from an Armbian prebuilt kernel package, whose track is now
# retired; the release string is therefore a neutral synthetic one. The FIXTURE
# is kept because preflash-verify.sh is layout-agnostic on purpose and this is
# the only case that drives its symlink arm.
make_armbian_symlink_rootfs_tree() {
  local tree="$1" ver=6.9.0-prebuilt-rk3588
  make_rootfs_tree "$tree"
  mv "$tree/boot/Image" "$tree/boot/vmlinuz-$ver"
  ln -s "vmlinuz-$ver" "$tree/boot/Image"
  mv "$tree/boot/dtb" "$tree/boot/dtb-$ver"
  ln -s "dtb-$ver" "$tree/boot/dtb"
  mv "$tree/boot/initrd.img" "$tree/boot/initrd.img-$ver"
}

allocated_bytes() {
  local blocks unit
  read -r blocks unit < <(stat -c '%b %B' "$1")
  printf '%s\n' $(( blocks * unit ))
}

# punch_frees_blocks <dir> — true when a hole punched into allocated data in <dir>
# gives the blocks back, so allocation assertions mean something there.
punch_frees_blocks() {
  local probe="$1/.punch-probe" before
  head -c 1048576 /dev/urandom >"$probe"
  sync "$probe" 2>/dev/null || true
  before="$(allocated_bytes "$probe")"
  if fallocate --punch-hole --offset 0 --length 524288 "$probe" 2>/dev/null \
      && [ "$(allocated_bytes "$probe")" -lt "$before" ]; then
    rm -f "$probe"; return 0
  fi
  rm -f "$probe"; return 1
}

slot_contains_init() {
  local image="$1" part="$2" slot="$3"
  local start size slice
  start="$(part_field "$image" "$part" 'First sector')"
  size="$(part_field "$image" "$part" 'Partition size')"
  slice="$BATS_TEST_TMPDIR/${slot}.ext4"
  dd if="$image" of="$slice" bs=512 skip="$start" count="$size" conv=sparse status=none
  debugfs -R 'stat /sbin/init' "$slice" 2>/dev/null | grep -q 'Inode:'
}

build_preflash_fixture() { build_preflash_fixture_variant preflash make_rootfs_tree; }

# build_preflash_fixture_variant <slug> <tree_fn> — assemble a full, signed
# rock-5b-plus factory image + bundle into $BATS_FILE_TMPDIR/<slug>, populating
# both rootfs slots from <tree_fn>. Default (preflash/make_rootfs_tree) feeds the
# plain-file positives and negatives; the armbian-symlink variant proves the gate
# passes on the real symlink /boot layout.
build_preflash_fixture_variant() {
  local slug="$1" tree_fn="$2"
  local base="$BATS_FILE_TMPDIR/$slug"
  (
    flock 9
    [ -s "$base/image.raw" ] && exit 0
    mkdir -p "$base/bsp"
    "$tree_fn" "$base/rootfs"
    ROOT="$base/rootfs" SERIAL_CONSOLE=ttyS2:1500000 \
      DTB_NAME=rk3588-rock-5b-plus.dtb BOARD_ID=rock-5b-plus \
      COMPATIBLE_STRING=ceralive-rock-5b-plus SINGLE_SLOT_FALLBACK=false \
      bash "$BOOT_DIR/install-boot.sh" rootfs >/dev/null
    truncate -s 4096 "$base/fit-payload.bin"
    cat >"$base/fit.its" <<'EOF'
/dts-v1/;
/ {
  description = "CeraLive contract FIT";
  images {
    firmware {
      description = "U-Boot contract payload";
      data = /incbin/("fit-payload.bin");
      type = "firmware";
      arch = "arm64";
      compression = "none";
      hash { algo = "sha256"; };
    };
  };
  configurations {
    default = "conf";
    conf { firmware = "firmware"; };
  };
};
EOF
    (cd "$base" && mkimage -f fit.its u-boot.itb >/dev/null)
    cat >"$base/write-bootloader" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
image=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --image) image="$2"; shift 2 ;;
    *) shift ;;
  esac
done
[ -n "$image" ]
base="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
printf 'RKNS' | dd of="$image" bs=512 seek=64 conv=notrunc status=none
dd if="$base/u-boot.itb" of="$image" bs=512 seek=16384 conv=notrunc status=none
EOF
    chmod +x "$base/write-bootloader"
    env WRITE_BOOTLOADER_SH="$base/write-bootloader" \
      SOURCE_DATE_EPOCH=1700000000 DTB_NAME=rk3588-rock-5b-plus.dtb \
      SERIAL_CONSOLE=ttyS2:1500000 COMPATIBLE_STRING=ceralive-rock-5b-plus \
      bash "$ASSEMBLE" build --output "$base/image.raw" --total-mb 10513 \
        --bootloader-adapter custom --board rock-5b-plus --bsp-dir "$base/bsp" \
        --rootfs-tree "$base/rootfs" >/dev/null
    COMPATIBLE_STRING=ceralive-rock-5b-plus BUNDLE_VERSION=contract \
      BUNDLE_OUT_DIR="$base" BUNDLE_TS=update CERALIVE_RAUC_PKI_DIR="$PIPELINE_DIR/.dev-keys" \
      REPRODUCIBLE=1 bash "$PIPELINE_DIR/lib/build-bundle.sh" rock-5b-plus "$base/rootfs" >/dev/null
    cp "$PIPELINE_DIR/.dev-keys/dev-root-ca.pem" "$base/keyring.pem"
  ) 9>"$BATS_FILE_TMPDIR/.$slug.lock"
}

build_missing_artifact_image() {
  local artifact="$1" output="$2" base="$BATS_FILE_TMPDIR/preflash" tree="$BATS_TEST_TMPDIR/rootfs-missing"
  local defs="$BATS_TEST_TMPDIR/repart-missing"
  build_preflash_fixture
  cp -a --sparse=always "$base/rootfs" "$tree"
  rm -f "$tree/$artifact"
  if [[ "$artifact" == etc/rauc/ceralive-keyring.pem ]]; then
    cp "$PIPELINE_DIR/mkosi/runtime/rauc/ceralive-keyring.pem" "$tree/$artifact"
  fi
  write_small_repart_defs "$defs"
  env REPART_DIR="$defs" WRITE_BOOTLOADER_SH="$base/write-bootloader" \
    SOURCE_DATE_EPOCH=1700000000 DTB_NAME=rk3588-rock-5b-plus.dtb \
    SERIAL_CONSOLE=ttyS2:1500000 COMPATIBLE_STRING=ceralive-rock-5b-plus \
    bash "$ASSEMBLE" build --output "$output" --total-mb 10513 \
      --bootloader-adapter custom --board rock-5b-plus --bsp-dir "$base/bsp" \
      --rootfs-tree "$tree" >/dev/null
}

@test "rock-5b-plus resolves the production rk3588 A/B contract" {
  run bash "$RESOLVE" rock-5b-plus
  [ "$status" -eq 0 ]
  [[ "$output" == *"PARTITION_TEMPLATE='rk3588-ab'"* ]]
  [[ "$output" == *"RAUC_BOOTLOADER_ADAPTER='custom'"* ]]
  [[ "$output" == *"SINGLE_SLOT_FALLBACK='false'"* ]]
}

@test "rk3588 A/B geometry has unique ordered labels and frozen slot sizes" {
  require_disk_tools
  local image="$BATS_TEST_TMPDIR/rk3588-ab.img"
  run bash "$ASSEMBLE" build --output "$image" --total-mb 10513 --no-format
  [ "$status" -eq 0 ]

  local labels
  labels="$(sgdisk -p "$image" | awk '/^[[:space:]]+[0-9]+[[:space:]]/{print $NF}')"
  [ "$labels" = $'boot\nrootfs_a\nrootfs_b\ndata' ]
  [ "$(printf '%s\n' "$labels" | sort -u | wc -l)" -eq 4 ]
  [ "$(part_field "$image" 1 'First sector')" -eq 32768 ]
  [ "$(part_field "$image" 2 'Partition size')" -eq 8388608 ]
  [ "$(part_field "$image" 3 'Partition size')" -eq 8388608 ]
  [ "$(part_field "$image" 4 'Partition size')" -ge 4194304 ]
}

@test "rk3588 A/B assembly refuses media below the exact 10513 MiB floor" {
  require_disk_tools
  run bash "$ASSEMBLE" build \
    --output "$BATS_TEST_TMPDIR/too-small.img" --total-mb 10512 --no-format
  [ "$status" -ne 0 ]
  [[ "$output" == *"A/B layout requires at least 10513 MiB"* ]]
}

@test "default RK3588 factory image fits the smallest supported 16 GB target" {
  require_disk_tools
  local image="$BATS_TEST_TMPDIR/default-rk3588-ab.img"
  run bash "$ASSEMBLE" build --output "$image" --no-format
  [ "$status" -eq 0 ]
  [ "$(stat -c '%s' "$image")" -eq $((14800 * 1024 * 1024)) ]
  [ "$(stat -c '%s' "$image")" -le 16000000000 ]
}

@test "factory A/B assembly puts a bootable baseline in both rootfs slots" {
  require_disk_tools
  local defs="$BATS_TEST_TMPDIR/repart" tree="$BATS_TEST_TMPDIR/rootfs"
  local image="$BATS_TEST_TMPDIR/factory-ab.img"
  write_small_repart_defs "$defs"
  make_rootfs_tree "$tree"

  run env REPART_DIR="$defs" SOURCE_DATE_EPOCH=1700000000 \
    bash "$ASSEMBLE" build --output "$image" --total-mb 10513 --no-format \
      --bootloader-adapter efi --rootfs-tree "$tree"
  [ "$status" -eq 0 ]
  slot_contains_init "$image" 2 rootfs_a
  slot_contains_init "$image" 3 rootfs_b

  # The two 4096 MiB slots are mostly zeros and must stay holes in the .raw, not
  # 8 GiB of allocated zeros per image (the populate path, not only its helper).
  if punch_frees_blocks "$BATS_TEST_TMPDIR"; then
    [ "$(allocated_bytes "$image")" -lt $(( 512 * 1024 * 1024 )) ]
  fi
}

@test "RK3588 boot paths identify the booted slot explicitly to RAUC" {
  local uboot_slot_arg="rauc.slot=\${cera_slot}"
  run grep -F "$uboot_slot_arg" "$BOOT_DIR/boot.scr.cmd"
  [ "$status" -eq 0 ]
  run bash "$PIPELINE_DIR/tests/recovery-script-contract.test.sh"
  [ "$status" -eq 0 ]
}

@test "RK3588 rootfs explicitly and exclusively mounts shared XBOOTLDR state at /boot" {
  local root="$BATS_TEST_TMPDIR/rootfs-boot-mount"
  local conflict="$BATS_TEST_TMPDIR/rootfs-conflicting-boot-mount"
  local state_file_default="STATE_FILE=\"\${CERALIVE_BOOT_STATE_FILE:-/boot/boot_state.txt}\""
  local install_env=(
    SERIAL_CONSOLE=ttyS2:1500000
    DTB_NAME=rk3588-rock-5b-plus.dtb
    BOARD_ID=rock-5b-plus
    COMPATIBLE_STRING=ceralive-rock-5b-plus
    SINGLE_SLOT_FALLBACK=false
  )
  run env ROOT="$root" SERIAL_CONSOLE=ttyS2:1500000 \
    DTB_NAME=rk3588-rock-5b-plus.dtb BOARD_ID=rock-5b-plus \
    COMPATIBLE_STRING=ceralive-rock-5b-plus SINGLE_SLOT_FALLBACK=false \
    bash "$BOOT_DIR/install-boot.sh" rootfs
  [ "$status" -eq 0 ]
  run grep -Fx 'PARTLABEL=boot /boot vfat rw,nodev,nosuid,noexec,umask=0077,shortname=mixed,errors=remount-ro,x-systemd.wants=ceralive-boot-fat-check.service 0 0' \
    "$root/etc/fstab"
  [ "$status" -eq 0 ]
  run grep -F "$state_file_default" "$root/usr/bin/ceralive-boot-state"
  [ "$status" -eq 0 ]

  run env ROOT="$root" "${install_env[@]}" bash "$BOOT_DIR/install-boot.sh" rootfs
  [ "$status" -eq 0 ]
  [ "$(grep -Fxc 'PARTLABEL=boot /boot vfat rw,nodev,nosuid,noexec,umask=0077,shortname=mixed,errors=remount-ro,x-systemd.wants=ceralive-boot-fat-check.service 0 0' \
    "$root/etc/fstab")" -eq 1 ]

  mkdir -p "$conflict/etc"
  printf '  tmpfs /boot tmpfs defaults 0 0\n' >"$conflict/etc/fstab"
  run env ROOT="$conflict" "${install_env[@]}" bash "$BOOT_DIR/install-boot.sh" rootfs
  [ "$status" -ne 0 ]
  [[ "$output" == *"already has a conflicting /boot mount"* ]]
}

@test "RK3588 boot mount waits for an optional FAT check for production and bench labels" {
  local label bench root unit
  for bench in 0 1; do
    label=boot
    if [ "$bench" -eq 1 ]; then label=xboot; fi
    root="$BATS_TEST_TMPDIR/$label"
    run env ROOT="$root" CERALIVE_BENCH_LABELS="$bench" COMPATIBLE_STRING=ceralive-test \
      bash "$BOOT_DIR/install-boot.sh" rootfs
    [ "$status" -eq 0 ]

    mkdir "$root/generated"
    run env SYSTEMD_FSTAB="$root/etc/fstab" SYSTEMD_IN_INITRD=no \
      /usr/lib/systemd/system-generators/systemd-fstab-generator \
      "$root/generated" "$root/generated" "$root/generated"
    [ "$status" -eq 0 ]

    grep -Fxq 'Wants=ceralive-boot-fat-check.service' "$root/generated/boot.mount"
    grep -Fxq 'After=ceralive-boot-fat-check.service' "$root/generated/boot.mount"
    [ -L "$root/generated/local-fs.target.requires/boot.mount" ]
    run grep -Eq '^(Requires=.*ceralive-boot-fat-check|.*systemd-fsck@)' "$root/generated/boot.mount"
    [ "$status" -eq 1 ]
    unit="$root/etc/systemd/system/ceralive-boot-fat-check.service"
    grep -Fxq "ExecStart=-/usr/libexec/ceralive/check-boot-fat /dev/disk/by-partlabel/$label" "$unit"
    grep -Fq "After=$(systemd-escape --path --suffix=device "/dev/disk/by-partlabel/$label") " "$unit"
    [ -x "$root/usr/libexec/ceralive/check-boot-fat" ]
  done
}

make_fat_fixture() {
  local disk="$1" fat_bits="${2:-32}"
  truncate -s 256M "$disk"
  mkfs.fat -F "$fat_bits" -n BOOT "$disk"
  printf 'BOOT_ORDER=A B\n' >"$BATS_TEST_TMPDIR/boot_state.txt"
  printf 'synthetic boot selector\n' >"$BATS_TEST_TMPDIR/boot.scr"
  mcopy -i "$disk" "$BATS_TEST_TMPDIR/boot_state.txt" "$BATS_TEST_TMPDIR/boot.scr" ::
}

fat_check() {
  python3 "$BOOT_DIR/check-boot-fat.py" "$1" --fault-marker "$BATS_TEST_TMPDIR/fat-fault"
}

@test "RK3588 FAT check clears only the Linux dirty byte, and clean checks write nothing" {
  local disk="$BATS_TEST_TMPDIR/boot.fat" clean="$BATS_TEST_TMPDIR/clean.fat"
  make_fat_fixture "$disk"
  cp --sparse=always "$disk" "$clean"
  printf '\001' | dd of="$disk" bs=1 seek=65 conv=notrunc status=none
  ! cmp -s "$clean" "$disk"

  run fat_check "$disk"
  [ "$status" -eq 0 ]
  [[ "$output" == *"cleared the dirty byte"* ]]
  cmp "$clean" "$disk"
  fsck.fat -n "$disk"

  run fat_check "$disk"
  [ "$status" -eq 0 ]
  [[ "$output" == *"passed without writes"* ]]
  cmp "$clean" "$disk"
  [ ! -e "$BATS_TEST_TMPDIR/fat-fault" ]
}

@test "RK3588 FAT check ignores a stale free-cluster count and leaves it on disk" {
  local disk="$BATS_TEST_TMPDIR/boot.fat" before="$BATS_TEST_TMPDIR/before.fat"
  make_fat_fixture "$disk"
  # mkfs.fat places FSINFO in sector 1 and the cached free count at offset 488.
  printf '\000\000\000\000' | dd of="$disk" bs=1 seek=$((512 + 488)) conv=notrunc status=none
  cp --sparse=always "$disk" "$before"
  printf '\001' | dd of="$disk" bs=1 seek=65 conv=notrunc status=none

  run fat_check "$disk"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Free cluster summary wrong"* ]]
  [[ "$output" == *"cleared the dirty byte"* ]]
  cmp "$before" "$disk"
}

@test "RK3588 FAT check clears the Linux dirty byte on factory FAT16 volumes" {
  local disk="$BATS_TEST_TMPDIR/boot.fat" clean="$BATS_TEST_TMPDIR/clean.fat"
  make_fat_fixture "$disk" 16
  cp --sparse=always "$disk" "$clean"
  printf '\001' | dd of="$disk" bs=1 seek=37 conv=notrunc status=none
  run fat_check "$disk"
  [ "$status" -eq 0 ]
  [[ "$output" == *"cleared the dirty byte"* ]]
  cmp "$clean" "$disk"
  [ ! -e "$BATS_TEST_TMPDIR/fat-fault" ]
}

@test "RK3588 FAT check flags damaged metadata on clean and dirty filesystems and returns success" {
  local disk="$BATS_TEST_TMPDIR/boot.fat" before="$BATS_TEST_TMPDIR/before.fat" dirty
  make_fat_fixture "$disk"
  # Invalidate the FSINFO signature while leaving the files readable.
  printf '\000' | dd of="$disk" bs=1 seek=512 conv=notrunc status=none
  for dirty in 0 1; do
    if [ "$dirty" -eq 1 ]; then
      printf '\001' | dd of="$disk" bs=1 seek=65 conv=notrunc status=none
    fi
    cp --sparse=always "$disk" "$before"
    run fat_check "$disk"
    [ "$status" -eq 0 ]
    [[ "$output" == *"FSINFO sector has bad magic"* ]]
    grep -Fq 'Shared /boot FAT check needs attention' "$BATS_TEST_TMPDIR/fat-fault"
    cmp "$before" "$disk"
  done
}

@test "RK3588 FAT check leaves the dirty byte in place when a FAT table also reports an error" {
  local disk="$BATS_TEST_TMPDIR/boot.fat" before="$BATS_TEST_TMPDIR/before.fat"
  make_fat_fixture "$disk"
  printf '\001' | dd of="$disk" bs=1 seek=65 conv=notrunc status=none
  python3 -c '
import struct
import sys

with open(sys.argv[1], "r+b") as disk:
    boot = disk.read(512)
    sector_size, _, reserved, tables = struct.unpack_from("<HBHB", boot, 11)
    fat_sectors, = struct.unpack_from("<I", boot, 36)
    for table in range(tables):
        offset = (reserved + table * fat_sectors) * sector_size + 7
        disk.seek(offset)
        flags = disk.read(1)[0]
        disk.seek(offset)
        disk.write(bytes([flags & ~0x04]))  # Clear the FAT32 no-hard-error bit.
' "$disk"
  cp --sparse=always "$disk" "$before"
  run fat_check "$disk"
  [ "$status" -eq 0 ]
  [[ "$output" == *"FAT table reports a dirty shutdown or an I/O error"* ]]
  grep -Fq 'FAT table reports a dirty shutdown or an I/O error' "$BATS_TEST_TMPDIR/fat-fault"
  cmp "$before" "$disk"
}

@test "RK3588 FAT check preserves and flags a dirty volume with a lost cluster" {
  local disk="$BATS_TEST_TMPDIR/boot.fat" before="$BATS_TEST_TMPDIR/before.fat"
  make_fat_fixture "$disk"
  python3 -c '
import struct
import sys

with open(sys.argv[1], "r+b") as disk:
    boot = disk.read(512)
    sector_size, _, reserved, tables = struct.unpack_from("<HBHB", boot, 11)
    fat_sectors, = struct.unpack_from("<I", boot, 36)
    for table in range(tables):
        disk.seek((reserved + table * fat_sectors) * sector_size + 4 * 100)
        disk.write(struct.pack("<I", 0x0fffffff))
    disk.seek(65)
    disk.write(b"\x01")
' "$disk"
  cp --sparse=always "$disk" "$before"
  run fat_check "$disk"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Reclaimed 1 unused cluster"* ]]
  [ -s "$BATS_TEST_TMPDIR/fat-fault" ]
  cmp "$before" "$disk"
}

@test "RK3588 FAT check parses known diagnostics independently of the version banner" {
  local disk="$BATS_TEST_TMPDIR/boot.fat" clean="$BATS_TEST_TMPDIR/clean.fat"
  make_fat_fixture "$disk"
  cp --sparse=always "$disk" "$clean"
  printf '\001' | dd of="$disk" bs=1 seek=65 conv=notrunc status=none
  run python3 -c '
import importlib.util
import subprocess
import sys
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("checker", sys.argv[1])
checker = importlib.util.module_from_spec(spec)
sys.dont_write_bytecode = True
spec.loader.exec_module(checker)
sys.argv = sys.argv[1:]
original_run = subprocess.run

def future_fsck(*args, **kwargs):
    result = original_run(*args, **kwargs)
    _, _, report = result.stdout.partition("\n")
    result.stdout = "fsck.fat 9.9 (future release)\n" + report
    return result

with patch.object(checker.subprocess, "run", side_effect=future_fsck):
    checker.main()
' "$BOOT_DIR/check-boot-fat.py" "$disk" --fault-marker "$BATS_TEST_TMPDIR/fat-fault"
  [ "$status" -eq 0 ]
  [[ "$output" == *"cleared the dirty byte"* ]]
  [ ! -e "$BATS_TEST_TMPDIR/fat-fault" ]
  cmp "$clean" "$disk"
}

@test "RK3588 FAT check reports a missing device and returns success" {
  run fat_check "$BATS_TEST_TMPDIR/missing"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Shared /boot FAT check needs attention"* ]]
  grep -Fq 'No such file or directory' "$BATS_TEST_TMPDIR/fat-fault"
}

@test "RK3588 FAT check records unexpected checker exceptions and returns success" {
  local marker="$BATS_TEST_TMPDIR/fat-fault" disk="$BATS_TEST_TMPDIR/boot.fat"
  touch "$disk"
  run python3 -c '
import runpy
import sys
from unittest.mock import patch

sys.argv = sys.argv[1:]
with patch("subprocess.run", side_effect=ValueError("unexpected checker error")):
    runpy.run_path(sys.argv[0], run_name="__main__")
' "$BOOT_DIR/check-boot-fat.py" "$disk" --fault-marker "$marker"
  [ "$status" -eq 0 ]
  grep -Fq 'unexpected checker error' "$marker"
}

@test "Rock preflash gate requires A/B, both factory slots, and sufficient target media" {
  require_disk_tools
  build_preflash_fixture
  local base="$BATS_FILE_TMPDIR/preflash" bytes
  bytes="$(stat -c '%s' "$base/image.raw")"
  (( bytes >= 15000000000 )) || bytes=15000000000

  run bash "$PREFLASH" \
    --image "$base/image.raw" --bundle "$base/update.raucb" \
    --board rock-5b-plus --keyring "$base/keyring.pem" \
    --target-size-bytes "$bytes"
  [ "$status" -eq 0 ]
  [[ "$output" == *"GPT geometry: exact A/B starts/sizes and unique labels"* ]]
  [[ "$output" == *"rootfs_b populated + kernel + board DTB + initrd"* ]]
  [[ "$output" == *"Target media capacity"* ]]

  run bash "$PREFLASH" \
    --image "$base/image.raw" --bundle "$base/update.raucb" \
    --board rock-5b-plus --keyring "$base/keyring.pem" \
    --target-size-bytes "$((bytes - 1))"
  [ "$status" -ne 0 ]
  [[ "$output" == *"[FAIL] Target media capacity"* ]]
}

@test "factory boot marker is required even with a nondefault image size" {
  require_disk_tools
  build_preflash_fixture
  local raw="$BATS_FILE_TMPDIR/preflash/image.raw" image="$BATS_TEST_TMPDIR/marker.raw"
  local offset=$((16 * 1024 * 1024))
  # Copy only the FAT region and preserve the logical length, never edit the shared fixture.
  dd if="$raw" of="$image" bs=1M skip=16 seek=16 count=256 conv=sparse status=none
  truncate -s 10241M "$image"
  run bash -c 'source "$1"; board_identity_load rock-5b-plus; check_boot_partition "$2" "$3"; exit "$FAILS"' _ "$PREFLASH" "$image" "$offset"
  [ "$status" -eq 0 ]
  mdel -i "$image@@$offset" ::/grow.dat
  run bash -c 'source "$1"; board_identity_load rock-5b-plus; check_boot_partition "$2" "$3"; exit "$FAILS"' _ "$PREFLASH" "$image" "$offset"
  [ "$status" -eq 1 ]
  [[ "$output" == *"[FAIL] Boot partition"* ]]
}

# Regression for the real Armbian kernel-package /boot layout (2026-07-16):
# /boot/Image is a symlink to vmlinuz-<ver> and only the versioned
# /boot/initrd.img-<ver> exists. `debugfs dump -p` does not dereference a
# terminal-component symlink, so the pre-fix gate extracted a 0-byte "kernel"
# and could not find the initrd — failing BOTH factory slots on an image whose
# artifacts are actually intact. Fails without the preflash-verify.sh fix.
@test "Rock preflash gate PASSES on the real Armbian symlink /boot layout" {
  require_disk_tools
  build_preflash_fixture_variant armbian-symlink make_armbian_symlink_rootfs_tree
  local base="$BATS_FILE_TMPDIR/armbian-symlink" bytes
  bytes="$(stat -c '%s' "$base/image.raw")"
  (( bytes >= 15000000000 )) || bytes=15000000000

  run bash "$PREFLASH" \
    --image "$base/image.raw" --bundle "$base/update.raucb" \
    --board rock-5b-plus --keyring "$base/keyring.pem" \
    --target-size-bytes "$bytes"
  [ "$status" -eq 0 ]
  [[ "$output" == *"[PASS] rootfs_a populated + kernel + board DTB + initrd"* ]]
  [[ "$output" == *"[PASS] rootfs_b populated + kernel + board DTB + initrd"* ]]
}

@test "Rock preflash rejects idblock-only images without a second-stage FIT" {
  require_disk_tools
  build_preflash_fixture
  local base="$BATS_FILE_TMPDIR/preflash" bytes
  bytes="$(stat -c '%s' "$base/image.raw")"
  (( bytes >= 15000000000 )) || bytes=15000000000

  local corrupt="$BATS_TEST_TMPDIR/no-fit.raw"
  cp --sparse=always "$base/image.raw" "$corrupt"
  dd if=/dev/zero of="$corrupt" bs=512 seek=16384 count=16 conv=notrunc status=none
  run bash "$PREFLASH" \
    --image "$corrupt" --bundle "$base/update.raucb" \
    --board rock-5b-plus --keyring "$base/keyring.pem" \
    --target-size-bytes "$bytes"
  [ "$status" -ne 0 ]
  [[ "$output" == *"second-stage FIT"* ]]
}

@test "Rock preflash rejects factory slots without kernel DTB and initrd" {
  require_disk_tools
  build_preflash_fixture
  local base="$BATS_FILE_TMPDIR/preflash" bytes
  bytes="$(stat -c '%s' "$base/image.raw")"
  (( bytes >= 15000000000 )) || bytes=15000000000
  local artifact name corrupt
  for artifact in boot/Image boot/dtb/rockchip/rk3588-rock-5b-plus.dtb boot/initrd.img; do
    name="$(basename "$artifact")"
    corrupt="$BATS_TEST_TMPDIR/missing-${name}.raw"
    build_missing_artifact_image "$artifact" "$corrupt"
    run bash "$PREFLASH" \
      --image "$corrupt" --bundle "$base/update.raucb" \
      --board rock-5b-plus --keyring "$base/keyring.pem" \
      --target-size-bytes "$bytes"
    [ "$status" -ne 0 ]
  done
}

@test "Rock preflash rejects rootfs keyrings outside the bundle trust root" {
  require_disk_tools
  build_preflash_fixture
  local base="$BATS_FILE_TMPDIR/preflash" bytes corrupt
  bytes="$(stat -c '%s' "$base/image.raw")"
  (( bytes >= 15000000000 )) || bytes=15000000000
  corrupt="$BATS_TEST_TMPDIR/mismatched-root.raw"
  build_missing_artifact_image etc/rauc/ceralive-keyring.pem "$corrupt"
  run bash "$PREFLASH" \
    --image "$corrupt" --bundle "$base/update.raucb" \
    --board rock-5b-plus --keyring "$base/keyring.pem" \
    --target-size-bytes "$bytes"
  [ "$status" -ne 0 ]
}

@test "Rock preflash built-in negative self-test rejects bootloader corruption" {
  require_disk_tools
  build_preflash_fixture
  local base="$BATS_FILE_TMPDIR/preflash" bytes
  bytes="$(stat -c '%s' "$base/image.raw")"
  (( bytes >= 15000000000 )) || bytes=15000000000

  run bash "$PREFLASH" --self-test \
    --image "$base/image.raw" --bundle "$base/update.raucb" \
    --board rock-5b-plus --keyring "$base/keyring.pem" \
    --target-size-bytes "$bytes"
  [ "$status" -eq 0 ]
  [[ "$output" == *"NEGATIVE TEST PASS"* ]]
}

@test "Rock preflash rejects stale out-of-budget boot state" {
  require_disk_tools
  build_preflash_fixture
  local base="$BATS_FILE_TMPDIR/preflash" bytes corrupt state
  bytes="$(stat -c '%s' "$base/image.raw")"
  (( bytes >= 15000000000 )) || bytes=15000000000
  corrupt="$BATS_TEST_TMPDIR/stale-state.raw"
  state="$BATS_TEST_TMPDIR/boot_state.txt"
  cp --sparse=always "$base/image.raw" "$corrupt"
  printf 'BOOT_ORDER=A B\nBOOT_A_LEFT=99\nBOOT_B_LEFT=3\n' >"$state"
  mcopy -o -i "$corrupt@@16777216" "$state" ::/boot_state.txt

  run bash "$PREFLASH" \
    --image "$corrupt" --bundle "$base/update.raucb" \
    --board rock-5b-plus --keyring "$base/keyring.pem" \
    --target-size-bytes "$bytes"
  [ "$status" -ne 0 ]
  [[ "$output" == *"[FAIL] Boot state"* ]]
}

@test "blocking v2 gate includes boot fallback rollback real RAUC and preflash negatives" {
  run bash "$PIPELINE_DIR/tests/production-ci-scope-contract.test.sh"
  [ "$status" -eq 0 ]
}

@test "single-slot data overlaps the future B slot, so migration is reflash-only" {
  require_disk_tools
  local single="$BATS_TEST_TMPDIR/single.img" ab="$BATS_TEST_TMPDIR/ab.img"
  run bash "$ASSEMBLE" build --output "$single" --total-mb 8192 --single-slot --no-format
  [ "$status" -eq 0 ]
  run bash "$ASSEMBLE" build --output "$ab" --total-mb 10513 --no-format
  [ "$status" -eq 0 ]

  local single_data_start ab_b_start
  single_data_start="$(part_field "$single" 3 'First sector')"
  ab_b_start="$(part_field "$ab" 3 'First sector')"
  [ "$single_data_start" -eq "$ab_b_start" ]
  run grep -F 'full re-flash' "$REPO_ROOT/docs/partition-contract.md"
  [ "$status" -eq 0 ]
}

# Regression coverage for the proof-5 EDQUOT failure (2026-07-15): the per-slot
# scratch image must live on the persistent output filesystem, never a bare
# `mktemp` /tmp (a fixed 16 GiB tmpfs on the self-hosted runner that a 4 GiB slot
# exhausts), and it must be removed on the `die` failure path — not only after a
# successful dd.

# Emit an mkfs.ext4 shim that intercepts ONLY the rootfs-slot populate call —
# `mkfs.ext4 … -d <tree> <img>` for the exact <tree> this test drives — and
# records its target image (the last arg) to <log>. systemd-repart's own ext4
# formatting also passes -d, but with its private `.#repart*` staging dir, so
# gating on the driven tree keeps repart's calls flowing to the real mkfs.ext4.
# <tail> runs after recording: empty on the success shim (falls through to the
# real mkfs), or `exit 1` on the negative shim (forces the populate `die` path).
write_mkfs_recording_shim() {
  local path="$1" log="$2" tree="$3" real_mkfs="$4" tail="$5"
  cat >"$path" <<EOF
#!/usr/bin/env bash
mine=0 prev=
for a in "\$@"; do
  [[ "\$prev" == "-d" && "\$a" == "$tree" ]] && mine=1
  prev="\$a"
done
if (( mine )); then
  t=
  for t; do :; done
  printf '%s\n' "\$t" >>"$log"
  $tail
fi
exec "$real_mkfs" "\$@"
EOF
  chmod +x "$path"
}

@test "rootfs slot scratch image lands next to the output image, not in TMPDIR" {
  require_disk_tools
  local defs="$BATS_TEST_TMPDIR/repart" tree="$BATS_TEST_TMPDIR/rootfs"
  local outdir="$BATS_TEST_TMPDIR/out-loc"; mkdir -p "$outdir"
  local image="$outdir/scratch-loc.img"
  local faketmp="$BATS_TEST_TMPDIR/fake-tmpfs"; mkdir -p "$faketmp"
  local shim="$BATS_TEST_TMPDIR/shim-loc"; mkdir -p "$shim"
  local log="$BATS_TEST_TMPDIR/mkfs-loc.log"
  write_small_repart_defs "$defs"
  make_rootfs_tree "$tree"

  # Record the populate target, then hand off to the real mkfs.ext4 so the slot is
  # validly populated and the build still succeeds.
  local real_mkfs; real_mkfs="$(command -v mkfs.ext4)"
  write_mkfs_recording_shim "$shim/mkfs.ext4" "$log" "$tree" "$real_mkfs" ""

  # TMPDIR points OUTSIDE the output tree. Unfixed code (bare `mktemp`) honours
  # TMPDIR and lands the scratch there; the fix must ignore TMPDIR and use
  # $(dirname img) — the persistent filesystem the .raw itself lands on.
  run env PATH="$shim:$PATH" TMPDIR="$faketmp" REPART_DIR="$defs" \
    SOURCE_DATE_EPOCH=1700000000 \
    bash "$ASSEMBLE" build --output "$image" --total-mb 10513 --no-format \
      --bootloader-adapter efi --rootfs-tree "$tree"
  [ "$status" -eq 0 ]

  # Both slot populates were seen, and every recorded scratch path sits under the
  # output image's directory and never under TMPDIR (the tmpfs stand-in).
  [ "$(wc -l <"$log")" -eq 2 ]
  local p
  while IFS= read -r p; do
    [[ "$p" == "$outdir/"* ]]
    [[ "$p" != "$faketmp/"* ]]
  done <"$log"

  # And the success path leaves no scratch behind in the output dir.
  run bash -c "ls -A '$outdir' | grep -c '^\.rootfs-slot\.' || true"
  [ "$output" -eq 0 ]
}

@test "a failed mkfs.ext4 populate leaves no leftover rootfs-slot scratch image" {
  require_disk_tools
  local defs="$BATS_TEST_TMPDIR/repart-fail" tree="$BATS_TEST_TMPDIR/rootfs-fail"
  local outdir="$BATS_TEST_TMPDIR/out-fail"; mkdir -p "$outdir"
  local image="$outdir/scratch-fail.img"
  local faketmp="$BATS_TEST_TMPDIR/fake-tmpfs-fail"; mkdir -p "$faketmp"
  local shim="$BATS_TEST_TMPDIR/shim-fail"; mkdir -p "$shim"
  local log="$BATS_TEST_TMPDIR/mkfs-fail.log"
  write_small_repart_defs "$defs"
  make_rootfs_tree "$tree"

  # Let systemd-repart format normally (real mkfs), but fail the FIRST rootfs-slot
  # populate — the exact proof-5 mode (EDQUOT mid-populate), driving
  # populate_rootfs_slot down its `die` path with the scratch already created.
  local real_mkfs; real_mkfs="$(command -v mkfs.ext4)"
  write_mkfs_recording_shim "$shim/mkfs.ext4" "$log" "$tree" "$real_mkfs" \
    'echo "mkfs.ext4: Disk quota exceeded while populating file system" >&2; exit 1'

  run env PATH="$shim:$PATH" TMPDIR="$faketmp" REPART_DIR="$defs" \
    SOURCE_DATE_EPOCH=1700000000 \
    bash "$ASSEMBLE" build --output "$image" --total-mb 10513 --no-format \
      --bootloader-adapter efi --rootfs-tree "$tree"
  # The build must fail (the populate mkfs died)…
  [ "$status" -ne 0 ]

  # …and the scratch image the populate created must be gone wherever it was put.
  # Unfixed code leaked the bare-`mktemp` file into TMPDIR on the `die` path; the
  # fix removes it via the EXIT-driven scratch cleanup.
  [ -s "$log" ]
  local p
  while IFS= read -r p; do
    [ ! -e "$p" ]
  done <"$log"
  run bash -c "ls -A '$outdir' 2>/dev/null | grep -c '^\.rootfs-slot\.' || true"
  [ "$output" -eq 0 ]
}

# The 4096 MiB slot image is mostly zeros. Landing it with a plain dd allocated
# every one of them in the .raw (8 GiB per A/B image, tens of GB per run of this
# file). write_slot_region must keep those zeros as holes and still read back
# exactly like a full dd, including over stale bytes already in the slot range,
# both when the filesystem punches holes and when it cannot.
@test "slot region write is sparse and reads back byte-identical to a full dd" {
  local dir="$BATS_TEST_TMPDIR/slot-region" shim="$BATS_TEST_TMPDIR/shim-nopunch"
  mkdir -p "$dir" "$shim"
  local slot_bytes=$((64 * 1024 * 1024)) start=2048 tail_bytes=$((1024 * 1024))
  local total=$(( start * 512 + slot_bytes + tail_bytes ))

  # Source: a few data blocks scattered through an otherwise all-zero slot.
  truncate -s "$slot_bytes" "$dir/slot.img"
  printf 'head' | dd of="$dir/slot.img" bs=1 conv=notrunc status=none
  head -c 65536 /dev/urandom | dd of="$dir/slot.img" bs=1M seek=31 conv=notrunc status=none
  printf 'tail' | dd of="$dir/slot.img" bs=1 seek=$(( slot_bytes - 4 )) conv=notrunc status=none

  # Reference: today's full write over a range pre-filled with stale non-zero bytes.
  head -c "$total" /dev/zero | tr '\0' '\377' >"$dir/stale.img"
  cp "$dir/stale.img" "$dir/full.img"
  dd if="$dir/slot.img" of="$dir/full.img" bs=512 seek="$start" conv=notrunc status=none

  printf '#!/bin/sh\necho "fallocate: Operation not supported" >&2\nexit 1\n' >"$shim/fallocate"
  chmod +x "$shim/fallocate"

  local mode img
  for mode in punch nopunch; do
    img="$dir/$mode.img"
    cp "$dir/stale.img" "$img"
    # shellcheck disable=SC2016 # the inner script expands its own environment
    run env PATH="$([ "$mode" = nopunch ] && printf '%s:' "$shim")$PATH" \
      SRC="$dir/slot.img" IMG="$img" START="$start" BYTES="$slot_bytes" \
      PIPELINE_DIR="$PIPELINE_DIR" bash -c '
        SECTOR=512
        source "$PIPELINE_DIR/lib/disk/slot.sh"
        write_slot_region "$SRC" "$IMG" "$START" "$BYTES"'
    [ "$status" -eq 0 ]
    cmp "$dir/full.img" "$img"
  done

  # The punched write keeps the slot's zeros as holes: well under the 64 MiB slot,
  # while the full dd reference allocates all of it. Only meaningful where punching
  # really frees blocks and zero writes are stored densely; elsewhere the byte
  # identity above is the whole proof.
  if ! punch_frees_blocks "$dir" || [ "$(allocated_bytes "$dir/full.img")" -lt "$total" ]; then
    skip "scratch filesystem does not show allocation; byte identity verified above"
  fi
  [ "$(allocated_bytes "$dir/punch.img")" -lt $(( 16 * 1024 * 1024 )) ]
}

# The x86 assembler lands rootfs_a through the same write_slot_region. A sparse dd
# alone would seek over the slot image's zero blocks and leave whatever bytes
# systemd-repart (or anything before it) put in that range. Dirty p2 right after
# repart and require it to read back exactly as the slot image the assembler
# formatted (captured by a tune2fs pass-through), still sparse.
@test "x86 assembly punches rootfs_a before its sparse write: no stale bytes survive" {
  local cmd
  for cmd in sgdisk systemd-repart mkfs.ext4 tune2fs fallocate; do
    command -v "$cmd" >/dev/null 2>&1 || skip "missing $cmd"
  done
  local dir="$BATS_TEST_TMPDIR/x86-slot" shim="$BATS_TEST_TMPDIR/shim-dirty-repart"
  mkdir -p "$dir/tree/etc" "$dir/tmp" "$shim"
  printf 'x86-slot-probe\n' >"$dir/tree/etc/hostname"

  # Wraps the real systemd-repart, then writes 0xff over 1 MiB in the middle and
  # the last 1 MiB of p2: blocks the small slot image leaves zero.
  cat >"$shim/systemd-repart" <<SHIM
#!/bin/sh
"$(command -v systemd-repart)" "\$@" || exit
for img; do :; done
start=\$(sgdisk -i 2 "\$img" | sed -n 's/^First sector: \([0-9]*\).*/\1/p')
size=\$(sgdisk -i 2 "\$img" | sed -n 's/^Partition size: \([0-9]*\).*/\1/p')
for at in \$(( start + size / 2 )) \$(( start + size - 2048 )); do
  head -c 1048576 /dev/zero | tr '\\0' '\\377' |
    dd of="\$img" bs=512 seek="\$at" conv=notrunc iflag=fullblock status=none || exit
  left=\$(dd if="\$img" bs=512 skip="\$at" count=2048 status=none | tr -d '\\377' | wc -c)
  [ "\$left" -eq 0 ] || exit 1
done
: >"$dir/dirtied"
SHIM
  chmod +x "$shim/systemd-repart"
  # Keeps a copy of the slot image the assembler formats, so p2 is compared with
  # exactly what was written rather than with a second, separately formatted build.
  # The slot builder finishes each image with tune2fs -U, rootfs_a first, so the
  # first -U call holds the finished rootfs_a image (mkfs.ext4 also runs for -V
  # probes, the data partition and rootfs_b).
  cat >"$shim/tune2fs" <<SHIM
#!/bin/sh
"$(command -v tune2fs)" "\$@" || exit
case " \$* " in *" -U "*) ;; *) exit 0 ;; esac
[ -e "$dir/slot.img" ] && exit 0
for img; do :; done
cp --sparse=always "\$img" "$dir/slot.img"
SHIM
  chmod +x "$shim/tune2fs"

  run env TMPDIR="$dir/tmp" PATH="$shim:$PATH" bash "$PIPELINE_DIR/lib/assemble-disk-x86.sh" build \
    --output "$dir/dirty.raw" --no-format --rootfs-tree "$dir/tree"
  [ "$status" -eq 0 ]
  [ -e "$dir/dirtied" ]
  [ -s "$dir/slot.img" ]

  local start size
  start="$(part_field "$dir/dirty.raw" 2 'First sector')"
  size="$(part_field "$dir/dirty.raw" 2 'Partition size')"
  [ -n "$start" ] && [ -n "$size" ]
  [ "$(stat -c %s "$dir/slot.img")" -eq $(( size * 512 )) ]
  cmp "$dir/slot.img" <(dd if="$dir/dirty.raw" bs=512 skip="$start" count="$size" status=none)

  if ! punch_frees_blocks "$dir"; then
    skip "scratch filesystem does not free punched blocks; byte identity verified above"
  fi
  [ "$(allocated_bytes "$dir/dirty.raw")" -lt $(( 512 * 1024 * 1024 )) ]
}
