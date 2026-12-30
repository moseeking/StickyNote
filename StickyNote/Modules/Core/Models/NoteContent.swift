import CryptoKit
import Foundation

/// Full content payload loaded on demand when a note is opened for viewing or editing.
nonisolated struct NoteContent: Hashable, Sendable, Codable {
    let id: NoteID
    let title: String
    let htmlBody: String
    let plainText: String
    let attachmentCount: Int
    let isLocked: Bool
    let modifiedAt: Date

    /// SHA-256 of the exact UTF-8, without Unicode or whitespace normalization.
    static func digest(_ value: String) -> Data {
        Data(SHA256.hash(data: Data(value.utf8)))
    }

    /// Keep the optimistic draft, backend payload and recovery copy byte-identical.
    static func initialHTML(title: String, htmlBody: String) -> String {
        if !htmlBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return htmlBody
        }
        let escapedTitle = title
            .replacing("&", with: "&amp;")
            .replacing("<", with: "&lt;")
            .replacing(">", with: "&gt;")
        return escapedTitle.isEmpty
            ? "<div><br></div>"
            : "<div><h1>\(escapedTitle)</h1></div><div><br></div>"
    }

    func updating(html: String, text: String?, title: String? = nil, modifiedAt: Date? = nil) -> Self {
        Self(id: id, title: title ?? self.title, htmlBody: html, plainText: text ?? plainText,
             attachmentCount: attachmentCount, isLocked: isLocked, modifiedAt: modifiedAt ?? self.modifiedAt)
    }

    /// Swift String equality folds canonical equivalents such as K and K.
    /// A cached editor must show the precise revision used for the next write.
    func matchesSnapshot(_ other: NoteContent?) -> Bool {
        guard let other else { return false }
        return modifiedAt == other.modifiedAt && matchesPayload(other)
    }

    func matchesPayload(_ other: NoteContent) -> Bool {
        id == other.id && isLocked == other.isLocked
            && attachmentCount == other.attachmentCount && title.utf8.elementsEqual(other.title.utf8)
            && htmlBody.utf8.elementsEqual(other.htmlBody.utf8) && plainText.utf8.elementsEqual(other.plainText.utf8)
    }
}
