#!/usr/bin/env bash
#
# install-boot.sh — build-time installer for the CeraLive A/B bootloader
# integration (RAUC bootloader=custom on the RK3588 vendor U-Boot; decision D3).
#
# Board specifics are NEVER hardcoded: they arrive as environment variables that
# the orchestrator (lib/orchestrate.sh) resolves from the board+family manifest
# (lib/resolve.sh) and forwards via mkosi `--environment`:
#   SERIAL_CONSOLE   family manifest  serial_console  (e.g. ttyS2:1500000)
#   DTB_NAME         board  manifest  dtb_name        (e.g. rk3588-rock-5b-plus.dtb)
#   BOARD_ID         board  manifest  board_id        (e.g. rock-5b-plus)
#   COMPATIBLE_STRING  orchestrator   ceralive-<board-slug> (e.g. ceralive-rock-5b-plus)
#   SINGLE_SLOT_FALLBACK  board manifest single_slot_fallback (true|false)
#
# TWO install targets, because the bits live in two places and need different
# tooling (see mkosi/platform/boot/README.md):
#
#   rootfs <chroot=/>      USERSPACE bits into the rootfs slot. NO mkimage needed:
#                          - /usr/bin/ceralive-boot-state               (state helper)
#                          - /usr/lib/ceralive/boot-state-core.sh       (shared A/B core)
#                          - /usr/lib/rauc/ceralive-rauc-boot-adapter   (RAUC backend)
#                          - /etc/rauc/system.conf                      (bootloader=custom)
#                          - /etc/fstab                                 (shared p1 at /boot)
#                          - ceralive-boot-fat-check.service             (shared FAT check)
#                          Invoked from platform/mkosi.finalize via mkosi-chroot.
#
#   boot-partition <dir>   FAT BOOT PARTITION bits into <dir> (the mounted p1 boot).
#                          NEEDS mkimage (u-boot-tools) — a HOST tool here:
#                          - boot.scr        (compiled from boot.scr.cmd)
#                          - cera_board.env  (rendered console/fdtfile/board_id)
#                          - boot_state.txt  (initial A/B state seed)
#                          - recovery.scr    (cross-partition manual recovery)
#                          Invoked by the disk assembler / the offline test.
#
# Self-contained: the rootfs path runs INSIDE the image (mkosi-chroot) where the
# repo's lib/common.sh is absent, so this script carries its own helpers. Strict,
# no `|| true` swallowing.
#
# shellcheck shell=bash

set -euo pipefail

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

log()  { printf '[install-boot] %s\n' "$*" >&2; }
die()  { printf '[install-boot] ERROR: %s\n' "$*" >&2; exit 1; }

# Board specifics from the environment (manifest-resolved). Empty = hard error for
# the values the boot path genuinely needs; we refuse to ship a half-board image.
BOARD_ID="${BOARD_ID:-}"
DTB_NAME="${DTB_NAME:-}"
SERIAL_CONSOLE="${SERIAL_CONSOLE:-}"
SINGLE_SLOT_FALLBACK="${SINGLE_SLOT_FALLBACK:-false}"
BOOT_ATTEMPTS="${CERALIVE_BOOT_ATTEMPTS:-3}"

# RAUC system compatible — read verbatim from the orchestrator (T12 single source
# of truth: ceralive-<board-slug>). NO family/board default here: a value computed
# locally could disagree with the signed bundle and reject every OTA. Empty is a
# hard error at install time (install_rootfs guard).
COMPATIBLE="${COMPATIBLE_STRING:-}"

# console= value for kernel/U-Boot: the manifest uses `ttyS2:1500000`; the kernel
# console form is `ttyS2,1500000`. Rewrite the ':' separator to ','.
console_value() {
  [[ -n "${SERIAL_CONSOLE}" ]] || die "SERIAL_CONSOLE is empty (manifest serial_console) — cannot render boot console"
  printf '%s' "${SERIAL_CONSOLE/:/,}"
}

# Self-contained twin of lib/common.sh::partlabel_prefix / resolve_partlabel (the
# rootfs target runs inside the chroot, where lib/ is not mounted — same reason
# this script carries its own log()/die()). CERALIVE_BENCH_LABELS=1 is the opt-in
# bench overlay: it must reach EVERY PARTLABEL this installer writes (the RAUC
# slot devices, the shared /boot fstab entry and the compiled U-Boot selectors),
# because a relabelled GPT whose selector still asks for `rootfs_a` does not boot.
partlabel_prefix() {
  [[ "${CERALIVE_BENCH_LABELS:-0}" == "1" ]] && printf 'x'
  return 0
}

