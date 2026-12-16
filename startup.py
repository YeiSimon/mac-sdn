"""Operator-only dual-link startup. The controller stays unprivileged."""
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

import yaml

import controller as ctl
from dataplane import config, local_listener
from policy import load, parse


def dual_policy():
    path = ctl.ROOT / "rules.local.yaml"
    if path.exists():
        targets, suffixes, reviewed = load()
        if not reviewed:
            raise SystemExit("Review intranet suffixes in rules.local.yaml before startup.")
    else:
        source = (ctl.ROOT / "rules.dual.yaml").read_text()
        targets, suffixes, _ = parse(source)
    trace = targets.get("trace")
    if (not trace or trace.host != "www.cloudflare.com" or trace.port != 443
            or trace.pattern or trace.outlets != ("direct", "iphone")
            or any(t.pattern or t.network or set(t.outlets) - {"direct", "iphone"}
                   for t in targets.values())):
        raise SystemExit("netsw up requires the dual profile. Use netsw run for custom profiles.")
    return targets, suffixes


def prepare():
    if ctl.mode() != "local" and (ctl.running() or (ctl.STATE / "unclean").exists()):
        raise SystemExit("Check ./netsw status before starting another TUN.")
    binary = shutil.which("sing-box")
    if not binary:
        raise SystemExit("sing-box is missing from PATH.")
    binary = str(Path(binary).resolve())
    targets, suffixes = dual_policy()
    phone = ctl.iphone_device()
    ports = subprocess.check_output(["/usr/sbin/networksetup", "-listallhardwareports"],
                                    text=True, timeout=5)
    wifi = re.search(r"^Hardware Port: Wi-Fi\nDevice: (en[0-9]+)$", ports, re.M)
    if not wifi or wifi[1] == phone:
        raise SystemExit("Cannot identify separate Wi-Fi and iPhone USB interfaces.")
    for dev in (wifi[1], phone):
        route = subprocess.run(["/sbin/route", "-n", "get", "-ifscope", dev, "default"],
                               capture_output=True, text=True, timeout=5)
        if route.returncode or not re.search(rf"interface: {dev}\s*$", route.stdout, re.M):
            raise SystemExit(f"No scoped route on {dev}. Check Wi-Fi and iPhone USB.")
    default = subprocess.check_output(["/sbin/route", "-n", "get", "default"],
                                      text=True, timeout=5)
    if not re.search(rf"interface: {wifi[1]}\s*$", default, re.M):
        raise SystemExit("Make Wi-Fi the default network before starting dual mode.")
    print(f"Wi-Fi {wifi[1]} (default) + iPhone USB {phone}")
    print("TCP destinations:", ", ".join(t.host for t in targets.values()))
    for name, outlet in ctl.pins().items():
        if name in targets and outlet not in targets[name].outlets:
            raise SystemExit(f"Remove incompatible pin first: ./netsw unpin {name}")
    return binary, targets, suffixes, phone


def validate(binary, targets, suffixes, phone, *, local=False):
    data = config(targets, suffixes, None, iphone=phone)
    if local:
        local_listener(data)
    else:
        # Keep dual-mode TCP termination in sing-box rather than creating
        # additional translated TCP flows in the macOS network stack.
        tun = next(i for i in data["inbounds"] if i["type"] == "tun")
        tun["stack"] = "gvisor"
    proc = subprocess.run([binary, "check", "-c", "stdin"], input=json.dumps(data).encode(),
                          capture_output=True, timeout=15)
    if proc.returncode:
        raise SystemExit("sing-box rejected the configuration.")
    return data


def local():
    if ctl.running() or not (ctl.ROOT / "rules.local.yaml").exists():
        raise SystemExit("Local mode requires reviewed local rules and an idle controller.")
    binary, targets, suffixes, phone = prepare()
    targets = ctl.phone_targets(targets, phone)
    data = validate(binary, targets, suffixes, phone, local=True)
    ctl.run(["/bin/sh", str(ctl.ROOT / "tun.sh"), binary], prepared=(targets, data))


def up(check_only=False):
    if os.geteuid() == 0:
        raise SystemExit("Run ./netsw up as your normal user.")
    binary, targets, suffixes, phone = prepare()
    original = targets
    targets = ctl.phone_targets(targets, phone)
    data = validate(binary, targets, suffixes, phone)
    if check_only:
        print("Preflight OK. No TUN started.")
        return
    if not sys.stdin.isatty():
        raise SystemExit("Start ./netsw up from an interactive terminal.")
    local = ctl.ROOT / "rules.local.yaml"
    if not local.exists():
        answer = input("只填必須直連的內網網域，勿填要用手機的網站（逗號分隔，沒有請按 Enter）：").strip()
        values = yaml.safe_load((ctl.ROOT / "rules.dual.yaml").read_text())
        values["intranet"] = [s.strip() for s in answer.replace("，", ",").split(",")] if answer else []
        values["intranet_reviewed"] = True
        source = yaml.safe_dump(values, sort_keys=False)
        reviewed, suffixes, _ = parse(source)
        if reviewed != original:
            raise SystemExit("Dual profile changed during setup. Retry.")
        data = validate(binary, targets, suffixes, phone)
        with local.open("x") as f:
            f.write(source)
    print("Starting TUN. Leave this window open. Ctrl-C or ./netsw off stops it.", flush=True)
    # Only the operator runs this command, in their own terminal. No password handling here.
    subprocess.run(["/usr/bin/sudo", "-v"], check=True)
    restore_local = ctl.mode() == "local"
    if restore_local:
        ctl.off()
    cmd = ["/usr/bin/sudo", "-n", "/bin/sh", str(ctl.ROOT / "tun.sh"), binary]
    try:
        ctl.run(cmd, prepared=(targets, data))
    except ctl.TunCheckFailed:
        if not restore_local or (ctl.STATE / "stop").exists():
            raise SystemExit("TUN verification failed. See ./netsw log.")
        ctl.event("Restoring local mode only. TUN is off.")
        fallback = validate(binary, targets, suffixes, phone, local=True)
        ctl.run(["/bin/sh", str(ctl.ROOT / "tun.sh"), binary], prepared=(targets, fallback))
