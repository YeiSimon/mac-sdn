//! Foreground, single-owner controller (port of controller.py). All runtime files live in <root>/generated.
use std::collections::HashMap;
use std::fs::{self, File, OpenOptions};
use std::io::{Read, Write};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::os::unix::io::AsRawFd;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::mpsc::{self, Receiver, Sender, TryRecvError};
use std::sync::{Arc, Mutex, OnceLock};
use std::thread;
use std::time::{Duration, Instant};

use regex::Regex;
use serde_json::{json, Map, Value};

use crate::dataplane::{config, secret, ssh_port, ConfigOptions, Profile, LOOP};
use crate::error::{Error, Result};
use crate::health::{self, check, decision, resolve, selector, trace_address, Cancel};
use crate::policy::{self, get, public, Target, Targets};
use crate::pyjson;

static ROOT: OnceLock<PathBuf> = OnceLock::new();

/// The netsw directory: $NETSW_ROOT, else the directory holding the executable (like Python's script dir).
pub fn root() -> &'static Path {
    ROOT.get_or_init(|| {
        if let Some(r) = std::env::var_os("NETSW_ROOT").filter(|r| !r.is_empty()) {
            return PathBuf::from(r);
        }
        std::env::current_exe().ok().and_then(|p| p.canonicalize().ok())
            .and_then(|p| p.parent().map(Path::to_path_buf)).unwrap_or_else(|| PathBuf::from("."))
    })
}

pub fn state() -> PathBuf { root().join("generated") }
fn profile_path() -> PathBuf { root().join("secrets").join("wgcf-profile.conf") }

/// Python's OSError family (what `except OSError` catches).
pub fn is_os_error(e: &Error) -> bool {
    matches!(e.class(), "OSError" | "FileNotFoundError" | "PermissionError" | "FileExistsError"
        | "ConnectionRefusedError" | "ConnectionResetError" | "ConnectionAbortedError" | "BrokenPipeError"
        | "TimeoutError" | "RemoteDisconnected" | "gaierror" | "SSLError" | "BlockingIOError")
        || matches!(e, Error::TraceTimeout(_) | Error::Busy)
}

/// Write to a private temp file in `dir`, then rename over `path` (NamedTemporaryFile + os.replace).
pub fn atomic_write(dir: &Path, path: &Path, bytes: &[u8]) -> Result<()> {
    let mut rnd = [0u8; 8];
    getrandom::fill(&mut rnd).expect("system randomness");
    let tmp = dir.join(format!("tmp{}", rnd.iter().map(|b| format!("{b:02x}")).collect::<String>()));
    let mut f = OpenOptions::new().write(true).create_new(true).mode(0o600).open(&tmp)?;
    f.write_all(bytes)?;
    drop(f);
    fs::rename(&tmp, path).map_err(|e| { let _ = fs::remove_file(&tmp); e.into() })
}

pub fn write(path: &Path, data: &Value) -> Result<()> { atomic_write(&state(), path, pyjson::dumps(data).as_bytes()) }

/// Read only the WireGuard data. Never execute wg-quick directives.
pub fn read_profile(path: &Path) -> Result<Profile> {
    if fs::metadata(path)?.mode() & 0o077 != 0 {
        return Err(Error::value("private profile permissions required"));
    }
    let mut fields: HashMap<String, String> = HashMap::new();
    let mut addresses = Vec::new();
    for line in fs::read_to_string(path)?.lines() {
        let line = line.split('#').next().unwrap_or("");
        let Some((key, value)) = line.split_once('=') else { continue };
        let (key, value) = (key.trim(), value.trim());
        if key == "Address" {
            addresses.extend(value.split(',').map(|a| a.trim().to_string()));
        } else if matches!(key, "PrivateKey" | "PublicKey" | "Endpoint") {
            if fields.contains_key(key) {
                return Err(Error::value("multiple WireGuard peers"));
            }
            fields.insert(key.into(), value.into());
        }
    }
    let field = |k: &str| fields.get(k).cloned().ok_or_else(|| Error::key(k.to_string()));
    let endpoint = field("Endpoint")?;
    let (host, port) = endpoint.rsplit_once(':').ok_or_else(|| Error::value("endpoint"))?;
    let port: u16 = port.parse().map_err(|_| Error::value("endpoint port"))?;
    let host = host.trim_start_matches('[').trim_end_matches(']');
    let answers: Vec<std::net::SocketAddr> = std::net::ToSocketAddrs::to_socket_addrs(&(host, port))
        .map_err(|e| Error::Py("gaierror", e.to_string()))?.collect();
    let server = answers.iter().find(|a| a.is_ipv4()).or(answers.first())
        .ok_or_else(|| Error::Py("gaierror", "no address".into()))?.ip().to_string();
    Ok(Profile { address: addresses, private_key: field("PrivateKey")?, public_key: field("PublicKey")?,
                 server, server_port: port as i64, reserved: None })
}

