import Foundation

/// Combined representation of an Apple Notes summary and its local sticky UI presentation state.
nonisolated struct WorkspaceNote: Identifiable, Hashable, Sendable {
    let summary: NoteSummary
    var uiState: NoteUIState

    var id: NoteID { summary.id }
    var folderID: NoteFolderID { summary.folderID }
    var title: String { summary.title }
    var snippet: String { summary.snippet }

    // A single pasted paragraph can also become the entire title. Limit only
    // what the small paper and the header lay out, before SwiftUI or AppKit
    // measures it. Drag payloads, search and syncing still use the full text.
    var displayTitle: String { Self.excerpt(summary.displayTitle, limit: 160) }
    var displaySnippet: String {
        Self.excerpt(snippet.trimmingCharacters(in: .whitespacesAndNewlines), limit: 384)
    }

    private static func excerpt(_ source: String, limit: Int) -> String {
        guard source.utf8.count > limit else { return source }
        let head = source.prefix(limit)
        return head.endIndex == source.endIndex ? source : String(head) + "…"
    }

    var modifiedAt: Date { summary.modifiedAt }
    var isLocked: Bool { summary.isLocked }

    var color: NoteColor { uiState.color }
    var deckOrder: Int { uiState.deckOrder }
    var isPinned: Bool { uiState.isPinned }
    var floatingFrame: NoteRect? { uiState.floatingFrame }
}
