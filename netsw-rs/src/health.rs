//! Per-path checks (port of health.py). No ambient HTTP proxy, no SSH login, no API credentials.
//!
//! TLS uses the macOS trust store (Security.framework via native-tls). The Python version used Homebrew
//! OpenSSL's CA bundle; the difference only matters for roots that exist in one store but not the other
//! (for example a company inspection root installed in the keychain).
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{IpAddr, SocketAddr, TcpStream, ToSocketAddrs};
use std::str::FromStr;
use std::time::{Duration, Instant};

use base64::Engine;
use serde_json::Value;

use crate::dataplane::{api_port, probe_port, LOOP};
use crate::error::{Error, Result};
use crate::policy::{public, Target};

/// Public address to probe: the first IPv4 answer (else the first answer), or None if any answer is not public.
pub fn resolve(target: &Target) -> Result<Option<String>> {
    if target.network.is_some() {
        return Ok(target.host.clone());
    }
    let answers: Vec<IpAddr> = (format!("{}.", target.host()), target.port)
        .to_socket_addrs()
        .map_err(|e| Error::Py("gaierror", e.to_string()))?
        .map(|a| a.ip())
        .collect();
    if answers.is_empty() || !answers.iter().all(|a| public(*a)) {
        return Ok(None);
    }
    Ok(Some(answers.iter().find(|a| a.is_ipv4()).unwrap_or(&answers[0]).to_string()))
}

fn tcp(host: &str, port: u16, timeout: Duration) -> Result<TcpStream> {
    let ip = IpAddr::from_str(host).map_err(|_| Error::value("address required"))?;
    let stream = TcpStream::connect_timeout(&SocketAddr::new(ip, port), timeout)?;
    stream.set_read_timeout(Some(timeout))?;
    stream.set_write_timeout(Some(timeout))?;
    Ok(stream)
}

/// HTTP CONNECT through one of sing-box's authenticated loopback listeners.
pub fn connect_probe(address: &str, port: u16, outlet: &str, token: &str) -> Result<TcpStream> {
    let dest = if address.contains(':') { format!("[{address}]") } else { address.to_string() };
    let auth = base64::engine::general_purpose::STANDARD.encode(format!("probe:{token}"));
    let mut stream = tcp(LOOP, probe_port(outlet), Duration::from_secs(4))?;
    write!(stream, "CONNECT {dest}:{port} HTTP/1.0\r\nHost: {dest}:{port}\r\nProxy-Authorization: Basic {auth}\r\n\r\n")?;
    // Read the response head byte by byte so no tunneled bytes are consumed.
    let mut head = Vec::new();
    let mut byte = [0u8; 1];
    while !head.ends_with(b"\r\n\r\n") {
        if stream.read(&mut byte)? == 0 {
            return Err(Error::Py("RemoteDisconnected", "tunnel closed".into()));
        }
        head.push(byte[0]);
        if head.len() > 8192 {
            return Err(Error::os("tunnel response too long"));
        }
    }
    let line = String::from_utf8_lossy(&head);
    let code = line.split_whitespace().nth(1).unwrap_or("");
    if code != "200" {
        return Err(Error::os("Tunnel connection failed"));
    }
    Ok(stream)
}

pub type Tls = native_tls::TlsStream<TcpStream>;

/// TLS handshake with certificate and hostname verification against the system trust store.
pub fn tls(stream: TcpStream, server_name: &str) -> Result<Tls> {
    let connector = native_tls::TlsConnector::new().map_err(|e| Error::Py("SSLError", e.to_string()))?;
    connector.connect(server_name, stream).map_err(|e| match e {
        native_tls::HandshakeError::WouldBlock(_) => Error::Py("TimeoutError", "TLS handshake timed out".into()),
        native_tls::HandshakeError::Failure(e) => Error::Py("SSLError", e.to_string()),
    })
}

/// CONNECT to the exact checked address; SNI still uses the original name.
pub fn probe(target: &Target, address: &str, outlet: &str, token: &str) -> bool {
    match IpAddr::from_str(address) {
        Ok(ip) if public(ip) => {}
        _ => return false,
    }
    let Ok(mut stream) = connect_probe(address, target.port, outlet, token) else { return false };
    if target.network.is_none() || target.port == 443 {
        return tls(stream, target.host()).is_ok();
    }
    // Wait for the remote service's banner, not just the local CONNECT acknowledgement.
    let mut b = [0u8; 1];
    matches!(stream.read(&mut b), Ok(n) if n > 0)
}

