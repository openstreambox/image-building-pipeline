#!/usr/bin/python3
"""Bounded, device-bound HTTP/WebSocket front door. Linux, stdlib only."""
import asyncio
import collections
import ipaddress
import json
import logging
from pathlib import Path
import re
import socket
import ssl
import struct
import subprocess

UNIX = '/run/ceralive-button-ingress/rpc.sock'
IP = '/usr/sbin/ip'
MAX_CONNECTIONS = 128
HEADER_LIMIT = 16384
# The page's RPC socket, with or without the build the page names there.
RPC_TARGET = re.compile(r'/ws(\?ui_build=[^&#]*)?')


def eligible(link, physical):
    return (physical and link.get('link_type') == 'ether'
            and 'UP' in link.get('flags', []) and not link.get('master')
            and not link.get('linkinfo', {}).get('info_kind'))


def parse_head(raw):
    if len(raw) > HEADER_LIMIT or not raw.endswith(b'\r\n\r\n'):
        raise ValueError('header size/framing')
    lines = raw[:-4].decode('ascii').split('\r\n')
    method, target, version = lines[0].split(' ')
    if any(ord(c) < 32 or c == '\x7f' for c in lines[0]):
        raise ValueError('request line')
    if version != 'HTTP/1.1' or method == 'CONNECT' or not target.startswith('/') or target.startswith('//'):
        raise ValueError('request target')
    headers = {}
    for line in lines[1:]:
        name, value = line.split(':', 1)
        if not name or any(c not in "!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ" for c in name):
            raise ValueError('header name')
        name = name.lower()
        if name in headers or any(ord(c) < 32 and c != '\t' for c in value) or '\x7f' in value:
            raise ValueError('ambiguous header')
        headers[name] = value.strip()
    if 'host' not in headers or ('transfer-encoding' in headers and 'content-length' in headers):
        raise ValueError('ambiguous framing')
    return method, target, headers


def upgrade(head):
    """A request that can turn its connection into a tunnel."""
    method, _, headers = head
    return (method == 'GET' and headers.get('upgrade', '').lower() == 'websocket'
            and 'upgrade' in [token.strip().lower() for token in headers.get('connection', '').split(',')]
            and 'content-length' not in headers and 'transfer-encoding' not in headers)


def visitor(peer):
    """The peer's address as the backend compares it: no link name."""
    return peer.partition('%')[0]


def source(peer):
    """Who holds a place: one address, or one routed IPv6 network, in which a
    single phone may take any number of addresses."""
    address = ipaddress.ip_address(visitor(peer))
    if address.version == 4 or address.is_link_local:
        return str(address)
    return str(ipaddress.ip_network((address, 64), strict=False))


def replaced(raw, name, value):
    """The request head with exactly one line of this name: ours."""
    start, *lines = raw[:-4].split(b'\r\n')
    lines = [line for line in lines if line.partition(b':')[0].lower() != name.lower()]
    return b'\r\n'.join([start, *lines, name + b': ' + value]) + b'\r\n\r\n'


def response_status(raw):
    """Three-digit HTTP/1.x status code from a response head, or None."""
    line = raw.partition(b'\r\n')[0].split(b' ', 2)
    if len(line) >= 2 and line[0] in (b'HTTP/1.1', b'HTTP/1.0') and len(line[1]) == 3 and line[1].isdigit():
        return int(line[1])
    return None


def interim(raw):
    """A 1xx HTTP/1.1 response other than 101 Switching Protocols."""
    status = response_status(raw)
    return raw.startswith(b'HTTP/1.1 ') and status is not None and 100 <= status < 200 and status != 101


def close_head(raw, empty=False):
    """An HTTP head marked to end after this message, with Keep-Alive removed.

    Replaces any obs-fold in retained headers with a single SP (RFC 9112 §5.2).
    When empty is True, removes upstream body framing and sets Content-Length: 0
    for status codes that allow a body.
    """
    start, *lines = raw[:-4].split(b'\r\n')
    status = response_status(raw)
    drop_names = {b'connection', b'keep-alive'}
    if empty:
        drop_names |= {b'content-length', b'transfer-encoding'}
    kept = []
    drop = False
    for line in lines:
        if line[:1] in (b' ', b'\t'):
            if not drop and kept:
                kept[-1] = kept[-1] + b' ' + line.lstrip(b' \t')
            continue
        drop = line.partition(b':')[0].strip().lower() in drop_names
        if not drop:
            kept.append(line)
    if empty and status not in (204, 304):
        kept.append(b'Content-Length: 0')
    kept.append(b'Connection: close')
    return b'\r\n'.join([start, *kept]) + b'\r\n\r\n'


