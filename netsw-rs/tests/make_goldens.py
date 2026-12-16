"""Dump reference outputs from the Python netsw snapshot for the Rust port's tests.
Usage: python3 -I make_goldens.py <snapshot dir> <out dir>. Fixed token; no secrets."""
import contextlib, io, json, sys, subprocess, types
from pathlib import Path
snap, out = Path(sys.argv[1]), Path(sys.argv[2])
sys.path.insert(0, str(snap))
import secrets
secrets.token_hex = lambda n=32: "0" * (2 * n)
import policy, dataplane, health, controller
from policy import parse

SOURCE = (snap / "rules.yaml").read_text()
DUAL = (snap / "rules.dual.yaml").read_text()

def err(exc):
    return {"error": type(exc).__name__}

def targets_json(result):
    targets, suffixes, reviewed = result
    return {"targets": [[n, t.host, t.port, list(t.outlets), str(t.network) if t.network else None, t.pattern]
                        for n, t in targets.items()],
            "suffixes": list(suffixes), "reviewed": reviewed}

def run_parse(src):
    try:
        return targets_json(parse(src))
    except Exception as exc:
        return err(exc)

# 1. parse corpus
cases = {"example": SOURCE, "dual": DUAL}
for i, host in enumerate(("10.1.2.3", "172.31.1.2", "192.168.1.1", "100.80.0.1", "fd00::1", "foo.local", "x.LAN.",
                          "a.internal", "mini", "nas1.example.com", "nas2", "gpu-box", "127.1", "GitHub.COM.",
                          "8.8.8.8", "2606:4700::1111", "bad_host.com", "-x.com", "a..b", "com", "x.123")):
    cases[f"host{i}:{host}"] = SOURCE.replace("github.com", host)
cases.update({
    "intranet-list": SOURCE.replace("[]", "[github.com]"),
    "intranet-corp": SOURCE.replace("intranet: []", "intranet: [corp.example, Internal.Example.ORG.]"),
    "fake-outlet": SOURCE.replace("warp", "fake"),
    "dup-outlet": SOURCE.replace("warp", "direct"),
    "dup-key": SOURCE + "intranet: []\n",
    "port-range": SOURCE.replace("443", "65536"),
    "port-bool": DUAL.replace("port: 443, outlets: [direct, iphone]}", "port: true, outlets: [direct, iphone]}", 1),
    "port-str": DUAL.replace("port: 443,", "port: '443',", 1),
    "reviewed-str": DUAL.replace("intranet_reviewed: false", "intranet_reviewed: 'yes'"),
    "reviewed-true": DUAL.replace("intranet_reviewed: false", "intranet_reviewed: true"),
    "extra-field": DUAL.replace("intranet: []", "intranet: []\nextra: 1"),
    "extra-dest-field": DUAL.replace("port: 443, outlets", "port: 443, color: red, outlets", 1),
    "bad-id": DUAL.replace("github:", "GitHub:"),
    "id-outlet": DUAL.replace("github:", "direct:"),
    "no-direct": DUAL.replace("[direct, iphone]", "[iphone]", 1),
    "phone-first": DUAL.replace("[direct, iphone]", "[iphone, direct]", 1),
    "empty": "intranet: []\nintranet_reviewed: true\ndestinations: {}\n",
    "overlap": DUAL.replace("tokens: {host: token.example.net", "tokens: {host: github.com"),
    "wild-probe": SOURCE.replace("probe: null", "probe: www.demo.example.com"),
    "wild-leading": SOURCE.replace("www.*.example.com", "*.example.com").replace("probe: null", "probe: app.example.com"),
    "wild-leading-noprobe": SOURCE.replace("www.*.example.com", "*.example.com").replace("probe: null", ""),
    "wild-null": SOURCE,
    "wild-intranet": SOURCE.replace("probe: null", "probe: www.demo.example.com").replace("[]", "[demo.example.com]"),
    "wild-deep": SOURCE.replace("probe: null", "probe: www.a.b.example.com"),
    "wild-other": SOURCE.replace("probe: null", "probe: www.demo.example.com").replace("github.com", "www.other.example.com"),
    "wild-two": SOURCE.replace("probe: null", "probe: www.demo.example.com").replace("www.*.", "www.*.*."),
    "wild-protected": SOURCE.replace("probe: null", "probe: www.demo.example.com").replace("example.com", "corp.internal"),
    "probe-nowild": DUAL.replace("port: 443, outlets", "port: 443, probe: x.github.com, outlets", 1),
    "cidr": SOURCE.replace("port: 30022", "cidr: 93.184.215.0/24, port: 30022"),
    "cidr-all": SOURCE.replace("port: 30022", "cidr: 0.0.0.0/0, port: 30022"),
    "cidr-outside": SOURCE.replace("port: 30022", "cidr: 8.8.8.0/24, port: 30022"),
    "cidr-on-name": DUAL.replace("port: 443, outlets", "port: 443, cidr: 1.2.3.0/24, outlets", 1),
})
(out / "parse.json").write_text(json.dumps({k: {"source": v, "result": run_parse(v)} for k, v in cases.items()}, indent=1, ensure_ascii=False))

