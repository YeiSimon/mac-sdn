//! Rules CRUD for the app (Rust-only subcommands: `rules`, `edit`, `intranet`). Python netsw reads the same
//! rules.local.yaml, so these edits work with either engine. Every write goes through policy::update_local-style
//! validation (full parse) plus the dual-profile check, and is a single atomic rename, so a running controller
//! reloads once and never sees a half-edited file.
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;

use serde_json::json;
use serde_yaml::{Mapping, Value};

use crate::error::{Error, Result};
use crate::policy::{self, parse, Targets};

fn s(v: &str) -> Value { Value::String(v.into()) }

/// Why a policy cannot run under `netsw up` (Wi-Fi + iPhone), or None if it can.
pub fn dual_problem(targets: &Targets) -> Option<String> {
    let Ok(trace) = policy::get(targets, "trace") else {
        return Some("the trace destination is required".into());
    };
    if trace.host() != "www.cloudflare.com" || trace.port != 443 || trace.pattern.is_some()
        || trace.outlets != ["direct", "iphone"] {
        return Some("the trace destination must stay www.cloudflare.com:443 with outlets direct,iphone".into());
    }
    for (name, t) in targets {
        if t.network.is_some() {
            return Some(format!("{name}: IP hosts and cidr are not supported in Wi-Fi + iPhone mode; use a hostname"));
        }
        if t.host.as_deref().unwrap_or("").is_empty() {
            return Some(format!("{name}: an interior wildcard needs a probe host"));
        }
        if let Some(o) = t.outlets.iter().find(|o| *o != "direct" && *o != "iphone") {
            return Some(format!("{name}: outlet {o} is not available in Wi-Fi + iPhone mode (use direct, iphone)"));
        }
    }
    None
}

fn validate(source: &str) -> Result<()> {
    let p = parse(source)?;
    match dual_problem(&p.targets) {
        Some(reason) => Err(Error::exit(format!("Rejected: {reason}. Nothing was changed."))),
        None => Ok(()),
    }
}

fn write_validated(path: &Path, data: &Value) -> Result<()> {
    let source = serde_yaml::to_string(data)?;
    validate(&source)?;
    crate::controller::atomic_write(path.parent().unwrap_or(Path::new(".")), path, source.as_bytes())
}

fn local_path(root: &Path) -> std::path::PathBuf { root.join("rules.local.yaml") }

fn read_local(root: &Path) -> Result<Value> {
    let path = local_path(root);
    if !path.exists() {
        return Err(Error::exit("rules.local.yaml does not exist yet. Set the intranet suffixes first (or run ./netsw up)."));
    }
    policy::load_yaml(&fs::read_to_string(path)?)
}

/// `netsw rules`: the raw rules (not the parsed targets: a wildcard's parsed host is its probe) as JSON.
pub fn rules_json(root: &Path) -> Result<serde_json::Value> {
    let local = local_path(root);
    let (file, path) = if local.exists() { ("rules.local.yaml", local) } else { ("rules.dual.yaml", root.join("rules.dual.yaml")) };
    let source = fs::read_to_string(&path)?;
    let parsed = parse(&source);
    let data = policy::load_yaml(&source)?;
    let map = data.as_mapping().ok_or_else(|| Error::value("policy must be a mapping"))?;
    let text = |v: Option<&Value>| v.and_then(Value::as_str).map(str::to_string);
    let mut dests = vec![];
    if let Some(rows) = map.get(s("destinations")).and_then(Value::as_mapping) {
        for (key, row) in rows {
            let row = row.as_mapping().cloned().unwrap_or_default();
            dests.push(json!({
                "id": key.as_str().unwrap_or(""),
                "host": text(row.get(s("host"))),
                "port": row.get(s("port")).and_then(Value::as_i64),
                "outlets": row.get(s("outlets")).and_then(Value::as_sequence)
                    .map(|q| q.iter().filter_map(Value::as_str).map(str::to_string).collect::<Vec<_>>()).unwrap_or_default(),
                "cidr": text(row.get(s("cidr"))),
                "probe_set": row.contains_key(s("probe")),
                "probe": text(row.get(s("probe"))),
            }));
        }
    }
    let intranet: Vec<String> = map.get(s("intranet")).and_then(Value::as_sequence)
        .map(|q| q.iter().filter_map(Value::as_str).map(str::to_string).collect()).unwrap_or_default();
    Ok(json!({
        "file": file,
        "editable": file == "rules.local.yaml",
        "intranet_reviewed": map.get(s("intranet_reviewed")).and_then(Value::as_bool).unwrap_or(false),
        "intranet": intranet,
        "destinations": dests,
        "error": match &parsed { Ok(_) => None, Err(e) => Some(e.class()) },
        "dual_problem": parsed.ok().and_then(|p| dual_problem(&p.targets)),
    }))
}

