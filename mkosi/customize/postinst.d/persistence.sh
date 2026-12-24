#!/usr/bin/env bash
#
# postinst.d/persistence.sh — what survives a slot swap, and what must not change
# outside one.
#
# Sourced by customize/postinst-lib.sh (never executed). One concern seen from
# both sides of the A/B boundary:
#
#   * setup_data_persistence  the /data skeleton, the first-boot migration and
#                             the bind mounts that keep config, logs and WiFi
#                             profiles ACROSS a RAUC slot swap — plus
#                             /usr/local/bin/ceralive-update, the entrypoint
#                             that performs the swap.
#   * the three DIAGNOSABILITY installers (journald retention, the persistent
#                             machine-id, the one-time journal-dir migration).
#                             They live here because all three are statements
#                             about what /data holds and what survives a slot
#                             swap; machine-id in particular USED to be part of
#                             setup_data_persistence and was moved out because a
#                             validated identity needs its own ordered unit.
#   * freeze_boot_packages    the apt-mark holds + name+version pin that stop the
#                             boot stack changing WITHOUT one, because
#                             docs/partition-contract.md rule 3 puts
#                             kernel/DTB/initrd inside the slot.
#   * setup_slot_sync         installs /usr/libexec/ceralive/ceralive-slot-sync
#                             (task 26) — the verified local rsync mirror of the
#                             booted slot onto the other, lagged one — plus its
#                             oneshot unit and rsync exclude list. Called from
#                             configure_services() (postinst.d/services.sh),
#                             not from this module's own callers, the same
#                             cross-module pattern hardware.sh's setup_*
#                             functions already use.
#
# They are the same contract read forwards and backwards — state is persistent
# because the rootfs is disposable, and the rootfs is only safely disposable
# because apt cannot rewrite the boot stack underneath a committed slot.
#
# CALL ORDER IS NOT DEFINED HERE. freeze_boot_packages must run LAST in the
# runtime executor's main(), after every apt transaction in that layer; that
# ordering lives in mkosi.images/runtime/mkosi.postinst.chroot and moving the
# definition into this module does not touch it.
#
# resolve_partlabel: deliberately NOT re-implemented here. There are exactly
# three copies of that resolver in the repo (lib/common.sh, the entry
# postinst-lib.sh, and platform/boot/install-boot.sh) and a fourth would be one
# more place for the bench-label overlay to drift. This module is always sourced
# through the entry, which provides it.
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


# A separate helper permits rendering and APT config tests without touching the host.
install_bounded_apt_metadata() {
  local root="${1%/}"
  mkdir -p "$root/var/lib/apt/lists" "$root/etc/apt/apt.conf.d"
  local entry='tmpfs /var/lib/apt/lists tmpfs nosuid,nodev,noexec,size=192M,mode=0755 0 0'
  if ! grep -Fxq "$entry" "$root/etc/fstab" 2>/dev/null; then
    printf '%s\n' "$entry" >>"$root/etc/fstab"
  fi
  printf 'Dir::Cache::pkgcache "";\nDir::Cache::srcpkgcache "";\n' >"$root/etc/apt/apt.conf.d/82bounded-metadata"
}

# --- 12. Persist user-mutable state on /data (verbatim, postinst section 12) -
setup_data_persistence() {
  local data_root="/data" data_partlabel
  data_partlabel="$(resolve_partlabel data)"
  local workdir="/opt/ceralive" nm_conn="/etc/NetworkManager/system-connections"
  # The app layer keeps image-owned copies of CeraUI's working-dir helpers here
  # (mkosi.images/app/mkosi.postinst.chroot::keep_ceraui_workdir_helpers).
  local ceraui_helpers="/usr/libexec/ceralive/ceraui-workdir"

  log "persisting CeraLive state on ${data_root} (config/logs/wifi/srtla)"

  local grow_order="" boot_mount=/boot boot_unit=boot.mount
  if [[ "${SINGLE_SLOT_FALLBACK:-false}" == false ]]; then
    grow_order=",x-systemd.after=ceralive-grow-data.service,x-systemd.requires=ceralive-grow-data.service"
    if [[ "${FAMILY:-}" == x86_64 || "${ARCH:-}" == amd64 ]]; then
      boot_mount=/boot/efi
      boot_unit=boot-efi.mount
    fi
  fi
  if ! grep -qE "^[^#]*[[:space:]]${data_root}[[:space:]]" /etc/fstab 2>/dev/null; then
    mkdir -p "${data_root}"
    printf 'PARTLABEL=%s\t%s\text4\tdefaults,noatime,nofail,x-systemd.growfs%s\t0\t2\n' \
      "${data_partlabel}" "${data_root}" "$grow_order" >>/etc/fstab
  fi

  install -D -m 0755 "${CERALIVE_RUNTIME_SRC:?}/ceralive-data-diagnostic.sh" /usr/libexec/ceralive/ceralive-data-diagnostic
  install -D -m 0755 "${CERALIVE_RUNTIME_SRC:?}/ceralive-attention.py" /usr/libexec/ceralive/ceralive-attention
  mkdir -p /etc/systemd/system/multi-user.target.wants
  ln -sfn ../ceralive-attention.service /etc/systemd/system/multi-user.target.wants/ceralive-attention.service
  # VT8 belongs to attention; tty1/tty2 remain independent rescue logins.
  ln -sfn /dev/null /etc/systemd/system/getty@tty8.service
  ln -sfn /dev/null /etc/systemd/system/autovt@tty8.service
  local diagnostic_unit
  for diagnostic_unit in ceralive-attention.service ceralive-data-diagnostic.socket ceralive-data-diagnostic@.service; do
    install -m 0644 "${CERALIVE_RUNTIME_SRC:?}/${diagnostic_unit}" "/etc/systemd/system/${diagnostic_unit}"
  done
  [[ "${BOARD_ID:-}" != rock-5b-plus ]] || install_bounded_apt_metadata /
  if [[ -n "$grow_order" ]]; then
    mkdir -p /etc/systemd/system/ceralive-migrate-data.service.d
    install -D -m 0755 "${CERALIVE_RUNTIME_SRC:?}/ceralive-grow-data.sh" /usr/libexec/ceralive/ceralive-grow-data
    cat >/etc/systemd/system/ceralive-grow-data.service <<UNIT
[Unit]
Description=Grow persistent data partition to the boot disk capacity
DefaultDependencies=no
Wants=systemd-udev-settle.service
After=systemd-udev-settle.service
Requires=${boot_unit}
After=${boot_unit}
Before=data.mount

[Service]
Type=oneshot
ExecStart=/usr/libexec/ceralive/ceralive-grow-data ${data_partlabel} ${boot_mount}
RemainAfterExit=yes
UNIT
    cat >/etc/systemd/system/ceralive-migrate-data.service.d/data-growth.conf <<UNIT
[Unit]
Requires=systemd-growfs@data.service
After=systemd-growfs@data.service

[Service]
ExecStartPre=/usr/libexec/ceralive/ceralive-data-ready --finish ${boot_mount}
UNIT

    install -D -m 0644 "${CERALIVE_RUNTIME_SRC:?}/ceralive-data-capacity-lib.sh" /usr/libexec/ceralive/ceralive-data-capacity-lib.sh
    install -D -m 0755 "${CERALIVE_RUNTIME_SRC:?}/ceralive-data-ready.sh" /usr/libexec/ceralive/ceralive-data-ready
    cat >/etc/systemd/system/ceralive-data-ready.service <<UNIT
[Unit]
Description=Verify persistent data readiness for health and updates
Wants=ceralive-attention.service ceralive-grow-data.service data.mount systemd-growfs@data.service
After=ceralive-grow-data.service data.mount systemd-growfs@data.service

[Service]
Type=oneshot
ExecStart=/usr/libexec/ceralive/ceralive-data-ready --check ${boot_mount}
ExecStartPost=-/usr/bin/systemctl stop ceralive-data-diagnostic.socket
TimeoutStartSec=30s
Restart=no
RemainAfterExit=yes
UNIT
    # fstab starts fsck as a sibling of the mount. It must not repair-write a
    # refused card while the mount itself is still waiting for partition growth.
    # The default preen gives up on damage it is not sure about ("RUN fsck
    # MANUALLY"). Both slots share /data, so the box would then come up without
    # its app on every start. Repair instead, as slot-sync does for its target.
    # systemd takes this answer only from the kernel command line, and a flashed
    # card keeps its boot script: give this one process its own.
    local data_fsck
    data_fsck=$(systemd-escape --path --template=systemd-fsck@.service "/dev/disk/by-partlabel/${data_partlabel}")
    mkdir -p "/etc/systemd/system/${data_fsck}.d"
    cat >"/etc/systemd/system/${data_fsck}.d/data-growth.conf" <<'UNIT'
[Unit]
Requires=ceralive-grow-data.service
After=ceralive-grow-data.service

[Service]
Environment=SYSTEMD_PROC_CMDLINE=fsck.repair=yes
UNIT
    # Gate update owners without adding a hard SSH/rescue dependency.
    # SSH still requires enablement and a successful persistent-identity guard.
    local consumer
    for consumer in ceralive-healthcheck ceralive rauc rauc-hawkbit-updater; do
      mkdir -p "/etc/systemd/system/${consumer}.service.d"
      cat >"/etc/systemd/system/${consumer}.service.d/data-ready.conf" <<'UNIT'
[Unit]
Requires=ceralive-data-ready.service
After=ceralive-data-ready.service

[Service]
ExecStartPre=/usr/libexec/ceralive/ceralive-data-ready
UNIT
    done
  fi

  mkdir -p /usr/local/sbin
  cat >/usr/local/sbin/ceralive-migrate-data <<EOF
#!/bin/bash
# CeraLive first-boot data migration + /data skeleton. Idempotent; re-runs and
# A/B slot swaps preserve user state but refresh CeraUI build stamps.
set -euo pipefail
DATA="${data_root}"
WORKDIR="${workdir}"
NM_CONN="${nm_conn}"
CERAUI_HELPERS="${ceraui_helpers}"
EOF
  cat >>/usr/local/sbin/ceralive-migrate-data <<'EOF'

log() { logger -t ceralive-migrate -- "$*" 2>/dev/null || true; echo "ceralive-migrate: $*"; }

seed_missing() {
    local src=$1 dest=$2 rc=0 changes
    shift 2
    rsync -aAX --ignore-existing --fsync "$@" -- "$src" "$dest" || rc=$?
    case "$rc" in
        0) return 0 ;;
        23) log 'WARN: partial migration transfer, retrying without ACLs and xattrs' ;;
        *) return "$rc" ;;
    esac
    rsync -a --ignore-existing --fsync "$@" -- "$src" "$dest" || return 1
    # A partial transfer can publish a file before reporting a metadata error.
    # Verify its bytes and ordinary archive attributes before retiring a source.
    # Directory imports intentionally keep differing, operator-owned profiles.
    if [[ "$src" != */ ]]; then
        changes=$(rsync -acni "$@" -- "$src" "$dest") || return 1
        [[ -z "$changes" ]] || { log "ERROR: incomplete migration of ${src##*/}"; return 1; }
    fi
}

