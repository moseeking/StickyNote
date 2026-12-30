import SwiftUI

/// Measure along the rail, from the grip towards the add button. The viewport
/// can hit the screen limit long before the last note in the folder.
nonisolated struct DeckOverflowLayout {
    let padding: EdgeInsets
    let edge: DeckEdge
    let scale: CGFloat
    let visibleCount: Int
    let tabLimit: Int
    var hasRoomForStack: Bool { growth > 0 }
    private let compactLength: CGFloat
    private let growth: CGFloat
    private let step: CGFloat
    private let first: CGFloat
    static let scrollDuration = 0.19
    static let foldDuration = 0.35
    var duration: Double { Self.foldDuration + 0.055 * Double(min(5, visibleCount)) }

    init(compact: CGRect, expanded: CGRect, edge: DeckEdge, scale: CGFloat, count: Int, canCreate: Bool,
         tabLimit: Int = AppSettings.defaultDeckTabLimit) {
        self.tabLimit = tabLimit
        self.edge = edge
        self.scale = scale
        padding = EdgeInsets(top: expanded.maxY - compact.maxY, leading: compact.minX - expanded.minX,
                             bottom: compact.minY - expanded.minY, trailing: expanded.maxX - compact.maxX)
        let bottom = edge == .bottom
        let controls = DeckGeometry.gripHeight(scale: scale) + DeckGeometry.overflowLength(scale: scale)
            + DeckGeometry.padSize(scale: scale).height + DeckGeometry.Controls(scale: scale, bottom: bottom).menuLength
            + (canCreate ? 0 : 40) * scale
        compactLength = (bottom ? compact.width : compact.height) - controls
        growth = bottom ? expanded.width - compact.width : expanded.height - compact.height
        step = (bottom ? DeckGeometry.bottomTabStep : DeckGeometry.tabStep) * scale
        first = DeckGeometry.stackInset(bottom: bottom) * scale + CGFloat(tabLimit) * step
        let slots = Int(ceil((compactLength + growth - first) / step))
        visibleCount = max(0, min(count - tabLimit, slots))
    }

    static let spread: CGFloat = 3.4
    static func unit(_ scale: CGFloat) -> CGFloat { max(0.85, min(scale, 1.5)) }

    /// Stagger the real tabs on one reversible clock. Each starts underneath
    /// the moving chevron and ends with an identity transform in the scroll view.
    func travel(_ ordinal: Int, progress: CGFloat) -> CGFloat {
        let intervals = CGFloat(max(0, visibleCount - 1))
        let span = min(2.8, 1 + 0.7 * intervals)
        let phase = (progress * (intervals + span) - CGFloat(ordinal)) / span
        let t = min(1, max(0, phase))
        return t * (2 - t)
    }

    func sheet(_ ordinal: Int, progress: CGFloat) -> (travel: CGFloat, shift: CGFloat, length: CGFloat) {
        let travel = travel(ordinal, progress: progress)
        let button = compactLength + growth * progress + DeckGeometry.overflowLength(scale: scale) / 2
        let unit = Self.unit(scale)
        let source = button + (Self.spread * (1 - progress) - 7.5) * unit
        let target = first + CGFloat(ordinal) * step
        let shift = (source - target) * (1 - travel) * (1 - travel)
        let full = (edge == .bottom ? DeckGeometry.bottomSheetWidth : DeckGeometry.sheetHeight) * scale
        // This length describes the moving opening above the button.
        // The actual paper keeps its full size even when little is exposed.
        let available = source + 15 * unit - (target + shift)
        let capped = min(full, max(15 * unit, available))
        let release = DeckFoldLayout.fade(progress, from: 0.82, to: 1)
        return (travel, shift, capped + (full - capped) * release)
    }
}

/// Keep the button inside the moving paper's drawing area. Restore the
/// native viewport before handing a partially visible last tab back to it.
nonisolated struct OverflowViewport: Shape {
    let bottom: Bool
    let topInset: CGFloat
    let shadowSpace: CGFloat
    let exposedEnds: Edge.Set
    let extensionLength: CGFloat
    var progress: CGFloat
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    // Keep the normal cut at either end with more paper offscreen. Ignore
    // sub-point rounding when SwiftUI restores a fractional scroll position.
    static func exposedEnds(offset: CGFloat, limit: CGFloat) -> Edge.Set {
        var ends: Edge.Set = []
        if offset <= 1 { ends.insert(.top) }
        if limit - offset <= 1 { ends.insert(.bottom) }
        return ends
    }

    func path(in rect: CGRect) -> Path {
        let extra = extensionLength * (1 - DeckFoldLayout.fade(progress, from: 0.80, to: 1))
        var bounds = rect
        if bottom { bounds.size.width += extra } else { bounds.size.height += extra }
        if exposedEnds.contains(.top) {
            // The first paper can tilt and cast a shadow into the fixed
            // margin, but scrolled rows must not paint over that margin.
            bounds.origin.y -= topInset + shadowSpace
            bounds.size.height += topInset + shadowSpace
        }
        if exposedEnds.contains(.bottom) { bounds.size.height += shadowSpace }
        return Path(bounds)
    }
}