pub struct Edit {
    pub dest: String,
    pub create: bool,
    pub host: Option<String>,
    pub port: Option<u16>,
    pub outlets: Option<Vec<String>>,
    /// Some("") removes the probe key.
    pub probe: Option<String>,
    pub rename: Option<String>,
}

/// `netsw edit`: create (--new) or update one destination in a single write. Unspecified keys are kept,
/// renames keep the destination's position.
pub fn edit(root: &Path, e: &Edit) -> Result<()> {
    let mut data = read_local(root)?;
    let dests = data.as_mapping_mut().and_then(|m| m.get_mut(s("destinations"))).and_then(Value::as_mapping_mut)
        .ok_or_else(|| Error::key("destinations"))?;
    let exists = dests.contains_key(s(&e.dest));
    if e.create && exists {
        return Err(Error::exit(format!("{} already exists. Edit it instead.", e.dest)));
    }
    if !e.create && !exists {
        return Err(Error::exit(format!("No destination named {}.", e.dest)));
    }
    if e.create && (e.host.is_none() || e.rename.is_some()) {
        return Err(Error::exit("A new destination needs --host (and no --rename)."));
    }
    if e.dest == "trace" || e.rename.as_deref() == Some("trace") {
        return Err(Error::exit("trace is the built-in link check and cannot be edited."));
    }
    let mut row = if exists { dests.get(s(&e.dest)).and_then(Value::as_mapping).cloned().unwrap_or_default() } else {
        let mut r = Mapping::new();
        r.insert(s("host"), Value::Null);
        r.insert(s("port"), Value::Number(443.into()));
        r.insert(s("outlets"), Value::Sequence(vec![s("direct"), s("iphone")]));
        r
    };
    if let Some(host) = &e.host {
        row.insert(s("host"), s(host.trim()));
        if !host.contains('*') {
            row.shift_remove(s("probe"));
        }
    }
    if let Some(port) = e.port {
        row.insert(s("port"), Value::Number(port.into()));
    }
    if let Some(outlets) = &e.outlets {
        row.insert(s("outlets"), Value::Sequence(outlets.iter().map(|o| s(o)).collect()));
    }
    match e.probe.as_deref() {
        Some("") => { row.shift_remove(s("probe")); }
        Some(p) => { row.insert(s("probe"), s(p.trim())); }
        None => {}
    }
    let new_name = e.rename.clone().unwrap_or_else(|| e.dest.clone());
    if new_name != e.dest && dests.contains_key(s(&new_name)) {
        return Err(Error::exit(format!("{new_name} already exists.")));
    }
    let rebuilt: Mapping = if exists {
        dests.iter().map(|(k, v)| if k.as_str() == Some(&e.dest) { (s(&new_name), Value::Mapping(row.clone())) } else { (k.clone(), v.clone()) }).collect()
    } else {
        let mut m = dests.clone();
        m.insert(s(&new_name), Value::Mapping(row));
        m
    };
    *dests = rebuilt;
    write_validated(&local_path(root), &data)
}

