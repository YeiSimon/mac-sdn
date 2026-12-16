# mac-sdn

A local controller for new TCP connections on this Mac.

```text
rules.yaml + pins --> netsw --> one sing-box selector per resource
                        ^                 |  loopback Clash API
                        |                 v
                 health probes      sing-box TUN
                 per outlet          |-- private, lab, intranet --> direct
                                     |-- listed host or network + port
                                     |     --> direct / WARP / AP01 / iPhone USB
                                     '--- everything else --> direct
```

Start offline. Simulate an outage with no network, configuration writes or
background processes. Live operation requires explicit intranet review,
outlet credentials and a separate user-authorized privileged TUN process.
Only sing-box owns temporary routes. No system proxy or persistent network
settings. The controller owns one foreground SSH tunnel and closes the
TUN supervisor's input on shutdown.

Every 30 seconds, choose the first reachable outlet for each resource.
Prefer direct again on recovery. If all fail, return to direct. A pin
overrides health until removed. Private traffic takes precedence even
over pins. Domain rules use visible TLS SNI or HTTP Host. Unknown names
and opaque traffic default to direct unless an explicit IP rule matches.

## Start the Wi-Fi + iPhone TUN

With Python 3.11+, PyYAML and sing-box installed, Wi-Fi first in service
order and iPhone USB connected, run one command in your own terminal.

```sh
./netsw up
```

This uses `rules.dual.yaml` on first launch. It lists github.com,
token.example.net, api.example.org and www.cloudflare.com on TCP
443. Only these exact hosts can switch to cellular. No WARP or SSH
credentials are required. Inspect the list before authorizing startup.
Existing local profiles are preserved. For a full multi-outlet policy use
the advanced `run` command below.

The first launch asks for internal suffixes separated by commas. Press
Enter only if there are no additional intranet suffixes. It saves the
reviewed list in ignored `rules.local.yaml`. macOS prompts for administrator
authentication via `sudo -v` if needed. Only the supervisor and sing-box
run elevated. Run this only from a trusted checkout with a trusted binary.

The controller sends three HTTPS requests to Cloudflare over normal
sockets, switching only the trace selector. Look for
`TUN verified: direct -> iphone -> direct` followed by `started (tun)`.
Dual mode uses the gVisor stack. A connection error or timeout gets one
retry on that leg. Check `./netsw log` for the exit and timeout stage.
If verification still fails, the supervisor removes the TUN. When switching
from local mode, netsw restores that mode in the foreground after clean
shutdown. Keep that terminal open. Local mode does not capture Chrome.
A deliberate stop does not trigger recovery. No public IPs are logged. Keep
the terminal open. Use `./netsw status` or `./netsw log` in another shell.
Ctrl-C or `./netsw off` stops the foreground session. See rollback below.

`./netsw up --check` validates the two scoped routes, the default exit and
the generated config without starting TUN or requesting privileges. It
does not establish that real traffic can pass. Check mobile data usage
if you leave health probes running.

## Run the controller without TUN

With reviewed local dual rules, run `./netsw local` as your regular user.
It runs sing-box and the controller together. Only authenticated loopback
clients use these routes. No system routes, DNS or browser settings change.
The controller checks both paths every 30 seconds, including mobile data.
For example, in a second terminal run the following.

```sh
./netsw status
./netsw check github
./netsw off
```

The check command sends a verified HTTPS HEAD through the active selector
on 127.0.0.1:19085. Local mode does not capture ordinary Chrome traffic.
To switch to TUN, run `./netsw up` in your terminal. It waits for successful
preflight and administrator authentication before stopping local mode and
starting the TUN supervisor. No login item or persistent service is installed.

## Start offline

Use Python 3.11+ on macOS. Run these commands from this netsw-py directory.

```sh
python3 -m venv .venv
source .venv/bin/activate
python3 -m pip install -r requirements.txt
./netsw --dry-run --fail tokens:direct
./netsw --dry-run --fail github:direct --fail github:warp
python3 -m unittest
```

Expect only UbiLink to switch to WARP in the first example and only
GitHub to switch to AP01 in the second. The simulation assumes all
unmentioned paths are healthy and starts unpinned on direct each time.
No DNS, sockets, subprocesses, state writes or credentials are needed by
the simulator. Tests use the tracked example and a harmless sleep process
for the supervisor check. To include offline config validation, use
`SING_BOX="$(command -v sing-box)" python3 -m unittest`.

## Wi-Fi and iPhone USB together

Keep Wi-Fi first in macOS network service order. Connect the phone with
Personal Hotspot enabled. In System Settings → Network → iPhone USB →
Details, turn off **Disable Unless Needed** (如有需要才啟用) to keep both
links active. This setting persists outside netsw. To restore standby
behavior, turn it back on. Even health checks consume mobile data.

