#!/bin/bash
#
# ceralive-ingest-alias: keep a publisher's saved ingest address working.
#
# A camera or encoder on the device hotspot often has an ingest URL saved that
# points somewhere else, for example rtmp://172.20.10.1:1935/live/<key> from the
# time a phone was the receiver. This helper makes that saved URL land in the
# device's own ingest gateway without touching the publisher:
#
#   1. ADDRESS AND PORT. The publisher has its lease from the device, so the
#      device is its default gateway and traffic for the saved address already
#      arrives here. A destination NAT rule in the prerouting hook, matched on
#      the client-zone interface, hands it to the gateway's own listener.
#      The saved address is NEVER added as a local address: the device may use
#      that very phone as an uplink, and a local address would capture the
#      device's own traffic to the phone's gateway. Prerouting only sees packets
#      that ARRIVE, so the device's own traffic is not matched at all.
#   2. PATH. The gateway only takes a publish at `publish/live`, the one path
#      cerastream reads. The saved path becomes a second, publish-only name:
#      MediaMTX accepts it and starts `ceralive-ingest-alias relay`, which copies
#      the stream unchanged into `publish/live` over the gateway's loopback SRT
#      side. There is still exactly one input slot.
#
# CeraUI is the DECIDER and this script is the CARRIER, the same split as
# ceralive-share.service. CeraUI writes the desired state to ALIAS_CONF and
# starts, reloads or stops ceralive-ingest-alias.service. The gateway config and
# the ruleset are rendered HERE because both are image facts: the pinned MediaMTX
# version, its config layout, the relay tool and the kernel's NAT objects.
#
# DESIRED STATE (ALIAS_CONF), one record per line, `#` comments allowed:
#
#   zone <ifname> <device-ipv4-on-that-interface>
#   endpoint <rtmp|srt> <saved-ipv4> <saved-port> <path>
#
# A saved path of `publish/live` is allowed and means "address and port only".
#
# Every field is validated below. One invalid line rejects the whole file: the
# alias is withdrawn and the command fails, so a half-understood state is never
# applied. No zone or no endpoint means "nothing to do" and is a clean success.
#
# SUBCOMMANDS
#   apply           validate, render, check and load the ruleset; refresh the
#                   gateway config (MediaMTX reloads it without dropping a feed
#                   that is already running)
#   render-gateway  refresh only the gateway config; the gateway unit's
#                   ExecStartPre. Never fails on a bad ALIAS_CONF: it falls back
#                   to the plain gateway config, because the regular ingest must
#                   come up whatever state the alias is in. A state `apply`
#                   would refuse is ignored here too
#   teardown        delete the table, restore the plain gateway config
#   relay           the MediaMTX runOnReady hook (reads MTX_PATH)
#
# SHELL PROFILE: device-daemon (docs/shell-profiles.md): `set -uo pipefail`, NO
# `-e`, self-contained log/die. No `cmd | grep -q` anywhere: every read goes
# through a command substitution and is matched with `case` / `[[ ]]`.
#
# Test seams (production uses every default):
#   CERALIVE_INGEST_ALIAS_CONF           desired state   (/run/ceralive/ingest-alias.conf)
#   CERALIVE_INGEST_ALIAS_RULESET        rendered rules  (/run/ceralive/ingest-alias.nft)
#   CERALIVE_INGEST_ALIAS_GATEWAY_BASE   plain config    (/etc/mediamtx.yml)
#   CERALIVE_INGEST_ALIAS_GATEWAY_CONFIG rendered config (/run/ceralive-rtmp-gateway/mediamtx.yml)
#   CERALIVE_INGEST_ALIAS_STAGE          root-only staging directory (/run/ceralive)
#   CERALIVE_INGEST_ALIAS_SELF           hook path written into the config
#   CERALIVE_INGEST_ALIAS_NFT / _IP / _GST  binaries

set -uo pipefail

