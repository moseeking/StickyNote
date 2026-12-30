import Foundation

/// Platform-agnostic rectangle used to persist floating sticky window frames.
nonisolated struct NoteRect: Hashable, Sendable, Codable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double
}
