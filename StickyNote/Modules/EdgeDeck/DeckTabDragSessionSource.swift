import AppKit
import UniformTypeIdentifiers

/// Private JSON payload for drops onto another tab, separate from the exported plain text.
nonisolated struct DeckTabTransferItem: Codable, Sendable {
    static let contentType = UTType(exportedAs: "com.stickynote.deck-tab-id")
    let noteID: NoteID
}

/// Self-retaining `NSDraggingSource` and lazy `NSPasteboardItemDataProvider` for edge-deck tab drags.
///
/// Retaining itself across the active AppKit drag loop guarantees drop completion callbacks
/// (editor text paste, Dock Trash deletion, or detach-to-floating) always execute cleanly even if
/// SwiftUI rebuilds or unmounts the originating `DeckTabView` mid-drag.
@MainActor
final class DeckTabDragSessionSource: NSObject, NSDraggingSource, NSPasteboardItemDataProvider {
    static let deckTabPasteboardType = NSPasteboard.PasteboardType(DeckTabTransferItem.contentType.identifier)

    private static var activeSessions: [ObjectIdentifier: DeckTabDragSessionSource] = [:]

    private let noteID: NoteID
    private let isLocked: Bool
    private let resolveSourceDeckFrame: () -> CGRect
    private let resolvePlainText: () -> String?
    private let onDragStateChanged: (Bool) -> Void
    private let onDetachToFloating: (CGPoint) -> Void
    private let onDeleteNote: () -> Void
    private var didRegisterRetain = false

    init(
        noteID: NoteID,
        isLocked: Bool,
        resolveSourceDeckFrame: @escaping () -> CGRect,
        resolvePlainText: @escaping () -> String?,
        onDragStateChanged: @escaping (Bool) -> Void,
        onDetachToFloating: @escaping (CGPoint) -> Void,
        onDeleteNote: @escaping () -> Void
    ) {
        self.noteID = noteID
        self.isLocked = isLocked
        self.resolveSourceDeckFrame = resolveSourceDeckFrame
        self.resolvePlainText = resolvePlainText
        self.onDragStateChanged = onDragStateChanged
        self.onDetachToFloating = onDetachToFloating
        self.onDeleteNote = onDeleteNote
        super.init()
    }

    /// Creates the pasteboard item advertising internal tab reorder data and (for unlocked notes)
    /// lazy plain-text content so editors receive the full note body without blocking `mouseDown`.
    func makePasteboardItem() -> NSPasteboardItem {
        let item = NSPasteboardItem()
        var types: [NSPasteboard.PasteboardType] = [Self.deckTabPasteboardType]
        if !isLocked {
            types.append(.string)
        }
        item.setDataProvider(self, forTypes: types)
        return item
    }

    /// Retains this session coordinator until AppKit delivers `draggingSession(_:endedAt:operation:)`.
    func retainForActiveSession() {
        guard !didRegisterRetain else { return }
        didRegisterRetain = true
        Self.activeSessions[ObjectIdentifier(self)] = self
    }

    // MARK: - NSPasteboardItemDataProvider

    func pasteboard(
        _ pasteboard: NSPasteboard?,
        item: NSPasteboardItem,
        provideDataForType type: NSPasteboard.PasteboardType
    ) {
        if type == Self.deckTabPasteboardType {
            if let encoded = try? JSONEncoder().encode(DeckTabTransferItem(noteID: noteID)) {
                item.setData(encoded, forType: Self.deckTabPasteboardType)
            }
            return
        }

        // AppKit can ask during tracking or only at drop. Refuse an unavailable
        // representation instead of inserting a truncated or empty substitute.
        if type == .string, !isLocked, let text = resolvePlainText() {
            item.setString(text, forType: .string)
        }
    }

    // MARK: - NSDraggingSource

    func draggingSession(
        _ session: NSDraggingSession,
        sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        switch context {
        case .withinApplication:
            return [.move, .copy]
        case .outsideApplication:
            // Advertise `.copy` for external text editors and `.delete` for the macOS Dock Trash icon.
            return [.copy, .generic, .delete]
        @unknown default:
            return [.copy, .delete]
        }
    }

    func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
        onDragStateChanged(true)
    }

    func draggingSession(
        _ session: NSDraggingSession,
        endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        defer {
            onDragStateChanged(false)
            if didRegisterRetain {
                didRegisterRetain = false
                Self.activeSessions.removeValue(forKey: ObjectIdentifier(self))
            }
        }

        let cancelledByEscape = NSApp.currentEvent?.type == .keyDown && NSApp.currentEvent?.keyCode == 53
        // `endedAt:` reports the drag image origin; use `NSEvent.mouseLocation` for the exact cursor release point.
        let cursorDropPoint = NSEvent.mouseLocation
        let outcome = DeckTabDragOutcome.resolve(
            operation: operation,
            screenPoint: cursorDropPoint,
            sourceDeckFrame: resolveSourceDeckFrame(),
            wasCancelledByEscape: cancelledByEscape
        )

        switch outcome {
        case .deleteNote:
            onDeleteNote()
        case .detachToFloating(let dropPoint):
            onDetachToFloating(dropPoint)
        case .deliveredOrReordered, .cancelled:
            break
        }
    }
}
