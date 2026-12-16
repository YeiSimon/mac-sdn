import NetswKit
import SwiftUI

struct AddDestinationSheet: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var id = ""
    @State private var host = ""
    @State private var port = "443"
    @State private var outlets = "direct,iphone"

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SectionHeader(title: "Add destination",
                          subtitle: "Runs `netsw add` and writes rules.local.yaml in the checkout. Restart netsw to apply.")
            field("ID", "reports", text: $id, hint: "Lowercase letter first, then a–z, 0–9, - or _")
            field("Host", "reports.example.com", text: $host, hint: "Exact hostname, *.wildcard (needs a probe in the rules file) or IP")
            HStack(spacing: 16) {
                field("Port", "443", text: $port, hint: "TCP")
                field("Outlets", "direct,iphone", text: $outlets, hint: "In order of preference; must include direct")
            }
            Text("Only add resources your company has approved for failover.").font(.system(size: 12)).foregroundStyle(Theme.secondary)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.buttonStyle(.vercel).keyboardShortcut(.cancelAction)
                Button("Add") {
                    let list = outlets.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    let p = Int(port) ?? 0
                    dismiss()
                    Task { await store.add(id, host: host, port: p, outlets: list) }
                }
                .buttonStyle(.vercelPrimary).keyboardShortcut(.defaultAction)
                .disabled(id.isEmpty || host.isEmpty || Int(port) == nil)
            }
        }
        .padding(28).frame(width: 520).background(Theme.background)
    }

    private func field(_ label: String, _ placeholder: String, text: Binding<String>, hint: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Eyebrow(text: label)
            TextField(placeholder, text: text).textFieldStyle(.plain).font(Theme.mono)
                .padding(.horizontal, 10).frame(height: 32)
                .background(Theme.surface)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.borderStrong, lineWidth: 1))
            Text(hint).font(.system(size: 11)).foregroundStyle(Theme.tertiary)
        }
    }
}

struct DryRunSheet: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var failing: Set<String> = []

    var body: some View {
        let names = store.destinationNames
        let outlets = ["direct", "iphone", "warp", "ap01"]
        VStack(alignment: .leading, spacing: 18) {
            SectionHeader(title: "Dry run", subtitle: "Simulate outlet failures offline with `netsw --dry-run --fail DEST:OUTLET`. No network, no state.")
            if names.isEmpty {
                Text("No destinations known yet.").foregroundStyle(Theme.secondary)
            }
            VStack(alignment: .leading, spacing: 8) {
                ForEach(names, id: \.self) { name in
                    HStack(spacing: 8) {
                        Text(name).font(Theme.mono).foregroundStyle(Theme.text).frame(width: 130, alignment: .leading)
                        ForEach(outlets, id: \.self) { o in
                            let key = "\(name):\(o)"
                            let on = failing.contains(key)
                            Button { if on { failing.remove(key) } else { failing.insert(key) } } label: {
                                Text(o).font(Theme.monoSmall)
                                    .foregroundStyle(on ? Theme.red : Theme.secondary)
                                    .padding(.horizontal, 8).frame(height: 22)
                                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(on ? Theme.red.opacity(0.6) : Theme.border, lineWidth: 1))
                                    .contentShape(Rectangle())
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }
            Text("Outlets not in a destination's rule make netsw reject the run.").font(.system(size: 11)).foregroundStyle(Theme.tertiary)
            HStack {
                Spacer()
                Button("Close") { dismiss() }.buttonStyle(.vercel).keyboardShortcut(.cancelAction)
                Button("Simulate") {
                    let list = failing.sorted()
                    dismiss()
                    Task { await store.dryRun(list) }
                }.buttonStyle(.vercelPrimary).keyboardShortcut(.defaultAction)
            }
        }
        .padding(28).frame(width: 560).background(Theme.background)
    }
}

struct OutputSheet: View {
    @Environment(\.dismiss) private var dismiss
    let output: CommandOutput

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Dot(color: output.isError ? Theme.red : Theme.green)
                Text(output.title).font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.text)
                Spacer()
            }
            Text("$ \(output.command)").font(Theme.mono).foregroundStyle(Theme.secondary)
            ScrollView {
                Text(output.text.isEmpty ? "(no output)" : output.text)
                    .font(Theme.mono).foregroundStyle(Theme.text).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(14)
            }
            .frame(minHeight: 120, maxHeight: 360)
            .background(Theme.surface)
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.border, lineWidth: 1))
            HStack {
                Spacer()
                Button("Done") { dismiss() }.buttonStyle(.vercelPrimary).keyboardShortcut(.defaultAction)
            }
        }
        .padding(28).frame(width: 600).background(Theme.background)
    }
}

