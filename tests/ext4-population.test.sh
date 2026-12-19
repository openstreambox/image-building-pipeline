#!/usr/bin/env bash
# Exercise production population paths without disks or a container daemon.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
mkdir -p "$scratch/bin" "$scratch/tree"
export FORMAT_LOG="$scratch/format.log" VERSION_LOG="$scratch/version.log"
cat > "$scratch/bin/mkfs.ext4" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" == -V ]]; then
  echo probe >> "$VERSION_LOG"
  echo "mke2fs ${FORMAT_VERSION}" >&2
  exit 0
fi
printf '%s|%s|%s\n' "${SOURCE_DATE_EPOCH:-missing}" "${E2FSPROGS_FAKE_TIME:-missing}" "$*" >> "$FORMAT_LOG"
STUB
chmod +x "$scratch/bin/mkfs.ext4"
# Upstream's producer formats with a seed UUID and then sets the slot UUID.
printf '#!/usr/bin/env bash\nexit 0\n' > "$scratch/bin/tune2fs"
chmod +x "$scratch/bin/tune2fs"
host_path="$PATH"
export PATH="$scratch/bin:$PATH"
# shellcheck source=lib/assemble-disk-x86.sh
source "$ROOT/lib/assemble-disk-x86.sh" '' >/dev/null
# shellcheck source=lib/disk/slot-image.sh
source "$ROOT/lib/disk/slot-image.sh"
# The frozen 4096 MiB rootfs_a slot that upstream's x86 populate checks.
part_field() {
  case "$3" in 'First sector') echo 2048 ;; 'Partition name') echo rootfs_a ;; *) echo 8388608 ;; esac
}
truncate() { :; }
dd() { :; }
tar() { [[ "$POPULATION_PATH" == native ]]; }
# Execute the actual container command with its environment, without mounting anything.
container_engine() { shift; docker "$@"; } # drop the runtime name, keep the engine's arguments
docker() {
  shift 2 # run --rm
  local -a assignments=()
  while [[ "$1" == -* ]]; do
    case "$1" in
      -e) assignments+=("$2"); shift 2 ;;
      -v) shift 2 ;;
      --cpus=*|--memory=*) shift ;;
      *) return 2 ;;
    esac
  done
  shift # image
  env "${assignments[@]}" "$@"
}
slot_reserve_assert_ext4() { :; }
stat() { echo 4294967296; }
failed=0
for producer in x86 shared; do
  for POPULATION_PATH in native container; do
    for FORMAT_VERSION in 1.47.0 1.47.1 1.48.0; do
      export FORMAT_VERSION
      rm -f "$FORMAT_LOG" "$VERSION_LOG"
      # Shell-local epoch must be explicitly exported to the formatter by the helper.
      export -n SOURCE_DATE_EPOCH
      SOURCE_DATE_EPOCH=1700000000
      export E2FSPROGS_FAKE_TIME=1900000000
      status=0
      (
        if [[ "$producer" == x86 ]]; then
          populate_x86_slot "$scratch/disk" "$scratch/tree" 2 rootfs_a
        else
          SLOT_IMAGE_LABEL=rootfs_a make_slot_image "$scratch/tree" "$scratch/disk"
        fi
      ) >"$scratch/output" 2>&1 || status=$?
      if [[ "$FORMAT_VERSION" == 1.47.0 ]]; then
        if (( status == 0 )) || [[ -f "$FORMAT_LOG" ]] || ! grep -q '1.47.1' "$scratch/output"; then
          echo "FAIL $producer $POPULATION_PATH: old formatter was not rejected before population"
          failed=1
        else
          echo "PASS $producer $POPULATION_PATH rejects $FORMAT_VERSION"
        fi
      elif (( status != 0 )) || [[ ! -f "$VERSION_LOG" ]] ||
        ! grep -q '^1700000000|1700000000|-q -L rootfs_a -U .* -E hash_seed=.* -d ' "$FORMAT_LOG"; then
        echo "FAIL $producer $POPULATION_PATH: supported formatter did not receive the gate, epoch, clock and identity"
        cat "$scratch/output"
        failed=1
      else
        echo "PASS $producer $POPULATION_PATH $FORMAT_VERSION"
      fi
    done
  done
done
# Verify the native x86 wrapper with real ext4 bytes as well as the command seam.
if (
  export PATH="$host_path"
  slot_require_timestamp_clamping >/dev/null 2>&1
); then
  (
    export PATH="$host_path"
    unset -f truncate dd tar stat
    # x86 slots come from the shared producer (upstream #275); a 33 MiB slot keeps it small.
    ceralive_rootfs_mb() { echo 33; }
    export SOURCE_DATE_EPOCH=1700000000
    printf 'sample\n' > "$scratch/tree/hostname" || exit 1
    for build in first second; do
      if [[ "$build" == first ]]; then atime=1800000000; else atime=1900000000; fi
      touch -a -d "@$atime" "$scratch/tree/hostname" || exit 1
      E2FSPROGS_FAKE_TIME="$atime" SLOT_IMAGE_LABEL=rootfs_a make_slot_image "$scratch/tree" "$scratch/$build.img" || exit 1
    done
    [[ "$(stat -c %s "$scratch/first.img")" == 34603008 ]] || exit 1
    [[ "$(stat -c %s "$scratch/second.img")" == 34603008 ]] || exit 1
    cmp "$scratch/first.img" "$scratch/second.img" || exit 1
    echo 'PASS real x86 population: complete images match across access times and clocks'
  ) || failed=1
else
  echo 'SKIP real x86 comparison: supported ext4 formatter unavailable'
fi
exit "$failed"
