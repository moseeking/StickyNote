import AppKit
import CoreImage
import QuartzCore

/// Grip transfers need whole sheets, including paper hidden behind other tabs.
@MainActor
private struct TransferRail {
    struct Piece {
        let image: CGImage
        let rect: CGRect
        let edge: DeckEdge
        let color: CGColor
        var tilt: CGFloat = 0
        var crop: CGRect?

        var center: CGPoint { CGPoint(x: rect.midX, y: rect.midY) }
    }

    let frame: CGRect
    let grip: Piece?
    let tabs: [(NoteID, Piece)]
    let footer: Piece?
    let papers: [DeckTabPaper]

    typealias Row = (paper: DeckTabPaper, row: CGRect, visible: CGRect)
    static func visibleRows(in panel: DeckPanel, edge: DeckEdge, frame: CGRect) -> [Row] {
        guard let root = panel.contentView else { return [] }
        var rows: [Row] = []
        func collect(_ view: NSView) {
            if let tab = view as? DeckTabDragNSView {
                guard tab.edge == edge, !tab.isPreview, let paper = tab.paper else { return }
                let clip = tab.bounds.intersection(tab.visibleRect)
                guard !clip.isEmpty else { return }
                let visible = panel.convertToScreen(tab.convert(clip, to: nil)).intersection(frame)
                let row = panel.convertToScreen(tab.convert(tab.bounds, to: nil))
                if !visible.isEmpty { rows.append((paper, row, visible)) }
                return
            }
            for child in view.subviews { collect(child) }
        }
        collect(root)
        rows.sort { $0.paper.index < $1.paper.index }
        return rows
    }

    init?(_ panel: DeckPanel, edge: DeckEdge, screen: CGRect, scale: CGFloat, art: TransferArt) {
        panel.contentView?.layoutSubtreeIfNeeded()
        let bottom = edge == .bottom
        let frame = panel.frame
        self.frame = frame
        let pixels = panel.backingScaleFactor
        let rows = Self.visibleRows(in: panel, edge: edge, frame: frame)
        guard let first = rows.first, let last = rows.last else { return nil }
        papers = rows.map(\.paper)
        let length = bottom ? frame.width : frame.height
        func start(_ rect: CGRect) -> CGFloat { bottom ? rect.minX - frame.minX : frame.maxY - rect.maxY }
        func slice(_ begin: CGFloat, _ end: CGFloat) -> Piece? {
            let a = (max(0, begin) * pixels).rounded()
            let b = (min(length, end) * pixels).rounded()
            guard b > a else { return nil }
            let offset = a / pixels
            let extent = (b - a) / pixels
            let region = bottom
                ? CGRect(x: frame.minX + offset, y: frame.minY, width: extent, height: frame.height)
                : CGRect(x: frame.minX, y: frame.maxY - offset - extent, width: frame.width, height: extent)
            guard let image = PaperSnapshot.capture(panel, region: region)?.image else { return nil }
            return Piece(image: image, rect: region.offsetBy(dx: -screen.minX, dy: -screen.minY),
                         edge: edge, color: NSColor.clear.cgColor)
        }
        grip = slice(0, start(first.visible) - 1 / pixels)
        let end = start(last.visible) + (bottom ? last.visible.width : last.visible.height)
        footer = slice(end + scale + 1 / pixels, length)
        let along = first.visible.union(last.visible)
        tabs = rows.compactMap { paper, row, visible in
            let depth = bottom ? DeckGeometry.bottomExposure(index: paper.index, scale: scale)
                               : DeckGeometry.sideExposure(index: paper.index, scale: scale)
            let slot = DeckTabRoute.receivingStrip(visible, in: frame, edge: edge, depth: depth)
            guard !slot.isEmpty else { return nil }
            guard let image = art.image(for: paper, pixels: pixels) else { return nil }
            let placement = DeckSheetPlacement(edge: edge, scale: scale, slot: slot, row: row, rail: frame, index: paper.index)
            let rect = placement.docked.offsetBy(dx: -screen.minX, dy: -screen.minY)
            var piece = Piece(image: image, rect: rect, edge: edge, color: paper.tokens.surfaceFill.nsColor.cgColor)
            if !bottom {
                let angle = DeckTabOrganicLayout.restingAngle(for: paper.note.id, index: paper.index, edge: edge)
                piece.tilt = -angle * .pi / 180
            }
            var viewport = placement.docked
            if bottom {
                viewport.origin.x = along.minX
                viewport.size.width = along.width
            } else {
                viewport.origin.y = along.minY
                viewport.size.height = along.height
            }
            if !viewport.contains(placement.docked) {
                let clipped = placement.docked.intersection(viewport)
                if !clipped.isEmpty {
                    piece.crop = clipped.offsetBy(dx: -placement.docked.minX, dy: -placement.docked.minY)
                }
            }
            return (paper.note.id, piece)
        }
        if tabs.count != rows.count { return nil }
    }
}

