import AppKit
import SwiftUI

/// `NSHostingView` subclass preserving first-click pass-through and flicker-free edge-hover tracking
/// across synchronous `DeckPanel` frame updates.
@MainActor
final class DeckHostingView<Content: View>: NSHostingView<Content> {
    var onPointerHoverChanged: ((Bool) -> Void)?
    /// Set by `DeckController` during synchronous `CATransaction` panel resizes so rebuilt tracking areas
    /// never emit transient false `mouseExited` / `mouseEntered` bounces.
    var isSuppressingTrackingUpdates = false {
        didSet {
            if oldValue && !isSuppressingTrackingUpdates {
                scheduleHoverReconciliation()
            }
        }
    }

    private var hoverTrackingArea: NSTrackingArea?
    weak var pointerState: DeckStateMachine?
    private var deliveredEnter = false
    private var hoverReconciliationPending = false

    // Outside clicks can clear the machine without delivering an exit. Conversely,
    // never synthesize an exit for a hover this tracking area did not deliver.
    private var lastReportedHover: Bool {
        deliveredEnter && pointerState?.isPointerInside != false
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }

        let isPointerCurrentlyInside = computePointerInsideBounds()
        var options: NSTrackingArea.Options = [
            .mouseEnteredAndExited,
            .activeAlways,
            .inVisibleRect,
        ]
        if isPointerCurrentlyInside {
            options.insert(.assumeInside)
        }

        let area = NSTrackingArea(
            rect: bounds,
            options: options,
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area

        if lastReportedHover != isPointerCurrentlyInside {
            scheduleHoverReconciliation()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        reportHover(true)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        reportHover(false)
    }

    // A preview can retract from under a stationary pointer without an exit event.
    // Read the final bounds after layout, without resizing the panel recursively.
    func scheduleHoverReconciliation() {
        guard !isSuppressingTrackingUpdates, !hoverReconciliationPending else { return }
        hoverReconciliationPending = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            hoverReconciliationPending = false
            reportHover(computePointerInsideBounds())
        }
    }

    private func reportHover(_ inside: Bool) {
        guard !isSuppressingTrackingUpdates, lastReportedHover != inside else { return }
        deliveredEnter = inside
        onPointerHoverChanged?(inside)
    }

    private func computePointerInsideBounds() -> Bool {
        guard let window, window.isVisible else { return false }
        let locationInWindow = window.mouseLocationOutsideOfEventStream
        let locationInView = convert(locationInWindow, from: nil)
        return bounds.contains(locationInView)
    }
}
