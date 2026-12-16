//! Root-side data plane for installed (pkg) setups: `sudo -n /Library/PrivilegedHelperTools/mac-sdn/netsw plane
//! <user>/generated/live.json`. Same stdin protocol as tun.sh (`reload`, `stop`, EOF), but it never runs a
//! user-writable program or config: sing-box is the root-owned copy next to this binary, and each config is read
//! through a no-follow descriptor owned by the invoking user, checked against an allowlist (no file paths, log
//! output, rule sets, external UI or non-loopback listeners), and copied to a root-only directory before use.
//! The installer's sudoers rule allows exactly this subcommand without a password.
use std::fs::{self, OpenOptions};
use std::io::{BufRead, Read, Write};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc};
use std::thread;
use std::time::Duration;

use serde_json::Value;

use crate::error::{Error, Result};

pub const HELPER_DIR: &str = "/Library/PrivilegedHelperTools/mac-sdn";
const RUN_DIR: &str = "/var/run/mac-sdn";
const MAX_CONFIG: u64 = 4 << 20;

/// Every object key netsw's generated configs use. Anything else is refused.
const KEYS: &[&str] = &[
    "action", "address", "allowed_ips", "auto_detect_interface", "auto_route", "bind_interface", "clash_api",
    "default", "disabled", "dns", "dns_mode", "domain", "domain_regex", "domain_resolver", "domain_suffix",
    "endpoints", "experimental", "external_controller", "final", "inbound", "inbounds", "interrupt_exist_connections",
    "ip_cidr", "ip_is_private", "listen", "listen_port", "log", "mtu", "network", "outbound", "outbounds",
    "override_address", "password", "peers", "port", "predefined", "private_key", "public_key", "reserved", "route",
    "route_exclude_address", "rules", "secret", "server", "server_port", "servers", "sniffer", "stack", "system",
    "tag", "timeout", "type", "username", "users", "version",
];
const INBOUNDS: &[&str] = &["tun", "http", "mixed", "socks"];
const OUTBOUNDS: &[&str] = &["direct", "http", "socks", "selector", "block", "wireguard"];

/// Why a config may not run as root, or None.
pub fn config_problem(v: &Value) -> Option<String> {
    fn keys(v: &Value, at: &str) -> Option<String> {
        match v {
            Value::Object(m) => {
                for (k, x) in m {
                    // dns.servers[].predefined maps hostnames to addresses; its keys are names, not options.
                    if at == "predefined" {
                        if !x.is_array() && !x.is_string() { return Some("predefined must map names to addresses".into()); }
                        continue;
                    }
                    if !KEYS.contains(&k.as_str()) { return Some(format!("option {k:?} is not allowed")); }
                    if let Some(p) = keys(x, k) { return Some(p); }
                }
                None
            }
            Value::Array(a) => a.iter().find_map(|x| keys(x, at)),
            _ => None,
        }
    }
    let top = v.as_object()?;
    if let Some(p) = keys(v, "") { return Some(p); }
    if top.get("log") != Some(&serde_json::json!({"disabled": true})) {
        return Some("log must be {\"disabled\": true}".into());
    }
    for i in top.get("inbounds").and_then(Value::as_array).into_iter().flatten() {
        let t = i["type"].as_str().unwrap_or("");
        if !INBOUNDS.contains(&t) { return Some(format!("inbound type {t:?} is not allowed")); }
        if t != "tun" && !matches!(i["listen"].as_str(), Some("127.0.0.1" | "::1")) {
            return Some(format!("inbound {} must listen on loopback", i["tag"]));
        }
    }
    for o in ["outbounds", "endpoints"].iter().flat_map(|k| top.get(*k).and_then(Value::as_array).into_iter().flatten()) {
        let t = o["type"].as_str().unwrap_or("");
        if !OUTBOUNDS.contains(&t) { return Some(format!("outbound type {t:?} is not allowed")); }
    }
    let api = &v["experimental"]["clash_api"]["external_controller"];
    if !api.is_null() && !api.as_str().is_some_and(|a| a.starts_with("127.0.0.1:")) {
        return Some("clash_api must listen on 127.0.0.1".into());
    }
    None
}

