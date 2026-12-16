import Foundation

/// The rules as `netsw rules` reports them (Rust netsw). Raw values from the YAML, in file order.
public struct RulesDocument: Codable, Equatable, Sendable {
    public struct Destination: Codable, Equatable, Sendable, Identifiable {
        public var id: String
        public var host: String?
        public var port: Int?
        public var outlets: [String]
        public var cidr: String?
        public var probeSet: Bool
        public var probe: String?

        public var isTrace: Bool { id == "trace" }
        public var isWildcard: Bool { host?.contains("*") == true }

        public init(id: String, host: String?, port: Int?, outlets: [String], cidr: String? = nil,
                    probeSet: Bool = false, probe: String? = nil) {
            self.id = id; self.host = host; self.port = port; self.outlets = outlets
            self.cidr = cidr; self.probeSet = probeSet; self.probe = probe
        }

        enum CodingKeys: String, CodingKey {
            case id, host, port, outlets, cidr, probe
            case probeSet = "probe_set"
        }
    }

    /// "rules.local.yaml", or "rules.dual.yaml" before the first Up / intranet setup.
    public var file: String
    public var editable: Bool
    public var intranetReviewed: Bool
    public var intranet: [String]
    public var destinations: [Destination]
    /// Python-style error class when the file does not parse.
    public var error: String?
    /// Why `netsw up` would refuse these rules, if it would.
    public var dualProblem: String?

    enum CodingKeys: String, CodingKey {
        case file, editable, intranet, destinations, error
        case intranetReviewed = "intranet_reviewed"
        case dualProblem = "dual_problem"
    }

    public init(file: String, editable: Bool, intranetReviewed: Bool, intranet: [String], destinations: [Destination],
                error: String? = nil, dualProblem: String? = nil) {
        self.file = file; self.editable = editable; self.intranetReviewed = intranetReviewed
        self.intranet = intranet; self.destinations = destinations; self.error = error; self.dualProblem = dualProblem
    }

    public static func parse(_ text: String) throws -> RulesDocument {
        try JSONDecoder().decode(RulesDocument.self, from: Data(text.utf8))
    }
}

/// One destination as the editor submits it. Only hostnames and one-label wildcards: Wi-Fi + iPhone mode
/// rejects IP hosts, cidr, and outlets other than direct and iphone.
public struct DestinationDraft: Equatable, Sendable {
    public var id: String
    public var host: String
    public var port: Int
    public var useIphone: Bool
    public var probe: String

    public init(id: String = "", host: String = "", port: Int = 443, useIphone: Bool = true, probe: String = "") {
        self.id = id; self.host = host; self.port = port; self.useIphone = useIphone; self.probe = probe
    }

    public init(_ d: RulesDocument.Destination) {
        self.init(id: d.id, host: d.host ?? "", port: d.port ?? 443, useIphone: d.outlets.contains("iphone"),
                  probe: d.probe ?? "")
    }

    public var outlets: [String] { useIphone ? ["direct", "iphone"] : ["direct"] }
    public var isWildcard: Bool { host.contains("*") }

    /// A message for the first problem the app can see without asking netsw, or nil.
    public var problem: String? {
        let h = host.trimmingCharacters(in: .whitespaces).lowercased()
        if (try? NetswClient.validateID(id)) == nil { return "ID: lowercase letter first, then a–z, 0–9, - or _ (max 40)" }
        if id.count > 40 { return "ID: at most 40 characters" }
        if ["direct", "warp", "ap01", "iphone"].contains(id) { return "ID cannot be an outlet name" }
        if h.isEmpty { return "Host is required" }
        if !NetswClient.validHost(h) || h.contains(":") { return "Host: a hostname like api.example.com, or www.*.example.com" }
        if Self.looksLikeIP(h) { return "Host: IP addresses are not supported in Wi-Fi + iPhone mode; use a hostname" }
        if !h.contains(".") { return "Host: use a full hostname (with a dot)" }
        if !(1...65535).contains(port) { return "Port: 1–65535" }
        if h.contains("*") {
            if h.filter({ $0 == "*" }).count != 1 { return "Host: use exactly one * label" }
            if !h.hasPrefix("*.") && !h.hasPrefix("www.*.") && probe.trimmingCharacters(in: .whitespaces).isEmpty {
                return "Probe: a wildcard in the middle needs a probe host that matches it"
            }
        }
        return nil
    }

    static func looksLikeIP(_ s: String) -> Bool {
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
    }
}

extension NetswClient {
    /// `netsw rules`. Requires the Rust netsw.
    public func rules() async throws -> RulesDocument {
        let r = await runner.run(["rules"], timeout: 10)
        guard r.ok else { throw NetswError.command(r.errorText) }
        do { return try RulesDocument.parse(r.stdout) } catch { throw NetswError.parse("\(error)") }
    }

    /// Creates `draft`, or updates `original` to match it (renaming when the ID changed) in one write.
    public func save(_ draft: DestinationDraft, replacing original: RulesDocument.Destination?) async throws -> String {
        if let p = draft.problem { throw NetswError.invalidArgument(p) }
        let host = draft.host.trimmingCharacters(in: .whitespaces).lowercased()
        let probe = draft.isWildcard ? draft.probe.trimmingCharacters(in: .whitespaces).lowercased() : ""
        if !probe.isEmpty && !NetswClient.validHost(probe) { throw NetswError.invalidArgument("Probe: a hostname") }
        var args: [String]
        if let original {
            try Self.validateID(original.id)
            args = ["edit", original.id]
            if draft.id != original.id { args.append("--rename=\(draft.id)") }
        } else {
            args = ["edit", draft.id, "--new"]
        }
        args += ["--host=\(host)", "--port=\(draft.port)", "--outlets=\(draft.outlets.joined(separator: ","))",
                 "--probe=\(probe)"]
        let r = await runner.run(args, timeout: 10)
        guard r.ok else { throw NetswError.command(r.errorText) }
        return r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `netsw intranet`: replaces the suffix list; creates rules.local.yaml on first use.
    public func setIntranet(_ suffixes: [String]) async throws {
        for s in suffixes where !NetswClient.validHost(s) || s.contains("*") || s.contains(":") {
            throw NetswError.invalidArgument("'\(s)' is not a domain suffix")
        }
        let r = await runner.run(["intranet"] + suffixes, timeout: 10)
        guard r.ok else { throw NetswError.command(r.errorText) }
    }
}
