#!/usr/bin/env bats
#
# A phone or camera on the hotspot keeps its address when the box's clock jumps.
#
# STATIC CONTRACT ONLY: this reads the dnsmasq option file that
# configure_networking writes for NetworkManager's shared connections. What a
# client sees after a clock jump can only be checked with a running server.

bats_require_minimum_version 1.5.0

setup() {
  TESTS_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  NETWORKING="$TESTS_DIR/../mkosi/customize/postinst.d/networking.sh"
  PORTAL="$TESTS_DIR/../mkosi/runtime/ceralive-provision.sh"
}

@test "shared DHCP: the server confirms an address whose lease it no longer knows" {
  # The heredoc body: what lands in the folder NetworkManager hands to the
  # dnsmasq of every shared connection.
  local body
  body="$(sed -n '/cat >\/etc\/NetworkManager\/dnsmasq-shared.d\/ceralive-dhcp.conf/,/^EOF$/p' "$NETWORKING" \
    | sed '1d;$d')"
  [ "$body" = "dhcp-authoritative" ]
}

@test "shared DHCP: the setup portal removes only its own option file" {
  grep -qF 'DNS_CAPTURE_FILE="${DNS_CAPTURE_DIR}/ceralive-portal.conf"' "$PORTAL"
  grep -qF 'remove_dns_capture() { rm -f "${DNS_CAPTURE_FILE}"; }' "$PORTAL"
}
