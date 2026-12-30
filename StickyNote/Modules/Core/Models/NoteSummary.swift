import Foundation

/// Folder metadata. Only digests, never full note bodies, travel with list rows.
nonisolated struct NoteSummary: Identifiable, Hashable, Sendable, Codable {
    let id: NoteID
    let folderID: NoteFolderID
    let title: String
    let snippet: String
    let createdAt: Date
    let modifiedAt: Date
    let isLocked: Bool

    /// Captured by the folder listing, never derived from a later hover read.
    var listedTextDigest: Data? = nil
    var listedHTMLDigest: Data? = nil

    var hasDeletionBaseline: Bool { listedTextDigest != nil && listedHTMLDigest != nil }

    func hasDifferentDigests(from previous: Self) -> Bool {
        listedTextDigest != previous.listedTextDigest || listedHTMLDigest != previous.listedHTMLDigest
    }

    /// Keep identity and creation time when applying a partial revision.
    func updating(title: String? = nil, snippet: String? = nil, modifiedAt: Date? = nil,
                  folderID: NoteFolderID? = nil, isLocked: Bool? = nil) -> Self {
        Self(id: id, folderID: folderID ?? self.folderID, title: title ?? self.title,
             snippet: snippet ?? self.snippet, createdAt: createdAt,
             modifiedAt: modifiedAt ?? self.modifiedAt, isLocked: isLocked ?? self.isLocked,
             listedTextDigest: title == nil && snippet == nil ? listedTextDigest : nil,
             listedHTMLDigest: title == nil && snippet == nil ? listedHTMLDigest : nil)
    }

    func newContent(html: String, text: String) -> NoteContent {
        NoteContent(id: id, title: title, htmlBody: html, plainText: text,
                    attachmentCount: 0, isLocked: false, modifiedAt: modifiedAt)
    }

    /// Display title falling back to a placeholder when a note has no heading text yet.
    var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? localized("无标题便签") : trimmed
    }
}
