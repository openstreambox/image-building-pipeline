#!/usr/bin/env bats
#
# Saved ingest address: the unprivileged contract for ceralive-ingest-alias.
#
# A publisher on the device hotspot keeps an ingest URL it saved elsewhere, for
# example rtmp://172.20.10.1:1935/live/<key>, and still lands in the LAN ingest
# gateway. CeraUI writes the desired state; the tool under test validates it and
# renders the two image-owned artifacts, an nftables table and the gateway's
# config copy (mkosi/runtime/ingest-alias/, docs/ingest-alias.md).
#
# WHAT THIS FILE CAN AND CANNOT SHOW. No privilege, no namespace, no kernel
# object: `nft` and `ip` are stand-ins that record their arguments. So the cases
# here pin TEXT (the rendered ruleset and config, the unit files, the installer
# wiring) and CONTROL FLOW (what is refused, what is withdrawn, in which order
# the kernel is asked). That a publisher's packets really arrive, that the
# device's own traffic to the saved address is left alone and that the pinned
# MediaMTX accepts and reloads the rendered config is the job of the opt-in
# tests/ingest-alias-netns.sh, which runs the same tool in network namespaces.

bats_require_minimum_version 1.5.0

setup() {
  TESTS_DIR="$(cd "$(dirname "$BATS_TEST_FILENAME")" && pwd)"
  PIPELINE_DIR="$(cd "$TESTS_DIR/.." && pwd)"
  ALIAS_SRC="$PIPELINE_DIR/mkosi/runtime/ingest-alias"
  TOOL="$ALIAS_SRC/ceralive-ingest-alias.sh"
  UNIT="$ALIAS_SRC/ceralive-ingest-alias.service"
  GATEWAY_SRC="$PIPELINE_DIR/mkosi/runtime/rtmp-gateway"
  GATEWAY_UNIT="$GATEWAY_SRC/ceralive-rtmp-gateway.service"
  GATEWAY_YML="$GATEWAY_SRC/mediamtx.yml"
  FIREWALL="$PIPELINE_DIR/mkosi/runtime/ingest-firewall/ingest-firewall.nft"
  SHARED_LIST="$PIPELINE_DIR/manifests/packages/shared.list"
  REQUIRED="$PIPELINE_DIR/manifests/kernel/required-symbols.list"
  NETWORKING="$PIPELINE_DIR/mkosi/customize/postinst.d/networking.sh"
  RUNTIME_EXEC="$PIPELINE_DIR/mkosi/mkosi.images/runtime/mkosi.postinst.chroot"
  SERVICES_EXEC="$PIPELINE_DIR/mkosi/customize/services.sh"

  WORK="$BATS_TEST_TMPDIR/work"
  mkdir -p "$WORK/run" "$WORK/gateway" "$WORK/bin"
  CONF="$WORK/run/ingest-alias.conf"
  RULESET="$WORK/run/ingest-alias.nft"
  RENDERED="$WORK/gateway/mediamtx.yml"
  NFT_LOG="$WORK/nft.log"
  : >"$NFT_LOG"

  # nft stand-in: one line per call. NFT_FAIL names the first argument that
  # fails (`-c` = the dry run, `-f` = the load). NFT_ON_LOAD is a command run
  # at the load, for what happens on the device at that moment.
  cat >"$WORK/bin/nft" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >>"$NFT_LOG"
[[ -n "${NFT_FAIL:-}" && "$1" == "${NFT_FAIL}" ]] && exit 1
if [[ -n "${NFT_ON_LOAD:-}" && "$1" == "-f" ]]; then eval "${NFT_ON_LOAD}"; fi
exit 0
EOF
  # ip stand-in: `ip -4 -o addr show dev <if>` from IP_ADDRS ("if=addr/len ...").
  cat >"$WORK/bin/ip" <<'EOF'
#!/bin/bash
dev="${!#}"
for pair in ${IP_ADDRS:-}; do
  [[ "${pair%%=*}" == "${dev}" ]] || continue
  printf '7: %s    inet %s brd 10.42.0.255 scope global %s\\       valid_lft forever preferred_lft forever\n' \
    "${dev}" "${pair#*=}" "${dev}"
done
exit 0
EOF
  # gst-launch stand-in: print what the relay would run.
  cat >"$WORK/bin/gst" <<'EOF'
#!/bin/bash
printf 'HOME=%s\nGST_REGISTRY=%s\n' "${HOME:-}" "${GST_REGISTRY:-}"
printf 'arg=%s\n' "$@"
EOF
  chmod 0755 "$WORK/bin/nft" "$WORK/bin/ip" "$WORK/bin/gst"

  export NFT_LOG
  export IP_ADDRS="ap0=10.42.0.1/24"
  export CERALIVE_INGEST_ALIAS_CONF="$CONF"
  export CERALIVE_INGEST_ALIAS_RULESET="$RULESET"
  export CERALIVE_INGEST_ALIAS_GATEWAY_BASE="$GATEWAY_YML"
  export CERALIVE_INGEST_ALIAS_GATEWAY_CONFIG="$RENDERED"
  export CERALIVE_INGEST_ALIAS_STAGE="$WORK/stage"
  export CERALIVE_INGEST_ALIAS_NFT="$WORK/bin/nft"
  export CERALIVE_INGEST_ALIAS_IP="$WORK/bin/ip"
  export CERALIVE_INGEST_ALIAS_GST="$WORK/bin/gst"
}

# executable_lines <file>: the file without comment-only and blank lines, so a
# negative assertion cannot be satisfied (or tripped) by prose in a comment.
executable_lines() {
  grep -vE '^[[:space:]]*(#|$)' "$1"
}

