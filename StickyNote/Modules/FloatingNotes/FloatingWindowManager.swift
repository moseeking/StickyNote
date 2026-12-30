import AppKit
import Observation
import SwiftUI

/// Manages multiple independent floating sticky note windows, synchronizing their
/// frames, pin levels, and lifecycle with `WorkspaceStore` and `AppSettings`.
@MainActor
final class FloatingWindowManager: NSObject, NSWindowDelegate {
    var onFloatingNotesChanged: ((Set<NoteID>) -> Void)?
    var deckLevel: () -> NSWindow.Level = { .floating }
    var returnTransition: ((NoteID) -> DeckTabTransition?)?
    var trackReturn: ((NoteID, CGPoint?) -> Bool)?
    var onPaperInTransit: ((NoteID, Bool) -> Void)?
    var onPaperReturned: ((NoteID) -> Void)?
    var onReturningChanged: ((Bool) -> Void)?

    private let workspaceStore: WorkspaceStore
    private let themeManager: ThemeManager
    private let appSettings: AppSettings

    private var panels: [NoteID: FloatingNotePanel] = [:]
    private var returning: [NoteID: NotePaperFlight] = [:]
    private var frameSaveTasks: [NoteID: Task<Void, Never>] = [:]
    private var screenChangeObserver: NSObjectProtocol?
    private var observationPending = false

    var floatingNoteIDs: Set<NoteID> {
        Set(panels.keys)
    }

    init(
        workspaceStore: WorkspaceStore,
        themeManager: ThemeManager,
        appSettings: AppSettings
    ) {
        self.workspaceStore = workspaceStore
        self.themeManager = themeManager
        self.appSettings = appSettings
        super.init()
    }

    isolated deinit {
        stopObservingScreens()
    }

    /// Opens a note in a floating window, or focuses its existing floating panel if already open.
    func openFloatingNote(id: NoteID, anchorPoint: CGPoint? = nil, source: PaperSnapshot? = nil) {
        let resolvedID = workspaceStore.resolvedNoteID(for: id)
        if workspaceStore.isPendingDraftNote(resolvedID) {
            let store = workspaceStore
            Task { [weak self] in
                guard let confirmedID = await store.awaitDraftResolution(for: resolvedID),
                      let self else {
                    return
                }
                self.openFloatingNote(id: confirmedID, anchorPoint: anchorPoint, source: source)
            }
            return
        }

        let id = resolvedID
        if let existing = panels[id] {
            presentInFront(existing)
            return
        }

        // Synchronously drain any buffered editor HTML encoding before detaching from EdgeDeck so
        // the new floating window never opens with stale cached content.
        workspaceStore.commitPendingEditorEdits(for: id)

        // Prevent creating ghost floating windows for deleted/archived or non-existent notes.
        guard let targetNote = workspaceStore.note(for: id) else {
            return
        }

        let savedFrame = targetNote.floatingFrame
        let visibleFrame = targetScreenVisibleFrame(near: anchorPoint, savedFrame: savedFrame)
        let existingFrames = panels.values.map(\.frame)

        let initialFrame = FloatingWindowGeometry.resolveInitialFrame(
            savedFrame: savedFrame,
            anchorPoint: anchorPoint,
            visibleFrame: visibleFrame,
            existingFrames: existingFrames
        )

        let panel = createAndPresentFloatingPanel(
            id: id,
            initialFrame: initialFrame,
            startsLanded: source != nil,
            source: source
        )
        workspaceStore.updateFloatingFrame(FloatingWindowGeometry.toNoteRect(panel.frame), for: id)
    }

