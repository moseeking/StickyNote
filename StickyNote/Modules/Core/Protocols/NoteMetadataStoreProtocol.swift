import Foundation

/// Persists lightweight local UI metadata keyed by `NoteID` (colour, deck order, pin state, floating frame).
/// Never stores note body content.
@MainActor
protocol NoteMetadataStoreProtocol: AnyObject {
    func uiState(for id: NoteID) -> NoteUIState?
    func save(_ state: NoteUIState, for id: NoteID)
    func saveBatch(_ states: [NoteID: NoteUIState])
    func removeState(for id: NoteID)
}

extension NoteMetadataStoreProtocol {
    func saveBatch(_ states: [NoteID: NoteUIState]) {
        for (id, state) in states {
            save(state, for: id)
        }
    }
}
