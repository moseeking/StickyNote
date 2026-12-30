import Foundation

/// Three-state lifecycle of the screen-edge sticky note deck.
nonisolated enum DeckPhase: Equatable, Sendable {
    /// Collapsed into a slim edge pill (or invisible wake strip when `DeckRestStyle.hidden`).
    case rest
    /// Fanned out into shingled vertical note tabs along the screen edge.
    case fanned
    /// Expanded to edit a specific note directly at the screen edge.
    case expanded(NoteID)

    var isRest: Bool {
        if case .rest = self { return true }
        return false
    }

    var isFanned: Bool {
        if case .fanned = self { return true }
        return false
    }

    var expandedNoteID: NoteID? {
        if case .expanded(let noteID) = self {
            return noteID
        }
        return nil
    }
}
