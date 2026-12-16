# mac-sdn

Wi-Fi + iPhone dual-link failover for macOS. A small controller checks each listed destination every 30 seconds
and routes its new TCP connections over the first healthy outlet (Wi-Fi `direct`, then iPhone). Everything else
stays on Wi-Fi. Routing is done by [sing-box](https://sing-box.sagernet.org) in TUN mode; the controller only
switches its selectors and never changes persistent network settings.

![MacSDN main window](app/docs/screenshots/main-dark.png)

## Repository layout

| Path | What |
| --- | --- |
| [`app/`](app) | **MacSDN**, the SwiftUI app: status, live traffic, rules editor, menu-bar indicator, installer package |
| [`netsw-rs/`](netsw-rs) | `netsw` controller in Rust: the default engine, bundled in the app |
| [`netsw-py/`](netsw-py) | `netsw` controller in Python: the reference implementation the Rust port is tested against |

## Quick start (app)

Requires macOS 15+, Xcode Command Line Tools, Rust and `sing-box` (`brew install sing-box`).

```sh
cd app
scripts/make-pkg.sh          # builds dist/MacSDN-<version>.pkg
open dist/MacSDN-*.pkg       # installs /Applications/MacSDN.app and the root helper
```

Then open MacSDN, set the iPhone connection in Settings, and press **Up**. See [`app/README.md`](app/README.md)
for what the installer grants, how traffic and health are measured, and how to uninstall.

## Quick start (command line)

```sh
cd netsw-py
./netsw --dry-run --fail github:direct    # simulate an outage, no network changes
./netsw up                                # start the TUN (asks for your password)
./netsw status
./netsw off
```

The Rust engine has the same subcommands (`cd netsw-rs && cargo build --release`). The full controller
documentation, rule format and rollback steps are in [`netsw-py/README.md`](netsw-py/README.md).

## Tests

```sh
(cd netsw-py && python3 -m unittest)     # Python controller
(cd netsw-rs && cargo test)              # Rust port, including golden parity with Python
(cd app && scripts/test.sh)              # app model and parsing
```
