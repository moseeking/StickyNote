import AppKit
import Observation
import SwiftUI

/// AppKit coordinator owning the screen-edge `DeckPanel`, hover tracking, screen-change adaptation,
/// context-menu tracking, and outside-click dismissal while keeping all phase logic inside `DeckStateMachine`.
@MainActor
final class DeckController {
    let stateMachine: DeckStateMachine
    let presentationState: DeckPresentationState

    var onRequestDetachToFloating: ((NoteID, CGPoint?) -> Void)?
    var onRequestLiveDetachDrag: ((NoteID, HeaderDetachDragContext) -> HeaderDetachDragHandoff?)?
    var onRequestFocusFloatingNote: ((NoteID) -> Void)?
    var onRequestNewNote: ((DeckPadLift?) -> Void)?
    var onRefreshWorkspace: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    var onQuit: (() -> Void)?

    private let workspaceStore: WorkspaceStore
    private let themeManager: ThemeManager
    private let appSettings: AppSettings

    private var transfer: DeckTransfer?
    private var workspaceTurn: WorkspaceTurn?
    private(set) var reservedWorkspaceTurn: WorkspaceTurn?
    private weak var floatingWindows: FloatingWindowManager?
    private(set) var panel: DeckPanel?
    private var setTrackingSuppressed: ((Bool) -> Void)?
    private var globalClickMonitor: Any?
    private var localClickMonitor: Any?
    private var screenChangeObserver: NSObjectProtocol?
    private var menuBeginObserver: NSObjectProtocol?
    private var menuEndObserver: NSObjectProtocol?
    private var activeTrackedMenus: Set<ObjectIdentifier> = []
    private var previewShrinkTask: Task<Void, Never>?
    private var isObservingState = false
    private var observationGeneration = 0
    private var previousPhase: DeckPhase
    private var previousPreviewExpanded = false
    private var isPanelCanvasWidenedForPreview = false
    private var lastObservedScale: Double
    private var lastObservedFolderID: NoteFolderID?
    private var lastObservedExpandedNotePinned: Bool?
    private var foldingCanvas: UUID?
    private var overflowAnimation: UUID?
    private var editorStrip: CGRect?

    init(
        workspaceStore: WorkspaceStore,
        themeManager: ThemeManager,
        appSettings: AppSettings,
        stateMachine: DeckStateMachine? = nil
    ) {
        self.workspaceStore = workspaceStore
        self.themeManager = themeManager
        self.appSettings = appSettings
        self.presentationState = DeckPresentationState(displayedEdge: appSettings.deckEdge)

        let resolvedMachine = stateMachine ?? DeckStateMachine(restStyle: appSettings.deckRestStyle)
        resolvedMachine.isNotePinned = { [weak workspaceStore] noteID in
            workspaceStore?.note(for: noteID)?.isPinned ?? false
        }
        self.stateMachine = resolvedMachine
        self.previousPhase = resolvedMachine.phase
        self.lastObservedScale = appSettings.deckScale
        self.lastObservedFolderID = workspaceStore.activeFolderID

        workspaceStore.onPrepareWorkspaceSwitch = { [weak self] in
            await self?.reserveWorkspaceCanvas()?.waitForDisplay()
        }
        workspaceStore.onWillSwitchWorkspace = { [weak self] in
            self?.prepareWorkspaceTurn()
        }
        workspaceStore.onDraftNotePromoted = { [weak self] draftID, realID in
            self?.handleDraftNotePromoted(from: draftID, to: realID)
        }
    }

    isolated deinit {
        removeMonitors()
    }

    /// Creates (if needed) and displays the screen-edge panel.
    func show() {
        if panel == nil {
            buildPanel()
            installMonitors()
            startObservingState()
        }

        updatePanelGeometry()
        panel?.orderFrontRegardless()
        panel?.recheckPointer?()
    }

    private func cancelPanelTransitions() {
        panel?.invalidateTracking()
        releaseWorkspaceCanvas()
        finishWorkspaceTurn()
        floatingWindows?.cancelPaperReturns()
        panel?.tabFlight?.finish()
        presentationState.presentedEditorID = nil
        finishTransfer()
    }

    /// Hides the panel without destroying state.
    func hide() {
        cancelPanelTransitions()
        panel?.orderOut(nil)
    }

    private func cancelPreviewShrink() {
        previewShrinkTask?.cancel()
        previewShrinkTask = nil
    }

    private func resetPreview() {
        cancelPreviewShrink()
        presentationState.hoveredTabNoteID = nil
        previousPreviewExpanded = false
        isPanelCanvasWidenedForPreview = false
    }

    /// Toggles the edge deck between its resting state and fanned/expanded states.
    func toggleDeck() {
        panel?.invalidateTracking()
        finishWorkspaceTurn()
        if panel == nil { show() }
        resetPreview()

        let waking = stateMachine.phase == .rest
        if waking {
            stateMachine.collapseToFan()
        } else if stateMachine.phase.isFanned, appSettings.deckRestStyle == .alwaysOpen,
                  let firstNote = workspaceStore.notes.first {
            openNote(firstNote.id)
            return
        } else {
            stateMachine.collapseToRest()
        }
        syncPanelKeyFocus(for: stateMachine.phase)
        updatePanelGeometry()
        if waking {
            panel?.orderFrontRegardless()
            scheduleDeckWakeSync()
        }
    }

    /// Detached notes leave a folded tab that brings the existing window forward.
    func setFloatingNoteIDs(_ ids: Set<NoteID>) {
        presentationState.floatingNoteIDs = ids
        validateCapturedRows()
    }

    private func validateCapturedRows() {
        let ids = presentationState.floatingNoteIDs
        panel?.tabFlight?.cancelIfDisplaced(in: workspaceStore.notes, detached: ids)
        floatingWindows?.cancelDisplacedReturns()
        if transfer?.matches(workspaceStore.notes, detached: ids) == false { finishTransfer() }
    }

    /// Opens a note in the deck (or focuses its existing floating window if already detached).
    func openNote(_ noteID: NoteID, from lift: DeckPadLift? = nil, paperFrame: CGRect = .null) {
        panel?.invalidateTracking()
        finishWorkspaceTurn()
        panel?.tabFlight?.finish()
        if presentationState.floatingNoteIDs.contains(noteID) {
            setHoveredTab(nil)
            onRequestFocusFloatingNote?(noteID)
            return
        }
        // The receiving tabs are about to disappear. A returning copy of
        // this sheet must not fly over the newly opened editor.
        floatingWindows?.cancelPaperReturns()

        // Measure the stationary, clipped hit area before the fan unmounts.
        // A lifted preview can be much taller than the selected strip.
        let strip = lift == nil && stateMachine.phase.isFanned ? visibleStrip(for: noteID) : nil
        let count = workspaceStore.notes.count
        let visibleCount = presentationState.isShowingAllTabs ? count : min(count, appSettings.deckTabLimit)
        editorStrip = visibleCount > AppSettings.defaultDeckTabLimit ? strip : nil
        let opening = strip.flatMap { tabOpening(for: noteID, strip: $0, paperFrame: paperFrame) }
        CATransaction.begin()
        defer { CATransaction.commit() }
        resetPreview()
        if let lift, let panel, stateMachine.phase == .fanned {
            presentationState.padTransition = DeckPadTransition(
                lift: lift, fan: panel.frame, editor: targetFrame(for: .expanded(noteID))
            )
        } else {
            presentationState.padTransition = nil
        }
        stateMachine.openNote(noteID)
        previousPhase = stateMachine.phase
        syncPanelKeyFocus(for: stateMachine.phase)
        updatePanelGeometry()
        panel?.makeKeyAndOrderFront(nil)
        if let opening, let panel, let page = PaperSnapshot.capture(panel, region: editorPage(in: panel)) {
            panel.tabFlight = NotePaperFlight.transition(opening, in: panel, page: page)
        }
    }