[ -d "$DATA" ] || { log "ERROR: $DATA missing (data partition not mounted?)"; exit 1; }

mkdir -p "$DATA/ceralive" "$DATA/log" "$DATA/nm/system-connections" "$DATA/srtla"
# OTA (task 41): RAUC bundle download dir + the rendered per-device hawkBit
# updater config dir, BOTH on /data (never the rootfs slot). The updater config
# carries the DDI token → 0700.
mkdir -p "$DATA/ceralive/rauc-downloads" "$DATA/ceralive/hawkbit-updater"
chmod 0755 "$DATA/ceralive" "$DATA/log" "$DATA/srtla" "$DATA/ceralive/rauc-downloads"
chmod 0700 "$DATA/nm" "$DATA/nm/system-connections" "$DATA/ceralive/hawkbit-updater"

# Tailscale state (only on images that ship tailscaled): root-only, on /data so
# the node identity survives A/B slot changes; bound over /var/lib/tailscale.
# Enrollment keys stay root-only, outside tailscaled's account-owned state.
# NON-FATAL by design: this script gates every /data bind, so a problem here may
# cost remote access but must never stop the box's own persistence.
if [ -x /usr/local/sbin/tailscaled ]; then
    { mkdir -p "$DATA/tailscale" && chmod 0700 "$DATA/tailscale"; } \
        || log "WARN: could not prepare $DATA/tailscale; remote access may not work"
    { { [ ! -L "$DATA/tailscale-enroll" ] || rm -f "$DATA/tailscale-enroll"; } \
        && mkdir -p "$DATA/tailscale-enroll" && chown 0:0 "$DATA/tailscale-enroll" \
        && chmod 0700 "$DATA/tailscale-enroll"; } \
        || log "WARN: could not prepare $DATA/tailscale-enroll; remote access enrollment may not work"
fi

# Cert-rotation store (task 42): persistent intermediate/leaf certs + the staging
# dir a rotation bundle's install hook drops candidates into. The .rauc-certs-slot
# placeholder is the [slot.certs.0] device referenced by /etc/rauc/system.conf so a
# cert-rotation .raucb can target it without a reflash. On /data → survives A/B.
mkdir -p "$DATA/ceralive/certs/incoming"
chmod 0755 "$DATA/ceralive/certs" "$DATA/ceralive/certs/incoming"
[ -e "$DATA/ceralive/certs/.rauc-certs-slot" ] || : >"$DATA/ceralive/certs/.rauc-certs-slot"

# ONE-TIME legacy config migration: /etc/ceralive/config.json -> /data, then drop
# the legacy copy so /data is the single source of truth. rsync publishes a
# completed file by rename. Flush its directory before unlinking the source on
# the other filesystem; after a reset either copy can finish the migration.
# The image's copy belongs to the login account, and ceralive-ssh-firstboot
# refuses settings another account can write. So the copy does not take over the
# owner: rsync creates it as root, the user running this script, and it is root's
# before the rename shows it under its final name (mode kept). A chown afterwards
# could be cut off by a reset, and the next run would leave the file as it is.
if [ -f /etc/ceralive/config.json ] && [ ! -e "$DATA/ceralive/config.json" ] && [ ! -L "$DATA/ceralive/config.json" ]; then
    log "migrating legacy /etc/ceralive/config.json -> $DATA/ceralive/config.json"
    seed_missing /etc/ceralive/config.json "$DATA/ceralive/" --no-owner --no-group
    sync "$DATA/ceralive"
    rm -f /etc/ceralive/config.json
fi

