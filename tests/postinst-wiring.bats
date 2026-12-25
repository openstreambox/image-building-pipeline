#!/usr/bin/env bats
bats_require_minimum_version 1.5.0
#
# postinst-wiring.bats — postinst wiring contracts — the dual-track drift gate, the
# first-boot captive portal, PASETO device-token provisioning and key encodings,
# avahi restart hardening, service boot ordering, and the ModemManager closure
# with its fail-closed modem_ports udev generator.
#
# Split out of the former tests/manifest.bats with the cases moved VERBATIM;
# the shared setup and every fixture helper live in manifest-helpers.bash.
#
# Run:  run-tests              (CI entrypoint)
#   or: bats tests/postinst-wiring.bats

load manifest-helpers

# ===========================================================================
# 8. postinst dual-track drift gate (Task 6) — the consolidated runtime-config
#    logic lives ONCE in customize/postinst-lib.sh, sourced by both the runtime
#    executor (mkosi.postinst.chroot) and the customize modules. The gate fails if
#    that single-source property breaks (a function re-inlined, a track no longer
#    sourcing the lib, the §6 SRTLA payloads diverging, or postinst regrowing past
#    its ceiling). Pure static analysis — no chroot/build — so it fits this suite.
# ===========================================================================

@test "postinst drift: clean tree has no dual-track drift (single source of truth)" {
  serialize working-tree   # never read the tree while a sibling test mutates it
  run bash "$PIPELINE_DIR/ci/postinst-drift-check.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"RESULT: no drift"* ]]
  [[ "$output" != *"FAIL"* ]]
}

@test "postinst drift: gate CATCHES a re-inlined consolidated function (non-vacuity)" {
  serialize working-tree   # mutates a tracked file then restores; exclusive
  local postinst="$PIPELINE_DIR/mkosi/mkosi.images/runtime/mkosi.postinst.chroot"
  local backup="$BATS_TEST_TMPDIR/postinst.bak"
  cp "$postinst" "$backup"
  # Re-introduce the exact dual-track hazard the consolidation removed: an inline
  # twin of a consolidated function in the runtime executor.
  printf '\nsetup_data_persistence() { log "re-inlined twin (drift)"; }\n' >> "$postinst"
  run bash "$PIPELINE_DIR/ci/postinst-drift-check.sh"
  cp "$backup" "$postinst"          # ALWAYS restore, pass or fail
  [ "$status" -ne 0 ]
  [[ "$output" == *"RE-INLINED"* ]]
  [[ "$output" == *"setup_data_persistence"* ]]
}

@test "postinst drift: retired SRTLA source-policy routing is absent" {
  run bash "$PIPELINE_DIR/ci/postinst-drift-check.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"90-srtla-wifi-routing: absent"* ]]
  [[ "$output" == *"srtla-source-routing: absent"* ]]
  [[ "$output" == *"configure_srtla_routing: absent"* ]]
}

@test "postinst drift: gate CATCHES a resurrected SRTLA dispatcher (non-vacuity)" {
  serialize working-tree   # plants a file under mkosi/ then removes it; exclusive
  local planted="$PIPELINE_DIR/mkosi/customize/.todo38-residue-probe.sh"
  printf '#!/bin/sh\n# 90-srtla-wifi-routing\n' >"$planted"
  run bash "$PIPELINE_DIR/ci/postinst-drift-check.sh"
  rm -f "$planted"                  # ALWAYS remove, pass or fail
  [ "$status" -ne 0 ]
  [[ "$output" == *"RESURRECTED"* ]]
}

@test "postinst image version: two real writer invocations advance despite frozen SOURCE_DATE_EPOCH" {
  local src="$PIPELINE_DIR/mkosi/customize/postinst.d/tls-ssh.sh"
  local first_root="$BATS_TEST_TMPDIR/image-version-first"
  local second_root="$BATS_TEST_TMPDIR/image-version-second"
  local writer first second before after
  mkdir -p "$first_root" "$second_root"

  # Execute the actual adjacent writes from setup_ssh_firstboot, redirecting only
  # their /etc/ceralive/ destinations so this test never writes to the host.
  writer="$(awk '
    /^setup_ssh_firstboot\(\) \{/ { in_function = 1 }
    in_function && /printf .*image-build-commit$/ { copying = 1 }
    in_function && /enable_service ceralive-ssh-firstboot.service/ { exit }
    copying { print }
  ' "$src")"
  [[ "$writer" == *'image-build-commit'* && "$writer" == *'image-version'* ]]
  CERALIVE_IMAGE_BUILD_COMMIT=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  SOURCE_DATE_EPOCH=1577836800
  before="$(date -u +%Y%m%dT%H%M%SZ)"
  eval "${writer//\/etc\/ceralive\//$first_root/}"
  first="$(<"$first_root/image-version")"
  [[ "$first" =~ ^[0-9]{8}T[0-9]{6}Z$ ]]
  [ "$(wc -l <"$first_root/image-version")" -eq 1 ]
  [ "$(stat -c %a "$first_root/image-version")" = 444 ]
  [ "$(stat -c %a "$first_root/image-build-commit")" = 444 ]
  [ "$(<"$first_root/image-build-commit")" = "$CERALIVE_IMAGE_BUILD_COMMIT" ]

  sleep 2
  eval "${writer//\/etc\/ceralive\//$second_root/}"
  second="$(<"$second_root/image-version")"
  after="$(date -u +%Y%m%dT%H%M%SZ)"
  [[ "$second" =~ ^[0-9]{8}T[0-9]{6}Z$ ]]
  [ "$(wc -l <"$second_root/image-version")" -eq 1 ]
  [ "$(stat -c %a "$second_root/image-version")" = 444 ]
  [ "$(stat -c %a "$second_root/image-build-commit")" = 444 ]
  [ "$(<"$second_root/image-build-commit")" = "$CERALIVE_IMAGE_BUILD_COMMIT" ]
  [ "$first" != "$second" ]
  dpkg --compare-versions "$first" ge "$before"
  dpkg --compare-versions "$after" ge "$second"
  dpkg --compare-versions "$second" gt "$first"
  printf 'image-version first=%s second=%s SOURCE_DATE_EPOCH=%s (monotonically advancing)\n' \
    "$first" "$second" "$SOURCE_DATE_EPOCH"
}

# Lift the actual postinst writer, including its optional guard and validation.
# Only its /etc/ceralive/ destinations are redirected by the callers below.
os_release_version_writer() {
  awk '
    /^setup_ssh_firstboot\(\) \{/ { in_function = 1 }
    in_function && /printf .*image-build-commit$/ { copying = 1 }
    in_function && /enable_service ceralive-ssh-firstboot.service/ { exit }
    copying { print }
  ' "$PIPELINE_DIR/mkosi/customize/postinst.d/tls-ssh.sh"
}

@test "os-release-version: absent or empty build input creates no stamp" {
  local root="$BATS_TEST_TMPDIR/absent" empty_root="$BATS_TEST_TMPDIR/empty" writer
  mkdir -p "$root" "$empty_root"
  writer="$(os_release_version_writer)"
  [[ "$writer" == *'CERALIVE_OS_RELEASE_VERSION'* && "$writer" == *'os-release-version'* ]]
  CERALIVE_IMAGE_BUILD_COMMIT=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  unset CERALIVE_OS_RELEASE_VERSION
  eval "${writer//\/etc\/ceralive\//$root/}"
  [ ! -e "$root/os-release-version" ]
  CERALIVE_OS_RELEASE_VERSION=''
  eval "${writer//\/etc\/ceralive\//$empty_root/}"
  [ ! -e "$empty_root/os-release-version" ]
}

@test "os-release-version: CalVer creates one newline-terminated read-only line" {
  local root="$BATS_TEST_TMPDIR/valid" writer
  mkdir -p "$root"
  writer="$(os_release_version_writer)"
  [[ "$writer" == *'CERALIVE_OS_RELEASE_VERSION'* && "$writer" == *'os-release-version'* ]]
  CERALIVE_IMAGE_BUILD_COMMIT=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  CERALIVE_OS_RELEASE_VERSION=2026.10.0
  eval "${writer//\/etc\/ceralive\//$root/}"
  cmp -s "$root/os-release-version" <(printf '2026.10.0\n')
  [ "$(wc -l <"$root/os-release-version")" -eq 1 ]
  [ "$(stat -c %a "$root/os-release-version")" = 444 ]
}

@test "os-release-version: malformed CalVer dies without creating a stamp" {
  local root="$BATS_TEST_TMPDIR/invalid" writer
  mkdir -p "$root"
  writer="$(os_release_version_writer)"
  [[ "$writer" == *'CERALIVE_OS_RELEASE_VERSION'* && "$writer" == *'os-release-version'* ]]
  CERALIVE_IMAGE_BUILD_COMMIT=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  writer="${writer//\/etc\/ceralive\//$root/}"
  run env CERALIVE_IMAGE_BUILD_COMMIT="$CERALIVE_IMAGE_BUILD_COMMIT" CERALIVE_OS_RELEASE_VERSION=not-a-version \
    bash -c 'die() { printf "%s\n" "$*" >&2; exit 1; }; eval "$1"' _ "$writer"
  [ "$status" -ne 0 ]
  [[ "$output" == *'CERALIVE_OS_RELEASE_VERSION must be YYYY.MINOR.PATCH CalVer'* ]]
  [ ! -e "$root/os-release-version" ]
}

# ===========================================================================
# 8b. First-boot WiFi provisioning captive portal (Task 14).
#     The offline proof harness stubs nmcli/ip/systemctl/systemd-run and drives the
#     real ceralive-provision.sh + ceralive-portal.sh through bring-up, the GET/POST
#     captive page, the credential handoff, and the four-condition MAC6 teardown
#     (incl. wrong-passphrase retry + hard-timeout return-to-AP). Unit resolution
#     uses offline systemd verification without a radio or live manager.
# ===========================================================================

@test "provision portal: offline harness proves the 4-condition teardown + handoff" {
  run bash "$TESTS_DIR/provision-portal.test.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ALL PASS"* ]]
  # The fail() marker is "  FAIL  " (two-space framed); match that, not the word
  # "FAILURE" that legitimately appears in a scenario header.
  [[ "$output" != *"  FAIL  "* ]]
}

