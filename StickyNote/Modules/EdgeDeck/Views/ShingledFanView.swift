import SwiftUI

/// Overlapping paper slips and a stationary footer at the screen edge.
struct ShingledFanView: View {
    @Environment(WorkspaceStore.self) private var workspaceStore
    @Environment(AppSettings.self) private var appSettings

    @Environment(\.deckDetailOpacity) private var detailOpacity
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let edge: DeckEdge
    let transferring: Bool
    let isShowingAllTabs: Bool
    @Binding var returningToStart: Bool
    let isReturningTab: Bool
    // The first layout can still have the editor's viewport size. Restore
    // points, not a percentage of that temporary scroll range.
    @State var scrollPosition: ScrollPosition
    let onScroll: (CGPoint) -> Void
    let overflowLayout: DeckOverflowLayout?
    private var animatingOverflow: Bool { overflowLayout != nil }
    let floatingNoteIDs: Set<NoteID>
    let hoveredNoteID: NoteID?
    let onHoverTabChanged: (NoteID?) -> Void
    let onToggleShowAll: () -> Void
    let onOpenNote: (NoteID, CGRect) -> Void
    let onCreateNote: (DeckPadLift?) -> Void
    let workspaceMenu: DeckWorkspaceMenuContent
    let onDetachToFloating: (NoteID, CGPoint?) -> Void
    let onDragStateChanged: (Bool) -> Void
    let onSortingChanged: (Bool) -> Void
    let canResumeHover: () -> Bool
    let moveDeck: (CGPoint, CGSize, CGRect, Bool) -> Void

    @State private var dropTargetID: NoteID?
    @State private var sort = DeckTabSort()
    @State private var draggedNoteID: NoteID?
    @State private var detachingDrafts: Set<NoteID> = []
    @State private var isTabDragActive = false
    @State private var liftingPad = false
    @State private var menuHovered = false
    @State private var preservedRow: CGFloat?
    @State private var scrolled = false
    @State private var exposedEnds: Edge.Set = []
    @State private var hover = DeckTabHover()

    private struct ScrollSample: Equatable {
        let step: CGFloat
        let offset: CGFloat
        let limit: CGFloat
    }

    private var tabLimit: Int { overflowLayout?.tabLimit ?? appSettings.deckTabLimit }

    private var visibleNotes: [WorkspaceNote] {
        if isShowingAllTabs && !animatingOverflow { return workspaceStore.notes }
        let count = tabLimit + (overflowLayout?.visibleCount ?? 0)
        return Array(workspaceStore.notes.prefix(count))
    }

    private var overflowCount: Int {
        max(0, workspaceStore.notes.count - tabLimit)
    }

    private var overflowColors: [NoteColor] {
        let extras = workspaceStore.notes.dropFirst(tabLimit)
        guard let overflowLayout else {
            return (isShowingAllTabs ? extras.suffix(1) : extras.prefix(3)).map(\.color)
        }
        // Only the papers that can pass through the button, plus the backing
        // card that remains when the rest of a long folder is scrollable.
        let limit = max(3, overflowLayout.visibleCount)
        var colors = extras.prefix(limit).map(\.color)
        if extras.count > limit, let last = extras.last { colors.append(last.color) }
        return colors
    }

