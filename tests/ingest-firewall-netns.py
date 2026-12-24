#!/usr/bin/python3
"""Real packets against the image's ingress firewall; run only in a disposable root network namespace.

This namespace is the box, a second one is everybody else. One veth pair per link
name carries every kind of sender. Prints one line per attempt:
    in|out <link> <kind of address> <port> open|refused|silent
"""
import contextlib
import errno
import itertools
import os
import pathlib
import socket
import subprocess
import time

RULES = pathlib.Path(__file__).resolve().parents[1] / 'mkosi/runtime/ingest-firewall/ingest-firewall.nft'
LINKS = ('eth0', 'wlan0', 'wwan0', 'ppp0', 'usb0', 'enx020000000001', 'eth1')
TCP = (22, 80, 443, 1935, 5201)


def networks(n):
    """Kind of address -> network prefix; the box is host 1, the other side host 2."""
    return {
        'public4': f'203.0.113.{16 * n}/28', 'carrier4': f'100.64.{n}.0/24',
        '10/8': f'10.0.{n}.0/24', '172.16/12': f'172.20.{n}.0/24',
        '192.168/16': f'192.168.{n}.0/24', '169.254/16': f'169.254.{n}.0/24',
        'public6': f'2001:db8:{n}::/64', 'fc00::/7': f'fd00:{n}::/64', 'fe80::/10': f'fe80::{n}:0/64',
    }


def host(network, number):
    prefix = network.split('/')[0]
    head, _, last = prefix.rpartition(':' if ':' in prefix else '.')
    return f'{head}:{number}' if ':' in prefix else f'{head}.{int(last) + number}'


def ip(*lines):
    subprocess.run(['ip', '-batch', '-'], input='\n'.join(lines) + '\n', text=True, check=True)


def endpoint(address, port, kind):
    return socket.getaddrinfo(address, port, type=kind, flags=socket.AI_NUMERICHOST)[0]


def listen(kind, port):
    sock = socket.socket(socket.AF_INET6, kind)
    sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
    sock.bind(('::', port))
    sock.setblocking(False)
    if kind == socket.SOCK_STREAM:
        sock.listen(256)
    return sock


def connect(source, target, port):
    family, kind, _, _, address = endpoint(target, port, socket.SOCK_STREAM)
    sock = socket.socket(family, kind)
    sock.setblocking(False)
    sock.bind(endpoint(source, 0, kind)[4])
    return sock, sock.connect_ex(address)


def outcome(sock, error):
    if error == errno.EINPROGRESS:
        error = sock.getsockopt(socket.SOL_SOCKET, socket.SO_ERROR)
    if error == errno.ECONNREFUSED:
        return 'refused'
    if error:
        return os.strerror(error)
    try:
        sock.getpeername()
        return 'open'
    except OSError:
        return 'silent'


box = os.open('/proc/self/ns/net', os.O_RDONLY)
os.unshare(os.CLONE_NEWNET)
world = os.open('/proc/self/ns/net', os.O_RDONLY)
os.setns(box)


@contextlib.contextmanager
def outside():
    os.setns(world)
    try:
        yield
    finally:
        os.setns(box)


def bring_up(names, number):
    ip('link set lo up', *(line for n, name in enumerate(names, 1) for line in (
        f'link set {name} addrgenmode none', f'link set {name} up',
        *(f'addr add {host(net, number)}/{net.split("/")[1]} dev {name}' + (' nodad' if ':' in net else '')
          for net in networks(n).values()))))


ip(*(f'link add {name} type veth peer name far{n} netns /proc/{os.getpid()}/fd/{world}'
     for n, name in enumerate(LINKS, 1)))
bring_up(LINKS, 1)
with outside():
    bring_up([f'far{n}' for n in range(1, len(LINKS) + 1)], 2)
subprocess.run(['nft', '-f', str(RULES)], check=True)

servers = [listen(socket.SOCK_STREAM, port) for port in TCP]
srt = listen(socket.SOCK_DGRAM, 4001)
with outside():
    servers += [listen(socket.SOCK_STREAM, port) for port in TCP]
    sender = {family: socket.socket(family, socket.SOCK_DGRAM) for family in (socket.AF_INET, socket.AF_INET6)}

attempts, datagrams = {}, {}
for (n, link), port in itertools.product(enumerate(LINKS, 1), TCP):
    for kind, net in networks(n).items():
        near, far = host(net, 1), host(net, 2)
        with outside():
            zone = f'%far{n}' if kind == 'fe80::/10' else ''
            attempts['in', link, kind, port] = connect(far + zone, near + zone, port)
            if port == TCP[0]:
                family, _, _, _, address = endpoint(near + zone, 4001, socket.SOCK_DGRAM)
                sender[family].sendto(f'{link} {kind}'.encode(), address)
                datagrams[f'{link} {kind}'] = 'silent'
        zone = f'%{link}' if kind == 'fe80::/10' else ''
        attempts['out', link, kind, port] = connect(near + zone, far + zone, port)

time.sleep(2)
with contextlib.suppress(BlockingIOError):
    while True:
        datagrams[srt.recv(100).decode()] = 'open'
for label, attempt in attempts.items():
    print(*label, outcome(*attempt))
for label, seen in datagrams.items():
    print('in', label, 'srt', seen)
