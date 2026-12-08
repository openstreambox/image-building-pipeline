#!/usr/bin/env bash
#
# ssh-firstboot-password-entry.test.sh: the default user's password entry comes
# from the backend's settings, and no boot lets an older password in over SSH.
#
# WHY. /etc belongs to the slot and the slot mirror copies /etc/shadow, so a slot
# can come up holding an older password than the one the backend keeps and shows
# (for example one the owner has since replaced). sshd, enabled in that slot,
# would take the old password until the backend's start puts the current one
# back. The backend saves the password together with the /etc/shadow entry it
# made for it (`ssh_pass` and `ssh_pass_hash` in /data/ceralive/config.json), so
# ceralive-ssh-firstboot.sh puts that entry onto the booted slot before sshd.
# Where the guard cannot know the right entry it does not guess: the account is
# locked until the backend sets it, or password login over SSH is off for that
# boot.
#
# WHAT THIS LOCKS.
#   Part A (static): the password step runs first in the guard; tracing is never
#     switched on; the image installs sshd's /run include as its first drop-in;
#     the two build checks (the image's password scheme, the packaged backend's
#     field names) accept what they should and nothing else.
#   Part B (runtime, rootless namespace, the UNMODIFIED script with stubs for the
#     privileged binaries; "slots" are two saved /etc/shadow files, "/data" is a
#     directory that outlives a boot):
#        1. fresh card: locked until the backend sets the password;
#        2. the same slot again: nothing is touched, the settings are only read;
#        3. a slot written by an update, and a mirrored slot with an older entry,
#           both get the settings' entry before sshd;
#        4. a password that was set and not saved does not survive a boot;
#        5. a second guard run in one boot never touches the account again;
#        6. no data partition, whatever /etc/fstab says: the slot's entry stays,
#           password login is off, and the guard fails if sshd would still take
#           passwords;
#        7. a step that fails: locked; if the lock fails too, password login off;
#        8. a lab debug image keeps its injected password;
#        9. the settings decide: every shape without a non-empty `ssh_pass` and
#           a well-formed `ssh_pass_hash`, and every file the backend itself
#           would refuse, means "no password until the backend sets one";
#       10. settings nobody can vouch for (a link, another owner, group- or
#           world-writable, not a plain file, no python): the slot's entry
#           stays, password login is off;
#       11. the password-expired mark is only ever put on a locked account;
#       12. started with tracing on, the guard traces nothing after its first line;
#       13. no entry and no password appears in anything the guard prints.
#   The entries and the password below are made up for this test. None is real.
#   CERALIVE_RUN_SSH_GUARD_NAMESPACE_CONTRACT=required (CI) turns the skip of
#   Part B on a host without rootless namespaces into a failure.
#
# shellcheck disable=SC2016

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIPELINE_DIR="$(cd "${HERE}/.." && pwd)"
RUNTIME="${PIPELINE_DIR}/mkosi/runtime"
FIRSTBOOT_SH="${RUNTIME}/ceralive-ssh-firstboot.sh"
POSTINST="${PIPELINE_DIR}/mkosi/customize/postinst.d/tls-ssh.sh"
APP_POSTINST="${PIPELINE_DIR}/mkosi/mkosi.images/app/mkosi.postinst.chroot"
INCLUDE_CONF="${RUNTIME}/ceralive-sshd-runtime.conf"

fail() { printf 'ssh-firstboot-password-entry regression: %s\n' "$1" >&2; exit 1; }

for f in "${FIRSTBOOT_SH}" "${POSTINST}" "${APP_POSTINST}" "${INCLUDE_CONF}"; do
  [[ -f "${f}" ]] || fail "missing source file: ${f}"
done
command -v python3 >/dev/null 2>&1 || fail "python3 is needed (the guard reads the backend's settings with it)"

TMP="$(mktemp -d)"
# The guard follows no link on the way to the settings, so the test's own path
# to them must hold none.
TMP="$(cd -P "${TMP}" && pwd -P)"
trap 'rm -rf "${TMP}"' EXIT

# ---------------------------------------------------------------------------
# Part A: static source contract and the two build checks
# ---------------------------------------------------------------------------
line_of() { grep -nE "$1" "${FIRSTBOOT_SH}" | head -1 | cut -d: -f1 || true; }
step_line="$(line_of '^password_step[[:space:]]*$')"
dropin_line="$(line_of '^write_hardening_dropin[[:space:]]*$')"
sshd_t_line="$(line_of '^[[:space:]]*sshd[[:space:]]+-t([[:space:]]|$)')"
[[ -n "${step_line}" ]] \
  || fail "ceralive-ssh-firstboot.sh no longer settles the default user's password entry at boot: a slot's old password would log in until the backend starts"
[[ -n "${dropin_line}" && -n "${sshd_t_line}" ]] || fail "ceralive-ssh-firstboot.sh no longer writes its drop-in or runs 'sshd -t'"
(( step_line < dropin_line && step_line < sshd_t_line )) \
  || fail "the password step (line ${step_line}) must run before the guard's /etc writes (line ${dropin_line}): a guard that fails there must already have password login off"
grep -Eq '^[[:space:]]*set[[:space:]]+-[a-z]*x' "${FIRSTBOOT_SH}" \
  && fail "ceralive-ssh-firstboot.sh traces its commands: a password entry would reach the journal"
# Tracing is switched off before anything else, however the guard was started.
[[ "$(grep -vE '^[[:space:]]*(#|$)' "${FIRSTBOOT_SH}" | head -1)" == 'set +x' ]] \
  || fail "ceralive-ssh-firstboot.sh no longer switches shell tracing off as its first command"
# The owner check cannot be replayed below (the namespace has one user), so it is
# pinned here: settings that are not root's own file are never used.
grep -Fq 'info.st_uid != 0' "${FIRSTBOOT_SH}" \
  || fail "ceralive-ssh-firstboot.sh no longer refuses a settings file that root does not own"
# A file that changes while it is read cannot be staged here without a race. The
# comparison of the file's state before and after the read is pinned instead.
for field in 'len(raw) != info.st_size' 'after.st_size != info.st_size' 'after.st_mtime_ns != info.st_mtime_ns' 'after.st_ctime_ns != info.st_ctime_ns'; do
  grep -Fq "${field}" "${FIRSTBOOT_SH}" \
    || fail "ceralive-ssh-firstboot.sh no longer refuses settings that changed while it read them (${field})"
done
grep -Eq '^Include /run/ceralive-ssh/sshd_config\.d/\*\.conf$' "${INCLUDE_CONF}" \
  || fail "ceralive-sshd-runtime.conf no longer includes the guard's /run directory"