    var body: some View {
        let scale = appSettings.deckScale
        let bottom = edge == .bottom
        let horizontalAlignment: HorizontalAlignment = edge == .right ? .trailing : .leading
        let frameAlignment: Alignment = bottom ? .bottom : edge == .right ? .trailing : .leading
        let controls = DeckGeometry.Controls(scale: scale, bottom: bottom)
        let controlDepth = DeckGeometry.padSize(scale: scale).width
        let retreat = liftingPad ? DeckPadLift.retreat(scale: scale, edge: edge) : .zero

        // Let the moving sheets reach behind the button, never the plus.
        let extend = overflowLayout?.hasRoomForStack == true
        let notes = visibleNotes
        let lastIndex = (animatingOverflow ? workspaceStore.notes.count : notes.count) - 1
        let draggingIndex = (sort.id ?? draggedNoteID).flatMap { id in
            let current = workspaceStore.resolvedNoteID(for: id)
            return notes.firstIndex(where: { $0.id == current })
        }
        let layout = draggingIndex.flatMap { source -> DeckSortLayout? in
            if sort.id != nil {
                return DeckSortLayout(source: source, destination: min(sort.destination, notes.count - 1))
            }
            guard let dropTargetID, let destination = notes.firstIndex(where: { $0.id == dropTargetID }) else {
                return nil
            }
            return DeckSortLayout(source: source, destination: destination)
        }
        // Hold the fan pose that the user grabbed. Only position changes.
        let tracking = sort.id != nil && !sort.settling
        let selectedIndex = tracking ? (sort.beganOnPreview ? layout?.source : nil)
            : layout?.destination ?? (isTabDragActive ? nil : notes.firstIndex { $0.id == hoveredNoteID })
        // Keep the native grip mounted across orientation changes during a drag.
        let stack = bottom ? AnyLayout(HStackLayout(alignment: .bottom, spacing: 0))
                           : AnyLayout(VStackLayout(alignment: horizontalAlignment, spacing: 0))
        // Keep the lazy stack's stride constant. The last sheet occupies the
        // trailing padding, so a scroll restore never estimates its longer row
        // as the average height of every offscreen tab.
        let step = (bottom ? DeckGeometry.bottomTabStep : DeckGeometry.tabStep) * scale
        let zoomOffset = preservedRow.map { $0 * step }
        let inset = DeckGeometry.stackInset(bottom: bottom, empty: notes.isEmpty) * scale
        // Give the 12 pt lifted shadow room to fade without moving the grip,
        // the add button or the hit targets. Overflow has its own moving mask.
        let shadowSpace = bottom || animatingOverflow || notes.isEmpty ? 0 : 20 * scale
        let stackWidth: CGFloat? = bottom ? DeckGeometry.bottomStackWidth(count: notes.count, scale: scale) + 2 * inset : nil
        let stackHeight: CGFloat? = bottom ? nil : DeckGeometry.fanStackHeight(count: notes.count, scale: scale) + inset
        let full = (bottom ? DeckGeometry.bottomSheetWidth : DeckGeometry.sheetHeight) * scale
        let railAlignment: Alignment = bottom ? .bottomLeading : edge == .right ? .topTrailing : .topLeading
        let cards = ForEach(notes.enumerated(), id: \.element.id) { index, note in
            let slot = tracking ? index : layout?.slot(for: index) ?? index
            DeckTabView(
                note: note,
                index: index,
                edge: edge,
                scale: scale,
                isFloating: floatingNoteIDs.contains(note.id),
                selectedIndex: selectedIndex,
                isLastTab: index == lastIndex,
                lastPaper: slot == lastIndex,
                endingTitle: slot == tabLimit - 1
                    && (!isShowingAllTabs || animatingOverflow),
                sortLayout: layout,
                sort: sort.id == nil ? nil : sort,
                draggingIndex: draggingIndex,
                awaitingDetach: !detachingDrafts.isEmpty &&
                    detachingDrafts.contains(workspaceStore.promotedOrigin(for: note.id) ?? note.id),
                onHoverChanged: { hovering, isPreview in
                    handleTabHover(DeckTabHover.Target(id: note.id, isPreview: isPreview), isHovering: hovering)
                },
                onOpen: { id, frame in
                    hover.track(nil)
                    onOpenNote(id, frame)
                },
                onDetachToFloating: detachTab,
                onReorder: { draggedID, targetIndex in
                    dropTargetID = nil
                    workspaceStore.reorderNote(id: workspaceStore.resolvedNoteID(for: draggedID), toIndex: targetIndex)
                },
                onSort: { event in
                    handleSort(event, id: note.id, step: step)
                },
                onSessionDragChanged: { dragging in
                    if dragging && sort.settling {
                        sort.reset()
                        onSortingChanged(false)
                    }
                    draggedNoteID = dragging ? note.id : nil
                    // AppKit may have recycled the drop row without a draggingExited callback.
                    if !dragging { dropTargetID = nil }
                    updateSessionDragState(dragging)
                },
                onDropTargetChanged: { targeted in
                    updateDropTarget(noteID: note.id, isTargeted: targeted)
                }
            )
            .onDisappear {
                if dropTargetID == note.id { updateDropTarget(noteID: note.id, isTargeted: false) }
            }
            .frame(width: bottom ? step : nil, height: bottom ? nil : step, alignment: .topLeading)
            .overlay(alignment: railAlignment) {
                if sort.id != nil, let layout, index == layout.source, !sort.scrolling {
                    DeckSortingPaper(sort: sort, note: note, edge: edge, scale: scale,
                                     last: layout.destination == lastIndex, floating: floatingNoteIDs.contains(note.id),
                                     rowOrigin: CGFloat(index) * step)
                }
            }
            .modifier(OverflowSheet(layout: overflowLayout, ordinal: index - tabLimit,
                                    progress: isShowingAllTabs ? 1 : 0))
            // Keep the original overlap order until the dragged sheet lands.
            .zIndex(Double(slot))
        }
        let tabs = ZStack(alignment: railAlignment) {
            Group {
                if bottom {
                    LazyHStack(alignment: .bottom, spacing: 0) { cards }
                } else {
                    LazyVStack(alignment: horizontalAlignment, spacing: 0) { cards }
                }
            }
            // Discard cached row sizes when zoom changes. The scroll view keeps
            // its position while the lazy stack measures the new stride once.
            .id(step)
            .compositingGroup()
            if sort.id != nil, sort.scrolling, let layout {
                let note = notes[layout.source]
                // Auto-scroll may have removed the source row from the lazy stack.
                DeckSortingPaper(sort: sort, note: note, edge: edge, scale: scale,
                                 last: layout.destination == lastIndex, floating: floatingNoteIDs.contains(note.id), rowOrigin: 0)
                    .frame(width: 0, height: 0, alignment: railAlignment)
                    .zIndex(1)
            }
        }
        .padding(bottom ? .trailing : .bottom, notes.isEmpty ? 0 : full - step)
        // Only the tail scrolls. The clearance below the grip belongs
        // outside the viewport, even halfway through a long list.
        .padding(bottom ? .horizontal : .bottom, inset)
        .frame(maxWidth: bottom ? nil : .infinity, maxHeight: bottom ? .infinity : nil, alignment: frameAlignment)

        stack {
            DeckPositionHandle(
                edge: edge,
                scale: scale,
                onMove: moveDeck,
                onCenter: { appSettings.deckPosition = 0.5 },
                onDragging: updateSessionDragState
            )
            .frame(width: bottom ? DeckGeometry.gripHeight(scale: scale) : controlDepth,
                   height: bottom ? controlDepth : DeckGeometry.gripHeight(scale: scale))
            .opacity(detailOpacity)
            .offset(y: controls.inwardOffset)
            .offset(retreat)
            .help("拖至左侧、右侧或底部停靠，双击居中")
            .accessibilityLabel("移动贴边便签")
            .accessibilityValue(Text(appSettings.deckPosition, format: .percent.precision(.fractionLength(0))))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: appSettings.deckPosition += 0.05
                case .decrement: appSettings.deckPosition -= 0.05
                @unknown default: break
                }
            }

