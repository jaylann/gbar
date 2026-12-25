import AppKit
import SwiftUI

/// SwiftUI `Color` from a hex string, e.g. `"E8843C"` or `"#E8843C"`.
///
/// Accepts an optional leading `#`, and 6-digit RGB or 8-digit RGBA. Malformed
/// input falls back to opaque black so a bad literal never crashes rendering.
extension Color {
    init(hex: String) {
        let cleaned = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        var value: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&value)

        let r, g, b, a: Double
        switch cleaned.count {
        case 8: // RRGGBBAA
            r = Double((value >> 24) & 0xFF) / 255
            g = Double((value >> 16) & 0xFF) / 255
            b = Double((value >> 8) & 0xFF) / 255
            a = Double(value & 0xFF) / 255
        default: // RRGGBB (or malformed → black)
            r = Double((value >> 16) & 0xFF) / 255
            g = Double((value >> 8) & 0xFF) / 255
            b = Double(value & 0xFF) / 255
            a = 1
        }
        self.init(.sRGB, red: r, green: g, blue: b, opacity: a)
    }

    /// Appearance-adaptive color from two hex strings: a deep tone for light mode,
    /// a slightly lifted (still rich) tone for dark mode so it stays legible on the
    /// dark popover material. Avoids stock system colors, which read too bright.
    init(light: String, dark: String) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return NSColor(Color(hex: isDark ? dark : light))
        })
    }
}

/// Design token layer: the single source of truth for color, spacing, radii, and
/// type. Functional dev-tool look — no gradients, no decoration. State colors follow
/// GitHub's Primer semantics as deep/rich appearance-adaptive tones; only the amber
/// brand accent is a fixed hex. Interaction surfaces live in `Surface`, motion in
/// `Motion`.
enum Theme {
    // MARK: - Palette

    enum Palette {
        /// gbar brand accent — the one fixed brand color. For fills and tints only: on white it
        /// reaches 2.7:1, too little for text (`accentText`) and for small shapes (`accentGlyph`).
        static let accent = Color(hex: "E8843C")

        /// The accent as text. A deeper amber in light mode (5.3:1 on white, 4.7:1 on an
        /// accent-tinted chip); dark mode keeps the brand tone (6.5:1).
        static let accentText = Color(light: "AE4F0C", dark: "E8843C")

        /// The accent as a small shape: a star, an underline. Closer to the brand tone than
        /// `accentText`, because shapes need 3:1, not 4.5:1 (3.4:1 on white, 6.5:1 in dark mode).
        static let accentGlyph = Color(light: "D66F1C", dark: "E8843C")

        /// Text and glyphs on an `accent` fill, in both appearances (6.8:1; white is 2.7:1).
        static let onAccent = Color(hex: "1F1206")

        // GitHub-convention issue/PR state colors, as deep/rich appearance-adaptive
        // tones (Primer-style) rather than the too-bright stock system colors.
        static let open = Color(light: "1A7F37", dark: "3FB950")
        static let merged = Color(light: "8250DF", dark: "A371F7")
        static let closed = Color(light: "CF222E", dark: "F85149")
        static let draft = Color(light: "6E7781", dark: "8B949E")
        static let pending = Color(light: "9A6700", dark: "D29922")

        /// Interaction blue — links, keyboard focus, the unseen dot. Kept distinct
        /// from the amber brand accent so "actionable" and "brand" never collide.
        static let link = Color(light: "0969DA", dark: "2F81F7")
    }

    // MARK: - Spacing (8pt grid)

    enum Spacing {
        static let xs: CGFloat = 4
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
        static let xl: CGFloat = 24
    }

    // MARK: - Corner radii

    enum Radius {
        static let sm: CGFloat = 4
        static let md: CGFloat = 8
    }

    // MARK: - Typography

    enum Typography {
        /// Uppercase section headers above a group of rows.
        static let sectionLabel = Font.system(size: 11, weight: .semibold)
        /// Primary text of a PR/issue row.
        static let rowTitle = Font.system(size: 13, weight: .semibold)
        /// Secondary metadata (repo slug, number, author).
        static let caption = Font.system(size: 11)
        /// Code-shaped text: `#123`, branch names, SHAs, durations. Monospaced so it
        /// doesn't jitter when values change on refresh.
        static let mono = Font.system(size: 11, design: .monospaced)
        /// The device-flow user code: display-sized monospace, legible across the room.
        static let deviceCode = Font.system(size: 22, weight: .semibold, design: .monospaced)
    }

    // MARK: - Window/pane dimensions

    enum Layout {
        /// The menu-bar popover's fixed width.
        static let popoverWidth: CGFloat = 480
        /// The popover's cap before its content scrolls.
        static let popoverMaxHeight: CGFloat = 720
        /// Signed-in floor so the popover doesn't collapse between refreshes.
        static let popoverMinHeight: CGFloat = 560
        /// A list row's floor and its inner vertical padding. A two-line row is taller than the
        /// floor; it only matters for one-line rows.
        static let rowMinHeight: CGFloat = 32
        static let rowVerticalPadding: CGFloat = Spacing.xs
        /// The leading icon column every list row shares, so titles line up across row types.
        static let rowIconWidth: CGFloat = 16
        /// The fixed Settings window size (shared by every pane's preview).
        static let settingsWidth: CGFloat = 500
        static let settingsHeight: CGFloat = 560
    }
}

#if DEBUG
#Preview("Theme tokens") {
    let states: [(String, Color)] = [
        ("accent", Theme.Palette.accent),
        ("accentText", Theme.Palette.accentText),
        ("accentGlyph", Theme.Palette.accentGlyph),
        ("onAccent", Theme.Palette.onAccent),
        ("open", Theme.Palette.open),
        ("merged", Theme.Palette.merged),
        ("closed", Theme.Palette.closed),
        ("draft", Theme.Palette.draft),
        ("pending", Theme.Palette.pending),
        ("link", Theme.Palette.link),
    ]
    let spacings: [(String, CGFloat)] = [
        ("xs", Theme.Spacing.xs),
        ("sm", Theme.Spacing.sm),
        ("md", Theme.Spacing.md),
        ("lg", Theme.Spacing.lg),
        ("xl", Theme.Spacing.xl),
    ]

    return VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            Text("PALETTE").font(Theme.Typography.sectionLabel)
            HStack(spacing: Theme.Spacing.sm) {
                ForEach(states, id: \.0) { name, color in
                    VStack(spacing: Theme.Spacing.xs) {
                        RoundedRectangle(cornerRadius: Theme.Radius.sm, style: .continuous)
                            .fill(color)
                            .frame(width: 44, height: 44)
                        Text(name).font(Theme.Typography.caption)
                    }
                }
            }
        }

        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            Text("SPACING").font(Theme.Typography.sectionLabel)
            ForEach(spacings, id: \.0) { name, value in
                HStack(spacing: Theme.Spacing.sm) {
                    Text(name).font(Theme.Typography.caption).frame(width: 24, alignment: .leading)
                    Rectangle()
                        .fill(Theme.Palette.accent)
                        .frame(width: value, height: 12)
                    Text("\(Int(value))pt").font(Theme.Typography.caption).foregroundStyle(.secondary)
                }
            }
        }

        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            Text("TYPOGRAPHY").font(Theme.Typography.sectionLabel)
            Text("Row title").font(Theme.Typography.rowTitle)
            Text("Caption metadata").font(Theme.Typography.caption).foregroundStyle(.secondary)
            Text("feature/mono-123").font(Theme.Typography.mono).foregroundStyle(.secondary)
        }
    }
    .padding(Theme.Spacing.xl)
    .frame(width: 420)
}
#endif
