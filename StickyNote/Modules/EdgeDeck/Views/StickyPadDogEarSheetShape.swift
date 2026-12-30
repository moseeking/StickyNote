import SwiftUI

/// Animatable sticky-note sheet silhouette with a physical dog-ear peel cut away at the bottom-right corner.
///
/// As `peelSize` grows, the curved paper fold crease sweeps smoothly diagonally from bottom-right
/// toward top-left at 120Hz, exposing the waiting sheet underneath on the pad.
nonisolated struct StickyPadDogEarSheetShape: Shape {
    var peelSize: CGFloat
    let cornerRadius: CGFloat
    var creaseDepth: CGFloat = 1

    var animatableData: CGFloat {
        get { peelSize }
        set { peelSize = newValue }
    }

    func path(in rect: CGRect) -> Path {
        guard rect.width > 4, rect.height > 4 else {
            return Path(rect)
        }

        let maxDim = min(rect.width, rect.height)
        let r = max(0, min(cornerRadius, maxDim * 0.25))
        let d = min(max(peelSize, 0), maxDim * 0.88)

        var path = Path()
        // Top-left corner
        path.move(to: CGPoint(x: rect.minX + r, y: rect.minY))
        // Top edge
        path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        if r > 0 {
            path.addQuadCurve(
                to: CGPoint(x: rect.maxX, y: rect.minY + r),
                control: CGPoint(x: rect.maxX, y: rect.minY)
            )
        }

        if d >= 1 {
            let rightCreaseY = max(rect.minY + r, rect.maxY - d)
            let bottomCreaseX = max(rect.minX + r, rect.maxX - d)
            let inset = d * 0.44 * creaseDepth
            let creaseControl = CGPoint(x: rect.maxX - inset, y: rect.maxY - inset)
            // Right edge down to the fold crease
            path.addLine(to: CGPoint(x: rect.maxX, y: rightCreaseY))
            // Soft curved paper-roll crease sweeping diagonally toward top-left
            path.addQuadCurve(
                to: CGPoint(x: bottomCreaseX, y: rect.maxY),
                control: creaseControl
            )
        } else {
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
            if r > 0 {
                path.addQuadCurve(
                    to: CGPoint(x: rect.maxX - r, y: rect.maxY),
                    control: CGPoint(x: rect.maxX, y: rect.maxY)
                )
            }
        }

        // Bottom edge to bottom-left corner
        path.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        if r > 0 {
            path.addQuadCurve(
                to: CGPoint(x: rect.minX, y: rect.maxY - r),
                control: CGPoint(x: rect.minX, y: rect.maxY)
            )
        }
        // Left edge back to top-left corner
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        if r > 0 {
            path.addQuadCurve(
                to: CGPoint(x: rect.minX + r, y: rect.minY),
                control: CGPoint(x: rect.minX, y: rect.minY)
            )
        }
        path.closeSubpath()
        return path
    }
}
