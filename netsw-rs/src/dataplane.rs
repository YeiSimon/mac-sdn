//! Build the sing-box configuration in memory (port of dataplane.py). Never log the result: it holds the API token.
use std::collections::BTreeSet;
use std::net::IpAddr;
use std::str::FromStr;

use base64::Engine;
use serde_json::{json, Map, Value};

use crate::error::{Error, Result};
use crate::policy::{public, wildcard_regex, Targets, BYPASS, LAB};

pub const LOOP: &str = "127.0.0.1";
/// Loopback ports. NETSW_PORT_OFFSET (default 0) shifts them all, only so tests can run beside a live netsw.
pub fn port_offset() -> u16 {
    std::env::var("NETSW_PORT_OFFSET").ok().and_then(|v| v.parse().ok()).unwrap_or(0)
}
pub fn api_port() -> u16 { 19090 + port_offset() }
pub fn ssh_port() -> u16 { 19080 + port_offset() }
pub fn app_port() -> u16 { 19085 + port_offset() }

pub fn probe_port(outlet: &str) -> u16 {
    port_offset() + match outlet {
        "direct" => 19081,
        "warp" => 19082,
        "ap01" => 19083,
        "iphone" => 19084,
        "apps" => 19085,
        _ => return 0,
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct Profile {
    pub address: Vec<String>,
    pub private_key: String,
    pub public_key: String,
    pub server: String,
    pub server_port: i64,
    pub reserved: Option<Vec<i64>>,
}

/// `ipaddress.ip_interface(text)` rendered with str(): address plus prefix (default full length).
fn interface(text: &str) -> Result<String> {
    let (addr, prefix) = text.split_once('/').map(|(a, p)| (a, Some(p))).unwrap_or((text, None));
    let ip = IpAddr::from_str(addr).map_err(|_| Error::value("invalid interface"))?;
    let width = if ip.is_ipv4() { 32 } else { 128 };
    let p: u8 = match prefix {
        None => width,
        Some(p) => p.parse().ok().filter(|n| *n <= width).ok_or_else(|| Error::value("invalid interface"))?,
    };
    Ok(format!("{ip}/{p}"))
}

pub fn wireguard(profile: &Profile) -> Result<Value> {
    for key in [&profile.private_key, &profile.public_key] {
        // Like binascii (validate=True): strict alphabet and padding, but trailing bits are not checked.
        let engine = base64::engine::GeneralPurpose::new(&base64::alphabet::STANDARD,
            base64::engine::GeneralPurposeConfig::new().with_decode_allow_trailing_bits(true));
        let raw = engine.decode(key)
            .map_err(|_| Error::Py("Error", "invalid base64".into()))?;
        if raw.len() != 32 {
            return Err(Error::value("invalid WireGuard profile"));
        }
    }
    let addresses = profile.address.iter().map(|a| interface(a)).collect::<Result<Vec<_>>>()?;
    let server = IpAddr::from_str(&profile.server).map_err(|_| Error::value("invalid WireGuard profile"))?;
    let reserved = profile.reserved.clone().unwrap_or(vec![0, 0, 0]);
    if addresses.is_empty() || !public(server) || !(1..=65535).contains(&profile.server_port)
        || reserved.len() != 3 || !reserved.iter().all(|b| (0..256).contains(b)) {
        return Err(Error::value("invalid WireGuard profile"));
    }
    Ok(json!({"type": "wireguard", "tag": "warp", "system": false, "mtu": 1280,
              "address": addresses, "private_key": profile.private_key,
              "peers": [{"address": server.to_string(), "port": profile.server_port,
                         "public_key": profile.public_key, "reserved": reserved,
                         "allowed_ips": ["0.0.0.0/0", "::/0"]}]}))
}

fn route(outbound: &str, matches: Value) -> Value {
    let mut m = Map::new();
    m.insert("action".into(), json!("route"));
    m.insert("outbound".into(), json!(outbound));
    if let Value::Object(extra) = matches {
        m.extend(extra);
    }
    Value::Object(m)
}

/// Parts of `urllib.parse.urlsplit` that matter for the proxy URL.
struct Url {
    scheme: String,
    hostname: Option<String>,
    port: Option<i64>,
    username: Option<String>,
    password: Option<String>,
    path: String,
    query: String,
    fragment: String,
}

fn urlsplit(url: &str) -> Result<Url> {
    let (scheme, rest) = match url.split_once(':') {
        Some((s, r)) if !s.is_empty() && s.chars().next().unwrap().is_ascii_alphabetic()
            && s.chars().all(|c| c.is_ascii_alphanumeric() || "+-.".contains(c)) => (s.to_lowercase(), r),
        _ => (String::new(), url),
    };
    let (rest, fragment) = rest.split_once('#').map(|(a, b)| (a, b.to_string())).unwrap_or((rest, String::new()));
    let (rest, query) = rest.split_once('?').map(|(a, b)| (a, b.to_string())).unwrap_or((rest, String::new()));
    let (netloc, path) = match rest.strip_prefix("//") {
        Some(r) => match r.find('/') {
            Some(i) => (r[..i].to_string(), r[i..].to_string()),
            None => (r.to_string(), String::new()),
        },
        None => (String::new(), rest.to_string()),
    };
    let (userinfo, hostinfo) = match netloc.rsplit_once('@') {
        Some((u, h)) => (Some(u.to_string()), h.to_string()),
        None => (None, netloc.clone()),
    };
    let (username, password) = match userinfo {
        Some(u) => match u.split_once(':') {
            Some((a, b)) => (Some(a.to_string()), Some(b.to_string())),
            None => (Some(u), None),
        },
        None => (None, None),
    };
    let (host, port) = if let Some(after) = hostinfo.strip_prefix('[') {
        let (h, tail) = after.split_once(']').ok_or_else(|| Error::value("Invalid IPv6 URL"))?;
        (h.to_string(), tail.strip_prefix(':').map(str::to_string))
    } else {
        match hostinfo.split_once(':') {
            Some((h, p)) => (h.to_string(), Some(p.to_string())),
            None => (hostinfo.clone(), None),
        }
    };
    let port = match port.as_deref() {
        None | Some("") => None,
        Some(p) => {
            if !p.bytes().all(|b| b.is_ascii_digit()) {
                return Err(Error::value("Port could not be cast to integer value"));
            }
            let n: i64 = p.parse().map_err(|_| Error::value("Port out of range"))?;
            if !(0..=65535).contains(&n) { return Err(Error::value("Port out of range 0-65535")); }
            Some(n)
        }
    };
    let hostname = if host.is_empty() { None } else { Some(host.to_lowercase()) };
    Ok(Url { scheme, hostname, port, username, password, path, query, fragment })
}

fn unquote(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let Ok(v) = u8::from_str_radix(std::str::from_utf8(&bytes[i + 1..i + 3]).unwrap_or("zz"), 16) {
                out.push(v);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

/// The sing-box outbound for iPhone USB (bind to enN) or a wireless proxy URL.
pub fn iphone_outbound(iphone: Option<&str>, iphone_proxy: Option<&str>) -> Result<Value> {
    if iphone.is_some() && iphone_proxy.is_some() {
        return Err(Error::value("conflicting iPhone interface and proxy"));
    }
    if let Some(proxy) = iphone_proxy {
        let u = urlsplit(proxy)?;
        let host = u.hostname.clone().unwrap_or_default();
        let port = u.port.unwrap_or(0);
        if !["socks5", "socks", "http"].contains(&u.scheme.as_str()) || host.is_empty() || !(1..=65535).contains(&port) {
            return Err(Error::value("invalid iPhone proxy URL"));
        }
        if !(u.path.is_empty() || u.path == "/") || !u.query.is_empty() || !u.fragment.is_empty() {
            return Err(Error::value("invalid iPhone proxy URL"));
        }
        let socks = u.scheme != "http";
        let mut m = Map::new();
        m.insert("type".into(), json!(if socks { "socks" } else { "http" }));
        m.insert("tag".into(), json!("iphone"));
        m.insert("server".into(), json!(host));
        m.insert("server_port".into(), json!(port));
        if socks {
            m.insert("version".into(), json!("5"));
        }
        if let Some(user) = &u.username {
            m.insert("username".into(), json!(unquote(user)));
        }
        if let Some(pass) = &u.password {
            m.insert("password".into(), json!(unquote(pass)));
        }
        return Ok(Value::Object(m));
    }
    let valid = iphone.is_some_and(|d| d.len() > 2 && d.starts_with("en") && d[2..].bytes().all(|b| b.is_ascii_digit()));
    if !valid {
        return Err(Error::value("missing iPhone USB device"));
    }
    Ok(json!({"type": "direct", "tag": "iphone", "bind_interface": iphone.unwrap()}))
}

pub fn token() -> String {
    let mut buf = [0u8; 32];
    getrandom::fill(&mut buf).expect("system randomness");
    buf.iter().map(|b| format!("{b:02x}")).collect()
}

pub struct ConfigOptions<'a> {
    pub profile: Option<&'a Profile>,
    pub warp_port: Option<i64>,
    pub iphone: Option<&'a str>,
    pub iphone_proxy: Option<&'a str>,
    /// Fixed token for tests; None draws 32 random bytes.
    pub token: Option<String>,
}

pub fn config(targets: &Targets, suffixes: &[String], o: &ConfigOptions) -> Result<Value> {
    if targets.iter().any(|(_, t)| t.host.as_deref().unwrap_or("").is_empty()) {
        return Err(Error::value("wildcard requires a probe hostname"));
    }
    let token = o.token.clone().unwrap_or_else(token);
    let used: BTreeSet<&str> = targets.iter().flat_map(|(_, t)| t.outlets.iter().map(String::as_str)).collect();
    let mut inbounds = vec![json!({"type": "tun", "tag": "tun", "address": ["172.31.255.1/30"],
                                   "mtu": 9000, "dns_mode": "disabled", "auto_route": true, "stack": "system",
                                   "route_exclude_address": BYPASS})];
    let mut outbounds = vec![json!({"type": "direct", "tag": "direct"})];
    if used.contains("iphone") {
        outbounds.push(iphone_outbound(o.iphone, o.iphone_proxy)?);
    }
    let mut scoped = Map::new();
    for (_, t) in targets {
        if let Some(addr) = &t.phone_address {
            let ok = IpAddr::from_str(addr).map(public).unwrap_or(false);
            if !t.phone_first() || !ok {
                return Err(Error::value("invalid phone address"));
            }
            scoped.insert(t.host().to_string(), json!([addr]));
        }
    }
    let mut options = Map::new();
    if !scoped.is_empty() {
        options.insert("dns".into(), json!({"servers": [{"type": "local", "tag": "system"},
                                                        {"type": "hosts", "tag": "mobile", "predefined": scoped}],
                                            "final": "system"}));
        for ob in outbounds.iter_mut() {
            let resolver = if ob["tag"] == "iphone" { "mobile" } else { "system" };
            ob.as_object_mut().unwrap().insert("domain_resolver".into(), json!(resolver));
        }
    } else if o.iphone_proxy.is_some() && used.contains("iphone") {
        options.insert("dns".into(), json!({"servers": [{"type": "local", "tag": "system"}], "final": "system"}));
        for ob in outbounds.iter_mut() {
            ob.as_object_mut().unwrap().insert("domain_resolver".into(), json!("system"));
        }
    }
    let mut endpoints = vec![];
    if let Some(port) = o.warp_port {
        let reserved: Vec<i64> = [api_port(), ssh_port(), probe_port("direct"), probe_port("warp"), probe_port("ap01"),
                                    probe_port("iphone")].iter().map(|p| *p as i64).collect();
        if !(1..=65535).contains(&port) || reserved.contains(&port) || !used.contains("warp") || o.profile.is_some() {
            return Err(Error::value("invalid or conflicting WARP proxy configuration"));
        }
        outbounds.push(json!({"type": "socks", "tag": "warp", "server": LOOP, "server_port": port, "version": "5"}));
    } else if used.contains("warp") {
        let profile = o.profile.ok_or_else(|| Error::Py("TypeError", "missing WireGuard profile".into()))?;
        endpoints.push(wireguard(profile)?);
    }
    if used.contains("ap01") {
        outbounds.push(json!({"type": "socks", "tag": "ap01", "server": LOOP, "server_port": ssh_port(), "version": "5"}));
    }
    let mut rules = vec![
        route("direct", json!({"ip_cidr": BYPASS})),
        route("direct", json!({"ip_is_private": true})),
        json!({"inbound": "tun", "network": "tcp", "action": "sniff", "sniffer": ["tls", "http"], "timeout": "500ms"}),
        route("direct", json!({"domain_suffix": suffixes})),
        route("direct", json!({"domain_regex": [format!("(?i)^({})([.]|$)", LAB.join("|"))]})),
    ];
    for outlet in &used {
        let tag = format!("probe-{outlet}");
        inbounds.push(json!({"type": "http", "tag": tag, "listen": LOOP, "listen_port": probe_port(outlet),
                             "users": [{"username": "probe", "password": token}]}));
        // The checker sends IP literals only. Never hand DNS resolution to an exit.
        rules.push(route(outlet, json!({"inbound": tag, "ip_cidr": ["0.0.0.0/0", "::/0"]})));
        rules.push(json!({"inbound": tag, "action": "reject"}));
    }
    let mut ordered: Vec<&(String, crate::policy::Target)> = targets.iter().collect();
    ordered.sort_by_key(|(_, t)| t.network.is_some());
    for (name, t) in ordered {
        let tag = format!("dest-{name}");
        outbounds.push(json!({"type": "selector", "tag": tag, "outbounds": t.outlets, "default": "direct",
                              "interrupt_exist_connections": false}));
        let mut m = Map::new();
        m.insert("inbound".into(), json!("tun"));
        m.insert("network".into(), json!("tcp"));
        m.insert("port".into(), json!(t.port));
        if let Some(p) = &t.pattern {
            m.insert("domain_regex".into(), json!([wildcard_regex(p)]));
        } else if let Some(n) = &t.network {
            m.insert("ip_cidr".into(), json!([n.to_string()]));
        } else {
            m.insert("domain".into(), json!([t.host()]));
            if t.phone_address.is_some() || (o.iphone_proxy.is_some() && t.outlets.iter().any(|x| x == "iphone")) {
                m.insert("override_address".into(), json!(t.host()));
            }
        }
        rules.push(route(&tag, Value::Object(m)));
    }
    // Reject QUIC (UDP 443) on TUN so browsers use TCP 443 and the SNI rules apply.
    rules.insert(5, json!({"action": "reject", "inbound": "tun", "network": "udp", "port": 443}));
    let mut out = options;
    out.insert("log".into(), json!({"disabled": true}));
    out.insert("inbounds".into(), Value::Array(inbounds));
    out.insert("outbounds".into(), Value::Array(outbounds));
    out.insert("endpoints".into(), Value::Array(endpoints));
    out.insert("route".into(), json!({"auto_detect_interface": true, "rules": rules, "final": "direct"}));
    out.insert("experimental".into(), json!({"clash_api": {"external_controller": format!("{LOOP}:{}", api_port()),
                                                           "secret": token}}));
    Ok(Value::Object(out))
}

/// Replace the TUN with an authenticated loopback-only application listener.
pub fn local_listener(data: &mut Value) {
    let token = data["experimental"]["clash_api"]["secret"].clone();
    let inbounds = data["inbounds"].as_array_mut().unwrap();
    inbounds.retain(|i| i["type"] != "tun");
    inbounds.push(json!({"type": "http", "tag": "apps", "listen": LOOP, "listen_port": app_port(),
                         "users": [{"username": "probe", "password": token}]}));
    let rules = data["route"]["rules"].as_array_mut().unwrap();
    for rule in rules.iter_mut() {
        if rule.get("inbound") == Some(&json!("tun")) {
            rule["inbound"] = json!("apps");
        }
    }
    rules.push(json!({"inbound": "apps", "action": "reject"}));
}

pub fn secret(data: &Value) -> String { data["experimental"]["clash_api"]["secret"].as_str().unwrap_or("").to_string() }
