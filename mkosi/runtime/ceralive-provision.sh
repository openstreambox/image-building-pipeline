#!/bin/bash
#
# ceralive-provision.sh — first-boot WiFi provisioning portal.
#   Part 1 (Task 11): AP-mode trigger + NM-native hotspot bring-up.
#   Part 2 (Task 14): captive-portal lifecycle, credential handoff, and the
#                     four-condition teardown (MAC6 end-state).
#
# Committed standalone artifact (single source of truth under mkosi/runtime/).
# Installed to /usr/local/sbin/ceralive-provision and run by ceralive-provision.service,
# exactly like setup_boot_healthcheck installs ceralive-healthcheck.sh (Task 6 pattern).
#
# WHY: a freshly-flashed appliance with no WiFi credentials and no wired/modem uplink
# is unreachable — there is no way to hand it network config. This brings up a
# self-hosted WPA2 hotspot AND a captive portal so an operator can join it and
# submit WiFi credentials, WITHOUT a screen/keyboard on the device.
#
# TRIGGER LOGIC (evaluated at runtime; the unit cannot express it as static Conditions):
#   1. RE-TRIGGER (factory-reset hook): if the force flag exists, start the portal
#      unconditionally — even when WiFi profiles already exist.
#   2. DEFAULT TRIGGER: start the portal IFF there are NO stored (non-AP) NM WiFi
#      profiles on /data AND no link-up connectivity appears within a boot grace
#      window (60-90s). Either a stored profile OR connectivity suppresses it.
#   3. UNVERIFIED JOIN: a network the portal saved but no join has verified yet
#      (pending-join, see §CREDENTIAL HANDOFF) does not count as a stored profile. The
#      grace window decides: connectivity with that profile active verifies it;
#      otherwise it is deleted, last-error says so and the portal starts again.
#
#   EC4: a RAUC A/B update that PRESERVES /data keeps the stored WiFi profiles, so
#        condition (2) is false and the portal correctly does NOT start after an OTA.
#   CONFLICT SAFETY: the AP only comes up when there is ZERO connectivity, so srtla
#        bonding/streaming is impossible anyway and the AP never contends for a live
#        uplink. An uplink that appears later ends the setup once nobody uses it (next).
#
# LATE UPLINK (ceralive-provision-watch.service, verb `watch`): a modem that registers
#   after the grace window, a cable plugged in later or a second Wi-Fi adapter puts the
#   box online while the setup AP is up, and the AP keeps the normal web page away. The
#   watcher runs beside the AP and ends the setup (teardown_ap) once a default route has
#   held for WATCH_QUIET seconds and nobody is using the hotspot. A joined station, or a
#   save whose join is not settled, always keeps the setup; after either, the hotspot
#   stays WATCH_GRACE seconds more, for a phone that was locked or left the network to
#   look something up. An unreadable station list counts as somebody there. The setup a
#   factory reset asked for (force flag) starts in spite of an uplink, so no uplink
#   ends it either. A network joined by hand on wlan0 keeps its link.
#
# AP MODE: NetworkManager-NATIVE AP (802-11-wireless.mode ap + ipv4.method shared).
#   Preferred over hostapd+dnsmasq — fewer moving parts and NO extra packages: NM
#   drives wpa_supplicant in AP mode and runs its internal dnsmasq for DHCP on the
#   shared subnet. Both RK3588 boards passed the hardware AP/teardown drill on
#   2026-09-25; hostapd is no longer explicitly installed. NM-native AP is
#   supported since NM 1.0. AP mode still needs a capable wlan driver; both
#   shipped RK3588 boards passed that hardware check — see
#   docs/agents/add-on-subsystem.md and docs/wifi-provisioning.md for its limits.
#
# CAPTIVE PORTAL (Task 14): served by ceralive-portal.{socket,@.service} (systemd
#   socket activation, Accept=yes) running the bash handler /usr/local/sbin/ceralive-portal
#   on 192.168.42.1:80. The portal is NOT a CeraUI integration (SC2) — it is a plain
#   standalone HTML page. Chosen serving mechanism: systemd socket activation + bash,
#   the lightest viable option ALREADY in the image (no busybox/python3/socat/nc are
#   shipped — socat/netcat were moved to the debug add-on; see manifests/packages/removed.md).
#
#   DNS CAPTURE: an address=/#/192.168.42.1 wildcard dropped into
#   /etc/NetworkManager/dnsmasq-shared.d makes every hostname resolve to the gateway
#   while the AP is up, so the operator's device pops its captive-portal sign-in.
#
#   PORT 80 HANDOFF (the coexistence decision): CeraUI's backend (ceralive.service)
#   binds [80, 8080, 81] in production, trying 80 first (CeraUI rpc/server.ts). On a
#   clean first boot it already owns 0.0.0.0:80 long before the 60-90s grace window
#   elapses, which would shadow the portal's 192.168.42.1:80. So provisioning STOPS
#   ceralive.service before binding the portal (Restart=always does NOT re-fire on an
#   explicit stop), and teardown STARTS it again so CeraUI re-binds 80 on the new
#   uplink IP (MAC6 condition d). The portal owns port 80 only while the AP is up.
#   With the button ingress, CeraUI moves to 18080 and ceralive-button-ingress.service
#   owns :80/:443 per address, including 192.168.42.1%wlan0 once the AP is up; it is
#   stopped together with CeraUI for the same reason, and stays down with the AP.
#   CeraUI itself starts again there as soon as the portal listens: on 18080 it is in
#   nobody's way, the setup marker keeps it off wlan0, and only CeraUI brings modems
#   online, so with it stopped a late modem would never become an uplink at all.
#   Without the ingress it would bind port 80, and stays stopped until teardown.
#
# CREDENTIAL HANDOFF (the captive-portal handoff problem): the portal POST handler
#   writes the user's WiFi profile via nmcli (credentials land ONLY in NM's own
#   /data-backed system-connections store — never a temp file or config.json), answers
#   the browser with a "connecting…" page, then triggers a DETACHED worker
#   (`ceralive-provision connect <con>` via `systemd-run`, so it survives the
#   per-connection portal service being torn down). The worker drops the AP, switches
#   wlan0 to client mode, and joins the target with a bounded timeout. On success it
#   runs the full teardown; on a wrong passphrase or timeout it deletes the bad
#   profile, writes an error marker the portal shows, and re-arms the AP for a retry —
#   the device never ends up headless-dead.
#   PENDING JOIN: the portal gives every attempt its own profile UUID and writes it to
#   pending-join (flushed) BEFORE it saves the profile with that UUID; the worker
#   removes it once the join is verified, or once the failure path has deleted the
#   profile. Every removal happens under the join lock and only while the record still
#   names the remover's attempt, and the boot acts only on the UUIDs it names. A power loss, reboot or a worker that never ran in between leaves
#   pending-join behind, and the next boot treats the saved profile as unverified
#   (trigger 3) instead of as a configured network: with wrong credentials that box
#   would otherwise stay off-line with no setup AP. Markers this image writes say so
#   (pending_join=1); a setup marker without that line comes from an image that had no
#   pending-join, and a saved user profile next to it is treated as pending too, since
#   that image's failure path deleted the profile before every re-arm.
#
# TEARDOWN CONTRACT (MAC6 end-state — all four conditions):
#   (a) AP mode disabled        — ceralive-ap profile brought down AND deleted.
#   (b) device joined target    — `nmcli connection up <con>` activated + connectivity
#                                 verified (done by the `connect` worker before teardown).
#   (c) portal no longer reachable — ceralive-portal.socket stopped, port 80 freed.
#   (d) CeraUI reachable on new IP — ceralive.service (re)started, re-binds port 80.
#   Exit paths:
#     * `connect` success → teardown_ap KEEP_LINK (does NOT disconnect wlan0; it is
#       carrying the freshly-joined client connection).
#     * `ceralive-provision teardown` (out-of-band) → teardown_ap drops wlan0 too (no
#       client connection in that path).
#     * stale marker on a boot that needs no portal → teardown_ap KEEP_LINK (a saved
#       network may already be up on wlan0).
#     * `watch`: the box is online another way and nobody uses the hotspot (§LATE
#       UPLINK) → the same teardown as the out-of-band one.
#   Plain `systemctl stop` runs ExecStop=`stop`, a link-down + portal-down clean stop
#   that RETAINS the AP profile + the factory-reset flags so the next boot re-evaluates
#   the trigger and does NOT silently disarm a pending factory reset.
#
# SETUP MARKER (portal-active): CeraUI treats this file as "the setup owns wlan0" and
#   will not start, switch, restore or arm a hotspot there while it exists. It is
#   therefore written BEFORE the AP profile is created or activated, and it exists
#   exactly while the setup AP is up or about to come up: through the station join
#   and any re-arm. CeraUI and the ingress are then stopped BEFORE the AP is created:
#   the marker stops new CeraUI activations, but one CeraUI already handed to NM just
#   before the marker appeared can still be in flight, and only issuing the setup's own
#   activation after CeraUI has exited makes it the last one on wlan0, so nothing
#   touches the AP until all units are confirmed inactive. Every path that
#   gives wlan0 back removes the marker before CeraUI starts again (failed bring-up,
#   manual stop, teardown), and only once NM shows no setup AP active and the file is
#   really gone (release_marker); otherwise the marker stays and the command fails
#   visibly. Only shutdown keeps it, so the setup keeps priority until the next boot
#   re-evaluates the trigger; that boot removes it through the stale-marker teardown
#   when no portal is needed, keeping whatever station wlan0 carries by then.
#
# This is a standalone DEVICE script: it does NOT source the repo lib/common.sh
# (not present on the device). NOT `set -e`: the trigger probes are EXPECTED to fail
# transiently (NM still settling) and are evaluated explicitly in a grace loop.
#
# shellcheck shell=bash