grep -Fq '"${src}/ceralive-sshd-runtime.conf" /etc/ssh/sshd_config.d/00-ceralive-runtime.conf' "${POSTINST}" \
  || fail "the image no longer installs the /run include as sshd's FIRST drop-in (00-): a later file could switch password login back on"

# One read: the settings path is handed to python once, and python opens it once.
[[ "$(grep -c 'BACKEND_CONFIG' "${FIRSTBOOT_SH}")" == 2 ]] \
  || fail "ceralive-ssh-firstboot.sh uses the settings path in more than one place: both fields must come from one read"
py_config_lines="$(awk "/<<'PY'/ { py = 1; next } /^PY\$/ { py = 0 } py" "${FIRSTBOOT_SH}" | grep -cw 'config' || true)"
[[ "${py_config_lines}" == 2 ]] \
  || fail "the guard's python names the settings path on ${py_config_lines} lines, not on its argument line and its one open"
grep -Fq 'resource.setrlimit(resource.RLIMIT_CORE, (0, 0))' "${FIRSTBOOT_SH}" \
  || fail "the process that holds the entry may leave a core file"
grep -qx 'LimitCORE=0' "${RUNTIME}/ceralive-ssh-firstboot.service" \
  || fail "ceralive-ssh-firstboot.service may leave a core file of the guard"

# The two test hooks stand in for a mounted data partition. Nothing that ships
# may set them: the guard would then take a path for the settings on trust.
if grep -rnE 'CERALIVE_(SSH_STATE_DIR|BACKEND_CONFIG)=' "${PIPELINE_DIR}/mkosi" "${PIPELINE_DIR}/manifests" >/dev/null 2>&1; then
  fail "something in the image sets CERALIVE_SSH_STATE_DIR or CERALIVE_BACKEND_CONFIG: the guard would count /data as mounted without looking"
fi

# The runs in Part B are the only place the unmodified guard is exercised. CI
# must not be able to skip them quietly.
CI_WORKFLOW="${PIPELINE_DIR}/.github/workflows/v2-ci.yml"
grep -qsE '^[[:space:]]*CERALIVE_RUN_SSH_GUARD_NAMESPACE_CONTRACT=required([[:space:]]|\\|$)' "${CI_WORKFLOW}" \
  || fail "CI no longer requires the guard's namespace runs (CERALIVE_RUN_SSH_GUARD_NAMESPACE_CONTRACT=required in v2-ci.yml)"

# Both build checks run in the image's last layer. They are called from where the
# backend is installed and from the layer's main, and each stops the build.
in_function() { # function, line pattern
  awk -v fn="$1" '$0 ~ "^" fn "\\(\\) *\\{" { on = 1; next } on && /^}/ { on = 0 } on' "${APP_POSTINST}" | grep -Eq "$2"
}
in_function main '^[[:space:]]*assert_ssh_password_scheme[[:space:]]*$' \
  || fail "the image build no longer checks that passwd writes the scheme the guard accepts"
in_function install_first_party_apps '^[[:space:]]*assert_backend_ssh_settings[[:space:]]*$' \
  || fail "the image build no longer checks the packaged backend for the two settings fields the guard reads"
app_check() { bash -c 'set -euo pipefail; source "$1"; shift; "$@"' _ "${APP_POSTINST}" "$@" >/dev/null 2>&1; }

# The image's own passwd must write the one scheme the guard accepts.
pam_line() { printf 'password\t[success=1 default=ignore]\tpam_unix.so %s\n' "$1"; }
{ printf '# The "yescrypt" option enables hashed passwords using yescrypt\n'; pam_line 'obscure use_authtok try_first_pass yescrypt'; printf 'password\trequisite\tpam_deny.so\n'; } >"${TMP}/pam-yescrypt"
pam_line 'obscure sha512' >"${TMP}/pam-sha512"
{ printf '# '; pam_line 'obscure yescrypt'; pam_line 'obscure'; } >"${TMP}/pam-commented-out"
pam_line 'obscure sha512 # was: yescrypt' >"${TMP}/pam-trailing-comment"
pam_line 'obscure # yescrypt' >"${TMP}/pam-comment-only"
{ pam_line 'obscure yescrypt yescrypt'; pam_line 'obscure'; } >"${TMP}/pam-named-twice"
pam_line 'obscure yescrypt sha512' >"${TMP}/pam-two-schemes"
{ pam_line 'obscure yescrypt'; pam_line 'obscure'; } >"${TMP}/pam-second-line"
{ pam_line 'obscure yescrypt'; printf -- '-'; pam_line 'obscure sha512'; } >"${TMP}/pam-dash-line"
printf 'password\trequired\tpam_permit.so yescrypt\n' >"${TMP}/pam-other-module"
app_check assert_ssh_password_scheme "${TMP}/pam-yescrypt" || fail "build check: a password stack that writes yescrypt was refused"
for bad in sha512 commented-out trailing-comment comment-only named-twice dash-line two-schemes second-line other-module missing; do
  app_check assert_ssh_password_scheme "${TMP}/pam-${bad}" \
    && fail "build check: a password stack that does not only write yescrypt passed (${bad}), and the guard would lock that image's account at every boot"
done

# The packaged backend must still hold both fields in its settings schema. The
# fixtures are in the form the compiled backend carries that schema, and the
# check is run as the build runs it, against a root with the backend in place.
backend_root() { # name, content
  mkdir -p "${TMP}/backend-$1/usr/local/bin"
  printf '\0\1%s\0' "$2" >"${TMP}/backend-$1/usr/local/bin/ceralive"
}
LABELS='let{password_hash:n,ssh_pass_hash:t,ssh_pass:r}=e;const k=["ssh_pass","ssh_pass_hash","password_hash"];'
backend_root ok "${LABELS}x({password_hash:b().optional(),ssh_pass:b().optional(),ssh_pass_hash:b().optional(),ssh_persistent:U().optional()})"
backend_root hash-renamed "${LABELS}x({password_hash:b().optional(),ssh_pass:b().optional(),ssh_pass_entry:b().optional()})"
backend_root pass-renamed "${LABELS}x({password_hash:b().optional(),ssh_password:b().optional(),ssh_pass_hash:b().optional()})"
backend_root hash-nested "${LABELS}x({ssh_pass:b().optional(),ssh:y({ssh_pass_hash:b().optional()})})"
backend_root labels-only "${LABELS}"
mkdir -p "${TMP}/backend-absent"
app_check assert_backend_ssh_settings "${TMP}/backend-ok" || fail "build check: a backend whose settings hold ssh_pass and ssh_pass_hash was refused"
for bad in hash-renamed pass-renamed hash-nested labels-only absent; do
  app_check assert_backend_ssh_settings "${TMP}/backend-${bad}" \
    && fail "build check: a backend whose settings do not hold both fields passed (${bad})"
