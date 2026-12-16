"""Routing policy shared by simulation, probes and config generation."""
import ipaddress as ip
import re
from dataclasses import dataclass
from pathlib import Path

import yaml

OUTLETS = ("direct", "warp", "ap01", "iphone")
LAB = ("nas1", "nas2", "gpu-box", "mini")
PRIVATE = ("local", "lan", "internal", "localhost", "home.arpa", *LAB)
BYPASS = (
    "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8",
    "169.254.0.0/16", "172.16.0.0/12", "192.0.0.0/24", "192.0.2.0/24",
    "192.168.0.0/16", "198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24",
    "224.0.0.0/3", "::/96", "::ffff:0:0/96", "64:ff9b::/96", "100::/64",
    "2001:db8::/32", "fc00::/7", "fe80::/10", "ff00::/8",
)
NETWORKS = tuple(map(ip.ip_network, BYPASS))


def public(address):
    return address.is_global and not any(address in net for net in NETWORKS)


def domain(value):
    name = value.lower().removesuffix(".")
    if len(name) > 253 or not all(
        re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", label)
        for label in name.split(".")
    ) or not re.search("[a-z]", name.split(".")[-1]):
        raise ValueError("invalid DNS name")
    return name


@dataclass(frozen=True)
class Target:
    host: str | None
    port: int
    outlets: tuple
    network: object = None
    pattern: str | None = None
    phone_address: str | None = None

    @property
    def phone_first(self):
        return (self.outlets == ("iphone", "direct") and not self.network
                and not self.pattern and bool(self.host))

    def choose(self, healthy, pin=None):
        if pin is not None:
            if pin not in self.outlets:
                raise ValueError("pin outside outlet list")
            return pin
        return next((o for o in self.outlets if o in healthy), "direct")


def wildcard_regex(pattern):
    label = r"[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?"
    return "(?i)^" + r"[.]".join(label if part == "*" else part
                                for part in pattern.split(".")) + "$"


def overlap(left, right):
    a, b = left.split("."), right.split(".")
    return len(a) == len(b) and all(
        x == y or "*" in (x, y) for x, y in zip(a, b)
    )


class UniqueLoader(yaml.SafeLoader):
    def construct_mapping(self, node, deep=False):
        result = super().construct_mapping(node, deep)
        if len(result) != len(node.value):
            raise ValueError("duplicate YAML key")
        return result


def parse(source):
    data = yaml.load(source, Loader=UniqueLoader)
    if set(data) != {"intranet", "intranet_reviewed", "destinations"}:
        raise ValueError("unexpected policy fields")
    if not isinstance(data["intranet"], list) or type(data["intranet_reviewed"]) is not bool:
        raise ValueError("invalid intranet settings")
    suffixes = (*PRIVATE, *map(domain, data["intranet"]))
    targets = {}
    for name, row in data["destinations"].items():
        if not re.fullmatch("[a-z][a-z0-9_-]{0,39}", name) or name in OUTLETS:
            raise ValueError("invalid destination id")
        if set(row) - {"host", "port", "outlets", "cidr", "probe"}:
            raise ValueError("unexpected destination fields")
        host, port, order = row["host"], row["port"], row["outlets"]
        if not isinstance(host, str):
            raise ValueError("invalid host")
        if type(port) is not int or not 1 <= port <= 65535:
            raise ValueError("invalid port")
        if (not isinstance(order, list) or "direct" not in order
                or not set(order) <= set(OUTLETS) or len(set(order)) != len(order)):
            raise ValueError("invalid outlet list")
        pattern = None
        if "*" in host:
            pattern = host.lower().removesuffix(".")
            labels = pattern.split(".")
            if (pattern.count("*") != 1 or "*" not in labels[1:-2]
                    or "cidr" in row or labels[0] in LAB):
                raise ValueError("use one interior wildcard label")
            domain(pattern.replace("*", "x"))
            suffix = pattern.split("*.", 1)[1]
            if any(suffix == s or suffix.endswith("." + s) for s in suffixes):
                raise ValueError("protected wildcard suffix")
            host = row.get("probe")
            if host is not None:
                host = domain(host)
                if not re.fullmatch(wildcard_regex(pattern), host):
                    raise ValueError("probe outside wildcard")
        elif "probe" in row:
            raise ValueError("probe requires a wildcard")
        try:
            address = ip.ip_address(host)
        except ValueError:
            address = None
        if host is None:
            network = None
        elif address is None:
            host = domain(host)
            if ("." not in host or host.split(".")[0] in LAB or "cidr" in row
                    or any(host == s or host.endswith("." + s) for s in suffixes)):
                raise ValueError("protected or invalid host")
            network = None
        else:
            host = str(address)
            network = ip.ip_network(row.get("cidr", host))
            if (address not in network or not public(address)
                    or any(network.overlaps(n) for n in NETWORKS)):
                raise ValueError("protected or inconsistent address range")
        for other in targets.values():
            if port == other.port and ((not network and not other.network and
                    overlap(pattern or host, other.pattern or other.host)) or
                    (network and other.network and network.overlaps(other.network))):
                raise ValueError("overlapping destinations")
        targets[name] = Target(host, port, tuple(order), network, pattern)
    if not targets:
        raise ValueError("no destinations")
    return targets, suffixes, data["intranet_reviewed"]


def load():
    local = Path(__file__).with_name("rules.local.yaml")
    return parse((local if local.exists() else local.with_name("rules.yaml")).read_text())


def simulate(targets, failures):
    known = {f"{name}:{o}" for name, t in targets.items() for o in t.outlets}
    if set(failures) - known:
        raise ValueError("unknown destination:outlet")
    for name, target in targets.items():
        healthy = [o for o in target.outlets if f"{name}:{o}" not in failures]
        choice = target.choose(healthy)
        action = "keep direct" if choice == "direct" else f"switch direct -> {choice}"
        print(f"{name}: would {action}" + ("" if healthy else " (all failed)"))
