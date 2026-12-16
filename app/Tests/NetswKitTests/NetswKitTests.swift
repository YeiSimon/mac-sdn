import Foundation
import Testing
@testable import NetswKit

func fixture(_ name: String) throws -> String {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: nil, subdirectory: "Fixtures"))
    return try String(contentsOf: url, encoding: .utf8)
}

/// Replays recorded outputs keyed by the joined argument list.
struct FixtureRunner: CommandRunner {
    var outputs: [String: CommandResult]
    let calls = CallLog()
    func run(_ args: [String], timeout: TimeInterval) async -> CommandResult {
        calls.append(args)
        return outputs[args.joined(separator: " ")] ?? CommandResult(exitCode: 2, stdout: "", stderr: "unexpected \(args)")
    }
}

final class CallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [[String]] = []
    func append(_ a: [String]) { lock.lock(); items.append(a); lock.unlock() }
    var all: [[String]] { lock.lock(); defer { lock.unlock() }; return items }
}

@Suite struct StatusParsing {
    @Test func recordedTunStatus() throws {
        let s = try StatusParser.parse(try fixture("status_tun.txt"))
        #expect(s.mode == .tun)
        #expect(s.destinations.map(\.name) == ["github", "tokens", "games", "trace", "example", "example-www"])
        #expect(s.destinations[0] == DestinationStatus(name: "github", outlet: "direct", health: .outlets(["direct"]), pin: nil))
        #expect(s.destinations[4].health == .outlets([]))
        #expect(s.destinations[4].condition == .down)
        #expect(s.savedPins.isEmpty)
        #expect(Overall.from(status: s, error: false) == .amber)
    }

    @Test func localWithPinsPendingAndNull() throws {
        let s = try StatusParser.parse(try fixture("status_local_pins.txt"))
        #expect(s.mode == .local)
        let byName = Dictionary(uniqueKeysWithValues: s.destinations.map { ($0.name, $0) })
        #expect(byName["github"]?.pin == "iphone")
        #expect(byName["github"]?.condition == .healthy)  // pinned to a healthy outlet
        #expect(byName["tokens"]?.condition == .degraded)  // on fallback
        #expect(byName["trace"]?.health == .pending)
        #expect(byName["trace"]?.condition == .unknown)
        #expect(byName["h100"]?.health == .unavailable)
        #expect(byName["h100"]?.condition == .down)
        #expect(s.savedPins == ["github": "iphone", "example-www": "dir'ect"])
    }

    @Test(arguments: [
        ("status_off.txt", Mode.off, Overall.off),
        ("status_unverified.txt", Mode.shutdownUnverified, Overall.red),
        ("status_starting.txt", Mode.starting, Overall.amber),
    ])
    func stoppedStates(file: String, mode: Mode, overall: Overall) throws {
        let s = try StatusParser.parse(try fixture(file))
        #expect(s.mode == mode)
        #expect(s.destinations.isEmpty)
        #expect(Overall.from(status: s, error: false) == overall)
    }

    @Test func unknownFirstLine() throws {
        #expect(StatusParser.parseMode("running (warp)") == .unknown("running (warp)"))
        #expect(throws: ParseError.empty) { try StatusParser.parse("\n\n") }
    }

    @Test func greenWhenAllHealthyOnTun() {
        let s = Status(mode: .tun, destinations: [
            .init(name: "a", outlet: "direct", health: .outlets(["direct", "iphone"]), pin: nil),
        ], savedPins: [:])
        #expect(Overall.from(status: s, error: false) == .green)
        #expect(Overall.from(status: s, error: true) == .red)
        #expect(Overall.from(status: nil, error: true) == .red)
    }

    @Test func pythonDictRepr() throws {
        #expect(try PythonDict.parseStringDict("{}") == [:])
        #expect(try PythonDict.parseStringDict("{'a': 'b', 'c-d': 'e'}") == ["a": "b", "c-d": "e"])
        #expect(throws: ParseError.self) { try PythonDict.parseStringDict("{'a': None}") }
    }
}

@Suite struct LogParsing {
    @Test func recordedLog() throws {
        let events = LogParser.parse(try fixture("log.txt"))
        #expect(events.count == 62)
        let switches = events.compactMap { e -> (String, String, String, String)? in
            if case .outletSwitch(let d, let f, let t, let r) = e.kind { return (d, f, t, r) }
            return nil
        }
        #expect(!switches.isEmpty)
        #expect(switches.allSatisfy { $0.0 != "TUN" })
        let last = try #require(events.last)
        #expect(last.kind == .outletSwitch(dest: "example-www", from: "iphone", to: "direct", reason: "all failed"))
        #expect(last.isFailure)
        #expect(events.contains { $0.kind == .started("tun") })
        #expect(events.contains { $0.kind == .stopped })
        // "TUN verified: direct -> iphone -> direct" is not a switch.
        let verified = try #require(events.first { $0.message.hasPrefix("TUN verified") })
        #expect(verified.kind == .other)
    }

    @Test func keepsTail() throws {
        let events = LogParser.parse(try fixture("log.txt"), keepLast: 5)
        #expect(events.count == 5)
    }

    @Test func dateWithOffset() throws {
        let e = try #require(LogParser.parseLine("2026-12-15T17:27:26+08:00 example iphone -> direct (all failed)"))
        #expect(e.timestamp == Date(timeIntervalSince1970: 1_797_326_846))
        #expect(LogParser.parseLine("garbage line") == nil)
    }