    /// Creates an optimistic sticky note in 0ms and opens it immediately for zero-lag typing
    /// while Apple Notes creation completes seamlessly in the background.
    func createAndOpenNewNote(from lift: DeckPadLift? = nil) {
        if panel == nil {
            show()
        }
        guard let draft = workspaceStore.beginOptimisticNoteCreation() else { return }
        openNote(draft.id, from: lift)
    }

    /// Synchronously collapses an expanded note right away (used during `.eventTracking` live header tear-off
    /// so `DeckPanel` shrinks immediately behind the detached floating window instead of waiting for mouse-up).
    func collapseExpandedNoteImmediately(for noteID: NoteID) {
        presentationState.presentedEditorID = nil
        stateMachine.setDragging(false)
        stateMachine.noteWasRemoved(noteID)
        reconcileObservedState()
    }

    /// Tears down monitors, timers, and the underlying `DeckPanel`.
    func teardown() {
        cancelPanelTransitions()
        isObservingState = false
        observationGeneration += 1
        cancelPreviewShrink()
        stateMachine.invalidateTimers()
        activeTrackedMenus.removeAll()
        foldingCanvas = nil
        presentationState.presentedFan = nil
        overflowAnimation = nil
        presentationState.overflowLayout = nil

        removeMonitors()

        panel?.onRequestCloseExpanded = nil
        panel?.onTogglePin = nil
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
        setTrackingSuppressed = nil
        isPanelCanvasWidenedForPreview = false
    }

    // MARK: - Private Setup

    private func buildPanel() {
        let initialFrame = computeTargetFrame()
        let deckPanel = DeckPanel(contentRect: initialFrame)
        deckPanel.stateMachine = stateMachine
        deckPanel.shortcutSettings = appSettings
        deckPanel.onTogglePin = { [weak self] in
            guard let self, let id = stateMachine.phase.expandedNoteID else { return }
            workspaceStore.togglePin(for: id)
        }
        deckPanel.applyWindowLevel(showOverFullScreen: appSettings.showOverFullScreenApps)
        deckPanel.onRequestCloseExpanded = { [weak self] in
            guard let self, self.stateMachine.phase.expandedNoteID != nil else { return }
            self.stateMachine.collapseToFan()
        }

        let rootView = DeckRootView(
            stateMachine: stateMachine,
            presentationState: presentationState,
            onOpenNote: { [weak self] noteID, frame in
                self?.openNote(noteID, paperFrame: frame)
            },
            onCreateNote: { [weak self] lift in
                self?.onRequestNewNote?(lift)
            },
            onToggleShowAll: { [weak self] in self?.toggleOverflow() },
            onFanScrolled: { [weak self] in
                guard let self, self.stateMachine.phase.isFanned else { return }
                // Folding changes the scroll offset every frame. Only rows
                // inside the viewport move with it, not the footer button.
                self.floatingWindows?.cancelPaperReturns(keeping: self.isFoldedInStack)
            },
            onFinishPadTransition: { [weak self] in
                guard let self, self.presentationState.padTransition != nil else { return }
                self.presentationState.padTransition = nil
                self.updatePanelGeometry()
            },
            onRefreshWorkspace: { [weak self] in
                self?.onRefreshWorkspace?()
            },
            onDetachToFloating: { [weak self] noteID, screenPoint in
                self?.onRequestDetachToFloating?(noteID, screenPoint)
            },
            onBeginHeaderDetachDrag: { [weak self] noteID, context in
                self?.onRequestLiveDetachDrag?(noteID, context)
            },
            onHoverTabChanged: { [weak self] hoveredID in
                self?.setHoveredTab(hoveredID)
            },
            onSortingChanged: { [weak self] active in
                guard let self else { return }
                let wasSorting = self.presentationState.isSortingTab
                self.presentationState.isSortingTab = active
                if wasSorting && !active {
                    // Tracking can consume an exit or deliver it before the
                    // landing installs its temporary hover preview.
                    if !self.stateMachine.isPointerInside { self.presentationState.hoveredTabNoteID = nil }
                    self.panel?.recheckPointer?()
                }
                // The local tracking loop runs before the next main-actor task.
                // Grow the canvas now, including drags that beat hover entry.
                if active, self.stateMachine.phase.isFanned {
                    self.cancelPreviewShrink()
                    self.updatePanelGeometry()
                }
            },
            onMoveDeck: { [weak self] point, grab, screen, finished in
                self?.moveDeck(point, grab: grab, screen: screen, finished: finished)
            },
            onOpenSettings: { [weak self] in
                self?.onOpenSettings?()
            },
            onQuit: { [weak self] in
                self?.onQuit?()
            }
        )
        .environment(workspaceStore)
        .environment(themeManager)
        .environment(appSettings)
        .modifier(AppLocaleModifier())

        let hostingView = DeckHostingView(rootView: rootView)
        // The panel geometry owns both dimensions, even during a root swap.
        hostingView.sizingOptions = []
        setTrackingSuppressed = { [weak hostingView] suppressed in
            hostingView?.isSuppressingTrackingUpdates = suppressed
        }
        deckPanel.recheckPointer = { [weak hostingView] in
            hostingView?.scheduleHoverReconciliation()
        }
        hostingView.pointerState = stateMachine
        hostingView.onPointerHoverChanged = { [weak self] isInside in
            guard let self else { return }
            if isInside {
                let wasRest = self.stateMachine.phase == .rest
                let wasPointerInside = self.stateMachine.isPointerInside
                self.stateMachine.pointerEnteredDeck()
                // Synchronously resize the panel in the same CATransaction as `.rest -> .fanned`
                // so the fanned tabs never render 1 frame clipped inside the narrow rest slit.
                if wasRest && self.stateMachine.phase == .fanned {
                    self.previousPhase = .fanned
                    self.updatePanelGeometry()
                }
                if wasRest || !wasPointerInside {
                    self.scheduleDeckWakeSync()
                }
            } else {
                self.panel?.hoveredControl = nil
                if !self.stateMachine.isContextMenuOpen {
                    self.presentationState.hoveredTabNoteID = nil
                }
                self.stateMachine.pointerExitedDeck()
            }
        }

        deckPanel.contentView = hostingView
        panel = deckPanel
    }

    private func removeMonitors() {
        if let globalClickMonitor { NSEvent.removeMonitor(globalClickMonitor) }
        if let localClickMonitor { NSEvent.removeMonitor(localClickMonitor) }
        globalClickMonitor = nil
        localClickMonitor = nil

        for case let observer? in [screenChangeObserver, menuBeginObserver, menuEndObserver] {
            NotificationCenter.default.removeObserver(observer)
        }
        screenChangeObserver = nil
        menuBeginObserver = nil
        menuEndObserver = nil
    }

    private func installMonitors() {
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            // Capture click coordinates synchronously before hopping to MainActor.
            let clickLocation = NSEvent.mouseLocation
            Task { @MainActor [weak self] in
                guard let self, let panel = self.panel else { return }
                if !self.containsInPanelOrChildren(clickLocation, panel: panel) {
                    if !self.stateMachine.isContextMenuOpen {
                        self.presentationState.hoveredTabNoteID = nil
                    }
                    self.stateMachine.clickedOutsideDeck()
                }
            }
        }

