import Foundation

/// Visual behaviour of the edge deck when the pointer is not hovering over it.
nonisolated enum DeckRestStyle: String, CaseIterable, Codable, Sendable, Identifiable {
    /// Folds the papers into a small clipped stack.
    case pill
    /// Keeps the fanned shingled tabs permanently visible along the edge.
    case alwaysOpen
    /// Draws nothing at rest; moving the pointer to the edge still wakes the deck.
    case hidden

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .pill: localized("叠放便签")
        case .alwaysOpen: localized("保持展开")
        case .hidden: localized("自动隐藏")
        }
    }
}
