import SwiftUI

/// A full sheet sliding behind the bezel, with a stationary edge target for scrubbing.
struct DeckTabView: View {
    @Environment(\.deckReturningIDs) private var returningIDs
    @Environment(\.deckReveal) private var reveal
    @Environment(WorkspaceStore.self) private var workspaceStore
    @Environment(ThemeManager.self) private var themeManager
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let note: WorkspaceNote
    let index: Int
    let edge: DeckEdge
    let scale: Double
    let isFloating: Bool
    let selectedIndex: Int?
    private var slot: Int {
        if let sort, !sort.settling { return index }
        return sortLayout?.slot(for: index) ?? index
    }
    private var exposedByLift: Bool {
        guard let sortLayout, let sort, !sort.settling else { return false }
        return sortLayout.slot(for: index) == sortLayout.destination - 1
    }
    private var reserved: Bool { sortLayout?.source == index }
    private var isPreviewExpanded: Bool { selectedIndex == slot }
    let isLastTab: Bool
    let lastPaper: Bool
    let endingTitle: Bool
    let sortLayout: DeckSortLayout?
    let sort: DeckTabSort?
    let draggingIndex: Int?
    let awaitingDetach: Bool
    let onHoverChanged: (_ hovering: Bool, _ isPreview: Bool) -> Void
    let onOpen: (NoteID, CGRect) -> Void
    let onDetachToFloating: (NoteID, CGPoint?) -> Void
    let onReorder: (NoteID, Int) -> Void
    let onSort: (DeckSortEvent) -> Void
    let onSessionDragChanged: (Bool) -> Void
    let onDropTargetChanged: (Bool) -> Void

    @State private var isPressed = false
    // Measure the moving paper, not its stationary hit target. Read only on click.
    @State private var paperFrame = CGRect.null

    private var canArchive: Bool {
        guard let archiveID = workspaceStore.archiveFolderID else { return false }
        return archiveID != workspaceStore.activeFolderID
    }

    private var vacant: Bool { isFloating || returningIDs.contains(note.id) }
    private var dragging: Bool { draggingIndex == index || awaitingDetach }
    private var liftedFromStack: Bool { dragging || vacant }

    // Knock out the previous sheet behind a translucent tab. Keep the mask
    // through the fade back to solid, including when a return is cancelled.
    private var cutout: some View {
        DeckPaperEdge(edge: edge, scale: scale, format: .tab)
            .fill(.black)
            .blendMode(.destinationOut)
            .opacity(liftedFromStack ? 1 : 0)
            .animation(reduceMotion ? nil : .linear(duration: 0.01).delay(liftedFromStack ? 0 : DeckPaperFormat.restoreDuration), value: liftedFromStack)
            .allowsHitTesting(false)
    }

