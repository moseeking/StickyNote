import AppKit
import SwiftUI

/// Root SwiftUI view hosted inside `DeckPanel`, switching cleanly across `rest`, `fanned`, and `expanded` phases.
struct DeckRootView: View {
    @Environment(WorkspaceStore.self) private var workspaceStore
    let stateMachine: DeckStateMachine
    let presentationState: DeckPresentationState
    let onOpenNote: (NoteID, CGRect) -> Void
    let onCreateNote: (DeckPadLift?) -> Void
    var onToggleShowAll: () -> Void = {}
    var onFanScrolled: () -> Void = {}
    var onFinishPadTransition: () -> Void = {}
    let onRefreshWorkspace: () -> Void
    let onDetachToFloating: (NoteID, CGPoint?) -> Void
    let onBeginHeaderDetachDrag: (NoteID, HeaderDetachDragContext) -> HeaderDetachDragHandoff?
    let onHoverTabChanged: (NoteID?) -> Void
    var onSortingChanged: (Bool) -> Void = { _ in }
    var onMoveDeck: (CGPoint, CGSize, CGRect, Bool) -> Void = { _, _, _, _ in }
    let onOpenSettings: () -> Void
    let onQuit: () -> Void

    var body: some View {
        @Bindable var presentation = presentationState
        let workspaceMenu = DeckWorkspaceMenuContent(
            onCreateNote: { onCreateNote(nil) },
            onRefreshWorkspace: onRefreshWorkspace,
            onOpenSettings: onOpenSettings,
            onQuit: onQuit
        )
        ZStack {
            let editorID = stateMachine.phase.expandedNoteID ?? presentationState.presentedEditorID
            switch editorID.map(DeckPhase.expanded) ?? stateMachine.phase {
            case .rest, .fanned:
                let open = presentationState.presentedFan ?? stateMachine.phase.isFanned
                EdgeFold(progress: open ? 1 : 0, open: open) {
                    ShingledFanView(
                        edge: presentationState.displayedEdge,
                        transferring: stateMachine.isTransferring,
                        isShowingAllTabs: presentationState.isShowingAllTabs,
                        returningToStart: $presentation.isReturningToStackStart,
                        isReturningTab: presentationState.isReturningTab,
                        scrollPosition: ScrollPosition(point: presentationState.fanScrollOffset),
                        onScroll: { offset in
                            guard presentationState.fanScrollOffset != offset else { return }
                            presentationState.fanScrollOffset = offset
                            onFanScrolled()
                        },
                        overflowLayout: presentationState.overflowLayout,
                        floatingNoteIDs: presentationState.floatingNoteIDs,
                        hoveredNoteID: presentationState.hoveredTabNoteID,
                        onHoverTabChanged: onHoverTabChanged,
                        onToggleShowAll: onToggleShowAll,
                        onOpenNote: onOpenNote,
                        onCreateNote: onCreateNote,
                        workspaceMenu: workspaceMenu,
                        onDetachToFloating: onDetachToFloating,
                        onDragStateChanged: stateMachine.setDragging,
                        onSortingChanged: onSortingChanged,
                        canResumeHover: {
                            stateMachine.phase.isFanned && stateMachine.isPointerInside && !stateMachine.isDragging
                                && !presentationState.isReturningTab && !presentationState.isReturningToStackStart
                                && presentationState.overflowLayout == nil
                        },
                        moveDeck: onMoveDeck
                    )
                    .padding(presentationState.isShowingAllTabs ? EdgeInsets() : presentationState.overflowLayout?.padding ?? EdgeInsets())
                } pill: { progress in
                    RestPillView(
                        progress: progress,
                        showAll: presentationState.isShowingAllTabs,
                        onWake: stateMachine.wakeFromRest,
                        workspaceMenu: workspaceMenu
                    )
                }
                // Never inherit an outgoing fold or scroll animation in a new folder.
                .id(workspaceStore.activeFolderID)

            case .expanded(let noteID):
                ExpandedDeckNoteView(
                    noteID: noteID,
                    padTransition: presentationState.padTransition,
                    onFinishPadTransition: onFinishPadTransition,
                    onCollapseToFan: stateMachine.collapseToFan,
                    onDetachToFloating: onDetachToFloating,
                    onBeginHeaderDetachDrag: onBeginHeaderDetachDrag,
                    onNoteRemoved: { removedID in
                        if presentationState.presentedEditorID == removedID {
                            presentationState.presentedEditorID = nil
                        }
                        stateMachine.noteWasRemoved(removedID)
                    },
                    onCompositionStateChanged: stateMachine.setComposingText,
                    onDragStateChanged: stateMachine.setDragging,
                    onUserActivity: stateMachine.recordEditorActivity
                )
                .environment(stateMachine)
            }
        }
        .coordinateSpace(name: "deckPanel")
        .environment(\.deckReturningIDs, presentationState.returningNoteIDs)
        .environment(\.deckLanding, presentationState.landing)
        .environment(\.workspaceSnapshot, presentationState.capturingWorkspace)
        .environment(\.deckReturnCandidate, presentationState.returnCandidate)
    }
}

