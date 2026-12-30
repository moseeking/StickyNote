import SwiftUI

/// Animatable upturned paper flap matching `StickyPadDogEarSheetShape`'s diagonal crease,
/// rendering the light-catching paper underside as the bottom-right corner curls toward top-left.
nonisolated struct StickyPadDogEarFlapShape: Shape {
    var peelSize: CGFloat

    var animatableData: CGFloat {
        get { peelSize }
        set { peelSize = newValue }
    }

    func path(in rect: CGRect) -> Path {
        guard rect.width > 4, rect.height > 4 else {
            return Path()
        }

        let maxDim = min(rect.width, rect.height)
        let d = min(max(peelSize, 0), maxDim * 0.88)
        guard d >= 1 else {
            return Path()
        }

        let rightCrease = CGPoint(x: rect.maxX, y: max(rect.minY, rect.maxY - d))
        let bottomCrease = CGPoint(x: max(rect.minX, rect.maxX - d), y: rect.maxY)
        let curledTip = CGPoint(x: rect.maxX - d * 0.90, y: rect.maxY - d * 0.90)

        let creaseControl = CGPoint(x: rect.maxX - d * 0.44, y: rect.maxY - d * 0.44)
        let leftEdgeControl = CGPoint(x: rect.maxX - d * 0.97, y: rect.maxY - d * 0.46)
        let topEdgeControl = CGPoint(x: rect.maxX - d * 0.46, y: rect.maxY - d * 0.97)

        var path = Path()
        path.move(to: rightCrease)
        path.addQuadCurve(to: bottomCrease, control: creaseControl)
        path.addQuadCurve(to: curledTip, control: leftEdgeControl)
        path.addQuadCurve(to: rightCrease, control: topEdgeControl)
        path.closeSubpath()
        return path
    }
}
