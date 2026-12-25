#!/usr/bin/python3
"""Run only inside a disposable root network namespace; no host networking."""
import asyncio
import importlib.util
import os
import pathlib
import socket
import ssl
import subprocess
import tempfile

root = pathlib.Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('ingress', root / 'mkosi/runtime/button-ingress/ingress.py')
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
def run(*args):
    subprocess.run(args, check=True, stdout=subprocess.DEVNULL)

async def session_scope(pid, run):
    """Real kernel rtnetlink messages drive the front door's session scope."""
    front = m.FrontDoor([(18889, None)])
    async def echo(reader, writer):
        await reader.readuntil(b'\r\n\r\n')
        writer.write(b'HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n')
        while data := await reader.read(65536):
            writer.write(data)
            await writer.drain()
        writer.close()
    backend = await asyncio.start_server(echo, '127.0.0.1', 0)
    front.backend_address = backend.sockets[0].getsockname()[:2]
    runner = asyncio.create_task(front.run())
    async def until(check, what):
        for _ in range(100):
            if check():
                return
            await asyncio.sleep(0.05)
        raise AssertionError('timed out waiting for ' + what)
    def bound(name, local):
        return any(b.name == name and b.local == local and 18889 in b.listeners for b in front.bases.values())
    async def connect():
        own = os.open('/proc/self/ns/net', os.O_RDONLY)
        theirs = os.open(f'/proc/{pid}/ns/net', os.O_RDONLY)
        try:
            os.setns(theirs, os.CLONE_NEWNET)
            sock = socket.socket()
        finally:
            os.setns(own, os.CLONE_NEWNET)
            os.close(own)
            os.close(theirs)
        sock.setblocking(False)
        await asyncio.wait_for(asyncio.get_running_loop().sock_connect(sock, ('192.0.2.1', 18889)), 2)
        before = set(front.tasks)
        reader, writer = await asyncio.open_connection(sock=sock)
        writer.write(b'GET /ws HTTP/1.1\r\nHost: box.local\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n')
        assert (await asyncio.wait_for(reader.readuntil(b'\r\n\r\n'), 2)).startswith(b'HTTP/1.1 101 ')
        task, = set(front.tasks) - before
        return reader, writer, task
    async def alive(reader, writer, task):
        writer.write(b'ping')
        await writer.drain()
        return await asyncio.wait_for(reader.readexactly(4), 2) == b'ping' and not task.done()
    try:
        await until(lambda: front.trusted_ready and bound('lan0', '192.0.2.1'), 'initial listeners')
        session = await connect()
        assert await alive(*session)
        for command in (['ip', 'link', 'add', 'clap0', 'type', 'dummy'],
                        ['ip', 'addr', 'add', '198.51.100.1/24', 'dev', 'clap0'],
                        ['ip', 'link', 'set', 'clap0', 'up'],
                        ['ip', 'addr', 'add', '192.0.2.50/24', 'dev', 'lan0'],
                        ['ip', 'link', 'del', 'vpn0'],
                        # A link message for the session's own interface with
                        # unchanged name, state, type, master and kind.
                        ['ip', 'link', 'set', 'lan0', 'mtu', '1400']):
            run(*command)
        await until(lambda: front.trusted_ready and bound('clap0', '198.51.100.1') and not bound('vpn0', '192.0.2.1'),
                    'reconciled unrelated changes')
        assert await alive(*session), 'unrelated change closed the session'
        run('ip', 'addr', 'del', '192.0.2.1/24', 'dev', 'lan0')
        await until(lambda: session[2].done(), 'own address removal to close the session')
        assert not bound('lan0', '192.0.2.1')
        run('ip', 'addr', 'add', '192.0.2.1/24', 'dev', 'lan0')
        await until(lambda: front.trusted_ready and bound('lan0', '192.0.2.1'), 'readded listener')
        session[1].close()
        session = await connect()
        assert await alive(*session)
        run('ip', 'link', 'set', 'lan0', 'down')
        await until(lambda: session[2].done(), 'own link down to close the session')
        session[1].close()
    finally:
        runner.cancel()
        await asyncio.gather(runner, return_exceptions=True)
        backend.close()