resolve_partlabel() {
  printf '%s%s' "$(partlabel_prefix)" "${1:?resolve_partlabel needs a partition role}"
}

# relabel_selector <src> <dest> — copy a U-Boot selector source, rewriting the
# rootfs PARTLABEL it assigns. `setenv cera_root <label>` is the ONLY place a
# selector names one; the bootargs line reads ${cera_root} back out.
relabel_selector() {
  sed "s|setenv cera_root rootfs_|setenv cera_root $(partlabel_prefix)rootfs_|g" "$1" >"$2"
}

# field_selector <src> <dest> — the selector that may reach boards in the field through
# ceralive-boot-script-sync: the source minus its `flashed-images-only` regions. Nothing
# boots boot.scr.prev when a replaced selector fails, so a region that changes boot
# behaviour ships only on freshly flashed cards until a tested fallback exists.
field_selector() {
  local opens closes
  opens="$(grep -c '^# >>> flashed-images-only$' "$1" || true)"
  closes="$(grep -c '^# <<< flashed-images-only$' "$1" || true)"
  [[ "${opens}" == "${closes}" ]] || die "unbalanced flashed-images-only markers in $1"
  sed '/^# >>> flashed-images-only$/,/^# <<< flashed-images-only$/d' "$1" >"$2"
  ! grep -q 'flashed-images-only' "$2" || die "flashed-images-only marker left in the field selector"
}

# render <template> <dest> — substitute @CONSOLE@/@DTB_NAME@/@BOARD_ID@ placeholders.
render() {
  local tmpl="$1" dest="$2" console; console="$(console_value)"
  [[ -f "${tmpl}" ]] || die "template not found: ${tmpl}"
  sed -e "s|@CONSOLE@|${console}|g" \
      -e "s|@DTB_NAME@|${DTB_NAME}|g" \
      -e "s|@BOARD_ID@|${BOARD_ID}|g" \
      "${tmpl}" >"${dest}"
}

# render_env <template> <dest> — like render, but DROP comment + blank lines so the
# result is pure KEY=value. cera_board.env is imported by U-Boot `env import -t`,
# which has no comment syntax and would turn a stray `# ...` line into junk vars.
render_env() {
  local tmpl="$1" dest="$2"
  render "${tmpl}" "${dest}.raw"
  grep -vE '^[[:space:]]*(#|$)' "${dest}.raw" >"${dest}"
  rm -f "${dest}.raw"
}