set -uo pipefail

PROG="ceralive-provision"

log()  { logger -t "${PROG}" -- "$*" 2>/dev/null || true; echo "${PROG}: $*"; }
die()  { log "FATAL: $*"; exit 1; }

# --- config / test seams (overridable for the offline proof harness) ----------
NMCLI="${NMCLI:-nmcli}"
IP_BIN="${IP_BIN:-ip}"
IW_BIN="${IW_BIN:-iw}"
SYSFS_NET="${CERALIVE_SYSFS_NET:-/sys/class/net}"
SYSTEMCTL="${SYSTEMCTL:-systemctl}"
SYSTEMD_RUN="${SYSTEMD_RUN:-systemd-run}"
TIMEOUT_BIN="${TIMEOUT_BIN:-timeout}"   # set empty to skip the outer hard-timeout wrapper
MACHINE_ID_FILE="${CERALIVE_MACHINE_ID_FILE:-/etc/machine-id}"

# CeraUI control-plane service that owns port 80 in production (header §PORT 80
# HANDOFF). Stopped while the AP window is up so the portal can take 80; restarted on
# teardown. Override in tests to point at a stub.
CERAUI_SERVICE="${CERALIVE_CERAUI_SERVICE:-ceralive.service}"

# Browser front door (button-ingress). It binds :80/:443 on every eligible address,
# including the AP gateway once wlan0 takes it, so it must leave with CeraUI or the
# portal socket fails with EADDRINUSE. Absent on images without the ingress; the
# stop/start below then fail quietly.
INGRESS_SERVICE="${CERALIVE_INGRESS_SERVICE:-ceralive-button-ingress.service}"

# Ends the setup once the box is online and nobody uses the hotspot (header §LATE
# UPLINK). Started with the AP, never enabled; it leaves by itself when the marker goes.
WATCH_SERVICE="${CERALIVE_WATCH_SERVICE:-ceralive-provision-watch.service}"

# Captive-portal serving units. The socket is started imperatively when the AP comes
# up and stopped on teardown — installed but NOT enabled at boot.
PORTAL_SOCKET="${CERALIVE_PORTAL_SOCKET:-ceralive-portal.socket}"
PORTAL_SERVICE_GLOB="${CERALIVE_PORTAL_SERVICE_GLOB:-ceralive-portal@*.service}"

# Provisioning state lives on /data: survives reboots AND A/B OTA slot swaps, so the
# factory-reset re-trigger flag and the portal-active marker persist across updates.
STATE_DIR="${CERALIVE_PROVISION_STATE_DIR:-/data/ceralive/provision}"
FORCE_FLAG="${CERALIVE_PROVISION_FORCE_FLAG:-${STATE_DIR}/force-portal}"          # factory-reset re-trigger
ACTIVE_FLAG="${CERALIVE_PROVISION_ACTIVE_FLAG:-${STATE_DIR}/portal-active}"       # setup owns wlan0 (header §SETUP MARKER); read by the portal and CeraUI
TEARDOWN_FLAG="${CERALIVE_PROVISION_TEARDOWN_FLAG:-${STATE_DIR}/teardown-requested}"
PENDING_JOIN="${CERALIVE_PROVISION_PENDING_JOIN:-${STATE_DIR}/pending-join}"     # saved by the portal, join not verified yet (header §PENDING JOIN)
JOIN_LOCK="${CERALIVE_PROVISION_JOIN_LOCK:-${STATE_DIR}/pending-join.lock}"       # serialises pending-join changes with the portal
JOIN_LOCK_WAIT="${CERALIVE_JOIN_LOCK_WAIT:-10}"
SCAN_CACHE="${CERALIVE_PROVISION_SCAN_CACHE:-${STATE_DIR}/scan.txt}"              # SSID list (single-radio: scanned BEFORE AP up)
SCAN_ALL="${CERALIVE_PROVISION_SCAN_ALL:-${STATE_DIR}/scan-all.txt}"              # every SSID of that scan; missing when it failed
ERROR_MARKER="${CERALIVE_PROVISION_ERROR_MARKER:-${STATE_DIR}/last-error}"        # written on a failed join; shown by the portal
AP_UUID_FILE="${CERALIVE_PROVISION_AP_UUID_FILE:-${STATE_DIR}/ap-uuid}"           # UUIDs of setup AP profiles this script created, one per line
UUID_SOURCE="${CERALIVE_UUID_SOURCE:-/proc/sys/kernel/random/uuid}"               # fresh UUID for each setup AP profile

# DNS-capture drop-in: NM's shared-mode dnsmasq reads dnsmasq-shared.d at activation.
# Wildcard-resolving every name to the gateway is what pops the captive-portal sign-in.
# Provisioning-scoped: written before AP up, removed on teardown (must NOT linger and
# wildcard a later user hotspot).
DNS_CAPTURE_DIR="${CERALIVE_DNSMASQ_SHARED_DIR:-/etc/NetworkManager/dnsmasq-shared.d}"
DNS_CAPTURE_FILE="${DNS_CAPTURE_DIR}/ceralive-portal.conf"

# AP identity / addressing.
AP_CON_NAME="${CERALIVE_AP_CON_NAME:-ceralive-ap}"   # NM profile name; the setup AP (by UUID) is EXCLUDED from the stored-profile count
AP_IFACE="${CERALIVE_AP_IFACE:-wlan0}"
AP_GW="${CERALIVE_AP_GATEWAY:-192.168.42.1}"
AP_PREFIX="${CERALIVE_AP_PREFIX:-24}"
AP_PASSPHRASE="${CERALIVE_AP_PASSPHRASE:-ceralive-setup}"   # WPA2-PSK; documented default (>=8 chars)

# Target (user) WiFi profile the portal writes. A FIXED name keeps retries idempotent;
# once a join has verified it, it IS counted by stored_wifi_profile_count, so the
# portal stays down on the next boot (EC4). While the join is pending it is not.
USER_CON_NAME="${CERALIVE_USER_CON_NAME:-ceralive-wifi}"

# Boot grace window (60-90s) + connectivity poll cadence.
GRACE_SECONDS="${CERALIVE_PROVISION_GRACE:-75}"
POLL_INTERVAL="${CERALIVE_PROVISION_POLL:-5}"

# Credential-handoff timing (the `connect` worker).
CONNECT_FLUSH_DELAY="${CERALIVE_CONNECT_FLUSH_DELAY:-2}"     # let the HTTP response flush before dropping the AP
CONNECT_WAIT="${CERALIVE_CONNECT_WAIT:-45}"                  # nmcli --wait: bounds a bad-PSK auth loop
CONNECT_HARD_TIMEOUT="${CERALIVE_CONNECT_HARD_TIMEOUT:-60}"  # outer guard against a wedged nmcli

# Late uplink (the `watch` verb): seconds an uplink must have held with nobody on the
# hotspot, seconds the hotspot waits for somebody who has used it, poll cadence.
WATCH_QUIET="${CERALIVE_WATCH_QUIET:-60}"
WATCH_GRACE="${CERALIVE_WATCH_GRACE:-600}"
WATCH_POLL="${CERALIVE_WATCH_POLL:-5}"

# --- SSID short-id: machine-id derived, mirroring ceralive-set-hostname --------
ap_ssid() {
  local mid
  mid="$(tr -cd 'a-f0-9' <"${MACHINE_ID_FILE}" 2>/dev/null | tail -c 4)"
  [ -n "${mid}" ] || mid="0000"
  printf 'CeraLive-Setup-%s' "${mid}"
}