/// Reveal just the exposed paper while it is small. The remainder normally
/// lives behind the display edge and would stick out of the miniature.
private nonisolated struct OverflowPaperEdge: Shape {
    let edge: DeckEdge
    let depth: CGFloat
    let length: CGFloat
    let travel: CGFloat

    func path(in rect: CGRect) -> Path {
        let bottom = edge == .bottom
        let paper = CGRect(x: edge == .right ? rect.maxX - depth : rect.minX,
                           y: bottom ? rect.maxY - depth : rect.minY,
                           width: bottom ? length : depth, height: bottom ? depth : length)
        let margin = depth * 0.4 * DeckFoldLayout.fade(travel, from: 0.5, to: 1)
        let radius = depth * 0.3 * (1 - travel)
        return Path(roundedRect: paper.insetBy(dx: -margin, dy: -margin), cornerRadius: radius)
    }
}

struct OverflowSheet: ViewModifier, Animatable {
    let layout: DeckOverflowLayout?
    let ordinal: Int
    var progress: CGFloat
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        if let layout, ordinal >= 0, ordinal < layout.visibleCount {
            let (travel, shift, drawn) = layout.sheet(ordinal, progress: progress)
            let bottom = layout.edge == .bottom
            let right = layout.edge == .right
            let unit = DeckOverflowLayout.unit(layout.scale)
            let length = (bottom ? DeckGeometry.bottomSheetWidth : DeckGeometry.sheetHeight) * layout.scale
            let index = ordinal + layout.tabLimit
            let depth = bottom ? DeckGeometry.bottomExposure(index: index, scale: layout.scale)
                               : DeckGeometry.sideExposure(index: index, scale: layout.scale)
            let exposed = depth + (26 * unit - depth) * (1 - travel)
            let inset = (DeckGeometry.padSize(scale: layout.scale).width / 2 - 13 * unit) * (1 - travel)
            content
                .environment(\.deckDetailOpacity, DeckFoldLayout.fade(drawn / length, from: 0.72, to: 0.99))
                .clipShape(OverflowPaperEdge(edge: layout.edge, depth: exposed, length: drawn, travel: travel))
                .offset(x: bottom ? shift : right ? -inset : inset, y: bottom ? -inset : shift)
                .opacity(DeckFoldLayout.fade(travel, from: 0, to: 0.08))
        } else {
            content.opacity(layout != nil && ordinal >= 0 ? 0 : 1)
        }
    }
}

/// A small bundle cut from the next papers. The plus remains exclusive to creation.
struct DeckOverflowButton: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let colors: [NoteColor]
    let layout: DeckOverflowLayout?
    let expanded: Bool
    let bottom: Bool
    let scale: CGFloat
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        let unit = DeckOverflowLayout.unit(scale)
        Button(action: action) {
            OverflowStack(colors: colors, layout: layout, unit: unit, lifted: hovered && !reduceMotion,
                          progress: expanded ? 1 : 0)
            .rotationEffect(.degrees(bottom ? -90 : 0))
            .frame(width: (bottom ? 25 : 32) * unit, height: (bottom ? 32 : 25) * unit)
            .contentShape(.rect)
            .animation(reduceMotion ? nil : PaperMotion.lift, value: hovered)
        }
        .buttonStyle(StickyTactileButtonStyle())
        .onHover { hovered = $0 }
    }
}

/// When a paper clears the chevron, the next colour slides up to take its place.
private struct OverflowStack: View, Animatable {
    @Environment(ThemeManager.self) private var theme
    @Environment(\.colorScheme) private var scheme
    let colors: [NoteColor]
    let layout: DeckOverflowLayout?
    let unit: CGFloat
    let lifted: Bool
    var progress: CGFloat
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    private func released(_ index: Int) -> CGFloat {
        guard index < colors.count - 1 else { return 0 }
        guard let layout, index < layout.visibleCount else { return progress }
        return DeckFoldLayout.fade(layout.travel(index, progress: progress), from: 0.05, to: 0.56)
    }

    var body: some View {
        let front = colors.indices.dropLast().reduce(CGFloat.zero) { $0 + released($1) }
        let first = min(Int(front), colors.count)
        let visible = first..<min(colors.count, first + 4)
        let spread = (lifted ? 4.7 : DeckOverflowLayout.spread) * unit * (1 - progress)
        ZStack {
            ForEach(visible.reversed(), id: \.self) { index in
                let rank = max(0, CGFloat(index) - front)
                let tokens = theme.deckPaper(for: colors[index], scheme: scheme)
                let shape = RoundedRectangle(cornerRadius: 4 * unit)
                let tilt = index == 2 ? (lifted ? 9.0 : 5.0) : (lifted ? -8.0 : -4.0)
                shape.fill(tokens.headerFill.swiftUIColor)
                    .overlay { shape.strokeBorder(.white.opacity(0.65), lineWidth: 0.7) }
                    .frame(width: (26 - 2 * rank) * unit, height: 15 * unit)
                    .deckShadow(color: .black.opacity(0.25), radius: 1.2, y: 1)
                    .rotationEffect(.degrees(tilt * min(1, rank)))
                    .offset(y: (1 - rank) * spread)
                    .opacity((1 - released(index)) * min(1, 3 - rank))
                    .transition(.identity)
            }
            Image(systemName: "chevron.down")
                .font(.system(size: 10 * unit, weight: .bold))
                .foregroundStyle(theme.deckPaper(for: colors.first ?? .yellow, scheme: scheme).primaryText.swiftUIColor)
                .rotationEffect(.degrees(180 * progress))
                .offset(y: spread)
        }
    }
}