ALIAS_CONF="${CERALIVE_INGEST_ALIAS_CONF:-/run/ceralive/ingest-alias.conf}"
ALIAS_RULESET="${CERALIVE_INGEST_ALIAS_RULESET:-/run/ceralive/ingest-alias.nft}"
GATEWAY_BASE="${CERALIVE_INGEST_ALIAS_GATEWAY_BASE:-/etc/mediamtx.yml}"
GATEWAY_CONFIG="${CERALIVE_INGEST_ALIAS_GATEWAY_CONFIG:-/run/ceralive-rtmp-gateway/mediamtx.yml}"
STAGE_DIR="${CERALIVE_INGEST_ALIAS_STAGE:-/run/ceralive}"
SELF_PATH="${CERALIVE_INGEST_ALIAS_SELF:-/usr/local/sbin/ceralive-ingest-alias}"
NFT_BIN="${CERALIVE_INGEST_ALIAS_NFT:-/usr/sbin/nft}"
IP_BIN="${CERALIVE_INGEST_ALIAS_IP:-ip}"
GST_BIN="${CERALIVE_INGEST_ALIAS_GST:-gst-launch-1.0}"

# The table is `ip`, not `inet`: a saved address is an IPv4 literal and the rule
# rewrites an IPv4 destination. Disjoint from `inet ceralive_ingest_fw` and
# `inet ceralive_share`; this script never touches any other table.
ALIAS_TABLE_FAMILY="ip"
ALIAS_TABLE_NAME="ceralive_ingest_alias"

# The gateway's own listeners and its one contract path (mediamtx.yml).
GATEWAY_RTMP_PORT=1935
GATEWAY_SRT_PORT=4001
GATEWAY_PATH="publish/live"

# SRT latency the relay asks for on its two loopback connections, in
# milliseconds. The GStreamer elements default to 125 ms. Measured on a Rock
# 5B+: about 400 ms from the saved path to the contract path at the default,
# about 270 ms at 20, and no further gain at 0 (docs/ingest-alias.md).
#
# SRT settles on the larger of both ends' values and the gateway keeps its own
# (120 ms), so the SRT buffers on these two connections stay about as they
# were, loss recovery included. What gets shorter is the relay's own share.
RELAY_SRT_LATENCY_MS=20

# The two places the plain gateway config lets this script add to. They are
# ordinary YAML comments there, so the plain file works unchanged without us.
MARK_PERMISSIONS="# @ceralive-ingest-alias:permissions@"
MARK_PATHS="# @ceralive-ingest-alias:paths@"

# CLIENT_FLOW ownership bits of CeraUI's uplink sharing (uplink-steering
# contracts.ts, UNOWNED_MARK_MASK). Sharing marks every new client flow with the
# uplink it picked and later deletes conntrack entries by that mark when an
# uplink drops out. A redirected publish is not an internet flow: its entry
# carries the address rewrite, and losing it mid-stream would break the
# publisher's connection. Keeping only the unowned low byte takes the flow out
# of that bookkeeping. Sharing marks in the mangle hook and does so again for
# every packet of a flow that has no reply yet, so the bits are cleared for
# every packet, in a chain right after the rewrite, not once in the NAT rule
# (which only ever sees a flow's first packet). Only flows this table rewrote
# are touched; see render_matches.
UNOWNED_MARK_MASK="0x000000ff"

MAX_ZONES=4
MAX_ENDPOINTS=4

log() { printf 'ceralive-ingest-alias: %s\n' "$*"; }
warn() { printf 'ceralive-ingest-alias: %s\n' "$*" >&2; }
die() { warn "$*"; exit 1; }

# --- validation -------------------------------------------------------------

# The interface classes the ingest firewall drops (ingest-firewall.nft). A zone
# on one of them would redirect into a listener its own packets cannot reach.
is_wan_class() {
  case "$1" in
    usb*|enx*|ww*|ppp*) return 0 ;;
  esac
  return 1
}

valid_ifname() {
  [[ "$1" =~ ^[A-Za-z0-9_.][A-Za-z0-9_.-]{0,14}$ ]] || return 1
  [[ "$1" != "lo" ]] || return 1
  is_wan_class "$1" && return 1
  return 0
}