            ScrollView(bottom ? .horizontal : .vertical) {
                tabs
            }
            .scrollIndicators(.hidden)
            .scrollClipDisabled(extend || !bottom)
            .scrollBounceBehavior(.basedOnSize)
            .scrollPosition($scrollPosition)
            .onScrollGeometryChange(for: ScrollSample.self) { geometry in
                let length = bottom ? geometry.contentSize.width - geometry.containerSize.width
                                    : geometry.contentSize.height - geometry.containerSize.height
                let offset = bottom ? geometry.contentOffset.x : geometry.contentOffset.y
                return ScrollSample(step: step, offset: length > 0 && offset > 0.5 ? min(length, offset) : 0, limit: length)
            } action: { previous, current in
                // Read stride and offset from one layout pass. Keep the
                // fractional row across slider updates until a user scrolls
                // or the stack folds, even if the native view clamps briefly.
                let value = current.offset
                sort.updateViewport(offset: value, limit: current.limit, count: notes.count)
                // Drag auto-scroll uses ScrollPosition directly, so SwiftUI
                // does not mark that change as a user scroll.
                if scrollPosition.isPositionedByUser || (sort.id != nil && sort.scrolling)
                    || returningToStart || !isShowingAllTabs {
                    preservedRow = nil
                }
                if previous.step != current.step, !returningToStart, previous.offset > 0, preservedRow == nil {
                    preservedRow = previous.offset / previous.step
                }
                onScroll(bottom ? CGPoint(x: value, y: 0) : CGPoint(x: 0, y: value))
                if !bottom {
                    let ends = OverflowViewport.exposedEnds(offset: value, limit: current.limit)
                    if exposedEnds != ends { exposedEnds = ends }
                }
                // A fractional stride can leave a sub-point remnant after
                // resizing. Never add a second scroll animation for rounding.
                let clipped = value > inset + 1
                if scrolled != clipped { scrolled = clipped }
                if returningToStart && value <= 1 {
                    // Starting a fold synchronously would lay out the same
                    // window again from inside its scroll geometry callback.
                    Task { @MainActor in
                        guard returningToStart else { return }
                        returningToStart = false
                        onToggleShowAll()
                    }
                }
            }
            // Let the new viewport settle before writing a position back. A
            // later zoom or user scroll supersedes any pending correction.
            .task(id: zoomOffset) {
                guard let offset = zoomOffset else { return }
                await Task.yield()
                guard !Task.isCancelled, !returningToStart else { return }
                scrollPosition.scrollTo(point: bottom ? CGPoint(x: offset, y: 0) : CGPoint(x: 0, y: offset))
            }
            // During a fold only the visible slice changes. Resizing the native
            // scroll view each frame makes AppKit compensate its offset repeatedly.
            .frame(width: animatingOverflow ? stackWidth : nil, height: animatingOverflow ? stackHeight : nil)
            .frame(minWidth: animatingOverflow && bottom ? 0 : nil, maxWidth: stackWidth,
                   minHeight: animatingOverflow && !bottom ? 0 : nil, maxHeight: stackHeight, alignment: railAlignment)
            .clipShape(OverflowViewport(bottom: bottom, topInset: bottom ? 0 : inset,
                                        shadowSpace: shadowSpace, exposedEnds: exposedEnds,
                                        extensionLength: extend ? DeckGeometry.overflowLength(scale: scale) : 0,
                                        progress: isShowingAllTabs ? 1 : 0))
            .padding(.top, bottom ? 0 : inset)
            .offset(retreat)
            .allowsHitTesting(!liftingPad && !animatingOverflow && !returningToStart)
            .zIndex(hoveredNoteID != nil ? 10 : 1)