# --- NetworkManager profile listings --------------------------------------------
# Every profile listing is `nmcli -t -f UUID,TYPE,NAME connection show`: UUID and TYPE
# never contain ':', so they are always fields 1 and 2, and the name is the rest of the
# line with nmcli's escaping (`\:` for ':', `\\` for '\'). NM_AWK gives awk programs
# nm_name(), the unescaped name of the current row. Non-zero when NM cannot be read.
nm_profiles() { "${NMCLI}" -t -f UUID,TYPE,NAME connection show 2>/dev/null; }
# shellcheck disable=SC2016
NM_AWK='function nm_name(  s, o, i, c) { s = substr($0, length($1) + length($2) + 3); o = ""
          for (i = 1; i <= length(s); i++) { c = substr(s, i, 1); if (c == "\\" && i < length(s)) c = substr(s, ++i, 1); o = o c }
          return o }
'
# The same unescaping for one name in shell.
# shellcheck disable=SC2001  # a backreference, which ${var//} cannot do
nm_unescape() { sed 's/\\\(.\)/\1/g' <<<"$1"; }

# --- stored WiFi station profile count -----------------------------------------
# A real user WiFi profile means the device can rejoin an uplink, so the portal must
# NOT start (EC4). Profiles in AP, ad-hoc or mesh mode cannot join an uplink.
# Our own setup AP is also excluded by identity. The script creates it, and it must
# never suppress its own re-trigger. It is recognised the way cleanup recognises it
# (setup_ap_uuids: recorded UUID or settings fingerprint), so a user's station profile
# that happens to be called ${AP_CON_NAME} still counts. If that identity cannot be
# read, every profile called ${AP_CON_NAME} is excluded, as before. Profiles with the
# UUIDs in $1 (newline-separated) are left out as well: their join is still pending
# (header §PENDING JOIN).
stored_wifi_profile_count() {
  local skip="${1:-}" list ap candidates uuid mode n=0
  if list="$(nm_profiles)" && ap="$(setup_ap_uuids 2>/dev/null)"; then
    candidates="$(awk -F: '
        NR == FNR { if (NF) s[$0] = 1; next }
        $2 == "802-11-wireless" && !($1 in s) { print $1 }' <(printf '%s\n%s\n' "${ap}" "${skip}") - <<<"${list}")"
  else
    log "could not identify the setup AP profile; leaving out every profile called ${AP_CON_NAME}" >&2
    candidates="$(nm_profiles | awk -F: -v ap="${AP_CON_NAME}" "${NM_AWK}"'
        NR == FNR { if (NF) s[$0] = 1; next }
        $2 == "802-11-wireless" && nm_name() != ap && !($1 in s) { print $1 }' <(printf '%s\n' "${skip}") -)"
  fi
  while IFS= read -r uuid; do
    [ -n "${uuid}" ] || continue
    # On an unreadable mode, keep the existing boot protection for a saved profile.
    mode="$("${NMCLI}" -g 802-11-wireless.mode connection show uuid "${uuid}" 2>/dev/null)" || mode=
    case "${mode}" in
      ap|adhoc|mesh) ;;
      *) n=$((n + 1)) ;;
    esac
  done <<<"${candidates}"
  printf '%s\n' "${n}"
}

# --- the image's own setup AP profiles -----------------------------------------
# Identity is the UUID bring_up_ap chooses for each profile and records in
# ${AP_UUID_FILE} before it creates it: every setup-only up/down/delete goes by UUID,
# never by connection name, so a user's profile that shares the name is never
# touched, and a later change to the profile's settings doesn't hide it. A UUID stays
# in the record until NM shows it neither active nor saved, so an activation whose
# profile is gone, or whose down failed, is never lost; a new bring-up adds its UUID
# next to any still there. The record is only ever replaced whole (temp file +
# rename). Profiles from older runs without a record are recognised only on positive
# NM evidence: our connection name, Wi-Fi type, AP mode, this device's machine-id SSID
# and the setup gateway address, all as bring_up_ap writes them.

UUID_RE='^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'

# The recorded UUIDs, one per line; nothing when there is no record. Non-zero when the
# record exists but is empty, unreadable or holds anything but UUIDs: identity is
# then uncertain and nobody may treat it as "no setup AP".
recorded_ap_uuids() {
  [ -e "${AP_UUID_FILE}" ] || return 0
  local content line n=0
  content="$(cat "${AP_UUID_FILE}" 2>/dev/null)" || return 1
  while IFS= read -r line; do
    [ -n "${line}" ] || continue
    [[ "${line}" =~ ${UUID_RE} ]] || return 1
    n=$((n + 1))
  done <<<"${content}"
  [ "${n}" -gt 0 ] || return 1
  printf '%s\n' "${content}" | awk 'NF && !seen[$0]++'
}

# Replace the record with the UUIDs in $1 (newline-separated), atomically; an empty
# list removes it. Non-zero when the new record is not in place.
write_ap_record() {
  local uuids tmp
  uuids="$(printf '%s\n' "$1" | awk 'NF && !seen[$0]++')"
  if [ -z "${uuids}" ]; then
    rm -f "${AP_UUID_FILE}" 2>/dev/null
    [ ! -e "${AP_UUID_FILE}" ]
    return
  fi
  tmp="${AP_UUID_FILE}.tmp.$$"
  if printf '%s\n' "${uuids}" >"${tmp}" 2>/dev/null && mv -f "${tmp}" "${AP_UUID_FILE}" 2>/dev/null; then
    return 0
  fi
  rm -f "${tmp}" 2>/dev/null
  return 1
}

# Active and activating connection UUIDs, one per line. The query names an active-only
# field (ACTIVE-PATH): with UUID alone nmcli prints only rows that still have a saved
# profile, and an active setup AP whose profile is gone would be missing from both
# lists. Non-zero when NM cannot be read.
active_uuids() {
  local rows
  rows="$("${NMCLI}" -t -f UUID,ACTIVE-PATH connection show --active 2>/dev/null)" || return 1
  awk -F: '$1 != "" { print $1 }' <<<"${rows}"
}

# Whether ${AP_IFACE} is an AP right now, from live state rather than profiles:
# 0 = it is (kernel type AP, AP/VLAN or P2P-GO), 1 = positive evidence it is not (the
# interface does not exist, or NM has it settled - unmanaged, unavailable,
# disconnected or connected - and the kernel reports a station-side type), 2 =
# anything ambiguous: NM or iw unreadable, NM still activating or deactivating, or a
# blank or unknown type. The setup AP is bound to ${AP_IFACE}, so 1 proves no setup AP
# is up whatever its UUID was.
ap_mode_active_on_iface() {
  local state info type
  [ -e "${SYSFS_NET}/${AP_IFACE}" ] || return 1
  state="$("${NMCLI}" -g GENERAL.STATE device show "${AP_IFACE}" 2>/dev/null)" || return 2
  case "${state%% *}" in
    10|20|30|100) ;;
    *) return 2 ;;
  esac
  info="$("${IW_BIN}" dev "${AP_IFACE}" info 2>/dev/null)" || return 2
  type="$(awk '$1 == "type" { $1 = ""; sub(/^ +/, ""); print; exit }' <<<"${info}")"
  case "${type}" in
    AP|AP/VLAN|P2P-GO) return 0 ;;
    managed|monitor|P2P-client|P2P-device) return 1 ;;
    *) return 2 ;;
  esac
}

# An uncertain record (see recorded_ap_uuids) is retired only on the stronger proof
# that no AP at all is active on ${AP_IFACE}; it is kept aside, not deleted. Returns 0
# when the record is readable or was retired, non-zero (logged) when it stays.
settle_uncertain_record() {
  recorded_ap_uuids >/dev/null && return 0
  local st=0
  ap_mode_active_on_iface || st=$?
  if [ "${st}" -eq 1 ] && mv -f "${AP_UUID_FILE}" "${AP_UUID_FILE}.unreadable" 2>/dev/null; then
    log "setup AP record ${AP_UUID_FILE} was unreadable; no AP is active on ${AP_IFACE}, so it is set aside (${AP_UUID_FILE}.unreadable)"
    return 0
  fi
  log "ERROR: setup AP record ${AP_UUID_FILE} is unreadable and no AP-free ${AP_IFACE} could be confirmed; keeping it"
  return 1
}

# Legacy setup APs in an nm_profiles listing ($1), by the settings fingerprint.
fingerprint_ap_uuids() {
  local name uuid type mode ssid addr
  while IFS=: read -r uuid type name; do
    [ "$(nm_unescape "${name}")" = "${AP_CON_NAME}" ] && [ "${type}" = 802-11-wireless ] && [ -n "${uuid}" ] || continue
    mode="$("${NMCLI}" -g 802-11-wireless.mode connection show uuid "${uuid}" 2>/dev/null)" || return 1
    ssid="$("${NMCLI}" -g 802-11-wireless.ssid connection show uuid "${uuid}" 2>/dev/null)" || return 1
    addr="$("${NMCLI}" -g ipv4.addresses connection show uuid "${uuid}" 2>/dev/null)" || return 1
    [ "${mode}" = ap ] && [ "${ssid}" = "$(ap_ssid)" ] && [ "${addr}" = "${AP_GW}/${AP_PREFIX}" ] \
      && printf '%s\n' "${uuid}"
  done <<<"$1"
  return 0
}

