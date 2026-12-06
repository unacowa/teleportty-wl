#!/usr/bin/env python3
"""A throwaway Nostr relay for tests: stdlib only, keeps events in memory,
replaces addressable events (kind 30000-39999) by (pubkey, kind, d)."""
import base64, hashlib, json, socket, struct, sys, threading

events = {}          # key -> event
subs = []            # (conn, sub_id, filters)
lock = threading.Lock()

def send(conn, obj):
    data = json.dumps(obj, separators=(',', ':')).encode()
    n = len(data)
    head = b'\x81' + (bytes([n]) if n < 126 else b'\x7e' + struct.pack('>H', n) if n < 65536 else b'\x7f' + struct.pack('>Q', n))
    try: conn.sendall(head + data)
    except OSError: pass

def match(ev, f):
    if 'authors' in f and ev['pubkey'] not in f['authors']: return False
    if 'kinds' in f and ev['kind'] not in f['kinds']: return False
    if 'ids' in f and ev['id'] not in f['ids']: return False
    if 'since' in f and ev['created_at'] < f['since']: return False
    for k, vals in f.items():
        if k.startswith('#'):
            if not any(t[0] == k[1:] and len(t) > 1 and t[1] in vals for t in ev['tags']): return False
    return True

def handle(conn, msg):
    if msg[0] == 'EVENT':
        ev = msg[1]
        d = next((t[1] for t in ev['tags'] if t[0] == 'd' and len(t) > 1), '')
        key = (ev['pubkey'], ev['kind'], d) if 30000 <= ev['kind'] < 40000 else ev['id']
        with lock:
            old = events.get(key)
            newer = old is None or (ev['created_at'], old['id']) > (old['created_at'], ev['id'])
            if newer: events[key] = ev
            targets = [(c, sid) for c, sid, fs in subs if newer and any(match(ev, f) for f in fs)]
        send(conn, ['OK', ev['id'], True, '' if newer else 'duplicate: have a newer one'])
        for c, sid in targets: send(c, ['EVENT', sid, ev])
        print('EVENT', d, ev['created_at'], 'kept' if newer else 'older', flush=True)
    elif msg[0] == 'REQ':
        sid, fs = msg[1], msg[2:]
        with lock:
            found = [e for e in events.values() if any(match(e, f) for f in fs)]
            subs.append((conn, sid, fs))
        for e in found: send(conn, ['EVENT', sid, e])
        send(conn, ['EOSE', sid])
    elif msg[0] == 'CLOSE':
        with lock: subs[:] = [s for s in subs if not (s[0] is conn and s[1] == msg[1])]

def recvn(conn, n):
    buf = b''
    while len(buf) < n:
        chunk = conn.recv(n - len(buf))
        if not chunk: raise OSError
        buf += chunk
    return buf

def client(conn):
    try:
        req = b''
        while b'\r\n\r\n' not in req: req += conn.recv(4096)
        key = [l.split(b':', 1)[1].strip() for l in req.split(b'\r\n') if l.lower().startswith(b'sec-websocket-key')][0]
        acc = base64.b64encode(hashlib.sha1(key + b'258EAFA5-E914-47DA-95CA-C5AB0DC85B11').digest())
        conn.sendall(b'HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ' + acc + b'\r\n\r\n')
        text = b''
        while True:
            b0, b1 = recvn(conn, 2)
            n = b1 & 0x7f
            if n == 126: n = struct.unpack('>H', recvn(conn, 2))[0]
            elif n == 127: n = struct.unpack('>Q', recvn(conn, 8))[0]
            mask = recvn(conn, 4) if b1 & 0x80 else b'\0\0\0\0'
            data = bytes(c ^ mask[i % 4] for i, c in enumerate(recvn(conn, n)))
            op = b0 & 0x0f
            if op == 8: break
            if op == 9: conn.sendall(b'\x8a' + bytes([len(data)]) + data); continue
            if op in (0, 1):
                text += data
                if b0 & 0x80:
                    handle(conn, json.loads(text)); text = b''
    except (OSError, IndexError, ValueError): pass
    finally:
        with lock: subs[:] = [s for s in subs if s[0] is not conn]
        conn.close()

srv = socket.socket(); srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(('127.0.0.1', int(sys.argv[1]))); srv.listen()
print('relay on', sys.argv[1], flush=True)
while True:
    c, _ = srv.accept()
    threading.Thread(target=client, args=(c,), daemon=True).start()
