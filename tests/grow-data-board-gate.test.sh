#!/usr/bin/env bash
# Which boards install first-boot /data growth, whether the Orange Pi 5 Plus
# factory layout passes the growth validator and grows to the full card, and
# whether its 8 GB single-slot fallback is kept as built while A/B is not.
# Renders the real installer into a private tree; no host filesystem is modified.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

python3 - mkosi/customize/postinst.d/persistence.sh "$work/render.sh" <<'PY'
from pathlib import Path
import re, sys
text=Path(sys.argv[1]).read_text().split('setup_data_persistence() {',1)[1]
text, boundary, _=text.partition('\n  mkdir -p /usr/local/sbin')
assert boundary, 'persistence installer boundary missing'
lines=[]
heredoc=None
for line in text.splitlines():
    if heredoc:
        lines.append(line)
        if line == heredoc:
            heredoc=None
        continue
    match=re.search(r"<<['\"]?(\w+)",line)
    line=line.replace('/etc/', '${S}/etc/').replace('/usr/', '${S}/usr/')
    line=line.replace('mkdir -p "${data_root}"', 'mkdir -p "${S}${data_root}"')
    line=line.replace('install_bounded_apt_metadata /', 'install_bounded_apt_metadata "${S}"')
    lines.append(line)
    if match:
        heredoc=match[1]
Path(sys.argv[2]).write_text('setup_data_persistence() {\n'+'\n'.join(lines)+'\n}\nsetup_data_persistence\n')
PY

render() {
  local board="$1"
  S="$work/root-$board"
  mkdir -p "$S/etc"
  (
    # shellcheck source=mkosi/customize/postinst.d/persistence.sh
    source mkosi/customize/postinst.d/persistence.sh
    export S BOARD_ID="$board" CERALIVE_RUNTIME_SRC="$PWD/mkosi/runtime"
    # shellcheck disable=SC2329 # called by the rendered installer
    log() { :; }
    # shellcheck disable=SC2329
    resolve_partlabel() { printf '%s\n' data; }
    # shellcheck source=/dev/null
    source "$work/render.sh"
  )
}

fsck_unit=$(systemd-escape --path --template=systemd-fsck@.service /dev/disk/by-partlabel/data)
for board in rock-5b-plus orange-pi-5-plus x86-minipc; do
  render "$board"
  S="$work/root-$board"
  growth=(
    "etc/systemd/system/ceralive-grow-data.service"
    "etc/systemd/system/local-fs-pre.target.wants/ceralive-grow-data.service"
    "etc/systemd/system/${fsck_unit}.d/data-growth.conf"
    "usr/libexec/ceralive/ceralive-grow-data"
    "usr/libexec/ceralive/ceralive-data-capacity-lib.sh"
  )
  readiness=(
    "etc/systemd/system/ceralive-data-ready.service"
    "usr/libexec/ceralive/ceralive-data-ready"
    "etc/systemd/system/rauc.service.d/data-ready.conf"
    "etc/apt/apt.conf.d/82bounded-metadata"
  )
  fstab=$(grep -E '[[:space:]]/data[[:space:]]' "$S/etc/fstab")
  case "$board" in
    rock-5b-plus|orange-pi-5-plus)
      for f in "${growth[@]}"; do [[ -e "$S/$f" ]] || fail "$board lacks $f"; done
      [[ "$fstab" == *x-systemd.growfs,x-systemd.after=ceralive-grow-data.service,x-systemd.requires=ceralive-grow-data.service* ]] \
        || fail "$board /data mount is not ordered after partition growth"
      grep -Fxq 'ExecStart=/usr/libexec/ceralive/ceralive-grow-data data' "$S/etc/systemd/system/ceralive-grow-data.service" \
        || fail "$board growth unit targets the wrong label"
      # The installed helper must find its sourced library beside it.
      # shellcheck disable=SC2016 # literal source line
      grep -Fq 'source "$(dirname "${BASH_SOURCE[0]}")/ceralive-data-capacity-lib.sh"' "$S/usr/libexec/ceralive/ceralive-grow-data" \
        || fail "$board growth helper no longer sources its library from its own directory"
      keep="$S/etc/systemd/system/ceralive-grow-data.service.d/small-single-slot.conf"
      if [[ "$board" == orange-pi-5-plus ]]; then
        grep -Fxq 'Environment=CERALIVE_GROW_DATA_SMALL_SINGLE_SLOT=keep' "$keep" \
          || fail 'Orange Pi growth unit does not keep its small single-slot fallback'
      else
        [[ ! -e "$keep" ]] || fail "$board keeps small single-slot cards"
        ! grep -q '^Environment=' "$S/etc/systemd/system/ceralive-grow-data.service" || fail "$board growth unit gained an environment"
      fi
      ;;
    *)
      for f in "${growth[@]}"; do [[ ! -e "$S/$f" ]] || fail "$board installs $f"; done
      [[ "$fstab" != *ceralive-grow-data* ]] || fail "$board /data mount depends on partition growth"
      ;;
  esac
  for f in "${readiness[@]}"; do
    if [[ "$board" == rock-5b-plus ]]; then
      [[ -e "$S/$f" ]] || fail "$board lacks $f"
    else
      [[ ! -e "$S/$f" ]] || fail "$board installs ROCK-only $f"
    fi
  done
