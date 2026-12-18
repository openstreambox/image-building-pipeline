#!/bin/bash
#
# Saved ingest address: behavioural proof in private namespaces (root only).
#
# Builds a hotspot client, a phone that is also the device's uplink, and a
# modem-side host around the real ceralive-ingest-alias script, the committed
# gateway config and ingest firewall, the pinned MediaMTX binary and the nft of
# the running kernel. A publisher with a saved URL for the PHONE
# (rtmp://172.20.10.1:1935/live/<key>) must come out of the gateway's fixed
# loopback path, and nothing else may change.
#
#   device (this namespace)   ap0  10.42.0.1/24    hotspot, hands out the lease
#                             up0  172.20.10.2/28  the phone as uplink
#                             usb9 192.0.2.2/24    modem-class uplink
#   camera                    10.42.0.50, default route via 10.42.0.1
#   phone                     172.20.10.1, listens on TCP 1935 itself
#   wan                       192.0.2.1, routes the saved address via the device
#
# OPT-IN, not part of ./run-tests: it needs root, a MediaMTX binary, ffmpeg,
# conntrack and GStreamer's SRT elements. It re-executes itself inside fresh
# PID, mount and network namespaces, so it never touches the host's network and
# never signals a process outside its own PID namespace.
#
#   sudo INGEST_ALIAS_TEST_MEDIAMTX=/path/to/mediamtx tests/ingest-alias-netns.sh
#
# SHELL PROFILE: contract-test (docs/shell-profiles.md): `set -uo pipefail`.

set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIPELINE_DIR="$(cd "${HERE}/.." && pwd)"

if [[ "${INGEST_ALIAS_NETNS_INNER:-}" != "1" ]]; then
  [[ "$(id -u)" -eq 0 ]] || { echo "ingest-alias-netns: needs root (it only works inside its own namespaces)" >&2; exit 2; }
  exec unshare --pid --fork --mount-proc --net --mount \
    env INGEST_ALIAS_NETNS_INNER=1 INGEST_ALIAS_NETNS_OUTER="$(readlink /proc/self/ns/net)" \
    bash "${BASH_SOURCE[0]}" "$@"
fi
# Everything below changes addresses, routes and nftables tables, so it must be
# in the namespace the lines above made. The marker variable alone does not
# prove that (a caller's environment can carry it): the network namespace has
# to differ from the one the outer run recorded, and it has to be a new one,
# which holds a loopback interface and nothing else.
OUTER_NS="${INGEST_ALIAS_NETNS_OUTER:-}"
INNER_NS="$(readlink /proc/self/ns/net)"
LINKS="$(ip -o link show | wc -l)"
if [[ -z "${OUTER_NS}" || "${INNER_NS}" == "${OUTER_NS}" || "${LINKS}" -ne 1 ]]; then
  echo "ingest-alias-netns: not in a network namespace of its own, refusing to run" >&2
  exit 2
fi

MEDIAMTX="${INGEST_ALIAS_TEST_MEDIAMTX:-/usr/local/bin/mediamtx}"
ALIAS="${PIPELINE_DIR}/mkosi/runtime/ingest-alias/ceralive-ingest-alias.sh"
GATEWAY_BASE="${PIPELINE_DIR}/mkosi/runtime/rtmp-gateway/mediamtx.yml"
FIREWALL="${PIPELINE_DIR}/mkosi/runtime/ingest-firewall/ingest-firewall.nft"

for tool in "${MEDIAMTX}" ffmpeg ffprobe nft conntrack gst-launch-1.0 python3 nsenter ip; do
  command -v "${tool}" >/dev/null 2>&1 || { echo "ingest-alias-netns: missing ${tool}" >&2; exit 2; }
done