            if overflowCount > 0 {
                DeckOverflowButton(
                    colors: overflowColors,
                    layout: overflowLayout, expanded: isShowingAllTabs, bottom: bottom, scale: scale,
                    action: toggleOverflow
                )
                .modifier(DeckPaperFeedback(destination: .overflow, edge: edge, scale: scale))
                .frame(width: bottom ? DeckGeometry.overflowLength(scale: scale) : controlDepth,
                       height: bottom ? controlDepth : DeckGeometry.overflowLength(scale: scale))
                .accessibilityLabel(isShowingAllTabs
                                    ? localized("收起便签")
                                    : localized("展开其余 \(overflowCount) 张便签"))
                .offset(retreat)
                .opacity(detailOpacity)
                .zIndex(20)
                .help(isShowingAllTabs
                      ? localized("只显示前 \(tabLimit) 张便签")
                      : localized("展开查看其余 \(overflowCount) 张便签"))
            }

            if !workspaceStore.canCreateNote {
                Button(action: workspaceMenu.onRefreshWorkspace) {
                    Label("连接备忘录", systemImage: "link")
                        .labelStyle(.iconOnly)
                        .frame(width: 32, height: 32)
                        .background(.regularMaterial, in: .rect(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .opacity(detailOpacity)
                .help("连接 Apple 备忘录")
                .frame(width: bottom ? 40 * scale : controlDepth, height: bottom ? controlDepth : 40 * scale)
            }

            DeckNewNoteButtonView(
                edge: edge,
                scale: scale,
                tabCount: notes.count,
                nextColor: workspaceStore.nextNewNoteColor,
                canCreateNote: workspaceStore.canCreateNote,
                lifting: $liftingPad,
                onTearStarted: {
                    clearHoverImmediately()
                },
                action: { lift in
                    hover.track(nil)
                    onCreateNote(lift)
                }
            )
            .padding(bottom ? .leading : .top, overflowCount == 0 && workspaceStore.canCreateNote ? DeckGeometry.padTopInset * scale : 0)
            .opacity(detailOpacity)
            .zIndex(30)

            Menu {
                workspaceMenu
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: max(11, 12 * (bottom ? scale : controls.unit)), weight: .semibold))
                    .frame(width: controls.menuSize.width, height: controls.menuSize.height)
                    .background(.regularMaterial, in: Capsule())
                    .rotationEffect(.degrees(bottom ? 90 : 0))
                    .offset(x: bottom ? 0 : (edge == .left ? 1 : -1) * (controls.depth - controlDepth / 2))
                    .opacity(menuHovered ? detailOpacity : 0)
                    .animation(reduceMotion || transferring ? nil : .easeOut(duration: 0.12), value: menuHovered)
                    .frame(width: bottom ? controls.menuHit : controlDepth,
                           height: bottom ? controlDepth : controls.menuHit)
                    .contentShape(.rect)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .accessibilityLabel("更多操作")
            .help("更多操作")
            .background { DeckMenuHover { menuHovered = $0 } }
            .offset(y: -controls.inwardOffset)
            .offset(retreat)
            .padding(.top, controls.beforeMenu)
            .padding(bottom ? .trailing : .bottom, controls.afterMenu)
        }
        .frame(
            maxWidth: .infinity,
            maxHeight: .infinity,
            alignment: frameAlignment
        )
        .contextMenu { workspaceMenu }
        .onChange(of: tabLimit) { _, _ in
            // Keep a pending fold while the native scroll view is returning.
            // The new limit should affect how many tabs remain, not cancel it.
            if overflowCount == 0 { returningToStart = false }
            clearHoverImmediately()
            if !isShowingAllTabs {
                scrollPosition.scrollTo(point: .zero)
            }
        }
        .onChange(of: animatingOverflow) { _, moving in
            if !moving && isShowingAllTabs && !scrolled {
                scrollPosition.scrollTo(point: .zero)
            }
        }
        .onChange(of: canPreview) { _, ready in
            if ready {
                // Finish the fold layout before widening the native panel. Otherwise
                // the preview spring also animates every sheet from the old origin.
                hover.resume { target in
                    guard canResumeHover() else { return }
                    handleTabHover(target, isHovering: true)
                }
            }
        }
        .onDisappear {
            returningToStart = false
            clearHoverImmediately()
            dropTargetID = nil
            draggedNoteID = nil
            sort.reset()
            onSortingChanged(false)
            isTabDragActive = false
            onDragStateChanged(false)
        }
    }