/// Scoped to a single grip interaction. The key includes content, colour,
/// orientation, scale and pin state, so a live edit cannot reuse stale ink.
@MainActor
final class TransferArt {
    private var resolution: CGFloat = 0
    private var images: [DeckTabPaper: CGImage] = [:]
    private var prepared: [DeckEdge: Int] = [:]

    func image(for paper: DeckTabPaper, pixels: CGFloat) -> CGImage? {
        if pixels != resolution {
            images.removeAll()
            prepared.removeAll()
            resolution = pixels
        }
        if let image = images[paper] { return image }
        // Keep the full paper and preview, but give its title the same
        // line break as the parked tab so the next sheet never cuts a word.
        let image = paper.image(pixels: pixels, fullTitle: paper.isLast)
        images[paper] = image
        return image
    }

    /// Spread the cost of full-size paper rendering over the hover before
    /// dragging. Never warm the rest of a long folder or delay a mouse event.
    func warm(in panel: DeckPanel, edge: DeckEdge) {
        let rows = TransferRail.visibleRows(in: panel, edge: edge, frame: panel.frame)
        let pixels = panel.backingScaleFactor
        Task { [weak self, weak panel] in
            for row in rows.prefix(24) {
                try? await Task.sleep(for: .milliseconds(7))
                guard let self, panel?.gripArt === self else { return }
                _ = image(for: row.paper, pixels: pixels)
            }
        }
    }

    func prepare(_ papers: [DeckTabPaper], for edge: DeckEdge, pixels: CGFloat) {
        let index = prepared[edge, default: 0]
        guard index < papers.count else { return }
        _ = image(for: papers[index].oriented(edge), pixels: pixels)
        prepared[edge] = index + 1
    }
}

/// The two writing directions never overlap. One face carries the ink at
/// native resolution, and the stock stays visible throughout the turn.
@MainActor
private final class TransferSlip {
    let id: NoteID
    let layer = CALayer()
    let source: TransferRail.Piece
    private let backing = CALayer()
    private let ink = CALayer()
    private let viewport = CALayer()
    var pose: DeckTransferMotion.Pose
    var velocity: CGVector = .zero
    var target: TransferRail.Piece?
    var flight: DeckTransferMotion.Flight?
    var appearing = false
    var retiring = false

    init(id: NoteID, source: TransferRail.Piece, index: Int, pixels: CGFloat) {
        self.id = id
        self.source = source
        pose = .init(center: source.center)
        layer.name = "tab-\(index)"
        layer.shadowRadius = 5
        layer.shadowOffset = CGSize(width: 0, height: -3)
        layer.addSublayer(backing)
        layer.addSublayer(ink)
        viewport.backgroundColor = NSColor.black.cgColor
        ink.contentsScale = pixels
        render(pose)
    }