WORK="$(mktemp -d "${INGEST_ALIAS_TEST_TMPDIR:-${TMPDIR:-/tmp}}/ingest-alias-netns.XXXXXX")"
mkdir -p "${WORK}/run" "${WORK}/gw"
export HOME="${WORK}" TMPDIR="${WORK}"
export CERALIVE_INGEST_ALIAS_CONF="${WORK}/run/ingest-alias.conf"
export CERALIVE_INGEST_ALIAS_RULESET="${WORK}/run/ingest-alias.nft"
export CERALIVE_INGEST_ALIAS_GATEWAY_BASE="${GATEWAY_BASE}"
export CERALIVE_INGEST_ALIAS_GATEWAY_CONFIG="${WORK}/gw/mediamtx.yml"
export CERALIVE_INGEST_ALIAS_STAGE="${WORK}/stage"
export CERALIVE_INGEST_ALIAS_SELF="${ALIAS}"

KEY="s3cr3tKey"
SAVED="172.20.10.1"
ELSEWHERE="198.51.100.7" # an address nobody owns here (TEST-NET-2)
FAILS=0
PIDS=()

pass() { printf 'ok    %s\n' "$*"; }
fail() { printf 'FAIL  %s\n' "$*"; FAILS=$((FAILS + 1)); }
check() { # check <description> <command...>
  local what="$1"; shift
  if "$@"; then pass "${what}"; else fail "${what}"; fi
}
note() { printf '      %s\n' "$*"; }

cleanup() {
  local pid
  for pid in "${PIDS[@]+"${PIDS[@]}"}"; do kill "${pid}" 2>/dev/null; done
  wait 2>/dev/null
  if [[ "${INGEST_ALIAS_TEST_KEEP:-}" == "1" ]]; then
    echo "kept ${WORK}"
  else
    rm -rf -- "${WORK}"
  fi
}
trap cleanup EXIT

# --- namespaces ---------------------------------------------------------------
# Each helper namespace is held open by one sleeping process. Started in this
# shell (not a command substitution, which would wait on the sleeper's stdout).
unshare --net sleep infinity >/dev/null 2>&1 & CAM="$!";   PIDS+=("${CAM}")
unshare --net sleep infinity >/dev/null 2>&1 & PHONE="$!"; PIDS+=("${PHONE}")
unshare --net sleep infinity >/dev/null 2>&1 & WAN="$!";   PIDS+=("${WAN}")
sleep 0.3
in_ns() { local pid="$1"; shift; nsenter -t "${pid}" -n -- "$@"; }

ip link set lo up
ip link add ap0 type veth peer name eth0 netns "${CAM}"
ip link add up0 type veth peer name eth0 netns "${PHONE}"
ip link add usb9 type veth peer name eth0 netns "${WAN}"
ip addr add 10.42.0.1/24 dev ap0;    ip link set ap0 up
ip addr add 172.20.10.2/28 dev up0;  ip link set up0 up
ip addr add 192.0.2.2/24 dev usb9;   ip link set usb9 up
ip route add default via 172.20.10.1 dev up0
sysctl -qw net.ipv4.ip_forward=1

in_ns "${CAM}" ip link set lo up
in_ns "${CAM}" ip addr add 10.42.0.50/24 dev eth0
in_ns "${CAM}" ip link set eth0 up
in_ns "${CAM}" ip route add default via 10.42.0.1
in_ns "${PHONE}" ip link set lo up
in_ns "${PHONE}" ip addr add 172.20.10.1/28 dev eth0
in_ns "${PHONE}" ip link set eth0 up
in_ns "${WAN}" ip link set lo up
in_ns "${WAN}" ip addr add 192.0.2.1/24 dev eth0
in_ns "${WAN}" ip link set eth0 up
in_ns "${WAN}" ip route add 172.20.10.0/28 via 192.0.2.2

