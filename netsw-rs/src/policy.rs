//! Routing policy shared by simulation, probes and config generation (port of policy.py).
use std::net::IpAddr;
use std::path::Path;
use std::str::FromStr;

use regex::Regex;
use serde_yaml::{Mapping, Value};

use crate::error::{Error, Result};
use crate::net::{is_global, Net};

pub const OUTLETS: [&str; 4] = ["direct", "warp", "ap01", "iphone"];
pub const LAB: [&str; 4] = ["nas1", "nas2", "gpu-box", "mini"];
pub const PRIVATE: [&str; 9] = ["local", "lan", "internal", "localhost", "home.arpa", "nas1", "nas2", "gpu-box", "mini"];
pub const BYPASS: [&str; 21] = [
    "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8",
    "169.254.0.0/16", "172.16.0.0/12", "192.0.0.0/24", "192.0.2.0/24",
    "192.168.0.0/16", "198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24",
    "224.0.0.0/3", "::/96", "::ffff:0:0/96", "64:ff9b::/96", "100::/64",
    "2001:db8::/32", "fc00::/7", "fe80::/10", "ff00::/8",
];

pub fn networks() -> Vec<Net> { BYPASS.iter().map(|n| Net::parse(n).unwrap()).collect() }

pub fn public(address: IpAddr) -> bool {
    is_global(address) && !networks().iter().any(|n| n.contains(address))
}

/// Lower-cased DNS name with at most one trailing dot removed, validated label by label.
pub fn domain(value: &str) -> Result<String> {
    let lower = value.to_lowercase();
    let name = lower.strip_suffix('.').unwrap_or(&lower).to_string();
    let label_ok = |l: &str| {
        let b = l.as_bytes();
        !b.is_empty() && b.len() <= 63
            && b.iter().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || *c == b'-')
            && b[0] != b'-' && b[b.len() - 1] != b'-'
    };
    let last = name.rsplit('.').next().unwrap_or("");
    if name.len() > 253 || !name.split('.').all(label_ok) || !last.bytes().any(|c| c.is_ascii_lowercase()) {
        return Err(Error::value("invalid DNS name"));
    }
    Ok(name)
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Target {
    pub host: Option<String>,
    pub port: u16,
    pub outlets: Vec<String>,
    pub network: Option<Net>,
    pub pattern: Option<String>,
    pub phone_address: Option<String>,
}

impl Target {
    pub fn new(host: &str, port: u16, outlets: &[&str]) -> Target {
        Target { host: Some(host.into()), port, outlets: outlets.iter().map(|s| s.to_string()).collect(),
                 network: None, pattern: None, phone_address: None }
    }

    pub fn phone_first(&self) -> bool {
        self.outlets == ["iphone", "direct"] && self.network.is_none() && self.pattern.is_none()
            && self.host.as_deref().is_some_and(|h| !h.is_empty())
    }

    pub fn host(&self) -> &str { self.host.as_deref().unwrap_or("") }

    pub fn choose(&self, healthy: &[String], pin: Option<&str>) -> Result<String> {
        if let Some(pin) = pin {
            if !self.outlets.iter().any(|o| o == pin) {
                return Err(Error::value("pin outside outlet list"));
            }
            return Ok(pin.to_string());
        }
        Ok(self.outlets.iter().find(|o| healthy.contains(o)).cloned().unwrap_or_else(|| "direct".into()))
    }
}

pub fn wildcard_regex(pattern: &str) -> String {
    let label = "[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?";
    let parts: Vec<&str> = pattern.split('.').map(|p| if p == "*" { label } else { p }).collect();
    format!("(?i)^{}$", parts.join("[.]"))
}

pub fn overlap(left: &str, right: &str) -> bool {
    let a: Vec<&str> = left.split('.').collect();
    let b: Vec<&str> = right.split('.').collect();
    a.len() == b.len() && a.iter().zip(&b).all(|(x, y)| x == y || *x == "*" || *y == "*")
}

/// Ordered destinations: (id, target), in rules-file order.
pub type Targets = Vec<(String, Target)>;

pub fn get<'a>(targets: &'a Targets, name: &str) -> Result<&'a Target> {
    targets.iter().find(|(n, _)| n == name).map(|(_, t)| t).ok_or_else(|| Error::key(name.to_string()))
}

pub struct Policy {
    pub targets: Targets,
    pub suffixes: Vec<String>,
    pub reviewed: bool,
}

fn s(v: &str) -> Value { Value::String(v.into()) }

/// YAML load that rejects duplicate keys (serde_yaml does, like the Python UniqueLoader).
pub fn load_yaml(source: &str) -> Result<Value> { Ok(serde_yaml::from_str::<Value>(source)?) }

