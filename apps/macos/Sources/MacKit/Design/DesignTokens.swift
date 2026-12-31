import AppKit
import SwiftUI

/// Semantic tokens for Mac's native surfaces.
///
/// Every colour comes from AppKit's system palette so light/dark appearance,
/// Increase Contrast and Reduce Transparency keep working without custom
/// branching. Spacing sits on a 4-pt grid and radii follow system controls.
public enum DesignTokens {
    public enum Spacing {
        public static let xs: CGFloat = 4
        public static let sm: CGFloat = 8
        public static let md: CGFloat = 12
        public static let lg: CGFloat = 16
        public static let xl: CGFloat = 24
        public static let xxl: CGFloat = 32
    }

    public enum Radius {
        public static let tile: CGFloat = 6
        public static let small: CGFloat = 8
        public static let card: CGFloat = 12
        public static let window: CGFloat = 16
    }

    /// AppKit-side semantic colours, for views that are not SwiftUI.
    public enum SystemColors {
        public static let label = NSColor.labelColor
        public static let secondaryLabel = NSColor.secondaryLabelColor
        public static let tertiaryLabel = NSColor.tertiaryLabelColor
        public static let separator = NSColor.separatorColor
        public static let controlBackground = NSColor.controlBackgroundColor
        public static let windowBackground = NSColor.windowBackgroundColor
        public static let accent = NSColor.controlAccentColor
        public static let success = NSColor.systemGreen
        public static let warning = NSColor.systemOrange
        public static let danger = NSColor.systemRed
        public static let info = NSColor.systemBlue
    }

    /// SwiftUI semantic colours, all derived from the system palette so
    /// appearance changes and accessibility settings apply automatically.
    public enum Palette {
        public static let label = Color(nsColor: SystemColors.label)
        public static let secondaryLabel = Color(nsColor: SystemColors.secondaryLabel)
        public static let tertiaryLabel = Color(nsColor: SystemColors.tertiaryLabel)
        public static let separator = Color(nsColor: SystemColors.separator)
        public static let controlBackground = Color(nsColor: SystemColors.controlBackground)
        public static let windowBackground = Color(nsColor: SystemColors.windowBackground)
        public static let accent = Color(nsColor: SystemColors.accent)
        public static let success = Color(nsColor: SystemColors.success)
        public static let warning = Color(nsColor: SystemColors.warning)
        public static let danger = Color(nsColor: SystemColors.danger)
        public static let info = Color(nsColor: SystemColors.info)
    }

    public enum Typography {
        public static let title = Font.title
        public static let title2 = Font.title2
        public static let title3 = Font.title3
        public static let headline = Font.headline
        public static let body = Font.body
        public static let callout = Font.callout
        public static let caption = Font.caption
        public static let caption2 = Font.caption2

        /// Tabular figures for changing numbers such as meters and timers.
        public static func digits(_ font: Font = .body) -> Font {
            font.monospacedDigit()
        }
    }
}

/// A rounded square with an SF Symbol, used for sidebar rows and permission
/// lists. Decorative: callers pair it with a text label.
public struct SymbolTile: View {
    private let systemName: String
    private let tint: Color
    private let size: CGFloat

    public init(systemName: String, tint: Color, size: CGFloat = 22) {
        self.systemName = systemName
        self.tint = tint
        self.size = size
    }

    public var body: some View {
        RoundedRectangle(cornerRadius: DesignTokens.Radius.tile, style: .continuous)
            .fill(tint.gradient)
            .frame(width: size, height: size)
            .overlay {
                Image(systemName: systemName)
                    .font(.system(size: size * 0.52, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .accessibilityHidden(true)
    }
}