        // Also catch clicks inside StickyNote's own windows (Settings, Onboarding, Floating Notes)
        // while excluding child popover windows (e.g. the colour swatch picker attached to DeckPanel).
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            let clickLocation = event.window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
            if let self, let panel = self.panel,
               !self.isPanelOrChildWindow(event.window, of: panel),
               !self.stateMachine.isContextMenuOpen,
               !self.containsInPanelOrChildren(clickLocation, panel: panel) {
                self.presentationState.hoveredTabNoteID = nil
                self.stateMachine.clickedOutsideDeck()
            }
            return event
        }

        screenChangeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.screenParametersDidChange()
            }
        }

        // Handle NSMenu tracking synchronously during modal menu run loops, tracking nested submenus by identity.
        menuBeginObserver = NotificationCenter.default.addObserver(
            forName: NSMenu.didBeginTrackingNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            guard let menu = notification.object as? NSMenu else { return }
            let menuID = ObjectIdentifier(menu)
            MainActor.assumeIsolated {
                guard let self else { return }
                self.activeTrackedMenus.insert(menuID)
                self.stateMachine.setContextMenuOpen(true)
            }
        }

        menuEndObserver = NotificationCenter.default.addObserver(
            forName: NSMenu.didEndTrackingNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            guard let menu = notification.object as? NSMenu else { return }
            let menuID = ObjectIdentifier(menu)
            MainActor.assumeIsolated {
                guard let self else { return }
                self.activeTrackedMenus.remove(menuID)
                let hasActiveMenus = !self.activeTrackedMenus.isEmpty
                self.stateMachine.setContextMenuOpen(hasActiveMenus)
                if !hasActiveMenus {
                    self.panel?.reconcileControlHover()
                    if !self.stateMachine.isPointerInside {
                        self.presentationState.hoveredTabNoteID = nil
                    }
                }
            }
        }
    }

    private func startObservingState() {
        guard !isObservingState else { return }
        isObservingState = true
        observationGeneration += 1
        trackObservableChanges(generation: observationGeneration)
    }

    private func trackObservableChanges(generation: Int) {
        guard isObservingState, observationGeneration == generation else { return }

        withObservationTracking {
            _ = stateMachine.phase
            _ = stateMachine.isDragging
            _ = presentationState.isShowingAllTabs
            _ = presentationState.isSortingTab
            _ = presentationState.hoveredTabNoteID
            _ = workspaceStore.notes
            _ = workspaceStore.activeFolderID
            _ = workspaceStore.isSwitchingWorkspace
            _ = appSettings.deckEdge
            _ = appSettings.deckRestStyle
            _ = appSettings.deckTabLimit
            _ = appSettings.deckScale
            _ = appSettings.deckPosition
            _ = appSettings.showOverFullScreenApps
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObservingState, self.observationGeneration == generation else { return }
                self.reconcileObservedState()
                self.trackObservableChanges(generation: generation)
            }
        }
    }

    /// Never composite paper captured for a previous workspace, display or scale.
    func screenParametersDidChange() {
        discardOldRail()
        releaseWorkspaceCanvas()
        foldingCanvas = nil
        editorStrip = nil
        updatePanelGeometry()
    }

    private func discardOldRail(keepingWorkspaceTurn: Bool = false) {
        if !keepingWorkspaceTurn { finishWorkspaceTurn() }
        panel?.tabFlight?.finish()
        finishTransfer()
        floatingWindows?.cancelPaperReturns()
        overflowAnimation = nil
        presentationState.overflowLayout = nil
        presentationState.landing = nil
    }

    private func reconcileObservedState() {
        // A full-height rail can keep its frame while every slot moves.
        let switchedFolder = lastObservedFolderID != workspaceStore.activeFolderID
        let staged = workspaceTurn?.isAnimating == false
        let scaleChanged = lastObservedScale != appSettings.deckScale
        // The live scroll view repositions itself on zoom. While an editor
        // or clip replaces it, preserve the same fractional row for remount.
        let oldEdge = presentationState.displayedEdge
        let edge = appSettings.deckEdge
        if switchedFolder || scaleChanged || oldEdge != edge {
            foldingCanvas = nil
        }
        if !switchedFolder, presentationState.presentedFan != true, scaleChanged || oldEdge != edge {
            let offset = presentationState.fanScrollOffset
            let row = oldEdge == .bottom ? offset.x / DeckGeometry.bottomTabStep : offset.y / DeckGeometry.tabStep
            let scaled = row * appSettings.deckScale / lastObservedScale
            presentationState.fanScrollOffset = edge == .bottom
                ? CGPoint(x: scaled * DeckGeometry.bottomTabStep, y: 0)
                : CGPoint(x: 0, y: scaled * DeckGeometry.tabStep)
        }
        if switchedFolder || scaleChanged || staged {
            lastObservedScale = appSettings.deckScale
            discardOldRail(keepingWorkspaceTurn: staged && !scaleChanged)
        }
        updateTransferState()
        if switchedFolder {
            lastObservedFolderID = workspaceStore.activeFolderID
            resetPreview()
            presentationState.fanScrollOffset = .zero
            presentationState.isReturningToStackStart = false
            presentationState.isShowingAllTabs = false
        }

        validateCapturedRows()
        if let layout = presentationState.overflowLayout,
           layout.tabLimit != appSettings.deckTabLimit || layout.edge != appSettings.deckEdge {
            overflowAnimation = nil
            presentationState.overflowLayout = nil
        }
        if workspaceStore.notes.count <= appSettings.deckTabLimit, presentationState.isShowingAllTabs {
            presentationState.isReturningToStackStart = false
            presentationState.isShowingAllTabs = false
        }

        // Collapse a ghost expanded note if it was deleted, archived, or belonged to another folder.
        if case .expanded(let expandedID) = stateMachine.phase,
           workspaceStore.note(for: expandedID) == nil {
            stateMachine.noteWasRemoved(expandedID)
        }

        if stateMachine.phase != .fanned || stateMachine.isDragging {
            if presentationState.hoveredTabNoteID != nil {
                presentationState.hoveredTabNoteID = nil
            }
        } else if let hoveredID = presentationState.hoveredTabNoteID,
                  workspaceStore.note(for: hoveredID) == nil {
            presentationState.hoveredTabNoteID = nil
        }

        stateMachine.setRestStyle(appSettings.deckRestStyle)
        panel?.applyWindowLevel(showOverFullScreen: appSettings.showOverFullScreenApps)

        let currentPhase = stateMachine.phase
        if case .expanded(let expandedID) = currentPhase {
            let isPinned = workspaceStore.note(for: expandedID)?.isPinned ?? false
            if lastObservedExpandedNotePinned != isPinned {
                lastObservedExpandedNotePinned = isPinned
                stateMachine.reconcilePinState()
            }
        } else {
            lastObservedExpandedNotePinned = nil
        }

        syncPanelKeyFocus(for: currentPhase)

        // When widening the transparent canvas for a hovered preview card, expand the panel immediately so
        // SwiftUI's spring slide-out animation glides smoothly across the canvas without edge clipping.
        // When retracting back to the slim spine, defer shrinking the transparent canvas until the spring settles.
        let isPreviewExpanded = currentPhase == .fanned
            && (presentationState.isSortingTab || presentationState.hoveredTabNoteID != nil)
        let isRetractingPreviewOnly = currentPhase == previousPhase && previousPreviewExpanded && !isPreviewExpanded

        if isRetractingPreviewOnly {
            previewShrinkTask?.cancel()
            previewShrinkTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(360))
                } catch {
                    return
                }
                guard let self, !Task.isCancelled else { return }
                self.previewShrinkTask = nil
                self.isPanelCanvasWidenedForPreview = false
                self.updatePanelGeometry()
            }
        } else if currentPhase != .fanned || isPreviewExpanded || previewShrinkTask == nil {
            cancelPreviewShrink()
            isPanelCanvasWidenedForPreview = isPreviewExpanded
        }
        // Only defer width reduction. A grip drag can begin in the same
        // observation cycle as hover exit and must move the panel immediately.
        updatePanelGeometry()
        previousPreviewExpanded = isPreviewExpanded

        // Only claim key focus when transitioning INTO `.expanded` (never steal focus from Settings).
        if case .expanded = currentPhase, currentPhase != previousPhase {
            panel?.makeKeyAndOrderFront(nil)
        }
        previousPhase = currentPhase
        if staged { startWorkspaceTurn() }
    }

    /// A slow folder read after dismissing the menu must not start a second,
    /// competing auto-collapse. Explicit clicks still interrupt a turn.
    private func updateTransferState() {
        if workspaceStore.isSwitchingWorkspace {
            reserveWorkspaceCanvas()
        } else {
            releaseWorkspaceCanvas()
        }
        let busy = workspaceStore.isSwitchingWorkspace || workspaceTurn != nil || transfer != nil
        if busy != stateMachine.isTransferring { stateMachine.setTransferring(busy) }
    }

    private func workspaceFace(in panel: DeckPanel, fanned: Bool) -> WorkspaceTurn.Face? {
        presentationState.capturingWorkspace = true
        defer { presentationState.capturingWorkspace = false }
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()
        return WorkspaceTurn.Face(panel: panel, edge: presentationState.displayedEdge,
                                  scale: appSettings.deckScale, fanned: fanned)
    }

    private var workspacePanel: DeckPanel? {
        guard let panel, panel.isVisible, workspaceStore.activeFolderID != nil,
              !stateMachine.isDragging, transfer == nil,
              !(stateMachine.phase.isRest && appSettings.deckRestStyle == .hidden),
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return nil }
        return panel
    }

    // Warm only the empty surface while the folder loads. The live paper
    // stays editable and its snapshot is taken at the actual switch.
    @discardableResult
    private func reserveWorkspaceCanvas() -> WorkspaceTurn? {
        guard workspaceTurn == nil, let panel = workspacePanel else { return nil }
        let edge = presentationState.displayedEdge
        let rail = targetFrame(for: .fanned, showAll: false, count: appSettings.deckTabLimit + 1)
        if let reserved = reservedWorkspaceTurn, reserved.fits(panel: panel, rail: rail, edge: edge) {
            return reserved
        }
        releaseWorkspaceCanvas()
        let turn = WorkspaceTurn(panel: panel, rail: rail, edge: edge)
        reservedWorkspaceTurn = turn
        return turn
    }

    private func releaseWorkspaceCanvas() {
        reservedWorkspaceTurn?.close()
        reservedWorkspaceTurn = nil
    }

    private func prepareWorkspaceTurn() {
        guard let panel = workspacePanel else { releaseWorkspaceCanvas(); return }
        if let workspaceTurn {
            workspaceTurn.holdCurrentFrame()
            return
        }
        guard let turn = reserveWorkspaceCanvas() else { return }
        reservedWorkspaceTurn = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer {
            CATransaction.commit()
            // The store replaces the rows as soon as this callback returns.
            // Commit the cover before AppKit can move or resize the live panel.
            CATransaction.flush()
        }
        // Dismissing a menu clears the hover ID before the preview spring
        // finishes. Keep the whole sheet together until the canvas shrinks.
        let fanned = stateMachine.phase.isFanned && !isPanelCanvasWidenedForPreview
            && presentationState.hoveredTabNoteID == nil && foldingCanvas == nil
        let old = workspaceFace(in: panel, fanned: fanned)
        guard let old else { turn.close(); return }
        turn.mount(panel: panel, from: old)
        workspaceTurn = turn
        updateTransferState()
        panel.onInterruptTransfer = { [weak self] in self?.finishWorkspaceTurn() }
    }

    private func startWorkspaceTurn() {
        guard let workspaceTurn else { return }
        guard let panel, panel.isVisible, !stateMachine.isDragging,
              workspaceTurn.edge == presentationState.displayedEdge, transfer == nil else {
            finishWorkspaceTurn()
            return
        }
        // Capture the incoming papers without presenting the new workspace
        // on the live panel before its entrance.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()
        panel.contentView?.alphaValue = 1
        let incoming = workspaceFace(in: panel, fanned: stateMachine.phase.isFanned)
        panel.contentView?.alphaValue = 0
        let started = workspaceTurn.start(to: incoming, scale: appSettings.deckScale) { [weak self] in
            self?.finishWorkspaceTurn()
        }
        CATransaction.commit()
        // The fallback handoff must be able to flush the live panel before closing its cover.
        if !started { finishWorkspaceTurn() }
    }

    private func finishWorkspaceTurn() {
        guard let workspaceTurn else { return }
        self.workspaceTurn = nil
        panel?.onInterruptTransfer = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        panel?.contentView?.layoutSubtreeIfNeeded()
        panel?.contentView?.alphaValue = 1
        panel?.displayIfNeeded()
        workspaceTurn.conceal()
        CATransaction.commit()
        // Order the temporary window out only after the live rail is visible.
        CATransaction.flush()
        workspaceTurn.close()
        updateTransferState()
    }

    /// The new window seeds its editor from the cache before the old
    /// one resigns key. Finish any marked text while it still owns the note.
    private func commitExpandedEditor(_ id: NoteID) {
        let resolved = workspaceStore.resolvedNoteID(for: id)
        guard let panel, panel.currentExpandedNoteID == resolved,
              workspaceStore.note(for: resolved) != nil else { return }
        if let editor = panel.firstResponder as? RichNoteNSTextView, editor.hasMarkedText() {
            editor.unmarkText()
        }
        workspaceStore.commitPendingEditorEdits(for: resolved)
    }

    private func syncPanelKeyFocus(for phase: DeckPhase) {
        guard let panel else { return }
        let expandedID = phase.expandedNoteID
        if expandedID != nil && expandedID != panel.currentExpandedNoteID { panel.tabFlight?.finish() }
        let shouldAllowKey = expandedID != nil
        if let current = panel.currentExpandedNoteID, current != expandedID {
            commitExpandedEditor(current)
        }
        panel.currentExpandedNoteID = expandedID
        panel.allowsKeyFocus = shouldAllowKey

        // Relinquish key window status immediately when collapsing out of `.expanded` so typing & shortcuts
        // return to the user's frontmost application instead of staying trapped on the collapsed deck.
        if !shouldAllowKey && panel.isKeyWindow {
            if let textView = panel.firstResponder as? NSTextView, textView.hasMarkedText() {
                textView.unmarkText()
            }
            panel.endEditing(for: nil)
            if presentationState.presentedEditorID == nil { releaseKeyWindow(panel) }
        }
    }

    private func releaseKeyWindow(_ panel: DeckPanel) {
        guard panel.isKeyWindow else { return }
        panel.orderOut(nil)
        panel.orderFrontRegardless()
    }

    // While the stack is lifted the persisted edge stays put. Changing it on
    // every pointer sample would tear down the native drag target mid-flight.
    private func moveDeck(_ point: CGPoint, grab: CGSize, screen: CGRect, finished: Bool) {
        guard let panel, stateMachine.phase == .fanned else { return }
        if transfer?.isLanding == true { finishTransfer() }
        let current = appSettings.deckEdge
        let edge = DeckGeometry.dockEdge(at: point, in: screen, current: transfer?.destination ?? current)
        let scale = appSettings.deckScale
        let distance: CGFloat = switch current {
        case .left: point.x - screen.minX
        case .right: screen.maxX - point.x
        case .bottom: point.y - screen.minY
        }
        if transfer == nil, edge != current || distance > DeckGeometry.padSize(scale: scale).width + 12 {
            beginTransfer(from: current, panel: panel, screen: screen)
        }
        if let transfer {
            transfer.destination = edge
            transfer.follow(point)
            guard finished else { return }
        }

        let size = DeckGeometry.panelFrame(
            for: .fanned, edge: edge, restStyle: appSettings.deckRestStyle, scale: scale,
            noteCount: workspaceStore.notes.count, isShowingAllTabs: presentationState.isShowingAllTabs,
            tabLimit: appSettings.deckTabLimit, visibleFrame: screen
        ).size
        let sameAxis = (current == .bottom) == (edge == .bottom)
        let offset = sameAxis ? (edge == .bottom ? grab.width : grab.height) : DeckGeometry.gripHeight(scale: scale) / 2
        if current != edge { appSettings.deckEdge = edge }
        appSettings.deckPosition = DeckGeometry.position(at: point, grab: offset, edge: edge, size: size, in: screen)
        if finished, transfer != nil {
            presentationState.displayedEdge = edge
            // Layout retires inactive drags. The release now belongs to the flight.
            landTransfer()
            updatePanelGeometry()
        }
    }

    private func beginTransfer(from edge: DeckEdge, panel: DeckPanel, screen: CGRect) {
        finishWorkspaceTurn()
        guard panel.isVisible, !workspaceStore.notes.isEmpty,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        floatingWindows?.cancelPaperReturns()
        transfer = DeckTransfer(panel: panel, screen: screen, edge: edge, scale: appSettings.deckScale)
        if transfer != nil {
            updateTransferState()
            // Only interrupt an already-released landing flight on scroll/click so accidental
            // Magic Mouse scrolls or right-clicks mid-drag cannot fight an active Grip drag.
            panel.onInterruptTransfer = { [weak self] in
                guard let self, self.transfer?.isLanding == true else { return }
                self.finishTransfer()
            }
            panel.onCancelTransfer = { [weak self] in
                self?.finishTransfer()
            }
            transfer?.onOrphanedDrag = { [weak self, weak panel, weak transfer] shouldCommit in
                guard let transfer, self?.transfer === transfer else { return }
                if shouldCommit, let finishDrag = panel?.activeDragFinisher {
                    finishDrag()
                } else if let cancelDrag = panel?.activeDragCanceller {
                    cancelDrag()
                } else {
                    self?.finishTransfer()
                }
            }
        }
    }

    private func landTransfer() {
        guard let transfer else { return }
        transfer.land { [weak self, weak transfer] in
            guard let self, let transfer, self.transfer === transfer else { return }
            self.finishTransfer()
        }
    }

    private func finishTransfer() {
        guard let transfer else { return }
        self.transfer = nil
        panel?.onInterruptTransfer = nil
        panel?.onCancelTransfer = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        panel?.contentView?.alphaValue = 1
        panel?.contentView?.layoutSubtreeIfNeeded()
        panel?.displayIfNeeded()
        transfer.close()
        CATransaction.commit()
        updateTransferState()
    }

    /// Lay out the small stack at its original screen coordinates inside the
    /// large canvas. SwiftUI then reveals the extra sheets and moves the footer
    /// in one transaction. On collapse, release the canvas only after landing.
    private func toggleOverflow() {
        guard let panel, stateMachine.phase == .fanned,
              workspaceStore.notes.count > appSettings.deckTabLimit else { return }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            presentationState.isShowingAllTabs.toggle()
            return
        }
        let token = UUID()
        overflowAnimation = token
        if presentationState.overflowLayout == nil {
            let small = targetFrame(for: .fanned, showAll: false)
            let large = targetFrame(for: .fanned, showAll: true)
            let layout = DeckOverflowLayout(
                compact: small, expanded: large, edge: appSettings.deckEdge,
                scale: appSettings.deckScale, count: workspaceStore.notes.count,
                canCreate: workspaceStore.canCreateNote, tabLimit: appSettings.deckTabLimit
            )
            guard layout.visibleCount > 0 else {
                overflowAnimation = nil
                presentationState.isShowingAllTabs.toggle()
                return
            }
            presentationState.overflowLayout = layout
            resizeCanvas(panel)
            panel.contentView?.layoutSubtreeIfNeeded()
        }
        // A sheet already on its way during the scroll-back shares one
        // motion with the stack. Remove the extra stagger time in that case.
        let joining = presentationState.isShowingAllTabs && presentationState.returningNoteIDs.contains { id in
            !workspaceStore.notes.prefix(appSettings.deckTabLimit).contains { $0.id == id }
        }
        let duration = joining ? DeckOverflowLayout.foldDuration : (presentationState.overflowLayout?.duration ?? 0.4)
        presentationState.stackArrivalTime = CACurrentMediaTime() + duration
        withAnimation(.timingCurve(0.32, 0.08, 0.3, 1, duration: duration), completionCriteria: .removed) {
            presentationState.isShowingAllTabs.toggle()
        } completion: { [weak self] in
            // Shrinking the canvas synchronously here re-enters AppKit layout.
            Task { @MainActor [weak self] in
                guard let self, self.overflowAnimation == token else { return }
                self.overflowAnimation = nil
                self.presentationState.overflowLayout = nil
                self.updatePanelGeometry()
            }
        }
    }

    private func updatePanelGeometry() {
        guard let panel else { return }
        let phase = stateMachine.phase
        if workspaceTurn?.isAnimating == true, phase != previousPhase || presentationState.displayedEdge != appSettings.deckEdge {
            finishWorkspaceTurn()
        }
        if phase.expandedNoteID == nil || presentationState.displayedEdge != appSettings.deckEdge { editorStrip = nil }
        if let id = presentationState.presentedEditorID, phase.expandedNoteID == nil {
            // Once the fan is laid out the editor's NSTextView may already be
            // gone when SwiftUI calls onDisappear. Drain the last keystrokes now.
            workspaceStore.commitPendingEditorEdits(for: id)
            // Snapshot before unmounting the editor. Rebuild the actual stack
            // before measuring the receiving tab: edits can change title and order.
            CATransaction.begin()
            defer { CATransaction.commit() }
            let page = closingPage(for: id, in: panel)
            // Leave a running opening at its screen position while AppKit
            // resizes the parent and SwiftUI lays out the receiving tabs.
            let opening = panel.tabFlight
            panel.tabFlight = nil
            opening?.unlinkCanvas()
            defer { opening?.finish() }
            releaseKeyWindow(panel)
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                if phase.isFanned, stateMachine.isPointerInside, !targetFrame(for: phase).contains(NSEvent.mouseLocation) {
                    stateMachine.pointerExitedDeck()
                }
                presentationState.isReturningTab = page != nil && phase.isFanned
                presentationState.presentedEditorID = nil
                presentationState.padTransition = nil
                layoutPanel(panel, phase: phase)
                panel.contentView?.layoutSubtreeIfNeeded()
                panel.displayIfNeeded()
            }
            if let page, let closing = tabClosing(for: id, panel: panel),
               let flight = NotePaperFlight.transition(closing, in: panel, page: page,
                                                       reversing: opening, returningToFan: phase.isFanned) {
                panel.tabFlight = flight
                let receiving = destination(for: id)
                flight.onContact = { [weak self] in
                    guard let self, self.stateMachine.phase == phase,
                          self.destination(for: id) == receiving else { return }
                    self.signalLanding(of: id)
                }
                flight.onFinish = { [weak self] in self?.presentationState.isReturningTab = false }
            } else {
                presentationState.isReturningTab = false
            }
            return
        }
        presentationState.presentedEditorID = phase.expandedNoteID
        if phase.expandedNoteID == nil { presentationState.padTransition = nil }
        layoutPanel(panel, phase: phase)
    }

    private func closingPage(for id: NoteID, in panel: DeckPanel) -> PaperSnapshot? {
        guard panel.isVisible, workspaceStore.note(for: id) != nil,
              !presentationState.floatingNoteIDs.contains(id),
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return nil }
        return PaperSnapshot.capture(panel, region: editorPage(in: panel))
    }

    private func layoutPanel(_ panel: DeckPanel, phase: DeckPhase) {
        if phase != .fanned {
            panel.activeDragCanceller?()
            finishTransfer()
        } else if !stateMachine.isDragging && transfer?.isLanding == false {
            finishTransfer()
        }
        if presentationState.displayedEdge != appSettings.deckEdge {
            // Opposite paperclips can have the same vertical span.
            floatingWindows?.cancelPaperReturns()
            let edge = appSettings.deckEdge
            if transfer?.reversePickerFlight(to: edge) != true {
                finishTransfer()
                if phase == .fanned, previousPhase == .fanned, !stateMachine.isDragging,
                   let screen = panel.screen?.visibleFrame {
                    beginTransfer(from: presentationState.displayedEdge, panel: panel, screen: screen)
                    transfer?.destination = edge
                    landTransfer()
                }
            }
            presentationState.displayedEdge = edge
        }
        if overflowAnimation != nil && (phase != .fanned || stateMachine.isDragging
            || workspaceStore.notes.count <= appSettings.deckTabLimit) {
            overflowAnimation = nil
            presentationState.overflowLayout = nil
        }
        let wasOpen = presentationState.presentedFan
        let animate = panel.isVisible && workspaceTurn == nil && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let motion: Animation
        if appSettings.deckRestStyle == .hidden {
            motion = phase.isRest ? .easeIn(duration: 0.22) : .easeOut(duration: 0.28)
        } else {
            motion = phase.isRest
                ? .timingCurve(0.35, 0, 0.58, 1, duration: 0.30)
                : .timingCurve(0.38, 0, 0.46, 1, duration: DeckGeometry.foldDuration)
        }

        if phase == .rest { panel.hoveredControl = nil }
        if phase == .rest, animate {
            // The outgoing sheets must fit until SwiftUI removes them. A new
            // opening invalidates this completion, including mid-fold reversals.
            if wasOpen == true {
                // A click outside can start folding before mouse-up launches
                // a floating return. Its destination is already the folded rail.
                floatingWindows?.cancelPaperReturns(exceptAt: targetFrame(for: .rest))
                let token = UUID()
                foldingCanvas = token
                withAnimation(motion, completionCriteria: .removed) {
                    presentationState.presentedFan = false
                } completion: { [weak self] in
                    // SwiftUI can finish the fold inside NSWindow's layout pass.
                    // Resize after it unwinds, unless a new interaction took over.
                    Task { @MainActor [weak self] in
                        guard let self, self.foldingCanvas == token else { return }
                        self.foldingCanvas = nil
                        self.updatePanelGeometry()
                    }
                }
                return
            }
            if foldingCanvas != nil { return }
        }
        foldingCanvas = nil

        // Lay the capsule out at the edge of the larger canvas first. Starting
        // the animation in the resize transaction would also animate its origin.
        resizeCanvas(panel)
        let open: Bool? = phase.expandedNoteID == nil ? phase.isFanned : nil
        guard wasOpen != open else { return }
        withAnimation(animate && wasOpen == false && open == true ? motion : nil) {
            presentationState.presentedFan = open
        }
    }

    private func resizeCanvas(_ panel: DeckPanel) {
        let targetFrame = computeTargetFrame()
        guard panel.frame != targetFrame else { return }
        if workspaceTurn?.isAnimating == true { finishWorkspaceTurn() }
        // Widening the canvas for a hover preview leaves the slots in place.
        let old = panel.frame
        let alongChanged = appSettings.deckEdge == .bottom
            ? old.minX != targetFrame.minX || old.width != targetFrame.width
            : old.minY != targetFrame.minY || old.height != targetFrame.height
        if alongChanged { floatingWindows?.cancelPaperReturns(exceptAt: targetFrame) }
        if let landing = transfer?.landingFrame, landing != targetFrame { finishTransfer() }
        panel.tabFlight?.finish()
        if panel.frame.size == targetFrame.size {
            panel.setFrameOrigin(targetFrame.origin)
            panel.reconcileControlHover()
            return
        }

        // Perform frame resize + SwiftUI subtree relayout + display inside a single disabled-action
        // CATransaction so the old backing bitmap never flashes for 1 frame at the shifted `origin.x`.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        setTrackingSuppressed?(true)
        panel.setFrame(targetFrame, display: false)
        panel.contentView?.needsLayout = true
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()
        panel.reconcileControlHover()
        setTrackingSuppressed?(false)
        CATransaction.commit()
    }

    /// Widens the transparent panel canvas FIRST (while tabs remain collapsed & pixel-locked to the screen edge)
    /// and ONLY THEN activates `hoveredTabNoteID` so SwiftUI's spring pull-out never jumps or flickers.
    private func setHoveredTab(_ hoveredID: NoteID?) {
        guard hoveredID == nil || (transfer == nil && workspaceTurn == nil && presentationState.returnCandidate == nil) else { return }
        guard presentationState.hoveredTabNoteID != hoveredID else { return }
        if stateMachine.phase == .fanned, hoveredID != nil {
            cancelPreviewShrink()
            if !isPanelCanvasWidenedForPreview {
                isPanelCanvasWidenedForPreview = true
                updatePanelGeometry()
            }
            previousPreviewExpanded = true
        }
        presentationState.hoveredTabNoteID = hoveredID
    }

    private func handleDraftNotePromoted(from draftID: NoteID, to realID: NoteID) {
        if presentationState.presentedEditorID == draftID {
            presentationState.presentedEditorID = realID
        }
        if presentationState.hoveredTabNoteID == draftID {
            presentationState.hoveredTabNoteID = realID
        }
        if case .expanded(let expandedID) = stateMachine.phase, expandedID == draftID {
            stateMachine.replaceExpandedNoteID(from: draftID, to: realID)
            previousPhase = stateMachine.phase
            panel?.currentExpandedNoteID = realID
        }
    }

    /// Triggers a throttled background membership probe whenever the user wakes or hovers the edge deck
    /// so external deletions/moves in Apple Notes reflect immediately without relaunching a quit Notes.app.
    private func scheduleDeckWakeSync() {
        guard workspaceStore.permissionState == .authorized,
              workspaceStore.activeFolderID != nil else {
            return
        }
        let isNotesRunning = !NSRunningApplication
            .runningApplications(withBundleIdentifier: NotesPermissionManager.notesBundleIdentifier)
            .isEmpty
        guard isNotesRunning else { return }

        let store = workspaceStore
        Task {
            await store.checkWorkspaceChangesIfNeeded(minInterval: .seconds(1.5))
        }
    }

    private func isPanelOrChildWindow(_ window: NSWindow?, of parent: NSWindow) -> Bool {
        guard let window else { return false }
        if window === parent { return true }
        return parent.childWindows?.contains(where: { isPanelOrChildWindow(window, of: $0) }) ?? false
    }

    private func containsInPanelOrChildren(_ screenPoint: NSPoint, panel: NSWindow) -> Bool {
        if panel.frame.contains(screenPoint) { return true }
        return panel.childWindows?.contains(where: { containsInPanelOrChildren(screenPoint, panel: $0) }) ?? false
    }

    private func computeTargetFrame() -> CGRect {
        let frame = targetFrame(for: stateMachine.phase)
        guard case .expanded = stateMachine.phase, let transition = presentationState.padTransition else {
            return frame
        }
        return transition.canvas(for: frame)
    }

    private func targetFrame(for phase: DeckPhase, showAll: Bool? = nil, count: Int? = nil) -> CGRect {
        // Anchor consistently to the primary screen so focusing windows on another monitor never teleports the deck.
        let visibleFrame = (NSScreen.screens.first ?? NSScreen.main)?.visibleFrame
            ?? CGRect(x: 0, y: 0, width: 1440, height: 900)

        var frame = DeckGeometry.panelFrame(
            for: phase,
            edge: appSettings.deckEdge,
            restStyle: appSettings.deckRestStyle,
            scale: appSettings.deckScale,
            noteCount: count ?? workspaceStore.notes.count,
            isShowingAllTabs: showAll ?? (presentationState.isShowingAllTabs
                || (phase == .fanned && presentationState.overflowLayout != nil)),
            tabLimit: appSettings.deckTabLimit,
            isPreviewExpanded: phase == .fanned
                && (isPanelCanvasWidenedForPreview || presentationState.hoveredTabNoteID != nil || presentationState.isSortingTab),
            position: appSettings.deckPosition,
            visibleFrame: visibleFrame
        )
        if phase == .fanned, presentationState.isSortingTab {
            // Leave room to clear a full resting strip without retracting it.
            if appSettings.deckEdge == .bottom {
                frame.size.height += 52 * appSettings.deckScale
            } else {
                let extra = 15 * appSettings.deckScale
                if appSettings.deckEdge == .right { frame.origin.x -= extra }
                frame.size.width += extra
            }
        }
        guard phase.expandedNoteID != nil, let editorStrip else { return frame }
        return DeckGeometry.editorFrame(frame, near: editorStrip, edge: appSettings.deckEdge, in: visibleFrame)
    }
}

