import AppKit
import SwiftUI

/// Track only the control's own bounds, including when the panel is inactive.
/// SwiftUI can otherwise extend an unclipped NSView's visible rect over the full rail.
class DeckControlRegion: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        clipsToBounds = true
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { nil }

    override func mouseEntered(with event: NSEvent) {
        (window as? DeckPanel)?.hoveredControl = self
    }

    override func mouseExited(with event: NSEvent) {
        guard let panel = window as? DeckPanel, panel.hoveredControl === self else { return }
        panel.hoveredControl = nil
    }

    func setHovered(_ inside: Bool) {}
}

/// The menu keeps its native button and first click even with no visible label.
struct DeckMenuHover: NSViewRepresentable {
    let changed: (Bool) -> Void

    func makeNSView(context: Context) -> Region { Region(frame: .zero) }
    func updateNSView(_ view: Region, context: Context) { view.changed = changed }

    final class Region: DeckControlRegion {
        var changed: ((Bool) -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func setHovered(_ inside: Bool) { changed?(inside) }
    }
}

/// Separate from the paper tabs so moving the stack never initiates a note drag.
struct DeckPositionHandle: NSViewRepresentable {
    let edge: DeckEdge
    let scale: CGFloat
    let onMove: (CGPoint, CGSize, CGRect, Bool) -> Void
    let onCenter: () -> Void
    let onDragging: (Bool) -> Void

    func makeNSView(context: Context) -> Grip {
        Grip(frame: .zero)
    }

    func updateNSView(_ view: Grip, context: Context) {
        view.edge = edge
        view.scale = scale
        view.onMove = onMove
        view.onCenter = onCenter
        view.onDragging = onDragging
    }

    final class Grip: DeckControlRegion {
        var workspaceNotifications = NSWorkspace.shared.notificationCenter

        private var isButtonPressed: Bool {
            (window as? DeckPanel)?.isGripButtonPressed() ?? (NSEvent.pressedMouseButtons & 1 != 0)
        }

        // Keep the native drag target visible to AppKit even when its ink is hidden.
        private let ink = Ink()
        var edge: DeckEdge = .right { didSet { if edge != oldValue { ink.needsDisplay = true } } }
        var scale: CGFloat = 1 { didSet { if scale != oldValue { ink.needsDisplay = true } } }
        var onMove: ((CGPoint, CGSize, CGRect, Bool) -> Void)?
        var onCenter: (() -> Void)?
        var onDragging: ((Bool) -> Void)?
        private var grab: CGSize?
        private var visibleFrame: CGRect = .zero
        private var lastDragPoint: CGPoint?
        private var dragSession = 0
        private var dragMonitors: [Any] = []
        private var dragWatchdogTimer: Timer?
        private var dragObservers: [(NotificationCenter, NSObjectProtocol)] = []

        isolated deinit {
            removeDragMonitors()
        }

        override init(frame: NSRect) {
            super.init(frame: frame)
            ink.frame = bounds
            ink.autoresizingMask = [.width, .height]
            ink.alphaValue = 0
            addSubview(ink)
        }

        required init?(coder: NSCoder) { nil }

        private func reveal(_ visible: Bool) {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.12
                ink.animator().alphaValue = visible ? 1 : 0
            }
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func setHovered(_ inside: Bool) {
            reveal(inside)
            guard inside else {
                if grab == nil { (window as? DeckPanel)?.gripArt = nil }
                return
            }
            guard let panel = window as? DeckPanel, panel.onInterruptTransfer == nil,
                  !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
            let art = TransferArt()
            panel.gripArt = art
            art.warm(in: panel, edge: edge)
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow !== window {
                finishDrag(cancelled: true)
            }
            (window as? DeckPanel)?.gripArt = nil
            super.viewWillMove(toWindow: newWindow)
        }

        override func resetCursorRects() {
            super.resetCursorRects()
            addCursorRect(bounds, cursor: .openHand)
        }

