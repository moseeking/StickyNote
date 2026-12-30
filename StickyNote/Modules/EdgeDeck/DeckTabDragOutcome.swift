import AppKit
import CoreGraphics

/// Pure decision model resolving what happens when an edge-deck sticky tab drag finishes.
///
/// - Dropped on macOS Dock Trash (`operation.contains(.delete)`): deletes the note.
/// - Accepted by a text field, external drop target, or sibling deck tab (`!operation.isEmpty`):
///   leaves the note intact in the deck (text was written or tab was reordered).
/// - Dropped on an unresponsive spot outside the deck (`operation.isEmpty` and not cancelled):
///   tears the note out into a standalone floating window at `screenPoint`.
nonisolated enum DeckTabDragOutcome: Equatable, Sendable {
    case deleteNote
    case detachToFloating(CGPoint)
    case deliveredOrReordered
    case cancelled

    static func resolve(
        operation: NSDragOperation,
        screenPoint: CGPoint,
        sourceDeckFrame: CGRect,
        wasCancelledByEscape: Bool
    ) -> DeckTabDragOutcome {
        if operation.contains(.delete) {
            return .deleteNote
        }
        if !operation.isEmpty {
            return .deliveredOrReordered
        }
        if wasCancelledByEscape {
            return .cancelled
        }
        if sourceDeckFrame.insetBy(dx: -12, dy: -12).contains(screenPoint) {
            return .cancelled
        }
        return .detachToFloating(screenPoint)
    }
}