PHONE = r"""
import socket, ssl, sys
address, port, path = sys.argv[1], int(sys.argv[2]), sys.argv[3]
s = socket.socket()
s.settimeout(1)
try:
    s.connect((address, port))
    s.settimeout(3)
    if port == 443:
        context = ssl.create_default_context()
        context.check_hostname, context.verify_mode = False, ssl.CERT_NONE
        s = context.wrap_socket(s)
    upgrade = 'Upgrade: websocket\r\nConnection: Upgrade\r\n' if path == '/ws' else ''
    s.sendall(f'GET {path} HTTP/1.1\r\nHost: {address}\r\n{upgrade}\r\n'.encode())
    data = s.recv(4096)
    if path == '/ws' and b' 101 ' in data:
        s.sendall(b'ping')
        data += s.recv(4096)
    print(data.split(b'\r\n')[0].decode()[9:12] + ('+echo' if data.endswith(b'ping') else '') if data else 'closed')
except ConnectionRefusedError:
    print('refused')
except TimeoutError:
    print('silent')
except OSError as error:
    print('closed' if isinstance(error, (ConnectionResetError, ssl.SSLError)) else repr(error))
"""


async def hotspot_scope(run):
    """People on the hotspot open the box's cable address; nobody else gains a way in."""
    points, evidence, backends = set(), [], []
    # A veth cannot be an access point, nor production-eligible.
    m.access_points = lambda indexes: points & set(indexes)
    eligible = m.eligible
    m.eligible = lambda link, physical: eligible({**link, 'linkinfo': {}}, True)
    directory = tempfile.TemporaryDirectory()
    key, cert = directory.name + '/key', directory.name + '/crt'
    for link in ('lan0', 'clap0'):
        run('ip', 'link', 'del', link)
    run('openssl', 'req', '-quiet', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '2', '-subj', '/CN=box.local', '-keyout', key, '-out', cert)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(cert, key)
    front = m.FrontDoor([(80, None), (443, context)])

    def service(trusted):
        async def serve(reader, writer):
            head = await reader.readuntil(b'\r\n\r\n')
            if trusted:
                evidence.append(head)
            if head.startswith(b'GET /ws '):
                writer.write(b'HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n')
                while data := await reader.read(4096):
                    writer.write(data)
            else:
                writer.write(b'HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n')
            writer.close()
        return serve
    backends.append(await asyncio.start_server(service(False), '127.0.0.1', 0))
    front.backend_address = backends[0].sockets[0].getsockname()[:2]
    front.unix_path = directory.name + '/rpc.sock'
    backends.append(await asyncio.start_unix_server(service(True), front.unix_path))

    people = {}
    def inside(who, *args):
        run('nsenter', '-t', str(people[who].pid), '-n', *args)
    async def ask(who, address, port=80, path='/'):
        process = await asyncio.create_subprocess_exec('nsenter', '-t', str(people[who].pid), '-n', 'python3', '-c', PHONE,
                                                       address, str(port), path, stdout=subprocess.PIPE)
        return (await process.communicate())[0].decode().strip()
    async def settled():
        for _ in range(100):
            await asyncio.sleep(0.05)
            if front.trusted_ready and front.pending.done():
                return
        raise AssertionError('front door did not settle')
    def listening(link):
        return {b.local for b in front.bases.values() if b.name == link and b.family == socket.AF_INET and set(b.listeners) == {80, 443}}
    runner = None
    try:
        for who, link, box, own in [('phone', 'wlan7', '10.42.0.1', '10.42.0.23'), ('cable', 'eth7', '192.168.1.50', '192.168.1.9'),
                                    ('modem', 'usb7', '192.168.8.100', '192.168.8.1')]:
            people[who] = subprocess.Popen(['unshare', '-n', 'sleep', '120'])
            while os.readlink(f'/proc/{people[who].pid}/ns/net') == os.readlink('/proc/self/ns/net'):
                assert people[who].poll() is None
            run('ip', 'link', 'add', link, 'type', 'veth', 'peer', 'name', who + '0', 'netns', str(people[who].pid))
            run('ip', 'addr', 'add', box + '/24', 'dev', link)
            run('ip', 'link', 'set', link, 'up')
            run('sysctl', '-q', '-w', f'net.ipv4.conf.{link}.rp_filter=0')
            inside(who, 'ip', 'addr', 'add', own + '/24', 'dev', who + '0')
            inside(who, 'ip', 'link', 'set', who + '0', 'up')
            # Everything goes to the box, also what is none of theirs.
            inside(who, 'ip', 'route', 'add', 'default', 'via', box)
            inside(who, 'sysctl', '-q', '-w', f'net.ipv4.conf.{who}0.route_localnet=1')
            inside(who, 'ip', 'route', 'add', '127.0.0.1/32', 'via', box)
        # As on the box: what the cable address sends leaves by the cable.
        run('ip', 'route', 'add', 'default', 'dev', 'eth7', 'table', '100')
        run('ip', 'rule', 'add', 'from', '192.168.1.50', 'lookup', '100', 'priority', '100')
        points.add(socket.if_nametoindex('wlan7'))
        runner = asyncio.create_task(front.run())
        await asyncio.sleep(0)
        await settled()

        for address in ('10.42.0.1', '192.168.1.50'):
            for port in (80, 443):
                for path, answer in (('/', '200'), ('/ws', '101+echo')):
                    found = await ask('phone', address, port, path)
                    assert found == answer, f'phone on the hotspot, {address}:{port}{path}: {found}'
        # Button evidence only at the hotspot's own address, as before.
        assert len(evidence) == 2 and all(b'"local":"10.42.0.1"' in head for head in evidence), evidence

        async def strangers(who, *others):
            for address in (*others, '127.0.0.1'):
                for port in (80, 443):
                    found = await ask(who, address, port)
                    assert found in ('refused', 'silent'), f'{who} at {address}:{port}: {found}'
        await strangers('cable', '10.42.0.1', '192.168.8.100')
        await strangers('modem', '10.42.0.1', '192.168.1.50')
        assert await ask('cable', '192.168.1.50') == '200'

        # The router gives the cable another address.
        run('ip', 'addr', 'del', '192.168.1.50/24', 'dev', 'eth7')
        run('ip', 'addr', 'add', '192.168.1.77/24', 'dev', 'eth7')
        await asyncio.sleep(0.1)
        await settled()
        assert await ask('phone', '192.168.1.77') == '200'
        assert listening('wlan7') == {'10.42.0.1', '192.168.1.77', '192.168.8.100'}, listening('wlan7')

        # The radio joins a venue that hands out the hotspot's own address:
        # no event has told yet, and nothing answers a stranger there.
        points.clear()
        assert await ask('phone', '192.168.1.77', path='/ws') == 'closed'
        await settled()
        assert listening('wlan7') == {'10.42.0.1'}, listening('wlan7')
        await strangers('phone', '192.168.1.77', '192.168.8.100')
        # The usual change: another address on the same link.
        points.add(socket.if_nametoindex('wlan7'))
        front.schedule()
        await settled()
        assert '192.168.1.77' in listening('wlan7')
        run('ip', 'addr', 'del', '10.42.0.1/24', 'dev', 'wlan7')
        points.clear()
        run('ip', 'addr', 'add', '172.20.0.7/24', 'dev', 'wlan7')
        await asyncio.sleep(0.1)
        await settled()
        assert listening('wlan7') == {'172.20.0.7'}, listening('wlan7')
        inside('phone', 'ip', 'addr', 'add', '172.20.0.23/24', 'dev', 'phone0')
        inside('phone', 'ip', 'route', 'replace', 'default', 'via', '172.20.0.7')
        assert await ask('phone', '172.20.0.7') == '200'
        await strangers('phone', '192.168.1.77', '192.168.8.100')
        assert len(evidence) == 2, evidence
    finally:
        if runner:
            runner.cancel()
            await asyncio.gather(runner, return_exceptions=True)
        for backend in backends:
            backend.close()
        for person in people.values():
            person.kill()
            person.wait()
        m.eligible = eligible
        directory.cleanup()


