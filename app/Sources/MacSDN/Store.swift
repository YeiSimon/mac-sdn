import AppKit
import Foundation
import NetswKit
import Observation

struct Notice: Identifiable, Equatable {
    let id = UUID()
    let text: String
    let isError: Bool
}

struct CommandOutput: Identifiable {
    let id = UUID()
    let title: String
    let command: String
    let text: String
    let isError: Bool
}

enum TimeWindow: String, CaseIterable, Identifiable {
    case hour = "1h", sixHours = "6h", day = "24h"
    var id: String { rawValue }
    var seconds: TimeInterval {
        switch self {
        case .hour: 3600
        case .sixHours: 6 * 3600
        case .day: 24 * 3600
        }
    }
}

@MainActor @Observable
final class Store {
    static let defaultCheckout = "~/mac-sdn"

    var checkoutPath: String {
        didSet {
            UserDefaults.standard.set(checkoutPath, forKey: "checkoutPath")
            backend = Backend.resolve(checkout: checkoutURL, engine: engine)
            client = NetswClient(runner: backend.runner)
            history = HealthHistory()
            Task { await refreshNow() }
        }
    }
    var pollInterval: Double { didSet { UserDefaults.standard.set(pollInterval, forKey: "pollInterval") } }
    var appearance: String { didSet { UserDefaults.standard.set(appearance, forKey: "appearance") } }
    /// Wireless iPhone proxy URL (http://IP:PORT or socks5://IP:PORT); empty = iPhone over USB.
    var iphoneProxy: String = UserDefaults.standard.string(forKey: "iphoneProxy") ?? "" {
        didSet {
            UserDefaults.standard.set(iphoneProxy.trimmingCharacters(in: .whitespaces), forKey: "iphoneProxy")
            client = NetswClient(runner: backend.runner)
        }
    }
    var showMenuBarText: Bool = UserDefaults.standard.object(forKey: "showMenuBarText") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showMenuBarText, forKey: "showMenuBarText") }
    }
    /// Which netsw runs actions: the bundled Rust binary (default) or the checkout's Python ./netsw.
    var engine: Backend.Engine {
        didSet {
            UserDefaults.standard.set(engine.rawValue, forKey: "engine")
            backend = Backend.resolve(checkout: checkoutURL, engine: engine)
            client = NetswClient(runner: backend.runner)
        }
    }

    private(set) var status: Status?
    private(set) var statusError: String?
    private(set) var events: [LogEvent] = []
    private(set) var lastUpdated: Date?
    private(set) var history = HealthHistory()
    private(set) var inFlight: Set<String> = []
    var localProcessRunning: Bool { !supervised.isEmpty }
    /// Which supervised command the output card shows ("local" or "up").
    private(set) var outputCommand = "local"
    private(set) var localOutput: [String] = []
    var notice: Notice?
    var output: CommandOutput?
    var window: TimeWindow = .hour
    /// Fixed clock for screenshots; nil means live.
    var now: Date?

    private var client: NetswClient
    private var pollTask: Task<Void, Never>?
    private var trafficTask: Task<Void, Never>?

    /// Live traffic from sing-box's local API, sampled every second while netsw runs.
    private(set) var traffic = TrafficMeter()
    private(set) var trafficError: String?

    func loadDemoTraffic(_ meter: TrafficMeter) { traffic = meter }
    private var polling = false
    private var tick = 0
    private var logTail = LogTail(url: URL(fileURLWithPath: "/dev/null"))
    /// Where the last status came from: "files" (direct read) or "netsw status" (fallback).
    private(set) var source = ""
    private var supervised: [String: Process] = [:]
    let demo: Bool

    init(demo: Bool = false) {
        let d = UserDefaults.standard
        let path = d.string(forKey: "checkoutPath") ?? Self.defaultCheckout
        checkoutPath = path
        pollInterval = d.object(forKey: "pollInterval") as? Double ?? 3
        appearance = d.string(forKey: "appearance") ?? "dark"
        let engineChoice = Backend.Engine(rawValue: d.string(forKey: "engine") ?? "") ?? .rust
        engine = engineChoice
        let resolved = Backend.resolve(checkout: URL(fileURLWithPath: (path as NSString).expandingTildeInPath), engine: engineChoice)
        backend = resolved
        client = NetswClient(runner: resolved.runner)
        self.demo = demo
        if !demo { history = Self.loadHistory() ?? HealthHistory() }
    }

    /// The netsw actually in use: the checkout if it has ./netsw, else the copy bundled in the app.
    private(set) var backend: Backend

    var checkoutURL: URL { URL(fileURLWithPath: (checkoutPath as NSString).expandingTildeInPath) }
    var overall: Overall { Overall.from(status: status, error: statusError != nil) }

    /// Short menu-bar text next to the dot: is mac-sdn usable right now?
    var menuBarTitle: String {
        let all = destinations.count
        let good = destinations.filter { $0.condition == .healthy }.count
        switch (overall, mode) {
        case (.off, _): return "SDN off"
        case (.red, .shutdownUnverified): return "SDN check"
        case (.red, _): return statusError != nil ? "SDN error" : "SDN down"
        case (_, .starting): return "SDN starting"
        case (_, .local): return "SDN local"
        case (.green, _): return "SDN"
        default: return all > 0 ? "SDN \(good)/\(all)" : "SDN"
        }
    }
    var destinations: [DestinationStatus] { status?.destinations ?? [] }
    var mode: Mode? { status?.mode }
    var lastSwitches: [String: LogEvent] { Timeline.lastSwitch(events) }
    var clock: Date { now ?? Date() }

    /// Destinations to show: live status first, else whatever pins / history know about.
    var destinationNames: [String] {
        if !destinations.isEmpty { return destinations.map(\.name) }
        let names = Set(history.samples.keys).union(status.map { Array($0.savedPins.keys) } ?? [])
        return names.sorted()
    }

    // MARK: Polling

    func start() {
        guard pollTask == nil, !demo else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.poll()
                try? await Task.sleep(for: .seconds(max(1, self.pollInterval)))
            }
        }
        trafficTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.pollTraffic()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func pollTraffic() async {
        guard let m = mode, m == .tun || m == .local || m == .starting else {
            if traffic.latest != nil { traffic.reset() }
            trafficError = nil
            return
        }
        do {
            let snap = try await TrafficEndpoint.read(root: backend.root).fetch()
            traffic.record(snap, at: Date())
            trafficError = nil
        } catch {
            trafficError = "sing-box API not reachable yet"
        }
    }

    func refreshNow() async {
        tick = 0
        await poll()
    }

    /// Never overlaps: a manual refresh during a scheduled poll is skipped.
    private func poll() async {
        guard !polling, !demo else { return }
        polling = true
        defer { polling = false }
        do {
            // Read generated/ directly; fall back to `netsw status` only if the files cannot be read.
            let s: Status
            do {
                s = try StateReader(root: backend.root).status()
                source = "files"
            } catch {
                s = try await client.status()
                source = "netsw status"
            }
            status = s
            statusError = nil
            let before = history
            history.record(s, at: Date())
            if history != before { saveHistory() }
        } catch {
            statusError = "\(error)"
        }
        // Only bytes appended to switch.log since the last poll are read.
        if logTail.url != StateReader(root: backend.root).state.appendingPathComponent("switch.log") {
            logTail = LogTail(url: StateReader(root: backend.root).state.appendingPathComponent("switch.log"))
        }
        if logTail.refresh() || events.count != logTail.events.count { events = logTail.events }
        tick += 1
        lastUpdated = Date()
        if !supervised.isEmpty { readSupervisedOutput() }
    }

    // MARK: Actions

    func isBusy(_ key: String) -> Bool { inFlight.contains(key) }

    private func perform(_ key: String, success: ((String) -> String)? = nil,
                         _ body: @escaping () async throws -> String) async {
        guard !inFlight.contains(key) else { return }
        inFlight.insert(key)
        defer { inFlight.remove(key) }
        do {
            let out = try await body()
            notice = Notice(text: success?(out) ?? (out.isEmpty ? "\(key): done" : out), isError: false)
        } catch {
            notice = Notice(text: "\(key): \(error)", isError: true)
        }
        await refreshNow()
    }

    private func showOutput(_ key: String, title: String, command: String,
                            _ body: @escaping () async throws -> String) async {
        guard !inFlight.contains(key) else { return }
        inFlight.insert(key)
        defer { inFlight.remove(key) }
        do {
            output = CommandOutput(title: title, command: command, text: try await body(), isError: false)
        } catch {
            output = CommandOutput(title: title, command: command, text: "\(error)", isError: true)
        }
        await refreshNow()
    }

    func off() async { await perform("off") { try await self.client.off() } }

    func pin(_ dest: String, _ outlet: String) async {
        await perform("pin \(dest)", success: { _ in "Pinned \(dest) to \(outlet)" }) {
            try await self.client.pin(dest, to: outlet); return ""
        }
    }

    func unpin(_ dest: String) async {
        await perform("unpin \(dest)", success: { _ in "Unpinned \(dest)" }) {
            try await self.client.unpin(dest); return ""
        }
    }

    func remove(_ dest: String) async {
        rulesWrittenAt = Date()
        await perform("remove \(dest)") { try await self.client.remove(dest) }
        await loadRules()
    }

    // MARK: Rules (create / read / update / delete through netsw; the app never writes YAML itself)

    private(set) var rules: RulesDocument?
    private(set) var rulesError: String?
    private(set) var rulesWrittenAt: Date?

    func loadRules() async {
        if demo { return }
        guard let rc = backend.rulesClient else {
            rulesError = "Rules editing needs the bundled Rust netsw. Build the app with scripts/build.sh."
            return
        }
        do {
            rules = try await rc.rules()
            rulesError = nil
        } catch {
            rulesError = "\(error)"
        }
    }

    /// Saves a new or changed destination. Returns an error message, or nil on success.
    func saveDestination(_ draft: DestinationDraft, replacing original: RulesDocument.Destination?) async -> String? {
        await writeRules { rc in
            let out = try await rc.save(draft, replacing: original)
            self.notice = Notice(text: out.isEmpty ? "Saved \(draft.id)" : out, isError: false)
        }
    }

    func deleteDestination(_ id: String) async -> String? {
        await writeRules { _ in
            _ = try await self.client.remove(id)
            self.notice = Notice(text: "Removed \(id)", isError: false)
        }
    }

    func saveIntranet(_ text: String) async -> String? {
        let list = text.replacingOccurrences(of: "，", with: ",").split(whereSeparator: { $0 == "," || $0.isWhitespace })
            .map { $0.lowercased() }
        return await writeRules { rc in
            try await rc.setIntranet(list)
            self.notice = Notice(text: "Saved intranet suffixes", isError: false)
        }
    }

    private func writeRules(_ body: @escaping (NetswClient) async throws -> Void) async -> String? {
        guard let rc = backend.rulesClient else { return "Rules editing needs the bundled Rust netsw." }
        guard !inFlight.contains("rules") else { return "Another rules change is still running." }
        inFlight.insert("rules")
        defer { inFlight.remove("rules") }
        rulesWrittenAt = Date()
        var failure: String?
        do { try await body(rc) } catch { failure = "\(error)" }
        await loadRules()
        await refreshNow()
        return failure
    }

    /// A running controller reloads rules.local.yaml within seconds; it logs "reload skipped" if it could not.
    var reloadSkippedSinceRulesWrite: LogEvent? {
        guard let since = rulesWrittenAt?.addingTimeInterval(-2) else { return nil }
        return events.last { $0.timestamp >= since && $0.message.hasPrefix("reload skipped") }
    }

    func check(_ dest: String) async {
        await showOutput("check \(dest)", title: "Check \(dest)", command: "netsw check \(dest)") {
            try await self.client.check(dest)
        }
    }

    func testLinks() async {
        await showOutput("test-links", title: "Test links", command: "netsw test-links") { try await self.client.testLinks() }
    }

    func upCheck() async {
        await showOutput("up --check", title: "Preflight", command: "netsw up --check") { try await self.client.upCheck() }
    }

    func dryRun(_ failing: [String]) async {
        let cmd = (["netsw", "--dry-run"] + failing.flatMap { ["--fail", $0] }).joined(separator: " ")
        await showOutput("dry-run", title: "Dry run", command: cmd) { try await self.client.dryRun(failing: failing) }
    }

    // MARK: up / local

    /// `netsw up` asks for administrator authentication with `sudo -v` (needs a TTY) and may ask for intranet
    /// suffixes on first launch, then stays in the foreground. It is opened in Terminal; the app never sees a password.
    nonisolated static func upScript(for backend: Backend) -> String {
        """
        #!/bin/zsh -l
        # Generated by MacSDN. Starts the Wi-Fi + iPhone TUN in this window. Ctrl-C or `netsw off` stops it.
        cd \(shellQuote(backend.root.path)) || exit 1
        \(backend.environment.map { "export \($0.key)=\(shellQuote($0.value))" }.joined(separator: "\n"))
        exec \(backend.executableForShell) up

        """
    }

    func openUpInTerminal() {
        let script = Self.upScript(for: backend)
        do {
            let url = try Self.supportDirectory().appendingPathComponent("netsw-up.command")
            try script.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
            NSWorkspace.shared.open([url], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration())
            notice = Notice(text: "Opened Terminal for `netsw up`. Authenticate there; status updates here.", isError: false)
        } catch {
            notice = Notice(text: "Could not open Terminal: \(error.localizedDescription)", isError: true)
        }
    }

    /// Installed by MacSDN.pkg: lets `netsw up` start sing-box as root with no password or Terminal.
    static let helperPath = "/Library/PrivilegedHelperTools/mac-sdn/netsw"
    var helperInstalled: Bool { backend.engine == .rust && FileManager.default.fileExists(atPath: Self.helperPath) }

    /// Up: in the background when the installer's helper is present, otherwise in Terminal (sudo needs a TTY).
    func isSupervising(_ command: String) -> Bool { supervised[command] != nil }

    func up() {
        if helperInstalled { startSupervised("up") } else { openUpInTerminal() }
    }

    func startLocal() { startSupervised("local") }

    /// `netsw local` (no privileges) and, with the helper, `netsw up` run supervised by the app. Output goes to a
    /// file (not a pipe) so the controller survives quitting the app; stop it with Off (`netsw off`).
    private func startSupervised(_ command: String) {
        guard supervised[command] == nil else { return }
        do {
            let logURL = try Self.supportDirectory().appendingPathComponent("\(command)-output.txt")
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
            let handle = try FileHandle(forWritingTo: logURL)
            let p = backend.runner.makeProcess([command])
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = handle
            p.standardError = handle
            p.terminationHandler = { [weak self] proc in
                let code = proc.terminationStatus
                Task { @MainActor in self?.supervisedEnded(command, code) }
            }
            try p.run()
            supervised[command] = p
            outputCommand = command
            localOutput = []
            notice = Notice(text: "Started `netsw \(command)` (pid \(p.processIdentifier)).", isError: false)
        } catch {
            notice = Notice(text: "Could not start netsw \(command): \(error.localizedDescription)", isError: true)
        }
        Task { await refreshNow() }
    }

    private func supervisedEnded(_ command: String, _ code: Int32) {
        supervised[command] = nil
        outputCommand = command
        readSupervisedOutput()
        let last = localOutput.last ?? ""
        notice = Notice(text: code == 0 ? "netsw \(command) exited." : "netsw \(command) exited (\(code)). \(last)",
                        isError: code != 0)
        Task { await refreshNow() }
    }

    private func readSupervisedOutput() {
        guard let url = try? Self.supportDirectory().appendingPathComponent("\(outputCommand)-output.txt"),
              let data = try? Data(contentsOf: url) else { return }
        let tail = data.suffix(8192)
        localOutput = Array(String(decoding: tail, as: UTF8.self).split(whereSeparator: \.isNewline).suffix(40).map(String.init))
    }

    func openRules() {
        let fm = FileManager.default
        let candidates = ["rules.local.yaml", "rules.dual.yaml", "rules.yaml"].map { backend.root.appendingPathComponent($0) }
        guard let url = candidates.first(where: { fm.fileExists(atPath: $0.path) }) else {
            notice = Notice(text: "No rules file in \(backend.root.path)", isError: true)
            return
        }
        let textEdit = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        if let app = NSWorkspace.shared.urlForApplication(toOpen: url) {
            NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        } else {
            NSWorkspace.shared.open([url], withApplicationAt: textEdit, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    func revealCheckout() { NSWorkspace.shared.activateFileViewerSelecting([backend.root]) }

    // MARK: Timeline

    func segments(for name: String) -> [Segment] {
        let to = clock
        let names = destinationNames
        let fromLog = Timeline.samples(fromLog: events, destinations: names)[name] ?? []
        return Timeline.segments(log: fromLog, observed: history.samples(for: name),
                                 from: to.addingTimeInterval(-window.seconds), to: to)
    }

    // MARK: Persistence

    nonisolated static func supportDirectory() throws -> URL {
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        let dir = base.appendingPathComponent("MacSDN", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return dir
    }

    private static func loadHistory() -> HealthHistory? {
        guard let url = try? supportDirectory().appendingPathComponent("history.json"),
              let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(HealthHistory.self, from: data)
    }

    private func saveHistory() {
        guard let url = try? Self.supportDirectory().appendingPathComponent("history.json") else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try? encoder.encode(history).write(to: url, options: .atomic)
    }

    // MARK: Demo

    func loadDemoRules(_ doc: RulesDocument) { rules = doc }

    func loadDemo(status: Status, events: [LogEvent], history: HealthHistory, now: Date) {
        self.status = status
        self.events = events
        self.history = history
        self.now = now
        self.lastUpdated = now
    }

    /// Quick diagnostics for Settings: where netsw's dependencies resolve in the login shell.
    func resolveTools() async -> String {
        let r = await ShellRunner(checkout: backend.root, executable: "/bin/sh", environment: backend.environment)
            .run(["-c", "for t in python3 sing-box; do printf '%s: ' $t; command -v $t || echo 'not found'; done; python3 -c 'import yaml; print(\"PyYAML:\", yaml.__version__)' 2>&1 | tail -1"], timeout: 10)
        return (r.stdout + r.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
