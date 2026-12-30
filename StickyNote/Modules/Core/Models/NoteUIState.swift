import Foundation

/// UI-only metadata stored locally per `NoteID` because Apple Notes does not model sticky presentation.
nonisolated struct NoteUIState: Hashable, Sendable, Codable {
    var color: NoteColor
    var deckOrder: Int
    var isPinned: Bool
    // Older metadata and editable notes omit this local preference.
    private var readOnly: Bool?
    var isReadOnly: Bool {
        get { readOnly == true }
        set { readOnly = newValue ? true : nil }
    }
    var floatingFrame: NoteRect?
    var quoteLayout: NoteQuoteLayout?
    var listReview: NoteListReview?

    init(
        color: NoteColor = .yellow,
        deckOrder: Int = 0,
        isPinned: Bool = false,
        isReadOnly: Bool = false,
        floatingFrame: NoteRect? = nil
    ) {
        self.color = color
        self.deckOrder = deckOrder
        self.isPinned = isPinned
        self.floatingFrame = floatingFrame
        self.isReadOnly = isReadOnly
    }
}

/// Local editor decision for one precise Notes export, keyed by note ID
/// in the metadata store. Never used for agent writes or conflict resolution.
nonisolated struct NoteListReview: Hashable, Sendable, Codable {
    private let modifiedAt: Date
    private let htmlDigest: Data
    private let textDigest: Data

    // Older releases require this field to decode the metadata file. It
    // no longer grants permission to simplify styles after reopening.
    private var includesFormatting = false

    init(date: Date, html: String, text: String) {
        modifiedAt = date
        htmlDigest = NoteContent.digest(html)
        textDigest = NoteContent.digest(text)
    }

    func matches(_ content: NoteContent) -> Bool {
        !content.isLocked && content.attachmentCount == 0 && modifiedAt == content.modifiedAt
            && htmlDigest == NoteContent.digest(content.htmlBody)
            && textDigest == NoteContent.digest(content.plainText)
    }
}

/// Some Notes imports flatten block quotes. Only the local display uses
/// these indices and digests, never the remote write precondition.
nonisolated struct NoteQuoteLayout: Hashable, Sendable, Codable {
    let indices: [Int]
    private let modifiedAt: Date
    private let htmlDigest: Data
    private let textDigest: Data

    // Older metadata has no anchors. It remains valid for the exact version.
    // Empty anchors represent blank or duplicate paragraphs that cannot move safely.
    let anchors: [Data]?

    init(indices: [Int], modifiedAt: Date, html: String, text: String, anchors: [Data]? = nil) {
        self.indices = indices
        self.anchors = anchors
        self.modifiedAt = modifiedAt
        htmlDigest = NoteContent.digest(html)
        textDigest = NoteContent.digest(text)
    }

    func matches(_ content: NoteContent) -> Bool {
        !content.isLocked && content.attachmentCount == 0 && modifiedAt == content.modifiedAt
            && htmlDigest == NoteContent.digest(content.htmlBody) && textDigest == NoteContent.digest(content.plainText)
    }
}
