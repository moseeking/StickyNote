import AppKit

/// Transparent AppKit drag hit-target embedded in the sticky note's top adhesive strip ("forehead").
///
/// - Inside an expanded EdgeDeck note (`onBeginLiveDetachDrag != nil`): tracks mouse movement from the
///   very first click and seamlessly tears the note out into a live 120Hz cursor-following floating window
///   as soon as the drag passes the 8pt threshold.
/// - Inside an already-floating note: keep the initial grab point under the pointer.
@MainActor
final class HeaderDragNSView: NSView {
    private static let detachDragThreshold: CGFloat = 8
    var tracking = MouseDragTracking()
    private var floatingGrab: NSPoint?
    private var releaseWatchdog: Timer?
    private var startFrame = CGRect.zero
    private var moved = false

    var onBeginLiveDetachDrag: ((HeaderDetachDragContext) -> HeaderDetachDragHandoff?)?
    var onFallbackDropDetach: ((CGPoint) -> Void)?
    var onDragStateChanged: ((Bool) -> Void)?
    var onPullOffsetChanged: ((CGFloat) -> Void)?

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override var mouseDownCanMoveWindow: Bool { false }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: .openHand)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let grab = floatingGrab, let window else { return }
        let point = event.paperScreenPoint(in: window)
        let origin = NSPoint(x: round(point.x - grab.x), y: round(point.y - grab.y))
        if !moved {
            guard hypot(origin.x - window.frame.minX, origin.y - window.frame.minY) >= 2 else { return }
            moved = true
            NSCursor.closedHand.push()
        }
        window.setFrameOrigin(origin)
        (window as? FloatingNotePanel)?.onPaperMove?(point)
    }

    override func mouseUp(with event: NSEvent) {
        finishFloatingDrag(at: window.map { event.paperScreenPoint(in: $0) })
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if window !== newWindow { finishFloatingDrag(at: nil) }
        super.viewWillMove(toWindow: newWindow)
    }

    private func finishFloatingDrag(at release: CGPoint?) {
        guard let grab = floatingGrab else { return }
        releaseWatchdog?.invalidate()
        releaseWatchdog = nil
        floatingGrab = nil
        guard moved else { return }
        moved = false
        NSCursor.pop()
        guard let window else { return }
        let floating = window as? FloatingNotePanel
        if let release {
            if floating?.onPaperDrop?(release, startFrame) == true { return }
        } else {
            // Clear the return highlight without docking a window at an unknown release point.
            floating?.onPaperMove?(nil)
        }
        let point = release ?? CGPoint(x: window.frame.minX + grab.x, y: window.frame.minY + grab.y)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? window.screen else { return }
        let drop = NSRect(origin: NSPoint(x: point.x - grab.x, y: point.y - grab.y), size: window.frame.size)
        let frame = FloatingWindowGeometry.settleDroppedFrame(drop, within: screen.visibleFrame)
        if frame.origin != window.frame.origin { window.setFrameOrigin(frame.origin) }
    }

    override func mouseDown(with event: NSEvent) {
        finishFloatingDrag(at: nil)
        guard let sourceWindow = window else {
            super.mouseDown(with: event)
            return
        }

        guard let beginDetach = onBeginLiveDetachDrag else {
            sourceWindow.makeKeyAndOrderFront(nil)
            let point = event.paperScreenPoint(in: sourceWindow)
            startFrame = sourceWindow.frame
            floatingGrab = NSPoint(x: point.x - sourceWindow.frame.minX, y: point.y - sourceWindow.frame.minY)
            moved = false
            let timer = Timer(timeInterval: 0.08, repeats: true) { [weak self] timer in
                guard let self else { timer.invalidate(); return }
                MainActor.assumeIsolated {
                    if !self.tracking.isPressed(), !MouseDragTracking.hasQueuedRelease(in: self.window) {
                        self.finishFloatingDrag(at: nil)
                    }
                }
            }
            releaseWatchdog = timer
            RunLoop.main.add(timer, forMode: .common)
            return
        }

        let panel = sourceWindow as? DeckPanel
        let generation = panel?.trackingGeneration
        var handoff: HeaderDetachDragHandoff?
        func isCurrent() -> Bool {
            // A successful tear-off intentionally unmounts the old editor.
            if let handoff { return handoff.window.isVisible }
            guard window === sourceWindow, sourceWindow.isVisible, !isHiddenOrHasHiddenAncestor,
                  panel?.trackingGeneration == generation else { return false }
            if let state = panel?.stateMachine { return state.phase.expandedNoteID != nil }
            return true
        }
        guard isCurrent() else { return }

        // Ensure clicking the header keeps the expanded deck panel focused even if the user doesn't drag past 8pt.
        sourceWindow.makeKeyAndOrderFront(nil)

        // Capture all state and callbacks locally before entering the event-tracking loop because
        // tearing the note out unmounts `ExpandedDeckNoteView` and this `HeaderDragNSView` mid-drag.
        let startMouse = event.paperScreenPoint(in: sourceWindow)
        let headerScreenRect = sourceWindow.convertToScreen(convert(bounds, to: nil))
        let headerTopY = headerScreenRect.maxY
        let sourceWindowFrame = sourceWindow.frame
        let fallbackDrop = onFallbackDropDetach
        let notifyDragging = onDragStateChanged
        let notifyPullOffset = onPullOffsetChanged

        var didStartFallbackDrag = false
        var releasePoint: CGPoint?

        defer {
            if let handoff {
                handoff.onFinishDrag(releasePoint)
                NSCursor.pop()
            } else if didStartFallbackDrag {
                notifyPullOffset?(0)
                notifyDragging?(false)
                if let point = releasePoint, hypot(point.x - startMouse.x, point.y - startMouse.y) >= 32 {
                    fallbackDrop?(point)
                }
            }
        }

        while let nextEvent = tracking.nextEvent(while: isCurrent) {
            let currentMouse = nextEvent.paperScreenPoint(in: sourceWindow)
            if nextEvent.type == .leftMouseUp {
                releasePoint = currentMouse
                break
            }

            // `.leftMouseDragged`
            let dx = currentMouse.x - startMouse.x
            let dy = currentMouse.y - startMouse.y

            if handoff == nil {
                if !didStartFallbackDrag {
                    guard hypot(dx, dy) >= Self.detachDragThreshold else { continue }
                    notifyDragging?(true)

                    // Commit any active IME marked text before detaching so zero characters are lost.
                    if let textView = sourceWindow.firstResponder as? NSTextView, textView.hasMarkedText() {
                        textView.unmarkText()
                    }
                    sourceWindow.endEditing(for: nil)

                    let context = HeaderDetachDragContext(
                        startMouse: startMouse,
                        currentMouse: currentMouse,
                        headerTopY: headerTopY,
                        sourceWindowFrame: sourceWindowFrame
                    )
                    if let createdHandoff = beginDetach(context) {
                        handoff = createdHandoff
                        NSCursor.closedHand.push()
                    } else {
                        // In-flight optimistic draft awaiting its Apple Notes ID: show gentle pull resistance
                        // and complete detachment on release.
                        didStartFallbackDrag = true
                    }
                }

                if didStartFallbackDrag {
                    let clampedPull = min(24, max(-24, dx * 0.38))
                    notifyPullOffset?(clampedPull)
                }
            }

            if let activeHandoff = handoff {
                let targetOrigin = NSPoint(
                    x: round(currentMouse.x - activeHandoff.grabOffset.x),
                    y: round(currentMouse.y - activeHandoff.grabOffset.y)
                )
                activeHandoff.window.setFrameOrigin(targetOrigin)
            }
        }
    }
}
