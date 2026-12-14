#!/usr/bin/env bats
#
# The Wi-Fi roaming coordinator's counter connection
# (mkosi/runtime/ceralive-roaming-counter.nmconnection): an address-less
# dummy-device profile NetworkManager activates at boot. These cases pin its
# settings, check libnm accepts it as written, and check where and how the image
# installs it: NetworkManager's /usr/lib profile directory, root-owned, 0600.

ROOT="${BATS_TEST_DIRNAME}/.."
PROFILE="${ROOT}/mkosi/runtime/ceralive-roaming-counter.nmconnection"
PROFILE_NAME=ceralive-roaming-counter.nmconnection
NETWORKING="${ROOT}/mkosi/customize/postinst.d/networking.sh"

@test "roaming counter: the keyfile holds exactly the reviewed settings" {
  [ -f "${PROFILE}" ]
  run grep -v -e '^#' -e '^[[:space:]]*$' "${PROFILE}"
  [ "$status" -eq 0 ]
  expected=(
    '[connection]'
    'id=ceralive-roaming-counter'
    'uuid=6d9b98f2-d62e-4057-a30b-e268bf371ea0'
    'type=dummy'
    'interface-name=roam-counter'
    'autoconnect=true'
    '[ipv4]'
    'method=disabled'
    '[ipv6]'
    'method=disabled'
  )
  [ "${#lines[@]}" -eq "${#expected[@]}" ]
  for i in "${!expected[@]}"; do
    [ "${lines[$i]}" = "${expected[$i]}" ] || { echo "line $i: ${lines[$i]}"; return 1; }
  done
}

@test "roaming counter: the interface name is a valid netdev name outside every uplink class" {
  name="$(sed -n 's/^interface-name=//p' "${PROFILE}")"
  [ -n "${name}" ]
  # IFNAMSIZ: at most 15 characters.
  [ "${#name}" -le 15 ]
  # Not a name the image or CeraUI treats as an uplink, a radio or a modem: the
  # ingest firewall's WAN classes, the .link roles and the Wi-Fi/modem prefixes.
  for glob in 'usb*' 'enx*' 'ww*' 'ppp*' 'eth*' 'wl*' 'en*' 'clap-*' 'docker*' 'tailscale*'; do
    # shellcheck disable=SC2053  # the glob is meant to match
    [[ "${name}" != ${glob} ]] || { echo "matches ${glob}"; return 1; }
  done
}

@test "roaming counter: the setup portal ignores the profile's interface name by default" {
  # ceralive-provision.sh leaves this device out when it reads NetworkManager's
  # "limited" state; its default must name the device the keyfile creates.
  name="$(sed -n 's/^interface-name=//p' "${PROFILE}")"
  [ -n "${name}" ]
  grep -qF "COUNTER_IFACE=\"\${CERALIVE_ROAMING_COUNTER_IFACE:-${name}}\"" \
    "${ROOT}/mkosi/runtime/ceralive-provision.sh"
}

@test "roaming counter: libnm accepts the keyfile and normalizes it to the same settings" {
  command -v nmcli >/dev/null 2>&1 || skip "no nmcli"
  nmcli --offline --help >/dev/null 2>&1 || skip "nmcli has no --offline mode"
  # Modifying a property to its current value makes libnm parse, verify and
  # normalize the whole connection and print the keyfile it would write.
  run nmcli --offline connection modify connection.autoconnect yes <"${PROFILE}"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *$'\nid=ceralive-roaming-counter\n'* ]]
  [[ "$output" == *$'\nuuid=6d9b98f2-d62e-4057-a30b-e268bf371ea0\n'* ]]
  [[ "$output" == *$'\ntype=dummy\n'* ]]
  [[ "$output" == *$'\ninterface-name=roam-counter\n'* ]]
  [[ "$output" == *$'[ipv4]\nmethod=disabled\n'* ]]
  [[ "$output" == *$'[ipv6]\nmethod=disabled\n'* ]]
  # Autoconnect is the default, so libnm omits it; it must not come back off.
  [[ "$output" != *'autoconnect=false'* ]]
  # No address, gateway, route or DNS server anywhere.
  if grep -E '^(address|gateway|route|dns)[0-9]*=' <<<"$output"; then
    return 1
  fi
}

@test "roaming counter: installed by both runtime writers and listed in the drift gate" {
  grep -Eq '^[[:space:]]+setup_roaming_counter_connection([[:space:]]|$)' \
    "${ROOT}/mkosi/mkosi.images/runtime/mkosi.postinst.chroot"
  grep -Eq '^[[:space:]]+setup_roaming_counter_connection([[:space:]]|$)' \
    "${ROOT}/mkosi/customize/services.sh"
  grep -Eq '(^|[[:space:]])setup_roaming_counter_connection([[:space:]]|$)' \
    "${ROOT}/ci/postinst-drift-check.sh"
}

@test "roaming counter: setup installs the keyfile root-owned with mode 0600" {
  unshare --user --map-root-user true 2>/dev/null || skip "no unprivileged user namespaces"
  dest="${BATS_TEST_TMPDIR}/usr/lib/NetworkManager/system-connections"
  # Inside a user namespace mapping the caller to uid 0, `install -o 0 -g 0`
  # succeeds as it does in the image chroot, and stat reads the owner back as 0.
  run unshare --user --map-root-user env \
    CERALIVE_RUNTIME_SRC="${ROOT}/mkosi/runtime" CERALIVE_NM_LIB_CONN_DIR="${dest}" \
    bash -c 'source "$1"; setup_roaming_counter_connection && stat -c "%u:%g %a" "$2/$3" "$2"' \
    _ "${NETWORKING}" "${dest}" "${PROFILE_NAME}"
  echo "$output"
  [ "$status" -eq 0 ]
  [ "${lines[-2]}" = "0:0 600" ]
  [ "${lines[-1]}" = "0:0 755" ]
  cmp "${PROFILE}" "${dest}/${PROFILE_NAME}"
}

@test "roaming counter: the default target is NetworkManager's /usr/lib profile directory" {
  # Not /etc/NetworkManager/system-connections: setup_data_persistence binds the
  # /data store over it at boot, which would hide an image-shipped profile.
  grep -q 'CERALIVE_NM_LIB_CONN_DIR:-/usr/lib/NetworkManager/system-connections}' "${NETWORKING}"
  # The owner is set explicitly rather than inherited from whoever runs the
  # chroot; the namespace case above cannot tell the two apart.
  grep -q 'install -m 0600 -o 0 -g 0 "${src}/ceralive-roaming-counter.nmconnection"' "${NETWORKING}"
}

@test "roaming counter: missing runtime source fails the build without writing anything" {
  dest="${BATS_TEST_TMPDIR}/nm-fail"
  run env CERALIVE_RUNTIME_SRC="${BATS_TEST_TMPDIR}/empty-src" CERALIVE_NM_LIB_CONN_DIR="${dest}" \
    bash -c 'source "$1"; setup_roaming_counter_connection' _ "${NETWORKING}"
  [ "$status" -ne 0 ]
  [[ "$output" == *"roaming counter profile not found"* ]]
  [ ! -e "${dest}" ]
}