# The committed ingest firewall, and the shape of CeraUI's sharing ruleset: it
# marks every new hotspot flow with the uplink it picked (packet and conntrack
# mark), routes by that mark, and masquerades it out the uplink.
nft -f "${FIREWALL}"
SHARE_MARK="0xca000100"
nft -f - <<EOF
table inet ceralive_share {
	chain prerouting {
		type filter hook prerouting priority mangle; policy accept;
		iifname "ap0" ip saddr 10.42.0.0/24 ct state established,related ct mark & 0xffffff00 == ${SHARE_MARK} meta mark set meta mark & 0x000000ff | ${SHARE_MARK}
		iifname "ap0" ip saddr 10.42.0.0/24 ct state new ct mark & 0xff000000 != 0xca000000 meta mark set meta mark & 0x000000ff | ${SHARE_MARK} ct mark set ct mark & 0x000000ff | ${SHARE_MARK}
	}
	chain postrouting {
		type nat hook postrouting priority srcnat; policy accept;
		iifname "ap0" ip saddr 10.42.0.0/24 ct mark & 0xffffff00 == ${SHARE_MARK} oifname "up0" masquerade
	}
}
EOF
ip rule add priority 110 fwmark "${SHARE_MARK}/0xffffff00" lookup 30001
ip route add default via 172.20.10.1 dev up0 table 30001

# The phone answers on the saved port itself, so "who got the connection" is
# visible from the first bytes. It hangs up on anything a publisher sends, as
# a phone without an ingest does; only a client that asks with "hold" stays
# connected and gets every later line acknowledged.
in_ns "${PHONE}" python3 -c '
import selectors, socket
sel = selectors.DefaultSelector()
for port in (1935, 8080):
    s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("0.0.0.0", port)); s.listen(16); sel.register(s, selectors.EVENT_READ)
listeners = set(sel.get_map().keys())
held = set()
while True:
    for key, _ in sel.select():
        if key.fd in listeners:
            c, _ = key.fileobj.accept()
            try: c.sendall(b"PHONE\n")
            except OSError: c.close(); continue
            sel.register(c, selectors.EVENT_READ)
            continue
        c = key.fileobj
        try: data = c.recv(64)
        except OSError: data = b""
        if data and c in held:
            try: c.sendall(b"ACK " + data)
            except OSError: data = b""
        elif data == b"hold\n":
            held.add(c)
        else:
            data = b""
        if not data:
            held.discard(c); sel.unregister(c); c.close()
' &
PIDS+=("$!")

# A client connection to the phone on the saved address and port that is opened
# before the alias exists and stays open: hold_open sends one line whenever
# <dir>/send appears and writes the answer to <dir>/answer.
hold_open() { # hold_open <ns> <host> <port> <source-port> <dir>
  in_ns "$1" python3 -c '
import os, socket, sys, time
host, port, sport, d = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), sys.argv[4]
s = socket.socket(); s.bind(("0.0.0.0", sport)); s.settimeout(3)
s.connect((host, port)); first = s.recv(16); s.sendall(b"hold\n")
open(os.path.join(d, "first"), "wb").write(first)
while True:
    if os.path.exists(os.path.join(d, "send")):
        os.unlink(os.path.join(d, "send"))
        try:
            s.sendall(b"still here\n"); answer = s.recv(64)
        except OSError:
            answer = b"NONE"
        open(os.path.join(d, "answer"), "wb").write(answer)
    time.sleep(0.1)
' "$2" "$3" "$4" "$5" &
  PIDS+=("$!")
}

who_answers() { # who_answers <ns-pid|self> <host> <port> -> PHONE, OTHER or NONE
  local where="$1" code
  code='import socket,sys
try:
    s = socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=2)
except OSError:
    print("NONE"); raise SystemExit
s.settimeout(1.5)
try:
    data = s.recv(16)
except OSError:
    data = b""
print("PHONE" if data.startswith(b"PHONE") else "OTHER")'
  if [[ "${where}" == "self" ]]; then python3 -c "${code}" "$2" "$3"
  else in_ns "${where}" python3 -c "${code}" "$2" "$3"; fi
}

