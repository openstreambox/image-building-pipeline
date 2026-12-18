#!/bin/bash
#
# ceralive-typec-policy — request host data role on settled sink/device attaches.
#
# Rock 5B+ exception (CeraUI#414): its kernel must start sink-first so a front
# charger cannot cut the board's only supply during probe. Only a confirmed back
# input (SARADC channel 6, two readings) permits source preference and a bounded
# source->dual cycle to make an attached camera charge. Absent/unknown back power
# permits only normal host work and repair to dual. Other boards retain DR_SWAP.
# PR_SWAP is never requested: the proven correction is a port_type cycle, always
# restoring dual, rather than writing power_role. A tmpfs marker suppresses the
# cycle's partner-add recursion; a failed-attach marker prevents charger loops.
# The FUSB302 can sit toggling as the source without ever raising an attach
# interrupt until it is reset, so the first recheck that finds the port source
# with no partner rebinds the port's FUSB302 before any cycle. If that early
# rebind finds nothing, the cycles run as before and, once they are used up, one
# more rebind follows (a device plugged in after the early one).
# A cycle that leaves the port with no partner is followed by one more cycle
# with sink preferred: a reset with source preferred restarts tcpm in
# SRC_UNATTACHED, from where the FUSB302 raises no attach for a later plug.
# A J11 that Type-C reports as source/host with a partner can still have an
# xHCI that never sees the device (both ports in RxDetect, no connect). The
# recheck then cycles the OTG controller's USB role switch device -> host, a
# bounded number of times (rock_usb_role_wake).
#
# udev starts the systemd oneshot on partner and port add events. The boot enable
# is a second coldplug path, so every run inspects CURRENT sysfs state and is safe
# when the partner was already attached before userspace started.
#
# Test seams (production uses every default):
#   CERALIVE_TYPEC_CLASS_DIR   Type-C class dir (default /sys/class/typec)
#   CERALIVE_TYPEC_PORT        connector name (default port0)
#   CERALIVE_TYPEC_WAIT        settle deadline seconds (default 10)
#   CERALIVE_TYPEC_POLL        settle poll interval seconds (default 0.25)
#   CERALIVE_TYPEC_DATA_ROLE_WRITE write target (default current data_role;
#                                  test-only rejected/readback seam)
#   CERALIVE_TYPEC_DT_ROOT     device tree (default /proc/device-tree)
#   CERALIVE_TYPEC_IIO_DIR     IIO devices (default /sys/bus/iio/devices)
#   CERALIVE_TYPEC_PLATFORM_DIR platform devices (default /sys/devices/platform)
#   CERALIVE_TYPEC_RUN_DIR     volatile state (default /run/ceralive-typec)
#   CERALIVE_TYPEC_ADC_RETRY   unknown ADC retry seconds (default 15)
#   CERALIVE_TYPEC_MODE        recheck skips ADC retry and starts no new DR_SWAP
#   CERALIVE_TYPEC_SETTLED_POWER_ROLE post-cycle readback (default power_role)
#   CERALIVE_TYPEC_PROC               procfs (default /proc)
#   CERALIVE_TYPEC_NOPARTNER_MAX      no-partner burst size (default 3)
#   CERALIVE_TYPEC_NOPARTNER_SPACING  seconds between those cycles (default 30)
#   CERALIVE_TYPEC_EARLY_SETTLE       seconds after a cycle before the early
#                                     FUSB302 rebind (default 5)
#   CERALIVE_TYPEC_REPROBE_SETTLE     seconds after the last cycle before the
#                                     late FUSB302 rebind (default 20)
#   CERALIVE_TYPEC_REARM_SETTLE       seconds a partner must stay gone after a
#                                     rebind before one more rebind (default 30)
#   CERALIVE_TYPEC_REARM_MAX          such re-arm rebinds per boot (default 3)
#   CERALIVE_TYPEC_REBIND_GAP         seconds between unbind and bind (default 1)
#   CERALIVE_TYPEC_BIND_WAIT          seconds to wait for each driver-link change (default 3)
#   CERALIVE_TYPEC_OTG_DEV            OTG controller (default fc000000.usb under
#                                     CERALIVE_TYPEC_PLATFORM_DIR)
#   CERALIVE_TYPEC_SINK_RESET_SETTLE  seconds the sink-first reset may take before
#                                     the source preference returns (default 2)
#   CERALIVE_TYPEC_USB_ROLE           OTG role switch role file (default the one
#                                     under CERALIVE_TYPEC_OTG_DEV/usb_role)
#   CERALIVE_TYPEC_WAKE_SETTLE        seconds a host J11 partner may show no USB
#                                     device before the first role wake (default 20)
#   CERALIVE_TYPEC_WAKE_LOST_SETTLE   the same once a device had enumerated in
#                                     this attach and went away (default 60)
#   CERALIVE_TYPEC_WAKE_SPACING       seconds between an attach's first wakes (default 30)
#   CERALIVE_TYPEC_WAKE_MAX           such wakes per attach (default 3)
#   CERALIVE_TYPEC_WAKE_SLOW_SPACING  seconds between later wakes (default 300)
#   CERALIVE_TYPEC_WAKE_BOOT_MAX      role wakes per boot (default 10)
#   CERALIVE_TYPEC_WAKE_GAP           seconds in device role during a wake (default 3)
#   CERALIVE_TYPEC_WAKE_READBACK      seconds to wait for the role to read host
#                                     after the host write (default 3)
#   CERALIVE_TYPEC_WAKE_YIELD         seconds to let tcpm publish a decision made
#                                     around the host write (default 1)

set -uo pipefail

CLASS_DIR="${CERALIVE_TYPEC_CLASS_DIR:-/sys/class/typec}"
PORT="${CERALIVE_TYPEC_PORT:-port0}"
WAIT_SECONDS="${CERALIVE_TYPEC_WAIT:-10}"
POLL_INTERVAL="${CERALIVE_TYPEC_POLL:-0.25}"

# Journal priority from the message's own tag: ERROR -> err, WARNING -> warning,
# everything else -> notice. The ten-second recheck unit caps its journal at
# notice (LogLevelMax) so systemd's per-tick start/finish lines are dropped; the
# lines this script prints are state changes and must stay above that cap.
log() {
  local prio=5
  case "$*" in ERROR:*) prio=3 ;; WARNING:*) prio=4 ;; esac
  printf '<%s>ceralive-typec-policy: %s\n' "${prio}" "$*"
}
rock_warning() {
  local slot="$RUN_DIR/warning-$1" last saved
  if [[ -r "$slot" ]] && read -r last saved <"$slot" &&
     [[ "$last" =~ ^[0-9]+$ && "$saved" == "$partner" ]] && (( now - last < 300 )); then
    return 0
  fi
  echo "$now $partner" 2>/dev/null >"$slot"
  log "$2"
}
die() { printf '<3>ceralive-typec-policy: %s\n' "$*" >&2; exit 1; }

[[ "${WAIT_SECONDS}" =~ ^[0-9]+$ ]] || die "CERALIVE_TYPEC_WAIT must be an unsigned integer"
NOPARTNER_MAX="${CERALIVE_TYPEC_NOPARTNER_MAX:-3}"
NOPARTNER_SPACING="${CERALIVE_TYPEC_NOPARTNER_SPACING:-30}"
[[ "${NOPARTNER_MAX}" =~ ^[0-9]+$ && "${NOPARTNER_SPACING}" =~ ^[0-9]+$ ]] \
  || die "CERALIVE_TYPEC_NOPARTNER_MAX and _SPACING must be unsigned integers"
REPROBE_SETTLE="${CERALIVE_TYPEC_REPROBE_SETTLE:-20}"
[[ "${REPROBE_SETTLE}" =~ ^[0-9]+$ ]] || die "CERALIVE_TYPEC_REPROBE_SETTLE must be an unsigned integer"
EARLY_SETTLE="${CERALIVE_TYPEC_EARLY_SETTLE:-5}"
[[ "${EARLY_SETTLE}" =~ ^[0-9]+$ ]] || die "CERALIVE_TYPEC_EARLY_SETTLE must be an unsigned integer"
REBIND_GAP="${CERALIVE_TYPEC_REBIND_GAP:-1}"
REARM_SETTLE="${CERALIVE_TYPEC_REARM_SETTLE:-30}"
REARM_MAX="${CERALIVE_TYPEC_REARM_MAX:-3}"
[[ "${REARM_SETTLE}" =~ ^[0-9]+$ && "${REARM_MAX}" =~ ^[0-9]+$ ]] \
  || die "CERALIVE_TYPEC_REARM_SETTLE and _MAX must be unsigned integers"