/// Run a command with a timeout; returns (status, stdout). `partial` keeps output on timeout (dns-sd).
pub fn run_capture(program: &str, args: &[&str], timeout: Duration, input: Option<&[u8]>, partial: bool)
    -> Result<(Option<i32>, Vec<u8>)> {
    let mut child = Command::new(program).args(args)
        .stdin(if input.is_some() { Stdio::piped() } else { Stdio::null() })
        .stdout(Stdio::piped()).stderr(Stdio::null()).spawn()?;
    if let Some(data) = input {
        let mut stdin = child.stdin.take().unwrap();
        let data = data.to_vec();
        thread::spawn(move || { let _ = stdin.write_all(&data); });
    }
    let mut stdout = child.stdout.take().unwrap();
    let reader = thread::spawn(move || { let mut b = Vec::new(); let _ = stdout.read_to_end(&mut b); b });
    let started = Instant::now();
    loop {
        if let Some(status) = child.try_wait()? {
            return Ok((status.code().or(Some(-1)), reader.join().unwrap_or_default()));
        }
        if started.elapsed() >= timeout {
            let _ = child.kill();
            let _ = child.wait();
            let out = reader.join().unwrap_or_default();
            if partial {
                return Ok((None, out));
            }
            return Err(Error::Py("TimeoutExpired", program.to_string()));
        }
        thread::sleep(Duration::from_millis(20));
    }
}

fn check_output(program: &str, args: &[&str]) -> Result<String> {
    let (code, out) = run_capture(program, args, Duration::from_secs(5), None, false)?;
    if code != Some(0) {
        return Err(Error::Py("CalledProcessError", program.to_string()));
    }
    Ok(String::from_utf8_lossy(&out).into_owned())
}

pub fn hardware_port(listing: &str, port: &str) -> Vec<String> {
    let re = Regex::new(&format!(r"(?m)^Hardware Port: {}\nDevice: (en[0-9]+)$", regex::escape(port))).unwrap();
    re.captures_iter(listing).map(|c| c[1].to_string()).collect()
}

/// Use the hardware port, not the service name or an arbitrary enN adapter.
pub fn iphone_device() -> Result<String> {
    let devices = hardware_port(&check_output("/usr/sbin/networksetup", &["-listallhardwareports"])?, "iPhone USB");
    if devices.len() != 1 {
        return Err(Error::value("expected one iPhone USB hardware port"));
    }
    Ok(devices[0].clone())
}

/// Parse `dns-sd -G v4` output for `host`: the smallest public address, or None.
pub fn parse_dns_sd(output: &str, host: &str) -> Result<Option<String>> {
    let mut addresses: Vec<std::net::IpAddr> = Vec::new();
    for line in output.lines() {
        let f: Vec<&str> = line.split_whitespace().collect();
        if f.len() < 7 || !matches!(f[1], "Add" | "Rmv") {
            continue;
        }
        if f[4].to_lowercase().trim_end_matches('.') != host {
            continue;
        }
        let a: std::net::IpAddr = f[5].parse().map_err(|_| Error::value("invalid address"))?;
        if f[1] == "Add" {
            if !addresses.contains(&a) { addresses.push(a); }
        } else {
            addresses.retain(|x| *x != a);
        }
    }
    if addresses.is_empty() || !addresses.iter().all(|a| public(*a)) {
        return Ok(None);
    }
    Ok(addresses.iter().min().map(|a| a.to_string()))
}

