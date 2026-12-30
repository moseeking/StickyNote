import CoreGraphics
import Foundation

/// Pure screen-edge geometry calculator for `DeckPanel` across `rest`, `fanned`, and `expanded` phases.
nonisolated enum DeckGeometry {
    static let foldDuration = 0.36

    /// Sample all slips from the same reversible clock. The last few points
    /// of travel are a soft overshoot, so the tabs settle without a second timer.
    static func revealDepth(progress: CGFloat, index: Int, scale: CGFloat) -> CGFloat {
        // Cap the stagger independently of how many tabs the user displays.
        let lag = CGFloat(min(max(index, 0), 5)) * 0.075
        let t = min(1, max(0, (progress - lag) / (1 - lag)))
        guard t < 1 else { return 0 }
        let remaining = 1 - t
        return scale * remaining * remaining * (43 * t - 12)
    }

    /// Slide the whole rail behind the bezel. The individual sheets finish
    /// their staggered motion after the rail comes to rest.
    static func autoHideOffset(progress: CGFloat, edge: DeckEdge, scale: CGFloat) -> CGSize {
        let depth = padSize(scale: scale).width + 5 * scale
        let offset = depth * (1 - DeckFoldLayout.fade(progress, from: 0, to: 0.82))
        switch edge {
        case .left: return CGSize(width: -offset, height: 0)
        case .right: return CGSize(width: offset, height: 0)
        case .bottom: return CGSize(width: 0, height: offset)
        }
    }

    // Only the top strip is exposed on each sheet except the last.
    static let tabStep: CGFloat = 62
    static let sheetHeight: CGFloat = 134
    static let previewWidth: CGFloat = 170
    static let edgeStrip: CGFloat = 39

    static let bottomTabStep: CGFloat = 110
    static let bottomSheetWidth: CGFloat = 136
    static let bottomPreviewHeight: CGFloat = 142
    static let bottomSheetHeight: CGFloat = bottomPreviewHeight + 14

    static func sideExposure(index: Int, scale: CGFloat) -> CGFloat {
        (33 + CGFloat(min(index, 4)) * 1.5) * scale
    }

    static func bottomExposure(index: Int, scale: CGFloat) -> CGFloat {
        (34 + CGFloat(min(index, 4))) * scale
    }

    /// Coordinates relative to the bottom edge, positive down. The next
    /// tab owns the overlap at the bezel, but the whole sheet slides out.
    static func bottomTabFrames(index: Int, isLast: Bool, lifted: Bool, scale: CGFloat)
        -> (paper: CGRect, strip: CGRect) {
        let rise = lifted ? bottomPreviewHeight * scale : bottomExposure(index: index, scale: scale)
        let paper = CGRect(x: 0, y: -rise, width: bottomSheetWidth * scale, height: bottomSheetHeight * scale)
        let strip = CGRect(x: 0, y: -edgeStrip * scale,
                           width: (isLast ? bottomSheetWidth : bottomTabStep) * scale, height: edgeStrip * scale)
        return (paper, strip)
    }

    static func bottomStackWidth(count: Int, scale: CGFloat) -> CGFloat {
        guard count > 0 else { return 0 }
        return (CGFloat(count - 1) * bottomTabStep + bottomSheetWidth) * scale
    }

    /// A small dead band keeps the deck from oscillating at screen corners.
    static func dockEdge(at point: CGPoint, in screen: CGRect, current: DeckEdge) -> DeckEdge {
        let left = point.x - screen.minX
        let right = screen.maxX - point.x
        let bottom = point.y - screen.minY
        let nearestSide: DeckEdge = left < right ? .left : .right
        let sideDistance = min(left, right)
        // A straight pull all the way to the bezel also works from a corner.
        if bottom <= 12 { return .bottom }
        if sideDistance <= 8 && bottom >= 18 { return nearestSide }
        if current == .bottom {
            if sideDistance < 70 && bottom > sideDistance + 28 { return nearestSide }
            if bottom < 145 { return .bottom }
        }
        if bottom < 100 && sideDistance > bottom + 28 { return .bottom }
        if current == .bottom || abs(left - right) > 60 { return nearestSide }
        return current
    }

    static func position(at point: CGPoint, grab: CGFloat, edge: DeckEdge,
                         size: CGSize, in screen: CGRect) -> Double {
        if edge != .bottom {
            var frame = CGRect(origin: .zero, size: size)
            frame.origin.y = point.y + grab - size.height
            return verticalPosition(for: frame, in: screen)
        }
        let travel = screen.width - size.width - 2 * screenInset
        guard travel > 0 else { return 0.5 }
        return min(1, max(0, (point.x - grab - screen.minX - screenInset) / travel))
    }

    static let screenInset: CGFloat = 16

    /// Side papers travel up to 12 points on hover. Leave another four
    /// for their tilted edges. The bottom shelf and empty pad need no travel.
    static func stackInset(bottom: Bool, empty: Bool = false) -> CGFloat {
        bottom || empty ? 10 : 16
    }

    static func overflowLength(scale: CGFloat) -> CGFloat { max(30, 35 * scale) }
    static func gripHeight(scale: CGFloat) -> CGFloat { max(22, 26 * scale) }

    static let maxPillMarkers = 6
    static let pillTargetDepth: CGFloat = 27
    static let pillDepth: CGFloat = 22
    static let clipOverhang: CGFloat = 13
    static let slipLength: CGFloat = 46
    static let slipStep: CGFloat = 13

    /// One colour represents the overflow stack. The folded clip still holds
    /// at most six visible slips even when the open rail is much longer.
    static func pillMarkerCount(count: Int, tabLimit: Int) -> Int {
        min(max(1, count), tabLimit + 1, maxPillMarkers)
    }

    /// Include the wire arch in the folded silhouette, but keep the wake area unchanged.
    static func pillPaperLength(count: Int) -> CGFloat {
        let visible = min(max(count, 1), maxPillMarkers)
        return clipOverhang + slipLength + CGFloat(visible - 1) * slipStep
    }

    static func pillHeight(count: Int, scale: CGFloat) -> CGFloat {
        let visible = min(max(count, 1), maxPillMarkers)
        return (max(86, CGFloat(36 + visible * 22)) * scale).rounded()
    }

    /// Inverse of the frame placement below, in AppKit's bottom-up coordinates.
    static func verticalPosition(for frame: CGRect, in screen: CGRect) -> Double {
        let travel = screen.height - frame.height - 2 * screenInset
        guard travel > 0 else { return 0.5 }
        return min(1, max(0, (screen.maxY - screenInset - frame.maxY) / travel))
    }

    static func padSize(scale: CGFloat, edge: DeckEdge = .right) -> CGSize {
        let depth = max(32, 40 * scale)
        let length = max(36, 46 * scale)
        return edge == .bottom ? CGSize(width: length, height: depth) : CGSize(width: depth, height: length)
    }

    /// The two visible controls share a column and a footprint on the sides.
    /// Keep their native hit regions independent of the painted capsules.
    struct Controls {
        static let capsule = CGSize(width: 22, height: 12)
        let unit: CGFloat
        let depth: CGFloat
        let menuSize: CGSize
        let inwardOffset: CGFloat
        let menuHit: CGFloat
        let beforeMenu: CGFloat
        let afterMenu: CGFloat
        var menuLength: CGFloat { beforeMenu + menuHit + afterMenu }

        init(scale: CGFloat, bottom: Bool) {
            unit = min(1.35, max(0.8, scale))
            let stripCenter = DeckPaperFormat.tab.seamCenter(scale) / 2
            menuHit = max(18, 20 * scale)
            if bottom {
                inwardOffset = 0
                depth = stripCenter
                menuSize = CGSize(width: 26 * scale, height: 14 * scale)
                beforeMenu = 0
                afterMenu = 8 * scale
                return
            }

            let pad = padSize(scale: scale)
            depth = ((stripCenter + pad.width / 2) / 2).rounded()
            menuSize = CGSize(width: Self.capsule.width * unit, height: Self.capsule.height * unit)

            // Align the painted controls with the stack's inset. Move their
            // hit areas with them, leaving the viewport and shadows unchanged.
            inwardOffset = ((gripHeight(scale: scale) - menuSize.height) / 2).rounded()

            // Mirror the grip, measuring the lower gap from the
            // back sheet of the add pad rather than its larger hit box.
            let padInset = (pad.height - DeckPadLift.side(scale: scale)) / 2 - 3 * scale
            afterMenu = (gripHeight(scale: scale) - menuHit) / 2
            beforeMenu = max(0, afterMenu + stackInset(bottom: false) * scale - padInset)
        }
    }

    static let padTopInset: CGFloat = -4

    /// Exclude the grip, toolbar and the transparent canvas reserved for previews.
    static func paperDropZone(frame: CGRect, edge: DeckEdge, scale: CGFloat,
                              canCreate: Bool, hasOverflow: Bool) -> CGRect {
        let inset = stackInset(bottom: edge == .bottom) * scale
        let start = gripHeight(scale: scale) + inset
        var end = Controls(scale: scale, bottom: edge == .bottom).menuLength + padSize(scale: scale).height
        if !canCreate { end += 40 * scale }
        if !hasOverflow { end += inset + (canCreate ? padTopInset * scale : 0) }
        let depth = edgeStrip * scale + 3
        if edge == .bottom {
            return CGRect(x: frame.minX + start, y: frame.minY,
                          width: max(0, frame.width - start - end), height: depth)
        }
        return CGRect(x: edge == .left ? frame.minX : frame.maxX - depth, y: frame.minY + end,
                      width: depth, height: max(0, frame.height - start - end))
    }

    static func fanStackHeight(count: Int, scale: CGFloat) -> CGFloat {
        guard count > 0 else { return 0 }
        return (CGFloat(count - 1) * tabStep + sheetHeight) * scale
    }

    /// Translate the paper behind stationary pointer targets when a neighbour is lifted.
    static func sheetOffset(index: Int, selected: Int?, edge: DeckEdge, scale: CGFloat) -> CGSize {
        let distance = selected.map { index - $0 }
        let stagger = CGFloat(min(index, 4))
        let exposed: CGFloat
        let shift: CGFloat
        if let distance {
            exposed = distance == 0 ? previewWidth : 25 + stagger
            shift = CGFloat(min(2, max(-2, distance))) * 6
        } else {
            exposed = sideExposure(index: index, scale: 1)
            shift = 0
        }
        let direction: CGFloat = edge == .right ? 1 : -1
        return CGSize(width: (previewWidth - exposed) * direction * scale, height: shift * scale)
    }

    /// In a long, scrolled stack, meet the selected tab halfway. Keep it
    /// within the editor even on a wide bottom shelf, without moving the rail.
    static func editorFrame(_ frame: CGRect, near strip: CGRect, edge: DeckEdge, in screen: CGRect) -> CGRect {
        guard !strip.isEmpty, screen.intersects(strip) else { return frame }
        let bottom = edge == .bottom
        let length = bottom ? frame.width : frame.height
        let selected = bottom ? strip.midX : strip.midY
        let home = bottom ? frame.midX : frame.midY
        let limit = length / 3
        let center = selected + min(limit, max(-limit, (home - selected) / 2))
        let start = (bottom ? screen.minX : screen.minY) + screenInset
        let end = (bottom ? screen.maxX : screen.maxY) - screenInset - length
        let origin = min(end, max(start, center - length / 2)).rounded()
        var result = frame
        if bottom { result.origin.x = origin } else { result.origin.y = origin }
        return result
    }

    /// Computes the target `NSPanel` frame anchored to `edge` inside `visibleFrame`.
    static func panelFrame(
        for phase: DeckPhase,
        edge: DeckEdge,
        restStyle: DeckRestStyle,
        scale: Double,
        noteCount: Int,
        isShowingAllTabs: Bool,
        tabLimit: Int = AppSettings.defaultDeckTabLimit,
        isPreviewExpanded: Bool = false,
        position: Double = 0.5,
        visibleFrame: CGRect
    ) -> CGRect {
        let clampedScale = CGFloat(min(max(scale, 0.7), 1.8))
        let bottom = edge == .bottom
        let maxHeight = max(1, visibleFrame.height - 48)
        let maxLength = bottom ? max(1, visibleFrame.width - 48) : maxHeight
        let size: CGSize
        let anchorLength: CGFloat

        switch phase {
        case .rest, .fanned:
            let fan = fannedSize(
                scale: clampedScale,
                noteCount: noteCount,
                isShowingAllTabs: isShowingAllTabs,
                tabLimit: tabLimit,
                isPreviewExpanded: isPreviewExpanded,
                bottom: bottom, maxHeight: maxLength
            )
            // Dragging sets the position of the open rail. Keep both the folded
            // paper and the invisible wake strip centred on that same location.
            anchorLength = fan.height.rounded()
            switch phase.isRest ? restStyle : .alwaysOpen {
            case .pill:
                let markers = pillMarkerCount(count: noteCount, tabLimit: tabLimit)
                let height = pillHeight(count: markers, scale: clampedScale)
                size = CGSize(width: pillTargetDepth * clampedScale, height: min(height, anchorLength))
            case .hidden:
                size = CGSize(width: 8, height: min(180 * clampedScale, anchorLength))
            case .alwaysOpen:
                size = fan
            }

        case .expanded:
            let width = min(416 * clampedScale, visibleFrame.width - 32)
            let height = min(460 * clampedScale, maxHeight)
            size = CGSize(width: width, height: height)
            anchorLength = (bottom ? width : height).rounded()
        }

        let fraction = position.isFinite ? min(1, max(0, position)) : 0.5
        let originX: CGFloat
        switch edge {
        case .bottom:
            let upright = phase.expandedNoteID != nil
            let width = (upright ? size.width : size.height).rounded()
            let height = (upright ? size.height : size.width).rounded()
            let travel = max(0, visibleFrame.width - anchorLength - 2 * screenInset)
            let start = round(visibleFrame.minX + screenInset + fraction * travel)
            return CGRect(x: round(start + (anchorLength - width) / 2),
                          y: visibleFrame.minY, width: width, height: height)
        case .left:
            originX = visibleFrame.minX
        case .right:
            // Round the width once. Rounding both halves of a 40.5 pt
            // paperclip independently pushed its edge one point off screen.
            originX = visibleFrame.maxX - size.width.rounded()
        }

        // Use the rounded size for both placement and drag conversion so a
        // change of scale or panel height never pushes an end past the inset.
        let travel = max(0, visibleFrame.height - anchorLength - 2 * screenInset)
        // Round only the final origin. A half-point start and a half-point
        // fold offset can otherwise move the compact rail by a full point.
        let start = visibleFrame.minY + screenInset + (1 - fraction) * travel
        let originY = start + (anchorLength - size.height.rounded()) / 2

        return CGRect(
            x: round(originX),
            y: round(originY),
            width: round(size.width),
            height: round(size.height)
        )
    }

    private static func fannedSize(
        scale: CGFloat,
        noteCount: Int,
        isShowingAllTabs: Bool,
        tabLimit: Int,
        isPreviewExpanded: Bool,
        bottom: Bool,
        maxHeight: CGFloat
    ) -> CGSize {
        let displayedCount: Int
        if noteCount == 0 {
            displayedCount = 1
        } else if isShowingAllTabs {
            displayedCount = noteCount
        } else {
            displayedCount = min(noteCount, tabLimit)
        }

        // Here width is depth into the screen and height is length along the
        // edge. Only panelFrame swaps those dimensions for the bottom shelf.
        let stack = bottom ? bottomStackWidth(count: noteCount == 0 ? 0 : displayedCount, scale: scale)
                           : fanStackHeight(count: displayedCount, scale: scale)
        let padAndMenu = padSize(scale: scale).height + Controls(scale: scale, bottom: bottom).menuLength
        let overflow = noteCount > tabLimit
            ? overflowLength(scale: scale) : padTopInset * scale
        let inset = stackInset(bottom: bottom, empty: noteCount == 0)
        let chromeHeight = 2 * inset * scale + gripHeight(scale: scale) + padAndMenu + overflow
        let rawHeight = stack + chromeHeight
        let previewDepth = bottom ? max(154, 158 * scale) : max(200, (previewWidth + 50) * scale)
        let width = isPreviewExpanded ? previewDepth : max(46, 56 * scale)
        let height = min(rawHeight, maxHeight)
        return CGSize(width: width, height: height)
    }
}

