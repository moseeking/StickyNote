#if DEBUG
import Foundation

/// In-memory metadata store used by unit tests and SwiftUI previews so disk state is never touched.
@MainActor
final class InMemoryMetadataStore: NoteMetadataStoreProtocol {
    private var storage: [NoteID: NoteUIState]

    init(initialStates: [NoteID: NoteUIState] = [:]) {
        self.storage = initialStates
    }

    func uiState(for id: NoteID) -> NoteUIState? {
        storage[id]
    }

    func save(_ state: NoteUIState, for id: NoteID) {
        storage[id] = state
    }

    func removeState(for id: NoteID) {
        storage.removeValue(forKey: id)
    }
}
#endif
