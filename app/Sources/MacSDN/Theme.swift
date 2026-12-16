import AppKit
import NetswKit
import SwiftUI

/// Vercel-like palette: monochrome surfaces, 1px borders, one status accent per state.
enum Theme {
    static func dynamic(dark: UInt32, light: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return NSColor(hex: isDark ? dark : light)
        })
    }

    static let background = dynamic(dark: 0x000000, light: 0xFFFFFF)
    static let surface = dynamic(dark: 0x0A0A0A, light: 0xFAFAFA)
    static let raised = dynamic(dark: 0x111111, light: 0xF2F2F2)
    static let border = dynamic(dark: 0x262626, light: 0xEAEAEA)
    static let borderStrong = dynamic(dark: 0x3D3D3D, light: 0xD4D4D4)
    static let text = dynamic(dark: 0xEDEDED, light: 0x0A0A0A)
    static let secondary = dynamic(dark: 0xA1A1A1, light: 0x666666)
    static let tertiary = dynamic(dark: 0x6B6B6B, light: 0x999999)
    static let inverseText = dynamic(dark: 0x000000, light: 0xFFFFFF)

    static let green = Color(nsColor: NSColor(hex: 0x3FCF8E))
    static let amber = Color(nsColor: NSColor(hex: 0xF5A524))
    static let red = Color(nsColor: NSColor(hex: 0xF04B4B))
    static let gray = dynamic(dark: 0x4D4D4D, light: 0xC2C2C2)

    static func color(_ c: Condition) -> Color {
        switch c {
        case .healthy: green
        case .degraded: amber
        case .down: red
        case .unknown: gray
        }
    }

    static func color(_ o: Overall) -> Color {
        switch o {
        case .green: green
        case .amber: amber
        case .red: red
        case .off: gray
        }
    }

    static func nsColor(_ o: Overall) -> NSColor {
        switch o {
        case .green: NSColor(hex: 0x3FCF8E)
        case .amber: NSColor(hex: 0xF5A524)
        case .red: NSColor(hex: 0xF04B4B)
        case .off: NSColor(hex: 0x8A8A8A)
        }
    }

    static let mono = Font.system(size: 12, design: .monospaced)
    static let monoSmall = Font.system(size: 11, design: .monospaced)
    static let label = Font.system(size: 11, weight: .medium)
    static let body = Font.system(size: 13)
    static let title = Font.system(size: 20, weight: .semibold)
    static let metric = Font.system(size: 24, weight: .semibold)
    static let radius: CGFloat = 8
}

extension NSColor {
    convenience init(hex: UInt32) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

extension Overall {
    var title: String {
        switch self {
        case .green: "Healthy"
        case .amber: "Degraded"
        case .red: "Needs attention"
        case .off: "Off"
        }
    }
}

extension Condition {
    var title: String {
        switch self {
        case .healthy: "Healthy"
        case .degraded: "Fallback"
        case .down: "Down"
        case .unknown: "Unknown"
        }
    }
}

/// Non-template image so the menu bar shows the real status color.
@MainActor func statusDotImage(_ overall: Overall) -> NSImage {
    let size = NSSize(width: 18, height: 18)
    let image = NSImage(size: size, flipped: false) { _ in
        let rect = NSRect(x: 4, y: 4, width: 10, height: 10)
        let path = NSBezierPath(ovalIn: rect)
        if overall == .off {
            NSColor(hex: 0x8A8A8A).setStroke()
            path.lineWidth = 1.5
            path.stroke()
        } else {
            Theme.nsColor(overall).setFill()
            path.fill()
        }
        return true
    }
    image.isTemplate = false
    image.accessibilityDescription = "mac-sdn \(overall.title)"
    return image
}