# ===========================================================================
# 18. PASETO device-token PUBLIC key provisioning (ADR-0006 D2 / Phase-A Task 3).
#     postinst-lib.sh::setup_paseto_public_key decodes the base64-forwarded
#     $PASETO_PUBLIC_KEY_B64 and bakes it into the CeraUI backend runtime env as an
#     ADDITIVE ceralive.service drop-in (Environment=PASETO_PUBLIC_KEY=...). CeraUI
#     reads PASETO_PUBLIC_KEY at startup (apps/backend device-token.ts
#     DEVICE_TOKEN_PUBLIC_KEY_ENV) — its PRESENCE gates real Ed25519 verification.
#     Provisioning is PUBLIC ONLY: a k4.secret / PEM private key FAILS the build and
#     no private material may appear in the baked artifact. These tests drive the
#     SHIPPED function (sourced from postinst-lib.sh) against a temp drop-in dir
#     (PASETO_DROPIN_DIR) — no image boot, UNIT scope; the offline DRY_RUN proof.
# ===========================================================================

@test "paseto provision: a PUBLIC key is baked into the ceralive.service env drop-in" {
  run_paseto_provision "$PASETO_RAW_PUB"
  [ "$status" -eq 0 ]
  [ -f "$PASETO_DROPIN" ]
  grep -q '^\[Service\]' "$PASETO_DROPIN"
  grep -q "^Environment=PASETO_PUBLIC_KEY=$PASETO_RAW_PUB\$" "$PASETO_DROPIN"
}

@test "paseto provision: NO private material in the baked drop-in (no k4.secret / PRIVATE KEY)" {
  run_paseto_provision "$PASETO_RAW_PUB"
  [ "$status" -eq 0 ]
  run grep -aq 'k4.secret' "$PASETO_DROPIN"
  [ "$status" -ne 0 ]
  run grep -aq 'PRIVATE KEY' "$PASETO_DROPIN"
  [ "$status" -ne 0 ]
}

@test "paseto provision: a k4.secret PRIVATE key is REFUSED (build fails, no drop-in)" {
  run_paseto_provision "k4.secret.ZZZZ"
  [ "$status" -ne 0 ]
  [[ "$output" == *"k4.secret"* ]]
  [ ! -f "$PASETO_DROPIN" ]
}

@test "paseto provision: PEM PRIVATE KEY material is REFUSED (build fails, no drop-in)" {
  run_paseto_provision "-----BEGIN PRIVATE KEY-----"
  [ "$status" -ne 0 ]
  [[ "$output" == *"PRIVATE KEY"* ]]
  [ ! -f "$PASETO_DROPIN" ]
}

@test "paseto provision: no key in env SKIPS provisioning (CeraUI MVP opaque-token path)" {
  run_paseto_provision ""
  [ "$status" -eq 0 ]
  [ ! -f "$PASETO_DROPIN" ]
  [[ "$output" == *"MVP opaque-token path"* ]]
}

@test "paseto provision: image contract uses the canonical public-key environment name" {
  grep -q 'PASETO_PUBLIC_KEY' "$REPO_ROOT/mkosi/mkosi.images/runtime/mkosi.postinst.chroot"
}

# ===========================================================================
# 18b. avahi-daemon restart hardening (defense-in-depth mDNS reliability) —
#      stock Debian's avahi-daemon.service ships NO Restart= directive, so ANY
#      signal/crash leaves mDNS (<hostname>.local) dead until reboot. Confirmed
#      live on real hardware: killed by SIGUSR2 (status=12/USR2), NRestarts=0.
#      setup_avahi_restart (postinst-lib.sh) bakes an ADDITIVE drop-in installed
#      from the committed standalone artifact under CERALIVE_RUNTIME_SRC (like the
#      TLS nginx drop-in). These drive the SHIPPED function against a temp drop-in
#      dir (AVAHI_DROPIN_DIR) — no image boot, UNIT scope.
# ===========================================================================

@test "avahi restart: an additive Restart=on-failure drop-in is baked for avahi-daemon.service" {
  local dir="$BATS_TEST_TMPDIR/avahi-daemon.service.d"
  rm -rf "$dir"
  run env CERALIVE_RUNTIME_SRC="$PIPELINE_DIR/mkosi/runtime" AVAHI_DROPIN_DIR="$dir" \
    bash -c "source '$POSTINST_ENTRY'; setup_avahi_restart"
  [ "$status" -eq 0 ]
  [ -f "$dir/10-ceralive-restart.conf" ]
  grep -q '^\[Service\]' "$dir/10-ceralive-restart.conf"
  grep -q '^Restart=on-failure$' "$dir/10-ceralive-restart.conf"
  grep -q '^RestartSec=2$' "$dir/10-ceralive-restart.conf"
}

@test "avahi restart: missing runtime source FAILS the build (fail-closed, no drop-in)" {
  local dir="$BATS_TEST_TMPDIR/avahi-fail.d"
  rm -rf "$dir"
  run env CERALIVE_RUNTIME_SRC="$BATS_TEST_TMPDIR/empty-src" AVAHI_DROPIN_DIR="$dir" \
    bash -c "source '$POSTINST_ENTRY'; setup_avahi_restart"
  [ "$status" -ne 0 ]
  [[ "$output" == *"avahi-restart source not found"* ]]
  [ ! -f "$dir/10-ceralive-restart.conf" ]
}

@test "avahi restart: image contract wires setup_avahi_restart into the runtime executor" {
  grep -q 'setup_avahi_restart' "$REPO_ROOT/mkosi/mkosi.images/runtime/mkosi.postinst.chroot"
}

# ===========================================================================
# 18c. System locale — Debian's tmpfiles.d/debian.conf links /etc/default/locale
#      to ../locale.conf on every boot. Image 4 shipped no /etc/locale.conf, so
#      the link dangled and pam_env warned on every SSH session. The runtime
#      layer now writes the file itself (LOCALE_CONF points it at a temp path).
# ===========================================================================

@test "locale: pin_system_locale writes a world-readable C.UTF-8 locale.conf" {
  local conf="$BATS_TEST_TMPDIR/etc/locale.conf"
  run env LOCALE_CONF="$conf" bash -c "source '$POSTINST_ENTRY'; pin_system_locale"
  [ "$status" -eq 0 ]
  [ "$(cat "$conf")" = "LANG=C.UTF-8" ]
  [ "$(stat -c %a "$conf")" = "644" ]
  [ ! -e "$conf.tmp" ]
}

@test "locale: pin_system_locale replaces a stale locale.conf instead of appending" {
  local conf="$BATS_TEST_TMPDIR/stale/locale.conf"
  mkdir -p "${conf%/*}"
  printf 'LANG=en_US.UTF-8\nLC_ALL=de_DE.UTF-8\n' >"$conf"
  run env LOCALE_CONF="$conf" bash -c "source '$POSTINST_ENTRY'; pin_system_locale"
  [ "$status" -eq 0 ]
  [ "$(cat "$conf")" = "LANG=C.UTF-8" ]
}

@test "locale: an unwritable target fails the build" {
  local dir="$BATS_TEST_TMPDIR/ro"
  mkdir -p "$dir" && chmod 0555 "$dir"
  [ "$(id -u)" -ne 0 ] || skip "root can write a 0555 directory"
  run env LOCALE_CONF="$dir/locale.conf" bash -c "source '$POSTINST_ENTRY'; pin_system_locale"
  [ "$status" -ne 0 ]
  [[ "$output" == *"cannot write $dir/locale.conf"* ]]
}

@test "locale: image contract wires pin_system_locale into the runtime executor" {
  grep -Eq '^[[:space:]]+pin_system_locale([[:space:]]|$)' "$REPO_ROOT/mkosi/mkosi.images/runtime/mkosi.postinst.chroot"
}

# ===========================================================================
# 18d. NetworkManager shared-mode helper probes — NM 1.52 runs
#      `modprobe --use-blacklist` for six NAT helpers on every ipv4.method=shared
#      activation. The kernel builds none of them, so each hotspot or shared-LAN
#      start logged six <error> lines. The committed modprobe.d fragment turns
#      those lookups into no-ops (CERALIVE_MODPROBE_DIR points it at a temp dir).
# ===========================================================================

NM_SHARE_HELPERS="nf_nat_ftp nf_nat_irc nf_nat_sip nf_nat_tftp nf_nat_pptp nf_nat_h323"

@test "nm share helpers: the fragment no-ops exactly the six helpers NM probes, nothing else" {
  local conf="$PIPELINE_DIR/mkosi/runtime/ceralive-nm-share-helpers.modprobe.conf" m
  for m in $NM_SHARE_HELPERS; do
    grep -Fxq "install $m /bin/true" "$conf"
  done
  [ "$(grep -cvE '^(#|$)' "$conf")" -eq 6 ]
  run grep -Eq '^(blacklist|alias|options|remove|softdep)[[:space:]]' "$conf"
  [ "$status" -ne 0 ]
}

@test "nm share helpers: none of the shimmed helpers is built by the kernel fragment" {
  # A helper that gets built must lose its shim line, or it can never load.
  local frag="$PIPELINE_DIR/manifests/kernel/rk3588-edge.fragment" sym
  for sym in FTP IRC SIP TFTP PPTP H323; do
    run grep -Eq "^CONFIG_NF_(CONNTRACK|NAT)_${sym}=[ym]" "$frag"
    [ "$status" -ne 0 ]
  done
}

@test "nm share helpers: setup installs the fragment world-readable into modprobe.d" {
  local dir="$BATS_TEST_TMPDIR/modprobe.d"
  run env CERALIVE_RUNTIME_SRC="$PIPELINE_DIR/mkosi/runtime" CERALIVE_MODPROBE_DIR="$dir" \
    bash -c "source '$POSTINST_ENTRY'; setup_nm_share_helper_shims"
  [ "$status" -eq 0 ]
  cmp "$PIPELINE_DIR/mkosi/runtime/ceralive-nm-share-helpers.modprobe.conf" "$dir/ceralive-nm-share-helpers.conf"
  [ "$(stat -c %a "$dir/ceralive-nm-share-helpers.conf")" = "644" ]
}

@test "nm share helpers: missing runtime source fails the build without writing anything" {
  local dir="$BATS_TEST_TMPDIR/modprobe-fail.d"
  run env CERALIVE_RUNTIME_SRC="$BATS_TEST_TMPDIR/empty-src" CERALIVE_MODPROBE_DIR="$dir" \
    bash -c "source '$POSTINST_ENTRY'; setup_nm_share_helper_shims"
  [ "$status" -ne 0 ]
  [[ "$output" == *"nm share helper shim not found"* ]]
  [ ! -e "$dir" ]
}