# 2. public()
import ipaddress
addrs = ["8.8.8.8", "1.1.1.1", "10.0.0.1", "100.64.0.1", "100.128.0.1", "127.0.0.1", "169.254.1.1", "172.16.0.1",
         "172.32.0.1", "192.0.0.9", "192.0.0.170", "192.0.2.1", "192.88.99.1", "192.168.1.1", "198.18.0.1", "198.51.100.1",
         "203.0.113.1", "224.0.0.1", "240.0.0.1", "255.255.255.255", "0.0.0.0", "20.205.243.166",
         "::1", "::", "2001:4860:4860::8888", "2606:4700::1111", "fc00::1", "fd12::1", "fe80::1", "ff02::1",
         "2001:db8::1", "2001::1", "2001:1::1", "2001:3::1", "2001:20::1", "2002::1", "3fff::1", "64:ff9b::1.2.3.4",
         "64:ff9b:1::1", "100::1", "::ffff:8.8.8.8", "::8.8.8.8", "4000::1", "2400:cb00::1"]
(out / "public.json").write_text(json.dumps({a: policy.public(ipaddress.ip_address(a)) for a in addrs}, indent=1))

# 3. regex / overlap / choose / decision
t = parse(SOURCE)[0]["github"]
misc = {
    "wildcard_regex": {p: policy.wildcard_regex(p) for p in ("www.*.example.com", "*.example.com", "a.*.b.c")},
    "overlap": [[a, b, policy.overlap(a, b)] for a, b in [("a.b.c", "a.*.c"), ("a.b.c", "a.b"), ("*.x.y", "a.x.y"),
                                                          ("a.b.c", "a.d.c"), ("www.*.u.com", "www.x.u.com")]],
    "outlets": list(t.outlets),
    "choose": [],
    "decision": [],
}
for healthy, pin in [(["ap01", "warp"], None), (["ap01"], None), ([], None), (["warp", "direct"], None),
                     (["direct"], "warp"), ([], "bogus"), (["iphone"], "iphone"), ([], "iphone"), (None, None),
                     (None, "warp"), (["direct", "iphone"], "iphone"), (["warp"], "ap01")]:
    try:
        r = t.choose(healthy or [], pin)
    except Exception as exc:
        r = err(exc)
    misc["choose"].append([healthy, pin, r])
    try:
        r = list(health.decision(t, healthy, pin))
    except Exception as exc:
        r = err(exc)
    misc["decision"].append([healthy, pin, r])
(out / "misc.json").write_text(json.dumps(misc, indent=1))

# 4. simulate
sims = {}
for fails in ([], ["tokens:direct"], ["github:direct", "github:warp"], ["github:direct", "github:warp", "github:ap01"],
              ["example:direct", "example:warp", "example:ap01"], ["nope:direct"], ["github:fake"]):
    buf = io.StringIO()
    try:
        with contextlib.redirect_stdout(buf):
            policy.simulate(parse(SOURCE)[0], fails)
        sims[" ".join(fails)] = {"stdout": buf.getvalue()}
    except Exception as exc:
        sims[" ".join(fails)] = {"stdout": buf.getvalue(), **err(exc)}
(out / "simulate.json").write_text(json.dumps(sims, indent=1))

# 5. config generation
from dataclasses import replace
profile = dict(address=["172.16.0.2/32", "2606:4700:110:8a36::1/128"], private_key="A" * 43 + "=",
               public_key="B" * 43 + "=", server="162.159.192.1", server_port=2408)
def cfg(name, src, **kw):
    try:
        targets, suffixes, _ = parse(src)
        targets = kw.pop("mutate", lambda t: t)(targets)
        local = kw.pop("local", False)
        gvisor = kw.pop("gvisor", False)
        data = dataplane.config(targets, suffixes, kw.pop("profile", None), **kw)
        if local:
            dataplane.local_listener(data)
        if gvisor:
            next(i for i in data["inbounds"] if i["type"] == "tun")["stack"] = "gvisor"
        return json.dumps(data)
    except Exception as exc:
        return err(exc)
example_probe = SOURCE.replace("probe: null", "probe: www.demo.example.com")
phone_first = DUAL.replace("github: {host: github.com, port: 443, outlets: [direct, iphone]}",
                           "github: {host: github.com, port: 443, outlets: [iphone, direct]}")
def with_phone(targets):
    targets = dict(targets)
    targets["github"] = replace(targets["github"], phone_address="20.205.243.166")
    return targets
