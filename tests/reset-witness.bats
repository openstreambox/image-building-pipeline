#!/usr/bin/env bats
# PMIC reset witness: decodes RK806 ON_SOURCE/OFF_SOURCE/SYS_CFG3 from the
# regmap debugfs dump, logs one line per boot and keeps a bounded file on /data.
# Fixture sysfs/debugfs trees only; no hardware is read.
setup() {
  REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  WITNESS="$REPO/mkosi/runtime/ceralive-reset-witness.sh"
  T="$BATS_TEST_TMPDIR"
  export CERALIVE_RESET_WITNESS_SPI="$T/spi"
  export CERALIVE_RESET_WITNESS_REGMAP="$T/regmap"
  export CERALIVE_RESET_WITNESS_DATA="$T/data"
  export CERALIVE_RESET_WITNESS_BOOT_ID="$T/boot_id"
  export CERALIVE_RESET_WITNESS_WAIT=0
  mkdir -p "$T/data" "$T/bin"
  printf '0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0\n' > "$T/boot_id"
  # /data counts as mounted unless a test says otherwise.
  printf '#!/bin/sh\nexit "${FAKE_MOUNTPOINT:-0}"\n' > "$T/bin/mountpoint"
  chmod +x "$T/bin/mountpoint"
  export PATH="$T/bin:$PATH"
  LOG="$T/data/ceralive/reset-witness.log"
}

# pmic <dev> [master]: an SPI device whose of_node is an RK806.
pmic() {
  mkdir -p "$T/spi/$1/of_node"
  printf 'rockchip,rk806\0' > "$T/spi/$1/of_node/compatible"
  [ -z "${2:-}" ] || : > "$T/spi/$1/of_node/system-power-controller"
}

# regs <dev> <72> <74> <75>: a regmap debugfs dump in the kernel's format.
regs() {
  mkdir -p "$T/regmap/$1"
  { printf '70: 00\n71: 1f\n72: %s\n73: 00\n74: %s\n75: %s\n76: 00\n' "$2" "$3" "$4"
    printf 'fe: 00\nff: 00\n'; } > "$T/regmap/$1/registers"
}

@test "warm reset is decoded and logged with the raw registers" {
  pmic spi2.0 master
  regs spi2.0 00 10 00
  run bash "$WITNESS"
  [ "$status" -eq 0 ]
  [[ "$output" == *'reset witness: '*' boot_id=0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0 status=ok pmic=spi2.0 on_source=0x10 cause=warm-reset off_source=0x00 sys_cfg3=0x00 rst_fun=0:restart-pmu'* ]]
  [ "$(wc -l < "$LOG")" = 1 ]
  grep -q ' on_source=0x10 cause=warm-reset ' "$LOG"
  grep -q 'rst_fun=0:restart-pmu$' "$LOG"
}

@test "power-on, unknown sources and every reset function decode" {
  pmic spi2.0 master
  regs spi2.0 02 40 00
  run bash "$WITNESS"
  [[ "$output" == *'on_source=0x40 cause=power-on off_source=0x00 sys_cfg3=0x02 rst_fun=0:restart-pmu'* ]]
  regs spi2.0 02 22 00
  run bash "$WITNESS"
  [[ "$output" == *'on_source=0x22 cause=unknown off_source=0x00 sys_cfg3=0x02 rst_fun=0:restart-pmu'* ]]
  regs spi2.0 9f 22 05
  run bash "$WITNESS"
  [[ "$output" == *'on_source=0x22 cause=unknown off_source=0x05 sys_cfg3=0x9f rst_fun=2:reset-notify'* ]]
  regs spi2.0 C0 1A 00
  run bash "$WITNESS"
  [[ "$output" == *'on_source=0x1a cause=unknown'*'sys_cfg3=0xc0 rst_fun=3:reset-notify'* ]]
  [ "$(wc -l < "$LOG")" = 4 ]
}

@test "no cause is claimed when the reset function keeps the rails up" {
  pmic spi2.0 master
  # 42 is function 1 as read on a board; 82 and c2 are the two other functions.
  for cfg3 in 42 82 c2; do
    for on in 40 10; do
      regs spi2.0 "$cfg3" "$on" 00
      run bash "$WITNESS"
      [ "$status" -eq 0 ]
      [[ "$output" == *"status=ok pmic=spi2.0 on_source=0x$on cause=unknown off_source=0x00 sys_cfg3=0x$cfg3 rst_fun="[123]:* ]]
    done
  done
  run grep -c 'cause=unknown' "$LOG"
  [ "$output" = 6 ]
}

@test "the system power controller is chosen over another RK806" {
  pmic spi2.0
  pmic spi2.1 master
  regs spi2.0 00 40 00
  regs spi2.1 00 10 00
  run bash "$WITNESS"
  [[ "$output" == *'pmic=spi2.1 on_source=0x10'* ]]
}

@test "a board without an RK806 records nothing" {
  mkdir -p "$T/spi/spi0.0/of_node"
  printf 'jedec,spi-nor\0' > "$T/spi/spi0.0/of_node/compatible"
  run bash "$WITNESS"
  [ "$status" -eq 0 ]
  [[ "$output" == *'no RK806 PMIC'* ]]
  [ ! -e "$LOG" ]
}