/// Use the macOS scoped resolver on the iPhone interface. dns-sd monitors until interrupted.
pub fn phone_lookup(device: &str, host: &str) -> Result<Option<String>> {
    let name = format!("{host}.");
    let (_, out) = run_capture("/usr/bin/dns-sd", &["-i", device, "-G", "v4", &name], Duration::from_secs(3), None, true)?;
    parse_dns_sd(&String::from_utf8_lossy(&out), host)
}

pub fn phone_targets(targets: &Targets, device: &str) -> Result<Targets> {
    let mut result = targets.clone();
    for (name, target) in result.iter_mut() {
        if !target.phone_first() {
            continue;
        }
        let address = match resolve(target) {
            Ok(Some(_)) => match phone_lookup(device, target.host()) {
                Ok(a) => a,
                Err(e) if is_os_error(&e) => None,
                Err(e) => return Err(e),
            },
            Ok(None) => None,
            Err(e) if is_os_error(&e) => None,
            Err(e) => return Err(e),
        };
        match address {
            Some(a) => target.phone_address = Some(a),
            None => println!("{name}: no public scoped DNS answer. Direct only until restart."),
        }
    }
    Ok(result)
}

pub fn build(warp_port: Option<i64>, iphone_proxy: Option<&str>) -> Result<(Targets, Value)> {
    let p = policy::load(root())?;
    if !p.reviewed {
        return Err(Error::value("intranet review required"));
    }
    if p.targets.iter().any(|(_, t)| t.host.as_deref().unwrap_or("").is_empty()) {
        return Err(Error::value("missing wildcard probe"));
    }
    let uses = |o: &str| p.targets.iter().any(|(_, t)| t.outlets.iter().any(|x| x == o));
    let profile = if warp_port.is_none() && uses("warp") { Some(read_profile(&profile_path())?) } else { None };
    let mut targets = p.targets.clone();
    let mut phone = None;
    if iphone_proxy.is_none() && uses("iphone") {
        let device = iphone_device()?;
        targets = phone_targets(&targets, &device)?;
        phone = Some(device);
    }
    let data = config(&targets, &p.suffixes, &ConfigOptions { profile: profile.as_ref(), warp_port,
        iphone: phone.as_deref(), iphone_proxy, token: None })?;
    Ok((targets, data))
}

pub fn timestamp() -> String { chrono::Local::now().format("%Y-%m-%dT%H:%M:%S%:z").to_string() }

pub fn event(message: &str) {
    let line = format!("{} {message}", timestamp());
    if let Ok(mut f) = OpenOptions::new().create(true).append(true).mode(0o600).open(state().join("switch.log")) {
        let _ = writeln!(f, "{line}");
    }
    println!("{line}");
    let _ = std::io::stdout().flush();
}

