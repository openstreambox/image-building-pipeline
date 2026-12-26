#!/usr/bin/env bash
#
# postinst.d/services.sh — the systemd unit policy for the image.
#
# Sourced by customize/postinst-lib.sh (never executed). Concern: which units
# exist, which are enabled, and which must be actively suppressed —
#
#   * ensure_group / enable_service / disable_service / mask_service
#                              the four primitives every other module uses
#   * configure_services       the enable/disable pass, and the single call site
#                              that drives the hardware and SSH policy modules
#   * suppress_unusable_boot_units
#                              the seven stock units this image cannot use
#   * configure_ntp, setup_boot_healthcheck, pin_system_locale,
#     setup_avahi_restart, setup_cerastream_ordering, setup_cerastream_restart,
#     setup_ceralive_watchdog_margin, setup_rtmp_gateway
#
# NOT to be confused with customize/services.sh one directory up: that is a
# run-all.sh module (an ENTRY the mkosi hooks dispatch), while this is a library
# module the postinst entry sources. The drift gate keys on full paths, so the
# shared basename is safe — but they are different files with different callers.
#
# configure_services calls into hardware.sh, tls-ssh.sh AND persistence.sh
# (setup_slot_sync, task 26). That is a runtime call, not a source-time one, so
# module load order stays irrelevant; the entry sources every module before
# anything is invoked.
#
# CHROOT-SAFE STANDALONE: like every module under postinst.d/, this file carries
# its own declare -F-guarded log()/die() fallbacks. The modules are sourced
# inside mkosi SUBIMAGE CHROOTS where the repo's lib/ is NOT mounted, so a module
# must never assume that anything else has already been sourced.
#
# shellcheck shell=bash

if ! declare -F log >/dev/null 2>&1; then
  log() { printf '[runtime-lib] %s\n' "$*" >&2; }
fi
if ! declare -F die >/dev/null 2>&1; then
  die() { log "FATAL: $*"; exit 1; }
fi

# install_chroot_service_policy — re-assert the build-time service-start denial
# for the apt/dpkg transactions THIS repository drives itself.
#
# mkosi writes its own /usr/sbin/policy-rc.d around every `Apt.install()` and
# UNLINKS it when that transaction ends (mkosi/installer/apt.py). Only the base
# image declares `Packages=`, so once the base layer's bootstrap finishes the path
# is GONE — and the base skeleton tree's copy goes with it, because mkosi's unlink
# does not care who put the file there. Every later transaction this repository
# runs from a postinst script (runtime's shared.list set, platform's BSP via
# mkosi-install, app's first-party .debs) is therefore outside any mkosi
# transaction and unprotected. That is what kept emitting census rows 9 and 21
# from the runtime layer long after the base-layer half looked fixed.
#
# Mode 0755 is the entire point: invoke-rc.d gates on `test -x "${POLICYHELPER}"`,
# so a non-executable helper is reported as MISSING rather than as denying.
#
# Removed again at the end of the layer chain by
# app/mkosi.postinst.chroot::remove_chroot_service_policy, which DIES if it
# survives into the sealed rootfs.
install_chroot_service_policy() {
  local policy="${CERALIVE_POLICY_RCD:-/usr/sbin/policy-rc.d}"
  install -d -m 0755 "$(dirname "${policy}")"
  printf '#!/bin/sh\n# BUILD-TIME ONLY — deny every service start in the build chroot.\nexit 101\n' >"${policy}"
  chmod 0755 "${policy}"
  [[ -x "${policy}" ]] || die "could not install an EXECUTABLE ${policy} — invoke-rc.d would report it MISSING"
  log "build-time service-start policy installed at ${policy} (exit 101, mode 0755)"
}

# Idempotent group creation (replaces v1's `|| true`).
ensure_group() {
  local grp="$1"
  getent group "${grp}" >/dev/null || groupadd --system "${grp}"
}

enable_service() {
  # A service we EXPECT must be enableable; a missing unit is a parity failure.
  local svc="$1"
  systemctl enable "${svc}"
}

# NEVER `systemctl list-unit-files "$svc" | grep -q "$svc"`: `grep -q` exits at its
# first match and closes the pipe, systemctl dies of SIGPIPE mid-trailer, and
# `set -o pipefail` reports 141 for a unit that WAS found. Measured at 23/300 runs
# against a real built rootfs — it silently no-op'd `disable_service ssh.service` on
# a production build and failed the `[7/9]` disabled-by-default SSH parity gate.
# A command substitution has no early reader, so nothing can SIGPIPE the writer.
unit_file_present() {
  local svc="$1" listed
  listed="$(systemctl list-unit-files --no-legend --no-pager "${svc}" 2>/dev/null)" || return 1
  [[ -n "${listed}" ]]
}

disable_service() {
  # Disabling a not-installed unit is a legitimate no-op (the package was never
  # added to this minimal image) — skip cleanly when the unit file is absent.
  local svc="$1"
  if unit_file_present "${svc}"; then
    systemctl disable "${svc}"
  else
    log "service ${svc} not present — nothing to disable"
  fi
}

# mask_service — for units a build-time `disable` CANNOT durably suppress.
#
# `systemctl mask` writes /etc/systemd/system/<unit> -> /dev/null, which outranks
# every [Install] section and every vendor preset, because `systemctl enable`
# REFUSES to act on a masked unit. That matters here specifically: this image
# ships /etc/machine-id holding the literal string `uninitialized`, so EVERY
# freshly flashed board is a systemd FIRST BOOT and PID 1 runs `preset-all` —
# which re-applies the vendor presets to units this build already disabled. A
# `disable_service` is therefore silently undone the first time the device boots;
# only a mask survives. See suppress_unusable_boot_units for the concrete cases.
#
# The resulting symlink is VERIFIED rather than assumed: a mask that quietly did
# not land would put the defect straight back into the fleet on an image that
# otherwise builds, boots and passes every other gate. Fail the build instead.
# CERALIVE_MASK_UNIT_DIR overrides the mask directory for the offline unit test.
mask_service() {
  local svc="$1"
  local unit_dir="${CERALIVE_MASK_UNIT_DIR:-/etc/systemd/system}"
  systemctl mask "${svc}"
  [[ -L "${unit_dir}/${svc}" && "$(readlink "${unit_dir}/${svc}")" == "/dev/null" ]] \
    || die "mask did not land: ${unit_dir}/${svc} is not a symlink to /dev/null"
}

# --- 8c. NTP configuration (chrony pools) --------------------------------
# CERALIVE_CHRONY_CONF_DIR overrides the target directory for the offline tests.
configure_ntp() {
  log "configuring NTP (chrony pools, no UDP command port)"
  local dir="${CERALIVE_CHRONY_CONF_DIR:-/etc/chrony/conf.d}"
  mkdir -p "${dir}"
  # Install the ceralive-ntp.conf drop-in with explicit public NTP pools.
  # This file is staged into the image at build time by the customize layer.
  if [[ -f "${CERALIVE_CUSTOMIZE_SRC:-}/ceralive-ntp.conf" ]]; then
    cp "${CERALIVE_CUSTOMIZE_SRC}/ceralive-ntp.conf" "${dir}/ceralive-ntp.conf"
  else
    # Fallback: inline the config if the file is not available (e.g., in the
    # standalone postinst context where the customize dir is not mounted).
    cat >"${dir}/ceralive-ntp.conf" <<'EOF'
pool pool.ntp.org iburst
pool ntp.ubuntu.com iburst
makestep 1 3
cmdport 0
EOF
  fi
}