# Setup AP profiles NM has now: the recorded one if NM lists it, plus legacy ones.
# One UUID per line; non-zero when NM or the record cannot be read, so callers never
# mistake "could not check" for "none".
setup_ap_uuids() {
  local rec list legacy
  rec="$(recorded_ap_uuids)" || return 1
  list="$(nm_profiles)" || return 1
  legacy="$(fingerprint_ap_uuids "${list}")" || return 1
  {
    awk -F: 'NR == FNR { r[$0] = 1; next } ($1 in r) { print $1 }' <(printf '%s\n' "${rec}") - <<<"${list}"
    printf '%s\n' "${legacy}"
  } | awk 'NF && !seen[$0]++'
}

# 0 = a setup AP is active, 1 = none is (an inactive or absent profile counts as gone),
# 2 = NM could not be read. Only 1 is evidence that the setup no longer holds wlan0.
# Recorded UUIDs count even if NM no longer lists their profile. With an uncertain
# record, only "no AP active on the interface at all" counts as gone.
setup_ap_active() {
  local rec uuids active
  if ! rec="$(recorded_ap_uuids)"; then
    log "setup AP record ${AP_UUID_FILE} is unreadable; checking ${AP_IFACE} for any active AP instead"
    ap_mode_active_on_iface
    return
  fi
  uuids="$(setup_ap_uuids)" || return 2
  uuids="$(printf '%s\n%s\n' "${rec}" "${uuids}" | awk 'NF && !seen[$0]++')"
  [ -n "${uuids}" ] || return 1
  active="$(active_uuids)" || return 2
  grep -qxF -f <(printf '%s\n' "${uuids}") <<<"${active}" && return 0
  return 1
}

# Bring every setup AP down by UUID. Extra args go before `connection down` (the
# shutdown path passes a bounded --wait). Best effort: release_marker checks the result.
down_setup_aps() {
  local rec uuids u
  rec="$(recorded_ap_uuids 2>/dev/null)" || rec=""
  # With an uncertain record, still bring down what the settings fingerprint finds.
  uuids="$(setup_ap_uuids 2>/dev/null)" \
    || uuids="$(fingerprint_ap_uuids "$(nm_profiles)" 2>/dev/null)" \
    || uuids=""
  for u in $(printf '%s\n%s\n' "${rec}" "${uuids}" | awk 'NF && !seen[$0]++'); do
    "${NMCLI}" "$@" connection down uuid "${u}" >/dev/null 2>&1 || true
  done
}

# Delete every setup AP profile by UUID, then drop from the record only UUIDs NM shows
# neither active nor saved. Non-zero (logged) when NM or the record cannot be read, a
# delete fails, or a recorded UUID is still active or saved.
delete_setup_aps() {
  local uuids u rc=0
  settle_uncertain_record || return 1
  if ! uuids="$(setup_ap_uuids)"; then
    log "ERROR: could not read NetworkManager profiles or ${AP_UUID_FILE}; setup AP profiles not cleaned up"
    return 1
  fi
  for u in ${uuids}; do
    if "${NMCLI}" connection delete uuid "${u}" >/dev/null 2>&1; then
      log "deleted setup AP profile ${u}"
    else
      log "ERROR: could not delete setup AP profile ${u}"
      rc=1
    fi
  done
  prune_ap_record || rc=1
  return "${rc}"
}

# Keep in the record only the UUIDs NM still shows active or saved. Non-zero when the
# record or NM cannot be read, the record cannot be rewritten, or any UUID remains.
prune_ap_record() {
  local rec list active keep
  rec="$(recorded_ap_uuids)" || return 1
  [ -n "${rec}" ] || return 0
  list="$(nm_profiles)" || return 1
  active="$(active_uuids)" || return 1
  keep="$(awk -F: 'NR == FNR { if (NF) k[$NF] = 1; next } ($0 in k)' \
            <(printf '%s\n%s\n' "$(cut -d: -f1 <<<"${list}")" "${active}") <(printf '%s\n' "${rec}"))"
  if ! write_ap_record "${keep}"; then
    log "ERROR: could not rewrite the setup AP record ${AP_UUID_FILE}"
    return 1
  fi
  if [ -n "${keep}" ]; then
    log "setup AP ${keep//$'\n'/ } still active or saved; kept in ${AP_UUID_FILE}"
    return 1
  fi
  return 0
}

# Hand wlan0 back to CeraUI: remove the setup marker only once NM shows no setup AP
# active, and confirm it is gone. Otherwise keep a truthful state (an AP that is still
# up keeps its marker), log why, and return non-zero so the caller reports failure.
release_marker() {
  local st=0
  setup_ap_active || st=$?
  case "${st}" in
    0) log "ERROR: setup AP still active on ${AP_IFACE}; keeping the setup marker (CeraUI keeps off ${AP_IFACE})"; return 1 ;;
    2) log "ERROR: could not confirm the setup AP is down (NetworkManager or ${AP_IFACE} state unreadable or ambiguous); keeping the setup marker"; return 1 ;;
  esac
  if ! rm -f "${ACTIVE_FLAG}" 2>/dev/null || [ -e "${ACTIVE_FLAG}" ]; then
    log "ERROR: could not remove the setup marker ${ACTIVE_FLAG}; CeraUI keeps deferring ${AP_IFACE}"
    return 1
  fi
  return 0
}

# --- connectivity probe --------------------------------------------------------
# "link-up connectivity" = NM reports a connected state (full/limited/portal) OR a
# default route exists. Either means an uplink (wired / modem / known WiFi) is
# carrying IP, so streaming is possible and the AP must not contend for wlan0.
# Errs toward NOT starting the AP (the conservative, conflict-safe choice).
have_connectivity() {
  local state
  state="$("${NMCLI}" -t -f CONNECTIVITY general status 2>/dev/null)"
  case "${state}" in
    full|limited|portal) return 0 ;;
  esac
  if "${IP_BIN}" -4 route show default 2>/dev/null | grep -q '^default '; then
    return 0
  fi
  return 1
}

# --- unverified join (header §PENDING JOIN) -------------------------------------
# UUIDs of saved Wi-Fi profiles called $1 (default ${USER_CON_NAME}), one per line;
# non-zero when NM cannot be read.
user_con_uuids() {
  local list
  list="$(nm_profiles)" || return 1
  awk -F: -v n="${1:-${USER_CON_NAME}}" "${NM_AWK}"'$2 == "802-11-wireless" && nm_name() == n { print $1 }' <<<"${list}"
}

# The join lock, shared with the portal. Non-zero when it is not held.
join_lock() {
  mkdir -p "${STATE_DIR}" 2>/dev/null
  exec {JOIN_LOCK_FD}>>"${JOIN_LOCK}" || return 1
  flock -w "${JOIN_LOCK_WAIT}" "${JOIN_LOCK_FD}" && return 0
  join_unlock
  return 1
}
join_unlock() {
  [ -n "${JOIN_LOCK_FD:-}" ] && exec {JOIN_LOCK_FD}>&-
  JOIN_LOCK_FD=""
}

# Remove ${PENDING_JOIN} only if it still names the attempt with UUID $1, under the
# join lock (taken here unless the caller holds it). Non-zero when it names $1 and
# stays (logged).
retire_pending_join() {
  local uuid="$1" took=0 rc=0
  if [ -z "${JOIN_LOCK_FD:-}" ]; then
    join_lock || { log "ERROR: could not take ${JOIN_LOCK}; ${PENDING_JOIN} kept"; return 1; }
    took=1
  fi
  if grep -qx "uuid=${uuid}" "${PENDING_JOIN}" 2>/dev/null; then
    if ! rm -f "${PENDING_JOIN}" 2>/dev/null || [ -e "${PENDING_JOIN}" ]; then
      log "ERROR: could not remove ${PENDING_JOIN}"
      rc=1
    fi
  fi
  [ "${took}" = 1 ] && join_unlock
  return "${rc}"
}

# Write ${PENDING_JOIN} (temp file + rename, under the join lock) for SSID $1 and the
# profile UUIDs in $2 (newline-separated).
write_pending_join() {
  local tmp="${PENDING_JOIN}.tmp.$$" rc=1
  join_lock || return 1
  if { printf 'ssid=%s\ncon=%s\n' "${1//$'\n'/ }" "${USER_CON_NAME}"; awk 'NF { print "uuid=" $0 }' <<<"$2"; } >"${tmp}" 2>/dev/null \
      && mv -fT "${tmp}" "${PENDING_JOIN}" 2>/dev/null; then
    rc=0
  fi
  rm -f "${tmp}" 2>/dev/null
  join_unlock
  return "${rc}"
}