done
# With CERAUI_DIR set, also read both names in the backend's source.
if [[ -n "${CERAUI_DIR:-}" ]]; then
  for field in ssh_pass ssh_pass_hash; do
    grep -Eq "^[[:space:]]*${field}: z\\.string\\(\\)\\.optional\\(\\)," "${CERAUI_DIR}/apps/backend/src/helpers/config-schemas.ts" \
      || fail "CeraUI no longer keeps '${field}' as a top-level string in its settings: the guard would lock the account on every boot"
  done
  grep -Fq 'JSON.stringify(dataToSave)' "${CERAUI_DIR}/apps/backend/src/modules/config.ts" \
    || fail "CeraUI no longer writes its settings as plain JSON: check that the guard can still read them"
  echo "ssh-firstboot-password-entry: settings contract also checked against CERAUI_DIR"
fi

echo "ssh-firstboot-password-entry: Part A static contract OK (password step at line ${step_line}, before the /etc writes at line ${dropin_line}; one read; both build checks)"

# ---------------------------------------------------------------------------
# Part B: the real script in a rootless user+mount namespace (best effort)
# ---------------------------------------------------------------------------
if ! unshare -rm --map-root-user true 2>/dev/null; then
  [[ "${CERALIVE_RUN_SSH_GUARD_NAMESPACE_CONTRACT:-skip}" != required ]] \
    || fail "rootless user+mount namespaces are unavailable and CERALIVE_RUN_SSH_GUARD_NAMESPACE_CONTRACT=required: the guard was not run"
  echo "ssh-firstboot-password-entry: rootless user+mount namespaces unavailable, skipping Part B (static contract enforced)"
  echo "ssh-firstboot-password-entry regression: PASS (static only)"
  exit 0
fi

BIN="${TMP}/bin"
CALLS="${TMP}/calls"
OUT="${TMP}/guard-output"
STATE="${TMP}/data/ceralive/ssh"
CONFIG="${TMP}/data/ceralive/config.json"
mkdir -p "${BIN}" "${TMP}/home" "${TMP}/root-home" "${TMP}/etc-keep" "${TMP}/data/ceralive"

# Made-up entries in the form the image's passwd writes (yescrypt). OLD is what a
# stale slot holds, NOW is the entry in the backend's settings, NEXT is one set
# later in a boot. PASSWORD stands for the password the backend shows.
entry() { printf '$y$j9T$MadeUpSaltForThisTest.$%s' "$(printf '%-43s' "$1" | tr ' ' '.')"; }
OLD="$(entry EntryForThisTestOnlyOLD)"
NOW="$(entry EntryForThisTestOnlyNOW)"
NEXT="$(entry EntryForThisTestOnlyNEXT)"
PASSWORD='made-up-password-for-this-test'

# Replaces the password field of user $1 with the line on stdin, by rename, as
# passwd, chpasswd and usermod do.
cat >"${BIN}/set-entry" <<'STUB'
#!/bin/sh
IFS= read -r entry
awk -F: -v OFS=: -v user="$1" -v entry="$entry" '$1 == user { $2 = entry } { print }' /etc/shadow >/etc/shadow.new \
  && mv /etc/shadow.new /etc/shadow