# ---------------------------------------------------------------------------
# rootfs — install the userspace bits into the image (chroot). No mkimage here.
# ROOT (default empty = the chroot's /) optionally prefixes every install path so
# the same installer can populate a staging dir for tests/evidence without root.
# ---------------------------------------------------------------------------
install_rootfs() {
  local root="${ROOT:-}"
  [[ -n "${COMPATIBLE}" ]] || die "COMPATIBLE_STRING is unset/empty — the orchestrator must export ceralive-<board-slug> (board-specific); refusing to write a system.conf the signed bundle would reject"
  log "installing RAUC custom bootloader backend + state helper into the rootfs${root:+ (ROOT=${root})}"

  # The state helper is a thin persistence adapter over the SHARED A/B core; both
  # must land or the helper cannot resolve its core on the device.
  install -D -m 0644 "${SCRIPT_DIR}/../boot-state-core.sh"           "${root}/usr/lib/ceralive/boot-state-core.sh"
  install -D -m 0755 "${SCRIPT_DIR}/ceralive-boot-state.sh"          "${root}/usr/bin/ceralive-boot-state"
  install -D -m 0755 "${SCRIPT_DIR}/ceralive-rauc-boot-adapter.sh"   "${root}/usr/lib/rauc/ceralive-rauc-boot-adapter"
  install -D -m 0755 "${SCRIPT_DIR}/../../runtime/rauc/ceralive-post-install" "${root}/usr/lib/rauc/ceralive-post-install"
  install -D -m 0755 "${SCRIPT_DIR}/../../runtime/rauc/ceralive-pre-install" "${root}/usr/lib/rauc/ceralive-pre-install"

  # RAUC system.conf — bootloader=custom wired to our backend. Slots referenced by
  # PARTLABEL (frozen contract: never FS-UUID). The B slot is omitted for
  # single-slot media (contract §4) so RAUC never targets a non-existent partition.
  local slot_a slot_b
  slot_a="$(resolve_partlabel rootfs_a)"
  slot_b="$(resolve_partlabel rootfs_b)"
  log "writing ${root}/etc/rauc/system.conf (bootloader=custom, compatible=${COMPATIBLE}, single_slot=${SINGLE_SLOT_FALLBACK}, slots=${slot_a}/${slot_b})"
  mkdir -p "${root}/etc/rauc"
  {
    cat <<EOF
[system]
compatible=${COMPATIBLE}
bootloader=custom
data-directory=/data/ceralive/rauc
activate-installed=false

[streaming]
sandbox-user=ceralive-ota
send-headers=boot-id;transaction-id

[handlers]
# The pinned RAUC 1.15.2 delegates the four state/primary operations to this script
# AND calls get-current, which the adapter already implements. That call is the
# one behavioural difference from the bookworm 1.8 this image used to target:  # suite-literal-ok: records the RAUC behaviour of the previously targeted suite
# 1.8 read rauc.slot= itself and never invoked get-current, so the adapter's
# implementation was dead forward-compat code; on 1.11+ it is live. No change
# was needed — it was written for exactly this — but do not delete it as unused.
# BOOT_ORDER and per-slot attempt counters live on the FAT boot partition
# because the staged vendor U-Boot has no persistent fw_setenv (decision D3).
bootloader-custom-backend=/usr/lib/rauc/ceralive-rauc-boot-adapter
pre-install=/usr/lib/rauc/ceralive-pre-install
post-install=/usr/lib/rauc/ceralive-post-install

[keyring]
path=/etc/rauc/ceralive-keyring.pem

[slot.rootfs.0]
device=/dev/disk/by-partlabel/${slot_a}
type=ext4
bootname=A
EOF
    if [[ "${SINGLE_SLOT_FALLBACK}" != "true" ]]; then
      cat <<EOF

[slot.rootfs.1]
device=/dev/disk/by-partlabel/${slot_b}
type=ext4
bootname=B
EOF
    fi
    cat <<EOF

[slot.certs.0]
device=/data/ceralive/certs/.rauc-certs-slot
type=raw
EOF
  } >"${root}/etc/rauc/system.conf"
  chmod 0644 "${root}/etc/rauc/system.conf"

  local fstab="${root}/etc/fstab"
  local boot_label boot_mount boot_device boot_device_unit
  boot_label="$(resolve_partlabel boot)"
  boot_mount="PARTLABEL=${boot_label} /boot vfat rw,nodev,nosuid,noexec,umask=0077,shortname=mixed,errors=remount-ro,x-systemd.wants=ceralive-boot-fat-check.service 0 0"
  mkdir -p "${root}/etc" "${root}/boot"
  touch "${fstab}"
  if grep -qE '^[[:space:]]*[^#[:space:]][^[:space:]]*[[:space:]]+/boot[[:space:]]+' "${fstab}"; then
    grep -Fxq "${boot_mount}" "${fstab}" \
      || die "${fstab} already has a conflicting /boot mount; shared boot_state.txt requires ${boot_mount}"
  else
    printf '%s\n' "${boot_mount}" >>"${fstab}"
  fi

  # The mount waits for this check via Wants= and After=. A checker failure
  # leaves the original mount path available to boot and update consumers.
  boot_device="/dev/disk/by-partlabel/${boot_label}"
  boot_device_unit="$(systemd-escape --path --suffix=device "${boot_device}")"
  install -D -m 0755 "${SCRIPT_DIR}/check-boot-fat.py" "${root}/usr/libexec/ceralive/check-boot-fat"
  mkdir -p "${root}/etc/systemd/system"
  cat >"${root}/etc/systemd/system/ceralive-boot-fat-check.service" <<UNIT
[Unit]
Description=Check the shared FAT boot partition
DefaultDependencies=no
After=${boot_device_unit} systemd-fsck-root.service local-fs-pre.target
Before=shutdown.target
Conflicts=shutdown.target
ConditionKernelCommandLine=!fsck.mode=skip

[Service]
Type=oneshot
RemainAfterExit=yes
TimeoutStartSec=20s
ExecStart=-/usr/libexec/ceralive/check-boot-fat ${boot_device}
UNIT

  log "rootfs bootloader integration installed"
}

