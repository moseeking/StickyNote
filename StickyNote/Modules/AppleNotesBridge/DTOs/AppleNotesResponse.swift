import Foundation

/// NDJSON response envelope returned over stdout from the persistent warm JXA worker process.
nonisolated struct WorkerResponseEnvelope<Value: Decodable & Sendable>: Decodable, Sendable {
    let requestID: String?
    let ok: Bool
    let data: Value?
    let error: String?
}

/// Raw JSON representation of an Apple Notes folder returned by JXA.
nonisolated struct AppleNotesFolderDTO: Decodable, Sendable {
    let id: String
    let name: String
    let accountName: String
    let isDefault: Bool
    let noteCount: Int

    func toDomain() -> NoteFolder {
        NoteFolder(
            id: NoteFolderID(id),
            name: name,
            accountName: accountName,
            isDefault: isDefault,
            noteCount: noteCount
        )
    }
}

/// Raw JSON representation of a note summary returned by JXA.
nonisolated struct AppleNotesSummaryDTO: Decodable, Sendable {
    let id: String
    let folderID: String
    let title: String
    let snippet: String
    let listedTextDigest: Data?
    let listedHTMLDigest: Data?
    let createdAtMs: Double
    let modifiedAtMs: Double
    let isLocked: Bool
    let htmlBody: String?
    let plainText: String?
    let quoteFlattened: Bool?

    func toDomain() -> NoteSummary {
        NoteSummary(
            id: NoteID(id),
            folderID: NoteFolderID(folderID),
            title: title,
            snippet: snippet,
            createdAt: Date(timeIntervalSince1970: createdAtMs / 1000.0),
            modifiedAt: Date(timeIntervalSince1970: modifiedAtMs / 1000.0),
            isLocked: isLocked,
            listedTextDigest: listedTextDigest,
            listedHTMLDigest: listedHTMLDigest
        )
    }
}

/// Raw JSON representation of a note's full content returned by JXA.
nonisolated struct AppleNotesContentDTO: Decodable, Sendable {
    let id: String
    let title: String
    let htmlBody: String
    let plainText: String
    let attachmentCount: Int
    let isLocked: Bool
    let modifiedAtMs: Double

    func toDomain() -> NoteContent {
        NoteContent(
            id: NoteID(id),
            title: title,
            htmlBody: htmlBody,
            plainText: plainText,
            attachmentCount: attachmentCount,
            isLocked: isLocked,
            modifiedAt: Date(timeIntervalSince1970: modifiedAtMs / 1000.0)
        )
    }
}

/// Raw JSON representation of a note modification timestamp returned after an update.
nonisolated struct AppleNotesTimestampDTO: Decodable, Sendable {
    let modifiedAtMs: Double
    let htmlBody: String?
    let plainText: String?
    let quoteFlattened: Bool?

    var date: Date {
        Date(timeIntervalSince1970: modifiedAtMs / 1000.0)
    }
}