# --- 9. Services enable/disable (verbatim from postinst section 9) --------
configure_services() {
  log "enabling/disabling services"
  configure_debug_access
  configure_ntp  # install NTP pools before enabling chrony
  local svc
  for svc in systemd-resolved NetworkManager ModemManager chrony avahi-daemon; do
    enable_service "${svc}"
  done
  configure_ssh_enablement
  # RAUC A/B replaces /etc wholesale, so a runtime-only enable silently self-reverts on every OTA; the CeraUI boot reconciler (separate BT foundation todo) covers already-flashed images.
  disable_service cups.service
  suppress_unusable_boot_units
  setup_typec_policy
  setup_fan_curve
  setup_fan_kickstart
  setup_led_status
  setup_reset_evidence
  setup_cpu_governor
  setup_hdmirx_edid
  setup_pipewire_system_mode
  setup_power_policy
  setup_rauc_activation
  setup_slot_sync
  setup_boot_script_sync
  setup_dpkg_recovery
  setup_clock_floor
  setup_clock_gated_timers
  setup_srtla_send_unit
}

# ---------------------------------------------------------------------------
# The appliance speaks only C.UTF-8 (base/mkosi.conf, Task 19). base's Locale=
# was meant to write /etc/locale.conf, but the shipped image had none, while
# Debian's tmpfiles.d/debian.conf still links /etc/default/locale to it on every
# boot. pam_env then warned "Unable to open env file: /etc/default/locale" for
# each SSH session, and shells got no LANG. Write the file here so it no longer
# depends on how the layers carry first-boot settings. LOCALE_CONF overrides the
# path for the offline test.
# ---------------------------------------------------------------------------
pin_system_locale() {
  local conf="${LOCALE_CONF:-/etc/locale.conf}"
  log "pinning the system locale to C.UTF-8 (${conf})"
  mkdir -p "$(dirname "${conf}")"
  printf 'LANG=C.UTF-8\n' >"${conf}.tmp" && chmod 0644 "${conf}.tmp" && mv -f "${conf}.tmp" "${conf}" \
    || die "cannot write ${conf}"
}

# The SRTLA sender gets its own unit so a CeraUI restart does not end a live
# stream. CeraUI starts and stops it on demand, so it is installed, not enabled.
# The contract is in docs/srtla-send-unit.md.
setup_srtla_send_unit() {
  local src="${CERALIVE_RUNTIME_SRC:-}/srtla-send"
  local helper_dir="${CERALIVE_SRTLA_SEND_HELPER_DIR:-/usr/libexec/ceralive}"
  local unit_dir="${CERALIVE_SRTLA_SEND_UNIT_DIR:-/etc/systemd/system}"
  local tmpfiles_dir="${CERALIVE_SRTLA_SEND_TMPFILES_DIR:-/usr/lib/tmpfiles.d}"
  local artifact
  for artifact in srtla-send-launch.py srtla-send.service srtla-send.tmpfiles.conf; do
    [[ -n "${CERALIVE_RUNTIME_SRC:-}" && -f "${src}/${artifact}" ]] \
      || die "srtla-send unit source not found: ${src}/${artifact} (is \$SRCDIR/runtime mounted?)"
  done
  log "installing srtla-send.service (started by CeraUI, not at boot)"
  install -D -m 0755 "${src}/srtla-send-launch.py" "${helper_dir}/srtla-send-launch"
  install -D -m 0644 "${src}/srtla-send.service" "${unit_dir}/srtla-send.service"
  install -D -m 0644 "${src}/srtla-send.tmpfiles.conf" "${tmpfiles_dir}/srtla-send.conf"
}

# Unlike the on-demand slot mirror, recovery must run before the app at boot.
setup_dpkg_recovery() {
  local src="${CERALIVE_RUNTIME_SRC:-}"
  local helper_dir="${CERALIVE_DPKG_RECOVER_HELPER_DIR:-/usr/libexec/ceralive}"
  local unit_dir="${CERALIVE_DPKG_RECOVER_UNIT_DIR:-/etc/systemd/system}"
  [[ -n "${src}" && -f "${src}/ceralive-dpkg-recover.sh" && -f "${src}/ceralive-dpkg-recover.service" ]] \
    || die "dpkg recovery source missing from ${src}"
  install -D -m 0755 "${src}/ceralive-dpkg-recover.sh" "${helper_dir}/ceralive-dpkg-recover"
  install -D -m 0644 "${src}/ceralive-dpkg-recover.service" "${unit_dir}/ceralive-dpkg-recover.service"
  enable_service ceralive-dpkg-recover.service
}

# Install the local clock checkpoint and wire its restore before journald.
setup_clock_floor() {
  local src="${CERALIVE_RUNTIME_SRC:?}/clock"
  local helper_dir="${CERALIVE_CLOCK_GATE_HELPER_DIR:-/usr/libexec/ceralive}"
  local unit_dir="${CERALIVE_CLOCK_GATE_UNIT_DIR:-/etc/systemd/system}"
  local unit
  install -D -m 0755 "${src}/ceralive-clock-floor.py" "${helper_dir}/ceralive-clock-floor"
  for unit in ceralive-clock-floor.service ceralive-clock-floor-save.service \
      ceralive-clock-floor-save.timer ceralive-clock-floor-shutdown.service; do
    install -D -m 0644 "${src}/${unit}" "${unit_dir}/${unit}"
  done
  enable_service ceralive-clock-floor.service
  enable_service ceralive-clock-floor-save.timer
  enable_service ceralive-clock-floor-shutdown.service
}

# Persistent calendar timers start only once the wall clock is usable. The
# board's RTC has no battery, so a cold boot may start at /usr/lib/clock-epoch;
# a timer started then drops its stamp as "in the future" and runs its job on
# every boot (fstrim: ~51 GiB of discard each boot instead of weekly). The
# measurements, the release rule (chrony synchronised, or the boot time past
# the build-date floor, plus a daily dpkg-db-backup fallback while neither
# holds) and the reason this is not a time-sync.target waiter are in
# runtime/clock/. Each listed timer gets the condition drop-in; the gate starts
# whichever enabled timers carry it, so this list is the only place to add one.
# cert-rotation-expiry.timer is installed later by setup_cert_rotation; its
# drop-in does not need the unit yet.
CLOCK_GATED_TIMERS=(
  fstrim.timer
  e2scrub_all.timer
  dpkg-db-backup.timer
  apt-daily.timer
  apt-daily-upgrade.timer
  cert-rotation-expiry.timer
)