def response_framing(raw):
    """Framing of a single refused GET response body: ('empty', 0),
    ('chunked', 0), ('length', n), or ('eof', 0)."""
    status = response_status(raw)
    if status in (204, 304):
        return 'empty', 0
    lines = []
    for line in raw[:-4].split(b'\r\n')[1:]:
        if line[:1] in (b' ', b'\t'):
            if lines:
                lines[-1] = lines[-1] + b' ' + line.lstrip(b' \t')
            continue
        lines.append(line)
    te_values = []
    cl_values = []
    for line in lines:
        name, sep, value = line.partition(b':')
        if not sep:
            continue
        key = name.strip().lower()
        if key == b'transfer-encoding':
            te_values.extend(tok.strip().lower() for tok in value.split(b',') if tok.strip())
        elif key == b'content-length':
            cl_values.extend(tok.strip() for tok in value.split(b','))
    if te_values and cl_values:
        raise ValueError('ambiguous response framing')
    if te_values:
        return ('chunked', 0) if te_values[-1] == b'chunked' else ('eof', 0)
    if cl_values:
        if not all(v and v.isdigit() for v in cl_values) or len(set(cl_values)) != 1:
            raise ValueError('response content-length')
        return 'length', int(cl_values[0])
    return 'eof', 0


def privileged(head, direct, peer, cidr):
    _, target, headers = head
    if not direct or not upgrade(head) or not RPC_TARGET.fullmatch(target):
        return False
    if any(k in ('forwarded', 'via', 'x-ceralive-button-path') or k.startswith('x-forwarded-') for k in headers):
        return False
    try:
        address = ipaddress.ip_address(peer)
        return address.version == 4 and not address.is_loopback and address in ipaddress.ip_interface(cidr).network
    except ValueError:
        return False


def bound_socket(family, name, address, port, factory=socket.socket, index=0):
    sock = factory(family, socket.SOCK_STREAM)
    try:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, name.encode() + b'\0')
        if family == socket.AF_INET6:
            sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
        sock.bind((address, port) if family == socket.AF_INET else (address, port, 0, index))
        sock.listen(64)
        sock.setblocking(False)
        return sock
    except BaseException:
        sock.close()
        raise


# rtnetlink multicast messages on the subscribed link/address groups.
RTM_NEWLINK, RTM_DELLINK, RTM_NEWADDR, RTM_DELADDR = 16, 17, 20, 21
IFLA_IFNAME, IFLA_MASTER, IFLA_LINKINFO, IFLA_INFO_KIND = 3, 10, 18, 1
IFA_ADDRESS, IFA_LOCAL, IFA_FLAGS = 1, 2, 8
IFF_UP, ARPHRD_ETHER = 0x1, 1
IFA_F_DADFAILED, IFA_F_TENTATIVE = 0x08, 0x40
# Generic netlink: which links are access points.
NETLINK_GENERIC, GENL_ID_CTRL, CTRL_CMD_GETFAMILY, CTRL_ATTR_FAMILY_ID, CTRL_ATTR_FAMILY_NAME = 16, 16, 3, 1, 2
NL80211_CMD_GET_INTERFACE, NL80211_ATTR_IFINDEX, NL80211_ATTR_IFTYPE, NL80211_IFTYPE_AP = 5, 3, 5, 3


def attributes(data, offset):
    found = {}
    while offset + 4 <= len(data):
        length, kind = struct.unpack_from('=HH', data, offset)
        if length < 4 or offset + length > len(data):
            raise ValueError('netlink attribute')
        found.setdefault(kind & 0x3fff, []).append(data[offset + 4:offset + length])
        offset += (length + 3) & ~3
    if offset < len(data):
        raise ValueError('netlink attribute fragment')
    return found