# 0 when a saved profile has not been verified by a join: ${PENDING_JOIN} exists, or a
# setup marker from an image without pending-join (no pending_join=1 line) sits next to
# a saved ${USER_CON_NAME}. That image deleted the profile on every failed join before
# re-arming, so the pair only exists when its handoff was cut short. Sets PENDING_UUIDS
# to the UUIDs the attempt covers (only these are ever skipped, verified or deleted)
# and PENDING_SSID. A legacy pair, or a record without a UUID, gets the
# ${USER_CON_NAME} UUIDs NM shows now, written to ${PENDING_JOIN} so the decision
# outlives the stale-marker teardown.
join_pending() {
  local uuids
  PENDING_UUIDS="" PENDING_SSID=""
  if [ -e "${PENDING_JOIN}" ]; then
    PENDING_SSID="$(sed -n 's/^ssid=//p' "${PENDING_JOIN}" 2>/dev/null | head -n1)"
    PENDING_UUIDS="$(sed -n 's/^uuid=//p' "${PENDING_JOIN}" 2>/dev/null | grep -E "${UUID_RE}")"
    [ -n "${PENDING_UUIDS}" ] && return 0
    log "${PENDING_JOIN} names no profile UUID; it covers the ${USER_CON_NAME} saved now"
  else
    [ -e "${ACTIVE_FLAG}" ] || return 1
    grep -qx 'pending_join=1' "${ACTIVE_FLAG}" 2>/dev/null && return 1
    uuids="$(user_con_uuids)" && [ -n "${uuids}" ] || return 1
    log "setup marker from an earlier image next to a saved ${USER_CON_NAME}: its join was never verified"
  fi
  PENDING_UUIDS="$(user_con_uuids)" || PENDING_UUIDS=""
  if [ -n "${PENDING_UUIDS}" ]; then
    [ -n "${PENDING_SSID}" ] \
      || PENDING_SSID="$("${NMCLI}" -g 802-11-wireless.ssid connection show uuid "${PENDING_UUIDS%%$'\n'*}" 2>/dev/null)"
    write_pending_join "${PENDING_SSID}" "${PENDING_UUIDS}" \
      || log "ERROR: could not write ${PENDING_JOIN}; deciding on this boot only"
  fi
  return 0
}

# The first of PENDING_UUIDS that NM shows fully activated right now; non-zero if none.
pending_activated() {
  local rows
  [ -n "${PENDING_UUIDS}" ] || return 1
  rows="$("${NMCLI}" -t -f UUID,STATE connection show --active 2>/dev/null)" || return 1
  awk -F: 'NR == FNR { if (NF) u[$0] = 1; next } ($1 in u) && $2 == "activated" { print $1; f = 1; exit } END { exit !f }' \
    <(printf '%s\n' "${PENDING_UUIDS}") - <<<"${rows}"
}

# The grace window ran out without the pending join coming up: delete the profiles the
# record names (by UUID, whatever they are called now; a profile it does not name is
# left alone), tell the portal why, and retire ${PENDING_JOIN} once they are gone. A
# failed delete, or an NM that cannot be read, keeps ${PENDING_JOIN}, so the next boot
# still does not count them.
abandon_pending_join() {
  local ssid="${PENDING_SSID}" list u rc=0
  if list="$(nm_profiles)"; then
    for u in ${PENDING_UUIDS}; do
      awk -F: -v u="${u}" '$1 == u { f = 1 } END { exit !f }' <<<"${list}" || continue
      [ -n "${ssid}" ] || ssid="$("${NMCLI}" -g 802-11-wireless.ssid connection show uuid "${u}" 2>/dev/null)"
      if "${NMCLI}" connection delete uuid "${u}" >/dev/null 2>&1; then
        log "deleted unverified profile ${u}"
      else
        log "ERROR: could not delete unverified profile ${u}"
        rc=1
      fi
    done
  else
    log "ERROR: could not read NetworkManager profiles; unverified profile not deleted"
    rc=1
  fi
  mkdir -p "${STATE_DIR}"
  printf 'ssid=%s\nreason=not_verified\n' "${ssid}" >"${ERROR_MARKER}"
  if [ "${rc}" -eq 0 ]; then
    [ -n "${PENDING_UUIDS}" ] && retire_pending_join "${PENDING_UUIDS%%$'\n'*}"
  else
    log "ERROR: an unverified profile may still be saved; ${PENDING_JOIN} kept"
  fi
}

# --- decision: should the provisioning portal start this boot? -----------------
should_start_portal() {
  if [ -e "${FORCE_FLAG}" ]; then
    log "force-portal flag present (${FORCE_FLAG}) → starting portal regardless of profiles/connectivity"
    return 0
  fi

  local pending=0
  if join_pending; then
    pending=1
    log "${USER_CON_NAME} ${PENDING_UUIDS//$'\n'/ } was saved by the portal but its join was never verified → not counted as a stored profile"
  fi

  local n; n="$(stored_wifi_profile_count "${PENDING_UUIDS:-}")"
  if [ "${n}" -gt 0 ]; then
    log "found ${n} stored WiFi profile(s) on /data → portal not needed (EC4: OTA-preserved profiles keep it down)"
    mark_hidden_of_older_setup
    return 1
  fi

  log "no stored WiFi profiles — waiting up to ${GRACE_SECONDS}s for any link-up connectivity"
  local waited=0
  while [ "${waited}" -lt "${GRACE_SECONDS}" ]; do
    if have_connectivity; then
      log "connectivity detected after ${waited}s → portal not needed"
      if [ "${pending}" = 1 ]; then
        local up
        if up="$(pending_activated)"; then
          log "${USER_CON_NAME} (${up}) is up → join verified"
          retire_pending_join "${up}"
        else
          log "connectivity is not through ${USER_CON_NAME}; it stays unverified (${PENDING_JOIN} kept)"
        fi
      fi
      return 1
    fi
    sleep "${POLL_INTERVAL}"
    waited=$(( waited + POLL_INTERVAL ))
  done

  if [ "${pending}" = 1 ]; then
    log "grace expired (${GRACE_SECONDS}s): ${USER_CON_NAME} never came up → deleting it and starting the portal"
    abandon_pending_join
    return 0
  fi
  log "grace expired (${GRACE_SECONDS}s): no profiles + no connectivity → portal required"
  return 0
}

# --- captive-portal support ----------------------------------------------------

# Single-radio devices cannot scan while in AP mode, so cache the visible SSIDs
# BEFORE switching wlan0 to AP. The portal renders the first 50 as a <datalist> AND still
# offers free-text entry. Best-effort: an empty cache just means manual entry only.
# ${SCAN_ALL} has all of them, also when there are none; the portal saves a network whose
# name is not in it as hidden. A scan that failed leaves no such file.
cache_scan() {
  local names="" asked
  mkdir -p "${STATE_DIR}"
  # A failed join has asked for its network by name, and NM lists a hidden one by name from
  # then on. So that name is visible only if the list from before the join already had it.
  asked="$(sed -n 's/^ssid=//p' "${ERROR_MARKER}" 2>/dev/null | head -n1)"
  grep -qxF -- "${asked}" "${SCAN_ALL}" 2>/dev/null && asked=""
  rm -f "${SCAN_ALL}"
  if names="$("${NMCLI}" -g SSID dev wifi list --rescan yes 2>/dev/null | sed 's/\\\(.\)/\1/g' | awk 'NF' | sort -u)"; then
    grep -vxF -- "${asked}" <<<"${names}" >"${SCAN_ALL}"
  else
    log "the Wi-Fi scan failed → a network typed in by name cannot be told from a hidden one"
  fi
  awk 'NF && ++n <= 50' <<<"${names}" >"${SCAN_CACHE}"
  log "cached $(wc -l <"${SCAN_CACHE}" 2>/dev/null || echo 0) visible SSID(s) for the portal"
}

write_dns_capture() {
  mkdir -p "${DNS_CAPTURE_DIR}"
  printf 'address=/#/%s\n' "${AP_GW}" >"${DNS_CAPTURE_FILE}"
  log "installed DNS capture (${DNS_CAPTURE_FILE} → ${AP_GW})"
}

remove_dns_capture() { rm -f "${DNS_CAPTURE_FILE}"; }

# Hold port 80 through the handoff. If provisioning exits early, attention
# can retry the front door as soon as the lock and portal socket are gone.
hold_port80() {
  [ -n "${PORT80_FD:-}" ] && return 0
  local marker="${CERALIVE_YIELD_MARKER:-/run/ceralive/attention/front-door-yielded}"
  local lock="${CERALIVE_PORT80_LOCK:-/run/ceralive-port80.lock}"
  (umask 077; : >>"${lock}") && exec {PORT80_FD}<"${lock}" && flock -x -w "$1" "${PORT80_FD}" ||
    die "could not lock the web listener for $2"
  mkdir -p "${marker%/*}" && touch "${marker}" ||
    die "could not write the web listener hand-back marker for $2"
}