# Seed the CeraUI working dir + /var/log + NM connections before the binds shadow
# them (missing entries can be seeded again after rollback). "public" is the frontend
# static-serving symlink ($WORKDIR/public -> /var/www/ceralive) the CeraUI .deb
# ships; the $DATA/ceralive:$WORKDIR bind below shadows it, so it must be seeded
# onto /data or the frontend 404s. Archive mode copies the symlink itself (never the bulk
# /var/www asset tree, which stays on the rootfs to track image/OTA updates); the
# -L guards catch a target-absent symlink and never clobber an existing /data entry.
if [ -d "$WORKDIR" ] && ! mountpoint -q "$WORKDIR"; then
    for f in "$WORKDIR"/*.json "$WORKDIR/revision" "$WORKDIR/public"; do
        [ -e "$f" ] || [ -L "$f" ] || continue
        base="$(basename "$f")"
        # The update preset pair is seeded below as one unit, never one file alone.
        case "$base" in update-settings.json|update-image-channel.json) continue ;; esac
        if [ -e "$DATA/ceralive/$base" ] || [ -L "$DATA/ceralive/$base" ]; then
            continue
        fi
        if [ "$base" = revision ]; then
            # Rollback can leave this label absent. It must not block the binds.
            seed_missing "$f" "$DATA/ceralive/" || log "WARN: could not seed CeraUI revision"
        else
            seed_missing "$f" "$DATA/ceralive/"
        fi
    done
    # Release update preset (postinst.d/update-preset.sh): CeraUI reads the two
    # files together, so seed them only when the image carries both and /data has
    # neither. A box that already saved any update settings keeps all of its own
    # choices; half a preset would mix its old auto-update flags with our channel.
    us="update-settings.json" uc="update-image-channel.json"
    if [ -f "$WORKDIR/$us" ] && [ -f "$WORKDIR/$uc" ] \
       && [ ! -e "$DATA/ceralive/$us" ] && [ ! -L "$DATA/ceralive/$us" ] \
       && [ ! -e "$DATA/ceralive/$uc" ] && [ ! -L "$DATA/ceralive/$uc" ]; then
        log "seeding the update preset pair onto $DATA/ceralive"
        cp -a "$WORKDIR/$us" "$DATA/ceralive/.$us.seed"
        cp -a "$WORKDIR/$uc" "$DATA/ceralive/.$uc.seed"
        # Flush the contents before the renames make them visible, so a power cut
        # right after first boot cannot leave an empty or partial preset file.
        sync "$DATA/ceralive/.$us.seed" "$DATA/ceralive/.$uc.seed"
        # The sidecar first: CeraUI treats a settings file without a sidecar as a
        # pre-sidecar install and migrates it, so it must never see that state.
        mv -f "$DATA/ceralive/.$uc.seed" "$DATA/ceralive/$uc"
        mv -f "$DATA/ceralive/.$us.seed" "$DATA/ceralive/$us"
        sync "$DATA/ceralive"
    elif [ -f "$WORKDIR/$us" ] && [ -f "$WORKDIR/$uc" ] \
       && [ ! -e "$DATA/ceralive/$us" ] && [ ! -L "$DATA/ceralive/$us" ] \
       && [ -f "$DATA/ceralive/$uc" ] && [ ! -L "$DATA/ceralive/$uc" ] \
       && cmp -s "$WORKDIR/$uc" "$DATA/ceralive/$uc"; then
        # Power was lost between the two renames above: finish the same pair.
        log "completing an interrupted update preset seed"
        cp -a "$WORKDIR/$us" "$DATA/ceralive/.$us.seed"
        sync "$DATA/ceralive/.$us.seed"
        mv -f "$DATA/ceralive/.$us.seed" "$DATA/ceralive/$us"
        sync "$DATA/ceralive"
    fi
    # Programs CeraUI runs from its working dir (captive-portal-window.py). The
    # bind hides the .deb's copy, so link each one to the image-owned copy the app
    # layer keeps outside it. A link, not a copy, so that after an OTA the box runs
    # the helper of its new slot.
    #
    # When the kept copy is the installed ceralive-device's own file (its bytes
    # match the md5sums record for exactly opt/ceralive/<name> of the installed
    # instance, as dpkg-query reports it), whatever else is there is replaced by
    # the link: a regular file left by another image's CeraUI (the previous
    # image's copy after an OTA), a copy of the same bytes, or a link elsewhere.
    # Otherwise (an in-place CeraUI package upgrade on this slot changed the
    # helper, or dpkg cannot name one installed instance or one valid record) only
    # absent and dangling entries are (re)linked: a regular file then belongs to
    # the upgraded package, which dpkg wrote through the bind, and stays (logged).
    #
    # Order of a replacement, each step safe to stop after:
    #   1. a regular file whose bytes differ from the kept copy is hard-linked,
    #      no-clobber, to its final name .<name>.pre-link.<its md5> (one per
    #      distinct content; an existing name is never overwritten);
    #   2. a symlink to the kept copy is created, no-clobber, at a fresh name
    #      .<name>.link-XXXXXX next to the entry;
    #   3. that symlink is renamed over the entry.
    # If step 1 fails (logged), steps 2 and 3 still run: the stale helper breaks
    # the box now, while the kept file only serves a manual rollback, and the
    # old bytes can be rebuilt from their package.
    # The old bytes are never held only under a temporary name. A stop after 2
    # leaves a symlink to the kept copy, which the next boot removes (only
    # symlinks with that name pattern whose target is exactly the kept copy).
    # An older image without a kept copy that this box rolls back to finds a
    # dangling link and nothing there relinks it; support then restores the
    # kept file whose md5 that slot's package records.
    #
    # The block acts only when $DATA and $DATA/ceralive are real directories (no
    # symlink anywhere in the path) owned by the user running it (root at boot)
    # and writable by nobody else, so no other user can change the directory
    # between the checks and the writes.
    # Optional: a failed check, unlink, link or rename is logged and the migration
    # goes on, so it can never hold back the binds that need this script to
    # succeed. A real directory in the way is never touched.
    helpers_dir="$DATA/ceralive" helpers_anchored=1 p="$DATA/ceralive"
    helpers_uid="$(id -u)"
    case "$DATA" in /*) ;; *) helpers_anchored="" ;; esac
    while [ -n "$helpers_anchored" ] && [ -n "$p" ] && [ "$p" != / ]; do
        if [ -L "$p" ] || [ ! -d "$p" ]; then helpers_anchored=""; break; fi
        if [ "$p" = "$DATA" ] || [ "$p" = "$helpers_dir" ]; then
            owner_mode="$(stat -c '%u %a' -- "$p" 2>/dev/null)" || owner_mode=""
            if [ "${owner_mode%% *}" != "$helpers_uid" ] \
               || ! printf '%s' "${owner_mode#* }" | grep -Eqx '[0-7]{3,4}' \
               || [ $(( 0${owner_mode#* } & 022 )) -ne 0 ]; then
                helpers_anchored=""; break
            fi
        fi
        p="${p%/*}"
    done
    [ -n "$helpers_anchored" ] \
        || log "WARNING: $helpers_dir or a parent is a symlink, not a directory, or writable by another user; CeraUI's working-dir helpers are not linked"
    helper_sums="$(dpkg-query --control-show ceralive-device md5sums 2>/dev/null)" || helper_sums=""
    for f in "$CERAUI_HELPERS"/*; do
        [ -n "$helpers_anchored" ] || break
        [ -f "$f" ] || continue
        name="${f##*/}"
        dest="$helpers_dir/$name"
        # readlink's own newline keeps the comparison exact (a command
        # substitution would strip trailing newlines from the target).
        want_target="$(printf '%s\nx' "$f")"
        # A symlink to the kept copy left by a replacement stopped before step 3.
        for l in "$helpers_dir/.$name.link-"*; do
            [ -L "$l" ] || continue
            [ "$(readlink -- "$l" 2>/dev/null; printf x)" = "$want_target" ] || continue
            rm -f -- "$l" 2>/dev/null || log "WARNING: cannot remove the leftover link $l"
        done
        target="$(readlink -- "$dest" 2>/dev/null; printf x)" || target=""
        if [ -L "$dest" ] && [ -e "$dest" ] && [ "$target" = "$want_target" ]; then
            continue
        fi
        if [ -L "$dest" ] || [ ! -d "$dest" ]; then
            why=""
            have="$(md5sum < "$f" 2>/dev/null | awk '{ print $1 }')" || have=""
            if [ -z "$helper_sums" ]; then
                why="dpkg-query has no md5sums for one installed ceralive-device"
            else
                want="$(printf '%s\n' "$helper_sums" | awk -v p="opt/ceralive/$name" '
                    length($0) == length(p) + 34 && substr($0, 33, 2) == "  " && substr($0, 35) == p \
                        && substr($0, 1, 32) ~ /^[0-9a-f]+$/ { n++; d = substr($0, 1, 32) }
                    END { if (n == 1) print d }')" || want=""
                if [ -z "$want" ]; then
                    why="the installed ceralive-device has no single md5sums record for opt/ceralive/$name"
                elif [ "${#have}" -ne 32 ] || [ "$have" != "$want" ]; then
                    why="the image copy $f is not the installed ceralive-device's opt/ceralive/$name"
                fi
            fi
            tmp=""
            if [ -z "$why" ]; then
                tmp="$(mktemp -u "$helpers_dir/.$name.link-XXXXXX" 2>/dev/null)" || tmp=""
                case "$tmp" in "$helpers_dir/.$name.link-"??????) ;; *) tmp="" ;; esac
                if [ -z "$tmp" ]; then
                    why="no temporary name could be made in $helpers_dir"
                    log "WARNING: cannot name a temporary link in $helpers_dir"
                fi
            fi
            if [ -n "$tmp" ]; then
                log "pointing $dest at the image copy $f, the installed ceralive-device's helper"
                # 1. Keep the old bytes under their final name first.
                if [ -f "$dest" ] && [ ! -L "$dest" ]; then
                    old="$(md5sum < "$dest" 2>/dev/null | awk '{ print $1 }')" || old=""
                    if [ "${#old}" -eq 32 ] && [ "$old" != "$have" ]; then
                        kept="$helpers_dir/.$name.pre-link.$old"
                        if [ -f "$kept" ] && [ ! -L "$kept" ] \
                           && [ "$(md5sum < "$kept" 2>/dev/null | awk '{ print $1 }')" = "$old" ]; then
                            log "the replaced $dest is already kept as $kept"
                        elif ln -T -- "$dest" "$kept" 2>/dev/null; then
                            log "keeping the replaced $dest as $kept"
                        else
                            log "WARNING: cannot keep the replaced $dest as $kept"
                        fi
                    elif [ "${#old}" -ne 32 ]; then
                        log "WARNING: cannot read the replaced $dest to keep it"
                    fi
                fi
                # 2 and 3. A fresh symlink (ln without -f never overwrites),
                # renamed over the entry.
                if ! ln -sT -- "$f" "$tmp" 2>/dev/null; then
                    log "WARNING: cannot create the temporary link $tmp; $dest stays as it is"
                elif ! mv -fT -- "$tmp" "$dest"; then
                    log "WARNING: cannot replace $dest with a link to $f; CeraUI may run another build's helper"
                    if [ -L "$tmp" ] && [ "$(readlink -- "$tmp" 2>/dev/null; printf x)" = "$want_target" ]; then
                        rm -f -- "$tmp" 2>/dev/null || true
                    fi
                fi
                continue
            fi
            if [ -e "$dest" ] && [ ! -L "$dest" ]; then
                log "keeping the regular file $dest: $why"
            fi
        fi
        if [ -L "$dest" ] && [ ! -e "$dest" ]; then
            rm -f -- "$dest" \
                || { log "WARNING: cannot remove the dangling $dest; CeraUI's helper stays unavailable"; continue; }
        fi
        if [ ! -e "$dest" ] && [ ! -L "$dest" ]; then
            log "linking $dest to the image copy $f"
            ln -sT -- "$f" "$dest" \
                || log "WARNING: cannot link $dest to $f; CeraUI's helper stays unavailable"
        fi
    done
