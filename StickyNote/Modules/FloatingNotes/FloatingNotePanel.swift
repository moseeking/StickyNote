import AppKit

/// A detached editor participates in normal AppKit activation when clicked.
/// Only the edge deck uses a nonactivating panel.
@MainActor
final class FloatingNotePanel: NSWindow, NotePinShortcutTarget {
    let noteID: NoteID
    var onRequestClose: (() -> Void)?
    var onTogglePin: (() -> Void)?
    weak var shortcutSettings: AppSettings?
    weak var arrival: NotePaperFlight?
    var onPaperMove: ((CGPoint?) -> Void)?
    var onPaperDrop: ((CGPoint, CGRect) -> Bool)?

    init(noteID: NoteID, contentRect: NSRect) {
        self.noteID = noteID
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .resizable],
            backing: .buffered,
            defer: false
        )

        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        // HeaderDragNSView owns movement. Never let a background drag compete
        // with text selection or the header's mouseDown / dragged / up sequence.
        isMovableByWindowBackground = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        minSize = FloatingWindowGeometry.minimumSize
        applyPinState(isPinned: false, showOverFullScreen: false)
    }

    override var canBecomeKey: Bool {
        true
    }

    override var canBecomeMain: Bool {
        true
    }

    override func performClose(_ sender: Any?) {
        if let onRequestClose { onRequestClose() } else { super.performClose(sender) }
    }

    override func sendEvent(_ event: NSEvent) {
        // The text view accepts the first click even when the accessory app is
        // inactive. Acquire keyboard focus without changing the clicked control.
        if event.type == .leftMouseDown {
            if !NSApp.isActive { NSApp.activate() }
            if !isKeyWindow { makeKey() }
        }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        handleEditorShortcut(event, noteID: noteID, close: onRequestClose) || super.performKeyEquivalent(with: event)
    }

    /// A newly detached sheet comes to the front once. Only a pinned sheet
    /// stays above ordinary windows when another app takes focus.
    func applyPinState(isPinned: Bool, showOverFullScreen: Bool) {
        let pinnedLevel: NSWindow.Level = showOverFullScreen
            ? .statusBar : NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        let targetLevel: NSWindow.Level = isPinned ? pinnedLevel : .normal
        var targetBehavior: NSWindow.CollectionBehavior = isPinned
            ? [.canJoinAllSpaces]
            : [.managed, .participatesInCycle, .moveToActiveSpace]
        targetBehavior.insert(showOverFullScreen ? .fullScreenAuxiliary : .fullScreenPrimary)

        if level != targetLevel {
            level = targetLevel
            arrival?.restoreDepartureLevel()
        }
        if collectionBehavior != targetBehavior {
            collectionBehavior = targetBehavior
            arrival?.followFullScreenPolicy(of: self)
        }
    }
}
