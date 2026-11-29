#!/usr/bin/env bats
#
# tools/reseed-root-keys.sh: set the root SSH key seed of an image that is
# already built. The seed is the only image path into root's /data key store;
# a key written to /root/.ssh/authorized_keys in a slot is replaced at first
# boot. Offline: temporary root trees; the raw-image case needs root and skips
# without it.

setup() {
  TESTS_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  PIPELINE_DIR="$(cd "$TESTS_DIR/.." && pwd)"
  TOOL="$PIPELINE_DIR/tools/reseed-root-keys.sh"
  SRC="$PIPELINE_DIR/mkosi/runtime/remote-access"
  SEEDER="$SRC/ceralive-ssh-key-seed.sh"
  T="$BATS_TEST_TMPDIR"
  ssh-keygen -q -t ed25519 -N '' -C support@example.invalid -f "$T/support" >/dev/null
  ssh-keygen -q -t ed25519 -N '' -C bench@example.invalid -f "$T/bench" >/dev/null
}

# A release-style slot: first-boot hardening, the seeder, its enabled unit, a
# support-key seed and a key someone wrote straight into root's home.
release_root() {
  local r="$1"
  install -D -m 0755 /dev/null "$r/usr/local/sbin/ceralive-ssh-firstboot"
  install -D -m 0755 "$SEEDER" "$r/usr/local/sbin/ceralive-ssh-key-seed"
  install -D -m 0644 "$SRC/ceralive-ssh-key-seed.service" "$r/etc/systemd/system/ceralive-ssh-key-seed.service"
  mkdir -p "$r/etc/systemd/system/multi-user.target.wants"
  ln -s /etc/systemd/system/ceralive-ssh-key-seed.service \
    "$r/etc/systemd/system/multi-user.target.wants/ceralive-ssh-key-seed.service"
  install -D -m 0644 "$T/support.pub" "$r/usr/share/ceralive/ssh/root_authorized_keys.seed"
  install -D -m 0600 "$T/bench.pub" "$r/root/.ssh/authorized_keys"
}

tree_sum() { (cd "$1" && find . -printf '%p %y %m %l\n' | LC_ALL=C sort && find . -type f -exec sha256sum {} + | LC_ALL=C sort) | sha256sum; }

@test "the seed becomes exactly the given keys and the baked file goes" {
  release_root "$T/r"
  local seeder_before; seeder_before="$(sha256sum <"$T/r/usr/local/sbin/ceralive-ssh-key-seed")"
  run bash "$TOOL" --keys "$T/bench.pub" --root "$T/r"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  cmp "$T/bench.pub" "$T/r/usr/share/ceralive/ssh/root_authorized_keys.seed"
  [ "$(stat -c %a "$T/r/usr/share/ceralive/ssh/root_authorized_keys.seed")" = 644 ]
  [ ! -e "$T/r/root/.ssh/authorized_keys" ]
  [ "$(sha256sum <"$T/r/usr/local/sbin/ceralive-ssh-key-seed")" = "$seeder_before" ]
  [[ "$output" == *"removed a regular /root/.ssh/authorized_keys"* ]]
  [[ "$output" == *"$(ssh-keygen -l -f "$T/bench.pub" | awk '{print $2}')"* ]]
  [[ "$output" != *"$(ssh-keygen -l -f "$T/support.pub" | awk '{print $2}')"* ]]
  ! ls -a "$T/r/usr/share/ceralive/ssh" | grep -q '^\.root_authorized_keys'
}

@test "first boot puts the reseeded key, and only it, into root's store" {
  release_root "$T/r"
  run bash "$TOOL" --keys "$T/bench.pub" --root "$T/r"
  [ "$status" -eq 0 ]
  # ceralive-ssh-firstboot creates the empty store on a fresh /data; the seeder
  # (from the slot, as the unit runs it) then appends the slot's seed once.
  mkdir -p "$T/data/ssh"; : >"$T/data/ssh/root_authorized_keys"
  run env CERALIVE_SSH_STATE_DIR="$T/data/ssh" CERALIVE_SSH_SEED="$T/r/usr/share/ceralive/ssh/root_authorized_keys.seed" \
    bash "$T/r/usr/local/sbin/ceralive-ssh-key-seed"
  [ "$status" -eq 0 ]
  cmp "$T/bench.pub" "$T/data/ssh/root_authorized_keys"
  [ -e "$T/data/ssh/root-keys-seeded" ]
}

@test "a slot without the seeder gets it installed and enabled" {
  install -D -m 0755 /dev/null "$T/r/usr/local/sbin/ceralive-ssh-firstboot"
  run bash "$TOOL" --keys "$T/bench.pub" --root "$T/r"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  cmp "$SEEDER" "$T/r/usr/local/sbin/ceralive-ssh-key-seed"
  [ -x "$T/r/usr/local/sbin/ceralive-ssh-key-seed" ]
  cmp "$SRC/ceralive-ssh-key-seed.service" "$T/r/etc/systemd/system/ceralive-ssh-key-seed.service"
  [ "$(readlink "$T/r/etc/systemd/system/multi-user.target.wants/ceralive-ssh-key-seed.service")" = \
    /etc/systemd/system/ceralive-ssh-key-seed.service ]
  [[ "$output" == *"seeder: enabled"* ]]
}