    func render(_ next: DeckTransferMotion.Pose) {
        pose = next
        let end = target ?? source
        let face = DeckTransferMotion.Face(from: source.rect.size, to: end.rect.size,
                                           fromEdge: source.edge, toEdge: end.edge, turn: next.turn)
        let piece = face.showsTarget ? end : source
        let bounds = CGRect(origin: .zero, size: face.size)
        layer.bounds = bounds
        if let crop = piece.crop, next.lift < 1 {
            // Release clipped ends as they lift, and slide them back under
            // the stationary viewport before the controls reappear.
            let t = 1 - next.lift
            viewport.frame = CGRect(x: crop.minX * t, y: crop.minY * t,
                                    width: layer.bounds.width + (crop.width - layer.bounds.width) * t,
                                    height: layer.bounds.height + (crop.height - layer.bounds.height) * t)
            layer.mask = viewport
        } else if layer.mask != nil {
            layer.mask = nil
        }
        // SwiftUI tilts each parked sheet around the exposed edge. A small
        // rotation about the centre would move the title at handoff.
        let tilt = piece.tilt * (1 - next.lift)
        let radius = (piece.edge == .right ? 1 : -1) * face.size.width / 2
        layer.position = CGPoint(x: next.center.x + radius * (cos(tilt) - 1),
                                 y: next.center.y + radius * sin(tilt))
        layer.setAffineTransform(CGAffineTransform(rotationAngle: next.angle + face.angle + tilt))
        layer.opacity = Float(appearing ? next.turn : retiring ? 1 - next.turn : 1)
        layer.shadowOpacity = Float(0.18 * next.lift)
        // Keep the full preview, including the part under the next slip.
        // The layer above and the screen edge provide all the occlusion.
        backing.frame = bounds
        backing.cornerRadius = DeckPaperFormat.tab.radius(piece.rect.width / DeckSheetPlacement.size(edge: piece.edge, scale: 1).width)
        backing.backgroundColor = piece.color
        backing.opacity = Float(min(1, 8 * (1 - face.ink)))
        ink.contents = piece.image
        ink.opacity = Float(face.ink)
        ink.frame = bounds
    }
}

/// Keep the original grip's event stream while moving the visible paper on
/// one transparent, non-interactive surface. No per-frame view layout.
@MainActor
final class DeckTransfer {
    private let canvas: NSPanel
    private let root = CALayer()
    private let grip = CALayer()
    private let footer = CALayer()
    private let screen: CGRect
    private let scale: CGFloat
    private let source: TransferRail
    private let art: TransferArt
    private var target: TransferRail?
    private var slips: [TransferSlip] = []
    private var pointer: CGPoint?
    private var timer: Timer?
    private let started = CACurrentMediaTime()
    private var previous: CFTimeInterval
    private var released: CFTimeInterval?
    private var landingStart: CFTimeInterval = 0
    private var returningToSource = false
    private var firstArrival: Double = 0
    private var lastArrival: Double = 0
    private var completion: (() -> Void)?
    private let startedWithPressedButton: Bool
    var onOrphanedDrag: ((Bool) -> Void)?
    private weak var panel: DeckPanel?
    var isLanding: Bool { released != nil }
    var landingFrame: CGRect? { returningToSource ? source.frame : target?.frame }
    var destination: DeckEdge

    /// Validate only the snapshots in flight, independent of the folder size.
    func matches(_ notes: [WorkspaceNote], detached: Set<NoteID>) -> Bool {
        func valid(_ paper: DeckTabPaper) -> Bool {
            notes.indices.contains(paper.index) && notes[paper.index].id == paper.note.id
                && detached.contains(paper.note.id) == paper.isFloating
        }
        return source.papers.allSatisfy { valid($0) } && target?.papers.allSatisfy { valid($0) } != false
    }

    init?(panel: DeckPanel, screen: CGRect, edge: DeckEdge, scale: CGFloat) {
        art = panel.gripArt ?? TransferArt()
        panel.gripArt = nil
        guard let rail = TransferRail(panel, edge: edge, screen: screen, scale: scale, art: art) else { return nil }
        self.panel = panel
        self.screen = screen
        self.scale = scale
        source = rail
        destination = edge
        previous = started
        startedWithPressedButton = panel.isGripButtonPressed()
        canvas = NotePaperFlight.makeCanvas(frame: screen, level: panel.level, root: root, over: panel)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, item) in rail.tabs.enumerated() {
            let slip = TransferSlip(id: item.0, source: item.1, index: index, pixels: canvas.backingScaleFactor)
            slip.layer.zPosition = CGFloat(index - rail.tabs.count)
            root.addSublayer(slip.layer)
            slips.append(slip)
        }
        grip.name = "grip"
        footer.name = "footer"
        for control in [grip, footer] { root.addSublayer(control) }
        show(grip, rail.grip, amount: 1)
        show(footer, rail.footer, amount: 1)
        canvas.orderFrontRegardless()
        canvas.displayIfNeeded()
        panel.contentView?.alphaValue = 0
        CATransaction.commit()

