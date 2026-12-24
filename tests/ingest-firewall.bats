#!/usr/bin/env bats
#
# What the ingress firewall lets through, seen with real packets
# (ingest-firewall-netns.py). A mobile link can carry a public address: the page
# and SSH must not answer strangers there, while a phone on a USB cable, the home
# network and the hotspot keep them.

STRANGERS="public4 carrier4 public6"
NEIGHBOURS="10/8 172.16/12 192.168/16 169.254/16 fc00::/7 fe80::/10"
EITHER="usb0 enx020000000001 eth1"

setup_file() {
  local netns=(unshare -rn)
  unshare -rn true 2>/dev/null || netns=(sudo -n unshare -n)
  command -v nft >/dev/null && "${netns[@]}" true 2>/dev/null || skip "needs nft and network namespaces"
  "${netns[@]}" python3 "$BATS_TEST_DIRNAME/ingest-firewall-netns.py" >"$BATS_FILE_TMPDIR/seen"
}

# every <outcome> <in|out> <links> <kinds of address> <ports>
every() {
  local link kind port
  for link in $3; do for kind in $4; do for port in $5; do
    grep -qxF "$2 $link $kind $port $1" "$BATS_FILE_TMPDIR/seen" \
      || { echo "wanted $1, saw: $(grep -F "$2 $link $kind $port " "$BATS_FILE_TMPDIR/seen")"; return 1; }
  done; done; done
}

@test "nobody reaches the page or SSH through a modem" {
  every silent in "wwan0 ppp0" "$STRANGERS $NEIGHBOURS" "22 80 443"
}

@test "a link that may be a modem, a phone or a network adapter answers its neighbours, not strangers" {
  every refused in "$EITHER" "$STRANGERS" "22 80 443"
  every open in "$EITHER" "$NEIGHBOURS" "22 80 443"
}

@test "the on-board port, Wi-Fi and the hotspot keep the page, SSH and the video ports" {
  every open in "eth0 wlan0" "$STRANGERS $NEIGHBOURS" "22 80 443 1935 srt"
}

@test "video comes from the local network only, also when the modem is called eth1" {
  every silent in "wwan0 ppp0 usb0 enx020000000001" "$STRANGERS $NEIGHBOURS" "1935 srt"
  every refused in eth1 "$STRANGERS" 1935
  every silent in eth1 "$STRANGERS" srt
  every open in eth1 "$NEIGHBOURS" "1935 srt"
}

@test "other ports and the box's own connections pass on every link" {
  every open in "wwan0 ppp0 $EITHER" "$STRANGERS $NEIGHBOURS" 5201
  every open out "wwan0 ppp0 $EITHER eth0 wlan0" "$STRANGERS $NEIGHBOURS" "22 80 443 1935 5201"
}
