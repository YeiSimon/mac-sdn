# mac-sdn for macOS

A small native SwiftUI app to operate and monitor mac-sdn. It is a front end for the `netsw` CLI: every action
runs a `netsw` subcommand, and every number on screen comes from netsw's own state files. Two netsw engines are available (see
[netsw engines](#netsw-engines)): a Rust port bundled in the app (default) and the Python `./netsw` in your checkout.
The app never writes rules, pins or state files itself: rule edits go through netsw subcommands that validate and write them. It does not store passwords or change network settings itself.

| Main window (dark) | Menu bar |
| --- | --- |
| ![Main window](docs/screenshots/main-dark.png) | ![Menu bar](docs/screenshots/menubar-dark.png) |

Light mode: [main](docs/screenshots/main-light.png), [menu bar](docs/screenshots/menubar-light.png), [rules](docs/screenshots/rules-light.png).
The screenshots are rendered by the app itself (`MacSDN --snapshot docs/screenshots`) from demo data that matches the
format of real `netsw` output, so they are reproducible and need no screen-recording permission.

## Install (package)

```sh
cd app
scripts/make-pkg.sh         # dist/MacSDN-<version>.pkg
```

Open the `.pkg` and enter your password once. It installs:

| Where | What |
| --- | --- |
| `/Applications/MacSDN.app` | the app (with the Rust netsw inside) |
| `/Library/PrivilegedHelperTools/mac-sdn/` | root-owned `netsw` helper, a root-owned copy of `sing-box`, `uninstall.sh` |
| `/etc/sudoers.d/mac-sdn` | one rule: you may run `…/mac-sdn/netsw plane <path>` as root without a password |

After that, **Up** starts the TUN in the background: no Terminal and no password prompt. Its output appears in
the app. The helper (`netsw plane`) only runs its own root-owned sing-box, and only with your private
`generated/live.json`. It reads the file without following links and refuses any config with file paths, log
output, rule sets, an external UI or non-loopback listeners, so it cannot be used to write or read files as root.
What it does allow: any program running as you can start or stop mac-sdn's routing without a password.

The package is unsigned, for your own Macs. macOS asks you to allow it once in System Settings → Privacy &
Security. Remove it with `sudo /Library/PrivilegedHelperTools/mac-sdn/uninstall.sh`; your rules and state are kept.
Without the package, Up still opens Terminal (below).

## Build and run

Requires macOS 15+ and Swift 6 (the Command Line Tools are enough; Xcode is not needed).

```sh
cd app
scripts/build.sh            # builds dist/MacSDN.app: app, icon, Rust netsw (needs cargo); ad-hoc signed
open dist/MacSDN.app
scripts/test.sh             # unit tests (Swift Testing) for the NetswKit layer, using recorded fixtures
```

`swift run MacSDN` also works during development. `scripts/test.sh` is `swift test` plus the framework paths that
the Command Line Tools need to find Swift Testing (with Xcode installed it is plain `swift test`).

On first launch, open **Settings** (⌘,) and check the checkout path. The default is
`~/mac-sdn`. Settings also shows where `python3`, `sing-box` and PyYAML resolve, and lets you pick the engine.

## netsw engines

Settings → "Backend in use" picks the engine and shows which one runs:

| Engine | What runs | Needs |
| --- | --- | --- |
| **Python** | `./netsw` in the checkout | Homebrew `python3` 3.11+ with PyYAML, `sing-box` |
| **Rust (default)** | `MacSDN.app/Contents/Resources/netsw-rs/netsw` with `NETSW_ROOT=<checkout>` | `sing-box` only |

The Rust port lives in [`../netsw-rs`](../netsw-rs). It has the same subcommands, flags, prompts, messages and exit
codes, and reads and writes the same files (`rules*.yaml`, `generated/status.json`, `pins.json`, `switch.log`,
`live.json`, the `owner` lock). So both engines work on the same checkout, and the terminal's `./netsw` and the app
always see the same state. Switch engines only while netsw is off, so the engine that started the controller is the
one that stops it; the picker is disabled otherwise.

If the checkout is missing, the app uses the Rust engine with its own root in
`~/Library/Application Support/MacSDN/netsw`, seeded with `tun.sh` and the example rules bundled in the app (first
`up` asks for intranet suffixes, as usual). Seeding never touches `rules.local.yaml`, `generated/` or `secrets/`.
`sing-box` is never bundled: `up` runs it as root, so it should be your verified Homebrew binary.

Measured on this Mac (`netsw status` while the TUN is running): Python 0.08 s and 28 MB peak memory, Rust under
0.01 s and 7 MB. The Rust binary is 1.4 MB. A long-running Rust controller should use a few MB instead of about 14 MB.

### What is verified, and what is not yet

Parity-tested against the Python version (`cd netsw-rs && cargo test`, goldens from `tests/make_goldens.py`):

- rules parsing: 55 cases, including 42 rejected inputs
- `public()` address checks, wildcard regexes, overlap, outlet choice and switch decisions
- `--dry-run` simulation output
- the generated sing-box config, byte for byte, for 22 profiles
- parsing of `dns-sd` and `networksetup` output
- `add` and `remove` YAML edits, plus unit tests for `rules`, `edit` and `intranet`
- an end-to-end run of the real Rust controller loop. It runs against a fake Clash API and fake probe listeners on
  shifted loopback ports, and covers `run`, health checks, `status`, `pin` (switch), `unpin` (return to direct), the
  "already running" lock, `off`, `log` and clean shutdown.

Checked byte for byte against the live Python netsw, read-only, on the netsw checkout: `status`, `log`, `--dry-run`,
`--dry-run --fail …` and the usage errors.

Not yet run on a live network: `up` (sudo, `tun.sh`, TUN verification, real sing-box), `local`, `off`, `pin`/`unpin`
against a real controller, `test-links` and `check`. If one misbehaves, switch Settings back to Python. To run Rust from a
terminal, using the checkout's rules and state:

```sh
NETSW_ROOT=~/mac-sdn app/dist/MacSDN.app/Contents/Resources/netsw-rs/netsw up --check
```

Known differences from Python:

- TLS probes use the macOS Keychain trust store (native-tls). Python's `ssl` uses Homebrew OpenSSL's CA bundle. A
  site trusted by only one of them would probe differently.
- YAML is parsed as YAML 1.2 (serde_yaml). PyYAML is YAML 1.1: unquoted `yes`/`no`/`on`/`off` are booleans there and
  strings here. Duplicate keys are rejected here; PyYAML keeps the last one. The example rules use neither.

## Where the data comes from

Polling starts no process: the app reads netsw's state files in `<root>/generated/` directly, the same files
`netsw status` and `netsw log` read.

| On screen | Source |
| --- | --- |
| Running or not | exclusive `flock` held on `generated/owner` (same test as netsw's `running()`) |
| Mode (TUN / Local / Starting) | inbound types in `generated/live.json` (only the types are read; the API secret is ignored) |
| Shutdown unverified | `generated/unclean` exists while netsw is not running |
| Per-destination outlet, healthy outlets, pin | `generated/status.json`, shown only while running (netsw leaves it behind after stop) |
| Saved pins | `generated/pins.json` |
| Last switch per destination, event log | `generated/switch.log`, read incrementally: only appended bytes, restart on truncation |
| Health history timeline | Recorded by the app at every poll (changes only, `~/Library/Application Support/MacSDN/history.json`); time before the app ran is rebuilt from switch.log |

If the files cannot be read (for example a malformed `pins.json`), the app falls back to running `netsw status`.
`MacSDN --compare-state <root>` prints both readings and exits 0 when they agree; against the live TUN setup they
matched. Actions (up, off, pin, add, ...) still run netsw commands as
`/bin/zsh -lc 'exec "$0" "$@"' ./netsw <args>`, off the main thread with timeouts.

### Traffic

The Traffic card samples sing-box's local API (`GET /connections` on `127.0.0.1:19090`, with the secret from
`generated/live.json`) every second while netsw runs. It is read-only and has no effect on routing. It shows:

- download and upload speed, with the last 5 minutes as a graph
- speed and open connections per outlet (`direct`, `iphone`)
- the busiest connections: host, the mac-sdn destination it matched (or `—` for everything else), outlet, speed

The destinations table has a Traffic column, and the menu-bar panel shows the current speed.

### Status colors

| Color | Meaning |
| --- | --- |
| Green | TUN running and every destination is on a healthy, preferred outlet (direct, or its pin) |
| Amber | Running but degraded: some destination on a fallback outlet, checks pending, starting, or local mode (local does not capture Chrome) |
| Red | Shutdown unverified, `netsw status` failing, a destination with no healthy outlet (shown per row), or every destination down |
| Gray ring | netsw is off: a deliberate state, not an alarm |

Per destination: green = serving on a healthy preferred outlet, amber = fallback (e.g. on `iphone` without a pin),
red = no healthy outlet or DNS unavailable, gray = pending or not running.

The menu-bar item shows the dot plus a short text, so you can tell at a glance whether mac-sdn is usable
(turn the text off in Settings → Menu bar):

| Menu bar | Meaning |
| --- | --- |
| `● SDN` (green) | TUN running, every destination healthy |
| `● SDN 4/6` (amber) | Running, 4 of 6 destinations healthy; the rest are on a fallback or down |
| `● SDN local` / `● SDN starting` (amber) | Local mode (Chrome not captured) or starting up |
| `● SDN down` / `SDN error` / `SDN check` (red) | Every destination down, netsw status failing, or shutdown unverified |
| `○ SDN off` | netsw is off |

## Operating

| Action | What runs |
| --- | --- |
| **Up** | Opens Terminal with `cd <checkout> && exec ./netsw up` (see below) |
| **Local** | `./netsw local`, supervised by the app |
| **Off** | `./netsw off`, after a confirmation. This is the only stop path, for both TUN and local. |
| Pin / Unpin (row) | `./netsw pin DEST OUTLET` / `./netsw unpin DEST` |
| Check (row, local mode only) | `./netsw check DEST`, output shown in a sheet |
| Remove (row) | `./netsw remove DEST`, after a confirmation |
| More → Preflight | `./netsw up --check` (no TUN, no privileges) |
| More → Test links (only when off) | `./netsw test-links` |
| More → Dry run | `./netsw --dry-run --fail DEST:OUTLET ...` |
| **Rules** (header) / More → Add destination | The rules editor, below |
| More → Open rules file | Opens `rules.local.yaml` (else `rules.dual.yaml`, `rules.yaml`) in your editor |

IDs, hosts and ports are validated before anything runs.

### Rules editor

![Rules editor](docs/screenshots/rules-dark.png)

**Rules** lists every destination from the rules file and lets you add, edit, rename and delete them, and set the
intranet suffixes. It works while netsw is off, too. Each action is one netsw subcommand:

| Action | What runs |
| --- | --- |
| Open the editor | `netsw rules` (JSON: raw hosts, ports, outlets, wildcard probes, intranet list) |
| Add | `netsw edit DEST --new --host=H --port=P --outlets=direct,iphone [--probe=P]` |
| Edit / rename | `netsw edit DEST [--rename=NEW] --host=… --port=… --outlets=… --probe=…` (one write; position kept) |
| Delete | `netsw remove DEST`, after a confirmation |
| Intranet suffixes | `netsw intranet a.example b.example` (replaces the list; first use creates `rules.local.yaml` from `rules.dual.yaml`, like the first `up`) |

`rules`, `edit` and `intranet` exist only in the Rust netsw. The editor always runs the bundled Rust binary with
`NETSW_ROOT=<checkout>`, even when Python is the engine; both read the same `rules.local.yaml`.

netsw re-parses the whole file before writing and replaces it atomically. A running controller (Up or Local)
reloads it within seconds, so no restart is needed. If the controller cannot apply a change, it logs
`reload skipped`, and the editor shows that. Edits must also keep the file valid for Wi-Fi + iPhone mode, so the
editor offers only that mode's choices:

- hostnames or one wildcard label (`www.*.example.com`), no IP addresses or `cidr`
- outlets `direct` and optionally `iphone`
- `trace` (the built-in link check) is locked

Anything else is rejected with the reason, and nothing is written. Other profiles (warp, ap01, IP ranges) can
still be edited by hand with **Open file**.

### Why `up` opens Terminal

`netsw up` must keep a foreground process and authenticate with `/usr/bin/sudo -v`. On first launch it also asks
for intranet suffixes with `input()`. `sudo` needs a real TTY (netsw does not use `sudo -A`/askpass), and the README
requires that only the TUN supervisor and sing-box run elevated, never the controller. That rules out the alternatives:

- `AuthorizationExecuteWithPrivileges` (deprecated) or an AppleScript `with administrator privileges` would run the
  whole controller as root.
- An askpass helper or a password field in the app would mean the app handles your password.
- A privileged helper or launch daemon would install a persistent system component, which mac-sdn avoids on purpose.

So **Up** writes a small `netsw-up.command` script to `~/Library/Application Support/MacSDN/` and opens it in
Terminal. macOS `sudo` asks for your password in that window, netsw prints its preflight and verification there, and
the session stays in that window, exactly as in the netsw README. The app keeps polling and shows `Starting`, then
`Running · TUN`. Stop it with **Off** (`netsw off`), Ctrl-C in that window, or `./netsw off` anywhere. If netsw is
in local mode, `up` performs its own handoff after authentication.

### Local mode

`netsw local` needs no privileges, so the app starts it as a child process. Output goes to
`~/Library/Application Support/MacSDN/local-output.txt` and is tailed in the window. It goes to a file rather than a
pipe so that quitting the app does not break the controller's output. It keeps running after the app quits; stop it
with **Off**.

## Layout

```text
app/
  Package.swift
  Sources/NetswKit/      CLI layer: CommandRunner (process + timeout), NetswClient, parsers, models, history
  Sources/MacSDN/        SwiftUI app: window, menu-bar extra, settings, sheets, screenshot renderer
  Tests/NetswKitTests/   parser/client tests against recorded outputs in Fixtures/
  scripts/build.sh       builds dist/MacSDN.app (icon + Rust netsw)
  scripts/bundle-netsw.sh  builds ../netsw-rs and copies it, tun.sh and the example rules into the bundle
  scripts/test.sh        runs the tests
  docs/netsw-json.patch  proposed --json flag for netsw (not applied)
```

## Proposed `--json` for netsw

The text format is parsed carefully, but two parts are fragile:

- `saved pins` is a Python dict repr (`{'github': 'iphone'}`), not JSON.
- The mode is only in human text.

`docs/netsw-json.patch` (not applied) adds `netsw status --json`, which prints
`{"version": 1, "mode": "tun|local|starting|off|unverified", "resources": {...}|null, "pins": {...}}`, and
`netsw log --json`, which prints one `{"time", "message"}` object per line. Plain output is unchanged.

The patch is against `netsw` as committed on this branch (e62682e); `git apply --check` passes. The owner's working
checkout has uncommitted changes to `netsw`, so rebase the patch there before applying. Once it lands,
`StatusParser` can be replaced by a `JSONDecoder`.

## Look

The app icon (drawn by the app: `MacSDN --render-icon out.png`) is a black squircle with a route forking into two
outlets, the active one green. Black and white surfaces, 1px borders, 8px radii, generous spacing. Color is used only for status
(green / amber / red). It defaults to dark mode; Settings switches to light or follows the system. Fonts are SF Pro and
SF Mono: Geist is not installed on this Mac, and the app bundles no third-party fonts or UI frameworks.

## Limits

- The health history covers what the app observed while running, plus what switch.log implies: a switch to a
  non-direct outlet is a fallback, and `(all failed)` is down. netsw itself keeps no health history.
- The pin menu offers outlets seen in status, plus `direct` and `iphone`. netsw rejects an outlet that is not in that
  destination's rule, and the error is shown.
- `check` requires local mode and `test-links` requires netsw to be off; netsw enforces both, and the buttons are
  disabled accordingly.