        let fps = min(120, max(60, canvas.screen?.maximumFramesPerSecond ?? 60))
        let timer = Timer(timeInterval: 1 / Double(fps), repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            MainActor.assumeIsolated { self.tick() }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func follow(_ point: CGPoint) {
        pointer = CGPoint(x: point.x - screen.minX, y: point.y - screen.minY)
    }

    func land(completion: @escaping () -> Void) {
        self.completion = completion
        released = CACurrentMediaTime()
    }

    /// A quick reversal in Settings must not commit the old destination
    /// and then relaunch the sheets from there. Replay the very same layers.
    func reversePickerFlight(to edge: DeckEdge) -> Bool {
        guard pointer == nil, isLanding, let target,
              edge == (returningToSource ? target : source).papers.first?.edge else { return false }
        let now = CACurrentMediaTime()
        let elapsed = min(lastArrival, max(0, now - landingStart))
        landingStart = now - (lastArrival - elapsed)
        returningToSource.toggle()
        destination = edge
        return true
    }

    func close() {
        timer?.invalidate()
        timer = nil
        completion = nil
        onOrphanedDrag = nil
        canvas.orderOut(nil)
        // AppKit may retain the closed panel. Detach its paper images as
        // soon as the live deck takes over, just like NotePaperFlight.
        root.sublayers = nil
        canvas.close()
    }

    private func show(_ layer: CALayer, _ piece: TransferRail.Piece?, amount: CGFloat) {
        guard let piece, amount > 0 else { layer.isHidden = true; return }
        layer.isHidden = false
        layer.contentsScale = canvas.backingScaleFactor
        layer.contents = piece.image
        let offset = 14 * scale * (1 - amount)
        let dx = piece.edge == .bottom ? 0 : piece.edge == .left ? -offset : offset
        layer.frame = piece.rect.offsetBy(dx: dx, dy: piece.edge == .bottom ? -offset : 0)
        layer.opacity = Float(amount)
    }

    private func tick() {
        let now = CACurrentMediaTime()
        let elapsed = now - started
        let dt = now - previous
        previous = now
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        guard let released else {
            if panel == nil || panel?.isVisible == false {
                onOrphanedDrag?(false)
                return
            }
            if startedWithPressedButton, panel?.gripReleaseMissing == true {
                onOrphanedDrag?(true)
                return
            }
            guard let pointer else { return }
            let fade = 1 - DeckTransferMotion.ease(elapsed / 0.115)
            show(grip, source.grip, amount: fade)
            show(footer, source.footer, amount: fade)
            if destination != source.papers.first?.edge {
                art.prepare(source.papers, for: destination, pixels: canvas.backingScaleFactor)
            }
            for (i, slip) in slips.enumerated() {
                let motion = DeckTransferMotion(index: i, count: slips.count, scale: scale)
                let to = motion.carry(at: pointer, screen: screen.size, size: slip.source.rect.size,
                                      horizontal: slip.source.edge == .bottom)
                let next = motion.follow(from: slip.pose, to: to, elapsed: elapsed, dt: dt)
                if dt > 0 {
                    slip.velocity = CGVector(dx: (next.center.x - slip.pose.center.x) / dt,
                                             dy: (next.center.y - slip.pose.center.y) / dt)
                }
                if next != slip.pose { slip.render(next) }
            }
            return
        }

        // Wait for SwiftUI to lay out the destination after mouseUp, keeping
        // its actual window transparent throughout this transaction.
        if target == nil {
            guard let panel else { completion?(); return }
            panel.contentView?.alphaValue = 1
            let rail = TransferRail(panel, edge: destination, screen: screen, scale: scale, art: art)
            panel.contentView?.alphaValue = 0
            guard let rail else {
                if now - released > 0.09 { completion?() }
                return
            }
            plan(rail)
            landingStart = CACurrentMediaTime()
        }
        let progress = max(0, now - landingStart)
        let t = returningToSource ? max(0, lastArrival - progress) : progress
        for slip in slips {
            guard let flight = slip.flight else { continue }
            let pose = flight.sample(t)
            if pose != slip.pose || slip.appearing { slip.render(pose) }
        }
        let fade = 1 - DeckTransferMotion.ease((pointer == nil ? t : elapsed) / 0.115)
        if fade > 0 {
            show(grip, source.grip, amount: fade)
            show(footer, source.footer, amount: fade)
        } else {
            show(grip, target?.grip, amount: DeckTransferMotion.ease(1 + (t - firstArrival) / 0.125))
            show(footer, target?.footer, amount: DeckTransferMotion.ease(1 + (t - lastArrival) / 0.125))
        }
        // At contact the live deck already has the exact position and clipping.
        // Swap it in within this transaction instead of rasterising all its rows.
        if progress >= lastArrival { completion?() }
    }

    private func plan(_ rail: TransferRail) {
        target = rail
        // Rotation can change the number of visible rows in a scroll view.
        // Match by identity before revealing or tucking away the surplus.
        var remaining = slips
        var ordered: [TransferSlip] = []
        for item in rail.tabs {
            let slip: TransferSlip
            if let i = remaining.firstIndex(where: { $0.id == item.0 }) {
                slip = remaining.remove(at: i)
            } else {
                slip = TransferSlip(id: item.0, source: item.1, index: slips.count + ordered.count,
                                    pixels: canvas.backingScaleFactor)
                slip.appearing = true
                slip.pose = ordered.last?.pose ?? slips[0].pose
                root.insertSublayer(slip.layer, below: grip)
            }
            slip.layer.zPosition = CGFloat(ordered.count - rail.tabs.count)
            slip.target = item.1
            ordered.append(slip)
        }
        for slip in remaining { slip.retiring = true; slip.layer.zPosition = -0.5 }
        slips = ordered + remaining
        let tail = rail.tabs[rail.tabs.count - 1].1.center
        let distance = slips.map { slip in
            let end = slip.target?.center ?? tail
            return hypot(end.x - slip.pose.center.x, end.y - slip.pose.center.y)
        }.max() ?? 0
        let duration = DeckTransferMotion.travelDuration(distance: distance)
        for (i, slip) in slips.enumerated() {
            let slot = min(i, ordered.count - 1)
            let motion = DeckTransferMotion(index: slot, count: ordered.count, scale: scale)
            let flight = DeckTransferMotion.Flight(motion, from: slip.pose, to: slip.target?.center ?? tail,
                                                   edge: destination, duration: duration, velocity: slip.velocity)
            slip.flight = flight
            if slot == 0 { firstArrival = flight.arrival }
            lastArrival = flight.arrival
        }
    }
}

/// A workspace change keeps both sets of papers in their own screen coordinates.
/// During the handoff only the non-interactive layers move, never the live hit targets.
@MainActor
final class WorkspaceTurn {
    @MainActor
    fileprivate struct Strip {
        let layer: CALayer
        let shade: CALayer
        let image: CGImage

        init(image: CGImage, rect: CGRect, pixels: CGFloat) {
            self.image = image
            layer = CALayer()
            shade = CALayer()
            for part in [layer, shade] {
                part.contentsScale = pixels
                part.frame = rect
            }
            layer.contents = image
        }

        // Separate only black translucent pixels from the native image.
        // The paper, ink, folds and contact shadows remain one surface.
        func separateShadow() {
            let w = image.width, h = image.height
            func bitmap() -> CGContext? {
                CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 4 * w,
                          space: image.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
                          bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
            }
            guard let paper = bitmap(), let cast = bitmap(),
                  let colors = paper.data?.assumingMemoryBound(to: UInt32.self),
                  let black = cast.data?.assumingMemoryBound(to: UInt32.self) else { return }
            paper.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            // Premultiplied ARGB. Move the pixel, never copy it onto both
            // layers. Keep dense ink and all coloured antialiasing on paper.
            for i in 0..<(w * h) {
                let pixel = colors[i]
                let isShadow = (pixel & 0x00FF_FFFF) == 0 && (pixel >> 24) < 192
                black[i] = isShadow ? pixel : 0
                if isShadow { colors[i] = 0 }
            }
            guard let page = paper.makeImage(), let shadow = cast.makeImage() else { return }
            layer.contents = page
            shade.contents = shadow
            shade.compositingFilter = CIFilter(name: "CIMaximumCompositing")
        }
    }

