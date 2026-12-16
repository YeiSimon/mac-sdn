//! Operator-only dual-link startup (port of startup.py). The controller stays unprivileged.
use std::fs::{self, OpenOptions};
use std::io::{BufRead, IsTerminal, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Duration;

use regex::Regex;
use serde_json::Value;
use serde_yaml::Value as Yaml;

use crate::controller::{self, event, mode, phone_targets, pins, root, run, run_capture, running, state};
use crate::dataplane::{config, local_listener, ConfigOptions};
use crate::error::{Error, Result};
use crate::policy::{self, get, parse, Targets};
use crate::pyjson;

fn dual_policy() -> Result<(Targets, Vec<String>)> {
    let local = root().join("rules.local.yaml");
    let p = if local.exists() {
        let p = policy::load(root())?;
        if !p.reviewed {
            return Err(Error::exit("Review intranet suffixes in rules.local.yaml before startup."));
        }
        p
    } else {
        parse(&fs::read_to_string(root().join("rules.dual.yaml"))?)?
    };
    let bad = || Error::exit("netsw up requires the dual profile. Use netsw run for custom profiles.");
    let trace = get(&p.targets, "trace").map_err(|_| bad())?;
    if trace.host() != "www.cloudflare.com" || trace.port != 443 || trace.pattern.is_some()
        || trace.outlets != ["direct", "iphone"]
        || p.targets.iter().any(|(_, t)| t.host.as_deref().unwrap_or("").is_empty() || t.network.is_some()
            || t.outlets.iter().any(|o| o != "direct" && o != "iphone")) {
        return Err(bad());
    }
    Ok((p.targets, p.suffixes))
}

fn which(name: &str) -> Option<PathBuf> {
    std::env::var_os("PATH")?.to_str()?.split(':').map(|d| Path::new(d).join(name)).find(|p| {
        fs::metadata(p).map(|m| m.is_file() && std::os::unix::fs::PermissionsExt::mode(&m.permissions()) & 0o111 != 0)
            .unwrap_or(false)
    })
}

fn output(program: &str, args: &[&str]) -> Result<(i32, String)> {
    let (code, out) = run_capture(program, args, Duration::from_secs(5), None, false)?;
    Ok((code.unwrap_or(-1), String::from_utf8_lossy(&out).into_owned()))
}

pub struct Prepared {
    binary: String,
    targets: Targets,
    suffixes: Vec<String>,
    phone: Option<String>,
}

fn prepare(iphone_proxy: Option<&str>) -> Result<Prepared> {
    if mode()?.as_deref() != Some("local") && (running() || state().join("unclean").exists()) {
        return Err(Error::exit("Check ./netsw status before starting another TUN."));
    }
    // Installed (pkg) setups also ship a root-owned sing-box next to the helper; use it if PATH has none.
    let bundled = Path::new(crate::plane::HELPER_DIR).join("sing-box");
    let binary = which("sing-box").or_else(|| bundled.exists().then_some(bundled))
        .ok_or_else(|| Error::exit("sing-box is missing from PATH."))?;
    let binary = binary.canonicalize()?.to_string_lossy().into_owned();
    let (targets, suffixes) = dual_policy()?;
    let phone = if iphone_proxy.is_some() { None } else { Some(controller::iphone_device()?) };
    let (code, ports) = output("/usr/sbin/networksetup", &["-listallhardwareports"])?;
    if code != 0 {
        return Err(Error::Py("CalledProcessError", "networksetup".into()));
    }
    let wifi = controller::hardware_port(&ports, "Wi-Fi").into_iter().next();
    let wifi = match wifi {
        Some(w) if Some(&w) != phone.as_ref() => w,
        _ => return Err(Error::exit("Cannot identify separate Wi-Fi and iPhone USB interfaces.")),
    };
    let mut devs = vec![wifi.clone()];
    if let Some(p) = &phone { devs.push(p.clone()); }
    for dev in &devs {
        let (code, out) = output("/sbin/route", &["-n", "get", "-ifscope", dev, "default"])?;
        let re = Regex::new(&format!(r"(?m)interface: {}\s*$", regex::escape(dev))).unwrap();
        if code != 0 || !re.is_match(&out) {
            return Err(Error::exit(format!("No scoped route on {dev}. Check Wi-Fi and iPhone USB.")));
        }
    }
    let (code, default) = output("/sbin/route", &["-n", "get", "default"])?;
    if code != 0 {
        return Err(Error::Py("CalledProcessError", "route".into()));
    }
    if !Regex::new(&format!(r"(?m)interface: {}\s*$", regex::escape(&wifi))).unwrap().is_match(&default) {
        return Err(Error::exit("Make Wi-Fi the default network before starting dual mode."));
    }
    match &phone {
        None => println!("Wi-Fi {wifi} (default) + iPhone proxy"),
        Some(p) => println!("Wi-Fi {wifi} (default) + iPhone USB {p}"),
    }
    println!("TCP destinations: {}", targets.iter().map(|(_, t)| t.host()).collect::<Vec<_>>().join(", "));
    for (name, outlet) in pins()? {
        if let Ok(t) = get(&targets, &name) {
            if !t.outlets.iter().any(|o| Some(o.as_str()) == outlet.as_str()) {
                return Err(Error::exit(format!("Remove incompatible pin first: ./netsw unpin {name}")));
            }
        }
    }
    Ok(Prepared { binary, targets, suffixes, phone })
}

fn validate(binary: &str, targets: &Targets, suffixes: &[String], phone: Option<&str>, local: bool,
            iphone_proxy: Option<&str>) -> Result<Value> {
    let mut data = config(targets, suffixes, &ConfigOptions { profile: None, warp_port: None, iphone: phone,
                                                              iphone_proxy, token: None })?;
    if local {
        local_listener(&mut data);
    } else {
        // Keep dual-mode TCP termination in sing-box rather than extra translated flows in the macOS stack.
        if let Some(tun) = data["inbounds"].as_array_mut().unwrap().iter_mut().find(|i| i["type"] == "tun") {
            tun["stack"] = Value::from("gvisor");
        }
    }
    let input = pyjson::dumps(&data);
    let (code, _) = run_capture(binary, &["check", "-c", "stdin"], Duration::from_secs(15), Some(input.as_bytes()), false)?;
    if code != Some(0) {
        return Err(Error::exit("sing-box rejected the configuration."));
    }
    Ok(data)
}

fn dual_build(binary: &str, phone: Option<&str>, local: bool, iphone_proxy: Option<&str>) -> Result<(Targets, Value)> {
    let (mut targets, suffixes) = dual_policy()?;
    if let Some(p) = phone {
        targets = phone_targets(&targets, p)?;
    }
    let data = validate(binary, &targets, &suffixes, phone, local, iphone_proxy)?;
    Ok((targets, data))
}

fn tun_sh(binary: &str) -> Vec<String> {
    vec!["/bin/sh".into(), root().join("tun.sh").to_string_lossy().into_owned(), binary.into()]
}

fn reloader(binary: String, phone: Option<String>, local: bool, proxy: Option<String>)
    -> Box<dyn Fn() -> Result<(Targets, Value)>> {
    Box::new(move || dual_build(&binary, phone.as_deref(), local, proxy.as_deref()))
}

pub fn local(iphone_proxy: Option<String>) -> Result<()> {
    if running() || !root().join("rules.local.yaml").exists() {
        return Err(Error::exit("Local mode requires reviewed local rules and an idle controller."));
    }
    let p = prepare(iphone_proxy.as_deref())?;
    let targets = match &p.phone { Some(d) => phone_targets(&p.targets, d)?, None => p.targets.clone() };
    let data = validate(&p.binary, &targets, &p.suffixes, p.phone.as_deref(), true, iphone_proxy.as_deref())?;
    run(&tun_sh(&p.binary), None, Some((targets, data)), None,
        Some(reloader(p.binary.clone(), p.phone.clone(), true, iphone_proxy)))
}

pub fn up(check_only: bool, iphone_proxy: Option<String>) -> Result<()> {
    if unsafe { libc::geteuid() } == 0 {
        return Err(Error::exit("Run ./netsw up as your normal user."));
    }
    let proxy = iphone_proxy.as_deref();
    let p = prepare(proxy)?;
    let original = p.targets.clone();
    let targets = match &p.phone { Some(d) => phone_targets(&p.targets, d)?, None => p.targets.clone() };
    let mut data = validate(&p.binary, &targets, &p.suffixes, p.phone.as_deref(), false, proxy)?;
    let mut suffixes = p.suffixes.clone();
    if check_only {
        println!("Preflight OK. No TUN started.");
        return Ok(());
    }
    // With the installed helper (MacSDN pkg) no password or terminal is needed; otherwise sudo asks in a TTY.
    let helper = crate::plane::installed_helper();
    let interactive = std::io::stdin().is_terminal();
    if helper.is_none() && !interactive {
        return Err(Error::exit("Start ./netsw up from an interactive terminal."));
    }
    let local_rules = root().join("rules.local.yaml");
    if !local_rules.exists() && !interactive {
        return Err(Error::exit("Set the intranet suffixes first (MacSDN: Rules), or run ./netsw up in a terminal."));
    }
    if !local_rules.exists() {
        print!("只填必須直連的內網網域，勿填要用手機的網站（逗號分隔，沒有請按 Enter）：");
        std::io::stdout().flush()?;
        let mut answer = String::new();
        if std::io::stdin().lock().read_line(&mut answer)? == 0 {
            return Err(Error::Py("EOFError", "EOF when reading a line".into()));
        }
        let answer = answer.trim();
        let mut values: Yaml = serde_yaml::from_str(&fs::read_to_string(root().join("rules.dual.yaml"))?)?;
        let list: Vec<Yaml> = if answer.is_empty() {
            vec![]
        } else {
            answer.replace('，', ",").split(',').map(|s| Yaml::String(s.trim().to_string())).collect()
        };
        let map = values.as_mapping_mut().ok_or_else(|| Error::value("rules.dual.yaml"))?;
        map.insert(Yaml::String("intranet".into()), Yaml::Sequence(list));
        map.insert(Yaml::String("intranet_reviewed".into()), Yaml::Bool(true));
        let source = serde_yaml::to_string(&values)?;
        let reviewed = parse(&source)?;
        if reviewed.targets != original {
            return Err(Error::exit("Dual profile changed during setup. Retry."));
        }
        suffixes = reviewed.suffixes;
        data = validate(&p.binary, &targets, &suffixes, p.phone.as_deref(), false, proxy)?;
        let mut f = OpenOptions::new().write(true).create_new(true).mode(0o600).open(&local_rules)?;
        f.write_all(source.as_bytes())?;
    }
    println!("Starting TUN. Leave this window open. Ctrl-C or ./netsw off stops it.");
    std::io::stdout().flush()?;
    if helper.is_none() {
        // Only the operator runs this command, in their own terminal. No password handling here.
        let status = Command::new("/usr/bin/sudo").arg("-v").status()?;
        if !status.success() {
            return Err(Error::Py("CalledProcessError", "sudo -v".into()));
        }
    }
    let restore_local = mode()?.as_deref() == Some("local");
    if restore_local {
        controller::off()?;
    }
    let cmd: Vec<String> = match &helper {
        Some(h) => vec!["/usr/bin/sudo".into(), "-n".into(), h.clone(), "plane".into()],
        None => ["/usr/bin/sudo", "-n", "/bin/sh"].iter().map(|s| s.to_string())
            .chain([root().join("tun.sh").to_string_lossy().into_owned(), p.binary.clone()]).collect(),
    };
    match run(&cmd, None, Some((targets.clone(), data)), None,
              Some(reloader(p.binary.clone(), p.phone.clone(), false, iphone_proxy.clone()))) {
        Err(Error::TunCheckFailed) => {
            if !restore_local || state().join("stop").exists() {
                return Err(Error::exit("TUN verification failed. See ./netsw log."));
            }
            event("Restoring local mode only. TUN is off.");
            let fallback = validate(&p.binary, &targets, &suffixes, p.phone.as_deref(), true, proxy)?;
            run(&tun_sh(&p.binary), None, Some((targets, fallback)), None,
                Some(reloader(p.binary.clone(), p.phone.clone(), true, iphone_proxy)))
        }
        other => other,
    }
}