# ---------------------------------------------------------------------------
# boot-partition <dir> — render+compile the FAT-boot-partition artifacts into <dir>.
# Needs mkimage (u-boot-tools) to compile boot.scr; if absent, we copy the .cmd
# source and FAIL unless --allow-uncompiled is given (the device needs boot.scr).
# ---------------------------------------------------------------------------
install_boot_partition() {
  local dest="" allow_uncompiled="false"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --allow-uncompiled) allow_uncompiled="true"; shift ;;
      *)
        [[ -z "${dest}" ]] || die "boot-partition: unexpected arg '$1'"
        dest="$1"; shift
        ;;
    esac
  done
  [[ -n "${dest}" ]] || die "boot-partition: destination dir is required"
  [[ -n "${DTB_NAME}" ]] || die "DTB_NAME is empty (manifest dtb_name) — cannot render boot config"
  mkdir -p "${dest}"

  log "rendering board env (console=$(console_value) fdtfile=${DTB_NAME} board_id=${BOARD_ID})"
  render_env "${SCRIPT_DIR}/cera_board.env.tmpl" "${dest}/cera_board.env"

  log "seeding boot_state.txt (single_slot=${SINGLE_SLOT_FALLBACK}, attempts=${BOOT_ATTEMPTS})"
  if [[ "${SINGLE_SLOT_FALLBACK}" == "true" ]]; then
    CERALIVE_BOOT_STATE_FILE="${dest}/boot_state.txt" CERALIVE_BOOT_ATTEMPTS="${BOOT_ATTEMPTS}" \
      bash "${SCRIPT_DIR}/ceralive-boot-state.sh" init --attempts "${BOOT_ATTEMPTS}" --single-slot
  else
    CERALIVE_BOOT_STATE_FILE="${dest}/boot_state.txt" CERALIVE_BOOT_ATTEMPTS="${BOOT_ATTEMPTS}" \
      bash "${SCRIPT_DIR}/ceralive-boot-state.sh" init --attempts "${BOOT_ATTEMPTS}"
  fi

  # <dest> is mcopy'd wholesale into the FAT partition, so the relabelled sources
  # are staged OUTSIDE it. With the overlay off the committed sources are compiled
  # in place, byte for byte as before.
  local boot_src="${SCRIPT_DIR}/boot.scr.cmd" recovery_src="${SCRIPT_DIR}/recovery.scr.cmd"
  local relabelled=""
  if [[ -n "$(partlabel_prefix)" ]]; then
    relabelled="$(mktemp -d)"
    log "bench PARTLABEL overlay active — selectors will boot $(resolve_partlabel rootfs_a)/$(resolve_partlabel rootfs_b)"
    relabel_selector "${boot_src}"     "${relabelled}/boot.scr.cmd"
    relabel_selector "${recovery_src}" "${relabelled}/recovery.scr.cmd"
    boot_src="${relabelled}/boot.scr.cmd"
    recovery_src="${relabelled}/recovery.scr.cmd"
  fi

  # The copy shipped in the rootfs for ceralive-boot-script-sync leaves out the
  # `flashed-images-only` regions of the selector (see field_selector).
  local field_dir=""
  if [[ "${CERALIVE_SELECTOR_VARIANT:-flashed}" == "field" ]]; then
    field_dir="$(mktemp -d)"
    field_selector "${boot_src}" "${field_dir}/boot.scr.cmd"
    boot_src="${field_dir}/boot.scr.cmd"
  fi

  if command -v mkimage >/dev/null 2>&1; then
    log "compiling automatic and manual recovery scripts (mkimage)"
    mkimage -A arm64 -O linux -T script -C none -n "CeraLive A/B selector" \
      -d "${boot_src}" "${dest}/boot.scr" >&2 || return 1
    mkimage -A arm64 -O linux -T script -C none -n "CeraLive A/B recovery" \
      -d "${recovery_src}" "${dest}/recovery.scr" >&2 || return 1
  else
    cp -a "${boot_src}" "${dest}/boot.scr.cmd"
    cp -a "${recovery_src}" "${dest}/recovery.scr.cmd"
    if [[ "${allow_uncompiled}" == "true" ]]; then
      log "WARN mkimage not found — staged boot.scr.cmd source (compile later); --allow-uncompiled set"
    else
      die "mkimage (u-boot-tools) not found — cannot compile boot.scr. Install u-boot-tools or pass --allow-uncompiled."
    fi
  fi

  if [[ -n "${relabelled}" ]]; then
    rm -rf "${relabelled}"
  fi
  if [[ -n "${field_dir}" ]]; then
    rm -rf "${field_dir}"
  fi

  log "boot-partition artifacts staged in ${dest}"
}

