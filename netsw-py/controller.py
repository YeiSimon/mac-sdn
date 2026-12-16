"""Foreground, single-owner controller. All local runtime files are ignored."""
import fcntl
import json
import ipaddress
from dataclasses import replace
import os
import re
import signal
import socket
import subprocess
import time
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager, ExitStack
from datetime import datetime
from pathlib import Path
from tempfile import NamedTemporaryFile
from threading import Event

from dataplane import config, LOOP, SSH_PORT
from health import TraceTimeout, check, decision, selector, resolve, trace_address
from policy import load, public

ROOT = Path(__file__).resolve().parent
STATE = ROOT / "generated"
PROFILE = ROOT / "secrets" / "wgcf-profile.conf"


def read_profile(path):
    """Read only the WireGuard data. Never execute wg-quick directives."""
    if path.stat().st_mode & 0o077:
        raise ValueError("private profile permissions required")
    fields = {}
    addresses = []
    for line in path.read_text().splitlines():
        key, sep, value = line.partition("#")[0].partition("=")
        if not sep:
            continue
        key, value = key.strip(), value.strip()
        if key == "Address":
            addresses.extend(a.strip() for a in value.split(","))
        elif key in ("PrivateKey", "PublicKey", "Endpoint"):
            if key in fields:
                raise ValueError("multiple WireGuard peers")
            fields[key] = value
    host, port = fields["Endpoint"].rsplit(":", 1)
    answers = socket.getaddrinfo(host.strip("[]"), int(port), type=socket.SOCK_DGRAM)
    server = min(answers, key=lambda a: a[0] != socket.AF_INET)[4][0]
    return dict(address=addresses, private_key=fields["PrivateKey"],
                public_key=fields["PublicKey"], server=server, server_port=int(port))


def write(path, data):
    with NamedTemporaryFile(dir=STATE, mode="w", delete=False) as f:
        json.dump(data, f)
    os.replace(f.name, path)


def iphone_device():
    # Use the hardware port, not the service name or an arbitrary enN adapter.
    listing = subprocess.check_output(
        ["/usr/sbin/networksetup", "-listallhardwareports"],
        text=True, timeout=5, stderr=subprocess.DEVNULL)
    devices = re.findall(r"^Hardware Port: iPhone USB\nDevice: (en[0-9]+)$", listing, re.M)
    if len(devices) != 1:
        raise ValueError("expected one iPhone USB hardware port")
    return devices[0]


def phone_lookup(device, host):
    """Use the macOS scoped resolver. dns-sd monitors until interrupted."""
    args = ["/usr/bin/dns-sd", "-i", device, "-G", "v4", host + "."]
    try:
        result = subprocess.run(args, capture_output=True, timeout=3)
        output = result.stdout
    except subprocess.TimeoutExpired as exc:
        output = exc.stdout or b""
    addresses = set()
    for line in output.decode(errors="replace").splitlines():
        fields = line.split()
        if len(fields) < 7 or fields[1] not in ("Add", "Rmv"):
            continue
        if fields[4].lower().rstrip(".") != host:
            continue
        address = ipaddress.ip_address(fields[5])
        if fields[1] == "Add":
            addresses.add(address)
        else:
            addresses.discard(address)
    if not addresses or not all(map(public, addresses)):
        return None
    return str(min(addresses))


def phone_targets(targets, device):
    result = targets.copy()
    for name, target in targets.items():
        if not target.phone_first:
            continue
        try:
            address = phone_lookup(device, target.host) if resolve(target) else None
        except OSError:
            address = None
        if address:
            result[name] = replace(target, phone_address=address)
        else:
            print(f"{name}: no public scoped DNS answer. Direct only until restart.")
    return result


def build(warp_port=None):
    targets, suffixes, reviewed = load()
    if not reviewed:
        raise ValueError("intranet review required")
    if any(not t.host for t in targets.values()):
        raise ValueError("missing wildcard probe")
    profile = None
    if warp_port is None and any("warp" in t.outlets for t in targets.values()):
        profile = read_profile(PROFILE)
    phone = iphone_device() if any("iphone" in t.outlets for t in targets.values()) else None
    targets = phone_targets(targets, phone)
    return targets, config(targets, suffixes, profile, warp_port, phone)


def event(message):
    line = f"{datetime.now().astimezone().isoformat(timespec='seconds')} {message}"
    with (STATE / "switch.log").open("a") as f:
        print(line, file=f)
    print(line, flush=True)


