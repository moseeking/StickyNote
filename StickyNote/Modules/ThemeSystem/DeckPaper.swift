import SwiftUI

extension EnvironmentValues {
    /// Keep the desktop palette for swatches while rendering controls with dark ink.
    @Entry var deckPaperScheme: ColorScheme? = nil
}

extension ThemeManager {
    /// The small paper tabs keep dark ink in both appearances. Tune the pigments
    /// individually at night so the stack stays colourful without a grey overlay.
    func deckPaper(for color: NoteColor, scheme: ColorScheme, expanded: Bool = false) -> ThemeSurfaceTokens {
        let night = scheme == .dark
        let pigment: ColorToken = switch color {
        case .yellow: night ? .init(r255: 237, g255: 203, b255: 116) : .init(r255: 255, g255: 227, b255: 135)
        case .mint: night ? .init(r255: 126, g255: 213, b255: 181) : .init(r255: 150, g255: 229, b255: 199)
        case .sky: night ? .init(r255: 137, g255: 194, b255: 245) : .init(r255: 155, g255: 209, b255: 255)
        case .rose: night ? .init(r255: 245, g255: 158, b255: 142) : .init(r255: 255, g255: 168, b255: 147)
        case .lavender: night ? .init(r255: 185, g255: 170, b255: 239) : .init(r255: 207, g255: 192, b255: 255)
        case .ivory: night ? .init(r255: 231, g255: 214, b255: 180) : .init(r255: 255, g255: 237, b255: 204)
        }
        let base = tokens(for: color, colorScheme: .light)
        // Ease the same pigment towards uncoated stock for the larger reading area.
        let blend = expanded ? (night ? 0.25 : 0.43) : (night ? 0.11 : 0.17)
        return ThemeSurfaceTokens(
            surfaceFill: pigment.mixed(with: base.surfaceFill, fraction: blend),
            headerFill: pigment,
            accent: expanded ? base.accent.mixed(with: base.primaryText, fraction: 0.30) : base.accent,
            border: pigment.mixed(with: base.accent, fraction: 0.29),
            dashedDivider: ColorToken(red: base.accent.red, green: base.accent.green, blue: base.accent.blue, alpha: 0.38),
            primaryText: base.primaryText,
            secondaryText: base.primaryText.mixed(with: base.accent, fraction: 0.25),
            shadowOpacity: night ? 0.24 : 0.16,
            findMatchFill: expanded ? ColorToken(r255: 117, g255: 85, b255: 185) : nil
        )
    }
}

private extension ColorToken {
    func mixed(with other: ColorToken, fraction: Double) -> ColorToken {
        ColorToken(
            red: red + (other.red - red) * fraction,
            green: green + (other.green - green) * fraction,
            blue: blue + (other.blue - blue) * fraction
        )
    }
}