child = subprocess.Popen(['unshare', '-n', 'sleep', '60'])
try:
    # Wait for unshare to complete without arbitrary timing delays.
    import os
    import time
    deadline = time.monotonic() + 3
    while os.readlink(f'/proc/{child.pid}/ns/net') == os.readlink('/proc/self/ns/net'):
        if child.poll() is not None or time.monotonic() > deadline:
            raise RuntimeError('child namespace unavailable')
    def client(*args): run('nsenter', '-t', str(child.pid), '-n', *args)
    run('ip', 'link', 'set', 'lo', 'up')
    for iface, peer, address in [('lan0', 'client0', '192.0.2.2'), ('vpn0', 'client1', '192.0.2.3')]:
        run('ip', 'link', 'add', iface, 'type', 'veth', 'peer', 'name', peer)
        run('ip', 'link', 'set', peer, 'netns', str(child.pid))
        run('ip', 'addr', 'add', '192.0.2.1/24', 'dev', iface)
        run('ip', 'link', 'set', iface, 'up')
        client('ip', 'addr', 'add', address + '/24', 'dev', peer)
        client('ip', 'link', 'set', peer, 'up')
        run('sysctl', '-q', '-w', f'net.ipv4.conf.{iface}.rp_filter=0')
    run('sysctl', '-q', '-w', 'net.ipv4.conf.all.rp_filter=0')
    listener = m.bound_socket(socket.AF_INET, 'lan0', '192.0.2.1', 18888)
    listener.settimeout(2)
    probe = "import socket,sys;s=socket.socket();s.settimeout(.5);\ntry:s.connect(('192.0.2.1',18888));ok=True\nexcept OSError:ok=False\ns.close();sys.exit(0 if ok == (sys.argv[1]=='yes') else 1)"
    client('ip', 'route', 'replace', '192.0.2.1/32', 'dev', 'client0')
    client('python3', '-c', probe, 'yes')
    conn, _ = listener.accept()
    conn.close()
    client('ip', 'route', 'replace', '192.0.2.1/32', 'dev', 'client1')
    client('python3', '-c', probe, 'no')
    listener.settimeout(.1)
    try:
        conn, _ = listener.accept()
        conn.close()
        raise AssertionError('wrong-interface ingress accepted')
    except socket.timeout:
        pass
    listener.close()
    # The backend stays wildcard in the partner application. Verify the real
    # image fence, including local access, in this same disposable namespace.
    backend = socket.socket()
    backend.bind(('0.0.0.0', 18080))
    backend.listen()
    client('python3', '-c', probe.replace('18888', '18080'), 'yes')
    accepted, _ = backend.accept()
    accepted.close()
    run('nft', '-f', str(root / 'mkosi/runtime/button-ingress/backend.nft'))
    loopback = socket.create_connection(('127.0.0.1', 18080), timeout=1)
    loopback.close()
    client('python3', '-c', probe.replace('18888', '18080'), 'no')
    backend.close()
    print('actual SO_BINDTODEVICE: direct accepted, overlapping wrong-device ingress refused')
    client('ip', 'route', 'replace', '192.0.2.1/32', 'dev', 'client0')
    asyncio.run(session_scope(child.pid, run))
    print('real netlink: unrelated link/address changes and an own MTU change keep a session; own address removal and link down close it')
    asyncio.run(hotspot_scope(run))
    print('hotspot: its people open the page at the cable address on 80 and 443, no other link reaches an address that is not its own')
finally:
    child.terminate()
    child.wait()
