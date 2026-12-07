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
slash-separated segments of `A-Z a-z 0-9 _ . -`, at most 128 characters. A
saved path of `publish/live` is allowed and means "address and port only": the
rule is loaded and the gateway config is left alone.

## Address and port

The publisher has its lease from the device, so the device is its default
gateway and traffic for the saved address already arrives there. A destination
NAT rule in the prerouting hook, matched on the zone interface, hands it to the
gateway's own listener:

```
table ip ceralive_ingest_alias {
	chain prerouting {
		type nat hook prerouting priority dstnat; policy accept;
		iifname "wlan0" ip daddr 172.20.10.1 tcp dport 1935 ct mark set ct mark and 0x000000ff counter dnat to 10.42.0.1:1935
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
- `ct mark and 0x000000ff` takes the flow out of uplink sharing's bookkeeping.
  Sharing marks each new client flow with the uplink it picked and deletes
  conntrack entries by that mark when an uplink drops out. The redirect's entry
  carries the address rewrite, and losing it would break a running publish.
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
gst-launch-1.0 -q srtsrc uri=srt://127.0.0.1:4001?streamid=read:<path> \
  ! srtsink uri=srt://127.0.0.1:4001?streamid=publish:publish/live wait-for-connection=false
```

MediaMTX hands out MPEG-TS there whatever the publisher sent, so the copy does
not parse or re-encode anything and works for H.264 and H.265 alike. It uses
`gst-launch-1.0` and the SRT elements already on the image. There is still one
input slot: a direct publish to `publish/live` and a saved-path publish compete
for it exactly as two direct publishers do.

The additions go after two marker comments in `mediamtx.yml`
(`# @ceralive-ingest-alias:permissions@` and `# @ceralive-ingest-alias:paths@`).
A config without both markers is not extended. MediaMTX reloads the file when
it changes and keeps a feed that is already running; unchanged content is not
rewritten.

## Lifecycle

| Command | When | Effect |
|---|---|---|
| `apply` | unit start and reload | validate, check the zone addresses, `nft -c -f`, refresh the gateway config, `nft -f`; any failure withdraws the alias and fails |
| `render-gateway` | gateway `ExecStartPre` | write the gateway config; an unusable desired state falls back to the plain config and never blocks the gateway |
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
- The copy adds two loopback SRT hops to the saved-path route, so two SRT
  receive buffers of about 120 ms each at the defaults. That figure is from
  the defaults, not a measurement. A direct publish to `publish/live` is
  unaffected.
- The first relay start after boot pays a GStreamer plugin registry scan
  (a few seconds); later starts reuse the registry in the unit's private
  `/tmp`.
- The saved path usually contains the stream key. The rendered config sits in
  the gateway's private runtime directory and this tool never logs a path, but
  MediaMTX names the path in its own journal lines, as it does for
  `publish/live`.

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
  flush, that a changed hotspot address fails closed and that teardown restores
  the plain state.

```
sudo INGEST_ALIAS_TEST_MEDIAMTX=/path/to/mediamtx tests/ingest-alias-netns.sh
```
