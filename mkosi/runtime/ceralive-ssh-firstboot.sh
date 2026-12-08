#!/bin/bash
#
# ceralive-ssh-firstboot.sh — first-boot SSH hardening (Task 10, SC4).
#
# Committed standalone artifact (single source of truth under mkosi/runtime/).
# Installed to /usr/local/sbin/ceralive-ssh-firstboot and run once per boot by
# ceralive-ssh-firstboot.service, ordered Before=ssh.service ssh.socket so sshd
# never accepts a connection before the hardening below is in place.
#
# SCOPE IS LOCKED to exactly five things (SC4: nothing more, no fail2ban/UFW/
# auditd/key-only enforcement):
#   1. Per-device SSH host keys. The image BAKES shared host keys at build time
#      (etc/ssh/ssh_host_*), so every flashed unit would otherwise present an
#      IDENTICAL fingerprint — a MITM hazard. No systemd unit in the image
#      regenerates them, so we do it here, persisting the result so the device
#      keeps ONE stable, unique identity across reboots and A/B OTA slot swaps.
#   2. Root password login disabled (PermitRootLogin prohibit-password) via a
#      sshd_config.d drop-in. Key-based root is retained for recovery.
#   3. Default user (ceralive) marked password-expired (chage -d 0) on a card's
#      first boot, while the account has no password yet. The backend's first
#      password clears the mark. Applied at most once via a first-boot flag.
#   4. Root and default-user authorized_keys stores live on /data so key access
#      survives A/B slot changes. The image contains no key; first boot creates
#      empty persistent files and links both slot-local home directories. CI keys
#      survive only an explicitly armed, one-use reboot; unarmed boots purge them
#      before sshd starts.
#   5. The default user's password entry comes from the backend's settings on
#      /data. /etc belongs to the slot, and the slot mirror copies /etc/shadow, so
#      a slot can come up with an older password than the one the backend keeps
#      and shows. The backend saves the password together with the /etc/shadow
#      entry it made for it (`ssh_pass`, `ssh_pass_hash`); this guard puts that
#      entry onto the booted slot before sshd. Where it cannot know the right
#      entry, no password logs in over SSH: the account is locked until the
#      backend sets it (settings without a password), or password login over SSH
#      is off for that boot (no data partition, settings that cannot be read, a
#      step that failed twice). The settings file is only read. The entry is a
#      password hash: it never enters this shell, and nothing prints or logs it.
#
# Behaviour is documented for operators in docs/ssh-hardening.md.
#
# shellcheck shell=bash

# This script handles a password entry. Tracing would write it to the journal,
# so tracing is switched off however the script was started (`bash -x`, or a
# traced shell's exported SHELLOPTS).
set +x
set -euo pipefail

log() {
    logger -t ceralive-ssh-firstboot -- "$*" 2>/dev/null || true
    echo "ceralive-ssh-firstboot: $*"
}

DEFAULT_USER="${CERALIVE_USER:-ceralive}"
SSH_DIR="/etc/ssh"
DROPIN_DIR="${SSH_DIR}/sshd_config.d"
HARDENING_DROPIN="${DROPIN_DIR}/99-ceralive-hardening.conf"

# Persistence root: prefer /data (survives reboots AND A/B OTA slot swaps) so the
# regenerated host identity is generated ONCE and then reused for the device's
# whole lifetime. Fall back to /etc/ceralive on an image with no /data partition.
# CERALIVE_SSH_STATE_DIR (and the override of the settings path below) are for
# tests: they stand in for a mounted /data, so nothing in the image may set them.
if [ -n "${CERALIVE_SSH_STATE_DIR:-}" ]; then
    STATE_DIR="${CERALIVE_SSH_STATE_DIR}"
    ON_DATA=1
elif mountpoint -q /data 2>/dev/null; then
    STATE_DIR="/data/ceralive/ssh"
    ON_DATA=1
