import AppKit
import SwiftUI

/// Every tab has a complete sheet, even when the hit target is a sliver.
/// Rectangles are in bottom-up AppKit coordinates, before screen clipping.
nonisolated struct DeckSheetPlacement {
    let edge: DeckEdge
    let scale: CGFloat
    let slot: CGRect
    let rail: CGRect
    let hasRow: Bool
    let index: Int
    let docked: CGRect
    let lifted: CGRect

    static let sideTuck: CGFloat = 8
    static func size(edge: DeckEdge, scale: CGFloat) -> CGSize {
        edge == .bottom
            ? CGSize(width: DeckGeometry.bottomSheetWidth * scale, height: DeckGeometry.bottomSheetHeight * scale)
            : CGSize(width: (DeckGeometry.previewWidth + sideTuck) * scale, height: DeckGeometry.sheetHeight * scale)
    }

    /// The start of the uncut hit view gives the seam's origin even when
    /// scrolling has hidden its first few lines. For a clip, slide all the
    /// way behind the bundle rather than stretching the page to a marker.
    init(edge: DeckEdge, scale: CGFloat, slot: CGRect, row: CGRect?, rail: CGRect, index: Int = 0) {
        self.edge = edge
        self.scale = scale
        self.slot = slot
        self.rail = rail
        self.index = index
        hasRow = row != nil
        let size = Self.size(edge: edge, scale: scale)
        let leading = row?.minX ?? slot.midX - size.width / 2
        let top = row?.maxY ?? slot.midY + size.height / 2
        let tuck = Self.sideTuck * scale
        switch edge {
        case .left:
            docked = CGRect(x: (row == nil ? rail.minX : slot.maxX) - size.width,
                            y: top - size.height, width: size.width, height: size.height)
            lifted = docked.offsetBy(dx: rail.minX - tuck - docked.minX, dy: 0)
        case .right:
            docked = CGRect(x: row == nil ? rail.maxX : slot.minX,
                            y: top - size.height, width: size.width, height: size.height)
            lifted = docked.offsetBy(dx: rail.maxX + tuck - docked.maxX, dy: 0)
        case .bottom:
            docked = CGRect(x: leading, y: (row == nil ? rail.minY : slot.maxY) - size.height,
                            width: size.width, height: size.height)
            lifted = docked.offsetBy(dx: 0, dy: rail.minY + DeckGeometry.bottomPreviewHeight * scale - docked.maxY)
        }
    }
}

/// Apply the resting shadow before the live tab rotates.
struct DeckTabShadow: ViewModifier {
    @Environment(\.workspaceSnapshot) private var snapshot
    @Environment(\.displayScale) private var displayScale
    let edge: DeckEdge
    let scale: CGFloat
    let tokens: ThemeSurfaceTokens
    let lifted: Bool

    func body(content: Content) -> some View {
        if edge == .bottom {
            content
                .deckShadow(color: .black.opacity(lifted ? 0.24 : 0.18),
                        radius: (lifted ? 7 : 3) * scale, x: -1, y: (lifted ? -3 : -1))
        } else {
            // At small sizes the bitmap blur otherwise truncates a fractional
            // pixel from the wide penumbra along the exposed side.
            let soft = (lifted ? 12 : 5) * scale
            let radius = snapshot ? (soft * displayScale).rounded() / displayScale : soft
            content
                .deckShadow(color: .black.opacity(0.14), radius: 1.4 * scale, y: 1.5 * scale)
                .deckShadow(color: .black.opacity(tokens.shadowOpacity * (lifted ? 1.2 : 0.65)),
                        radius: radius,
                        x: (edge == .right ? -1 : 1) * (lifted ? 5 : 2) * scale,
                        y: (lifted ? 6 : 2) * scale)
        }
    }
}

/// Used by the live hover and by the independent paper layers. Rendering
/// only uses the existing summary, never another read from Notes.
struct DeckTabPaper: Hashable {
    let note: WorkspaceNote
    let index: Int
    let tokens: ThemeSurfaceTokens
    let edge: DeckEdge
    let scale: CGFloat
    let isLast: Bool
    let isFloating: Bool

    func oriented(_ edge: DeckEdge) -> Self {
        Self(note: note, index: index, tokens: tokens, edge: edge, scale: scale, isLast: isLast, isFloating: isFloating)
    }

    func sheet(showsPreview: Bool, fullTitle: Bool,
               dragging: Bool = false, transition: AnyTransition = .identity) -> some View {
        let bottom = edge == .bottom
        let size = DeckSheetPlacement.size(edge: edge, scale: scale)
        let tuck = bottom ? size.height - DeckGeometry.bottomPreviewHeight * scale
                          : DeckSheetPlacement.sideTuck * scale
        let overlap = bottom ? DeckGeometry.edgeStrip * scale : DeckPaperFormat.tab.seamCenter(scale)
        let inset = tuck + (isLast ? 0 : overlap)
        return DeckPaperSheet(tokens: tokens, title: note.displayTitle, edge: edge, scale: scale,
                              isPinned: note.isPinned, isFloating: isFloating, isFullyExposed: fullTitle,
                              isDragging: dragging) {
            Color.clear.overlay {
                if showsPreview {
                    DeckTabPreviewContentView(note: note, tokens: tokens, scale: scale, showsTitle: !bottom)
                        .padding(bottom ? .bottom : edge == .right ? .trailing : .leading, inset)
                        .transition(transition)
                }
            }
        }
        .frame(width: size.width, height: size.height)
    }

