import Foundation

/// Screen edge where the note deck docks.
nonisolated enum DeckEdge: String, CaseIterable, Codable, Sendable, Identifiable {
    case left
    case right
    case bottom

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .left: localized("屏幕左侧")
        case .right: localized("屏幕右侧")
        case .bottom: localized("屏幕底部")
        }
    }
}