    @Test func lastSwitchPerDestination() throws {
        let events = LogParser.parse(try fixture("log.txt"))
        let last = Timeline.lastSwitch(events)
        #expect(last["example"]?.message == "example iphone -> direct (all failed)")
        #expect(last.keys.allSatisfy { !$0.isEmpty })
    }
}

@Suite struct History {
    @Test func recordsOnlyChanges() {
        var h = HealthHistory()
        let t0 = Date(timeIntervalSince1970: 0)
        let healthy = Status(mode: .tun, destinations: [.init(name: "a", outlet: "direct", health: .outlets(["direct"]), pin: nil)], savedPins: [:])
        let failing = Status(mode: .tun, destinations: [.init(name: "a", outlet: "direct", health: .outlets([]), pin: nil)], savedPins: [:])
        h.record(healthy, at: t0)
        h.record(healthy, at: t0 + 3)
        h.record(failing, at: t0 + 6)
        h.record(Status(mode: .off, destinations: [], savedPins: [:]), at: t0 + 9)
        #expect(h.samples(for: "a").map(\.condition) == [.healthy, .down, .unknown])
    }

    @Test func segmentsFromLogThenObserved() throws {
        let events = LogParser.parse(try fixture("log.txt"))
        let names = ["example"]
        let log = Timeline.samples(fromLog: events, destinations: names)["example"] ?? []
        #expect(!log.isEmpty)
        let end = try #require(events.last?.timestamp)
        let observed = [HealthSample(time: end + 60, condition: .healthy, outlet: "direct")]
        let segs = Timeline.segments(log: log, observed: observed, from: end - 3600 * 6, to: end + 120)
        #expect(segs.last?.condition == .healthy)
        #expect(segs.contains { $0.condition == .down })
        #expect(segs.contains { $0.condition == .degraded })
        for (a, b) in zip(segs, segs.dropFirst()) { #expect(a.end <= b.start) }
    }
}

@Suite struct Client {
    @Test func statusAndLogThroughRunner() async throws {
        let runner = FixtureRunner(outputs: [
            "status": .init(exitCode: 0, stdout: try fixture("status_tun.txt"), stderr: ""),
            "log": .init(exitCode: 0, stdout: try fixture("log.txt"), stderr: ""),
        ])
        let client = NetswClient(runner: runner)
        #expect(try await client.status().mode == .tun)
        #expect(try await client.log(keepLast: 10).count == 10)
    }

    @Test func surfacesSanitizedError() async throws {
        let runner = FixtureRunner(outputs: [
            "check github": .init(exitCode: 1, stdout: "", stderr: try fixture("check_not_local.stderr.txt")),
            "pin github warp": .init(exitCode: 1, stdout: "", stderr: try fixture("error_keyerror.stderr.txt")),
        ])
        let client = NetswClient(runner: runner)
        await #expect(throws: NetswError.command("check requires local mode")) { try await client.check("github") }
        do {
            try await client.pin("github", to: "warp")
            Issue.record("expected error")
        } catch let NetswError.command(text) {
            #expect(text.hasPrefix("netsw: KeyError."))
        }
    }

    @Test func buildsArguments() async throws {
        let runner = FixtureRunner(outputs: [
            "edit reports --new --host=reports.example.com --port=8443 --outlets=direct,iphone --probe=": .init(exitCode: 0, stdout: "added reports\n", stderr: ""),
            "--dry-run --fail github:direct": .init(exitCode: 0, stdout: try fixture("dryrun.txt"), stderr: ""),
            "unpin github": .init(exitCode: 0, stdout: "", stderr: ""),
        ])
        let client = NetswClient(runner: runner)
        #expect(try await client.save(DestinationDraft(id: "reports", host: "Reports.example.com ", port: 8443), replacing: nil) == "added reports")
        #expect(try await client.dryRun(failing: ["github:direct"]).hasPrefix("github: would switch direct -> iphone"))
        try await client.unpin("github")
        #expect(runner.calls.all.count == 3)
    }

    @Test func rejectsBadInputBeforeRunning() async {
        let runner = FixtureRunner(outputs: [:])
        let client = NetswClient(runner: runner)
        await #expect(throws: NetswError.self) { try await client.pin("--help", to: "direct") }
        await #expect(throws: NetswError.self) { try await client.save(DestinationDraft(id: "Bad", host: "x.com"), replacing: nil) }
        await #expect(throws: NetswError.self) { try await client.save(DestinationDraft(id: "ok", host: "-x.com"), replacing: nil) }
        await #expect(throws: NetswError.self) { try await client.save(DestinationDraft(id: "ok", host: "9.9.9.9"), replacing: nil) }
        await #expect(throws: NetswError.self) { try await client.save(DestinationDraft(id: "iphone", host: "x.com"), replacing: nil) }
        await #expect(throws: NetswError.self) { try await client.save(DestinationDraft(id: "ok", host: "api.*.x.com"), replacing: nil) }
        await #expect(throws: NetswError.self) { try await client.setIntranet(["--help"]) }
        #expect(runner.calls.all.isEmpty)
    }

    @Test func shellRunnerPassesArgsVerbatim() async throws {
        // Uses /bin/echo as the "netsw" executable to prove args are not shell-interpolated.
        let runner = ShellRunner(checkout: URL(fileURLWithPath: "/"), executable: "/bin/echo")
        let r = await runner.run(["a b", "$HOME", "; rm -rf x"], timeout: 10)
        #expect(r.ok)
        #expect(r.stdout == "a b $HOME ; rm -rf x\n")
        let slow = ShellRunner(checkout: URL(fileURLWithPath: "/"), executable: "/bin/sleep")
        let t = await slow.run(["5"], timeout: 0.5)
        #expect(t.timedOut)
    }
}