fi
if ! mountpoint -q /var/log; then
    cp -a /var/log/. "$DATA/log/" 2>/dev/null || true
fi
if [ -d "$NM_CONN" ] && ! mountpoint -q "$NM_CONN"; then
    # Only import missing keyfiles. The shared copy can contain newer operator
    # settings than either slot. Keep the bind directory private even when the
    # empty image directory is 0755.
    seed_missing "$NM_CONN/" "$DATA/nm/system-connections/" -H --chmod=D700 \
        || log "WARN: could not seed all NetworkManager profiles; will retry missing files next boot"
fi

# CeraUI's build stamps (`revision` = its commit, `version` = its CalVer,
# `build-id` = the UI build its backend accepts Live writes from; not every
# version ships one). CeraUI reads them from its working dir, which the bind
# replaces with $DATA/ceralive, so a copy seeded there once would name the first
# image's CeraUI forever, even after OTAs, and a stale build-id makes the backend
# refuse every Live write from the new page. While the installed ceralive-device
# is the one this slot's image was built with, link them to the copies its app layer kept
# (mkosi.images/app/mkosi.postinst.chroot::keep_ceraui_build_stamps), replacing
# any older file. Both slots use the same link target path, so a link is only
# right on a slot whose installed package matches its kept copies.
#
# For each stamp without a matching copy (including partial captures), links
# to the kept copies are removed. A regular file is checked against the md5sums
# of the installed package instance, as dpkg-query reports them: dpkg writes the
# stamps through the bind, so a file that matches is the package's and stays,
# and one that differs is a stale seed or another slot's and goes. When dpkg
# cannot name one installed instance, or its md5sums lack a valid entry for the
# file, regular files are left alone. Without stamps CeraUI shows the dpkg
# version, and without a build-id its backend skips the UI build check.
# NON-FATAL: a problem here costs a version label or that check, never the binds
# below.
CERAUI_STAMPS=/usr/libexec/ceralive/ceraui-stamps
installed="$(dpkg-query -W -f='${Version}' ceralive-device 2>/dev/null)" || installed=""
stamped_for="$(cat "$CERAUI_STAMPS/package-version" 2>/dev/null)" || stamped_for=""
unset sums
for name in revision version build-id; do
    src="$CERAUI_STAMPS/$name"
    dest="$DATA/ceralive/$name"
    if [ -n "$installed" ] && [ "$installed" = "$stamped_for" ] && [ -f "$src" ]; then
        [ "$(readlink "$dest" 2>/dev/null || true)" != "$src" ] || continue
        log "pointing $dest at this slot's CeraUI $name stamp"
        if ! { ln -sfT "$src" "$dest.stamp-link" && mv -fT "$dest.stamp-link" "$dest"; }; then
            rm -f "$dest.stamp-link" 2>/dev/null || true
            log "WARN: could not link $dest; CeraUI may show an older $name"
        fi
        continue
    fi
    case "$(readlink "$dest" 2>/dev/null || true)" in
        "$CERAUI_STAMPS"/*)
            log "removing $dest: no matching copy of this slot's $name"
            rm -f "$dest" 2>/dev/null || log "WARN: could not remove $dest; CeraUI may show another build's $name"
            continue ;;
    esac
    [ -n "$installed" ] && [ -f "$dest" ] && [ ! -L "$dest" ] || continue
    if [[ ! -v sums ]]; then
        sums="$(dpkg-query --control-show ceralive-device md5sums 2>/dev/null)" || sums=""
    fi
    [ -n "$sums" ] || continue
    want="$(printf '%s\n' "$sums" | awk -v p="opt/ceralive/$name" 'NF == 2 && $2 == p { n++; d = $1 } END { if (n == 1) print d }' 2>/dev/null)" || continue
    printf '%s' "$want" | grep -Eqx '[0-9a-f]{32}' || continue
    have="$(md5sum < "$dest" 2>/dev/null | awk '{ print $1 }')" || continue
    [ -n "$have" ] && [ "$have" != "$want" ] || continue
    log "removing $dest: it is not the installed ceralive-device's $name"
    rm -f "$dest" 2>/dev/null || log "WARN: could not remove $dest; CeraUI may show another build's $name"
done

# machine-id is NOT handled here. It used to be — an `[ -s ]` seed plus a
# `mount --bind ... || true`, which accepted systemd's literal `uninitialized`
# first-boot marker as a board identity and skipped its own bind whenever
# /etc/machine-id was already a mountpoint. A board carrying that mechanism was
# measured with TWENTY journal directories and an /etc copy that disagreed with
# the /data one. It now belongs to ceralive-machine-id.service, which validates
# the value and COMMITS it to /etc rather than mounting over it; this unit only
# guarantees the /data/ceralive directory that holds it.

# Relocate first-boot hostname state onto /data (contract §6). The local
# allocation lock stays under /run because it is process coordination only.
for n in host_index hostname_base hostname_consumers_pending; do
    if [ -e "/etc/ceralive/$n" ] && [ ! -L "/etc/ceralive/$n" ]; then
        if [ -L "$DATA/ceralive/$n" ] || { [ -e "$DATA/ceralive/$n" ] && [ ! -f "$DATA/ceralive/$n" ]; }; then
            log "WARN: unexpected persistent $n entry; keeping the slot copy"
            continue
        fi
        [ -e "$DATA/ceralive/$n" ] || \
            seed_missing "/etc/ceralive/$n" "$DATA/ceralive/"
        sync "$DATA/ceralive"
        rm -f "/etc/ceralive/$n"
    fi
    [ -L "/etc/ceralive/$n" ] || ln -s "$DATA/ceralive/$n" "/etc/ceralive/$n" 2>/dev/null || true
done

# RAUC bundle URL lives on /data (never hardcoded). Seed a disabled default.
if [ ! -e "$DATA/ceralive/update.conf" ]; then
    log "seeding $DATA/ceralive/update.conf (OTA disabled until BUNDLE_URL is set)"
    cat >"$DATA/ceralive/update.conf" <<'CONF'
# CeraLive OS update (RAUC) configuration — persistent /data, editable on device.
# Consumed by /usr/local/bin/ceralive-update.
# BUNDLE_URL : local .raucb or HTTPS verity bundle. Empty = OTA disabled.
# CHANNEL    : release channel hint (informational; URL is authoritative).
BUNDLE_URL=
CHANNEL=stable
# Boot healthcheck (task 29) — gates `rauc mark-good` on real streaming health.
# IRL_SERVER_HOST            : irl-srt-server host for the SRT reach check (empty = skip).
# IRL_SERVER_SRT_PORT        : SRT/SRTLA port (TCP-reach probed).
# HEALTHCHECK_TIMEOUT        : seconds to reach health before giving up (→ rollback).
# HEALTHCHECK_RETRY_INTERVAL : seconds between health attempts.
# HEALTHCHECK_MIN_ACTIVE_SEC : seconds the app must run without a restart (min 30).
# HEALTHCHECK_MIN_UPTIME_SEC : boot uptime before mark-good (min 60).
# HEALTHCHECK_CONFIRM_ACTIVE_SEC : seconds the app must run before mark-good (min 60).
IRL_SERVER_HOST=
IRL_SERVER_SRT_PORT=9000
HEALTHCHECK_TIMEOUT=90
HEALTHCHECK_RETRY_INTERVAL=5
CONF
    chmod 0644 "$DATA/ceralive/update.conf"
fi

log "data persistence ready (config/logs/wifi/srtla on $DATA)"
exit 0
EOF
  chmod +x /usr/local/sbin/ceralive-migrate-data

  cat >/etc/systemd/system/ceralive-migrate-data.service <<EOF
[Unit]
Description=CeraLive one-time data migration + /data skeleton
# Seeds the /data skeleton (log, ceralive, nm) that the bind mounts below shadow,
# so it MUST run in the local-fs setup phase: after ${data_root} is mounted (via
# RequiresMountsFor) and BEFORE local-fs.target. A normal service inherits
# After=basic.target (basic is After sysinit After local-fs); combined with the
# bind mounts being Before=local-fs.target and After=this unit, that forms a
# local-fs.target ordering cycle. DefaultDependencies=no keeps it out of that
# late chain — RequiresMountsFor still orders it after the data mount.
DefaultDependencies=no
Conflicts=shutdown.target
RequiresMountsFor=${data_root}
# Do not seed or expose writable state until online filesystem growth succeeds.
# Keep this in local-fs; the late readiness service has default dependencies.
Requires=systemd-growfs@data.service
After=systemd-growfs@data.service
Before=local-fs.target shutdown.target ceralive-hostname.service ceralive.service
ConditionPathIsMountPoint=${data_root}

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/ceralive-migrate-data

[Install]
WantedBy=local-fs.target
EOF
  enable_service ceralive-migrate-data.service

  local spec src dst unit
  local -a specs=("${data_root}/ceralive:${workdir}"
                  "${data_root}/log:/var/log"
                  "${data_root}/nm/system-connections:${nm_conn}")
  # Remote access (postinst.d/remote-access.sh): Tailscale's node identity must
  # survive A/B updates, or the box drops off the tailnet at the first OTA.
  [[ "${CERALIVE_TAILSCALE:-0}" == 1 ]] && specs+=("${data_root}/tailscale:/var/lib/tailscale")
  for spec in "${specs[@]}"; do
    src="${spec%%:*}"
    dst="${spec#*:}"
    unit="$(systemd-escape -p --suffix=mount "${dst}")"
    cat >"/etc/systemd/system/${unit}" <<EOF
[Unit]
Description=CeraLive persistent state bind: ${dst} backed by ${src}
Requires=ceralive-migrate-data.service
After=ceralive-migrate-data.service
RequiresMountsFor=${data_root}
Before=ceralive.service

[Mount]
What=${src}
Where=${dst}
Type=none
Options=bind

[Install]
WantedBy=local-fs.target
EOF
    enable_service "${unit}"
  done

  mkdir -p /etc/systemd/system/ceralive.service.d
  cat >/etc/systemd/system/ceralive.service.d/10-data-persistence.conf <<EOF
[Unit]
RequiresMountsFor=${workdir} /var/log
After=ceralive-migrate-data.service
EOF

  mkdir -p /usr/local/bin
  cat >/usr/local/bin/ceralive-update <<EOF
#!/bin/bash
# CeraLive MANUAL OS update entrypoint — run by an operator, NOT by CeraUI.
# CeraUI's system.startUpdate RPC is the apt package path and never calls this
  # script; hawkBit is dormant and CeraUI orchestrates automatic OS updates. Installs a
# RAUC bundle whose URL is read from persistent /data, and is inert until an
# operator sets BUNDLE_URL there; the post-reboot mark-good is the task-29 gate.
# Refuses while a stream is live; on an idle box it stops cerastream.service
# for the install and starts it again afterwards, whatever the outcome.
set -euo pipefail
CONF="${data_root}/ceralive/update.conf"
DATA="${data_root}"
EOF
  cat >>/usr/local/bin/ceralive-update <<'EOF'

die() { echo "ceralive-update: $*" >&2; exit 1; }

if [[ -x /usr/libexec/ceralive/ceralive-data-ready ]]; then
  /usr/libexec/ceralive/ceralive-data-ready --update || die "persistent data is not ready"
fi
command -v rauc >/dev/null 2>&1 || die "rauc is not installed"
mountpoint -q "$DATA" || die "$DATA is not mounted; refusing to update"
[ -f "$CONF" ] || die "no $CONF; OTA is not provisioned on this device"

# shellcheck disable=SC1090
. "$CONF"
[ -n "${BUNDLE_URL:-}" ] || die "BUNDLE_URL is empty in $CONF; OTA disabled"
case "$BUNDLE_URL" in
    https://*|/*) ;;
    *) die "BUNDLE_URL must be HTTPS or an absolute local path" ;;
esac

LOCK="${CERALIVE_UPDATE_LOCK_PATH:-/run/lock/ceralive-update.lock}"
exec 9>"$LOCK"
flock -n -x 9 || die "update lock busy: $LOCK"

# The update is refused while a stream is live, not while the encoder service
# merely runs: cerastream.service is always on and idles between streams.
# Live means any of: CeraUI's stream marker exists (the same file
# ceralive-rauc-activate checks; empty for a stream, "carrying" for client
# traffic), an srtla_send process runs, or an srtla unit is anything but
# inactive or failed. Evidence that cannot be read refuses the update too:
# only a marker that does not exist proves idle.
STREAMING="${CERALIVE_STREAMING_MARKER:-/run/ceralive/streaming}"
PROC="${CERALIVE_UPDATE_PROC:-/proc}"

# Prints why the box is not idle. Returns 0 when idle, 1 when a stream is
# live and 2 when the state cannot be read.
live_state() {
    local err svc state dir comm
    [[ -d "$PROC" && -r "$PROC" && -x "$PROC" ]] || {
        echo "cannot read process list $PROC"; return 2; }
    for dir in "$PROC"/[0-9]*; do
        if ! read -r comm 2>/dev/null <"$dir/comm"; then
            # A process that exited is gone; one still listed is unknown.
            [[ -e "$dir" ]] || continue
            echo "cannot read process name $dir/comm"; return 2
        fi
        if [[ "$comm" == srtla_send ]]; then
            echo "srtla_send is running (pid ${dir##*/})"; return 1
        fi
    done
    for svc in srtla.service srtla-send.service; do
        state="$(systemctl show -P ActiveState "$svc" 2>/dev/null)" || state=""
        case "$state" in
            inactive|failed) ;;
            '') echo "cannot read $svc state"; return 2 ;;
            *) echo "$svc is $state"; return 1 ;;
        esac
    done
    # Last, so the final check reads CeraUI's marker as late as possible:
    # CeraUI writes it before it launches a stream.
    if err="$(LC_ALL=C stat -c %F -- "$STREAMING" 2>&1)"; then
        echo "stream marker $STREAMING is present"; return 1
    fi
    case "$err" in
        *': No such file or directory') ;;
        *) echo "cannot read stream marker $STREAMING (${err##*: })"; return 2 ;;
    esac
    return 0
}