@test "a missing or failed register read still logs, with a status" {
  pmic spi2.0 master
  run bash "$WITNESS"
  [ "$status" -eq 0 ]
  [[ "$output" == *'status=unavailable pmic=spi2.0 on_source=0xXX cause=unknown off_source=0xXX sys_cfg3=0xXX rst_fun=unknown'* ]]
  mkdir -p "$T/regmap/spi2.0"
  printf '72: 00\n74: XX\n75: 00\n' > "$T/regmap/spi2.0/registers"
  run bash "$WITNESS"
  [[ "$output" == *'status=unreadable pmic=spi2.0 on_source=0xXX cause=unknown off_source=0x00 sys_cfg3=0x00 rst_fun=0:restart-pmu'* ]]
  [ "$(wc -l < "$LOG")" = 2 ]
}

@test "a failed OFF_SOURCE or SYS_CFG3 read marks the sample unreadable and keeps the rest" {
  pmic spi2.0 master
  mkdir -p "$T/regmap/spi2.0"
  printf '72: 00\n74: 10\n75: XX\n' > "$T/regmap/spi2.0/registers"
  run bash "$WITNESS"
  [ "$status" -eq 0 ]
  [[ "$output" == *'status=unreadable pmic=spi2.0 on_source=0x10 cause=warm-reset off_source=0xXX sys_cfg3=0x00 rst_fun=0:restart-pmu'* ]]
  printf '72: XX\n74: 40\n75: 00\n' > "$T/regmap/spi2.0/registers"
  run bash "$WITNESS"
  [[ "$output" == *'status=unreadable pmic=spi2.0 on_source=0x40 cause=unknown off_source=0x00 sys_cfg3=0xXX rst_fun=unknown'* ]]
}

@test "nothing is written when /data is not mounted" {
  pmic spi2.0 master
  regs spi2.0 00 10 00
  FAKE_MOUNTPOINT=1 run bash "$WITNESS"
  [ "$status" -eq 0 ]
  [[ "$output" == *'on_source=0x10'* && "$output" == *'not mounted, journal only'* ]]
  [ ! -e "$T/data/ceralive" ]
}

@test "the persistent file keeps the newest 100 boots" {
  pmic spi2.0 master
  regs spi2.0 00 10 00
  for i in $(seq 1 105); do
    printf 'boot-%03d\n' "$i" > "$T/boot_id"
    bash "$WITNESS" > /dev/null
  done
  [ "$(wc -l < "$LOG")" = 100 ]
  run grep -c 'boot_id=boot-00[1-5] ' "$LOG"
  [ "$output" = 0 ]
  [ "$(head -n 1 "$LOG" | grep -o 'boot_id=[^ ]*')" = boot_id=boot-006 ]
  [ "$(tail -n 1 "$LOG" | grep -o 'boot_id=[^ ]*')" = boot_id=boot-105 ]
  [ ! -e "$LOG.tmp" ]
}

@test "a failed copy of the history keeps the old log" {
  pmic spi2.0 master
  regs spi2.0 00 10 00
  mkdir -p "${LOG%/*}"
  printf 'earlier boot 1\nearlier boot 2\n' > "$LOG"
  cp "$LOG" "$T/before"
  printf '#!/bin/sh\nexit 1\n' > "$T/bin/tail"
  chmod +x "$T/bin/tail"
  run bash "$WITNESS"
  [ "$status" -eq 0 ]
  [[ "$output" == *'on_source=0x10'* && "$output" == *'cannot write'* ]]
  cmp "$T/before" "$LOG"
  [ ! -e "$LOG.tmp" ]
}

@test "an unwritable log does not fail the unit" {
  pmic spi2.0 master
  regs spi2.0 00 10 00
  : > "$T/data/ceralive"
  run bash "$WITNESS"
  [ "$status" -eq 0 ]
  [[ "$output" == *'on_source=0x10'* ]]
}

@test "installer ships and enables the witness, and the unit verifies" {
  export CERALIVE_RUNTIME_SRC="$REPO/mkosi/runtime"
  export PSTORE_DESTROOT="$T/root"
  export CALLS="$T/calls"
  run bash -c 'source "$1/mkosi/customize/postinst.d/services.sh"; enable_service() { echo "enable $*" >> "$CALLS"; }; mask_service() { echo "mask $*" >> "$CALLS"; }; setup_reset_evidence' _ "$REPO"
  [ "$status" -eq 0 ]
  [ -x "$T/root/usr/lib/ceralive/ceralive-reset-witness" ]
  unit="$T/root/etc/systemd/system/ceralive-reset-witness.service"
  grep -qx 'ExecStart=/usr/lib/ceralive/ceralive-reset-witness' "$unit"
  grep -qx 'enable ceralive-reset-witness.service' "$CALLS"
  # Ordering only: a board whose /data failed must still get the journal line.
  grep -q '^After=.*data.mount' "$unit"
  run grep -E '^(Requires|RequiresMountsFor|BindsTo)=' "$unit"
  [ "$status" -eq 1 ]
  sed "s|/usr/lib/ceralive/ceralive-reset-witness|$WITNESS|" "$unit" > "$T/ceralive-reset-witness.service"
  SYSTEMD_UNIT_PATH="$T:/usr/lib/systemd/system" systemd-analyze --man=no verify "$T/ceralive-reset-witness.service"
}