setup_clock_gated_timers() {
  local src="${CERALIVE_RUNTIME_SRC:-}/clock"
  local helper_dir="${CERALIVE_CLOCK_GATE_HELPER_DIR:-/usr/libexec/ceralive}"
  local unit_dir="${CERALIVE_CLOCK_GATE_UNIT_DIR:-/etc/systemd/system}"
  local artifact timer
  for artifact in ceralive-clock-gate.sh ceralive-clock-gate.service 50-ceralive-clock-gate.conf; do
    [[ -n "${CERALIVE_RUNTIME_SRC:-}" && -f "${src}/${artifact}" ]] \
      || die "clock gate source not found: ${src}/${artifact} (is \$SRCDIR/runtime mounted?)"
  done
  log "holding persistent calendar timers until chrony sets the clock (${CLOCK_GATED_TIMERS[*]})"
  install -D -m 0755 "${src}/ceralive-clock-gate.sh" "${helper_dir}/ceralive-clock-gate"
  install -D -m 0644 "${src}/ceralive-clock-gate.service" "${unit_dir}/ceralive-clock-gate.service"
  for timer in "${CLOCK_GATED_TIMERS[@]}"; do
    install -D -m 0644 "${src}/50-ceralive-clock-gate.conf" "${unit_dir}/${timer}.d/50-ceralive-clock-gate.conf"
  done
  enable_service ceralive-clock-gate.service
}

# Power-key safety and the optional maintenance entrypoint apply without RAUC.
setup_power_policy() {
  local src="${CERALIVE_RUNTIME_SRC:-}"
  [[ -n "$src" && -f "$src/60-ceralive-power-key.conf" && -f "$src/ceralive-power.sh" ]] \
    || die 'power policy source missing'
  install -D -m 0644 "$src/60-ceralive-power-key.conf" "${CERALIVE_LOGIND_CONF_DIR:-/etc/systemd/logind.conf.d}/60-ceralive-power-key.conf"
  install -D -m 0755 "$src/ceralive-power.sh" "${CERALIVE_POWER_HELPER_DIR:-/usr/libexec/ceralive}/ceralive-power"
  setup_power_admission
}

# The one supported path for a deliberate power-off or reboot: the button's
# hold, CeraUI's admitted action and an operator's confirmed command go through
# the broker, which waits for running writes and then asks logind. The drain
# unit makes every other shutdown wait for running writes too.
setup_power_admission() {
  local src="${CERALIVE_RUNTIME_SRC:?}/power" root="${CERALIVE_POWER_ROOT:-}" file
  for file in ceralive-power-broker.py ceralive-poweroff ceralive-power.socket ceralive-power.service \
      ceralive-write-drain.service ceralive-power.sysusers.conf 60-ceralive-power-broker.rules \
      60-ceralive-wait-for-writes.conf 60-ceralive-io-accounting.conf; do
    [[ -f "$src/$file" ]] || die "power admission source missing: $file"
  done
  install -D -m 0755 "$src/ceralive-power-broker.py" "$root/usr/libexec/ceralive/ceralive-power-broker"
  install -D -m 0755 "$src/ceralive-poweroff" "$root/usr/bin/ceralive-poweroff"
  ln -sfn ceralive-poweroff "$root/usr/bin/ceralive-reboot"
  for file in ceralive-power.socket ceralive-power.service ceralive-write-drain.service; do
    install -D -m 0644 "$src/$file" "$root/etc/systemd/system/$file"
  done
  install -D -m 0644 "$src/ceralive-power.sysusers.conf" "$root/usr/lib/sysusers.d/ceralive-power.conf"
  # The shutdown backstop: each target keeps its own forced action.
  local target dest
  for target in poweroff reboot halt; do
    dest="$root/etc/systemd/system/$target.target.d/60-ceralive-wait-for-writes.conf"
    install -D -m 0644 "$src/60-ceralive-wait-for-writes.conf" "$dest"
    printf 'JobTimeoutAction=%s-force\n' "$target" >> "$dest"
  done
  install -D -m 0644 "$src/60-ceralive-io-accounting.conf" "$root/etc/systemd/system/rauc.service.d/60-ceralive-io-accounting.conf"
  install -D -m 0644 "$src/60-ceralive-power-broker.rules" "$root/etc/polkit-1/rules.d/60-ceralive-power-broker.rules"
  setup_power_operators
  enable_service ceralive-power.socket
  enable_service ceralive-power.service
  enable_service ceralive-write-drain.service
}

# The operator group exists at build time so the socket's group resolves on
# first boot; the login user is its first member.
setup_power_operators() {
  getent group ceralive-power >/dev/null || groupadd --system ceralive-power
  if id -u ceralive >/dev/null 2>&1; then
    usermod -aG ceralive-power ceralive
  fi
}

# The unit is installed on both architectures from one source; x86's GRUB ESP
# lives at /boot/efi, while RK3588's boot-state FAT is mounted at /boot.
setup_rauc_activation() {
  local src="${CERALIVE_RUNTIME_SRC:-}" arch unit_dir="${CERALIVE_RAUC_ACTIVATE_UNIT_DIR:-/etc/systemd/system}"
  local helper_dir="${CERALIVE_RAUC_ACTIVATE_HELPER_DIR:-/usr/libexec/ceralive}"
  [[ -n "$src" ]] || die 'RAUC activation source directory missing'
  local artifact
  for artifact in ceralive-rauc-activate.sh ceralive-rauc-activate.service ceralive-rauc-arm@.service; do
    [[ -f "$src/$artifact" ]] || die "RAUC activation artifact missing: $src/$artifact"
  done
  arch="$(dpkg --print-architecture)" || die 'cannot detect target architecture for boot mount'
  case "$arch" in amd64|arm64) ;; *) die "unsupported activation architecture: $arch" ;; esac
  install -D -m 0755 "$src/ceralive-rauc-activate.sh" "$helper_dir/ceralive-rauc-activate"
  install -d -m 0755 "$unit_dir"
  if [[ "$arch" == amd64 ]]; then
    sed 's#RequiresMountsFor=/boot$#RequiresMountsFor=/boot/efi#; s#RequiresMountsFor=/data /boot$#RequiresMountsFor=/data /boot/efi#' \
      "$src/ceralive-rauc-activate.service" >"$unit_dir/ceralive-rauc-activate.service"
    sed 's#RequiresMountsFor=/boot$#RequiresMountsFor=/boot/efi#; s#RequiresMountsFor=/data /boot$#RequiresMountsFor=/data /boot/efi#' \
      "$src/ceralive-rauc-arm@.service" >"$unit_dir/ceralive-rauc-arm@.service"
  else
    install -m 0644 "$src/ceralive-rauc-activate.service" "$unit_dir/ceralive-rauc-activate.service"
    install -m 0644 "$src/ceralive-rauc-arm@.service" "$unit_dir/ceralive-rauc-arm@.service"
  fi
  chmod 0644 "$unit_dir/ceralive-rauc-activate.service" "$unit_dir/ceralive-rauc-arm@.service"
  enable_service ceralive-rauc-activate.service
}