// MARK: - Paper handoff

extension DeckController {
    /// Capture before collapsing the expanded editor. The same handoff works
    /// for the detach button, pulling the gutter and a native drag ending.
    func connectFloatingWindows(_ floating: FloatingWindowManager) {
        floatingWindows = floating
        floating.deckLevel = { [weak self] in
            guard let panel = self?.panel, panel.isVisible else { return .floating }
            return panel.level
        }
        floating.onFloatingNotesChanged = { [weak self] in self?.setFloatingNoteIDs($0) }
        floating.returnTransition = { [weak self] id in
            guard let self, let panel = self.panel, panel.isVisible else { return nil }
            return self.tabClosing(for: id, panel: panel, floating: true)
        }
        floating.trackReturn = { [weak self] id, point in
            guard let self else { return false }
            let accepts = point.map { self.acceptsPaper(at: $0) } ?? false
            let candidate = accepts ? self.destination(for: id) : nil
            if self.presentationState.returnCandidate != candidate {
                if accepts { self.setHoveredTab(nil) }
                self.presentationState.returnCandidate = candidate
            }
            return accepts
        }
        floating.onPaperInTransit = { [weak self] id, moving in
            if moving { self?.presentationState.returningNoteIDs.insert(id) }
            else { self?.presentationState.returningNoteIDs.remove(id) }
        }
        floating.onPaperReturned = { [weak self] id in self?.signalLanding(of: id) }
        floating.onReturningChanged = { [weak self] active in self?.stateMachine.setReceivingPaper(active) }
        onRequestFocusFloatingNote = { [weak floating] in floating?.focusFloatingNote(id: $0) }
        onRequestDetachToFloating = { [weak self, weak floating] id, point in
            guard let self, let floating else { return }
            let id = workspaceStore.resolvedNoteID(for: id)
            if workspaceStore.isPendingDraftNote(id) {
                // Keep editing until the draft has a real destination. A closed or replaced
                // editor must not be detached by an old creation callback.
                Task { [weak self, workspaceStore] in
                    guard let confirmed = await workspaceStore.awaitDraftResolution(for: id),
                          let self, stateMachine.phase.expandedNoteID == confirmed else { return }
                    onRequestDetachToFloating?(confirmed, point)
                }
                return
            }
            commitExpandedEditor(id)
            let source = detachSource(id, at: point)
            floating.openFloatingNote(id: id, anchorPoint: point, source: source)
            if stateMachine.phase.expandedNoteID == id, floating.floatingNoteIDs.contains(id) {
                collapseExpandedNoteImmediately(for: id)
            }
        }
        onRequestLiveDetachDrag = { [weak self, weak floating] id, context in
            guard let self, let floating, !workspaceStore.isPendingDraftNote(id) else { return nil }
            commitExpandedEditor(id)
            let handoff = floating.openFloatingNoteForLiveDrag(
                id: id, context: context, deckEdge: appSettings.deckEdge,
                deckScale: appSettings.deckScale, source: detachSource(id, at: nil)
            )
            if handoff != nil { collapseExpandedNoteImmediately(for: id) }
            return handoff
        }
        workspaceStore.onWillRemoveNote = { [weak self, weak floating] id, kind in
            guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
            // A detached note still has a tab. Only one sheet should leave.
            if floating?.animateRemoval(of: id, kind: kind) == true { return }
            guard let self, let panel, panel.isVisible, let note = workspaceStore.note(for: id) else { return }
            let region: CGRect
            var interrupted: PaperSnapshot?
            if stateMachine.phase.expandedNoteID == id {
                interrupted = panel.tabFlight?.currentTabPage()
                panel.tabFlight?.finish()
                region = editorPage(in: panel)
            } else if stateMachine.phase.isFanned, let strip = visibleStrip(for: id, includingPreview: true) {
                region = strip
            } else {
                return
            }
            let dark = panel.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let stock = themeManager.deckPaper(for: note.color, scheme: dark ? .dark : .light,
                                               expanded: stateMachine.phase.expandedNoteID == id).surfaceFill
            NotePaperFlight.remove(kind, from: panel, region: region, stock: stock.nsColor.cgColor,
                                   interrupted: interrupted)
        }
    }

