import Observation
import SwiftUI

/// Shared paper palette for SwiftUI and AppKit.
@MainActor
@Observable
final class ThemeManager {
    private let theme = PaperTheme()

    func tokens(for noteColor: NoteColor, colorScheme: ColorScheme) -> ThemeSurfaceTokens {
        theme.surfaceTokens(for: noteColor, isDarkAppearance: colorScheme == .dark)
    }
}
