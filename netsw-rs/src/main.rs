//! Operator interface (port of the Python `netsw`). Never echo raw errors that may contain credentials.
mod controller;
mod dataplane;
mod error;
mod health;
mod net;
mod policy;
mod plane;
mod pyjson;
mod rules;
mod startup;
#[cfg(test)]
mod golden_tests;

use std::fs;
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::process::ExitCode;

use clap::{Parser, Subcommand};

use crate::controller::{root, state};
use crate::error::{Error, Result};

#[derive(Parser)]
#[command(name = "netsw", disable_version_flag = true)]
struct Cli {
    /// simulate from direct, offline
    #[arg(long = "dry-run")]
    dry_run: bool,
    #[arg(long = "fail", value_name = "DEST:OUTLET")]
    fail: Vec<String>,
    #[command(subcommand)]
    action: Option<Action>,
}

#[derive(Subcommand)]
enum Action {
    /// start Wi-Fi + iPhone TUN in this terminal
    Up {
        /// only check routes and config
        #[arg(long)]
        check: bool,
        /// use a wireless iPhone SOCKS5 or HTTP CONNECT proxy URL
        #[arg(long = "iphone-proxy", value_name = "URL", env = "NETSW_IPHONE_PROXY")]
        iphone_proxy: Option<String>,
    },
    /// run sing-box locally without system routing
    Local {
        #[arg(long = "iphone-proxy", value_name = "URL", env = "NETSW_IPHONE_PROXY")]
        iphone_proxy: Option<String>,
    },
    /// test the current local HTTPS route
    Check { dest: String },
    /// check direct and iPhone via Cloudflare without TUN
    TestLinks {
        #[arg(long = "iphone-proxy", value_name = "URL", env = "NETSW_IPHONE_PROXY")]
        iphone_proxy: Option<String>,
    },
    Status,
    Log,
    Off,
    Pin { dest: String, outlet: String },
    Unpin { dest: String },
    /// add or update a destination in rules.local.yaml
    Add {
        dest: String,
        host: String,
        #[arg(long, default_value_t = 443)]
        port: i64,
        #[arg(long, default_value = "direct,iphone")]
        outlets: String,
    },
    /// remove a destination from rules.local.yaml
    Remove { dest: String },
    /// print the rules as JSON (Rust netsw only)
    Rules,
    /// create (--new) or update one destination in rules.local.yaml (Rust netsw only)
    Edit {
        dest: String,
        #[arg(long = "new")]
        create: bool,
        #[arg(long)]
        host: Option<String>,
        #[arg(long)]
        port: Option<i64>,
        #[arg(long)]
        outlets: Option<String>,
        /// probe host for a wildcard; empty removes it
        #[arg(long)]
        probe: Option<String>,
        #[arg(long)]
        rename: Option<String>,
    },
    /// root data plane for installed setups (run by `up` through sudo; not for direct use)
    #[command(hide = true)]
    Plane { config: std::path::PathBuf },
    /// replace the intranet suffixes (comma or space separated; none clears them) (Rust netsw only)
    Intranet { suffixes: Vec<String> },
    Generate {
        /// use the WARP app's SOCKS5 listener on 127.0.0.1
        #[arg(long = "warp-proxy-port", value_name = "PORT")]
        warp_proxy_port: Option<i64>,
        #[arg(long = "iphone-proxy", value_name = "URL", env = "NETSW_IPHONE_PROXY")]
        iphone_proxy: Option<String>,
    },
    Run {
        #[arg(long = "warp-proxy-port", value_name = "PORT")]
        warp_proxy_port: Option<i64>,
        #[arg(long = "iphone-proxy", value_name = "URL", env = "NETSW_IPHONE_PROXY")]
        iphone_proxy: Option<String>,
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        launcher: Vec<String>,
    },
}

fn usage_error(msg: &str) -> ExitCode {
    eprintln!("usage: netsw [-h] [--dry-run] [--fail DEST:OUTLET]");
    eprintln!("             {{up,local,check,test-links,status,log,off,pin,unpin,add,remove,rules,edit,intranet,generate,run}} ...");
    eprintln!("netsw: error: {msg}");
    ExitCode::from(2)
}

fn private_state() -> Result<()> {
    unsafe { libc::umask(0o077) };
    let dir = state();
    if !dir.exists() {
        fs::create_dir(&dir)?;
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o700))?;
    }
    let meta = fs::symlink_metadata(&dir)?;
    if meta.file_type().is_symlink() || meta.mode() & 0o077 != 0 || meta.uid() != unsafe { libc::getuid() } {
        return Err(Error::exit("generated/ must be a private directory owned by you (0700)"));
    }
    Ok(())
}