With sing-box installed and netsw stopped, verify both exits on this Mac.

```sh
./netsw test-links
```

The test contacts Cloudflare three times using a temporary selector
(direct → iPhone → direct). It checks for two distinct public IPs and
the return to the initial one without displaying them. It uses authenticated
loopback listeners, starts no TUN or SSH, and leaves user pins alone.
Shared or rotating egress addresses can make the result inconclusive.

In the full example only GitHub uses the phone, as the last fallback.
Try this offline before creating a local override.

```sh
./netsw --dry-run --fail github:direct --fail github:warp --fail github:ap01
```

After launching the dual profile, these commands select the phone for
new GitHub TCP 443 connections and return to automatic selection.

```sh
./netsw pin github iphone
./netsw status
./netsw unpin github
```

The controller discovers the macOS iPhone USB hardware port at startup
and binds only the `iphone` outlet to it. A missing or ambiguous hardware
port stops generation. Restart if the device name changes. A failed phone
probe returns an iPhone pin to direct at the next completed check. The
pin resumes on recovery. Existing connections may need reopening.
`direct` follows the macOS default, which can itself become cellular
if Wi-Fi disconnects. DNS continues to use the system resolver.

## Access example.com

The exact hostname `example.com` has a separate direct-only rule,
`example-root`. No Chrome proxy is required. If HTTPS certificate
verification fails, ask the network administrator to verify the inspection
policy and certificate chain before using the site.

## Try www.*.example.com

Run `./netsw --dry-run --fail example:direct` to simulate a direct outage.
Add `--fail example:warp` to simulate falling back to AP01.

The `example` rule covers TCP 443 for exactly one label between `www` and
`example.com`. For example, `www.demo.example.com` matches. Neither
`www.example.com` nor `www.a.b.example.com` matches. All matching names
share one selector, one pin and one health result.

For live use, follow the review steps below and replace `probe: null` in
`rules.local.yaml` with a real approved matching hostname, without the
scheme, path or wildcard. If you already have local rules, copy only the
`example` block from `rules.yaml`. Generation and startup require a probe
for each wildcard. Remove the block if you do not want this group.
For independent health decisions, replace the wildcard with individual
exact host rules.

## Review routing before use

Copy `rules.yaml` to `rules.local.yaml` once. This ignored file replaces
the example for every CLI command. Add the company's internal DNS suffixes
to `intranet` as bare names, including any public-looking internal zones.
Review all six examples and remove any resource or outlet without company
approval. Set `intranet_reviewed: true` only after confirming the list.
Generation and live operation require that flag. Intentional security blocks
must stay in force. A reachability test cannot tell why a connection failed.

To add a service, insert a row like this under `destinations` in the local
file, using the actual approved hostname.

```yaml
  reports: {host: reports.example.com, port: 443, outlets: [direct, warp]}
```

IDs start with a lowercase letter. Use unique outlet names and include
direct. Order determines preference. For an IP, use a literal as `host`
and optionally add `cidr` containing that probe address. The entire CIDR
on that TCP port shares the result, so use the narrowest possible range.
An IP without a CIDR matches only that address. Restart after rule changes.

- The example covers token.example.net, github.com and
  api.example.org on TCP 443, plus 93.184.215.14 on TCP 30022. Other
  GitHub hosts, SSH on other ports, QUIC and other UDP remain direct.
- Private and special networks are excluded from the TUN and matched first
  in the routing table. Protected names include local, lan, internal, the
  intranet list and lab hosts. Exact domain rules precede IP rules.
  Names require visible TLS SNI or HTTP Host. Hidden names (including ECH)
  cannot be distinguished on a shared IP, so never include an intranet or
  lab address in an IP rule. DNS stays with macOS.
- Each cycle checks one public address per resource, preferring IPv4.
  Mixed private/public answers or lookup failure force direct even with
  a pin. HTTPS checks verify a TLS handshake, not application credentials
  or HTTP status. Use TLS for names and IP port 443. Other IP services
  must send a banner first. The h100 checks only read a byte, with checks
  spaced six seconds apart. No SSH authentication to h100.
- A failed AP01 master stays down until a manual restart. An unavailable
  master overrides an AP01 pin to direct. Other pins can select a failed
  path. Existing connections may need reopening after a switch.

## Prepare live mode yourself

