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
  # --root cases need an unprivileged caller; under root only the raw-image
  # cases and the --root refusal run.
  if [ "$EUID" -eq 0 ] && [[ "$BATS_TEST_DESCRIPTION" != *"(root only)"* ]]; then
    skip "--root cases run unprivileged"
  fi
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
  local leftover=("$T"/r/usr/share/ceralive/ssh/.root_authorized_keys*)
  [ ! -e "${leftover[0]}" ]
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

@test "a symlink inside the image root never sends a write or rm to the host" {
  release_root "$T/r"
  # Host-side canaries the links point at.
  mkdir -p "$T/host/root/.ssh" "$T/host/share"
  printf 'host key\n' >"$T/host/root/.ssh/authorized_keys"
  printf 'host seed\n' >"$T/host/share/root_authorized_keys.seed"
  rm -r "$T/r/root/.ssh"
  ln -s "$T/host/root/.ssh" "$T/r/root/.ssh"
  run bash "$TOOL" --keys "$T/bench.pub" --root "$T/r"
  [ "$status" -ne 0 ]
  [[ "$output" == *"/root/.ssh is a symlink inside the image root"* ]]
  grep -qx 'host key' "$T/host/root/.ssh/authorized_keys"
  run bash "$TOOL" --show --root "$T/r"
  [ "$status" -ne 0 ]
  release_root "$T/r2"
  rm -r "$T/r2/usr/share/ceralive/ssh"
  ln -s "$T/host/share" "$T/r2/usr/share/ceralive/ssh"
  run bash "$TOOL" --keys "$T/bench.pub" --root "$T/r2"
  [ "$status" -ne 0 ]
  grep -qx 'host seed' "$T/host/share/root_authorized_keys.seed"
  [ "$(ls -A "$T/host/share")" = root_authorized_keys.seed ]
}

@test "a seeder that cannot run is reported and replaced" {
  release_root "$T/r"
  chmod 0644 "$T/r/usr/local/sbin/ceralive-ssh-key-seed"
  run bash "$TOOL" --show --root "$T/r"
  [ "$status" -eq 0 ]
  [[ "$output" == *"seeder: missing or not enabled"* ]]
  run bash "$TOOL" --keys "$T/bench.pub" --root "$T/r"
  [ "$status" -eq 0 ]
  [ -x "$T/r/usr/local/sbin/ceralive-ssh-key-seed" ]
  [[ "$output" == *"installed the seeder"* && "$output" == *"seeder: enabled"* ]]
}

@test "an enable link to somewhere else is corrected" {
  release_root "$T/r"
  ln -sfn /dev/null "$T/r/etc/systemd/system/multi-user.target.wants/ceralive-ssh-key-seed.service"
  run bash "$TOOL" --show --root "$T/r"
  [[ "$output" == *"seeder: missing or not enabled"* ]]
  run bash "$TOOL" --keys "$T/bench.pub" --root "$T/r"
  [ "$status" -eq 0 ]
  [ "$(readlink "$T/r/etc/systemd/system/multi-user.target.wants/ceralive-ssh-key-seed.service")" = \
    /etc/systemd/system/ceralive-ssh-key-seed.service ]
}

@test "--root refuses to run as root (root only)" {
  [ "$EUID" -eq 0 ] || skip "needs root"
  release_root "$T/r"
  local before; before="$(tree_sum "$T/r")"
  run bash "$TOOL" --keys "$T/bench.pub" --root "$T/r"
  [ "$status" -ne 0 ]
  [[ "$output" == *"--root does not run as root; use --image"* ]]
  run bash "$TOOL" --show --root "$T/r"
  [ "$status" -ne 0 ]
  [ "$(tree_sum "$T/r")" = "$before" ]
}

@test "a relative --root path that starts with a dash is not read as an option" {
  release_root "$T/-slot"
  cd "$T"
  run bash "$TOOL" --keys "$T/bench.pub" --root -slot
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  cmp "$T/bench.pub" "$T/-slot/usr/share/ceralive/ssh/root_authorized_keys.seed"
}

