import AppKit

/// Borderless, non-activating `NSPanel` docked to the screen edge.
///
/// Accepts keyboard focus (`canBecomeKey = true`) when the user clicks to edit a note without
/// stealing application activation or disturbing full-screen spaces.
@MainActor
final class DeckPanel: NSPanel, NotePinShortcutTarget {
    // Menu tracking and panel relocation can consume an exit event.
    weak var hoveredControl: DeckControlRegion? {
        didSet {
            guard oldValue !== hoveredControl else { return }
            oldValue?.setHovered(false)
            hoveredControl?.setHovered(true)
        }
    }

    var recheckPointer: (() -> Void)?
    var isGripButtonPressed: () -> Bool = { NSEvent.pressedMouseButtons & 1 != 0 }
    // Both drag timers can fire between physical release and event delivery.
    var gripReleaseMissing: Bool { !isGripButtonPressed() && !MouseDragTracking.hasQueuedRelease(in: self) }
    weak var stateMachine: DeckStateMachine?
    private(set) var trackingGeneration = 0

    func invalidateTracking() {
        trackingGeneration &+= 1
        activeDragCanceller?()
    }

    func reconcileControlHover() {
        recheckPointer?()
        guard let control = hoveredControl else { return }
        if control.window !== self || !control.visibleRect.contains(control.convert(mouseLocationOutsideOfEventStream, from: nil)) {
            hoveredControl = nil
        }
    }

    var gripArt: TransferArt?
    var onInterruptTransfer: (() -> Void)?
    var onCancelTransfer: (() -> Void)?
    var activeDragCanceller: (() -> Void)?
    var activeDragFinisher: (() -> Void)?
    var onRequestCloseExpanded: (() -> Void)?
    var onTogglePin: (() -> Void)?
    var allowsKeyFocus: Bool = false
    var currentExpandedNoteID: NoteID?
    weak var tabFlight: NotePaperFlight?
    weak var shortcutSettings: AppSettings?

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        animationBehavior = .none
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovable = false
        isMovableByWindowBackground = false
        hidesOnDeactivate = false
        acceptsMouseMovedEvents = true
        ignoresMouseEvents = false
        isReleasedWhenClosed = false
        applyWindowLevel(showOverFullScreen: true)
    }

    override var canBecomeKey: Bool {
        allowsKeyFocus
    }

    override var canBecomeMain: Bool {
        false
    }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            // A fresh left click cannot legitimately occur while an earlier drag is still held;
            // recover immediately if macOS swallowed the prior mouseUp.
            activeDragCanceller?()
            onInterruptTransfer?()
        case .rightMouseDown, .scrollWheel:
            onInterruptTransfer?()
        default: break
        }
        // Keep the opening sheet alive for a click on the close button or
        // spine. The return animation needs its current presentation frame.
        if let tabFlight {
            switch event.type {
            case .leftMouseDown:
                if currentExpandedNoteID == nil || contentView?.hitTest(event.locationInWindow) is NSTextView {
                    tabFlight.finish()
                }
            case .keyDown:
                if !isCloseShortcut(event) { tabFlight.finish() }
            case .rightMouseDown, .scrollWheel: tabFlight.finish()
            default: break
            }
        }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard allowsKeyFocus else { return false }
        if handleEditorShortcut(event, noteID: currentExpandedNoteID, close: onRequestCloseExpanded)
            || super.performKeyEquivalent(with: event) { return true }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // Forward unhandled menu shortcuts even while StickyNote is non-activating (`NSApp.isActive == false`).
        return !flags.isDisjoint(with: [.command, .control, .option])
            && NSApp.mainMenu?.performKeyEquivalent(with: event) == true
    }

    /// Configures window level and Space behavior to optionally float above full-screen apps.
    func applyWindowLevel(showOverFullScreen: Bool) {
        let targetLevel: NSWindow.Level = showOverFullScreen ? .statusBar : .floating
        // Floating panels can join another app’s full-screen Space by default.
        // AppKit specifies fullScreenPrimary to opt out while keeping ordinary Spaces.
        let targetBehavior: NSWindow.CollectionBehavior = [
            .canJoinAllSpaces, .stationary, .ignoresCycle, showOverFullScreen ? .fullScreenAuxiliary : .fullScreenPrimary
        ]

        if level != targetLevel {
            tabFlight?.keepAboveDeck(level: targetLevel)
            level = targetLevel
        }
        if collectionBehavior != targetBehavior {
            collectionBehavior = targetBehavior
            tabFlight?.followFullScreenPolicy(of: self)
        }
    }
}