1. Install the official [sing-box release](https://github.com/SagerNet/sing-box/releases/tag/v1.14.9)
   for your Mac with WireGuard and Clash API support. The example passed
   schema validation on 1.14.9. Verify the binary and its absolute path.
   See [TUN DNS settings](https://github.com/SagerNet/sing-box/blob/v1.14.9/docs/configuration/inbound/tun.md)
   and [WireGuard endpoint fields](https://github.com/SagerNet/sing-box/blob/v1.14.9/docs/configuration/endpoint/wireguard.md).
2. If using WARP, choose one backend. For the official desktop app,
   follow [Local proxy](https://developers.cloudflare.com/warp-client/warp-modes/#local-proxy)
   and skip the WireGuard setup below. Record the original WARP mode and
   proxy port first. If approved, open Preferences → Advanced → Configure
   Proxy, set an unused port such as 40000 and select Local proxy in
   WARP Settings. Keep the system and Chrome proxy settings unchanged.
   Check the local listener before starting TUN.

   ```sh
   curl --max-time 10 --noproxy "" --socks5-hostname 127.0.0.1:40000 https://www.cloudflare.com/cdn-cgi/trace | grep '^warp='
   ```

   Look for `warp=on` or `warp=plus`. Use the same port for **both**
   `./netsw generate --warp-proxy-port 40000` and
   `./netsw run --warp-proxy-port 40000 -- ...` with the launcher below.
   This option requires no wgcf profile. Only use a trusted local listener.
   The app runs independently. After `./netsw off`, restore WARP's previous
   mode and proxy settings manually. For DNS over TLS, use `warp-cli mode dot`.

   For the built-in WireGuard backend, obtain an approved single-peer profile.
   Store it at `secrets/wgcf-profile.conf` with mode 0600. If authorized to
   register a new account using the [unofficial wgcf tool](https://github.com/ViRb3/wgcf),
   install it first, then run the following once. Keep the account file
   inside the private directory. Do not display or share either file.

   ```sh
   (umask 077 && mkdir -p secrets && cd secrets && wgcf register && wgcf generate)
   chmod 600 secrets/wgcf-profile.conf
   ```

   The loader reads Address, PrivateKey, PublicKey and Endpoint. It resolves
   the endpoint during generation and requires a public IP. No wg-quick
   hooks or profile DNS settings are applied.
3. If using AP01, configure the local OpenSSH alias `ap01` with a trusted
   host key and noninteractive authentication. Use a dedicated alias with
   no extra forwards, remote commands or backgrounding. No remote changes.
   SSH opens one loopback SOCKS listener on 19080. Local processes can
   use that unauthenticated socket, so use it only on a trusted Mac.
   The checker uses authenticated loopback HTTP ports 19081–19084 and
   the controller uses the token-protected Clash API on 19090.
4. Run `./netsw generate` for a private snapshot. This does not start
   sing-box. Validate it without printing potentially sensitive diagnostics.

   ```sh
   sing-box check -c generated/config.json >/dev/null 2>&1 && echo valid
   ```

   Only proceed if it prints `valid`. The snapshot contains credentials.
   Delete it when finished. Live mode generates a fresh private file.
   Never commit secrets, generated files or local rules, even with force-add.

## Advanced launcher and rollback

Only the operator should run this section. Use a trusted checkout and
review `tun.sh`, the launcher and binary before granting privileges.
Check for conflicts with VPNs and the TUN subnets 172.31.255.0/30 and
fdfe:abcd:1234::/126. Record the current routes and proxy settings first.

```sh
netstat -rn
scutil --proxy
sudo -v
./netsw run -- /usr/bin/sudo -n /bin/sh "$PWD/tun.sh" "$(command -v sing-box)"
```

Leave the controller in the foreground as your normal user. Only the
supervisor and sing-box run elevated. The launcher must accept the appended
config path and keep stdin connected to the controller. If privilege
validation fails, check local policy and the credential timestamp.
Do not launch the snapshot separately, as netsw cannot stop unrelated
instances. Use these commands in a second terminal with the venv active.

```sh
./netsw status
./netsw pin tokens direct
./netsw unpin tokens
./netsw log
./netsw off
./netsw status
netstat -rn
scutil --proxy
```

Status shows the last completed checks and saved pins. Pins survive
shutdown and take effect after the first check. Switches are recorded in
`generated/switch.log`. Ctrl-C also requests shutdown. The controller
closes its pipe, the supervisor terminates and waits for its own sing-box
child, and the controller stops its SSH master and removes the live config.
Closing the TUN releases its routes. No system proxy, native DNS setting,
launch agent or extension is installed. Compare the default and LAN routes
and proxy settings with the baseline. Verify normal LAN access.

If shutdown is unverified, do not restart blindly. Check Activity Monitor
for this checkout's sing-box process using `generated/live.json` and SSH
master using `generated/ap.sock`. Quit only those specific processes,
verify route restoration and then clear the stale `generated/unclean`
marker and any leftover live config. A forced controller kill can leave
the independent SSH master running. A real privileged routing and rollback
test remains an operator step.

## Open questions

- Which company intranet suffixes and public lab addresses need protection?
- Are all six resources and the selected alternate paths approved? Which failures
  represent intentional firewall policy and must remain direct?
- Is the staging alias `ap01` correct, and is an approved WARP profile available?