    private func toggleOverflow() {
        clearHoverImmediately()
        guard scrolled, !reduceMotion, !animatingOverflow, !returningToStart else {
            returningToStart = false
            onToggleShowAll()
            return
        }
        // Return to the retained sheets before shrinking the document.
        // Otherwise AppKit clamps the scroll offset in a single frame.
        returningToStart = true
        // ScrollPosition hands off to the native scroll view. Wait for its
        // actual offset above, since the SwiftUI transaction can finish first.
        withAnimation(.easeInOut(duration: DeckOverflowLayout.scrollDuration)) {
            scrollPosition.scrollTo(edge: edge == .bottom ? .leading : .top)
        }
    }

    // A stationary pointer can enter a tab as soon as the panel grows.
    // Let the sheets land before a preview widens the AppKit canvas again.
    private var canPreview: Bool { detailOpacity >= 0.95 }

    private func handleTabHover(_ target: DeckTabHover.Target, isHovering: Bool) {
        if sort.id != nil {
            if isHovering { hover.track(target) }
            else if hover.target == target { hover.track(nil) }
            return
        }
        guard isHovering else {
            hover.leave(target, show: onHoverTabChanged)
            return
        }
        // Ignore synthetic entries from the shrinking editor or moving stack.
        guard !isReturningTab, !animatingOverflow, !returningToStart,
              dropTargetID == nil && !isTabDragActive && !liftingPad else { return }
        guard canPreview else {
            hover.track(target)
            return
        }
        let store = workspaceStore
        hover.enter(target, active: hoveredNoteID, canSwitch: { [canResumeHover] in
            canResumeHover() && store.note(for: target.id) != nil
        }, show: onHoverTabChanged, prefetch: { store.prefetchNoteContent(id: $0) })
    }

    private func clearHoverImmediately() {
        hover.track(nil)
        onHoverTabChanged(nil)
    }

    /// A just-created slip can be pulled before Notes returns its ID.
    /// Keep it lifted until the window takes over, including the ID change.
    private func detachTab(_ id: NoteID, at point: CGPoint?) {
        let current = workspaceStore.resolvedNoteID(for: id)
        guard workspaceStore.isPendingDraftNote(current) else {
            onDetachToFloating(current, point)
            return
        }
        guard detachingDrafts.insert(current).inserted else { return }
        let folder = workspaceStore.activeFolderID
        Task { @MainActor in
            defer { detachingDrafts.remove(current) }
            guard let confirmed = await workspaceStore.awaitDraftResolution(for: current),
                  workspaceStore.activeFolderID == folder, workspaceStore.note(for: confirmed) != nil else { return }
            onDetachToFloating(confirmed, point)
        }
    }

