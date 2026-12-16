import Foundation
import Testing
@testable import NetswKit

@Suite struct RulesTests {
    @Test func decodesNetswRules() throws {
        let doc = try RulesDocument.parse(try fixture("rules.txt"))
        #expect(doc.file == "rules.local.yaml")
        #expect(doc.editable)
        #expect(doc.intranet == ["corp.example", "lab.example"])
        #expect(doc.destinations.map(\.id) == ["github", "tokens", "games", "trace", "demo"])
        let demo = try #require(doc.destinations.last)
        #expect(demo.isWildcard && demo.probe == "www.demo.example.com" && demo.port == 8443)
        #expect(doc.destinations[3].isTrace)
        #expect(doc.error == nil && doc.dualProblem == nil)
        let unset = try RulesDocument.parse(try fixture("rules_unset.txt"))
        #expect(!unset.editable && unset.file == "rules.dual.yaml" && !unset.intranetReviewed)
    }

    @Test func editAndRenameKeepWildcardProbe() async throws {
        let original = RulesDocument.Destination(id: "demo", host: "www.*.example.com", port: 8443,
                                                 outlets: ["direct", "iphone"], probeSet: true, probe: "www.demo.example.com")
        var draft = DestinationDraft(original)
        #expect(draft.problem == nil)
        draft.id = "demo2"
        draft.useIphone = false
        let key = "edit demo --rename=demo2 --host=www.*.example.com --port=8443 --outlets=direct --probe=www.demo.example.com"
        let runner = FixtureRunner(outputs: [key: .init(exitCode: 0, stdout: "updated demo2\n", stderr: "")])
        #expect(try await NetswClient(runner: runner).save(draft, replacing: original) == "updated demo2")
    }

    @Test func showsNetswRejection() async {
        let msg = "Rejected: the trace destination is required. Nothing was changed."
        let runner = FixtureRunner(outputs: ["intranet corp.example": .init(exitCode: 1, stdout: "", stderr: msg + "\n")])
        await #expect(throws: NetswError.command(msg)) { try await NetswClient(runner: runner).setIntranet(["corp.example"]) }
    }
}

/// Runs the real Rust netsw through ShellRunner (zsh -l), as the app does, against a temp root.
/// Opt-in: NETSW_RS_BIN=<path to netsw-rs/target/.../netsw> scripts/test.sh
@Suite struct RulesIntegrationTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["NETSW_RS_BIN"] != nil))
    func crudThroughRealNetsw() async throws {
        let bin = ProcessInfo.processInfo.environment["NETSW_RS_BIN"]!
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("macsdn-rules-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try """
        intranet: []
        intranet_reviewed: false
        destinations:
          github: {host: github.com, port: 443, outlets: [direct, iphone]}
          trace: {host: www.cloudflare.com, port: 443, outlets: [direct, iphone]}

        """.write(to: root.appendingPathComponent("rules.dual.yaml"), atomically: true, encoding: .utf8)
        let client = NetswClient(runner: ShellRunner(checkout: root, executable: bin, environment: ["NETSW_ROOT": root.path]))

        #expect(try await client.rules().editable == false)
        try await client.setIntranet(["corp.example"])
        var doc = try await client.rules()
        #expect(doc.editable && doc.intranet == ["corp.example"])

        _ = try await client.save(DestinationDraft(id: "demo", host: "www.*.example.com", port: 8443, probe: "www.a.example.com"), replacing: nil)
        doc = try await client.rules()
        let demo = try #require(doc.destinations.first { $0.id == "demo" })
        #expect(demo.probe == "www.a.example.com" && demo.port == 8443)

        var draft = DestinationDraft(demo)
        draft.id = "demo2"
        draft.useIphone = false
        _ = try await client.save(draft, replacing: demo)
        doc = try await client.rules()
        #expect(doc.destinations.map(\.id) == ["github", "trace", "demo2"])
        #expect(doc.destinations[2].outlets == ["direct"] && doc.destinations[2].probe == "www.a.example.com")

        await #expect(throws: NetswError.self) {
            try await client.save(DestinationDraft(id: "github", host: "dup.example.com"), replacing: nil)
        }
        _ = try await client.remove("demo2")
        #expect(try await client.rules().destinations.map(\.id) == ["github", "trace"])
    }
}
