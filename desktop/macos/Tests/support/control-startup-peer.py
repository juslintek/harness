import json
import os
import socket
import stat
import struct
import sys
import time

path, epoch, generation, mode, receipt = sys.argv[1:]
generation = int(generation)
inherited = []
for descriptor in range(3, 256):
    try:
        if stat.S_ISSOCK(os.fstat(descriptor).st_mode):
            inherited.append(descriptor)
    except OSError:
        pass


def record(**values):
    values['inheritedSockets'] = inherited
    with open(receipt + '.next', 'w') as stream:
        json.dump(values, stream)
    os.replace(receipt + '.next', receipt)


def envelope(operation, sequence, body):
    return dict(v=1, op=operation, epoch=epoch, tx='', generation=generation, seq=sequence, body=body)


def encode(message):
    return json.dumps(message, separators=(',', ':')).encode()


def send(client, payload):
    client.sendall(struct.pack('>I', len(payload)) + payload)


def receive(client):
    header = b''
    while len(header) < 4:
        chunk = client.recv(4 - len(header))
        if not chunk:
            raise EOFError()
        header += chunk
    length = struct.unpack('>I', header)[0]
    body = b''
    while len(body) < length:
        chunk = client.recv(length - len(body))
        if not chunk:
            raise EOFError()
        body += chunk
    return json.loads(body)


record(phase='launched')
sys.stdin.readline()
if mode == 'idle':
    sys.stdin.readline()
    sys.exit(0)
if mode == 'stdout':
    print('HARNESS_PORT=12345 ACTIVE_READY {"port":12345}', flush=True)
    record(phase='stdout')
    sys.stdin.readline()
    sys.exit(0)