    /// Mix premultiplied pixels, never two stacked copies of a translucent tab.
    /// A plain CABasicAnimation of contents can swap images halfway through.
    private static func blend(from start: CGImage, to end: CGImage) -> [CGImage] {
        guard start.width == end.width, start.height == end.height,
              let context = CGContext(data: nil, width: start.width, height: start.height,
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: start.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return [start, end] }
        let bounds = CGRect(x: 0, y: 0, width: start.width, height: start.height)
        var frames = [start]
        for t in [CGFloat(0.25), 0.5, 0.75] {
            context.setBlendMode(.copy)
            context.setAlpha(1 - t)
            context.draw(start, in: bounds)
            context.setBlendMode(.plusLighter)
            context.setAlpha(t)
            context.draw(end, in: bounds)
            if let frame = context.makeImage() { frames.append(frame) }
        }
        frames.append(end)
        return frames
    }

    @MainActor
    struct Face {
        let shot: PaperSnapshot
        var frame: CGRect { shot.frame }
        fileprivate let strips: [Strip]
        fileprivate let footer: CALayer?
        var pieces: [CALayer] { strips.map(\.layer) }

        init?(panel: DeckPanel, edge: DeckEdge, scale: CGFloat, fanned: Bool) {
            guard let shot = PaperSnapshot.capture(panel) else { return nil }
            self.shot = shot
            let frame = shot.frame
            let pixels = panel.backingScaleFactor
            let bottom = edge == .bottom
            let length = bottom ? shot.image.width : shot.image.height
            let rows = fanned ? TransferRail.visibleRows(in: panel, edge: edge, frame: frame) : []
            // Use the same device-pixel boundary for both neighbours. Include the
            // handle, any partially scrolled row, the gap and the entire pad once.
            var cuts = [0]
            func cut(at point: CGFloat) -> Bool {
                let value = Int((point * pixels).rounded())
                guard value > (cuts.last ?? 0), value < length else { return false }
                cuts.append(value)
                return true
            }
            var hasFooter = false
            if let last = rows.last {
                for row in rows.dropFirst() {
                    _ = cut(at: bottom ? row.visible.minX - frame.minX : frame.maxY - row.visible.maxY)
                }
                let end = bottom ? last.visible.maxX - frame.minX : frame.maxY - last.visible.minY
                let gap = (DeckGeometry.stackInset(bottom: bottom) + DeckGeometry.padTopInset) * scale
                hasFooter = cut(at: end + gap)
            }
            cuts.append(length)
            var strips: [Strip] = []
            for (a, b) in zip(cuts, cuts.dropFirst()) {
                let crop = bottom
                    ? CGRect(x: a, y: 0, width: b - a, height: shot.image.height)
                    : CGRect(x: 0, y: a, width: shot.image.width, height: b - a)
                guard let image = shot.image.cropping(to: crop) else { return nil }
                let rect = CGRect(x: crop.minX / pixels, y: (CGFloat(shot.image.height) - crop.maxY) / pixels,
                                  width: crop.width / pixels, height: crop.height / pixels)
                let strip = Strip(image: image, rect: rect, pixels: pixels)
                Self.extendBezel(of: strip.layer, image: image, edge: edge, scale: scale)
                strips.append(strip)
            }
            self.strips = strips
            footer = hasFooter ? strips.last?.layer : nil
        }

