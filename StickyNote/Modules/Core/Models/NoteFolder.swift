import Foundation

/// Represents a folder inside an Apple Notes account that can act as a workspace or archive target.
nonisolated struct NoteFolder: Identifiable, Hashable, Sendable, Codable {
    let id: NoteFolderID
    let name: String
    let accountName: String
    let isDefault: Bool
    let noteCount: Int

    /// Human-readable label distinguishing folders that share the same name across accounts.
    var displayName: String {
        if accountName.isEmpty {
            return name
        }
        return "\(name) (\(accountName))"
    }
}
