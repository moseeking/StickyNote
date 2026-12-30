import Foundation

/// NDJSON request envelope sent over stdin to the persistent warm JXA worker process.
nonisolated struct WorkerRequestEnvelope<Payload: Encodable & Sendable>: Encodable, Sendable {
    let requestID = UUID().uuidString
    let op: String
    let payload: Payload
}

/// Empty JSON payload for JXA commands that require no parameters.
nonisolated struct EmptyScriptPayload: Encodable, Sendable {}

/// JSON payload carrying a single Apple Notes folder identifier.
nonisolated struct FolderRequestPayload: Encodable, Sendable {
    let folderID: String
}

/// JSON payload carrying a single Apple Notes note identifier.
nonisolated struct NoteIDRequestPayload: Encodable, Sendable {
    let noteID: String
    var folderID: String? = nil
}

/// Delete operations carry the actual source folder and any reviewed content revision.
nonisolated struct DeleteNoteRequestPayload: Encodable, Sendable {
    let noteID: String
    let folderID: String?
    let expectedModifiedAtMs: Double?
    let expectedHTMLBody: String?
    var expectedPlainText: String? = nil
    var expectedLocked = false
}

/// JSON payload for querying modification timestamps of multiple open notes in a single JXA call.
nonisolated struct NoteIDsRequestPayload: Encodable, Sendable {
    let noteIDs: [String]
}

/// JSON payload for creating a new note inside a target folder.
nonisolated struct CreateNoteRequestPayload: Encodable, Sendable {
    let folderID: String
    let htmlBody: String
    /// Only callers that preserve the exact local quote layout may opt in.
    var allowLocalQuoteFallback = false
}

/// JSON payload for updating an existing note's HTML body with a verified revision.
nonisolated struct UpdateNoteRequestPayload: Encodable, Sendable {
    let noteID: String
    let htmlBody: String
    let expectedModifiedAtMs: Double
    let expectedHTMLBody: String
    var folderID: String? = nil
    var expectedPlainText: String? = nil
    /// Visible postimage computed independently of the outgoing HTML for MCP append.
    var expectedAppendText: String? = nil
    /// Only callers that preserve the exact local quote layout may opt in.
    var allowLocalQuoteFallback = false
}

/// JSON payload for moving a note into another folder (such as an archive folder).
nonisolated struct MoveNoteRequestPayload: Encodable, Sendable {
    let noteID: String
    let destinationFolderID: String
    let folderID: String?
}
