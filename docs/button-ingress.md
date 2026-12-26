# Device-bound browser ingress

Partner: [CeraUI #66](https://github.com/openstreambox/CeraUI/pull/66),
`docs/BUTTON-INGRESS.md` at `2e2378236a724dfd5f1c3d49d0b0bdf3ebd8f419`.
Stacked on the power-button change (#19). This front door owns the existing
HTTP/80 and HTTPS/443 origins. It replaces nginx for those origins, uses the
existing per-device TLS certificate, and passes static HTTP, preview and normal
RPC to TCP/18080. There is no browser origin or frontend discovery change.
Preview authentication and RPC authentication remain backend responsibilities.
The self-signed certificate still requires the existing browser trust decision.

## Trust boundary

Each current address gets an exact address + SO_BINDTODEVICE socket; IPv6 also
gets V6ONLY and scope index. There is no wildcard or SO_REUSEPORT listener.
Only IPv4 on an UP ARPHRD_ETHER link with a sysfs hardware device and no master
or virtual link kind is eligible. This includes physical wired and Wi-Fi/AP
interfaces, regardless of their names. Bridges, tunnels, VPNs, loopback, veth
and unknown links stay password-only. Incoming VPN packets addressed to a LAN
address cannot reach the device-bound LAN listener. Routed physical networks
outside the listener's subnet also remain password-only.

### The box's other addresses, on its hotspot

People on the box's own hotspot also reach the page at the box's other IPv4
addresses, for example a bookmark at the cable address. They already have the
same page at the hotspot's address, so nobody new gets in. For every eligible
link that is an access point, one more listener per such address is bound to
**the hotspot's link**. Loopback addresses are left out. Nobody on the other
address's link can use it: a stranger on the cable, on a venue's Wi-Fi or
behind a modem still reaches only the address of the link they arrive on.

- Password-only, always. These listeners never carry button evidence.
- The kernel says what an access point is (nl80211 interface type), not the
  name or address: a radio changes between client and hotspot under one name,
  and a venue's DHCP server can hand out the hotspot's address. It is asked
  with each snapshot, and again for each connection to such a listener. If the
  link is no access point any more, the connection is closed unanswered and the
  listener goes. No answer from the kernel counts as no access point.
- A listener ends with the hotspot's address or link and with the other
  address or its link, in the callback that reads the event, like every basis.
- A failed bind here is logged and neither withholds trusted admission nor
  causes retries.

Dropping the device binding instead would open every address to every link. A
redirect in the packet filter would need network administration rights and make
the connection look like a direct one. A redirect answer would lose the
sign-in and the certificate decision, which browsers keep per address.
An address leaves the box with its cable; then only the hotspot's own address
and the box's name work.

### Events

The netlink subscription precedes the initial snapshot. Each listener address
is a trust basis: interface index, name, admin-up state, Ethernet or not,
enslaved or not, link kind, address family, address and prefix length. Link
type and master are tracked as those eligibility classes, so a move between
two non-Ethernet types or directly between two masters does not retire an
(already password-only) basis; leaving either class does. Both sides of every
accepted connection belong to the basis it arrived on. Each link/address event
is parsed in the callback that reads it, and a basis is retired (listeners
closed, both sides of its connections closed, handlers cancelled) when an
event removes its link or address, changes any of those link facts (including
down, rename and enslavement), changes its prefix length, marks its address
tentative or failed, or is a non-generic link message for its interface. A
removal followed by readdition retires on the removal and never revives.
Events elsewhere, including new interfaces, other addresses on the same
interface and carrier changes, leave established sessions open.
Every event still withholds new trusted admission until a fresh dump is
synchronized with the event stream. That dump also retires any basis it no
longer contains and binds new ones without touching unchanged listeners.
On ENOBUFS, overflow, truncation, interrupted multicast messages, an unknown
message, a malformed message or trust attribute (short, fragmentary or
conflicting duplicate) or any other loss of event continuity, retire **all**
bases and their connections immediately. Rebuild from a fresh netlink subscription
established before a complete address dump; withhold privileged forwarding
until that dump is synchronized with events. An identical address and mask
after a lost remove/readd interval cannot prove continuity and must never
preserve or revive pre-loss evidence. The address dump counts only when `ip`
exits 0 with nothing on stderr; iproute2 reports an interrupted dump there and
may still exit 0. A failed, timed-out or interrupted dump is not lost history:
nothing from it is applied, established sessions stay judged by the
continuous event stream, and trusted admission stays withheld until a later
dump succeeds.
Only a drained, current snapshot enables trusted admission. A failed bind
withholds trusted admission globally and retries reconciliation. Address
removal/readdition, mask changes, renames and interface identity changes cannot
restore a prior connection's evidence. Events are checked again around async
upstream connection establishment: any event between the trusted decision and
the forwarded upgrade voids that grant, even if a refresh has restored
readiness meanwhile. Restart closes every session.

Each accepted request is inspected. Only a GET /ws WebSocket upgrade without a
body or forwarding/reserved metadata can reach a fresh private Unix connection.
Its address is exactly `/ws` or `/ws?ui_build=<build>`, the form the page uses;
any other parameter goes to the ordinary backend, and if the page's address ever
changes, `RPC_TARGET` has to follow or no page has evidence any more.
Forwarded, all X-Forwarded-* (including empty values), Via and
X-Ceralive-Button-Path route to the ordinary backend unchanged. Host and Origin
are preserved. CONNECT, absolute targets, folded/duplicate headers and ambiguous
framing are refused. Ordinary paths never acquire trusted metadata later.
There is no arbitrary destination or proxy CONNECT capability. CeraUI keeps
its relay sender-ID veto and independently checks interface/address evidence
at every button action. Headerless LAN proxies cannot be distinguished from
the local client itself; physical confirmation is still mandatory.

The helper supplies version, accepted peer, exact listener interface and
accepted destination in X-Ceralive-Button-Path only over the protected Unix
endpoint. The runtime directory belongs to the backend service, root:root 0700;
CeraUI #66 creates its socket 0600. ExecStartPre removes only a root-owned socket
from that verified directory, after systemd has stopped the old service.
Unexpected files/symlinks stop startup. Missing Unix ingress falls back to
ordinary password-only RPC; it cannot authorize button operations.

Limits: 128 admitted connections, 16 KiB handshake, 5 s public/header and TLS
handshakes, 3 s upstream connection, 20 s for the upstream response headers (a
modem's own page may take 15 s), 64 KiB copy blocks, 10 s write drain, service
128 MiB and 1024 descriptors. A browser can pause reads while it asks the
user to save a file. For a successful (200) GET of `/api/logs/bundle` or
`/api/logs/export`, downstream body writes may wait until 60 s after the
response headers or their normal 10 s deadline, whichever comes later.
The confirmation window never restarts and the ticket remains single-use.
The idle limit is 120 s: on `/ws` for each
direction, because the page sends keepalives there; elsewhere for both together,
because a preview or a download only moves one way. Ordinary HTTP asks the
backend to close after one response, and every non-101 final response marks
`Connection: close` for the browser (removing `Keep-Alive` and unfolding any
`obs-fold` continuation lines; a rejected trusted Unix upgrade returns a
framed empty refusal, and a rejected TCP upgrade closes right after its one
framed refusal body) while `1xx` interim responses and accepted `101` WebSocket
upgrades stay untouched. WebSocket pumps terminate both sides together. These
limits need realistic preview/load qualification.

## Service ownership

The helper runs root to traverse the private Unix directory and read the TLS
key, with only CAP_NET_RAW (SO_BINDTODEVICE) and CAP_NET_BIND_SERVICE. It has
no network-administration capability. Its filesystem is read-only; home,
devices, privilege escalation, kernel mutation and control groups are protected.
A separate oneshot has only CAP_NET_ADMIN and owns one nft table, dropping
non-loopback TCP/18080 for IPv4 and IPv6. It never flushes another table.
The backend Requires this fence, receives PORT=18080, and cannot bind any of
its fallback TCP ports (80, 8080, 81). Thus backend port failure cannot steal
the public origin. Stop ordering stops the backend before removing the fence.
The fence is essential because the partner backend binds a wildcard address.
The existing nginx service is masked to avoid port conflicts. TLS first-boot
restart propagates to the helper so hostname/certificate changes take effect.
Two units take port 80 from the helper while the backend is down: the setup
portal stops and restarts it around the access point, and the storage status
fallback conflicts with it (see [attention](attention.md#outputs-and-ownership)).

Older backends without the Unix endpoint remain password-only. No backend
package pin, image build or rollout is implied. Rollback must restore nginx,
remove the backend drop-in and stop the front door/fence together while the
backend is stopped; never remove the fence under a running wildcard backend.

## Qualification

`tests/button-ingress-contract.py` uses synthetic identities/socket failures,
synthetic rtnetlink messages and real Unix/TCP transports; it checks that
established trusted and ordinary sessions survive unrelated link/address
changes and close on changes to their own basis or on lost history. `tests/button-ingress-kernel.py` runs in disposable
network namespaces, accepts a direct veth path then refuses overlapping-address
packets arriving on a second veth. This verifies the real SO_BINDTODEVICE
operation; a veth is deliberately not production-eligible. It then runs the
front door on real kernel rtnetlink events: a session survives a new interface,
another address, removal of another interface and its own MTU change, and
closes on removal of its own address and on its link going down. A phone on a
stand-in hotspot link then opens the page and a WebSocket at the cable address
on 80 and 443, while the cable and modem sides reach only their own address,
also after the address changes and after the radio became a client. The Bats wrapper
requires passwordless isolated namespaces when CERALIVE_RUN_BUTTON_NETNS=required.
It skips with a reason otherwise. No physical board is required.

Before release, on **both ROCK 5B+ and Orange Pi 5 Plus**:

- Verify root directory/socket ownership, firewall IPv4/IPv6 isolation of 18080,
  forbidden fallback ports, stop/start ordering and absence of nginx conflicts.
- Exercise ordinary HTTP, TLS, static assets, preview token enforcement, normal
  password sign-in and authenticated RPC; measure load and idle reconnects.
- Confirm direct Ethernet and Wi-Fi station/AP button admission, physical tap
  confirmation, cancellation and deadline handling. Repeat while live without
  permitting short shutdown. Verify the separate power-board/LED prerequisites.
- With the hotspot on and a cable in, open the page from a phone on the hotspot
  at the cable address on 80 and 443. From the cable side the hotspot's address
  must not answer. Turn the hotspot off: only the link's own listeners remain.
- Try an overlapping-subnet VPN, bridge, IPv6-only client, relay, public reserved
  metadata and LAN proxy with empty/nonempty forwarding headers: no button
  admission. Keep headerless-LAN-proxy limitations explicit.
- Remove/readd the same address between polls; change mask, rename, disconnect,
  and re-enumerate interfaces; restart helper/backend. An old prompt must never
  finish or revive. Induce netlink overflow and bind failure: ordinary login
  should recover while privileged admission remains withheld during uncertainty.
- Observe actual logind/input timings and fallback separately; check image size
  and actual free-slot reserve on the next authorized image build.

English/Spanish release documentation and these measured checks remain release
prerequisites. Host contracts do not establish physical-button, preview load,
LED, image-size or board qualification.