[[ "${REBIND_GAP}" =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "CERALIVE_TYPEC_REBIND_GAP must be a non-negative number"
BIND_WAIT="${CERALIVE_TYPEC_BIND_WAIT:-3}"
[[ "${BIND_WAIT}" =~ ^[0-9]+$ ]] || die "CERALIVE_TYPEC_BIND_WAIT must be an unsigned integer"
OTG_DEV="${CERALIVE_TYPEC_OTG_DEV:-${CERALIVE_TYPEC_PLATFORM_DIR:-/sys/devices/platform}/fc000000.usb}"
SINK_RESET_SETTLE="${CERALIVE_TYPEC_SINK_RESET_SETTLE:-2}"
[[ "${SINK_RESET_SETTLE}" =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "CERALIVE_TYPEC_SINK_RESET_SETTLE must be a non-negative number"
WAKE_SETTLE="${CERALIVE_TYPEC_WAKE_SETTLE:-20}"
WAKE_LOST_SETTLE="${CERALIVE_TYPEC_WAKE_LOST_SETTLE:-60}"
WAKE_SPACING="${CERALIVE_TYPEC_WAKE_SPACING:-30}"
WAKE_SLOW_SPACING="${CERALIVE_TYPEC_WAKE_SLOW_SPACING:-300}"
WAKE_MAX="${CERALIVE_TYPEC_WAKE_MAX:-3}"
WAKE_BOOT_MAX="${CERALIVE_TYPEC_WAKE_BOOT_MAX:-10}"
WAKE_GAP="${CERALIVE_TYPEC_WAKE_GAP:-3}"
WAKE_READBACK="${CERALIVE_TYPEC_WAKE_READBACK:-3}"
WAKE_YIELD="${CERALIVE_TYPEC_WAKE_YIELD:-1}"
# Checked as text before any arithmetic: decimal without leading zeros (bash
# reads 08 as bad octal) and at most six digits (no integer wrap). The gap
# stays below 10 s, the read-back at most 10 s and its poll at most 1 s, the
# yield below 4 s, so a wake behind the 20 s lock wait (about 45 s at these
# maxima) stays inside the unit's 60 s start timeout.
for v in "${WAKE_SETTLE}" "${WAKE_LOST_SETTLE}" "${WAKE_SPACING}" "${WAKE_SLOW_SPACING}" \
    "${WAKE_MAX}" "${WAKE_BOOT_MAX}"; do
  [[ "${v}" =~ ^(0|[1-9][0-9]{0,5})$ ]] \
    || die "CERALIVE_TYPEC_WAKE_* settle, spacing and count values must be decimal integers below 1000000"
done
[[ "${WAKE_GAP}" =~ ^[0-9](\.[0-9]{1,3})?$ && "${WAKE_READBACK}" =~ ^([0-9]|10)$ &&
   "${WAKE_YIELD}" =~ ^[0-3](\.[0-9]{1,3})?$ ]] \
  || die "CERALIVE_TYPEC_WAKE_GAP must be a number below 10, CERALIVE_TYPEC_WAKE_READBACK at most 10 and CERALIVE_TYPEC_WAKE_YIELD below 4"
WAKE_POLL=0.25
[[ ! "${POLL_INTERVAL}" =~ ^(0(\.[0-9]{1,3})?|1)$ ]] || WAKE_POLL="${POLL_INTERVAL}"

PORT_DIR="${CLASS_DIR}/${PORT}"
PARTNER_DIR="${PORT_DIR}-partner"
DATA_ROLE="${PORT_DIR}/data_role"
POWER_ROLE="${PORT_DIR}/power_role"
DATA_ROLE_WRITE="${CERALIVE_TYPEC_DATA_ROLE_WRITE:-${DATA_ROLE}}"
RUN_DIR="${CERALIVE_TYPEC_RUN_DIR:-/run/ceralive-typec}"
MODE="${CERALIVE_TYPEC_MODE:-normal}"
rock_settled_source=0
rock=0
partner=""
pending=0
expires=0
back_power=unknown

rock_clock() {
  local uptime
  read -r uptime _ 2>/dev/null <"${CERALIVE_TYPEC_PROC:-/proc}/uptime" ||
    read -r uptime _ </proc/uptime || return 1
  now="${uptime%%.*}"
  [[ "$now" =~ ^[0-9]+$ ]]
}

# mono_now — whole seconds since boot into MONO_NOW. The policy runs early in
# boot, where NTP may step the wall clock (a board without an RTC starts days
# behind). Bash SECONDS follows that step, and a deadline taken before it would
# expire at once, so every wait counts /proc/uptime instead. The first call
# picks the clock for the whole run: uptime, or SECONDS if /proc/uptime cannot
# be read then, so a deadline never compares across the two. On uptime, a
# later failed read advances the last good value by the SECONDS elapsed since
# it (only a clock step inside that same gap could shift it).
MONO_SRC="" MONO_UP=0 MONO_AT=0
mono_now() {
  local up=""
  if [[ "${MONO_SRC}" != seconds ]]; then
    { read -r up _ </proc/uptime; } 2>/dev/null || up=""
    up="${up%%.*}"
  fi
  if [[ "${up}" =~ ^[0-9]+$ ]]; then
    MONO_SRC=uptime MONO_UP="${up}" MONO_AT="${SECONDS}" MONO_NOW="${up}"
  elif [[ "${MONO_SRC}" == uptime ]]; then
    MONO_NOW=$((MONO_UP + SECONDS - MONO_AT))
  else
    MONO_SRC=seconds MONO_NOW="${SECONDS}"
  fi
}

# Follow the class symlink to the registered partner, not the reusable port
# name. PD identity alone is often absent and need not distinguish two peers.
generation() {
  stat -Lc '%d:%i:%W' -- "$PARTNER_DIR" 2>/dev/null
}

pd_header() {
  local header
  if read -r header 2>/dev/null <"$PARTNER_DIR/identity/id_header" &&
     [[ "$header" =~ ^0x[[:xdigit:]]{8}$ && "$header" != 0x00000000 ]]; then
    echo "$header"
  else
    echo unknown
  fi
}

record_failure() {
  [[ -n "$partner" && "$(generation)" == "$partner" ]] || return 0
  printf '%s\n' "$partner" >"$RUN_DIR/failed-generation" &&
    printf '%s\n' "$(pd_header)" >"$RUN_DIR/failed" ||
    log "ERROR: cannot record failed Rock attachment"
}

# active_role <file> — the entry the kernel marked active. `[dual] source sink`
# -> dual. Falls back to the raw trimmed value for a kernel that ever drops the
# brackets, so the idempotency check degrades to "compare literally" rather than
# to "always rewrite".
active_role() {
  local raw token
  raw="$(cat -- "$1" 2>/dev/null)" || return 1
  token="$(printf '%s\n' "${raw}" | sed -n 's/.*\[\([a-z_]\{1,\}\)\].*/\1/p')"
  if [[ -n "${token}" ]]; then
    printf '%s\n' "${token}"
  else
    printf '%s\n' "${raw//[[:space:]]/}"
  fi
}

# Before partner registration, neither the Type-C class nor udev reports
# SNK_DEBOUNCED. Use the controller's own IRQ, not the draining TCPM log.
rock_irq_count() {
  awk '
    $NF == "fsc_interrupt_int_n" {
      for (i = 2; i <= NF && $i ~ /^[0-9]+$/; i++) sum += $i
      if (i > 2) printf "%.0f\n", sum
    }
  ' "${CERALIVE_TYPEC_PROC:-/proc}/interrupts" 2>/dev/null
}

# A reset or wrap starts a new counter, not a new attachment.
rock_irq_decreased() {
  (( $1 < $2 )) || return 1
  printf '%s\n' "$1" >"${RUN_DIR}/irq" || log "ERROR: cannot rebaseline Rock IRQ"
  return 0
}

# DWC3 enters host mode before enumeration. Type-C data_role can still
# report host after detach, so require the front switch's actual idle state.
rock_usb_idle() {
  local role usb_device
  if ! read -r role 2>/dev/null <"${CLASS_DIR}/../usb_role/fc000000.usb-role-switch/role"; then
    if [[ ! -e "$RUN_DIR/switch-missing" ]]; then
      log "INFO: Rock USB role switch unavailable, deferring connector work"
      touch "$RUN_DIR/switch-missing"
    fi
    return 1
  fi
  if [[ -e "$RUN_DIR/switch-missing" ]]; then
    rm -f "$RUN_DIR/switch-missing"
    log "INFO: Rock USB role switch available again"
  fi
  [[ "$role" == device ]] || return 1
  # Exclude root hub interfaces like 9-0:1.0 on both buses.
  for usb_device in "${CERALIVE_TYPEC_PLATFORM_DIR:-/sys/devices/platform}"/fc000000.usb/xhci-hcd.*/usb*/[0-9]*-[1-9]*; do
    [[ ! -d "$usb_device" ]] || return 1
  done
  return 0
}

# Both absent counts are allowed for initial probes and normal attaches.
# A partial sample, a new edge or a starting host defers the entire write.
rock_quiet() {
  local before="$1" after
  rock_usb_idle || return 1
  sleep 0.5
  if [[ "${2:-}" == powered ]]; then
    [[ "$(rock_power)" == present ]] || return 1
  fi
  after="$(rock_irq_count)"
  if [[ -n "$before" || -n "$after" ]]; then
    [[ "$before" =~ ^[0-9]+$ && "$after" =~ ^[0-9]+$ ]] || return 1
    if [[ -e "$RUN_DIR/irq" ]]; then
      rock_irq_decreased "$after" "$before" && return 1
    fi
    (( after == before )) || return 1
  fi
  rock_usb_idle
}

# Only a normal add/boot activation creates work. Keep it through a busy
# controller, but never transfer a queued request to an unrelated attachment.
save_request() {
  printf '%s %s\n' "$partner" "$expires" >"$RUN_DIR/request" ||
    log "ERROR: cannot save deferred host request"
}

rock_request() {
  local saved
  pending=0
  # A timed-out normal writer has a separate atomic inbox. The lock holder
  # may still be consuming its own request when the add arrives.
  if [[ -e "$RUN_DIR/queued" ]]; then
    mv -fT "$RUN_DIR/queued" "$RUN_DIR/request" || log "ERROR: cannot collect queued add"
  fi
  if [[ -n "$partner" && "$MODE" != recheck ]]; then
    expires=$((now + 60))
    save_request
    pending=1
  elif [[ -r "$RUN_DIR/request" ]]; then
    if read -r saved expires <"$RUN_DIR/request" &&
       [[ -n "$partner" && "$partner" == "$saved" && "$expires" =~ ^[0-9]+$ ]] &&
       (( now <= expires )); then
      pending=1
    else
      rm -f "$RUN_DIR/request"
    fi
  fi
}

# An add while the normal oneshot is running can be coalesced by systemd.
# Only normal mode can originate work for a newly observed generation.
observe_partner() {
  local current
  current="$(generation)"
  if [[ "$current" != "$partner" ]]; then
    partner="$current"
    if [[ "${1:-}" != initial ]]; then log "INFO: Rock partner changed; inspecting current roles"; fi
  elif [[ "${1:-}" != initial ]]; then
    return 0
  fi
  rock_request
  rock_presence
  if [[ -z "$partner" || ! -r "$RUN_DIR/failed-generation" ||
        "$(<"$RUN_DIR/failed-generation")" != "$partner" ]]; then
    rm -f "$RUN_DIR/failed"
  fi
}

defer_host() {
  log "INFO: deferring Rock host request: $1"
  exit 0
}

rock_power() {
  local adc first second
  for adc in "${CERALIVE_TYPEC_IIO_DIR:-/sys/bus/iio/devices}"/iio:device*; do
    [[ -r "${adc}/name" && "$(cat "${adc}/name")" == fec10000.adc ]] || continue
    first="$(cat "${adc}/in_voltage6_raw" 2>/dev/null)"
    sleep 0.1
    second="$(cat "${adc}/in_voltage6_raw" 2>/dev/null)"
    if [[ "$first" =~ ^[0-9]+$ && "$second" =~ ^[0-9]+$ ]]; then
      if (( 10#$first >= 500 && 10#$second >= 500 )); then echo present; return; fi
      if (( 10#$first <= 100 && 10#$second <= 100 )); then echo absent; return; fi
    fi
    break
  done
  echo unknown
}

# A rebind or a reset raises controller edges of its own. Listen from here on, so
# they are not taken for a new attach that earns another cycle.
rock_irq_rebase() {
  local count
  [[ -e "$RUN_DIR/irq" ]] || (( tries >= NOPARTNER_MAX )) || return 0
  count="$(rock_irq_count)"
  [[ "$count" =~ ^[0-9]+$ ]] || return 0
  printf '%s\n' "$count" >"$RUN_DIR/irq" || log "ERROR: cannot rebaseline Rock IRQ"
}

# Cycle spacing and the rebind settle times count from the last reset of any kind.
record_reset() {
  local now
  rock_clock || return 0
  printf '%s\n' "$now" >"$RUN_DIR/last-reset" || log "ERROR: cannot record the Rock reset time"
}

# A late sighting is not a minute of presence. A replacement between ticks
# starts its own interval even when no invocation saw the empty port.
rock_presence() {
  local saved since
  if [[ -z "$partner" ]]; then
    rm -f "$RUN_DIR/present"
  elif [[ -r "$RUN_DIR/present" ]] && read -r saved since <"$RUN_DIR/present" &&
       [[ "$saved" == "$partner" && "$since" =~ ^[0-9]+$ ]]; then
    if (( now - since >= 60 )); then rm -f "$RUN_DIR/nopartner"; fi
  else
    printf '%s %s\n' "$partner" "$now" >"$RUN_DIR/present" ||
      log "ERROR: cannot record Rock partner presence"
  fi
}

# A blind cycle owns no attachment. An attached reset can re-register its
# partner late with no identity. Treat that as a rebind unless proven otherwise.
rock_settle() {
  local deadline
  local settled_power="${CERALIVE_TYPEC_SETTLED_POWER_ROLE:-${POWER_ROLE}}"
  mono_now
  deadline=$((MONO_NOW + WAIT_SECONDS))
  rock_settle_deadline="$deadline"
  while :; do
    [[ ! -e "$PARTNER_DIR" ]] || note_partner_since_early
    if rock_settled "$settled_power" "$2"; then return 0; fi
    mono_now
    (( MONO_NOW < deadline )) || break
    sleep "$POLL_INTERVAL"
  done
  if [[ ! -e "$PARTNER_DIR" ]]; then
    rock_sink_first_reset "$3"
    # A partner that registered on that reset gets the same verdict.
    [[ ! -e "$PARTNER_DIR" ]] || note_partner_since_early
    if rock_settled "$settled_power" "$2"; then return 0; fi
  fi
  rock_settle_receipt "$1"
}

rock_settled() {
  [[ -e "$PARTNER_DIR" && -r "$1" && "$(active_role "$1")" == source ]] || return 1
  rock_settled_source=1
  if [[ -n "$partner" ]]; then printf '%s 0 %s\n' "$now" "$2" >"$RUN_DIR/corrected"; fi
}

rock_settle_receipt() {
  local current header
  [[ -n "$partner" ]] || return 0
  current="$(generation)" || return 0
  if [[ "$current" != "$partner" ]]; then
    header="$(pd_header)"
    if [[ "$1" != unknown && "$header" != unknown && "$header" != "$1" ]]; then
      log "INFO: partner changed during correction; dropping previous host request"
      pending=0
      rm -f "$RUN_DIR/request"
      return 0
    fi
    partner="$current"
    if (( pending )); then save_request; fi
  fi
  record_failure
}

# Prefer a nonzero PD header to group a flapping charger. Without one, never
# assume that two different sysfs registrations are the same failing peer.
attached_budget() {
  local stamp count saved
  if [[ -s "$RUN_DIR/corrected" ]]; then
    read -r stamp count saved <"$RUN_DIR/corrected" || return 1
    [[ "$stamp" =~ ^[0-9]+$ && "$count" =~ ^[0-9]+$ ]] || return 1
    if [[ "$saved" == "$1" ]] && (( now - stamp < 300 )); then
      (( now - stamp >= 10 && count < 3 )) || return 1
      echo "$count"
      return 0
    fi
  fi
  echo 0
}

# rock_sink_first_reset <recorded port_type> — after a cycle that left the port
# with no partner. tcpm chooses the state a port reset ends in from the try role:
# with source preferred it restarts in SRC_UNATTACHED, from where the FUSB302
# raises no attach for a device plugged in later (a hub or modem stays unseen
# until a rebind). The same reset with sink preferred restarts it in
# SNK_UNATTACHED, which attaches a later plug on its own. The source preference
# returns only after SINK_RESET_SETTLE seconds (tcpm picks the state about 100 ms
# after the write, up to about 1 s when VBUS was on); a preference write by itself
# does not reset the port. A camera the cycle made attach has a partner by now.
rock_sink_first_reset() {
  [[ ! -e "${PARTNER_DIR}" ]] || return 0
  if ! printf '%s\n' sink 2>/dev/null >"${PORT_DIR}/preferred_role" ||
      [[ "$(active_role "${PORT_DIR}/preferred_role")" != sink ]]; then
    log "ERROR: cannot set Rock sink preference — ${PORT} may miss a later plug until it is rebound"
    return 0
  fi
  # Registered since the settle wait ended, or no way to undo a killed reset.
  if [[ -e "${PARTNER_DIR}" ]] || ! : >"$RUN_DIR/restore"; then
    printf '%s\n' source 2>/dev/null >"${PORT_DIR}/preferred_role" \
      || log "ERROR: cannot restore Rock source preference"
    return 0
  fi
  log "INFO: Rock ${PORT} has no partner after the cycle: cycling port_type=source then dual with sink preferred, so a later plug is seen"
  if ! printf '%s\n' source 2>/dev/null >"${PORT_DIR}/port_type"; then
    log "ERROR: Rock port_type=source write for the sink-first reset was rejected"
    rm -f "$RUN_DIR/restore"
  elif printf '%s\n' dual 2>/dev/null >"${PORT_DIR}/port_type" ||
      printf '%s\n' dual 2>/dev/null >"${PORT_DIR}/port_type"; then
    rm -f "$RUN_DIR/restore"
  else
    log "ERROR: Rock port_type=dual after the sink-first reset was rejected twice — restoring recorded port_type=${1}"
    if ! printf '%s\n' "${1}" 2>/dev/null >"${PORT_DIR}/port_type"; then
      log "ERROR: Rock port_type=${1} restoration was rejected"
    elif [[ "$1" != source ]]; then
      rm -f "$RUN_DIR/restore"
    fi
  fi
  sleep "${SINK_RESET_SETTLE}"
  printf '%s\n' source 2>/dev/null >"${PORT_DIR}/preferred_role" \
    || log "ERROR: cannot restore Rock source preference after the sink-first reset"
  record_reset
  rock_irq_rebase
}

# Every FUSB302 rebind decision is journaled under this tag, with a syslog
# priority prefix (<3> error, <4> warning, <5> notice) that journald strips and
# applies, so `journalctl -p warning` finds the failures.
reprobe_log() {
  local prio=5
  case "$1" in ERROR) prio=3 ;; WARNING) prio=4 ;; esac
  printf '<%s>ceralive-typec-policy: %s: fusb302-reprobe: %s\n' "${prio}" "$1" "$2"
}

# reprobe_write <what> <path> <value> — one sysfs write; a failure is journaled
# at warning with the kernel's error text. Whether the write took effect is
# still judged by the driver link afterwards, never by this exit status.
reprobe_write() {
  local what="$1" path="$2" value="$3" errf="${RUN_DIR}/reprobe-write.err" rc=0 err=""
  # Never let the error capture stop the write itself.
  : >"${errf}" 2>/dev/null || errf=/dev/null
  # stderr first, so a failed open of ${path} is captured as well.
  printf '%s\n' "${value}" 2>"${errf}" >"${path}" || rc=$?
  if (( rc != 0 )); then
    [[ ! -r "${errf}" ]] || err="$(tr '\n' ' ' <"${errf}")"
    err="${err%" "}"
    if [[ -n "${err}" ]]; then
      reprobe_log WARNING "${what} write for ${value} failed: ${err}"
    else
      reprobe_log WARNING "${what} write for ${value} failed (exit status ${rc}, no error text)"
    fi
  fi
  [[ "${errf}" == /dev/null ]] || rm -f "${errf}"
}

# reprobe_record <state> — the once-per-boot marker; false when it cannot be kept.
reprobe_record() {
  local now
  rock_clock || now=0
  printf '%s %s\n' "$1" "${now}" >"${RUN_DIR}/reprobe"
}

# reprobe_defer <reason> — a condition that may still change; journal it only
# when it differs from the last deferral so the ten-second recheck stays quiet.
reprobe_defer() {
  local previous=""
  [[ ! -r "${RUN_DIR}/reprobe-deferred" ]] || previous="$(cat "${RUN_DIR}/reprobe-deferred")"
  [[ "${previous}" != "$1" ]] || return 0
  reprobe_log INFO "deferred: $1"
  printf '%s\n' "$1" >"${RUN_DIR}/reprobe-deferred" \
    || reprobe_log ERROR "cannot record the deferral"
}

# j11_enumerated — a USB device is enumerated under the OTG controller. Device
# ports start at 1: every root hub has its own N-0:1.0 interface, and host role
# with nothing enumerated is not a working data path.
j11_enumerated() {
  compgen -G "${OTG_DEV}/xhci-hcd.*/usb[0-9]*/[0-9]*-[1-9]*" >/dev/null
}

# wait_bound <device dir> <want: bound|unbound> — poll the driver link, the only
# trustworthy result: a deferred probe fails the bind write yet may bind later,
# and a repeated write to a bound device fails with EBUSY.
wait_bound() {
  local deadline
  mono_now
  deadline=$((MONO_NOW + BIND_WAIT))
  while :; do
    if [[ -L "$1/driver" ]]; then
      [[ "$2" == bound ]] && return 0
    else
      [[ "$2" == unbound ]] && return 0
    fi
    mono_now
    (( MONO_NOW < deadline )) || return 1
    sleep "${POLL_INTERVAL}"
  done
}

# rock_fusb302_reprobe <last reset uptime> <now uptime> [early | re-arm k/max] —
# returns 2 when it did nothing (marker, settle time or a deferral), 3 when it
# only recorded a driver or I2C skip, otherwise 0. Runs only from the Rock
# recheck with back power present and no partner: early, before the no-partner
# cycles; late, once they are used up; or as a re-arm (below).
# It unbinds and rebinds the one I2C device that owns ${PORT} (the J11 data
# connector; the board's supply comes from the back input), once per boot, then
# re-reads the partner. The driver directory comes from the device's own driver
# link: the kernel registers the driver as typec_fusb302 (modalias
# i2c:typec_fusb302) although the module file is fusb302.ko. Unbinding a single
# device avoids a module unload that would touch every FUSB302.
#
# On the bench only `modprobe -r fusb302; modprobe fusb302` has been shown to
# recover the stuck chip; this rebind runs the same remove/probe path but is
# unproven until a board boots with it. If the TCPM worker were wedged in I2C,
# the unbind write could block in D state: the unit then times out holding the
# lock, later runs log a lock timeout, and boot itself is not held (timer-driven).
#
# Early: on cold boots with a modem on J11 the chip was stuck in most boots
# measured, and a rebind recovered every one, while the port_type cycles helped
# once. So the first recheck that sees the port source with no partner rebinds
# right away (no cycle run yet, or EARLY_SETTLE after one), once per boot. Only a
# `no-partner` result leaves the late rebind available, after the cycles and only
# while no partner has been seen since: that keeps a modem plugged in a minute
# after power-on covered as before.
#
# An empty J11 looks exactly like a stuck one (source, no partner, no CC event in
# sysfs), so on a back-powered boot with nothing plugged in the early and the late
# rebind each run once and end in an info line. A working data path without a
# partner object (a device enumerated under the OTG controller) is left alone.
#
# Re-arm: a hot unplug and replug sticks the chip the same way, and a second
# rebind recovers it. So once a partner has been seen after this boot's rebind
# and then disappears, the recheck allows one more rebind when the port has
# stayed partnerless for CERALIVE_TYPEC_REARM_SETTLE seconds (rock_reprobe_rearm),
# at most CERALIVE_TYPEC_REARM_MAX times per boot. Its third argument labels
# that run and bypasses only the once-per-boot marker; every other guard holds.
# An empty port after an unplug costs one such rebind; it cannot loop, because
# only a partner that appears again re-arms it.
rock_fusb302_reprobe() {
  local last="$1" now="$2" rearm="${3:-}" power dev name driver bus deadline data label="" prev=""
  local early=0
  if [[ "${rearm}" == early ]]; then
    early=1 rearm=""
    [[ ! -e "${RUN_DIR}/reprobe" ]] || return 2
    (( last == 0 || now - last >= EARLY_SETTLE )) || return 2
  elif [[ -z "${rearm}" ]]; then
    [[ ! -e "${RUN_DIR}/reprobe" ]] || rock_late_reprobe_allowed || return 2
    (( now - last >= REPROBE_SETTLE )) || return 2
  fi
  [[ -z "${rearm}" || ! -r "${RUN_DIR}/reprobe" ]] || read -r prev _ <"${RUN_DIR}/reprobe"

  if [[ ! -r "${PORT_DIR}/preferred_role" ||
        "$(active_role "${PORT_DIR}/preferred_role")" != source ]]; then
    reprobe_defer "${PORT} source preference not active"
    return 2
  fi
  power=unreadable
  [[ ! -r "${POWER_ROLE}" ]] || power="$(active_role "${POWER_ROLE}")"
  if [[ "${power}" != source ]]; then
    reprobe_defer "${PORT} power_role=${power}, not source"
    return 2
  fi
  if j11_enumerated; then
    reprobe_defer "a USB device is enumerated under ${OTG_DEV##*/}"
    return 2
  fi

  dev="$(readlink -f -- "${PORT_DIR}/device" 2>/dev/null)" || dev=""
  name="${dev##*/}"
  driver=""
  [[ -z "${dev}" || ! -L "${dev}/driver" ]] || driver="$(readlink -f -- "${dev}/driver")"
  if [[ -z "${dev}" || ! "${name}" =~ ^[0-9]+-[0-9a-f]{4}$ ]]; then
    reprobe_log INFO "skipped: ${PORT} is not backed by an I2C device"
    reprobe_record skipped || reprobe_log ERROR "cannot record the skip"
    rm -f "${RUN_DIR}/detached"
    return 3
  fi
  case "${driver##*/}" in
    typec_fusb302 | fusb302) ;;
    *)
      reprobe_log INFO "skipped: ${name} is bound to '${driver##*/}', not typec_fusb302"
      reprobe_record skipped || reprobe_log ERROR "cannot record the skip"
      rm -f "${RUN_DIR}/detached"
      return 3
      ;;
  esac
  bus="${driver%/drivers/*}"

  # Record before acting: a crash or kill mid-rebind must not earn another one.
  if ! reprobe_record attempted; then
    reprobe_log ERROR "cannot record the attempt — no rebind"
    return 0
  fi
  if (( early )); then
    : >"${RUN_DIR}/reprobe-early" || reprobe_log ERROR "cannot record the early rebind"
  elif [[ -z "${rearm}" && -e "${RUN_DIR}/reprobe-early" ]]; then
    # Unrecorded, the marker stays `attempted`, which allows no further rebind.
    if ! : >"${RUN_DIR}/reprobe-late"; then
      reprobe_log ERROR "cannot record the late rebind — no rebind"
      return 0
    fi
  fi
  if [[ -e "${PARTNER_DIR}" ]]; then
    reprobe_log INFO "skipped: a partner appeared on ${PORT}"
    if [[ -n "${rearm}" && -n "${prev}" ]]; then
      # The partner came back on its own: keep the earlier outcome so it re-arms
      # the next detach, and leave the count unspent.
      reprobe_record "${prev}" || reprobe_log ERROR "cannot restore the rebind outcome"
    else
      reprobe_record skipped || reprobe_log ERROR "cannot record the skip"
    fi
    return 0
  fi
  if [[ -n "${rearm}" ]]; then
    # Spend the re-arm only now that every guard and the partner check passed.
    rm -f "${RUN_DIR}/detached"
    if ! printf '%s\n' "${rearm%%/*}" >"${RUN_DIR}/rearm"; then
      reprobe_log ERROR "cannot record the re-arm count — no rebind"
      return 0
    fi
    label="re-arm ${rearm}: "
  fi
  if [[ -n "${rearm}" ]]; then
    reprobe_log INFO "${label}${PORT} lost its partner and has had none for ${REARM_SETTLE}s or more: rebinding ${name} from ${driver##*/}"
  elif (( early )); then
    label="early: "
    if (( last == 0 )); then
      reprobe_log INFO "${label}${PORT} is source with no partner before any cycle: rebinding ${name} from ${driver##*/}"
    else
      reprobe_log INFO "${label}${PORT} is source with no partner $((now - last))s after a cycle: rebinding ${name} from ${driver##*/}"
    fi
  else
    reprobe_log INFO "${PORT} is source with no partner $((now - last))s after the last cycle: rebinding ${name} from ${driver##*/}"
  fi
  reprobe_write unbind "${driver}/unbind" "${name}"
  if ! wait_bound "${dev}" unbound; then
    reprobe_log ERROR "unbind of ${name} did not take — ${name} left bound, not retrying this boot"
    reprobe_record failed-unbind || reprobe_log ERROR "cannot record the failure"
    return 0
  fi
  sleep "${REBIND_GAP}"
  reprobe_write bind "${driver}/bind" "${name}"
  if ! wait_bound "${dev}" bound; then
    reprobe_log WARNING "${name} not bound after bind — asking the bus to probe it"
    reprobe_write drivers_probe "${bus}/drivers_probe" "${name}"
  fi
  if ! wait_bound "${dev}" bound; then
    sleep 2
    reprobe_write bind "${driver}/bind" "${name}"
  fi
  if ! wait_bound "${dev}" bound; then
    reprobe_log ERROR "${name} is still unbound after bind, bus probe and a second bind — ${PORT} has no controller until reboot"
    reprobe_record failed-bind || reprobe_log ERROR "cannot record the failure"
    return 0
  fi

  mono_now
  deadline=$((MONO_NOW + WAIT_SECONDS))
  while [[ ! -e "${PARTNER_DIR}" ]]; do
    mono_now
    (( MONO_NOW < deadline )) || break
    sleep "${POLL_INTERVAL}"
  done
  if [[ ! -d "${PORT_DIR}" ]]; then
    reprobe_log WARNING "${name} is bound again but ${PORT} did not come back (present: $(cd "${CLASS_DIR}" 2>/dev/null && echo port* || echo none)) — the policy only manages ${PORT}"
    reprobe_record port-missing || reprobe_log ERROR "cannot record the result"
  elif [[ -e "${PARTNER_DIR}" ]]; then
    power=unknown data=unknown
    [[ ! -r "${POWER_ROLE}" ]] || power="$(active_role "${POWER_ROLE}")"
    [[ ! -r "${DATA_ROLE}" ]] || data="$(active_role "${DATA_ROLE}")"
    reprobe_log INFO "${label}partner found after rebinding ${name}: power_role=${power} data_role=${data}"
    reprobe_record recovered || reprobe_log ERROR "cannot record the result"
  else
    if (( early )); then
      reprobe_log INFO "${label}no partner ${WAIT_SECONDS}s after rebinding ${name}: J11 is empty or the chip is still stuck — the no-partner cycles follow, then one late rebind"
    else
      reprobe_log INFO "${label}no partner ${WAIT_SECONDS}s after rebinding ${name}: J11 is empty or the chip is still stuck — only a partner that appears again re-arms another rebind"
    fi
    reprobe_record no-partner || reprobe_log ERROR "cannot record the result"
  fi
  return 0
}

# note_partner_since_early — any partner the policy sees after the early rebind
# rules out the late one for the rest of the boot, whatever the re-arm state
# (which the re-arm clears as it goes). Called wherever a partner is observed,
# so even one that leaves before the next run counts.
note_partner_since_early() {
  [[ -e "${RUN_DIR}/reprobe-early" && ! -e "${RUN_DIR}/partner-since-early" ]] || return 0
  : >"${RUN_DIR}/partner-since-early" \
    || log "ERROR: cannot record the partner seen after the early rebind"
}

# rock_late_reprobe_allowed — the late rebind after an early one: only when the
# early rebind ended in `no-partner`, the late one has not run, and no partner
# has been seen since (`partner-since-early`, kept for the boot; the re-arm
# files are a second check). Any other recorded outcome, skipped and failed
# ones included, keeps the once-per-boot rule.
rock_late_reprobe_allowed() {
  local state=""
  [[ -e "${RUN_DIR}/reprobe-early" && ! -e "${RUN_DIR}/reprobe-late" &&
     ! -e "${RUN_DIR}/partner-since-early" ]] || return 1
  [[ ! -e "${RUN_DIR}/partner-seen" && ! -e "${RUN_DIR}/detached" &&
     ! -e "${RUN_DIR}/rearm" ]] || return 1
  [[ -r "${RUN_DIR}/reprobe" ]] && read -r state _ <"${RUN_DIR}/reprobe"
  [[ "${state}" == no-partner ]]
}

# rock_late_reprobe_due — the late rebind follows the no-partner cycles. A
# controller that stays busy defers them without spending a try (rock_quiet), so
# the rebind is also due once that has lasted as long as the cycles would.
rock_late_reprobe_due() {
  local since=""
  (( tries < NOPARTNER_MAX )) || return 0
  [[ ! -r "${RUN_DIR}/cycles-deferred" ]] || read -r since <"${RUN_DIR}/cycles-deferred"
  [[ "${since}" =~ ^[0-9]+$ ]] || return 1
  (( now - since >= NOPARTNER_MAX * NOPARTNER_SPACING + REPROBE_SETTLE ))
}

# rock_reprobe_rearm <last reset uptime> <now uptime> — runs in the Rock recheck
# with back power present and no partner, under the policy lock. Turns a
# recorded partner (partner-seen) into a detach time, then hands one labelled
# rebind to rock_fusb302_reprobe once the port has stayed partnerless for
# REARM_SETTLE seconds and REPROBE_SETTLE seconds have passed since the last
# port_type cycle. Returns 0 when it acted (rebind attempted, skipped, or the cap
# reached), 1 to let the caller go on with the usual no-partner handling: nothing
# pending, not due yet, or the rebind deferred on a guard.
rock_reprobe_rearm() {
  local last="$1" now="$2" gone=0 count=0
  if [[ -e "${RUN_DIR}/partner-seen" ]]; then
    rm -f "${RUN_DIR}/partner-seen"
    if printf '%s\n' "${now}" >"${RUN_DIR}/detached"; then
      reprobe_log INFO "${PORT} lost its partner after this boot's rebind: one more rebind if none returns within ${REARM_SETTLE}s"
    else
      reprobe_log ERROR "cannot record the detach — no re-arm"
    fi
  fi
  [[ -r "${RUN_DIR}/detached" ]] || return 1
  read -r gone <"${RUN_DIR}/detached"
  [[ "${gone}" =~ ^[0-9]+$ ]] || { rm -f "${RUN_DIR}/detached"; return 1; }
  # Not due yet: the port_type cycles go on as before (same lock, so the two
  # never overlap, and the rebind waits REPROBE_SETTLE after any cycle).
  (( now - gone >= REARM_SETTLE && now - last >= REPROBE_SETTLE )) || return 1
  [[ ! -r "${RUN_DIR}/rearm" ]] || read -r count <"${RUN_DIR}/rearm"
  [[ "${count}" =~ ^[0-9]+$ ]] || count=0
  if (( count >= REARM_MAX )); then
    rm -f "${RUN_DIR}/detached"
    reprobe_log INFO "re-arm limit of ${REARM_MAX} per boot reached — no further rebind this boot"
    return 0
  fi
  # A deferral (return 2) leaves the re-arm pending and lets this tick's usual
  # no-partner handling run, so the port_type cycles can still make the port
  # source again (e.g. after a charger or camera left it as sink).
  rock_fusb302_reprobe "${last}" "${now}" "$((count + 1))/${REARM_MAX}"
  (( $? != 2 ))
}

# wake_log <INFO|WARNING|ERROR> <text> — role-wake decisions, tagged and
# prioritised like the rebind's.
wake_log() {
  local prio=5
  case "$1" in ERROR) prio=3 ;; WARNING) prio=4 ;; esac
  printf '<%s>ceralive-typec-policy: %s: usb-role-wake: %s\n' "${prio}" "$1" "$2"
}

# wake_reset — no partner: the next one is a new attach with its own wakes. The
# per-boot count (wake-boot) stays.
wake_reset() {
  rm -f "${RUN_DIR}/wake-since" "${RUN_DIR}/wake-seen" "${RUN_DIR}/wake-count" \
    "${RUN_DIR}/wake-pending" "${RUN_DIR}/wake-slow" "${RUN_DIR}/wake-restore"
}

# usb_role_file — the OTG controller's role switch into USB_ROLE_FILE. The class
# device sits under its parent (fc000000.usb/usb_role/fc000000.usb-role-switch),
# so it is found from CERALIVE_TYPEC_OTG_DEV like the xHCI it controls.
usb_role_file() {
  local f
  USB_ROLE_FILE="${CERALIVE_TYPEC_USB_ROLE:-}"
  [[ -z "${USB_ROLE_FILE}" ]] || return 0
  for f in "${OTG_DEV}"/usb_role/*/role; do
    [[ -e "${f}" ]] || continue
    USB_ROLE_FILE="${f}"
    return 0
  done
  return 1
}

# partner_id — the identity of the current J11 attach: the partner's sysfs
# directory inode (a new partner object is a new directory), or empty.
partner_id() {
  stat -c %i -- "${PARTNER_DIR}" 2>/dev/null
}

# wake_still_ours <partner id> — the attach the wake began on is still there and
# Type-C still reads source/host. Read fresh right before every host write, so a
# newer Type-C decision is never overwritten.
wake_still_ours() {
  [[ -n "$1" && "$(partner_id)" == "$1" ]] || return 1
  [[ -r "${POWER_ROLE}" && "$(active_role "${POWER_ROLE}")" == source ]] || return 1
  [[ -r "${DATA_ROLE}" && "$(active_role "${DATA_ROLE}")" == host ]]
}

# rock_usb_role_wake — runs in the Rock recheck with back power present and a
# partner, under the policy lock. Type-C can settle J11 as source/host with VBUS
# on and the OTG controller in host role, yet the xHCI never sees the device:
# both its ports stay in RxDetect with no connect, for minutes or until reboot
# (ROCK 5B+, an LTE/5G modem on J11 at power-on, kernel 7.2). Writing the role
# switch to device and back to host restarts the controller, and the device
# enumerated about 5 s after each such toggle by hand. Type-C never sees this
# state, so no other step of this policy acts on it. (dwc3 skips its mode
# re-initialisation when asked for the role it already has, so the host request
# tcpm makes on attach cannot do the same.)
#
# The wake runs when Type-C reads source/host, the role switch reads host and
# nothing is enumerated under the OTG controller for CERALIVE_TYPEC_WAKE_SETTLE
# seconds from the first recheck that sees it (CERALIVE_TYPEC_WAKE_LOST_SETTLE
# once a device had enumerated and left, so a modem restarting on its own is not
# cut short). The first CERALIVE_TYPEC_WAKE_MAX wakes of an attach come
# CERALIVE_TYPEC_WAKE_SPACING apart, later ones CERALIVE_TYPEC_WAKE_SLOW_SPACING
# apart (a modem plugged into a C-to-A adapter already in J11 is no Type-C
# attach), all within CERALIVE_TYPEC_WAKE_BOOT_MAX per boot. An empty adapter or
# a charge-only partner costs those wakes and an info line; nothing loops. The
# role switch never touches VBUS or the Type-C state.
#
# dwc3 reads a role of none (tcpm on a detach) back as its default, device, and
# applies a role in a work item. So host is written only while the partner and
# source/host still hold, and its read-back is polled. A restore marker is
# written before the device write, so a wake killed in between, or a host write
# that does not take, is put back to host by a later tick.
rock_usb_role_wake() {
  local power=unreadable data=unreadable role=unreadable sw since=0 count=0 last=0 boot=0
  local settle what n="" spacing rid="" id accepted
  mono_now
  if j11_enumerated; then
    if [[ -r "${RUN_DIR}/wake-pending" ]]; then
      read -r n <"${RUN_DIR}/wake-pending"
      wake_log INFO "a USB device enumerated on ${PORT} after role wake ${n}"
    fi
    rm -f "${RUN_DIR}/wake-since" "${RUN_DIR}/wake-pending"
    [[ -e "${RUN_DIR}/wake-seen" ]] || : >"${RUN_DIR}/wake-seen" \
      || wake_log ERROR "cannot record the enumerated device"
    return 0
  fi
  [[ ! -r "${POWER_ROLE}" ]] || power="$(active_role "${POWER_ROLE}")"
  [[ ! -r "${DATA_ROLE}" ]] || data="$(active_role "${DATA_ROLE}")"
  if ! usb_role_file || [[ ! -r "${USB_ROLE_FILE}" ]]; then
    # The role file exists only where the kernel allows userspace control.
    if [[ "${power}" == source && "${data}" == host && ! -e "${RUN_DIR}/wake-noswitch" ]]; then
      wake_log INFO "${PORT} is source/host with no USB device, but ${OTG_DEV##*/} has no readable role switch — no role wake"
      : >"${RUN_DIR}/wake-noswitch" || wake_log ERROR "cannot record the missing role switch"
    fi
    return 0
  fi
  sw="${USB_ROLE_FILE%/role}" sw="${sw##*/}"
  role="$(active_role "${USB_ROLE_FILE}")"

  # A wake not confirmed back at host. A host read here is not proof: a device
  # request queued just before a kill may still be applied. So while the same
  # attach is there at source/host, write host and keep the marker until host
  # reads back. A new attach or another Type-C decision owns the role instead.
  if [[ -e "${RUN_DIR}/wake-restore" ]]; then
    read -r rid <"${RUN_DIR}/wake-restore" || rid=""
    if wake_still_ours "${rid}"; then
      if printf '%s\n' host >"${USB_ROLE_FILE}" 2>/dev/null && wait_role host &&
          wake_yield "${rid}"; then
        [[ "${role}" == host ]] || wake_log INFO "${sw} is host again"
        rm -f "${RUN_DIR}/wake-restore"
      fi
      return 0
    fi
    wake_hand_back "since the unfinished role wake"
    return 0
  fi

  if [[ "${power}" != source || "${data}" != host || "${role}" != host ]]; then
    # Not the state this wake is for: a sink or device attach, or a role the
    # Type-C driver is still changing.
    rm -f "${RUN_DIR}/wake-since"
    return 0
  fi
  if [[ ! -r "${RUN_DIR}/wake-since" ]]; then
    printf '%s\n' "${MONO_NOW}" >"${RUN_DIR}/wake-since" \
      || wake_log ERROR "cannot record when ${PORT} was first seen with no USB device"
    return 0
  fi
  read -r since <"${RUN_DIR}/wake-since"
  [[ "${since}" =~ ^[0-9]+$ ]] || { rm -f "${RUN_DIR}/wake-since"; return 0; }
  settle="${WAKE_SETTLE}" what="since the recheck first saw it"
  if [[ -e "${RUN_DIR}/wake-seen" ]]; then
    settle="${WAKE_LOST_SETTLE}" what="since its USB device left"
  fi
  (( MONO_NOW - since >= settle )) || return 0

  [[ ! -r "${RUN_DIR}/wake-count" ]] || read -r count last <"${RUN_DIR}/wake-count"
  [[ "${count}" =~ ^[0-9]+$ && "${last}" =~ ^[0-9]+$ ]] || { count=0; last=0; }
  [[ ! -r "${RUN_DIR}/wake-boot" ]] || read -r boot <"${RUN_DIR}/wake-boot"
  [[ "${boot}" =~ ^[0-9]+$ ]] || boot=0
  if (( boot >= WAKE_BOOT_MAX )); then
    if [[ ! -e "${RUN_DIR}/wake-spent" ]]; then
      wake_log INFO "role wake limit of ${WAKE_BOOT_MAX} per boot reached — none more this boot"
      : >"${RUN_DIR}/wake-spent" || wake_log ERROR "cannot record the spent role wakes"
    fi
    return 0
  fi
  spacing="${WAKE_SPACING}"
  if (( count >= WAKE_MAX )); then
    spacing="${WAKE_SLOW_SPACING}"
    if [[ ! -e "${RUN_DIR}/wake-slow" ]]; then
      wake_log INFO "${PORT} still has no USB device after ${count} role wake(s) — one every ${WAKE_SLOW_SPACING}s from now, up to ${WAKE_BOOT_MAX} per boot"
      : >"${RUN_DIR}/wake-slow" || wake_log ERROR "cannot record the slow role wakes"
    fi
  fi
  (( count == 0 || MONO_NOW - last >= spacing )) || return 0

  # Record before acting: a crash or kill mid-wake must neither earn another
  # wake nor leave J11 in device role.
  id="$(partner_id)"
  if [[ -z "${id}" ]] ||
      ! printf '%s %s\n' "$((count + 1))" "${MONO_NOW}" >"${RUN_DIR}/wake-count" ||
      ! printf '%s\n' "$((boot + 1))" >"${RUN_DIR}/wake-boot" ||
      ! printf '%s\n' "${id}" >"${RUN_DIR}/wake-restore"; then
    wake_log ERROR "cannot record the role wake — no role write"
    rm -f "${RUN_DIR}/wake-restore"
    return 0
  fi
  printf '%s\n' "$((count + 1))" >"${RUN_DIR}/wake-pending" \
    || wake_log ERROR "cannot record the pending role wake"
  wake_log INFO "${PORT} is source/host with a partner and no USB device $((MONO_NOW - since))s ${what}: role wake $((count + 1)) (${WAKE_MAX} fast, ${WAKE_BOOT_MAX} per boot), ${sw} device then host"
  if ! printf '%s\n' device >"${USB_ROLE_FILE}"; then
    wake_log WARNING "${sw} device write was rejected — role left at host"
    rm -f "${RUN_DIR}/wake-restore"
    return 0
  fi
  sleep "${WAKE_GAP}"
  # A detach during the gap reads like our own device write (dwc3 reads tcpm's
  # none back as device), so judge the attach and the Type-C roles, fresh,
  # right before each host write.
  if ! wake_still_ours "${id}"; then
    power=unreadable data=unreadable
    [[ ! -r "${POWER_ROLE}" ]] || power="$(active_role "${POWER_ROLE}")"
    [[ ! -r "${DATA_ROLE}" ]] || data="$(active_role "${DATA_ROLE}")"
    wake_log WARNING "${PORT} changed during the device step (partner $([[ "$(partner_id)" == "${id}" ]] && echo same || echo new or gone), power_role=${power}, data_role=${data}, ${sw}=$(active_role "${USB_ROLE_FILE}")) — left to the Type-C driver"
    rm -f "${RUN_DIR}/wake-restore"
    return 0
  fi
  # Only an accepted host write counts: after two refusals a host read-back is
  # the role from before a device request that may still be queued.
  accepted=1
  if ! printf '%s\n' host >"${USB_ROLE_FILE}"; then
    sleep 1
    if ! wake_still_ours "${id}"; then
      wake_log WARNING "${PORT} changed before the host retry — left to the Type-C driver"
      rm -f "${RUN_DIR}/wake-restore"
      return 0
    fi
    printf '%s\n' host >"${USB_ROLE_FILE}" || accepted=0
  fi
  if (( ! accepted )); then
    wake_log ERROR "${sw} refused host twice — J11 may stay in device role until a later tick restores it"
  elif ! wait_role host; then
    wake_log ERROR "${sw} reads '$(active_role "${USB_ROLE_FILE}")' ${WAKE_READBACK}s after the host write — J11 has no USB host until a later tick restores it"
  elif wake_yield "${id}"; then
    rm -f "${RUN_DIR}/wake-restore"
  fi
  return 0
}

# wake_yield <partner id> — after an accepted host write. Userspace cannot take
# tcpm's lock, and tcpm requests a new role (a data-role swap, a detach) before
# it publishes data_role, so a host write can land after that request. Give it
# CERALIVE_TYPEC_WAKE_YIELD seconds and read Type-C fresh; if it no longer reads
# this attach at source/host, hand the role back. False when it handed back.
wake_yield() {
  sleep "${WAKE_YIELD}"
  ! wake_still_ours "$1" || return 0
  wake_hand_back "right after the host write"
  return 1
}

# wake_hand_back <when> — the attach a wake began on is gone or no longer reads
# source/host. With a partner, set the role to what Type-C reads now: device
# after a data-role swap (host needs no write). With no partner, write nothing:
# tcpm sets host on an attach before it registers the partner, so writing none
# here could strand a replug in progress, and after a real detach tcpm sets the
# role itself. Drops the restore marker either way.
wake_hand_back() {
  local data=unreadable done="nothing written"
  if [[ -e "${PARTNER_DIR}" ]]; then
    [[ ! -r "${DATA_ROLE}" ]] || data="$(active_role "${DATA_ROLE}")"
    if [[ "${data}" == device ]]; then
      if printf '%s\n' device >"${USB_ROLE_FILE}"; then
        done="role set to device"
      else
        wake_log ERROR "${USB_ROLE_FILE%/role} refused device after a data-role swap"
      fi
    fi
  fi
  wake_log WARNING "${PORT} changed ${1} — ${done}, left to the Type-C driver"
  rm -f "${RUN_DIR}/wake-restore"
}

# wait_role <role> — poll the role switch until it reads <role>, up to
# CERALIVE_TYPEC_WAKE_READBACK seconds.
wait_role() {
  local deadline
  mono_now
  deadline=$((MONO_NOW + WAKE_READBACK))
  while :; do
    [[ "$(active_role "${USB_ROLE_FILE}")" != "$1" ]] || return 0
    mono_now
    (( MONO_NOW < deadline )) || return 1
    sleep "${WAKE_POLL}"
  done
}

rock_back_power_correction() {
  local decision previous="" retry deadline
  local original_port_type header key="" rstate reset=""
  local blind=0 tries=0 last=0 irq seen="" restore_failed=0 failures=0
  retry="${CERALIVE_TYPEC_ADC_RETRY:-15}"
  [[ "${MODE}" != recheck ]] || retry=0
  [[ "${retry}" =~ ^[0-9]+$ ]] || die "CERALIVE_TYPEC_ADC_RETRY must be an unsigned integer"

  # A detached partner starts a new attach with role wakes of its own.
  [[ -e "$PARTNER_DIR" ]] || wake_reset

  # Restoring dual on a connected port does not reset it. Do this before
  # taking ADC samples, even if the interrupted cycle brought up a host.
  if [[ -e "$RUN_DIR/restore" ]]; then
    case "$(active_role "$PORT_DIR/port_type")" in
      dual|sink) rm -f "$RUN_DIR/restore" ;;
      source)
        if printf '%s\n' dual 2>/dev/null >"$PORT_DIR/port_type"; then
          rm -f "$RUN_DIR/restore"
          log "INFO: restored Rock dual role after incomplete correction"
          if [[ "$MODE" != recheck ]]; then return 0; fi
        else
          log "ERROR: Rock dual recovery write failed"
        fi
        return 1 ;;
      *) return 1 ;;
    esac
  fi
  mono_now
  deadline=$((MONO_NOW + retry))
  while :; do
    decision="$(rock_power)"
    mono_now
    [[ "${decision}" == unknown ]] && (( MONO_NOW < deadline )) || break
    sleep 1
  done
  [[ ! -r "${RUN_DIR}/state" ]] || previous="$(cat "${RUN_DIR}/state")"
  if [[ "${previous}" != "${decision}" ]]; then
    log "INFO: Rock back power=${decision}"
  fi
  printf '%s\n' "${decision}" >"${RUN_DIR}/state" || log "ERROR: cannot record Rock back-power state"
  back_power="$decision"
  observe_partner initial
  if [[ "$decision" != present ]]; then
    [[ "$MODE" != recheck ]] || return 1
    return 0
  fi

  # No port means nothing to write. At boot the driver may simply not have
  # registered it yet (its port-add event runs the policy again), so the boot run
  # only notes that. The recheck says so once per change instead of failing the
  # preference write on every tick (e.g. after a failed rebind).
  if [[ ! -d "${PORT_DIR}" ]]; then
    if [[ "${MODE}" != recheck ]]; then
      log "INFO: ${PORT} not registered yet — no connector writes"
    elif [[ ! -e "${RUN_DIR}/port-absent" ]]; then
      log "INFO: ${PORT} is absent — no connector writes until it returns"
      : >"${RUN_DIR}/port-absent" \
        || log "ERROR: cannot record the absent ${PORT}"
    fi
    return 0
  fi
  if [[ -e "${RUN_DIR}/port-absent" ]]; then
    rm -f "${RUN_DIR}/port-absent"
    log "INFO: ${PORT} is present again"
  fi

  # Set Try.SRC before the no-partner exit, so the next attach needs no reset.
  if [[ ! -r "${PORT_DIR}/preferred_role" ]]; then
    rock_warning preference "ERROR: cannot set Rock source preference"
    return 0
  fi
  if [[ "$(active_role "${PORT_DIR}/preferred_role")" != source ]]; then
    if [[ "$(rock_power)" != present ]]; then
      back_power=unknown
      [[ "$MODE" != recheck ]] || return 1
      return 0
    fi
    if ! printf '%s\n' source 2>/dev/null >"${PORT_DIR}/preferred_role"; then
      rock_warning preference "ERROR: cannot set Rock source preference"
      return 0
    fi
    log "INFO: Rock back power present: set preferred_role=source"
  fi
  observe_partner
  irq="$(rock_irq_count)"
  if [[ -e "${PARTNER_DIR}" ]]; then
    # A partner seen after this boot's rebind arms one more rebind for when it
    # leaves (rock_reprobe_rearm). Only outcomes that left a working controller
    # qualify; skipped and failed rebinds never re-arm.
    rm -f "${RUN_DIR}/detached"
    note_partner_since_early
    if [[ ! -e "${RUN_DIR}/partner-seen" && -r "${RUN_DIR}/reprobe" ]]; then
      read -r rstate _ <"${RUN_DIR}/reprobe"
      case "${rstate}" in
        recovered | no-partner | port-missing)
          : >"${RUN_DIR}/partner-seen" || log "ERROR: cannot record the partner for the rebind re-arm"
          ;;
      esac
    fi
    rm -f "${RUN_DIR}/cycles-deferred"
    # An observed partner ends blind boot probing. Its own traffic is not
    # evidence of a later stalled attach.
    if [[ "$irq" =~ ^[0-9]+$ ]]; then
      printf '%s\n' "$irq" >"${RUN_DIR}/irq" || return 0
    fi
    # Host with a partner but nothing on the bus: only the recheck wakes it.
    [[ "${MODE}" != recheck ]] || rock_usb_role_wake
    [[ ! -e "${RUN_DIR}/failed" ]] || return 0
  else
    # A camera that advertises Rp but never drives VBUS leaves tcpm waiting in
    # SNK_DEBOUNCED and no partner is ever created. Only the ten-second recheck
    # (coldplug has settled by then) looks for it, a bounded number of times.
    [[ "${MODE}" == recheck ]] || return 0
    [[ ! -r "${RUN_DIR}/nopartner" ]] || read -r tries last <"${RUN_DIR}/nopartner"
    [[ "${tries}" =~ ^[0-9]+$ && "${last}" =~ ^[0-9]+$ ]] || { tries=0; last=0; }
    [[ ! -r "${RUN_DIR}/last-reset" ]] || read -r reset <"${RUN_DIR}/last-reset"
    [[ ! "${reset}" =~ ^[0-9]+$ ]] || (( reset <= last || reset > now )) || last="${reset}"
    if rock_reprobe_rearm "${last}" "${now}"; then
      rock_irq_rebase
      return 0
    fi
    # The early rebind goes first, the late one after the cycles. A deferral, a
    # skip that touched nothing or a rebind already spent lets this tick go on.
    if rock_late_reprobe_due; then
      rock_fusb302_reprobe "${last}" "${now}"
    else
      rock_fusb302_reprobe "${last}" "${now}" early
    fi
    case $? in
      2 | 3) ;;
      *)
        rock_irq_rebase
        return 0
        ;;
    esac
    (( NOPARTNER_MAX > 0 )) || return 0
    if [[ -e "${RUN_DIR}/irq" ]] || (( tries >= NOPARTNER_MAX )); then
      # Leave new activity pending through the cooldown. Never refill just
      # because time passed: even an empty port interrupts during our reset.
      [[ "$irq" =~ ^[0-9]+$ ]] || return 0
      if [[ ! -e "${RUN_DIR}/irq" ]]; then
        printf '%s\n' "$irq" >"${RUN_DIR}/irq"
        return 0
      fi
      read -r seen <"${RUN_DIR}/irq" || return 0
      [[ "$seen" =~ ^[0-9]+$ ]] || return 0
      rock_irq_decreased "$irq" "$seen" && return 0
      (( irq > seen )) || return 0
    fi
    (( tries == 0 || now - last >= NOPARTNER_SPACING )) || return 0
    if (( tries >= NOPARTNER_MAX )); then
      (( now - last >= 60 )) || return 0
      # Stay exhausted: one new edge buys one cycle, not a fresh burst.
      tries=$((NOPARTNER_MAX - 1))
    fi
    blind=1
  fi
  if (( blind == 0 )); then
    mono_now
    deadline=$((MONO_NOW + WAIT_SECONDS))
    while [[ ! -r "${POWER_ROLE}" ]]; do
      mono_now
      (( MONO_NOW < deadline )) || return 0
      sleep "${POLL_INTERVAL}"
    done
    [[ -e "${PARTNER_DIR}" && "$(active_role "${POWER_ROLE}")" == sink ]] || return 0
    observe_partner
    header="$(pd_header)"
    key="$header"
    if [[ "$header" == unknown ]]; then key="$partner"; fi
    failures="$(attached_budget "$key")" || return 0
  else
    header=unknown
  fi
  original_port_type="$(active_role "${PORT_DIR}/port_type")"
  case "${original_port_type}" in
    dual | sink | source) ;;
    *)
      log "ERROR: cannot record Rock port_type before correction — no port_type write"
      return 0
      ;;
  esac
  # The mic took 251 ms from host startup to enumeration. Require a quiet
  # half second before spending a try; a new IRQ stays pending for next tick.
  if ! rock_quiet "$irq" powered; then
    if (( blind )) && [[ ! -e "${RUN_DIR}/cycles-deferred" ]]; then
      printf '%s\n' "$now" >"${RUN_DIR}/cycles-deferred" || log "ERROR: cannot record the deferred Rock cycle"
    fi
    if [[ "$MODE" != recheck ]]; then
      observe_partner
      defer_host "correction guard busy"
    fi
    return 1
  fi
  rock_clock || return 1
  # Reserve only the rollback obligation before the final checks. No IRQ,
  # attempt or cooldown is spent if the last power/USB sample vetoes source.
  : >"$RUN_DIR/restore" || { log "ERROR: cannot record Rock restoration"; return 1; }
  if [[ "$(rock_power)" != present || "$(generation)" != "$partner" ||
        "$(rock_irq_count)" != "$irq" ]] || ! rock_usb_idle; then
    rm -f "$RUN_DIR/restore"
    if [[ "$MODE" != recheck ]]; then
      observe_partner
      defer_host "final correction guard changed"
    fi
    return 1
  fi
  if (( blind )); then
    [[ ! -e "${PARTNER_DIR}" ]] || return 0
    if ! mkdir -p "${RUN_DIR}" || ! printf '%s %s\n' "$((tries + 1))" "${now}" >"${RUN_DIR}/nopartner"; then
      log "ERROR: cannot record Rock no-partner try — no port_type write"
      return 0
    fi
  else
    [[ -n "$partner" && "$(generation)" == "$partner" &&
       "$(active_role "$POWER_ROLE")" == sink ]] || return 1
    # Reserve before source so rejection and interruption count too.
    if ! printf '%s %s %s\n' "$now" "$((failures + 1))" "$key" >"$RUN_DIR/corrected"; then
      log "ERROR: cannot record Rock correction marker — no port_type write"
      return 1
    fi
  fi
  rm -f "${RUN_DIR}/cycles-deferred"
  if (( blind )); then
    # Consume a late edge only once USB, settlement and marker checks pass.
    if [[ -n "$seen" ]]; then
      printf '%s\n' "$irq" >"${RUN_DIR}/irq" || return 0
    fi
    log "INFO: Rock back power present, no partner seen: cycling port_type=source then dual (try $((tries + 1))/${NOPARTNER_MAX})"
  else
    log "INFO: Rock back power present: cycling port_type=source then dual"
  fi
  if ! printf '%s\n' source 2>/dev/null >"${PORT_DIR}/port_type"; then
    rm -f "$RUN_DIR/restore"
    log "ERROR: Rock port_type=source write was rejected"
    record_failure
    return 0
  fi
  # Stay inside TCPM's reset hold. Do not insert an ADC wait here.
  if ! printf '%s\n' dual 2>/dev/null >"${PORT_DIR}/port_type"; then
    log "ERROR: Rock port_type=dual write was rejected — retrying restoration"
    if ! printf '%s\n' dual 2>/dev/null >"${PORT_DIR}/port_type"; then
      log "ERROR: Rock port_type=dual retry was rejected — restoring recorded port_type=${original_port_type}"
      if ! printf '%s\n' "${original_port_type}" 2>/dev/null >"${PORT_DIR}/port_type"; then
        log "ERROR: Rock port_type=${original_port_type} restoration was rejected — interface rejected every restoration"
      elif [[ "$original_port_type" != source ]]; then
        rm -f "$RUN_DIR/restore"
      fi
      record_failure
      restore_failed=1
    fi
  fi
  if (( ! restore_failed )); then rm -f "$RUN_DIR/restore"; fi
  record_reset

  if [[ -e "${RUN_DIR}/irq" ]] || (( tries + 1 >= NOPARTNER_MAX )); then
    # Let the controller restart toggling, then listen again even during
    # the remaining settlement wait.
    sleep 0.5
    irq="$(rock_irq_count)"
    if [[ "$irq" =~ ^[0-9]+$ ]]; then
      printf '%s\n' "$irq" >"${RUN_DIR}/irq" || log "ERROR: cannot record Rock IRQ"
    fi
  fi
  (( restore_failed == 0 )) || return 1

  rock_settle "$header" "$key" "$original_port_type"
}

