"""Per-path checks. No ambient HTTP proxy, no SSH login, no API credentials."""
import base64
import http.client
import ipaddress
import json
import socket
import ssl

from dataplane import API_PORT, APP_PORT, LOOP, PROBES
from policy import public


def resolve(target):
    if target.network:
        return target.host
    answers = socket.getaddrinfo(target.host + ".", target.port, type=socket.SOCK_STREAM)
    ips = [ipaddress.ip_address(a[4][0]) for a in answers]
    if not ips or not all(map(public, ips)):
        return None
    return str(min(ips, key=lambda a: a.version))


def connect_probe(address, port, outlet, token):
    dest = f"[{address}]" if ":" in address else address
    auth = base64.b64encode(("probe:" + token).encode()).decode()
    listener = APP_PORT if outlet == "apps" else PROBES[outlet]
    conn = http.client.HTTPConnection(LOOP, listener, timeout=4)
    conn.set_tunnel(dest, port, headers={"Proxy-Authorization": "Basic " + auth})
    return conn


def probe(target, address, outlet, token):
    # CONNECT to the exact checked address. SNI still uses the original name.
    if not public(ipaddress.ip_address(address)):
        return False
    conn = connect_probe(address, target.port, outlet, token)
    try:
        conn.connect()
        if not target.network or target.port == 443:
            with ssl.create_default_context().wrap_socket(conn.sock, server_hostname=target.host):
                return True
        # Wait for the remote service, not just the local CONNECT acknowledgement.
        return bool(conn.sock.recv(1))
    except (OSError, http.client.HTTPException):
        return False
    finally:
        conn.close()


def selector(token, name, outlet=None):
    conn = http.client.HTTPConnection(LOOP, API_PORT, timeout=2)
    headers = {"Authorization": "Bearer " + token, "Content-Type": "application/json"}
    path = "/proxies/dest-" + name
    try:
        if outlet is None:
            conn.request("GET", path, headers=headers)
        else:
            conn.request("PUT", path, json.dumps({"name": outlet}), headers)
        response = conn.getresponse()
        if response.status not in (200, 204):
            raise OSError("selector unavailable")
        return json.loads(response.read())["now"] if outlet is None else outlet
    finally:
        conn.close()


def check(target, token, tunnel_up, cancel=None):
    try:
        address = resolve(target)
    except OSError:
        address = None
    if not address:
        return None
    healthy = []
    for index, outlet in enumerate(target.outlets):
        # Space banner checks on SSH endpoints. Never send credentials.
        if cancel and cancel.wait(6 if index and target.port == 30022 else 0):
            break
        if outlet == "ap01" and not tunnel_up():
            continue
        endpoint = target.phone_address if outlet == "iphone" else None
        if outlet == "iphone" and target.phone_first and not endpoint:
            continue
        if probe(target, endpoint or address, outlet, token):
            healthy.append(outlet)
    return healthy


def decision(target, healthy, pin):
    if healthy is None:
        return "direct", "DNS unavailable or private"
    if pin == "iphone" and pin not in healthy:
        return "direct", "iPhone unavailable"
    if pin:
        return target.choose(healthy, pin), "pinned"
    return target.choose(healthy), "health" if healthy else "all failed"


class TraceTimeout(TimeoutError):
    """Only report the connection stage, never the address or credentials."""

    def __init__(self, stage):
        super().__init__(stage)
        self.stage = stage


def trace_address(address, token=None):
    """With no token, use an ordinary app socket through the OS routing table."""
    if not public(ipaddress.ip_address(address)):
        raise ValueError("trace requires a public destination")
    if token is None:
        conn = http.client.HTTPConnection(address, 443, timeout=6)
    else:
        conn = connect_probe(address, 443, "direct", token)
    stage = "TCP connect"
    try:
        conn.connect()
        stage = "TLS handshake"
        with ssl.create_default_context().wrap_socket(
                conn.sock, server_hostname="www.cloudflare.com") as tls:
            stage = "HTTP response"
            tls.sendall(b"GET /cdn-cgi/trace HTTP/1.1\r\nHost: www.cloudflare.com\r\n"
                        b"Connection: close\r\n\r\n")
            with http.client.HTTPResponse(tls) as response:
                response.begin()
                if response.status != 200:
                    raise OSError("trace failed")
                for line in response.read(4096).splitlines():
                    if line.startswith(b"ip="):
                        return ipaddress.ip_address(line[3:].decode())
                raise OSError("missing trace result")
    except TimeoutError as exc:
        raise TraceTimeout(stage) from exc
    finally:
        conn.close()

def check_application(target, token):
    """Send a real HTTPS HEAD through the application selector."""
    address = resolve(target)
    if not address or target.network or target.pattern or target.port != 443:
        raise ValueError("requires a public exact HTTPS target")
    conn = connect_probe(address, target.port, "apps", token)
    try:
        conn.connect()
        with ssl.create_default_context().wrap_socket(conn.sock, server_hostname=target.host) as tls:
            tls.sendall(f"HEAD / HTTP/1.1\r\nHost: {target.host}\r\nConnection: close\r\n\r\n".encode("ascii"))
            with http.client.HTTPResponse(tls, method="HEAD") as response:
                response.begin()
                return response.status
    finally:
        conn.close()
