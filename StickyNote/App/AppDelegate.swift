import AppKit
import Observation
import SwiftUI

/// Coordinates StickyNote's `LSUIElement` application lifecycle, panels, global shortcuts,
/// onboarding/settings windows, background Apple Notes sync, and safe save flushing on quit.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, AppMenuTarget {
    private static var isRunningUnitTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    private let updates = AppUpdates()
    private var environment: AppEnvironment?
    private var deckController: DeckController?
    private var floatingWindowManager: FloatingWindowManager?
    private var settingsWindow: NSWindow?
    private var onboardingWindow: NSWindow?
    private let auxiliaryWindows = AuxiliaryWindowPresenter()
    private let settingsNavigation = SettingsNavigation()
    private let permissionRequestState = PermissionRequestState()

    private var waitingForIdleSync = false
    private var periodicSyncTask: Task<Void, Never>?
    private var notesDeactivationSyncTask: Task<Void, Never>?
    private(set) var bootstrapTask: Task<Void, Never>?
    private var notesObservers: [NSObjectProtocol] = []
    private var isObservingEnvironment = false
    private var observationGeneration = 0
    private var isTerminating = false

    isolated deinit {
        removeLifecycleObservers()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !Self.isRunningUnitTests else { return }

        NSApp.setActivationPolicy(.accessory)

        let env = AppEnvironment.makeLive()
        Task { await env.workspaceStore.history?.prepareForLaunch() }
        startWorkspaceSync(using: env)

        env.appSettings.onLanguageChange = { [weak self] in
            self?.setupMainMenu()
            self?.settingsWindow?.title = localized("StickyNote 偏好设置")
            self?.onboardingWindow?.title = localized("连接 Apple 备忘录")
        }
        setupMainMenu()
        setupControllers(using: env)
        applyGlobalHotKeys()

        deckController?.show()
        updates.start(store: env.workspaceStore)
    }

    var isObservingActivation: Bool { !notesObservers.isEmpty }

    func startWorkspaceSync(using env: AppEnvironment) {
        environment = env
        isTerminating = false
        env.workspaceStore.shouldRecheckEditor = { [weak self] trigger in
            guard let self, !self.isTerminating, !self.permissionRequestState.isRequesting else { return false }
            // A nonactivating panel can be key while Notes is still the foreground app.
            return trigger == .pointer ? self.isNotesAppFrontmost : self.isNotesAppRunning
        }
        startObservingEnvironment()
        if isObservingActivation {
            startPeriodicSyncIfNeeded()
            return
        }

        // A cancelled request can still own the permission gate while Notes replies.
        // Wait for its cleanup before retrying. Only the latest task may install observers.
        let previous = bootstrapTask
        if let previous, !previous.isCancelled { return }
        bootstrapTask = Task { [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled else { return }
            await self.connectWorkspace(promptIfNeeded: false)
            guard !Task.isCancelled else { return }
            self.bootstrapTask = nil
            self.installActivationObserver()
        }
    }

    func pauseWorkspaceSyncForQuit() {
        isTerminating = true
        periodicSyncTask?.cancel()
        periodicSyncTask = nil
        cancelDeactivationSync()
        bootstrapTask?.cancel()
        stopObservingEnvironment()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !Self.isRunningUnitTests else {
            return .terminateNow
        }

        // If a flush-before-quit sequence is already running, keep waiting instead of aborting writes.
        if isTerminating {
            return .terminateLater
        }

        guard let env = environment else {
            return .terminateNow
        }

        pauseWorkspaceSyncForQuit()
        env.mcpService.stop()
        env.hotKeyManager.unregisterAll()

        // 1. Commit any in-progress IME composition & buffered 140ms editor HTML encoding BEFORE flushing.
        commitActiveEditing()
        env.workspaceStore.commitPendingEditorEdits()

        Task { @MainActor in
            // 2. Flush pending saves BEFORE tearing down UI so editor `onDisappear` flushes cannot race.
            //    Bound total quit flush time so a wedged Apple Notes process can never hang logout.
            let completed = await Self.flushWithTimeout(store: env.workspaceStore, timeout: .seconds(4))
            let store = env.workspaceStore
            let canQuit = await Self.prepareToQuit(store: store, completed: completed) {
                self.commitActiveEditing()
                if let localMetadata = env.metadataStore as? LocalMetadataStore {
                    await localMetadata.flushPendingWrites()
                }
            } confirm: {
                let alert = NSAlert()
                alert.alertStyle = .warning
                if let failure = store.history?.failure {
                    alert.messageText = localized("退出可能丢失未保存的内容")
                    alert.informativeText = localized("\(failure)\n请先返回便签，复制需要保留的内容。")
                } else if store.history?.hasUnsavedDrafts == true {
                    alert.messageText = localized("退出可能丢失部分草稿")
                    alert.informativeText = localized("部分草稿还未保存到本机历史。请先返回便签，复制需要保留的内容。")
                } else {
                    alert.messageText = localized("部分便签的同步结果尚未确认")
                    alert.informativeText = localized("已存入本机历史的草稿会保留，其他修改可能丢失。请先核对版本或复制内容。")
                }
                let reviewHistory = !store.conflictsOutsideDeck.isEmpty
                alert.addButton(withTitle: reviewHistory ? localized("查看草稿") : localized("返回便签"))
                alert.addButton(withTitle: localized("仍然退出"))
                NSApp.activate()
                return alert.runModal() == .alertSecondButtonReturn
            }
            guard canQuit else {
                NSApp.reply(toApplicationShouldTerminate: false)
                env.mcpService.start { [weak deck = self.deckController] id in deck?.openNote(id) }
                self.applyGlobalHotKeys()
                self.startWorkspaceSync(using: env)
                if !store.conflictsOutsideDeck.isEmpty {
                    self.settingsNavigation.showRecovery()
                    self.openSettingsWindow()
                } else if let id = store.notes.first(where: { store.conflictedDrafts[$0.id] != nil })?.id {
                    self.deckController?.openNote(id)
                }
                return
            }
            // 3. Tear down UI only after saves are settled, then drain any final
            //    local recovery drafts or UI metadata written during teardown.
            self.teardownUI()
            store.cancelAllPendingSaves()
            if let appleBackend = env.backend as? AppleNotesBackend {
                await appleBackend.shutdownWorker()
            }
            await store.history?.flush()
            if let localMetadata = env.metadataStore as? LocalMetadataStore {
                await localMetadata.flushPendingWrites()
            }
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        environment?.mcpService.stop()
        pauseWorkspaceSyncForQuit()
        removeLifecycleObservers()
        if let localMetadata = environment?.metadataStore as? LocalMetadataStore {
            localMetadata.flushPendingWritesSync()
        }
        environment?.hotKeyManager.unregisterAll()
        teardownUI()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard !isTerminating else { return }
        environment?.appSettings.refreshLanguage()
        auxiliaryWindows.applicationDidBecomeActive()
        guard isObservingActivation else { return }
        Task { [weak self] in await self?.recheckPermissionAfterActivation() }
    }

    // MARK: - NSWindowDelegate

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        auxiliaryWindows.cancel(window)
        // Release auxiliary windows on close so reopening recreates fresh SwiftUI state
        // (no stale error banners, `.onAppear` / `.task` re-fire, and frames are re-centred on screen).
        if window === settingsWindow {
            settingsWindow = nil
        } else if window === onboardingWindow {
            onboardingWindow = nil
        }
    }

    // MARK: - Setup

    private func setupMainMenu() {
        NSApp.mainMenu = AppMenuBuilder.buildMainMenu(target: self, settings: environment?.appSettings)
    }

    func newNoteFromMenu() {
        handleNewNoteAction()
    }

    func refreshFromMenu() {
        refreshWorkspaceNow()
    }

    private func setupControllers(using env: AppEnvironment) {
        let deck = DeckController(
            workspaceStore: env.workspaceStore,
            themeManager: env.themeManager,
            appSettings: env.appSettings
        )
        let floating = FloatingWindowManager(
            workspaceStore: env.workspaceStore,
            themeManager: env.themeManager,
            appSettings: env.appSettings
        )

        deck.connectFloatingWindows(floating)

        deck.onRequestNewNote = { [weak self] lift in
            self?.handleNewNoteAction(from: lift)
        }
        deck.onRefreshWorkspace = { [weak self] in
            self?.refreshWorkspaceNow()
        }
        env.workspaceStore.onDraftCreationFailed = { [weak self] in
            self?.openOnboardingWindow()
        }

        deck.onOpenSettings = { [weak self] in
            self?.openSettingsWindow()
        }

        deck.onQuit = {
            NSApp.terminate(nil)
        }

        env.mcpService.start { [weak deck] id in deck?.openNote(id) }
        deckController = deck
        floatingWindowManager = floating
    }

    private func applyGlobalHotKeys() {
        guard let env = environment else { return }
        guard env.appSettings.isGlobalHotKeysEnabled else {
            env.hotKeyManager.unregisterAll()
            return
        }
        for command in ShortcutCommand.allCases {
            if let action = command.globalAction {
                _ = register(action, shortcut: env.appSettings.shortcut(for: command), using: env)
            }
        }
    }

    private func register(_ action: HotKeyAction, shortcut: HotKeyShortcut?, using env: AppEnvironment) -> Bool {
        env.hotKeyManager.register(shortcut: shortcut, for: action) { [weak self] in
            switch action {
            case .newNote: self?.handleNewNoteAction()
            case .toggleDeck: self?.deckController?.toggleDeck()
            }
        }
    }

    private func updateShortcut(_ command: ShortcutCommand, to shortcut: HotKeyShortcut?) -> Bool {
        guard let env = environment,
              env.appSettings.shortcutConflict(shortcut, for: command) == nil else { return false }

        // Carbon restores the previous binding on failure. Persist only after registration succeeds.
        if let action = command.globalAction, env.appSettings.isGlobalHotKeysEnabled,
           !register(action, shortcut: shortcut, using: env) { return false }
        guard env.appSettings.setShortcut(shortcut, for: command) else { return false }
        if AppMenuBuilder.fileCommands.contains(where: { $0.command == command }) {
            setupMainMenu()
        }
        return true
    }

    private func installActivationObserver() {
        guard !isTerminating, !isObservingActivation else { return }
        let center = NSWorkspace.shared.notificationCenter
        let events = [NSWorkspace.didActivateApplicationNotification,
                      NSWorkspace.didDeactivateApplicationNotification,
                      NSWorkspace.didTerminateApplicationNotification]
        notesObservers = events.map { event in
            center.addObserver(forName: event, object: nil, queue: .main) { [weak self] notification in
                let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard app?.bundleIdentifier == NotesPermissionManager.notesBundleIdentifier else { return }
                Task { @MainActor [weak self] in await self?.notesApplicationChanged(event) }
            }
        }
    }

    private func removeLifecycleObservers() {
        let center = NSWorkspace.shared.notificationCenter
        for observer in notesObservers { center.removeObserver(observer) }
        notesObservers.removeAll()
    }

    private var isNotesAppRunning: Bool {
        !NSRunningApplication
            .runningApplications(withBundleIdentifier: NotesPermissionManager.notesBundleIdentifier)
            .isEmpty
    }

    private var isNotesAppFrontmost: Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            == NotesPermissionManager.notesBundleIdentifier
    }

    private var nextBackgroundSyncInterval: Duration {
        if isNotesAppFrontmost {
            return .seconds(2)
        }
        let hasVisibleNotes = environment?.workspaceStore.hasOpenEditors == true
            || !(floatingWindowManager?.floatingNoteIDs.isEmpty ?? true)
            || deckController?.stateMachine.phase != .rest
        if hasVisibleNotes {
            return .seconds(4)
        }
        return .seconds(10)
    }

    private func cancelDeactivationSync() {
        notesDeactivationSyncTask?.cancel()
        notesDeactivationSyncTask = nil
    }

    private func notesApplicationChanged(_ event: Notification.Name) async {
        if event == NSWorkspace.didTerminateApplicationNotification {
            cancelDeactivationSync()
            if let backend = environment?.backend as? AppleNotesBackend {
                await backend.shutdownWorker()
            }
            return
        }
        guard !isTerminating, environment?.workspaceStore.permissionState == .authorized else { return }
        cancelDeactivationSync()
        if event == NSWorkspace.didActivateApplicationNotification {
            // Recalculate immediately instead of waiting for the idle cadence.
            startPeriodicSyncIfNeeded(restart: true)
            return
        }

        notesDeactivationSyncTask = Task { [weak self] in
            do {
                // Brief settle lets CoreData commit moves/deletes and allows ⌘Q termination to cancel cleanly
                // so a quitting Notes.app is never passively relaunched.
                try await Task.sleep(for: .milliseconds(180))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.notesDeactivationSyncTask = nil
            await self.checkWorkspaceChangesAndRecoverIfNeeded(minInterval: .zero, returningFromNotes: true)
        }
    }

    // MARK: - Workspace Bootstrap & Periodic Sync

    enum ConnectionFailureUI {
        case inline, chooseWorkspace, onboarding
    }

    static func connectionFailureUI(
        for store: WorkspaceStore, inSettings: Bool, visibleTab: SettingsTab? = nil
    ) -> ConnectionFailureUI {
        if inSettings || visibleTab == .workspace { return .inline }
        if store.permissionState == .authorized, !store.folders.isEmpty, store.activeFolder == nil {
            return .chooseWorkspace
        }
        return .onboarding
    }

    /// Serialize launch, reconnect and refresh so activation during a consent dialog cannot
    /// race the folder load or close the connection window before the first sync succeeds.
    private func connectWorkspace(promptIfNeeded: Bool, inSettings: Bool = false) async {
        guard let env = environment, !isTerminating, !permissionRequestState.isRequesting else {
            return
        }
        permissionRequestState.isRequesting = true
        defer { permissionRequestState.isRequesting = false }

        let connected = await env.workspaceStore.connectWorkspace(promptIfNeeded: promptIfNeeded)
        guard !Task.isCancelled, !isTerminating else { return }
        syncPersistedFolderSelections(from: env)
        guard connected else {
            // The workspace page may have opened while the initial connection was pending.
            let visibleTab = settingsWindow?.isVisible == true && settingsWindow?.isMiniaturized == false
                ? settingsNavigation.tab : nil
            switch Self.connectionFailureUI(for: env.workspaceStore, inSettings: inSettings, visibleTab: visibleTab) {
            case .inline:
                break // The settings page already displays errors, permissions and folder choices.
            case .chooseWorkspace:
                onboardingWindow?.close()
                settingsNavigation.tab = .workspace
                openSettingsWindow()
            case .onboarding:
                openOnboardingWindow()
            }
            return
        }
        onboardingWindow?.close()
        startPeriodicSyncIfNeeded()
    }

    private func recheckPermissionAfterActivation() async {
        guard let env = environment, !isTerminating, bootstrapTask == nil,
              !permissionRequestState.isRequesting else { return }

        if env.workspaceStore.permissionState == .authorized {
            await checkWorkspaceChangesAndRecoverIfNeeded(minInterval: .seconds(1))
        } else if isNotesAppRunning {
            await env.workspaceStore.refreshPermission()
            if env.workspaceStore.permissionState == .authorized {
                await connectWorkspace(promptIfNeeded: false)
            }
        }
    }

    private func syncPersistedFolderSelections(from env: AppEnvironment) {
        let store = env.workspaceStore
        if let activeID = store.activeFolderID {
            if env.appSettings.workspaceFolderID != activeID {
                env.appSettings.workspaceFolderID = activeID
            }
        } else if store.permissionState == .authorized, !store.folders.isEmpty,
                  env.appSettings.workspaceFolderID != nil {
            // Folders loaded cleanly but the persisted workspace folder no longer exists.
            env.appSettings.workspaceFolderID = nil
        }
        if env.appSettings.archiveFolderID != store.archiveFolderID {
            env.appSettings.archiveFolderID = store.archiveFolderID
        }
    }

    private func startPeriodicSyncIfNeeded(restart: Bool = false) {
        guard !isTerminating, restart || periodicSyncTask == nil else { return }
        periodicSyncTask?.cancel()
        periodicSyncTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let delay = self.nextBackgroundSyncInterval
                self.waitingForIdleSync = delay > .seconds(4)
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                self.waitingForIdleSync = false
                await self.checkWorkspaceChangesAndRecoverIfNeeded(minInterval: .zero)
            }
        }
    }

    private func checkWorkspaceChangesAndRecoverIfNeeded(minInterval: Duration, returningFromNotes: Bool = false) async {
        guard let env = environment,
              !isTerminating, !permissionRequestState.isRequesting,
              env.workspaceStore.permissionState == .authorized,
              env.workspaceStore.activeFolderID != nil || env.workspaceStore.hasOpenEditors else {
            return
        }

        // Passive background ticks must never relaunch Notes.app after the user explicitly quit it.
        guard isNotesAppRunning else { return }

        let folderMissing = await env.workspaceStore.checkOpenEditorsFreshness(
            minInterval: minInterval, returningFromNotes: returningFromNotes
        )

        // Recover automatically if the bound folder was deleted in Apple Notes.
        if folderMissing, !Task.isCancelled, !isTerminating, isNotesAppRunning, !permissionRequestState.isRequesting {
            permissionRequestState.isRequesting = true
            defer { permissionRequestState.isRequesting = false }
            await env.workspaceStore.reloadWorkspace()
        }
    }

    // MARK: - User Actions & Windows

    private func handleNewNoteAction(from lift: DeckPadLift? = nil) {
        guard let env = environment, !isTerminating else { return }
        let store = env.workspaceStore
        guard !permissionRequestState.isRequesting, store.canCreateNote else {
            openOnboardingWindow()
            return
        }
        // Keep the lifted paper moving even when Notes must be relaunched.
        // The draft owns the original folder ID until the backend confirms creation.
        deckController?.createAndOpenNewNote(from: lift)
    }

    private func refreshWorkspaceNow(inSettings: Bool = false, promptIfNeeded: Bool = false) {
        guard !isTerminating else { return }
        Task { [weak self] in
            await self?.connectWorkspace(promptIfNeeded: promptIfNeeded, inSettings: inSettings)
        }
    }

    func openFocusedNoteInAppleNotes() {
        guard let env = environment else { return }

        // Commit IME & buffered editor encoding before revealing the note in Apple Notes.
        commitActiveEditing()
        env.workspaceStore.commitPendingEditorEdits()

        let targetNoteID = (NSApp.keyWindow as? FloatingNotePanel)?.noteID
            ?? deckController?.stateMachine.phase.expandedNoteID
        if let targetNoteID {
            // Route through the active `NoteEditorView` so conflict guards and error banners are honored.
            NotificationCenter.default.post(
                name: .stickyNoteRequestOpenInNotes,
                object: NSApp.keyWindow,
                userInfo: [Notification.stickyNoteFindTargetNoteIDKey: targetNoteID]
            )
            return
        }

        NotesPermissionManager.openNotes()
    }

    private static func openAutomationSettings() {
        guard let url = NotesPermissionManager.automationSettingsURL else { return }
        NSWorkspace.shared.open(url)
    }

    func openSettingsWindow() {
        guard let env = environment, !isTerminating else { return }

        if settingsWindow == nil {
            let rootView = SettingsWindowView(
                launchAtLoginService: env.launchAtLoginService,
                hotKeyManager: env.hotKeyManager,
                onUpdateShortcut: { [weak self] command, shortcut in
                    self?.updateShortcut(command, to: shortcut) ?? false
                },
                onToggleGlobalHotKeys: { [weak self] in
                    self?.applyGlobalHotKeys()
                },
                onOpenAutomationSettings: Self.openAutomationSettings,
                onRequestPermission: { [weak self] in
                    self?.refreshWorkspaceNow(inSettings: true, promptIfNeeded: true)
                },
                onRefresh: { [weak self] in self?.refreshWorkspaceNow(inSettings: true) },
                requestState: permissionRequestState,
                navigation: settingsNavigation,
                updates: updates,
                onOpenDraft: { [weak self] id in
                    guard let self, !self.isTerminating else { return }
                    self.settingsWindow?.close()
                    self.deckController?.openNote(id)
                }
            )
            .withAppEnvironment(env)

            let window = SettingsWindowView.makeWindow(hosting: rootView)
            window.delegate = self
            window.center()
            settingsWindow = window
        }

        if let settingsWindow { auxiliaryWindows.present(settingsWindow) }
    }

    private func openOnboardingWindow() {
        guard let env = environment, !isTerminating else { return }

        if onboardingWindow == nil {
            let rootView = PermissionOnboardingView(
                requestState: permissionRequestState,
                onAuthorizeAndConnect: { [weak self] in
                    self?.refreshWorkspaceNow(promptIfNeeded: true)
                },
                onOpenAutomationSettings: Self.openAutomationSettings,
                onDismiss: { [weak self] in
                    self?.onboardingWindow?.close()
                }
            )
            .withAppEnvironment(env)

            let hostingController = NSHostingController(rootView: rootView)
            let window = NSWindow(contentViewController: hostingController)
            hostingController.sizingOptions = [.preferredContentSize]
            window.title = localized("连接 Apple 备忘录")
            window.styleMask = [.titled, .closable, .fullSizeContentView]
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.titlebarSeparatorStyle = .none
            window.isMovableByWindowBackground = true
            window.collectionBehavior.insert(.moveToActiveSpace)
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.setContentSize(hostingController.view.fittingSize)
            window.center()
            onboardingWindow = window
        }

        if let onboardingWindow { auxiliaryWindows.present(onboardingWindow) }
    }

    // MARK: - Environment Observation & Cleanup

    private func startObservingEnvironment() {
        guard !isObservingEnvironment else { return }
        isObservingEnvironment = true
        observationGeneration += 1
        trackEnvironmentChanges(generation: observationGeneration)
    }

    private func stopObservingEnvironment() {
        isObservingEnvironment = false
        observationGeneration += 1
    }

    private func trackEnvironmentChanges(generation: Int) {
        guard isObservingEnvironment, observationGeneration == generation, let env = environment else { return }

        let hadEditors = env.workspaceStore.hasOpenEditors
        withObservationTracking {
            _ = env.workspaceStore.hasOpenEditors
            _ = env.workspaceStore.activeFolderID
            _ = env.workspaceStore.archiveFolderID
            _ = env.workspaceStore.permissionState
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      self.isObservingEnvironment,
                      self.observationGeneration == generation,
                      let env = self.environment else {
                    return
                }
                self.syncPersistedFolderSelections(from: env)
                if env.workspaceStore.permissionState == .authorized {
                    self.startPeriodicSyncIfNeeded(
                        restart: !hadEditors && env.workspaceStore.hasOpenEditors && self.waitingForIdleSync
                    )
                }
                self.trackEnvironmentChanges(generation: generation)
            }
        }
    }

    /// Commits active IME marked text / field editing in every window so it is captured before flushing.
    private func commitActiveEditing() {
        for window in NSApp.windows {
            if let textView = window.firstResponder as? NSTextView, textView.hasMarkedText() {
                textView.unmarkText()
            }
            window.endEditing(for: nil)
        }
    }

    private func teardownUI() {
        floatingWindowManager?.closeAllFloatingNotes()
        deckController?.teardown()
        settingsWindow?.close()
        onboardingWindow?.close()
    }

    /// A timeout still prompts before cancelling a live save. Normal cleanup
    /// can suspend with the editors mounted, so check again before teardown.
    /// Always flushes local recovery drafts before final confirmation/teardown,
    /// and never silently exits if a local recovery write fails during flush.
    static func prepareToQuit(
        store: WorkspaceStore, completed: Bool,
        cleanup: () async -> Void, confirm: () -> Bool
    ) async -> Bool {
        func hasLocalHistoryFailure() -> Bool {
            store.history?.failure != nil || store.history?.hasUnsavedDrafts == true
        }

        func needsReview() -> Bool {
            store.commitPendingEditorEdits()
            return !store.conflictedDrafts.isEmpty || store.hasUnfinishedEdits || store.history?.failure != nil
        }

        let reviewedBeforeCleanup = needsReview() || !completed
        var confirmedLocalHistoryFailure = false
        if reviewedBeforeCleanup {
            // Flush queued local SQLite recovery drafts BEFORE prompting so the user's
            // confirmation accurately reflects whether local persistence succeeded or failed.
            await store.history?.flush()
            let localFailedBeforeConfirm = hasLocalHistoryFailure()
            guard confirm() else { return false }
            confirmedLocalHistoryFailure = localFailedBeforeConfirm
        }
        await cleanup()
        var needsPostCleanupReview = needsReview()
        // Always flush queued local SQLite recovery drafts before teardown/exit,
        // including drafts committed during cleanup or after a 4s Apple Notes timeout.
        await store.history?.flush()
        // A last keystroke can arrive while SQLite is busy, after the first
        // review but before the editor is unmounted. Drain it while the user
        // can still decline quitting if the recovery write fails.
        if store.hasBufferedEditorInput {
            needsPostCleanupReview = true
            store.commitPendingEditorEdits()
            await store.history?.flush()
            // Never spin on an active input method or close over fresh typing.
            guard !store.hasBufferedEditorInput else { return false }
        }
        let localFailedAfterFlush = hasLocalHistoryFailure()
        if (!reviewedBeforeCleanup && needsPostCleanupReview)
            || (localFailedAfterFlush && !confirmedLocalHistoryFailure) {
            guard confirm() else { return false }
        }
        // The timeout prompt is provisional. Cleanup can still fail or leave
        // marked input, in which case the live queue and its baseline are needed.
        if !completed || !store.pendingSaveNoteIDs.isEmpty {
            store.cancelAllPendingSaves()
        }
        return true
    }

    /// Flushes all pending saves, returning `false` if the hard timeout elapsed first.
    private static func flushWithTimeout(store: WorkspaceStore, timeout: Duration) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            var isResumed = false
            var flushTask: Task<Void, Never>?
            var timeoutTask: Task<Void, Never>?

            func finish(completed: Bool) {
                guard !isResumed else { return }
                isResumed = true
                flushTask?.cancel()
                timeoutTask?.cancel()
                continuation.resume(returning: completed)
            }

            flushTask = Task { @MainActor in
                await store.flushAllSaves()
                finish(completed: true)
            }
            timeoutTask = Task { @MainActor in
                try? await Task.sleep(for: timeout)
                finish(completed: false)
            }
        }
    }
}