require_idle() {
    local reason rc=0
    reason="$(live_state)" || rc=$?
    case "$rc" in
        0) ;;
        1) die "stream live: $reason; refusing to update" ;;
        *) die "$reason; refusing to update" ;;
    esac
}

# cerastream is stopped for the install so no stream can start during it, and
# started again however the script ends: success, failure, refusal or signal.
# The update lock and the flag below last as long: until raucd is idle again.
#
# A stream launched between the last check and the stop would be cut by the
# stop. The flag below is this side of closing that: it is set before the
# last check, while the update lock is held, and removed on exit. A launch
# admission that writes the stream marker first and then refuses while the
# flag stands with the lock held cannot pass together with this check. A
# flag without the lock held is stale (the updater died) and means nothing.
UPDATING="${CERALIVE_MANUAL_UPDATE_FLAG:-/run/ceralive/manual-update}"
UPDATING_SET=0
STOPPED_CERASTREAM=0
restore_cerastream() {
    (( STOPPED_CERASTREAM )) || return 0
    STOPPED_CERASTREAM=0
    # Output may go nowhere by now (a closed pipe or pty); it must not fail
    # the cleanup.
    if systemctl start cerastream.service; then
        echo "ceralive-update: started cerastream.service again" || :
    else
        echo "ceralive-update: could not start cerastream.service again; start it by hand" >&2 || :
        return 1
    fi
}
on_exit() {
    local rc=$?
    restore_cerastream || { (( rc )) || rc=1; }
    if (( UPDATING_SET )); then rm -f -- "$UPDATING"; fi
    exit "$rc"
}
# A signal that arrives while rauc runs is held until raucd is idle, so an
# install that completed still drops the mark-good marker before the exit,
# and the lock, the flag and the stopped encoder outlast the install.
INSTALLING=0
PENDING_SIGNAL=0
on_signal() {
    if (( INSTALLING )); then PENDING_SIGNAL=$1; else exit "$1"; fi
}
# A reader that goes away (`| grep` that exits, a dropped ssh session) must
# not kill this script or the rauc client with SIGPIPE: a death by SIGPIPE
# skips on_exit and leaves the encoder stopped and the flag set. Children
# inherit the ignore: a rauc client whose progress write then fails with
# EPIPE may go on or exit non-zero, and either way the raucd wait below
# keeps the lock and the encoder stop until raucd is idle.
trap '' PIPE
trap on_exit EXIT
trap 'on_signal 129' HUP
trap 'on_signal 130' INT
trap 'on_signal 143' TERM

