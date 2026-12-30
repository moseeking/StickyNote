import AppKit
import QuartzCore
import SwiftUI

/// A scrolled tab and the editor need not share a centre. All coordinates
/// after the initial SwiftUI conversion are bottom-up screen points.
nonisolated struct DeckTabRoute {
    let start: CGRect
    let end: CGRect
    let edge: DeckEdge

    static func source(paper: CGRect, fan: CGRect, strip: CGRect, edge: DeckEdge) -> CGRect {
        guard !paper.isEmpty else { return strip }
        let screen = CGRect(x: fan.minX + paper.minX, y: fan.maxY - paper.maxY,
                            width: paper.width, height: paper.height).intersection(fan)
        let visible = screen.intersection(strip)
        guard !visible.isEmpty else { return strip }
        // Until the preview lifts, the following sheet covers the tail of this one.
        let lifted = edge == .bottom ? screen.height > strip.height + 3 : screen.width > strip.width + 3
        return lifted ? screen : visible
    }

    /// The hit view can still have the editor's width or height while the
    /// rail mounts. Only its scrolled interval along the edge is relevant.
    static func receivingStrip(_ strip: CGRect, in rail: CGRect, edge: DeckEdge, depth: CGFloat) -> CGRect {
        guard !strip.isEmpty, !rail.isEmpty, depth > 0 else { return .null }
        if edge == .bottom {
            return CGRect(x: strip.minX, y: rail.minY, width: strip.width, height: depth).intersection(rail)
        }
        return CGRect(x: edge == .right ? rail.maxX - depth : rail.minX,
                      y: strip.minY, width: depth, height: strip.height).intersection(rail)
    }

    func frame(at time: CGFloat, closing: Bool = false) -> CGRect {
        // Keep at least four of the 24 keyframe intervals stationary.
        let landing: CGFloat = 0.80
        if time >= landing { return closing ? start : end }
        let t = max(0, time / landing)
        // The closing sheet has no outward kick. Bring the long edge into
        // line first and finish tucking the last few points into the dock.
        func remaining(_ u: CGFloat) -> CGFloat { 1 - u * u * (3 - 2 * u) }
        let depth = closing ? remaining(t) * (1 - t * t) : 1 - pow(1 - t, 3) * (1 + 3 * t)
        let alignedAt = 14.0 / 24
        let length = closing ? remaining(min(1, time / alignedAt)) : depth
        let horizontal = edge == .bottom ? length : depth
        let vertical = edge == .bottom ? depth : length
        let pull = closing ? 0 : 8 * pow(sin(.pi * t), 2) * t
        var width = start.width + (end.width - start.width) * horizontal
        var height = start.height + (end.height - start.height) * vertical
        if closing && !end.isEmpty {
            // Keep the full editor in proportion while its ink is visible.
            // Only the blank paper changes shape to match the receiving tab.
            let factor = min(1, max(width / end.width, height / end.height))
            let keep = 1 - DeckFoldLayout.fade(time, from: 0.32, to: alignedAt)
            width += (end.width * factor - width) * keep
            height += (end.height * factor - height) * keep
        }
        // Follow the actual length of the paper along the rail. This keeps
        // both ends inside the canvas, even for a tab at the very top or end.
        let bottom = edge == .bottom
        let from = bottom ? start.width : start.height
        let to = bottom ? end.width : end.height
        let along = closing && to > from ? ((bottom ? width : height) - from) / (to - from) : length
        let x = start.minX + (end.minX - start.minX) * (bottom ? along : length)
        let y = start.minY + (end.minY - start.minY) * (bottom ? length : along)
        switch edge {
        case .right:
            let outer = start.maxX + (end.maxX - start.maxX) * length
            return CGRect(x: outer - width - pull, y: y, width: width + pull, height: height)
        case .left: return CGRect(x: x, y: y, width: width + pull, height: height)
        case .bottom: return CGRect(x: x, y: y, width: width, height: height + pull)
        }
    }
}