# conf <line>...: write the desired state.
conf() {
  printf '%s\n' "$@" >"$CONF"
}

# phone_conf: the reference case: a hotspot zone and one saved RTMP URL that
# points at a phone hotspot's gateway.
phone_conf() {
  conf "zone ap0 10.42.0.1" "endpoint rtmp 172.20.10.1 1935 live/stream-key"
}

# --- (a) the tool as a shipped script ----------------------------------------

@test "tool: parses, is executable and follows the device-daemon shell profile" {
  [ -x "$TOOL" ]
  run bash -n "$TOOL"
  [ "$status" -eq 0 ]
  local code
  code="$(executable_lines "$TOOL")"
  [[ "$code" == *"set -uo pipefail"* ]]
  # No errexit, and no `cmd | grep -q` (SIGPIPE under pipefail), per the profile.
  run grep -E '^[[:space:]]*set -[a-z]*e' <<<"$code"
  [ "$status" -ne 0 ]
  run grep -E '\|[[:space:]]*grep -q' <<<"$code"
  [ "$status" -ne 0 ]
}

@test "tool: an unknown subcommand is refused" {
  run "$TOOL" frobnicate
  [ "$status" -ne 0 ]
  [[ "$output" == *"usage:"* ]]
  run "$TOOL"
  [ "$status" -ne 0 ]
}

@test "tool: never adds an address, a route or a rule in another table" {
  # The design rests on the saved address NOT becoming local, and on staying out
  # of the ingest firewall's and the sharing carrier's tables.
  local code
  code="$(executable_lines "$TOOL")"
  run grep -E 'addr(ess)? +add|route +add|rule +add|flush +ruleset' <<<"$code"
  [ "$status" -ne 0 ]
  run grep -E 'ceralive_share|ceralive_ingest_fw' <<<"$code"
  [ "$status" -ne 0 ]
  # The only `ip` use is the read-only address listing.
  [ "$(grep -c 'IP_BIN}"' <<<"$code")" -eq 1 ]
  [[ "$code" == *'"${IP_BIN}" -4 -o addr show dev'* ]]
}

# --- (b) gateway config -------------------------------------------------------

@test "gateway config: each marker is in the committed config exactly once, at column 0" {
  [ "$(grep -cx '# @ceralive-ingest-alias:permissions@' "$GATEWAY_YML")" -eq 1 ]
  [ "$(grep -cx '# @ceralive-ingest-alias:paths@' "$GATEWAY_YML")" -eq 1 ]
  # The paths marker closes the file, so added paths stay inside the paths map.
  [ "$(tail -n 1 "$GATEWAY_YML")" = "# @ceralive-ingest-alias:paths@" ]
  # The permissions marker sits inside authInternalUsers, before the paths map.
  local perm paths map
  perm="$(grep -n '^# @ceralive-ingest-alias:permissions@$' "$GATEWAY_YML" | cut -d: -f1)"
  map="$(grep -n '^paths:' "$GATEWAY_YML" | cut -d: -f1)"
  paths="$(grep -n '^# @ceralive-ingest-alias:paths@$' "$GATEWAY_YML" | cut -d: -f1)"
  [ "$perm" -lt "$map" ]
  [ "$map" -lt "$paths" ]
}

@test "gateway config: with no desired state the copy is the committed file, byte for byte" {
  run "$TOOL" render-gateway
  [ "$status" -eq 0 ]
  cmp "$GATEWAY_YML" "$RENDERED"
  # Nothing asked of the kernel: rendering the config is not an apply.
  [ ! -s "$NFT_LOG" ]
}

@test "gateway config: a saved path becomes a publish-only name with a loopback-only reader and the relay hook" {
  phone_conf
  run "$TOOL" render-gateway
  [ "$status" -eq 0 ]

  # Everything the committed file says is still there, in order: the copy
  # differs from it by added lines only.
  run grep -cE '^(<|[0-9,]+[cd])' <(diff "$GATEWAY_YML" "$RENDERED")
  [ "$output" = "0" ]

  local added
  added="$(diff "$GATEWAY_YML" "$RENDERED" | sed -n 's/^> //p')"
  local expected
  expected="$(cat <<'EOF'
      - action: publish
        path: 'live/stream-key'
  - user: any
    pass:
    ips: ['127.0.0.1']
    permissions:
      - action: read
        path: 'live/stream-key'
  'live/stream-key':
    runOnReady: /usr/local/sbin/ceralive-ingest-alias relay
    runOnReadyRestart: yes
EOF
)"
  [ "$added" = "$expected" ]
}

@test "gateway config: the saved path is never readable from the LAN and never writable by anything but a publish" {
  phone_conf
  run "$TOOL" render-gateway
  [ "$status" -eq 0 ]
  # Exactly one read grant for the saved path, and it follows the loopback user.
  [ "$(grep -c "path: 'live/stream-key'" "$RENDERED")" -eq 2 ]
  run grep -B6 -A1 "action: read" "$RENDERED"
  [[ "$output" == *"ips: ['127.0.0.1']"* ]]
  # No api, metrics, playback or wildcard permission appears.
  run grep -E "action: (api|metrics|pprof|playback)" <(executable_lines "$RENDERED")
  [ "$status" -ne 0 ]
}

@test "gateway config: two saved URLs with the same path add the path once" {
  conf "zone ap0 10.42.0.1" \
    "endpoint rtmp 172.20.10.1 1935 live/stream-key" \
    "endpoint srt 172.20.10.1 4001 live/stream-key"
  run "$TOOL" render-gateway
  [ "$status" -eq 0 ]
  [ "$(grep -c "^  'live/stream-key':" "$RENDERED")" -eq 1 ]
  [ "$(grep -c "action: publish" <(diff "$GATEWAY_YML" "$RENDERED"))" -eq 1 ]
}

