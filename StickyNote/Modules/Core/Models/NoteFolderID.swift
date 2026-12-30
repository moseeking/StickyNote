import Foundation

/// Strongly-typed identifier corresponding to an Apple Notes folder `id`.
nonisolated struct NoteFolderID: Hashable, Sendable, Codable, Identifiable, CustomStringConvertible {
    let rawValue: String

    var id: String { rawValue }
    var description: String { rawValue }

    init(_ rawValue: String) {
        self.rawValue = rawValue
    }
}
