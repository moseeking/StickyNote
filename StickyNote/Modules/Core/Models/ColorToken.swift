import Foundation

/// Framework-independent sRGB colour representation kept inside `Core`.
nonisolated struct ColorToken: Hashable, Sendable, Codable {
    let red: Double
    let green: Double
    let blue: Double
    let alpha: Double

    init(red: Double, green: Double, blue: Double, alpha: Double = 1.0) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    /// Convenience initializer accepting 0...255 RGB channel values.
    init(r255: Double, g255: Double, b255: Double, alpha: Double = 1.0) {
        self.red = r255 / 255.0
        self.green = g255 / 255.0
        self.blue = b255 / 255.0
        self.alpha = alpha
    }
}
