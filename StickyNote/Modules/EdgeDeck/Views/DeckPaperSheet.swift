import SwiftUI

/// One material for the live tabs and the six samples in Appearance.
struct DeckPaperSheet<Content: View>: View {
    let tokens: ThemeSurfaceTokens
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.deckDetailOpacity) private var detailOpacity
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    let title: String
    let edge: DeckEdge
    let scale: CGFloat
    var isPinned = false
    var isFloating = false
    var isFullyExposed = false
    var isDragging = false
    @ViewBuilder let content: Content

    var body: some View {
        // Drag and float share the same material opacity. At mouse-up only
        // the fold changes, with no second fade from a fully opaque sheet.
        let translucent = (isDragging || isFloating) && !reduceTransparency && contrast != .increased
        let change = reduceMotion ? nil : Animation.easeInOut(
            duration: translucent ? (isDragging ? 0.09 : 0.20) : DeckPaperFormat.restoreDuration
        )
        DeckPaperSurface(tokens: tokens, edge: edge, scale: scale) {
            DeckTabSpineView(title: title, tokens: tokens, edge: edge, scale: scale,
                             pinProgress: isPinned ? 1 : 0, isFullyExposed: isFullyExposed)
                .animation(reduceMotion ? nil : .linear(duration: isPinned ? 0.46 : 0.37), value: isPinned)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background {
                    // The dashed seam is one point beyond the printed strip.
                    DetachedTabFold(tokens: tokens, edge: edge, scale: scale, amount: isFloating ? 1 : 0)
                        .offset(x: edge == .bottom ? 0 : edge == .right ? scale : -scale,
                                y: edge == .bottom ? scale : 0)
                        .animation(reduceMotion ? nil : (isFloating ? PaperMotion.lift : PaperMotion.tuck), value: isFloating)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                .opacity(detailOpacity)
        } content: {
            content
        }
        .opacity(translucent ? 0.67 : 1)
        .animation(change, value: translucent)
    }
}

nonisolated enum DeckPaperFormat {
    case tab, editor

    static let restoreDuration = 0.13

    func seamCenter(_ scale: CGFloat) -> CGFloat { (self == .editor ? 33 : 30) * scale }
    func gutterWidth(_ scale: CGFloat) -> CGFloat { seamCenter(scale) + scale }
    func stripThickness(_ scale: CGFloat) -> CGFloat { gutterWidth(scale) - 2 * scale }
    func radius(_ scale: CGFloat) -> CGFloat { self == .editor ? 15 * min(scale, 1.2) : 11 * scale }
}

struct DeckPaperSurface<Spine: View, Content: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let tokens: ThemeSurfaceTokens
    let edge: DeckEdge
    let scale: CGFloat
    var format: DeckPaperFormat = .tab
    @ViewBuilder let spine: Spine
    @ViewBuilder let content: Content

    var body: some View {
        let right = edge == .right
        let bottom = edge == .bottom
        let shape = DeckPaperEdge(edge: edge, scale: scale, format: format)
        let thickness = format.stripThickness(scale)
        let strip = spine.frame(width: bottom ? nil : thickness, height: bottom ? thickness : nil)
        let perforation = DeckPerforation(color: tokens.dashedDivider.swiftUIColor, scale: scale, horizontal: bottom)
        let stack = bottom ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        stack {
            if right || bottom {
                strip
                perforation
            }
            content
            if !right && !bottom {
                perforation
                strip
            }
        }
        .environment(\.colorScheme, .light)
        .background {
            tokens.surfaceFill.swiftUIColor
                .overlay(alignment: bottom ? .top : right ? .leading : .trailing) {
                    tokens.headerFill.swiftUIColor
                        .frame(width: bottom ? nil : format.seamCenter(scale),
                               height: bottom ? format.seamCenter(scale) : nil)
                }
                .animation(reduceMotion ? nil : PaperMotion.ink, value: tokens.headerFill)
            PaperFiberTextureView().opacity(0.5)
        }
        .overlay {
            shape.stroke(
                LinearGradient(colors: [.white.opacity(0.8), .white.opacity(0.18), .clear],
                               startPoint: .top, endPoint: .bottom),
                lineWidth: 1.7
            )
        }
        .clipShape(shape)
        .background {
            shape.fill(tokens.border.swiftUIColor).offset(y: 1.1 * scale)
                .animation(reduceMotion ? nil : PaperMotion.ink, value: tokens.headerFill)
        }
        .compositingGroup()
    }
}