/// Shrink the page on the way to a small receiver, then slide behind its face.
nonisolated struct DeckCompactReturn {
    enum Target { case clip, overflow }
    static let approachTime: CGFloat = 0.82

    private let route: PaperRoute
    private let insertion: CGVector

    init(page: CGRect, placement: DeckSheetPlacement, target: Target) {
        let slot = placement.slot
        if target == .overflow {
            // Approach from the desktop and slightly towards the tabs, clear
            // of the add button. Finish just inside the front card's outline.
            let bottom = placement.edge == .bottom
            let dx = slot.width * (bottom ? -0.35 : placement.edge == .right ? -0.8 : 0.8)
            let dy = slot.height * (bottom ? 0.8 : 0.35)
            let card = slot.insetBy(dx: 0.75, dy: 0.75)
            insertion = CGVector(dx: -dx, dy: -dy)
            route = PaperRoute(kind: .putAway, start: page, end: card.offsetBy(dx: dx, dy: dy))
            return
        }

        // A paperclip slip exposes only a few points of the returning page.
        let inset = 4 * placement.scale
        let length = placement.edge == .bottom ? slot.width : slot.height
        let ratio = min(1, max(1, length - inset) / max(page.width, page.height))
        let width = page.width * ratio
        let height = page.height * ratio
        let lip: CGPoint
        switch placement.edge {
        case .left:
            lip = CGPoint(x: slot.maxX, y: slot.midY - height / 2)
            insertion = CGVector(dx: -width - inset, dy: 0)
        case .right:
            lip = CGPoint(x: slot.minX - width, y: slot.midY - height / 2)
            insertion = CGVector(dx: width + inset, dy: 0)
        case .bottom:
            lip = CGPoint(x: slot.midX - width / 2, y: slot.maxY)
            insertion = CGVector(dx: 0, dy: -height - inset)
        }
        route = PaperRoute(kind: .putAway, start: page,
                           end: CGRect(origin: lip, size: CGSize(width: width, height: height)))
    }

    func pose(at time: CGFloat) -> (frame: CGRect, angle: CGFloat) {
        // Overlap the last part of the arc with insertion so the paper is
        // still moving when the existing landing response fires at 85%.
        let pose = route.pose(at: time / Self.approachTime)
        let tuck = DeckFoldLayout.fade(time, from: 0.65, to: 0.94)
        let frame = CGRect(x: pose.center.x - pose.size.width / 2 + insertion.dx * tuck,
                           y: pose.center.y - pose.size.height / 2 + insertion.dy * tuck,
                           width: pose.size.width, height: pose.size.height)
        return (frame, pose.tilt)
    }
}

/// Reveal the actual page through a growing clip, without stretching the type.
struct DeckTabTransition {
    enum Direction {
        case open(PaperSnapshot)
        case close(DeckSheetPlacement, floating: Bool)
    }

    let direction: Direction
    var closing: Bool {
        if case .close = direction { return true }
        return false
    }
    // A moving stack must reach its compact position before the paper
    // tucks in. Stretch the approach continuously, without delaying takeoff.
    var stackTravelRemaining: Double = 0
    var duration: Double {
        if case .close(_, let floating) = direction {
            return floating ? max(0.45, stackTravelRemaining / DeckCompactReturn.approachTime) : 0.38
        }
        return 0.36
    }
    func canvasFrame(page: CGRect, panel: CGRect) -> CGRect {
        switch direction {
        case .open(let fan): return fan.frame.union(panel).integral
        case .close(let placement, let floating): return placement.canvas(covering: page, floating: floating)
        }
    }
    let source: CGRect
    let edge: DeckEdge
    let scale: CGFloat
    let tokens: ThemeSurfaceTokens
    let note: WorkspaceNote
    let lifted: Bool
    let last: Bool
    var receivingRail: PaperSnapshot?
    var compactTarget: DeckCompactReturn.Target?

    // Draw the same ink without the preview's original paper, bevel or neighbours.
    // The paper grows independently so no little rectangle trails the text.
    private func previewInk(pixelScale: CGFloat) -> CGImage? {
        let bottom = edge == .bottom
        let strip = DeckPaperFormat.tab.stripThickness(scale)
        let layout = bottom ? AnyLayout(VStackLayout(spacing: 2 * scale)) : AnyLayout(HStackLayout(spacing: 2 * scale))
        let spine = DeckTabSpineView(title: note.displayTitle, tokens: tokens, edge: edge, scale: scale,
                                     pinProgress: note.isPinned ? 1 : 0, isFullyExposed: lifted || last)
            .frame(width: bottom ? nil : strip, height: bottom ? strip : nil)
        // Keep the unpressed line width. The live tab shrinks a little under
        // the pointer, which must not move a character onto a new line.
        let width = DeckGeometry.previewWidth * scale - (last ? 0 : DeckPaperFormat.tab.seamCenter(scale))
        let height = (DeckGeometry.bottomPreviewHeight - (last ? 0 : DeckGeometry.edgeStrip)) * scale
        let depth = bottom ? source.height : source.width
        let fullDepth = (bottom ? DeckGeometry.bottomPreviewHeight : DeckGeometry.previewWidth) * scale
        let inkOpacity = DeckFoldLayout.fade(depth / fullDepth, from: 0.48, to: 0.93)
        let ink = layout {
            if edge != .left { spine }
            if lifted {
                DeckTabPreviewContentView(note: note, tokens: tokens, scale: scale, showsTitle: !bottom)
                    .opacity(inkOpacity)
            } else {
                Color.clear
            }
            if edge == .left { spine }
        }
        .frame(width: bottom ? DeckGeometry.bottomSheetWidth * scale : width,
               height: bottom ? height : DeckGeometry.sheetHeight * scale)
        .environment(\.colorScheme, .light)
        let renderer = ImageRenderer(content: ink)
        renderer.scale = pixelScale
        return renderer.cgImage
    }