@test "nm share helpers: kmod resolves every shimmed helper as a successful no-op" {
  command -v modprobe >/dev/null || skip "kmod not installed"
  local dir="$BATS_TEST_TMPDIR/kmod-conf" m
  mkdir -p "$dir"
  cp "$PIPELINE_DIR/mkosi/runtime/ceralive-nm-share-helpers.modprobe.conf" "$dir/ceralive.conf"
  for m in $NM_SHARE_HELPERS; do
    run modprobe --use-blacklist --dry-run --verbose --config "$dir/ceralive.conf" \
      --dirname "$BATS_TEST_TMPDIR/no-modules" --set-version 0.0.0-none "$m"
    [ "$status" -eq 0 ]
    [[ "$output" == *"install /bin/true"* ]]
  done
}

@test "nm share helpers: image contract wires the setup into the runtime executor" {
  grep -Eq '^[[:space:]]+setup_nm_share_helper_shims([[:space:]]|$)' "$REPO_ROOT/mkosi/mkosi.images/runtime/mkosi.postinst.chroot"
}

# ===========================================================================
# 18e. NetworkManager after ModemManager — neither package orders one against
#      the other, so at power-off ModemManager stopped first, about three seconds
#      before NetworkManager and a second before CeraUI, both of which still talk
#      to it. Ordering NetworkManager after ModemManager reverses at shutdown:
#      CeraUI, then NetworkManager, then ModemManager. The dynamic proof (no
#      cycle, the stop order) is Part G of systemd-ordering-cycle.test.sh.
# ===========================================================================

NM_MM_DROPIN_SRC="mkosi/runtime/ceralive-nm-after-modemmanager.dropin.conf"

@test "nm after mm: the drop-in only orders NetworkManager after ModemManager" {
  local conf="$PIPELINE_DIR/$NM_MM_DROPIN_SRC"
  [ -f "$conf" ]
  [ "$(grep -vE '^(#|$)' "$conf")" = "$(printf '[Unit]\nAfter=ModemManager.service')" ]
}

@test "nm after mm: setup installs the drop-in world-readable into NetworkManager.service.d" {
  local dir="$BATS_TEST_TMPDIR/NetworkManager.service.d"
  run env CERALIVE_RUNTIME_SRC="$PIPELINE_DIR/mkosi/runtime" CERALIVE_NM_DROPIN_DIR="$dir" \
    bash -c "source '$POSTINST_ENTRY'; setup_nm_modem_ordering"
  [ "$status" -eq 0 ]
  cmp "$PIPELINE_DIR/$NM_MM_DROPIN_SRC" "$dir/20-ceralive-after-modemmanager.conf"
  [ "$(stat -c %a "$dir/20-ceralive-after-modemmanager.conf")" = "644" ]
}

@test "nm after mm: missing runtime source fails the build without writing anything" {
  local dir="$BATS_TEST_TMPDIR/nm-fail.d"
  run env CERALIVE_RUNTIME_SRC="$BATS_TEST_TMPDIR/empty-src" CERALIVE_NM_DROPIN_DIR="$dir" \
    bash -c "source '$POSTINST_ENTRY'; setup_nm_modem_ordering"
  [ "$status" -ne 0 ]
  [[ "$output" == *"nm modem ordering drop-in not found"* ]]
  [ ! -e "$dir" ]
}

@test "nm after mm: image contract wires the setup into the runtime executor" {
  grep -Eq '^[[:space:]]+setup_nm_modem_ordering([[:space:]]|$)' "$REPO_ROOT/mkosi/mkosi.images/runtime/mkosi.postinst.chroot"
}

# ===========================================================================
# 18f. chrony command port — chronyd also listens for chronyc on UDP port 323 on
#      loopback. The image runs Debian's chronyd-restricted.service, which cannot
#      bind that port and logged two errors per boot; every chronyc caller on the
#      image (NM's chrony dispatcher scripts, the clock gate) is root and uses the
#      Unix socket. `cmdport 0` drops the UDP port; the socket stays.
# ===========================================================================

@test "chrony: the shipped config closes the UDP command port" {
  grep -Fxq 'cmdport 0' "$PIPELINE_DIR/mkosi/customize/ceralive-ntp.conf"
  run grep -E '^(bindcmdaddress|cmdallow)' "$PIPELINE_DIR/mkosi/customize/ceralive-ntp.conf"
  [ "$status" -ne 0 ]
}

@test "chrony: configure_ntp installs the committed config" {
  local dir="$BATS_TEST_TMPDIR/chrony-conf.d"
  run env CERALIVE_CUSTOMIZE_SRC="$PIPELINE_DIR/mkosi/customize" CERALIVE_CHRONY_CONF_DIR="$dir" \
    bash -c "source '$POSTINST_ENTRY'; configure_ntp"
  [ "$status" -eq 0 ]
  cmp "$PIPELINE_DIR/mkosi/customize/ceralive-ntp.conf" "$dir/ceralive-ntp.conf"
}

@test "chrony: the inline fallback carries the same directives as the committed config" {
  local dir="$BATS_TEST_TMPDIR/chrony-fallback.d"
  run env CERALIVE_CUSTOMIZE_SRC="$BATS_TEST_TMPDIR/no-customize" CERALIVE_CHRONY_CONF_DIR="$dir" \
    bash -c "source '$POSTINST_ENTRY'; configure_ntp"
  [ "$status" -eq 0 ]
  diff <(grep -vE '^(#|$)' "$PIPELINE_DIR/mkosi/customize/ceralive-ntp.conf") \
       <(grep -vE '^(#|$)' "$dir/ceralive-ntp.conf")
}

@test "chrony: chronyd accepts the shipped config" {
  local chronyd
  chronyd="$(command -v chronyd || true)"
  [ -n "$chronyd" ] || [ ! -x /usr/sbin/chronyd ] || chronyd=/usr/sbin/chronyd
  [ -n "$chronyd" ] || skip "chronyd not installed"
  # A copy, because a distribution AppArmor profile attaches to the installed
  # path and refuses to read a config outside /etc/chrony.
  cp "$chronyd" "$BATS_TEST_TMPDIR/chronyd"
  run "$BATS_TEST_TMPDIR/chronyd" -p -f "$PIPELINE_DIR/mkosi/customize/ceralive-ntp.conf"
  [ "$status" -eq 0 ]
  [[ "$output" == *"cmdport 0"* ]]
}

@test "chrony: the clock gate reaches chronyd over the Unix socket, not UDP" {
  local unit="$PIPELINE_DIR/mkosi/runtime/clock/ceralive-clock-gate.service"
  local script="$PIPELINE_DIR/mkosi/runtime/clock/ceralive-clock-gate.sh"
  # chronyc uses /run/chrony/chronyd.sock when it runs as root and no -h names
  # a host; only then does it work with cmdport 0.
  run grep -E '^(User|DynamicUser|PrivateUsers)=' "$unit"
  [ "$status" -ne 0 ]
  run grep -E '^RestrictAddressFamilies=' "$unit"
  [ "$status" -ne 0 ] || [[ "$output" == *AF_UNIX* ]]
  grep -Eq '"\$CHRONYC" -n waitsync ' "$script"
  run grep -E '"\$CHRONYC"[^#]*[[:space:]]-h[[:space:]]' "$script"
  [ "$status" -ne 0 ]
}

# ===========================================================================
# 18c. ceralive.service -> cerastream.service boot ordering — ceralive.service's
#      initPipelines() connects to cerastream's control socket exactly once, so a
#      cerastream that starts LATE (confirmed live: ~2 min after ceralive.service)
#      permanently fails that boot's connect. setup_cerastream_ordering
#      (postinst-lib.sh) bakes an ADDITIVE After=cerastream.service drop-in from the
#      committed standalone artifact under CERALIVE_RUNTIME_SRC (like the avahi/TLS
#      drop-ins). ORDERING-ONLY: it must NEVER carry Requires= — ceralive.service has
#      to boot into its "engine unavailable" degraded state if cerastream is
#      absent/masked. These drive the SHIPPED function against a temp drop-in dir
#      (CERASTREAM_ORDERING_DROPIN_DIR) — no image boot, UNIT scope.
# ===========================================================================

@test "cerastream ordering: an additive After=cerastream.service drop-in is baked for ceralive.service" {
  local dir="$BATS_TEST_TMPDIR/ceralive.service.d"
  rm -rf "$dir"
  run env CERALIVE_RUNTIME_SRC="$PIPELINE_DIR/mkosi/runtime" CERASTREAM_ORDERING_DROPIN_DIR="$dir" \
    bash -c "source '$POSTINST_ENTRY'; setup_cerastream_ordering"
  [ "$status" -eq 0 ]
  [ -f "$dir/30-cerastream-ordering.conf" ]
  grep -q '^\[Unit\]' "$dir/30-cerastream-ordering.conf"
  grep -q '^After=cerastream.service$' "$dir/30-cerastream-ordering.conf"
}

@test "cerastream ordering: the drop-in is ordering-ONLY (no Requires=/Requisite=/BindsTo= hard dependency)" {
  # ceralive.service MUST still boot and serve its "engine unavailable" degraded
  # state (CeraUI helpers/boot-guard.ts::guardNonCritical) if cerastream is ever
  # genuinely absent or masked. A hard dependency (Requires=/Requisite=/BindsTo=)
  # would break that fail-soft design — this asserts the drop-in never introduces one.
  local dir="$BATS_TEST_TMPDIR/ceralive-ordering-only.d"
  rm -rf "$dir"
  run env CERALIVE_RUNTIME_SRC="$PIPELINE_DIR/mkosi/runtime" CERASTREAM_ORDERING_DROPIN_DIR="$dir" \
    bash -c "source '$POSTINST_ENTRY'; setup_cerastream_ordering"
  [ "$status" -eq 0 ]
  run grep -Eq '^(Requires|Requisite|BindsTo|Wants)=cerastream\.service' "$dir/30-cerastream-ordering.conf"
  [ "$status" -ne 0 ]
  # Same guard against the committed source artifact so a future edit can't smuggle
  # a hard dependency in past the runtime-src indirection.
  run grep -Eq '^(Requires|Requisite|BindsTo|Wants)=cerastream\.service' \
    "$PIPELINE_DIR/mkosi/runtime/ceralive-cerastream-ordering.dropin.conf"
  [ "$status" -ne 0 ]
}

