# Saved ingest address

A camera or encoder on the device hotspot often has an ingest URL saved that
points somewhere else, for example `rtmp://172.20.10.1:1935/live/<key>` from
the time a phone was the receiver. `ceralive-ingest-alias` makes that saved URL
land in the device's own LAN ingest gateway without touching the publisher.

CeraUI decides, the image carries. CeraUI writes the desired state to
`/run/ceralive/ingest-alias.conf` and starts, reloads or stops
`ceralive-ingest-alias.service`. The tool validates the file and renders the
two artifacts that are image facts: an nftables table and the copy of the
gateway config that MediaMTX runs. Without a desired state nothing changes:
no table, and the gateway runs `/etc/mediamtx.yml` byte for byte.

## Desired state

One record per line, `#` comments allowed:

```
zone <ifname> <device-ipv4-on-that-interface>
endpoint <rtmp|srt> <saved-ipv4> <saved-port> <path>
```

For the example above, with the hotspot on `wlan0` at `10.42.0.1`:

```
zone wlan0 10.42.0.1
endpoint rtmp 172.20.10.1 1935 live/<key>
```

At most four zones and four endpoints. One invalid line rejects the whole
file: the alias is withdrawn and the unit fails. A zone may not be `lo` or a
WAN-class interface (`usb*`, `enx*`, `ww*`, `ppp*`, the classes the ingest
firewall drops). Addresses are unicast IPv4 literals, no host names. A path is
slash-separated segments of `A-Z a-z 0-9 _ . -`, at most 128 characters, and
no segment may be `.` or `..` (MediaMTX refuses such a config and exits). A
saved path of `publish/live` is allowed and means "address and port only": the
rule is loaded and the gateway config is left alone.

A zone is whatever CeraUI's uplink sharing treats as a client zone: a hotspot
or a wired port set to share. A wired port counts from the moment its shared
role is saved, as it does for uplink sharing. The tool checks the name class
and that the interface holds the recorded address, nothing more. A redirect on a zone opens
nothing the gateway does not already offer on that interface, because the
ingest firewall lets the gateway's two ports in on every interface that can be
a zone.

## Address and port

The publisher has its lease from the device, so the device is its default
gateway and traffic for the saved address already arrives there. A destination
NAT rule in the prerouting hook, matched on the zone interface, hands it to the
gateway's own listener:

```
table ip ceralive_ingest_alias {
	chain prerouting {
		type nat hook prerouting priority dstnat; policy accept;
		iifname "wlan0" ip daddr 172.20.10.1 tcp dport 1935 counter dnat to 10.42.0.1:1935
	}

	chain unowned {
		type filter hook prerouting priority dstnat + 1; policy accept;
		iifname "wlan0" ct status dnat ct original ip daddr 172.20.10.1 meta l4proto tcp ct original proto-dst 1935 ct mark set ct mark and 0x000000ff
	}

	chain forward {
		type filter hook forward priority filter; policy accept;
		iifname "wlan0" ip daddr 10.42.0.1 tcp dport 1935 counter drop
		iifname "wlan0" ip daddr 10.42.0.1 udp dport 4001 counter drop
	}
}
```

- The saved address is never added as a local address. The device may use that
  very phone as an uplink, and a local address would capture the device's own
  traffic to the phone's gateway. Prerouting only sees packets that arrive, so
  the device's own traffic is not matched, and every other port on the saved
  address still reaches the phone.
- `dnat to <zone address>` rather than `redirect`: the image kernel builds
  `NFT_NAT` but not `NFT_REDIR`. `apply` refuses when the zone interface does
  not hold the recorded address. The forward chain covers a later change: a
  packet from a zone, addressed to that zone's own recorded address and being
  forwarded, can only be a stale rewrite, so it is dropped instead of being
  routed out an uplink.
- The `unowned` chain takes a rewritten flow out of uplink sharing's
  bookkeeping. Sharing marks each new client flow with the uplink it picked and
  deletes conntrack entries by that mark when an uplink drops out. The
  redirect's entry carries the address rewrite, and losing it would break a
  running publish. Sharing marks in the mangle hook and repeats that for every
  packet of a flow that has no reply yet, while a NAT chain only sees a flow's
  first packet. So the bits are cleared in a filter chain of their own, right
  after the rewrite.