    func install(in root: CALayer, origin: CGPoint, page: PaperSnapshot) {
        // Rasterise the preview before starting the clock used for a reversal.
        let pixelScale = CGFloat(page.image.width) / page.frame.width
        let ink = closing ? nil : previewInk(pixelScale: pixelScale)
        let beginTime = closing ? 0 : root.convertTime(CACurrentMediaTime(), from: nil)
        let animate = PaperKeyframes(duration: duration, beginTime: beginTime)

        let smallRadius = min(DeckPaperFormat.tab.radius(scale), min(source.width, source.height) / 2)
        let largeRadius = DeckPaperFormat.editor.radius(scale)
        let sheet = CALayer()
        sheet.masksToBounds = true
        sheet.cornerCurve = .continuous

        if case .close(let placement, let floating) = direction {
            let compact = compactTarget.map { DeckCompactReturn(page: page.frame, placement: placement, target: $0) }
            let poses = (0...36).map {
                let time = CGFloat($0) / 36
                var pose = compact?.pose(at: time) ?? placement.returning(from: page.frame, floating: floating, at: time)
                // AppKit can lower the overlay below the menu bar. Limit only
                // the airborne arc, keeping both hand-off frames unchanged.
                if floating, pose.angle != 0 {
                    let top = max(origin.y + root.bounds.height, page.frame.maxY, placement.lifted.maxY)
                    let span = pose.frame.width * (edge == .bottom ? 0.5 : 1)
                    let reach = pose.frame.maxY + span * abs(sin(pose.angle))
                    pose.frame.origin.y -= max(0, reach - top)
                }
                return pose
            }
            let frames = poses.map(\.frame)
            let pivot: CGPoint = switch edge {
            case .left: CGPoint(x: 0, y: 0.5)
            case .right: CGPoint(x: 1, y: 0.5)
            case .bottom: CGPoint(x: 0.5, y: 0)
            }

            // Only the surrounding stack clips the paper. Never scale the
            // paper to the visible portion of a row.
            root.masksToBounds = true
            let area = CGRect(origin: origin, size: root.bounds.size)
            // A folding stack still occupies the old canvas. Only its final
            // front card can occlude the arriving sheet at the new location.
            let movingStack = compactTarget == .overflow && receivingRail == nil
            let covers = movingStack ? [placement.slot] : placement.occlusions(in: area)
            let receiving = floating ? placement.receivingArea(in: area) : area
            if !covers.isEmpty || receiving != area {
                let mask = CAShapeLayer()
                mask.frame = root.bounds
                mask.fillRule = .evenOdd
                let path = CGMutablePath()
                path.addRect(root.bounds)
                for cover in covers {
                    // Follow the exposed corner of the next physical sheet.
                    // Its other three corners extend beyond the clipping plane.
                    var rect = cover.offsetBy(dx: -origin.x, dy: -origin.y)
                    if movingStack {
                        let radius = 4 * DeckOverflowLayout.unit(scale)
                        path.addRoundedRect(in: rect, cornerWidth: radius, cornerHeight: radius)
                        continue
                    }
                    let radius = placement.hasRow ? DeckPaperFormat.tab.radius(scale) : 0
                    switch edge {
                    case .left:
                        rect.origin.x -= radius
                        rect.size.width += radius
                    case .right:
                        rect.size.width += radius
                    case .bottom:
                        rect.origin.y -= radius
                        rect.size.height += radius
                    }
                    path.addRoundedRect(in: rect, cornerWidth: radius, cornerHeight: radius)
                }
                mask.path = path
                // Expose the actual stationery underneath without moving a
                // rectangular edge through the returning text.
                let solid = NSColor.black.cgColor
                let clear = NSColor.clear.cgColor
                animate(mask, "backgroundColor", [solid, solid, clear, clear], [0, 0.4, 0.56, 1])
                if let receivingRail {
                    // The paperclip and overflow stack contain transparent gaps.
                    // Let the paper show through the actual outline of these controls.
                    for cover in covers {
                        let rect = cover.intersection(receivingRail.frame)
                        if let clearArea = receivingRail.inverseAlpha(in: rect, pixels: pixelScale) {
                            let gaps = CALayer()
                            gaps.frame = rect.offsetBy(dx: -origin.x, dy: -origin.y)
                            gaps.contents = clearArea
                            mask.addSublayer(gaps)
                        }
                    }
                }
                if receiving != area {
                    // Show the entire dragged page on the first frame. Anchor
                    // mask contents in screen space as the far edge closes.
                    let clip = receiving.offsetBy(dx: -origin.x, dy: -origin.y)
                    mask.masksToBounds = true
                    mask.anchorPoint = .zero
                    mask.position = .zero
                    // A compact receiver has a longer approach. Closing the mask
                    // at the full-size preview time hides a sheet still travelling
                    // from the display beyond this edge.
                    let arrival = compact == nil ? DeckSheetPlacement.previewTime : DeckCompactReturn.approachTime
                    let times: [NSNumber] = [0, 0.15, NSNumber(value: Double(arrival)), 1]
                    animate(mask, "position", [CGPoint.zero, CGPoint.zero, clip.origin, clip.origin], times)
                    animate(mask, "bounds", [root.bounds, root.bounds, clip, clip], times)
                }
                root.mask = mask
            }

            sheet.name = "returning-sheet"
            sheet.anchorPoint = pivot
            sheet.backgroundColor = (compact == nil ? tokens.surfaceFill : tokens.headerFill).nsColor.cgColor
            root.addSublayer(sheet)
            let contacts = frames.map { CGPoint(x: $0.width * pivot.x, y: $0.height * pivot.y) }
            animate(sheet, "position", zip(frames, contacts).map { frame, point in
                CGPoint(x: frame.minX + point.x - origin.x, y: frame.minY + point.y - origin.y)
            })
            animate(sheet, "bounds.size", frames.map(\.size))
            if floating { animate(sheet, "transform.rotation.z", poses.map(\.angle)) }
            let editor = CALayer()
            let topLeading = CGPoint(x: 0, y: 1)
            let textOrigins = frames.map { CGPoint(x: 0, y: $0.height) }
            editor.anchorPoint = topLeading
            editor.bounds.size = page.frame.size
            editor.contents = page.image
            sheet.addSublayer(editor)
            animate(editor, "position", textOrigins)
            animate(editor, "bounds.size", frames.map { frame in
                let shrink = min(frame.width / page.frame.width, frame.height / page.frame.height)
                return CGSize(width: page.frame.width * shrink, height: page.frame.height * shrink)
            })
            if let compactTarget {
                // Only the editor's ink travels into the small receivers.
                // A second full tab here would cover the adjacent controls.
                let overflow = compactTarget == .overflow
                let radius = 4 * (overflow ? DeckOverflowLayout.unit(scale) : scale)
                if overflow {
                    sheet.borderColor = NSColor.white.withAlphaComponent(0.65).cgColor
                    animate(sheet, "borderWidth", [0, 0, 0.7, 0.7], [0, 0.48, 0.75, 1])
                }
                animate(sheet, "cornerRadius", [largeRadius, radius, radius], [0, 0.82, 1])
                animate(editor, "opacity", [1, 1, 0, 0], [0, 0.48, 0.75, 1])
                animate(sheet, "opacity", [1, 1, 0, 0], [0, 0.85, 0.94, 1])
                return
            }
            animate(sheet, "cornerRadius", [largeRadius, DeckPaperFormat.tab.radius(scale),
                                           DeckPaperFormat.tab.radius(scale)], [0, 0.54, 1])
            animate(editor, "opacity", [1, 1, 0, 0], [0, 0.28, 0.36, 1])

            let paper = DeckTabPaper(note: note, index: placement.index, tokens: tokens, edge: edge, scale: scale,
                                     isLast: last, isFloating: false)
            let preview = CALayer()
            preview.name = "full-preview"
            preview.contents = paper.image(pixels: pixelScale)
            preview.contentsScale = pixelScale
            preview.bounds.size = placement.docked.size
            preview.anchorPoint = topLeading
            sheet.addSublayer(preview)
            animate(preview, "position", textOrigins)
            animate(preview, "bounds.size", frames.map { frame in
                let fit = max(frame.width / placement.lifted.width, frame.height / placement.lifted.height)
                return CGSize(width: placement.lifted.width * fit, height: placement.lifted.height * fit)
            })
            animate(preview, "opacity", [0, 0, 1, 1], [0, 0.32, 0.41, 1])
            animate(sheet, "opacity", [1, 1, 0, 0], [0, 0.86, 0.965, 1])
            return
        }

        let route = DeckTabRoute(start: source, end: page.frame, edge: edge)
        let frames = (0...24).map { route.frame(at: CGFloat($0) / 24) }
        if case .open(let fan) = direction {
            let slot = source.offsetBy(dx: -fan.frame.minX, dy: -fan.frame.minY)
            let stack = CALayer()
            stack.frame = fan.frame.offsetBy(dx: -origin.x, dy: -origin.y)
            stack.contents = fan.image
            let mask = CAShapeLayer()
            let remainder = CGMutablePath()
            remainder.addRect(stack.bounds)
            remainder.addRect(slot)
            mask.frame = stack.bounds
            mask.fillRule = .evenOdd
            mask.path = remainder
            stack.mask = mask
            root.addSublayer(stack)
            let retreat = DeckPadLift.retreat(scale: scale, edge: edge)
            let home = stack.position
            let away = CGPoint(x: home.x + retreat.width, y: home.y - retreat.height)
            animate(stack, "position", [home, home, away, away], [0, 0.04, 0.47, 1])
            animate(stack, "opacity", [1, 1, 0, 0], [0, 0.06, 0.4, 1])
        }

        sheet.backgroundColor = tokens.surfaceFill.nsColor.cgColor
        root.addSublayer(sheet)
        animate(sheet, "position", frames.map { CGPoint(x: $0.midX - origin.x, y: $0.midY - origin.y) })
        animate(sheet, "bounds.size", frames.map(\.size))
        animate(sheet, "cornerRadius", [smallRadius, largeRadius])
        animate(sheet, "opacity", [1, 1, 0], [0, 0.93, 1])

        // Pin the printed layers to the end of the perforation.
        let rightAligned = edge == .left
        let anchor = CGPoint(x: rightAligned ? 1 : 0, y: 1)
        let positions = frames.map { CGPoint(x: rightAligned ? $0.width : 0, y: $0.height) }
        func attach(_ layer: CALayer, size: CGSize) {
            layer.anchorPoint = anchor
            layer.bounds.size = size
            sheet.addSublayer(layer)
            animate(layer, "position", positions)
        }
        let band = CALayer()
        let seam = DeckPaperFormat.editor.seamCenter(scale)
        band.backgroundColor = tokens.headerFill.nsColor.cgColor
        attach(band, size: edge == .bottom ? CGSize(width: page.frame.width, height: seam)
                                           : CGSize(width: seam, height: page.frame.height))
        let line = CAShapeLayer()
        let cut = CGMutablePath()
        if edge == .bottom {
            cut.move(to: CGPoint(x: 5 * scale, y: 0))
            cut.addLine(to: CGPoint(x: page.frame.width, y: 0))
        } else {
            let x = rightAligned ? 0 : seam
            cut.move(to: CGPoint(x: x, y: page.frame.height - 5 * scale))
            cut.addLine(to: CGPoint(x: x, y: 0))
        }
        line.path = cut
        line.strokeColor = tokens.dashedDivider.nsColor.cgColor
        line.lineDashPattern = [1.6, 3.2].map { NSNumber(value: $0 * scale) }
        line.lineWidth = 0.85 * scale
        band.addSublayer(line)

        if let image = ink {
            let preview = CALayer()
            preview.contents = image
            let pixel = 1 / pixelScale
            attach(preview, size: CGSize(width: CGFloat(image.width) * pixel, height: CGFloat(image.height) * pixel))
            animate(preview, "opacity", [1, 1, 0, 0], [0, 0.085, 0.24, 1])
        }
        let editor = CALayer()
        editor.contents = page.image
        attach(editor, size: page.frame.size)
        animate(editor, "opacity", [0, 0, 1, 1], [0, 0.225, 0.445, 1])
    }
}

private extension PaperSnapshot {
    func inverseAlpha(in rect: CGRect, pixels: CGFloat) -> CGImage? {
        guard let context = Self.context(in: rect, pixels: pixels) else { return nil }
        context.setFillColor(NSColor.white.cgColor)
        context.fill(frame)
        context.setBlendMode(.destinationOut)
        context.draw(image, in: frame)
        return context.makeImage()
    }
}