# --- System-mode PipeWire (ADR-0010) ---------------------------------------
#
# WHY THIS FUNCTION EXISTS AT ALL, rather than an `enable_service pipewire.service`
# line above: Debian's `pipewire` and `wireplumber` packages ship USER units ONLY —
# /usr/lib/systemd/user/{pipewire.service,pipewire.socket,filter-chain.service} and
# /usr/lib/systemd/user/wireplumber.service, verified by `dpkg-deb -c` against the
# real trixie arm64 packages. There is no system unit to enable and none to drop in
# over. This device is a headless appliance with no login session, no seat and no
# XDG_RUNTIME_DIR, so the system instances are FIRST-PARTY artifacts under
# mkosi/runtime/pipewire/ and this is what installs them.
#
# Five things it establishes, and each is a stated requirement rather than a default:
#   1. a DEDICATED system user — the daemon and the session manager never run as
#      root. The Debian postinst creates the `pipewire` GROUP (for its packaged
#      /etc/security/limits.d file); the matching USER does not exist until here.
#   2. a FIXED runtime directory at /run/pipewire, 0750 pipewire:pipewire, declared
#      once in tmpfiles.d so three units cannot drift on the mode.
#   3. a GROUP-PERMISSIONED socket (0660) that admits the root-run cerastream.service
#      by construction and keeps every other unprivileged process out of the graph.
#   4. RT scheduling through the units' own Limit*= ceilings — no rtkit, which would
#      want polkit and a session this board does not have. NOTE the trap: the
#      packaged /etc/security/limits.d/25-pw-rlimits.conf grants the same values to
#      @pipewire and is INERT for a systemd service (pam_limits applies to PAM
#      sessions), so reading that file and concluding RT is handled would be wrong.
#   5. the USER units MASKED, so there is exactly one PipeWire on the box.
#
# PIPEWIRE_{UNIT,USER_UNIT,CONF,TMPFILES,DBUS}_DIR / WIREPLUMBER_CONF_DIR /
# CERASTREAM_PIPEWIRE_DROPIN_DIR override the install destinations for the offline
# contract suite.
setup_pipewire_system_mode() {
  log "installing system-mode PipeWire (dedicated user, group-permissioned socket at /run/pipewire, RT limits without rtkit, headless WirePlumber profile)"
  local src="${CERALIVE_RUNTIME_SRC:-}/pipewire"
  [[ -n "${CERALIVE_RUNTIME_SRC:-}" && -d "${src}" ]] \
    || die "pipewire runtime source not found: ${src} (is \$SRCDIR/runtime mounted?)"

  local artifact
  for artifact in pipewire.socket pipewire.service wireplumber.service \
                  10-ceralive-system.conf 10-ceralive-headless.conf \
                  ceralive-pipewire.tmpfiles.conf ceralive-pipewire-bluez.dbus.conf \
                  ceralive-cerastream-pipewire.dropin.conf \
                  ceralive-hdmirx-audio-watch.service \
                  ceralive-hdmirx-audio-watch.tmpfiles.conf; do
    [[ -f "${src}/${artifact}" ]] \
      || die "pipewire artifact not found: ${src}/${artifact} (is \$SRCDIR/runtime mounted?)"
  done
  for artifact in ceralive-audio-reprobe.sh ceralive-hdmirx-audio-watch.py; do
    [[ -f "${CERALIVE_RUNTIME_SRC}/${artifact}" ]] \
      || die "audio runtime script not found: ${CERALIVE_RUNTIME_SRC}/${artifact}"
  done

  [[ -f "${CERALIVE_RUNTIME_SRC}/ceralive-audio-reprobe.sh" ]] \
    || die "audio reprobe helper not found in runtime source"

  # 1. The dedicated system user. FAIL CLOSED: if it is somehow not created, the
  # units' User= would be unresolvable and systemd would refuse to start them — but
  # a silently root-running audio daemon is the failure this guards against, so the
  # uid is checked as well as the existence.
  local pw_user="${CERALIVE_PIPEWIRE_USER:-pipewire}"
  ensure_group "${pw_user}"
  if ! getent passwd "${pw_user}" >/dev/null; then
    useradd --system --gid "${pw_user}" --no-create-home \
      --home-dir /run/pipewire --shell /usr/sbin/nologin \
      --comment "PipeWire system-mode daemon (CeraLive)" "${pw_user}"
  fi
  getent passwd "${pw_user}" >/dev/null \
    || die "pipewire system user '${pw_user}' was not created — the audio daemon would have no non-root identity to run as"
  [[ "$(id -u "${pw_user}")" != "0" ]] \
    || die "pipewire system user '${pw_user}' resolves to uid 0 — the audio daemon must never run as root"

  # 2. The artifacts.
  local unit_dir="${PIPEWIRE_UNIT_DIR:-/etc/systemd/system}"
  local user_unit_dir="${PIPEWIRE_USER_UNIT_DIR:-/etc/systemd/user}"
  local pw_conf_dir="${PIPEWIRE_CONF_DIR:-/etc/pipewire/pipewire.conf.d}"
  local wp_conf_dir="${WIREPLUMBER_CONF_DIR:-/etc/wireplumber/wireplumber.conf.d}"
  local tmpfiles_dir="${PIPEWIRE_TMPFILES_DIR:-/etc/tmpfiles.d}"
  local dbus_dir="${PIPEWIRE_DBUS_DIR:-/etc/dbus-1/system.d}"
  local cerastream_dropin_dir="${CERASTREAM_PIPEWIRE_DROPIN_DIR:-/etc/systemd/system/cerastream.service.d}"

  install -D -m 0644 "${src}/pipewire.socket"     "${unit_dir}/pipewire.socket"
  install -D -m 0644 "${src}/pipewire.service"    "${unit_dir}/pipewire.service"
  install -D -m 0644 "${src}/wireplumber.service" "${unit_dir}/wireplumber.service"
  install -D -m 0644 "${src}/10-ceralive-system.conf"   "${pw_conf_dir}/10-ceralive-system.conf"
  install -D -m 0644 "${src}/10-ceralive-headless.conf" "${wp_conf_dir}/10-ceralive-headless.conf"
  install -D -m 0644 "${src}/ceralive-pipewire.tmpfiles.conf" "${tmpfiles_dir}/ceralive-pipewire.conf"
  install -D -m 0644 "${src}/ceralive-pipewire-bluez.dbus.conf" "${dbus_dir}/ceralive-pipewire-bluez.conf"
  install -D -m 0644 "${src}/ceralive-cerastream-pipewire.dropin.conf" \
    "${cerastream_dropin_dir}/40-pipewire.conf"
  install -D -m 0755 "${CERALIVE_RUNTIME_SRC}/ceralive-audio-reprobe.sh" \
    "${CERALIVE_LIBEXEC_DIR:-/usr/libexec/ceralive}/ceralive-audio-reprobe"

  # 3. Mask the packaged USER units. There is no user session on this appliance, so
  # they cannot start today — but "cannot start today" is a property of the image's
  # shape, not a guarantee, and the point of system mode is that exactly one PipeWire
  # exists. A /dev/null symlink is what `systemctl --global mask` writes; writing it
  # directly avoids depending on systemctl's user-scope behaviour inside a build
  # chroot, and it is VERIFIED rather than assumed, like mask_service.
  local libexec_dir="${CERALIVE_LIBEXEC_DIR:-/usr/libexec/ceralive}"
  # The card re-probe helper and the HDMI-RX watcher that calls it once the
  # receiver locks (WirePlumber probes that card before a source can answer).
  install -D -m 0755 "${CERALIVE_RUNTIME_SRC}/ceralive-audio-reprobe.sh" \
    "${libexec_dir}/ceralive-audio-reprobe"
  install -D -m 0755 "${CERALIVE_RUNTIME_SRC}/ceralive-hdmirx-audio-watch.py" \
    "${libexec_dir}/ceralive-hdmirx-audio-watch"
  install -D -m 0644 "${src}/ceralive-hdmirx-audio-watch.service" \
    "${unit_dir}/ceralive-hdmirx-audio-watch.service"
  install -D -m 0644 "${src}/ceralive-hdmirx-audio-watch.tmpfiles.conf" \
    "${tmpfiles_dir}/ceralive-hdmirx-audio-watch.conf"

  local user_unit
  install -d -m 0755 "${user_unit_dir}"
  for user_unit in pipewire.service pipewire.socket filter-chain.service wireplumber.service; do
    ln -sfn /dev/null "${user_unit_dir}/${user_unit}"
    [[ -L "${user_unit_dir}/${user_unit}" && "$(readlink "${user_unit_dir}/${user_unit}")" == "/dev/null" ]] \
      || die "user-scope mask did not land: ${user_unit_dir}/${user_unit} is not a symlink to /dev/null"
  done

  # 4. Enable the system instances. The socket is enabled as well as the service on
  # purpose: the socket gives the ordering edge that actually means "connectable"
  # (see pipewire.socket), while the service keeps the always-on audio meter's daemon
  # running from boot instead of waiting for a first client.
  enable_service pipewire.socket
  enable_service pipewire.service
  enable_service wireplumber.service
  enable_service ceralive-hdmirx-audio-watch.service
}