# Check the board before creating state or opening a lock: non-Rock runs retain
# the original behavior, including when the state directory is unwritable.
compat="${CERALIVE_TYPEC_DT_ROOT:-/proc/device-tree}/compatible"
if [[ -r "${compat}" ]] && tr '\0' '\n' <"${compat}" | grep -Fxq 'radxa,rock-5b-plus'; then
  rock=1
  if ! mkdir -p "${RUN_DIR}"; then
    log "ERROR: cannot create Rock Type-C run directory"
    exit 0
  elif { exec {rock_lock}>"${RUN_DIR}/lock"; } 2>/dev/null; then
    if flock -w 20 "${rock_lock}"; then
      rock_clock || exit 0
      # A recorded restoration fault must not reach DR_SWAP or fail media startup.
      rock_back_power_correction || exit 0
    elif [[ "${MODE}" == recheck ]]; then
      log "INFO: Rock correction lock timed out — next tick will recheck"
      exit 0
    else
      log "ERROR: Rock correction lock timed out"
      if rock_clock && partner="$(generation)"; then
        printf '%s %s\n' "$partner" "$((now + 60))" >"$RUN_DIR/queued.$$" &&
          mv -fT "$RUN_DIR/queued.$$" "$RUN_DIR/queued" ||
          log "ERROR: cannot queue Rock host request"
      fi
      exit 0
    fi
    # Keep the descriptor open through both host requests, until process exit.
  else
    log "ERROR: cannot open Rock Type-C lock"
    exit 0
  fi