# boot-payload <dir> — compile the boot.scr shipped in the rootfs and write it, with its
# SHA-256 line, to <dir>. The image build injects <dir> into the rootfs slot image so
# ceralive-boot-script-sync can update boards that only take RAUC bundles.
#
# This is the FIELD selector (field_selector), not the boot partition's copy. <dir> also
# gets boot.scr.keep: the SHA-256 of the body (the bytes after the 64-byte mkimage
# header) of the selector a freshly flashed card carries, followed by the bodies that
# earlier flashed images carried (flashed-selector-bodies.txt). The sync leaves a
# boot.scr with any of those bodies in place, so it never replaces a flashed selector,
# this build's or an older one, with the field one.
install_boot_payload() {
  local dest="${1:-}" stage flashed history="${SCRIPT_DIR}/flashed-selector-bodies.txt"
  local body recorded
  [[ -n "${dest}" ]] || die "boot-payload: destination dir is required"
  [[ -r "${history}" ]] || die "boot-payload: ${history} is missing"
  recorded="$(awk '!/^[[:space:]]*(#|$)/ { print $1 }' "${history}")" \
    || die "boot-payload: cannot read ${history}"
  [[ -n "${recorded}" ]] || die "boot-payload: ${history} lists no selector body"
  grep -qvxE '[0-9a-f]{64}' <<<"${recorded}" \
    && die "boot-payload: ${history} has a line that is not a SHA-256"
  command -v mkimage >/dev/null 2>&1 \
    || die "mkimage (u-boot-tools) not found — cannot compile the boot.scr shipped in the rootfs"
  stage="$(mktemp -d)"
  flashed="$(mktemp -d)"
  CERALIVE_SELECTOR_VARIANT=field install_boot_partition "${stage}" \
    && CERALIVE_SELECTOR_VARIANT=flashed install_boot_partition "${flashed}" \
    || { rm -rf "${stage}" "${flashed}"; die "boot-payload: boot.scr compilation failed"; }
  body="$(tail -c +65 "${flashed}/boot.scr" | sha256sum | awk '{ print $1 }')" || body=""
  [[ "${body}" =~ ^[0-9a-f]{64}$ ]] \
    || { rm -rf "${stage}" "${flashed}"; die "boot-payload: cannot hash the flashed selector body"; }
  mkdir -p "${dest}"
  install -m 0644 "${stage}/boot.scr" "${dest}/boot.scr"
  (cd "${dest}" && sha256sum boot.scr >boot.scr.sha256)
  rm -rf "${stage}" "${flashed}"
  printf '%s\n%s\n' "${body}" "${recorded}" | awk '!seen[$0]++' >"${dest}/boot.scr.keep"
  chmod 0644 "${dest}/boot.scr.keep"
  log "boot.scr payload staged in ${dest}"
}

usage() {
  cat >&2 <<EOF
Usage: install-boot.sh <target> [args]
  rootfs                         install RAUC backend + state helper + system.conf
                                 (run inside the image via mkosi-chroot)
  boot-partition <dir> [--allow-uncompiled]
                                 render boot.scr + recovery.scr + cera_board.env
                                 + boot_state.txt into <dir> (the FAT partition)
  boot-payload <dir>             compile the field boot.scr + SHA-256, and the body
                                 hashes of this and earlier flashed selectors
                                 (boot.scr.keep), into <dir> for the rootfs
                                 (ceralive-boot-script-sync)

Board specifics come from the environment (manifest-resolved + orchestrator):
  SERIAL_CONSOLE DTB_NAME BOARD_ID SINGLE_SLOT_FALLBACK COMPATIBLE_STRING
EOF
}

main() {
  local target="${1:-}"; shift || true
  case "${target}" in
    rootfs)          install_rootfs ;;
    boot-partition)  install_boot_partition "$@" ;;
    boot-payload)    install_boot_payload "$@" ;;
    -h|--help|"")    usage; [[ -n "${target}" ]] ;;
    *) usage; die "unknown target '${target}'" ;;
  esac
}

main "$@"