/// `netsw intranet [SUFFIX...]`: replace the intranet suffix list and mark it reviewed. Creates
/// rules.local.yaml from rules.dual.yaml when missing, exactly like the first `netsw up` prompt.
pub fn set_intranet(root: &Path, suffixes: &[String]) -> Result<()> {
    let list: Vec<Value> = suffixes.iter().flat_map(|x| x.replace('，', ",").split(',').map(|p| p.trim().to_string()).collect::<Vec<_>>())
        .filter(|x| !x.is_empty()).map(Value::String).collect();
    let path = local_path(root);
    let creating = !path.exists();
    let mut data = if creating { policy::load_yaml(&fs::read_to_string(root.join("rules.dual.yaml"))?)? } else { read_local(root)? };
    let map = data.as_mapping_mut().ok_or_else(|| Error::value("policy must be a mapping"))?;
    map.insert(s("intranet"), Value::Sequence(list));
    map.insert(s("intranet_reviewed"), Value::Bool(true));
    if creating {
        let source = serde_yaml::to_string(&data)?;
        validate(&source)?;
        let mut f = OpenOptions::new().write(true).create_new(true).mode(0o600).open(&path)?;
        f.write_all(source.as_bytes())?;
        Ok(())
    } else {
        write_validated(&path, &data)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const DUAL: &str = "intranet: []\nintranet_reviewed: true\ndestinations:\n  \
        trace: {host: www.cloudflare.com, port: 443, outlets: [direct, iphone]}\n  \
        github: {host: github.com, port: 443, outlets: [direct, iphone]}\n  \
        wild: {host: www.*.example.com, probe: www.demo.example.com, port: 443, outlets: [direct, iphone]}\n  \
        tail: {host: example.org, port: 8443, outlets: [direct]}\n";

    fn root(name: &str, local: Option<&str>) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!("netsw-rules-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join("rules.dual.yaml"), DUAL.replace("intranet_reviewed: true", "intranet_reviewed: false")).unwrap();
        if let Some(l) = local { fs::write(dir.join("rules.local.yaml"), l).unwrap(); }
        dir
    }

    fn ids(dir: &Path) -> Vec<String> {
        rules_json(dir).unwrap()["destinations"].as_array().unwrap().iter().map(|d| d["id"].as_str().unwrap().to_string()).collect()
    }

    fn edit_of(dest: &str) -> Edit { Edit { dest: dest.into(), create: false, host: None, port: None, outlets: None, probe: None, rename: None } }

    #[test]
    fn read_shape() {
        let dir = root("read", Some(DUAL));
        let j = rules_json(&dir).unwrap();
        assert_eq!(j["file"], "rules.local.yaml");
        assert_eq!(j["editable"], true);
        assert_eq!(j["error"], serde_json::Value::Null);
        assert_eq!(j["dual_problem"], serde_json::Value::Null);
        let wild = &j["destinations"][2];
        assert_eq!(wild["host"], "www.*.example.com");
        assert_eq!(wild["probe"], "www.demo.example.com");
        assert_eq!(wild["probe_set"], true);
        assert_eq!(j["destinations"][3]["port"], 8443);
        let fresh = root("read-fresh", None);
        assert_eq!(rules_json(&fresh).unwrap()["editable"], false);
    }

    #[test]
    fn update_keeps_other_keys_and_position_on_rename() {
        let dir = root("update", Some(DUAL));
        edit(&dir, &Edit { port: Some(8443), rename: Some("wildcard".into()), ..edit_of("wild") }).unwrap();
        let j = rules_json(&dir).unwrap();
        assert_eq!(ids(&dir), ["trace", "github", "wildcard", "tail"]);
        assert_eq!(j["destinations"][2]["probe"], "www.demo.example.com");
        assert_eq!(j["destinations"][2]["port"], 8443);
        // Changing to a plain host drops the probe, which only applies to wildcards.
        edit(&dir, &Edit { host: Some("plain.example.com".into()), ..edit_of("wildcard") }).unwrap();
        assert_eq!(rules_json(&dir).unwrap()["destinations"][2]["probe_set"], false);
    }

    #[test]
    fn create_appends_and_rejects_duplicates() {
        let dir = root("create", Some(DUAL));
        edit(&dir, &Edit { create: true, host: Some("api.example.net".into()), ..edit_of("api") }).unwrap();
        assert_eq!(ids(&dir).last().unwrap(), "api");
        assert_eq!(rules_json(&dir).unwrap()["destinations"][4]["outlets"], json!(["direct", "iphone"]));
        assert!(edit(&dir, &Edit { create: true, host: Some("x.example.net".into()), ..edit_of("api") }).is_err());
        assert!(edit(&dir, &edit_of("missing")).is_err());
    }

    #[test]
    fn dual_rules_are_enforced_and_nothing_is_written() {
        let dir = root("dual", Some(DUAL));
        let before = fs::read_to_string(dir.join("rules.local.yaml")).unwrap();
        let rejected = [
            Edit { host: Some("9.9.9.9".into()), ..edit_of("github") },
            Edit { outlets: Some(vec!["direct".into(), "warp".into()]), ..edit_of("github") },
            Edit { probe: Some("".into()), host: Some("api.*.example.com".into()), ..edit_of("wild") },
            Edit { port: Some(80), ..edit_of("trace") },
            Edit { rename: Some("trace".into()), ..edit_of("github") },
            Edit { host: Some("printer.local".into()), ..edit_of("github") },
            Edit { rename: Some("tail".into()), ..edit_of("github") },
        ];
        for e in &rejected {
            assert!(edit(&dir, e).is_err(), "{} should be rejected", e.dest);
        }
        assert_eq!(fs::read_to_string(dir.join("rules.local.yaml")).unwrap(), before);
    }

    #[test]
    fn intranet_creates_local_rules_like_first_up() {
        let dir = root("intranet", None);
        set_intranet(&dir, &["corp.example，lab.example".into(), " ".into()]).unwrap();
        let j = rules_json(&dir).unwrap();
        assert_eq!(j["editable"], true);
        assert_eq!(j["intranet_reviewed"], true);
        assert_eq!(j["intranet"], json!(["corp.example", "lab.example"]));
        assert_eq!(ids(&dir), ["trace", "github", "wild", "tail"]);
        set_intranet(&dir, &[]).unwrap();
        assert_eq!(rules_json(&dir).unwrap()["intranet"], json!([]));
        assert!(set_intranet(&dir, &["not a domain".into()]).is_err());
    }
}
