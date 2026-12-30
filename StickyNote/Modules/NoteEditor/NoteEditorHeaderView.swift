import SwiftUI

/// Window actions and the draggable top edge.
struct NoteEditorHeaderView: View {
    nonisolated static let controlsHeight: CGFloat = 38

    @Environment(AppSettings.self) private var appSettings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let noteID: NoteID
    let tokens: ThemeSurfaceTokens
    let isNoteHovered: Bool
    let hasPendingSave: Bool
    let conflict: NoteConflictBannerView?
    let readOnly: NoteProtectionBannerView?
    let onLock: (() -> Void)?
    let canArchive: Bool
    let isPerformingAction: Bool
    let canFind: Bool
    let onToggleFind: () -> Void
    let onArchive: () -> Void
    let onDetachToFloating: (() -> Void)?
    let onBeginHeaderDetachDrag: ((HeaderDetachDragContext) -> HeaderDetachDragHandoff?)?
    let onFallbackHeaderDropDetach: ((CGPoint) -> Void)?
    let onHeaderDragStateChanged: ((Bool) -> Void)?
    let onHeaderPullOffsetChanged: ((CGFloat) -> Void)?
    let onClose: (() -> Void)?

    private var hasLeadingControls: Bool {
        onClose != nil || onDetachToFloating != nil
    }

    var body: some View {
        GeometryReader { geometry in
            let slot: CGFloat = geometry.size.width < 228 ? 21 : EditorToolbarIconButton.size
            controls(slot: slot)
                .environment(\.editorIconWidth, slot)
        }
        .frame(height: Self.controlsHeight)
        .overlay(alignment: .bottom) {
            Rectangle().fill(tokens.primaryText.swiftUIColor.opacity(0.12))
                .frame(height: 0.5).padding(.horizontal, 14)
        }
    }

    private func controls(slot: CGFloat) -> some View {
        let spacing: CGFloat = 2
        let inset: CGFloat = 9
        let actions = 1 + (canFind ? 1 : 0) + (canArchive ? 1 : 0)
        let actionsWidth = CGFloat(actions) * slot + CGFloat(actions - 1) * spacing + inset
        return ZStack {
            HStack(spacing: 0) {
                if hasLeadingControls {
                    NoteTrafficLightsView(
                        tokens: tokens,
                        onClose: onClose,
                        onDetachToFloating: onDetachToFloating
                    )
                    .padding(.leading, 9)
                    .padding(.trailing, 3)
                }

                if let conflict {
                    conflict.id(noteID).layoutPriority(1)
                } else if let readOnly {
                    readOnly.id(noteID).layoutPriority(1)
                } else if let onLock {
                    EditorToolbarIconButton(
                        title: localized("设为只读"), systemImage: "lock.open", tokens: tokens,
                        isDisabled: isPerformingAction, help: localized("设为只读"), action: onLock
                    )
                }
                // Keep the drag target between the two button groups.
                ZStack(alignment: .leading) {
                    HeaderDragHandleView(
                        onBeginLiveDetachDrag: onBeginHeaderDetachDrag,
                        onFallbackDropDetach: onFallbackHeaderDropDetach,
                        onDragStateChanged: onHeaderDragStateChanged,
                        onPullOffsetChanged: onHeaderPullOffsetChanged
                    )
                    .help(onBeginHeaderDetachDrag != nil
                          ? localized("按住拖动可直接撕出为悬浮便签")
                          : localized("拖动便签，拖到边缘卡组上松开即可收回"))

                    if conflict == nil && readOnly == nil {
                        status
                            .allowsHitTesting(false)
                            .padding(.leading, hasLeadingControls ? 2 : 12)
                            .padding(.trailing, 4)
                    }
                }
                .frame(minWidth: 26, maxWidth: .infinity, maxHeight: .infinity)

                HStack(spacing: spacing) {
                    if canFind {
                        EditorToolbarIconButton(
                            title: localized("页内查找"),
                            systemImage: "magnifyingglass",
                            tokens: tokens,
                            help: localized("查找内容\(appSettings.shortcutHint(for: .find))"),
                            action: onToggleFind
                        )
                    }

                    NoteHistoryButton(noteID: noteID, tokens: tokens)
                        .id(noteID)

                    if canArchive {
                        EditorToolbarIconButton(
                            title: localized("归档便签"),
                            systemImage: "archivebox",
                            tokens: tokens,
                            isDisabled: isPerformingAction,
                            help: localized("归档到指定文件夹"),
                            action: onArchive
                        )
                    }
                }
                .padding(.trailing, inset)
            }

            let showGrip = isNoteHovered && conflict == nil && !hasPendingSave && readOnly == nil
            // Keep the grip centered until the toolbar needs the space.
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                Capsule()
                    .fill(tokens.secondaryText.swiftUIColor.opacity(0.3))
                    .frame(width: 30, height: 4)
                    .shadow(color: .white.opacity(0.35), radius: 0, y: 0.75)
                    .scaleEffect(x: showGrip || reduceMotion ? 1 : 0.45, y: 1)
                    .opacity(showGrip ? 1 : 0)
                    .animation(reduceMotion ? nil : (showGrip ? PaperMotion.lift : PaperMotion.press), value: showGrip)
                Spacer(minLength: actionsWidth + 6)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var status: some View {
        if hasPendingSave {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    ProgressView()
                    Text("同步中…")
                        .font(AppTypography.metadata)
                        .foregroundStyle(tokens.secondaryText.swiftUIColor)
                }
                .fixedSize()
                ProgressView()
            }
            .controlSize(.mini)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("同步中…")
        }
    }
}
