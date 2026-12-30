import CoreGraphics

/// Screen-space geometry snapshot captured when the user grabs a sticky note's top header strip
/// to tear it directly out of the EdgeDeck into a cursor-following floating window.
nonisolated struct HeaderDetachDragContext: Sendable {
    let startMouse: CGPoint
    let currentMouse: CGPoint
    let headerTopY: CGFloat
    let sourceWindowFrame: CGRect
}