else
    STATE_DIR="/etc/ceralive"
    ON_DATA=0
fi
FLAG="${STATE_DIR}/ssh-firstboot.done"
KEYSTORE="${STATE_DIR}/host-keys"
AUTHORIZED_KEYS="${STATE_DIR}/authorized_keys"
ROOT_AUTHORIZED_KEYS="${STATE_DIR}/root_authorized_keys"
CI_ACCESS_DIR="${STATE_DIR}/ci-access"
DEBUG_IMAGE_MARKER="/etc/ceralive/debug-image"

# (5) The backend's settings sit beside the SSH state on /data: one JSON object,
# root-only, with the password the backend shows (`ssh_pass`) and the
# /etc/shadow entry it made for it (`ssh_pass_hash`), written together.
BACKEND_CONFIG="${CERALIVE_BACKEND_CONFIG:-$(dirname -- "${STATE_DIR}")/config.json}"
# Per-boot state. /run is a tmpfs, so both are gone after a reboot and neither
# needs a writable root file system.
RUNTIME_DIR="/run/ceralive-ssh"
PASSWORD_STEP_FLAG="${RUNTIME_DIR}/password-step.done"
# 1 once this very run did the password step (and not an earlier run this boot).
PASSWORD_STEP_THIS_RUN=0
# Read by sshd through /etc/ssh/sshd_config.d/00-ceralive-runtime.conf, its
# first drop-in. sshd keeps the first value it reads, so this file wins.
PASSWORD_OFF_DROPIN="${RUNTIME_DIR}/sshd_config.d/10-no-password-login.conf"

# --- (2) Disable root password login -----------------------------------------
# Written every boot (deterministic content) so a freshly-activated OTA slot is
# always hardened, independent of the once-only first-boot flag further down.
write_hardening_dropin() {
    local tmp
    mkdir -p "${DROPIN_DIR}"
    tmp="$(mktemp "${DROPIN_DIR}/.99-ceralive-hardening.XXXXXX")"
    cat >"${tmp}" <<'CONF'
# CeraLive SSH hardening — managed by ceralive-ssh-firstboot.service.
# Root may NOT authenticate with a password; key-based root is retained for
# recovery. Add further drop-ins in /etc/ssh/sshd_config.d/ rather than editing
# this generated file (it is rewritten on every boot).
PermitRootLogin prohibit-password
CONF
    chmod 0644 "${tmp}"
    mv -f "${tmp}" "${HARDENING_DROPIN}"
}

# --- (1) Per-device host keys ------------------------------------------------
regenerate_host_keys() {
    log "regenerating per-device SSH host keys (image ships shared keys)"
    rm -f "${SSH_DIR}"/ssh_host_*
    ssh-keygen -A
}

persist_host_keys() {
    mkdir -p "${KEYSTORE}"
    chmod 0700 "${KEYSTORE}"
    cp -a "${SSH_DIR}"/ssh_host_* "${KEYSTORE}/"
}

ensure_host_keys() {
    # No persisted identity yet → device's first boot: regenerate + persist.
    if [ ! -e "${KEYSTORE}/ssh_host_ed25519_key" ]; then
        regenerate_host_keys
        persist_host_keys
        return
    fi
    # A persisted identity exists. If this slot's keys differ from it (a fresh
    # OTA slot still carrying the baked shared keys), restore the device's real
    # identity so the fingerprint stays stable across updates.
    if ! cmp -s "${KEYSTORE}/ssh_host_ed25519_key" "${SSH_DIR}/ssh_host_ed25519_key" 2>/dev/null; then
        log "restoring persisted per-device host keys onto this slot"
        cp -a "${KEYSTORE}"/ssh_host_* "${SSH_DIR}/"
    fi
}