# --- gateway ------------------------------------------------------------------
"${ALIAS}" render-gateway >"${WORK}/render.log" 2>&1 || { cat "${WORK}/render.log"; echo "render-gateway failed" >&2; exit 1; }
check "without an alias the gateway runs the committed config byte for byte" \
  cmp -s "${GATEWAY_BASE}" "${WORK}/gw/mediamtx.yml"
"${MEDIAMTX}" "${WORK}/gw/mediamtx.yml" >"${WORK}/mediamtx.log" 2>&1 &
MTX_PID="$!"; PIDS+=("${MTX_PID}")
sleep 1.5
kill -0 "${MTX_PID}" 2>/dev/null || { cat "${WORK}/mediamtx.log"; echo "gateway did not start" >&2; exit 1; }

publish_rtmp() { # publish_rtmp <ns> <url> <seconds> <log>
  in_ns "$1" ffmpeg -hide_banner -loglevel error -re \
    -f lavfi -i testsrc2=size=640x360:rate=30 -f lavfi -i sine=frequency=440 \
    -c:v libx264 -preset ultrafast -tune zerolatency -g 30 -b:v 800k -c:a aac -b:a 64k \
    -t "$3" -f flv "$2" >"$4" 2>&1
}
publish_srt() {
  in_ns "$1" ffmpeg -hide_banner -loglevel error -re \
    -f lavfi -i testsrc2=size=640x360:rate=30 -f lavfi -i sine=frequency=440 \
    -c:v libx264 -preset ultrafast -tune zerolatency -g 30 -b:v 800k -c:a aac -b:a 64k \
    -t "$3" -f mpegts "$2" >"$4" 2>&1
}
streams() { # codec list of a URL as seen from the device itself, e.g. "h264 aac"
  timeout 10 ffprobe -v error -show_entries stream=codec_name -of csv=p=0 "$1" 2>/dev/null | sort -u | tr '\n' ' '
}
video_frames() { # frames copied from a URL in about 3 s
  timeout 12 ffmpeg -hide_banner -loglevel error -i "$1" -map 0:v -c copy -t 3 -f null - -stats 2>&1 \
    | tr '\r' '\n' | sed -n 's/^frame= *\([0-9]*\).*/\1/p' | tail -n 1
}
has_video_and_audio() { [[ "$1" == *h264* && "$1" == *aac* ]]; }
fixed_path_live() { # wait until the gateway reports a publisher on the fixed path
  local tries log
  for ((tries = 0; tries < 60; tries++)); do
    log="$(tail -n 4 "${WORK}/mediamtx.log")"
    case "${log}" in *"publishing to path 'publish/live'"*) return 0 ;; esac
    sleep 0.25
  done
  return 1
}
FIXED_RTMP="rtmp://127.0.0.1:1935/publish/live"
FIXED_SRT="srt://127.0.0.1:4001?streamid=read:publish/live"

echo "== 1. before: the saved address belongs to the phone"
check "camera reaches the phone on the saved address" \
  test "$(who_answers "${CAM}" "${SAVED}" 1935)" = "PHONE"
publish_rtmp "${CAM}" "rtmp://${SAVED}:1935/live/${KEY}" 2 "${WORK}/pub-before.log"
check "nothing arrives on the fixed path" test -z "$(streams "${FIXED_RTMP}")"
# A camera connection to the phone that is still open when the alias comes up.
mkdir -p "${WORK}/held"
hold_open "${CAM}" "${SAVED}" 1935 40124 "${WORK}/held"
sleep 1
check "a held camera connection to the phone is open before the alias" \
  test "$(cat "${WORK}/held/first" 2>/dev/null)" = "PHONE"

