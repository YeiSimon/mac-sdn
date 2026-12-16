//! Parity tests against outputs recorded from the Python netsw (tests/golden, made by tests/make_goldens.py).
use std::net::IpAddr;
use std::path::PathBuf;

use serde_json::{json, Value};

use crate::controller::{hardware_port, parse_dns_sd};
use crate::dataplane::{config, local_listener, ConfigOptions, Profile};
use crate::health::decision;
use crate::policy::{self, overlap, parse, public, simulate, wildcard_regex};
use crate::pyjson;

fn golden(name: &str) -> Value {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/golden").join(name);
    serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap()
}

fn policy_json(source: &str) -> Value {
    match parse(source) {
        Ok(p) => json!({
            "targets": p.targets.iter().map(|(n, t)| json!([n, t.host, t.port, t.outlets,
                t.network.map(|x| x.to_string()), t.pattern])).collect::<Vec<_>>(),
            "suffixes": p.suffixes, "reviewed": p.reviewed}),
        Err(e) => json!({"error": e.class()}),
    }
}

#[test]
fn parse_matches_python() {
    let cases = golden("parse.json");
    let mut failures = vec![];
    for (name, case) in cases.as_object().unwrap() {
        let got = policy_json(case["source"].as_str().unwrap());
        let want = &case["result"];
        let same = match (want.get("error"), got.get("error")) {
            // Both rejected: the class only matters for the CLI message; ValueError must stay ValueError.
            (Some(w), Some(g)) => w != "ValueError" || g == "ValueError",
            _ => &got == want,
        };
        if !same {
            failures.push(format!("{name}: want {want} got {got}"));
        }
    }
    assert!(failures.is_empty(), "{} mismatches:\n{}", failures.len(), failures.join("\n"));
}

#[test]
fn public_matches_python() {
    for (addr, want) in golden("public.json").as_object().unwrap() {
        let ip: IpAddr = addr.parse().unwrap();
        assert_eq!(public(ip), want.as_bool().unwrap(), "{addr}");
    }
}