@test "gateway config: an invalid desired state still leaves the plain config and exits 0" {
  # The regular ingest must start whatever state the alias is in.
  conf "zone ap0 10.42.0.1" "endpoint rtmp not-an-address 1935 live/stream-key"
  run "$TOOL" render-gateway
  [ "$status" -eq 0 ]
  [[ "$output" == *"ignoring"* ]]
  cmp "$GATEWAY_YML" "$RENDERED"
}

@test "gateway config: a base config without the markers is not extended" {
  local base="$WORK/plain.yml"
  grep -v 'ceralive-ingest-alias:' "$GATEWAY_YML" >"$base"
  phone_conf
  run env CERALIVE_INGEST_ALIAS_GATEWAY_BASE="$base" "$TOOL" render-gateway
  [ "$status" -eq 0 ]
  cmp "$base" "$RENDERED"
}

@test "gateway config: an unreadable base config fails the gateway start" {
  run env CERALIVE_INGEST_ALIAS_GATEWAY_BASE="$WORK/absent.yml" "$TOOL" render-gateway
  [ "$status" -ne 0 ]
  [ ! -e "$RENDERED" ]
}

@test "gateway config: unchanged content is not rewritten (no reload for nothing)" {
  phone_conf
  run "$TOOL" render-gateway
  [ "$status" -eq 0 ]
  local before after
  before="$(stat -c %i "$RENDERED")"
  run "$TOOL" render-gateway
  [ "$status" -eq 0 ]
  after="$(stat -c %i "$RENDERED")"
  [ "$before" = "$after" ]
  # And a changed desired state replaces the file by rename, never in place.
  conf "zone ap0 10.42.0.1" "endpoint rtmp 172.20.10.1 1935 live/other"
  run "$TOOL" render-gateway
  [ "$status" -eq 0 ]
  [ "$(stat -c %i "$RENDERED")" != "$before" ]
  # Nothing is left behind, in the gateway's directory or in the staging one.
  [ "$(ls -A "$WORK/gateway")" = "mediamtx.yml" ]
  [ -z "$(ls -A "$WORK/stage")" ]
}

@test "gateway config: nothing is written inside the gateway's directory, a link there is replaced" {
  # The directory belongs to the gateway's unprivileged user and the tool runs
  # as root. A link the gateway planted at the config's name must be replaced,
  # not written through, and the rendered file must arrive by one rename from
  # the root-only staging directory.
  local victim="$WORK/victim" real_mv
  printf 'untouched\n' >"$victim"
  chmod 0600 "$victim"
  ln -s "$victim" "$RENDERED"
  real_mv="$(command -v mv)"
  mkdir -p "$WORK/shim"
  printf '#!/bin/bash\nprintf "%%s\\n" "$*" >>"%s"\nexec "%s" "$@"\n' "$WORK/mv.log" "$real_mv" >"$WORK/shim/mv"
  chmod 0755 "$WORK/shim/mv"
  phone_conf
  run env PATH="$WORK/shim:$PATH" "$TOOL" apply
  [ "$status" -eq 0 ]
  [ "$(cat "$victim")" = "untouched" ]
  [ "$(stat -c %a "$victim")" = "600" ]
  [ ! -L "$RENDERED" ]
  grep -q "^  'live/stream-key':" "$RENDERED"
  # The one rename into the gateway's directory starts in the staging directory.
  run grep -F -- "$RENDERED" "$WORK/mv.log"
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 1 ]
  [[ "${lines[0]}" == "-f -T -- $WORK/stage/ingest-alias-gateway."*" $RENDERED" ]]
  [ "$(ls -A "$WORK/gateway")" = "mediamtx.yml" ]
  # A directory planted at the name is not entered either: the rename fails and
  # the alias is withdrawn instead of a file landing inside it.
  rm -f "$RENDERED"
  mkdir "$RENDERED"
  run "$TOOL" apply
  [ "$status" -ne 0 ]
  [ -z "$(ls -A "$RENDERED")" ]
  [ -z "$(ls -A "$WORK/stage")" ]
}

@test "gateway config: a desired state apply would refuse is not rendered at a gateway start" {
  # A zone that no longer holds its recorded address: apply refuses and
  # withdraws, and a later gateway restart must not bring the saved path back.
  phone_conf
  run env IP_ADDRS="ap0=10.42.9.1/24" "$TOOL" apply
  [ "$status" -ne 0 ]
  cmp "$GATEWAY_YML" "$RENDERED"
  run env IP_ADDRS="ap0=10.42.9.1/24" "$TOOL" render-gateway
  [ "$status" -eq 0 ]
  [[ "$output" == *"ignoring"* ]]
  cmp "$GATEWAY_YML" "$RENDERED"
  # With the address back the same start renders the saved path.
  run "$TOOL" render-gateway
  [ "$status" -eq 0 ]
  grep -q "^  'live/stream-key':" "$RENDERED"
}

@test "gateway config: a gateway start renders the alias only while its table is loaded" {
  # The kernel refused the ruleset, or apply has not run yet: the desired state
  # is valid and the zone holds its address, but nothing rewrites the saved
  # address. A gateway start then must not add the saved path on its own.
  phone_conf
  run env NFT_FAIL=-f "$TOOL" apply
  [ "$status" -ne 0 ]
  cmp "$GATEWAY_YML" "$RENDERED"
  : >"$NFT_LOG"
  run env NFT_FAIL=list "$TOOL" render-gateway
  [ "$status" -eq 0 ]
  [[ "$output" == *"not applied"* ]]
  cmp "$GATEWAY_YML" "$RENDERED"
  grep -qx 'list table ip ceralive_ingest_alias' "$NFT_LOG"
  # It only looks: a gateway start never loads or deletes a table.
  [ "$(wc -l <"$NFT_LOG")" -eq 1 ]
}