pub struct Response {
    pub status: u16,
    pub body: Vec<u8>,
}

/// Read an HTTP/1.x response (Content-Length, chunked, or until close). `head_only` for HEAD requests.
pub fn read_response(stream: impl Read, head_only: bool, limit: usize) -> Result<Response> {
    let mut r = BufReader::new(stream);
    let mut line = String::new();
    if r.read_line(&mut line)? == 0 {
        return Err(Error::Py("RemoteDisconnected", "Remote end closed connection without response".into()));
    }
    let status: u16 = line.split_whitespace().nth(1).and_then(|c| c.parse().ok())
        .ok_or_else(|| Error::Py("BadStatusLine", "bad status line".into()))?;
    let (mut length, mut chunked) = (None, false);
    loop {
        line.clear();
        if r.read_line(&mut line)? == 0 || line == "\r\n" || line == "\n" {
            break;
        }
        if let Some((k, v)) = line.split_once(':') {
            let (k, v) = (k.trim().to_ascii_lowercase(), v.trim().to_ascii_lowercase());
            if k == "content-length" { length = v.parse::<usize>().ok(); }
            if k == "transfer-encoding" && v.contains("chunked") { chunked = true; }
        }
    }
    let mut body = Vec::new();
    if head_only || status == 204 || status == 304 {
        return Ok(Response { status, body });
    }
    if chunked {
        loop {
            line.clear();
            r.read_line(&mut line)?;
            let size = usize::from_str_radix(line.trim().split(';').next().unwrap_or(""), 16)
                .map_err(|_| Error::Py("IncompleteRead", "bad chunk".into()))?;
            if size == 0 || body.len() >= limit { break; }
            let mut chunk = vec![0u8; size];
            r.read_exact(&mut chunk)?;
            body.extend_from_slice(&chunk);
            line.clear();
            r.read_line(&mut line)?;
        }
    } else if let Some(n) = length {
        let mut chunk = vec![0u8; n.min(limit)];
        r.read_exact(&mut chunk)?;
        body = chunk;
    } else {
        r.take(limit as u64).read_to_end(&mut body)?;
    }
    body.truncate(limit);
    Ok(Response { status, body })
}

/// Clash API: read (outlet None) or set the selector for one destination.
pub fn selector(token: &str, name: &str, outlet: Option<&str>) -> Result<String> {
    let mut stream = tcp(LOOP, api_port(), Duration::from_secs(2))?;
    let path = format!("/proxies/dest-{name}");
    let headers = format!("Host: {LOOP}:{}\r\nAccept-Encoding: identity\r\nAuthorization: Bearer {token}\r\n\
                           Content-Type: application/json\r\nConnection: close\r\n", api_port());
    match outlet {
        None => write!(stream, "GET {path} HTTP/1.1\r\n{headers}\r\n")?,
        Some(o) => {
            let body = crate::pyjson::dumps(&serde_json::json!({"name": o}));
            write!(stream, "PUT {path} HTTP/1.1\r\n{headers}Content-Length: {}\r\n\r\n{body}", body.len())?;
        }
    }
    let resp = read_response(&mut stream, false, 1 << 20)?;
    if resp.status != 200 && resp.status != 204 {
        return Err(Error::os("selector unavailable"));
    }
    match outlet {
        Some(o) => Ok(o.to_string()),
        None => {
            let v: Value = serde_json::from_slice(&resp.body)?;
            v["now"].as_str().map(str::to_string).ok_or_else(|| Error::key("now"))
        }
    }
}

/// Cancellation event shared with the controller (threading.Event equivalent).
#[derive(Clone, Default)]
pub struct Cancel(std::sync::Arc<(std::sync::Mutex<bool>, std::sync::Condvar)>);

impl Cancel {
    pub fn set(&self) {
        *self.0 .0.lock().unwrap() = true;
        self.0 .1.notify_all();
    }
    /// Event.wait(timeout): true if set.
    pub fn wait(&self, secs: f64) -> bool {
        let guard = self.0 .0.lock().unwrap();
        if *guard || secs <= 0.0 { return *guard; }
        let (guard, _) = self.0 .1.wait_timeout_while(guard, Duration::from_secs_f64(secs), |set| !*set).unwrap();
        *guard
    }
}