# Seven stock Debian/systemd units that this image either can NEVER satisfy or must
# not be gated on. Together they cost a shipped Rock 5B+ ~2 minutes of every boot
# and left two units permanently `failed`, so `systemctl is-system-running` read
# `degraded` forever — which hides genuinely new failures from an operator.
#
# 1-3. THE NETWORKD STACK (systemd-networkd.service/.socket/-wait-online.service).
# NetworkManager is this image's ONLY network stack. No `.network` file ships, so
# systemd-networkd manages ZERO links — `networkctl list` reports lo/eth0/wlan0 all
# `unmanaged` while `nmcli device status` shows eth0 `connected`. But
# systemd-networkd-wait-online is still pulled into network-online.target, where it
# can never be satisfied: on the board it burned its full hardcoded 120s default and
# exited 1 with the network completely up. Because a target only becomes active once
# EVERY ordering dependency reaches a terminal state — failure counts — that timeout
# held network-online.target to 2min 1.362s even though NetworkManager-wait-online
# had already SUCCEEDED at 19.3s. Everything behind the target inherited the delay,
# including ceralive-hostname.service and therefore ceralive.service: the operator
# could not reach the CeraUI web UI on port 80 AT ALL for two minutes after power-on.
#
# Masking systemd-networkd.service itself (not just wait-online) is deliberate and is
# what closes the resurrection path: its [Install] carries
# `Also=systemd-networkd-wait-online.service`, and `Also=` is applied UNCONDITIONALLY
# by `enable` — which is why Debian's own `90-systemd.preset` losing battle
# (`enable systemd-networkd.service` two lines above
# `disable systemd-networkd-wait-online.service`) ships wait-online ENABLED anyway.
#
# CRITICALLY, this does NOT touch interface naming. The `.link` files
# install_interface_naming writes are consumed by udev's BUILT-IN `net_setup_link`,
# which lives in systemd-udevd and is a completely separate mechanism from whether
# the networkd DAEMON runs. eth0/wlan0 renaming — and therefore SRTLA's `eth*`/`wlan*`
# bonding globs — are unaffected. Do NOT widen this to NetworkManager.service or systemd-udevd.
#
# 4. NetworkManager-wait-online.service is also structurally unusable for a device
# that is expected to boot without an uplink and establish connectivity later. Its
# packaged NetworkManager.service parent carries
# `Also=NetworkManager-wait-online.service`, so masking the waiter itself is what
# prevents a later enable or first-boot preset from resurrecting the 60-second gate.
#
# 5. systemd-machine-id-commit.service exists solely to persist a machine-id that an
# initrd generated on a TMPFS. This image never does that. It used to be worse than
# inert: `ceralive-migrate-data` bind-mounted /data/ceralive/machine-id onto
# /etc/machine-id, which SATISFIED the unit's `ConditionPathIsMountPoint=`, so it ran
# every boot and failed every boot with `/etc/machine-id is not on a temporary file
# system` (the bind source is real ext4 on /data). That bind is gone —
# ceralive-machine-id.service now COMMITS the validated id to the rootfs file instead
# — so the condition is no longer satisfied and the unit would skip cleanly. The mask
# STAYS: it costs nothing, and it is what keeps this true if a future mechanism ever
# reintroduces a mount at that path.
#
# 6. dnsmasq.service is the STANDALONE Debian unit, enabled by package preset and
# never wired up by this repo. It always fails `failed to create listening socket for
# port 53: Address already in use`, because systemd-resolved owns port 53 by design
# (the /etc/resolv.conf stub-symlink architecture). This is NOT NetworkManager's
# hotspot dnsmasq: NM spawns its own dnsmasq CHILD PROCESS for `ipv4.method shared`
# AP mode, reading /etc/NetworkManager/dnsmasq-shared.d — it never starts this unit,
# and the `dnsmasq` package stays installed so that child still has its binary.
#
# 7. chrony-wait.service blocks multi-user.target for ~21s running
# `chronyc waitsync 0 0.1 0.0 1` — it waits for NTP to converge to within 0.1s. It is
# the second-largest single unit in `systemd-analyze blame` and becomes the tallest
# remaining pole once the networkd stall above is gone. Nothing on this device orders
# itself after `time-sync.target` or `chrony-wait.service` — not
# ceralive-tls-firstboot.service (which generates the per-device self-signed cert),
# not ceralive-healthcheck.service, not RAUC, not nginx, not ceralive.service. The
# apparent "cert is generated after the clock synced" safety today is an ACCIDENT of
# the very 2-minute networkd stall being removed here, not a contract: there is no
# ordering edge between the two units, so masking removes no guarantee that ever
# existed. chronyd itself is untouched and still steps the clock (`makestep 1 3`);
# only the boot-readiness GATE goes away. Never mask chrony.service.
# One edge did exist: systemd orders every OnCalendar= timer after
# time-sync.target. Without the waiter that target is reached with the clock
# still at the build date, so persistent timers ran on every boot;
# setup_clock_gated_timers holds them back without a boot gate.
#
# 8. nftables.service loads Debian's empty ruleset with `flush ruleset` and flushes
# again when it stops. First-boot preset-all enables it, and a package upgrade
# restarts it on a running box. That removes every table loaded since boot: the
# ingress firewall, the backend fence, Tailscale's loopback limits, uplink sharing
# and NetworkManager's hotspot NAT. Each of those has its own loader, so nothing
# here needs this unit.
suppress_unusable_boot_units() {
  log "masking structural wait-online gates and stock units this image cannot use (networkd stack, machine-id commit, standalone dnsmasq, chrony-wait, nftables flush, gpt-auto generator)"
  local svc
  for svc in \
    systemd-networkd.service \
    systemd-networkd.socket \
    systemd-networkd-wait-online.service \
    NetworkManager-wait-online.service \
    systemd-machine-id-commit.service \
    dnsmasq.service \
    chrony-wait.service \
    nftables.service
  do
    mask_service "${svc}"
  done

  # Mask systemd-gpt-auto-generator: every mount (/boot, /data, root=PARTLABEL)
  # is explicit in /etc/fstab or the kernel cmdline and rootfs/data use
  # linux-generic GPT types, so this generator emits zero units. Left unmasked,
  # it still probes /dev/mmcblk1 synchronously on every `systemctl daemon-reload`,
  # stalling PID 1 in do_wait behind continuous SD writeback past the 44 s
  # hardware watchdog even with vm.dirty_bytes = 64 MiB.
  local gen_dir="${CERALIVE_GENERATOR_DIR:-}"
  if [[ -z "${gen_dir}" ]]; then
    if [[ -n "${CERALIVE_MASK_UNIT_DIR:-}" ]]; then
      gen_dir="${CERALIVE_MASK_UNIT_DIR}-generators"
    else
      gen_dir="/etc/systemd/system-generators"
    fi
  fi
  mkdir -p "${gen_dir}"
  ln -sfn /dev/null "${gen_dir}/systemd-gpt-auto-generator"
  [[ -L "${gen_dir}/systemd-gpt-auto-generator" && "$(readlink "${gen_dir}/systemd-gpt-auto-generator")" == "/dev/null" ]] \
    || die "generator mask did not land: ${gen_dir}/systemd-gpt-auto-generator is not a symlink to /dev/null"
}