@test "overlapping partition extents are caught" {
  # shellcheck source=/dev/null
  source "$TOOL"
  printf '2048 8192\n10240 40960\n51200 40960\n92160 38912\n' | extents_disjoint
  if printf '2048 8192\n10240 40960\n51200 40960\n90000 38912\n' | extents_disjoint; then return 1; fi
  if printf '10240 40960\n2048 8192\n12000 10\n' | extents_disjoint; then return 1; fi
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
  install -D -m 0644 "$SRC/05-ceralive-key-only.conf" "$T/r/etc/ssh/sshd_config.d/05-ceralive-key-only.conf"
  local before; before="$(tree_sum "$T/r")"
  run bash "$TOOL" --show --root "$T/r"
  [ "$status" -eq 0 ]
  [[ "$output" == *"$(ssh-keygen -l -f "$T/support.pub" | awk '{print $2}')"* ]]
  [[ "$output" == *"seeder: enabled"* ]]
  [[ "$output" == *"regular file (replaced at first boot, never read)"* ]]
  [[ "$output" == *"sshd: key-only drop-in as built"* ]]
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

@test "a key-only drop-in is reported as built only when it matches the build's" {
  release_root "$T/r"
  run bash "$TOOL" --show --root "$T/r"
  [[ "$output" == *"sshd: no key-only drop-in"* ]]
  install -D -m 0644 /dev/null "$T/r/etc/ssh/sshd_config.d/05-ceralive-key-only.conf"
  run bash "$TOOL" --show --root "$T/r"
  [ "$status" -eq 0 ]
  [[ "$output" == *"sshd: key-only drop-in differs from the build's"* ]]
  printf 'PasswordAuthentication no\nKbdInteractiveAuthentication yes\n' \
    >"$T/r/etc/ssh/sshd_config.d/05-ceralive-key-only.conf"
  run bash "$TOOL" --show --root "$T/r"
  [[ "$output" == *"sshd: key-only drop-in differs from the build's"* ]]
}

@test "a file where a directory belongs, or the reverse, is refused before any write" {
  release_root "$T/r"
  rm -r "$T/r/usr/share/ceralive/ssh"; printf 'x\n' >"$T/r/usr/share/ceralive/ssh"
  local before; before="$(tree_sum "$T/r")"
  run bash "$TOOL" --keys "$T/bench.pub" --root "$T/r"
  [ "$status" -ne 0 ]
  [[ "$output" == *"/usr/share/ceralive/ssh is not a directory"* ]]
  [ "$(tree_sum "$T/r")" = "$before" ]
  release_root "$T/r2"
  rm "$T/r2/usr/share/ceralive/ssh/root_authorized_keys.seed"
  mkdir "$T/r2/usr/share/ceralive/ssh/root_authorized_keys.seed"
  before="$(tree_sum "$T/r2")"
  run bash "$TOOL" --keys "$T/bench.pub" --root "$T/r2"
  [ "$status" -ne 0 ]
  [[ "$output" == *"root_authorized_keys.seed: not a regular file"* ]]
  [ "$(tree_sum "$T/r2")" = "$before" ]
  release_root "$T/r3"
  rm "$T/r3/etc/systemd/system/multi-user.target.wants/ceralive-ssh-key-seed.service"
  mkdir "$T/r3/etc/systemd/system/multi-user.target.wants/ceralive-ssh-key-seed.service"
  run bash "$TOOL" --keys "$T/bench.pub" --root "$T/r3"
  [ "$status" -ne 0 ]
  [[ "$output" == *"ceralive-ssh-key-seed.service: not a symlink"* ]]
}

@test "an enable link whose target ends in a newline is not taken as enabled" {
  release_root "$T/r"
  ln -sfn "/etc/systemd/system/ceralive-ssh-key-seed.service"$'\n' \
    "$T/r/etc/systemd/system/multi-user.target.wants/ceralive-ssh-key-seed.service"
  run bash "$TOOL" --show --root "$T/r"
  [ "$status" -eq 0 ]
  [[ "$output" == *"seeder: missing or not enabled"* ]]
  run bash "$TOOL" --keys "$T/bench.pub" --root "$T/r"
  [ "$status" -eq 0 ]
  [ "$(readlink "$T/r/etc/systemd/system/multi-user.target.wants/ceralive-ssh-key-seed.service"; printf .)" = \
    "/etc/systemd/system/ceralive-ssh-key-seed.service"$'\n.' ]
}

# --- raw images (root only: loop devices and mounts) ---------------------------
need_root_tools() {
  [ "$EUID" -eq 0 ] || skip "needs root for loop devices"
  command -v sfdisk >/dev/null && command -v mkfs.ext4 >/dev/null && command -v losetup >/dev/null \
    || skip "needs sfdisk, mkfs.ext4 and losetup"
}

# make_image LABEL_A TREE_A [LABEL_B TREE_B]: boot, one or two root slots, data.
make_image() {
  local la="$1" ta="$2" lb="${3:-}" tb="${4:-}" loop
  truncate -s 64M "$T/disk.raw"
  {
    printf 'label: gpt\nstart=2048, size=8192, name=boot\nsize=40960, name=%s\n' "$la"
    if [ -n "$lb" ]; then printf 'size=40960, name=%s\n' "$lb"; fi
    printf 'name=data\n'
  } | sfdisk -q "$T/disk.raw"
  loop="$(losetup --find --show --partscan "$T/disk.raw")"
  udevadm settle 2>/dev/null || true
  printf 'boot bytes' | dd of="${loop}p1" conv=notrunc status=none
  mkfs.ext4 -q -d "$ta" "${loop}p2"
  if [ -n "$lb" ]; then mkfs.ext4 -q -d "$tb" "${loop}p3"; mkfs.ext4 -q "${loop}p4"; else mkfs.ext4 -q "${loop}p3"; fi
  losetup -d "$loop"
}

# No loop device or mount of this test's image may outlive the tool.
no_leaks() {
  # (a bare "! cmd" does not fail a Bats test unless it is the last command)
  [ -z "$(losetup -j "$T/disk.raw")" ] || { losetup -j "$T/disk.raw"; return 1; }
  if grep -qF "$T" /proc/self/mounts; then grep -F "$T" /proc/self/mounts; return 1; fi
}

@test "--image rewrites both root slots and nothing else (root only)" {
  image_case rootfs_a rootfs_b
}

@test "--image finds the bench overlay's x-prefixed root slots (root only)" {
  image_case xrootfs_a xrootfs_b
}

image_case() {
  local la="$1" lb="$2"
  need_root_tools
  release_root "$T/tree"
  make_image "$la" "$T/tree" "$lb" "$T/tree"
  local loop; loop="$(losetup --find --show --read-only --partscan "$T/disk.raw")"
  udevadm settle 2>/dev/null || true
  local boot_before data_before
  boot_before="$(sha256sum <"${loop}p1")"; data_before="$(sha256sum <"${loop}p4")"
  losetup -d "$loop"
  run bash "$TOOL" --keys "$T/bench.pub" --image "$T/disk.raw"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"$la: removed a regular"* && "$output" == *"$lb: removed a regular"* ]]
  no_leaks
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
    e2fsck -fn "${loop}p$p" >/dev/null 2>&1
  done
  losetup -d "$loop"
}