/// Health of every outlet for one destination: None when DNS is unavailable or private.
pub fn check(target: &Target, token: &str, tunnel_up: &dyn Fn() -> bool, cancel: &Cancel) -> Option<Vec<String>> {
    let address = resolve(target).ok().flatten()?;
    let mut healthy = Vec::new();
    for (index, outlet) in target.outlets.iter().enumerate() {
        // Space banner checks on SSH endpoints. Never send credentials.
        if cancel.wait(if index > 0 && target.port == 30022 { 6.0 } else { 0.0 }) {
            break;
        }
        if outlet == "ap01" && !tunnel_up() {
            continue;
        }
        let endpoint = if outlet == "iphone" { target.phone_address.clone() } else { None };
        if outlet == "iphone" && target.phone_first() && endpoint.is_none() {
            continue;
        }
        if probe(target, endpoint.as_deref().unwrap_or(&address), outlet, token) {
            healthy.push(outlet.clone());
        }
    }
    Some(healthy)
}

pub fn decision(target: &Target, healthy: Option<&[String]>, pin: Option<&str>) -> Result<(String, String)> {
    let Some(healthy) = healthy else { return Ok(("direct".into(), "DNS unavailable or private".into())) };
    if pin == Some("iphone") && !healthy.iter().any(|h| h == "iphone") {
        return Ok(("direct".into(), "iPhone unavailable".into()));
    }
    if pin.is_some() {
        return Ok((target.choose(healthy, pin)?, "pinned".into()));
    }
    Ok((target.choose(healthy, None)?, if healthy.is_empty() { "all failed" } else { "health" }.into()))
}

/// Cloudflare trace: with no token an ordinary socket through the OS routing table, else via probe-direct.
/// Timeouts report only the connection stage, never the address or credentials.
pub fn trace_address(address: &str, token: Option<&str>) -> Result<IpAddr> {
    let ip = IpAddr::from_str(address).map_err(|_| Error::value("invalid address"))?;
    if !public(ip) {
        return Err(Error::value("trace requires a public destination"));
    }
    let staged = |stage: &'static str, e: Error| if e.is_timeout() { Error::TraceTimeout(stage) } else { e };
    let stream = match token {
        None => tcp(address, 443, Duration::from_secs(6)),
        Some(t) => connect_probe(address, 443, "direct", t),
    }
    .map_err(|e| staged("TCP connect", e))?;
    let mut tls = tls(stream, "www.cloudflare.com").map_err(|e| staged("TLS handshake", e))?;
    let result = (|| {
        tls.write_all(b"GET /cdn-cgi/trace HTTP/1.1\r\nHost: www.cloudflare.com\r\nConnection: close\r\n\r\n")?;
        let resp = read_response(&mut tls, false, 4096)?;
        if resp.status != 200 {
            return Err(Error::os("trace failed"));
        }
        for line in resp.body.split(|b| *b == b'\n') {
            if let Some(rest) = line.strip_prefix(b"ip=") {
                let text = String::from_utf8_lossy(rest).trim().to_string();
                return IpAddr::from_str(&text).map_err(|_| Error::value("invalid trace address"));
            }
        }
        Err(Error::os("missing trace result"))
    })();
    result.map_err(|e| staged("HTTP response", e))
}

/// Send a real HTTPS HEAD through the application selector (local mode).
pub fn check_application(target: &Target, token: &str) -> Result<u16> {
    let address = resolve(target)?;
    let Some(address) = address.filter(|_| target.network.is_none() && target.pattern.is_none() && target.port == 443)
    else {
        return Err(Error::value("requires a public exact HTTPS target"));
    };
    let stream = connect_probe(&address, target.port, "apps", token)?;
    let mut tls = tls(stream, target.host())?;
    write!(tls, "HEAD / HTTP/1.1\r\nHost: {}\r\nConnection: close\r\n\r\n", target.host())?;
    Ok(read_response(&mut tls, true, 0)?.status)
}

#[allow(dead_code)]
pub fn elapsed(started: Instant) -> String { format!("{:.2}", started.elapsed().as_secs_f64()) }