        // The opening tug exposes a sliver beyond the captured screen. Extend
        // one pixel behind the bezel without resampling the visible paper.
        private static func extendBezel(of layer: CALayer, image: CGImage, edge: DeckEdge, scale: CGFloat) {
            let extra = ceil(WorkspaceTurn.tug * scale * layer.contentsScale) / layer.contentsScale
            let rim = CALayer()
            let w = image.width, h = image.height
            let sample = edge == .bottom ? CGRect(x: 0, y: h - 1, width: w, height: 1)
                : CGRect(x: edge == .right ? w - 1 : 0, y: 0, width: 1, height: h)
            rim.contents = image.cropping(to: sample)
            rim.frame = edge == .bottom ? CGRect(x: 0, y: -extra, width: layer.bounds.width, height: extra)
                : CGRect(x: edge == .right ? layer.bounds.width : -extra, y: 0,
                         width: extra, height: layer.bounds.height)
            layer.addSublayer(rim)
        }
    }

    private static let tug: CGFloat = 1.8
    private let canvas: NSPanel
    private let root = CALayer()
    private let still = CALayer()
    private let shadows = CALayer()
    private var active: [Strip] = []
    let edge: DeckEdge
    private let readyAt: ContinuousClock.Instant
    private var outgoing: [Strip] = []
    private var outgoingFooter: CALayer?
    private var completion: Task<Void, Never>?
    var isAnimating: Bool { completion != nil }