    private func editorPage(in panel: DeckPanel) -> CGRect {
        let insets = ExpandedDeckNoteView.paperInsets(edge: appSettings.deckEdge, transition: presentationState.padTransition)
        return CGRect(x: panel.frame.minX + insets.leading, y: panel.frame.minY + insets.bottom,
                      width: panel.frame.width - insets.leading - insets.trailing,
                      height: panel.frame.height - insets.top - insets.bottom)
    }

    private func tabOpening(for id: NoteID, strip: CGRect, paperFrame: CGRect) -> DeckTabTransition? {
        guard let panel, panel.isVisible, let note = workspaceStore.note(for: id),
              let fan = PaperSnapshot.capture(panel) else { return nil }
        let start = DeckTabRoute.source(paper: paperFrame, fan: fan.frame, strip: strip, edge: appSettings.deckEdge)
        return tabTransition(for: note, panel: panel, slot: start, direction: .open(fan))
    }

    private func tabClosing(for id: NoteID, panel: DeckPanel, floating: Bool = false) -> DeckTabTransition? {
        guard let index = workspaceStore.notes.firstIndex(where: { $0.id == id }) else { return nil }
        let edge = appSettings.deckEdge
        let scale = appSettings.deckScale
        let receiver = paperReceiver(for: id, index: index, panel: panel)
        let rail = floating ? receiver.rail : panel.frame
        var slot = receiver.slot
        if receiver.measured {
            // The stationary hit region is slightly wider than the paper.
            let depth = edge == .bottom ? DeckGeometry.bottomExposure(index: index, scale: scale)
                                        : DeckGeometry.sideExposure(index: index, scale: scale)
            slot = DeckTabRoute.receivingStrip(slot, in: panel.frame, edge: edge, depth: depth)
        }
        slot = slot.intersection(rail)
        guard !slot.isEmpty else { return nil }
        let local = panel.convertFromScreen(slot)
        slot = panel.convertToScreen(panel.backingAlignedRect(local, options: .alignAllEdgesNearest))
        guard !slot.isEmpty else { return nil }
        let row = receiver.measured ? visibleStrip(for: id, unclipped: true) : nil
        let placement = DeckSheetPlacement(edge: edge, scale: scale, slot: slot, row: row, rail: rail, index: index)
        var transition = tabTransition(for: workspaceStore.notes[index], panel: panel, slot: slot,
                                       direction: .close(placement, floating: floating))
        if floating && stateMachine.phase.isRest && appSettings.deckRestStyle == .pill {
            transition.compactTarget = .clip
        } else if floating && receiver.destination == .overflow {
            transition.compactTarget = .overflow
            if isFoldedInStack(id), presentationState.isReturningToStackStart || presentationState.overflowLayout != nil {
                transition.stackTravelRemaining = max(0, presentationState.stackArrivalTime - CACurrentMediaTime())
            }
        }
        if row == nil, rail == panel.frame {
            transition.receivingRail = PaperSnapshot.capture(panel)
        }
        return transition
    }

