import SwiftUI

/// Detached sheet with the same dyed edge, perforation and ink as the deck editor.
struct FloatingNoteRootView: View {
    @Environment(WorkspaceStore.self) private var workspaceStore
    @Environment(AppSettings.self) private var appSettings
    @Environment(ThemeManager.self) private var themeManager
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let noteID: NoteID
    let onClose: () -> Void
    let onNoteRemoved: (NoteID) -> Void

    @State private var hasLanded: Bool
    @State private var mounted = false

    init(
        noteID: NoteID,
        startsLanded: Bool = false,
        onClose: @escaping () -> Void,
        onNoteRemoved: @escaping (NoteID) -> Void
    ) {
        self.noteID = noteID
        self.onClose = onClose
        self.onNoteRemoved = onNoteRemoved
        _hasLanded = State(initialValue: startsLanded)
    }

    var body: some View {
        let note = workspaceStore.note(for: noteID)
        let tokens = themeManager.deckPaper(for: note?.color ?? .yellow, scheme: scheme, expanded: true)
        let edge = appSettings.deckEdge
        let scale = FloatingWindowGeometry.paperScale
        DeckPaperSurface(tokens: tokens, edge: edge, scale: scale, format: .editor) {
            EditorPaperSpine(noteID: noteID, tokens: tokens, edge: edge, scale: scale, attached: false) { label in
                label.overlay {
                    HeaderDragHandleView(
                        onBeginLiveDetachDrag: nil, onFallbackDropDetach: nil,
                        onDragStateChanged: nil, onPullOffsetChanged: nil
                    )
                    .help("拖动彩色纸边移动便签，拖到边缘卡组上松开即可收回")
                }
            }
        } content: {
            NoteEditorView(
                noteID: noteID,
                codec: AppleNotesHTMLCodec(quoteLayout: note?.uiState.quoteLayout),
                initialContent: mounted ? nil : workspaceStore.cachedNoteContent(for: noteID),
                initialListReview: mounted ? nil : workspaceStore.editorListReview(for: noteID),
                initialConflictedDraft: mounted ? nil : workspaceStore.conflictedDrafts[noteID],
                initialTokens: mounted ? nil : tokens,
                initialFontSize: appSettings.editorFontSize,
                onClose: onClose,
                onNoteRemoved: onNoteRemoved
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .environment(\.deckPaperScheme, scheme)
        }
        .shadow(color: .black.opacity(0.14), radius: 1.5, y: 1.5)
        .shadow(color: .black.opacity(tokens.shadowOpacity), radius: 7, y: 4)
        .padding(.top, FloatingWindowGeometry.topPadding)
        .padding(.bottom, FloatingWindowGeometry.bottomPadding)
        .padding(.horizontal, FloatingWindowGeometry.horizontalPadding)
        .scaleEffect(hasLanded || reduceMotion ? 1 : 0.975)
        .rotationEffect(.degrees(hasLanded || reduceMotion ? 0 : edge == .right ? 1.25 : -1.25))
        .offset(y: hasLanded || reduceMotion ? 0 : -7)
        .onAppear {
            mounted = true
            guard !hasLanded else { return }
            withAnimation(reduceMotion ? nil : PaperMotion.landing) {
                hasLanded = true
            }
        }
    }
}

#if DEBUG
#Preview("Floating Note — Paper") {
    let env = AppEnvironment.makePreview()
    FloatingNoteRootView(
        noteID: NoteID("mock://note/1"),
        onClose: {},
        onNoteRemoved: { _ in }
    )
    .frame(width: 360, height: 400)
    .withAppEnvironment(env)
    .task { await env.workspaceStore.reloadWorkspace() }
}
#endif