STUB
# The stubs record THAT they ran, never an entry. OFF_NOTE: password login over
# SSH is already off while the account is changed.
OFF_NOTE='ls /run/ceralive-ssh/sshd_config.d/*.conf >/dev/null 2>&1 && echo off-during-step'
cat >"${BIN}/chpasswd" <<STUB
#!/bin/sh
printf 'chpasswd %s\n' "\$*" >>"${CALLS}"
{ ${OFF_NOTE}; } >>"${CALLS}"
[ -z "\${STUB_FAIL_CHPASSWD:-}" ] || exit 1
[ -z "\${STUB_HANG_CHPASSWD:-}" ] || exec sleep 1000
IFS=: read -r user entry
[ -n "\${STUB_CHPASSWD_NO_CHANGE:-}" ] || printf '%s\n' "\$entry" | set-entry "\$user"
STUB
cat >"${BIN}/usermod" <<STUB
#!/bin/sh
printf 'usermod %s\n' "\$*" >>"${CALLS}"
{ ${OFF_NOTE}; } >>"${CALLS}"
[ -z "\${STUB_FAIL_USERMOD:-}" ] || exit 1
[ "\$1" = -p ] || exit 2
printf '%s\n' "\$2" | set-entry "\$3"
STUB
printf '#!/bin/sh\nprintf "chage %%s\\n" "$*" >>"%s"\nexit 0\n' "${CALLS}" >"${BIN}/chage"
# `sshd -T` answers as the real one does with the image's include in place: off
# when the guard's /run file says so. STUB_SSHD_PASSWORDS_ON plays an image whose
# include is gone, STUB_SSHD_KBD_ON one where another file turns keyboard-
# interactive login on first.
cat >"${BIN}/sshd" <<'STUB'
#!/bin/sh
case " $* " in
  *" -T "*)
    if [ -z "${STUB_SSHD_PASSWORDS_ON:-}" ] \
      && grep -qsx 'PasswordAuthentication no' /run/ceralive-ssh/sshd_config.d/*.conf; then
      echo 'passwordauthentication no'
    else
      echo 'passwordauthentication yes'
    fi
    if [ -z "${STUB_SSHD_KBD_ON:-}" ] \
      && grep -qsx 'KbdInteractiveAuthentication no' /run/ceralive-ssh/sshd_config.d/*.conf; then
      echo 'kbdinteractiveauthentication no'
    else
      echo 'kbdinteractiveauthentication yes'
    fi
    exit 0 ;;
esac
mkdir -p /run/sshd 2>/dev/null
exit 0
STUB
cat >"${BIN}/ssh-keygen" <<'STUB'
#!/bin/sh
[ -z "${STUB_FAIL_KEYGEN:-}" ] || exit 1
for t in rsa ecdsa ed25519; do : >"/etc/ssh/ssh_host_${t}_key"; : >"/etc/ssh/ssh_host_${t}_key.pub"; done
exit 0
STUB
printf '#!/bin/sh\nexit 0\n' >"${BIN}/logger"
# A python that does not start.
NOPYTHON="${TMP}/nopython"
mkdir -p "${NOPYTHON}"
printf '#!/bin/sh\nexit 127\n' >"${NOPYTHON}/python3"
chmod 0755 "${BIN}"/* "${NOPYTHON}"/*

# The dynamic loader's and NSS's own files and the alternatives links (awk), kept
# so that binaries still start once /etc is replaced by an empty tmpfs.
for f in ld.so.cache ld.so.conf ld.so.conf.d nsswitch.conf alternatives; do
  [[ -e "/etc/${f}" ]] && cp -a "/etc/${f}" "${TMP}/etc-keep/"
done

# One "boot" = a fresh /run and the /etc of one slot (only its shadow file is
# carried from boot to boot). $1 slot, $2 data|nodata|nofstab|onslot|onslot-bare
# (the settings, if there are any, on the slot's own file system, as under a
# mount point; bare: not even their directory), then actions:
#   guard           the guard, as ceralive-ssh-firstboot.service runs it
#   guard-traced    the same, started with shell tracing on
#   guard-keyfail   the same, failing at its host-key step (after the password step)
#   backend=NAME    the backend sets the password (entry from ${TMP}/entry-NAME)
# The two mounts must succeed before anything is written: without them the
# writes below would land in the runner's own /run and /etc.
BOOT="${TMP}/boot.sh"
cat >"${BOOT}" <<BOOT_EOF
set -u
slot="\$1"; mode="\$2"; shift 2
mount -t tmpfs none /run || exit 97
mount -t tmpfs none /etc || exit 97
[ -z "\$(ls -A /etc)" ] || exit 97
cp -a "${TMP}/etc-keep/." /etc/
printf 'root:x:0:0::%s:/bin/bash\nceralive:x:0:0::%s:/bin/bash\n' "${TMP}/root-home" "${TMP}/home" >/etc/passwd
printf 'root:x:0:\nceralive:x:0:\n' >/etc/group
mkdir -p /etc/ssh /etc/ceralive
cp "${TMP}/slot-\${slot}.shadow" /etc/shadow
printf 'Include /etc/ssh/sshd_config.d/*.conf\n' >/etc/ssh/sshd_config
case "\${mode}" in
  data)    printf 'PARTLABEL=data\t/data\text4\tdefaults,noatime,nofail\t0\t2\n' >/etc/fstab
           export CERALIVE_SSH_STATE_DIR="${STATE}" ;;
  onslot)  printf 'PARTLABEL=data\t/data\text4\tdefaults,noatime,nofail\t0\t2\n' >/etc/fstab
           export CERALIVE_SSH_STATE_DIR="${STATE}"
           mkdir -p /etc/under-data/ceralive
           [ ! -f "${CONFIG}" ] || install -m 0600 "${CONFIG}" /etc/under-data/ceralive/config.json
           export CERALIVE_BACKEND_CONFIG=/etc/under-data/ceralive/config.json ;;
  onslot-bare)
           printf 'PARTLABEL=data\t/data\text4\tdefaults,noatime,nofail\t0\t2\n' >/etc/fstab
           export CERALIVE_SSH_STATE_DIR="${STATE}"
           mkdir -p /etc/under-data
           export CERALIVE_BACKEND_CONFIG=/etc/under-data/ceralive/config.json ;;
  nodata)  printf 'PARTLABEL=data\t/data\text4\tdefaults,noatime,nofail\t0\t2\n' >/etc/fstab ;;
  nofstab) : >/etc/fstab ;;
esac
[ ! -e "${TMP}/debug-image" ] || : >/etc/ceralive/debug-image
export PATH="${BIN}:\$PATH"
[ -z "\${STUB_NO_PYTHON:-}" ] || PATH="${NOPYTHON}:\$PATH"
rc=0
for action in "\$@"; do
  case "\${action}" in
    guard)         bash "${FIRSTBOOT_SH}" >>"${OUT}" 2>&1 || rc=\$? ;;
    guard-traced)  bash -x "${FIRSTBOOT_SH}" >>"${OUT}" 2>&1 || rc=\$? ;;
    guard-keyfail) STUB_FAIL_KEYGEN=1 bash "${FIRSTBOOT_SH}" >>"${OUT}" 2>&1 || echo guard-failed >>"${TMP}/events" ;;
    backend=*)     set-entry ceralive <"${TMP}/entry-\${action#backend=}" ;;
  esac
done
cp /etc/shadow "${TMP}/slot-\${slot}.shadow"
if ls /run/ceralive-ssh/sshd_config.d/*.conf >/dev/null 2>&1; then echo off; else echo on; fi >"${TMP}/password-login"
echo "\${rc}" >"${TMP}/guard-rc"
BOOT_EOF
printf '%s\n' "${OLD}" >"${TMP}/entry-OLD"
printf '%s\n' "${NOW}" >"${TMP}/entry-NOW"
printf '%s\n' "${NEXT}" >"${TMP}/entry-NEXT"

: >"${OUT}"
boot() { # slot mode actions...
  : >"${CALLS}"; : >"${TMP}/events"
  # Bounded: a guard that waits on its input must fail this test, not hang it.
  timeout 120 unshare -rm --map-root-user bash "${BOOT}" "$@" >"${TMP}/boot.out" 2>&1 \
    || { cat "${TMP}/boot.out" >&2; fail "the test namespace failed or the guard did not come back ($*)"; }
}
calls()          { grep -cE "$1" "${CALLS}" 2>/dev/null || true; }
guard_rc()       { cat "${TMP}/guard-rc"; }
password_login() { cat "${TMP}/password-login"; }
slot_entry()     { awk -F: '$1 == "ceralive" { print $2 }' "${TMP}/slot-$1.shadow"; }
set_slot()       { printf 'root:!:19000:0:99999:7:::\nceralive:%s:19000:0:99999:7:::\n' "$2" >"${TMP}/slot-$1.shadow"; }
fresh_data()     { rm -rf "${TMP}/data"; mkdir -p "${TMP}/data/ceralive"; }
# The settings file as the backend writes it: one line of JSON.stringify output,
# mode 0600, `ssh_pass` and `ssh_pass_hash` top-level strings side by side.
settings() { rm -rf "${CONFIG}"; printf '%s' "$1" >"${CONFIG}"; chmod 0600 "${CONFIG}"; }
settings_with() { # entry
  settings "{\"password_hash\":\"made-up\",\"max_br\":5000,\"ssh_pass\":\"${PASSWORD}\",\"ssh_pass_hash\":\"$1\",\"ssh_persistent\":true}"
}
settings_print() { stat -c '%i %Y %s %a' "${CONFIG}"; sha256sum <"${CONFIG}"; }
is() { # what, got, want: never prints an entry
  [[ "$2" == "$3" ]] || fail "$1"
}
LOCK_CALL='^usermod -p ! ceralive$'
PUT_CALL='^chpasswd -e$'
OFF_DURING='^off-during-step$'

# --- 1 + 2: fresh card, then the same slot again ------------------------------
fresh_data; set_slot A '!'
boot A data guard backend=NOW
is "fresh card: the guard failed" "$(guard_rc)" 0
is "fresh card: the image's lock mark was rewritten although it was already a lock" "$(calls "${LOCK_CALL}")" 0
is "fresh card: an entry was put onto a card that has no settings" "$(calls "${PUT_CALL}")" 0
is "fresh card: the once-per-card forced change did not run exactly once" "$(calls '^chage -d 0 ceralive$')" 1
is "fresh card: password login over SSH was switched off although the account is locked" "$(password_login)" on
[[ ! -e "${CONFIG}" ]] || fail "fresh card: the guard created a settings file"

settings_with "${NOW}"
before="$(settings_print)"
boot A data guard
is "same slot: the guard failed" "$(guard_rc)" 0
is "same slot: the account was touched although slot and settings agree" "$(calls '^(usermod|chpasswd) ')" 0
is "same slot: the forced change ran again" "$(calls '^chage ')" 0
is "same slot: the entry changed" "$(slot_entry A)" "${NOW}"
is "same slot: password login over SSH is off" "$(password_login)" on
is "same slot: the guard wrote, replaced or re-moded the settings file" "$(settings_print)" "${before}"

# --- 3: a slot written by an update, and a mirrored slot with an older entry ---
set_slot B '!'
boot B data guard
is "updated slot: the guard failed" "$(guard_rc)" 0
is "updated slot: the settings' entry was not put onto the slot before sshd" "$(slot_entry B)" "${NOW}"
is "updated slot: the account was locked although the settings hold its password" "$(calls "${LOCK_CALL}")" 0
is "updated slot: password login over SSH is off" "$(password_login)" on
is "updated slot: password login over SSH was not off while the entry was put onto the slot" "$(calls "${OFF_DURING}")" 1
is "updated slot: the guard wrote, replaced or re-moded the settings file" "$(settings_print)" "${before}"

set_slot A "${OLD}"
boot A data guard
is "mirrored slot: the slot kept its older entry (an older password would log in until the backend starts)" "$(slot_entry A)" "${NOW}"
is "mirrored slot: password login over SSH is off" "$(password_login)" on

# --- 4: a password that was set and not saved -----------------------------------
# The backend set a new password on this slot and could not save its settings
# (or the power went between the two). The settings still hold the one it shows.
set_slot A "${NEXT}"
boot A data guard
is "set and not saved: the unsaved entry survived the boot" "$(slot_entry A)" "${NOW}"

# --- 5: a second guard run in one boot ------------------------------------------
# The first run puts the settings' entry on. The backend then sets a new password
# (a Reset). A second run (a restart by hand, or `systemctl start ssh` after a
# failure) must leave that password alone, whatever the settings say by then.
set_slot A "${OLD}"
boot A data guard backend=NEXT guard
is "second run: the guard failed" "$(guard_rc)" 0
is "second run: the entry was put on more than once in one boot" "$(calls "${PUT_CALL}")" 1
is "second run: the password the backend set was taken away again" "$(slot_entry A)" "${NEXT}"
# The same after a run that locked.
rm -f "${CONFIG}"; set_slot A "${OLD}"
boot A data guard backend=NEXT guard
is "second run after a lock: the account was locked more than once in one boot" "$(calls "${LOCK_CALL}")" 1
is "second run after a lock: the password the backend set was taken away again" "$(slot_entry A)" "${NEXT}"
settings_with "${NOW}"

# --- 6: no data partition --------------------------------------------------------
if mountpoint -q /data 2>/dev/null; then
  echo "ssh-firstboot-password-entry: this host has /data mounted, skipping the no-data-partition cases"
else
  set_slot A "${OLD}"
  boot A nodata guard
  is "no data partition: the guard failed" "$(guard_rc)" 0
  is "no data partition: the slot's entry was changed (the console must take the password this slot has)" "$(slot_entry A)" "${OLD}"
  is "no data partition: the account was touched" "$(calls '^(usermod|chpasswd|chage) ')" 0
  is "no data partition: password login over SSH stayed on with an entry nobody can vouch for" "$(password_login)" off
  STUB_SSHD_PASSWORDS_ON=1 boot A nodata guard
  [[ "$(guard_rc)" != 0 ]] \
    || fail "password login must be off but sshd would still take passwords, and the guard did not fail: sshd would start"
  STUB_SSHD_KBD_ON=1 boot A nodata guard
  [[ "$(guard_rc)" != 0 ]] \
    || fail "password login must be off but sshd would still ask for one keyboard-interactively, and the guard did not fail"
  # The same when /etc/fstab does not name the partition (emptied, edited): every
  # image has one, and without it the backend's settings are out of reach.
  boot A nofstab guard
  is "no data partition and no fstab line: the guard failed" "$(guard_rc)" 0
  is "no data partition and no fstab line: the account was changed" "$(slot_entry A)" "${OLD}"
  is "no data partition and no fstab line: the account was touched" "$(calls '^(usermod|chpasswd|chage) ')" 0
  is "no data partition and no fstab line: password login over SSH stayed on with an entry nobody can vouch for" "$(password_login)" off
  # A locked account on such a boot gets no mark either: the once-per-card flag
  # is out of reach with the partition.
  set_slot A '!'
  boot A nodata guard
  is "no data partition, locked account: the guard failed" "$(guard_rc)" 0
  is "no data partition, locked account: the account was touched" "$(calls '^(usermod|chpasswd|chage) ')" 0
  is "no data partition, locked account: password login over SSH stayed on" "$(password_login)" off
fi

# --- 7: the step itself fails ----------------------------------------------------
# The entry cannot be put on: the slot's older one must not log in, so the
# account is locked. Password login stays as configured (nothing matches a lock).
set_slot B "${OLD}"
STUB_FAIL_CHPASSWD=1 boot B data guard
is "failing chpasswd: the guard failed too (sshd would stay down; key login must go on)" "$(guard_rc)" 0
is "failing chpasswd: the slot's older entry was left in place" "$(slot_entry B)" '!'
is "failing chpasswd: password login over SSH was switched off although the account is locked" "$(password_login)" on
is "failing chpasswd: password login over SSH was not off while the step ran" "$(calls "${OFF_DURING}")" 2
# chpasswd reports success and the slot does not have the entry.
set_slot B "${OLD}"
STUB_CHPASSWD_NO_CHANGE=1 boot B data guard
is "chpasswd without effect: the slot's older entry was left in place" "$(slot_entry B)" '!'
# chpasswd does not come back: the guard gives it 30 s, then locks.
set_slot B "${OLD}"
STUB_HANG_CHPASSWD=1 boot B data guard-traced
is "chpasswd that does not come back: the guard failed too" "$(guard_rc)" 0
is "chpasswd that does not come back: the slot's older entry was left in place" "$(slot_entry B)" '!'
# The lock fails too: the slot's older entry is still there, so password login
# over SSH is off for the boot.
set_slot B "${OLD}"
STUB_FAIL_CHPASSWD=1 STUB_FAIL_USERMOD=1 boot B data guard
is "failing chpasswd and usermod: the guard failed too" "$(guard_rc)" 0
is "failing chpasswd and usermod: password login over SSH stayed on with the slot's older entry" "$(password_login)" off
rm -f "${CONFIG}"; set_slot A "${OLD}"
STUB_FAIL_USERMOD=1 boot A data guard
is "no settings, failing usermod: the guard failed too" "$(guard_rc)" 0
is "no settings, failing usermod: password login over SSH stayed on with the slot's older entry" "$(password_login)" off
settings_with "${NOW}"

# --- 8: lab debug image ----------------------------------------------------------
: >"${TMP}/debug-image"
set_slot A "${OLD}"
boot A data guard
is "debug image: the guard failed" "$(guard_rc)" 0
is "debug image: the injected password was changed by the guard" "$(calls '^(usermod|chpasswd|chage) ')" 0
is "debug image: the entry changed" "$(slot_entry A)" "${OLD}"
is "debug image: password login over SSH is off" "$(password_login)" on
rm -f "${TMP}/debug-image"

# --- 9: the backend's settings decide ---------------------------------------------
# Each of these is a box without a password the guard may put back: the slot's
# older entry goes, and the account has no password until the backend sets one.
no_password_case() { # label
  local print=""
  [[ ! -e "${CONFIG}" ]] || print="$(settings_print)"
  set_slot A "${OLD}"
  boot A data guard
  is "$1: the guard failed" "$(guard_rc)" 0
  is "$1: an entry was put onto the slot" "$(calls "${PUT_CALL}")" 0
  is "$1: the slot's old entry stayed" "$(slot_entry A)" '!'
  is "$1: password login over SSH was switched off although the account is locked" "$(password_login)" on
  if [[ -n "${print}" ]]; then is "$1: the guard changed the settings file" "$(settings_print)" "${print}"
  else [[ ! -e "${CONFIG}" ]] || fail "$1: the guard created a settings file"; fi
}
with_entry() { settings "{\"ssh_pass\":\"${PASSWORD}\",\"ssh_pass_hash\":$1}"; }   # $1: a JSON value
rm -f "${CONFIG}";                                                      no_password_case "no settings file"
settings '{"password_hash":"made-up","max_br":5000}';                   no_password_case "settings without either field"
settings "{\"ssh_pass\":\"\",\"ssh_pass_hash\":\"${NOW}\"}";            no_password_case "empty ssh_pass"
settings "{\"ssh_pass\":null,\"ssh_pass_hash\":\"${NOW}\"}";            no_password_case "ssh_pass that is not a string"
settings "{\"ssh_pass_hash\":\"${NOW}\"}";                              no_password_case "ssh_pass_hash without ssh_pass"
settings "{\"ssh_pass\":\"${PASSWORD}\"}";                              no_password_case "ssh_pass without ssh_pass_hash"
settings "{\"ssh_pass\":\"${PASSWORD}\",\"ssh_password_hash\":\"${NOW}\"}"; no_password_case "the entry under another name"
settings "{\"ssh_password\":\"${PASSWORD}\",\"ssh_pass_hash\":\"${NOW}\"}"; no_password_case "the password under another name"
settings "{\"relay\":{\"ssh_pass\":\"${PASSWORD}\",\"ssh_pass_hash\":\"${NOW}\"}}"; no_password_case "both fields only inside another object"
settings "{\"ssh_pass\":\"${PASSWORD}\",\"ssh_pass_hash\":\"${NOW}\"";  no_password_case "settings file cut short"
settings "[\"ssh_pass\",\"${PASSWORD}\",\"ssh_pass_hash\",\"${NOW}\"]"; no_password_case "settings file that is not an object"
: >"${CONFIG}"; chmod 0600 "${CONFIG}";                                 no_password_case "empty settings file"
# A file the backend itself refuses (it starts over without it) holds no password.
settings "{\"ssh_pass\":\"${PASSWORD}\",\"ssh_pass_hash\":\"${OLD}\",\"ssh_pass_hash\":\"${NOW}\"}"; no_password_case "entry named twice"
settings "{\"ssh_pass\":\"\",\"ssh_pass\":\"${PASSWORD}\",\"ssh_pass_hash\":\"${NOW}\"}"; no_password_case "password named twice"
settings "{\"relay\":{\"id\":1,\"id\":2},\"ssh_pass\":\"${PASSWORD}\",\"ssh_pass_hash\":\"${NOW}\"}"; no_password_case "a member named twice elsewhere"
settings "{\"max_br\":NaN,\"ssh_pass\":\"${PASSWORD}\",\"ssh_pass_hash\":\"${NOW}\"}"; no_password_case "a value JSON does not have"
settings_with "${NOW}"; printf '\357\273\277%s' "$(cat "${CONFIG}")" >"${CONFIG}.bom"; mv "${CONFIG}.bom" "${CONFIG}"; chmod 0600 "${CONFIG}"
                                                                        no_password_case "settings with a byte-order mark"
settings_with "${NOW}"; iconv -f UTF-8 -t UTF-16 "${CONFIG}" >"${CONFIG}.wide"; mv "${CONFIG}.wide" "${CONFIG}"; chmod 0600 "${CONFIG}"
                                                                        no_password_case "settings that are not UTF-8"
# An entry that is not exactly one yescrypt entry is not put on.
with_entry "\"${NOW/j9T/j9U}\"";                                        no_password_case "yescrypt entry with parameters passwd never writes"
for never in jGT j6T j5T j95 j65 j7U; do
  with_entry "\"${NOW/j9T/${never}}\"";                                 no_password_case "yescrypt entry with a cost passwd never writes (${never})"
done
with_entry "\"${NOW/Test./Tes.}\"";                                     no_password_case "yescrypt entry with a short salt"
with_entry "\"${NOW/Test./Test2}\"";                                    no_password_case "yescrypt entry whose salt ends as no salt can"
with_entry "\"${NOW%?}E\"";                                             no_password_case "yescrypt entry whose hash ends as no hash can"
with_entry "\"${NOW/Test./Test..}\"";                                   no_password_case "yescrypt entry with a long salt"
with_entry "\"${NOW/j9T/j\u0669T}\"";                                   no_password_case "entry with a digit that is not ASCII"
with_entry '""';                                                        no_password_case "empty entry"
with_entry 'null';                                                      no_password_case "entry that is not a string"
with_entry '12345';                                                     no_password_case "entry that is a number"
with_entry '"!"';                                                       no_password_case "entry that is a lock mark"
with_entry '"*"';                                                       no_password_case "entry that is a star"
with_entry "\"!${NOW}\"";                                               no_password_case "entry with a lock mark in front"
with_entry "\" ${NOW}\"";                                               no_password_case "entry with a blank in front"
with_entry "\"${NOW} \"";                                               no_password_case "entry with a blank behind"
with_entry "\"${NOW}\\n\"";                                             no_password_case "entry with a line end behind"
with_entry "\"${NOW}\\nroot:${NOW}\"";                                  no_password_case "entry that carries a second line"
with_entry "\"${NOW}:0:0\"";                                            no_password_case "entry with more fields behind"
with_entry "\"${NOW}x\"";                                               no_password_case "entry one character too long"
with_entry "\"${NOW%?}\"";                                              no_password_case "entry one character too short"
with_entry "\"\$6\$madeupsalt\$$(printf '%086d' 0)\"";                  no_password_case "entry in another scheme (sha512)"
with_entry "\"\$1\$madeup\$0000000000000000000000\"";                   no_password_case "entry in another scheme (md5)"
with_entry "\"\$y\$j9T\$${NOW##*\$}\"";                                 no_password_case "yescrypt entry without a salt field"
with_entry "\"${NOW/MadeUp/Made\\tUp}\"";                               no_password_case "entry with a control character"
with_entry "\"${NOW/MadeUp/Made:Up}\"";                                 no_password_case "entry with a colon inside"
# The shape the backend writes puts the entry on, whatever the order or spacing.
with_password_case() { # label
  set_slot A "${OLD}"
  boot A data guard
  is "$1: the settings' entry was not put onto the slot" "$(slot_entry A)" "${NOW}"
  is "$1: password login over SSH is off" "$(password_login)" on
}
settings_with "${NOW}";                                                 with_password_case "settings as the backend writes them"
settings "{ \"max_br\": 5000, \"ssh_pass_hash\": \"${NOW}\", \"ssh_pass\": \"${PASSWORD}\" }"; with_password_case "settings with spaces and the other order"
# Every cost factor passwd can be set to (1 to 11) is an entry of this image.
for cost in j75 j85 j7T j8T jAT jBT jCT jDT jET jFT; do
  with_entry "\"${NOW/j9T/${cost}}\""; set_slot A "${OLD}"; boot A data guard
  is "entry made with another cost factor (${cost}): not put onto the slot" "$(calls "${PUT_CALL}")" 1
done
settings_with "${NOW}"

# --- 10: settings nobody can vouch for ---------------------------------------------
# The file is there and is not a plain file of root's that only root can write, or
# it cannot be read. That is not "no password": nobody can tell. The slot's entry
# stays as it is (the console takes what this slot has) and password login over
# SSH is off for the boot.
cannot_tell_case() { # label
  is "$1: the guard failed" "$(guard_rc)" 0
  is "$1: the slot's entry was changed" "$(slot_entry A)" "${OLD}"
  is "$1: the account was touched" "$(calls '^(usermod|chpasswd) ')" 0
  is "$1: password login over SSH stayed on with an entry nobody can vouch for" "$(password_login)" off
}
rm -f "${CONFIG}"; mkdir "${CONFIG}"; set_slot A "${OLD}"
boot A data guard;                    cannot_tell_case "settings that are a directory"
rmdir "${CONFIG}"
mkfifo "${CONFIG}"; set_slot A "${OLD}"
boot A data guard;                    cannot_tell_case "settings that are a pipe"
rm -f "${CONFIG}"
settings_with "${NOW}"; mv "${CONFIG}" "${CONFIG}.real"; ln -s "${CONFIG}.real" "${CONFIG}"; set_slot A "${OLD}"
boot A data guard;                    cannot_tell_case "settings that are a link"
[[ -L "${CONFIG}" && -f "${CONFIG}.real" ]] || fail "settings that are a link: the guard moved or removed the link or its target"
rm -f "${CONFIG}" "${CONFIG}.real"
# A link further up the path: the settings are a plain file of root's, in a
# directory that is reached through a link.
settings_with "${NOW}"; mv "${TMP}/data/ceralive" "${TMP}/data/ceralive.real"; ln -s ceralive.real "${TMP}/data/ceralive"; set_slot A "${OLD}"
boot A data guard;                    cannot_tell_case "settings in a directory that is a link"
[[ -L "${TMP}/data/ceralive" && -f "${TMP}/data/ceralive.real/config.json" ]] || fail "settings in a directory that is a link: the guard moved or removed the link or its target"
rm -f "${TMP}/data/ceralive"; mv "${TMP}/data/ceralive.real" "${TMP}/data/ceralive"
# Well-formed settings of root's that lie on the slot's own file system: what the
# guard would find under the mount point if the data partition were not there
# after all.
settings_with "${NOW}"; set_slot A "${OLD}"
boot A onslot guard;                  cannot_tell_case "settings on the slot's own file system"
# The same place with nothing in it: a data partition that went away after the
# mount check leaves an empty mount point. That is not a box without a password:
# the slot's entry stays for the console instead of a lock.
rm -f "${CONFIG}"; set_slot A "${OLD}"
boot A onslot guard;                  cannot_tell_case "no settings, in a directory on the slot's own file system"
set_slot A "${OLD}"
boot A onslot-bare guard;             cannot_tell_case "no settings directory, under a directory on the slot's own file system"
settings_with "${NOW}"; chmod 0660 "${CONFIG}"; set_slot A "${OLD}"
boot A data guard;                    cannot_tell_case "group-writable settings"
is "group-writable settings: the guard changed the file's mode" "$(stat -c %a "${CONFIG}")" 660
settings_with "${NOW}"; chmod 0602 "${CONFIG}"; set_slot A "${OLD}"
boot A data guard;                    cannot_tell_case "world-writable settings"
# Larger than the backend reads (8 MiB): not read at all. A sparse file, so the
# case costs no disk.
settings_with "${NOW}"; truncate -s $((8 * 1024 * 1024 + 1)) "${CONFIG}"; set_slot A "${OLD}"
boot A data guard;                    cannot_tell_case "settings larger than the backend reads"
settings_with "${NOW}"; set_slot A "${OLD}"
STUB_NO_PYTHON=1 boot A data guard;   cannot_tell_case "python does not start"
# A file that is not root's. In the namespace the user who runs this test is
# root, and every other owner is a foreign one. As root, a well-formed settings
# file is handed to another user; otherwise a system file stands in (it is no
# settings file, so a guard that used it would lock the account, not leave it).
foreign=""
if [[ "$(id -u)" == 0 ]]; then
  cp "${CONFIG}" "${TMP}/foreign-settings.json"; chmod 0644 "${TMP}/foreign-settings.json"
  chown 65534 "${TMP}/foreign-settings.json" && foreign="${TMP}/foreign-settings.json"
else
  for f in /usr/lib/os-release /usr/bin/env /usr/bin/true; do
    if [[ -f "${f}" && ! -L "${f}" && "$(realpath "${f}")" == "${f}" && -r "${f}" && "$(stat -c %u "${f}")" != "$(id -u)" && "$(stat -c %A "${f}")" != ?????w* && "$(stat -c %A "${f}")" != ????????w? ]]; then foreign="${f}"; break; fi
  done
fi
[[ -n "${foreign}" ]] || fail "found no file of another owner to stand in for foreign settings"
set_slot A "${OLD}"
CERALIVE_BACKEND_CONFIG="${foreign}" boot A data guard; cannot_tell_case "settings of another owner"
# Readable by others is not writable by others: a 0644 file of root's is used.
settings_with "${NOW}"; chmod 0644 "${CONFIG}"; with_password_case "settings readable by others"
settings_with "${NOW}"

# --- 11: the password-expired mark -------------------------------------------------
# A first run does the password step and fails later (host keys). The backend
# sets its password. The second run must not expire that password.
fresh_data; set_slot A '!'
boot A data guard-keyfail backend=NOW guard
grep -qx guard-failed "${TMP}/events" || fail "second run after a failure: the first run did not fail, so this case proves nothing"
is "second run after a failure: the guard failed again" "$(guard_rc)" 0
is "second run after a failure: the password the backend set was expired" "$(calls '^chage ')" 0
is "second run after a failure: the backend's entry changed" "$(slot_entry A)" "${NOW}"
boot A data guard
is "boot after that: the once-per-card forced change ran after all, on a password the backend set" "$(calls '^chage ')" 0
# The same without the backend's step in between: the second run still sets no
# mark, since it cannot know that the backend is not setting the password now.
fresh_data; set_slot A '!'
boot A data guard-keyfail guard
grep -qx guard-failed "${TMP}/events" || fail "second run after a failure, account still locked: the first run did not fail, so this case proves nothing"
is "second run after a failure, account still locked: the guard failed again" "$(guard_rc)" 0
is "second run after a failure, account still locked: the mark was set by a run that did not do the password step" "$(calls '^chage ')" 0
# This card's SSH state is gone (its once-per-card flag with it) and the settings
# are not. The backend finds its entry in place and would never clear the mark.
fresh_data; settings_with "${NOW}"; set_slot A "${OLD}"
boot A data guard
is "SSH state removed, settings kept: the settings' entry was not put onto the slot" "$(slot_entry A)" "${NOW}"
is "SSH state removed, settings kept: the password the backend shows was expired" "$(calls '^chage ')" 0
# The same card state, and nobody can vouch for the settings: the slot's entry
# stays, and it may well be the backend's.
fresh_data; settings_with "${NOW}"; chmod 0660 "${CONFIG}"; set_slot A "${OLD}"
boot A data guard
is "SSH state removed, settings nobody can vouch for: the slot's password was expired" "$(calls '^chage ')" 0
is "SSH state removed, settings nobody can vouch for: the slot's entry was changed" "$(slot_entry A)" "${OLD}"
# And with a lock that fails: the slot's entry stays there too.
fresh_data; set_slot A "${OLD}"
STUB_FAIL_USERMOD=1 boot A data guard
is "SSH state removed, failing lock: the slot's password was expired" "$(calls '^chage ')" 0
fresh_data; settings_with "${NOW}"

# --- 12: tracing --------------------------------------------------------------------
# Started with `bash -x`, the guard must not trace an entry on any path that
# handles one: putting it on (also when chpasswd fails or does not come back),
# finding it in place, locking (also when the lock fails), and leaving it.
set_slot A "${OLD}"
boot A data guard-traced
is "traced run, put: the guard failed" "$(guard_rc)" 0
is "traced run, put: the settings' entry was not put onto the slot" "$(calls "${PUT_CALL}")" 1
boot A data guard-traced
is "traced run, in place: the account was touched" "$(calls '^(usermod|chpasswd) ')" 0
rm -f "${CONFIG}"; set_slot A "${OLD}"
boot A data guard-traced
is "traced run, lock: the account was not locked" "$(calls "${LOCK_CALL}")" 1
settings_with "${NOW}"; chmod 0660 "${CONFIG}"; set_slot A "${OLD}"
boot A data guard-traced
is "traced run, cannot tell: password login over SSH stayed on" "$(password_login)" off
settings_with "${NOW}"; set_slot B "${OLD}"
STUB_FAIL_CHPASSWD=1 boot B data guard-traced
is "traced run, failing chpasswd: the slot's older entry was left in place" "$(slot_entry B)" '!'

set_slot B "${OLD}"
STUB_FAIL_CHPASSWD=1 STUB_FAIL_USERMOD=1 boot B data guard-traced
is "traced run, failing chpasswd and lock: password login over SSH stayed on" "$(password_login)" off
if ! mountpoint -q /data 2>/dev/null; then
  set_slot A "${OLD}"
  boot A nodata guard-traced
  is "traced run, no data partition: password login over SSH stayed on" "$(password_login)" off
fi

# --- 13: nothing the guard printed holds an entry or the password -------------------
grep -q '^+ ' "${OUT}" || fail "the traced runs left no trace, so the checks below prove nothing about tracing"
# All a traced run shows is the guard switching tracing off.
! grep '^+' "${OUT}" | grep -qvx '+ set +x' || fail "the guard went on tracing its commands after its first line"
for secret in "${OLD}" "${NOW}" "${NEXT}" "${PASSWORD}" "${NOW##*\$}" "${OLD##*\$}"; do
  ! grep -Fq -- "${secret}" "${OUT}" || fail "the guard printed a password entry or the password"
  ! grep -Fq -- "${secret}" "${CALLS}" || fail "a password entry or the password was passed on a command line"
done
[[ -s "${OUT}" ]] || fail "the guard's output was not captured, so the check above proves nothing"

echo "ssh-firstboot-password-entry: Part B runtime OK (settings' entry onto updated and mirrored slots; an unsaved password does not survive a boot; one decision per boot; password login off without the data partition, with settings nobody can vouch for and after a step that failed twice; settings without a password lock the account; the settings file is only read; no entry printed, traced or not)"
echo "ssh-firstboot-password-entry regression: PASS"