echo "== 2. apply while a direct publisher is live"
publish_rtmp "${CAM}" "rtmp://10.42.0.1:1935/publish/live" 12 "${WORK}/pub-direct.log" &
DIRECT="$!"
sleep 4
cat >"${CERALIVE_INGEST_ALIAS_CONF}" <<EOF
# written by the test in place of CeraUI
zone ap0 10.42.0.1
endpoint rtmp ${SAVED} 1935 live/${KEY}
endpoint rtmp ${SAVED} 1936 live/${KEY}
endpoint srt ${SAVED} 4001 live/${KEY}
EOF
check "apply succeeds" "${ALIAS}" apply
sleep 3
check "the direct publisher kept its connection through the config reload" kill -0 "${DIRECT}"
check "its feed is still on the fixed path" has_video_and_audio "$(streams "${FIXED_RTMP}")"
wait "${DIRECT}"; check "the direct publisher ended normally" test "$?" -eq 0

echo "== 3. the saved address is not a local address"
ADDRS="$(ip -4 -o addr show)"
case "${ADDRS}" in *"${SAVED}/"*) fail "no interface holds the saved address" ;; *) pass "no interface holds the saved address" ;; esac
ROUTE="$(ip route get "${SAVED}")"
case "${ROUTE}" in local*) fail "the device still routes the saved address to the phone" ;; *"dev up0"*) pass "the device still routes the saved address to the phone" ;; *) fail "the device still routes the saved address to the phone (${ROUTE})" ;; esac
check "the device's own connection to the saved address reaches the phone" \
  test "$(who_answers self "${SAVED}" 1935)" = "PHONE"
check "the camera now gets the gateway on the saved address" \
  test "$(who_answers "${CAM}" "${SAVED}" 1935)" = "OTHER"
check "other ports of the saved address still go to the phone" \
  test "$(who_answers "${CAM}" "${SAVED}" 8080)" = "PHONE"
# The connection that was open before the alias was never rewritten. It is
# sharing's flow: it keeps its mark, and with it its route out the uplink.
: >"${WORK}/held/send"
sleep 1
check "the connection opened before the alias still reaches the phone" \
  test "$(cat "${WORK}/held/answer" 2>/dev/null)" = "ACK still here"
FLOW="$(conntrack -L -p tcp --orig-dst "${SAVED}" --orig-port-dst 1935 --orig-port-src 40124 2>/dev/null)"
note "conntrack: ${FLOW}"
case "${FLOW}" in *"src=${SAVED} dst=172.20.10.2 sport=1935"*) pass "it is still forwarded to the phone, not rewritten" ;; *) fail "it is still forwarded to the phone, not rewritten" ;; esac
case "${FLOW}" in *"mark=$((SHARE_MARK)) "*) pass "and it keeps its sharing mark" ;; *) fail "and it keeps its sharing mark" ;; esac

echo "== 4. RTMP with the saved URL, read on the fixed loopback path"
publish_rtmp "${CAM}" "rtmp://${SAVED}:1935/live/${KEY}" 45 "${WORK}/pub-alias.log" &
ALIAS_PUB="$!"
check "the relay brings the saved path onto the fixed path" fixed_path_live
sleep 1
check "RTMP reader on ${FIXED_RTMP} sees H.264 and AAC" has_video_and_audio "$(streams "${FIXED_RTMP}")"
check "SRT reader on the fixed path sees H.264 and AAC" has_video_and_audio "$(streams "${FIXED_SRT}")"
FRAMES="$(video_frames "${FIXED_SRT}")"
check "the SRT reader copies video frames (${FRAMES:-0} in about 3 s)" test "${FRAMES:-0}" -ge 45