    private func tabTransition(for note: WorkspaceNote, panel: DeckPanel, slot: CGRect,
                               direction: DeckTabTransition.Direction) -> DeckTabTransition {
        let dark = panel.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let opening: Bool
        if case .open = direction { opening = true } else { opening = false }
        let tokens = themeManager.deckPaper(for: note.color, scheme: dark ? .dark : .light, expanded: opening)
        let edge = appSettings.deckEdge
        let count = presentationState.isShowingAllTabs ? workspaceStore.notes.count
            : min(workspaceStore.notes.count, appSettings.deckTabLimit)
        let last = count > 0 && workspaceStore.notes[count - 1].id == note.id
        return DeckTabTransition(direction: direction, source: slot, edge: edge, scale: appSettings.deckScale,
                                 tokens: tokens, note: note, lifted: presentationState.hoveredTabNoteID == note.id,
                                 last: last)
    }

    private func acceptsPaper(at point: CGPoint) -> Bool {
        guard let panel, panel.isVisible, stateMachine.phase.expandedNoteID == nil else { return false }
        // While the fan folds, AppKit temporarily retains its old (much larger)
        // canvas. A drop in its empty space should leave the window on the desk.
        if stateMachine.phase.isRest {
            guard appSettings.deckRestStyle != .hidden else { return false }
            return targetFrame(for: .rest).contains(point)
        }
        return DeckGeometry.paperDropZone(
            frame: panel.frame, edge: appSettings.deckEdge, scale: appSettings.deckScale,
            canCreate: workspaceStore.canCreateNote,
            hasOverflow: workspaceStore.notes.count > appSettings.deckTabLimit
        ).contains(point)
    }