    func image(pixels: CGFloat, fullTitle: Bool = true) -> CGImage? {
        let renderer = ImageRenderer(content: sheet(showsPreview: true, fullTitle: fullTitle)
            .environment(\.colorScheme, .light))
        renderer.scale = pixels
        return renderer.cgImage
    }
}

extension DeckSheetPlacement {
    /// The editor changes size once. During insertion the whole preview
    /// translates as a rigid sheet, past the bezel and under its neighbours.
    static let previewTime: CGFloat = 0.54
    static let contactTime: CGFloat = 0.91

    func returning(from page: CGRect, floating: Bool, at time: CGFloat) -> (frame: CGRect, angle: CGFloat) {
        if time < Self.previewTime {
            let t = time / Self.previewTime
            if floating {
                let pose = PaperRoute(kind: .putAway, start: page, end: lifted).pose(at: t)
                // A very wide or tall editor needs to shed its extra size
                // before preview ink appears. Give an off-screen drag the same
                // visible leading edge throughout that extra contraction.
                let ratio = max(page.width / lifted.width, page.height / lifted.height)
                var size = pose.size
                if ratio > 3 {
                    let fraction = pow(1 - t * t * (3 - 2 * t), log(ratio) / log(3))
                    size.width = lifted.width + (page.width - lifted.width) * fraction
                    size.height = lifted.height + (page.height - lifted.height) * fraction
                }
                var origin = CGPoint(x: pose.center.x - size.width / 2, y: pose.center.y - size.height / 2)
                switch edge {
                case .left where page.minX < rail.minX: origin.x += (pose.size.width - size.width) / 2
                case .right where page.maxX > rail.maxX: origin.x -= (pose.size.width - size.width) / 2
                case .bottom where page.minY < rail.minY: origin.y += (pose.size.height - size.height) / 2
                default: break
                }
                return (CGRect(origin: origin, size: size), pose.tilt)
            }
            let route = DeckTabRoute(start: lifted, end: page, edge: edge)
            return (route.frame(at: t * 0.80, closing: true), 0)
        }
        let amount = DeckFoldLayout.fade(time, from: Self.previewTime, to: Self.contactTime)
        return (lifted.offsetBy(dx: (docked.minX - lifted.minX) * amount,
                                dy: (docked.minY - lifted.minY) * amount), 0)
    }

    /// Cut holes only in the screen-space overlay. The sheet backing and
    /// printed surface stay full size, including when the first row is scrolled.
    func occlusions(in area: CGRect) -> [CGRect] {
        let exposure = edge == .bottom ? DeckGeometry.bottomExposure(index: index + 1, scale: scale)
                                       : DeckGeometry.sideExposure(index: index + 1, scale: scale)
        let depth = hasRow ? exposure - 0.6 * scale : DeckGeometry.edgeStrip * scale
        let border: CGRect
        if edge == .bottom {
            border = CGRect(x: area.minX, y: rail.minY, width: area.width, height: depth)
        } else {
            border = CGRect(x: edge == .left ? rail.minX : rail.maxX - depth, y: area.minY,
                            width: depth, height: area.height)
        }
        guard hasRow else { return [border.intersection(rail)].filter { !$0.isEmpty } }
        var occluded: [CGRect] = []
        if edge == .bottom {
            if docked.minX < slot.minX - 0.5 {
                occluded.append(border.divided(atDistance: slot.minX - border.minX, from: .minXEdge).slice)
            }
            if docked.maxX > slot.maxX + 0.5 {
                occluded.append(border.divided(atDistance: border.maxX - slot.maxX, from: .maxXEdge).slice)
            }
        } else {
            if docked.maxY > slot.maxY + 0.5 {
                occluded.append(border.divided(atDistance: border.maxY - slot.maxY, from: .maxYEdge).slice)
            }
            if docked.minY < slot.minY - 0.5 {
                occluded.append(border.divided(atDistance: slot.minY - border.minY, from: .minYEdge).slice)
            }
        }
        return occluded.filter { !$0.isEmpty }
    }

    // The overlay can extend behind the rail after an off-screen drop
    // or AppKit shifting its window to clear the menu bar.
    func receivingArea(in area: CGRect) -> CGRect {
        let edgeAndDistance: (CGRectEdge, CGFloat) = switch edge {
        case .left: (.minXEdge, rail.minX - area.minX)
        case .right: (.maxXEdge, area.maxX - rail.maxX)
        case .bottom: (.minYEdge, rail.minY - area.minY)
        }
        guard edgeAndDistance.1 > 0 else { return area }
        return area.divided(atDistance: edgeAndDistance.1, from: edgeAndDistance.0).remainder
    }

    func canvas(covering page: CGRect, floating: Bool) -> CGRect {
        let area = page.union(lifted).union(slot)
        let padding = floating ? CGSize(width: 42, height: 90) : .zero
        var frame = area.insetBy(dx: -padding.width, dy: -padding.height)
        switch edge {
        case .left:
            let start = min(page.minX, rail.minX)
            frame.size.width = frame.maxX - start
            frame.origin.x = start
        case .right:
            frame.size.width = max(page.maxX, rail.maxX) - frame.minX
        case .bottom:
            let start = min(page.minY, rail.minY)
            frame.size.height = frame.maxY - start
            frame.origin.y = start
        }
        return frame.integral
    }
}
