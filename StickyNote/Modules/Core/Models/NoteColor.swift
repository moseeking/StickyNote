import Foundation

/// Visual colour slot assigned to a sticky note in the deck and floating windows.
nonisolated enum NoteColor: String, CaseIterable, Codable, Sendable, Identifiable {
    case yellow
    case mint
    case sky
    case rose
    case lavender
    case ivory

    var id: String { rawValue }

    /// Display name used in menus and accessibility labels.
    var displayName: String {
        switch self {
        case .yellow: localized("暖黄")
        case .mint: localized("薄荷绿")
        case .sky: localized("晴空蓝")
        case .rose: localized("柔粉")
        case .lavender: localized("薰衣草")
        case .ivory: localized("暖白")
        }
    }

    /// Returns the next colour in cycling order.
    func next() -> NoteColor {
        let all = Self.allCases
        guard let currentIndex = all.firstIndex(of: self) else {
            return .yellow
        }
        let nextIndex = all.index(after: currentIndex)
        return nextIndex < all.endIndex ? all[nextIndex] : (all.first ?? .yellow)
    }
}