/// Paper coordinates before rotation and scaling. The y axis runs down the
/// sides or to the right along the bottom. The x axis points into the desktop.
nonisolated struct DeckFoldLayout {
    private let progress: CGFloat
    private let count: Int
    let bottom: Bool
    let scale: CGFloat
    private let paperStart: CGFloat
    private let fanStart: CGFloat
    let tabCount: Int
    let markerCount: Int
    let travel: CGFloat
    let viewportEnd: CGFloat
    private let pad: CGSize
    private let emptyPadCenter: CGFloat

    init(progress: CGFloat, count: Int, showAll: Bool, edge: DeckEdge,
         scale: CGFloat, canvasLength: CGFloat, canCreate: Bool = true,
         tabLimit: Int = AppSettings.defaultDeckTabLimit) {
        self.progress = progress
        self.count = count
        self.scale = scale
        bottom = edge == .bottom
        tabCount = showAll ? count : min(tabLimit, count)
        markerCount = DeckGeometry.pillMarkerCount(count: count, tabLimit: tabLimit)

        // Both window sizes share one screen centre, including during a reversal.
        let center = canvasLength / 2
        paperStart = center / scale - DeckGeometry.pillPaperLength(count: markerCount) / 2 + DeckGeometry.clipOverhang

        // Match the native controls around the scroll viewport, even on short screens.
        let grip = DeckGeometry.gripHeight(scale: scale) / scale
        let menu = DeckGeometry.Controls(scale: scale, bottom: bottom).menuLength / scale
        let overflow = count > tabLimit
        let footer = overflow ? DeckGeometry.overflowLength(scale: scale) / scale : DeckGeometry.padTopInset
        let beforePad = canCreate ? footer : (overflow ? footer : 0) + 40
        pad = DeckGeometry.padSize(scale: scale)
        let inset = DeckGeometry.stackInset(bottom: bottom, empty: count == 0)
        fanStart = grip + inset
        viewportEnd = canvasLength / scale - menu - pad.height / scale - beforePad
        // An empty scroll view occupies only its padding. The whole control group is centred.
        emptyPadCenter = (canvasLength / scale + grip + 2 * inset + beforePad - menu) / 2 - 3

        // Finish moving the seams before revealing the matching printed sheets.
        let remaining = 1 - min(1, max(0, progress / Self.handoffStart))
        travel = 1 - remaining * remaining
    }

    static let handoffStart: CGFloat = 0.72

    static func fade(_ progress: CGFloat, from start: CGFloat, to end: CGFloat) -> CGFloat {
        let t = min(1, max(0, (progress - start) / (end - start)))
        return t * t * (3 - 2 * t)
    }

    var clipLift: CGFloat { Self.fade(progress, from: 0, to: 0.33) }

    /// Unhook the wire and slide it behind the bezel. The same path in reverse
    /// brings the open end out first, then seats it over the cover.
    var clipOrigin: CGPoint {
        let slide = Self.fade(progress, from: 0.03, to: 0.68)
        return CGPoint(x: 1.5 * clipLift - 31 * slide, y: sheet(0).minY - 16 * clipLift)
    }

    /// Change stacking order when the two seams meet. Beyond that point
    /// the next sheet slides over the entire tail of its predecessor.
    var coverOnTop: Bool { travel < 0.55 }
    var insertion: CGFloat { max(0, (travel - 0.55) / 0.45) }

    func sheet(_ index: Int) -> CGRect {
        var slot = paper(index)
        if index < tabCount && insertion > 0 {
            slot.size.height = max(0, min(slot.height, viewportEnd - slot.minY))
        }
        return slot
    }

    /// No overflow button exists if every note fits the configured limit.
    /// On shorter screens an offscreen row still needs a receiving edge.
    func scrollDestination(_ index: Int, offset: CGFloat) -> CGRect {
        let step = bottom ? DeckGeometry.bottomTabStep : DeckGeometry.tabStep
        let length = min(step, max(1, viewportEnd - fanStart))
        let start = fanStart + CGFloat(index) * step - offset / scale
        return CGRect(x: 0, y: max(fanStart, min(viewportEnd - length, start)),
                      width: DeckGeometry.edgeStrip, height: length)
    }

    /// Physical outline before the scroll viewport and later sheets occlude it.
    func paper(_ index: Int) -> CGRect {
        let slot = min(index, markerCount - 1)
        let startEnd = paperStart + DeckGeometry.slipLength + CGFloat(slot) * DeckGeometry.slipStep
        let start = index == 0 ? paperStart : startEnd - DeckGeometry.slipStep
        let depth = index == 0 ? DeckGeometry.pillDepth : 20 - CGFloat(index % 3) * 1.2
        if progress == 0 {
            return CGRect(x: 0, y: startEnd - DeckGeometry.slipLength, width: depth, height: DeckGeometry.slipLength)
        }
        let target = destination(index)
        if target.size.height <= 0 {
            // A short screen may clip even one of the resting slips. Tuck it
            // into the viewport boundary rather than dropping it on frame one.
            guard index < markerCount else { return .zero }
            let y = startEnd - DeckGeometry.slipLength
            let height = DeckGeometry.slipLength * (1 - travel)
            return CGRect(x: 0, y: y + (viewportEnd - y) * travel, width: depth, height: height)
        }

        let leading = start + (target.minY - start) * travel
        let trailing = startEnd + (target.maxY - startEnd) * travel
        let folded = max(0, 1 - travel / 0.55) * (DeckGeometry.slipLength - DeckGeometry.slipStep)
        let top = leading - (index == 0 ? 0 : folded)
        let full = bottom ? DeckGeometry.bottomSheetWidth : DeckGeometry.sheetHeight
        let end = trailing + (index < tabCount ? (full - target.height) * insertion : 0)
        let width = depth + (target.width - depth) * travel
        // Carry the same final spring displacement as DeckTabView through the handoff.
        let lift = index < tabCount ? DeckGeometry.revealDepth(progress: progress, index: index, scale: 1) : 0
        let extra = lift * Self.fade(progress, from: 0.42, to: Self.handoffStart)
        return CGRect(x: target.minX * travel, y: top, width: width + extra, height: end - top)
    }

    /// The chevron moves with the front card. When all tabs are out, the
    /// back card sits at the centre of the control with no stacking offset.
    func overflowCard(expanded: Bool) -> CGRect {
        let unit = DeckOverflowLayout.unit(scale) / scale
        let center = pad.width / (2 * scale)
        let y = viewportEnd + DeckGeometry.overflowLength(scale: scale) / (2 * scale)
        let spread = expanded ? 0 : DeckOverflowLayout.spread
        return CGRect(x: center - 13 * unit, y: y + (spread - 7.5) * unit,
                      width: 26 * unit, height: 15 * unit)
    }

    private func destination(_ index: Int) -> CGRect {
        let center = pad.width / (2 * scale)
        if count == 0 {
            let side = max(22 / scale, 30)
            return CGRect(x: center - side / 2, y: emptyPadCenter - side / 2, width: side, height: side)
        }
        if index >= tabCount { return overflowCard(expanded: false) }
        let step = bottom ? DeckGeometry.bottomTabStep : DeckGeometry.tabStep
        let full = bottom ? DeckGeometry.bottomSheetWidth : DeckGeometry.sheetHeight
        let exposure = bottom ? DeckGeometry.bottomExposure(index: index, scale: 1)
                              : DeckGeometry.sideExposure(index: index, scale: 1)
        let y = fanStart + CGFloat(index) * step
        let length = index == tabCount - 1 ? full : step
        return CGRect(x: 0, y: y, width: exposure, height: max(0, min(length, viewportEnd - y)))
    }
}