# ---------------------------------------------------------------------------
# Boot healthcheck (task 29): install the COMMITTED canonical artifacts (single
# source of truth) instead of re-embedding stripped heredoc twins. Mirrors
# customize/services.sh::install_healthcheck_service. CERALIVE_RUNTIME_SRC must
# point at the runtime/ source dir (postinst: "${SRCDIR}/runtime"; customize:
# "${SERVICES_DIR}/../runtime").
# ---------------------------------------------------------------------------
setup_boot_healthcheck() {
  log "installing boot healthcheck (ceralive-healthcheck.service — gates rauc mark-good)"
  local src="${CERALIVE_RUNTIME_SRC:-}"
  [[ -n "${src}" && -f "${src}/ceralive-healthcheck.sh" ]] \
    || die "boot healthcheck source not found: ${src}/ceralive-healthcheck.sh (is \$SRCDIR/runtime mounted?)"
  mkdir -p /usr/local/bin
  install -m 0755 "${src}/ceralive-healthcheck.sh" /usr/local/bin/ceralive-healthcheck.sh
  install -m 0644 "${src}/ceralive-healthcheck.service" /etc/systemd/system/ceralive-healthcheck.service
  install -m 0644 "${src}/ceralive-mark-good.service" /etc/systemd/system/ceralive-mark-good.service
  install -D -m 0755 "${src}/ceralive-trial-retry.py" /usr/libexec/ceralive/ceralive-trial-retry
  install -m 0644 "${src}"/ceralive-trial-retry.{service,timer} /etc/systemd/system/
  enable_service ceralive-trial-retry.timer
  enable_service ceralive-mark-good.service
  enable_service ceralive-healthcheck.service
  [[ -f "${src}/ceralive-partlabel-guard.service" ]] \
    || die "PARTLABEL guard unit source not found: ${src}/ceralive-partlabel-guard.service"
  install -m 0644 "${src}/ceralive-partlabel-guard.service" /etc/systemd/system/ceralive-partlabel-guard.service
  enable_service ceralive-partlabel-guard.service
}
# ---------------------------------------------------------------------------
# avahi-daemon restart hardening (defense-in-depth mDNS reliability): stock Debian's
# avahi-daemon.service ships NO Restart= directive, so ANY signal or crash leaves
# avahi-daemon — and therefore <hostname>.local mDNS — permanently dead until the
# next reboot. Confirmed live on real hardware: the daemon was killed by SIGUSR2
# (status=12/USR2 -> result 'signal'), with NRestarts=0 (no restart policy active).
# Operators reach the device by <hostname>.local (docs/FIRST-BOOT.md + the
# deterministic first-boot unique-hostname service), so bake an ADDITIVE drop-in
# that makes systemd auto-restart the daemon after any non-clean exit. The signal
# SOURCE (a CeraUI udev rule's overly-broad pkill) is fixed separately in the CeraUI
# repo (root cause); this is the systemd-level defense-in-depth against ANY future
# cause. Installed from the committed standalone artifact under CERALIVE_RUNTIME_SRC
# (like setup_tls_proxy's nginx drop-in), never inlined here.
# AVAHI_DROPIN_DIR overrides the drop-in directory for the offline unit test.
# ---------------------------------------------------------------------------
setup_avahi_restart() {
  log "hardening avahi-daemon restart policy (additive Restart=on-failure drop-in for mDNS reliability)"
  local src="${CERALIVE_RUNTIME_SRC:-}"
  [[ -n "${src}" && -f "${src}/avahi-daemon-restart.dropin.conf" ]] \
    || die "avahi-restart source not found: ${src}/avahi-daemon-restart.dropin.conf (is \$SRCDIR/runtime mounted?)"
  local dropin_dir="${AVAHI_DROPIN_DIR:-/etc/systemd/system/avahi-daemon.service.d}"
  mkdir -p "${dropin_dir}"
  install -m 0644 "${src}/avahi-daemon-restart.dropin.conf" "${dropin_dir}/10-ceralive-restart.conf"
}

# ---------------------------------------------------------------------------
# ceralive.service -> cerastream.service boot ordering (soft hint, defense against a
# real boot race): ceralive.service's initPipelines() boot step connects to
# cerastream's control socket exactly once, so if cerastream isn't up yet the
# connection fails permanently for that boot. Confirmed live: cerastream.service
# started ~2 minutes AFTER ceralive.service in one boot instance, and
# `systemctl show ceralive -p After` had NO mention of cerastream.service. Bake an
# ADDITIVE drop-in on the ceralive.service unit (shipped by the CeraUI .deb, like
# 10-data-persistence / 20-paseto-public-key) that adds After=cerastream.service.
# ORDERING-ONLY — never Requires=: ceralive.service must still boot into its
# "engine unavailable" degraded state (CeraUI helpers/boot-guard.ts::guardNonCritical)
# if cerastream is genuinely absent/masked, and After= on an out-of-transaction unit
# is a harmless no-op. Installed from the committed standalone artifact under
# CERALIVE_RUNTIME_SRC (like setup_avahi_restart / setup_tls_proxy), never inlined.
# CERASTREAM_ORDERING_DROPIN_DIR overrides the drop-in directory for the offline unit test.
# ---------------------------------------------------------------------------
setup_cerastream_ordering() {
  log "ordering ceralive.service after cerastream.service (additive After= boot-ordering drop-in; no hard dependency)"
  local src="${CERALIVE_RUNTIME_SRC:-}"
  [[ -n "${src}" && -f "${src}/ceralive-cerastream-ordering.dropin.conf" ]] \
    || die "cerastream-ordering source not found: ${src}/ceralive-cerastream-ordering.dropin.conf (is \$SRCDIR/runtime mounted?)"
  local dropin_dir="${CERASTREAM_ORDERING_DROPIN_DIR:-/etc/systemd/system/ceralive.service.d}"
  mkdir -p "${dropin_dir}"
  install -m 0644 "${src}/ceralive-cerastream-ordering.dropin.conf" "${dropin_dir}/30-cerastream-ordering.conf"
}