/// Exclusive non-blocking flock on generated/<filename>; released when the File is dropped.
pub fn locked(filename: &str) -> Result<File> {
    let f = OpenOptions::new().create(true).append(true).mode(0o600).open(state().join(filename))?;
    if unsafe { libc::flock(f.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } != 0 {
        let e = std::io::Error::last_os_error();
        return Err(if e.raw_os_error() == Some(libc::EWOULDBLOCK) { Error::Busy } else { e.into() });
    }
    Ok(f)
}

pub fn running() -> bool {
    if !state().join("owner").exists() {
        return false;
    }
    matches!(locked("owner"), Err(Error::Busy))
}

pub fn mode() -> Result<Option<String>> {
    let path = state().join("live.json");
    if !running() || !path.exists() {
        return Ok(None);
    }
    let data: Value = serde_json::from_str(&fs::read_to_string(path)?)?;
    let tun = data["inbounds"].as_array().is_some_and(|a| a.iter().any(|i| i["type"] == "tun"));
    Ok(Some(if tun { "tun" } else { "local" }.into()))
}

pub fn pins() -> Result<Map<String, Value>> {
    let path = state().join("pins.json");
    if !path.exists() {
        return Ok(Map::new());
    }
    match serde_json::from_str(&fs::read_to_string(path)?)? {
        Value::Object(m) => Ok(m),
        _ => Err(Error::Py("AttributeError", "pins.json".into())),
    }
}

pub fn pin(name: &str, outlet: Option<&str>) -> Result<()> {
    let p = policy::load(root())?;
    let target = get(&p.targets, name)?;
    target.choose(&[], outlet)?;
    let _lock = locked("editing")?;
    let mut values = pins()?;
    match outlet {
        Some(o) => { values.insert(name.into(), json!(o)); }
        None => { values.shift_remove(name); }
    }
    write(&state().join("pins.json"), &Value::Object(values))
}

pub fn off() -> Result<()> {
    if running() {
        touch(&state().join("stop"))?;
        let mut stopped = false;
        for _ in 0..200 {
            if !running() { stopped = true; break; }
            thread::sleep(Duration::from_millis(100));
        }
        if !stopped {
            return Err(Error::runtime("shutdown incomplete"));
        }
    }
    if state().join("unclean").exists() {
        return Err(Error::runtime("verify child processes manually"));
    }
    println!("off");
    Ok(())
}

pub fn touch(path: &Path) -> Result<()> {
    OpenOptions::new().create(true).append(true).mode(0o600).open(path)?;
    Ok(())
}

/// One persistent SSH SOCKS master to ap01. No retries; never a new SSH client per check.
fn tunnel() -> Result<Child> {
    let sock = state().join("ap.sock");
    let forward = format!("{LOOP}:{}", ssh_port());
    let args = ["-MN", "-S", sock.to_str().unwrap(), "-D", &forward, "-o", "ControlPersist=no",
                "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o", "ExitOnForwardFailure=yes",
                "-o", "ConnectionAttempts=1", "-o", "ConnectTimeout=10", "-o", "ServerAliveInterval=30",
                "-o", "ServerAliveCountMax=2", "-o", "ForkAfterAuthentication=no", "ap01"];
    Ok(Command::new("/usr/bin/ssh").args(args).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).spawn()?)
}

fn stop_tunnel(child: &mut Child) {
    if let Ok(None) = child.try_wait() {
        unsafe { libc::kill(child.id() as i32, libc::SIGTERM) };
        let started = Instant::now();
        while started.elapsed() < Duration::from_secs(5) {
            if let Ok(Some(_)) = child.try_wait() { return; }
            thread::sleep(Duration::from_millis(50));
        }
        let _ = child.kill();
        let _ = child.wait();
    }
}

/// The privileged supervisor (tun.sh under sudo, or plain sh for local). Its stdin is a lifetime pipe.
pub struct Plane {
    child: Child,
    stdin: Option<ChildStdin>,
}

impl Plane {
    fn start(command: &[String], path: &Path) -> Result<Plane> {
        let mut child = Command::new(&command[0]).args(&command[1..]).arg(path)
            .stdin(Stdio::piped()).stdout(Stdio::null()).stderr(Stdio::null()).process_group(0).spawn()?;
        let stdin = child.stdin.take();
        Ok(Plane { child, stdin })
    }

    fn exited(&mut self) -> bool { !matches!(self.child.try_wait(), Ok(None)) }

    fn reload(&mut self) -> Result<()> {
        let stdin = self.stdin.as_mut().ok_or_else(|| Error::Py("BrokenPipeError", "closed".into()))?;
        stdin.write_all(b"reload\n")?;
        stdin.flush()?;
        Ok(())
    }