# Only for a caller that took the lock and then changed nothing.
release_port80() {
  exec {PORT80_FD}<&-
  PORT80_FD=""
}

# Stopping CeraUI and the ingress frees every :80 listener that could cover the
# portal's 192.168.42.1:80 (CeraUI's own 0.0.0.0:80 on images without the ingress,
# the ingress's device-bound 192.168.42.1%wlan0:80 with it). An explicit stop is not
# reversed by Restart=always/on-failure, and nothing socket- or path-activates the
# ingress. Its PartOf=ceralive-tls-firstboot.service only propagates try-restart,
# which leaves a stopped unit stopped. Nothing needs button confirmation while the
# AP is up: nobody reaches CeraUI without the ingress.
#
# Returns non-zero (logged) unless all units are confirmed inactive afterwards. An
# image without the ingress unit reports it inactive (not loaded), which is fine.
stop_ceraui() {
  local unit state rc=0 fallback=ceralive-data-diagnostic.socket
  "${SYSTEMCTL}" stop "${fallback}" >/dev/null 2>&1 || true
  "${SYSTEMCTL}" stop "${INGRESS_SERVICE}" >/dev/null 2>&1 || true
  "${SYSTEMCTL}" stop "${CERAUI_SERVICE}"  >/dev/null 2>&1 || true
  for unit in "${CERAUI_SERVICE}" "${INGRESS_SERVICE}" "${fallback}"; do
    state="$("${SYSTEMCTL}" show -p ActiveState --value "${unit}" 2>/dev/null)" || state="unknown"
    case "${state}" in
      inactive|failed) ;;
      *) log "ERROR: ${unit} did not stop (state: ${state:-unknown})"; rc=1 ;;
    esac
  done
  return "${rc}"
}
# Returns non-zero when CeraUI or a present ingress unit did not start, after logging
# which one. An image without the ingress unit is fine (nothing to restore there).
start_ceraui() {
  local rc=0
  if ! "${SYSTEMCTL}" start "${CERAUI_SERVICE}" >/dev/null 2>&1; then
    log "ERROR: could not start ${CERAUI_SERVICE}; the web UI stays down until it is started"
    rc=1
  fi
  if ! "${SYSTEMCTL}" start "${INGRESS_SERVICE}" >/dev/null 2>&1; then
    if "${SYSTEMCTL}" cat "${INGRESS_SERVICE}" >/dev/null 2>&1; then
      log "ERROR: could not start ${INGRESS_SERVICE}; ports 80/443 stay closed until it is started"
      rc=1
    fi
  fi
  return "${rc}"
}
# Behind the portal (header §PORT 80 HANDOFF). Only queued: the setup must not wait for,
# or fail with, CeraUI. teardown_ap's start is then a no-op for it.
start_ceraui_behind_portal() {
  "${SYSTEMCTL}" cat "${INGRESS_SERVICE}" >/dev/null 2>&1 || return 0
  "${SYSTEMCTL}" --no-block start "${CERAUI_SERVICE}" >/dev/null 2>&1 \
    || log "ERROR: could not start ${CERAUI_SERVICE} behind the portal; a late modem stays offline until the setup ends"
}
# One word for log lines: what the restore actually achieved.
restore_result() { if [ "$1" -eq 0 ]; then printf 'CeraUI restored'; else printf 'CeraUI/ingress restore FAILED'; fi; }

start_portal_socket() {
  "${SYSTEMCTL}" start "${PORTAL_SOCKET}" >/dev/null 2>&1 && return 0
  log "ERROR: could not start ${PORTAL_SOCKET} (nothing would answer on ${AP_GW}:80)"
  return 1
}

# Undo a half-done handoff: an AP that cannot come up, or whose portal cannot listen,
# would leave the box with no control plane at all on the re-arm path (CeraUI and the
# ingress already stopped) and the DNS capture in place for every later shared link.
# Drop the AP, release its marker and bring the normal front door back. The AP
# profile, the force flag and the last-error marker stay, so the next boot (or the
# next trigger) tries again. The front door comes back even when the marker cannot be
# released: CeraUI then runs but keeps off wlan0, which is what the marker says.
abort_ap_handoff() { # sets ABORT_MARKER to what happened to the marker
  stop_portal_socket
  remove_dns_capture
  down_setup_aps
  if release_marker; then ABORT_MARKER="AP dropped"; else ABORT_MARKER="setup marker KEPT"; fi
  start_ceraui
}
# Before any AP change (marker not writable, CeraUI would not stop, no UUID): nothing
# to bring down. Release the marker on the usual proof, bring the front door back
# (on the re-arm path CeraUI is already stopped) and exit 1.
abort_before_ap() { # $1=what failed
  local ui=0 m="setup marker released"
  stop_portal_socket
  remove_dns_capture
  release_marker || m="setup marker KEPT"
  start_ceraui || ui=$?
  die "$1; no AP brought up, ${m}, $(restore_result "${ui}"), retry flags kept"
}
# abort_ap_handoff, then exit 1 with a log line that says what actually happened.
abort_and_die() { # $1=what failed
  local rc=0
  ABORT_MARKER=""
  abort_ap_handoff || rc=$?
  die "$1; ${ABORT_MARKER}, $(restore_result "${rc}"), retry flags kept"
}

# Stop the listener (frees port 80) AND any in-flight per-connection instances.
stop_portal_socket() {
  "${SYSTEMCTL}" stop "${PORTAL_SOCKET}" >/dev/null 2>&1 || true
  "${SYSTEMCTL}" stop "${PORTAL_SERVICE_GLOB}" >/dev/null 2>&1 || true
}

# --- AP bring-up (NetworkManager native AP mode) + portal -----------------------
bring_up_ap() {
  hold_port80 30 "setup"
  local ssid; ssid="$(ap_ssid)"
  log "starting provisioning AP '${ssid}' on ${AP_IFACE} (gateway ${AP_GW}/${AP_PREFIX}, WPA2)"

  # Scan + DNS capture must be in place BEFORE the shared connection activates: the
  # radio can't scan in AP mode, and NM's shared dnsmasq reads dnsmasq-shared.d at
  # activation time.
  cache_scan
  write_dns_capture

  # The setup marker goes first (header §SETUP MARKER): from here until it is removed,
  # CeraUI leaves wlan0 alone, whatever the AP's connection is called. No marker, no
  # AP: an unwritable marker aborts before anything touches the radio.
  mkdir -p "${STATE_DIR}"
  printf 'ssid=%s\ngateway=%s\niface=%s\ncon=%s\nuser_con=%s\npending_join=1\n' \
      "${ssid}" "${AP_GW}" "${AP_IFACE}" "${AP_CON_NAME}" "${USER_CON_NAME}" >"${ACTIVE_FLAG}" \
    || abort_before_ap "could not write the setup marker ${ACTIVE_FLAG}"

  # Hand wlan0 and port 80 over BEFORE the AP exists (header §SETUP MARKER): once these
  # units have exited, CeraUI issues nothing more, so the activation below is the last
  # one NM sees for wlan0 and replaces any CeraUI AP still activating there. The ingress
  # never gets to bind the AP gateway either. Nothing touches the AP until both are
  # confirmed stopped. A failed bring-up below restarts both.
  stop_ceraui || abort_before_ap "CeraUI, button ingress or diagnostic listener did not stop"

  # Fresh profile for every bring-up, so its settings always match this script: drop
  # earlier setup profiles (by UUID only), then record the new profile's UUID BEFORE
  # creating it, so no crash can leave a setup AP we cannot identify. The profile is
  # autoconnect=no — it must come up ONLY when the trigger fires, never automatically
  # on a boot where a real uplink exists.
  delete_setup_aps || log "continuing with a fresh setup AP profile; the old one stays recorded until NM shows it gone"
  # The new UUID joins whatever the record still holds; an uncertain record that could
  # not be settled stops here, since replacing it would lose track of its activation.
  local ap_uuid old
  old="$(recorded_ap_uuids)" || abort_before_ap "setup AP record ${AP_UUID_FILE} is unreadable while an AP may be active on ${AP_IFACE}"
  ap_uuid="$(tr -d '[:space:]' <"${UUID_SOURCE}" 2>/dev/null)"
  if ! [[ "${ap_uuid}" =~ ${UUID_RE} ]] || ! write_ap_record "$(printf '%s\n%s' "${old}" "${ap_uuid}")"; then
    abort_before_ap "could not choose and record a UUID for the setup AP (${AP_UUID_FILE})"
  fi
  "${NMCLI}" connection add \
      type wifi ifname "${AP_IFACE}" con-name "${AP_CON_NAME}" connection.uuid "${ap_uuid}" \
      autoconnect no ssid "${ssid}" \
      802-11-wireless.mode ap 802-11-wireless.band bg \
      ipv4.method shared ipv4.addresses "${AP_GW}/${AP_PREFIX}" \
      wifi-sec.key-mgmt wpa-psk wifi-sec.psk "${AP_PASSPHRASE}" \
    || abort_and_die "failed to create AP connection profile '${AP_CON_NAME}'"

  "${NMCLI}" connection up uuid "${ap_uuid}" \
    || abort_and_die "failed to activate AP connection '${AP_CON_NAME}' on ${AP_IFACE}"

  # Port 80 on the AP gateway is free (CeraUI and the ingress stopped above).
  start_portal_socket || abort_and_die "captive portal could not take ${AP_GW}:80"
  log "provisioning AP active — captive portal on ${AP_GW}:80 (marker ${ACTIVE_FLAG})"
  start_ceraui_behind_portal
  "${SYSTEMCTL}" --no-block start "${WATCH_SERVICE}" >/dev/null 2>&1 \
    || log "ERROR: could not start ${WATCH_SERVICE}; the setup will not end by itself when an uplink appears"
}

