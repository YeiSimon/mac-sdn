import Foundation
import NetswKit

/// Which netsw the app drives, and on which state directory.
///
/// Engine:
/// - `rust` (default): the Rust netsw bundled in MacSDN.app (Contents/Resources/netsw-rs/netsw), run with
///   NETSW_ROOT pointing at the state root. Same CLI and the same generated/ files as the Python netsw.
///   Without a checkout it uses its own root in Application Support.
/// - `python`: `./netsw` in the checkout.
///
/// Root (where rules.local.yaml, tun.sh and generated/ live):
/// - the configured checkout (default the netsw checkout) whenever it exists, so state stays shared with the
///   terminal; otherwise ~/Library/Application Support/MacSDN/netsw, seeded with tun.sh and the example rules
///   bundled in the app. The Python engine needs the checkout.
struct Backend: Equatable {
    enum Engine: String, CaseIterable, Identifiable {
        case rust, python
        var id: String { rawValue }
        var title: String { self == .rust ? "Rust (bundled)" : "Python (checkout)" }
    }

    let engine: Engine
    let root: URL
    let rootIsCheckout: Bool
    /// Absolute path of the Rust binary, or "./netsw" for Python.
    let executable: String
    let info: [String: String]
    let note: String?

    var environment: [String: String] {
        var env = engine == .rust ? ["NETSW_ROOT": root.path] : [:]
        // Wireless iPhone: both netsw versions read NETSW_IPHONE_PROXY as the --iphone-proxy default.
        if let proxy = Self.iphoneProxy { env["NETSW_IPHONE_PROXY"] = proxy }
        return env
    }

    /// Settings → iPhone connection. nil means USB.
    static var iphoneProxy: String? {
        let p = (UserDefaults.standard.string(forKey: "iphoneProxy") ?? "").trimmingCharacters(in: .whitespaces)
        return p.isEmpty ? nil : p
    }
    var runner: ShellRunner { ShellRunner(checkout: root, executable: executable, environment: environment) }
    /// Rules editing always uses the bundled Rust netsw (`rules`, `edit`, `intranet` exist only there). It writes
    /// the same rules.local.yaml the Python netsw reads, so it works with either engine.
    var rulesClient: NetswClient? {
        Self.bundledBinary.map {
            NetswClient(runner: ShellRunner(checkout: root, executable: $0.path, environment: ["NETSW_ROOT": root.path]))
        }
    }
    var available: Bool { engine == .rust || FileManager.default.isExecutableFile(atPath: root.appendingPathComponent("netsw").path) }
    var executableForShell: String { engine == .rust ? shellQuote(executable) : "./netsw" }

    var summary: String {
        let place = rootIsCheckout ? "checkout \(root.path)" : "app state \(root.path)"
        switch engine {
        case .rust: return "Rust netsw \(info["version"] ?? "") · \(place)"
        case .python: return "Python ./netsw · \(place)"
        }
    }

    static var bundledBinary: URL? {
        if let override = ProcessInfo.processInfo.environment["MACSDN_NETSW_BIN"] { return URL(fileURLWithPath: override) }
        let url = Bundle.main.resourceURL?.appendingPathComponent("netsw-rs/netsw")
        return url.flatMap { FileManager.default.isExecutableFile(atPath: $0.path) ? $0 : nil }
    }

    static func resolve(checkout: URL, engine requested: Engine) -> Backend {
        let fm = FileManager.default
        let checkoutExists = fm.fileExists(atPath: checkout.appendingPathComponent("tun.sh").path)
            || fm.isExecutableFile(atPath: checkout.appendingPathComponent("netsw").path)
        let binary = bundledBinary
        let info = binary.map { readInfo($0.deletingLastPathComponent().appendingPathComponent("BUNDLE_INFO")) } ?? [:]
        if checkoutExists {
            if requested == .rust, let binary {
                return Backend(engine: .rust, root: checkout, rootIsCheckout: true, executable: binary.path, info: info, note: nil)
            }
            let note = requested == .rust ? "This build has no bundled Rust netsw (run scripts/build.sh). Using the Python checkout." : nil
            return Backend(engine: .python, root: checkout, rootIsCheckout: true, executable: "./netsw", info: info, note: note)
        }
        guard let binary, let support = try? Store.supportDirectory() else {
            return Backend(engine: .python, root: checkout, rootIsCheckout: true, executable: "./netsw", info: info,
                           note: "No netsw checkout at \(checkout.path) and no bundled Rust netsw.")
        }
        let target = support.appendingPathComponent("netsw", isDirectory: true)
        var note = seed(from: binary.deletingLastPathComponent(), to: target)
        if note == nil && requested == .python {
            note = "No netsw checkout at \(checkout.path). Using the bundled Rust netsw."
        }
        return Backend(engine: .rust, root: target, rootIsCheckout: false, executable: binary.path, info: info, note: note)
    }

    /// Gives a standalone root the files netsw reads next to its state: tun.sh and the example rules.
    /// Never touches rules.local.yaml, generated/ or secrets/.
    static func seed(from bundle: URL, to target: URL) -> String? {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: target, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            for name in ["tun.sh", "rules.yaml", "rules.dual.yaml"] {
                let src = bundle.appendingPathComponent(name), dst = target.appendingPathComponent(name)
                guard fm.fileExists(atPath: src.path) else { continue }
                if fm.contentsEqual(atPath: src.path, andPath: dst.path) { continue }
                if name == "tun.sh" && StateReader.isLocked(target.appendingPathComponent("generated/owner")) {
                    return "tun.sh update deferred: netsw is running. Restart the app after Off."
                }
                if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
                try fm.copyItem(at: src, to: dst)
            }
            return nil
        } catch {
            return "Could not prepare \(target.path): \(error.localizedDescription)"
        }
    }

    static func readInfo(_ url: URL) -> [String: String] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [:] }
        var out: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1)
            if parts.count == 2 { out[String(parts[0])] = String(parts[1]) }
        }
        return out
    }
}