@test "a store link in root's home is left alone" {
  release_root "$T/r"
  rm "$T/r/root/.ssh/authorized_keys"
  ln -s /data/ceralive/ssh/root_authorized_keys "$T/r/root/.ssh/authorized_keys"
  run bash "$TOOL" --keys "$T/bench.pub" --root "$T/r"
  [ "$status" -eq 0 ]
  [ "$(readlink "$T/r/root/.ssh/authorized_keys")" = /data/ceralive/ssh/root_authorized_keys ]
}

@test "bad keys change nothing" {
  release_root "$T/r"
  local before; before="$(tree_sum "$T/r")"
  printf 'command="true" %s\n' "$(cat "$T/bench.pub")" >"$T/opts.pub"
  sed 's/bench@example.invalid/ceralive-ci-gh-1/' "$T/bench.pub" >"$T/ci.pub"
  : >"$T/empty.pub"
  for bad in "$T/bench" "$T/opts.pub" "$T/ci.pub" "$T/empty.pub" "$T/missing.pub"; do
    run bash "$TOOL" --keys "$bad" --root "$T/r"
    [ "$status" -ne 0 ] || { echo "accepted $bad"; return 1; }
  done
  run bash "$TOOL" --root "$T/r"
  [ "$status" -ne 0 ]
  [ "$(tree_sum "$T/r")" = "$before" ]
  cmp "$T/support.pub" "$T/r/usr/share/ceralive/ssh/root_authorized_keys.seed"
}

@test "a tree without first-boot hardening is refused" {
  mkdir -p "$T/r/usr"
  run bash "$TOOL" --keys "$T/bench.pub" --root "$T/r"
  [ "$status" -ne 0 ]
  [[ "$output" == *"not a CeraLive root"* ]]
  [ ! -e "$T/r/usr/share/ceralive/ssh/root_authorized_keys.seed" ]
}

@test "--show reports a release slot's own seed and changes nothing" {
  release_root "$T/r"
  install -D -m 0644 /dev/null "$T/r/etc/ssh/sshd_config.d/05-ceralive-key-only.conf"
  local before; before="$(tree_sum "$T/r")"
  run bash "$TOOL" --show --root "$T/r"
  [ "$status" -eq 0 ]
  [[ "$output" == *"$(ssh-keygen -l -f "$T/support.pub" | awk '{print $2}')"* ]]
  [[ "$output" == *"seeder: enabled"* ]]
  [[ "$output" == *"regular file (replaced at first boot, never read)"* ]]
  [[ "$output" == *"sshd: key only"* ]]
  [ "$(tree_sum "$T/r")" = "$before" ]
  run bash "$TOOL" --show --keys "$T/bench.pub" --root "$T/r"
  [ "$status" -ne 0 ]
  [ "$(tree_sum "$T/r")" = "$before" ]
}

@test "--image without root is refused before touching the file" {
  [ "$EUID" -ne 0 ] || skip "running as root"
  truncate -s 1M "$T/disk.raw"
  local before; before="$(sha256sum <"$T/disk.raw")"
  run bash "$TOOL" --keys "$T/bench.pub" --image "$T/disk.raw"
  [ "$status" -ne 0 ]
  [[ "$output" == *"needs root"* ]]
  [ "$(sha256sum <"$T/disk.raw")" = "$before" ]
}

@test "--image rewrites both root slots and nothing else (root only)" {
  [ "$EUID" -eq 0 ] || skip "needs root for loop devices"
  command -v sfdisk >/dev/null && command -v mkfs.ext4 >/dev/null && command -v losetup >/dev/null \
    || skip "needs sfdisk, mkfs.ext4 and losetup"
  release_root "$T/tree"
  truncate -s 64M "$T/disk.raw"
  printf 'label: gpt\nstart=2048, size=8192, name=boot\nsize=40960, name=rootfs_a\nsize=40960, name=rootfs_b\nname=data\n' |
    sfdisk -q "$T/disk.raw"
  local loop; loop="$(losetup --find --show --partscan "$T/disk.raw")"
  udevadm settle 2>/dev/null || true
  mkfs.ext4 -q -d "$T/tree" "${loop}p2"; mkfs.ext4 -q -d "$T/tree" "${loop}p3"
  mkfs.ext4 -q "${loop}p4"
  printf 'boot bytes' | dd of="${loop}p1" conv=notrunc status=none
  local boot_before data_before
  boot_before="$(sha256sum <"${loop}p1")"; data_before="$(sha256sum <"${loop}p4")"
  losetup -d "$loop"
  run bash "$TOOL" --keys "$T/bench.pub" --image "$T/disk.raw"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"rootfs_a: removed a regular"* && "$output" == *"rootfs_b: removed a regular"* ]]
  loop="$(losetup --find --show --read-only --partscan "$T/disk.raw")"
  udevadm settle 2>/dev/null || true
  [ "$(sha256sum <"${loop}p1")" = "$boot_before" ]
  [ "$(sha256sum <"${loop}p4")" = "$data_before" ]
  mkdir "$T/m"
  for p in 2 3; do
    mount -o ro "${loop}p$p" "$T/m"
    cmp "$T/bench.pub" "$T/m/usr/share/ceralive/ssh/root_authorized_keys.seed"
    [ ! -e "$T/m/root/.ssh/authorized_keys" ]
    umount "$T/m"
  done
  losetup -d "$loop"
}