@test "--show --image reports both slots and leaves the file byte for byte (root only)" {
  need_root_tools
  release_root "$T/tree"
  make_image rootfs_a "$T/tree" rootfs_b "$T/tree"
  local before; before="$(sha256sum <"$T/disk.raw")"
  run bash "$TOOL" --show --image "$T/disk.raw"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(grep -c "$(ssh-keygen -l -f "$T/support.pub" | awk '{print $2}')" <<<"$output")" -eq 2 ]
  [[ "$output" == *"rootfs_a: seeder: enabled"* && "$output" == *"rootfs_b: seeder: enabled"* ]]
  [ "$(sha256sum <"$T/disk.raw")" = "$before" ]
  no_leaks
}

@test "a refused second slot leaves the first one unwritten (root only)" {
  need_root_tools
  release_root "$T/good"
  release_root "$T/bad"; rm "$T/bad/usr/local/sbin/ceralive-ssh-firstboot"
  make_image rootfs_a "$T/good" rootfs_b "$T/bad"
  local before; before="$(sha256sum <"$T/disk.raw")"
  run bash "$TOOL" --keys "$T/bench.pub" --image "$T/disk.raw"
  [ "$status" -ne 0 ]
  [[ "$output" == *"rootfs_b: no usr/local/sbin/ceralive-ssh-firstboot"* ]]
  [ "$(sha256sum <"$T/disk.raw")" = "$before" ]
  no_leaks
}

@test "an image without both slots is refused in both modes (root only)" {
  need_root_tools
  release_root "$T/tree"
  make_image rootfs_a "$T/tree"
  local before; before="$(sha256sum <"$T/disk.raw")"
  run bash "$TOOL" --keys "$T/bench.pub" --image "$T/disk.raw"
  [ "$status" -ne 0 ]
  [[ "$output" == *"expected one A and one B root slot"* ]]
  run bash "$TOOL" --show --image "$T/disk.raw"
  [ "$status" -ne 0 ]
  [ "$(sha256sum <"$T/disk.raw")" = "$before" ]
  no_leaks
}

# Stub directory first on PATH: records each call and runs the real tool,
# except e2fsck, which can be made to fail.
stub_path() {
  mkdir -p "$T/stub"
  local tool real
  for tool in losetup e2fsck mount; do
    real="$(command -v "$tool")"
    printf '#!/bin/sh\nprintf "%%s\\n" "%s $*" >>"%s/calls"\n[ "%s" = e2fsck ] && [ -e "%s/e2fsck-fails" ] && exit 4\nexec "%s" "$@"\n' \
      "$tool" "$T" "$tool" "$T" "$real" >"$T/stub/$tool"
    chmod +x "$T/stub/$tool"
  done
}

