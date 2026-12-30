import Foundation

/// Visual tokens describing a seamless, vivid, opaque matte sticky-note surface inspired by `docs/sample.png`.
nonisolated struct ThemeSurfaceTokens: Hashable, Sendable {
    /// Primary solid matte sticky-note paper colour across the entire sheet.
    let surfaceFill: ColorToken
    /// Subtle tonal companion colour used for hover wells, badges, and swatch accents.
    let headerFill: ColorToken
    /// Crisp ink / checkbox / pin accent colour harmonised with the sheet.
    let accent: ColorToken
    /// Delicate hairline separator & edge definition colour.
    let border: ColorToken
    /// Signature vertical perforated dashed tear-line colour along the tab spine.
    let dashedDivider: ColorToken
    /// High-contrast primary ink colour for note content and titles.
    let primaryText: ColorToken
    /// Muted ink colour for rotated tab spine labels, completed tasks, and toolbar glyphs.
    let secondaryText: ColorToken
    /// Soft grounded window shadow opacity.
    let shadowOpacity: Double
    /// The deck can use light paper even when the desktop is dark.
    var formatWarning: ColorToken {
        surfaceFill.green > 0.5 ? ColorToken(r255: 149, g255: 28, b255: 17)
                                : ColorToken(r255: 255, g255: 165, b255: 138)
    }

    /// On coloured paper, use this solid fill for other matches and primary ink for the current one.
    var findMatchFill: ColorToken?
}