@test "cerastream ordering: missing runtime source FAILS the build (fail-closed, no drop-in)" {
  local dir="$BATS_TEST_TMPDIR/ceralive-ordering-fail.d"
  rm -rf "$dir"
  run env CERALIVE_RUNTIME_SRC="$BATS_TEST_TMPDIR/empty-src" CERASTREAM_ORDERING_DROPIN_DIR="$dir" \
    bash -c "source '$POSTINST_ENTRY'; setup_cerastream_ordering"
  [ "$status" -ne 0 ]
  [[ "$output" == *"cerastream-ordering source not found"* ]]
  [ ! -f "$dir/30-cerastream-ordering.conf" ]
}

@test "cerastream ordering: image contract wires setup_cerastream_ordering into the runtime executor" {
  grep -q 'setup_cerastream_ordering' "$REPO_ROOT/mkosi/mkosi.images/runtime/mkosi.postinst.chroot"
}

# ===========================================================================
# 21. PASETO key-encoding cross-check (Task 19 / ADR-0006 D2) — the provisioning
#     verifier verify-paseto-key-encodings.sh proves the platform PASERK
#     k4.public and the device raw-base64 are the SAME 32-byte Ed25519 public
#     key, AND that the shipped setup_paseto_public_key bakes the build input
#     (PASETO_PUBLIC_KEY_B64) into Environment=PASETO_PUBLIC_KEY with zero drift,
#     AND that a k4.secret is refused. --self-test mints an EPHEMERAL keypair, so
#     the check is self-contained (no cert-work, no secrets) and CI-safe. Runbook:
#     docs/paseto-key-provisioning.md.
# ===========================================================================

@test "paseto verify: --self-test proves k4.public == raw-base64 and a clean build-bake (ephemeral keypair)" {
  run "$VERIFY_PASETO" --self-test
  [ "$status" -eq 0 ]
  [[ "$output" == *"byte-equal 32-byte public keys"* ]]
  [[ "$output" == *"round-trips to the same 32-byte public key"* ]]
  [[ "$output" == *"k4.secret fed as the build input is REFUSED"* ]]
  [[ "$output" == *"self-test OK"* ]]
}

@test "paseto verify: a mismatched k4.public / raw-base64 pair is caught (fail loud)" {
  # Two DIFFERENT Ed25519 keys' encodings must not validate as a pair. Minted
  # inline with openssl so the fixture is self-contained (no cert-work, Rule D).
  local d="$BATS_TEST_TMPDIR/paseto-mismatch"
  mkdir -p "$d/mix"
  openssl genpkey -algorithm ed25519 -out "$d/a.pem" 2>/dev/null
  openssl genpkey -algorithm ed25519 -out "$d/b.pem" 2>/dev/null
  # k4.public from keypair A (base64url-nopad), raw-base64 from keypair B (standard).
  local a_url b_std
  a_url="$(openssl pkey -in "$d/a.pem" -pubout -outform DER 2>/dev/null | tail -c 32 | openssl base64 -A | tr '+/' '-_' | tr -d '=')"
  b_std="$(openssl pkey -in "$d/b.pem" -pubout -outform DER 2>/dev/null | tail -c 32 | openssl base64 -A)"
  printf 'k4.public.%s\n' "$a_url" > "$d/mix/paseto.k4.public"
  printf '%s\n' "$b_std" > "$d/mix/paseto.public.raw.b64"
  run "$VERIFY_PASETO" --key-dir "$d/mix"
  [ "$status" -ne 0 ]
  [[ "$output" == *"MISMATCH"* ]]
}

# ===========================================================================
# 23. ModemManager 1.24 closure image integration + fail-closed modem_ports udev.
#     The nine-package modem-stack fork (modemmanager + libmm-glib0 +
#     libmbim/libqmi/libqrtr) plus its Architecture: all support companion are
#     staged first-party (FIRST_PARTY_APT_PKGS), exact-pinned in
#     first-party-deb-versions.txt, classified RUNTIME_APP_PKGS by the app postinst,
#     and covered by the Package:* origin-990 pin. The board
#     modem_ports block drives a FAIL-CLOSED udev generator: unverified ⇒ zero
#     generated slot-uid rules, verified fixture ⇒ rules emitted. All static /
#     sourced-function checks — UNIT scope, no image.
# ===========================================================================

@test "modem closure: all nine packages are in FIRST_PARTY_APT_PKGS" {
  local staged pkg
  staged="$(bash -c 'source "$1"; printf "%s\n" "${FIRST_PARTY_APT_PKGS[@]}"' bash "$FETCH_DEBS")"
  for pkg in $MODEM_CLOSURE_PKGS; do
    grep -Fxq "$pkg" <<<"$staged" || { echo "missing from FIRST_PARTY_APT_PKGS: $pkg"; false; }
  done
  # Five core packages + nine closure packages + modem and apt credentials companions.
  [ "$(bash -c 'source "$1"; printf "%s" "${#FIRST_PARTY_APT_PKGS[@]}"' bash "$FETCH_DEBS")" -eq 16 ]
}

@test "modem support companion: is staged once at its exact Architecture-all version" {
  local staged pins arch_all_ok
  staged="$(bash -c 'source "$1"; printf "%s\n" "${FIRST_PARTY_APT_PKGS[@]}"' bash "$FETCH_DEBS")"
  [ "$(grep -Fxc 'ceralive-modem-support' <<<"$staged")" -eq 1 ]
  pins="$PIPELINE_DIR/manifests/first-party-deb-versions.txt"
  [ "$(awk -F= '$1=="ceralive-modem-support"{print $2}' "$pins")" = "1.4.0" ]
  arch_all_ok="$(bash -c 'source "$1"; printf "%s\n" "${FIRST_PARTY_ARCH_ALL_OK_PKGS[@]}"' bash "$PIPELINE_DIR/lib/fetch/firstparty.sh")"
  [ "$arch_all_ok" = $'ceralive-modem-support\nceralive-apt-credentials' ]
}

@test "modem closure: each package has an exact live-verified Version pin in the txt" {
  local pins="$PIPELINE_DIR/manifests/first-party-deb-versions.txt"
  local pkg version
  for pkg in $MODEM_CLOSURE_PKGS; do
    version="$(awk -F= -v p="$pkg" '$1==p{print $2; exit}' "$pins")"
    [ -n "$version" ] || { echo "no pin for $pkg"; false; }
    # v1.4.0's differential release rebuilt each closure source at counter 3.
    [[ "$version" == *"~ceralive.3" ]] || { echo "$pkg pin lacks ~ceralive.3: $version"; false; }
  done
  # spot-check the two anchor versions confirmed live on apt.ceralive.tv
  [ "$(awk -F= '$1=="modemmanager"{print $2}' "$pins")" = "1.24.2-2~ceralive.3" ]
  [ "$(awk -F= '$1=="libqrtr-glib0"{print $2}' "$pins")" = "1.4.0-1~ceralive.3" ]
}

@test "modem closure: arm64 ModemManager is the downstream +osb5 rebuild, nothing else is overridden" {
  local pins="$PIPELINE_DIR/manifests/first-party-deb-versions.txt"
  # 1.24.2-2~ceralive.3 plus the fm350gl +CGCONTRDP fix, the two-digit AcT +CREG/+CGREG/+CEREG
  # parser fix, the fm350gl radio cycles (after CME 5847, and after the attach context is written
  # while detached), no +COPS=0 in automatic mode and the fm350gl disconnect after a lost PDP
  # context, built from the same source package.
  # It is not on apt.ceralive.tv, so a build must supply it through --first-party-local-debs.
  [ "$(awk -F= '$1=="modemmanager[arm64]"{print $2}' "$pins")" = "1.24.2-2~ceralive.3+osb5" ]
  [ "$(awk -F= '$1=="libmm-glib0[arm64]"{print $2}' "$pins")" = "1.24.2-2~ceralive.3+osb5" ]
  # The other downstream pins are the arm64 srtla sender and the arm64 engine (own tests below).
  [ "$(grep -c 'osb[1-9]' "$pins")" -eq 4 ]
  # Each downstream pin has exactly one reviewed sha256 row; the only other row is CeraUI's (below).
  local shas="$PIPELINE_DIR/manifests/first-party-local-sha256.txt" row
  [ "$(awk '$1 !~ /^#/ && NF' "$shas" | wc -l)" -eq 5 ]
  for row in modemmanager libmm-glib0; do
    [ "$(awk -v f="${row}_1.24.2-2~ceralive.3+osb5_arm64.deb" '$1 !~ /^#/ && $2 == f && $1 ~ /^[0-9a-f]{64}$/' "$shas" | wc -l)" -eq 1 ]
  done
  local pkg
  for pkg in $MODEM_CLOSURE_PKGS; do
    case "$pkg" in modemmanager|libmm-glib0) continue ;; esac
    ! grep -q "^${pkg}\[" "$pins" || { echo "unexpected arch row for $pkg"; false; }
  done
}

@test "CeraUI: the arm64 package has one reviewed sha256 row and the fetch requires it" {
  local shas="$PIPELINE_DIR/manifests/first-party-local-sha256.txt"
  # Its version pin stays a CeraLive release, so nothing but this row holds the image to one build.
  [ "$(awk '$1 ~ /^[0-9a-f]{64}$/ && NF == 2 && $2 ~ /^ceralive-device_[^_]+_arm64\.deb$/' "$shas" | wc -l)" -eq 1 ]
  [ "$(grep -c 'ceralive-device_' "$shas")" -eq 1 ]
  run env -u FIRST_PARTY_LOCAL_SHA256_FILE FIRST_PARTY_LOCAL_SHA256_REQUIRED= ARCH=arm64 \
    bash -c 'source "$1" >/dev/null; printf "%s\n" "$FIRST_PARTY_LOCAL_SHA256_REQUIRED"; first_party_reviewed_local ceralive-device' \
    _ "$PIPELINE_DIR/lib/fetch-debs.sh"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "arm64:ceralive-device" ]
  [[ "${lines[1]}" == *$'\tceralive-device_'*_arm64.deb ]]
}