- That chain matches the connection, not the packet: `ct status dnat` and the
  original destination. A connection to the saved address that was open before
  the alias came up was never rewritten. It is still forwarded to the phone,
  it is sharing's flow, and it keeps its mark and with it its route out the
  uplink.
- The table is `ip ceralive_ingest_alias`, disjoint from `inet
  ceralive_ingest_fw` and `inet ceralive_share`. The ingest firewall still
  drops both ingest ports on WAN-class interfaces; a zone cannot be one.
- RTMP rules match TCP and target `:1935`; SRT rules match UDP and target
  `:4001`, whatever port was saved.

## Path

The gateway only takes a publish at `publish/live`, the one path cerastream
reads. A saved path becomes a second, publish-only name. In the copy of the
config the gateway runs (`/run/ceralive-rtmp-gateway/mediamtx.yml`, rendered
by the unit's `ExecStartPre` and refreshed by `apply`), each saved path gets:

- a publish permission for anyone, the same anonymous LAN posture as
  `publish/live`, behind the same ingress firewall;
- a read permission for `127.0.0.1` only. A LAN client still reads nothing but
  `publish/live`;
- a `runOnReady` hook, `ceralive-ingest-alias relay`. MediaMTX starts it when a
  publisher is live on the path and stops it when the publisher leaves.

The relay copies the stream unchanged over the gateway's loopback SRT side:

```
gst-launch-1.0 -q srtsrc "uri=srt://127.0.0.1:4001?streamid=read:<path>&latency=20" \
  ! srtsink "uri=srt://127.0.0.1:4001?streamid=publish:publish/live&latency=20" wait-for-connection=false
```

Both connections ask for an SRT latency of 20 ms instead of the elements'
default of 125 ms, which takes about 130 ms off this route (see Limits). SRT
settles on the larger of both ends' values and the gateway keeps its own
120 ms, so the SRT buffers and their loss recovery stay about as they were.
The gain is in the relay's own pipeline.

MediaMTX hands out MPEG-TS there whatever the publisher sent, so the copy does
not parse or re-encode anything and works for H.264 and H.265 alike. It uses
`gst-launch-1.0` and the SRT elements already on the image.

There is still one input slot, and MediaMTX gives it to the newest publisher
(its default, unchanged here). A saved-path publish that starts while a direct
publish to `publish/live` is running takes the input from it, as a second
direct publisher would. The relay is restarted while its publisher stays, so a
saved-path publisher that loses the input takes it back after MediaMTX's
restart pause. Two publishers that both keep reconnecting keep taking it from
each other, with or without a saved path. Use one at a time.

The rendered file is staged in `/run/ceralive`, which only root can write, and
renamed into the gateway's runtime directory. That directory belongs to the
gateway's unprivileged user, so the tool creates and opens nothing in it; a
link or directory planted at the config's name is replaced or refused, never
written through. The directory is mode 0750: the copy can name a saved path.

The additions go after two marker comments in `mediamtx.yml`
(`# @ceralive-ingest-alias:permissions@` and `# @ceralive-ingest-alias:paths@`).
A config without both markers is not extended. MediaMTX reloads the file when
it changes and keeps a feed that is already running; unchanged content is not
rewritten.

## Lifecycle

| Command | When | Effect |
|---|---|---|
| `apply` | unit start and reload | validate, check the zone addresses, `nft -c -f`, refresh the gateway config, `nft -f`, refresh the gateway config again (a gateway that started before the table was loaded wrote the plain one); any failure withdraws the alias and fails |
| `render-gateway` | gateway `ExecStartPre` | write the gateway config; the saved paths are added only while the alias table is loaded. A desired state `apply` would refuse (an invalid line, a zone without its address) or did not load falls back to the plain config and never blocks the gateway |
| `teardown` | unit stop | delete the table, restore the plain gateway config |
| `relay` | MediaMTX `runOnReady` | copy `$MTX_PATH` into `publish/live` |

The unit is not enabled and has no `[Install]` section: the desired state
lives on `/run` and is written at runtime, so there is nothing to apply at
boot. After a reboot the gateway comes up with the plain config until CeraUI
writes the file again.

## Limits

- The publisher must use the device as its gateway (a DHCP lease from the
  hotspot). A publisher with a static address in the old subnet sends ARP for
  the saved address instead of routing to it; that needs proxy ARP and a return
  route and is not covered.
- A saved address inside the zone's own subnet is not covered for the same
  reason: the publisher resolves it on the link.
- IPv4 literals only. A saved host name is the publisher's DNS question, not a
  routing one.
- SRT works when the saved stream id has the MediaMTX form
  `publish:<path>`. Other stream id conventions are not translated.
- The relay carries what MPEG-TS carries: H.264, H.265, AAC, Opus, MP3, AC-3.
  A track MediaMTX cannot put into MPEG-TS (AV1 or VP9 over enhanced RTMP) is
  left out on the saved-path route.
- Permissions in MediaMTX are per path, not per protocol or address. A saved
  path can therefore also be published over the other protocol and on the
  device's own address, by anyone who can reach the gateway and knows the
  path, as `publish/live` can.
- Removing an endpoint (or switching its protocol off in CeraUI) stops new
  redirected connections. A publish that is already running keeps its
  connection until it ends, as a direct publish does when its protocol is
  switched off while the other one keeps the gateway running.
- `publish/live` keeps the read permission it has in the committed config. The
  loopback-only read rule applies to the saved path, not to the fixed one.
- The copy adds two loopback SRT hops to the saved-path route, and they cost
  about 270 ms. Measured on a Rock 5B+ with a Wi-Fi client on the hotspot
  publishing H.264 720p30 to the saved URL and a frame number stamped into
  the picture: the stream is on `publish/live` 268, 268 and 300 ms (median of
  each 40 s run, about 1000 frames, none lost) after it is on the saved path.
  With GStreamer's default SRT latency of 125 ms on both connections the same
  figure was about 400 ms (380 to 437 ms over six runs, RTMP and SRT
  publishers alike), which is why the relay sets `latency=20` on both. A
  latency of 0 gave 255 and 274 ms, so the rest is not the relay's setting.
  It fits the gateway's side of the two connections: SRT uses the larger of
  both ends' latencies, and the gateway's is 120 ms. That part has not been
  measured on its own. The 20 ms runs lasted 40 s each and had the encoder
  idle. A direct publish to `publish/live` is unaffected.
- The first relay start after boot pays a GStreamer plugin registry scan:
  3.2 s from the publish being accepted to the copy arriving on
  `publish/live`, against about 0.45 s for a later start and about 1 s for
  the first one after a gateway restart. Later starts reuse the registry in
  the unit's private `/tmp`.
- The saved path usually contains the stream key. The rendered config sits in
  the gateway's runtime directory (mode 0750) and this tool never logs a path.
  MediaMTX names the path in its own journal lines, and the relay's command
  line carries it while it runs. CeraUI masks saved paths of two segments or
  more (`live/<key>`) in the logs it shows and exports. A path of a single
  segment is treated as a name and is not masked, so a key saved that way
  shows. `journalctl` on the device shows every path as it is.

## Tests

- `tests/ingest-alias.bats` (default gate, no privilege): validation, the
  rendered ruleset and gateway config, refusal and withdrawal order, both unit
  contracts and the installer wiring. `nft` and `ip` are stand-ins.
- `tests/ingest-alias-netns.sh` (opt-in, root): the same tool with the pinned
  MediaMTX in network namespaces: a hotspot client, a phone uplink that owns the
  saved address and a modem-class interface. It publishes RTMP and SRT to the
  saved URL and reads the fixed loopback path, and checks that the device's own
  traffic to the saved address still reaches the phone, that a running direct
  publish survives the config reload, that the flow survives a sharing mark
  flush and an unanswered flow is not marked again, that a connection to the
  phone opened before the alias stays forwarded and keeps its mark, that the
  newest of two
  publishers gets the input, that every name shape the tool accepts loads in
  MediaMTX and a dot segment never reaches it, that a changed hotspot address
  fails closed and that teardown restores the plain state.
- On a device (Rock 5B+, image kernel, the image's arm64 GStreamer and
  MediaMTX): the namespace proof passes as written, and a Wi-Fi client with a
  lease from the hotspot published RTMP, RTMP on a remapped port and SRT to
  the saved URL with the encoder taking each. That run also gave the delay
  figures above.

```
sudo INGEST_ALIAS_TEST_MEDIAMTX=/path/to/mediamtx tests/ingest-alias-netns.sh
```