    /// Opens a floating sticky note synchronously at a pixel-matched position under the user's cursor
    /// for live 120Hz tear-off dragging directly from the EdgeDeck top header strip.
    func openFloatingNoteForLiveDrag(
        id: NoteID,
        context: HeaderDetachDragContext,
        deckEdge: DeckEdge,
        deckScale: Double,
        source: PaperSnapshot? = nil
    ) -> HeaderDetachDragHandoff? {
        let resolvedID = workspaceStore.resolvedNoteID(for: id)
        // Optimistic drafts still awaiting their Apple Notes ID fall back to drop-time detachment.
        guard !workspaceStore.isPendingDraftNote(resolvedID) else {
            return nil
        }

        workspaceStore.commitPendingEditorEdits(for: resolvedID)

        if let existing = panels[resolvedID] {
            presentInFront(existing)
            let grabOffset = CGPoint(
                x: round(context.currentMouse.x - existing.frame.origin.x),
                y: round(context.currentMouse.y - existing.frame.origin.y)
            )
            return handoff(existing, at: grabOffset)
        }

        guard let targetNote = workspaceStore.note(for: resolvedID) else {
            return nil
        }

        let visibleFrame = targetScreenVisibleFrame(near: context.startMouse, savedFrame: nil)
        let placement = FloatingWindowGeometry.resolveLiveDetachPlacement(
            savedFrame: targetNote.floatingFrame,
            grabScreenPoint: context.startMouse,
            currentScreenPoint: context.currentMouse,
            headerTopY: context.headerTopY,
            sourceWindowFrame: context.sourceWindowFrame,
            deckEdge: deckEdge,
            deckScale: deckScale,
            visibleFrame: visibleFrame
        )

        let panel = createAndPresentFloatingPanel(
            id: resolvedID,
            initialFrame: placement.frame,
            startsLanded: true,
            source: source
        )
        // Lay out and display synchronously so Frame 1 renders full note text before DeckPanel collapses behind it.
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()

        return handoff(panel, at: placement.grabOffset)
    }

    private func handoff(_ panel: FloatingNotePanel, at grabOffset: CGPoint) -> HeaderDetachDragHandoff {
        HeaderDetachDragHandoff(
            window: panel,
            grabOffset: grabOffset,
            onFinishDrag: { [weak self, weak panel] release in
                guard let panel else { return }
                self?.finishLiveDetachDrag(for: panel, release: release, grabOffset: grabOffset)
            }
        )
    }

    private func createAndPresentFloatingPanel(
        id: NoteID,
        initialFrame: CGRect,
        startsLanded: Bool,
        source: PaperSnapshot?
    ) -> FloatingNotePanel {
        returning[id]?.finish()
        let panel = FloatingNotePanel(noteID: id, contentRect: initialFrame)
        panel.shortcutSettings = appSettings
        panel.onTogglePin = { [weak workspaceStore] in workspaceStore?.togglePin(for: id) }
        panel.onPaperMove = { [weak self] point in
            _ = self?.trackReturn?(id, point)
        }
        panel.onPaperDrop = { [weak self, weak panel] point, originalFrame in
            guard let self, let panel, panels[id] === panel, trackReturn?(id, point) == true else { return false }
            // Capture the paper at the pointer, but remember its last desktop
            // position so detaching it again never opens it behind the bezel.
            closeFloatingNote(id: id, animated: true, savedFrame: originalFrame)
            return true
        }
        panel.delegate = self
        panel.onRequestClose = { [weak self] in
            self?.closeFloatingNote(id: id, animated: true)
        }

        let rootView = FloatingNoteRootView(
            noteID: id,
            startsLanded: startsLanded,
            onClose: { [weak self] in
                self?.closeFloatingNote(id: id, animated: true)
            },
            onNoteRemoved: { [weak self] removedID in
                self?.closeFloatingNote(id: removedID, flushBeforeClosing: false)
            }
        )
        .environment(workspaceStore)
        .environment(themeManager)
        .environment(appSettings)
        .modifier(AppLocaleModifier())

        let backing = FloatingPaperBackingView(
            frame: NSRect(origin: .zero, size: initialFrame.size),
            hostingView: FloatingNoteHostingView(rootView: rootView)
        )
        backing.onResizeEnded = { [weak self, weak panel] in
            guard let self, let panel, panels[id] === panel else { return }
            flushPendingFrameSave(for: id, frame: panel.frame)
        }
        panel.contentView = backing
        panels[id] = panel

        presentInFront(panel)
        if let source {
            panel.arrival = NotePaperFlight.detach(source, into: panel, stock: stock(for: panel), deckLevel: deckLevel())
        }

        startObservingIfNeeded()
        notifyFloatingChange()
        return panel
    }

    private func finishLiveDetachDrag(for panel: FloatingNotePanel, release: CGPoint?, grabOffset: CGPoint) {
        guard panels[panel.noteID] === panel else { return }
        // The pointer can already be on another display after a lost mouseUp.
        var drop = panel.frame
        if let release {
            drop.origin = CGPoint(x: release.x - grabOffset.x, y: release.y - grabOffset.y)
        }
        let visibleFrame = targetScreenVisibleFrame(near: release, savedFrame: FloatingWindowGeometry.toNoteRect(drop))
        let settled = FloatingWindowGeometry.settleDroppedFrame(drop, within: visibleFrame)
        if settled != panel.frame {
            panel.setFrame(settled, display: true)
        }
        presentInFront(panel)
        flushPendingFrameSave(for: panel.noteID, frame: panel.frame)
    }