        override func mouseDown(with event: NSEvent) {
            guard let window, let screen = window.screen else { return }
            finishDrag(cancelled: true)
            if event.clickCount == 2 {
                onCenter?()
                return
            }
            let point = pointer(event)
            visibleFrame = screen.visibleFrame
            let local = convert(event.locationInWindow, from: nil)
            grab = CGSize(width: edge == .bottom ? point.x - window.frame.minX : local.x,
                          height: edge == .bottom ? 0 : window.frame.maxY - point.y)
            lastDragPoint = nil
            installDragMonitors()
            onDragging?(true)
            NSCursor.closedHand.set()
            ink.needsDisplay = true
        }

        override func mouseDragged(with event: NSEvent) {
            guard let grab else { return }
            let point = pointer(event)
            lastDragPoint = point
            onMove?(point, grab, visibleFrame, false)
        }

        override func mouseUp(with event: NSEvent) {
            finishDrag(at: pointer(event))
        }

        private func finishDrag(at point: CGPoint? = nil, cancelled: Bool = false) {
            guard let activeGrab = grab else { return }
            // A swallowed mouseUp has no reliable release coordinate. Never jump to a
            // later pointer position in another Space or after a delayed event.
            let destination = lastDragPoint.map { point ?? $0 }
            grab = nil
            lastDragPoint = nil
            removeDragMonitors()
            // Commit the drag state before the destination's synchronous layout.
            // Clearing it afterwards updates every mounted tab a second time.
            onDragging?(false)
            // A click must not round a saved slider position to a screen pixel.
            if cancelled {
                (window as? DeckPanel)?.onCancelTransfer?()
            } else if let destination, visibleFrame.width > 0, visibleFrame.height > 0 {
                onMove?(destination, activeGrab, visibleFrame, true)
            }
            let panel = window as? DeckPanel
            panel?.reconcileControlHover()
            panel?.gripArt = nil
            restoreCursor()
            ink.needsDisplay = true
        }