pub fn parse(source: &str) -> Result<Policy> {
    let data = load_yaml(source)?;
    let map = data.as_mapping().ok_or_else(|| Error::Py("TypeError", "policy must be a mapping".into()))?;
    let mut keys: Vec<&str> = map.keys().map(|k| k.as_str().unwrap_or("")).collect();
    keys.sort_unstable();
    if keys != ["destinations", "intranet", "intranet_reviewed"] {
        return Err(Error::value("unexpected policy fields"));
    }
    let intranet = map.get(s("intranet")).and_then(Value::as_sequence)
        .ok_or_else(|| Error::value("invalid intranet settings"))?;
    let reviewed = match map.get(s("intranet_reviewed")) {
        Some(Value::Bool(b)) => *b,
        _ => return Err(Error::value("invalid intranet settings")),
    };
    let mut suffixes: Vec<String> = PRIVATE.iter().map(|s| s.to_string()).collect();
    for entry in intranet {
        let text = entry.as_str().ok_or_else(|| Error::Py("AttributeError", "intranet entry".into()))?;
        suffixes.push(domain(text)?);
    }
    let dests = map.get(s("destinations")).and_then(Value::as_mapping)
        .ok_or_else(|| Error::Py("AttributeError", "destinations".into()))?;
    let id_re = Regex::new("^[a-z][a-z0-9_-]{0,39}$").unwrap();
    let mut targets: Targets = Vec::new();
    for (key, row) in dests {
        let name = key.as_str().ok_or_else(|| Error::Py("TypeError", "destination id".into()))?;
        if !id_re.is_match(name) || OUTLETS.contains(&name) {
            return Err(Error::value("invalid destination id"));
        }
        let row = row.as_mapping().ok_or_else(|| Error::Py("TypeError", "destination".into()))?;
        for k in row.keys() {
            if !matches!(k.as_str(), Some("host" | "port" | "outlets" | "cidr" | "probe")) {
                return Err(Error::value("unexpected destination fields"));
            }
        }
        let field = |k: &str| row.get(s(k)).ok_or_else(|| Error::key(k.to_string()));
        let (host_v, port_v, order_v) = (field("host")?, field("port")?, field("outlets")?);
        let mut host: Option<String> = Some(host_v.as_str().ok_or_else(|| Error::value("invalid host"))?.to_string());
        let port = match port_v {
            Value::Number(n) if n.is_i64() || n.is_u64() => n.as_i64().filter(|p| (1..=65535).contains(p))
                .ok_or_else(|| Error::value("invalid port"))? as u16,
            _ => return Err(Error::value("invalid port")),
        };
        let order: Vec<String> = match order_v.as_sequence() {
            Some(seq) => seq.iter().map(|o| o.as_str().map(str::to_string).unwrap_or_default()).collect(),
            None => return Err(Error::value("invalid outlet list")),
        };
        let unique: std::collections::HashSet<&String> = order.iter().collect();
        if !order.iter().any(|o| o == "direct") || !order.iter().all(|o| OUTLETS.contains(&o.as_str()))
            || unique.len() != order.len()
            || order_v.as_sequence().unwrap().iter().any(|o| !o.is_string()) {
            return Err(Error::value("invalid outlet list"));
        }
        let has = |k: &str| row.contains_key(s(k));
        let mut pattern: Option<String> = None;
        let raw = host.clone().unwrap();
        if raw.contains('*') {
            let lower = raw.to_lowercase();
            let p = lower.strip_suffix('.').unwrap_or(&lower).to_string();
            let labels: Vec<&str> = p.split('.').collect();
            let leading = labels[0] == "*" && labels.len() >= 3;
            let interior = labels.len() >= 3 && labels[1..labels.len() - 2].contains(&"*");
            if p.matches('*').count() != 1 || !(leading || interior) || has("cidr") || LAB.contains(&labels[0]) {
                return Err(Error::value("use one interior wildcard label"));
            }
            domain(&p.replace('*', "x"))?;
            let suffix = p.split_once("*.").map(|(_, s)| s.to_string())
                .ok_or_else(|| Error::Py("IndexError", "wildcard".into()))?;
            if suffixes.iter().any(|x| suffix == *x || suffix.ends_with(&format!(".{x}"))) {
                return Err(Error::value("protected wildcard suffix"));
            }
            host = if has("probe") {
                match row.get(s("probe")).unwrap() {
                    Value::Null => None,
                    Value::String(v) => Some(v.clone()),
                    _ => return Err(Error::Py("AttributeError", "probe".into())),
                }
            } else if leading {
                Some(format!("www.{suffix}"))
            } else {
                None
            };
            if let Some(h) = &host {
                let h = domain(h)?;
                if !Regex::new(&wildcard_regex(&p)).unwrap().is_match(&h) {
                    return Err(Error::value("probe outside wildcard"));
                }
                host = Some(h);
            }
            pattern = Some(p);
        } else if has("probe") {
            return Err(Error::value("probe requires a wildcard"));
        }
        let address = host.as_deref().and_then(|h| IpAddr::from_str(h).ok());
        let mut network = None;
        match (&host, address) {
            (None, _) => {}
            (Some(h), None) => {
                let h = domain(h)?;
                let first = h.split('.').next().unwrap_or("");
                if !h.contains('.') || LAB.contains(&first) || has("cidr")
                    || suffixes.iter().any(|x| h == *x || h.ends_with(&format!(".{x}"))) {
                    return Err(Error::value("protected or invalid host"));
                }
                host = Some(h);
            }
            (Some(_), Some(addr)) => {
                host = Some(addr.to_string());
                let cidr = match row.get(s("cidr")) {
                    None => addr.to_string(),
                    Some(Value::String(c)) => c.clone(),
                    Some(_) => return Err(Error::value("invalid network")),
                };
                let net = Net::parse(&cidr)?;
                if !net.contains(addr) || !public(addr) || networks().iter().any(|n| net.overlaps(n)) {
                    return Err(Error::value("protected or inconsistent address range"));
                }
                network = Some(net);
            }
        }
        for (_, other) in &targets {
            let label = |t: &Option<String>, h: &Option<String>| t.clone().or_else(|| h.clone()).unwrap_or_default();
            let clash = port == other.port && (
                (network.is_none() && other.network.is_none()
                    && overlap(&label(&pattern, &host), &label(&other.pattern, &other.host)))
                || matches!((&network, &other.network), (Some(a), Some(b)) if a.overlaps(b)));
            if clash {
                return Err(Error::value("overlapping destinations"));
            }
        }
        targets.push((name.to_string(), Target { host, port, outlets: order, network, pattern, phone_address: None }));
    }
    if targets.is_empty() {
        return Err(Error::value("no destinations"));
    }
    Ok(Policy { targets, suffixes, reviewed })
}

