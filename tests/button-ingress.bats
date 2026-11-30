#!/usr/bin/env bats
setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  DROPIN="$ROOT/mkosi/runtime/button-ingress/50-button-ingress.conf"
  TMPFILES="$ROOT/mkosi/runtime/pipewire/ceralive-hdmirx-audio-watch.tmpfiles.conf"
}

teardown() {
  if [ -n "${REAL_CLEANUP+x}" ]; then
    local name="${REAL_CLEANUP[0]}" udir="${REAL_CLEANUP[1]}"
    systemctl --user stop "$name.service" >/dev/null 2>&1 || true
    systemctl --user reset-failed "$name.service" >/dev/null 2>&1 || true
    rm -rf "$udir/$name.service" "$udir/$name.service.d" "${REAL_CLEANUP[2]}" "${REAL_CLEANUP[3]}"
    systemctl --user daemon-reload || true
  fi
}

user_manager_ok() {
  command -v systemctl >/dev/null || return 1
  [ -n "${XDG_RUNTIME_DIR:-}" ] && [ -d "$XDG_RUNTIME_DIR" ] || return 1
  local state
  state="$(systemctl --user is-system-running 2>/dev/null)"
  case "$state" in running|degraded) return 0 ;; *) return 1 ;; esac
}

# The runtime directory lines of CeraUI's packaged deployment/ceralive.service.
# CERALIVE_CERAUI_UNIT=<path> checks a real packaged unit instead.
packaged_runtime_lines() {
  if [ -n "${CERALIVE_CERAUI_UNIT:-}" ]; then
    grep -E '^RuntimeDirectory' "$CERALIVE_CERAUI_UNIT"
  else
    printf '%s\n' RuntimeDirectory=ceralive RuntimeDirectoryMode=0700 RuntimeDirectoryPreserve=yes
  fi
}
@test "button ingress: interface identity, hostile metadata, device bind and session scope" {
  run python3 "$ROOT/tests/button-ingress-contract.py"
  [ "$status" -eq 0 ]
}
@test "button ingress: installer stages front door and fences backend fallback ports" {
  run bash -e -c '
    source "$1/mkosi/customize/postinst-lib.sh"
    log() { :; }; mask_service() { [[ "$1" == nginx.service ]]; }
    enable_service() { [[ "$1" == ceralive-button-ingress.service ]]; }
    export CERALIVE_RUNTIME_SRC="$1/mkosi/runtime" BUTTON_INGRESS_ROOT="$2"
    setup_button_ingress
    test -f "$2/usr/local/lib/ceralive-button-ingress/ingress.py"
    grep -q "Environment=PORT=18080" "$2/etc/systemd/system/ceralive.service.d/50-button-ingress.conf"
    grep -q "SocketBindDeny=ipv6:tcp:80" "$2/etc/systemd/system/ceralive.service.d/50-button-ingress.conf"
    grep -q "CapabilityBoundingSet=CAP_NET_RAW CAP_NET_BIND_SERVICE" "$2/etc/systemd/system/ceralive-button-ingress.service"
    grep -q "iifname != \"lo\" tcp dport 18080 drop" "$2/usr/local/lib/ceralive-button-ingress/backend.nft"
  ' _ "$ROOT" "$BATS_TEST_TMPDIR/root"
  [ "$status" -eq 0 ]
  grep -q 'setup_button_ingress' "$ROOT/mkosi/customize/services.sh"
  grep -q 'setup_button_ingress' "$ROOT/mkosi/mkosi.images/runtime/mkosi.postinst.chroot"
}
@test "button ingress: real kernel device binding in isolated namespaces" {
  if ! sudo -n unshare -n true 2>/dev/null; then
    [ "${CERALIVE_RUN_BUTTON_NETNS:-skip}" != required ] || return 1
    skip "passwordless isolated network namespaces unavailable"
  fi
  run sudo -n unshare -n python3 "$ROOT/tests/button-ingress-kernel.py"
  [ "$status" -eq 0 ]
}
@test "button ingress: the backend drop-in manages only its private socket directory" {
  run grep -E '^RuntimeDirectory' "$DROPIN"
  [ "$status" -eq 0 ]
  # The empty assignment drops the packaged unit's shared /run/ceralive from the
  # list, so the unit-wide 0700 reaches only the socket directory.
  [ "$output" = $'RuntimeDirectory=\nRuntimeDirectory=ceralive-button-ingress\nRuntimeDirectoryMode=0700' ]
  # The socket cleanup refuses any other socket directory mode.
  grep -q 'S_IMODE(info.st_mode) != 0o700' "$ROOT/mkosi/runtime/button-ingress/cleanup.py"
  # Without the unit, boot tmpfiles is what creates the shared parent, traversable.
  grep -qx 'd /run/ceralive 0755 root root -' "$TMPFILES"
  grep -q '"${src}/ceralive-hdmirx-audio-watch.tmpfiles.conf"' "$ROOT/mkosi/customize/postinst.d/services.sh"
}