# --- (5) The default user's password entry -----------------------------------
# Puts the entry from the backend's settings onto this slot. One python process
# reads the settings file once, takes both fields from that one read, compares
# the entry with the slot's and hands it to `chpasswd -e` on a pipe. The entry is
# never in a shell variable, an argument, the environment or a file of ours, and
# python prints nothing. Only the exit status comes back:
#   0      the slot has the settings' entry (it had it already, or has it now)
#   10     the settings hold no password to put back: no file, not JSON as the
#          backend itself reads it (UTF-8, no member named twice), no non-empty
#          `ssh_pass`, or no well-formed `ssh_pass_hash`
#   11     the settings hold one and it could not be put onto the slot
#   other  nobody can tell: the file is there and is not a plain file of root's
#          that only root can write (a link, another owner, group- or
#          world-writable), reading it or /etc/shadow failed, or python did not
#          run
# A well-formed entry is exactly what this image's passwd writes (yescrypt,
# `$y$<parameters>$<salt>$<hash>`, 73 characters; the build checks that this is
# the image's scheme): nothing before the `$y$`, so never a lock mark, and no
# `:`, blank or control character. The settings file is opened once, for
# reading only.
put_settings_entry() {
    python3 -I - "${BACKEND_CONFIG}" "${DEFAULT_USER}" <<'PY' >/dev/null 2>&1
import errno, json, os, re, resource, stat, subprocess, sys

SETTLED, NO_PASSWORD, NOT_PUT, CANNOT_TELL = 0, 10, 11, 12
# What passwd writes for yescrypt: parameters as crypt_gensalt makes them for
# its eleven cost factors (j75 and j85 for 1 and 2, j7T to jFT for 3 to 11; 5,
# j9T, is the default), a 22-character salt, a 43-character hash. ASCII only.
# The last character of each carries fewer bits (two of the salt's 128, four of
# the hash's 256), so only some characters can stand there.
ENTRY = re.compile(
    r"\$y\$j(?:[78]5|[7-9A-F]T)"
    r"\$[./A-Za-z0-9]{21}[./01]\$[./A-Za-z0-9]{42}[./0-9A-D]",
    re.ASCII,
)
ENTRY_MAX = 73
SETTINGS_MAX = 8 * 1024 * 1024  # the backend's own bound for this file
config, user = sys.argv[1], sys.argv[2]
# This process holds the entry: it must not leave a core file.
resource.setrlimit(resource.RLIMIT_CORE, (0, 0))


# The backend refuses a settings file that is not UTF-8, starts with a
# byte-order mark, names a member twice or holds a value JSON does not have,
# and starts over without it. Such a file holds no password for us either.
def members(pairs):
    names = [name for name, _ in pairs]
    if len(names) != len(set(names)):
        raise ValueError("member named twice")
    return dict(pairs)


def not_json(name):
    raise ValueError(name)


# The settings live on the data partition. Anything on the slot's own file
# system (under the mount point, should the partition not be there after all)
# is not the backend's.
def on_slot(fd):
    return os.fstat(fd).st_dev == os.stat("/etc/shadow").st_dev


# As the backend opens it: no link anywhere on the path, not only at its end.
def open_settings(path):
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC
    parts = [part for part in os.path.abspath(path).split("/") if part]
    parent = os.open("/", flags | os.O_DIRECTORY)
    try:
        try:
            for part in parts[:-1]:
                child = os.open(part, flags | os.O_DIRECTORY, dir_fd=parent)
                os.close(parent)
                parent = child
            return os.open(parts[-1], flags, dir_fd=parent)
        except FileNotFoundError:
            # Nothing there, in a place on the slot: that is a data partition
            # that is not there, not a box without a password.
            if on_slot(parent):
                raise OSError(errno.EXDEV, "no data partition under the settings path")
            raise
    finally:
        os.close(parent)


def slot_entry():
    with open("/etc/shadow", "rb") as handle:
        for line in handle:
            fields = line.rstrip(b"\n").split(b":")
            if len(fields) > 1 and fields[0] == user.encode():
                return fields[1]
    return None


try:
    fd = open_settings(config)
except FileNotFoundError:
    sys.exit(NO_PASSWORD)
except OSError:
    sys.exit(CANNOT_TELL)
try:
    with os.fdopen(fd, "rb") as handle:
        info = os.fstat(handle.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o022:
            sys.exit(CANNOT_TELL)
        if info.st_size > SETTINGS_MAX:
            sys.exit(CANNOT_TELL)
        if on_slot(handle.fileno()):
            sys.exit(CANNOT_TELL)
        raw = handle.read(SETTINGS_MAX + 1)
        after = os.fstat(handle.fileno())
except OSError:
    sys.exit(CANNOT_TELL)
# As the backend reads it: a file that changed under the read is not used.
if (
    len(raw) != info.st_size
    or after.st_size != info.st_size
    or after.st_mtime_ns != info.st_mtime_ns
    or after.st_ctime_ns != info.st_ctime_ns
):
    sys.exit(CANNOT_TELL)
try:
    settings = json.loads(raw.decode("utf-8"), object_pairs_hook=members, parse_constant=not_json)
except (ValueError, RecursionError):
    sys.exit(NO_PASSWORD)
if not isinstance(settings, dict):
    sys.exit(NO_PASSWORD)
password, entry = settings.get("ssh_pass"), settings.get("ssh_pass_hash")
if not (isinstance(password, str) and password):
    sys.exit(NO_PASSWORD)
if not (isinstance(entry, str) and len(entry) <= ENTRY_MAX and ENTRY.fullmatch(entry)):
    sys.exit(NO_PASSWORD)
entry = entry.encode("ascii")

try:
    if slot_entry() == entry:
        sys.exit(SETTLED)
except OSError:
    sys.exit(CANNOT_TELL)
try:
    done = subprocess.run(
        ["chpasswd", "-e"],
        input=user.encode() + b":" + entry + b"\n",
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        timeout=30,
    )
    put = done.returncode == 0 and slot_entry() == entry
except (OSError, subprocess.SubprocessError):
    put = False
sys.exit(SETTLED if put else NOT_PUT)
PY
}

# True when the default user's entry is only a lock: nothing a password matches.
# Decided inside awk; the entry is not read into this shell.
default_user_locked() {
    awk -F: -v user="${DEFAULT_USER}" '
        $1 == user { found = 1; locked = ($2 ~ /^[!*]+$/); exit }
        END { exit !(found && locked) }
    ' /etc/shadow 2>/dev/null
}

# An entry that is already only a lock is left as it is; anything else, a hash
# behind a lock mark or an empty field included, is replaced, which also drops
# the slot's old hash.
lock_default_user() {
    default_user_locked && return 0
    usermod -p '!' "${DEFAULT_USER}"
}

# Decides the default user's entry for this boot. True: password login over SSH
# may stay as sshd is configured. False: it must be off for this boot.
settle_password_entry() {
    local outcome=0
    [ ! -e "${DEBUG_IMAGE_MARKER}" ] || return 0
    id -u "${DEFAULT_USER}" >/dev/null 2>&1 || return 0

    if [ "${ON_DATA}" != 1 ]; then
        # Every image mounts a data partition (`nofail`, so a boot goes on
        # without it). Whatever /etc/fstab says on this boot, the backend's
        # settings are out of reach.
        log "data partition not mounted: '${DEFAULT_USER}' keeps the entry this slot has, for the console"
        # `return 0` here would leave password login over SSH on with this
        # slot's entry, which may be older than the one the backend shows.
        return 1
    fi

    put_settings_entry || outcome=$?
    case "${outcome}" in
        0)
            return 0
            ;;
        10)
            log "the backend's settings hold no SSH password: '${DEFAULT_USER}' has none until the backend sets one"
            ;;
        11)
            log "could not put the entry from the backend's settings onto this slot: '${DEFAULT_USER}' has no password until the backend sets it"
            ;;
        *)
            log "cannot read the backend's settings: '${DEFAULT_USER}' keeps the entry this slot has, for the console"
            return 1
            ;;
    esac
    # Not settled from the settings: this slot's entry may be an older password,
    # so it must not log in. If even the lock fails, password login over SSH
    # stays off for this boot.
    lock_default_user || {
        log "could not lock '${DEFAULT_USER}' either"
        return 1
    }
    return 0
}