configs = {
    "example-warpport": dict(src=example_probe, kw=dict(warp_port=40000, iphone="en7")),
    "example-profile": dict(src=example_probe, kw=dict(profile=profile, iphone="en7")),
    "example-nophone": dict(src=example_probe, kw=dict(warp_port=40000)),
    "example-noprobe": dict(src=SOURCE, kw=dict(warp_port=40000, iphone="en7")),
    "dual-usb": dict(src=DUAL, kw=dict(iphone="en7")),
    "dual-usb-gvisor": dict(src=DUAL, kw=dict(iphone="en7", gvisor=True)),
    "dual-usb-local": dict(src=DUAL, kw=dict(iphone="en7", local=True)),
    "dual-phonefirst": dict(src=phone_first, kw=dict(iphone="en7", mutate=with_phone)),
    "dual-phonefirst-local": dict(src=phone_first, kw=dict(iphone="en7", mutate=with_phone, local=True)),
    "dual-proxy-socks": dict(src=DUAL, kw=dict(iphone_proxy="socks5://user:p%40ss@192.168.1.5:1080")),
    "dual-proxy-http": dict(src=DUAL, kw=dict(iphone_proxy="http://172.20.10.1:8080/", gvisor=True)),
    "dual-proxy-socksh": dict(src=DUAL, kw=dict(iphone_proxy="SOCKS://[fe80::1]:1080")),
    "dual-both": dict(src=DUAL, kw=dict(iphone="en7", iphone_proxy="http://1.2.3.4:80")),
    "dual-nodevice": dict(src=DUAL, kw=dict()),
    "dual-baddevice": dict(src=DUAL, kw=dict(iphone="utun3")),
    "proxy-badscheme": dict(src=DUAL, kw=dict(iphone_proxy="https://1.2.3.4:443")),
    "proxy-noport": dict(src=DUAL, kw=dict(iphone_proxy="socks5://1.2.3.4")),
    "proxy-path": dict(src=DUAL, kw=dict(iphone_proxy="http://1.2.3.4:80/x")),
    "proxy-badport": dict(src=DUAL, kw=dict(iphone_proxy="http://1.2.3.4:99999")),
    "warp-conflict": dict(src=example_probe, kw=dict(warp_port=19090, iphone="en7")),
    "warp-noprofile": dict(src=example_probe, kw=dict(iphone="en7")),
    "warp-badkey": dict(src=example_probe, kw=dict(profile=dict(profile, private_key="short"), iphone="en7")),
}
(out / "config.json").write_text(json.dumps({k: {"source": v["src"], "kw": {a: b for a, b in v["kw"].items() if a not in ("mutate", "profile")},
                                                 "profile": "profile" in v["kw"], "phone_github": "mutate" in v["kw"],
                                                 "result": cfg(k, v["src"], **dict(v["kw"]))} for k, v in configs.items()}, indent=1))

# 6. parsers of macOS tool output
dns = """DATE: ---Tue 16 Dec 2026---
10:00:00.000  ...STARTING...
Timestamp     A/R  Flags         IF  Hostname                               Address                                      TTL
10:00:00.123  Add  40000002      21  github.com.                            20.205.243.166                               60
10:00:00.124  Add  40000002      21  github.com.                            20.205.243.160                               60
10:00:00.125  Add  40000002      21  other.com.                             1.1.1.1                                      60
10:00:00.126  Rmv  40000002      21  github.com.                            20.205.243.160                               60
"""
dns_private = dns.replace("20.205.243.166", "10.0.0.5")
lookups = {}
for name, text in (("public", dns), ("private", dns_private), ("empty", "")):
    controller.subprocess = types.SimpleNamespace(run=lambda *a, **k: types.SimpleNamespace(stdout=text.encode()),
                                                  TimeoutExpired=subprocess.TimeoutExpired)
    lookups[name] = {"output": text, "result": controller.phone_lookup("en7", "github.com")}
controller.subprocess = subprocess
ports = """
Hardware Port: Ethernet
Device: en0
Ethernet Address: 00:00:00:00:00:00

Hardware Port: Wi-Fi
Device: en1
Ethernet Address: 00:00:00:00:00:01

Hardware Port: iPhone USB
Device: en7
Ethernet Address: 00:00:00:00:00:02
"""
(out / "tools.json").write_text(json.dumps({"dns_sd": lookups, "hardware_ports": ports}, indent=1))

# 7. add/remove YAML writes (Rust must produce YAML that Python parses identically)
import tempfile
with tempfile.TemporaryDirectory() as tmp:
    p = Path(tmp) / "rules.local.yaml"
    p.write_text(DUAL.replace("intranet_reviewed: false", "intranet_reviewed: true"))
    policy.add_destination(p, "example", "example.com", 443, ("direct", "iphone"))
    added = p.read_text()
    policy.remove_destination(p, "github")
    removed = p.read_text()
(out / "edit.json").write_text(json.dumps({"input": DUAL.replace("intranet_reviewed: false", "intranet_reviewed: true"),
                                           "after_add": added, "after_remove": removed}, indent=1))
print("goldens written")