#[test]
fn regex_overlap_choose_decision() {
    let misc = golden("misc.json");
    for (p, want) in misc["wildcard_regex"].as_object().unwrap() {
        assert_eq!(wildcard_regex(p), want.as_str().unwrap());
    }
    for case in misc["overlap"].as_array().unwrap() {
        assert_eq!(overlap(case[0].as_str().unwrap(), case[1].as_str().unwrap()), case[2].as_bool().unwrap(), "{case}");
    }
    let example = parse(&std::fs::read_to_string(PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/golden/rules.yaml")).unwrap()).unwrap();
    let t = policy::get(&example.targets, "github").unwrap();
    let strings = |v: &Value| v.as_array().map(|a| a.iter().map(|x| x.as_str().unwrap().to_string()).collect::<Vec<_>>());
    for case in misc["choose"].as_array().unwrap() {
        let healthy = strings(&case[0]).unwrap_or_default();
        let got = t.choose(&healthy, case[1].as_str()).map(|s| json!(s)).unwrap_or_else(|e| json!({"error": e.class()}));
        assert_eq!(got, case[2], "choose {case}");
    }
    for case in misc["decision"].as_array().unwrap() {
        let healthy = strings(&case[0]);
        let got = decision(t, healthy.as_deref(), case[1].as_str())
            .map(|(o, r)| json!([o, r])).unwrap_or_else(|e| json!({"error": e.class()}));
        assert_eq!(got, case[2], "decision {case}");
    }
}

#[test]
fn simulate_matches_python() {
    let example = parse(&std::fs::read_to_string(PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/golden/rules.yaml")).unwrap()).unwrap();
    for (fails, want) in golden("simulate.json").as_object().unwrap() {
        let failures: Vec<String> = fails.split_whitespace().map(String::from).collect();
        let mut out = Vec::new();
        let result = simulate(&example.targets, &failures, &mut out);
        assert_eq!(String::from_utf8(out).unwrap(), want["stdout"].as_str().unwrap(), "{fails}");
        assert_eq!(result.is_err(), want.get("error").is_some(), "{fails}");
    }
}

#[test]
fn config_matches_python_byte_for_byte() {
    let profile = Profile { address: vec!["172.16.0.2/32".into(), "2606:4700:110:8a36::1/128".into()],
                            private_key: format!("{}=", "A".repeat(43)), public_key: format!("{}=", "B".repeat(43)),
                            server: "162.159.192.1".into(), server_port: 2408, reserved: None };
    let mut failures = vec![];
    for (name, case) in golden("config.json").as_object().unwrap() {
        let kw = &case["kw"];
        let result = (|| {
            let p = parse(case["source"].as_str().unwrap())?;
            let mut targets = p.targets.clone();
            if case["phone_github"].as_bool().unwrap() {
                for (n, t) in targets.iter_mut() {
                    if n == "github" { t.phone_address = Some("20.205.243.166".into()); }
                }
            }
            let mut bad_profile = profile.clone();
            bad_profile.private_key = "short".into();
            let chosen = if name == "warp-badkey" { Some(&bad_profile) } else if case["profile"].as_bool().unwrap() { Some(&profile) } else { None };
            let mut data = config(&targets, &p.suffixes, &ConfigOptions {
                profile: chosen, warp_port: kw["warp_port"].as_i64(), iphone: kw["iphone"].as_str(),
                iphone_proxy: kw["iphone_proxy"].as_str(), token: Some("0".repeat(64)) })?;
            if kw["local"].as_bool() == Some(true) { local_listener(&mut data); }
            if kw["gvisor"].as_bool() == Some(true) {
                let tun = data["inbounds"].as_array_mut().unwrap().iter_mut().find(|i| i["type"] == "tun").unwrap();
                tun["stack"] = json!("gvisor");
            }
            Ok::<_, crate::error::Error>(pyjson::dumps(&data))
        })();
        match (&case["result"], result) {
            (Value::String(want), Ok(got)) if *want == got => {}
            (Value::Object(_), Err(_)) => {}
            (want, got) => failures.push(format!("{name}: want {want}\n  got {got:?}")),
        }
    }
    assert!(failures.is_empty(), "{}", failures.join("\n"));
}

#[test]
fn macos_tool_output() {
    let tools = golden("tools.json");
    for (name, case) in tools["dns_sd"].as_object().unwrap() {
        let got = parse_dns_sd(case["output"].as_str().unwrap(), "github.com").unwrap();
        assert_eq!(json!(got), case["result"], "{name}");
    }
    let ports = tools["hardware_ports"].as_str().unwrap();
    assert_eq!(hardware_port(ports, "iPhone USB"), ["en7"]);
    assert_eq!(hardware_port(ports, "Wi-Fi"), ["en1"]);
}

#[test]
fn add_and_remove_write_yaml_python_reads_the_same() {
    let edit = golden("edit.json");
    let dir = std::env::temp_dir().join(format!("netsw-edit-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let path = dir.join("rules.local.yaml");
    std::fs::write(&path, edit["input"].as_str().unwrap()).unwrap();
    policy::add_destination(&path, "example", "example.com", 443, &["direct".into(), "iphone".into()]).unwrap();
    assert_eq!(policy_json(&std::fs::read_to_string(&path).unwrap()), policy_json(edit["after_add"].as_str().unwrap()));
    assert!(policy::add_destination(&path, "bad", "nas1.local", 443, &["direct".into()]).is_err());
    policy::remove_destination(&path, "github").unwrap();
    assert_eq!(policy_json(&std::fs::read_to_string(&path).unwrap()), policy_json(edit["after_remove"].as_str().unwrap()));
    assert_eq!(policy::remove_destination(&path, "missing").unwrap_err().class(), "KeyError");
    std::fs::remove_dir_all(&dir).unwrap();
}