@test "srtla: arm64 sender is the downstream osb7 build on 4.3.0, amd64 keeps 4.3.0" {
  local pins="$PIPELINE_DIR/manifests/first-party-deb-versions.txt"
  # The fork's sender at 25908c6, built on CeraLive's 4.3.0: the earlier +osb2 changes plus the
  # later link and reload fixes. It is a release of openstreambox/srtla-send-rs, not on
  # apt.ceralive.tv, so a build must supply it through --first-party-local-debs.
  [ "$(awk -F= '$1=="srtla[arm64]"{print $2}' "$pins")" = "4.3.0+git20261224.25908c6.osb7" ]
  [ "$(awk -F= '$1=="srtla"{print $2}' "$pins")" = "4.3.0" ]
  ! grep -q '^srtla\[amd64\]' "$pins"
  dpkg --compare-versions 4.3.0 lt "4.3.0+git20261224.25908c6.osb7"
  dpkg --compare-versions "4.3.0+git20261224.25908c6.osb7" lt 4.3.1
  local shas="$PIPELINE_DIR/manifests/first-party-local-sha256.txt"
  [ "$(awk -v f="srtla_4.3.0+git20261224.25908c6.osb7_arm64.deb" '$1 !~ /^#/ && $2 == f && $1 ~ /^[0-9a-f]{64}$/' "$shas" | wc -l)" -eq 1 ]
}

@test "cerastream: arm64 engine is the downstream +osb9 build of 2026.12.0, amd64 keeps 2026.12.0" {
  local pins="$PIPELINE_DIR/manifests/first-party-deb-versions.txt"
  # The engine on 2026.12.0 plus the later bitrate, burst, egress, sound and audio meter fixes, IPC schema
  # 0.32.0. It is not on apt.ceralive.tv, so a build must supply it through --first-party-local-debs. The UI
  # declares cerastream (>= 2026.12.0), which this version meets.
  [ "$(awk -F= '$1=="cerastream[arm64]"{print $2}' "$pins")" = "2026.12.0+osb9" ]
  [ "$(awk -F= '$1=="cerastream"{print $2}' "$pins")" = "2026.12.0" ]
  ! grep -q '^cerastream\[amd64\]' "$pins"
  dpkg --compare-versions 2026.12.0+osb9 ge 2026.12.0
  dpkg --compare-versions 2026.12.0 lt 2026.12.0+osb9
  dpkg --compare-versions 2026.12.0+osb9 lt 2026.12.1
  local shas="$PIPELINE_DIR/manifests/first-party-local-sha256.txt"
  [ "$(awk -v f="cerastream_2026.12.0+osb9_arm64.deb" '$1 !~ /^#/ && $2 == f && $1 ~ /^[0-9a-f]{64}$/' "$shas" | wc -l)" -eq 1 ]
}

@test "reviewed Debian rebuilds: arm64 NetworkManager and wpa_supplicant are pinned, staged and installed by the app layer" {
  local manifest="$PIPELINE_DIR/manifests/debian-rebuild-debs.txt"
  local app="$PIPELINE_DIR/mkosi/mkosi.images/app/mkosi.postinst.chroot"
  local partition="$PIPELINE_DIR/lib/stages/partition.sh"
  local runtime_line names pkg
  # Debian trixie 1.52.1-1 and trixie-security 2:2.10-24+deb13u2 plus the patches named in the manifest's
  # header, built from the same source packages. Not on apt.ceralive.tv: a build supplies them through
  # --first-party-local-debs.
  # Their three rows, plus moblink-lend (its own test below).
  [ "$(awk '$1 !~ /^#/ && NF' "$manifest" | wc -l)" -eq 4 ]
  [ "$(awk '$1 !~ /^#/ && NF && !(NF == 4 && $3 == "arm64" && $4 ~ /^[0-9a-f]{64}$/)' "$manifest" | wc -l)" -eq 0 ]
  [ "$(awk '$1=="network-manager"{print $2}' "$manifest")" = "1.52.1-1+ceralive.2" ]
  [ "$(awk '$1=="libnm0"{print $2}' "$manifest")" = "1.52.1-1+ceralive.2" ]
  [ "$(awk '$1=="wpasupplicant"{print $2}' "$manifest")" = "2:2.10-24+deb13u2+ceralive.1" ]
  # The stock packages they replace stay in shared.list; the app layer upgrades them in place.
  grep -qE '^network-manager( |$)' "$PIPELINE_DIR/manifests/packages/shared.list"
  grep -qE '^wpasupplicant( |$)' "$PIPELINE_DIR/manifests/packages/shared.list"
  runtime_line="$(awk '/^RUNTIME_APP_PKGS=/{f=1} f{printf "%s ", $0} f&&!/\\$/{exit}' "$app")"
  names="$(awk -F'"' '/local firstparty_names=/ { print $2; exit }' "$partition")"
  for pkg in network-manager libnm0 wpasupplicant; do
    [[ "$runtime_line" == *" $pkg "* || "$runtime_line" == *" $pkg\""* ]] || { echo "$pkg not in RUNTIME_APP_PKGS"; false; }
    [[ "$names" == *" $pkg "* ]] || { echo "$pkg not staged by partition.sh"; false; }
    # Never a first-party name: those are fetched from apt.ceralive.tv and origin-pinned there.
    ! grep -qx "$pkg" "$PIPELINE_DIR/manifests/first-party-apt-names.txt"
  done
  # The fixed pin is the default image's. The receipt names the single image apt source, which
  # replaces the local override pin (runtime/image-apt-source.sh), as the exception.
  local section
  section="$(awk '/^## /{f = /Debian rebuild/} f' "$PIPELINE_DIR/docs/first-party-pin-currency.md")"
  grep -q 'ceralive-local-override' "$PIPELINE_DIR/mkosi/runtime/image-apt-source.sh"
  [[ "$section" == *'CERALIVE_IMAGE_APT_SOURCE=1'* && "$section" == *'image-apt-source.sh'* ]] \
    || { echo "the rebuild receipt does not qualify the fixed pin with the single image apt source"; false; }
}

@test "moblink-lend: arm64 is pinned to one reviewed deb, staged and installed by the app layer, and nothing switches it on" {
  local manifest="$PIPELINE_DIR/manifests/debian-rebuild-debs.txt"
  local app="$PIPELINE_DIR/mkosi/mkosi.images/app/mkosi.postinst.chroot"
  local partition="$PIPELINE_DIR/lib/stages/partition.sh"
  local runtime_line rebuild_line names version sha section
  [ "$(awk '$1=="moblink-lend"' "$manifest" | wc -l)" -eq 1 ]
  version="$(awk '$1=="moblink-lend" && $3=="arm64"{print $2}' "$manifest")"
  sha="$(awk '$1=="moblink-lend" && $3=="arm64"{print $4}' "$manifest")"
  [ "$version" = "1.1.0+git202612170157.c5e6aec2" ]
  [[ "$sha" =~ ^[0-9a-f]{64}$ ]]
  # The receipt names the same deb, so a pin bump cannot leave it behind.
  section="$(awk '/^## /{f = /moblink-lend/} f' "$PIPELINE_DIR/docs/first-party-pin-currency.md")"
  [[ "$section" == *"moblink-lend_${version}_arm64.deb"* && "$section" == *"$sha"* ]] \
    || { echo "the moblink-lend receipt does not name the pinned deb"; false; }

  runtime_line="$(awk '/^RUNTIME_APP_PKGS=/{f=1} f{printf "%s ", $0} f&&!/\\$/{exit}' "$app")"
  [[ "$runtime_line" == *" moblink-lend\""* || "$runtime_line" == *" moblink-lend "* ]] || { echo "not in RUNTIME_APP_PKGS"; false; }
  rebuild_line="$(grep -E '^DEBIAN_REBUILD_APP_PKGS=' "$app")"
  [[ "$rebuild_line" == *" moblink-lend\""* || "$rebuild_line" == *" moblink-lend "* ]] || { echo "amd64 would claim a package it does not have"; false; }
  names="$(awk -F'"' '/local firstparty_names=/ { print $2; exit }' "$partition")"
  [[ "$names" == *" moblink-lend "* ]] || { echo "not staged by partition.sh"; false; }
  # Not a first-party apt name and not a Debian one: the only way in is the reviewed deb.
  ! grep -qx "moblink-lend" "$PIPELINE_DIR/manifests/first-party-apt-names.txt"
  ! grep -rqE '^moblink-lend( |$)' "$PIPELINE_DIR/manifests/packages"
  # Off by default: the service starts only once its settings file exists. The image must not
  # bring that file, nor enable or start the units itself.
  run grep -rnE 'moblink-lend(/|\.service|-pause|[[:space:]]+(on|setup))' "$PIPELINE_DIR/mkosi" "$PIPELINE_DIR/lib"
  [ "$status" -eq 1 ] || { echo "the image touches the lending service: $output"; false; }
}

@test "modem closure: the app postinst classifies all nine as RUNTIME_APP_PKGS (never sysext/appfs)" {
  local app="$PIPELINE_DIR/mkosi/mkosi.images/app/mkosi.postinst.chroot"
  local runtime_line sysext_line appfs_line pkg
  # RUNTIME_APP_PKGS spans a line continuation; collapse the assignment to one line.
  runtime_line="$(awk '/^RUNTIME_APP_PKGS=/{f=1} f{printf "%s ", $0} f&&!/\\$/{exit}' "$app")"
  sysext_line="$(grep -E '^SYSEXT_APP_PKGS=' "$app")"
  appfs_line="$(grep -E '^APPFS_APP_PKGS=' "$app")"
  for pkg in $MODEM_CLOSURE_PKGS; do
    [[ "$runtime_line" == *" $pkg"* || "$runtime_line" == *"\"$pkg"* ]] \
      || { echo "$pkg not in RUNTIME_APP_PKGS"; false; }
    [[ "$sysext_line" != *"$pkg"* ]] || { echo "$pkg leaked into SYSEXT_APP_PKGS"; false; }
    [[ "$appfs_line" != *"$pkg"* ]] || { echo "$pkg leaked into APPFS_APP_PKGS"; false; }
  done
}