# Dotted quad, no leading zeros, a unicast address a host can have.
valid_ipv4() {
  local octet
  [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  for octet in "${BASH_REMATCH[@]:1}"; do
    [[ "${octet}" == "0" || "${octet}" != 0* ]] || return 1
    [[ "${octet}" -le 255 ]] || return 1
  done
  [[ "${BASH_REMATCH[1]}" -ge 1 && "${BASH_REMATCH[1]}" -le 223 ]] || return 1
  [[ "${BASH_REMATCH[1]}" -ne 127 ]] || return 1
  return 0
}

valid_port() {
  [[ "$1" =~ ^[1-9][0-9]{0,4}$ ]] || return 1
  [[ "$1" -le 65535 ]] || return 1
  return 0
}

# A MediaMTX path name: slash-separated segments of a conservative character
# set. No leading `~` (that would be a MediaMTX regular-expression path), no
# quote, colon or whitespace, so the value is safe inside single-quoted YAML, an
# nft comment-free rule and an SRT stream id alike. No `.` or `..` segment:
# MediaMTX refuses a config that names one and exits, which would take the
# regular ingest down with it.
valid_path() {
  local segment
  local -a segments
  [[ "${#1}" -le 128 ]] || return 1
  [[ "$1" =~ ^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*$ ]] || return 1
  IFS=/ read -r -a segments <<<"$1"
  for segment in "${segments[@]}"; do
    [[ "${segment}" != "." && "${segment}" != ".." ]] || return 1
  done
  return 0
}

# --- desired state ----------------------------------------------------------

ZONE_IFNAMES=()
ZONE_ADDRS=()
EP_PROTOS=()
EP_ADDRS=()
EP_PORTS=()
EP_PATHS=()
ALIAS_PATHS=()
PARSE_ERROR=""

# parse_conf: fill the arrays above. Returns 1 with PARSE_ERROR set on the
# first invalid line; a missing file is an empty desired state.
parse_conf() {
  ZONE_IFNAMES=(); ZONE_ADDRS=()
  EP_PROTOS=(); EP_ADDRS=(); EP_PORTS=(); EP_PATHS=(); ALIAS_PATHS=()
  PARSE_ERROR=""
  [[ -f "${ALIAS_CONF}" ]] || return 0

  local line lineno=0 kind a b c d extra index known path
  while IFS= read -r line || [[ -n "${line}" ]]; do
    lineno=$((lineno + 1))
    line="${line%%#*}"
    [[ "${line}" =~ [^[:space:]] ]] || continue
    kind="" a="" b="" c="" d="" extra=""
    read -r kind a b c d extra <<<"${line}"
    if [[ -n "${extra}" ]]; then
      PARSE_ERROR="line ${lineno}: too many fields"; return 1
    fi
    case "${kind}" in
      zone)
        [[ -n "${b}" && -z "${c}" ]] || { PARSE_ERROR="line ${lineno}: zone takes an interface and an address"; return 1; }
        valid_ifname "${a}" || { PARSE_ERROR="line ${lineno}: interface not usable as a client zone"; return 1; }
        valid_ipv4 "${b}" || { PARSE_ERROR="line ${lineno}: zone address is not a unicast IPv4 address"; return 1; }
        for known in "${ZONE_IFNAMES[@]+"${ZONE_IFNAMES[@]}"}"; do
          [[ "${known}" != "${a}" ]] || { PARSE_ERROR="line ${lineno}: zone named twice"; return 1; }
        done
        ZONE_IFNAMES+=("${a}"); ZONE_ADDRS+=("${b}")
        ;;
      endpoint)
        [[ -n "${d}" ]] || { PARSE_ERROR="line ${lineno}: endpoint takes a protocol, an address, a port and a path"; return 1; }
        [[ "${a}" == "rtmp" || "${a}" == "srt" ]] || { PARSE_ERROR="line ${lineno}: protocol is not rtmp or srt"; return 1; }
        valid_ipv4 "${b}" || { PARSE_ERROR="line ${lineno}: saved address is not a unicast IPv4 address"; return 1; }
        valid_port "${c}" || { PARSE_ERROR="line ${lineno}: saved port is not a port"; return 1; }
        valid_path "${d}" || { PARSE_ERROR="line ${lineno}: saved path is not usable"; return 1; }
        for index in "${!EP_PROTOS[@]}"; do
          if [[ "${EP_PROTOS[index]}" == "${a}" && "${EP_ADDRS[index]}" == "${b}" && "${EP_PORTS[index]}" == "${c}" && "${EP_PATHS[index]}" == "${d}" ]]; then
            PARSE_ERROR="line ${lineno}: endpoint named twice"; return 1
          fi
        done
        EP_PROTOS+=("${a}"); EP_ADDRS+=("${b}"); EP_PORTS+=("${c}"); EP_PATHS+=("${d}")
        # A saved URL that already ends in the contract path needs the address
        # rewrite only; the gateway takes it as it is.
        known=0
        [[ "${d}" != "${GATEWAY_PATH}" ]] || known=1
        for path in "${ALIAS_PATHS[@]+"${ALIAS_PATHS[@]}"}"; do
          [[ "${path}" != "${d}" ]] || known=1
        done
        [[ "${known}" -eq 1 ]] || ALIAS_PATHS+=("${d}")
        ;;
      *)
        PARSE_ERROR="line ${lineno}: unknown record"; return 1
        ;;
    esac
  done <"${ALIAS_CONF}"

  [[ "${#ZONE_IFNAMES[@]}" -le "${MAX_ZONES}" ]] || { PARSE_ERROR="more than ${MAX_ZONES} zones"; return 1; }
  [[ "${#EP_PROTOS[@]}" -le "${MAX_ENDPOINTS}" ]] || { PARSE_ERROR="more than ${MAX_ENDPOINTS} endpoints"; return 1; }
  return 0
}

