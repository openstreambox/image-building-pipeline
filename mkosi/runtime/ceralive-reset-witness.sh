#!/bin/bash
# Record why the board last powered on, once per boot.
#
# The RK806 PMIC latches the reason for its last power-on in ON_SOURCE (0x74)
# and for its last power-off in OFF_SOURCE (0x75). The SoC's own reset status
# and the watchdog bootstatus read 0 after every kind of reset on ROCK 5B+, so
# the PMIC is the only register witness that tells a cold power-on (0x40) from a
# warm reset (0x10). SYS_CFG3 (0x72) bits 7:6 are the PMIC's reset function: whether
# a SoC reset makes the PMIC cycle every rail (0, DRAM included) or keep them up
# (1 or 2). It decides whether RAM, and so pstore, survives a warm reset.
#
# ON_SOURCE names the cause only while that function is 0. With function 1 the
# PMIC never powers off on a warm reset and does not refresh ON_SOURCE: it still
# reads 0x40 after a reboot or a panic. The function also outlives a change to a
# kernel that does not set it, until power is removed. So the decode goes by the
# register, not by the kernel, and gives "unknown" for any other function and
# when SYS_CFG3 could not be read. The raw values are logged either way.
#
# Read path: the rk806 regmap in debugfs. It needs no extra kernel config
# (DEBUG_FS is already on), goes through the driver's own regmap lock, so it
# cannot interleave with a driver transfer on the shared SPI bus, and 0x70-0x7a
# are volatile in that regmap, so each read reaches the chip rather than a
# cached value. Write support is compiled out of regmap debugfs, so this path
# can only read. spidev would race the driver; i2c-tools does not apply because
# the RK806 sits on SPI.
#
# Output: one line to the journal and the same line appended to a small file on
# /data (only if /data is mounted), keeping the newest $keep lines. Every
# failure still exits 0 with a status in the line: a missing witness must not
# degrade the boot.
set -uo pipefail
export LC_ALL=C

spi_devices="${CERALIVE_RESET_WITNESS_SPI:-/sys/bus/spi/devices}"
regmap_root="${CERALIVE_RESET_WITNESS_REGMAP:-/sys/kernel/debug/regmap}"
data="${CERALIVE_RESET_WITNESS_DATA:-/data}"
boot_id_file="${CERALIVE_RESET_WITNESS_BOOT_ID:-/proc/sys/kernel/random/boot_id}"
wait_s="${CERALIVE_RESET_WITNESS_WAIT:-10}"
keep=100
log="${data}/ceralive/reset-witness.log"

# The RK806 that is the system power controller; a single-PMIC board has one.
find_pmic() {
  local dev first=""
  for dev in "$spi_devices"/*; do
    [[ -r "$dev/of_node/compatible" ]] || continue
    tr '\0' '\n' <"$dev/of_node/compatible" | grep -qx 'rockchip,rk806' || continue
    [[ -n "$first" ]] || first="${dev##*/}"
    if [[ -e "$dev/of_node/system-power-controller" ]]; then
      printf '%s\n' "${dev##*/}"
      return 0
    fi
  done
  [[ -n "$first" ]] && printf '%s\n' "$first"
}

# Print the two hex digits for register $1 from a regmap debugfs dump on stdin,
# or "XX" (what regmap prints for a failed read) if it is absent or unreadable.
reg_value() {
  local want="$1" addr val
  while IFS=' ' read -r addr val; do
    addr="${addr%:}"
    [[ "$addr" =~ ^[0-9a-fA-F]+$ ]] || continue
    if ((16#$addr == want)); then
      if [[ "$val" =~ ^[0-9a-fA-F]{2}$ ]]; then printf '%s\n' "${val,,}"; else printf 'XX\n'; fi
      return 0
    fi
  done
  printf 'XX\n'
}

# decode_cause <ON_SOURCE> <SYS_CFG3>
decode_cause() {
  [[ "$(decode_rst_fun "$2")" == 0:* ]] || { printf 'unknown\n'; return; }
  case "$1" in
    40) printf 'power-on\n' ;;
    10) printf 'warm-reset\n' ;;
    *) printf 'unknown\n' ;;
  esac
}

decode_rst_fun() {
  [[ "$1" =~ ^[0-9a-f]{2}$ ]] || { printf 'unknown\n'; return; }
  case $(((16#$1 >> 6) & 3)) in
    0) printf '0:restart-pmu\n' ;;
    1) printf '1:reset-registers\n' ;;
    2) printf '2:reset-notify\n' ;;
    *) printf '3:reset-notify\n' ;; # the datasheet gives 1x for reset-notify
  esac
}

boot_id="$(cat "$boot_id_file" 2>/dev/null || :)"
boot_id="${boot_id:-unknown}"
stamp="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

pmic="$(find_pmic)"
if [[ -z "$pmic" ]]; then
  echo "reset witness: no RK806 PMIC on this board, nothing to record"
  exit 0
fi

# rk806 is built in and probes before userspace, but debugfs and the regmap
# directory are only checked here, so allow a short bounded wait.
regs="$regmap_root/$pmic/registers"
for ((i = 0; i < wait_s * 2; i++)); do
  [[ -r "$regs" ]] && break
  sleep 0.5
done

status=ok
if dump="$(cat "$regs" 2>/dev/null)" && [[ -n "$dump" ]]; then
  on="$(reg_value $((0x74)) <<<"$dump")"
  off="$(reg_value $((0x75)) <<<"$dump")"
  cfg3="$(reg_value $((0x72)) <<<"$dump")"
  # regmap reports a failed read per register; any XX makes the sample
  # incomplete, but the fields that did read are still logged.
  [[ "$on" != XX && "$off" != XX && "$cfg3" != XX ]] || status=unreadable
else
  status=unavailable on=XX off=XX cfg3=XX
fi

line="$stamp boot_id=$boot_id status=$status pmic=$pmic on_source=0x$on cause=$(decode_cause "$on" "$cfg3")"
line+=" off_source=0x$off sys_cfg3=0x$cfg3 rst_fun=$(decode_rst_fun "$cfg3")"
echo "reset witness: $line"

if ! mountpoint -q "$data"; then
  echo "reset witness: $data is not mounted, journal only"
  exit 0
fi
# Replace the log only once the kept history has been copied in full: a failed
# read of an existing log must not shrink it to this one boot. A missing log is
# the first boot and starts empty.
write_log() {
  mkdir -p "${log%/*}" || return 1
  {
    if [[ -e "$log" ]]; then
      tail -n $((keep - 1)) -- "$log" || return 1
    fi
    printf '%s\n' "$line"
  } >"$log.tmp" || return 1
  mv -f "$log.tmp" "$log"
}
if ! write_log; then
  rm -f "$log.tmp"
  echo "reset witness: cannot write $log" >&2
fi
exit 0
