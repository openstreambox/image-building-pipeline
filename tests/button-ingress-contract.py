#!/usr/bin/env python3
import asyncio
import collections
import contextlib
import errno
import gc
import importlib.util
import ipaddress
import json
import logging
import os
import pathlib
import socket
import ssl
import struct
import subprocess
import tempfile
import time
import unittest
from unittest.mock import Mock, patch

ROOT = pathlib.Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('ingress', ROOT / 'mkosi/runtime/button-ingress/ingress.py')
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)

class Contract(unittest.TestCase):
    def test_identity_not_name(self):
        base = dict(ifname='eth0', link_type='ether', flags=['UP'], ifindex=2)
        self.assertTrue(m.eligible(base, True))
        self.assertTrue(m.eligible(dict(base, ifname='ap0'), True))
        for change in [dict(linkinfo={'info_kind':'wireguard'}), dict(master='br0'), dict(link_type='loopback'), dict(flags=[]), dict(linkinfo={'info_kind':'bridge'})]:
            self.assertFalse(m.eligible(dict(base, **change), True))
        self.assertFalse(m.eligible(base, False))

    def test_each_upgrade(self):
        good = b'GET /ws HTTP/1.1\r\nHost: box.local\r\nOrigin: http://box.local\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n'
        head = m.parse_head(good)
        self.assertTrue(m.privileged(head, True, '192.168.2.4', '192.168.2.1/24'))
        comma = m.parse_head(good.replace(b'Connection: Upgrade', b'Connection: keep-alive, Upgrade'))
        self.assertTrue(m.privileged(comma, True, '192.168.2.4', '192.168.2.1/24'))
        for name in ['Forwarded', 'X-Forwarded-For', 'x-forwarded-anything', 'Via', 'X-Ceralive-Button-Path']:
            self.assertFalse(m.privileged(m.parse_head(good[:-2] + name.encode() + b':\r\n\r\n'), True, '192.168.2.4', '192.168.2.1/24'))
        for peer in ['10.0.0.2', '::1', '127.0.0.1']:
            self.assertFalse(m.privileged(head, True, peer, '192.168.2.1/24'))
        self.assertFalse(m.privileged(head, False, '192.168.2.4', '192.168.2.1/24'))
        # The page names its build on the socket address; nothing else may follow.
        self.assertTrue(m.privileged(m.parse_head(good.replace(b'/ws ', b'/ws?ui_build=2026.12.1-rc%2B5 ')), True, '192.168.2.4', '192.168.2.1/24'))
        for target in [b'/preview', b'/ws?senderId=relay', b'/ws?ui_build=1&senderId=relay', b'/ws/?ui_build=1', b'/ws?ui_build=1#x', b'/preview?ui_build=1']:
            raw = good.replace(b'/ws ', target + b' ')
            self.assertFalse(m.privileged(m.parse_head(raw), True, '192.168.2.4', '192.168.2.1/24'))
        for raw in [good.replace(b'GET ', b'CONNECT '), good.replace(b'Host:', b' Host:'), good.replace(b'Host: box.local', b'Host: x\r\nHost: y')]:
            with self.assertRaises(ValueError): m.parse_head(raw)

    def test_device_and_address_binding(self):
        fake = Mock()
        m.bound_socket(socket.AF_INET, 'eth7', '192.168.2.1', 80, lambda *a: fake)
        fake.setsockopt.assert_any_call(socket.SOL_SOCKET, socket.SO_BINDTODEVICE, b'eth7\0')
        fake.bind.assert_called_once_with(('192.168.2.1', 80))
        fake.reset_mock()
        fake.setsockopt.side_effect = OSError('denied')
        with self.assertRaises(OSError): m.bound_socket(socket.AF_INET, 'eth7', '192.168.2.1', 80, lambda *a: fake)
        fake.bind.assert_not_called()
        fake.close.assert_called_once()

    def test_ipv6_only(self):
        fake = Mock()
        m.bound_socket(socket.AF_INET6, 'eth7', 'fe80::1', 80, lambda *a: fake, 7)
        fake.setsockopt.assert_any_call(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
        fake.bind.assert_called_once_with(('fe80::1', 80, 0, 7))

    def test_parse_link_and_address_events(self):
        index, deleted, family, _, _, _, current = m.parse_event(m.RTM_NEWLINK, link_msg(m.RTM_NEWLINK, 7, 'eth7', master=12, info_kind='macvlan')[16:])
        self.assertEqual((index, deleted, family), (7, False, None))
        self.assertEqual(current, ('eth7', True, True, True, 'macvlan'))
        self.assertEqual(m.parse_event(m.RTM_DELLINK, link_msg(m.RTM_DELLINK, 7, 'eth7', up=False)[16:])[:2], (7, True))
        self.assertIsNone(m.parse_event(m.RTM_NEWLINK, link_msg(m.RTM_NEWLINK, 7, 'eth7', family=7)[16:])[6])
        event = m.parse_event(m.RTM_DELADDR, addr_msg(m.RTM_DELADDR, 7, '192.168.2.1', 24)[16:])
        self.assertEqual(event, (7, True, socket.AF_INET, ipaddress.ip_address('192.168.2.1'), 24, False, None))
        event = m.parse_event(m.RTM_NEWADDR, addr_msg(m.RTM_NEWADDR, 7, 'fe80::1', 64, flags=m.IFA_F_TENTATIVE)[16:])
        self.assertEqual(event[2:6], (socket.AF_INET6, ipaddress.ip_address('fe80::1'), 64, True))
        header = struct.pack('=BBHiII', 0, 0, 1, 7, m.IFF_UP, 0)
        name = rta(3, b'eth7\0')
        address = b'\x02\x18\0\0\x07\0\0\0' + rta(1, bytes([192, 168, 2, 1]))
        # Unknown attributes and identical repeats stay accepted.
        self.assertEqual(m.parse_event(m.RTM_NEWLINK, header + name + rta(0x3ff, b'new') + name)[6], ('eth7', True, True, False, None))
        for kind, body in [(99, b''), (m.RTM_NEWLINK, b'\0' * 8), (m.RTM_NEWADDR, b'\x02\x18\0\0\x07\0\0\0' + rta(1, b'\x01\x02')),
                           (m.RTM_NEWADDR, b'\x02\x18\0\0\x07\0\0\0' + struct.pack('=HH', 64, 1)),
                           (m.RTM_NEWLINK, header + name + b'\0\0'),              # trailing fragment
                           (m.RTM_NEWLINK, header + name + rta(10, b'\x0c\0')),    # short master
                           (m.RTM_NEWLINK, header + name + rta(3, b'eth9\0')),     # conflicting names
                           (m.RTM_NEWLINK, header + name + rta(18, rta(1, b'veth\0') + rta(1, b'vlan\0'))),
                           (m.RTM_NEWADDR, address + rta(8, b'\x40\0')),           # short flags
                           (m.RTM_NEWADDR, address + rta(1, bytes([192, 168, 2, 9])))]:
            with self.assertRaises(ValueError):
                m.parse_event(kind, body)

    def test_basis_scope(self):
        basis = m.Basis(ETH7, ETH7['addr_info'][0], True)
        self.assertTrue(basis.direct)
        def hit(raw):
            return basis.affected(m.parse_event(struct.unpack_from('=H', raw, 4)[0], raw[16:]))
        for raw in [link_msg(m.RTM_NEWLINK, 7, 'eth7'), link_msg(m.RTM_NEWLINK, 9, 'clap-wlan0'),
                    addr_msg(m.RTM_NEWADDR, 7, '192.168.2.1', 24), addr_msg(m.RTM_NEWADDR, 7, '192.168.3.1', 24),
                    addr_msg(m.RTM_DELADDR, 8, '192.168.2.1', 24), addr_msg(m.RTM_DELADDR, 7, '192.168.2.2', 24)]:
            self.assertFalse(hit(raw))
        for raw in [link_msg(m.RTM_DELLINK, 7, 'eth7'), link_msg(m.RTM_NEWLINK, 7, 'eth7', up=False),
                    link_msg(m.RTM_NEWLINK, 7, 'eth9'), link_msg(m.RTM_NEWLINK, 7, 'eth7', master=12),
                    link_msg(m.RTM_NEWLINK, 7, 'eth7', info_kind='macvlan'), link_msg(m.RTM_NEWLINK, 7, 'eth7', arphrd=801),
                    link_msg(m.RTM_NEWLINK, 7, 'eth7', family=7), addr_msg(m.RTM_DELADDR, 7, '192.168.2.1', 24),
                    addr_msg(m.RTM_NEWADDR, 7, '192.168.2.1', 25),
                    addr_msg(m.RTM_NEWADDR, 7, '192.168.2.1', 24, flags=m.IFA_F_DADFAILED)]:
            self.assertTrue(hit(raw))


def rta(kind, payload):
    return struct.pack('=HH', 4 + len(payload), kind) + payload + b'\0' * (-len(payload) % 4)


def message(kind, body, flags=0):
    return struct.pack('=IHHII', 16 + len(body), kind, flags, 0, 0) + body


def link_msg(kind, index, name, up=True, master=0, info_kind=None, family=0, arphrd=1):
    body = struct.pack('=BBHiII', family, 0, arphrd, index, m.IFF_UP if up else 0, 0) + rta(3, name.encode() + b'\0')
    if master:
        body += rta(10, struct.pack('=I', master))
    if info_kind:
        body += rta(18, rta(1, info_kind.encode() + b'\0'))
    return message(kind, body)


def addr_msg(kind, index, address, prefixlen, flags=0):
    value = ipaddress.ip_address(address)
    body = struct.pack('=BBBBI', socket.AF_INET if value.version == 4 else socket.AF_INET6, prefixlen, flags, 0, index)
    body += rta(1, value.packed) + (rta(2, value.packed) if value.version == 4 else b'')
    return message(kind, body)


def link(name, index, *addresses):
    return dict(ifname=name, ifindex=index, link_type='ether', flags=['UP', 'LOWER_UP'],
                addr_info=[dict(family='inet' if ':' not in a else 'inet6', local=a.split('/')[0],
                                prefixlen=int(a.split('/')[1])) for a in addresses])


ETH7 = link('eth7', 7, '192.168.2.1/24', 'fe80::1/64')
WLAN1 = link('wlan1', 8, '10.0.0.1/24')
CLAP = link('clap-wlan0', 9, '10.42.0.1/24')
UPGRADE = b'GET /ws HTTP/1.1\r\nHost: box.local\r\nOrigin: http://box.local\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n'


class Box:
    """A FrontDoor on real loopback listeners with synthetic netlink and dumps.

    Only the address/device binding and the physical-device check are
    replaced, so the same harness exercises the real admission, Unix/TCP
    tunnels and session lifetime code for whichever ingress is loaded.
    """
    def __init__(self, links, points=()):
        self._links = links
        self.points = set(points)
        self.refused = set()
        self.directory = None
        self.datagrams = collections.deque()
        self.ports = {}
        self.unix_heads = []
        self.clients = []

    async def __aenter__(self):
        self.stack = contextlib.ExitStack()
        real_socket = socket.socket
        def bound(family, name, address, port, factory=None, index=0):
            if (name, address) in self.refused:
                raise OSError(errno.EADDRINUSE, 'in use')
            sock = real_socket(socket.AF_INET, socket.SOCK_STREAM)
            sock.bind(('127.0.0.1', 0))
            sock.listen(64)
            sock.setblocking(False)
            self.ports[(name, address)] = sock.getsockname()[1]
            return sock
        eligible, privileged = m.eligible, m.privileged
        for target, value in [('bound_socket', bound), ('access_points', lambda indexes: self.points & set(indexes)),
                              ('eligible', lambda link, physical: eligible(link, True)),
                              # Loopback stands in for the LAN peer 192.168.2.4.
                              ('privileged', lambda head, direct, peer, cidr: privileged(head, direct, '192.168.2.4', cidr))]:
            self.stack.enter_context(patch.object(m, target, value))
        async def echo(reader, writer, record=None):
            try:
                head = await reader.readuntil(b'\r\n\r\n')
            except asyncio.IncompleteReadError:
                writer.close()
                return
            if record is not None:
                record.append(head)
            writer.write(b'HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n')
            while data := await reader.read(65536):
                writer.write(data)
                await writer.drain()
            writer.close()
        directory = self.directory = self.stack.enter_context(tempfile.TemporaryDirectory())
        # The dump goes through a real process boundary: a stand-in `ip`
        # prints the current links, plus whatever stderr and exit status a
        # test sets, exactly as the front door reads them.
        script = directory + '/ip'
        with open(script, 'w') as handle:
            handle.write(f'#!/bin/sh\ncat "{directory}/dump.json"\ncat "{directory}/stderr" >&2\nexit "$(cat "{directory}/status")"\n')
        os.chmod(script, 0o755)
        self.links = self._links
        self.dump_result()
        self.stack.enter_context(patch.object(m, 'IP', script))
        self.unix = await asyncio.start_unix_server(lambda r, w: echo(r, w, self.unix_heads), directory + '/rpc.sock')
        self.tcp = await asyncio.start_server(echo, '127.0.0.1', 0)
        self.front = m.FrontDoor([(80, None)])
        self.front.monitor.close()
        self.front.monitor = Mock()
        self.front.monitor.recvmsg.side_effect = self.receive
        self.front.unix_path = directory + '/rpc.sock'
        self.front.backend_address = self.tcp.sockets[0].getsockname()[:2]
        self.front.schedule = Mock()
        await self.front.reconcile()
        assert self.front.trusted_ready
        return self

    async def __aexit__(self, *exc):
        self.front.event_fence()
        await asyncio.gather(*tuple(self.front.tasks), return_exceptions=True)
        for writer in self.clients:
            writer.close()
        for service in (self.unix, self.tcp):
            service.close()
        await asyncio.sleep(0)
        self.stack.close()

    @property
    def links(self):
        return self._links

    @links.setter
    def links(self, links):
        self._links = links
        if self.directory:
            with open(self.directory + '/dump.json', 'w') as handle:
                json.dump(links, handle)

    def dump_result(self, stderr=b'', status=0):
        with open(self.directory + '/stderr', 'wb') as handle:
            handle.write(stderr)
        with open(self.directory + '/status', 'w') as handle:
            handle.write(str(status))

    def receive(self, size):
        if not self.datagrams:
            raise BlockingIOError()
        item = self.datagrams.popleft()
        if isinstance(item, BaseException):
            raise item
        return item if isinstance(item, tuple) else (item, [], 0, None)

    def events(self, *items):
        self.datagrams.extend(items)
        self.front.event()

    async def session(self, extra=b'', address=('eth7', '192.168.2.1')):
        reader, writer = await asyncio.open_connection('127.0.0.1', self.ports[address])
        self.clients.append(writer)
        writer.write(UPGRADE + extra + b'\r\n')
        await writer.drain()
        self.assert_true((await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'), 2)).startswith(b'HTTP/1.1 101 '))
        return reader, writer

    @staticmethod
    def assert_true(value):
        assert value

    @staticmethod
    async def alive(reader, writer):
        try:
            writer.write(b'ping')
            await writer.drain()
            return await asyncio.wait_for(reader.read(4), 2) == b'ping'
        except (OSError, asyncio.TimeoutError):
            return False


class Scope(unittest.IsolatedAsyncioTestCase):
    """Established sessions survive unrelated changes and close on their own."""

    async def sessions(self, box):
        trusted = await box.session()
        ordinary = await box.session(b'Via: proxy\r\n')
        self.assertIn(b'X-Ceralive-Button-Path:', box.unix_heads[0])
        self.assertEqual(len(box.unix_heads), 1)
        return trusted, ordinary

    async def test_unrelated_changes_keep_sessions(self):
        cases = {
            'new interface and address': ([link_msg(m.RTM_NEWLINK, 9, 'clap-wlan0'), addr_msg(m.RTM_NEWADDR, 9, '10.42.0.1', 24)],
                                          [ETH7, WLAN1, CLAP]),
            'other interface removed': ([addr_msg(m.RTM_DELADDR, 8, '10.0.0.1', 24), link_msg(m.RTM_DELLINK, 8, 'wlan1', up=False)],
                                        [ETH7]),
            'other interface down': ([link_msg(m.RTM_NEWLINK, 8, 'wlan1', up=False)], [ETH7, dict(WLAN1, flags=[])]),
            'address added on the same interface': ([addr_msg(m.RTM_NEWADDR, 7, '192.168.3.1', 24)],
                                                    [dict(ETH7, addr_info=ETH7['addr_info'] + [dict(family='inet', local='192.168.3.1', prefixlen=24)]), WLAN1]),
            'same address removed elsewhere': ([addr_msg(m.RTM_DELADDR, 8, '192.168.2.1', 24)], [ETH7, WLAN1]),
            'carrier and address refresh on the same interface': ([link_msg(m.RTM_NEWLINK, 7, 'eth7'), addr_msg(m.RTM_NEWADDR, 7, '192.168.2.1', 24),
                                                                   addr_msg(m.RTM_NEWADDR, 7, 'fe80::1', 64)], [ETH7, WLAN1]),
        }
        for name, (datagrams, after) in cases.items():
            with self.subTest(name):
                async with Box([ETH7, WLAN1]) as box:
                    sessions = await self.sessions(box)
                    listener = box.ports[('eth7', '192.168.2.1')]
                    box.events(b''.join(datagrams))
                    self.assertFalse(box.front.trusted_ready)
                    for session in sessions:
                        self.assertTrue(await box.alive(*session))
                    box.links = after
                    await box.front.reconcile()
                    self.assertTrue(box.front.trusted_ready)
                    for session in sessions:
                        self.assertTrue(await box.alive(*session))
                    # The listener was kept, and new trusted admission resumes.
                    self.assertEqual(box.ports[('eth7', '192.168.2.1')], listener)
                    await box.session()
                    self.assertEqual(len(box.unix_heads), 2)

    async def test_own_basis_change_closes_sessions(self):
        moved = dict(ETH7, addr_info=[dict(family='inet', local='192.168.2.1', prefixlen=25)])
        cases = {
            'own address removed': ([addr_msg(m.RTM_DELADDR, 7, '192.168.2.1', 24)], [dict(ETH7, addr_info=[]), WLAN1]),
            'own address removed and readded': ([addr_msg(m.RTM_DELADDR, 7, '192.168.2.1', 24), addr_msg(m.RTM_NEWADDR, 7, '192.168.2.1', 24)],
                                                [ETH7, WLAN1]),
            'own mask changed': ([addr_msg(m.RTM_NEWADDR, 7, '192.168.2.1', 25)], [moved, WLAN1]),
            'own address failed duplicate detection': ([addr_msg(m.RTM_NEWADDR, 7, '192.168.2.1', 24, flags=m.IFA_F_DADFAILED)], [ETH7, WLAN1]),
            'own interface removed': ([link_msg(m.RTM_DELLINK, 7, 'eth7', up=False)], [WLAN1]),
            'own interface down and up': ([link_msg(m.RTM_NEWLINK, 7, 'eth7', up=False), link_msg(m.RTM_NEWLINK, 7, 'eth7')], [ETH7, WLAN1]),
            'own interface renamed': ([link_msg(m.RTM_NEWLINK, 7, 'eth9')], [dict(ETH7, ifname='eth9'), WLAN1]),
            'own interface enslaved': ([link_msg(m.RTM_NEWLINK, 7, 'eth7', master=12)], [dict(ETH7, master='br0'), WLAN1]),
            'own interface as a bridge port': ([link_msg(m.RTM_NEWLINK, 7, 'eth7', family=7)], [ETH7, WLAN1]),
        }
        for name, (datagrams, after) in cases.items():
            with self.subTest(name):
                async with Box([ETH7, WLAN1]) as box:
                    sessions = await self.sessions(box)
                    other = await box.session(address=('wlan1', '10.0.0.1'))
                    box.events(b''.join(datagrams))
                    # Closed in the callback that saw the event, before any dump.
                    for session in sessions:
                        self.assertFalse(await box.alive(*session))
                    self.assertTrue(await box.alive(*other))
                    box.links = after
                    await box.front.reconcile()
                    self.assertTrue(box.front.trusted_ready)
                    for session in sessions:
                        self.assertFalse(await box.alive(*session))
                    self.assertTrue(await box.alive(*other))

    async def test_snapshot_without_basis_closes_sessions(self):
        async with Box([ETH7, WLAN1]) as box:
            sessions = await self.sessions(box)
            other = await box.session(address=('wlan1', '10.0.0.1'))
            # Whatever the events said, a basis missing from a synchronized
            # snapshot is retired when the snapshot is applied.
            box.links = [dict(ETH7, flags=['UP'], master='br0'), WLAN1]
            box.events(addr_msg(m.RTM_NEWADDR, 9, '10.42.0.1', 24))
            await box.front.reconcile()
            for session in sessions:
                self.assertFalse(await box.alive(*session))
            self.assertTrue(await box.alive(*other))

    async def test_tentative_addresses_are_not_bound(self):
        # As `ip -j` prints them: a new interface's link-local address is
        # tentative until duplicate detection ends; binding it would fail.
        fresh = dict(CLAP, addr_info=CLAP['addr_info'] + [
            dict(family='inet6', local='fe80::2', prefixlen=64, tentative=True),
            dict(family='inet6', local='fe80::3', prefixlen=64, dadfailed=True, tentative=True)])
        async with Box([ETH7, fresh]) as box:
            self.assertIn(('clap-wlan0', '10.42.0.1'), box.ports)
            self.assertNotIn(('clap-wlan0', 'fe80::2'), box.ports)
            self.assertNotIn(('clap-wlan0', 'fe80::3'), box.ports)
            box.links = [ETH7, CLAP]
            await box.front.reconcile()
            self.assertNotIn(('clap-wlan0', 'fe80::2'), box.ports)

    async def test_incomplete_dump_is_not_applied(self):
        # iproute2 reports NLM_F_DUMP_INTR on stderr and may still exit 0.
        # A partial dump that lacks eth7 must neither retire its sessions nor
        # restore trusted admission.
        for stderr, status in [(b'Dump was interrupted and may be inconsistent.\n', 0), (b'', 1)]:
            with self.subTest(stderr=stderr, status=status):
                async with Box([ETH7, WLAN1]) as box:
                    sessions = await self.sessions(box)
                    box.events(link_msg(m.RTM_NEWLINK, 9, 'clap-wlan0'))
                    box.links = [WLAN1, CLAP]
                    box.dump_result(stderr, status)
                    await box.front.reconcile()
                    self.assertFalse(box.front.trusted_ready)
                    self.assertIn(('eth7', '192.168.2.1'), {(b.name, b.local) for b in box.front.bases.values()})
                    self.assertNotIn(('clap-wlan0', '10.42.0.1'), box.ports)
                    for session in sessions:
                        self.assertTrue(await box.alive(*session))
                    await box.session()
                    self.assertEqual(len(box.unix_heads), 1)
                    # A clean dump is applied again.
                    box.links = [ETH7, WLAN1, CLAP]
                    box.dump_result()
                    await box.front.reconcile()
                    self.assertTrue(box.front.trusted_ready)
                    self.assertIn(('clap-wlan0', '10.42.0.1'), box.ports)
                    await box.session()
                    self.assertEqual(len(box.unix_heads), 2)

    async def test_event_while_private_connection_opens_voids_the_grant(self):
        cases = {'no event': (False, False), 'event, readiness still withheld': (True, False),
                 'event, readiness restored by a refresh': (True, True)}
        for name, (event, refresh) in cases.items():
            with self.subTest(name):
                async with Box([ETH7, WLAN1]) as box:
                    entered, release = asyncio.Event(), asyncio.Event()
                    real = asyncio.open_unix_connection
                    async def paused(*args, **kwargs):
                        entered.set()
                        await release.wait()
                        return await real(*args, **kwargs)
                    with patch.object(m.asyncio, 'open_unix_connection', paused):
                        reader, writer = await asyncio.open_connection('127.0.0.1', box.ports[('eth7', '192.168.2.1')])
                        box.clients.append(writer)
                        writer.write(UPGRADE + b'\r\n')
                        await writer.drain()
                        await asyncio.wait_for(entered.wait(), 2)
                        if event:
                            box.events(link_msg(m.RTM_NEWLINK, 9, 'clap-wlan0'))
                            self.assertFalse(box.front.trusted_ready)
                        if refresh:
                            box.links = [ETH7, WLAN1, CLAP]
                            await box.front.reconcile()
                            self.assertTrue(box.front.trusted_ready)
                        release.set()
                        response = await asyncio.wait_for(reader.read(65536), 2)
                    if event:
                        self.assertEqual(response, b'')
                        self.assertEqual(box.unix_heads, [])
                    else:
                        self.assertTrue(response.startswith(b'HTTP/1.1 101 '))
                        self.assertEqual(len(box.unix_heads), 1)

    async def test_failed_dump_withholds_admission_and_keeps_sessions(self):
        async with Box([ETH7, WLAN1]) as box:
            sessions = await self.sessions(box)
            def timeout(*a, **k):
                raise subprocess.TimeoutExpired('ip', 3)
            box.events(link_msg(m.RTM_NEWLINK, 9, 'clap-wlan0'))
            with patch.object(m.subprocess, 'run', timeout):
                await box.front.reconcile()
            self.assertFalse(box.front.trusted_ready)
            self.assertFalse(box.front.needs_subscription)
            for session in sessions:
                self.assertTrue(await box.alive(*session))
            # Admission while withheld stays ordinary for its whole lifetime.
            await box.session()
            self.assertEqual(len(box.unix_heads), 1)


class Hotspot(unittest.IsolatedAsyncioTestCase):
    """People on the box's hotspot reach the page at its other addresses too."""
    GUEST = ('clap-wlan0', '192.168.2.1')

    @staticmethod
    def listening(box):
        return {(b.name, b.local) for b in box.front.bases.values() if b.listeners}

    async def test_only_on_the_hotspot_link(self):
        own = {('eth7', '192.168.2.1'), ('eth7', 'fe80::1'), ('wlan1', '10.0.0.1'), ('clap-wlan0', '10.42.0.1')}
        lo = dict(link('lo', 1, '127.0.0.1/8'), link_type='loopback')
        vpn = dict(link('tun0', 5, '100.64.0.9/32'), link_type='none')
        async with Box([lo, ETH7, vpn, WLAN1, CLAP], points=[9]) as box:
            own |= {('lo', '127.0.0.1'), ('tun0', '100.64.0.9')}
            self.assertEqual(self.listening(box), own | {self.GUEST, ('clap-wlan0', '10.0.0.1'), ('clap-wlan0', '100.64.0.9')})
        # The same links and addresses while the radio is somebody's client.
        async with Box([lo, ETH7, vpn, WLAN1, CLAP]) as box:
            self.assertEqual(self.listening(box), own)
        # An access point in a bridge is not the box's own hotspot link.
        async with Box([ETH7, dict(CLAP, master='br0')], points=[9]) as box:
            self.assertNotIn(self.GUEST, self.listening(box))

    async def test_never_button_evidence(self):
        async with Box([ETH7, CLAP], points=[9]) as box:
            guest = await box.session(address=self.GUEST)
            self.assertTrue(box.front.trusted_ready)
            self.assertEqual(box.unix_heads, [])
            await box.session(address=('clap-wlan0', '10.42.0.1'))
            self.assertEqual(len(box.unix_heads), 0)  # The stand-in peer is in the cable's network.
            await box.session()
            self.assertEqual(len(box.unix_heads), 1)
            self.assertTrue(await box.alive(*guest))

    async def test_ends_with_either_address(self):
        cases = {
            'hotspot address removed': (addr_msg(m.RTM_DELADDR, 9, '10.42.0.1', 24), [ETH7, dict(CLAP, addr_info=[])]),
            'hotspot down': (link_msg(m.RTM_NEWLINK, 9, 'clap-wlan0', up=False), [ETH7, dict(CLAP, flags=[])]),
            'hotspot removed': (link_msg(m.RTM_DELLINK, 9, 'clap-wlan0'), [ETH7]),
            'cable address removed': (addr_msg(m.RTM_DELADDR, 7, '192.168.2.1', 24), [dict(ETH7, addr_info=[]), CLAP]),
            'cable link down': (link_msg(m.RTM_NEWLINK, 7, 'eth7', up=False), [dict(ETH7, addr_info=[], flags=[]), CLAP]),
        }
        for name, (event, after) in cases.items():
            with self.subTest(name):
                async with Box([ETH7, CLAP], points=[9]) as box:
                    guest = await box.session(address=self.GUEST)
                    box.events(link_msg(m.RTM_NEWLINK, 8, 'wlan1'))
                    self.assertTrue(await box.alive(*guest))
                    box.events(event)
                    # In the callback that saw the event, before any dump.
                    self.assertNotIn(self.GUEST, self.listening(box))
                    self.assertFalse(await box.alive(*guest))
                    box.links = after
                    await box.front.reconcile()
                    self.assertNotIn(self.GUEST, self.listening(box))

    async def test_new_cable_address_is_followed(self):
        async with Box([ETH7, CLAP], points=[9]) as box:
            box.events(addr_msg(m.RTM_DELADDR, 7, '192.168.2.1', 24), addr_msg(m.RTM_NEWADDR, 7, '172.16.0.7', 16))
            box.links = [link('eth7', 7, '172.16.0.7/16'), CLAP]
            await box.front.reconcile()
            self.assertEqual(self.listening(box), {('eth7', '172.16.0.7'), ('clap-wlan0', '10.42.0.1'), ('clap-wlan0', '172.16.0.7')})

    async def test_radio_turned_client_admits_nobody(self):
        # Before any event, and with the same name and address.
        async with Box([ETH7, CLAP], points=[9]) as box:
            box.points.clear()
            reader, writer = await asyncio.open_connection('127.0.0.1', box.ports[self.GUEST])
            box.clients.append(writer)
            self.assertEqual(await asyncio.wait_for(reader.read(), 2), b'')
            self.assertNotIn(self.GUEST, self.listening(box))
            self.assertIn(('clap-wlan0', '10.42.0.1'), self.listening(box))
            box.front.schedule.assert_called_once_with()

    async def test_two_modems_with_one_address(self):
        modems = [link('usb0', 21, '192.168.8.100/24'), link('usb1', 22, '192.168.8.100/24')]
        async with Box([*modems, CLAP], points=[9]) as box:
            self.assertTrue(box.front.trusted_ready)
            self.assertIn(('clap-wlan0', '192.168.8.100'), self.listening(box))
            for index, left in [(21, modems[1:]), (22, [])]:
                box.links = [*left, CLAP]
                box.events(link_msg(m.RTM_DELLINK, index, f'usb{index - 21}'))
                await box.front.reconcile()
                self.assertEqual(('clap-wlan0', '192.168.8.100') in self.listening(box), bool(left))

    async def test_failed_bind_costs_nothing_else(self):
        box = Box([ETH7, CLAP], points=[9])
        box.refused = {self.GUEST}
        with self.assertLogs(level='ERROR'):
            async with box:
                self.assertTrue(box.front.trusted_ready)
                await box.session()
                self.assertEqual(len(box.unix_heads), 1)

    def test_access_point_query(self):
        def generic(family, *found):
            return message(family, b'\0' * 4 + b''.join(found))
        name = generic(m.GENL_ID_CTRL, rta(2, b'nl80211\0'), rta(1, struct.pack('=H', 31)))
        error = message(2, struct.pack('=i', -19) + b'\0' * 16)
        def mode(kind):
            return generic(31, rta(3, struct.pack('=I', 9)), rta(5, struct.pack('=I', kind)))
        for replies, points in [([name, mode(3), mode(2), error], {7}), ([error], set()), ([name, generic(31), mode(4), mode(1)], set()),
                                ([name, mode(3), OSError('lost')], set()), ([name, generic(31, rta(5, b'\3'))], set()), ([b''], set())]:
            sock = Mock()
            sock.__enter__, sock.__exit__ = lambda self: sock, lambda *a: False
            sock.recv.side_effect = replies
            with patch.object(m.socket, 'socket', return_value=sock), patch.object(m.logging, 'exception'):
                self.assertEqual(m.access_points([7, 8, 9]), points)
        with patch.object(m.socket, 'socket', side_effect=OSError('denied')), patch.object(m.logging, 'exception'):
            self.assertEqual(m.access_points([7]), set())


class Transport(unittest.IsolatedAsyncioTestCase):
    async def test_event_loss_retires_all_before_identical_snapshot(self):
        # The remove/readd events were lost: the replacement dump is identical.
        for loss in (OSError(errno.ENOBUFS, 'overflow'),
                     (b'lost', [], socket.MSG_TRUNC, None),
                     (b'\x10\x00\x00\x00\x04\x00' + b'\0' * 10, [], 0, None),
                     (b'\x10\x00\x00\x00\x03\x00\x10\x00' + b'\0' * 8, [], 0, None),
                     message(99, b''),
                     message(m.RTM_NEWADDR, b'\x02\x18\0\0\x07\0\0\0' + struct.pack('=HH', 64, 1))):
            with self.subTest(loss=loss):
                async with Box([ETH7, WLAN1]) as box:
                    sessions = [*await Scope.sessions(self, box), await box.session(address=('wlan1', '10.0.0.1'))]
                    old_monitor, fresh_monitor = box.front.monitor, Mock()
                    box.front.loop = Mock()
                    fresh_monitor.recvmsg.side_effect = BlockingIOError()
                    box.events(loss)
                    for session in sessions:
                        self.assertFalse(await box.alive(*session))
                    self.assertFalse(box.front.trusted_ready)
                    self.assertFalse(box.front.bases)
                    old_ports = dict(box.ports)
                    def dump(*args, **kwargs):
                        # A new subscription must exist before taking the dump.
                        fresh_monitor.bind.assert_called_once_with((0, 1 | 0x10 | 0x100))
                        self.assertIs(box.front.monitor, fresh_monitor)
                        return box.links
                    real_socket = socket.socket
                    def sockets(family, *args):
                        return fresh_monitor if family == socket.AF_NETLINK else real_socket(family, *args)
                    with patch.object(m.socket, 'socket', sockets), patch.object(m, 'dump_addresses', side_effect=dump):
                        await box.front.reconcile()
                    old_monitor.close.assert_called_once()
                    box.front.loop.remove_reader.assert_called_once_with(old_monitor)
                    box.front.loop.add_reader.assert_called_once_with(fresh_monitor, box.front.event)
                    self.assertTrue(box.front.trusted_ready)
                    # Recovery cannot revive either side of the old grant path.
                    for session in sessions:
                        self.assertFalse(await box.alive(*session))
                    self.assertNotEqual(old_ports, box.ports)
                    await box.session()

    async def test_real_unix_and_ordinary_paths(self):
        received = []
        release = asyncio.Event()
        async def backend(reader, writer):
            raw = await reader.readuntil(b"\r\n\r\n")
            received.append(raw)
            if raw.startswith(b'POST '):
                body = await reader.readexactly(4)
                writer.write(b'HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\n' + body)
                await writer.drain()
                writer.close()
                return
            writer.write(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n")
            await writer.drain()
            await release.wait()
            writer.close()
        with tempfile.TemporaryDirectory() as directory:
            path = directory + '/rpc.sock'
            unix = await asyncio.start_unix_server(backend, path)
            ordinary = await asyncio.start_server(backend, '127.0.0.1', 0)
            front = m.FrontDoor([])
            # Hermetic: no live host netlink traffic may reach this fixture.
            front.monitor.close()
            front.monitor = Mock()
            front.monitor.recvmsg.side_effect = BlockingIOError()
            front.schedule = Mock()
            front.trusted_ready = True
            front.unix_path = path
            front.backend_address = ordinary.sockets[0].getsockname()[:2]
            class Arrival:
                def __init__(self, writer): self.writer = writer
                def get_extra_info(self, name):
                    if name == 'peername': return ('192.168.2.4', 32000)
                    if name == 'sockname': return ('192.168.2.1', 80)
                    return self.writer.get_extra_info(name)
                def __getattr__(self, name): return getattr(self.writer, name)
            basis = m.Basis(dict(ETH7, ifname='eth7'), ETH7['addr_info'][0], True)
            front.bases[basis.key] = basis
            server = await asyncio.start_server(lambda r,w: front.accept(r, Arrival(w), basis), '127.0.0.1', 0)
            clients = []
            readers = []
            try:
                for extra in [b'', b'Forwarded:\r\n', b'X-Ceralive-Button-Path: forged\r\n', b'Via:\r\n']:
                    r, w = await asyncio.open_connection(*server.sockets[0].getsockname()[:2])
                    clients.append(w)
                    readers.append(r)
                    w.write(b'GET /ws HTTP/1.1\r\nHost: box.local\r\nOrigin: http://box.local\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n' + extra + b'\r\n')
                    await w.drain()
                    await asyncio.wait_for(r.readuntil(b'\r\n\r\n'), 2)
                post_reader, post_writer = await asyncio.open_connection(*server.sockets[0].getsockname()[:2])
                clients.append(post_writer)
                post_writer.write(b'POST /api HTTP/1.1\r\nHost: box.local\r\nContent-Length: 4\r\n\r\ndata')
                await post_writer.drain()
                self.assertTrue((await asyncio.wait_for(post_reader.read(), 2)).endswith(b'data'))
                self.assertIn(b'"interface":"eth7"', received[0])
                self.assertIn(b'Origin: http://box.local', received[0])
                self.assertNotIn(b'X-Ceralive-Button-Path:', received[1])
                self.assertIn(b'X-Ceralive-Button-Path: forged', received[2])
                self.assertIn(b'Via:', received[3])
                # Lose a remove/readd interval, then recover the exact same
                # address/mask. Old upgraded Unix/TCP sessions must stay dead.
                front.monitor.recvmsg.side_effect = OSError(errno.ENOBUFS, 'overflow')
                front.event()
                self.assertFalse(basis.alive)
                fresh = Mock()
                fresh.recvmsg.side_effect = BlockingIOError()
                snapshot = [{"ifname": "eth7", "ifindex": 7, "addr_info": [{"family": "inet", "local": "192.168.2.1", "prefixlen": 24}]}]
                with patch.object(m.socket, 'socket', return_value=fresh), patch.object(m, 'dump_addresses', return_value=snapshot):
                    await front.reconcile()
                self.assertTrue(front.trusted_ready)
                for r in readers:
                    self.assertEqual(await asyncio.wait_for(r.read(), 2), b'')
                for w in clients: w.close()
                release.set()
                await asyncio.gather(*tuple(front.tasks), return_exceptions=True)
            finally:
                release.set()
                front.event_fence()
                front.monitor.close()
                for service in (server, unix, ordinary):
                    service.close()
                    await service.wait_closed()

    async def test_log_download_waits_for_browser_confirmation(self):
        """Pause the first body drain for longer than an ordinary write allows."""
        body = b'x' * (2 * 65536)
        async def backend(reader, writer):
            request = await reader.readuntil(b'\r\n\r\n')
            status = b'403 Forbidden' if b'?refused' in request else b'200 OK'
            writer.write(b'HTTP/1.1 ' + status + b'\r\nConnection: close\r\n\r\n' + body)
            writer.close()

        async with Box([ETH7]) as box, await asyncio.start_server(backend, '127.0.0.1', 0) as service:
            box.front.backend_address = service.sockets[0].getsockname()[:2]
            port = box.ports[(ETH7['ifname'], ETH7['addr_info'][0]['local'])]
            real_wait, real_drain = asyncio.wait_for, asyncio.StreamWriter.drain
            for path, should_finish in [('/api/logs/bundle?sample', True),
                                        ('/api/logs/export?sample', True),
                                        ('/api/logs/bundle?refused', False),
                                        ('/api/logs/bundle-extra', False)]:
                with self.subTest(path=path):
                    drains = 0
                    async def paused(writer):
                        nonlocal drains
                        if writer.get_extra_info('sockname')[1] == port:
                            drains += 1
                            if drains == 2:  # Response headers have already gone out.
                                await asyncio.sleep(0.25)
                        await real_drain(writer)

                    def scaled(operation, limit):
                        return real_wait(operation, limit / 100 if limit >= 10 else limit)

                    reader, writer = await asyncio.open_connection('127.0.0.1', port)
                    box.clients.append(writer)
                    with patch.object(asyncio.StreamWriter, 'drain', paused), patch.object(asyncio, 'wait_for', scaled):
                        writer.write(f'GET {path} HTTP/1.1\r\nHost: box.local\r\n\r\n'.encode())
                        response = await real_wait(reader.read(), 2)
                    self.assertGreaterEqual(drains, 2)
                    self.assertEqual(response.partition(b'\r\n\r\n')[2] == body, should_finish)

    async def test_one_way_traffic_and_slow_answers(self):
        """The preview only sends video down, and a modem's own page may take
        up to 15 s to answer. A silent /ws still ends after the idle limit."""
        real, scale = asyncio.wait_for, 50
        async def backend(reader, writer):
            head = await reader.readuntil(b'\r\n\r\n')
            if head.startswith(b'GET /modem '):
                await asyncio.sleep(15 / scale)
                writer.write(b'HTTP/1.1 200 OK\r\nConnection: close\r\n\r\npage')
            else:
                writer.write(b'HTTP/1.1 101 Switching Protocols\r\n\r\n')
                for _ in range(20 if b'/quiet' not in head else 0):
                    writer.write(b'frame')
                    await asyncio.sleep(10 / scale)
                await reader.read()
            writer.close()
        async def fetch(box, path):
            reader, writer = await asyncio.open_connection('127.0.0.1', box.ports[('eth7', '192.168.2.1')])
            box.clients.append(writer)
            writer.write(f'GET {path} HTTP/1.1\r\nHost: box.local\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n'.encode())
            started = time.monotonic()
            answer = await real(reader.read(), 20)
            return answer.partition(b'\r\n\r\n')[2], (time.monotonic() - started) * scale
        async with Box([ETH7]) as box:
            service = await asyncio.start_server(backend, '127.0.0.1', 0)
            box.front.backend_address = service.sockets[0].getsockname()[:2]
            box.front.trusted_ready = False
            with patch.object(m.asyncio, 'wait_for', lambda what, limit: real(what, limit / scale)):
                page, video, rpc, quiet = await asyncio.gather(*[
                    fetch(box, path) for path in ('/modem', '/preview?token=1', '/ws', '/preview?token=2/quiet')])
            service.close()
        self.assertEqual(page[0], b'page')
        self.assertEqual(video[0], b'frame' * 20)
        # Each read has its own limit, so all four have ended by now: the silent
        # ones first, the video one idle limit after its last frame.
        self.assertLess(len(rpc[0]), len(video[0]))
        self.assertLess(quiet[1], video[1])

    async def test_backend_learns_the_real_visitor(self):
        """Password checks take turns by visitor, so the address the backend
        reads must be the front door's own, never one the browser sent."""
        heads = []
        async def backend(reader, writer):
            with contextlib.suppress(asyncio.IncompleteReadError):
                while True:
                    heads.append(await reader.readuntil(b'\r\n\r\n'))
                    # Like the real backend: a refused upgrade keeps the line open.
                    writer.write(b'HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nno')
                    if b'connection: close' in heads[-1].lower():
                        break
            writer.close()
        plain = b'GET / HTTP/1.1\r\nHost: box.local\r\n'
        def sent(head):
            return [line for line in head.split(b'\r\n') if line.lower().startswith(b'x-ceralive-peer')]
        async with Box([ETH7]) as box:
            service = await asyncio.start_server(backend, '127.0.0.1', 0)
            box.front.backend_address = service.sockets[0].getsockname()[:2]
            async def ask(raw):
                reader, writer = await asyncio.open_connection('127.0.0.1', box.ports[('eth7', '192.168.2.1')])
                box.clients.append(writer)
                writer.write(raw)
                answer = await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'), 2)
                return reader, writer, answer
            for start in (plain, UPGRADE + b'Via: proxy\r\n'):
                for forged in (b'', b'X-Ceralive-Peer: 192.0.2.9\r\n', b'x-ceralive-peer:192.0.2.9\r\n', b'X-CERALIVE-PEER:\t192.0.2.9\r\n'):
                    with self.subTest(start=start[:7], forged=forged):
                        heads.clear()
                        await ask(start + forged + b'\r\n')
                        self.assertEqual(sent(heads[0]), [b'X-Ceralive-Peer: 127.0.0.1'])
            with self.subTest('no second request after a refused upgrade'):
                for start in (UPGRADE + b'Via: proxy\r\n', UPGRADE.replace(b'GET', b'POST') + b'Content-Length: 0\r\n'):
                    for together in (True, False):
                        heads.clear()
                        second = plain + b'X-Ceralive-Peer: 127.0.0.1\r\nX-Second: 1\r\n\r\n'
                        reader, writer, _ = await ask(start + b'\r\n' + (second if together else b''))
                        with contextlib.suppress(ConnectionError):
                            if not together:
                                writer.write(second)
                                await writer.drain()
                            self.assertIn(await asyncio.wait_for(reader.read(), 2), (b'', b'no'))
                        await asyncio.sleep(0.05)
                        self.assertEqual(len(heads), 1)
            service.close()

    def test_visitor_address_has_no_zone(self):
        self.assertEqual(m.visitor('fe80::1%wlan0'), 'fe80::1')
        self.assertEqual(m.visitor('192.0.2.7'), '192.0.2.7')

    def test_request_line_holds_one_line(self):
        for line in (b'GET /\nX-Ceralive-Peer:127.0.0.1\nA: HTTP/1.1', b'GET /\r HTTP/1.1', b'GET\t/ / HTTP/1.1'):
            with self.assertRaises(ValueError):
                m.parse_head(line + b'\r\nHost: box.local\r\n\r\n')

    async def test_one_visitor_cannot_take_every_place(self):
        async with Box([ETH7]) as box:
            port = box.ports[('eth7', '192.168.2.1')]
            async def connect(address, raw=b''):
                reader, writer = await asyncio.open_connection('127.0.0.1', port, local_addr=(address, 0))
                box.clients.append(writer)
                writer.write(raw)
                return reader, writer
            async def page(address):
                """A page's socket, or None when the front door had no place."""
                try:
                    reader, writer = await connect(address, UPGRADE + b'\r\n')
                    await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'), 2)
                    return reader, writer
                except (OSError, asyncio.IncompleteReadError):
                    return None
            early = await page('127.0.0.2')
            for _ in range(2 * m.MAX_CONNECTIONS):
                await connect('127.0.0.9')
            await asyncio.sleep(0.2)
            self.assertLessEqual(len(box.front.tasks), m.MAX_CONNECTIONS)
            # A newcomer gets in, more than once, and nobody else pays for it.
            for address in ('127.0.0.2', '127.0.0.3', '127.0.0.3', '127.0.0.3'):
                late = await page(address)
                self.assertIsNotNone(late)
                self.assertTrue(await box.alive(*late))
                self.assertLessEqual(len(box.front.tasks), m.MAX_CONNECTIONS)
            self.assertTrue(await box.alive(*early))
            # The crowd's own next one finds the door full.
            self.assertIsNone(await page('127.0.0.9'))

    async def test_unfinished_tls_visitor_takes_a_place(self):
        """An open handshake costs as much memory as a page. Uncounted, a few
        hundred of them took the front door past its memory limit."""
        with tempfile.TemporaryDirectory() as directory:
            cert, key = directory + '/box.crt', directory + '/box.key'
            subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-subj', '/CN=box.local',
                            '-days', '2', '-keyout', key, '-out', cert], check=True, capture_output=True)
            context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            context.load_cert_chain(cert, key)
            trust = ssl.create_default_context(cafile=cert)
        async with Box([ETH7]) as box:
            box.front.event_fence()
            box.front.contexts = [(443, context)]
            await box.front.reconcile()
            port = box.ports[('eth7', '192.168.2.1')]
            for _ in range(m.MAX_CONNECTIONS + 20):
                box.clients.append((await asyncio.open_connection('127.0.0.1', port, local_addr=('127.0.0.9', 0)))[1])
            await asyncio.sleep(0.2)
            self.assertEqual(len(box.front.tasks), m.MAX_CONNECTIONS)
            reader, writer = await asyncio.open_connection('127.0.0.1', port, ssl=trust, server_hostname='box.local', local_addr=('127.0.0.2', 0))
            box.clients.append(writer)
            writer.write(UPGRADE + b'\r\n')
            self.assertTrue((await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'), 2)).startswith(b'HTTP/1.1 101 '))
            self.assertTrue(await box.alive(reader, writer))
            # Gone visitors leave their places free at once, and their memory.
            def handshakes():
                return sum(isinstance(o, asyncio.sslproto.SSLProtocol) and o._server_side for o in gc.get_objects())
            self.assertGreater(handshakes(), 100)
            gc.disable()
            self.addCleanup(gc.enable)
            for client in box.clients:
                client.close()
            for _ in range(20):
                await asyncio.sleep(0.05)
            self.assertFalse(box.front.places)
            self.assertLess(handshakes(), 5)

    def test_one_source_is_an_address_or_an_ipv6_network(self):
        self.assertEqual(m.source('192.0.2.7'), '192.0.2.7')
        self.assertNotEqual(m.source('192.0.2.7'), m.source('192.0.2.8'))
        self.assertEqual(m.source('2001:db8:0:1::5%eth0'), m.source('2001:db8:0:1:9::6'))
        self.assertNotEqual(m.source('2001:db8:0:1::5'), m.source('2001:db8:0:2::5'))
        # Every neighbour is in fe80::/64, so there the address counts.
        self.assertNotEqual(m.source('fe80::5%eth0'), m.source('fe80::6%eth0'))

    async def test_keepalive_client_loses_no_request_across_parallel_files(self):
        """A browser keeps HTTP/1.1 sockets open unless told Connection: close.
        With a backend that closes on Connection: close without echoing it (as
        Bun.serve does), parallel keep-alive workers must lose no request."""
        files = {f'/assets/chunk-{i}.js': (f'file-{i}:'.encode() * (200 + i * 37)) for i in range(36)}

        async def bun_like(reader, writer):
            try:
                head = await reader.readuntil(b'\r\n\r\n')
            except asyncio.IncompleteReadError:
                writer.close()
                return
            target = head.split(b' ', 2)[1].decode('ascii')
            body = files[target]
            # Bun closes when the request asked for Connection: close, but does
            # not emit Connection: close in the HTTP/1.1 response headers.
            writer.write(f'HTTP/1.1 200 OK\r\nContent-Length: {len(body)}\r\n\r\n'.encode() + body)
            await writer.drain()
            writer.close()

        async def fetch_pool(port, targets):
            reader = writer = None
            seen = {}
            try:
                for target in targets:
                    if writer is None:
                        reader, writer = await asyncio.open_connection('127.0.0.1', port)
                    writer.write(f'GET {target} HTTP/1.1\r\nHost: box.local\r\n\r\n'.encode())
                    await writer.drain()
                    head = await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'), 2)
                    headers = {}
                    for line in head[:-4].split(b'\r\n')[1:]:
                        k, v = line.split(b':', 1)
                        headers.setdefault(k.strip().lower(), []).append(v.strip().lower())
                    length = int(headers[b'content-length'][0])
                    seen[target] = await asyncio.wait_for(reader.readexactly(length), 2)
                    tokens = [t.strip() for v in headers.get(b'connection', []) for t in v.split(b',')]
                    if b'close' in tokens:
                        writer.close()
                        reader = writer = None
                return seen
            finally:
                if writer is not None:
                    writer.close()

        async with Box([ETH7]) as box:
            service = await asyncio.start_server(bun_like, '127.0.0.1', 0)
            box.front.backend_address = service.sockets[0].getsockname()[:2]
            port = box.ports[('eth7', '192.168.2.1')]
            names = list(files)
            try:
                # Six parallel keep-alive workers, matching a browser's per-origin pool.
                results = await asyncio.gather(*[fetch_pool(port, names[i::6]) for i in range(6)])
            finally:
                service.close()
        merged = {}
        for part in results:
            merged.update(part)
        self.assertEqual(merged, files)

    async def test_response_close_edge_cases(self):
        """Non-101 answers mark Connection: close and drop Keep-Alive across
        framing modes, status codes, 1xx interims, large files and refused
        upgrades on both private paths; 101 upgrades stay untouched."""
        large_body = (b'0123456789abcdef' * 4096) * 16  # 1 MiB across 16 x 64 KiB blocks
        seen_requests = []

        async def backend(reader, writer):
            try:
                head = await reader.readuntil(b'\r\n\r\n')
            except asyncio.IncompleteReadError:
                writer.close()
                return
            seen_requests.append(head)
            first = head.split(b'\r\n', 1)[0]
            method, target, _ = first.split(b' ', 2)
            if target == b'/chunked':
                writer.write(b'HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n')
            elif target == b'/eof':
                writer.write(b'HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\nuntil-close')
            elif target == b'/204':
                writer.write(b'HTTP/1.1 204 No Content\r\n\r\n')
            elif target == b'/304':
                writer.write(b'HTTP/1.1 304 Not Modified\r\nETag: "v1"\r\n\r\n')
            elif method == b'HEAD' and target == b'/head':
                writer.write(b'HTTP/1.1 200 OK\r\nContent-Length: 127091\r\nKeep-Alive: timeout=5\r\nConnection: keep-alive\r\n\r\n')
            elif target == b'/existing-headers':
                writer.write(b'HTTP/1.1 200 OK\r\nConnection: keep-alive\r\nCONNECTION: close\r\nKeep-Alive: timeout=5,\r\n max=100\r\nkeep-alive: max=5\r\nX-Note: one\r\n two\r\nContent-Length: 2\r\n\r\nok')
            elif target == b'/spurious-101':
                writer.write(b'HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n')
            elif target == b'/100-continue':
                writer.write(b'HTTP/1.1 100 Continue\r\n\r\n')
                await writer.drain()
                body = await reader.readexactly(7)
                writer.write(f'HTTP/1.1 200 OK\r\nContent-Length: {len(body)}\r\n\r\n'.encode() + body)
            elif target == b'/103-hints':
                writer.write(b'HTTP/1.1 103 Early Hints\r\nLink: </app.js>; rel=preload\r\n\r\n')
                await writer.drain()
                writer.write(b'HTTP/1.1 200 OK\r\nKeep-Alive: timeout=5\r\nConnection: keep-alive\r\nContent-Length: 4\r\n\r\ndone')
            elif target == b'/too-many-1xx':
                for _ in range(20):
                    writer.write(b'HTTP/1.1 103 Early Hints\r\nLink: </a.js>; rel=preload\r\n\r\n')
                    await writer.drain()
                writer.write(b'HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok')
            elif target == b'/large':
                writer.write(f'HTTP/1.1 200 OK\r\nContent-Length: {len(large_body)}\r\n\r\n'.encode())
                for off in range(0, len(large_body), 65536):
                    writer.write(large_body[off:off + 65536])
                    await writer.drain()
            elif target == b'/ws-refused':
                # Backend delays the body and keeps TCP open on a refused upgrade, like Bun.
                writer.write(b'HTTP/1.1 403 Forbidden\r\nConnection: keep-alive\r\nKeep-Alive: timeout=5\r\nContent-Length: 7\r\n\r\n')
                await writer.drain()
                await asyncio.sleep(0.05)
                writer.write(b'refused')
                await writer.drain()
                with contextlib.suppress(OSError, asyncio.IncompleteReadError):
                    await reader.read(1)
            elif target == b'/ws-refused-chunked':
                writer.write(b'HTTP/1.1 403 Forbidden\r\nTransfer-Encoding: chunked\r\n\r\n')
                await writer.drain()
                await asyncio.sleep(0.05)
                writer.write(b'4\r\nnope\r\n0\r\n\r\n')
                await writer.drain()
                with contextlib.suppress(OSError, asyncio.IncompleteReadError):
                    await reader.read(1)
            elif target == b'/ws-refused-204':
                writer.write(b'HTTP/1.1 204 No Content\r\n\r\n')
                await writer.drain()
                with contextlib.suppress(OSError, asyncio.IncompleteReadError):
                    await reader.read(1)
            elif target == b'/ws-103-accept':
                writer.write(b'HTTP/1.1 103 Early Hints\r\nLink: </a.js>; rel=preload\r\n\r\n')
                await writer.drain()
                writer.write(b'HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n')
                await writer.drain()
                while data := await reader.read(65536):
                    writer.write(data)
                    await writer.drain()
            elif target == b'/ws-103-refused':
                writer.write(b'HTTP/1.1 103 Early Hints\r\nLink: </a.js>; rel=preload\r\n\r\n')
                await writer.drain()
                writer.write(b'HTTP/1.1 403 Forbidden\r\nContent-Length: 2\r\n\r\nno')
                await writer.drain()
                with contextlib.suppress(OSError, asyncio.IncompleteReadError):
                    await reader.read(1)
            else:
                writer.write(b'HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n')
                await writer.drain()
                while data := await reader.read(65536):
                    writer.write(data)
                    await writer.drain()
            await writer.drain()
            writer.close()

        unix_mode = ['accept']
        unix_requests = []

        async def unix_backend(reader, writer):
            try:
                head = await reader.readuntil(b'\r\n\r\n')
            except asyncio.IncompleteReadError:
                writer.close()
                return
            unix_requests.append(head)
            mode = unix_mode[0]
            if mode == 'refuse':
                writer.write(b'HTTP/1.1 403 Forbidden\r\nConnection: keep-alive\r\nKeep-Alive: timeout=5\r\nContent-Length: 20\r\n\r\nDirect path required')
                await writer.drain()
            elif mode == 'refuse-204':
                writer.write(b'HTTP/1.1 204 No Content\r\nTransfer-Encoding: chunked\r\n\r\n')
                await writer.drain()
            elif mode == '100':
                writer.write(b'HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n')
                await writer.drain()
            else:
                writer.write(b'HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n')
                await writer.drain()
                while data := await reader.read(65536):
                    writer.write(data)
                    await writer.drain()
            writer.close()

        def header_lines(head):
            return [(line.split(b':', 1)[0].strip().lower(), line.split(b':', 1)[1].strip().lower())
                    for line in head[:-4].split(b'\r\n')[1:]]

        def assert_closed_head(head):
            pairs = header_lines(head)
            conns = [v for k, v in pairs if k == b'connection']
            self.assertEqual(conns, [b'close'], head)
            self.assertFalse(any(k == b'keep-alive' for k, _ in pairs), head)

        async with Box([ETH7]) as box:
            service = await asyncio.start_server(backend, '127.0.0.1', 0)
            box.unix.close()
            await box.unix.wait_closed()
            with contextlib.suppress(FileNotFoundError):
                os.unlink(box.front.unix_path)
            box.unix = await asyncio.start_unix_server(unix_backend, box.front.unix_path)
            box.front.backend_address = service.sockets[0].getsockname()[:2]
            port = box.ports[('eth7', '192.168.2.1')]

            async def exchange(raw, half_close=False):
                reader, writer = await asyncio.open_connection('127.0.0.1', port)
                box.clients.append(writer)
                writer.write(raw)
                await writer.drain()
                if half_close:
                    writer.write_eof()
                head = await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'), 5)
                body = await asyncio.wait_for(reader.read(), 5)
                return head, body

            try:
                # Chunked, EOF-delimited, 204, 304, HEAD, existing Connection/Keep-Alive.
                for name, raw, start, expected_body in [
                    ('chunked', b'GET /chunked HTTP/1.1\r\nHost: box.local\r\n\r\n', b'HTTP/1.1 200 OK', b'5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n'),
                    ('eof', b'GET /eof HTTP/1.1\r\nHost: box.local\r\n\r\n', b'HTTP/1.1 200 OK', b'until-close'),
                    ('204', b'GET /204 HTTP/1.1\r\nHost: box.local\r\n\r\n', b'HTTP/1.1 204 No Content', b''),
                    ('304', b'GET /304 HTTP/1.1\r\nHost: box.local\r\n\r\n', b'HTTP/1.1 304 Not Modified', b''),
                    ('head', b'HEAD /head HTTP/1.1\r\nHost: box.local\r\n\r\n', b'HTTP/1.1 200 OK', b''),
                    ('existing', b'GET /existing-headers HTTP/1.1\r\nHost: box.local\r\nConnection: keep-alive\r\nKeep-Alive: timeout=5\r\n\r\n', b'HTTP/1.1 200 OK', b'ok'),
                ]:
                    with self.subTest(name):
                        seen_requests.clear()
                        head, body = await exchange(raw)
                        self.assertTrue(head.startswith(start), head)
                        assert_closed_head(head)
                        self.assertEqual(body, expected_body)
                        if name == 'head':
                            self.assertIn(b'Content-Length: 127091', head)
                        if name == 'existing':
                            assert_closed_head(seen_requests[0])
                            self.assertIn(b'X-Note: one two\r\n', head)
                            self.assertNotIn(b'\r\n two', head)
                            self.assertNotIn(b'max=100', head)

                # A non-upgrade request must never be turned into a tunnel even if upstream sends 101.
                with self.subTest('non-upgrade-spurious-101'):
                    head, body = await exchange(b'GET /spurious-101 HTTP/1.1\r\nHost: box.local\r\n\r\n')
                    assert_closed_head(head)
                    self.assertEqual(body, b'')

                # 100 Continue before 200 OK (POST body sent only after 100 Continue).
                with self.subTest('100-continue'):
                    reader, writer = await asyncio.open_connection('127.0.0.1', port)
                    box.clients.append(writer)
                    writer.write(b'POST /100-continue HTTP/1.1\r\nHost: box.local\r\nExpect: 100-continue\r\nContent-Length: 7\r\n\r\n')
                    await writer.drain()
                    interim_head = await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'), 2)
                    self.assertEqual(interim_head, b'HTTP/1.1 100 Continue\r\n\r\n')
                    writer.write(b'payload')
                    await writer.drain()
                    final_head = await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'), 2)
                    self.assertTrue(final_head.startswith(b'HTTP/1.1 200 OK'))
                    assert_closed_head(final_head)
                    self.assertEqual(await asyncio.wait_for(reader.read(), 2), b'payload')

                # 103 Early Hints before 200 OK.
                with self.subTest('103-hints'):
                    reader, writer = await asyncio.open_connection('127.0.0.1', port)
                    box.clients.append(writer)
                    writer.write(b'GET /103-hints HTTP/1.1\r\nHost: box.local\r\n\r\n')
                    await writer.drain()
                    hints = await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'), 2)
                    self.assertEqual(hints, b'HTTP/1.1 103 Early Hints\r\nLink: </app.js>; rel=preload\r\n\r\n')
                    final_head = await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'), 2)
                    assert_closed_head(final_head)
                    self.assertEqual(await asyncio.wait_for(reader.read(), 2), b'done')

                # Excessive 1xx responses are bounded and closed.
                with self.subTest('too-many-1xx'):
                    reader, writer = await asyncio.open_connection('127.0.0.1', port)
                    box.clients.append(writer)
                    writer.write(b'GET /too-many-1xx HTTP/1.1\r\nHost: box.local\r\n\r\n')
                    await writer.drain()
                    raw = await asyncio.wait_for(reader.read(), 2)
                    self.assertNotIn(b'HTTP/1.1 200 OK', raw)

                # Large file: normal and with client half-close right after GET.
                for half_close in (False, True):
                    with self.subTest(large_half_close=half_close):
                        head, body = await exchange(b'GET /large HTTP/1.1\r\nHost: box.local\r\n\r\n', half_close=half_close)
                        self.assertTrue(head.startswith(b'HTTP/1.1 200 OK'))
                        assert_closed_head(head)
                        self.assertEqual(len(body), len(large_body))
                        self.assertEqual(body, large_body)

                # Rejected WebSocket upgrade on ordinary TCP path: delayed body
                # arrives intact under client half-close and with client open, and
                # the front door initiates server EOF without waiting for backend.
                for half_close in (False, True):
                    with self.subTest(tcp_ws_refused_half_close=half_close):
                        head, body = await exchange(
                            b'GET /ws-refused HTTP/1.1\r\nHost: box.local\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n',
                            half_close=half_close,
                        )
                        self.assertTrue(head.startswith(b'HTTP/1.1 403 Forbidden'))
                        assert_closed_head(head)
                        self.assertEqual(body, b'refused')

                with self.subTest('tcp-ws-refused-chunked'):
                    head, body = await exchange(
                        b'GET /ws-refused-chunked HTTP/1.1\r\nHost: box.local\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n'
                    )
                    self.assertTrue(head.startswith(b'HTTP/1.1 403 Forbidden'))
                    assert_closed_head(head)
                    self.assertEqual(body, b'4\r\nnope\r\n0\r\n\r\n')

                with self.subTest('tcp-ws-refused-204'):
                    head, body = await exchange(
                        b'GET /ws-refused-204 HTTP/1.1\r\nHost: box.local\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n'
                    )
                    self.assertTrue(head.startswith(b'HTTP/1.1 204 No Content'))
                    assert_closed_head(head)
                    self.assertEqual(body, b'')

                # 103 Early Hints before ordinary WS 101 or refusal.
                with self.subTest('tcp-ws-103-accept'):
                    reader, writer = await asyncio.open_connection('127.0.0.1', port)
                    box.clients.append(writer)
                    writer.write(b'GET /ws-103-accept HTTP/1.1\r\nHost: box.local\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n')
                    await writer.drain()
                    hints = await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'), 2)
                    self.assertTrue(hints.startswith(b'HTTP/1.1 103 '))
                    ws_head = await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'), 2)
                    self.assertEqual(ws_head, b'HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n')
                    self.assertTrue(await box.alive(reader, writer))

                with self.subTest('tcp-ws-103-refused'):
                    reader, writer = await asyncio.open_connection('127.0.0.1', port)
                    box.clients.append(writer)
                    writer.write(b'GET /ws-103-refused HTTP/1.1\r\nHost: box.local\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n')
                    await writer.drain()
                    hints = await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'), 2)
                    self.assertTrue(hints.startswith(b'HTTP/1.1 103 '))
                    head = await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'), 2)
                    self.assertTrue(head.startswith(b'HTTP/1.1 403 Forbidden'))
                    assert_closed_head(head)
                    self.assertEqual(await asyncio.wait_for(reader.read(), 2), b'no')

                # Ordinary TCP 101 WebSocket stays untouched.
                with self.subTest('tcp-ws-101-untouched'):
                    reader, writer = await asyncio.open_connection('127.0.0.1', port)
                    box.clients.append(writer)
                    writer.write(UPGRADE + b'Via: proxy\r\n\r\n')
                    await writer.drain()
                    ws_head = await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'), 2)
                    self.assertEqual(ws_head, b'HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n')
                    self.assertTrue(await box.alive(reader, writer))

                # Trusted Unix socket path: 101 untouched, refusal gets Connection: close and closes immediately,
                # interim 1xx is refused (trusted path stays strictly direct 101 only).
                with self.subTest('unix-ws-101-untouched'):
                    unix_mode[0] = 'accept'
                    unix_requests.clear()
                    reader, writer = await asyncio.open_connection('127.0.0.1', port)
                    box.clients.append(writer)
                    writer.write(UPGRADE + b'\r\n')
                    await writer.drain()
                    ws_head = await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'), 2)
                    self.assertEqual(ws_head, b'HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n')
                    self.assertEqual(len(unix_requests), 1)
                    self.assertIn(b'X-Ceralive-Button-Path:', unix_requests[0])
                    self.assertTrue(await box.alive(reader, writer))

                with self.subTest('unix-ws-refused'):
                    unix_mode[0] = 'refuse'
                    unix_requests.clear()
                    reader, writer = await asyncio.open_connection('127.0.0.1', port)
                    box.clients.append(writer)
                    writer.write(UPGRADE + b'\r\n')
                    await writer.drain()
                    head = await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'), 2)
                    self.assertTrue(head.startswith(b'HTTP/1.1 403 Forbidden'))
                    assert_closed_head(head)
                    pairs = header_lines(head)
                    self.assertEqual([v for k, v in pairs if k == b'content-length'], [b'0'], head)
                    self.assertFalse(any(k == b'transfer-encoding' for k, _ in pairs), head)
                    self.assertEqual(await asyncio.wait_for(reader.read(), 2), b'')
                    self.assertEqual(len(unix_requests), 1)

                with self.subTest('unix-ws-refused-204'):
                    unix_mode[0] = 'refuse-204'
                    unix_requests.clear()
                    reader, writer = await asyncio.open_connection('127.0.0.1', port)
                    box.clients.append(writer)
                    writer.write(UPGRADE + b'\r\n')
                    await writer.drain()
                    head = await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'), 2)
                    self.assertTrue(head.startswith(b'HTTP/1.1 204 No Content'))
                    assert_closed_head(head)
                    pairs = header_lines(head)
                    self.assertFalse(any(k in (b'content-length', b'transfer-encoding') for k, _ in pairs), head)
                    self.assertEqual(await asyncio.wait_for(reader.read(), 2), b'')
                    self.assertEqual(len(unix_requests), 1)

                with self.subTest('unix-ws-100-refused'):
                    unix_mode[0] = '100'
                    unix_requests.clear()
                    reader, writer = await asyncio.open_connection('127.0.0.1', port)
                    box.clients.append(writer)
                    writer.write(UPGRADE + b'\r\n')
                    await writer.drain()
                    self.assertEqual(await asyncio.wait_for(reader.read(), 2), b'')
                    self.assertEqual(len(unix_requests), 1)
            finally:
                service.close()

    async def test_buffered_close_frees_places_across_http_and_https(self):
        """Buffered HTTP and HTTPS answers that drain after writer.close()
        must never retain admission places or lock out clients."""
        body = b'B' * (64 * 1024)
        async def backend(reader, writer):
            try:
                raw = await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'), 5)
                payload = body if b'/buf' in raw else b'ok'
                writer.write(f'HTTP/1.1 200 OK\r\nContent-Length: {len(payload)}\r\nConnection: close\r\n\r\n'.encode() + payload)
                await writer.drain()
            except (OSError, asyncio.TimeoutError, asyncio.IncompleteReadError):
                pass
            finally:
                writer.close()

        with tempfile.TemporaryDirectory() as directory:
            cert, key = directory + '/box.crt', directory + '/box.key'
            subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-subj', '/CN=box.local',
                            '-days', '2', '-keyout', key, '-out', cert], check=True, capture_output=True)
            server_ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            server_ctx.minimum_version = ssl.TLSVersion.TLSv1_2
            server_ctx.load_cert_chain(cert, key)
            trust_ctx = ssl.create_default_context(cafile=cert)

        loop = asyncio.get_running_loop()
        loop_errors = []
        prev_handler = loop.get_exception_handler()
        loop.set_exception_handler(lambda lp, ctx: loop_errors.append(ctx))
        self.addCleanup(loop.set_exception_handler, prev_handler)

        real_socket = socket.socket
        ports = {}
        def bound_small(family, name, address, port, factory=None, index=0):
            sock = real_socket(socket.AF_INET, socket.SOCK_STREAM)
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4096)
            sock.bind(('127.0.0.1', 0))
            sock.listen(256)
            sock.setblocking(False)
            ports[port] = sock.getsockname()[1]
            return sock

        scenarios = [
            ('one-address-300', ['127.0.0.2'] * 300),
            ('two-addresses-300', ['127.0.0.2', '127.0.0.3'] * 150),
            ('128-addresses', [f'127.0.1.{i}' for i in range(1, 129)]),
        ]
        async with await asyncio.start_server(backend, '127.0.0.1', 0) as service:
            backend_addr = service.sockets[0].getsockname()[:2]
            for scheme in ('http', 'https'):
                for name, addrs in scenarios:
                    with self.subTest(scheme=scheme, scenario=name):
                        ports.clear()
                        loop_errors.clear()
                        async with Box([ETH7]) as box:
                            box.front.event_fence()
                            box.front.backend_address = backend_addr
                            box.front.contexts = [(80, None), (443, server_ctx)]
                            with patch.object(m, 'bound_socket', bound_small):
                                await box.front.reconcile()

                            async def buffered_http(local_ip):
                                s = real_socket(socket.AF_INET, socket.SOCK_STREAM)
                                s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
                                s.bind((local_ip, 0))
                                s.setblocking(False)
                                try:
                                    await loop.sock_connect(s, ('127.0.0.1', ports[80]))
                                    await loop.sock_sendall(s, b'GET /buf HTTP/1.1\r\nHost: box.local\r\n\r\n')
                                    await asyncio.sleep(0.015)
                                    got = 0
                                    while chunk := await asyncio.wait_for(loop.sock_recv(s, 65536), 5):
                                        got += len(chunk)
                                    self.assertGreaterEqual(got, len(body))
                                finally:
                                    s.close()

                            async def buffered_https(local_ip):
                                s = real_socket(socket.AF_INET, socket.SOCK_STREAM)
                                s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
                                s.bind((local_ip, 0))
                                s.setblocking(False)
                                await loop.sock_connect(s, ('127.0.0.1', ports[443]))
                                reader, writer = await asyncio.open_connection(sock=s, ssl=trust_ctx, server_hostname='box.local')
                                try:
                                    writer.write(b'GET /buf HTTP/1.1\r\nHost: box.local\r\n\r\n')
                                    await writer.drain()
                                    await asyncio.sleep(0.015)
                                    data = await asyncio.wait_for(reader.read(), 5)
                                    self.assertTrue(data.endswith(body))
                                finally:
                                    writer.close()

                            async def check_normal(local_ip):
                                for port, ctx in [(ports[80], None), (ports[443], trust_ctx)]:
                                    r, w = await asyncio.open_connection(
                                        '127.0.0.1', port, ssl=ctx,
                                        server_hostname='box.local' if ctx else None,
                                        local_addr=(local_ip, 0),
                                    )
                                    try:
                                        w.write(b'GET /ok HTTP/1.1\r\nHost: box.local\r\n\r\n')
                                        await w.drain()
                                        self.assertTrue((await asyncio.wait_for(r.read(), 3)).endswith(b'ok'))
                                    finally:
                                        w.close()

                            async def wait_empty():
                                for _ in range(50):
                                    if not box.front.places and not box.front.tasks:
                                        return
                                    await asyncio.sleep(0.02)

                            runner = buffered_http if scheme == 'http' else buffered_https
                            for off in range(0, len(addrs), 20):
                                await asyncio.gather(*(runner(ip) for ip in addrs[off:off + 20]))
                            await wait_empty()
                            self.assertEqual(len(box.front.places), 0)
                            self.assertEqual(len(box.front.tasks), 0)
                            self.assertEqual(loop_errors, [])
                            await check_normal(addrs[0])
                            await check_normal('127.0.2.1')
                            await wait_empty()
                            self.assertEqual(len(box.front.places), 0)

    async def test_aborted_tls_handshakes_free_places(self):
        """Aborted TLS handshakes across FIN, RST, certificate alert, silent
        timeout and retire must leave no retained places or errors."""
        with tempfile.TemporaryDirectory() as directory:
            cert, key = directory + '/box.crt', directory + '/box.key'
            subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-subj', '/CN=box.local',
                            '-days', '2', '-keyout', key, '-out', cert], check=True, capture_output=True)
            server_ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            server_ctx.minimum_version = ssl.TLSVersion.TLSv1_2
            server_ctx.load_cert_chain(cert, key)
            trust_ctx = ssl.create_default_context(cafile=cert)
            untrust_ctx = ssl.create_default_context()

        hello_ctx = ssl.create_default_context()
        hello_ctx.check_hostname = False
        hello_ctx.verify_mode = ssl.CERT_NONE
        in_bio, out_bio = ssl.MemoryBIO(), ssl.MemoryBIO()
        with contextlib.suppress(ssl.SSLWantReadError):
            hello_ctx.wrap_bio(in_bio, out_bio, server_hostname='box.local').do_handshake()
        client_hello = out_bio.read()

        loop = asyncio.get_running_loop()
        loop_errors = []
        prev_handler = loop.get_exception_handler()
        loop.set_exception_handler(lambda lp, ctx: loop_errors.append(ctx))
        self.addCleanup(loop.set_exception_handler, prev_handler)

        async with Box([ETH7]) as box:
            box.front.event_fence()
            box.front.contexts = [(443, server_ctx)]
            await box.front.reconcile()
            port = box.ports[(ETH7['ifname'], ETH7['addr_info'][0]['local'])]

            def rst(sock):
                with contextlib.suppress(OSError):
                    sock.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack('ii', 1, 0))
                sock.close()

            async def wait_empty():
                for _ in range(50):
                    if not box.front.places and not box.front.tasks:
                        return
                    await asyncio.sleep(0.02)

            for _ in range(5):
                # Cut after ClientHello (FIN and RST)
                for use_rst in (False, True):
                    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
                    s.setblocking(False)
                    await loop.sock_connect(s, ('127.0.0.1', port))
                    await loop.sock_sendall(s, client_hello)
                    await asyncio.sleep(0.01)
                    rst(s) if use_rst else s.close()
                # Immediate RST before any bytes
                s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
                s.setblocking(False)
                await loop.sock_connect(s, ('127.0.0.1', port))
                rst(s)
                # Untrusted certificate alert
                with contextlib.suppress(OSError, ssl.SSLError):
                    _, w = await asyncio.open_connection('127.0.0.1', port, ssl=untrust_ctx, server_hostname='box.local')
                    w.close()

            await wait_empty()
            self.assertEqual(len(box.front.places), 0)
            self.assertEqual(loop_errors, [])

            # Silent client timeout (scaled)
            real_start_tls = asyncio.StreamWriter.start_tls
            def fast_start_tls(writer, ctx, *, ssl_handshake_timeout=None, **kw):
                return real_start_tls(writer, ctx, ssl_handshake_timeout=0.05, **kw)
            with patch.object(asyncio.StreamWriter, 'start_tls', fast_start_tls):
                _, w = await asyncio.open_connection('127.0.0.1', port)
                box.clients.append(w)
                await asyncio.sleep(0.15)
                w.close()
            await wait_empty()
            self.assertEqual(len(box.front.places), 0)

            # Normal TLS client still works
            r, w = await asyncio.open_connection('127.0.0.1', port, ssl=trust_ctx, server_hostname='box.local')
            box.clients.append(w)
            w.write(UPGRADE + b'\r\n')
            await w.drain()
            self.assertTrue((await asyncio.wait_for(r.readuntil(b'\r\n\r\n'), 2)).startswith(b'HTTP/1.1 101 '))
            self.assertTrue(await box.alive(r, w))

            # Retire during an open handshake
            _, w2 = await asyncio.open_connection('127.0.0.1', port)
            box.clients.append(w2)
            await asyncio.sleep(0.02)
            box.front.event_fence()
            await wait_empty()
            self.assertEqual(len(box.front.places), 0)
            self.assertEqual(loop_errors, [])

    async def test_place_freed_when_close_abort_logging_or_cancel_fails(self):
        """Every exit path must free the place once even when close, abort,
        logging, registration or cancellation fails; eviction, basis retirement
        and monitor resubscription must remain recoverable."""
        class FaultyWriter:
            def __init__(self, *, close_exc=None, abort_exc=None, wait_exc=None,
                         none_transport=False, start_tls_none=False, log_on_abort=False):
                self._close_exc = close_exc
                self._abort_exc = abort_exc
                self._wait_exc = wait_exc
                self._start_tls_none = start_tls_none
                self._log_on_abort = log_on_abort
                self.aborted = 0
                self.closed = 0
                self._closing = False
                if none_transport:
                    self.transport = None
                else:
                    outer = self
                    class T:
                        def abort(self_t):
                            outer.aborted += 1
                            if outer._log_on_abort:
                                logging.getLogger('button-ingress.test').warning('abort diagnostic')
                            if outer._abort_exc:
                                raise outer._abort_exc
                    self.transport = T()
            def get_extra_info(self, name, default=None):
                return ('192.0.2.5', 12345) if name == 'peername' else ('192.0.2.1', 80)
            def is_closing(self):
                return self._closing
            def close(self):
                self.closed += 1
                self._closing = True
                if self._close_exc:
                    raise self._close_exc
            async def wait_closed(self):
                if self._wait_exc:
                    raise self._wait_exc
            async def start_tls(self, ctx, **kw):
                if self._start_tls_none:
                    self.transport = None

        class BrokenReader:
            async def readuntil(self, sep):
                raise asyncio.IncompleteReadError(b'', None)

        class FailingLogHandler(logging.Handler):
            def handle(self, record):
                raise OSError('logging sink failed')

        cases = [
            ('abort-attribute-error', dict(abort_exc=AttributeError("'NoneType' object has no attribute 'call_soon'")), None, None),
            ('abort-runtime-error', dict(abort_exc=RuntimeError('ssl state')), None, None),
            ('abort-logging-fails', dict(log_on_abort=True), None, None),
            ('close-runtime-error', dict(close_exc=RuntimeError('close failed')), None, None),
            ('wait-closed-cancelled', dict(wait_exc=asyncio.CancelledError()), None, asyncio.CancelledError),
            ('start-tls-returns-none-transport', dict(start_tls_none=True), object(), None),
        ]
        log = logging.getLogger('button-ingress.test')
        log.propagate = False
        failing_handler = FailingLogHandler()
        log.addHandler(failing_handler)
        self.addCleanup(log.removeHandler, failing_handler)

        for name, kw, ctx, expected_exc in cases:
            with self.subTest(name):
                async with Box([ETH7]) as box:
                    basis = next(iter(box.front.bases.values()))
                    writer = FaultyWriter(**kw)
                    task = asyncio.create_task(box.front.accept(BrokenReader(), writer, basis, context=ctx))
                    if expected_exc is None:
                        await task
                    else:
                        with self.assertRaises(expected_exc):
                            await task
                    self.assertEqual(len(box.front.places), 0)
                    self.assertEqual(len(box.front.tasks), 0)
                    self.assertNotIn(task, basis.tasks)
                    self.assertNotIn(writer, basis.writers)

        # MemoryError right after place() succeeds (during basis.writers.add) must still free the place.
        with self.subTest('registration-memory-error-after-admission'):
            async with Box([ETH7]) as box:
                basis = next(iter(box.front.bases.values()))
                class FailingWriters(set):
                    def add(self, item):
                        raise MemoryError('oom')
                basis.writers = FailingWriters()
                writer = FaultyWriter()
                task = asyncio.create_task(box.front.accept(BrokenReader(), writer, basis))
                with self.assertRaises(MemoryError):
                    await task
                self.assertEqual(len(box.front.places), 0)
                self.assertEqual(len(box.front.tasks), 0)
                self.assertEqual(len(basis.tasks), 0)
                self.assertEqual(len(basis.writers), 0)
                self.assertGreaterEqual(writer.aborted, 1)

        # Second transport.abort() in FrontDoor.place() eviction: a broken
        # victim transport must still pop and cancel the victim and admit
        # the newcomer, and the victim's own cleanup must not disturb others.
        with self.subTest('place-eviction-broken-victim'):
            async with Box([ETH7]) as box:
                evicted_task = asyncio.create_task(asyncio.sleep(10))
                broken_victim = FaultyWriter(abort_exc=AttributeError("'NoneType' object has no attribute 'call_soon'"))
                other_tasks = []
                try:
                    for _ in range(m.MAX_CONNECTIONS - 1):
                        t = asyncio.create_task(asyncio.sleep(10))
                        other_tasks.append(t)
                        box.front.places[t] = ('192.0.2.9', FaultyWriter())
                    box.front.places[evicted_task] = ('192.0.2.9', broken_victim)
                    newcomer = asyncio.current_task()
                    self.assertTrue(box.front.place(newcomer, FaultyWriter(), '192.0.2.2'))
                    self.assertNotIn(evicted_task, box.front.places)
                    self.assertIn(newcomer, box.front.places)
                    self.assertTrue(evicted_task.cancelling() or evicted_task.cancelled())
                    self.assertEqual(broken_victim.aborted, 1)
                    self.assertIsNone(box.front.places.pop(evicted_task, None))
                    self.assertIn(newcomer, box.front.places)
                finally:
                    box.front.places.clear()
                    evicted_task.cancel()
                    for t in other_tasks:
                        t.cancel()
                    await asyncio.gather(evicted_task, *other_tasks, return_exceptions=True)

        # Basis.retire() and FrontDoor.event_fence(): one failing listener/writer
        # close or task.cancel() must not skip remaining cleanup.
        with self.subTest('retire-and-event-fence-fault-isolation'):
            b = m.Basis(ETH7, ETH7['addr_info'][0], True)
            bad_listener, good_listener = Mock(), Mock()
            bad_listener.close.side_effect = RuntimeError('listener close failed')
            bad_writer = FaultyWriter(close_exc=RuntimeError('writer close failed'))
            good_writer = FaultyWriter()
            t_bad, t_good = Mock(), Mock()
            t_bad.cancel.side_effect = RuntimeError('cancel failed')
            b.listeners = {80: bad_listener, 443: good_listener}
            b.writers = {bad_writer, good_writer}
            b.tasks = {t_bad, t_good}
            b.retire()
            self.assertFalse(b.alive)
            good_listener.close.assert_called_once()
            self.assertEqual(good_writer.closed, 1)
            t_good.cancel.assert_called_once()
            self.assertFalse(b.listeners)
            self.assertFalse(b.writers)
            self.assertFalse(b.tasks)

            async with Box([ETH7]) as box:
                ft_bad, ft_good = Mock(), Mock()
                ft_bad.cancel.side_effect = RuntimeError('cancel failed')
                box.front.tasks = {ft_bad, ft_good}
                box.front.event_fence()
                ft_good.cancel.assert_called_once()
                box.front.tasks.clear()

        # FrontDoor.resubscribe(): old monitor close failure must still replace
        # self.monitor and register the fresh monitor.
        with self.subTest('resubscribe-recovers-when-old-monitor-close-fails'):
            async with Box([ETH7]) as box:
                old_monitor, fresh_monitor = Mock(), Mock()
                old_monitor.close.side_effect = OSError('bad fd')
                box.front.monitor = old_monitor
                box.front.loop = Mock()
                box.front.needs_subscription = True
                with patch.object(m.socket, 'socket', return_value=fresh_monitor):
                    box.front.resubscribe()
                self.assertIs(box.front.monitor, fresh_monitor)
                self.assertFalse(box.front.needs_subscription)
                box.front.loop.remove_reader.assert_called_once_with(old_monitor)
                box.front.loop.add_reader.assert_called_once_with(fresh_monitor, box.front.event)

    async def test_slow_closing_visitor_holds_place_until_drain_or_30s(self):
        """A visitor that stops reading still keeps its place while
        writer.wait_closed() runs, up to the 30 s limit, then releases it."""
        body = b'S' * (48 * 1024)
        async def backend(reader, writer):
            await reader.readuntil(b'\r\n\r\n')
            writer.write(f'HTTP/1.1 200 OK\r\nContent-Length: {len(body)}\r\nConnection: close\r\n\r\n'.encode() + body)
            await writer.drain()
            writer.close()

        loop = asyncio.get_running_loop()
        loop_errors = []
        prev_handler = loop.get_exception_handler()
        loop.set_exception_handler(lambda lp, ctx: loop_errors.append(ctx))
        self.addCleanup(loop.set_exception_handler, prev_handler)

        real_socket = socket.socket
        ports = {}
        def bound_small(family, name, address, port, factory=None, index=0):
            sock = real_socket(socket.AF_INET, socket.SOCK_STREAM)
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4096)
            sock.bind(('127.0.0.1', 0))
            sock.listen(64)
            sock.setblocking(False)
            ports[port] = sock.getsockname()[1]
            return sock

        async with Box([ETH7]) as box, await asyncio.start_server(backend, '127.0.0.1', 0) as service:
            box.front.event_fence()
            box.front.backend_address = service.sockets[0].getsockname()[:2]
            box.front.contexts = [(80, None)]
            with patch.object(m, 'bound_socket', bound_small):
                await box.front.reconcile()

            real_wait_closed = asyncio.StreamWriter.wait_closed

            # 1. Holds place while stalled in wait_closed(), then frees it once the client drains.
            entered = asyncio.Event()
            async def tracked_wait_closed(writer):
                if writer.get_extra_info('sockname')[1] == ports[80]:
                    entered.set()
                return await real_wait_closed(writer)

            s = real_socket(socket.AF_INET, socket.SOCK_STREAM)
            s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
            s.setblocking(False)
            try:
                with patch.object(asyncio.StreamWriter, 'wait_closed', tracked_wait_closed):
                    await loop.sock_connect(s, ('127.0.0.1', ports[80]))
                    await loop.sock_sendall(s, b'GET /slow HTTP/1.1\r\nHost: box.local\r\n\r\n')
                    await asyncio.wait_for(entered.wait(), 2)
                    self.assertEqual(len(box.front.tasks), 0)
                    self.assertEqual(len(box.front.places), 1)
                    while await asyncio.wait_for(loop.sock_recv(s, 65536), 3):
                        pass
            finally:
                s.close()
            for _ in range(40):
                if not box.front.places:
                    break
                await asyncio.sleep(0.02)
            self.assertEqual(len(box.front.places), 0)
            self.assertEqual(loop_errors, [])

            # 2. Never drains: holds place until the 30 s wait_closed limit (scaled),
            # then aborts and frees the place.
            entered2 = asyncio.Event()
            async def tracked_wait_closed2(writer):
                if writer.get_extra_info('sockname')[1] == ports[80]:
                    entered2.set()
                return await real_wait_closed(writer)

            real_wait = asyncio.wait_for
            close_limits = []
            def scaled(coro, limit):
                if limit == 30:
                    close_limits.append(limit)
                    return real_wait(coro, 0.15)
                return real_wait(coro, limit)

            s2 = real_socket(socket.AF_INET, socket.SOCK_STREAM)
            s2.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
            s2.setblocking(False)
            try:
                with patch.object(asyncio.StreamWriter, 'wait_closed', tracked_wait_closed2), \
                     patch.object(m.asyncio, 'wait_for', scaled):
                    await loop.sock_connect(s2, ('127.0.0.1', ports[80]))
                    await loop.sock_sendall(s2, b'GET /stall HTTP/1.1\r\nHost: box.local\r\n\r\n')
                    await asyncio.wait_for(entered2.wait(), 2)
                    self.assertEqual(len(box.front.tasks), 0)
                    self.assertEqual(len(box.front.places), 1)
                    await asyncio.sleep(0.25)
                    self.assertEqual(len(box.front.places), 0)
            finally:
                s2.close()
            self.assertEqual(close_limits, [30])
            self.assertEqual(loop_errors, [])

if __name__ == '__main__': unittest.main()