    /// Close the pipe (the supervisor stops sing-box) and require a clean exit within 10 s.
    fn close(mut self) -> Result<()> {
        drop(self.stdin.take());
        let started = Instant::now();
        loop {
            if let Some(status) = self.child.try_wait()? {
                return if status.success() { Ok(()) } else { Err(Error::runtime("supervisor exited abnormally")) };
            }
            if started.elapsed() >= Duration::from_secs(10) {
                return Err(Error::Py("TimeoutExpired", "supervisor".into()));
            }
            thread::sleep(Duration::from_millis(50));
        }
    }
}

fn verified_exit(address: &str, outlet: &str, token: &str) -> Result<std::net::IpAddr> {
    for attempt in 1..=2 {
        if state().join("stop").exists() {
            return Err(Error::Py("InterruptedError", "stopping".into()));
        }
        let mut stage = "selector";
        let started = Instant::now();
        let result = selector(token, "trace", Some(outlet)).and_then(|_| {
            stage = "HTTPS";
            trace_address(address, None)
        });
        match result {
            Ok(ip) => {
                event(&format!("TUN check {outlet} HTTPS 200 ({:.2}s)", started.elapsed().as_secs_f64()));
                return Ok(ip);
            }
            Err(e) if e.is_timeout_or_connection() => {
                if let Error::TraceTimeout(s) = &e { stage = s; }
                event(&format!("TUN check {outlet} {stage} {} after {:.2}s (attempt {attempt}/2)",
                               e.class(), started.elapsed().as_secs_f64()));
                if attempt == 2 {
                    return Err(e);
                }
                thread::sleep(Duration::from_millis(750));
            }
            Err(e) => return Err(e),
        }
    }
    unreachable!()
}

/// Require the new TUN to switch normal HTTPS sockets to the iPhone and back to direct.
fn verify_tun(target: &Target, token: &str) -> Result<()> {
    let address = resolve(target)?.ok_or_else(|| Error::runtime("trace DNS unavailable"))?;
    let mut exits = Vec::new();
    let mut result = Ok(());
    for outlet in ["direct", "iphone", "direct"] {
        match verified_exit(&address, outlet, token) {
            Ok(ip) => exits.push(ip),
            Err(e) => { result = Err(e); break; }
        }
    }
    // Like Python's `finally`: a failed restore replaces the original error.
    selector(token, "trace", Some("direct"))?;
    result?;
    if exits[0] == exits[1] || exits[0] != exits[2] {
        return Err(Error::runtime("could not verify distinct exits"));
    }
    event("TUN verified: direct -> iphone -> direct");
    Ok(())
}

fn policy_signature() -> Option<(i128, u64)> {
    let m = fs::metadata(root().join("rules.local.yaml")).ok()?;
    Some((m.mtime() as i128 * 1_000_000_000 + m.mtime_nsec() as i128, m.size()))
}

/// Fixed-size worker pool (ThreadPoolExecutor(max_workers=8)).
struct Pool {
    jobs: Option<Sender<Box<dyn FnOnce() + Send>>>,
}

impl Pool {
    fn new(workers: usize) -> Pool {
        let (tx, rx) = mpsc::channel::<Box<dyn FnOnce() + Send>>();
        let rx = Arc::new(Mutex::new(rx));
        for _ in 0..workers {
            let rx = rx.clone();
            thread::spawn(move || loop {
                let job = { rx.lock().unwrap().recv() };
                match job { Ok(job) => job(), Err(_) => break }
            });
        }
        Pool { jobs: Some(tx) }
    }

    fn submit<T: Send + 'static>(&self, f: impl FnOnce() -> T + Send + 'static) -> Receiver<T> {
        let (tx, rx) = mpsc::channel();
        if let Some(jobs) = &self.jobs {
            let _ = jobs.send(Box::new(move || { let _ = tx.send(f()); }));
        }
        rx
    }
}

type Reloader = Box<dyn Fn() -> Result<(Targets, Value)>>;
type Health = Option<Vec<String>>;

