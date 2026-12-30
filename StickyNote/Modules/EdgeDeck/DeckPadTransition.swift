import CoreGraphics

/// The same lifted sheet is drawn by the button and by the first frame of the editor.
nonisolated struct DeckPadLift: Equatable, Sendable {
    let center: CGPoint
    let size: CGSize
    let scale: CGFloat
    let edge: DeckEdge

    static func side(scale: CGFloat) -> CGFloat { max(22, 30 * scale) }

    static func fromPad(in frame: CGRect, scale: CGFloat, edge: DeckEdge) -> Self {
        let side = side(scale: scale)
        let center = edge == .bottom
            ? CGPoint(x: frame.midX - 3 * scale, y: frame.midY)
            : CGPoint(x: frame.midX, y: frame.midY - 3 * scale)
        return Self(center: center,
                    size: CGSize(width: side, height: side), scale: scale, edge: edge)
    }

    var cornerRadius: CGFloat { 6 * scale }
    var angle: Double { edge == .bottom ? -3 : edge == .right ? -7 : 7 }
    var offset: CGSize {
        if edge == .bottom { return CGSize(width: 0, height: -13 * scale) }
        return CGSize(width: (edge == .right ? -8 : 8) * scale, height: -9 * scale)
    }
    var peel: CGFloat { min(size.width, size.height) * 0.66 }
    var zoom: CGFloat { 1.18 }

    /// Slide the stock and the rest of the fan under the bezel together.
    static func retreat(scale: CGFloat, edge: DeckEdge) -> CGSize {
        let distance = DeckGeometry.padSize(scale: scale).width + 8 * scale
        if edge == .bottom { return CGSize(width: 0, height: distance) }
        return CGSize(width: edge == .left ? -distance : distance, height: 0)
    }
}

/// SwiftUI measures from the top left. AppKit moves the window using bottom-left screen coordinates.
nonisolated struct DeckPadTransition: Equatable, Sendable {
    /// Leave the last few points of expansion to the live editor and cover together.
    static let landingScale: CGFloat = 0.978

    let lift: DeckPadLift
    let startCenter: CGPoint
    let extraBottom: CGFloat
    let extraRight: CGFloat

    init(lift: DeckPadLift, fan: CGRect, editor: CGRect) {
        self.lift = lift
        let center = CGPoint(
            x: fan.minX - editor.minX + lift.center.x + lift.offset.width,
            y: editor.maxY - fan.maxY + lift.center.y + lift.offset.height
        )
        startCenter = center
        // A long fan can put the pad beyond the editor. The cover scales
        // around the midpoint along the dock, so each end loses half the
        // change in length. Reserve the rotated corner and its shadow too.
        let angle = abs(lift.angle) * .pi / 180
        let extent = lift.size.width * lift.zoom * (cos(angle) + sin(angle)) / 2 + 4 * lift.scale
        let visibleEnd = (1 + Self.landingScale) / 2
        let bottom = lift.edge == .bottom
        extraRight = bottom ? max(0, ceil((center.x + extent) / visibleEnd - editor.width)) : 0
        extraBottom = bottom ? 0 : max(0, ceil((center.y + extent) / visibleEnd - editor.height))
    }

    func canvas(for editor: CGRect) -> CGRect {
        CGRect(x: editor.minX, y: editor.minY - extraBottom,
               width: editor.width + extraRight, height: editor.height + extraBottom)
    }

    /// The shared SwiftUI container starts slightly smaller than the window.
    /// Undo that scale at the button, then release it as the paper unfolds.
    func coverTransform(at progress: CGFloat, around anchor: CGPoint) -> CGAffineTransform {
        let extra = (1 / Self.landingScale - 1) * (1 - progress)
        return CGAffineTransform(a: 1 + extra, b: 0, c: 0, d: 1 + extra,
                                 tx: -anchor.x * extra, ty: -anchor.y * extra)
    }

    func frame(at progress: CGFloat, destination: CGRect) -> CGRect {
        let t = min(1, max(0, progress))
        // On the bottom shelf the pad may start beyond the editor's right
        // edge. Spread along the shelf first and keep the paper's foot seated.
        let bottom = lift.edge == .bottom
        let horizontal = bottom ? t + 0.38 * t * (1 - t) : t
        let width = lift.size.width * lift.zoom * (1 - horizontal) + destination.width * horizontal
        let height = lift.size.height * lift.zoom * (1 - t) + destination.height * t
        let arc = 4 * t * (1 - t) * lift.scale
        // Pull inwards while tilted so the rotating corners clear the screen edge.
        let inward: CGFloat = bottom ? 0 : lift.edge == .right ? -1 : 1
        let x = startCenter.x * (1 - horizontal) + destination.midX * horizontal + inward * 11 * arc
        let y = startCenter.y * (1 - t) + destination.midY * t - (bottom ? 3 : 12) * arc
        return CGRect(x: x - width / 2, y: y - height / 2, width: width, height: height)
    }
}
