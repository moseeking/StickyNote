import AppKit

/// The window includes transparent shadow margins. Hit test the visible
/// sheet, using the same eight regions for the cursor and the drag.
struct FloatingPaperResize {
    typealias Position = NSCursor.FrameResizePosition
    static let outside: CGFloat = 2
    static let corner: CGFloat = 13
    let position: Position
    let origin: CGPoint
    let initialFrame: CGRect
    var visibleFrames: [CGRect] = []

    static func regions(in bounds: CGRect) -> [(Position, CGRect)] {
        let paper = FloatingWindowGeometry.paperRect(in: bounds)
        let band: CGFloat = 8
        let outer = paper.insetBy(dx: -outside, dy: -outside)
        let inner = paper.insetBy(dx: corner, dy: corner)
        let square = corner + outside
        return [
            (.topLeft, CGRect(x: outer.minX, y: inner.maxY, width: square, height: square)),
            (.topRight, CGRect(x: inner.maxX, y: inner.maxY, width: square, height: square)),
            (.bottomLeft, CGRect(x: outer.minX, y: outer.minY, width: square, height: square)),
            (.bottomRight, CGRect(x: inner.maxX, y: outer.minY, width: square, height: square)),
            (.top, CGRect(x: inner.minX, y: outer.maxY - band, width: inner.width, height: band)),
            (.bottom, CGRect(x: inner.minX, y: outer.minY, width: inner.width, height: band)),
            (.left, CGRect(x: outer.minX, y: inner.minY, width: band, height: inner.height)),
            (.right, CGRect(x: outer.maxX - band, y: inner.minY, width: band, height: inner.height))
        ]
    }

    /// Anchor the opposite edges even when the pointer crosses the minimum.
    /// Always measure in screen coordinates, independent of window movement.
    func frame(at point: CGPoint) -> CGRect {
        let minimum = FloatingWindowGeometry.minimumSize
        let dx = (point.x - origin.x).rounded()
        let dy = (point.y - origin.y).rounded()
        var result = initialFrame
        switch position {
        case .left, .topLeft, .bottomLeft:
            result.size.width = max(minimum.width, initialFrame.width - dx)
            result.origin.x = initialFrame.maxX - result.width
        case .right, .topRight, .bottomRight:
            result.size.width = max(minimum.width, initialFrame.width + dx)
        default: break
        }
        switch position {
        case .bottom, .bottomLeft, .bottomRight:
            result.size.height = max(minimum.height, initialFrame.height - dy)
            result.origin.y = initialFrame.maxY - result.height
        case .top, .topLeft, .topRight:
            result.size.height = max(minimum.height, initialFrame.height + dy)
            result.size.height = FloatingWindowGeometry.topResizeHeight(for: result, in: visibleFrames)
        default: break
        }
        return result
    }
}