done

# The Orange Pi factory layout must pass the growth validator unchanged, and an
# offline grow onto a 64 GB card must keep p1-p3 and end with a valid backup GPT.
bash lib/assemble-disk.sh build --board orange-pi-5-plus --output "$work/disk" --no-format >"$work/assemble.log" 2>&1 \
  || { cat "$work/assemble.log" >&2; fail 'Orange Pi factory assembly failed'; }
# shellcheck source=mkosi/runtime/ceralive-grow-data.sh
source mkosi/runtime/ceralive-grow-data.sh
mkdir "$work/defs"
: >"$work/table"
for n in 1 2 3 4; do
  info=$(sgdisk -i "$n" "$work/disk")
  label=$(sed -n "s/Partition name: '\(.*\)'/\1/p" <<<"$info")
  type=$(sed -n 's/Partition GUID code: \([^ ]*\).*/\1/p' <<<"$info")
  sectors=$(awk '/Partition size:/{print $3}' <<<"$info")
  first=$(awk '/First sector:/{print $3}' <<<"$info")
  printf 'part %s %s %s %s %s\n' "$label" "$type" "$((sectors * 512))" "$n" "$first" >>"$work/table"
  if (( n < 4 )); then printf '%s\n' "$info" >"$work/before$n"; fi
done
grow_data_definitions "$work/defs" data <"$work/table" || fail 'Orange Pi factory layout refused by the growth validator'
factory_bytes=$(stat -c %s "$work/disk")
(( factory_bytes >= CERALIVE_MIN_MEDIA_BYTES )) || fail 'Orange Pi factory image is below the growth media floor'
card=64000000000
truncate -s "$card" "$work/disk"
systemd-repart --offline=yes --definitions="$work/defs" --empty=refuse --dry-run=no --discard=no "$work/disk" >/dev/null 2>&1 \
  || fail 'offline growth failed'
for n in 1 2 3; do sgdisk -i "$n" "$work/disk" >"$work/after$n"; cmp -s "$work/before$n" "$work/after$n" || fail "partition $n changed"; done
sgdisk -v "$work/disk" | grep -q 'No problems found' || { sgdisk -v "$work/disk" >&2; fail 'GPT not clean after growth'; }
last=$(sgdisk -i 4 "$work/disk" | awk '/Last sector:/{print $3}')
# Data ends within the 1 MiB alignment grain before the backup GPT.
(( last * 512 >= card - 2 * 1048576 )) || fail "data ends at sector $last, short of the card"

# partition_table <image> <count>: the lsblk inventory rows the helper reads.
partition_table() {
  local n info
  for (( n = 1; n <= $2; n++ )); do
    info=$(sgdisk -i "$n" "$1")
    printf 'part %s %s %s %s %s\n' "$(sed -n "s/Partition name: '\(.*\)'/\1/p" <<<"$info")" \
      "$(sed -n 's/Partition GUID code: \([^ ]*\).*/\1/p' <<<"$info")" \
      "$(( $(awk '/Partition size:/{print $3}' <<<"$info") * 512 ))" "$n" "$(awk '/First sector:/{print $3}' <<<"$info")"
  done
}
# keep_check <table>: the helper's below-minimum decision for one inventory.
keep_check() {
  (
    export CERALIVE_GROW_DATA_SMALL_SINGLE_SLOT=keep
    # shellcheck disable=SC2329 # replaces the device queries
    lsblk() { if [[ "$*" == "-dnro RO /dev/mockdisk0" ]]; then echo 0; else cat "$inventory"; fi; }
    # shellcheck disable=SC2329
    mktemp() { command mktemp -d "$work/run.XXXXXX"; }
    inventory="$1"
    grow_data_keep_small_single_slot /dev/mockdisk0 data 2>/dev/null
  )
}
# The contract's 8 GB single-slot medium is below the A/B minimum: kept as built.
bash lib/assemble-disk.sh build --board orange-pi-5-plus --output "$work/single" --total-mb 7400 --single-slot --no-format \
  >"$work/assemble-single.log" 2>&1 || { cat "$work/assemble-single.log" >&2; fail 'Orange Pi single-slot assembly failed'; }
(( $(stat -c %s "$work/single") < CERALIVE_MIN_MEDIA_BYTES )) || fail 'single-slot reference medium is not below the media minimum'
partition_table "$work/single" 3 >"$work/single-table"
[[ "$(awk '{print $2}' "$work/single-table" | tr '\n' ' ')" == 'boot rootfs_a data ' ]] || fail 'single-slot layout is not boot, rootfs_a, data'
keep_check "$work/single-table" || fail 'small single-slot card is not kept as built'
# The A/B factory layout below the minimum is not single-slot and stays refused.
keep_check "$work/table" && fail 'small A/B card was kept instead of refused'
[[ -z "$(find "$work" -maxdepth 1 -name 'run.*' -print)" ]] || fail 'keep check left its definitions behind'
echo 'growth installs on both RK3588 boards, readiness stays ROCK-only, Orange Pi layout grows to the card, its small single-slot fallback is kept'