fi
if (( rock )) && [[ "$MODE" != recheck ]]; then observe_partner; fi
if (( rock_settled_source )); then
  rm -f "$RUN_DIR/request"
  exit 0
fi
[[ "$MODE" != recheck || "$pending" == 1 ]] || exit 0

if [[ ! -d "${CLASS_DIR}" ]]; then
  log "no Type-C connector class at ${CLASS_DIR} — nothing to inspect"
  exit 0
fi

# A port-add event without a partner is not an attachment. Returning immediately
# avoids imposing the settle deadline on ordinary boot while the partner-add rule
# and the enabled boot service still cover live attach and coldplug respectively.
if [[ ! -e "${PARTNER_DIR}" ]]; then
  log "${PORT} has no attached partner — no action"
  exit 0
fi

# Share the post-cycle deadline rather than adding a third settle budget.
mono_now
deadline="${rock_settle_deadline:-$((MONO_NOW + WAIT_SECONDS))}"
while :; do
  if [[ -r "${POWER_ROLE}" && -r "${DATA_ROLE}" ]]; then
    power="$(active_role "${POWER_ROLE}")"
    data="$(active_role "${DATA_ROLE}")"
    if (( rock )); then
      [[ "$power" =~ ^(sink|source)$ && "$data" =~ ^(host|device)$ ]] ||
        defer_host "role read incomplete"
    fi

    if [[ "${power}" != "sink" || "${data}" != "device" ]]; then
      if (( rock )); then rm -f "$RUN_DIR/request"; fi
      log "${PORT} settled as power_role=${power:-unknown} data_role=${data:-unknown} — no data-role swap needed"
      exit 0
    fi

    break
  fi

  mono_now
  if (( MONO_NOW >= deadline )); then
    log "${PORT} role attributes did not settle within ${WAIT_SECONDS}s — no action"
    exit 0
  fi
  sleep "${POLL_INTERVAL}"
