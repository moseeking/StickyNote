import SwiftUI

/// Slim edge-docked capsule displayed while the deck is resting.
struct RestPillView: View {
    @Environment(WorkspaceStore.self) private var workspaceStore
    @Environment(AppSettings.self) private var appSettings

    let progress: CGFloat
    let showAll: Bool
    let onWake: () -> Void
    let workspaceMenu: DeckWorkspaceMenuContent

    var body: some View {
        let alignment: Alignment = switch appSettings.deckEdge {
        case .left: .leading
        case .right: .trailing
        case .bottom: .bottom
        }
        Group {
            if appSettings.deckRestStyle == .hidden {
                Color.clear
                    .contentShape(.rect)
            } else {
                Button(action: onWake) {
                    RestPillCapsuleView(previewNotes: workspaceStore.notes, progress: progress,
                                        showAll: showAll, canCreate: workspaceStore.canCreateNote)
                        .modifier(DeckPaperFeedback(destination: .clip, edge: appSettings.deckEdge, scale: appSettings.deckScale))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("展开便签卡组")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
        .contextMenu { workspaceMenu }
    }
}