def single(found, kind, size=0):
    """A trust-relevant attribute: absent, or one well-formed value.

    Unknown attributes are ignored for forward compatibility; a short or
    conflicting encoding of a field the trust basis uses is malformed.
    """
    values = found.get(kind)
    if not values:
        return None
    if len(values[0]) < size or any(value != values[0] for value in values):
        raise ValueError(f'netlink attribute {kind}')
    return values[0]


def identity(link):
    """Link facts a trust basis depends on, from an `ip -j -d` dump entry."""
    return (link['ifname'], 'UP' in link.get('flags', []), link.get('link_type') == 'ether',
            bool(link.get('master')), link.get('linkinfo', {}).get('info_kind'))


def parse_event(kind, body):
    """One rtnetlink event as (index, deleted, family, address, prefixlen, unusable, identity).

    Link events carry family None and the new link identity (None for
    non-generic link families). Address events carry identity None. Anything
    unexpected raises ValueError so the caller treats it as lost history.
    """
    if kind in (RTM_NEWLINK, RTM_DELLINK):
        if len(body) < 16:
            raise ValueError('short link message')
        family, _, link_type, index, flags, _ = struct.unpack_from('=BBHiII', body)
        found = attributes(body, 16)
        current = None
        if family == socket.AF_UNSPEC:
            name = single(found, IFLA_IFNAME, 1)
            if name is None:
                raise ValueError('link without name')
            master = single(found, IFLA_MASTER, 4)
            info = single(attributes(single(found, IFLA_LINKINFO) or b'', 0), IFLA_INFO_KIND)
            current = (name.split(b'\0', 1)[0].decode(), bool(flags & IFF_UP),
                       link_type == ARPHRD_ETHER, master is not None and struct.unpack_from('=I', master)[0] != 0,
                       info.split(b'\0', 1)[0].decode() if info else None)
        return index, kind == RTM_DELLINK, None, None, None, False, current
    if kind in (RTM_NEWADDR, RTM_DELADDR):
        if len(body) < 8:
            raise ValueError('short address message')
        family, prefixlen, flags, _, index = struct.unpack_from('=BBBBI', body)
        found = attributes(body, 8)
        if family not in (socket.AF_INET, socket.AF_INET6):
            return None
        raw = single(found, IFA_LOCAL) or single(found, IFA_ADDRESS)
        if raw is None or len(raw) != (4 if family == socket.AF_INET else 16):
            raise ValueError('address payload')
        extended = single(found, IFA_FLAGS, 4)
        if extended is not None:
            flags = struct.unpack_from('=I', extended)[0]
        return (index, kind == RTM_DELADDR, family, ipaddress.ip_address(raw), prefixlen,
                bool(flags & (IFA_F_TENTATIVE | IFA_F_DADFAILED)), None)
    raise ValueError('unexpected netlink message')


def access_points(indexes):
    """The links among these that the kernel runs as an access point right now.

    Asked of nl80211, because neither a name nor an address tells: a radio
    changes between client and hotspot under one name, and a venue's DHCP
    server can hand out any address, also the hotspot's. No answer means no
    access point; it must never cost the box its other listeners.
    """
    found = set()
    try:
        with socket.socket(socket.AF_NETLINK, socket.SOCK_RAW, NETLINK_GENERIC) as sock:
            sock.settimeout(1)

            def ask(family, command, kind, value):
                body = struct.pack('=BBHHH', command, 1, 0, 4 + len(value), kind) + value
                body += bytes(-len(body) % 4)
                sock.send(struct.pack('=IHHII', 16 + len(body), family, 1, 0, 0) + body)
                reply = sock.recv(65536)
                length, answered = struct.unpack_from('=IH', reply)
                # An error reply: no such family, or not a Wi-Fi link.
                return attributes(reply[:length], 20) if answered == family else {}

            family = single(ask(GENL_ID_CTRL, CTRL_CMD_GETFAMILY, CTRL_ATTR_FAMILY_NAME, b'nl80211\0'),
                            CTRL_ATTR_FAMILY_ID, 2)
            if family is None:
                return found
            for index in indexes:
                mode = single(ask(struct.unpack_from('=H', family)[0], NL80211_CMD_GET_INTERFACE,
                                  NL80211_ATTR_IFINDEX, struct.pack('=I', index)), NL80211_ATTR_IFTYPE, 4)
                if mode is not None and struct.unpack_from('=I', mode)[0] == NL80211_IFTYPE_AP:
                    found.add(index)
    except (OSError, ValueError, struct.error):
        logging.exception('access point query unavailable')
        return set()
    return found