# --- clean link-down only (service ExecStop / shutdown) ------------------------
# The AP profile + the /data flags are RETAINED so the next boot re-evaluates the
# trigger; the factory-reset force flag is NOT cleared here. A manual `stop` (and a
# manual unit stop) removes the setup marker and then restores CeraUI and the
# ingress, so the device keeps a reachable control plane that may use wlan0 again.
# During shutdown (arg 1 = 1) nothing is started: a synchronous start from ExecStop
# would wait behind the shutdown transaction that is stopping those units. Portal
# stops are only queued then, the NM link-down is bounded, and the marker stays.
stop_ap() {
  local shutdown="${1:-0}"
  log "stopping provisioning AP link (profile + flags retained; shutdown=${shutdown})"
  if [[ "${shutdown}" == 1 ]]; then
    "${SYSTEMCTL}" --no-block stop "${PORTAL_SOCKET}" "${PORTAL_SERVICE_GLOB}" >/dev/null 2>&1 || true
  else
    hold_port80 3 "setup stop"
    stop_portal_socket
  fi
  remove_dns_capture
  if [[ "${shutdown}" == 1 ]]; then
    # Bounded, and only recorded UUIDs: no profile reads while the system stops. The
    # marker and the record stay; the next boot settles them.
    local rec u
    rec="$(recorded_ap_uuids 2>/dev/null)" || rec=""
    for u in ${rec}; do
      if [ -n "${TIMEOUT_BIN}" ] && command -v "${TIMEOUT_BIN}" >/dev/null 2>&1; then
        "${TIMEOUT_BIN}" 5 "${NMCLI}" --wait 3 connection down uuid "${u}" >/dev/null 2>&1 || true
      else
        "${NMCLI}" --wait 3 connection down uuid "${u}" >/dev/null 2>&1 || true
      fi
    done
    return 0
  fi
  down_setup_aps --wait 3
  # The front door comes back either way; only a released marker counts as a handback.
  local released=0 ui=0
  release_marker || released=$?
  start_ceraui || ui=$?
  if [ "${released}" -eq 0 ]; then
    log "provisioning AP link stopped; $(restore_result "${ui}")"
  else
    log "ERROR: provisioning AP stop incomplete (setup marker kept); $(restore_result "${ui}")"
  fi
  [ "${released}" -eq 0 ] && [ "${ui}" -eq 0 ]
}

# --- TEARDOWN: full provisioning-mode exit (MAC6 end-state) --------------------
# Arg 1 (KEEP_LINK): when "1", do NOT disconnect wlan0 — it is carrying the freshly
# joined client connection (the `connect` success path). Out-of-band teardown leaves
# it 0 and releases the radio.
teardown_ap() {
  hold_port80 30 "setup teardown"
  local keep_link="${1:-0}"
  log "tearing down provisioning AP (exit provisioning mode; keep_link=${keep_link})"

  # (c) portal no longer reachable — stop listener + drain instances, freeing port 80.
  stop_portal_socket
  remove_dns_capture

  # (a) AP mode disabled — bring the setup AP down and DELETE its profile, by UUID
  # only (a same-named user profile stays). A failed delete is logged; the marker
  # release below still decides on whether the AP is actually down.
  down_setup_aps
  delete_setup_aps || true
  if [ "${keep_link}" != "1" ]; then
    "${NMCLI}" device disconnect "${AP_IFACE}" >/dev/null 2>&1 || true
  fi

  rm -f "${FORCE_FLAG}" "${TEARDOWN_FLAG}" "${ERROR_MARKER}"
  local released=0 ui=0
  release_marker || released=$?

  # (d) CeraUI reachable on the new IP — restart so it re-binds port 80. A failed
  # start or a kept marker is reported (non-zero), but the joined link stays.
  start_ceraui || ui=$?
  if [ "${released}" -ne 0 ]; then
    log "ERROR: provisioning teardown incomplete (setup marker kept); $(restore_result "${ui}")"
  elif [ "${ui}" -eq 0 ]; then
    log "provisioning mode cleared (AP profile deleted, flags cleared, CeraUI on port 80)"
  else
    log "ERROR: provisioning mode cleared (AP profile deleted, flags cleared) but CeraUI/ingress did not start"
  fi
  [ "${released}" -eq 0 ] && [ "${ui}" -eq 0 ]
}

# --- credential-handoff worker (detached; runs in its own transient unit) ------
# Invoked as `ceralive-provision connect <con>` by the portal via systemd-run, so it
# survives the per-connection portal service being torn down. The portal has ALREADY
# written the <con> NM profile (credentials live only in NM storage). This worker
# switches wlan0 from AP to client mode and joins, then teardown-on-success or
# re-arm-on-failure.
con_ssid() { nm_unescape "$("${NMCLI}" -g 802-11-wireless.ssid connection show "$@" 2>/dev/null)"; }

verify_joined() { have_connectivity; }

bounded_connect() { # connection id args: <name> or uuid <uuid>
  if [ -n "${TIMEOUT_BIN}" ] && command -v "${TIMEOUT_BIN}" >/dev/null 2>&1; then
    "${TIMEOUT_BIN}" "${CONNECT_HARD_TIMEOUT}" "${NMCLI}" --wait "${CONNECT_WAIT}" connection up "$@"
  else
    "${NMCLI}" --wait "${CONNECT_WAIT}" connection up "$@"
  fi
}

# A network saved before the portal kept ${SCAN_ALL} has no hidden mark, and after an update
# NM would not look for it. The names of that setup's scan are still there: a network that is
# not among them gets the mark now, also when the scan found none. A visible one the list does
# not have (it ends at 50 names) is only asked for by name from then on. Only the profile the
# portal saved counts: it is bound to ${AP_IFACE} by name, one joined on the page to an
# adapter's address. The stored profile changes, nothing is joined or disconnected.
mark_hidden_of_older_setup() {
  local uuids uuid ssid
  if [ -e "${SCAN_ALL}" ]; then return 0; fi
  uuids="$(user_con_uuids)" || return 0
  for uuid in ${uuids}; do
    [ "$("${NMCLI}" -g connection.interface-name connection show uuid "${uuid}" 2>/dev/null)" = "${AP_IFACE}" ] || continue
    ssid="$(con_ssid uuid "${uuid}")"
    if [ -z "${ssid}" ] || grep -qxF -- "${ssid}" "${SCAN_CACHE}" 2>/dev/null; then continue; fi
    [ "$("${NMCLI}" -g 802-11-wireless.hidden connection show uuid "${uuid}" 2>/dev/null)" = yes ] && continue
    if "${NMCLI}" connection modify uuid "${uuid}" wifi.hidden yes >/dev/null 2>&1; then
      log "${USER_CON_NAME} (${uuid}) was not in the scan of its setup → saved as a hidden network"
    else
      log "could not save ${USER_CON_NAME} (${uuid}) as a hidden network; NetworkManager may not rejoin it by itself"
    fi
  done
}

# For a worker started with its attempt's UUID: take the join lock and return holding
# it while ${PENDING_JOIN} still names $1. Otherwise a newer save has replaced this
# attempt (or the lock cannot be taken): exit quietly, touching nothing - the newer
# attempt's own worker owns the AP, the portal and its profile.
hold_if_current() {
  if ! join_lock; then
    log "ERROR: could not take ${JOIN_LOCK}; attempt $1 leaves the AP and portal alone"
    exit 1
  fi
  grep -qx "uuid=$1" "${PENDING_JOIN}" 2>/dev/null && return 0
  join_unlock
  log "attempt $1 was superseded by a newer save; exiting without touching the AP, portal or profiles"
  exit 0
}