    private func signalLanding(of id: NoteID) {
        guard panel?.isVisible == true, stateMachine.phase.expandedNoteID == nil,
              workspaceStore.note(for: id) != nil,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        presentationState.landing = PaperLanding(destination: destination(for: id))
    }

    private func isFoldedInStack(_ id: NoteID) -> Bool {
        let limit = appSettings.deckTabLimit
        return !presentationState.willShowAllTabs && workspaceStore.notes.count > limit
            && !workspaceStore.notes.prefix(limit).contains { $0.id == id }
    }

    private func destination(for id: NoteID) -> PaperDestination {
        if stateMachine.phase.isRest { return .clip }
        if isFoldedInStack(id) { return .overflow }
        return visibleStrip(for: id) == nil ? .overflow : .tab(id)
    }

    private func detachSource(_ id: NoteID, at pointer: CGPoint?) -> PaperSnapshot? {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let panel, panel.isVisible else { return nil }
        if stateMachine.phase.expandedNoteID == id {
            return panel.tabFlight?.currentTabPage() ?? PaperSnapshot.capture(panel)
        }
        guard let pointer else {
            guard let strip = visibleStrip(for: id) else { return nil }
            return PaperSnapshot.capture(panel, region: strip)
        }
        guard let note = workspaceStore.note(for: id) else { return nil }
        let dark = panel.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let tokens = themeManager.deckPaper(for: note.color, scheme: dark ? .dark : .light)
        let preview = DeckTabDragImageRenderer.makePreviewImage(
            title: note.displayTitle, snippet: note.displaySnippet, isLocked: note.isLocked, tokens: tokens
        )
        guard let image = preview.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return PaperSnapshot(image: image, frame: DeckTabDragImageRenderer.frame(at: pointer), isDragPreview: true)
    }