    private func handleSort(_ event: DeckSortEvent, id: NoteID, step: CGFloat) {
        let count = isShowingAllTabs ? workspaceStore.notes.count : min(tabLimit, workspaceStore.notes.count)
        switch event {
        case .move(let distance):
            if sort.id != id || sort.settling {
                // The previous drop can update the store before SwiftUI replaces its row callbacks.
                let current = workspaceStore.resolvedNoteID(for: id)
                guard let index = workspaceStore.notes.prefix(count).firstIndex(where: { $0.id == current }) else { return }
                sort.begin(id: id, index: index, step: step, preview: hoveredNoteID == id, last: index == count - 1)
                onSortingChanged(true)
                updateSessionDragState(true)
            }
            sort.move(distance, count: count) { [edge, position = $scrollPosition] offset in
                position.wrappedValue.scrollTo(point: edge == .bottom ? CGPoint(x: offset, y: 0) : CGPoint(x: 0, y: offset))
            }
        case .detach:
            // The native session takes ownership without an intervening
            // drag-end notification or a flash of opaque paper.
            draggedNoteID = id
            sort.reset()
            onSortingChanged(false)
        case .drop, .cancel:
            guard sort.id == id else { return }
            let current = workspaceStore.resolvedNoteID(for: id)
            guard let source = workspaceStore.notes.prefix(count).firstIndex(where: { $0.id == current }) else {
                sort.reset()
                onSortingChanged(false)
                updateSessionDragState(false)
                return
            }
            var target = source
            let cancelled: Bool
            if case .drop(let distance) = event {
                sort.move(distance, count: count)
                target = sort.destination
                workspaceStore.reorderNote(id: current, toIndex: target)
                cancelled = false
            } else {
                cancelled = true
            }
            updateSessionDragState(false)
            onHoverTabChanged(current)
            let session = sort.session
            withAnimation(reduceMotion ? nil : .spring(duration: 0.21, bounce: 0.035)) {
                sort.land(at: target)
            } completion: {
                guard sort.finishLanding(session: session) else { return }
                onSortingChanged(false)
                if !cancelled, canResumeHover(), let pointerTarget = hover.target {
                    handleTabHover(pointerTarget, isHovering: true)
                } else {
                    // An outside click can invalidate a previously entered target mid-landing.
                    clearHoverImmediately()
                }
            }
        }
    }

    private func updateSessionDragState(_ dragging: Bool) {
        if dragging {
            clearHoverImmediately()
        }
        isTabDragActive = dragging
        syncDragState()
    }

    private func updateDropTarget(noteID: NoteID, isTargeted: Bool) {
        if isTargeted {
            clearHoverImmediately()
            dropTargetID = noteID
        } else if dropTargetID == noteID {
            dropTargetID = nil
        }
        syncDragState()
    }

    private func syncDragState() {
        onDragStateChanged(isTabDragActive || dropTargetID != nil)
    }
}

/// A single cancellable request owns the preview and its deferred content fetch.
@MainActor
final class DeckTabHover {
    struct Target: Equatable {
        let id: NoteID
        let isPreview: Bool
    }

    private(set) var target: Target?
    private var pending: Task<Void, Never>?

    func track(_ next: Target?) {
        pending?.cancel()
        pending = nil
        target = next
    }

    func resume(_ action: @escaping (Target) -> Void) {
        guard let target else { return }
        pending?.cancel()
        pending = Task { @MainActor [weak self] in
            guard !Task.isCancelled, self?.target == target else { return }
            action(target)
        }
    }

    func enter(_ next: Target, active: NoteID?, canSwitch: @escaping () -> Bool,
               show: @escaping (NoteID?) -> Void, prefetch: @escaping (NoteID) -> Void) {
        track(next)
        // Pull the first sheet immediately. Once open, keep it in place
        // while the pointer crosses a seam or skims a row on its way past.
        let switching = active != nil && active != next.id
        let start = ContinuousClock.now
        pending = Task { @MainActor [weak self] in
            do {
                if switching {
                    try await Task.sleep(until: start + .milliseconds(65), clock: .continuous)
                    guard self?.target == next, !Task.isCancelled, canSwitch() else { return }
                    show(next.id)
                }
                try await Task.sleep(until: start + .milliseconds(160), clock: .continuous)
                guard self?.target == next, !Task.isCancelled else { return }
                prefetch(next.id)
            } catch { return }
        }
        if !switching { show(next.id) }
    }

    func leave(_ previous: Target, show: @escaping (NoteID?) -> Void) {
        // The strip and the extended paper have separate tracking regions.
        // An old exit can arrive after the newer entry.
        guard target == previous else { return }
        track(nil)
        pending = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            guard let self, target == nil, !Task.isCancelled else { return }
            show(nil)
        }
    }
}
