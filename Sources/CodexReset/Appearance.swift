import AppKit
import SwiftUI

enum Appearance: String {
    case system, light, dark

    var override: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

enum PanelStyle {
    static let background = adaptive(
        light: NSColor(srgbRed: 0.95, green: 0.945, blue: 0.93, alpha: 1),
        dark: .windowBackgroundColor
    )
    static let highlight = adaptive(
        light: NSColor(srgbRed: 0.64, green: 0.27, blue: 0.06, alpha: 1),
        dark: .systemOrange
    )
    static let success = adaptive(
        light: NSColor(srgbRed: 0.08, green: 0.42, blue: 0.2, alpha: 1),
        dark: .systemGreen
    )

    // Keep the white button label legible independently of the surrounding panel.
    static let buttonGradient = [
        Color(red: 0.73, green: 0.32, blue: 0.07),
        Color(red: 0.62, green: 0.24, blue: 0.05)
    ]

    private static func adaptive(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        })
    }
}