        private func installDragMonitors() {
            dragSession &+= 1
            let session = dragSession
            if let panel = window as? DeckPanel {
                panel.activeDragCanceller = { [weak self] in
                    guard self?.dragSession == session else { return }
                    self?.finishDrag(cancelled: true)
                }
                panel.activeDragFinisher = { [weak self] in
                    guard self?.dragSession == session else { return }
                    self?.finishDrag()
                }
            }
            // Catch releases and Escape even when StickyNote is non-activating (Hot Corners, Spaces, other apps).
            if let globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp, .keyDown], handler: { [weak self] event in
                let isEscape = event.type == .keyDown && event.keyCode == 53
                let isLeftUp = event.type == .leftMouseUp
                guard isEscape || isLeftUp else { return }
                let release = isLeftUp ? event.cgEvent?.unflippedLocation : nil
                Task { @MainActor [weak self] in
                    guard self?.dragSession == session else { return }
                    if isEscape {
                        self?.finishDrag(cancelled: true)
                    } else {
                        self?.finishDrag(at: release)
                    }
                }
            }) {
                dragMonitors.append(globalMonitor)
            }
            if let local = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseUp], handler: { [weak self] event in
                guard let self, self.grab != nil else { return event }
                if event.type == .keyDown, event.keyCode == 53 {
                    self.finishDrag(cancelled: true)
                    return nil
                }
                if event.type == .leftMouseUp {
                    let releasePoint = self.pointer(event)
                    if event.window !== self.window {
                        self.finishDrag(at: releasePoint)
                    } else {
                        // Let `Grip.mouseUp` handle normal releases synchronously; if AppKit
                        // routes the event to another subview on the panel, finish on the next turn.
                        Task { @MainActor [weak self] in
                            guard self?.dragSession == session else { return }
                            self?.finishDrag(at: releasePoint)
                        }
                    }
                }
                return event
            }) {
                dragMonitors.append(local)
            }
            // Fallback when macOS completely swallows `.leftMouseUp` (e.g. Hot Corners, Mission Control,
            // Spaces transitions, Lock Screen, or apps without Input Monitoring permission).
            let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] timer in
                guard let self else { timer.invalidate(); return }
                MainActor.assumeIsolated {
                    if self.dragSession == session { self.checkDragWatchdog() }
                }
            }
            // An already released button means down/drag may still be queued.
            // Give AppKit a chance to deliver the matching up, but always arm recovery.
            if !isButtonPressed {
                timer.fireDate = Date(timeIntervalSinceNow: 0.35)
            }
            dragWatchdogTimer = timer
            RunLoop.main.add(timer, forMode: .common)
            let interruptions: [(NotificationCenter, Notification.Name)] = [
                (workspaceNotifications, NSWorkspace.activeSpaceDidChangeNotification),
                (workspaceNotifications, NSWorkspace.willSleepNotification),
                (workspaceNotifications, NSWorkspace.sessionDidResignActiveNotification),
                (.default, NSApplication.didChangeScreenParametersNotification)
            ]
            for (center, name) in interruptions {
                let observer = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard self?.dragSession == session else { return }
                        self?.finishDrag(cancelled: true)
                    }
                }
                dragObservers.append((center, observer))
            }
        }

        private func checkDragWatchdog() {
            guard grab != nil else {
                dragWatchdogTimer?.invalidate()
                dragWatchdogTimer = nil
                return
            }
            if (window as? DeckPanel)?.gripReleaseMissing ?? !isButtonPressed {
                finishDrag()
            }
        }

        private func removeDragMonitors() {
            guard let dragWatchdogTimer else { return }
            dragWatchdogTimer.invalidate()
            self.dragWatchdogTimer = nil
            for monitor in dragMonitors {
                NSEvent.removeMonitor(monitor)
            }
            dragMonitors.removeAll()
            for (center, observer) in dragObservers {
                center.removeObserver(observer)
            }
            dragObservers.removeAll()
            if let panel = window as? DeckPanel {
                panel.activeDragCanceller = nil
                panel.activeDragFinisher = nil
            }
        }

        private func restoreCursor() {
            if let window {
                let local = convert(window.mouseLocationOutsideOfEventStream, from: nil)
                if bounds.contains(local) {
                    NSCursor.openHand.set()
                    return
                }
            }
            NSCursor.arrow.set()
        }

        // Window-local coordinates can lag behind a moving panel.
        private func pointer(_ event: NSEvent) -> CGPoint {
            event.cgEvent?.unflippedLocation ?? NSEvent.mouseLocation
        }

        private final class Ink: NSView {
            override func hitTest(_ point: NSPoint) -> NSView? { nil }

            override func draw(_ dirtyRect: NSRect) {
                (superview as? Grip)?.drawHandle()
            }
        }

        private func drawHandle() {
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            let controls = DeckGeometry.Controls(scale: scale, bottom: edge == .bottom)
            let depth = controls.depth
            let unit = controls.unit
            let turn = NSAffineTransform()
            if edge == .bottom {
                turn.translateX(by: bounds.midX + 3 * unit, yBy: depth)
                turn.rotate(byDegrees: 90)
            } else {
                turn.translateX(by: edge == .left ? depth : bounds.width - depth, yBy: bounds.midY)
            }
            turn.scale(by: unit)
            turn.concat()
            let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let size = DeckGeometry.Controls.capsule
            let rect = NSRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height)
            let pill = NSBezierPath(roundedRect: rect, xRadius: size.height / 2, yRadius: size.height / 2)
            NSColor(white: dark ? 0.16 : 0.97, alpha: grab == nil ? 0.78 : 0.94).setFill()
            pill.fill()
            NSColor(white: dark ? 0.92 : 0.18, alpha: 0.74).setFill()
            for x in -1...1 {
                for y in [-2, 2] {
                    let dot = NSRect(x: x * 5 - 1, y: y - 1, width: 2, height: 2)
                    NSBezierPath(ovalIn: dot).fill()
                }
            }
        }
    }
}
