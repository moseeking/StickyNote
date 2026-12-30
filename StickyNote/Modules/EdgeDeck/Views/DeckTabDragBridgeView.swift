import SwiftUI

/// SwiftUI bridge hosting `DeckTabDragNSView` across an edge-deck tab's unrotated hit box.
struct DeckTabDragBridgeView: NSViewRepresentable {
    let paper: DeckTabPaper
    let isPreview: Bool
    let onOpen: () -> Void
    let onPrefetchContent: () -> Void
    let onResolvePlainText: () -> String?
    let onPressChanged: (Bool) -> Void
    let onSort: (DeckSortEvent) -> Void
    let onDragStateChanged: (Bool) -> Void
    let onDropTargetChanged: (Bool) -> Void
    let onReorder: (NoteID) -> Void
    let onDetachToFloating: (CGPoint) -> Void
    let onDeleteNote: () -> Void

    func makeNSView(context: Context) -> DeckTabDragNSView {
        let view = DeckTabDragNSView()
        applyState(to: view)
        return view
    }

    func updateNSView(_ nsView: DeckTabDragNSView, context: Context) {
        applyState(to: nsView)
    }

    private func applyState(to view: DeckTabDragNSView) {
        view.paper = paper
        view.edge = paper.edge
        view.isPreview = isPreview
        view.noteID = paper.note.id
        view.onOpen = onOpen
        view.onPrefetchContent = onPrefetchContent
        view.onResolvePlainText = onResolvePlainText
        view.onPressChanged = onPressChanged
        view.onSort = onSort
        view.onDragStateChanged = onDragStateChanged
        view.onDropTargetChanged = onDropTargetChanged
        view.onReorder = onReorder
        view.onDetachToFloating = onDetachToFloating
        view.onDeleteNote = onDeleteNote
    }
}