/// Read the invoking user's live.json safely: no symlinks, owned by `uid`, in a private generated/ directory.
fn read_user_config(path: &Path, uid: u32) -> Result<Vec<u8>> {
    let bad = |m: &str| Error::exit(format!("plane: {m}"));
    if !path.is_absolute() || path.file_name().and_then(|n| n.to_str()) != Some("live.json") {
        return Err(bad("config must be an absolute path to generated/live.json"));
    }
    let dir = path.parent().ok_or_else(|| bad("no parent"))?;
    if dir.file_name().and_then(|n| n.to_str()) != Some("generated") {
        return Err(bad("config must be in a generated/ directory"));
    }
    let dmeta = fs::symlink_metadata(dir)?;
    if !dmeta.is_dir() || dmeta.uid() != uid || dmeta.mode() & 0o077 != 0 {
        return Err(bad("generated/ must be a private directory owned by the invoking user"));
    }
    let mut file = OpenOptions::new().read(true).custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK).open(path)?;
    let meta = file.metadata()?;
    if !meta.is_file() || meta.uid() != uid || meta.mode() & 0o022 != 0 || meta.len() > MAX_CONFIG {
        return Err(bad("live.json must be a regular file owned by the invoking user"));
    }
    let mut bytes = Vec::new();
    Read::by_ref(&mut file).take(MAX_CONFIG + 1).read_to_end(&mut bytes)?;
    Ok(bytes)
}

fn stage(path: &Path, uid: u32) -> Result<PathBuf> {
    let bytes = read_user_config(path, uid)?;
    let value: Value = serde_json::from_slice(&bytes)?;
    if let Some(p) = config_problem(&value) {
        return Err(Error::exit(format!("plane: config refused: {p}")));
    }
    let run = Path::new(RUN_DIR);
    if !run.exists() { fs::create_dir(run)?; }
    fs::set_permissions(run, fs::Permissions::from_mode(0o700))?;
    let staged = run.join("live.json");
    let tmp = run.join("live.json.tmp");
    let _ = fs::remove_file(&tmp);
    let mut f = OpenOptions::new().write(true).create_new(true).mode(0o600).open(&tmp)?;
    f.write_all(&bytes)?;
    drop(f);
    fs::rename(&tmp, &staged)?;
    Ok(staged)
}

fn start(sing_box: &Path, staged: &Path) -> Result<Child> {
    Ok(Command::new(sing_box).args(["run", "-c"]).arg(staged).arg("-D").arg(RUN_DIR)
        .env_clear().env("PATH", "/usr/bin:/bin:/usr/sbin:/sbin").env("HOME", RUN_DIR)
        .stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).spawn()?)
}

/// Like tun.sh's stop(): TERM for up to 2 s, then KILL.
fn stop(child: &mut Option<Child>) {
    if let Some(mut c) = child.take() {
        let pid = c.id() as i32;
        for _ in 0..20 {
            unsafe { libc::kill(pid, libc::SIGTERM) };
            if matches!(c.try_wait(), Ok(Some(_))) { return; }
            thread::sleep(Duration::from_millis(100));
        }
        let _ = c.kill();
        let _ = c.wait();
    }
}

pub fn run(config: &Path) -> Result<()> {
    if unsafe { libc::geteuid() } != 0 {
        return Err(Error::exit("plane: must run as root through the installed sudoers rule"));
    }
    let uid: u32 = std::env::var("SUDO_UID").ok().and_then(|u| u.parse().ok()).filter(|u| *u != 0)
        .ok_or_else(|| Error::exit("plane: run it through sudo as the netsw user"))?;
    let exe = std::env::current_exe()?;
    let sing_box = exe.parent().unwrap_or(Path::new(HELPER_DIR)).join("sing-box");
    for p in [&exe, &sing_box] {
        let m = fs::metadata(p)?;
        if m.uid() != 0 || m.mode() & 0o022 != 0 {
            return Err(Error::exit(format!("plane: {} must be root-owned and not writable by others", p.display())));
        }
    }
    let staged = stage(config, uid)?;

    let signalled = Arc::new(AtomicBool::new(false));
    for sig in [signal_hook::consts::SIGINT, signal_hook::consts::SIGTERM, signal_hook::consts::SIGHUP] {
        signal_hook::flag::register(sig, signalled.clone())?;
    }
    let (tx, rx) = mpsc::channel::<Option<String>>();
    thread::spawn(move || {
        for line in std::io::stdin().lock().lines() {
            match line { Ok(l) => { if tx.send(Some(l)).is_err() { return; } } Err(_) => break }
        }
        let _ = tx.send(None);
    });

    let mut child = Some(start(&sing_box, &staged)?);
    let code = loop {
        if signalled.load(Ordering::SeqCst) { break 1; }
        match rx.recv_timeout(Duration::from_millis(100)) {
            Ok(Some(cmd)) if cmd == "reload" => {
                stop(&mut child);
                // A refused config stops the plane (like tun.sh failing to start sing-box): the controller sees it.
                match stage(config, uid).and_then(|s| start(&sing_box, &s)) {
                    Ok(c) => child = Some(c),
                    Err(e) => { eprintln!("{e:?}"); break 1; }
                }
            }
            Ok(Some(cmd)) if cmd == "stop" => break 0,
            Ok(Some(_)) => {}
            Ok(None) | Err(mpsc::RecvTimeoutError::Disconnected) => break 0,
            Err(mpsc::RecvTimeoutError::Timeout) => {}
        }
    };
    stop(&mut child);
    let _ = fs::remove_file(&staged);
    if code == 0 { Ok(()) } else { Err(Error::Exit(String::new())) }
}

