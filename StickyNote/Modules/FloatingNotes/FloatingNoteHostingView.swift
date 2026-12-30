import AppKit
import SwiftUI

/// `NSHostingView` subclass for floating sticky notes ensuring the very first click interacts immediately.
@MainActor
final class FloatingNoteHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}

/// WindowServer can treat the clear backing beneath composited SwiftUI layers
/// as a hole before AppKit even sees mouseDown. Paint only the paper footprint
/// in the window's backing store, keeping its outer shadow click-through.
@MainActor
final class FloatingPaperBackingView: NSView {
    private var resize: FloatingPaperResize?
    private var resizeWatchdog: Timer?
    var isLeftMouseButtonDown: () -> Bool = { NSEvent.pressedMouseButtons & 1 != 0 }
    private var restoreCaret: (() -> Void)?
    var isResizingPaper: Bool { resize != nil }
    var onResizeEnded: (() -> Void)?

    init(frame: NSRect, hostingView: NSView) {
        super.init(frame: frame)
        hostingView.frame = bounds
        hostingView.autoresizingMask = [.width, .height]
        addSubview(hostingView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func position(at point: CGPoint) -> FloatingPaperResize.Position? {
        let inset = FloatingPaperResize.corner + 1
        guard !FloatingWindowGeometry.paperRect(in: bounds).insetBy(dx: inset, dy: inset).contains(point) else { return nil }
        return FloatingPaperResize.regions(in: bounds).first { $0.1.contains(point) }?.0
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        if !isHidden, position(at: convert(point, from: superview)) != nil { return self }
        return super.hitTest(point)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func resetCursorRects() {
        super.resetCursorRects()
        for (edge, rect) in FloatingPaperResize.regions(in: bounds) {
            addCursorRect(rect, cursor: .frameResize(position: edge, directions: .all))
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window { finishResize() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func mouseDown(with event: NSEvent) {
        finishResize()
        guard let window else { super.mouseDown(with: event); return }
        let point = event.paperScreenPoint(in: window)
        guard let edge = position(at: convert(window.convertPoint(fromScreen: point), from: nil)) else {
            super.mouseDown(with: event)
            return
        }
        (window as? FloatingNotePanel)?.arrival?.finish()
        restoreCaret = (window.firstResponder as? RichNoteNSTextView)?.caretRestorationForResize()
        resize = FloatingPaperResize(position: edge, origin: point, initialFrame: window.frame,
                                     visibleFrames: NSScreen.screens.map(\.visibleFrame))
        // A Space change can swallow mouseUp. Persist the last actual drag frame once.
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            MainActor.assumeIsolated {
                if !self.isLeftMouseButtonDown(), !MouseDragTracking.hasQueuedRelease(in: self.window) {
                    self.finishResize()
                }
            }
        }
        resizeWatchdog = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, let resize else { super.mouseDragged(with: event); return }
        let frame = resize.frame(at: event.paperScreenPoint(in: window))
        if frame != window.frame { window.setFrame(frame, display: true) }
    }

    override func mouseUp(with event: NSEvent) {
        guard resize != nil else { super.mouseUp(with: event); return }
        mouseDragged(with: event)
        finishResize()
    }

    private func finishResize() {
        guard let resize else { return }
        resizeWatchdog?.invalidate()
        resizeWatchdog = nil
        if let window {
            let settled = FloatingWindowGeometry.settleResize(window.frame, in: resize.visibleFrames)
            if settled.origin != window.frame.origin { window.setFrameOrigin(settled.origin) }
        }
        self.resize = nil
        if let restoreCaret, bounds.width != resize.initialFrame.width {
            layoutSubtreeIfNeeded()
            restoreCaret()
        }
        restoreCaret = nil
        window?.invalidateCursorRects(for: self)
        onResizeEnded?()
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = FloatingWindowGeometry.paperRect(in: bounds)
        let margin = FloatingPaperResize.outside
        let radius = FloatingWindowGeometry.paperRadius + margin
        NSColor.black.withAlphaComponent(0.02).setFill()
        NSBezierPath(roundedRect: rect.insetBy(dx: -margin, dy: -margin), xRadius: radius, yRadius: radius).fill()
    }
}

extension NSEvent {
    // A queued drag can still reference the window's previous origin.
    // Use the pointer position captured by WindowServer for that event.
    @MainActor func paperScreenPoint(in window: NSWindow) -> NSPoint {
        cgEvent?.unflippedLocation ?? window.convertPoint(toScreen: locationInWindow)
    }
}
