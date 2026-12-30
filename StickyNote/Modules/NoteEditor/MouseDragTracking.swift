import AppKit

/// AppKit may consume mouseUp during a Space change. A stationary press remains
/// valid for as long as the left button is held, without blocking on a lost event.
@MainActor
struct MouseDragTracking {
    var isPressed: () -> Bool = { NSEvent.pressedMouseButtons & 1 != 0 }
    private static let interval: TimeInterval = 0.08

    private static var queuedRelease: NSEvent? {
        let event = NSApp.nextEvent(matching: [.leftMouseDown, .leftMouseUp],
                                    until: .distantPast, inMode: .eventTracking, dequeue: false)
        return event?.type == .leftMouseUp ? event : nil
    }

    /// A timer can run after the hardware releases but before AppKit dispatches
    /// the corresponding event. Let the responder use its exact drop coordinate.
    static func hasQueuedRelease(in window: NSWindow?) -> Bool {
        guard let window, let event = queuedRelease else { return false }
        return event.window == nil || event.window === window
    }

    func nextEvent(while isCurrent: () -> Bool) -> NSEvent? {
        while isCurrent() {
            let event = NSApp.nextEvent(matching: [.leftMouseDragged, .leftMouseUp, .leftMouseDown, .keyDown],
                                        until: Date(timeIntervalSinceNow: Self.interval),
                                        inMode: .eventTracking, dequeue: true)
            guard let event else {
                if !isPressed() { return nil }
                continue
            }
            if event.type == .leftMouseDown {
                // The previous mouseUp was swallowed. Let AppKit start the next interaction.
                NSApp.postEvent(event, atStart: true)
                return nil
            }
            if event.type == .keyDown {
                guard event.keyCode != 53 else { return nil }
                // Deliver shortcuts once through AppKit. Reposting here would
                // pull the same key back into this tracking loop.
                NSApp.sendEvent(event)
                if !isPressed(), Self.queuedRelease == nil { return nil }
                // A command may close the panel or replace the tracked view.
                continue
            }
            return isCurrent() ? event : nil
        }
        return nil
    }
}