done

request_host() {
  printf '%s\n' host >"${DATA_ROLE_WRITE}"
}

if (( rock )); then
  if ! rock_quiet "$(rock_irq_count)"; then
    if [[ "$MODE" == recheck || "$back_power" == present ]]; then
      defer_host "controller busy"
    fi
    # No timer host writes on front or uncertain power.
    log "INFO: deferring Rock host request for one more quiet check"
    rock_quiet "$(rock_irq_count)" || defer_host "controller still busy"
  fi
  if [[ "$MODE" != recheck ]]; then observe_partner; fi
fi
for attempt in 1 2; do
  if (( rock )); then
    rock_clock && (( now <= expires )) || defer_host "request expired"
    [[ "$MODE" != recheck || "$(rock_power)" == present ]] || defer_host "rear power uncertain"
    [[ -n "$partner" && "$(generation)" == "$partner" &&
       "$(active_role "$POWER_ROLE")" == sink && "$(active_role "$DATA_ROLE")" == device ]] &&
      rock_usb_idle || defer_host "partner, roles or USB changed"
    if (( attempt == 1 )); then rm -f "$RUN_DIR/request" || exit 0; fi
  fi
  log "DR_SWAP attempt ${attempt}/2: requesting ${PORT} data_role=host"
  if (( rock )); then
    if ! request_host 2>/dev/null; then
      rock_warning "swap-$attempt" "WARNING: DR_SWAP attempt ${attempt}/2 write was rejected"
      continue
    fi
  elif ! request_host; then
    log "WARNING: DR_SWAP attempt ${attempt}/2 write was rejected"
    continue
  fi

  data="$(active_role "${DATA_ROLE}")"
  if [[ "${data}" == "host" ]]; then
    log "DR_SWAP attempt ${attempt}/2 succeeded: ${PORT} data_role=host"
    exit 0
  fi
  log "WARNING: DR_SWAP attempt ${attempt}/2 readback is '${data:-unknown}', expected 'host'"
done

# A partner that cannot swap (a plain charger has no data role) is a clean stop,
# not a unit failure: the port is left unchanged and the journal keeps the warning.
failure="WARNING: DR_SWAP failed after 2 attempts; leaving ${PORT} dual-role policy unchanged"
if (( rock )); then rock_warning swap "$failure"; else log "$failure"; fi
exit 0