# Once per boot, before anything else. Password login over SSH is switched off
# first and switched back on only when the entry is settled, so a step that
# fails, hangs into the start timeout or is killed leaves it off. The flag is
# written before the account is touched: a later run in the same boot (a restart
# by hand, or `systemctl start ssh` after this unit failed) never touches an
# account the backend may have set since.
password_step() {
    if [ -e "${PASSWORD_STEP_FLAG}" ]; then
        return 0
    fi
    install -d -m 0755 "${RUNTIME_DIR}" "$(dirname -- "${PASSWORD_OFF_DROPIN}")"
    printf 'PasswordAuthentication no\nKbdInteractiveAuthentication no\n' >"${PASSWORD_OFF_DROPIN}"
    : >"${PASSWORD_STEP_FLAG}"
    PASSWORD_STEP_THIS_RUN=1
    if settle_password_entry; then
        rm -f -- "${PASSWORD_OFF_DROPIN}"
    else
        log "password login over SSH is off for this boot"
    fi
}

ensure_authorized_keys() {
    local user="$1" store="$2" home ssh_dir
    home="$(getent passwd "${user}" | cut -d: -f6)"
    [ -n "${home}" ] || {
        log "authorized-key user '${user}' has no home directory"
        return 1
    }
    ssh_dir="${home}/.ssh"

    install -d -m 0755 "${STATE_DIR}"
    install -d -m 0700 -o "${user}" -g "${user}" "${ssh_dir}"
    touch "${store}"
    chown "${user}:${user}" "${store}"
    chmod 0600 "${store}"
    ln -sfn "${store}" "${ssh_dir}/authorized_keys"
    chown -h "${user}:${user}" "${ssh_dir}/authorized_keys"
}

