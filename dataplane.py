"""Build sing-box configuration in memory. Never log the resulting object."""
import base64
import ipaddress
import re
import secrets

from policy import BYPASS, LAB, OUTLETS, public, wildcard_regex

LOOP = "127.0.0.1"
API_PORT = 19090
SSH_PORT = 19080
APP_PORT = 19085
PROBES = dict(zip(OUTLETS, (19081, 19082, 19083, 19084), strict=True))


def wireguard(profile):
    for key in ("private_key", "public_key"):
        if len(base64.b64decode(profile[key], validate=True)) != 32:
            raise ValueError("invalid WireGuard profile")
    addresses = [ipaddress.ip_interface(a) for a in profile["address"]]
    server = ipaddress.ip_address(profile["server"])
    port = profile["server_port"]
    reserved = profile.get("reserved", [0, 0, 0])
    if (not addresses or not public(server) or type(port) is not int or not 1 <= port <= 65535
            or len(reserved) != 3 or not all(type(b) is int and 0 <= b < 256 for b in reserved)):
        raise ValueError("invalid WireGuard profile")
    return dict(type="wireguard", tag="warp", system=False, mtu=1280,
                address=list(map(str, addresses)), private_key=profile["private_key"],
                peers=[dict(address=str(server), port=port, public_key=profile["public_key"],
                            reserved=reserved, allowed_ips=["0.0.0.0/0", "::/0"])])


def route(outbound, **match):
    return dict(action="route", outbound=outbound, **match)


def config(targets, suffixes, profile, warp_port=None, iphone=None):
    if any(not target.host for target in targets.values()):
        raise ValueError("wildcard requires a probe hostname")
    token = secrets.token_hex(32)
    used = set().union(*(t.outlets for t in targets.values()))
    inbounds = [dict(type="tun", tag="tun", address=["172.31.255.1/30", "fdfe:abcd:1234::1/126"],
                     mtu=1280, dns_mode="disabled", auto_route=True, stack="system",
                     route_exclude_address=list(BYPASS))]
    outbounds = [dict(type="direct", tag="direct")]
    if "iphone" in used:
        if not iphone or not re.fullmatch(r"en[0-9]+", iphone):
            raise ValueError("missing iPhone USB device")
        outbounds.append(dict(type="direct", tag="iphone", bind_interface=iphone))
    scoped = {}
    for target in targets.values():
        if target.phone_address:
            if not target.phone_first or not public(ipaddress.ip_address(target.phone_address)):
                raise ValueError("invalid phone address")
            scoped[target.host] = [target.phone_address]
    options = {}
    if scoped:
        # Only the phone outbound receives these validated, per-session answers.
        options["dns"] = dict(servers=[dict(type="local", tag="system"),
                                       dict(type="hosts", tag="mobile", predefined=scoped)],
                              final="system")
        for outbound in outbounds:
            outbound["domain_resolver"] = "mobile" if outbound["tag"] == "iphone" else "system"
    endpoints = []
    if warp_port is not None:
        if (not 1 <= warp_port <= 65535 or warp_port in (API_PORT, SSH_PORT, *PROBES.values())
                or "warp" not in used or profile is not None):
            raise ValueError("invalid or conflicting WARP proxy configuration")
        outbounds.append(dict(type="socks", tag="warp", server=LOOP,
                              server_port=warp_port, version="5"))
    elif "warp" in used:
        endpoints.append(wireguard(profile))
    if "ap01" in used:
        outbounds.append(dict(type="socks", tag="ap01", server=LOOP,
                              server_port=SSH_PORT, version="5"))
    rules = [
        route("direct", ip_cidr=list(BYPASS)),
        route("direct", ip_is_private=True),
        dict(inbound="tun", network="tcp", action="sniff",
             sniffer=["tls", "http"], timeout="500ms"),
        route("direct", domain_suffix=list(suffixes)),
        route("direct", domain_regex=[r"(?i)^(" + "|".join(LAB) + r")([.]|$)"]),
    ]
    for outlet in sorted(used):
        tag = "probe-" + outlet
        inbounds.append(dict(type="http", tag=tag, listen=LOOP, listen_port=PROBES[outlet],
                             users=[dict(username="probe", password=token)]))
        # The checker sends IP literals only. Never hand DNS resolution to an exit.
        rules.append(route(outlet, inbound=tag, ip_cidr=["0.0.0.0/0", "::/0"]))
        rules.append(dict(inbound=tag, action="reject"))
    for name, target in sorted(targets.items(), key=lambda pair: bool(pair[1].network)):
        tag = "dest-" + name
        outbounds.append(dict(type="selector", tag=tag, outbounds=list(target.outlets),
                              default="direct", interrupt_exist_connections=False))
        if target.pattern:
            match = dict(domain_regex=[wildcard_regex(target.pattern)])
        elif target.network:
            match = dict(ip_cidr=[str(target.network)])
        else:
            match = dict(domain=[target.host])
            if target.phone_address:
                match["override_address"] = target.host
        rules.append(route(tag, inbound="tun", network="tcp", port=target.port, **match))
    return dict(**options, log={"disabled": True}, inbounds=inbounds, outbounds=outbounds,
                endpoints=endpoints, route=dict(auto_detect_interface=True, rules=rules,
                                                final="direct"),
                experimental=dict(clash_api=dict(external_controller=f"{LOOP}:{API_PORT}",
                                                 secret=token)))

def local_listener(data):
    """Replace the TUN with an authenticated loopback-only application listener."""
    token = data["experimental"]["clash_api"]["secret"]
    data["inbounds"] = [i for i in data["inbounds"] if i["type"] != "tun"]
    data["inbounds"].append(dict(type="http", tag="apps", listen=LOOP,
                                 listen_port=APP_PORT, users=[dict(username="probe", password=token)]))
    rules = data["route"]["rules"]
    for rule in rules:
        if rule.get("inbound") == "tun":
            rule["inbound"] = "apps"
    rules.append(dict(inbound="apps", action="reject"))
    return data
