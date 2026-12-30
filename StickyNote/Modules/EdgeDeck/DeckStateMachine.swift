import Foundation
import Observation

/// Pure, testable state machine driving the EdgeDeck's `rest` ↔ `fanned` ↔ `expanded(NoteID)` transitions.
///
/// Kept completely outside SwiftUI views so timers, pin guards, and IME/drag protections are deterministic
/// and directly unit-testable using `Task.sleep(for:)`.
@MainActor
@Observable
final class DeckStateMachine {
    private(set) var phase: DeckPhase
    private(set) var isPointerInside: Bool = false
    private(set) var isComposingText: Bool = false
    private(set) var isDragging: Bool = false
    private var isMenuTracking = false
    enum EditorPopover { case history, conflict, readOnly }
    private var editorPopover: (noteID: NoteID, kind: EditorPopover)?
    var isContextMenuOpen: Bool { isMenuTracking || editorPopover != nil }
    private(set) var restStyle: DeckRestStyle

    /// Optional hook queried before auto-collapsing an expanded note (pinned notes never auto-collapse).
    @ObservationIgnored
    var isNotePinned: ((NoteID) -> Bool)?

    @ObservationIgnored
    private let fanCollapseDelay: Duration
    private(set) var isTransferring = false
    @ObservationIgnored
    private var fanWasHovered = false
    @ObservationIgnored
    private let expandedIdleDelay: Duration
    @ObservationIgnored
    private var collapseTask: Task<Void, Never>?
    @ObservationIgnored private var receivingPaper = false
    @ObservationIgnored private var deferredCollapse: DeckPhase?

    /// Keep the destination mounted until the final returning sheet lands.
    /// Do not restart the full idle timer if it expired during the flight.
    func setReceivingPaper(_ receiving: Bool) {
        receivingPaper = receiving
        if !receiving, let expected = deferredCollapse {
            deferredCollapse = nil
            performAutoCollapseIfAllowed(expectedPhase: expected)
        }
    }

    init(
        restStyle: DeckRestStyle = .pill,
        fanCollapseDelay: Duration = .seconds(4),
        expandedIdleDelay: Duration = .seconds(60),
        isNotePinned: ((NoteID) -> Bool)? = nil
    ) {
        self.restStyle = restStyle
        self.phase = restStyle == .alwaysOpen ? .fanned : .rest
        self.fanCollapseDelay = fanCollapseDelay
        self.expandedIdleDelay = expandedIdleDelay
        self.isNotePinned = isNotePinned
    }

    /// Updates resting behaviour when the user changes `AppSettings.deckRestStyle`.
    func setRestStyle(_ newStyle: DeckRestStyle) {
        guard restStyle != newStyle else { return }
        restStyle = newStyle

        switch (newStyle, phase) {
        case (.alwaysOpen, .rest):
            cancelCollapseTimer()
            phase = .fanned
        case (.alwaysOpen, .fanned):
            cancelCollapseTimer()
        case (_, .fanned) where !isPointerInside && !isDragging && !isContextMenuOpen:
            // A settings change is explicit, unlike simply leaving the hover zone.
            collapseToRest()
        case (_, .fanned):
            if !isPointerInside {
                scheduleCollapseIfNeeded()
            }
        default:
            break
        }
    }

    /// Called when the mouse enters the deck's edge wake zone or panel.
    func pointerEnteredDeck() {
        isPointerInside = true
        cancelCollapseTimer()

        if phase == .rest {
            phase = .fanned
        }
        fanWasHovered = phase == .fanned
    }

    /// Called when the mouse leaves the deck panel.
    func pointerExitedDeck() {
        guard isPointerInside else { return }
        isPointerInside = false
        scheduleCollapseIfNeeded()
    }

    /// Opens a specific note inside the expanded deck editor.
    func openNote(_ noteID: NoteID) {
        cancelCollapseTimer()
        editorPopover = nil
        isDragging = false
        isComposingText = false
        phase = .expanded(noteID)
        if !isPointerInside {
            scheduleCollapseIfNeeded()
        }
    }

    /// Seamlessly swaps an optimistic draft ID to its confirmed Apple Notes ID while staying expanded
    /// without resetting composition state, drag guards, or idle timers.
    func replaceExpandedNoteID(from oldID: NoteID, to newID: NoteID) {
        guard case .expanded(let currentID) = phase, currentID == oldID else { return }
        phase = .expanded(newID)
        if editorPopover?.noteID == oldID {
            editorPopover = nil
            scheduleCollapseIfNeeded()
        }
    }

    /// Resets the expanded idle timer while the user types or interacts inside the editor.
    func recordEditorActivity() {
        guard case .expanded = phase else { return }
        cancelCollapseTimer()
        if !isPointerInside {
            scheduleCollapseIfNeeded()
        }
    }

    /// Collapses an expanded note back to the fanned tab stack.
    func collapseToFan() {
        cancelCollapseTimer()
        editorPopover = nil
        fanWasHovered = false
        isComposingText = false
        isDragging = false
        phase = .fanned
        if !isPointerInside {
            scheduleCollapseIfNeeded()
        }
    }