alias_wanted() {
  [[ "${#ZONE_IFNAMES[@]}" -gt 0 && "${#EP_PROTOS[@]}" -gt 0 ]]
}

# Whether the gateway config needs additions at all: only for a saved path
# other than the contract path.
paths_wanted() {
  alias_wanted && [[ "${#ALIAS_PATHS[@]}" -gt 0 ]]
}

# --- ruleset ----------------------------------------------------------------

# render_matches <prerouting|unowned>: one chain with one rule per zone and
# distinct saved address, port and transport. The NAT chain matches the packet
# as the publisher sent it and is the rewrite. The filter chain runs right
# after it and matches by the connection: only a flow this table rewrote
# (`ct status dnat`), by the destination it had before the rewrite. A flow to
# the same address and port that was already being forwarded when the alias
# came up was never rewritten, so it keeps its mark and its uplink.
render_matches() {
  local chain="$1" zi ei proto l4 target seen prior
  printf '\tchain %s {\n' "${chain}"
  if [[ "${chain}" == "unowned" ]]; then
    printf '\t\ttype filter hook prerouting priority dstnat + 1; policy accept;\n'
  else
    printf '\t\ttype nat hook prerouting priority dstnat; policy accept;\n'
  fi
  for zi in "${!ZONE_IFNAMES[@]}"; do
    for ei in "${!EP_PROTOS[@]}"; do
      proto="${EP_PROTOS[ei]}"
      # Two saved paths behind one address, port and transport share one rule.
      seen=0
      for ((prior = 0; prior < ei; prior++)); do
        if [[ "${EP_PROTOS[prior]}" == "${proto}" && "${EP_ADDRS[prior]}" == "${EP_ADDRS[ei]}" && "${EP_PORTS[prior]}" == "${EP_PORTS[ei]}" ]]; then
          seen=1
        fi
      done
      [[ "${seen}" -eq 0 ]] || continue
      if [[ "${proto}" == "rtmp" ]]; then
        l4="tcp"; target="${GATEWAY_RTMP_PORT}"
      else
        l4="udp"; target="${GATEWAY_SRT_PORT}"
      fi
      if [[ "${chain}" == "unowned" ]]; then
        printf '\t\tiifname "%s" ct status dnat ct original ip daddr %s meta l4proto %s ct original proto-dst %s ct mark set ct mark and %s\n' \
          "${ZONE_IFNAMES[zi]}" "${EP_ADDRS[ei]}" "${l4}" "${EP_PORTS[ei]}" "${UNOWNED_MARK_MASK}"
      else
        printf '\t\tiifname "%s" ip daddr %s %s dport %s counter dnat to %s:%s\n' \
          "${ZONE_IFNAMES[zi]}" "${EP_ADDRS[ei]}" "${l4}" "${EP_PORTS[ei]}" "${ZONE_ADDRS[zi]}" "${target}"
      fi
    done
  done
  printf '\t}\n\n'
}

