import AppKit
import NetswKit
import SwiftUI

@main
enum Entry {
    @MainActor static func main() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count {
            Snapshot.render(to: URL(fileURLWithPath: args[i + 1]))
            exit(0)
        }
        if let i = args.firstIndex(of: "--compare-state"), i + 1 < args.count {
            // Diagnostic: direct file read vs `netsw status`, for the same root. Exit 0 when they agree.
            let root = URL(fileURLWithPath: args[i + 1])
            let sem = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var viaCLI: Status?
            Task.detached {
                // MACSDN_NETSW_BIN=<rust netsw> compares against the Rust CLI instead of ./netsw.
                let bin = ProcessInfo.processInfo.environment["MACSDN_NETSW_BIN"]
                let runner = bin.map { ShellRunner(checkout: root, executable: $0, environment: ["NETSW_ROOT": root.path]) }
                    ?? ShellRunner(checkout: root)
                viaCLI = try? await NetswClient(runner: runner).status()
                sem.signal()
            }
            sem.wait()
            let direct = try? StateReader(root: root).status()
            print("direct: \(direct.map { "\($0.mode) \($0.destinations.count) destinations, pins \($0.savedPins)" } ?? "error")")
            print("cli:    \(viaCLI.map { "\($0.mode) \($0.destinations.count) destinations, pins \($0.savedPins)" } ?? "error")")
            print(direct != nil && direct == viaCLI ? "MATCH" : "DIFFER")
            exit(direct != nil && direct == viaCLI ? 0 : 1)
        }
        if let i = args.firstIndex(of: "--print-up-script"), i + 2 < args.count {
            // Diagnostic: the Terminal script Up would open, for an engine and checkout. Printed, never run.
            let engine = Backend.Engine(rawValue: args[i + 1]) ?? .python
            print(Store.upScript(for: Backend.resolve(checkout: URL(fileURLWithPath: args[i + 2]), engine: engine)), terminator: "")
            exit(0)
        }
        if let i = args.firstIndex(of: "--render-icon"), i + 1 < args.count {
            Snapshot.renderIcon(to: URL(fileURLWithPath: args[i + 1]))
            exit(0)
        }
        MacSDNApp.main()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // When run as a bare SwiftPM executable (not from the .app bundle), still show a Dock icon and window.
        if Bundle.main.bundleIdentifier == nil { NSApp.setActivationPolicy(.regular) }
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

struct MacSDNApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var store = Store()

    var body: some Scene {
        Window("mac-sdn", id: "main") {
            MainView()
                .environment(store)
                .preferredColorScheme(scheme)
                .frame(minWidth: 1040, minHeight: 640)
                .task { store.start() }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1180, height: 900)

        MenuBarExtra {
            MenuBarView().environment(store).preferredColorScheme(scheme)
                .task { store.start() }
        } label: {
            HStack(spacing: 3) {
                Image(nsImage: statusDotImage(store.overall)).renderingMode(.original)
                if store.showMenuBarText { Text(store.menuBarTitle) }
            }
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView().environment(store).preferredColorScheme(scheme)
        }
    }

    private var scheme: ColorScheme? {
        switch store.appearance {
        case "light": .light
        case "system": nil
        default: .dark
        }
    }
}