# ---------------------------------------------------------------------------
# cerastream.service start limit off. The engine package gives up for good after
# five failed starts in 60 s, and nothing on the device starts a `failed` engine
# again, so an engine whose start fails for half a minute stayed away until the
# box was restarted. With the drop-in it keeps trying every RestartSec=5.
# Installed from the committed artifact under CERALIVE_RUNTIME_SRC, like
# setup_cerastream_ordering.
# CERASTREAM_RESTART_DROPIN_DIR overrides the drop-in directory for the offline unit test.
# ---------------------------------------------------------------------------
setup_cerastream_restart() {
  log "removing the cerastream.service start limit (additive StartLimitIntervalSec=0 drop-in)"
  local src="${CERALIVE_RUNTIME_SRC:-}"
  [[ -n "${src}" && -f "${src}/ceralive-cerastream-restart.dropin.conf" ]] \
    || die "cerastream-restart source not found: ${src}/ceralive-cerastream-restart.dropin.conf (is \$SRCDIR/runtime mounted?)"
  local dropin_dir="${CERASTREAM_RESTART_DROPIN_DIR:-/etc/systemd/system/cerastream.service.d}"
  mkdir -p "${dropin_dir}"
  install -m 0644 "${src}/ceralive-cerastream-restart.dropin.conf" "${dropin_dir}/50-ceralive-restart.conf"
}

# ---------------------------------------------------------------------------
# ceralive.service watchdog margin. The CeraUI .deb ships WatchdogSec=30s with
# WatchdogSignal=SIGKILL and KillMode=mixed, and the backend pulses every
# WATCHDOG_USEC/2 from its main loop. A kill takes srtla_send with the cgroup,
# so a 15-30 s main-loop stall ends a live stream until an operator Stop. This
# drop-in raises only WatchdogSec to 90 s (pulse every 45 s, tolerated stall
# about 45-90 s); signal, kill mode and restart policy stay as packaged. The app
# layer removes it again unless the installed CeraUI unit sets one plain
# WatchdogSec under 90 s (app/mkosi.postinst.chroot::gate_ceralive_watchdog_margin,
# fail closed). Installed from the
# committed artifact under CERALIVE_RUNTIME_SRC, like setup_cerastream_ordering.
# CERALIVE_WATCHDOG_DROPIN_DIR overrides the drop-in directory for the offline unit test.
# ---------------------------------------------------------------------------
setup_ceralive_watchdog_margin() {
  log "widening the ceralive.service watchdog to 90 s (additive WatchdogSec drop-in)"
  local src="${CERALIVE_RUNTIME_SRC:-}"
  [[ -n "${src}" && -f "${src}/ceralive-watchdog-margin.dropin.conf" ]] \
    || die "watchdog-margin source not found: ${src}/ceralive-watchdog-margin.dropin.conf (is \$SRCDIR/runtime mounted?)"
  local dropin_dir="${CERALIVE_WATCHDOG_DROPIN_DIR:-/etc/systemd/system/ceralive.service.d}"
  mkdir -p "${dropin_dir}"
  install -m 0644 "${src}/ceralive-watchdog-margin.dropin.conf" "${dropin_dir}/60-watchdog-margin.conf"
}

# ---------------------------------------------------------------------------
# RTMP ingest gateway (Todo 14): bake the PINNED MediaMTX relay.
#
# Build-time FETCH of a pinned MediaMTX release (declarative pin: rtmp-gateway/
# mediamtx.recipe.conf) for the TARGET architecture, verified against a per-arch
# sha256 pin — the build FAILS CLOSED on any checksum mismatch. Stages the single
# static binary to /usr/local/bin/mediamtx, the committed RTMP-only config to
# /etc/mediamtx.yml, and the unit to
# /etc/systemd/system/ceralive-rtmp-gateway.service, then enables it.
#
# The relay is a SINGLE-PURPOSE LAN ingest: it accepts a publish at path
# `publish/live` over RTMP (:1935) OR SRT (:4001) and serves that SAME path on
# loopback so cerastream can pull it — `rtmpsrc rtmp://127.0.0.1/publish/live` or
# `srt://127.0.0.1:4001?streamid=read:publish/live` (app=publish, stream=live —
# HARDCODED in cerastream crates/cerastream-core/src/sources/spec.rs). Every other
# MediaMTX protocol (RTSP/HLS/WebRTC/MoQ/API/metrics/pprof/playback) is disabled in
# mediamtx.yml. MediaMTX's built-in SRT server terminates the SRT leg directly
# (Todo 14 B2): cerastream pulls the SRT read stream on loopback, exactly as it
# pulls RTMP — one MediaMTX process owns both ingest protocols.
#
# Runs INSIDE the target-arch chroot, so `dpkg --print-architecture` yields the
# image arch and curl/tar/sha256sum are present (shared.list: curl + ca-certificates
# + coreutils tar/sha256sum). Network is available — same as the apt install step.
#
# CERALIVE_RUNTIME_SRC must point at the runtime/ source dir. Test seams:
#   MEDIAMTX_RECIPE        — override recipe path (default rtmp-gateway/mediamtx.recipe.conf)
#   MEDIAMTX_ARCH          — override detected target arch (default dpkg --print-architecture)
#   MEDIAMTX_LOCAL_TARBALL — use a local tarball instead of fetching (offline verify)
#   MEDIAMTX_DESTROOT      — install-path prefix (default empty = real /usr,/etc; tests use a tmpdir)
# ---------------------------------------------------------------------------
setup_rtmp_gateway() {
  log "installing RTMP ingest gateway (ceralive-rtmp-gateway.service — pinned MediaMTX LAN publish/live relay)"
  local src="${CERALIVE_RUNTIME_SRC:-}/rtmp-gateway"
  local recipe="${MEDIAMTX_RECIPE:-${src}/mediamtx.recipe.conf}"
  [[ -n "${CERALIVE_RUNTIME_SRC:-}" && -f "${recipe}" ]] \
    || die "rtmp-gateway recipe not found: ${recipe} (is \$SRCDIR/runtime mounted?)"
  [[ -f "${src}/mediamtx.yml" ]] \
    || die "rtmp-gateway config not found: ${src}/mediamtx.yml"
  [[ -f "${src}/ceralive-rtmp-gateway.service" ]] \
    || die "rtmp-gateway unit not found: ${src}/ceralive-rtmp-gateway.service"

  # Load the declarative PIN (KEY=value only).
  local MEDIAMTX_VERSION="" MEDIAMTX_URL_TEMPLATE=""
  # shellcheck source=/dev/null
  source "${recipe}"
  [[ -n "${MEDIAMTX_VERSION}" ]]      || die "${recipe}: MEDIAMTX_VERSION is required"
  [[ -n "${MEDIAMTX_URL_TEMPLATE}" ]] || die "${recipe}: MEDIAMTX_URL_TEMPLATE is required"

  # Target architecture — the chroot IS the image arch.
  local arch="${MEDIAMTX_ARCH:-}"
  if [[ -z "${arch}" ]]; then
    command -v dpkg >/dev/null 2>&1 || die "dpkg not found — cannot resolve target architecture for MediaMTX fetch"
    arch="$(dpkg --print-architecture)"
  fi
  case "${arch}" in
    amd64 | arm64) ;;
    *) die "unsupported architecture for MediaMTX: '${arch}' (recipe pins amd64 + arm64 only)" ;;
  esac

  # Resolve the per-arch sha256 pin (indirect expansion of MEDIAMTX_SHA256_<arch>).
  local sha_var="MEDIAMTX_SHA256_${arch}"
  local expected="${!sha_var:-}"
  [[ -n "${expected}" ]] || die "${recipe}: missing ${sha_var} pin for arch '${arch}'"

  local tmpdir
  tmpdir="$(mktemp -d)"
  local tarball="${tmpdir}/mediamtx.tar.gz"

  # Fetch the pinned tarball (or use a local one for offline verification).
  local local_tarball="${MEDIAMTX_LOCAL_TARBALL:-}"
  if [[ "${CERALIVE_SEALED_APT:-0}" == 1 || -n "${CERALIVE_SEALED_MEDIAMTX_SHA256:-}" ]]; then
    [[ "${CERALIVE_SEALED_MEDIAMTX_SHA256:-}" == "${expected}" ]] \
      || { rm -rf "${tmpdir}"; die "sealed MediaMTX object is missing or differs from the public recipe pin"; }
    local_tarball="${CERALIVE_RUNTIME_SRC}/../.image-inputs/${CERALIVE_SEALED_MEDIAMTX_SHA256}"
  fi
  if [[ -n "${local_tarball}" ]]; then
    [[ -f "${local_tarball}" ]] \
      || { rm -rf "${tmpdir}"; die "MEDIAMTX_LOCAL_TARBALL not a file: ${local_tarball}"; }
    cp "${local_tarball}" "${tarball}"
  else
    command -v curl >/dev/null 2>&1 || { rm -rf "${tmpdir}"; die "curl not found — cannot fetch MediaMTX"; }
    local url="${MEDIAMTX_URL_TEMPLATE//\{ver\}/${MEDIAMTX_VERSION}}"
    url="${url//\{arch\}/${arch}}"
    log "fetching MediaMTX ${MEDIAMTX_VERSION} (${arch}) from ${url}"
    curl -fsSL --retry 3 --retry-all-errors -o "${tarball}" "${url}" \
      || { rm -rf "${tmpdir}"; die "MediaMTX fetch failed: ${url}"; }
  fi

  # FAIL CLOSED on checksum mismatch — this is the pin gate.
  local actual
  actual="$(sha256sum "${tarball}" | awk '{print $1}')"
  if [[ "${actual}" != "${expected}" ]]; then
    rm -rf "${tmpdir}"
    die "MediaMTX ${MEDIAMTX_VERSION} (${arch}) sha256 MISMATCH — build fails closed. expected=${expected} actual=${actual}"
  fi
  log "MediaMTX ${MEDIAMTX_VERSION} (${arch}) sha256 verified: ${actual}"

  # Extract the static binary and its licence from the verified tarball.
  tar -xzf "${tarball}" -C "${tmpdir}" mediamtx \
    || { rm -rf "${tmpdir}"; die "MediaMTX tarball missing 'mediamtx' binary member"; }
  if ! tar -xzf "${tarball}" -C "${tmpdir}" LICENSE || [[ ! -s "${tmpdir}/LICENSE" ]]; then
    rm -rf "${tmpdir}"
    die "MediaMTX tarball missing its LICENSE text"
  fi

  # Stage binary + config + unit. install -D creates parents; DESTROOT is empty in
  # production (absolute /usr,/etc) and a tmpdir in the offline self-test.
  local destroot="${MEDIAMTX_DESTROOT:-}"
  install -D -m 0755 "${tmpdir}/mediamtx" "${destroot}/usr/local/bin/mediamtx"
  # MIT asks for the notice with every copy. The doc prunes keep only files named "copyright".
  install -D -m 0644 "${tmpdir}/LICENSE" "${destroot}/usr/share/doc/mediamtx/copyright"
  install -D -m 0644 "${src}/mediamtx.yml" "${destroot}/etc/mediamtx.yml"
  install -D -m 0644 "${src}/ceralive-rtmp-gateway.service" "${destroot}/etc/systemd/system/ceralive-rtmp-gateway.service"
  rm -rf "${tmpdir}"

  enable_service ceralive-rtmp-gateway.service
}