require_idle
encoder="$(systemctl show -P ActiveState cerastream.service 2>/dev/null)" || encoder=""
[[ -n "$encoder" ]] || die "cannot read cerastream.service state; refusing to update"
{ mkdir -p -- "$(dirname -- "$UPDATING")" && : >"$UPDATING"; } ||
    die "could not set $UPDATING; refusing to update"
UPDATING_SET=1
require_idle
case "$encoder" in
    inactive|failed) ;;
    *)
        echo "ceralive-update: no stream is live; stopping cerastream.service for the install"
        STOPPED_CERASTREAM=1
        systemctl stop cerastream.service || die "could not stop cerastream.service"
        # A stream that started before the stop took effect is refused here.
        require_idle
        ;;
esac

# raucd's Installer.Operation into RAUCD_OP: "idle" once no install runs.
# busctl call, not get-property, so the timeout holds. busctl and the sleep
# between polls run in sessions of their own, so a Ctrl-C or hangup at this
# script's terminal does not end them; a poll lost to a signal anyway counts
# as an error and is asked again.
RAUCD_OP=""
raucd_operation() {
    local reply
    reply="$(setsid --wait busctl --system --timeout=5 call de.pengutronix.rauc / \
        org.freedesktop.DBus.Properties Get ss de.pengutronix.rauc.Installer Operation 2>/dev/null)" ||
        return 1
    [[ "$reply" =~ ^v\ s\ \"([a-z-]+)\"$ ]] || return 1
    RAUCD_OP="${BASH_REMATCH[1]}"
}
# The rauc client can end before raucd does (killed, or its D-Bus connection
# lost), and raucd goes on writing the slot. Hold everything for as long as
# raucd reports an install, so a stream cannot start beside it and no second
# update can take the lock. Errors are asked again. A raucd that stays
# unaskable ends the wait only when no install can run: the client exited 0
# (it saw raucd complete the install) or rauc.service is not running. While
# rauc.service runs or its state is unreadable, everything stays held; only
# SIGKILL ends that.
wait_for_raucd() {
    local client_rc=$1 polls=0 errors=0 limit="${CERALIVE_UPDATE_RAUCD_ERRORS:-60}" state
    while :; do
        if raucd_operation; then
            errors=0
            [[ "$RAUCD_OP" != idle ]] || return 0
            (( polls++ % 60 )) ||
                echo "ceralive-update: the rauc client ended; waiting for raucd to finish ($RAUCD_OP)" >&2 || :
        elif (( ++errors >= limit )); then
            errors=0
            (( client_rc )) || return 0
            state="$(systemctl show -P ActiveState rauc.service 2>/dev/null)" || state=""
            case "$state" in
                inactive|failed)
                    echo "ceralive-update: cannot ask raucd, but rauc.service is $state, so no install runs" >&2 || :
                    return 0 ;;
            esac
            echo "ceralive-update: warning: cannot ask raucd whether an install still runs; rauc.service is ${state:-unreadable}, waiting" >&2 || :
        fi
        setsid --wait sleep "${CERALIVE_UPDATE_RAUCD_POLL_S:-1}" || :
    done
}

echo "ceralive-update: installing RAUC bundle from $CONF (BUNDLE_URL=$BUNDLE_URL)"
INSTALLING=1
rc=0
# In a session of its own the client gets no Ctrl-C or hangup from this
# script's terminal: those reach only this script, which holds them. It
# inherits the update lock's descriptor, so the lock stands while it runs.
setsid --wait rauc install "$BUNDLE_URL" || rc=$?
wait_for_raucd "$rc"
# Force the staged slot to re-prove streaming health after activation before it is
# confirmed: /data is shared across A/B, so the new slot must NOT inherit this
# slot's mark-good marker (task 29). The boot healthcheck re-creates it on success.
# A client killed by a signal says nothing of the install, which may have
# completed: drop the marker then too (it only costs a re-proof).
# raucd is idle by now, so a failure here may start the encoder again.
if (( rc == 0 || rc > 128 )); then
    rm -f "$DATA/ceralive/.slot-marked-good" ||
        die "could not remove $DATA/ceralive/.slot-marked-good; the installed slot would skip its health re-proof"
fi
INSTALLING=0
if (( PENDING_SIGNAL )); then
    if (( rc == 0 )); then
        echo "ceralive-update: interrupted; the install to the inactive slot completed" >&2 || :
    fi
    exit "$PENDING_SIGNAL"
fi
if (( rc )); then echo "ceralive-update: rauc install failed (exit $rc)" >&2 || :; exit "$rc"; fi

restore_cerastream || die "installed to inactive slot, but cerastream.service is not running"
echo "ceralive-update: installed to inactive slot but not activated; activate it at a clean idle shutdown before reboot." || :
exit 0
EOF
  chmod +x /usr/local/bin/ceralive-update
}

# --- Verified local slot mirror (task 26, Metis G3/G4/G14) -----------------
# Installs the standalone artifacts under mkosi/runtime/ (same idiom as
# setup_avahi_restart / setup_tls_proxy — never inlined here): the script at
# /usr/libexec/ceralive/ceralive-slot-sync, its rsync exclude list at
# /usr/lib/ceralive/slot-sync.exclude, and ceralive-slot-sync.service. The unit
# carries NO [Install] section (see the committed unit file for why) and is
# therefore never enable_service'd here — nothing calls this at boot; a future
# lagged-mirror orchestrator starts it on demand.
setup_slot_sync() {
  log "installing verified local slot mirror (ceralive-slot-sync)"
  local src="${CERALIVE_RUNTIME_SRC:-}"
  local artifact
  for artifact in ceralive-slot-sync.sh ceralive-slot-sync.service ceralive-slot-sync.exclude \
    ceralive-slot-sync-observe.service ceralive-slot-sync-observe.timer; do
    [[ -n "${src}" && -f "${src}/${artifact}" ]] \
      || die "slot-sync source not found: ${src}/${artifact} (is \$SRCDIR/runtime mounted?)"
  done
  install -D -m 0755 "${src}/ceralive-slot-sync.sh" /usr/libexec/ceralive/ceralive-slot-sync
  install -D -m 0644 "${src}/ceralive-slot-sync.exclude" /usr/lib/ceralive/slot-sync.exclude
  install -D -m 0644 "${src}/ceralive-slot-sync.service" /etc/systemd/system/ceralive-slot-sync.service
  install -D -m 0644 "${src}/ceralive-slot-sync-observe.service" /etc/systemd/system/ceralive-slot-sync-observe.service
  install -D -m 0644 "${src}/ceralive-slot-sync-observe.timer" /etc/systemd/system/ceralive-slot-sync-observe.timer
  install -D -m 0644 "${src}/ceralive-slot-mirror-lib.sh" /usr/lib/ceralive/ceralive-slot-mirror-lib.sh
  install -D -m 0644 "${src}/ceralive-kernel-state-lib.sh" /usr/lib/ceralive/ceralive-kernel-state-lib.sh
  install -D -m 0755 "${src}/ceralive-kernel-stage.sh" /usr/lib/ceralive/ceralive-kernel-stage
  enable_service ceralive-slot-sync-observe.timer
}

# Guarded boot.scr sync: the image build ships a compiled boot.scr under
# /usr/lib/ceralive/boot/; this unit (enabled, After/Requires the healthcheck)
# replaces /boot/boot.scr with it only after a confirmed boot. See the script.
setup_boot_script_sync() {
  log "installing guarded boot.scr sync (ceralive-boot-script-sync)"
  local src="${CERALIVE_RUNTIME_SRC:-}"
  local artifact
  for artifact in ceralive-boot-script-sync.sh ceralive-boot-script-sync.service; do
    [[ -n "${src}" && -f "${src}/${artifact}" ]] \
      || die "boot-script-sync source not found: ${src}/${artifact} (is \$SRCDIR/runtime mounted?)"
  done
  install -D -m 0755 "${src}/ceralive-boot-script-sync.sh" /usr/libexec/ceralive/ceralive-boot-script-sync
  install -D -m 0644 "${src}/ceralive-boot-script-sync.service" /etc/systemd/system/ceralive-boot-script-sync.service
  enable_service ceralive-boot-script-sync.service
}

# ---------------------------------------------------------------------------
# DIAGNOSABILITY — a device whose journal holds a hundred seconds of history
# cannot be diagnosed, and this image shipped exactly that.
#
# Measured on a shipped Rock 5B+ (2026-08-30): one boot in the journal, six lines
# of NetworkManager, an EMPTY wpa_supplicant unit journal, /data at 98 % full,
# and twenty machine-id journal directories that journalctl does not read. Three
# independent defects, so three installers — each of which is only the CARRIER
# for a committed artifact under mkosi/runtime/, never an inlined heredoc (the
# ci/postinst-drift-check.sh line ceiling on the runtime executor, and the same
# standalone-artifact idiom as setup_avahi_restart / setup_tls_proxy).
#
# Test seams: JOURNALD_DROPIN_DIR, JOURNAL_FLUSH_DROPIN_DIR, JOURNALD_THP_UNIT_DIR, MACHINE_ID_{SBIN,UNIT}_DIR,
# JOURNAL_GC_{SBIN,UNIT}_DIR.
# ---------------------------------------------------------------------------