@test "modem support companion: is classified RUNTIME_APP_PKGS and has no image-owned udev basename collision" {
  local app="$PIPELINE_DIR/mkosi/mkosi.images/app/mkosi.postinst.chroot"
  local runtime_line sysext_line appfs_line companion_rule companion_path image_rules ledger
  runtime_line="$(awk '/^RUNTIME_APP_PKGS=/{f=1} f{printf "%s ", $0} f&&!/\\$/{exit}' "$app")"
  sysext_line="$(grep -E '^SYSEXT_APP_PKGS=' "$app")"
  appfs_line="$(grep -E '^APPFS_APP_PKGS=' "$app")"
  [[ "$runtime_line" == *" ceralive-modem-support"* || "$runtime_line" == *'"ceralive-modem-support'* ]]
  [[ "$sysext_line" != *"ceralive-modem-support"* ]]
  [[ "$appfs_line" != *"ceralive-modem-support"* ]]

  companion_rule="60-ceralive-modem.rules"
  companion_path="/usr/lib/udev/rules.d/$companion_rule"
  ledger="$PIPELINE_DIR/manifests/modem-support-ownership.txt"
  [ "$(awk -F'\t' -v owner="ceralive-modem-support" -v path="$companion_path" '$1 == owner && $2 == path{n++} END{print n+0}' "$ledger")" -eq 1 ]
  [ "$(awk -F'\t' -v owner="ceralive-modem-support" '$1 == owner && $2 ~ /^\/usr\/lib\/udev\/rules\.d\//{n++} END{print n+0}' "$ledger")" -eq 1 ]
  [ "$(awk -F'\t' -v owner="ceralive-modem-support" -v path="/etc/udev/rules.d/$companion_rule" '$1 == owner && $2 == path{n++} END{print n+0}' "$ledger")" -eq 0 ]
  image_rules="99-ceralive-hardware.rules 78-mm-ceralive-slot-uid.rules"
  for rule in $image_rules; do
    [ "$companion_rule" != "$rule" ] || { echo "udev basename collision: $companion_rule"; false; }
  done
}

@test "modem closure: mobile-broadband-provider-info is in shared.list (Recommends not auto-pulled)" {
  run grep -Ex 'mobile-broadband-provider-info[[:space:]]*(#.*)?' "$PIPELINE_DIR/manifests/packages/shared.list"
  [ "$status" -eq 0 ]
}

@test "modem closure: the per-name origin-990 pin covers every closure package (Todo 29: retired the Package:* wildcard)" {
  # Todo 29 (update-system-overhaul) replaced the blanket `Package: *` wildcard
  # with a per-name file generated from manifests/first-party-apt-names.txt.
  # The modem closure's nine packages must each carry their own 990/-1 stanza
  # pair, sourced from that manifest, never a wildcard.
  local dir="$BATS_TEST_TMPDIR/modem-prefs/preferences.d"
  local names_b64
  names_b64="$(base64 -w0 "$PIPELINE_DIR/manifests/first-party-apt-names.txt")"
  run env APT_CERALIVE_REPO_NO_AUTORUN=1 APT_PREFERENCES_DIR="$dir" \
    CERALIVE_FIRST_PARTY_NAMES_B64="$names_b64" \
    bash -c "source '$APT_CERALIVE_REPO'; install_apt_preferences"
  [ "$status" -eq 0 ]
  [ ! -e "$dir/ceralive" ]
  local pkg
  for pkg in $MODEM_CLOSURE_PKGS; do
    grep -qxF "Package: ${pkg}" "$dir/ceralive-origin" \
      || { echo "ceralive-origin missing a stanza for closure package ${pkg}"; false; }
  done
  grep -qxF 'Pin: origin apt.ceralive.tv' "$dir/ceralive-origin"
  grep -qxF 'Pin-Priority: 990' "$dir/ceralive-origin"
  grep -qxF 'Pin: origin *' "$dir/ceralive-origin"
  grep -qxF 'Pin-Priority: -1' "$dir/ceralive-origin"
  # every one of the nine closure names must ALSO be present in the manifest
  # itself, or a future manifest edit could silently drop closure coverage.
  for pkg in $MODEM_CLOSURE_PKGS; do
    grep -qxF "${pkg}" "$PIPELINE_DIR/manifests/first-party-apt-names.txt" \
      || { echo "manifests/first-party-apt-names.txt is missing closure package ${pkg}"; false; }
  done
}

@test "modem closure: DRY_RUN fetch_first_party resolves every closure package" {
  local debs="$BATS_TEST_TMPDIR/modem-debs"
  mkdir -p "$debs"
  run bash -c "{ export DRY_RUN=1 VERSIONS_YAML='$VERSIONS_YAML'; source '$FETCH_DEBS'; fetch_first_party '$debs'; } 2>&1"
  [ "$status" -eq 0 ]
  local pkg
  for pkg in $MODEM_CLOSURE_PKGS; do
    [[ "$output" == *"$pkg"* ]] || { echo "DRY_RUN plan missing $pkg"; false; }
  done
  [[ "$output" == *"ceralive-modem-support=1.4.0"* ]] \
    || { echo "DRY_RUN plan missing ceralive-modem-support=1.4.0"; false; }
  # plan-only: nothing staged
  run bash -c "shopt -s nullglob; f=('$debs'/*.deb); echo \${#f[@]}"
  [ "$output" -eq 0 ]
}

@test "modem closure: executable app-layer install test passes (classification + install)" {
  run bash "$TESTS_DIR/app-layer-modem-closure.test.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"PASS positive"* ]]
  [[ "$output" == *"PASS negative"* ]]
  [[ "$output" == *"regression: PASS"* ]]
  printf '%s\n' "$output"
}

@test "modem_ports schema: rock-5b-plus ships a position map and validates" {
  run validate_manifest "$PIPELINE_DIR/manifests/boards/rock-5b-plus.yaml" "$BOARD_SCHEMA"
  [ "$status" -eq 0 ]
  [[ "$output" == *"VALID"* ]]
  run python3 -c "import yaml; d=yaml.safe_load(open('$PIPELINE_DIR/manifests/boards/rock-5b-plus.yaml')); print(d['modem_ports']['status'])"
  [ "$status" -eq 0 ]
  [[ "$output" == "verified" ]]
}

@test "modem_ports schema: a verified board with slot ID_PATHs validates" {
  local brd="$BATS_TEST_TMPDIR/verified-board.yaml"
  cat > "$brd" <<'YAML'
family: rk3588
board_id: modem-verified
dtb_name: none
description: verified modem slots fixture
modem_ports:
  status: verified
  slots:
    modem0: platform-fc000000.usb-usb-0:1
    modem1: platform-fc400000.usb-usb-0:1
YAML
  run validate_manifest "$brd" "$BOARD_SCHEMA"
  [ "$status" -eq 0 ]
  [[ "$output" == *"VALID"* ]]
}

@test "modem_ports schema: a slot given as an interface or port ID_PATH is REJECTED" {
  # The net/control port's ID_PATH carries an interface suffix; rules built
  # from it match neither the USB device nor its ports.
  local brd="$BATS_TEST_TMPDIR/interface-slot-board.yaml"
  cat > "$brd" <<'YAML'
family: rk3588
board_id: modem-interface-slot
dtb_name: none
description: interface path in a modem slot
modem_ports:
  status: verified
  slots:
    internal_4g: platform-fc800000.usb-usb-0:1.4:2.0
YAML
  run validate_manifest "$brd" "$BOARD_SCHEMA"
  [ "$status" -ne 0 ]
  [[ "$output" == *"modem_ports"* ]]
}

@test "modem_ports schema: an out-of-enum status is REJECTED and names modem_ports" {
  local brd="$BATS_TEST_TMPDIR/bad-status-board.yaml"
  cat > "$brd" <<'YAML'
family: rk3588
board_id: modem-bad
dtb_name: none
description: bad modem status fixture
modem_ports:
  status: maybe
YAML
  run validate_manifest "$brd" "$BOARD_SCHEMA"
  [ "$status" -ne 0 ]
  [[ "$output" == *"modem_ports"* ]]
}

@test "modem_ports schema: a slot key that is not modemN is REJECTED" {
  local brd="$BATS_TEST_TMPDIR/bad-slot-board.yaml"
  cat > "$brd" <<'YAML'
family: rk3588
board_id: modem-badslot
dtb_name: none
description: bad modem slot key fixture
modem_ports:
  status: verified
  slots:
    wlan0: platform-xyz
YAML
  run validate_manifest "$brd" "$BOARD_SCHEMA"
  [ "$status" -ne 0 ]
  [[ "$output" == *"modem_ports"* ]]
}

@test "modem generator MATRIX: unverified fixture emits ZERO generated slot-uid rules (fail-closed)" {
  run_modem_generator unverified ""
  [ "$MODEM_GEN_STATUS" -eq 0 ]
  [ ! -f "$MODEM_GEN_RULES" ]
  grep -q "emitting NO generated slot-uid rules" "$BATS_TEST_TMPDIR/gen.out"
}

@test "modem generator MATRIX: an unset status is treated as unverified (no permissive fallback)" {
  local rules_dir="$BATS_TEST_TMPDIR/udev-unset"
  rm -rf "$rules_dir"; mkdir -p "$rules_dir"
  run env -u CERALIVE_MODEM_PORTS_STATUS -u CERALIVE_MODEM_PORTS_SLOTS \
      MODEM_SLOT_RULES_DIR="$rules_dir" \
      bash -c "source '$PIPELINE_DIR/lib/common.sh'; source '$PIPELINE_DIR/mkosi/customize/udev.sh' 2>/dev/null || true; generate_modem_slot_uid_rules"
  [ "$status" -eq 0 ]
  [ ! -f "$rules_dir/78-mm-ceralive-slot-uid.rules" ]
}

