import AppKit
import QuartzCore

/// Screen points. The editor keeps its layout, grab point and saved frame.
nonisolated struct PaperRoute {
    enum Kind { case detach, putAway }
    let kind: Kind
    let start: CGRect
    let end: CGRect

    var duration: Double {
        switch kind {
        case .detach: 0.29
        case .putAway: 0.38
        }
    }

    func pose(at t: CGFloat) -> (center: CGPoint, size: CGSize, tilt: CGFloat) {
        let t = min(1, max(0, t))
        let arc = 4 * t * (1 - t)
        let u, lift, tilt: CGFloat
        let direction: CGFloat = end.midX < start.midX ? -1 : 1
        switch kind {
        case .detach:
            u = 1 - pow(1 - t, 3)
            lift = min(15, abs(end.midX - start.midX) * 0.06 + 4) * arc
            tilt = -direction * 0.038 * sin(2 * .pi * t) * (1 - t)
        case .putAway:
            u = t * t * (3 - 2 * t)
            // Keep the travelling corner's excursion bounded even when a
            // user has stretched the independent window across the screen.
            let swing = min(1, 384 / max(1, start.width, start.height))
            lift = min(85, max(18, abs(end.midX - start.midX) * 0.14)) * arc * (1 - u) * swing
            tilt = -direction * 0.11 * arc * swing
        }
        let center = CGPoint(x: start.midX + (end.midX - start.midX) * u,
                             y: start.midY + (end.midY - start.midY) * u + lift)
        let size = CGSize(width: start.width + (end.width - start.width) * u,
                          height: start.height + (end.height - start.height) * u)
        return (center, size, tilt)
    }
}

/// Keep all layers in a flight on one clock, including the final handoff frame.
struct PaperKeyframes {
    let duration: CFTimeInterval
    var beginTime: CFTimeInterval = 0

    func callAsFunction(_ layer: CALayer, _ key: String, _ values: [Any], _ times: [NSNumber]? = nil) {
        let animation = CAKeyframeAnimation(keyPath: key)
        animation.beginTime = beginTime
        animation.values = values
        animation.keyTimes = times
        animation.duration = duration
        animation.fillMode = .both
        animation.isRemovedOnCompletion = false
        layer.add(animation, forKey: key)
    }
}

/// Read only the app's own content view.
struct PaperSnapshot {
    let image: CGImage
    let frame: CGRect
    var isDragPreview = false

    static func context(in rect: CGRect, pixels: CGFloat) -> CGContext? {
        guard !rect.isEmpty, let context = CGContext(data: nil, width: Int(ceil(rect.width * pixels)),
            height: Int(ceil(rect.height * pixels)), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }
        context.scaleBy(x: pixels, y: pixels)
        context.translateBy(x: -rect.minX, y: -rect.minY)
        return context
    }

    static func capture(_ window: NSWindow, region: CGRect? = nil) -> Self? {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let view = window.contentView else { return nil }
        view.layoutSubtreeIfNeeded()
        let frame = window.frame.intersection(region ?? window.frame)
        guard !frame.isEmpty else { return nil }
        let local = view.convert(window.convertFromScreen(frame), from: nil)
        guard let rep = view.bitmapImageRepForCachingDisplay(in: local) else { return nil }
        view.cacheDisplay(in: local, to: rep)
        guard let image = rep.cgImage else { return nil }
        return Self(image: image, frame: frame)
    }
}

/// The non-key overlay follows its parent during native header tracking.
final class NotePaperFlight {
    private let canvas: NSPanel
    private weak var host: CALayer?
    private var openingRoute: DeckTabRoute?
    private var departureDeckLevel: NSWindow.Level?
    private static let revealKey = "StickyNote.paperArrival"
    private var finished = false
    var onInsertion: (() -> Void)?
    var onContact: (() -> Void)?
    var onFinish: (() -> Void)?

    // The rail may keep exactly the same frame after a reorder or external edit.
    private let destination: (id: NoteID, index: Int)?
    let receivingFrame: CGRect?

    func cancelIfDisplaced(in notes: [WorkspaceNote], detached: Set<NoteID> = []) {
        guard let destination else { return }
        if !notes.indices.contains(destination.index) || notes[destination.index].id != destination.id
            || detached.contains(destination.id) {
            finish()
        }
    }

