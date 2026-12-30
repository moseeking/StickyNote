import Foundation

/// Recheck a revocable grant at dispatch, after connection and worker waits.
typealias NoteAccessCheck = @MainActor @Sendable () throws -> Void
nonisolated struct NoteAccessChanged: Error {}

/// Abstraction over the external note storage backend (Apple Notes in production, in-memory mock in tests/previews).
nonisolated protocol NoteBackendProtocol: Sendable {
    /// Checks the current automation permission status without blocking the main thread.
    func checkPermission() async -> NotesPermissionState

    /// Establishes a foreground connection. A permission prompt requires an explicit user action.
    func prepareConnection(promptIfNeeded: Bool) async -> NotesPermissionState

    /// Lists all available folders across accounts so the user can choose workspace and archive targets.
    func fetchFolders() async throws -> [NoteFolder]

    /// Fetches lightweight note summaries with explicit scheduling priority (`isBackground: true` yields to interactive actions).
    func fetchNoteSummaries(in folderID: NoteFolderID, isBackground: Bool) async throws -> [NoteSummary]

    /// Lightweight membership & timestamp probe returning every note ID currently inside `folderID` and its modification date.
    func fetchFolderNoteStates(in folderID: NoteFolderID) async throws -> [NoteID: Date]

    /// Fetches the complete HTML body and attachment count for a single note on demand.
    func fetchNoteContent(id: NoteID, in folderID: NoteFolderID?) async throws -> NoteContent

    /// Fetches modification timestamps for multiple open notes in one batched backend round-trip.
    func fetchNoteModifiedDates(ids: [NoteID]) async throws -> [NoteID: Date]

    /// Include the canonical body returned by Notes so even the first edit has a baseline.
    func createNoteWithRevision(
        in folderID: NoteFolderID, title: String, htmlBody: String, validateAccess: NoteAccessCheck?
    ) async throws -> (summary: NoteSummary, htmlBody: String?, plainText: String?)

    /// Check the actual Notes HTML and timestamp immediately before writing.
    func updateNoteBody(
        id: NoteID, htmlBody: String, expectedModifiedAt: Date?, expectedHTMLBody: String?,
        expectedPlainText: String?, in folderID: NoteFolderID?, validateAccess: NoteAccessCheck?
    ) async throws -> NoteRevision

    /// The HTML includes the entire original document. Importers must verify
    /// the resulting text before replacing the original.
    func appendNoteBody(_ original: NoteContent, htmlBody: String, expectedText: String,
                        in folderID: NoteFolderID, validateAccess: NoteAccessCheck?) async throws -> NoteRevision

    /// Deletes a note (in Apple Notes, moves it to Recently Deleted for 30-day recovery).
    func deleteNote(
        id: NoteID, in folderID: NoteFolderID?, expectedModifiedAt: Date?, expectedHTMLBody: String?,
        expectedPlainText: String?, expectedLocked: Bool
    ) async throws

    /// Moves a note into another folder (used for archiving).
    func moveNote(id: NoteID, to folderID: NoteFolderID, from sourceFolderID: NoteFolderID?) async throws

    /// Reveals the note directly in the host Apple Notes application.
    func openInNotesApp(id: NoteID) async throws
}

nonisolated extension NoteBackendProtocol {
    /// The worker may stop while its caller is still active. Translate only the
    /// backend call, never a stale editor or access check after the reply.
    @MainActor
    func request<Value>(_ operation: (Self) async throws -> Value) async rethrows -> Value {
        do { return try await operation(self) }
        catch is CancellationError where !Task.isCancelled { throw NoteBackendError.interrupted }
    }

    func appendNoteBody(_ original: NoteContent, htmlBody: String, expectedText: String,
                        in folderID: NoteFolderID, validateAccess: NoteAccessCheck?) async throws -> NoteRevision {
        guard AppleNotesHTMLCodec.historyText(in: htmlBody).text.utf8.elementsEqual(expectedText.utf8) else {
            throw NoteBackendError.noteProtected(original.id)
        }
        return try await updateNoteBody(
            id: original.id, htmlBody: htmlBody, expectedModifiedAt: original.modifiedAt,
            expectedHTMLBody: original.htmlBody, expectedPlainText: original.plainText, in: folderID, validateAccess: validateAccess
        )
    }

    func prepareConnection(promptIfNeeded: Bool) async -> NotesPermissionState {
        await checkPermission()
    }
}

/// Apple Notes normalizes incoming HTML. Reuse the version it actually saved.
nonisolated struct NoteRevision: Equatable, Sendable {
    let modifiedAt: Date
    let htmlBody: String
    var plainText: String? = nil
}
