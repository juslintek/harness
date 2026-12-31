#!/usr/bin/python3
import http.server
import json
import os
import pathlib
import socket
import struct
import subprocess
import sys
import threading
import time

mode = pathlib.Path(__file__).name
receipt = pathlib.Path(__file__).parent
instance = '12345678-1234-4234-8234-123456789abc'
metadata = dict(backend='zig', version='fixture', commit=None, freshLinuxRuns=False)


def record(name, value):
    destination = receipt / name
    following = destination.with_suffix('.next')
    following.write_text(json.dumps(value))
    following.replace(destination)


if sys.argv[1:] == ['version', '--json']:
    record('probe.json', dict(pid=os.getpid(), home=os.environ['HOME'],
                              harnessHome=os.environ['HARNESS_HOME'],
                              markers=[key for key in ('SANDBOX_RUNTIME', 'HARNESS_RUN_TOKEN') if key in os.environ]))
    if any(key in os.environ for key in ('SANDBOX_RUNTIME', 'HARNESS_RUN_TOKEN')):
        print('harness: refusing to run inside an agent sandbox', file=sys.stderr)
        sys.exit(1)
    if mode in ('probe-wait', 'probe-timeout'):
        time.sleep(60)
    if mode == 'old-command':
        print('unknown command: version', file=sys.stderr)
        print('usage: harness <serve|migrate|enroll>', file=sys.stderr)
        sys.exit(2)
    if mode == 'operational':
        print('database permission denied', file=sys.stderr)
        sys.exit(2)
    if mode == 'sandbox':
        print('harness: refusing to run inside an agent sandbox', file=sys.stderr)
        sys.exit(1)
    if mode == 'malformed':
        print('{"backend":"zig",')
        sys.exit(0)
    if mode in ('trailing-comma', 'duplicate-key', 'decimal-protocol', 'boolean-protocol', 'invalid-utf8'):
        encoded = json.dumps(dict(metadata, controlProtocol=1))
        if mode == 'trailing-comma':
            encoded = encoded[:-1] + ',}'
        if mode == 'duplicate-key':
            encoded = encoded[:-1] + ',"controlProtocol":1}'
        if mode == 'decimal-protocol':
            encoded = encoded.replace('"controlProtocol": 1', '"controlProtocol": 1.0')
        if mode == 'boolean-protocol':
            encoded = encoded.replace('"controlProtocol": 1', '"controlProtocol": true')
        if mode == 'invalid-utf8':
            sys.stdout.buffer.write(encoded.encode().replace(b'fixture', b'fix\xffture'))
        else:
            print(encoded)
        sys.exit(0)
    if mode == 'oversized':
        print('x' * 262144)
        sys.exit(0)
    if mode == 'probe-logs':
        print('listening on http://127.0.0.1:12345')
        print('email code delivery failed')
        sys.exit(1)
    if mode != 'old-metadata':
        metadata['controlProtocol'] = 2 if mode == 'unsupported' else 1
    print(json.dumps(metadata), flush=True)
    sys.exit(0)


def envelope(operation, sequence, body):
    return dict(v=1, op=operation, epoch=os.environ['HARNESS_EMBEDDED_CONTROL_EPOCH'],
                tx='', generation=int(os.environ['HARNESS_EMBEDDED_CONTROL_GENERATION']), seq=sequence, body=body)


def send(client, message):
    payload = json.dumps(message).encode()
    client.sendall(struct.pack('>I', len(payload)) + payload)


def receive(client):
    header = client.recv(4)
    if len(header) != 4:
        raise EOFError()
    length = struct.unpack('>I', header)[0]
    payload = b''
    while len(payload) < length:
        part = client.recv(length - len(payload))
        if not part:
            raise EOFError()
        payload += part
    return json.loads(payload)


if sys.argv[1:] == ['intruder']:
    client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    client.connect(os.environ['HARNESS_EMBEDDED_CONTROL_SOCKET'])
    try:
        send(client, envelope('HELLO', 1, dict(backend='zig', version='fixture', commit=None, controlProtocol=1)))
        receive(client)
        sys.exit(3)
    except (EOFError, ConnectionError):
        sys.exit(0)

record('serve.json', dict(pid=os.getpid(), parent=os.getppid(), environment=dict(os.environ)))
private = 'HARNESS_EMBEDDED_CONTROL_SOCKET' in os.environ
if private:
    print('listening on http://127.0.0.1:1', flush=True)
    print('email code for startup@example.test: 123456', flush=True)
    if mode == 'unregistered':
        intruder = subprocess.run(['/usr/bin/python3', __file__, 'intruder'], timeout=3)
        record('intruder.json', dict(exit=intruder.returncode))
    if mode == 'forged-only':
        time.sleep(60)
    client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    client.settimeout(4)
    client.connect(os.environ['HARNESS_EMBEDDED_CONTROL_SOCKET'])
    version = 'changed' if mode == 'probe-mismatch' else 'fixture'
    send(client, envelope('HELLO', 1, dict(backend='zig', version=version, commit=None, controlProtocol=1)))
    receive(client)


class Health(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        payload = json.dumps(dict(ok=True, instanceId='wrong' if mode == 'wrong-health' else instance,
                                 version='fixture')).encode()
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def log_message(self, *args):
        pass


server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Health)
threading.Thread(target=server.serve_forever, daemon=True).start()
if private:
    sequence = 3 if mode == 'protocol-fail' else 2
    send(client, envelope('ACTIVE_READY', sequence, dict(port=server.server_port, instanceId=instance,
                                                       version=version, commit=None)))
    receive(client)
    record('ready.json', dict(port=server.server_port, socket=os.environ['HARNESS_EMBEDDED_CONTROL_SOCKET']))
else:
    print('listening on http://127.0.0.1:' + str(server.server_port), flush=True)
while True:
    if mode == 'control-close' and (receipt / 'close').exists():
        client.close()
        time.sleep(60)
    time.sleep(0.01)