struct SettingsView: View {
    @Environment(Store.self) private var store
    @State private var path = ""
    @State private var tools = ""

    var body: some View {
        @Bindable var store = store
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Eyebrow(text: "netsw checkout")
                HStack {
                    TextField(Store.defaultCheckout, text: $path).textFieldStyle(.plain).font(Theme.mono)
                        .padding(.horizontal, 10).frame(height: 30)
                        .background(Theme.surface)
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.borderStrong, lineWidth: 1))
                    Button("Choose…") { choose() }.buttonStyle(.vercel)
                    Button("Apply") { store.checkoutPath = path; Task { tools = await store.resolveTools() } }
                        .buttonStyle(.vercelPrimary).disabled(path == store.checkoutPath)
                }
                Text("Rules and state live in this directory. The app runs netsw there through a login shell (zsh -l) and never edits the checkout's code.")
                    .font(.system(size: 11)).foregroundStyle(Theme.tertiary)
            }
            VStack(alignment: .leading, spacing: 6) {
                Eyebrow(text: "Backend in use")
                HStack(spacing: 8) {
                    Dot(color: store.backend.available ? Theme.green : Theme.red, size: 6)
                    Text(store.backend.summary).font(Theme.monoSmall).foregroundStyle(Theme.text).textSelection(.enabled)
                }
                if let note = store.backend.note {
                    Text(note).font(.system(size: 11)).foregroundStyle(Theme.amber)
                }
                Picker("", selection: $store.engine) {
                    ForEach(Backend.Engine.allCases) { Text($0.title).tag($0) }
                }.pickerStyle(.segmented).labelsHidden().frame(width: 300)
                .disabled(store.status?.mode != .off && store.status?.mode != nil)
                Text("Both engines read and write the same rules and generated/ state. Switch only while netsw is off, so the engine that started the controller is the one that stops it. The Rust engine's up/local/off/pin are not yet tested on a live network.")
                    .font(.system(size: 11)).foregroundStyle(Theme.tertiary)
            }
            VStack(alignment: .leading, spacing: 6) {
                Eyebrow(text: "Poll interval")
                HStack {
                    Slider(value: $store.pollInterval, in: 2...30, step: 1).frame(width: 220)
                    Text("\(Int(store.pollInterval)) s").font(Theme.mono).foregroundStyle(Theme.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Eyebrow(text: "Appearance")
                Picker("", selection: $store.appearance) {
                    Text("Dark").tag("dark"); Text("Light").tag("light"); Text("System").tag("system")
                }.pickerStyle(.segmented).labelsHidden().frame(width: 240)
            }
            VStack(alignment: .leading, spacing: 6) {
                Eyebrow(text: "Resolved tools")
                Text(tools.isEmpty ? "…" : tools).font(Theme.monoSmall).foregroundStyle(Theme.secondary).textSelection(.enabled)
            }
        }
        .padding(28).frame(width: 620)
        .background(Theme.background)
        .task {
            path = store.checkoutPath
            tools = await store.resolveTools()
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = URL(fileURLWithPath: path)
        if panel.runModal() == .OK, let url = panel.url { path = url.path }
    }
}
