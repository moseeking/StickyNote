import Foundation

/// Preserves the user's unsaved local HTML draft when optimistic concurrency control detects
/// a newer revision in Apple Notes, ensuring local edits survive deck collapse or app switching.
nonisolated struct ConflictedNoteDraft: Equatable, Sendable {
    // Keep in sync with the Notes import checks in bodyForNotes.
    static let unsupportedWhitespace = CharacterSet(charactersIn: "\u{feff}\u{0c}")

    var unsupportedCharacterName: String? {
        guard let range = localPlainText.rangeOfCharacter(from: Self.unsupportedWhitespace) else { return nil }
        switch localPlainText[range].unicodeScalars.first?.value {
        case 0xfeff: return localized("零宽不换行空格")
        default: return localized("换页符")
        }
    }

    let noteID: NoteID
    var localHTMLBody: String
    var localPlainText: String
    var title: String
    var snippet: String
    var remoteModifiedAt: Date
    /// A failed Apple Event does not establish whether Notes accepted the write.
    var isWriteUnconfirmed: Bool = false
    var readbackWarning: NoteReadbackIssue?
    var isDeletedRemotely: Bool = false
    var sourceFolderID: NoteFolderID?
}
