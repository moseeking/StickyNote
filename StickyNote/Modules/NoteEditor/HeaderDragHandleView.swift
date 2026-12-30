import SwiftUI

/// SwiftUI bridge hosting `HeaderDragNSView` inside the draggable region of `NoteEditorHeaderView`.
struct HeaderDragHandleView: NSViewRepresentable {
    let onBeginLiveDetachDrag: ((HeaderDetachDragContext) -> HeaderDetachDragHandoff?)?
    let onFallbackDropDetach: ((CGPoint) -> Void)?
    let onDragStateChanged: ((Bool) -> Void)?
    let onPullOffsetChanged: ((CGFloat) -> Void)?

    func makeNSView(context: Context) -> HeaderDragNSView {
        let view = HeaderDragNSView()
        applyCallbacks(to: view)
        return view
    }

    func updateNSView(_ nsView: HeaderDragNSView, context: Context) {
        applyCallbacks(to: nsView)
    }

    private func applyCallbacks(to view: HeaderDragNSView) {
        view.onBeginLiveDetachDrag = onBeginLiveDetachDrag
        view.onFallbackDropDetach = onFallbackDropDetach
        view.onDragStateChanged = onDragStateChanged
        view.onPullOffsetChanged = onPullOffsetChanged
    }
}
