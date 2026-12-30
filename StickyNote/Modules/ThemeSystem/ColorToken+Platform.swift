import AppKit
import SwiftUI

extension ColorToken {
    /// Converts a Core `ColorToken` into a SwiftUI `Color` in the sRGB colour space.
    nonisolated var swiftUIColor: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }

    /// Converts a Core `ColorToken` into an AppKit `NSColor` in the sRGB colour space.
    nonisolated var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }
}
