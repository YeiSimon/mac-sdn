import NetswKit
import SwiftUI

struct Dot: View {
    let color: Color
    var size: CGFloat = 8
    var glow = false
    var body: some View {
        Circle().fill(color).frame(width: size, height: size)
            .overlay(glow ? Circle().stroke(color.opacity(0.35), lineWidth: 3).frame(width: size + 4, height: size + 4) : nil)
    }
}

struct Card<Content: View>: View {
    var padding: CGFloat = 20
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.surface)
            .overlay(RoundedRectangle(cornerRadius: Theme.radius).strokeBorder(Theme.border, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: Theme.radius))
    }
}

struct SectionHeader<Trailing: View>: View {
    let title: String
    var subtitle: String?
    @ViewBuilder var trailing: Trailing
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.text)
                if let subtitle { Text(subtitle).font(.system(size: 12)).foregroundStyle(Theme.secondary) }
            }
            Spacer()
            trailing
        }
    }
}

extension SectionHeader where Trailing == EmptyView {
    init(title: String, subtitle: String? = nil) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = EmptyView()
    }
}

/// Small caps label above a value.
struct Eyebrow: View {
    let text: String
    var body: some View {
        Text(text.uppercased()).font(.system(size: 10, weight: .medium)).tracking(0.8).foregroundStyle(Theme.tertiary)
    }
}

struct Pill: View {
    let text: String
    var color: Color? = nil
    var mono = true
    var body: some View {
        HStack(spacing: 6) {
            if let color { Dot(color: color, size: 6) }
            Text(text).font(mono ? Theme.monoSmall : .system(size: 11, weight: .medium)).foregroundStyle(Theme.text)
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(Theme.raised)
        .overlay(Capsule().strokeBorder(Theme.border, lineWidth: 1))
        .clipShape(Capsule())
    }
}

struct VercelButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary, ghost, danger }
    var kind: Kind = .secondary
    var compact = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: compact ? 12 : 13, weight: .medium))
            .padding(.horizontal, compact ? 10 : 14)
            .frame(height: compact ? 26 : 32)
            .foregroundStyle(foreground)
            .background(background.opacity(configuration.isPressed ? 0.8 : 1))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(border, lineWidth: 1))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .opacity(enabled ? 1 : 0.4)
            .contentShape(Rectangle())
    }

    private var foreground: Color {
        switch kind {
        case .primary: Theme.inverseText
        case .danger: Theme.red
        default: Theme.text
        }
    }
    private var background: Color {
        switch kind {
        case .primary: Theme.text
        case .secondary, .danger: Theme.background
        case .ghost: .clear
        }
    }
    private var border: Color {
        switch kind {
        case .primary: Theme.text
        case .secondary: Theme.borderStrong
        case .danger: Theme.red.opacity(0.5)
        case .ghost: .clear
        }
    }
}

extension ButtonStyle where Self == VercelButtonStyle {
    static var vercel: VercelButtonStyle { VercelButtonStyle() }
    static var vercelPrimary: VercelButtonStyle { VercelButtonStyle(kind: .primary) }
    static func vercel(_ kind: VercelButtonStyle.Kind, compact: Bool = false) -> VercelButtonStyle {
        VercelButtonStyle(kind: kind, compact: compact)
    }
}

/// Pure-SwiftUI segmented control (renders in ImageRenderer screenshots, unlike Picker).
struct Segmented<T: Hashable & Identifiable>: View {
    let items: [T]
    @Binding var selection: T
    let label: (T) -> String
    var body: some View {
        HStack(spacing: 2) {
            ForEach(items) { item in
                Button { selection = item } label: {
                    Text(label(item)).font(.system(size: 12, weight: .medium))
                        .foregroundStyle(item == selection ? Theme.text : Theme.secondary)
                        .padding(.horizontal, 10).frame(height: 24)
                        .background(item == selection ? Theme.raised : .clear)
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(item == selection ? Theme.border : .clear, lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
        .padding(2)
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Theme.border, lineWidth: 1))
    }
}

struct Spinner: View {
    var body: some View { ProgressView().controlSize(.small).scaleEffect(0.7).frame(width: 14, height: 14) }
}

func relative(_ date: Date, now: Date) -> String {
    let s = Int(now.timeIntervalSince(date))
    if s < 5 { return "just now" }
    if s < 60 { return "\(s)s ago" }
    if s < 3600 { return "\(s / 60)m ago" }
    if s < 86400 { return "\(s / 3600)h ago" }
    return "\(s / 86400)d ago"
}

func clockTime(_ date: Date, seconds: Bool = true) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = seconds ? "HH:mm:ss" : "HH:mm"
    return f.string(from: date)
}

func dayTime(_ date: Date) -> String {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "MM-dd HH:mm:ss"
    return f.string(from: date)
}
