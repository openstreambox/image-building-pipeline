#!/usr/bin/env bats
#
# Wi-Fi power saving is off by default on the box's client radios.
#
# STATIC CONTRACT ONLY: this reads the NetworkManager drop-in that
# configure_networking writes. Whether a driver then keeps power saving off
# (`iw dev <if> get power_save`) can only be checked on a board.

bats_require_minimum_version 1.5.0

setup() {
  TESTS_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  NETWORKING="$TESTS_DIR/../mkosi/customize/postinst.d/networking.sh"
  CONF="$BATS_TEST_TMPDIR/ceralive.conf"
  # The heredoc body: what lands in /etc/NetworkManager/conf.d/ceralive.conf.
  sed -n '/cat >\/etc\/NetworkManager\/conf.d\/ceralive.conf/,/^EOF$/p' "$NETWORKING" \
    | sed '1d;$d' >"$CONF"
}

# Settings of one section, comments and blank lines dropped.
section() {
  awk -v want="[$1]" '/^\[/ { inside = ($0 == want); next } inside && !/^(#|$)/' "$CONF"
}

@test "wifi powersave: off for every Wi-Fi device, and for nothing else" {
  [ "$(section connection-wifi-powersave)" = "match-device=type:wifi
wifi.powersave=2" ]
}

@test "wifi powersave: set in exactly one place" {
  [ "$(grep -cE '^[[:space:]]*wifi\.powersave[[:space:]]*=' "$CONF")" -eq 1 ]
}

@test "wifi powersave: the wired link-local default keeps its own section" {
  [ "$(section connection-eth0-llv4)" = "match-device=interface-name:eth0
ipv4.link-local=3" ]
}