    var body: some View {
        let tokens = themeManager.deckPaper(for: note.color, scheme: colorScheme)
        Group {
            if edge == .bottom {
                bottomTab(tokens)
            } else {
                sideTab(tokens)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tabLabel)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { onOpen(note.id, paperFrame) }
        .contextMenu { tabMenu }
        .help(isFloating
              ? localized("\(note.displayTitle) · 已撕出，点击回到独立窗口")
              : localized("\(note.displayTitle) · 沿卡组拖动排序，向外拖出便签"))
    }

    private var tabLabel: String {
        let label = isFloating ? localized("已撕出，点击回到独立窗口，\(note.displayTitle)") : note.displayTitle
        return note.isPinned ? localized("已置顶，\(label)") : label
    }

    private var placement: TabPlacement {
        TabPlacement(index: index, edge: edge, scale: scale, layout: sortLayout, sort: sort)
    }

    private var paperDepth: CGFloat {
        reduceMotion ? 0 : DeckGeometry.revealDepth(progress: reveal, index: index, scale: scale)
    }

    private func sideTab(_ tokens: ThemeSurfaceTokens) -> some View {
        let right = edge == .right
        let alignment: Alignment = right ? .topTrailing : .topLeading
        let rowHeight = (isLastTab ? DeckGeometry.sheetHeight : DeckGeometry.tabStep) * scale
        let strip = DeckGeometry.edgeStrip * scale
        let height = DeckGeometry.sheetHeight * scale

        // The preview can overlap the following sheets, but their outer strips must
        // remain reachable when the pointer moves straight down the screen edge.
        return HStack(alignment: .top, spacing: 0) {
            if !right { interaction(tokens).frame(width: strip, height: rowHeight) }
            if isPreviewExpanded && !reserved {
                interaction(tokens, isPreview: true)
                    .frame(width: DeckGeometry.previewWidth * scale - strip, height: height)
            }
            if right { interaction(tokens).frame(width: strip, height: rowHeight) }
        }
        .background(alignment: alignment) {
            sheet(tokens)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, minHeight: rowHeight, maxHeight: rowHeight, alignment: alignment)
    }

    private var previewTransition: AnyTransition {
        guard !reduceMotion, !reserved else { return .identity }
        let offset = AnyTransition.offset(x: edge == .bottom ? 0 : (edge == .left ? -5 : 5),
                                          y: edge == .bottom ? 5 : 0)
        return .asymmetric(insertion: offset.combined(with: .opacity).animation(PaperMotion.hover.delay(0.045)),
                           removal: .opacity.animation(PaperMotion.press))
    }

    private func bottomTab(_ tokens: ThemeSurfaceTokens) -> some View {
        let lifted = isPreviewExpanded
        let (paper, strip) = DeckGeometry.bottomTabFrames(
            index: slot, isLast: isLastTab, lifted: lifted, scale: scale
        )
        return interaction(tokens)
            .frame(width: strip.width, height: strip.height)
            .overlay(alignment: .bottomLeading) {
                if lifted && !reserved {
                    interaction(tokens, isPreview: true)
                        .frame(width: paper.width, height: strip.minY - paper.minY)
                        .offset(y: strip.minY)
                }
            }
            .background(alignment: .bottomLeading) {
                sheet(tokens, bottomOffset: paper.maxY)
            }
            .frame(maxHeight: .infinity, alignment: .bottom)
    }

    private func sheet(_ tokens: ThemeSurfaceTokens, bottomOffset: CGFloat = 0) -> some View {
        let bottom = edge == .bottom
        let right = edge == .right
        let tilt: Double
        let offset: CGSize
        if bottom {
            let distance = selectedIndex.map { slot - $0 } ?? 0
            let neighbor = abs(distance) == 1 && !reduceMotion
            tilt = neighbor ? (distance < 0 ? -1.4 : 1.4) : 0
            offset = CGSize(width: 0, height: bottomOffset + (neighbor ? 3 * scale : 0))
        } else {
            let position = DeckGeometry.sheetOffset(index: slot, selected: selectedIndex, edge: edge, scale: scale)
            let tuck = DeckSheetPlacement.sideTuck * scale
            tilt = isPreviewExpanded ? (right ? -1.5 : 1.5)
                : DeckTabOrganicLayout.restingAngle(for: note.id, index: slot, edge: edge)
            offset = CGSize(width: position.width + (right ? tuck : -tuck), height: position.height)
        }
        let fullTitle = exposedByLift || isPreviewExpanded || ((endingTitle || lastPaper) && (bottom || selectedIndex == nil))
        let depth = paperDepth
        let press: CGFloat = isPressed && !reduceMotion ? (bottom ? 0.98 : 0.985) : 1
        return paperView(tokens).sheet(showsPreview: isPreviewExpanded, fullTitle: fullTitle,
                                       dragging: dragging && !reserved, transition: previewTransition)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("deckPanel")) } action: { paperFrame = $0 }
            .modifier(DeckTabShadow(edge: edge, scale: scale, tokens: tokens, lifted: isPreviewExpanded))
            .background { cutout }
            .scaleEffect(press, anchor: bottom ? .bottom : right ? .trailing : .leading)
            .rotationEffect(.degrees(tilt), anchor: bottom ? .top : right ? .leading : .trailing)
            .offset(offset)
            .animation(reduceMotion ? nil : PaperMotion.preview, value: selectedIndex)
            .offset(x: bottom ? 0 : right ? -depth : depth, y: bottom ? -depth : 0)
            .opacity(reserved ? 0 : 1)
            .animation(nil, value: reserved)
            .modifier(placement)
            .modifier(DeckPaperFeedback(destination: .tab(note.id), edge: edge, scale: scale))
            .allowsHitTesting(false)
    }

    private func paperView(_ tokens: ThemeSurfaceTokens) -> DeckTabPaper {
        DeckTabPaper(note: note, index: index, tokens: tokens, edge: edge, scale: scale,
                     isLast: lastPaper, isFloating: vacant)
    }

    private func interaction(_ tokens: ThemeSurfaceTokens, isPreview: Bool = false) -> some View {
        DeckTabDragBridgeView(
            paper: paperView(tokens),
            isPreview: isPreview,
            onOpen: {
                onOpen(note.id, paperFrame)
            },
            onPrefetchContent: {
                workspaceStore.prefetchNoteContent(id: note.id)
            },
            onResolvePlainText: {
                workspaceStore.plainTextForDrag(id: note.id)
            },
            onPressChanged: { pressed in
                if isPressed != pressed {
                    withAnimation(reduceMotion ? nil : (pressed ? PaperMotion.press : PaperMotion.lift)) {
                        isPressed = pressed
                    }
                }
            },
            onSort: onSort,
            onDragStateChanged: onSessionDragChanged,
            onDropTargetChanged: onDropTargetChanged,
            onReorder: { draggedID in
                onReorder(draggedID, index)
            },
            onDetachToFloating: { screenPoint in
                onDetachToFloating(note.id, screenPoint)
            },
            onDeleteNote: deleteNote
        )
        .contentShape(.rect)
        .onHover { onHoverChanged($0, isPreview) }
    }

    @ViewBuilder
    private var tabMenu: some View {
        Button(localized("切换颜色"), systemImage: "paintpalette") {
            workspaceStore.cycleColor(for: note.id)
        }

        Button(
            note.isPinned ? localized("拔下图钉（取消置顶）") : localized("钉上图钉（置顶便签）"),
            systemImage: note.isPinned ? "pin.slash" : "pin"
        ) {
            workspaceStore.togglePin(for: note.id)
        }

        if isFloating {
            Button(localized("回到独立窗口"), systemImage: "arrow.up.forward") {
                onOpen(note.id, paperFrame)
            }
        } else {
            Button(localized("撕下为独立浮窗"), systemImage: "macwindow.badge.plus") {
                onDetachToFloating(note.id, nil)
            }
        }

        Button(localized("在备忘录中打开"), systemImage: "arrow.up.forward.app") {
            let store = workspaceStore
            let targetID = note.id
            Task { try? await store.openInNotesApp(id: targetID) }
        }

        Divider()

        if canArchive {
            Button(localized("归档"), systemImage: "archivebox") {
                let store = workspaceStore
                let targetID = note.id
                Task { try? await store.archiveNote(id: targetID) }
            }
        }

        Button(localized("删除"), systemImage: "trash", role: .destructive, action: deleteNote)
    }

    private func deleteNote() {
        let store = workspaceStore
        let presented = note.summary
        let targetID = presented.id
        let frame = paperFrame
        Task {
            do {
                try await store.deleteNote(id: targetID, presented: presented)
            } catch is CancellationError {
                return
            } catch {
                if store.note(for: targetID) != nil {
                    onOpen(targetID, frame)
                }
            }
        }
    }
}