# No daemon is started in the build chroot. Reject incompatible systemd images.
# systemctl is on PATH in the chroot; the systemd binary itself is not
# (/usr/lib/systemd/systemd), and both print the same "systemd N" first line.
setup_power_button() {
  local src="${CERALIVE_RUNTIME_SRC:?}/power-button"
  local version
  version="$(systemctl --version | head -n 1 | awk '{print $2}')"
  [[ "$version" =~ ^[0-9]+$ && "$version" -ge 251 ]] || die "power button requires systemd >=251"
  install -D -m 0644 "$src/button.py" /usr/local/lib/ceralive-button/button.py
  install -D -m 0644 "$src/ceralive-button.service" /etc/systemd/system/ceralive-button.service
  install -D -m 0644 "$src/60-ceralive-button.conf" /etc/systemd/logind.conf.d/60-ceralive-button.conf
  install -D -m 0644 "$src/ceralive-button.tmpfiles.conf" /usr/lib/tmpfiles.d/ceralive-button.conf
  enable_service ceralive-button.service
}

# Replaces the nginx TLS front and gives the backend one fenced internal port.
setup_button_ingress() {
  local src="${CERALIVE_RUNTIME_SRC:?}/button-ingress"
  local dest="${BUTTON_INGRESS_ROOT:-}"
  local file
  for file in ingress.py cleanup.py backend.nft; do
    install -D -m 0644 "$src/$file" "$dest/usr/local/lib/ceralive-button-ingress/$file"
  done
  for file in ceralive-button-ingress.service ceralive-button-backend-fence.service; do
    install -D -m 0644 "$src/$file" "$dest/etc/systemd/system/$file"
  done
  install -D -m 0644 "$src/50-button-ingress.conf" "$dest/etc/systemd/system/ceralive.service.d/50-button-ingress.conf"
  # nginx would compete for 443. Keep its installed config for rollback only.
  mask_service nginx.service
  enable_service ceralive-button-ingress.service
}

# Stock pstore owns archiving and acknowledgement in every rootfs slot.
setup_reset_evidence() {
  local src="${CERALIVE_RUNTIME_SRC:-}" dest="${PSTORE_DESTROOT:-}"
  [[ -n "$src" && -f "$src/ceralive-pstore-rotate.sh" ]] || die "pstore runtime source not found"
  install -D -m 0755 "${src}/ceralive-pstore-rotate.sh" "${dest}/usr/lib/ceralive/ceralive-pstore-rotate"
  install -D -m 0644 "${src}/ceralive-pstore.conf" "${dest}/etc/systemd/pstore.conf.d/60-ceralive.conf"
  install -D -m 0644 "${src}/ceralive-pstore.service.conf" "${dest}/etc/systemd/system/systemd-pstore.service.d/60-ceralive.conf"
  install -D -m 0644 "${src}/ceralive-pstore.tmpfiles.conf" "${dest}/etc/tmpfiles.d/ceralive-pstore.conf"
  install -D -m 0644 "${src}/ceralive-pstore-tmpfiles.service.conf" "${dest}/etc/systemd/system/systemd-tmpfiles-setup.service.d/60-ceralive-pstore.conf"
  enable_service systemd-pstore.service
  # PMIC power-on source per boot; a no-op on boards without an RK806.
  install -D -m 0755 "${src}/ceralive-reset-witness.sh" "${dest}/usr/lib/ceralive/ceralive-reset-witness"
  install -D -m 0644 "${src}/ceralive-reset-witness.service" "${dest}/etc/systemd/system/ceralive-reset-witness.service"
  enable_service ceralive-reset-witness.service
}