    private init(area: CGRect, level: NSWindow.Level, from window: NSWindow, tab: DeckTabTransition? = nil) {
        if let tab, case .close(let placement, _) = tab.direction {
            destination = (tab.note.id, placement.index)
            receivingFrame = placement.rail
        } else {
            destination = nil
            receivingFrame = nil
        }

        canvas = Self.makeCanvas(frame: area, level: level)
        followFullScreenPolicy(of: window)
    }

    // Flight windows remain transient even when a source travels across all desktops.
    func followFullScreenPolicy(of window: NSWindow) {
        guard !finished else { return }
        let policy = window.collectionBehavior.intersection([.fullScreenPrimary, .fullScreenAuxiliary])
        canvas.collectionBehavior = policy.union([.transient, .ignoresCycle])
    }

    static func makeCanvas(frame: CGRect, level: NSWindow.Level, root: CALayer = CALayer(),
                           over panel: DeckPanel? = nil) -> NSPanel {
        let canvas = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        canvas.isReleasedWhenClosed = false
        canvas.isOpaque = false
        canvas.hasShadow = false
        canvas.ignoresMouseEvents = true
        canvas.backgroundColor = .clear
        canvas.hidesOnDeactivate = false
        canvas.animationBehavior = .none
        canvas.level = level
        if let panel {
            canvas.collectionBehavior = panel.collectionBehavior
            canvas.appearance = panel.effectiveAppearance
            root.masksToBounds = true
        }
        let view = NSView(frame: CGRect(origin: .zero, size: frame.size))
        view.layer = root
        view.wantsLayer = true
        canvas.contentView = view
        return canvas
    }