# --- (c) ruleset --------------------------------------------------------------

@test "ruleset: the reference case renders exactly this table" {
  phone_conf
  mkdir -p "$WORK/gateway"
  run "$TOOL" apply
  [ "$status" -eq 0 ]
  local expected
  expected="$(printf '%s\n' \
    'table ip ceralive_ingest_alias' \
    'delete table ip ceralive_ingest_alias' \
    '' \
    'table ip ceralive_ingest_alias {' \
    $'\tchain prerouting {' \
    $'\t\ttype nat hook prerouting priority dstnat; policy accept;' \
    $'\t\tiifname "ap0" ip daddr 172.20.10.1 tcp dport 1935 counter dnat to 10.42.0.1:1935' \
    $'\t}' \
    '' \
    $'\tchain unowned {' \
    $'\t\ttype filter hook prerouting priority dstnat + 1; policy accept;' \
    $'\t\tiifname "ap0" ct status dnat ct original ip daddr 172.20.10.1 meta l4proto tcp ct original proto-dst 1935 ct mark set ct mark and 0x000000ff' \
    $'\t}' \
    '' \
    $'\tchain forward {' \
    $'\t\ttype filter hook forward priority filter; policy accept;' \
    $'\t\tiifname "ap0" ip daddr 10.42.0.1 tcp dport 1935 counter drop' \
    $'\t\tiifname "ap0" ip daddr 10.42.0.1 udp dport 4001 counter drop' \
    $'\t}' \
    '}')"
  [ "$(cat "$RULESET")" = "$expected" ]
}

@test "ruleset: every rule is bound to a client-zone interface and none uses redirect or fib" {
  conf "zone ap0 10.42.0.1" "zone br-lan 10.60.0.1" \
    "endpoint rtmp 172.20.10.1 1935 live/stream-key" \
    "endpoint srt 10.70.0.1 9000 live/stream-key"
  export IP_ADDRS="ap0=10.42.0.1/24 br-lan=10.60.0.1/24"
  run "$TOOL" apply
  [ "$status" -eq 0 ]
  # A rule without an input interface would match a modem or an uplink.
  run grep -E 'dnat|drop|ct mark' "$RULESET"
  [ "$status" -eq 0 ]
  while IFS= read -r line; do
    [[ "$line" == *'iifname "ap0" '* || "$line" == *'iifname "br-lan" '* ]]
  done <<<"$output"
  # The image kernel builds NFT_NAT but neither NFT_REDIR nor NFT_FIB.
  run grep -E '\b(redirect|fib|masquerade)\b' "$RULESET"
  [ "$status" -ne 0 ]
  # SRT is UDP and lands on the gateway's SRT port whatever port was saved.
  grep -q 'iifname "br-lan" ip daddr 10.70.0.1 udp dport 9000 .* dnat to 10.60.0.1:4001' "$RULESET"
  grep -q 'iifname "ap0" ip daddr 10.70.0.1 udp dport 9000 .* dnat to 10.42.0.1:4001' "$RULESET"
  [ "$(grep -c 'dnat to' "$RULESET")" -eq 4 ]
  [ "$(grep -c 'ct mark set' "$RULESET")" -eq 4 ]
  [ "$(grep -c 'counter drop' "$RULESET")" -eq 4 ]
}

@test "ruleset: two saved paths behind one address, port and transport share one rule" {
  conf "zone ap0 10.42.0.1" \
    "endpoint rtmp 172.20.10.1 1935 live/one" \
    "endpoint rtmp 172.20.10.1 1935 live/two"
  run "$TOOL" apply
  [ "$status" -eq 0 ]
  [ "$(grep -c 'dnat to' "$RULESET")" -eq 1 ]
  grep -q "^  'live/one':" "$RENDERED"
  grep -q "^  'live/two':" "$RENDERED"
}

@test "ruleset: a saved URL that already uses publish/live gets the address rewrite and no gateway change" {
  conf "zone ap0 10.42.0.1" "endpoint rtmp 10.80.0.1 1935 publish/live"
  run "$TOOL" apply
  [ "$status" -eq 0 ]
  grep -q 'iifname "ap0" ip daddr 10.80.0.1 tcp dport 1935 .* dnat to 10.42.0.1:1935' "$RULESET"
  cmp "$GATEWAY_YML" "$RENDERED"
  # Next to a saved path, only the saved path is added.
  conf "zone ap0 10.42.0.1" \
    "endpoint rtmp 10.80.0.1 1935 publish/live" \
    "endpoint rtmp 172.20.10.1 1935 live/stream-key"
  run "$TOOL" apply
  [ "$status" -eq 0 ]
  [ "$(grep -c 'dnat to' "$RULESET")" -eq 2 ]
  [ "$(grep -c "runOnReady:" "$RENDERED")" -eq 1 ]
  [ "$(grep -c "^  'publish/live':" "$RENDERED")" -eq 1 ]
}