# render_ruleset: the complete desired table on stdout. The leading
# create/delete pair makes the load an atomic replace of OUR table only.
#
# `dnat to <device address>` rather than `redirect`: the image kernel builds
# NFT_NAT but not NFT_REDIR. The device address comes from the zone record, and
# the forward chain below is what keeps that honest. If the zone's address has
# changed since the record was written, the rewritten packets are no longer for
# this device and the kernel would route them onward, possibly out an uplink.
# A packet that came in from a zone, addressed to that zone's own device
# address, and is being FORWARDED can only be that case, so it is dropped.
render_ruleset() {
  local zi
  printf 'table %s %s\n' "${ALIAS_TABLE_FAMILY}" "${ALIAS_TABLE_NAME}"
  printf 'delete table %s %s\n\n' "${ALIAS_TABLE_FAMILY}" "${ALIAS_TABLE_NAME}"
  printf 'table %s %s {\n' "${ALIAS_TABLE_FAMILY}" "${ALIAS_TABLE_NAME}"
  render_matches prerouting
  render_matches unowned
  printf '\tchain forward {\n'
  printf '\t\ttype filter hook forward priority filter; policy accept;\n'
  for zi in "${!ZONE_IFNAMES[@]}"; do
    printf '\t\tiifname "%s" ip daddr %s tcp dport %s counter drop\n' \
      "${ZONE_IFNAMES[zi]}" "${ZONE_ADDRS[zi]}" "${GATEWAY_RTMP_PORT}"
    printf '\t\tiifname "%s" ip daddr %s udp dport %s counter drop\n' \
      "${ZONE_IFNAMES[zi]}" "${ZONE_ADDRS[zi]}" "${GATEWAY_SRT_PORT}"
  done
  printf '\t}\n'
  printf '}\n'
}

# Whether the kernel holds our table: the address half of the alias is live.
table_loaded() {
  "${NFT_BIN}" list table "${ALIAS_TABLE_FAMILY}" "${ALIAS_TABLE_NAME}" >/dev/null 2>&1
}

delete_table() {
  if "${NFT_BIN}" delete table "${ALIAS_TABLE_FAMILY}" "${ALIAS_TABLE_NAME}" 2>/dev/null; then
    log "deleted nft table ${ALIAS_TABLE_FAMILY} ${ALIAS_TABLE_NAME}"
  fi
}

# --- gateway config ---------------------------------------------------------

# render_gateway <with-alias: 0|1>: the gateway config on stdout: the plain
# config with the alias blocks added after its two markers. Returns 1 when the
# plain config is unreadable or, with an alias wanted, when a marker is missing
# or repeated (a config we do not understand is never extended).
#
# What is added, per saved path:
#   * anyone may PUBLISH to it (the same anonymous LAN posture as publish/live,
#     behind the same ingress firewall);
#   * only loopback may READ it, which is the relay below. A LAN client still
#     reads nothing but publish/live;
#   * its runOnReady hook is the relay. MediaMTX starts it when a publisher is
#     live on the path and stops it when the publisher leaves.
render_gateway() {
  local with_alias="$1" line permissions=0 paths=0 path
  [[ -r "${GATEWAY_BASE}" ]] || return 1
  while IFS= read -r line || [[ -n "${line}" ]]; do
    printf '%s\n' "${line}"
    [[ "${with_alias}" -eq 1 ]] || continue
    if [[ "${line}" == "${MARK_PERMISSIONS}" ]]; then
      permissions=$((permissions + 1))
      for path in "${ALIAS_PATHS[@]}"; do
        printf '      - action: publish\n'
        printf "        path: '%s'\n" "${path}"
      done
      printf '  - user: any\n'
      printf '    pass:\n'
      printf "    ips: ['127.0.0.1']\n"
      printf '    permissions:\n'
      for path in "${ALIAS_PATHS[@]}"; do
        printf '      - action: read\n'
        printf "        path: '%s'\n" "${path}"
      done
    elif [[ "${line}" == "${MARK_PATHS}" ]]; then
      paths=$((paths + 1))
      for path in "${ALIAS_PATHS[@]}"; do
        printf "  '%s':\n" "${path}"
        printf '    runOnReady: %s relay\n' "${SELF_PATH}"
        printf '    runOnReadyRestart: yes\n'
      done
    fi
  done <"${GATEWAY_BASE}"
  [[ "${with_alias}" -eq 0 ]] && return 0
  [[ "${permissions}" -eq 1 && "${paths}" -eq 1 ]]
}