@contextmanager
def locked(filename):
    with (STATE / filename).open("a") as f:
        fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield


def running():
    if not (STATE / "owner").exists():
        return False
    try:
        with locked("owner"):
            return False
    except BlockingIOError:
        return True


def mode():
    path = STATE / "live.json"
    if not running() or not path.exists():
        return None
    inbounds = json.loads(path.read_text())["inbounds"]
    return "tun" if any(i["type"] == "tun" for i in inbounds) else "local"


def pins():
    path = STATE / "pins.json"
    return json.loads(path.read_text()) if path.exists() else {}


def pin(name, outlet):
    target = load()[0][name]
    target.choose([], outlet)
    with locked("editing"):
        values = pins()
        if outlet:
            values[name] = outlet
        else:
            values.pop(name, None)
        write(STATE / "pins.json", values)


def off():
    if running():
        (STATE / "stop").touch()
        for _ in range(200):
            if not running():
                break
            time.sleep(.1)
        else:
            raise RuntimeError("shutdown incomplete")
    if (STATE / "unclean").exists():
        raise RuntimeError("verify child processes manually")
    print("off")


@contextmanager
def tunnel():
    # No retries. The controller never invokes a new SSH client per check.
    args = ["/usr/bin/ssh", "-MN", "-S", str(STATE / "ap.sock"),
            "-D", f"{LOOP}:{SSH_PORT}", "-o", "ControlPersist=no",
            "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
            "-o", "ExitOnForwardFailure=yes", "-o", "ConnectionAttempts=1",
            "-o", "ConnectTimeout=10", "-o", "ServerAliveInterval=30",
            "-o", "ServerAliveCountMax=2", "-o", "ForkAfterAuthentication=no", "ap01"]
    proc = subprocess.Popen(args, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                            stderr=subprocess.DEVNULL)
    try:
        yield proc
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()