def dump_addresses():
    """A complete address dump, or an exception.

    iproute2 reports an interrupted (NLM_F_DUMP_INTR) dump only on stderr and
    can still exit 0, so anything on stderr makes the dump incomplete.
    """
    result = subprocess.run([IP, '-j', '-d', 'address', 'show'],
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=3)
    if result.returncode or result.stderr:
        raise subprocess.SubprocessError(f'incomplete address dump ({result.returncode}): {result.stderr[:200]!r}')
    return json.loads(result.stdout)


def close_quiet(handle):
    try:
        handle.close()
    except Exception:
        pass


def cancel_quiet(task):
    try:
        task.cancel()
    except Exception:
        pass


def close_writer(writer):
    if writer is None or writer.transport is None:
        return
    try:
        if not writer.is_closing():
            writer.close()
    except Exception:
        pass


def abort_writer(writer):
    """Drop a writer's transport if it is still attached.

    CPython's _SelectorSocketTransport._write_sendmsg can finish closing a
    buffered transport (_loop = None) without incrementing _conn_lost, making
    a trailing abort() raise AttributeError.
    """
    if writer is None:
        return
    transport = writer.transport
    if transport is None:
        return
    try:
        transport.abort()
    except Exception:
        pass


class Basis:
    """One exact listener address and everything accepted through it."""
    def __init__(self, link, addr, physical):
        self.name, self.index = link['ifname'], link['ifindex']
        self.family = socket.AF_INET if addr['family'] == 'inet' else socket.AF_INET6
        self.local = addr['local']
        self.address = ipaddress.ip_address(self.local)
        self.prefixlen = addr['prefixlen']
        self.cidr = f"{self.local}/{self.prefixlen}"
        self.identity = identity(link)
        self.direct = eligible(link, physical) and self.family == socket.AF_INET
        self.key = (self.index, self.family, self.address, self.prefixlen, self.identity, physical)
        self.alive = True
        self.listeners = {}
        self.writers = set()
        self.tasks = set()

    def affected(self, event):
        index, deleted, family, address, prefixlen, unusable, current = event
        if index != self.index:
            return False
        if family is None:
            # Link removal, rename, down, enslavement, type/kind change, or a
            # non-generic (for example bridge port) message for this link.
            return deleted or current != self.identity
        if family != self.family or address != self.address:
            return False
        return deleted or unusable or prefixlen != self.prefixlen

    def admits(self):
        return True

    def retire(self):
        self.alive = False
        listeners = list(self.listeners.values())
        writers = list(self.writers)
        tasks = list(self.tasks)
        self.listeners.clear()
        self.writers.clear()
        self.tasks.clear()
        for listener in listeners:
            close_quiet(listener)
        for writer in writers:
            close_writer(writer)
        for task in tasks:
            cancel_quiet(task)


class GuestBasis(Basis):
    """Another address of the box, answered only for the people on its hotspot.

    They already have the page at the hotspot's own address. The socket is
    bound to the hotspot's link, so nobody on the other address's link gets in
    here, and it never carries button evidence. It ends with either address.
    """
    def __init__(self, hotspot, target):
        self.hotspot, self.target = hotspot, target
        self.name, self.index = hotspot.name, hotspot.index
        self.family, self.local, self.cidr = target.family, target.local, target.cidr
        self.direct = False
        # Without the target's link: two modems can hand out the same address,
        # and the hotspot's link can listen on it only once.
        self.key = (hotspot.key, target.address)
        self.alive = True
        self.listeners = {}
        self.writers = set()
        self.tasks = set()

    def affected(self, event):
        return self.hotspot.affected(event) or self.target.affected(event)

    def admits(self):
        # The radio may have become a client an instant ago.
        return self.index in access_points([self.index])


