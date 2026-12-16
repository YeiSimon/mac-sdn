import Foundation

public enum NetswError: Error, Equatable, CustomStringConvertible {
    case command(String)
    case parse(String)
    case invalidArgument(String)

    public var description: String {
        switch self {
        case .command(let s): s
        case .parse(let s): "could not read netsw output: \(s)"
        case .invalidArgument(let s): s
        }
    }
}

/// Thin layer over the `netsw` CLI. It never edits netsw's files itself; every change goes through a subcommand.
public struct NetswClient: Sendable {
    public let runner: any CommandRunner

    public init(runner: any CommandRunner) { self.runner = runner }

    // MARK: Monitor

    public func status() async throws -> Status {
        let r = await runner.run(["status"], timeout: 10)
        guard r.ok else { throw NetswError.command(r.errorText) }
        do { return try StatusParser.parse(r.stdout) } catch { throw NetswError.parse("\(error)") }
    }

    public func log(keepLast: Int = 500) async throws -> [LogEvent] {
        let r = await runner.run(["log"], timeout: 10)
        guard r.ok else { throw NetswError.command(r.errorText) }
        return LogParser.parse(r.stdout, keepLast: keepLast)
    }

    // MARK: Operate (short commands; long-running `up` / `local` are launched by the app)

    /// `netsw check DEST` (local mode only). Returns e.g. "github.com via direct: HTTPS 200".
    public func check(_ dest: String) async throws -> String {
        try Self.validateID(dest)
        return try await text(["check", dest], timeout: 30)
    }

    public func testLinks() async throws -> String { try await text(["test-links"], timeout: 90) }

    public func upCheck() async throws -> String { try await text(["up", "--check"], timeout: 60) }

    public func dryRun(failing: [String]) async throws -> String {
        var args = ["--dry-run"]
        for f in failing { args += ["--fail", f] }
        return try await text(args, timeout: 20)
    }

    public func off() async throws -> String { try await text(["off"], timeout: 40) }

    public func pin(_ dest: String, to outlet: String) async throws {
        try Self.validateID(dest); try Self.validateID(outlet)
        _ = try await text(["pin", dest, outlet], timeout: 10)
    }

    public func unpin(_ dest: String) async throws {
        try Self.validateID(dest)
        _ = try await text(["unpin", dest], timeout: 10)
    }

    public func add(_ dest: String, host: String, port: Int, outlets: [String]) async throws -> String {
        try Self.validateID(dest)
        guard Self.validHost(host) else { throw NetswError.invalidArgument("host must be a hostname, *.wildcard or IP") }
        guard (1...65535).contains(port) else { throw NetswError.invalidArgument("port must be 1–65535") }
        for o in outlets { try Self.validateID(o) }
        guard outlets.contains("direct") else { throw NetswError.invalidArgument("outlets must include direct") }
        return try await text(["add", dest, host, "--port", String(port), "--outlets", outlets.joined(separator: ",")],
                              timeout: 10)
    }

    public func remove(_ dest: String) async throws -> String {
        try Self.validateID(dest)
        return try await text(["remove", dest], timeout: 10)
    }

    // MARK: Helpers

    private func text(_ args: [String], timeout: TimeInterval) async throws -> String {
        let r = await runner.run(args, timeout: timeout)
        guard r.ok else { throw NetswError.command(r.errorText) }
        return r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// netsw IDs start with a lowercase letter. Rejecting anything else also keeps args from looking like flags.
    public static func validateID(_ s: String) throws {
        let ok = s.first.map { $0.isLowercase && $0.isLetter } == true
            && s.allSatisfy { $0.isLowercase || $0.isNumber || $0 == "-" || $0 == "_" }
        if !ok { throw NetswError.invalidArgument("'\(s)' is not a valid id (lowercase letter, then a-z 0-9 - _)") }
    }

    public static func validHost(_ s: String) -> Bool {
        guard !s.isEmpty, !s.hasPrefix("-"), s.count <= 253 else { return false }
        return s.allSatisfy { $0.isLetter || $0.isNumber || ".-*:".contains($0) }
    }
}