@test "--show attaches the image read-only and never runs e2fsck (root only)" {
  need_root_tools
  release_root "$T/tree"
  make_image rootfs_a "$T/tree" rootfs_b "$T/tree"
  stub_path
  run env PATH="$T/stub:$PATH" bash "$TOOL" --show --image "$T/disk.raw"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  grep -q -- '^losetup --find --show --read-only --partscan ' "$T/calls"
  if grep -q '^e2fsck' "$T/calls"; then cat "$T/calls"; return 1; fi
  no_leaks
}

@test "a slot that fails e2fsck after the write fails the run (root only)" {
  need_root_tools
  release_root "$T/tree"
  make_image rootfs_a "$T/tree" rootfs_b "$T/tree"
  stub_path
  : >"$T/e2fsck-fails"
  run env PATH="$T/stub:$PATH" bash "$TOOL" --keys "$T/bench.pub" --image "$T/disk.raw"
  [ "$status" -ne 0 ]
  [[ "$output" == *"rootfs_a: e2fsck reports errors after the change"* ]]
  grep -q '^e2fsck -fn ' "$T/calls"
  no_leaks
}

@test "a malformed second slot leaves the first one unwritten (root only)" {
  need_root_tools
  release_root "$T/good"
  release_root "$T/bad"
  rm -r "$T/bad/usr/share/ceralive/ssh"; printf 'x\n' >"$T/bad/usr/share/ceralive/ssh"
  make_image rootfs_a "$T/good" rootfs_b "$T/bad"
  local before; before="$(sha256sum <"$T/disk.raw")"
  run bash "$TOOL" --keys "$T/bench.pub" --image "$T/disk.raw"
  [ "$status" -ne 0 ]
  [[ "$output" == *"is not a directory"* ]]
  [ "$(sha256sum <"$T/disk.raw")" = "$before" ]
  no_leaks
}

@test "--image accepts a slot with an open directory, mounted privately (root only)" {
  need_root_tools
  release_root "$T/tree"
  chmod 0777 "$T/tree/root"
  make_image rootfs_a "$T/tree" rootfs_b "$T/tree"
  run bash "$TOOL" --keys "$T/bench.pub" --image "$T/disk.raw"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  no_leaks
}

@test "slots mount nodev,nosuid,noexec inside a private directory under /run (root only)" {
  need_root_tools
  release_root "$T/tree"
  make_image rootfs_a "$T/tree" rootfs_b "$T/tree"
  stub_path
  run env PATH="$T/stub:$PATH" bash "$TOOL" --keys "$T/bench.pub" --image "$T/disk.raw"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(grep -c '^mount -t ext4 -o [^ ]*nodev,nosuid,noexec [^ ]* /run/reseed-root-keys\.[^/ ]*/slot$' "$T/calls")" -eq 4 ] \
    || { cat "$T/calls"; return 1; }
  [ "$(grep -c '^mount -t ext4 -o ro,noload,' "$T/calls")" -eq 2 ]
  local left=(/run/reseed-root-keys.*)
  [ ! -e "${left[0]}" ]
  no_leaks
}

@test "an image other users can write is refused (root only)" {
  need_root_tools
  release_root "$T/tree"
  make_image rootfs_a "$T/tree" rootfs_b "$T/tree"
  chmod 0666 "$T/disk.raw"
  local before; before="$(sha256sum <"$T/disk.raw")"
  run bash "$TOOL" --keys "$T/bench.pub" --image "$T/disk.raw"
  [ "$status" -ne 0 ]
  [[ "$output" == *"image is writable by other users"* ]]
  [ "$(sha256sum <"$T/disk.raw")" = "$before" ]
  no_leaks
}

@test "a slot with an external journal is refused before any mount (root only)" {
  need_root_tools
  release_root "$T/tree"
  make_image rootfs_a "$T/tree" rootfs_b "$T/tree"
  local loop; loop="$(losetup --find --show --partscan "$T/disk.raw")"
  udevadm settle 2>/dev/null || true
  mkfs.ext4 -q -F -O journal_dev -b 4096 "${loop}p4"
  mkfs.ext4 -q -F -b 4096 -J device="${loop}p4" -d "$T/tree" "${loop}p3"
  losetup -d "$loop"
  local before; before="$(sha256sum <"$T/disk.raw")"
  stub_path
  run env PATH="$T/stub:$PATH" bash "$TOOL" --keys "$T/bench.pub" --image "$T/disk.raw"
  [ "$status" -ne 0 ]
  [[ "$output" == *"rootfs_b: uses an external journal"* ]]
  if grep -q '^mount ' "$T/calls"; then cat "$T/calls"; return 1; fi
  [ "$(sha256sum <"$T/disk.raw")" = "$before" ]
  no_leaks
}