class FrontDoor:
    def __init__(self, contexts):
        self.bases = {}
        self.epoch = 0
        self.contexts = contexts
        self.tasks = set()
        self.places = {}
        self.trusted_ready = False
        self.dirty = False
        self.events = 0
        self.backend_address = ('127.0.0.1', 18080)
        self.unix_path = UNIX
        self.monitor = socket.socket(socket.AF_NETLINK, socket.SOCK_RAW, socket.NETLINK_ROUTE)
        # Subscribe BEFORE the initial ip dump. Link + IPv4/IPv6 address events.
        self.monitor.bind((0, 1 | 0x10 | 0x100))
        self.monitor.setblocking(False)
        self.pending = None
        self.needs_subscription = False
        self.loop = None

    def resubscribe(self):
        monitor = socket.socket(socket.AF_NETLINK, socket.SOCK_RAW, socket.NETLINK_ROUTE)
        try:
            monitor.bind((0, 1 | 0x10 | 0x100))
            monitor.setblocking(False)
        except BaseException:
            close_quiet(monitor)
            raise
        old = self.monitor
        if self.loop is not None:
            try:
                self.loop.remove_reader(old)
            except Exception:
                pass
        self.monitor = monitor
        close_quiet(old)
        if self.loop is not None:
            self.loop.add_reader(self.monitor, self.event)
        self.needs_subscription = False

    def drain_events(self):
        changed = False
        while True:
            try:
                data, _, flags, _ = self.monitor.recvmsg(262144)
                changed = True
                self.events += 1
                # Any change withholds new trusted admission until a fresh,
                # synchronized snapshot; established sessions are judged below.
                self.trusted_ready = False
                self.dirty = True
                if not data or flags & socket.MSG_TRUNC:
                    raise OSError('netlink truncated')
                events = []
                offset = 0
                while offset < len(data):
                    if len(data) - offset < 16:
                        raise OSError('netlink incomplete header')
                    length, kind, message_flags = struct.unpack_from('=IHH', data, offset)
                    # NLMSG_ERROR/OVERRUN and NLM_F_DUMP_INTR lose continuity.
                    if length < 16 or offset + length > len(data) or kind in (2, 4) or message_flags & 0x10:
                        raise OSError('netlink event history unavailable')
                    events.append(parse_event(kind, data[offset + 16:offset + length]))
                    offset += (length + 3) & ~3
                # Retire exactly the bases an event touches, in the same
                # callback that observed it. Removal then readdition of the
                # same address retires on the removal and never revives.
                for event in events:
                    if event is not None:
                        for basis in tuple(self.bases.values()):
                            if basis.affected(event):
                                self.retire(basis)
            except BlockingIOError:
                return changed
            except (OSError, ValueError, struct.error):
                # ENOBUFS/overflow or an uncertain message: history is lost,
                # so no basis can be shown unchanged. Full invalidation.
                self.needs_subscription = True
                self.event_fence()
                return True

    def event(self):
        if self.drain_events():
            self.schedule()

    def schedule(self):
        if self.pending is None or self.pending.done():
            self.pending = asyncio.create_task(self.reconcile())

    def retire(self, basis):
        if self.bases.get(basis.key) is basis:
            del self.bases[basis.key]
        basis.retire()

    def snapshot(self, links):
        wanted = {}
        for link in links:
            physical = Path('/sys/class/net', link['ifname'], 'device').exists()
            for addr in link.get('addr_info', []):
                # `ip -j` reports address flags as boolean keys.
                if addr.get('family') not in ('inet', 'inet6') or addr.get('tentative') or addr.get('dadfailed'):
                    continue
                basis = Basis(link, addr, physical)
                wanted.setdefault(basis.key, basis)
        addresses = [basis for basis in wanted.values()
                     if basis.family == socket.AF_INET and not basis.address.is_loopback]
        hotspots = [basis for basis in addresses if basis.direct]
        points = access_points({basis.index for basis in hotspots}) if hotspots else ()
        for hotspot in hotspots:
            if hotspot.index in points:
                own = {basis.address for basis in addresses if basis.index == hotspot.index}
                for target in addresses:
                    if target.address not in own:
                        guest = GuestBasis(hotspot, target)
                        wanted.setdefault(guest.key, guest)
        return wanted

    async def reconcile(self):
        self.trusted_ready = False
        self.dirty = False
        failed = False
        try:
            if self.needs_subscription:
                self.resubscribe()
            # Synchronous bounded dumps: no application handler runs between
            # snapshot and event drain. Queued events discard the snapshot;
            # the drain has already retired whatever they touched.
            links = dump_addresses()
            if self.drain_events():
                return
            wanted = self.snapshot(links)
            # Converge: a basis absent from the snapshot (address, mask, link
            # identity or eligibility differ) is retired; unchanged bases keep
            # their listeners and sessions.
            for key, basis in tuple(self.bases.items()):
                if key not in wanted:
                    self.retire(basis)
            for key, basis in wanted.items():
                self.bases.setdefault(key, basis)
            epoch = self.epoch
            for basis in tuple(self.bases.values()):
                for port, context in self.contexts:
                    if not basis.alive or port in basis.listeners:
                        continue
                    try:
                        sock = bound_socket(basis.family, basis.name, basis.local, port, index=basis.index)
                        server = await asyncio.start_server(
                            lambda r, w, b=basis, c=context: self.accept(r, w, b, c),
                            sock=sock, limit=HEADER_LIMIT)
                        if epoch != self.epoch:
                            close_quiet(server)
                            return
                        if not basis.alive:
                            close_quiet(server)
                            continue
                        basis.listeners[port] = server
                    except OSError:
                        # A guest listener says nothing about the direct ones.
                        failed = failed or not isinstance(basis, GuestBasis)
                        logging.exception('listener unavailable for %s %s:%s', basis.name, basis.local, port)
            if not self.drain_events() and not self.dirty:
                self.trusted_ready = not failed
        except (OSError, ValueError, KeyError, subprocess.SubprocessError):
            # A failed or interrupted dump is not lost event history:
            # established sessions stay judged by the continuous event stream,
            # and trusted admission stays withheld until a later dump succeeds.
            self.trusted_ready = False
            logging.exception('listener reconciliation unavailable')
        finally:
            loop = asyncio.get_running_loop()
            loop.call_later(2, self.retry)
            if self.dirty:
                loop.call_later(0.1, self.schedule)

    def event_fence(self):
        self.trusted_ready = False
        self.epoch += 1
        for basis in tuple(self.bases.values()):
            self.retire(basis)
        for task in tuple(self.tasks):
            cancel_quiet(task)

    def retry(self):
        # Retry partial bind/dump failures; unchanged snapshots need no churn.
        if not self.bases or not self.trusted_ready:
            self.schedule()

    def place(self, task, writer, owner):
        """Take one of the places. When all are taken, the source with the most
        gives up its newest one, unless the newcomer would then hold as many."""
        if len(self.places) >= MAX_CONNECTIONS:
            held = collections.Counter(who for who, _ in self.places.values())
            largest, count = held.most_common(1)[0]
            if count <= held[owner] + 1:
                return False
            newest = next(t for t in reversed(self.places) if self.places[t][0] == largest)
            _, victim = self.places.pop(newest)
            try:
                abort_writer(victim)
            finally:
                cancel_quiet(newest)
        self.places[task] = owner, writer
        return True

    async def accept(self, reader, writer, basis, context=None):
        task = asyncio.current_task()
        if basis.alive and not basis.admits():
            self.retire(basis)
            self.schedule()
        address = writer.get_extra_info('peername')
        # No address: the visitor hung up before its turn came.
        if not basis.alive or not address or not self.place(task, writer, source(address[0])):
            close_writer(writer)
            return
        try:
            await self._serve(reader, writer, basis, context, task, address[0])
        finally:
            try:
                abort_writer(writer)
            finally:
                self.places.pop(task, None)

    async def _serve(self, reader, writer, basis, context, task, peer):
        backend = None
        pumps = []
        rpc = False
        opened = not context
        moved = 0
        async def pump(source, sink, half_close=False, confirm_until=None):
            nonlocal moved
            while True:
                before = moved
                try:
                    data = await asyncio.wait_for(source.read(65536), 120)
                except asyncio.TimeoutError:
                    # A preview or download only moves one way. A page's RPC
                    # socket sends keepalives: silence there is a gone phone.
                    if rpc or moved == before:
                        raise
                    continue
                if not data:
                    if half_close and sink.can_write_eof() and not sink.is_closing():
                        try:
                            sink.write_eof()
                        except OSError:
                            pass
                    return
                moved += 1
                sink.write(data)
                drain_limit = 10
                if confirm_until is not None:
                    drain_limit = max(drain_limit, confirm_until - asyncio.get_running_loop().time())
                await asyncio.wait_for(sink.drain(), drain_limit)

        async def pump_exact(source, sink, remaining):
            nonlocal moved
            while remaining > 0:
                data = await asyncio.wait_for(source.read(min(65536, remaining)), 120)
                if not data:
                    raise asyncio.IncompleteReadError(b'', remaining)
                remaining -= len(data)
                moved += 1
                sink.write(data)
                await asyncio.wait_for(sink.drain(), 10)

        async def pump_chunked(source, sink):
            nonlocal moved
            while True:
                line = await asyncio.wait_for(source.readuntil(b'\r\n'), 120)
                size_token = line[:-2].split(b';', 1)[0].strip()
                if not size_token or any(c not in b'0123456789abcdefABCDEF' for c in size_token):
                    raise ValueError('chunk size')
                size = int(size_token, 16)
                moved += 1
                sink.write(line)
                await asyncio.wait_for(sink.drain(), 10)
                if size == 0:
                    break
                await pump_exact(source, sink, size)
                crlf = await asyncio.wait_for(source.readexactly(2), 120)
                if crlf != b'\r\n':
                    raise ValueError('chunk framing')
                sink.write(crlf)
                await asyncio.wait_for(sink.drain(), 10)
            while True:
                line = await asyncio.wait_for(source.readuntil(b'\r\n'), 120)
                moved += 1
                sink.write(line)
                await asyncio.wait_for(sink.drain(), 10)
                if line == b'\r\n':
                    return

        try:
            self.tasks.add(task)
            basis.tasks.add(task)
            basis.writers.add(writer)
            if context:
                # Here, not in the listener: an unfinished handshake costs as
                # much as a page, so it needs a place too. Nothing may await
                # before this, or the first bytes are read as plain text.
                try:
                    await writer.start_tls(context, ssl_handshake_timeout=5)
                except BaseException as error:
                    # The error holds its frames and they hold the error. That
                    # ring keeps 300 kB per failed handshake until a collection.
                    held = error
                    while held:
                        held.__traceback__ = None
                        held = held.__context__
                    raise
                if writer.transport is None:
                    return
                opened = True
            raw = await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'), 5)
            head = parse_head(raw)
            rpc = head[1].partition('?')[0] == '/ws'
            tunnel = upgrade(head)
            local = writer.get_extra_info('sockname')[0]
            if self.drain_events():
                self.schedule()
            trusted = privileged(head, basis.direct and self.trusted_ready, peer, basis.cidr)
            seen = self.events
            if not basis.alive:
                return
            if trusted:
                try:
                    upstream, backend = await asyncio.wait_for(asyncio.open_unix_connection(self.unix_path, limit=HEADER_LIMIT), 3)
                except (OSError, asyncio.TimeoutError):
                    trusted = False
            if trusted:
                evidence = json.dumps(dict(version=1, peer=peer, interface=basis.name, local=local), separators=(',', ':'))
                raw = raw[:-2] + b'X-Ceralive-Button-Path: ' + evidence.encode() + b'\r\n\r\n'
            else:
                upstream, backend = await asyncio.wait_for(asyncio.open_connection(*self.backend_address, limit=HEADER_LIMIT), 3)
                # The backend takes password checks in turn by visitor.
                raw = replaced(raw, b'X-Ceralive-Peer', visitor(peer).encode())
                # Ordinary HTTP is one request per connection. An ordinary WS
                # remains ordinary for its entire lifetime, never reclassified.
                if not tunnel:
                    raw = close_head(raw)
            basis.writers.add(backend)
            if self.drain_events():
                self.schedule()
            if not basis.alive:
                return
            # The grant was made on the snapshot current at the decision. Any
            # event while the private connection opened voids it, even if a
            # refresh has since restored readiness.
            if trusted and (self.events != seen or not self.trusted_ready):
                return
            backend.write(raw)
            await asyncio.wait_for(backend.drain(), 5)
            request_pump = None
            if not tunnel:
                # HTTP POST bodies must flow before the backend can respond.
                request_pump = asyncio.create_task(pump(reader, backend, half_close=True))
                pumps.append(request_pump)
            # Inspect upstream response before tunnelling: no second HTTP request
            # may reach the backend after a rejected upgrade, unseen by us.
            # A modem's own page, fetched for the browser, may take 15 s.
            deadline = asyncio.get_running_loop().time() + 20
            for _ in range(16):
                remaining = deadline - asyncio.get_running_loop().time()
                if remaining <= 0:
                    raise asyncio.TimeoutError()
                response = await asyncio.wait_for(upstream.readuntil(b'\r\n\r\n'), remaining)
                if interim(response):
                    if trusted:
                        return
                    writer.write(response)
                    await asyncio.wait_for(writer.drain(), 5)
                    continue
                break
            else:
                raise ValueError('too many interim responses')
            accepted = tunnel and response.startswith(b'HTTP/1.1 101 ')
            refusal_framing = None
            if not accepted:
                if tunnel and not trusted:
                    refusal_framing = response_framing(response)
                # Tell the browser too, or it sends its next request into a closing line.
                # On the trusted Unix path a refusal ends immediately with no upstream body.
                response = close_head(response, empty=trusted)
            writer.write(response)
            await asyncio.wait_for(writer.drain(), 5)
            if trusted and not accepted:
                return
            if tunnel and not accepted:
                # Refused on TCP: deliver the single framed refusal body without
                # forwarding any client bytes, then close both sides at once.
                kind, length = refusal_framing
                if kind == 'length':
                    await pump_exact(upstream, writer, length)
                elif kind == 'chunked':
                    await pump_chunked(upstream, writer)
                elif kind == 'eof':
                    await pump(upstream, writer)
                return
            if tunnel and accepted:
                pumps.append(asyncio.create_task(pump(reader, backend)))
            # Safari can pause reads while the user confirms a download. Give
            # that prompt one window, without extending every stalled write.
            confirm_until = None
            if (not tunnel and head[0] == 'GET' and response_status(response) == 200
                    and head[1].partition('?')[0] in ('/api/logs/bundle', '/api/logs/export')):
                confirm_until = asyncio.get_running_loop().time() + 60
            down = asyncio.create_task(pump(upstream, writer, confirm_until=confirm_until))
            pumps.append(down)
            done, _ = await asyncio.wait(pumps, return_when=asyncio.FIRST_COMPLETED)
            if request_pump is not None and down not in done and not request_pump.cancelled() and request_pump.exception() is None:
                await down
        except (OSError, ValueError, asyncio.TimeoutError, asyncio.IncompleteReadError, asyncio.LimitOverrunError):
            pass
        finally:
            try:
                for p in pumps:
                    cancel_quiet(p)
                for w in (writer, backend):
                    if w:
                        close_writer(w)
                        basis.writers.discard(w)
                basis.tasks.discard(task)
                self.tasks.discard(task)
                try:
                    await asyncio.gather(*pumps, return_exceptions=True)
                    # A visitor that never takes the end keeps its place till then.
                    # A failed handshake has no end to take, nor any word of it.
                    if opened and writer.transport is not None:
                        await asyncio.wait_for(writer.wait_closed(), 30)
                except (OSError, asyncio.TimeoutError):
                    pass
                finally:
                    abort_writer(writer)
            finally:
                basis.writers.discard(writer)
                if backend:
                    basis.writers.discard(backend)
                basis.tasks.discard(task)
                self.tasks.discard(task)

    async def run(self):
        self.loop = asyncio.get_running_loop()
        self.loop.add_reader(self.monitor, self.event)
        self.schedule()
        try:
            await asyncio.Future()
        finally:
            try:
                self.event_fence()
            finally:
                try:
                    self.loop.remove_reader(self.monitor)
                except Exception:
                    pass
                close_quiet(self.monitor)


def main():
    logging.basicConfig(level=logging.INFO)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    directory = Path('/data/ceralive/tls')
    if not directory.is_dir():
        directory = Path('/etc/ceralive/tls')
    context.load_cert_chain(directory / 'ceralive.crt', directory / 'ceralive.key')
    asyncio.run(FrontDoor([(80, None), (443, context)]).run())


if __name__ == '__main__':
    main()