FLOW="$(conntrack -L -p tcp --orig-dst "${SAVED}" --orig-port-dst 1935 2>/dev/null)"
note "conntrack: ${FLOW}"
case "${FLOW}" in *"src=10.42.0.1 dst=10.42.0.50 sport=1935"*) pass "the flow is rewritten to the device's hotspot address" ;; *) fail "the flow is rewritten to the device's hotspot address" ;; esac
case "${FLOW}" in *"mark=0 "*) pass "the flow carries no sharing mark" ;; *) fail "the flow carries no sharing mark" ;; esac
conntrack --delete --mark "${SHARE_MARK}/0xffffff00" >/dev/null 2>&1
sleep 2
check "the publisher survives a sharing flush of that uplink's flows" kill -0 "${ALIAS_PUB}"
FLOW="$(conntrack -L -p tcp --orig-dst "${SAVED}" --orig-port-dst 1935 2>/dev/null)"
case "${FLOW}" in *"ESTABLISHED src=10.42.0.50 dst=${SAVED} "*"src=10.42.0.1 dst=10.42.0.50 sport=1935"*) pass "its rewritten conntrack entry is still there" ;; *) fail "its rewritten conntrack entry is still there" ;; esac
FRAMES="$(video_frames "${FIXED_SRT}")"
check "frames keep arriving after the flush (${FRAMES:-0})" test "${FRAMES:-0}" -ge 45
check "a LAN client cannot read the saved path" \
  test -z "$(in_ns "${CAM}" timeout 6 ffprobe -v error -show_entries stream=codec_name -of csv=p=0 "rtmp://10.42.0.1:1935/live/${KEY}" 2>/dev/null)"
wait "${ALIAS_PUB}"; check "the alias publisher ended normally" test "$?" -eq 0
sleep 2
check "the relay stopped with its publisher" test -z "$(pgrep -f 'gst-launch-1.0.*streamid=read:live/' || true)"

echo "== 5. other keys, the remapped port, SRT"
publish_rtmp "${CAM}" "rtmp://${SAVED}:1935/live/wrongKey" 6 "${WORK}/pub-wrong.log"
check "a different key is refused" test "$?" -ne 0
publish_rtmp "${CAM}" "rtmp://${SAVED}:1936/live/${KEY}" 12 "${WORK}/pub-remap.log" &
REMAP="$!"; fixed_path_live; sleep 1
check "saved port 1936 lands on the gateway's 1935" has_video_and_audio "$(streams "${FIXED_SRT}")"
wait "${REMAP}"
sleep 1
publish_srt "${CAM}" "srt://${SAVED}:4001?streamid=publish:live/${KEY}" 12 "${WORK}/pub-srt.log" &
SRT_PUB="$!"; fixed_path_live; sleep 1
check "an SRT publisher with the saved address and stream id is read on the fixed path" \
  has_video_and_audio "$(streams "${FIXED_SRT}")"
wait "${SRT_PUB}"

echo "== 5a. a flow with no reply yet, and two publishers at once"
# Sharing marks a flow again on every packet until a reply is seen. Two
# datagrams from one socket to the saved SRT endpoint, which the gateway does
# not answer, stay such a flow.
in_ns "${CAM}" python3 -c '
import socket, sys, time
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(("0.0.0.0", 40123))
for _ in range(2):
    s.sendto(b"not an srt handshake", (sys.argv[1], 4001)); time.sleep(0.4)
' "${SAVED}"
FLOW="$(conntrack -L -p udp --orig-dst "${SAVED}" --orig-port-dst 4001 --orig-port-src 40123 2>/dev/null)"
note "conntrack: ${FLOW}"
case "${FLOW}" in *"[UNREPLIED]"*"dst=10.42.0.50 sport=4001"*) pass "the second packet of an unanswered flow went through the rewrite" ;; *) fail "the second packet of an unanswered flow went through the rewrite" ;; esac
case "${FLOW}" in *"mark=0 "*) pass "and the flow still carries no sharing mark" ;; *) fail "and the flow still carries no sharing mark" ;; esac
# The gateway has one input and gives it to the newest publisher. A saved-path
# publisher that starts while a direct one is live takes it, as a second direct
# publisher would.
publish_rtmp "${CAM}" "rtmp://10.42.0.1:1935/publish/live" 30 "${WORK}/pub-first.log" &
FIRST="$!"; fixed_path_live; sleep 1
publish_rtmp "${CAM}" "rtmp://${SAVED}:1935/live/${KEY}" 10 "${WORK}/pub-second.log" &
SECOND="$!"
sleep 5
check "the saved-path publisher that came second is publishing" kill -0 "${SECOND}"
check "the direct publisher that was first lost the input" bash -c "! kill -0 ${FIRST} 2>/dev/null"
check "the fixed path carries a feed" has_video_and_audio "$(streams "${FIXED_SRT}")"
wait "${FIRST}" 2>/dev/null
wait "${SECOND}"; check "the saved-path publisher ended normally" test "$?" -eq 0
sleep 2
check "its relay is gone again" test -z "$(pgrep -f 'gst-launch-1.0.*streamid=read:' || true)"

