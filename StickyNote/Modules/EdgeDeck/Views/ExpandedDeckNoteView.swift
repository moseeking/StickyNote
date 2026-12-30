import AppKit
import SwiftUI

/// Keep the editable view at its final size while the tab opens above it.
struct ExpandedDeckNoteView: View {
    @Environment(WorkspaceStore.self) private var workspaceStore
    @Environment(ThemeManager.self) private var themeManager
    @Environment(\.colorScheme) private var scheme
    @Environment(AppSettings.self) private var appSettings

    let noteID: NoteID
    let padTransition: DeckPadTransition?
    let onFinishPadTransition: () -> Void
    let onCollapseToFan: () -> Void
    let onDetachToFloating: (NoteID, CGPoint?) -> Void
    let onBeginHeaderDetachDrag: (NoteID, HeaderDetachDragContext) -> HeaderDetachDragHandoff?
    let onNoteRemoved: (NoteID) -> Void
    let onCompositionStateChanged: (Bool) -> Void
    let onDragStateChanged: (Bool) -> Void
    let onUserActivity: () -> Void

    @State private var hasAppeared = false
    @State private var mountEditor = false
    @State private var landed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var upwardPull: CGFloat = 0
    @State private var tearPullOffset: CGFloat = 0

    private var note: WorkspaceNote? {
        workspaceStore.note(for: noteID)
    }

    private var noteColor: NoteColor {
        note?.color ?? .yellow
    }

    static func paperInsets(edge: DeckEdge, transition: DeckPadTransition?) -> EdgeInsets {
        EdgeInsets(top: 10, leading: edge == .bottom ? 11 : edge == .right ? 16 : 6,
                   bottom: 16 + (transition?.extraBottom ?? 0),
                   trailing: (edge == .bottom ? 11 : edge == .right ? 6 : 16) + (transition?.extraRight ?? 0))
    }

    var body: some View {
        let edge = appSettings.deckEdge
        let scale = appSettings.deckScale
        let tokens = themeManager.deckPaper(for: noteColor, scheme: scheme, expanded: true)
        let pivotAnchor: UnitPoint = edge == .bottom ? .bottom : edge == .right ? .trailing : .leading
        let insets = Self.paperInsets(edge: edge, transition: padTransition)
        ZStack {
            if padTransition == nil || mountEditor {
                editor(edge: edge, scale: scale, tokens: tokens)
                    .padding(insets)
                    // Reveal the editor behind the opaque cover before fading just the cover.
                    .opacity(padTransition == nil || landed ? 1 : 0)
                    .animation(nil, value: landed)
                    .onAppear {
                        hasAppeared = true
                    }
            }
            if let padTransition {
                DeckPadUnfold(
                    transition: padTransition,
                    tokens: tokens,
                    insets: insets,
                    anchor: pivotAnchor,
                    onStart: { mountEditor = true },
                    onLand: {
                        mountEditor = true
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.13), completionCriteria: .removed) {
                            landed = true
                        } completion: {
                            onFinishPadTransition()
                        }
                    }
                )
                .opacity(landed ? 0 : 1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
        }
        .scaleEffect(padTransition != nil && !landed ? DeckPadTransition.landingScale : 1, anchor: pivotAnchor)
        .offset(x: reduceMotion ? 0 : tearPullOffset, y: reduceMotion ? 0 : upwardPull)
        .rotationEffect(
            .degrees(reduceMotion ? 0 : Double(tearPullOffset) * 0.1),
            anchor: pivotAnchor
        )
        // Track the finger directly. Only the release should have inertia.
        .animation(reduceMotion || upwardPull != 0 ? nil : PaperMotion.lift, value: upwardPull)
        .animation(reduceMotion || tearPullOffset != 0 ? nil : PaperMotion.lift, value: tearPullOffset)
    }

    private func editor(edge: DeckEdge, scale: CGFloat, tokens: ThemeSurfaceTokens) -> some View {
        DeckPaperSurface(tokens: tokens, edge: edge, scale: scale, format: .editor) {
            ExpandedDeckGutterTabView(
                noteID: noteID,
                tokens: tokens,
                edge: edge,
                scale: scale,
                onCollapseToFan: onCollapseToFan,
                onDetachToFloating: { onDetachToFloating(noteID, $0) },
                onDragStateChanged: onDragStateChanged,
                onPullOffsetChanged: { delta in
                    if edge == .bottom { upwardPull = delta } else { tearPullOffset = delta }
                }
            )
        } content: {
            NoteEditorView(
                noteID: noteID,
                codec: AppleNotesHTMLCodec(quoteLayout: note?.uiState.quoteLayout),
                initialContent: hasAppeared ? nil : workspaceStore.cachedNoteContent(for: noteID),
                initialListReview: hasAppeared ? nil : workspaceStore.editorListReview(for: noteID),
                initialConflictedDraft: hasAppeared ? nil : workspaceStore.conflictedDrafts[noteID],
                initialTokens: hasAppeared ? nil : tokens,
                initialFontSize: appSettings.editorFontSize,
                onDetachToFloating: {
                    onDetachToFloating(noteID, nil)
                },
                onBeginHeaderDetachDrag: { context in
                    onBeginHeaderDetachDrag(noteID, context)
                },
                onFallbackHeaderDropDetach: { screenPoint in
                    onDetachToFloating(noteID, screenPoint)
                },
                onHeaderDragStateChanged: onDragStateChanged,
                onHeaderPullOffsetChanged: { offset in
                    tearPullOffset = offset
                },
                onClose: onCollapseToFan,
                onNoteRemoved: onNoteRemoved,
                onCompositionStateChanged: onCompositionStateChanged,
                onUserActivity: onUserActivity
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .environment(\.deckPaperScheme, scheme)
        }
        .deckShadow(color: .black.opacity(0.14), radius: 1.5, y: 1.5)
        .deckShadow(color: .black.opacity(tokens.shadowOpacity), radius: 7, x: edge == .bottom ? 0 : edge == .right ? -3 : 3, y: 4)
    }
}