fn dispatch(action: Action) -> Result<()> {
    private_state()?;
    match action {
        Action::Local { iphone_proxy } => startup::local(iphone_proxy),
        Action::Check { dest } => {
            println!("{}", controller::check_dest(&dest)?);
            Ok(())
        }
        Action::Up { check, iphone_proxy } => startup::up(check, iphone_proxy),
        Action::Off => controller::off(),
        Action::Log => {
            let path = state().join("switch.log");
            if path.exists() {
                print!("{}", fs::read_to_string(path)?);
            }
            Ok(())
        }
        Action::Status => {
            let active = controller::running();
            if active {
                println!("running ({})", controller::mode()?.unwrap_or_else(|| "starting".into()));
            } else if state().join("unclean").exists() {
                println!("shutdown unverified");
            } else {
                println!("off");
            }
            let path = state().join("status.json");
            if active && path.exists() {
                println!("{}", fs::read_to_string(path)?);
            }
            println!("saved pins {}", pyjson::py_dict_repr(&controller::pins()?));
            Ok(())
        }
        Action::Pin { dest, outlet } => controller::pin(&dest, Some(&outlet)),
        Action::Unpin { dest } => controller::pin(&dest, None),
        Action::Add { dest, host, port, outlets } => {
            let outlets: Vec<String> = outlets.split(',').map(str::trim).filter(|o| !o.is_empty()).map(String::from).collect();
            let port = u16::try_from(port).map_err(|_| Error::value("invalid port"))?;
            policy::add_destination(&root().join("rules.local.yaml"), &dest, &host, port, &outlets)?;
            println!("added {dest} ({host}:{port})");
            Ok(())
        }
        Action::Remove { dest } => {
            policy::remove_destination(&root().join("rules.local.yaml"), &dest)?;
            println!("removed {dest}");
            Ok(())
        }
        Action::Rules => {
            println!("{}", pyjson::dumps(&rules::rules_json(root())?));
            Ok(())
        }
        Action::Edit { dest, create, host, port, outlets, probe, rename } => {
            let port = port.map(|p| u16::try_from(p).ok().filter(|p| *p > 0).ok_or_else(|| Error::exit("Port must be 1-65535.")))
                .transpose()?;
            let outlets = outlets.map(|o| o.split(',').map(str::trim).filter(|o| !o.is_empty()).map(String::from).collect());
            rules::edit(root(), &rules::Edit { dest: dest.clone(), create, host, port, outlets, probe, rename: rename.clone() })?;
            println!("{} {}", if create { "added" } else { "updated" }, rename.unwrap_or(dest));
            Ok(())
        }
        Action::Intranet { suffixes } => {
            rules::set_intranet(root(), &suffixes)?;
            println!("intranet suffixes saved");
            Ok(())
        }
        Action::Generate { warp_proxy_port, iphone_proxy } => {
            let (_, data) = controller::build(warp_proxy_port, iphone_proxy.as_deref())?;
            controller::write(&state().join("config.json"), &data)?;
            println!("wrote generated/config.json (sensitive)");
            Ok(())
        }
        Action::Run { warp_proxy_port, iphone_proxy, launcher } => {
            let cmd = if launcher.first().map(String::as_str) == Some("--") { launcher[1..].to_vec() } else { launcher };
            controller::run(&cmd, warp_proxy_port, None, iphone_proxy, None)
        }
        Action::TestLinks { .. } | Action::Plane { .. } => unreachable!(),
    }
}

fn main() -> ExitCode {
    let cli = Cli::parse();
    if cli.dry_run && cli.action.is_none() {
        let result = policy::load(root()).and_then(|p| policy::simulate(&p.targets, &cli.fail, &mut std::io::stdout()));
        return report(result);
    }
    if cli.dry_run || !cli.fail.is_empty() || cli.action.is_none() {
        return usage_error("use --dry-run [--fail DEST:OUTLET] or one subcommand");
    }
    let mut action = cli.action.unwrap();
    // Like Python, an empty NETSW_IPHONE_PROXY means "no proxy".
    match &mut action {
        Action::Up { iphone_proxy, .. } | Action::Local { iphone_proxy } | Action::TestLinks { iphone_proxy }
        | Action::Generate { iphone_proxy, .. } | Action::Run { iphone_proxy, .. } => {
            if iphone_proxy.as_deref() == Some("") { *iphone_proxy = None; }
        }
        _ => {}
    }
    if let Action::Plane { config } = &action {
        return report(plane::run(config));
    }
    if let Action::TestLinks { iphone_proxy } = &action {
        return match controller::test_links(iphone_proxy.as_deref()) {
            Ok(true) => ExitCode::SUCCESS,
            Ok(false) => ExitCode::from(1),
            Err(e) => {
                eprintln!("test-links: {}. Check iPhone USB, Wi-Fi, sing-box, free ports 19081/19090 and Cloudflare connectivity.",
                          e.class());
                ExitCode::from(1)
            }
        };
    }
    report(dispatch(action))
}

fn report(result: Result<()>) -> ExitCode {
    match result {
        Ok(()) => ExitCode::SUCCESS,
        Err(Error::Exit(msg)) => {
            eprintln!("{msg}");
            ExitCode::from(1)
        }
        Err(Error::Busy) => {
            eprintln!("netsw is already running or busy");
            ExitCode::from(1)
        }
        Err(e) => {
            eprintln!("netsw: {}. Check rules, IDs, intranet review, wildcard probe, profile permissions and launcher. \
                       Run netsw status before retrying.", e.class());
            ExitCode::from(1)
        }
    }
}