    /// Brings an already-open floating note window to the front.
    func focusFloatingNote(id: NoteID) {
        guard let panel = panels[id] else { return }
        presentInFront(panel)
    }

    private func presentInFront(_ panel: FloatingNotePanel) {
        updateLevel(of: panel)
        // The deck can dispatch a detach or a focus request while another
        // app is active. Hand off focus without changing the saved pin level.
        if !NSApp.isActive { NSApp.activate() }
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
    }

    private func updateLevel(of panel: FloatingNotePanel) {
        panel.applyPinState(
            isPinned: workspaceStore.note(for: panel.noteID)?.isPinned == true,
            showOverFullScreen: appSettings.showOverFullScreenApps
        )
    }

    private func stock(for panel: FloatingNotePanel) -> CGColor {
        let dark = panel.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let color = workspaceStore.note(for: panel.noteID)?.color ?? .yellow
        return themeManager.deckPaper(for: color, scheme: dark ? .dark : .light, expanded: true).surfaceFill.nsColor.cgColor
    }

    func animateRemoval(of id: NoteID, kind: NoteRemoval) -> Bool {
        returning[id]?.finish()
        guard let panel = panels[id], panel.isVisible else { return false }
        let interrupted = panel.arrival?.currentDetachedPage()
        panel.arrival?.finish()
        return NotePaperFlight.remove(kind, from: panel, region: FloatingWindowGeometry.paperRect(in: panel.frame),
                                      stock: stock(for: panel), interrupted: interrupted, deckLevel: deckLevel())
    }

    /// Drain the live text view before SwiftUI dismantles it, including when
    /// AppKit closes the window directly instead of using our close button.
    private func retire(_ panel: FloatingNotePanel, savedFrame: CGRect? = nil) {
        let id = panel.noteID
        panels.removeValue(forKey: id)
        _ = trackReturn?(id, nil)
        panel.arrival?.finish()
        if let textView = panel.firstResponder as? NSTextView, textView.hasMarkedText() {
            textView.unmarkText()
        }
        panel.endEditing(for: nil)
        workspaceStore.commitPendingEditorEdits(for: id)
        flushPendingFrameSave(for: id, frame: savedFrame ?? panel.frame)

        panel.onRequestClose = nil
        panel.onTogglePin = nil
        panel.delegate = nil
    }

    /// Closes a floating window, committing active IME composition and flushing frame/body saves back to Apple Notes.
    func closeFloatingNote(id: NoteID, flushBeforeClosing: Bool = true, animated: Bool = false,
                           savedFrame: CGRect? = nil) {
        guard let panel = panels[id] else { return }
        let interrupted = animated ? panel.arrival?.currentDetachedPage() : nil
        retire(panel, savedFrame: savedFrame)
        // Retire the editor immediately. Only the non-interactive paper travels.
        if animated, panel.isVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
           let tab = returnTransition?(id),
           let flight = NotePaperFlight.putAway(panel, to: tab, interrupted: interrupted, deckLevel: deckLevel()) {
            returning[id] = flight
            if returning.count == 1 { onReturningChanged?(true) }
            onPaperInTransit?(id, true)
            flight.onInsertion = { [weak self] in self?.onPaperInTransit?(id, false) }
            flight.onContact = { [weak self] in self?.onPaperReturned?(id) }
            flight.onFinish = { [weak self] in
                guard let self else { return }
                returning[id] = nil
                if returning.isEmpty { onReturningChanged?(false) }
            }
        }
        panel.orderOut(nil)
        panel.close()

        if flushBeforeClosing {
            let store = workspaceStore
            Task {
                await store.flushSave(noteID: id)
            }
        }

        if panels.isEmpty {
            stopObservingScreens()
        }
        notifyFloatingChange()
    }

    func cancelDisplacedReturns() {
        for flight in returning.values { flight.cancelIfDisplaced(in: workspaceStore.notes) }
    }

    func cancelPaperReturns(exceptAt frame: CGRect? = nil, keeping keep: (NoteID) -> Bool = { _ in false }) {
        for (id, flight) in Array(returning) where frame == nil || flight.receivingFrame != frame {
            if !keep(id) { flight.finish() }
        }
    }

    /// Closes every floating window cleanly (e.g., on workspace switch or application exit).
    func closeAllFloatingNotes() {
        cancelPaperReturns()
        let openIDs = Array(panels.keys)
        for id in openIDs {
            closeFloatingNote(id: id, flushBeforeClosing: false)
        }
        stopObservingScreens()
    }

    // MARK: - NSWindowDelegate

    func windowDidMove(_ notification: Notification) {
        scheduleDebouncedFrameSave(for: notification)
    }