/// The small cuts at the ends of the perforation follow the exposed edge when mirrored.
nonisolated struct DeckPaperEdge: Shape {
    let edge: DeckEdge
    let scale: CGFloat
    let format: DeckPaperFormat

    func path(in rect: CGRect) -> Path {
        let outline = RoundedRectangle(cornerRadius: format.radius(scale), style: .continuous).path(in: rect)
        let inset = format.seamCenter(scale)
        let x = edge == .right ? rect.minX + inset : rect.maxX - inset
        let radius = 1.8 * scale
        var cuts = Path()
        let bottom = edge == .bottom
        let centers = bottom
            ? [CGPoint(x: rect.minX, y: rect.minY + inset), CGPoint(x: rect.maxX, y: rect.minY + inset)]
            : [CGPoint(x: x, y: rect.minY), CGPoint(x: x, y: rect.maxY)]
        for center in centers {
            cuts.addEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius))
        }
        return outline.subtracting(cuts)
    }
}

/// The title strip turns back at the perforation when its note is out.
/// The fold stays inside the paper so neither the outside contour nor the
/// space reserved for the first character changes.
private struct DetachedTabFold: View, Animatable {
    let tokens: ThemeSurfaceTokens
    let edge: DeckEdge
    let scale: CGFloat
    var amount: CGFloat

    var animatableData: CGFloat {
        get { amount }
        set { amount = newValue }
    }

    var body: some View {
        if amount > 0 {
            Canvas { context, size in
                let corner = TabCorner(edge: edge, scale: scale, amount: amount)
                let turn = corner.paths(in: size)
                context.fill(turn.back, with: .color(tokens.border.swiftUIColor.mix(with: .black, by: 0.10)))
                var paper = context
                paper.addFilter(.shadow(color: .black.opacity(0.25), radius: scale * amount,
                                        x: edge == .right ? -0.7 * scale : 0.7 * scale,
                                        y: edge == .bottom ? -0.7 * scale : scale))
                let underside = tokens.surfaceFill.swiftUIColor.mix(with: .white, by: 0.65)
                paper.fill(turn.flap, with: .color(underside))
                context.stroke(turn.flap, with: .color(.white.opacity(0.68)),
                               style: StrokeStyle(lineWidth: 0.55 * scale, lineJoin: .round))
            }
            .opacity(min(1, amount * 3))
        }
    }
}

nonisolated struct TabCorner {
    let edge: DeckEdge
    let scale: CGFloat
    let amount: CGFloat

    func paths(in size: CGSize) -> (back: Path, flap: Path) {
        guard amount > 0 else { return (Path(), Path()) }
        // The pin has a minimum size, so the corner must narrow at small scales.
        let depth = (DeckPaperFormat.tab.gutterWidth(scale) - DeckTabSpineView.pinSize(scale)) / 2
        // x runs from the seam toward the free edge, y along the title.
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            let inset = depth * amount * x
            let along = 10 * scale * amount * y
            switch edge {
            case .right: return CGPoint(x: size.width - inset, y: along)
            case .left: return CGPoint(x: inset, y: along)
            case .bottom: return CGPoint(x: along, y: size.height - inset)
            }
        }
        var crease = Path()
        crease.move(to: point(0, 1))
        crease.addQuadCurve(to: point(1, 0), control: point(0.41, 0.41))
        var back = crease
        back.addLine(to: point(0, 0))
        back.closeSubpath()
        var flap = crease
        flap.addCurve(to: point(0.86, 0.75), control1: point(0.9, 0.27), control2: point(0.81, 0.6))
        flap.addQuadCurve(to: point(0.69, 0.88), control: point(0.88, 0.89))
        flap.addQuadCurve(to: point(0, 1), control: point(0.3, 0.85))
        flap.closeSubpath()
        return (back, flap)
    }
}

/// A pair of offset strokes gives each cut a recessed edge without shading the whole sheet.
private struct DeckPerforation: View {
    let color: Color
    let scale: CGFloat
    let horizontal: Bool

    var body: some View {
        Canvas { context, size in
            let style = StrokeStyle(lineWidth: 0.85 * scale, lineCap: .round, dash: [1.6 * scale, 3.2 * scale])
            var cut = Path()
            if horizontal {
                cut.move(to: CGPoint(x: 5 * scale, y: size.height / 2))
                cut.addLine(to: CGPoint(x: size.width - 5 * scale, y: size.height / 2))
            } else {
                cut.move(to: CGPoint(x: size.width / 2, y: 5 * scale))
                cut.addLine(to: CGPoint(x: size.width / 2, y: size.height - 5 * scale))
            }
            context.stroke(cut.offsetBy(dx: 0.7 * scale, dy: 0.6 * scale), with: .color(.white.opacity(0.52)), style: style)
            context.stroke(cut, with: .color(color), style: style)
        }
        .frame(width: horizontal ? nil : 2 * scale, height: horizontal ? 2 * scale : nil)
        .accessibilityHidden(true)
    }
}
