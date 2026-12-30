import AppKit

/// Live handoff payload returned when dragging the EdgeDeck note header spawns a floating window mid-drag.
@MainActor
struct HeaderDetachDragHandoff {
    let window: NSWindow
    let grabOffset: CGPoint
    let onFinishDrag: @MainActor (CGPoint?) -> Void
}