extension EnvironmentValues {
    @Entry var deckDetailOpacity: Double = 1
    @Entry var deckReveal: CGFloat = 1
    @Entry var workspaceSnapshot = false
    @Entry var deckReturningIDs: Set<NoteID> = []
    @Entry var deckLanding: PaperLanding?
    @Entry var deckReturnCandidate: PaperDestination?
}

private struct DeckShadow: ViewModifier {
    @Environment(\.workspaceSnapshot) private var snapshot
    let color: Color
    let radius: CGFloat
    let x: CGFloat
    let y: CGFloat

    func body(content: Content) -> some View {
        // AppKit caches this layer in a bottom-up bitmap. Match the vertical
        // offset of the live SwiftUI shadow, especially above bottom tabs.
        content.shadow(color: color, radius: radius, x: x, y: snapshot ? -y : y)
    }
}

extension View {
    func deckShadow(color: Color, radius: CGFloat, x: CGFloat = 0, y: CGFloat = 0) -> some View {
        modifier(DeckShadow(color: color, radius: radius, x: x, y: y))
    }
}

/// Animate the paper only. Its AppKit drag target stays under the pointer.
struct DeckPaperFeedback: ViewModifier {
    @Environment(\.deckLanding) private var landing
    @Environment(\.deckReturnCandidate) private var candidate
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let destination: PaperDestination
    let edge: DeckEdge
    let scale: CGFloat

    func body(content: Content) -> some View {
        let active = candidate == destination
        let token = landing?.destination == destination ? landing?.token : nil
        let bounce = token != nil && !reduceMotion
        let clipped = destination == .clip
        // Hover only highlights the target. A lift here would move the
        // tab outwards before the returning paper has made contact.
        content
            .brightness(active ? 0.07 : 0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.13), value: active)
            .keyframeAnimator(initialValue: CGFloat.zero, trigger: token) { paper, amount in
                paper.offset(PaperLanding.offset(bounce ? amount : 0, edge: edge, scale: scale,
                                                 clipped: clipped))
            } keyframes: { _ in
                CubicKeyframe(CGFloat(2.5), duration: 0.045)
                CubicKeyframe(CGFloat(-1.1), duration: 0.065)
                CubicKeyframe(CGFloat.zero, duration: 0.08)
            }
    }
}

/// One reversible value drives the clip, the paper silhouettes and the live tabs.
/// Keep the native controls at their final size, including during a reversal.
private struct EdgeFold<Fan: View, Pill: View>: View, Animatable {
    @Environment(AppSettings.self) private var settings
    var progress: CGFloat
    let open: Bool
    @ViewBuilder let fan: Fan
    @ViewBuilder let pill: (CGFloat) -> Pill

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        let autoHide = settings.deckRestStyle == .hidden
        let slide = autoHide
            ? DeckGeometry.autoHideOffset(progress: progress, edge: settings.deckEdge, scale: settings.deckScale)
            : .zero
        let reveal = DeckFoldLayout.fade(progress, from: DeckFoldLayout.handoffStart, to: 0.91)
        let details = autoHide ? DeckFoldLayout.fade(progress, from: 0.22, to: 0.88)
                               : DeckFoldLayout.fade(progress, from: DeckFoldLayout.handoffStart, to: 0.97)
        ZStack {
            if open || progress > 0 {
                fan
                    .environment(\.deckDetailOpacity, details)
                    .environment(\.deckReveal, autoHide ? progress : max(DeckFoldLayout.handoffStart, progress))
                    .offset(slide)
                    .opacity(autoHide ? 1 : min(1, reveal * 2))
                    // The folded paper has reached the hit targets at handoff.
                    // A click during the remaining title fade must still open it.
                    .allowsHitTesting(open && (autoHide || progress >= DeckFoldLayout.handoffStart))
                    .accessibilityHidden(!open)
                    .transition(.identity)
            }
            if reveal < 1 {
                pill(progress)
                    .opacity(1 - reveal * reveal)
                    .allowsHitTesting(!open)
                    .accessibilityHidden(open)
                    .transition(.identity)
            }
        }
    }
}

// MARK: - Previews

#if DEBUG
private func deckPreview(_ style: DeckRestStyle) -> some View {
    let env = AppEnvironment.makePreview()
    let machine = DeckStateMachine(restStyle: style)
    return DeckRootView(
        stateMachine: machine,
        presentationState: DeckPresentationState(displayedEdge: env.appSettings.deckEdge),
        onOpenNote: { id, _ in machine.openNote(id) },
        onCreateNote: { _ in },
        onRefreshWorkspace: {},
        onDetachToFloating: { _, _ in },
        onBeginHeaderDetachDrag: { _, _ in nil },
        onHoverTabChanged: { _ in },
        onOpenSettings: {},
        onQuit: {}
    )
    .withAppEnvironment(env)
    .task { await env.workspaceStore.reloadWorkspace() }
}

#Preview("Deck — Fanned Paper") {
    deckPreview(.alwaysOpen)
        .frame(width: 96, height: 520)
        .background(Color.gray.opacity(0.2))
}

#Preview("Deck — Stacked") {
    deckPreview(.pill).frame(width: 28, height: 140)
}
#endif