@contextmanager
def plane(command, path):
    proc = subprocess.Popen([*command, str(path)], stdin=subprocess.PIPE, process_group=0,
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        yield proc
    finally:
        proc.stdin.close()
        if proc.wait(timeout=10):
            raise RuntimeError("supervisor exited abnormally")


class TunCheckFailed(RuntimeError):
    pass


def verified_exit(address, outlet, token):
    for attempt in (1, 2):
        if (STATE / "stop").exists():
            raise InterruptedError("stopping")
        stage = "selector"
        started = time.monotonic()
        try:
            selector(token, "trace", outlet)
            stage = "HTTPS"
            result = trace_address(address)
            event(f"TUN check {outlet} HTTPS 200 ({time.monotonic() - started:.2f}s)")
            return result
        except (TimeoutError, ConnectionError) as exc:
            if isinstance(exc, TraceTimeout):
                stage = exc.stage
            event(f"TUN check {outlet} {stage} {type(exc).__name__} "
                  f"after {time.monotonic() - started:.2f}s (attempt {attempt}/2)")
            if attempt == 2:
                raise
            time.sleep(.75)


def verify_tun(target, token):
    """Require the new TUN to switch normal HTTPS sockets and restore direct."""
    address = resolve(target)
    if not address:
        raise RuntimeError("trace DNS unavailable")
    exits = []
    try:
        for outlet in ("direct", "iphone", "direct"):
            exits.append(verified_exit(address, outlet, token))
    finally:
        selector(token, "trace", "direct")
    if exits[0] == exits[1] or exits[0] != exits[2]:
        raise RuntimeError("could not verify distinct exits")
    event("TUN verified: direct -> iphone -> direct")


def monitor(targets, token, proc, ssh, pool, cancel, verify=False):
    def tunnel_up():
        return ssh is not None and ssh.poll() is None and (STATE / "ap.sock").exists()

    current, results, jobs = {}, {}, {}
    last = None
    due = {name: 0 for name in targets}
    deadline = time.monotonic() + 15
    while not (STATE / "stop").exists():
        if proc.poll() is not None:
            raise RuntimeError("supervisor stopped")
        if not current:
            try:
                current = {name: selector(token, name) for name in targets}
            except OSError:
                if time.monotonic() >= deadline:
                    raise
                time.sleep(.3)
                continue
            if verify:
                try:
                    verify_tun(targets["trace"], token)
                except Exception as exc:
                    if (STATE / "stop").exists():
                        return
                    event(f"TUN check failed ({type(exc).__name__}), stopping TUN.")
                    raise TunCheckFailed from exc
            event(f"started ({mode() or 'initializing'})")
        fixed = pins()
        now = time.monotonic()
        for name, target in targets.items():
            if name in jobs and jobs[name].done():
                results[name] = jobs.pop(name).result()
            if name not in jobs and now >= due[name]:
                jobs[name] = pool.submit(check, target, token, tunnel_up, cancel)
                due[name] = now + 30
            if name not in results:
                continue
            outlet, reason = decision(target, results[name], fixed.get(name))
            if outlet == "ap01" and not tunnel_up():
                outlet, reason = "direct", "tunnel unavailable"
            if current[name] != outlet:
                previous = current[name]
                current[name] = selector(token, name, outlet)
                event(f"{name} {previous} -> {outlet} ({reason})")
        if now >= deadline:
            for name in targets:
                current[name] = selector(token, name)
            deadline = now + 10
        snapshot = {name: dict(outlet=current[name], healthy=results.get(name, "pending"),
                               pin=fixed.get(name)) for name in targets}
        if snapshot != last:
            write(STATE / "status.json", snapshot)
            last = snapshot
        time.sleep(.5)


def run(command, warp_port=None, *, prepared=None):
    if not command or os.geteuid() == 0:
        raise ValueError("provide a launcher and run the controller as your normal user")
    targets, data = prepared if prepared is not None else build(warp_port)
    stop = STATE / "stop"
    path = STATE / "live.json"
    marker = STATE / "unclean"
    with locked("owner"):
        if marker.exists():
            raise RuntimeError("previous shutdown unverified")
        stop.unlink(missing_ok=True)
        (STATE / "status.json").unlink(missing_ok=True)
        for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            signal.signal(sig, lambda *_: stop.touch())
        write(path, data)
        try:
            with ExitStack() as stack:
                marker.touch()
                cancel = Event()
                pool = ThreadPoolExecutor(max_workers=8)
                stack.callback(pool.shutdown, wait=False, cancel_futures=True)
                ssh = None
                if any("ap01" in t.outlets for t in targets.values()):
                    ssh = stack.enter_context(tunnel())
                proc = stack.enter_context(plane(command, path))
                try:
                    monitor(targets, data["experimental"]["clash_api"]["secret"], proc, ssh, pool, cancel,
                            verify=prepared is not None and any(
                                i["type"] == "tun" for i in data["inbounds"]))
                finally:
                    cancel.set()
                    stack.close()
                    marker.unlink()
        finally:
            path.unlink(missing_ok=True)
            event("controller stopped")


def test_links():
    """Run an isolated selector without a TUN, system proxy, user pins or SSH."""
    from policy import Target

    if running():
        raise RuntimeError("stop netsw first")
    device = iphone_device()
    target = Target("www.cloudflare.com", 443, ("direct", "iphone"))
    address = resolve(target)
    if not address:
        raise RuntimeError("no public address for trace")
    data = config({"trace": target}, (), None, iphone=device)
    token = data["experimental"]["clash_api"]["secret"]
    # Only a loopback test client may reach the single public HTTPS endpoint.
    data["inbounds"] = [i for i in data["inbounds"] if i["tag"] == "probe-direct"]
    data["route"]["rules"] = [
        dict(action="route", inbound="probe-direct", outbound="dest-trace",
             ip_cidr=[address + ("/128" if ":" in address else "/32")], port=443),
        dict(action="reject"),
    ]
    proc = subprocess.Popen(["sing-box", "run", "-c", "stdin"], stdin=subprocess.PIPE,
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        proc.stdin.write(json.dumps(data).encode())
        proc.stdin.close()
        for _ in range(50):
            if proc.poll() is not None:
                raise RuntimeError("test listener unavailable")
            try:
                selector(token, "trace")
                break
            except OSError:
                time.sleep(.1)
        else:
            raise TimeoutError("controller not ready")
        print(f"iPhone USB: {device}")
        exits = []
        for outlet in ("direct", "iphone", "direct"):
            selector(token, "trace", outlet)
            if selector(token, "trace") != outlet:
                raise RuntimeError("selector mismatch")
            exits.append(trace_address(address, token))
            print(f"{outlet}: HTTPS 200", flush=True)
        if exits[0] != exits[2] or exits[0] == exits[1]:
            print("Distinct and stable public exits could not be verified.")
            return False
        print("Verified two distinct exits and return to direct.")
        return True
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