    private func beginAnimation() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { Task { @MainActor in self.finish(completed: true) } }
    }

    static func detach(_ source: PaperSnapshot, into window: FloatingNotePanel, stock: CGColor,
                       deckLevel: NSWindow.Level) -> NotePaperFlight? {
        guard let target = PaperSnapshot.capture(window) else { return nil }
        // The native image reserves 12pt for its shadow on every side. Match
        // the actual cut edges to the editor's asymmetric shadow gutters.
        var start = source.frame
        var coverFrame = CGRect(origin: .zero, size: target.frame.size)
        if source.isDragPreview {
            let padding = DeckTabDragImageRenderer.shadowPadding
            let card = start.insetBy(dx: padding, dy: padding)
            let page = FloatingWindowGeometry.paperRect(in: coverFrame)
            let x = card.width / page.width
            let y = card.height / page.height
            start = CGRect(x: card.minX - page.minX * x, y: card.minY - page.minY * y,
                           width: target.frame.width * x, height: target.frame.height * y)
            coverFrame = page.insetBy(dx: -padding / x, dy: -padding / y)
        }
        let route = PaperRoute(kind: .detach, start: start, end: target.frame)
        return play(route, paper: target.image, cover: (source.image, coverFrame), stock: stock,
                    parent: window, deckLevel: deckLevel)
    }

    // AppKit also resets a child window's level when the parent is pinned
    // or unpinned. Only raise the canvas for the remainder of this flight.
    func restoreDepartureLevel() {
        guard !finished, let parent = canvas.parent, let departureDeckLevel else { return }
        canvas.level = Self.flightLevel(parent, deckLevel: departureDeckLevel)
    }

    func keepAboveDeck(level: NSWindow.Level) {
        guard !finished, canvas.parent == nil else { return }
        canvas.level = NSWindow.Level(rawValue: level.rawValue + 1)
    }

    func unlinkCanvas() {
        host?.removeAnimation(forKey: Self.revealKey)
        host = nil
        canvas.parent?.removeChildWindow(canvas)
    }

    /// If the user closes during the opening, start from the currently
    /// visible paper, not the full-size editor already laid out underneath.
    func currentTabPage() -> PaperSnapshot? {
        guard let openingRoute, let model = canvas.contentView?.layer?.sublayers?.last,
              let animation = model.animation(forKey: "position"), let sheet = model.presentation(),
              !sheet.bounds.isEmpty, sheet.opacity > 0.98 else { return nil }
        guard let image = render(sheet, in: sheet.bounds) else { return nil }
        // A presentation layer is the previous rendered sample. Continue
        // its route through the next refresh before reversing direction.
        let next = CACurrentMediaTime() + (canvas.screen?.minimumRefreshInterval ?? 0)
        let progress = (model.convertTime(next, from: nil) - animation.beginTime) / animation.duration
        return PaperSnapshot(image: image, frame: openingRoute.frame(at: progress))
    }

    static func transition(_ tab: DeckTabTransition, in panel: DeckPanel, page: PaperSnapshot,
                           reversing opening: NotePaperFlight? = nil, returningToFan: Bool = false) -> NotePaperFlight? {
        var area = tab.canvasFrame(page: page.frame, panel: panel.frame)
        if let opening { area = area.union(opening.canvas.frame) }
        // Opening pages are children. A closing page is a separate window because
        // its path is in screen coordinates, and must survive another orderFront.
        let level = tab.closing ? flightLevel(panel, deckLevel: panel.level) : panel.level
        let flight = NotePaperFlight(area: area, level: level, from: panel, tab: tab)
        guard let root = flight.canvas.contentView?.layer else { return nil }
        flight.beginAnimation()
        defer { CATransaction.commit() }
        if !tab.closing {
            flight.openingRoute = DeckTabRoute(start: tab.source, end: page.frame, edge: tab.edge)
        }
        if !returningToFan {
            flight.reveal(panel, duration: tab.duration, returning: tab.closing)
        }
        // Convert from the attached window's actual position. AppKit may
        // constrain a new panel before it joins the parent's display.
        if flight.canvas.frame != area { flight.canvas.setFrame(area, display: false) }
        flight.canvas.orderFrontRegardless()
        // The render server keeps advancing the opening during layout and
        // window creation. Sample it only when the replacement is ready.
        let visiblePage = opening?.currentTabPage() ?? page
        tab.install(in: root, origin: flight.canvas.frame.origin, page: visiblePage)
        if returningToFan { flight.revealFan(in: panel, for: tab, reversing: opening) }
        if tab.closing { flight.scheduleContact(on: root, duration: tab.duration) }
        return flight
    }

    /// Keep the gentle impact on the same CA clock as the final tuck.
    private func scheduleContact(on root: CALayer, duration: Double) {
        marker("paperContact", on: root, at: duration * 0.85) { [weak self] in self?.contact() }
    }

    private func marker(_ key: String, on root: CALayer, at time: Double, action: @MainActor @escaping () -> Void) {
        CATransaction.begin()
        CATransaction.setCompletionBlock { Task { @MainActor in action() } }
        let marker = CABasicAnimation(keyPath: "opacity")
        marker.fromValue = 1
        marker.toValue = 1
        marker.duration = time
        root.add(marker, forKey: key)
        CATransaction.commit()
    }

    private func insert() {
        let callback = onInsertion
        onInsertion = nil
        callback?()
    }

    private func contact() {
        insert()
        let callback = onContact
        onContact = nil
        callback?()
    }

    /// Bring the live stack back under the shrinking editor. Move only its
    /// presentation layer so the destination and hit targets remain fixed.
    private func revealFan(in panel: DeckPanel, for tab: DeckTabTransition, reversing opening: NotePaperFlight?) {
        guard let view = panel.contentView else { return }
        view.wantsLayer = true
        let duration = tab.duration * DeckSheetPlacement.previewTime
        let bottom = tab.edge == .bottom
        let distance = DeckGeometry.edgeStrip * tab.scale * (bottom ? 0.9 : 0.72)
        var offset = tab.edge == .right ? distance : -distance
        var opacity: Float = 0
        // A quick reversal can catch the neighbours partway through retreat.
        // Continue from their last displayed pose on the same screen axis.
        if let opening, opening.openingRoute?.edge == tab.edge,
           let stack = opening.canvas.contentView?.layer?.sublayers?.first,
           let motion = stack.animation(forKey: "position") as? CAKeyframeAnimation,
           let home = (motion.values?.first as? NSValue)?.pointValue,
           let live = stack.presentation(), live.opacity > 0 {
            offset = bottom ? live.position.y - home.y : live.position.x - home.x
            opacity = live.opacity
        }

        let axis = bottom ? "transform.translation.y" : "transform.translation.x"
        let slide = CABasicAnimation(keyPath: axis)
        slide.isAdditive = true
        slide.fromValue = offset
        slide.toValue = 0
        slide.duration = duration * 0.93
        slide.timingFunction = CAMediaTimingFunction(controlPoints: 0.32, 0.05, 0.36, 1)

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = opacity
        fade.toValue = 1
        fade.duration = duration
        fade.timingFunction = CAMediaTimingFunction(controlPoints: 0.33, 0.08, 0.57, 1)

        let group = CAAnimationGroup()
        group.animations = [slide, fade]
        group.duration = duration
        view.layer?.add(group, forKey: Self.revealKey)
        host = view.layer
    }

    private func reveal(_ parent: NSWindow, duration: Double, returning: Bool = false) {
        guard let view = parent.contentView else { return }
        view.wantsLayer = true
        let reveal = CAKeyframeAnimation(keyPath: "opacity")
        // A return directly to the resting clip has no fan to slide in.
        let start = returning ? 0.39 : 0.78
        let end = returning ? 0.59 : 0.93
        reveal.duration = duration * end
        reveal.values = [0, 0, 1]
        reveal.keyTimes = [0, NSNumber(value: start / end), 1]
        view.layer?.add(reveal, forKey: Self.revealKey)
        host = view.layer
        // The closing path is in screen coordinates. Parenting this overlay
        // would apply any subsequent window-origin correction twice.
        if !returning { parent.addChildWindow(canvas, ordered: .above) }
    }

    /// A quick close or removal can arrive before a detached window has
    /// reached its desk position. Pick up the paper where it is on screen.
    func currentDetachedPage() -> PaperSnapshot? {
        guard !finished, let root = canvas.contentView?.layer?.presentation(),
              let carrier = root.sublayers?.first, carrier.opacity > 0.98 else { return nil }
        let paper = carrier.convert(FloatingWindowGeometry.paperRect(in: carrier.bounds), to: root)
        guard let image = render(root, in: paper) else { return nil }
        return PaperSnapshot(image: image, frame: canvas.convertToScreen(paper))
    }

    private func render(_ layer: CALayer, in paper: CGRect) -> CGImage? {
        guard let context = PaperSnapshot.context(in: paper, pixels: canvas.backingScaleFactor) else { return nil }
        layer.render(in: context)
        return context.makeImage()
    }

    // A deck ordered front again mid-flight would cover an overlay at the same level.
    private static func flightLevel(_ window: NSWindow, deckLevel: NSWindow.Level) -> NSWindow.Level {
        NSWindow.Level(rawValue: max(deckLevel, window.level).rawValue + 1)
    }

    static func putAway(_ window: NSWindow, to tab: DeckTabTransition,
                        interrupted: PaperSnapshot? = nil, deckLevel: NSWindow.Level) -> NotePaperFlight? {
        let region = FloatingWindowGeometry.paperRect(in: window.frame)
        guard let paper = interrupted ?? PaperSnapshot.capture(window, region: region) else { return nil }
        let area = tab.canvasFrame(page: paper.frame, panel: window.frame)
        let flight = NotePaperFlight(area: area, level: flightLevel(window, deckLevel: deckLevel), from: window, tab: tab)
        guard let root = flight.canvas.contentView?.layer else { return nil }
        flight.beginAnimation()
        defer { CATransaction.commit() }
        flight.canvas.orderFrontRegardless()
        if flight.canvas.frame != area { flight.canvas.setFrame(area, display: false) }
        tab.install(in: root, origin: flight.canvas.frame.origin, page: paper)
        // The incoming sheet covers its row during the tuck. Restore the
        // parked ink underneath it, before the moving copy fades at 86%.
        let insertion = tab.duration * 0.86 - DeckPaperFormat.restoreDuration
        flight.marker("paperInsertion", on: root, at: insertion) { [weak flight] in flight?.insert() }
        flight.scheduleContact(on: root, duration: tab.duration)
        return flight
    }

    @discardableResult
    static func remove(_ kind: NoteRemoval, from window: NSWindow, region: CGRect, stock: CGColor,
                       interrupted: PaperSnapshot? = nil, deckLevel: NSWindow.Level = .floating) -> Bool {
        guard let paper = interrupted ?? PaperSnapshot.capture(window, region: region),
              let screen = window.screen ?? NSScreen.main else { return false }
        let path = PaperRemovalPath(kind: kind, page: paper.frame, screen: screen.visibleFrame)
        let aboveBin = path.container.insetBy(dx: 0, dy: -path.container.width * 1.6)
        let area = paper.frame.union(aboveBin).insetBy(dx: -34, dy: -36).integral
        let flight = NotePaperFlight(area: area, level: flightLevel(window, deckLevel: deckLevel), from: window)
        guard let root = flight.canvas.contentView?.layer else { return false }
        flight.beginAnimation()
        defer { CATransaction.commit() }
        let animation = PaperRemovalAnimation(path: path, image: paper.image, stock: stock)
        flight.canvas.orderFrontRegardless()
        window.effectiveAppearance.performAsCurrentDrawingAppearance {
            animation.install(in: root, origin: flight.canvas.frame.origin, scale: window.backingScaleFactor)
        }
        return true
    }

    private static func play(_ route: PaperRoute, paper: CGImage, cover: (image: CGImage, frame: CGRect), stock: CGColor,
                             parent: NSWindow, deckLevel: NSWindow.Level) -> NotePaperFlight {
        let area = route.start.union(route.end).insetBy(dx: -42, dy: -90).integral
        let flight = NotePaperFlight(area: area, level: parent.level, from: parent)
        let canvas = flight.canvas
        let size = route.end.size
        let poses = (0...36).map { route.pose(at: CGFloat($0) / 36) }
        let carrier = CALayer()
        carrier.bounds.size = size

        let animate = PaperKeyframes(duration: route.duration)

        flight.beginAnimation()
        defer { CATransaction.commit() }
        canvas.contentView?.layer?.addSublayer(carrier)
        flight.reveal(parent, duration: route.duration)
        flight.departureDeckLevel = deckLevel
        flight.restoreDepartureLevel()
        // Ordering can move an unattached overlay below the menu bar. Resolve
        // the origin only after the window server has positioned the canvas.
        canvas.orderFrontRegardless()
        let origin = canvas.frame.origin
        animate(carrier, "position", poses.map {
            NSValue(point: CGPoint(x: $0.center.x - origin.x, y: $0.center.y - origin.y))
        })
        animate(carrier, "transform", poses.map {
            let turn = CATransform3DMakeRotation($0.tilt, 0, 0, 1)
            return NSValue(caTransform3D: CATransform3DScale(turn, $0.size.width / size.width, $0.size.height / size.height, 1))
        })

        // The colour travels continuously. Exchange the two ink layers
        // separately so that two sizes of the title never overlap.
        let sheet = CALayer()
        sheet.frame = FloatingWindowGeometry.paperRect(in: carrier.bounds)
        sheet.backgroundColor = stock
        sheet.cornerRadius = FloatingWindowGeometry.paperRadius
        carrier.addSublayer(sheet)
        let editor = CALayer()
        editor.frame = carrier.bounds
        editor.contents = paper
        carrier.addSublayer(editor)

        let front = CALayer()
        front.frame = cover.frame
        front.contents = cover.image
        carrier.addSublayer(front)
        animate(sheet, "opacity", [0, 1, 1, 0], [0, 0.07, 0.45, 1])
        animate(front, "opacity", [1, 1, 0, 0], [0, 0.05, 0.26, 1])
        animate(editor, "opacity", [0, 0, 1, 1], [0, 0.23, 0.50, 1])
        animate(carrier, "opacity", [1, 1, 0], [0, 0.93, 1])
        return flight
    }

    func finish(completed: Bool = false) {
        guard !finished else { return }
        finished = true
        if completed { contact() } else { insert() }
        onContact = nil
        unlinkCanvas()
        canvas.orderOut(nil)
        canvas.contentView?.layer?.sublayers = nil
        canvas.close()
        onFinish?()
        onFinish = nil
    }
}
