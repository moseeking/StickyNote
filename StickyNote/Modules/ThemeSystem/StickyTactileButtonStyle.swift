import SwiftUI

enum PaperMotion {
    static let hover = Animation.easeOut(duration: 0.14)
    static let press = Animation.easeOut(duration: 0.075)
    static let lift = Animation.spring(duration: 0.26, bounce: 0.15)
    static let preview = Animation.spring(duration: 0.28, bounce: 0.12)
    static let landing = Animation.spring(duration: 0.36, bounce: 0.13)
    static let tuck = Animation.timingCurve(0.35, 0, 0.48, 1, duration: 0.19)
    static let ink = Animation.easeInOut(duration: 0.20)
}

/// Physical spring press-and-rebound button style giving stationery controls tangible tactile weight.
struct StickyTactileButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.95 : 1.0)
            .animation(
                reduceMotion ? nil : (configuration.isPressed ? PaperMotion.press : PaperMotion.lift),
                value: configuration.isPressed
            )
    }
}