#[allow(clippy::too_many_arguments)]
fn monitor(mut targets: Targets, mut token: String, plane: &mut Plane, ssh: Option<Arc<Mutex<Child>>>,
           pool: &Pool, cancel: &Cancel, verify: bool, reload_fn: Option<&Reloader>) -> Result<()> {
    let sock = state().join("ap.sock");
    let tunnel_up = {
        let ssh = ssh.clone();
        let sock = sock.clone();
        Arc::new(move || ssh.as_ref().is_some_and(|c| matches!(c.lock().unwrap().try_wait(), Ok(None))) && sock.exists())
    };
    let mut current: HashMap<String, String> = HashMap::new();
    let mut results: HashMap<String, Health> = HashMap::new();
    let mut jobs: HashMap<String, Receiver<Health>> = HashMap::new();
    let mut last: Option<Value> = None;
    let mut due: HashMap<String, Instant> = targets.iter().map(|(n, _)| (n.clone(), Instant::now())).collect();
    let mut deadline = Instant::now() + Duration::from_secs(15);
    let mut sig = policy_signature();
    while !state().join("stop").exists() {
        if plane.exited() {
            return Err(Error::runtime("supervisor stopped"));
        }
        let new_sig = policy_signature();
        if let (Some(reload), Some(_)) = (reload_fn, new_sig) {
            if new_sig != sig {
                sig = new_sig;
                match reload() {
                    Err(e) => event(&format!("reload skipped ({})", e.class())),
                    Ok((new_targets, new_data)) => {
                        targets = new_targets;
                        token = secret(&new_data);
                        write(&state().join("live.json"), &new_data)?;
                        plane.reload()?;
                        current.clear();
                        results.clear();
                        jobs.clear();
                        last = None;
                        due = targets.iter().map(|(n, _)| (n.clone(), Instant::now())).collect();
                        deadline = Instant::now() + Duration::from_secs(15);
                        event("reloaded policy");
                        continue;
                    }
                }
            }
        }
        if current.is_empty() {
            let mut fetched = HashMap::new();
            let mut failure = None;
            for (name, _) in &targets {
                match selector(&token, name, None) {
                    Ok(o) => { fetched.insert(name.clone(), o); }
                    Err(e) => { failure = Some(e); break; }
                }
            }
            if let Some(e) = failure {
                if !is_os_error(&e) || Instant::now() >= deadline {
                    return Err(e);
                }
                thread::sleep(Duration::from_millis(300));
                continue;
            }
            current = fetched;
            if verify {
                if let Ok(trace) = get(&targets, "trace") {
                    if let Err(e) = verify_tun(trace, &token) {
                        if state().join("stop").exists() {
                            return Ok(());
                        }
                        event(&format!("TUN check failed ({}), stopping TUN.", e.class()));
                        return Err(Error::TunCheckFailed);
                    }
                }
            }
            event(&format!("started ({})", mode()?.unwrap_or_else(|| "initializing".into())));
        }
        let fixed = pins()?;
        let now = Instant::now();
        for (name, target) in &targets {
            if let Some(rx) = jobs.get(name) {
                match rx.try_recv() {
                    Ok(r) => { results.insert(name.clone(), r); jobs.remove(name); }
                    Err(TryRecvError::Disconnected) => { jobs.remove(name); }
                    Err(TryRecvError::Empty) => {}
                }
            }
            if !jobs.contains_key(name) && now >= due[name] {
                let (t, tok, up, c) = (target.clone(), token.clone(), tunnel_up.clone(), cancel.clone());
                jobs.insert(name.clone(), pool.submit(move || check(&t, &tok, &*up, &c)));
                due.insert(name.clone(), now + Duration::from_secs(30));
            }
            let Some(result) = results.get(name) else { continue };
            let pin = fixed.get(name).and_then(Value::as_str);
            let (mut outlet, mut reason) = decision(target, result.as_deref(), pin)?;
            if outlet == "ap01" && !tunnel_up() {
                (outlet, reason) = ("direct".into(), "tunnel unavailable".into());
            }
            if current[name] != outlet {
                let previous = current[name].clone();
                current.insert(name.clone(), selector(&token, name, Some(&outlet))?);
                event(&format!("{name} {previous} -> {outlet} ({reason})"));
            }
        }
        if now >= deadline {
            for (name, _) in &targets {
                current.insert(name.clone(), selector(&token, name, None)?);
            }
            deadline = now + Duration::from_secs(10);
        }
        let mut snapshot = Map::new();
        for (name, _) in &targets {
            let healthy = match results.get(name) {
                None => json!("pending"),
                Some(None) => Value::Null,
                Some(Some(list)) => json!(list),
            };
            snapshot.insert(name.clone(), json!({"outlet": current[name], "healthy": healthy,
                                                 "pin": fixed.get(name).cloned().unwrap_or(Value::Null)}));
        }
        let snapshot = Value::Object(snapshot);
        if last.as_ref() != Some(&snapshot) {
            write(&state().join("status.json"), &snapshot)?;
            last = Some(snapshot);
        }
        thread::sleep(Duration::from_millis(500));
    }
    Ok(())
}