@test "ruleset: a redirected flow leaves uplink sharing's ownership bits behind" {
  # Sharing deletes conntrack entries by uplink mark when an uplink drops out;
  # the redirect's entry carries the address rewrite and must not go with them.
  # Sharing marks in the mangle hook, again for every packet of a flow that has
  # no reply yet, and the NAT chain only sees a flow's first packet. So the bits
  # are cleared in a chain of their own right after the rewrite, with one rule
  # for every rewrite. Each matches by the connection: rewritten by this table
  # (`ct status dnat`), and the zone, address, transport and port it had before.
  # A flow to the same address that was being forwarded before the alias came
  # up was never rewritten and keeps its mark.
  conf "zone ap0 10.42.0.1" \
    "endpoint rtmp 172.20.10.1 1935 live/stream-key" \
    "endpoint srt 10.70.0.1 9000 live/stream-key"
  run "$TOOL" apply
  [ "$status" -eq 0 ]
  local unowned
  unowned="$(sed -n '/^\tchain unowned {$/,/^\t}$/p' "$RULESET")"
  [[ "$unowned" == *"type filter hook prerouting priority dstnat + 1; policy accept;"* ]]
  local line zone addr l4 port count=0
  while IFS= read -r line; do
    read -r _ zone _ _ addr l4 _ port _ <<<"$line"
    [[ "$unowned" == *"iifname ${zone} ct status dnat ct original ip daddr ${addr} meta l4proto ${l4} ct original proto-dst ${port} ct mark set ct mark and 0x000000ff"* ]]
    [[ "$line" != *"ct mark"* ]]
    count=$((count + 1))
  done < <(grep 'dnat to' "$RULESET")
  [ "$count" -eq 2 ]
  [ "$(grep -c 'ct mark set' <<<"$unowned")" -eq 2 ]
  # Never by the packet alone: that would also strip a forwarded flow.
  [ "$(grep -c 'ct status dnat' <<<"$unowned")" -eq 2 ]
  ! grep -q 'ip daddr .* dport .* ct mark set' "$RULESET"
  # The rewrite comes first, so the status is set when the clear runs.
  [ "$(grep -n 'chain prerouting' "$RULESET" | cut -d: -f1)" -lt "$(grep -n 'chain unowned' "$RULESET" | cut -d: -f1)" ]
}

@test "ruleset: the tool's ports and uplink classes are the ingest firewall's" {
  # Same two listeners, same four WAN classes. A drift here would either
  # redirect to a port the gateway does not open or accept a zone the firewall
  # then drops.
  grep -q 'tcp dport 1935' "$FIREWALL"
  grep -q 'udp dport 4001' "$FIREWALL"
  grep -q '^GATEWAY_RTMP_PORT=1935$' "$TOOL"
  grep -q '^GATEWAY_SRT_PORT=4001$' "$TOOL"
  grep -q 'rtmpAddress: :1935' "$GATEWAY_YML"
  grep -q 'srtAddress: :4001' "$GATEWAY_YML"
  local class
  for class in usb enx ww ppp; do
    grep -q "\"${class}\\*\"" "$FIREWALL"
    grep -q "${class}\\*" <(sed -n '/^is_wan_class() {/,/^}/p' "$TOOL")
  done
}

# --- (d) apply: order, refusal, withdrawal --------------------------------------

@test "apply: asks the kernel to check the ruleset before loading it" {
  phone_conf
  run "$TOOL" apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"alias active: 1 endpoint(s) on 1 zone(s)"* ]]
  local calls
  mapfile -t calls <"$NFT_LOG"
  [ "${#calls[@]}" -eq 2 ]
  [[ "${calls[0]}" == "-c -f $RULESET."*".tmp" ]]
  [ "${calls[1]}" = "-f $RULESET" ]
  grep -q "^  'live/stream-key':" "$RENDERED"
}

@test "apply: a ruleset the kernel refuses is never loaded and the alias is withdrawn" {
  phone_conf
  run env NFT_FAIL="-c" "$TOOL" apply
  [ "$status" -ne 0 ]
  [[ "$output" == *"kernel refused"* ]]
  [ ! -e "$RULESET" ]
  run find "$WORK/run" -name '*.tmp'
  [ -z "$output" ]
  # No `-f <ruleset>` load was attempted; the table was deleted instead.
  run grep -c '^-f ' "$NFT_LOG"
  [ "$output" = "0" ]
  grep -qx 'delete table ip ceralive_ingest_alias' "$NFT_LOG"
  cmp "$GATEWAY_YML" "$RENDERED"
}

@test "apply: a failed load withdraws the alias" {
  phone_conf
  run env NFT_FAIL="-f" "$TOOL" apply
  [ "$status" -ne 0 ]
  [ ! -e "$RULESET" ]
  grep -qx 'delete table ip ceralive_ingest_alias' "$NFT_LOG"
  cmp "$GATEWAY_YML" "$RENDERED"
}

@test "apply: refuses when the zone does not hold the recorded address" {
  # The rewrite targets the zone address. If the hotspot's address has changed,
  # loading the rule would send a publisher's stream wherever the routes point.
  phone_conf
  run env IP_ADDRS="ap0=10.42.1.1/24" "$TOOL" apply
  [ "$status" -ne 0 ]
  [[ "$output" == *"zone ap0 does not hold 10.42.0.1"* ]]
  [ ! -e "$RULESET" ]
  run grep -cE '^-(c|f) ' "$NFT_LOG"
  [ "$output" = "0" ]
  # A prefix match is not a match: 10.42.0.10 is not 10.42.0.1.
  run env IP_ADDRS="ap0=10.42.0.10/24" "$TOOL" apply
  [ "$status" -ne 0 ]
}