    /// Register a transparent window before capturing the paper. Ordering a
    /// new window and hiding the live panel in the same transaction can leave
    /// one display refresh with neither window visible.
    init(panel: DeckPanel, rail: CGRect, edge: DeckEdge) {
        self.edge = edge
        canvas = NotePaperFlight.makeCanvas(frame: panel.frame.union(rail), level: panel.level, root: root, over: panel)
        canvas.orderFrontRegardless()
        canvas.displayIfNeeded()
        CATransaction.flush()
        readyAt = .now + .milliseconds(34)
    }

    // Allow two 60 Hz refreshes for the transparent window to register.
    // A slower folder read has already covered this interval.
    func waitForDisplay() async {
        if ContinuousClock.now < readyAt { try? await Task.sleep(until: readyAt, clock: .continuous) }
    }

    func fits(panel: DeckPanel, rail: CGRect, edge: DeckEdge) -> Bool {
        self.edge == edge && canvas.level == panel.level && canvas.frame.contains(panel.frame.union(rail))
    }

    func mount(panel: DeckPanel, from old: Face) {
        let shot = old.shot
        outgoing = old.strips
        outgoingFooter = old.footer
        position(old)
        // While the destination lays out, preserve the exact native text,
        // shadows and antialiasing. Only separate the sheets when they move.
        still.name = "workspace-still"
        still.contents = shot.image
        still.contentsScale = panel.backingScaleFactor
        still.frame = shot.frame.offsetBy(dx: -canvas.frame.minX, dy: -canvas.frame.minY)
        root.addSublayer(still)
        panel.contentView?.alphaValue = 0
    }

    private func position(_ face: Face) {
        let frame = canvas.frame
        for strip in face.strips {
            strip.layer.position.x += face.frame.minX - frame.minX
            strip.layer.position.y += face.frame.minY - frame.minY
            strip.shade.position = strip.layer.position
        }
    }

    /// A second successful switch can interrupt either half of the animation.
    /// Freeze only the paper actually on screen, without revealing the live rail.
    func holdCurrentFrame() {
        guard isAnimating else { return }
        completion?.cancel()
        completion = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        outgoing = active.filter { strip in
            for layer in [strip.layer, strip.shade] {
                if let visible = layer.presentation() {
                    layer.position = visible.position
                    layer.contents = visible.contents
                }
                layer.removeAllAnimations()
            }
            if strip.layer.frame.intersects(root.bounds) { return true }
            strip.layer.removeFromSuperlayer()
            strip.shade.removeFromSuperlayer()
            return false
        }
        active.removeAll()
        outgoingFooter = nil
        CATransaction.commit()
    }