/// Keep AppKit hit boxes fixed. Animating the absolute slot avoids a
/// second slide when committing the new order changes the row index.
private struct TabPlacement: ViewModifier {
    let index: Int
    let edge: DeckEdge
    let scale: CGFloat
    let layout: DeckSortLayout?
    let sort: DeckTabSort?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let dx = edge == .bottom ? DeckGeometry.bottomTabStep * scale : 0
        let dy = edge == .bottom ? 0 : DeckGeometry.tabStep * scale
        let seat = CGFloat(layout?.destination ?? index)
        let gap = reduceMotion ? seat : sort?.gap ?? seat
        let position = layout?.projectedSlot(for: index, gap: gap) ?? CGFloat(index)
        let shift: CGFloat = {
            guard edge != .bottom, let layout, let sort, !sort.settling else { return 0 }
            let selected = sort.beganOnPreview ? layout.source : nil
            let original = DeckGeometry.sheetOffset(index: index, selected: selected, edge: edge, scale: scale)
            return layout.separation(for: index, gap: gap, scale: scale) - original.height
        }()
        content
            .animation(reduceMotion || layout == nil ? nil : DeckSortLayout.slide) { view in
                view.offset(x: dx * position, y: dy * position + shift)
            }
            .offset(x: -dx * CGFloat(index), y: -dy * CGFloat(index))
    }
}