# The journal has no budget of its own, so it inherits whatever is left of the
# /data partition it is bind-mounted onto — which on the measured board was
# nothing. See the drop-in's own header for the sizing argument.
setup_journald_retention() {
  log "installing journald retention and flush-ordering drop-ins (persistent storage, explicit /data budget, per-unit rate limits)"
  local src="${CERALIVE_RUNTIME_SRC:-}/journald"
  local artifact
  for artifact in 10-ceralive-journal.conf 10-ceralive-journal-flush.conf ceralive-journal-thp.service; do
    [[ -n "${CERALIVE_RUNTIME_SRC:-}" && -f "${src}/${artifact}" ]] \
      || die "journald drop-in source not found: ${src}/${artifact} (is \$SRCDIR/runtime mounted?)"
  done
  local dropin_dir="${JOURNALD_DROPIN_DIR:-/etc/systemd/journald.conf.d}"
  local flush_dropin_dir="${JOURNAL_FLUSH_DROPIN_DIR:-/etc/systemd/system/systemd-journal-flush.service.d}"
  local unit_dir="${JOURNALD_THP_UNIT_DIR:-/etc/systemd/system}"
  mkdir -p "${dropin_dir}" "${flush_dropin_dir}" "${unit_dir}"
  install -m 0644 "${src}/10-ceralive-journal.conf" "${dropin_dir}/10-ceralive-journal.conf"
  install -m 0644 "${src}/10-ceralive-journal-flush.conf" "${flush_dropin_dir}/10-ceralive-persistence.conf"
  # Pulled in by the flush drop-in above, so it needs no enablement of its own.
  install -m 0644 "${src}/ceralive-journal-thp.service" "${unit_dir}/ceralive-journal-thp.service"
}

# The A/B-stable board identity. Its whole reason for existing is that the
# mechanism this replaces validated nothing and bound too late; the script header
# carries the full post-mortem.
setup_machine_id_persistence() {
  log "installing persistent machine-id service (validated 32-hex id on /data, committed to /etc/machine-id)"
  local src="${CERALIVE_RUNTIME_SRC:-}/machine-id"
  local artifact
  for artifact in ceralive-machine-id.sh ceralive-machine-id.service; do
    [[ -n "${CERALIVE_RUNTIME_SRC:-}" && -f "${src}/${artifact}" ]] \
      || die "machine-id source not found: ${src}/${artifact} (is \$SRCDIR/runtime mounted?)"
  done
  local sbin_dir="${MACHINE_ID_SBIN_DIR:-/usr/local/sbin}"
  local unit_dir="${MACHINE_ID_UNIT_DIR:-/etc/systemd/system}"
  mkdir -p "${sbin_dir}" "${unit_dir}"
  install -m 0755 "${src}/ceralive-machine-id.sh" "${sbin_dir}/ceralive-machine-id"
  install -m 0644 "${src}/ceralive-machine-id.service" "${unit_dir}/ceralive-machine-id.service"
  enable_service ceralive-machine-id.service
}

# The bounded migration that clears what the churn already left behind. It is
# enabled because it has to run once on a board that has never run it; it is
# stamped because it must never become the thing that keeps churn survivable.
setup_journal_dir_gc() {
  log "installing one-time journal-directory migration (retains the live machine-id's journal + one predecessor)"
  local src="${CERALIVE_RUNTIME_SRC:-}/journald"
  local artifact
  for artifact in ceralive-journal-gc.sh ceralive-journal-gc.service; do
    [[ -n "${CERALIVE_RUNTIME_SRC:-}" && -f "${src}/${artifact}" ]] \
      || die "journal-gc source not found: ${src}/${artifact} (is \$SRCDIR/runtime mounted?)"
  done
  local sbin_dir="${JOURNAL_GC_SBIN_DIR:-/usr/local/sbin}"
  local unit_dir="${JOURNAL_GC_UNIT_DIR:-/etc/systemd/system}"
  mkdir -p "${sbin_dir}" "${unit_dir}"
  install -m 0755 "${src}/ceralive-journal-gc.sh" "${sbin_dir}/ceralive-journal-gc"
  install -m 0644 "${src}/ceralive-journal-gc.service" "${unit_dir}/ceralive-journal-gc.service"
  enable_service ceralive-journal-gc.service
}

# ---------------------------------------------------------------------------
# KERNEL FREEZE GUARDRAILS — the boot stack changes ONLY via a RAUC full-image
# update, never via on-device apt.
#
# `docs/partition-contract.md` §1 rule 3 ("Kernel rides with the rootfs") makes
# kernel/DTB/initrd part of the rootfs SLOT, so the only sanctioned way to change
# them is to write a whole new slot. An `apt-get upgrade` on the running device
# would instead swap the kernel underneath a slot whose `/boot` the A/B selector
# has already committed to, producing a slot that no longer matches what was
# verified at install time. This function bakes the guardrails that stop it.
#
# TWO MECHANISMS, deliberately layered:
#
#   1. dpkg HOLDS (`apt-mark hold`) — the PRIMARY mechanism. A hold lives in
#      /var/lib/dpkg/status as `Status: hold ok installed`; apt refuses to
#      upgrade or remove a held package in any ordinary transaction, and the
#      refusal is a hard stop rather than a preference ranking.
#   2. An apt PREFERENCES entry (/etc/apt/preferences.d/ceralive-kernel-freeze)
#      pinning each package BY EXACT NAME to the version that is installed, at
#      priority 1001 — the supplementary belt to the hold's braces. It is
#      name+version pinning, NOT origin pinning, and that is forced by how these
#      packages arrive: the boot BSP is installed from a LOCAL, build-time-only
#      package directory that has no apt origin identity on the device at all
#      (mkosi's ephemeral `file:/repository`, gone by the time the image ships).
#      There is no `Pin: origin …` or `Pin: release …` expression that can
#      designate "the staged local set", so the only expressible pin is the one
#      written here: the literal package name plus the literal installed version.
#
# THE PIN'S LIMITATION IS REAL AND IS NOT A BUG. Apt preferences rank CANDIDATE
# versions; they do not forbid an operator from naming another version
# explicitly. `apt-get install <pkg>=<other>`, `--allow-downgrades`, a
# `-o Dir::Etc::Preferences=` override, or a plain `dpkg -i` all bypass it. That
# is precisely why the hold is primary: `apt-mark hold` also blocks the explicit
# `apt-get install <pkg>` form (apt reports the package as held back and makes no
# change) and can only be undone by a deliberate `apt-mark unhold` or an explicit
# `--allow-change-held-packages`. Neither mechanism is claimed to stop a root
# operator who has decided to override it; both stop the ACCIDENT.
#
# RAUC DOES NOT CONSULT EITHER MECHANISM, and must not be expected to. RAUC
# writes the whole INACTIVE slot (mkfs + image copy) — it never runs dpkg or apt,
# so the running slot's holds are simply not in its path. The new slot arrives
# with its OWN /var/lib/dpkg/status, carrying the holds that ITS build baked, and
# those govern that slot's apt from its first boot. Each image therefore freezes
# itself; the freeze is not fleet state that an update has to preserve.
#
# SCOPE IS THE BOOT STACK ONLY. The package names come from the resolved manifest
# (KERNEL_PACKAGES / DTB_PACKAGES / UBOOT_PACKAGES / FIRMWARE_PACKAGES), so the
# per-board U-Boot package is picked up automatically and no name is hardcoded
# here. First-party CeraLive packages — cerastream, CeraUI (`ceralive-device`),
# srtla, the forked libsrt and the ModemManager closure — MUST stay
# apt-updatable from apt.ceralive.tv, so they are refused by name below: a
# manifest that ever routed one of them into a boot-BSP field fails the build
# instead of silently shipping an unupdatable app layer.
# ---------------------------------------------------------------------------

# Package names that may NEVER be frozen. Mirror every active name in
# manifests/first-party-apt-names.txt (plus the legacy rauc-hawkbit-updater):
# that host manifest is not accessible inside this subimage chroot. The test
# checks exact set equality, so a new first-party name cannot escape the guard.
CERALIVE_NEVER_FREEZE_PKGS="${CERALIVE_NEVER_FREEZE_PKGS:-cerastream ceralive-device ceralive-modem-support srtla gstreamer1.0-libuvcsrc gstreamer1.0-rockchip-ceralive librga2-ceralive ceralive-apt-credentials libsrt1.5-ceralive rauc-hawkbit-updater modemmanager libmm-glib0 libmbim-glib4 libmbim-proxy libmbim-utils libqmi-glib5 libqmi-proxy libqmi-utils libqrtr-glib0}"