@test "apply: no desired state, no zone or no endpoint is a clean withdrawal" {
  local state
  for state in absent zone-only endpoint-only comments; do
    rm -f "$CONF"; : >"$NFT_LOG"
    case "$state" in
      zone-only) conf "zone ap0 10.42.0.1" ;;
      endpoint-only) conf "endpoint rtmp 172.20.10.1 1935 live/stream-key" ;;
      comments) conf "# nothing set" "" "   " ;;
    esac
    run "$TOOL" apply
    [ "$status" -eq 0 ]
    [[ "$output" == *"alias inactive"* ]]
    [ ! -e "$RULESET" ]
    grep -qx 'delete table ip ceralive_ingest_alias' "$NFT_LOG"
    cmp "$GATEWAY_YML" "$RENDERED"
  done
}

@test "apply: one invalid line rejects the whole file" {
  local bad
  local -a cases=(
    "zone lo 127.0.0.1"
    "zone usb0 10.42.0.1"
    "zone enx001122334455 10.42.0.1"
    "zone wwan0 10.42.0.1"
    "zone ppp0 10.42.0.1"
    'zone ap0";flush 10.42.0.1'
    "zone a-name-longer-than-ifnamsiz 10.42.0.1"
    "zone ap0 10.42.0.1 extra"
    "zone ap0"
    "zone ap0 10.42.0.256"
    "zone ap0 010.42.0.1"
    "zone ap0 224.0.0.1"
    "zone ap0 0.0.0.0"
    "endpoint http 172.20.10.1 1935 live/k"
    "endpoint rtmp 172.20.10.1/24 1935 live/k"
    "endpoint rtmp camera.local 1935 live/k"
    "endpoint rtmp 127.0.0.1 1935 live/k"
    "endpoint rtmp 172.20.10.1 0 live/k"
    "endpoint rtmp 172.20.10.1 65536 live/k"
    "endpoint rtmp 172.20.10.1 1935"
    "endpoint rtmp 172.20.10.1 1935 /live/k"
    "endpoint rtmp 172.20.10.1 1935 live//k"
    "endpoint rtmp 172.20.10.1 1935 live/../k"
    "endpoint rtmp 172.20.10.1 1935 live/./k"
    "endpoint rtmp 172.20.10.1 1935 ../k"
    "endpoint rtmp 172.20.10.1 1935 live/.."
    "endpoint rtmp 172.20.10.1 1935 ."
    "endpoint rtmp 172.20.10.1 1935 ~^live"
    "endpoint rtmp 172.20.10.1 1935 live/k'x"
    "endpoint rtmp 172.20.10.1 1935 live/k:x"
    "endpoint rtmp 172.20.10.1 1935 live/k extra"
    "route add default"
  )
  for bad in "${cases[@]}"; do
    conf "zone br-lan 10.60.0.1" "endpoint srt 10.70.0.1 4001 live/good" "$bad"
    : >"$NFT_LOG"
    run env IP_ADDRS="ap0=10.42.0.1/24 br-lan=10.60.0.1/24" "$TOOL" apply
    [ "$status" -ne 0 ] || { echo "accepted: $bad"; false; }
    [[ "$output" == *"rejected"* ]]
    [ ! -e "$RULESET" ]
    run grep -cE '^-(c|f) ' "$NFT_LOG"
    [ "$output" = "0" ]
    cmp "$GATEWAY_YML" "$RENDERED"
  done
}

@test "apply: a dot inside a segment is a name, only whole dot segments are refused" {
  # MediaMTX refuses a config with a `.` or `..` path segment and exits; names
  # that merely contain dots load (checked against the pinned binary by
  # tests/ingest-alias-netns.sh).
  conf "zone ap0 10.42.0.1" \
    "endpoint rtmp 172.20.10.1 1935 .hidden/k" \
    "endpoint rtmp 172.20.10.1 1935 live/a..b" \
    "endpoint rtmp 172.20.10.1 1935 live/k." \
    "endpoint rtmp 172.20.10.1 1935 live/..."
  run "$TOOL" apply
  [ "$status" -eq 0 ]
  [ "$(grep -c 'runOnReady:' "$RENDERED")" -eq 4 ]
}

@test "apply: duplicates and too many records are rejected" {
  conf "zone ap0 10.42.0.1" "zone ap0 10.42.0.1" "endpoint rtmp 172.20.10.1 1935 live/k"
  run "$TOOL" apply
  [ "$status" -ne 0 ]
  conf "zone ap0 10.42.0.1" "endpoint rtmp 172.20.10.1 1935 live/k" "endpoint rtmp 172.20.10.1 1935 live/k"
  run "$TOOL" apply
  [ "$status" -ne 0 ]
  conf "zone ap0 10.42.0.1" \
    "endpoint rtmp 172.20.10.1 1935 live/a" "endpoint rtmp 172.20.10.1 1935 live/b" \
    "endpoint rtmp 172.20.10.1 1935 live/c" "endpoint rtmp 172.20.10.1 1935 live/d" \
    "endpoint rtmp 172.20.10.1 1935 live/e"
  run "$TOOL" apply
  [ "$status" -ne 0 ]
  [[ "$output" == *"more than 4 endpoints"* ]]
}

@test "apply: a path longer than 128 characters is rejected, 128 is accepted" {
  local seg long
  seg="$(printf 'k%.0s' $(seq 1 123))"
  conf "zone ap0 10.42.0.1" "endpoint rtmp 172.20.10.1 1935 live/${seg}"
  run "$TOOL" apply
  [ "$status" -eq 0 ]
  long="${seg}k"
  conf "zone ap0 10.42.0.1" "endpoint rtmp 172.20.10.1 1935 live/${long}"
  run "$TOOL" apply
  [ "$status" -ne 0 ]
}