client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
client.settimeout(4)
try:
    client.connect(path)
    hello = envelope('HELLO', 1, dict(backend='zig', version='fixture', commit=None, controlProtocol=1))
    if mode in ('commit40', 'commit64'):
        hello['body']['commit'] = 'a' * int(mode[6:])
    elif mode == 'unicode-boundary':
        hello['body']['version'] = 'e\u0301' * 64
    elif mode == 'string-punctuation':
        hello['body']['version'] = 'fixture,} \" ,] \\\" ,}'
    payload = encode(hello)
    if mode == 'max-frame':
        payload += b' ' * (131072 - len(payload))
    if mode == 'oversized':
        client.sendall(struct.pack('>I', 131073))
    elif mode == 'zero':
        client.sendall(b'\x00\x00\x00\x00')
    elif mode == 'partial-header':
        client.sendall(b'\x00\x00')
    elif mode == 'partial-close':
        client.sendall(b'\x00\x00')
        client.shutdown(socket.SHUT_WR)
    elif mode == 'partial-body':
        client.sendall(struct.pack('>I', len(payload)) + payload[:5])
    else:
        if mode == 'hello-trailing-envelope':
            payload = payload[:-1] + b',}'
        elif mode == 'hello-trailing-body':
            payload = payload[:-2] + b',}}'
        elif mode == 'hello-trailing-space':
            payload = payload[:-1] + b', \n\t}'
        elif mode == 'hello-leading-comma':
            payload = b'{,' + payload[1:]
        elif mode == 'hello-double-comma':
            payload = payload.replace(b',"op"', b',,"op"')
        elif mode == 'hello-block-comment':
            payload = b'/*x*/' + payload
        elif mode == 'bom':
            payload = b'\xef\xbb\xbf' + payload
        elif mode == 'utf8':
            payload = b'\xff'
        elif mode == 'duplicate':
            payload = payload.replace(b'"v":1', b'"v":1,"\\u0076":1')
        elif mode == 'nested-duplicate':
            payload = payload.replace(b'"backend":"zig"', b'"backend":"zig","extra":{"a":1,"\\u0061":2}')
        elif mode == 'unknown':
            hello['extra'] = 1
            payload = encode(hello)
        elif mode == 'bool':
            hello['generation'] = True
            payload = encode(hello)
        elif mode == 'decimal-integer':
            payload = payload.replace(b'"v":1', b'"v":1.0')
        elif mode == 'exponent-integer':
            payload = payload.replace(b'"v":1', b'"v":1e0')
        elif mode == 'negative':
            hello['seq'] = -1
            payload = encode(hello)
        elif mode == 'max-number':
            hello['generation'] = 9007199254740992
            payload = encode(hello)
        elif mode == 'protocol-bool':
            hello['body']['controlProtocol'] = True
            payload = encode(hello)
        elif mode == 'commit':
            hello['body']['commit'] = 'ABCDEF' * 8
            payload = encode(hello)
        elif mode == 'empty-version':
            hello['body']['version'] = ''
            payload = encode(hello)
        elif mode == 'long-version':
            hello['body']['version'] = 'a' * 129
            payload = encode(hello)
        elif mode == 'fraction':
            hello['seq'] = 1.5
            payload = encode(hello)
        elif mode == 'string-number':
            hello['v'] = '1'
            payload = encode(hello)
        elif mode == 'epoch':
            hello['epoch'] = '0' * 32
            payload = encode(hello)
        elif mode == 'generation':
            hello['generation'] += 1
            payload = encode(hello)
        elif mode == 'tx':
            hello['tx'] = 'startup'
            payload = encode(hello)
        elif mode == 'ack':
            hello['op'] = 'HELLO_ACK'
            payload = encode(hello)
        elif mode == 'invalid-json':
            payload = b'{"v":1,}'
        elif mode == 'trailing-json':
            payload += b'{}'
        if mode == 'pipeline':
            frame = struct.pack('>I', len(payload)) + payload
            client.sendall(frame + frame)
        else:
            send(client, payload)
    acknowledgement = receive(client)
    if mode == 'hello-pause':
        record(phase='hello', acknowledgement=acknowledgement)
        sys.stdin.readline()
    ready = envelope('ACTIVE_READY', 2, dict(port=12345, instanceId='a1920d2f-4bdb-4b83-9051-6e9675790e54', version=hello['body']['version'], commit=hello['body']['commit']))
    if mode == 'ready-bool':
        ready['body']['port'] = True
    elif mode == 'ready-unknown':
        ready['body']['extra'] = 1
    elif mode == 'ready-commit':
        ready['body']['commit'] = 'a' * 40
    elif mode == 'ready-float':
        ready['body']['port'] = 12345.0
    elif mode == 'ready-zero':
        ready['body']['port'] = 0
    elif mode == 'ready-high':
        ready['body']['port'] = 65536
    elif mode == 'ready-version':
        ready['body']['version'] = 'other'
    elif mode == 'ready-uuid':
        ready['body']['instanceId'] = 'A1920D2F-4BDB-4B83-9051-6E9675790E54'
    ready_payload = encode(ready)
    if mode == 'ready-trailing-envelope':
        ready_payload = ready_payload[:-1] + b',}'
    elif mode == 'ready-trailing-body':
        ready_payload = ready_payload[:-2] + b',}}'
    elif mode == 'ready-trailing-space':
        ready_payload = ready_payload[:-2] + b', \n\t}}'
    send(client, ready_payload)
    ready_ack = receive(client)
    record(phase='ready', acknowledgement=acknowledgement, readyAcknowledgement=ready_ack)
    if mode == 'replay':
        send(client, encode(ready))
        receive(client)
    elif mode == 'reconnect':
        client.close()
        client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        client.settimeout(4)
        client.connect(path)
        send(client, payload)
        receive(client)
    elif mode == 'post-ready-partial':
        client.sendall(b'\x00')
        receive(client)
    else:
        sys.stdin.readline()
except (OSError, EOFError, ValueError) as failure:
    record(phase='rejected', failure=type(failure).__name__)
    sys.stdin.readline()
finally:
    client.close()