# RAUC itself (Todo 22 RAUC-version-path follow-up, decisions.md 2026-09-24):
# frozen alongside the boot stack, not apt-updatable. UNLIKE
# KERNEL_PACKAGES/DTB_PACKAGES/UBOOT_PACKAGES/FIRMWARE_PACKAGES this pair is not
# board/family-manifest-resolved — rauc/rauc-service are fixed names installed
# identically on every board via the platform-layer pin
# (mkosi/mkosi.images/runtime/mkosi.postinst), so a fixed default here (same
# pattern as CERALIVE_NEVER_FREEZE_PKGS immediately above) is correct rather
# than a manifest-resolved list. RAUC's own version can then only change via a
# full, tested image OTA — never a stray `apt upgrade` — closing a pre-existing
# gap (the plain shared.list rauc/rauc-service rows were never held before
# either). No collision with CERALIVE_NEVER_FREEZE_PKGS: RAUC is neither
# first-party nor meant to be apt-updatable, so it belongs in THIS held set.
RAUC_PACKAGES="${RAUC_PACKAGES:-rauc rauc-service}"

# Third-party RK3588 MPP runtime (Todo 29, update-system-overhaul): held
# alongside RAUC for the same reason — none is a CeraLive-owned package, so
# holding them does not violate CERALIVE_NEVER_FREEZE_PKGS, and none is
# board/family-manifest-resolved by name (the family manifest's own
# gstreamer_runtime_packages also carries librga2-ceralive, our OWN fork, which
# must stay apt-updatable and is therefore deliberately NOT in this fixed set).
# Root AGENTS.md "Origin protection replaces version freezes" names this exact
# set: librockchip-mpp1, rockchip-multimedia-config, libv4l-0.
MPP_COMPAT_PACKAGES="${MPP_COMPAT_PACKAGES:-librockchip-mpp1 rockchip-multimedia-config libv4l-0}"

freeze_boot_packages() {
  local pref_dir="${CERALIVE_APT_PREFERENCES_DIR:-/etc/apt/preferences.d}"
  local pref_file="${pref_dir}/ceralive-kernel-freeze"

  # Gated on the RESOLVED gstreamer_runtime_packages membership (family
  # manifest -> GSTREAMER_RUNTIME_PACKAGES, already forwarded/exported), not a
  # blind ARCH check: only a build that actually resolved
  # rockchip-multimedia-config into its platform-layer install set has these
  # third-party packages installed to hold. Empty/unset on every non-RK3588
  # build (and on every existing test fixture, which never sets this var), so
  # freeze_boot_packages' "declared but not installed -> die under
  # INSTALL_BOOT_BSP=1" fail-closed check is never spuriously tripped.
  local mpp_compat=""
  [[ " ${GSTREAMER_RUNTIME_PACKAGES:-} " == *" rockchip-multimedia-config "* ]] && mpp_compat="${MPP_COMPAT_PACKAGES}"

  local -a declared=()
  read -r -a declared <<<"${KERNEL_PACKAGES:-} ${DTB_PACKAGES:-} ${UBOOT_PACKAGES:-} ${FIRMWARE_PACKAGES:-} ${RAUC_PACKAGES:-} ${mpp_compat}"

  # Dedupe while preserving manifest order (kernel, dtb, u-boot, firmware).
  local pkg seen=" " candidates=()
  for pkg in ${declared[@]+"${declared[@]}"}; do
    [[ -n "${pkg}" ]] || continue
    [[ "${seen}" == *" ${pkg} "* ]] && continue
    seen+="${pkg} "
    candidates+=("${pkg}")
  done

  if (( ${#candidates[@]} == 0 )); then
    log "kernel freeze: manifest declares no kernel/DTB/U-Boot/firmware packages — nothing to freeze"
    return 0
  fi

  # Fail-closed guard: an app-layer package must never reach the freeze set.
  for pkg in "${candidates[@]}"; do
    if [[ " ${CERALIVE_NEVER_FREEZE_PKGS} " == *" ${pkg} "* ]]; then
      die "kernel freeze: refusing to hold first-party package '${pkg}' — CeraLive app packages must stay apt-updatable (it reached the freeze set via KERNEL/DTB/UBOOT/FIRMWARE_PACKAGES; fix the manifest)"
    fi
  done

  # Only INSTALLED packages can be held or pinned to an installed version.
  local -a frozen=() versions=() absent=()
  local state version
  for pkg in "${candidates[@]}"; do
    state="$(dpkg-query -W -f='${db:Status-Status} ${Version}' "${pkg}" 2>/dev/null || true)"
    version="${state#* }"
    if [[ "${state%% *}" != "installed" || -z "${version}" ]]; then
      absent+=("${pkg}")
      continue
    fi
    frozen+=("${pkg}")
    versions+=("${version}")
  done

  if (( ${#absent[@]} > 0 )); then
    # On a full device build the platform layer installed every declared boot-BSP
    # package, so an absent one means the freeze would silently be partial.
    if [[ "${INSTALL_BOOT_BSP:-1}" == "1" ]]; then
      die "kernel freeze: declared boot package(s) not installed: ${absent[*]} — INSTALL_BOOT_BSP=1 promised them, so freezing only part of the boot stack would ship an image whose kernel apt can still replace"
    fi
    log "kernel freeze: INSTALL_BOOT_BSP=0 parity build — skipping uninstalled boot package(s): ${absent[*]}"
  fi

  if (( ${#frozen[@]} == 0 )); then
    log "kernel freeze: no declared boot package is installed (parity build) — no holds, no pin file"
    rm -f "${pref_file}"
    return 0
  fi

  log "kernel freeze: holding ${#frozen[@]} boot package(s) — ${frozen[*]}"
  apt-mark hold "${frozen[@]}"

  # VERIFY the holds actually landed. A hold that silently did not apply would put
  # an apt-upgradable kernel straight back into the fleet on an image that
  # otherwise builds, boots and passes every other gate (same fail-closed
  # discipline as mask_service).
  local held; held=" $(apt-mark showhold | tr '\n' ' ')"
  for pkg in "${frozen[@]}"; do
    [[ "${held}" == *" ${pkg} "* ]] \
      || die "kernel freeze: 'apt-mark hold ${pkg}' did not land — dpkg does not report it as held"
  done
  # …and that the guard held in the other direction too: no first-party package
  # may be on the hold list when we are done, whatever put it there.
  # shellcheck disable=SC2086  # the never-freeze list is a space-separated set, split on purpose
  for pkg in ${CERALIVE_NEVER_FREEZE_PKGS}; do
    if [[ "${held}" == *" ${pkg} "* ]]; then
      die "kernel freeze: first-party package '${pkg}' is on dpkg's hold list — CeraLive app packages must stay apt-updatable"
    fi
  done

  # Supplementary name+version pin (see the header for why not an origin pin, and
  # for the documented bypass limitation).
  mkdir -p "${pref_dir}"
  {
    printf '# CeraLive kernel freeze — generated by postinst-lib.sh::freeze_boot_packages.\n'
    printf '#\n'
    printf '# The boot stack changes ONLY via a RAUC full-image update (see\n'
    printf '# docs/partition-contract.md rule 3 and docs/kernel-freeze-contract.md).\n'
    printf '# The PRIMARY mechanism is the dpkg hold on each package below\n'
    printf '# (`apt-mark showhold`); this pin is supplementary.\n'
    printf '#\n'
    printf '# Name+version, not origin: these packages were installed from a local\n'
    printf '# build-time package directory that has no apt origin identity on the\n'
    printf '# device, so no `Pin: origin`/`Pin: release` expression can designate them.\n'
    printf '#\n'
    printf '# LIMITATION: apt preferences rank candidate versions; they do not forbid an\n'
    printf '# explicitly named one. `apt-get install <pkg>=<version>`, --allow-downgrades,\n'
    printf '# -o Dir::Etc::Preferences=, and `dpkg -i` all bypass this file. The dpkg hold\n'
    printf '# is what blocks those ordinary apt forms; neither stops a root operator who\n'
    printf '# has decided to override the freeze on purpose.\n'
    local i
    for (( i = 0; i < ${#frozen[@]}; i++ )); do
      printf '\nPackage: %s\nPin: version %s\nPin-Priority: 1001\n' "${frozen[i]}" "${versions[i]}"
    done
  } >"${pref_file}"
  chmod 0644 "${pref_file}"
  log "kernel freeze: wrote ${pref_file} (name+version pins for ${#frozen[@]} package(s))"
}