@test "apply: twice in a row renders the same bytes and does not rewrite the gateway config" {
  phone_conf
  run "$TOOL" apply
  [ "$status" -eq 0 ]
  local first inode
  first="$(cat "$RULESET")"
  inode="$(stat -c %i "$RENDERED")"
  run "$TOOL" apply
  [ "$status" -eq 0 ]
  [ "$(cat "$RULESET")" = "$first" ]
  [ "$(stat -c %i "$RENDERED")" = "$inode" ]
}

@test "apply: a gateway that starts before the table is loaded does not leave the plain config behind" {
  # The gateway's ExecStartPre renders the plain config while the alias table
  # is not loaded. If that lands between apply's config step and its load, the
  # saved path would be gone while the carrier reports the alias as active.
  phone_conf
  run env NFT_ON_LOAD="cp '$GATEWAY_YML' '$RENDERED'" "$TOOL" apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"alias active"* ]]
  grep -qF "'live/stream-key':" "$RENDERED"
  grep -qF "runOnReady:" "$RENDERED"
}

@test "apply: with the gateway not running only the ruleset is loaded" {
  rmdir "$WORK/gateway"
  phone_conf
  run "$TOOL" apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"gateway not running"* ]]
  [ -f "$RULESET" ]
  [ ! -e "$WORK/gateway" ]
}

@test "teardown: deletes only its own table and restores the plain gateway config" {
  phone_conf
  run "$TOOL" apply
  [ "$status" -eq 0 ]
  : >"$NFT_LOG"
  run "$TOOL" teardown
  [ "$status" -eq 0 ]
  [ "$(cat "$NFT_LOG")" = "delete table ip ceralive_ingest_alias" ]
  [ ! -e "$RULESET" ]
  cmp "$GATEWAY_YML" "$RENDERED"
  # The desired state is CeraUI's file; teardown leaves it alone.
  [ -f "$CONF" ]
  # Idempotent, also when the table is already gone.
  run env NFT_FAIL="delete" "$TOOL" teardown
  [ "$status" -eq 0 ]
}

# --- (e) relay ------------------------------------------------------------------

@test "relay: copies the saved path into publish/live over loopback SRT with a 20 ms latency, nothing else" {
  run env MTX_PATH="live/stream-key" TMPDIR="$WORK" "$TOOL" relay
  [ "$status" -eq 0 ]
  local expected
  expected="$(printf '%s\n' \
    "HOME=$WORK" \
    "GST_REGISTRY=$WORK/ceralive-ingest-alias-gst-registry.bin" \
    'arg=-q' \
    'arg=srtsrc' \
    'arg=uri=srt://127.0.0.1:4001?streamid=read:live/stream-key&latency=20' \
    'arg=!' \
    'arg=srtsink' \
    'arg=uri=srt://127.0.0.1:4001?streamid=publish:publish/live&latency=20' \
    'arg=wait-for-connection=false')"
  [ "$output" = "$expected" ]
}

@test "relay: refuses a missing, unsafe or self-referencing path" {
  local path
  run env -u MTX_PATH "$TOOL" relay
  [ "$status" -ne 0 ]
  for path in "publish/live" "live/k ! filesink location=/etc/x" 'live/k"' "live/k?mode=listener" ""; do
    run env MTX_PATH="$path" "$TOOL" relay
    [ "$status" -ne 0 ] || { echo "accepted: $path"; false; }
    [[ "$output" != *"arg="* ]]
  done
}

# --- (f) units ------------------------------------------------------------------

@test "unit: a oneshot carrier that stays active, reload applies, stop tears down" {
  local code
  code="$(executable_lines "$UNIT")"
  grep -qx 'Type=oneshot' <<<"$code"
  grep -qx 'RemainAfterExit=yes' <<<"$code"
  grep -qx 'ExecStart=/usr/local/sbin/ceralive-ingest-alias apply' <<<"$code"
  grep -qx 'ExecReload=/usr/local/sbin/ceralive-ingest-alias apply' <<<"$code"
  grep -qx 'ExecStop=/usr/local/sbin/ceralive-ingest-alias teardown' <<<"$code"
  [ "$(grep -c '^ExecStart=' <<<"$code")" -eq 1 ]
  [ "$(grep -c '^ExecReload=' <<<"$code")" -eq 1 ]
  [ "$(grep -c '^ExecStop=' <<<"$code")" -eq 1 ]
  # systemd does not interpret shell operators in Exec lines.
  run grep -E '^Exec[A-Za-z]+=.*(&&|\|\||;|\|)' <<<"$code"
  [ "$status" -ne 0 ]
}

@test "unit: ordered after the system ruleset and the ingest firewall, and not enabled" {
  local code
  code="$(executable_lines "$UNIT")"
  grep -qx 'After=nftables.service' <<<"$code"
  grep -qx 'After=ceralive-ingest-firewall.service' <<<"$code"
  # No [Install]: the desired state is written at runtime, and first-boot
  # `preset-all` would otherwise enable the unit.
  run grep -E '^\[Install\]|^WantedBy=|^RequiredBy=|^Also=' <<<"$code"
  [ "$status" -ne 0 ]
  # It must not pull the gateway down or up with it.
  run grep -E '^(Requires|BindsTo|PartOf|Wants)=' <<<"$code"
  [ "$status" -ne 0 ]
}

