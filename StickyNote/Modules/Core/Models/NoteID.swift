import Foundation

/// Strongly-typed identifier corresponding to an Apple Notes note `id` (for example `x-coredata://...`).
nonisolated struct NoteID: Hashable, Sendable, Codable, Identifiable, CustomStringConvertible {
    let rawValue: String

    var id: String { rawValue }
    var description: String { rawValue }

    private static let draftPrefix = "stickynote-draft://"
    static func newDraft() -> Self { Self(draftPrefix + UUID().uuidString) }
    var isLocalDraft: Bool { rawValue.hasPrefix(Self.draftPrefix) }

    init(_ rawValue: String) {
        self.rawValue = rawValue
    }
}