connect_target() {
  local con="${1:?connect requires a connection name}" uuid="${2:-}" found
  local own=0; [ -n "${uuid}" ] && own=1   # started by the portal for this attempt
  # The portal passes the attempt's profile UUID. Without one, a single saved profile
  # of that name stands in for it; otherwise nothing is retired by UUID.
  if [ -z "${uuid}" ] && found="$(user_con_uuids "${con}")" && [ "$(grep -c . <<<"${found}")" = 1 ]; then
    uuid="${found}"
  fi
  local -a target=("${con}")
  [ -n "${uuid}" ] && target=(uuid "${uuid}")
  local attempt_ssid; attempt_ssid="$(con_ssid "${target[@]}")"
  log "credential handoff: attempting to join '${attempt_ssid:-${con}}' (profile ${con})"
  if [ "${own}" = 1 ]; then hold_if_current "${uuid}"; join_unlock; fi

  # Let the browser receive the "connecting…" page before we drop the AP that is
  # carrying its connection.
  sleep "${CONNECT_FLUSH_DELAY}"

  # Drop the AP connection so the radio is free to associate as a client. We do NOT
  # `device disconnect ${AP_IFACE}` here: bringing the AP connection down already frees
  # wlan0, and an explicit device-disconnect would block the very client activation
  # below (and, on success, would tear down the link we just brought up). The full
  # radio release for the FAILURE path is handled by re-arming, and for out-of-band
  # exits by teardown_ap with keep_link=0. Checked and done under the join lock: once
  # the portal is stopped no newer save can arrive.
  hold_port80 30 "credential handoff"
  [ "${own}" = 1 ] && hold_if_current "${uuid}"
  stop_portal_socket
  # CeraUI must not see the radio without the AP and restore a hotspot of its own over
  # the join. teardown_ap or bring_up_ap starts it again.
  stop_ceraui || true
  down_setup_aps
  join_unlock

  if bounded_connect "${target[@]}" && verify_joined; then
    [ "${own}" = 1 ] && hold_if_current "${uuid}"
    log "joined target network (${con}) — finalising provisioning teardown"
    rm -f "${ERROR_MARKER}"
    [ -n "${uuid}" ] && retire_pending_join "${uuid}"
    join_unlock
    teardown_ap 1     # KEEP_LINK: wlan0 is carrying the new client connection
    exit $?
  fi

  # FAILURE / TIMEOUT — wrong passphrase, no DHCP, or a wedged join. Delete the bad
  # profile (so it neither lingers nor suppresses a re-trigger), record the reason,
  # and re-arm the AP for a retry. Never leave the device headless-dead.
  [ "${own}" = 1 ] && hold_if_current "${uuid}"
  log "join FAILED for '${attempt_ssid:-${con}}' — returning to AP mode for retry"
  if [ -z "${uuid}" ]; then
    "${NMCLI}" connection delete "${con}" >/dev/null 2>&1 || true
  elif "${NMCLI}" connection delete uuid "${uuid}" >/dev/null 2>&1; then
    retire_pending_join "${uuid}"
  else
    log "ERROR: could not delete profile ${uuid}; it stays unverified (${PENDING_JOIN} kept)"
  fi
  join_unlock
  mkdir -p "${STATE_DIR}"
  printf 'ssid=%s\nreason=auth_or_timeout\n' "${attempt_ssid}" >"${ERROR_MARKER}"
  bring_up_ap
  exit 1
}

# --- late uplink (header §LATE UPLINK); runs in ${WATCH_SERVICE} ----------------
# With the shared AP up NM's connectivity state says little, so only a default route
# counts as an uplink. The AP itself never has one.
uplink_present() {
  { "${IP_BIN}" -4 route show default; "${IP_BIN}" -6 route show default; } 2>/dev/null | grep -q '^default'
}

# 0 while somebody uses the hotspot or an attempt is under way (its worker owns wlan0).
setup_in_use() {
  local stations
  [ -e "${PENDING_JOIN}" ] && return 0
  stations="$("${IW_BIN}" dev "${AP_IFACE}" station dump 2>/dev/null)" && [ -z "${stations}" ] && return 1
  # Once somebody joined a network on this radio by hand, the station is its router.
  hotspot_gone && return 1
  return 0
}

hotspot_gone() { local rc=0; ap_mode_active_on_iface || rc=$?; [ "${rc}" -eq 1 ]; }

# The AP never has a default route, so one on this radio is a network joined by hand.
joined_by_hand() {
  { "${IP_BIN}" -4 route show default; "${IP_BIN}" -6 route show default; } 2>/dev/null \
    | grep -qE "^default.* dev ${AP_IFACE}( |\$)" && hotspot_gone
}

# Returns when the setup has ended, by this function or another way. Time is counted in
# polls: the clock is stepped by NTP just when the box gets online.
watch_uplink() {
  local online=0 idle=0 need="${WATCH_QUIET}"
  while [ -e "${ACTIVE_FLAG}" ]; do
    if [ -e "${FORCE_FLAG}" ]; then
      log "setup was forced (${FORCE_FLAG}) → an uplink does not end it"
      return 0
    fi
    if uplink_present; then online=$(( online + WATCH_POLL )); else online=0; fi
    if setup_in_use; then
      idle=0 need="${WATCH_GRACE}"
    else
      idle=$(( idle + WATCH_POLL ))
      # While that network was being joined its router looked like a phone. Nobody can come
      # back to a hotspot that is gone, so there is nothing to keep the ten minutes for.
      if joined_by_hand; then need="${WATCH_QUIET}"; fi
    fi
    if [ "${online}" -gt "${WATCH_QUIET}" ] && [ "${idle}" -gt "${need}" ]; then
      # Same lock order as the connect worker. A save, a join or another exit may have
      # got in while waiting for the locks, so look once more under them.
      hold_port80 30 "ending the setup"
      join_lock || die "could not take ${JOIN_LOCK}"
      if setup_in_use; then
        idle=0 need="${WATCH_GRACE}"
      elif [ -e "${ACTIVE_FLAG}" ] && [ ! -e "${FORCE_FLAG}" ] && uplink_present; then
        log "online for ${online}s and nobody on the hotspot for ${idle}s → ending the setup"
        if hotspot_gone; then teardown_ap 1; else teardown_ap 0; fi
        return
      fi
      join_unlock
      release_port80
      online=0
    fi
    sleep "${WATCH_POLL}"
  done
  log "setup has ended"
}

main() {
  local cmd="${1:-start}"
  case "${cmd}" in
    service-stop)
      # ExecStop. Only a manager that is stopping selects shutdown cleanup: every
      # other state, empty output or a failed query is a manual unit stop, which
      # restores the control plane. (is-system-running also exits nonzero for
      # "stopping", so the state string decides, not the exit code.)
      case "$("${SYSTEMCTL}" is-system-running 2>/dev/null || true)" in
        stopping) stop_ap 1; exit 0 ;;
        *)        stop_ap;   exit $? ;;
      esac ;;
    shutdown) stop_ap 1;     exit 0 ;;
    stop)     stop_ap;       exit $? ;;
    teardown) teardown_ap 0; exit $? ;;
    connect)  connect_target "${2:-}" "${3:-}" ;;   # exits inside (success 0 / failure 1)
    watch)    watch_uplink;  exit $? ;;
    start)    ;;
    *)        die "unknown command: ${cmd} (use: start | stop | service-stop | shutdown | teardown | connect <con> | watch)" ;;
  esac

  # Out-of-band teardown request (alt exit path): honor it and exit.
  if [ -e "${TEARDOWN_FLAG}" ]; then
    log "teardown-requested flag present (${TEARDOWN_FLAG}) → exiting provisioning mode"
    teardown_ap 0
    exit $?
  fi

  local rc=0
  if should_start_portal; then
    bring_up_ap
  else
    if [ -e "${ACTIVE_FLAG}" ]; then
      # Left by a shutdown or power loss during setup. wlan0 may already carry a saved
      # network by now (that is often why no portal is needed): keep the link.
      log "stale portal marker but portal no longer required → tearing down (wlan0 kept)"
      teardown_ap 1 || rc=$?
    else
      # A stop keeps the AP profile for a retry but drops the marker, so the stale-
      # marker teardown above no longer finds it. Delete only setup AP profiles, by
      # UUID, and the old error once they are gone. wlan0 and CeraUI are left alone:
      # wlan0 may be carrying a real uplink, and CeraUI is already up.
      local found
      if ! found="$(setup_ap_uuids)"; then
        log "ERROR: could not read NetworkManager profiles or ${AP_UUID_FILE}; leftover setup AP check skipped"
        rc=1
      elif [ -n "${found}" ] || [ -e "${AP_UUID_FILE}" ]; then
        log "leftover setup AP profile(s) but portal no longer required → deleting them"
        if delete_setup_aps; then
          [ -n "${found}" ] && rm -f "${ERROR_MARKER}"
        else
          rc=1
        fi
      fi
    fi
    # A capture left by an older failed bring-up would send every later shared
    # connection's DNS to the AP gateway.
    [ -e "${DNS_CAPTURE_FILE}" ] && { log "removing a stale DNS capture"; remove_dns_capture; }
    log "provisioning portal not started"
  fi
  exit "${rc}"
}

main "$@"