# publish_gateway <with-alias>: render the config and rename it into place, so
# MediaMTX (which watches the file) never reads a partial one. A missing target
# directory means the gateway is not running; it renders its own copy when it
# next starts.
#
# The target directory is the gateway's runtime directory and belongs to its
# unprivileged user, while this runs as root. Nothing is therefore created or
# opened for writing in there: the file is rendered in STAGE_DIR, which only
# root can write, under a name `mktemp` picks, and the one step that touches
# the gateway's directory is a rename. A rename replaces whatever is at the
# target name itself (`-T` keeps a planted directory from being entered) and
# never writes through a link.
publish_gateway() {
  local with_alias="$1" dir temp
  dir="$(dirname -- "${GATEWAY_CONFIG}")"
  if [[ ! -d "${dir}" ]]; then
    log "gateway config directory ${dir} absent (gateway not running): nothing to refresh"
    return 0
  fi
  mkdir -p -- "${STAGE_DIR}" || return 1
  temp="$(mktemp -- "${STAGE_DIR}/ingest-alias-gateway.XXXXXXXX")" || return 1
  if ! render_gateway "${with_alias}" >"${temp}"; then
    rm -f -- "${temp}"
    return 1
  fi
  chmod 0644 "${temp}" || { rm -f -- "${temp}"; return 1; }
  # Unchanged content is left alone: a rename would make MediaMTX reload for
  # nothing on every reapply. A link at the target name is always replaced.
  if [[ -f "${GATEWAY_CONFIG}" && ! -L "${GATEWAY_CONFIG}" ]] && cmp -s -- "${temp}" "${GATEWAY_CONFIG}"; then
    rm -f -- "${temp}"
    return 0
  fi
  mv -f -T -- "${temp}" "${GATEWAY_CONFIG}" || { rm -f -- "${temp}"; return 1; }
  log "gateway config refreshed (${GATEWAY_CONFIG})"
}

# --- subcommands ------------------------------------------------------------

withdraw() {
  delete_table
  rm -f -- "${ALIAS_RULESET}"
  publish_gateway 0 || warn "could not restore the plain gateway config"
}

# zone_addresses_present: every zone's recorded address must be on that
# interface right now. Loading a rewrite toward an address the device does not
# hold would send a publisher's stream wherever the route table points.
zone_addresses_present() {
  local zi listing
  for zi in "${!ZONE_IFNAMES[@]}"; do
    listing="$("${IP_BIN}" -4 -o addr show dev "${ZONE_IFNAMES[zi]}" 2>/dev/null)"
    case " ${listing} " in
      *" inet ${ZONE_ADDRS[zi]}/"*) ;;
      *)
        PARSE_ERROR="zone ${ZONE_IFNAMES[zi]} does not hold ${ZONE_ADDRS[zi]}"
        return 1
        ;;
    esac
  done
  return 0
}

