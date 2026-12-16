import SwiftUI
import NetswKit

/// Create, read, update and delete destinations and intranet suffixes. Every change runs a netsw subcommand
/// (`edit`, `remove`, `intranet`) that validates the whole file and writes it atomically; a running controller
/// picks the change up within seconds.
struct RulesSheet: View {
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.isSnapshot) private var isSnapshot
    let startAdding: Bool
    @State var editing: Editing?
    @State private var confirmDelete: RulesDocument.Destination?
    @State var intranetText = ""
    @State private var intranetError: String?
    @State var loaded = false

    struct Editing: Equatable {
        var draft: DestinationDraft
        var original: RulesDocument.Destination?
        var error: String?
        var saving = false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider().overlay(Theme.border)
            if isSnapshot { sections } else { ScrollView { sections } }
        }
        .frame(width: 760, height: isSnapshot ? nil : 640)
        .background(Theme.background)
        .task {
            await store.loadRules()
            if isSnapshot { return }
            intranetText = store.rules?.intranet.joined(separator: ", ") ?? ""
            loaded = true
            if startAdding, store.rules?.editable == true { editing = Editing(draft: DestinationDraft()) }
        }
        .confirmationDialog("Delete \(confirmDelete?.id ?? "")?", isPresented: Binding(
            get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }), presenting: confirmDelete) { d in
            Button("Delete \(d.id)", role: .destructive) {
                Task { if let err = await store.deleteDestination(d.id) { store.notice = Notice(text: err, isError: true) } }
            }
        } message: { d in
            Text("Removes \(d.id) (\(d.host ?? "")) from rules.local.yaml with `netsw remove`. A running netsw stops routing it within seconds.")
        }
    }

    // MARK: Sections

    private var sections: some View {
        VStack(alignment: .leading, spacing: 22) {
            banners
            if let current = editing {
                // Not Binding($editing): that force-unwraps, and SwiftUI may read it once more after editing is
                // cleared (Save / Cancel), which crashed the app.
                EditorPanel(editing: Binding(get: { editing ?? current }, set: { editing = $0 }),
                            cancel: { editing = nil }, save: save)
            }
            destinations
            intranet
        }
        .padding(24)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Rules").font(Theme.title).foregroundStyle(Theme.text)
                let root = isSnapshot ? "~/mac-sdn" : store.backend.root.path
                Text(verbatim: store.rules.map { "\($0.file) in \(root)" } ?? root)
                    .font(Theme.monoSmall).foregroundStyle(Theme.tertiary).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            Button("Open file") { store.openRules() }.buttonStyle(.vercel).help("Open the YAML in your editor")
            Button("Done") { dismiss() }.buttonStyle(.vercelPrimary).keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 24).padding(.vertical, 18)
    }

    @ViewBuilder private var banners: some View {
        if let err = store.rulesError {
            ErrorBanner(title: "Could not read rules", text: err)
        } else if let r = store.rules {
            if !r.editable {
                InfoBanner(title: "Not set up yet",
                           text: "rules.local.yaml does not exist, so this shows the defaults from \(r.file). Save the intranet suffixes below (or run Up once) to create it; then destinations can be edited.")
            }
            if let e = r.error { ErrorBanner(title: "The rules file does not parse (\(e))", text: "Fix it in the editor (Open file); netsw keeps running on the last valid rules.") }
            if let p = r.dualProblem { ErrorBanner(title: "Up would refuse these rules", text: p) }
        }
        if let skipped = store.reloadSkippedSinceRulesWrite {
            ErrorBanner(title: "The running netsw did not apply the change",
                        text: "\(skipped.message). It keeps the previous rules until the problem is fixed or netsw restarts.")
        }
    }

    private var destinations: some View {
        let rows = store.rules?.destinations ?? []
        let editable = store.rules?.editable == true
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Eyebrow(text: "Destinations")
                Spacer()
                Button { editing = Editing(draft: DestinationDraft()) } label: { Label("Add destination", systemImage: "plus") }
                    .buttonStyle(.vercel).disabled(!editable || editing != nil)
            }
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    col("ID", 130); col("HOST", nil); col("PORT", 56); col("OUTLETS", 130); Spacer().frame(width: 70)
                }
                .padding(.horizontal, 14).padding(.vertical, 8)
                ForEach(rows) { d in
                    Divider().overlay(Theme.border)
                    row(d, editable: editable)
                }
                if rows.isEmpty && loaded {
                    Divider().overlay(Theme.border)
                    Text("No destinations").foregroundStyle(Theme.secondary).padding(14)
                }
            }
            .background(Theme.surface)
            .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(Theme.border, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: Theme.radius))
            Text("Changes are validated by netsw and written atomically. A running netsw (Up or Local) reloads them within seconds; no restart needed.")
                .font(.system(size: 11)).foregroundStyle(Theme.tertiary)
        }
    }

    private func col(_ title: String, _ width: CGFloat?) -> some View {
        Text(title).font(Theme.label).tracking(0.6).foregroundStyle(Theme.tertiary)
            .frame(width: width, alignment: .leading)
            .frame(maxWidth: width == nil ? .infinity : nil, alignment: .leading)
    }

    private func row(_ d: RulesDocument.Destination, editable: Bool) -> some View {
        HStack(spacing: 12) {
            Text(d.id).font(Theme.mono).foregroundStyle(Theme.text).frame(width: 130, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(d.host ?? "—").font(Theme.mono).foregroundStyle(Theme.text).textSelection(.enabled)
                if d.isWildcard {
                    Text(d.probe.map { "probe \($0)" } ?? (d.probeSet ? "no probe" : "probe www.\(d.host?.components(separatedBy: "*.").last ?? "")"))
                        .font(Theme.monoSmall).foregroundStyle(Theme.tertiary)
                }
                if let c = d.cidr { Text("cidr \(c)").font(Theme.monoSmall).foregroundStyle(Theme.tertiary) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(d.port.map(String.init) ?? "—").font(Theme.mono).foregroundStyle(Theme.secondary).frame(width: 56, alignment: .leading)
            HStack(spacing: 4) { ForEach(d.outlets, id: \.self) { Pill(text: $0) } }.frame(width: 130, alignment: .leading)
            HStack(spacing: 4) {
                if d.isTrace {
                    Image(systemName: "lock").foregroundStyle(Theme.tertiary).help("trace is the built-in link check")
                        .frame(width: 70, alignment: .trailing)
                } else {
                    Button { editing = Editing(draft: DestinationDraft(d), original: d) } label: { Image(systemName: "pencil") }
                        .buttonStyle(.vercel(.ghost, compact: true)).help("Edit \(d.id)")
                    Button { confirmDelete = d } label: { Image(systemName: "trash") }
                        .buttonStyle(.vercel(.ghost, compact: true)).help("Delete \(d.id)")
                }
            }
            .frame(width: 70, alignment: .trailing)
            .disabled(!editable || editing != nil)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(editing?.original?.id == d.id ? Theme.raised : Color.clear)
    }

    private var intranet: some View {
        VStack(alignment: .leading, spacing: 8) {
            Eyebrow(text: "Intranet suffixes")
            Text("Company-internal domains that must always go direct (never through the iPhone), e.g. corp.example.com. Do not add sites you want to fail over. local, lan, internal and home.arpa are always direct.")
                .font(.system(size: 12)).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                InputField(placeholder: "corp.example.com, intranet.example", text: $intranetText, background: Theme.surface)
                Button(store.rules?.editable == false ? "Save and create rules" : "Save") {
                    Task {
                        intranetError = await store.saveIntranet(intranetText)
                        if intranetError == nil { intranetText = store.rules?.intranet.joined(separator: ", ") ?? intranetText }
                    }
                }
                .buttonStyle(.vercelPrimary)
                .disabled(store.rules == nil || (store.rules?.editable == true
                    && normalized(intranetText) == (store.rules?.intranet ?? []) && store.rules?.intranetReviewed == true))
            }
            if let e = intranetError { Text(e).font(.system(size: 12)).foregroundStyle(Theme.red).textSelection(.enabled) }
        }
    }

    private func normalized(_ s: String) -> [String] {
        s.replacingOccurrences(of: "，", with: ",").split(whereSeparator: { $0 == "," || $0.isWhitespace }).map { $0.lowercased() }
    }

    private func save() {
        guard let e = editing else { return }
        editing?.saving = true
        editing?.error = nil
        Task {
            if let err = await store.saveDestination(e.draft, replacing: e.original) {
                editing?.saving = false
                editing?.error = err
            } else {
                editing = nil
            }
        }
    }
}

private struct EditorPanel: View {
    @Binding var editing: RulesSheet.Editing
    let cancel: () -> Void
    let save: () -> Void

    var body: some View {
        let isNew = editing.original == nil
        let problem = editing.draft.problem
        VStack(alignment: .leading, spacing: 14) {
            Text(isNew ? "New destination" : "Edit \(editing.original?.id ?? "")").font(.system(size: 15, weight: .semibold))
            HStack(alignment: .top, spacing: 14) {
                field("ID", "reports", $editing.draft.id, width: 150)
                field("Host", "reports.example.com", $editing.draft.host, width: nil)
                field("Port", "443", Binding(get: { String(editing.draft.port) },
                                             set: { editing.draft.port = Int($0.filter(\.isNumber)) ?? 0 }), width: 70)
            }
            if editing.draft.isWildcard {
                field("Probe host (optional for www.*. and *. wildcards)", "www.demo.example.com", $editing.draft.probe, width: nil)
            }
            HStack(spacing: 18) {
                Toggle("direct (Wi-Fi)", isOn: .constant(true)).disabled(true)
                Toggle("iphone (fallback)", isOn: $editing.draft.useIphone)
                Spacer()
            }
            .toggleStyle(.checkbox).font(.system(size: 12))
            Text(verbatim: "Host: an exact hostname, or one wildcard label such as www.*.example.com. IP addresses are not supported in Wi-Fi + iPhone mode.")
                .font(.system(size: 11)).foregroundStyle(Theme.tertiary)
            if let msg = editing.error ?? (editing.draft.id.isEmpty && editing.draft.host.isEmpty ? nil : problem) {
                Text(msg).font(.system(size: 12)).foregroundStyle(editing.error == nil ? Theme.amber : Theme.red)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel", action: cancel).buttonStyle(.vercel)
                Button(isNew ? "Add" : "Save", action: save).buttonStyle(.vercelPrimary).keyboardShortcut(.defaultAction)
                    .disabled(problem != nil || editing.saving
                              || (!isNew && editing.original.map(DestinationDraft.init) == editing.draft))
            }
        }
        .padding(18)
        .background(Theme.surface)
        .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(Theme.borderStrong, lineWidth: 1))
    }

    private func field(_ label: String, _ placeholder: String, _ text: Binding<String>, width: CGFloat?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Eyebrow(text: label)
            InputField(placeholder: placeholder, text: text, background: Theme.background)
        }
        .frame(width: width)
        .frame(maxWidth: width == nil ? .infinity : nil)
    }
}

/// A text field that renders as plain text in snapshots (ImageRenderer cannot draw AppKit text fields).
private struct InputField: View {
    @Environment(\.isSnapshot) private var isSnapshot
    let placeholder: String
    @Binding var text: String
    let background: Color

    var body: some View {
        Group {
            if isSnapshot {
                Text(verbatim: text.isEmpty ? placeholder : text).foregroundStyle(text.isEmpty ? Theme.tertiary : Theme.text)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                TextField(placeholder, text: $text).textFieldStyle(.plain)
            }
        }
        .font(Theme.mono).padding(.horizontal, 10).frame(height: 32)
        .background(background)
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.borderStrong, lineWidth: 1))
    }
}

struct InfoBanner: View {
    let title: String
    let text: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text)
            Text(text).font(.system(size: 12)).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface)
        .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(Theme.amber.opacity(0.6), lineWidth: 1))
    }
}