    /// AppKit knows the current clipping and scroll offset, including partial
    /// rows. Ignore the separate, transient hit area over a lifted preview.
    private func visibleStrip(for id: NoteID, includingPreview: Bool = false, unclipped: Bool = false) -> CGRect? {
        guard let panel, let root = panel.contentView else { return nil }
        func strip(in view: NSView, preview: Bool) -> CGRect? {
            if let tab = view as? DeckTabDragNSView, tab.noteID == id, tab.isPreview == preview {
                // SwiftUI can disable clipping on the hosting branch. In that
                // case visibleRect spans the entire rail, beyond tab.bounds.
                let visible = tab.bounds.intersection(tab.visibleRect)
                if !visible.isEmpty {
                    return panel.convertToScreen(tab.convert(unclipped ? tab.bounds : visible, to: nil))
                }
            }
            for child in view.subviews {
                if let rect = strip(in: child, preview: preview) { return rect }
            }
            return nil
        }
        guard let target = strip(in: root, preview: false) else { return nil }
        if includingPreview, let preview = strip(in: root, preview: true) {
            // The next sticky covers the tail of a lifted tab. Exclude that
            // strip from the snapshot so its title never goes into the bin.
            let bottom = appSettings.deckEdge == .bottom
            let overlaps = bottom ? preview.width > target.width + 1 : preview.height > target.height + 1
            return overlaps ? preview : target.union(preview)
        }
        return target
    }

    func paperSlot(for id: NoteID) -> CGRect? {
        guard let panel, panel.isVisible, let index = workspaceStore.notes.firstIndex(where: { $0.id == id }) else {
            return nil
        }
        return paperReceiver(for: id, index: index, panel: panel).slot
    }

    private func paperReceiver(for id: NoteID, index: Int, panel: DeckPanel)
        -> (slot: CGRect, rail: CGRect, destination: PaperDestination, measured: Bool) {
        let fan = stateMachine.phase.isFanned
        let expanded = presentationState.willShowAllTabs
        let folded = fan && !expanded && index >= appSettings.deckTabLimit
        // Outgoing rows still have hit views while the stack folds. Aim at
        // the final button and preserve the flight when the large canvas shrinks.
        if fan, !folded, let strip = visibleStrip(for: id) {
            return (strip, panel.frame, .tab(id), true)
        }
        let frame: CGRect
        if !fan {
            frame = targetFrame(for: .rest)
        } else if folded && (presentationState.isReturningToStackStart || presentationState.overflowLayout != nil) {
            frame = targetFrame(for: .fanned, showAll: false)
        } else {
            frame = panel.frame
        }
        let edge = appSettings.deckEdge
        let scale = appSettings.deckScale
        let fold = DeckFoldLayout(progress: fan ? 1 : 0, count: workspaceStore.notes.count, showAll: false,
                                  edge: edge, scale: scale,
                                  canvasLength: edge == .bottom ? frame.width : frame.height,
                                  canCreate: workspaceStore.canCreateNote, tabLimit: appSettings.deckTabLimit)
        let slot: CGRect
        let destination: PaperDestination
        if !fan {
            slot = fold.sheet(index)
            destination = .clip
        } else if folded || (expanded && workspaceStore.notes.count > appSettings.deckTabLimit) {
            // The expanded control also receives rows outside the scroll viewport.
            slot = fold.overflowCard(expanded: expanded)
            destination = .overflow
        } else {
            let offset = presentationState.fanScrollOffset
            slot = fold.scrollDestination(index, offset: edge == .bottom ? offset.x : offset.y)
            destination = .tab(id)
        }
        let screen: CGRect
        if edge == .bottom {
            screen = CGRect(x: frame.minX + slot.minY * scale, y: frame.minY + slot.minX * scale,
                            width: slot.height * scale, height: slot.width * scale)
        } else {
            screen = CGRect(x: edge == .right ? frame.maxX - slot.maxX * scale : frame.minX + slot.minX * scale,
                            y: frame.maxY - slot.maxY * scale, width: slot.width * scale, height: slot.height * scale)
        }
        return (screen, frame, destination, false)
    }
}
