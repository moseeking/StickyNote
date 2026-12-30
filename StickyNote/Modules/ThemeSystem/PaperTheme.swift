import Foundation

/// Airy cotton paper by day, cool tinted card stock by night.
nonisolated struct PaperTheme: Sendable {
    private static let lightPrimaryText = ColorToken(r255: 29, g255: 40, b255: 57)
    private static let lightSecondaryText = ColorToken(r255: 69, g255: 83, b255: 103)
    private static let darkPrimaryText = ColorToken(r255: 245, g255: 245, b255: 248)
    private static let darkSecondaryText = ColorToken(r255: 210, g255: 220, b255: 235)

    // Four pigments define each swatch. Ink and shadow depend only on appearance.
    private static func paper(dark: Bool, surface: UInt32, header: UInt32, accent: UInt32, border: UInt32) -> ThemeSurfaceTokens {
        func rgb(_ hex: UInt32, alpha: Double = 1) -> ColorToken {
            .init(r255: Double(hex >> 16), g255: Double((hex >> 8) & 255), b255: Double(hex & 255), alpha: alpha)
        }
        return ThemeSurfaceTokens(
            surfaceFill: rgb(surface), headerFill: rgb(header), accent: rgb(accent), border: rgb(border),
            dashedDivider: rgb(accent, alpha: dark ? 0.30 : 0.27),
            primaryText: dark ? darkPrimaryText : lightPrimaryText,
            secondaryText: dark ? darkSecondaryText : lightSecondaryText,
            shadowOpacity: dark ? 0.28 : 0.12
        )
    }

    private static let yellow = (
        light: paper(dark: false, surface: 0xFFFEF6, header: 0xFFEA91, accent: 0x925700, border: 0xEFCB56),
        dark: paper(dark: true, surface: 0x23242A, header: 0x674715, accent: 0xFFDC71, border: 0xAC762C)
    )
    private static let mint = (
        light: paper(dark: false, surface: 0xF6FFFC, header: 0x9DF3D9, accent: 0x066E5C, border: 0x58D6B7),
        dark: paper(dark: true, surface: 0x1D272E, header: 0x10574F, accent: 0x76F1D7, border: 0x1C8278)
    )
    private static let sky = (
        light: paper(dark: false, surface: 0xF8FCFF, header: 0xA9DDFF, accent: 0x1165BA, border: 0x6BBDF8),
        dark: paper(dark: true, surface: 0x1E2530, header: 0x204E82, accent: 0x90D8FF, border: 0x357ABA)
    )
    private static let rose = (
        light: paper(dark: false, surface: 0xFFF9FC, header: 0xFFBAD2, accent: 0xAA3062, border: 0xFC8FB7),
        dark: paper(dark: true, surface: 0x26232F, header: 0x713153, accent: 0xFFACCA, border: 0xA85079)
    )
    private static let lavender = (
        light: paper(dark: false, surface: 0xFBFAFF, header: 0xD1BFFF, accent: 0x6F42BB, border: 0xAE93F6),
        dark: paper(dark: true, surface: 0x222332, header: 0x493C81, accent: 0xC7B1FF, border: 0x765EC5)
    )
    private static let ivory = (
        light: paper(dark: false, surface: 0xFFFEFB, header: 0xFFF0D8, accent: 0x8A5832, border: 0xE6C695),
        dark: paper(dark: true, surface: 0x24252A, header: 0x524338, accent: 0xFFDBB1, border: 0x897561)
    )

    func surfaceTokens(for noteColor: NoteColor, isDarkAppearance: Bool) -> ThemeSurfaceTokens {
        let pair = switch noteColor {
        case .yellow: Self.yellow
        case .mint: Self.mint
        case .sky: Self.sky
        case .rose: Self.rose
        case .lavender: Self.lavender
        case .ivory: Self.ivory
        }
        return isDarkAppearance ? pair.dark : pair.light
    }
}