    func start(to new: Face?, scale: CGFloat, finish: @escaping @MainActor () -> Void) -> Bool {
        let frame = canvas.frame
        guard let new, frame.contains(new.frame) else { return false }
        position(new)
        // Slide the new paper underneath the old. Waiting for a complete
        // withdrawal left a dark hole, especially with a single paperclip.
        // A pad that stays in the same slot only needs one visible copy.
        var padFrames: [CGImage] = []
        if let pad = new.footer, pad.frame == outgoingFooter?.frame,
           let from = outgoing.last?.image, let to = new.strips.last?.image {
            padFrames = Self.blend(from: from, to: to)
            outgoing.removeLast()
        }
        // Only the detached shadow layers use maximum compositing. Where
        // paper edges meet, the stronger shadow wins without adding opacity.
        if shadows.superlayer == nil {
            shadows.name = "workspace-shadows"
            shadows.frame = root.bounds
            root.insertSublayer(shadows, at: 0)
        }
        active = new.strips + outgoing
        for strip in active.reversed() where strip.layer.superlayer == nil {
            if padFrames.isEmpty || strip.layer !== new.footer {
                strip.separateShadow()
                shadows.insertSublayer(strip.shade, at: 0)
            }
            root.insertSublayer(strip.layer, above: shadows)
        }
        still.opacity = 0
        let start = CACurrentMediaTime()
        if let pad = new.footer, let first = padFrames.first {
            pad.contents = first
            let change = CAKeyframeAnimation(keyPath: "contents")
            change.values = padFrames
            change.calculationMode = .discrete
            change.beginTime = start + 0.08
            change.duration = 0.14
            change.fillMode = .both
            change.isRemovedOnCompletion = false
            pad.add(change, forKey: "workspace-pad")
        }
        let overlapStart = outgoing.isEmpty ? 0.0 : 0.04
        var duration = 0.0
        for entering in [false, true] {
            let pieces = entering ? new.strips : outgoing
            let span = max(1, pieces.count - 1)
            for (index, strip) in pieces.enumerated() {
                let layer = strip.layer
                layer.name = (entering ? "arrival-" : "departure-") + String(index)
                strip.shade.name = layer.name
                if !padFrames.isEmpty && layer === new.footer { continue }
                let horizontal = edge != .bottom
                let base = horizontal ? layer.position.x : layer.position.y
                // AppKit's lower edge is negative Y. Move just past the visible lip.
                let distance: CGFloat = switch edge {
                case .left: -layer.frame.maxX - 3
                case .right: frame.width - layer.frame.minX + 3
                case .bottom: -layer.frame.maxY - 3
                }
                let move = CAKeyframeAnimation(keyPath: horizontal ? "position.x" : "position.y")
                let hidden = base + distance
                let lift = min(Self.tug * scale, abs(distance) * 0.08)
                let overshoot = base + (distance < 0 ? lift : -lift)
                // Before Core Animation presents its first frame, never show
                // the new folder on top of sheets that haven't left yet.
                if entering {
                    if horizontal { layer.position.x = hidden }
                    else { layer.position.y = hidden }
                    strip.shade.position = layer.position
                }
                move.values = entering ? [hidden, overshoot, base] : [base, overshoot, hidden]
                move.keyTimes = entering ? [0, 0.73, 1] : [0, 0.27, 1]
                move.timingFunctions = entering
                    ? [CAMediaTimingFunction(controlPoints: 0.16, 0.76, 0.32, 1), CAMediaTimingFunction(name: .easeInEaseOut)]
                    : [CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(controlPoints: 0.5, 0, 0.84, 0.69)]
                let delay = min(0.052, 0.016 * Double(span)) * Double(index) / Double(span)
                move.beginTime = start + delay + (entering ? overlapStart : 0)
                move.duration = entering ? 0.235 : 0.225
                move.fillMode = .both
                move.isRemovedOnCompletion = false
                layer.add(move, forKey: "workspace")
                strip.shade.add(move, forKey: "workspace")
                duration = max(duration, move.beginTime - start + move.duration)
            }
        }
        completion = Task {
            do { try await Task.sleep(for: .seconds(duration)) } catch { return }
            finish()
        }
        return true
    }

    func conceal() {
        root.opacity = 0
    }

    func close() {
        completion?.cancel()
        canvas.orderOut(nil)
        root.sublayers = nil
        canvas.close()
    }
}