cmd_apply() {
  local temp with_paths
  if ! parse_conf; then
    withdraw
    die "rejected ${ALIAS_CONF}: ${PARSE_ERROR}"
  fi
  if ! alias_wanted; then
    withdraw
    log "no zone or no endpoint: alias inactive"
    return 0
  fi
  if ! zone_addresses_present; then
    withdraw
    die "rejected ${ALIAS_CONF}: ${PARSE_ERROR}"
  fi

  temp="${ALIAS_RULESET}.$$.tmp"
  if ! render_ruleset >"${temp}"; then
    rm -f -- "${temp}"
    withdraw
    die "could not write ${temp}"
  fi
  # Validate against the running kernel WITHOUT committing, like the sharing
  # carrier: a ruleset this kernel cannot load never replaces a working one.
  if ! "${NFT_BIN}" -c -f "${temp}"; then
    rm -f -- "${temp}"
    withdraw
    die "the kernel refused the rendered ruleset"
  fi
  # Path first, address second: once packets are redirected the gateway already
  # knows the saved path.
  with_paths=0
  paths_wanted && with_paths=1
  if ! publish_gateway "${with_paths}"; then
    rm -f -- "${temp}"
    withdraw
    die "could not render the gateway config (markers missing in ${GATEWAY_BASE}?)"
  fi
  if ! mv -f -- "${temp}" "${ALIAS_RULESET}" || ! "${NFT_BIN}" -f "${ALIAS_RULESET}"; then
    rm -f -- "${temp}"
    withdraw
    die "could not load the ruleset"
  fi
  # Once more now that the table is loaded. A gateway that started between the
  # two steps above saw no table and wrote the plain config over the one with
  # the saved paths (`render-gateway`). Unchanged content is left alone, so
  # this costs nothing in the usual case.
  if ! publish_gateway "${with_paths}"; then
    withdraw
    die "could not render the gateway config (markers missing in ${GATEWAY_BASE}?)"
  fi
  log "alias active: ${#EP_PROTOS[@]} endpoint(s) on ${#ZONE_IFNAMES[@]} zone(s)"
}

cmd_render_gateway() {
  local with_alias=0
  # The same gate as `apply`, and only while its table is loaded: the gateway
  # learns a saved path while the alias is actually applied. A state `apply`
  # refused (an invalid line, a zone that does not hold its address, a ruleset
  # the kernel would not load) must not come back through a gateway restart.
  # A gateway that starts before the first `apply` gets the plain config, and
  # `apply` then renders the paths itself.
  if ! parse_conf; then
    warn "ignoring ${ALIAS_CONF}: ${PARSE_ERROR}"
  elif paths_wanted; then
    if ! zone_addresses_present; then
      warn "ignoring ${ALIAS_CONF}: ${PARSE_ERROR}"
    elif ! table_loaded; then
      log "the alias is not applied: starting with the plain config"
    else
      with_alias=1
    fi
  fi
  if ! publish_gateway "${with_alias}"; then
    [[ "${with_alias}" -eq 1 ]] || die "could not render the gateway config from ${GATEWAY_BASE}"
    warn "could not add the alias to the gateway config: starting with the plain config"
    publish_gateway 0 || die "could not render the gateway config from ${GATEWAY_BASE}"
  fi
  [[ -f "${GATEWAY_CONFIG}" ]] || die "gateway config ${GATEWAY_CONFIG} was not written"
}

cmd_teardown() {
  withdraw
  log "teardown complete"
}

# cmd_relay: copy the saved path into the contract path, unchanged. Both ends
# are the gateway's SRT side on loopback: MediaMTX hands out MPEG-TS there
# whatever the publisher sent (RTMP or SRT, H.264 or H.265), and srtsrc to
# srtsink passes the packets through without parsing them. gst-launch is already
# on the image for the encoder; nothing new is installed for this.
cmd_relay() {
  local path="${MTX_PATH:-}"
  valid_path "${path}" && [[ "${path}" != "${GATEWAY_PATH}" ]] \
    || die "relay: MTX_PATH is not a saved path"
  # The gateway unit runs as a dynamic user with no passwd entry and no
  # writable home; point HOME and the plugin registry at its private /tmp so
  # GLib finds a home directory and only the first start pays the scan.
  export HOME="${TMPDIR:-/tmp}"
  export GST_REGISTRY="${HOME}/ceralive-ingest-alias-gst-registry.bin"
  exec "${GST_BIN}" -q \
    srtsrc "uri=srt://127.0.0.1:${GATEWAY_SRT_PORT}?streamid=read:${path}&latency=${RELAY_SRT_LATENCY_MS}" \
    ! srtsink "uri=srt://127.0.0.1:${GATEWAY_SRT_PORT}?streamid=publish:${GATEWAY_PATH}&latency=${RELAY_SRT_LATENCY_MS}" wait-for-connection=false
}

case "${1:-}" in
  apply) cmd_apply ;;
  render-gateway) cmd_render_gateway ;;
  teardown) cmd_teardown ;;
  relay) cmd_relay ;;
  *) die "usage: ceralive-ingest-alias apply|render-gateway|teardown|relay" ;;
esac