@test "modem generator MATRIX: a verified fixture EMITS a device and a port ID_MM_PHYSDEV_UID rule per slot" {
  run_modem_generator verified "modem0=platform-fc000000.usb-usb-0:1 modem1=platform-fc400000.usb-usb-0:1"
  [ "$MODEM_GEN_STATUS" -eq 0 ]
  [ -f "$MODEM_GEN_RULES" ]
  grep -q 'ENV{ID_PATH}=="platform-fc000000.usb-usb-0:1", ENV{ID_MM_PHYSDEV_UID}="modem0"' "$MODEM_GEN_RULES"
  grep -q 'ENV{ID_PATH}=="platform-fc400000.usb-usb-0:1", ENV{ID_MM_PHYSDEV_UID}="modem1"' "$MODEM_GEN_RULES"
  # and the same UID on each slot's port devices
  grep -q 'ENV{ID_PATH}=="platform-fc000000.usb-usb-0:1:\*", ENV{ID_MM_PHYSDEV_UID}="modem0"' "$MODEM_GEN_RULES"
  grep -q 'ENV{ID_PATH}=="platform-fc400000.usb-usb-0:1:\*", ENV{ID_MM_PHYSDEV_UID}="modem1"' "$MODEM_GEN_RULES"
  # exactly two emitted RULE lines per slot, device and ports (count ACTION
  # rules, not the header comment line that also mentions ID_MM_PHYSDEV_UID)
  [ "$(grep -c '^ACTION.*ID_MM_PHYSDEV_UID' "$MODEM_GEN_RULES")" -eq 4 ]
}

@test "modem generator MATRIX: a stale verified rule file is removed when status reverts to unverified" {
  local rules_dir="$BATS_TEST_TMPDIR/udev-revert"
  rm -rf "$rules_dir"; mkdir -p "$rules_dir"
  # seed a prior generated file, then run unverified — it must be cleaned up
  printf 'stale\n' > "$rules_dir/78-mm-ceralive-slot-uid.rules"
  run env CERALIVE_MODEM_PORTS_STATUS=unverified CERALIVE_MODEM_PORTS_SLOTS="" \
      MODEM_SLOT_RULES_DIR="$rules_dir" \
      bash -c "source '$PIPELINE_DIR/lib/common.sh'; source '$PIPELINE_DIR/mkosi/customize/udev.sh' 2>/dev/null || true; generate_modem_slot_uid_rules"
  [ "$status" -eq 0 ]
  [ ! -f "$rules_dir/78-mm-ceralive-slot-uid.rules" ]
}

@test "modem generator MATRIX: verified with NO slots FAILS closed (refuses an empty verified set)" {
  local rules_dir="$BATS_TEST_TMPDIR/udev-empty-verified"
  rm -rf "$rules_dir"; mkdir -p "$rules_dir"
  run env CERALIVE_MODEM_PORTS_STATUS=verified CERALIVE_MODEM_PORTS_SLOTS="" \
      MODEM_SLOT_RULES_DIR="$rules_dir" \
      bash -c "source '$PIPELINE_DIR/lib/common.sh'; source '$PIPELINE_DIR/mkosi/customize/udev.sh' 2>/dev/null || true; generate_modem_slot_uid_rules"
  [ "$status" -ne 0 ]
  [ ! -f "$rules_dir/78-mm-ceralive-slot-uid.rules" ]
}

@test "modem generator: the permanent generic modem rules (udev.sh 'USB Modem Devices') are untouched" {
  # The fail-closed generator must NOT remove or alter the always-shipped generic
  # dialout group-tag rules in setup_hardware_access.
  local udev="$PIPELINE_DIR/mkosi/customize/udev.sh"
  grep -Fq 'USB Modem Devices (4G/5G)' "$udev"
  grep -Fq 'KERNEL=="cdc-wdm[0-9]*", GROUP="dialout"' "$udev"
  grep -Fq 'ATTRS{idVendor}=="2c7c", GROUP="dialout"' "$udev"
  # and the generator is a SEPARATE function, invoked after setup_hardware_access
  grep -Fq 'generate_modem_slot_uid_rules "$@"' "$udev"
}

@test "hdmi-in: a driver-keyed SYMLINK rule gives the SoC HDMI-RX a stable /dev/hdmi-in node" {
  # The SoC HDMI-IN capture node must get a persistent, collision-proof name that
  # does not depend on its /dev/videoN enumeration index (a USB capture card can
  # grab video0 and renumber the HDMI-RX). The symlink rule keys on the stable
  # HDMI-RX DRIVER name, never on KERNEL=="video0" or the node's name attr.
  local udev="$PIPELINE_DIR/mkosi/customize/udev.sh"
  local rule
  rule="$(grep -F 'SYMLINK+="hdmi-in"' "$udev")"
  [ -n "$rule" ]
  # keyed on the driver name, not a fixed node index
  [[ "$rule" == *'DRIVERS=="rk_hdmirx|snps_hdmirx"'* ]]
  [[ "$rule" != *'ATTRS{name}=="rk_hdmirx"'* ]]
  [[ "$rule" != *'KERNEL=="video0"'* ]]
  # also provides /dev/hdmirx (cerastream's canonical default HDMI device string)
  [[ "$rule" == *'SYMLINK+="hdmirx"'* ]]
  # additive: the original name-matched HDMI permission rules are still present
  grep -Fq 'ATTRS{name}=="rk_hdmirx", GROUP="video", MODE="0664"' "$udev"
  grep -Fq 'ATTRS{name}=="*hdmi*", GROUP="video", MODE="0664"' "$udev"
}

@test "hdmi-in: the symlink rule is in the LIVE writer (runtime postinst), not only the customize module" {
  # `./build` runs mkosi.images/runtime/mkosi.postinst.chroot; run-all.sh's
  # RUNTIME modules (customize/udev.sh) are NOT executed by it — only
  # `run-all.sh base`. So a rule that exists ONLY in customize/udev.sh never
  # ships. That is exactly what happened: a live Rock 5B+ had neither
  # /dev/hdmi-in nor /dev/hdmirx, and its /etc/udev/rules.d/99-ceralive-hardware.rules
  # was the postinst twin with no symlink rule at all (board-confirmed 2026-08-02).
  local postinst="$PIPELINE_DIR/mkosi/mkosi.images/runtime/mkosi.postinst.chroot"
  local rule
  rule="$(grep -F 'SYMLINK+="hdmi-in"' "$postinst")"
  [ -n "$rule" ]
  [[ "$rule" == *'DRIVERS=="rk_hdmirx|snps_hdmirx"'* ]]
  [[ "$rule" == *'SYMLINK+="hdmirx"'* ]]
  [[ "$rule" != *'KERNEL=="video0"'* ]]
}

@test "hdmi-in: BOTH kernel tracks' driver names are matched (rk_hdmirx AND snps_hdmirx)" {
  # The vendor BSP ships an out-of-tree driver named rk_hdmirx; mainline (the
  # `edge` variant) ships the upstream Synopsys driver, whose platform driver
  # name is snps_hdmirx. Board-confirmed on 7.1.5:
  #   readlink /sys/devices/platform/fdee0000.hdmi_receiver/driver
  #     -> /sys/bus/platform/drivers/snps_hdmirx
  # An rk_hdmirx-only rule therefore produces NO symlink on an edge image.
  local f
  for f in "$PIPELINE_DIR/mkosi/customize/udev.sh" \
           "$PIPELINE_DIR/mkosi/mkosi.images/runtime/mkosi.postinst.chroot"; do
    local rule
    rule="$(grep -F 'SYMLINK+="hdmi-in"' "$f")"
    [[ "$rule" == *rk_hdmirx* ]]
    [[ "$rule" == *snps_hdmirx* ]]
  done
}

@test "runtime packages: bluez is installed so the Bluetooth adapter is usable" {
  # The kernel half already works: on a Rock 5B+ the RTL8852BE's Bluetooth radio
  # enumerates as USB 13d3:3572, btusb+btrtl bind it, and /sys/class/bluetooth/hci0
  # exists. Without bluez there is no bluetoothd, no bluetooth.service and no
  # bluetoothctl, so the adapter can never be powered up or paired. libbluetooth3
  # ships only as an unrelated transitive dependency and provides no daemon.
  run grep -Ex 'bluez[[:space:]]*(#.*)?' "$PIPELINE_DIR/manifests/packages/shared.list"
  [ "$status" -eq 0 ]
}

@test "modem_ports wiring: CERALIVE_MODEM_PORTS_* is forwarded env_names -> PassEnvironment lockstep" {
  # Mirrors the interface-naming lockstep guard: the status/slots vars must be in
  # BOTH orchestrate.sh env_names AND mkosi.conf PassEnvironment, or they read
  # EMPTY in the runtime subimage chroot (the generator would then see no status).
  local orchestrate="$LIB_DIR/orchestrate.sh"
  local mkosi_conf="$PIPELINE_DIR/mkosi/mkosi.conf"
  local var
  for var in CERALIVE_MODEM_PORTS_STATUS CERALIVE_MODEM_PORTS_SLOTS; do
    grep -Fq "$var" "$orchestrate" || { echo "$var missing from orchestrate.sh"; false; }
    grep -Eq "^PassEnvironment=.*$var" "$mkosi_conf" || { echo "$var missing from PassEnvironment"; false; }
  done
}

# ===========================================================================
# 24. Upstream-signed regulatory.db. The kernel trusts only the upstream regdb
#     keys; Debian's wireless-regdb defaults to its own signature, which the
#     kernel rejects (world domain 00, `iw reg set` ignored). The fixtures run the
#     real update-alternatives against a scratch root and sign scratch databases
#     with throwaway keys, so the gate's logic is exercised without the archive.
# ===========================================================================

REGDB_LIB_REL="mkosi/runtime/regdb-upstream.sh"

# regdb_fixture <root>: a scratch root with Debian's two alternatives registered
# exactly as wireless-regdb's postinst does. The "upstream" pair is signed by the
# test key that REGDB_CERTS trusts, the "debian" pair by a different key that
# embeds its own certificate (as Debian's .p7s does).
regdb_fixture() {
  command -v update-alternatives >/dev/null || skip "update-alternatives not installed"
  command -v openssl >/dev/null || skip "openssl not installed"
  local root="$1" keys="$BATS_TEST_TMPDIR/regdb-keys" fw
  fw="$root/lib/firmware"
  mkdir -p "$fw" "$root/etc/alternatives" "$root/var/lib/dpkg/alternatives" "$keys"
  local who
  for who in upstream debian; do
    [ -f "$keys/$who.pem" ] || openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=$who" \
      -keyout "$keys/$who.key" -out "$keys/$who.pem" >/dev/null 2>&1
  done
  printf 'RGDB-scratch-database\n' >"$fw/regulatory.db-upstream"
  cp "$fw/regulatory.db-upstream" "$fw/regulatory.db-debian"
  regdb_sign "$keys/upstream" "$fw/regulatory.db-upstream" "$fw/regulatory.db.p7s-upstream"
  regdb_sign "$keys/debian" "$fw/regulatory.db-debian" "$fw/regulatory.db.p7s-debian" embed
  regdb_postinst_configure "$root"
  export REGDB_ROOT="$root" REGDB_CERTS="$keys/upstream.pem"
}