/// rules.local.yaml if present, else the tracked rules.yaml.
pub fn load(root: &Path) -> Result<Policy> {
    let local = root.join("rules.local.yaml");
    let path = if local.exists() { local } else { root.join("rules.yaml") };
    parse(&std::fs::read_to_string(path)?)
}

/// Validate and atomically update rules.local.yaml (port of update_local).
pub fn update_local(path: &Path, mutate: impl FnOnce(&mut Mapping) -> Result<()>) -> Result<()> {
    if !path.exists() {
        return Err(Error::Py("FileNotFoundError", "rules.local.yaml not found; run ./netsw up first".into()));
    }
    let mut data = load_yaml(&std::fs::read_to_string(path)?)?;
    let dests = data.as_mapping_mut().and_then(|m| m.get_mut(s("destinations")))
        .and_then(Value::as_mapping_mut).ok_or_else(|| Error::key("destinations"))?;
    mutate(dests)?;
    let source = serde_yaml::to_string(&data)?;
    parse(&source)?;
    let dir = path.parent().unwrap_or(Path::new("."));
    crate::controller::atomic_write(dir, path, source.as_bytes())
}

pub fn add_destination(path: &Path, name: &str, host: &str, port: u16, outlets: &[String]) -> Result<()> {
    update_local(path, |dests| {
        let mut row = Mapping::new();
        row.insert(s("host"), s(host));
        row.insert(s("port"), Value::Number(port.into()));
        row.insert(s("outlets"), Value::Sequence(outlets.iter().map(|o| s(o)).collect()));
        dests.insert(s(name), Value::Mapping(row));
        Ok(())
    })
}

pub fn remove_destination(path: &Path, name: &str) -> Result<()> {
    update_local(path, |dests| {
        dests.shift_remove(s(name)).map(|_| ()).ok_or_else(|| Error::key(name.to_string()))
    })
}

/// `--dry-run [--fail DEST:OUTLET]`: offline report of what would switch.
pub fn simulate(targets: &Targets, failures: &[String], out: &mut impl std::io::Write) -> Result<()> {
    let known: Vec<String> = targets.iter()
        .flat_map(|(n, t)| t.outlets.iter().map(move |o| format!("{n}:{o}"))).collect();
    if failures.iter().any(|f| !known.contains(f)) {
        return Err(Error::value("unknown destination:outlet"));
    }
    for (name, target) in targets {
        let healthy: Vec<String> = target.outlets.iter()
            .filter(|o| !failures.contains(&format!("{name}:{o}"))).cloned().collect();
        let choice = target.choose(&healthy, None)?;
        let action = if choice == "direct" { "keep direct".to_string() } else { format!("switch direct -> {choice}") };
        writeln!(out, "{name}: would {action}{}", if healthy.is_empty() { " (all failed)" } else { "" })?;
    }
    Ok(())
}
