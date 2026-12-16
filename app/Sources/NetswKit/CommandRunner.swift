import Foundation

public struct CommandResult: Sendable, Equatable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
    public let timedOut: Bool

    public init(exitCode: Int32, stdout: String, stderr: String, timedOut: Bool = false) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
    }

    public var ok: Bool { exitCode == 0 && !timedOut }

    /// What to show the operator when a command fails. netsw prints a sanitized one-line reason on stderr.
    public var errorText: String {
        if timedOut { return "timed out" }
        let s = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.isEmpty { return s }
        let o = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return o.isEmpty ? "exit \(exitCode)" : o
    }
}

/// Runs `netsw <args>`. Abstracted so the client can be tested with recorded outputs.
public protocol CommandRunner: Sendable {
    func run(_ args: [String], timeout: TimeInterval) async -> CommandResult
}

/// Runs `./netsw` from the checkout through a login shell, so PATH (Homebrew python3 with PyYAML, sing-box)
/// matches the operator's terminal even when the app is started from Finder.
public struct ShellRunner: CommandRunner {
    public let checkout: URL
    public let executable: String
    /// Extra environment, e.g. PYTHONPATH for the bundled netsw's vendored PyYAML.
    public let environment: [String: String]

    public init(checkout: URL, executable: String = "./netsw", environment: [String: String] = [:]) {
        self.checkout = checkout
        self.executable = executable
        self.environment = environment
    }

    public static let extraPath = "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin"

    /// The process used for both short commands and supervised `local`.
    public func makeProcess(_ args: [String]) -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        // Arguments are passed positionally ("$@"), never interpolated into the script.
        p.arguments = ["-lc", "exec \"$0\" \"$@\"", executable] + args
        p.currentDirectoryURL = checkout
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = Self.extraPath + ":" + (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        env["PYTHONUNBUFFERED"] = "1"
        env["NO_COLOR"] = "1"
        env.merge(environment) { _, new in new }
        p.environment = env
        p.standardInput = FileHandle.nullDevice
        return p
    }

    public func run(_ args: [String], timeout: TimeInterval) async -> CommandResult {
        let process = makeProcess(args)
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        return await withCheckedContinuation { (cont: CheckedContinuation<CommandResult, Never>) in
            let box = OnceBox(cont)
            // Read pipes concurrently so a large `log` can't fill the pipe buffer and deadlock.
            let group = DispatchGroup()
            let outBuf = DataBox(), errBuf = DataBox()
            group.enter()
            DispatchQueue.global().async { outBuf.data = out.fileHandleForReading.readDataToEndOfFile(); group.leave() }
            group.enter()
            DispatchQueue.global().async { errBuf.data = err.fileHandleForReading.readDataToEndOfFile(); group.leave() }
            let timedOut = Flag()
            process.terminationHandler = { p in
                group.notify(queue: .global()) {
                    box.resume(CommandResult(exitCode: p.terminationStatus,
                                             stdout: String(decoding: outBuf.data, as: UTF8.self),
                                             stderr: String(decoding: errBuf.data, as: UTF8.self),
                                             timedOut: timedOut.value))
                }
            }
            do {
                try process.run()
            } catch {
                try? out.fileHandleForWriting.close()
                try? err.fileHandleForWriting.close()
                box.resume(CommandResult(exitCode: 127, stdout: "", stderr: "cannot start netsw: \(error.localizedDescription)"))
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if process.isRunning {
                    timedOut.value = true
                    process.terminate()
                }
            }
        }
    }
}

final class OnceBox: @unchecked Sendable {
    private var cont: CheckedContinuation<CommandResult, Never>?
    private let lock = NSLock()
    init(_ c: CheckedContinuation<CommandResult, Never>) { cont = c }
    func resume(_ r: CommandResult) {
        lock.lock(); let c = cont; cont = nil; lock.unlock()
        c?.resume(returning: r)
    }
}

final class DataBox: @unchecked Sendable { var data = Data() }
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var v = false
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return v }
        set { lock.lock(); v = newValue; lock.unlock() }
    }
}