/// Signals request shutdown by touching generated/stop (installed once per process).
fn install_signal_handlers() -> Result<()> {
    static ONCE: OnceLock<()> = OnceLock::new();
    if ONCE.get().is_some() {
        return Ok(());
    }
    let mut signals = signal_hook::iterator::Signals::new([libc::SIGINT, libc::SIGTERM, libc::SIGHUP])?;
    let stop = state().join("stop");
    thread::spawn(move || {
        for _ in signals.forever() {
            let _ = touch(&stop);
        }
    });
    let _ = ONCE.set(());
    Ok(())
}

pub fn run(command: &[String], warp_port: Option<i64>, prepared: Option<(Targets, Value)>,
           iphone_proxy: Option<String>, reloader: Option<Reloader>) -> Result<()> {
    if command.is_empty() || unsafe { libc::geteuid() } == 0 {
        return Err(Error::value("provide a launcher and run the controller as your normal user"));
    }
    let was_prepared = prepared.is_some();
    let (targets, data) = match prepared {
        Some(p) => p,
        None => build(warp_port, iphone_proxy.as_deref())?,
    };
    let reload_fn: Option<Reloader> = match reloader {
        Some(r) => Some(r),
        None if was_prepared => None,
        None => Some(Box::new(move || build(warp_port, iphone_proxy.as_deref()))),
    };
    let (stop, path, marker) = (state().join("stop"), state().join("live.json"), state().join("unclean"));
    let _owner = locked("owner")?;
    if marker.exists() {
        return Err(Error::runtime("previous shutdown unverified"));
    }
    let _ = fs::remove_file(&stop);
    let _ = fs::remove_file(state().join("status.json"));
    install_signal_handlers()?;
    write(&path, &data)?;
    let result = (|| -> Result<()> {
        touch(&marker)?;
        let cancel = Cancel::default();
        let pool = Pool::new(8);
        let ssh = if targets.iter().any(|(_, t)| t.outlets.iter().any(|o| o == "ap01")) {
            Some(Arc::new(Mutex::new(tunnel()?)))
        } else {
            None
        };
        let close_ssh = |ssh: &Option<Arc<Mutex<Child>>>| if let Some(s) = ssh { stop_tunnel(&mut s.lock().unwrap()) };
        let mut plane = match Plane::start(command, &path) {
            Ok(p) => p,
            Err(e) => { close_ssh(&ssh); return Err(e); }
        };
        let verify = was_prepared && data["inbounds"].as_array().is_some_and(|a| a.iter().any(|i| i["type"] == "tun"));
        let outcome = monitor(targets.clone(), secret(&data), &mut plane, ssh.clone(), &pool, &cancel, verify,
                              reload_fn.as_ref());
        cancel.set();
        // Close in reverse order of creation: supervisor, then SSH, then the pool (dropped).
        let closed = plane.close();
        close_ssh(&ssh);
        drop(pool);
        closed?;
        let _ = fs::remove_file(&marker);
        outcome
    })();
    let _ = fs::remove_file(&path);
    event("controller stopped");
    result
}