/// The installed helper, if this user may run it without a password.
pub fn installed_helper() -> Option<String> {
    let helper = format!("{HELPER_DIR}/netsw");
    let m = fs::metadata(&helper).ok()?;
    if m.uid() != 0 || m.mode() & 0o022 != 0 {
        return None;
    }
    let ok = Command::new("/usr/bin/sudo").args(["-n", "-l", &helper, "plane", "/x/generated/live.json"])
        .stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).status().ok()?.success();
    ok.then_some(helper)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn all_generated_configs_pass() {
        let path = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/golden/config.json");
        let cases: Value = serde_json::from_str(&fs::read_to_string(path).unwrap()).unwrap();
        let mut n = 0;
        for (name, case) in cases.as_object().unwrap() {
            if let Some(text) = case["result"].as_str() {
                let v: Value = serde_json::from_str(text).unwrap();
                assert_eq!(config_problem(&v), None, "{name}");
                n += 1;
            }
        }
        assert!(n >= 10);
    }

    #[test]
    fn dangerous_options_are_refused() {
        let base = json!({"log": {"disabled": true}, "inbounds": [{"type": "tun", "tag": "tun"}],
                          "outbounds": [{"type": "direct", "tag": "direct"}], "route": {"final": "direct"}});
        assert_eq!(config_problem(&base), None);
        let bad = [
            json!({"log": {"output": "/etc/sudoers"}}),
            json!({"log": {"disabled": false}}),
            json!({"experimental": {"cache_file": {"enabled": true, "path": "/etc/x"}}}),
            json!({"experimental": {"clash_api": {"external_controller": "0.0.0.0:9090"}}}),
            json!({"experimental": {"clash_api": {"external_ui": "/etc"}}}),
            json!({"route": {"rule_set": [{"type": "local", "path": "/etc/master.passwd"}]}}),
            json!({"inbounds": [{"type": "http", "tag": "p", "listen": "0.0.0.0", "listen_port": 1}]}),
            json!({"inbounds": [{"type": "redirect", "tag": "p", "listen": "127.0.0.1"}]}),
            json!({"outbounds": [{"type": "tor", "tag": "t"}]}),
        ];
        for b in bad {
            let mut v = base.clone();
            for (k, x) in b.as_object().unwrap() { v[k] = x.clone(); }
            assert!(config_problem(&v).is_some(), "{b}");
        }
    }

    #[test]
    fn user_config_must_be_private_and_owned() {
        let uid = unsafe { libc::getuid() };
        let root = std::env::temp_dir().join(format!("netsw-plane-{}", std::process::id()));
        let gen = root.join("generated");
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&gen).unwrap();
        fs::set_permissions(&gen, fs::Permissions::from_mode(0o700)).unwrap();
        let live = gen.join("live.json");
        fs::write(&live, "{}").unwrap();
        fs::set_permissions(&live, fs::Permissions::from_mode(0o600)).unwrap();
        assert!(read_user_config(&live, uid).is_ok());
        assert!(read_user_config(&live, uid + 1).is_err());
        assert!(read_user_config(&root.join("live.json"), uid).is_err());
        fs::set_permissions(&gen, fs::Permissions::from_mode(0o755)).unwrap();
        assert!(read_user_config(&live, uid).is_err());
        fs::set_permissions(&gen, fs::Permissions::from_mode(0o700)).unwrap();
        fs::remove_file(&live).unwrap();
        std::os::unix::fs::symlink("/etc/hosts", &live).unwrap();
        assert!(read_user_config(&live, uid).is_err());
        fs::remove_dir_all(&root).unwrap();
    }
}

#[cfg(test)]
mod live_check {
    /// Opt-in: NETSW_LIVE_CONFIG=<root>/generated/live.json cargo test live_config -- --nocapture (read-only).
    #[test]
    fn live_config() {
        let Ok(path) = std::env::var("NETSW_LIVE_CONFIG") else { return };
        let v: serde_json::Value = serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
        assert_eq!(super::config_problem(&v), None);
        println!("live config accepted");
    }
}