    /// Collapses the deck completely to its resting state (`.fanned` when `restStyle == .alwaysOpen`).
    func collapseToRest() {
        cancelCollapseTimer()
        editorPopover = nil
        isComposingText = false
        isDragging = false
        phase = restStyle == .alwaysOpen ? .fanned : .rest
    }

    /// Wakes the deck from `.rest` to `.fanned` (e.g., via button click or accessibility action)
    /// without falsely marking `isPointerInside = true`.
    func wakeFromRest() {
        guard phase == .rest else { return }
        cancelCollapseTimer()
        fanWasHovered = false
        phase = .fanned
        if !isPointerInside {
            scheduleCollapseIfNeeded()
        }
    }

    /// Re-evaluates auto-collapse timers when the currently expanded note's pin state changes.
    func reconcilePinState() {
        guard case .expanded(let noteID) = phase else { return }
        if isNotePinned?(noteID) == true {
            cancelCollapseTimer()
        } else if !isPointerInside {
            scheduleCollapseIfNeeded()
        }
    }

    /// Handles clicks outside the deck panel while expanded (pinned notes remain open).
    func clickedOutsideDeck() {
        isPointerInside = false
        switch phase {
        case .rest:
            break
        case .fanned:
            guard !isContextMenuOpen, !isDragging else { return }
            if receivingPaper {
                deferredCollapse = phase
                return
            }
            collapseToRest()
        case .expanded(let noteID):
            guard !isComposingText, !isDragging, !isContextMenuOpen else { return }
            if isNotePinned?(noteID) == true {
                return
            }
            collapseToRest()
        }
    }

    /// Guards auto-collapse while CJK input method (IME) or Emoji picker composition is active.
    func setComposingText(_ composing: Bool) {
        isComposingText = composing
        if composing {
            cancelCollapseTimer()
        } else {
            scheduleCollapseIfNeeded()
        }
    }

    /// Guards auto-collapse while the user drags tabs to reorder or detaches a note to float.
    func setDragging(_ dragging: Bool) {
        isDragging = dragging
        if dragging {
            cancelCollapseTimer()
        } else {
            scheduleCollapseIfNeeded()
        }
    }

    /// The grip releases the mouse before the last slip reaches the rail.
    func setTransferring(_ active: Bool) {
        isTransferring = active
        if active {
            cancelCollapseTimer()
        } else {
            scheduleCollapseIfNeeded()
        }
    }

    /// Guards auto-collapse while a right-click context menu is open.
    func setContextMenuOpen(_ open: Bool) {
        isMenuTracking = open
        if open {
            cancelCollapseTimer()
        } else {
            scheduleCollapseIfNeeded()
        }
    }

    // Reading history or reviewing a conflict can outlast the idle timer. Keep this
    // independent of NSMenu tracking inside the search field.
    func setPresented(_ kind: EditorPopover, _ presented: Bool, for noteID: NoteID) {
        if presented {
            guard phase == .expanded(noteID) else { return }
            editorPopover = (noteID, kind)
            cancelCollapseTimer()
        } else if editorPopover?.noteID == noteID, editorPopover?.kind == kind {
            editorPopover = nil
            scheduleCollapseIfNeeded()
        }
    }

    /// Responds when the currently expanded note is deleted, archived, or detached into a floating window.
    func noteWasRemoved(_ noteID: NoteID) {
        guard phase == .expanded(noteID) else { return }
        if isPointerInside || restStyle == .alwaysOpen {
            collapseToFan()
        } else {
            collapseToRest()
        }
    }

    /// Cancels all running timers cleanly during teardown.
    func invalidateTimers() {
        cancelCollapseTimer()
    }

    // MARK: - Private Timer Logic

    private var canAutoCollapse: Bool {
        !isPointerInside && !isComposingText && !isDragging && !isTransferring && !isContextMenuOpen
    }

    private func scheduleCollapseIfNeeded() {
        cancelCollapseTimer()
        guard canAutoCollapse else { return }

        let expectedPhase = phase
        let delay: Duration
        switch expectedPhase {
        case .rest:
            return
        case .fanned:
            guard restStyle != .alwaysOpen else { return }
            // Give keyboard activation and the editor's return flight their full grace period.
            delay = restStyle == .pill && fanWasHovered
                ? min(fanCollapseDelay, .milliseconds(350))
                : fanCollapseDelay
        case .expanded(let noteID):
            guard isNotePinned?(noteID) != true else { return }
            delay = expandedIdleDelay
        }

        collapseTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.performAutoCollapseIfAllowed(expectedPhase: expectedPhase)
        }
    }

    private func performAutoCollapseIfAllowed(expectedPhase: DeckPhase) {
        guard phase == expectedPhase, canAutoCollapse else { return }
        if receivingPaper {
            deferredCollapse = expectedPhase
            return
        }
        switch expectedPhase {
        case .rest:
            break
        case .fanned:
            if restStyle != .alwaysOpen {
                phase = .rest
            }
        case .expanded(let noteID):
            if isNotePinned?(noteID) == true {
                return
            }
            phase = restStyle == .alwaysOpen ? .fanned : .rest
        }
    }

    private func cancelCollapseTimer() {
        deferredCollapse = nil
        collapseTask?.cancel()
        collapseTask = nil
    }
}