    func windowDidResize(_ notification: Notification) {
        scheduleDebouncedFrameSave(for: notification)
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        guard let panel = notification.object as? FloatingNotePanel else { return }
        flushPendingFrameSave(for: panel.noteID, frame: panel.frame)
    }

    func windowWillClose(_ notification: Notification) {
        guard let panel = notification.object as? FloatingNotePanel else { return }
        let noteID = panel.noteID
        guard panels[noteID] === panel else { return }
        retire(panel)

        let store = workspaceStore
        Task {
            await store.flushSave(noteID: noteID)
        }
        if panels.isEmpty {
            stopObservingScreens()
        }
        notifyFloatingChange()
    }

    // MARK: - Private Helpers

    private func scheduleDebouncedFrameSave(for notification: Notification) {
        guard let panel = notification.object as? FloatingNotePanel else { return }
        let noteID = panel.noteID
        guard panels[noteID] === panel else { return }
        // A paper drag commits once on mouseUp or close. Moving a left or
        // bottom edge can otherwise schedule two separate tasks per frame.
        if (panel.contentView as? FloatingPaperBackingView)?.isResizingPaper == true {
            frameSaveTasks.removeValue(forKey: noteID)?.cancel()
            return
        }
        let rect = FloatingWindowGeometry.toNoteRect(panel.frame)

        frameSaveTasks[noteID]?.cancel()
        frameSaveTasks[noteID] = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(300))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.frameSaveTasks.removeValue(forKey: noteID)
            self.workspaceStore.updateFloatingFrame(rect, for: noteID)
        }
    }

    private func flushPendingFrameSave(for noteID: NoteID, frame: CGRect) {
        frameSaveTasks[noteID]?.cancel()
        frameSaveTasks.removeValue(forKey: noteID)
        workspaceStore.updateFloatingFrame(FloatingWindowGeometry.toNoteRect(frame), for: noteID)
    }

    private func startObservingIfNeeded() {
        observePanelChangesIfNeeded()

        if screenChangeObserver == nil {
            screenChangeObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.clampOpenPanelsToAvailableScreens()
                }
            }
        }
    }

    private func stopObservingScreens() {
        if let screenChangeObserver {
            NotificationCenter.default.removeObserver(screenChangeObserver)
            self.screenChangeObserver = nil
        }
    }

    private func clampOpenPanelsToAvailableScreens() {
        let screens = NSScreen.screens.map(\.visibleFrame)
        for (noteID, panel) in panels {
            let clamped = FloatingWindowGeometry.frameAfterScreenChange(panel.frame, in: screens)
            guard clamped != panel.frame else { continue }
            panel.arrival?.finish()
            panel.setFrame(clamped, display: true)
            flushPendingFrameSave(for: noteID, frame: panel.frame)
        }
    }

    // Observation stays registered until a value changes. A close/reopen
    // without edits must reuse that registration, or the next pin change
    // will enqueue one MainActor task per previously closed window.
    private func observePanelChangesIfNeeded() {
        guard !panels.isEmpty, !observationPending else { return }
        observationPending = true

        withObservationTracking {
            _ = workspaceStore.notes
            _ = appSettings.showOverFullScreenApps
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.observationPending = false
                guard !self.panels.isEmpty else { return }
                self.syncPanelPinStatesAndMembership()
                self.observePanelChangesIfNeeded()
            }
        }
    }

    private func syncPanelPinStatesAndMembership() {
        for noteID in Array(panels.keys) {
            guard workspaceStore.note(for: noteID) != nil else {
                // Note was deleted, archived, or belongs to a previous workspace folder.
                closeFloatingNote(id: noteID, flushBeforeClosing: false)
                continue
            }
            if let panel = panels[noteID] { updateLevel(of: panel) }
        }
    }

    private func targetScreenVisibleFrame(near anchorPoint: CGPoint?, savedFrame: NoteRect?) -> CGRect {
        if let anchorPoint,
           let matchingScreen = NSScreen.screens.first(where: { $0.frame.contains(anchorPoint) }) {
            return matchingScreen.visibleFrame
        }
        if let savedFrame,
           let screen = FloatingWindowGeometry.preferredScreen(
               for: FloatingWindowGeometry.toCGRect(savedFrame), in: NSScreen.screens.map(\.visibleFrame)
           ) {
            return screen
        }
        return (NSScreen.screens.first ?? NSScreen.main)?.visibleFrame
            ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
    }

    private func notifyFloatingChange() {
        onFloatingNotesChanged?(floatingNoteIDs)
    }
}