guard_ci_access() {
    local marker access_id retain tmp retained_ids="|"
    [ -f "${ROOT_AUTHORIZED_KEYS}" ] && [ ! -L "${ROOT_AUTHORIZED_KEYS}" ] || return 1

    shopt -s nullglob
    for marker in "${CI_ACCESS_DIR}"/*; do
        case "${marker}" in *.retain-once) continue ;; esac
        access_id="$(basename -- "${marker}")"
        [[ "${access_id}" =~ ^[A-Za-z0-9._-]{1,80}$ ]] || return 1
        retain="${marker}.retain-once"
        if [ -f "${retain}" ] && [ ! -L "${retain}" ] && \
           [ "$(tr -d '[:space:]' <"${retain}")" = "access_id=${access_id}" ]; then
            rm -f -- "${retain}"
            retained_ids="${retained_ids}${access_id}|"
            continue
        fi
        rm -f -- "${marker}" "${retain}"
    done
    for retain in "${CI_ACCESS_DIR}"/*.retain-once; do
        rm -f -- "${retain}"
    done
    tmp="$(mktemp "${STATE_DIR}/.root_authorized_keys.XXXXXX")"
    awk -v retained="${retained_ids}" '
        / ceralive-ci-[A-Za-z0-9._-]+$/ {
            access_id = $0
            sub(/^.* ceralive-ci-/, "", access_id)
            if (index(retained, "|" access_id "|") != 0) print
            next
        }
        { print }
    ' "${ROOT_AUTHORIZED_KEYS}" >"${tmp}"
    chmod --reference="${ROOT_AUTHORIZED_KEYS}" "${tmp}"
    chown --reference="${ROOT_AUTHORIZED_KEYS}" "${tmp}"
    mv -f -- "${tmp}" "${ROOT_AUTHORIZED_KEYS}"
    shopt -u nullglob
}

if [ "${CERALIVE_SSH_GUARD_ONLY:-0}" = 1 ]; then
    guard_ci_access
    exit 0
fi

password_step
write_hardening_dropin
ensure_host_keys
ensure_authorized_keys "${DEFAULT_USER}" "${AUTHORIZED_KEYS}"
ensure_authorized_keys root "${ROOT_AUTHORIZED_KEYS}"
guard_ci_access

# --- (3) Force default-user password change at first login -------------------
# Applied EXACTLY once (flag-guarded); a clean no-op on every subsequent boot.
if [ -e "${DEBUG_IMAGE_MARKER}" ]; then
    log "lab debug image detected; retaining the injected '${DEFAULT_USER}' password"
elif [ "${ON_DATA}" != 1 ]; then
    # The once-per-card flag lives on the data partition. Without it this boot
    # cannot know whether the mark was already set, and the console must take
    # the password this slot has.
    log "data partition not mounted: not expiring the '${DEFAULT_USER}' password on this boot"
elif [ ! -e "${FLAG}" ]; then
    if [ "${PASSWORD_STEP_THIS_RUN}" != 1 ]; then
        # A run earlier in this boot did the password step and then failed. The
        # backend may have set the password since; that one must not be expired.
        log "an earlier run in this boot handled the password: not expiring it now"
    elif ! id -u "${DEFAULT_USER}" >/dev/null 2>&1; then
        log "default user '${DEFAULT_USER}' absent: skipping the forced password change"
    elif default_user_locked; then
        # No password yet: the mark is there before the backend sets the first
        # one, and that step clears it.
        log "expiring '${DEFAULT_USER}' password → forced change at first login"
        chage -d 0 "${DEFAULT_USER}"
    else
        # The slot holds a password: the backend's (its settings were kept and
        # this card's SSH state was not) or the one this slot had (nobody could
        # vouch for the settings). Nothing would clear the mark again, since the
        # backend leaves an entry alone that equals its own.
        log "'${DEFAULT_USER}' has a password on this slot: not expiring it"
    fi
    mkdir -p "${STATE_DIR}"
    : >"${FLAG}"
fi

# Validate the resulting sshd config so a bad drop-in can never wedge sshd's
# ExecStartPre (`sshd -t`) on the very first connection. `sshd -t` exits 255 with
# "Missing privilege separation directory: /run/sshd" if that dir is absent. On a
# fresh boot it is: nothing ships a tmpfiles.d entry for it, so its only creator is
# ssh.service's RuntimeDirectory=sshd — which runs AFTER this Before=ssh.service
# guard. Pre-create it (0755 root, as ssh.service would) or `set -e` fails this
# unit and ssh.service/ssh.socket DEPEND-fail via RequiredBy=, closing port 22
# (proof-13 real-HW UART, 2026-07-16).
if command -v sshd >/dev/null 2>&1; then
    install -d -m 0755 /run/sshd
    sshd -t
    # Password login over SSH is meant to be off for this boot. If sshd would
    # still take a password (the image's Include of the /run directory is gone,
    # or another file says otherwise first), sshd must not start.
    if [ -e "${PASSWORD_OFF_DROPIN}" ]; then
        # Read for the default user from this host; a `Match` block that
        # someone adds for other addresses is not seen here.
        effective="$(sshd -T -C "user=${DEFAULT_USER},host=localhost,addr=127.0.0.1" 2>/dev/null || true)"
        if ! grep -qix 'passwordauthentication no' <<<"${effective}" \
            || ! grep -qix 'kbdinteractiveauthentication no' <<<"${effective}"; then
            log "password login over SSH must be off for this boot, but sshd would still take passwords: not starting sshd"
            exit 1
        fi
    fi
fi

log "first-boot SSH hardening complete"
exit 0