echo "== 5b. a changed list: the device's own address with another path, another address with the fixed path"
sleep 1
cat >"${CERALIVE_INGEST_ALIAS_CONF}" <<EOF
zone ap0 10.42.0.1
endpoint rtmp ${SAVED} 1935 live/${KEY}
endpoint rtmp 10.42.0.1 1935 own/${KEY}
endpoint rtmp ${ELSEWHERE} 1935 publish/live
EOF
check "the changed list applies" "${ALIAS}" apply
sleep 2
check "the gateway still runs" kill -0 "${MTX_PID}"
check "a port that left the list reaches the phone again" \
  test "$(who_answers "${CAM}" "${SAVED}" 1936)" != "OTHER"
publish_rtmp "${CAM}" "rtmp://10.42.0.1:1935/own/${KEY}" 12 "${WORK}/pub-own.log" &
OWN_PUB="$!"; fixed_path_live; sleep 1
check "a saved path on the device's own address is read on the fixed path" \
  has_video_and_audio "$(streams "${FIXED_SRT}")"
wait "${OWN_PUB}"
sleep 1
publish_rtmp "${CAM}" "rtmp://${ELSEWHERE}:1935/publish/live" 12 "${WORK}/pub-elsewhere.log" &
ELSE_PUB="$!"; fixed_path_live; sleep 1
check "another address with the fixed path needs the address rewrite only" \
  has_video_and_audio "$(streams "${FIXED_SRT}")"
wait "${ELSE_PUB}"; check "that publisher ended normally" test "$?" -eq 0
check "no relay ran for it" test -z "$(pgrep -f 'gst-launch-1.0.*streamid=read:' || true)"

echo "== 5c. every path shape the tool accepts loads in the gateway"
# MediaMTX exits on a config it refuses, so a path the tool lets through must be
# one this MediaMTX takes. Names with dots that are not dot segments, and the
# longest name.
LONGEST="$(printf 'k%.0s' $(seq 1 123))"
cat >"${CERALIVE_INGEST_ALIAS_CONF}" <<EOF
zone ap0 10.42.0.1
endpoint rtmp ${SAVED} 1935 .hidden/a..b
endpoint rtmp ${SAVED} 1935 live/k.
endpoint rtmp ${SAVED} 1935 live/...
endpoint rtmp ${SAVED} 1935 live/${LONGEST}
EOF
check "the list of edge names applies" "${ALIAS}" apply
sleep 2
check "the gateway took the reload and still runs" kill -0 "${MTX_PID}"
REFUSED="$(grep -c 'invalid path name' "${WORK}/mediamtx.log" || true)"
check "the gateway refused none of the names" test "${REFUSED}" -eq 0
publish_rtmp "${CAM}" "rtmp://${SAVED}:1935/live/k." 8 "${WORK}/pub-edge.log" &
EDGE_PUB="$!"; fixed_path_live; sleep 1
check "a name ending in a dot is published and relayed" has_video_and_audio "$(streams "${FIXED_SRT}")"
wait "${EDGE_PUB}"
for bad in "live/../${KEY}" "live/./${KEY}"; do
  printf 'zone ap0 10.42.0.1\nendpoint rtmp %s 1935 %s\n' "${SAVED}" "${bad}" >"${CERALIVE_INGEST_ALIAS_CONF}"
  "${ALIAS}" apply >"${WORK}/apply-dots.log" 2>&1
  check "a dot segment (${bad}) is refused before it reaches the gateway" test "$?" -ne 0