@test "button ingress: a real systemd manager keeps the shared runtime directory at the boot mode" {
  user_manager_ok || skip "no systemd user manager"
  local name="ceralive-rtdir-test-$$-$RANDOM"
  local udir="$XDG_RUNTIME_DIR/systemd/user"
  local shared="$XDG_RUNTIME_DIR/$name" private="$XDG_RUNTIME_DIR/$name-button-ingress"
  REAL_CLEANUP=("$name" "$udir" "$shared" "$private")
  mkdir -p "$udir/$name.service.d"

  local packaged boot_mode
  packaged="$(packaged_runtime_lines)"
  # The case this guards: the packaged unit manages the shared directory itself.
  grep -qE '^RuntimeDirectory=(.* )?ceralive( |$)' <<<"$packaged"
  boot_mode="$(awk '$1 == "d" && $2 == "/run/ceralive" { print $3 }' "$TMPFILES")"
  [ "$boot_mode" = 0755 ]

  # The packaged runtime lines renamed into this manager's runtime directory. The
  # process writes what CeraUI keeps there: a child directory, a marker and the
  # ingress socket path.
  write_unit() { # [preserve]
    {
      echo '[Service]'
      echo 'Type=oneshot'
      echo 'RemainAfterExit=yes'
      sed -E "/^RuntimeDirectory=/{s#([= ])ceralive(/| |\$)#\1$name\2#g;s#([= ])ceralive(/| |\$)#\1$name\2#g}" <<<"$packaged" |
        sed -E "${1:+s#^RuntimeDirectoryPreserve=.*#RuntimeDirectoryPreserve=$1#}"
      echo "ExecStart=/bin/sh -c 'mkdir -p $shared/os-stage && date +%%s%%N >$shared/streaming && : >$private/rpc.sock'"
    } >"$udir/$name.service"
  }
  write_dropin() { # [filter]
    { echo '[Service]'; grep -E '^RuntimeDirectory' "$DROPIN" | grep -vx "${1:-}" | sed "s#ceralive-button-ingress#$name-button-ingress#"; } \
      >"$udir/$name.service.d/50-button-ingress.conf"
  }
  boot() {
    systemctl --user stop "$name.service" >/dev/null 2>&1 || true
    rm -rf "$shared" "$private"
    install -d -m "$boot_mode" "$shared"
    systemctl --user daemon-reload
  }
  start() { systemctl --user start "$name.service"; }
  modes() { printf '%s %s\n' "$(stat -c %a "$shared")" "$(stat -c %a "$private")"; }

  # Non-vacuity: without the reset the unit-wide 0700 reaches the shared directory.
  write_unit
  write_dropin 'RuntimeDirectory='
  boot
  start
  [ "$(modes)" = '700 700' ]

  write_dropin
  boot
  [ "$(systemctl --user show -p RuntimeDirectory --value "$name.service")" = "$name-button-ingress" ]
  start
  [ "$(modes)" = '755 700' ]
  [ -d "$shared/os-stage" ] && [ -s "$shared/streaming" ] && [ -e "$private/rpc.sock" ]
  local first; first="$(cat "$shared/streaming")"
  systemctl --user restart "$name.service"
  [ "$(modes)" = '755 700' ]
  [ "$(cat "$shared/streaming")" != "$first" ]
  systemctl --user stop "$name.service"
  [ "$(stat -c %a "$shared")" = 755 ] && [ -d "$shared/os-stage" ]
  start
  [ "$(modes)" = '755 700' ]

  # The shared directory no longer depends on the preserve setting; the socket
  # directory follows it and comes back 0700.
  write_unit no
  boot
  start
  systemctl --user stop "$name.service"
  [ "$(stat -c %a "$shared")" = 755 ] && [ -d "$shared/os-stage" ] && [ -s "$shared/streaming" ]
  [ ! -e "$private" ]
  start
  [ "$(modes)" = '755 700' ]
}