/// Run an isolated selector without a TUN, system proxy, user pins or SSH.
pub fn test_links(iphone_proxy: Option<&str>) -> Result<bool> {
    if running() {
        return Err(Error::runtime("stop netsw first"));
    }
    let device = if iphone_proxy.is_some() { None } else { Some(iphone_device()?) };
    let target = Target::new("www.cloudflare.com", 443, &["direct", "iphone"]);
    let address = resolve(&target)?.ok_or_else(|| Error::runtime("no public address for trace"))?;
    let targets: Targets = vec![("trace".into(), target)];
    let mut data = config(&targets, &[], &ConfigOptions { profile: None, warp_port: None,
        iphone: device.as_deref(), iphone_proxy, token: None })?;
    let token = secret(&data);
    // Only a loopback test client may reach the single public HTTPS endpoint.
    data["inbounds"].as_array_mut().unwrap().retain(|i| i["tag"] == "probe-direct");
    let cidr = format!("{address}{}", if address.contains(':') { "/128" } else { "/32" });
    data["route"]["rules"] = json!([
        {"action": "route", "inbound": "probe-direct", "outbound": "dest-trace", "ip_cidr": [cidr], "port": 443},
        {"action": "reject"},
    ]);
    let mut child = Command::new("sing-box").args(["run", "-c", "stdin"])
        .stdin(Stdio::piped()).stdout(Stdio::null()).stderr(Stdio::null()).spawn()?;
    let outcome = (|| -> Result<bool> {
        {
            let mut stdin = child.stdin.take().unwrap();
            stdin.write_all(pyjson::dumps(&data).as_bytes())?;
        }
        let mut ready = false;
        for _ in 0..50 {
            if child.try_wait()?.is_some() {
                return Err(Error::runtime("test listener unavailable"));
            }
            match selector(&token, "trace", None) {
                Ok(_) => { ready = true; break; }
                Err(e) if is_os_error(&e) => thread::sleep(Duration::from_millis(100)),
                Err(e) => return Err(e),
            }
        }
        if !ready {
            return Err(Error::Py("TimeoutError", "controller not ready".into()));
        }
        match &device {
            None => println!("iPhone proxy"),
            Some(d) => println!("iPhone USB: {d}"),
        }
        let mut exits = Vec::new();
        for outlet in ["direct", "iphone", "direct"] {
            selector(&token, "trace", Some(outlet))?;
            if selector(&token, "trace", None)? != outlet {
                return Err(Error::runtime("selector mismatch"));
            }
            exits.push(trace_address(&address, Some(&token))?);
            println!("{outlet}: HTTPS 200");
        }
        if exits[0] != exits[2] || exits[0] == exits[1] {
            println!("Distinct and stable public exits could not be verified.");
            return Ok(false);
        }
        println!("Verified two distinct exits and return to direct.");
        Ok(true)
    })();
    if let Ok(None) = child.try_wait() {
        unsafe { libc::kill(child.id() as i32, libc::SIGTERM) };
        let started = Instant::now();
        while started.elapsed() < Duration::from_secs(5) && matches!(child.try_wait(), Ok(None)) {
            thread::sleep(Duration::from_millis(50));
        }
        if matches!(child.try_wait(), Ok(None)) {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
    outcome
}

/// `netsw check DEST` in local mode.
pub fn check_dest(dest: &str) -> Result<String> {
    if mode()?.as_deref() != Some("local") {
        return Err(Error::exit("check requires local mode"));
    }
    let p = policy::load(root())?;
    let target = get(&p.targets, dest)?;
    let live: Value = serde_json::from_str(&fs::read_to_string(state().join("live.json"))?)?;
    let token = secret(&live);
    let outlet = selector(&token, dest, None)?;
    let status = health::check_application(target, &token)?;
    Ok(format!("{} via {outlet}: HTTPS {status}", target.host()))
}