@test "gateway unit: runs the rendered copy, rendered as root before every start" {
  local code
  code="$(executable_lines "$GATEWAY_UNIT")"
  grep -qx 'RuntimeDirectory=ceralive-rtmp-gateway' <<<"$code"
  # The copy can name a saved path; other local users do not get to read it.
  grep -qx 'RuntimeDirectoryMode=0750' <<<"$code"
  grep -qx 'ExecStartPre=+/usr/local/sbin/ceralive-ingest-alias render-gateway' <<<"$code"
  grep -qx 'ExecStart=/usr/local/bin/mediamtx /run/ceralive-rtmp-gateway/mediamtx.yml' <<<"$code"
  # The tool's default target is the file the unit starts MediaMTX with, and its
  # default base is the file setup_rtmp_gateway installs.
  grep -q 'CERALIVE_INGEST_ALIAS_GATEWAY_CONFIG:-/run/ceralive-rtmp-gateway/mediamtx.yml}' "$TOOL"
  grep -q 'CERALIVE_INGEST_ALIAS_GATEWAY_BASE:-/etc/mediamtx.yml}' "$TOOL"
  grep -q '/etc/mediamtx.yml' "$PIPELINE_DIR/mkosi/customize/postinst.d/services.sh"
  # The hardening the relay was qualified under is unchanged, every directive
  # of it, and nothing in the section widens it again.
  local directive
  for directive in DynamicUser=yes NoNewPrivileges=yes ProtectSystem=strict ProtectHome=yes \
    PrivateTmp=yes PrivateDevices=yes ProtectKernelTunables=yes ProtectKernelModules=yes \
    ProtectControlGroups=yes 'RestrictAddressFamilies=AF_INET AF_INET6' RestrictNamespaces=yes \
    LockPersonality=yes MemoryDenyWriteExecute=yes 'SystemCallFilter=@system-service' \
    SystemCallErrorNumber=EPERM; do
    grep -qx "$directive" <<<"$code"
  done
  run grep -E '^(User|Group|SupplementaryGroups|AmbientCapabilities|CapabilityBoundingSet|ReadWritePaths|BindPaths)=' <<<"$code"
  [ "$status" -ne 0 ]
  # Root runs the render step only; the gateway itself stays unprivileged.
  [ "$(grep -c '^Exec[A-Za-z]*=+' <<<"$code")" -eq 1 ]
}

# --- (g) what the image must carry -----------------------------------------------

@test "image: the relay's tools, nft and the kernel's NAT objects are declared" {
  local packages
  packages="$(sed -e 's/#.*//' "$SHARED_LIST" | awk 'NF{print $1}')"
  local package
  # gst-launch plus the SRT elements (plugins-bad); nft; `ip`.
  for package in gstreamer1.0-tools gstreamer1.0-plugins-bad nftables iproute2; do
    grep -qx "$package" <<<"$packages"
  done
  local symbol
  for symbol in CONFIG_NF_TABLES=y CONFIG_NF_NAT=y CONFIG_NFT_NAT=y CONFIG_NFT_CT=y; do
    grep -qx "$symbol" "$REQUIRED"
  done
}

# --- (h) wiring -------------------------------------------------------------------

@test "wiring: setup_ingest_alias is defined once and called by BOTH executors" {
  [ "$(grep -c '^setup_ingest_alias() {' "$NETWORKING")" -eq 1 ]
  run grep -q 'setup_ingest_alias' "$RUNTIME_EXEC"
  [ "$status" -eq 0 ]
  run grep -q 'setup_ingest_alias' "$SERVICES_EXEC"
  [ "$status" -eq 0 ]
  run grep -q 'setup_ingest_alias' "$PIPELINE_DIR/ci/postinst-drift-check.sh"
  [ "$status" -eq 0 ]
  # The gateway unit needs the tool for its ExecStartPre, so wherever the
  # gateway is installed the tool is installed too.
  local exec
  for exec in "$RUNTIME_EXEC" "$SERVICES_EXEC"; do
    grep -q '^  setup_rtmp_gateway' "$exec"
    grep -q '^  setup_ingest_alias' "$exec"
  done
}

@test "wiring: the setup function refuses in a chroot with no runtime source" {
  run env CERALIVE_RUNTIME_SRC="$BATS_TEST_TMPDIR/absent" \
    bash -c 'source "$1"; setup_ingest_alias' bash "$NETWORKING"
  [ "$status" -ne 0 ]
  [[ "$output" == *"ceralive-ingest-alias.sh"* ]]
}

@test "wiring: the setup function installs the tool executable and the unit, and enables nothing" {
  local root="$BATS_TEST_TMPDIR/root"
  run env \
    CERALIVE_RUNTIME_SRC="$PIPELINE_DIR/mkosi/runtime" \
    INGEST_ALIAS_UNIT_DIR="$root/etc/systemd/system" \
    INGEST_ALIAS_SBIN_DIR="$root/usr/local/sbin" \
    bash -c 'source "$1"; setup_ingest_alias' bash "$NETWORKING"
  [ "$status" -eq 0 ]
  [ -x "$root/usr/local/sbin/ceralive-ingest-alias" ]
  cmp "$TOOL" "$root/usr/local/sbin/ceralive-ingest-alias"
  cmp "$UNIT" "$root/etc/systemd/system/ceralive-ingest-alias.service"
  [ "$(stat -c %a "$root/etc/systemd/system/ceralive-ingest-alias.service")" = "644" ]
  local fn
  fn="$(sed -n '/^setup_ingest_alias() {/,/^}/p' "$NETWORKING")"
  [[ "$fn" != *"enable_service"* ]]
  [ "$(grep -c 'die ' <<<"$fn")" -ge 2 ]
  # The installed names are the ones both units call.
  grep -q '/usr/local/sbin/ceralive-ingest-alias ' "$UNIT"
  grep -q '/usr/local/sbin/ceralive-ingest-alias ' "$GATEWAY_UNIT"
}