done
sleep 2
check "the gateway is still up after the refused lists" kill -0 "${MTX_PID}"
cat >"${CERALIVE_INGEST_ALIAS_CONF}" <<EOF
zone ap0 10.42.0.1
endpoint rtmp ${SAVED} 1935 live/${KEY}
EOF
check "the reference list applies again" "${ALIAS}" apply
sleep 1

echo "== 6. the modem side gains nothing"
BEFORE="$(nft list table ip ceralive_ingest_alias)"
check "a modem-side host sent to the saved address is not redirected" \
  test "$(who_answers "${WAN}" "${SAVED}" 1935)" != "OTHER"
check "the redirect counters did not move for it" \
  test "$(nft list table ip ceralive_ingest_alias)" = "${BEFORE}"
check "the ingest firewall still drops the gateway port on the modem interface" \
  test "$(who_answers "${WAN}" 192.0.2.2 1935)" = "NONE"

echo "== 7. the hotspot address changes under a loaded rule"
ip addr del 10.42.0.1/24 dev ap0; ip addr add 10.42.0.2/24 dev ap0
in_ns "${CAM}" ip route replace default via 10.42.0.2
check "the camera's redirected packets are dropped, not forwarded to an uplink" \
  test "$(who_answers "${CAM}" "${SAVED}" 1935)" = "NONE"
DROPS="$(nft list chain ip ceralive_ingest_alias forward)"
case "${DROPS}" in *'tcp dport 1935 counter packets 0 '*) fail "the forward guard counted the drop" ;; *) pass "the forward guard counted the drop" ;; esac
"${ALIAS}" apply >"${WORK}/apply-stale.log" 2>&1
check "apply refuses a zone address the interface no longer holds" test "$?" -ne 0
check "and withdraws the table" bash -c '! nft list table ip ceralive_ingest_alias >/dev/null 2>&1'
"${ALIAS}" render-gateway >"${WORK}/render-stale.log" 2>&1
check "a gateway start in that state renders the committed config" cmp -s "${GATEWAY_BASE}" "${WORK}/gw/mediamtx.yml"
ip addr del 10.42.0.2/24 dev ap0; ip addr add 10.42.0.1/24 dev ap0
in_ns "${CAM}" ip route replace default via 10.42.0.1
check "apply works again once the address is back" "${ALIAS}" apply

echo "== 8. teardown"
check "teardown succeeds" "${ALIAS}" teardown
check "the table is gone" bash -c '! nft list table ip ceralive_ingest_alias >/dev/null 2>&1'
check "the other tables are untouched" bash -c 'nft list table inet ceralive_ingest_fw >/dev/null && nft list table inet ceralive_share >/dev/null'
check "the gateway is back on the committed config" cmp -s "${GATEWAY_BASE}" "${WORK}/gw/mediamtx.yml"
sleep 2
check "the saved address belongs to the phone again" \
  test "$(who_answers "${CAM}" "${SAVED}" 1935)" = "PHONE"
publish_rtmp "${CAM}" "rtmp://10.42.0.1:1935/live/${KEY}" 6 "${WORK}/pub-after.log"
check "the saved path is no longer accepted" test "$?" -ne 0
check "the gateway never restarted" kill -0 "${MTX_PID}"

echo
if [[ "${FAILS}" -eq 0 ]]; then
  echo "ingest-alias-netns: all checks passed"
else
  echo "ingest-alias-netns: ${FAILS} check(s) FAILED"
  echo "--- gateway log (tail)"; tail -n 40 "${WORK}/mediamtx.log"
fi
exit "$((FAILS > 0))"
