//! End-to-end: the real `netsw` binary runs its controller loop against a fake Clash API and fake probe
//! listeners on shifted loopback ports (NETSW_PORT_OFFSET), with a harmless supervisor that only reads stdin.
//! No TUN, no sing-box, no privileges, no network beyond 127.0.0.1.
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

const OFFSET: u16 = 2300;

fn netsw(root: &Path, args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_netsw")).args(args)
        .env("NETSW_ROOT", root).env("NETSW_PORT_OFFSET", OFFSET.to_string()).env_remove("NETSW_IPHONE_PROXY")
        .output().unwrap()
}

fn text(o: &Output) -> String { String::from_utf8_lossy(&o.stdout).into_owned() }

/// Fake Clash API: GET/PUT /proxies/dest-<name>, bearer token checked against live.json.
fn clash_api(root: PathBuf, puts: Arc<Mutex<Vec<String>>>) {
    let listener = TcpListener::bind(("127.0.0.1", 19090 + OFFSET)).unwrap();
    let selected: Arc<Mutex<std::collections::HashMap<String, String>>> = Default::default();
    thread::spawn(move || {
        for stream in listener.incoming().flatten() {
            let (root, puts, selected) = (root.clone(), puts.clone(), selected.clone());
            thread::spawn(move || {
                let mut r = BufReader::new(stream.try_clone().unwrap());
                let mut line = String::new();
                r.read_line(&mut line).unwrap();
                let (method, path) = { let p: Vec<&str> = line.split(' ').collect(); (p[0].to_string(), p[1].to_string()) };
                let (mut auth, mut length) = (String::new(), 0usize);
                loop {
                    let mut h = String::new();
                    r.read_line(&mut h).unwrap();
                    if h == "\r\n" { break; }
                    let lower = h.to_ascii_lowercase();
                    if lower.starts_with("authorization:") { auth = h[14..].trim().to_string(); }
                    if lower.starts_with("content-length:") { length = h[15..].trim().parse().unwrap(); }
                }
                let mut body = vec![0u8; length];
                r.read_exact(&mut body).unwrap();
                let live: serde_json::Value = serde_json::from_str(
                    &std::fs::read_to_string(root.join("generated/live.json")).unwrap_or("{}".into())).unwrap();
                let token = live["experimental"]["clash_api"]["secret"].as_str().unwrap_or("").to_string();
                let name = path.trim_start_matches("/proxies/dest-").to_string();
                let mut s = stream;
                if auth != format!("Bearer {token}") {
                    let _ = s.write_all(b"HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\r\n");
                    return;
                }
                if method == "PUT" {
                    let v: serde_json::Value = serde_json::from_slice(&body).unwrap();
                    let outlet = v["name"].as_str().unwrap().to_string();
                    puts.lock().unwrap().push(format!("{name}={outlet}"));
                    selected.lock().unwrap().insert(name, outlet);
                    let _ = s.write_all(b"HTTP/1.1 204 No Content\r\n\r\n");
                } else {
                    let now = selected.lock().unwrap().get(&name).cloned().unwrap_or("direct".into());
                    // Chunked, to exercise the client's chunked decoding.
                    let json = format!("{{\"type\": \"Selector\", \"now\": \"{now}\"}}");
                    let _ = write!(s, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n{:x}\r\n{json}\r\n0\r\n\r\n", json.len());
                }
            });
        }
    });
}

/// Fake sing-box probe listener: accepts CONNECT, then sends a banner byte when healthy.
fn probe_listener(port: u16, healthy: Arc<AtomicBool>) {
    let listener = TcpListener::bind(("127.0.0.1", port)).unwrap();
    thread::spawn(move || {
        for stream in listener.incoming().flatten() {
            let healthy = healthy.clone();
            thread::spawn(move || {
                let mut r = BufReader::new(stream.try_clone().unwrap());
                loop {
                    let mut h = String::new();
                    if r.read_line(&mut h).unwrap_or(0) == 0 || h == "\r\n" { break; }
                }
                let mut s: TcpStream = stream;
                let _ = s.write_all(b"HTTP/1.1 200 Connection established\r\n\r\n");
                if healthy.load(Ordering::SeqCst) {
                    let _ = s.write_all(b"SSH-2.0-fake\r\n");
                }
            });
        }
    });
}

fn wait_for(what: &str, timeout: Duration, mut f: impl FnMut() -> bool) {
    let start = Instant::now();
    while !f() {
        assert!(start.elapsed() < timeout, "timed out waiting for {what}");
        thread::sleep(Duration::from_millis(100));
    }
}

fn status_json(root: &Path) -> serde_json::Value {
    std::fs::read_to_string(root.join("generated/status.json")).ok()
        .and_then(|t| serde_json::from_str(&t).ok()).unwrap_or(serde_json::Value::Null)
}

#[test]
fn run_pin_unpin_status_off() {
    let root = std::env::temp_dir().join(format!("netsw-e2e-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    std::fs::create_dir_all(&root).unwrap();
    std::fs::write(root.join("rules.local.yaml"), "intranet: []\nintranet_reviewed: true\ndestinations:\n  \
        h100: {host: 1.1.1.1, port: 2222, outlets: [direct, iphone]}\n  \
        other: {host: 9.9.9.9, port: 2223, outlets: [direct]}\n").unwrap();

    let puts = Arc::new(Mutex::new(Vec::new()));
    clash_api(root.clone(), puts.clone());
    let direct_ok = Arc::new(AtomicBool::new(true));
    probe_listener(19081 + OFFSET, direct_ok.clone());
    probe_listener(19084 + OFFSET, Arc::new(AtomicBool::new(true)));

    assert_eq!(text(&netsw(&root, &["status"])), "off\nsaved pins {}\n");

    let mut controller = Command::new(env!("CARGO_BIN_EXE_netsw"))
        .args(["run", "--iphone-proxy", "http://127.0.0.1:9", "--", "/bin/sh", "-c", "cat >/dev/null", "sh"])
        .env("NETSW_ROOT", &root).env("NETSW_PORT_OFFSET", OFFSET.to_string())
        .stdout(Stdio::piped()).stderr(Stdio::piped()).spawn().unwrap();

    wait_for("first health results", Duration::from_secs(15), || {
        status_json(&root)["h100"]["healthy"] == serde_json::json!(["direct", "iphone"])
    });
    let status = text(&netsw(&root, &["status"]));
    assert!(status.starts_with("running (tun)\n{\"h100\": {\"outlet\": \"direct\", \"healthy\": [\"direct\", \"iphone\"], \"pin\": null}, \"other\": "), "{status}");
    assert!(status.ends_with("saved pins {}\n"));

    // A second controller must refuse to start.
    let second = netsw(&root, &["run", "--iphone-proxy", "http://127.0.0.1:9", "--", "/bin/true"]);
    assert_eq!(String::from_utf8_lossy(&second.stderr).trim(), "netsw is already running or busy");

    assert!(netsw(&root, &["pin", "h100", "iphone"]).status.success());
    wait_for("pinned switch", Duration::from_secs(10), || status_json(&root)["h100"]["outlet"] == "iphone");
    assert_eq!(status_json(&root)["h100"]["pin"], "iphone");
    assert!(text(&netsw(&root, &["status"])).ends_with("saved pins {'h100': 'iphone'}\n"));
    let bad = netsw(&root, &["pin", "other", "iphone"]);
    assert!(String::from_utf8_lossy(&bad.stderr).starts_with("netsw: ValueError."));

    assert!(netsw(&root, &["unpin", "h100"]).status.success());
    wait_for("return to direct", Duration::from_secs(10), || status_json(&root)["h100"]["outlet"] == "direct");
    assert_eq!(puts.lock().unwrap().as_slice(), ["h100=iphone", "h100=direct"]);

    let off = netsw(&root, &["off"]);
    assert_eq!(text(&off), "off\n", "{}", String::from_utf8_lossy(&off.stderr));
    let exit = controller.wait().unwrap();
    assert!(exit.success());
    let mut out = String::new();
    controller.stdout.take().unwrap().read_to_string(&mut out).unwrap();
    assert!(!root.join("generated/live.json").exists());
    assert!(!root.join("generated/unclean").exists());
    let log = text(&netsw(&root, &["log"]));
    for line in ["h100 direct -> iphone (pinned)", "h100 iphone -> direct (health)", "controller stopped"] {
        assert!(log.contains(line), "missing {line:?} in log:\n{log}");
    }
    assert!(out.contains("h100 direct -> iphone (pinned)"));
    // switch.log lines are "<isoformat seconds with offset> <message>".
    let first = log.lines().next().unwrap();
    assert!(regex_like_iso(first.split(' ').next().unwrap()), "{first}");
    assert_eq!(text(&netsw(&root, &["status"])), "off\nsaved pins {}\n");
    std::fs::remove_dir_all(&root).unwrap();
}

fn regex_like_iso(s: &str) -> bool {
    let b = s.as_bytes();
    s.len() == 25 && b[4] == b'-' && b[10] == b'T' && b[13] == b':' && (b[19] == b'+' || b[19] == b'-') && b[22] == b':'
}