# regdb_sign <keybase> <db> <p7s> [embed]
regdb_sign() {
  local -a nocerts=(-nocerts)
  [ "${4:-}" = embed ] && nocerts=()
  openssl smime -sign -binary -in "$2" -signer "$1.pem" -inkey "$1.key" \
    -outform DER -out "$3" -nosmimecap -noattr "${nocerts[@]}"
}

# The two --install lines of wireless-regdb's postinst (configure), run on every
# install AND upgrade of the package.
regdb_postinst_configure() {
  local root="$1"
  update-alternatives --root "$root" --install /lib/firmware/regulatory.db regulatory.db \
    /lib/firmware/regulatory.db-debian 100 \
    --slave /lib/firmware/regulatory.db.p7s regulatory.db.p7s /lib/firmware/regulatory.db.p7s-debian >/dev/null
  update-alternatives --root "$root" --install /lib/firmware/regulatory.db regulatory.db \
    /lib/firmware/regulatory.db-upstream 50 \
    --slave /lib/firmware/regulatory.db.p7s regulatory.db.p7s /lib/firmware/regulatory.db.p7s-upstream >/dev/null
}

regdb_run() {
  run bash -c "source '$PIPELINE_DIR/$REGDB_LIB_REL'; $*"
}

@test "regdb: the gate rejects Debian's default (auto mode on the Debian-signed pair)" {
  regdb_fixture "$BATS_TEST_TMPDIR/root"
  [ "$(readlink "$BATS_TEST_TMPDIR/root/etc/alternatives/regulatory.db")" = /lib/firmware/regulatory.db-debian ]
  regdb_run regdb_verify_upstream
  [ "$status" -ne 0 ]
  [[ "$output" == *"is 'auto' on '/lib/firmware/regulatory.db-debian'"* ]]
}

@test "regdb: selection switches both links to the upstream pair in manual mode and passes the gate" {
  local root="$BATS_TEST_TMPDIR/root"
  regdb_fixture "$root"
  regdb_run 'regdb_select_upstream && regdb_verify_upstream'
  [ "$status" -eq 0 ]
  [ "$(readlink "$root/etc/alternatives/regulatory.db")" = /lib/firmware/regulatory.db-upstream ]
  [ "$(readlink "$root/etc/alternatives/regulatory.db.p7s")" = /lib/firmware/regulatory.db.p7s-upstream ]
  update-alternatives --root "$root" --query regulatory.db | grep -Fxq 'Status: manual'
}

@test "regdb: a package upgrade (postinst --install again) keeps the upstream selection" {
  local root="$BATS_TEST_TMPDIR/root"
  regdb_fixture "$root"
  regdb_run regdb_select_upstream
  [ "$status" -eq 0 ]
  regdb_postinst_configure "$root"
  regdb_run regdb_verify_upstream
  [ "$status" -eq 0 ]
  [ "$(readlink "$root/etc/alternatives/regulatory.db.p7s")" = /lib/firmware/regulatory.db.p7s-upstream ]
}

@test "regdb: a manual selection of the Debian pair fails the gate" {
  local root="$BATS_TEST_TMPDIR/root"
  regdb_fixture "$root"
  update-alternatives --root "$root" --set regulatory.db /lib/firmware/regulatory.db-debian >/dev/null
  regdb_run regdb_verify_upstream
  [ "$status" -ne 0 ]
  [[ "$output" == *"expected manual on /lib/firmware/regulatory.db-upstream"* ]]
}

@test "regdb: an upstream file the kernel keys cannot verify fails the gate" {
  local root="$BATS_TEST_TMPDIR/root"
  regdb_fixture "$root"
  # Debian's signature (with its embedded certificate) under the upstream name:
  # -nointern must refuse the embedded signer.
  cp "$root/lib/firmware/regulatory.db.p7s-debian" "$root/lib/firmware/regulatory.db.p7s-upstream"
  regdb_run 'regdb_select_upstream && regdb_verify_upstream'
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not verify against the kernel's regdb certificates"* ]]
}

@test "regdb: a shadowing copy in updates/ fails unless it verifies as a pair" {
  local root="$BATS_TEST_TMPDIR/root" fw
  regdb_fixture "$root"
  fw="$root/lib/firmware"
  regdb_run regdb_select_upstream
  [ "$status" -eq 0 ]
  mkdir -p "$fw/updates"
  cp "$fw/regulatory.db-debian" "$fw/updates/regulatory.db"
  cp "$fw/regulatory.db.p7s-debian" "$fw/updates/regulatory.db.p7s"
  regdb_run regdb_verify_upstream
  [ "$status" -ne 0 ]
  [[ "$output" == *"/lib/firmware/updates holds a regulatory.db"* ]]
  rm "$fw/updates/regulatory.db.p7s"
  regdb_run regdb_verify_upstream
  [ "$status" -ne 0 ]
  cp "$fw/regulatory.db.p7s-upstream" "$fw/updates/regulatory.db.p7s"
  regdb_run regdb_verify_upstream
  [ "$status" -eq 0 ]
}

@test "regdb: per-release shadow checks follow the installed kernels, every subdirectory without one" {
  local root="$BATS_TEST_TMPDIR/root" fw
  regdb_fixture "$root"
  fw="$root/lib/firmware"
  regdb_run regdb_select_upstream
  [ "$status" -eq 0 ]
  mkdir -p "$fw/vendor"
  cp "$fw/regulatory.db-debian" "$fw/vendor/regulatory.db"
  # No kernel installed: an unverified copy in any subdirectory fails.
  regdb_run regdb_verify_upstream
  [ "$status" -ne 0 ]
  [[ "$output" == *"/lib/firmware/vendor holds a regulatory.db"* ]]
  # With a kernel installed, a directory the loader never searches is ignored...
  mkdir -p "$root/lib/modules/9.9.9-test"
  regdb_run regdb_verify_upstream
  [ "$status" -eq 0 ]
  # ...but that kernel's <kver>/ and updates/<kver>/ are still checked.
  local d
  for d in "$fw/9.9.9-test" "$fw/updates/9.9.9-test"; do
    mkdir -p "$d"
    cp "$fw/regulatory.db.p7s-debian" "$d/regulatory.db.p7s"
    regdb_run regdb_verify_upstream
    [ "$status" -ne 0 ]
    [[ "$output" == *"${d#"$root"} holds a regulatory.db"* ]]
    rm -r "$d"
  done
}

@test "regdb: selection refuses when the upstream pair is not installed" {
  local root="$BATS_TEST_TMPDIR/root"
  regdb_fixture "$root"
  rm "$root/lib/firmware/regulatory.db.p7s-upstream"
  regdb_run regdb_select_upstream
  [ "$status" -ne 0 ]
  [[ "$output" == *"is missing (is wireless-regdb installed?)"* ]]
}

@test "regdb: the runtime postinst helper selects and gates through the library" {
  local root="$BATS_TEST_TMPDIR/root"
  regdb_fixture "$root"
  run env CERALIVE_RUNTIME_SRC="$PIPELINE_DIR/mkosi/runtime" \
    bash -c "source '$POSTINST_ENTRY'; select_upstream_regdb"
  [ "$status" -eq 0 ]
  [ "$(readlink "$root/etc/alternatives/regulatory.db")" = /lib/firmware/regulatory.db-upstream ]
  run env CERALIVE_RUNTIME_SRC="$BATS_TEST_TMPDIR/empty-src" \
    bash -c "source '$POSTINST_ENTRY'; select_upstream_regdb"
  [ "$status" -ne 0 ]
  [[ "$output" == *"regdb selection not found"* ]]
}

@test "regdb: the trusted certificates are exactly the kernel's two regdb keys" {
  command -v openssl >/dev/null || skip "openssl not installed"
  local certs="$PIPELINE_DIR/mkosi/runtime/regdb/kernel-regdb-certs.pem"
  run bash -c "openssl crl2pkcs7 -nocrl -certfile '$certs' | openssl pkcs7 -print_certs | awk '/BEGIN CERT/{n++} {print > (\"$BATS_TEST_TMPDIR/c\" n \".pem\")}'
    for f in '$BATS_TEST_TMPDIR'/c[0-9]*.pem; do openssl x509 -in \"\$f\" -noout -fingerprint -sha256; done"
  [ "$status" -eq 0 ]
  [ "$(grep -c 'Fingerprint=' <<<"$output")" -eq 2 ]
  [[ "$output" == *"CA:D3:DD:C5:F2:74:B8:21:3C:99:56:E2:61:1A:41:52:52:FD:36:19:CA:67:00:DC:8E:D3:96:ED:23:AC:F6:B0"* ]]
  [[ "$output" == *"EE:B0:49:59:4E:B3:A8:3E:50:BF:B6:78:2E:7F:DF:9E:96:FB:D5:C2:95:4A:0B:BB:09:31:CD:55:32:1D:0B:CF"* ]]
}

@test "regdb: the runtime executor selects after the package install and the app layer gates the sealed rootfs" {
  local runtime="$REPO_ROOT/mkosi/mkosi.images/runtime/mkosi.postinst.chroot"
  local app="$REPO_ROOT/mkosi/mkosi.images/app/mkosi.postinst.chroot"
  local install_line select_line
  install_line="$(grep -nE '^[[:space:]]+install_runtime_packages([[:space:]]|$)' "$runtime" | cut -d: -f1)"
  select_line="$(grep -nE '^[[:space:]]+select_upstream_regdb([[:space:]]|$)' "$runtime" | cut -d: -f1)"
  [ -n "$install_line" ] && [ -n "$select_line" ]
  [ "$select_line" -gt "$install_line" ]
  local main_body
  main_body="$(sed -n '/^main() {/,/^}/p' "$app")"
  grep -Eq '^[[:space:]]+verify_regdb_selection([[:space:]]|$)' <<<"$main_body"
  # After the layer's last package transaction (finalize_image_apt_source).
  [ "$(grep -nE '^[[:space:]]+verify_regdb_selection' <<<"$main_body" | cut -d: -f1)" -gt \
    "$(grep -nE '^[[:space:]]+finalize_image_apt_source' <<<"$main_body" | cut -d: -f1)" ]
}
