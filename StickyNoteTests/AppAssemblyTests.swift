import Carbon.HIToolbox
import Foundation
import SQLite3
import Testing
@testable import StickyNote

@Suite("App Assembly & Settings Wiring")
struct AppAssemblyTests {
    @Test("AppEnvironment restores folder IDs and shortcut preferences from UserDefaults")
    @MainActor
    func environmentRestoresPersistedSettings() throws {
        let suiteName = "com.stickynote.tests.assembly.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let initialSettings = AppSettings(defaults: defaults)
        initialSettings.workspaceFolderID = NoteFolderID("folder-work")
        initialSettings.archiveFolderID = NoteFolderID("folder-archive")
        initialSettings.isGlobalHotKeysEnabled = false

        let customShortcut = HotKeyShortcut(
            keyCode: UInt32(kVK_Space),
            carbonModifiers: UInt32(optionKey | cmdKey)
        )
        initialSettings.setShortcut(customShortcut, for: .quickNewNote)

        // Reject invalid shortcut (plain key without modifiers) without clobbering saved shortcut.
        let invalidShortcut = HotKeyShortcut(keyCode: UInt32(kVK_ANSI_A), carbonModifiers: 0)
        initialSettings.setShortcut(invalidShortcut, for: .quickNewNote)

        // Rebuild from the same UserDefaults suite to verify cold-launch restoration.
        let reloadedSettings = AppSettings(defaults: defaults)
        let restoredEnv = AppEnvironment(
            appSettings: reloadedSettings,
            backend: MockNoteBackend(),
            metadataStore: InMemoryMetadataStore()
        )

        #expect(restoredEnv.workspaceStore.activeFolderID == NoteFolderID("folder-work"))
        #expect(restoredEnv.workspaceStore.archiveFolderID == NoteFolderID("folder-archive"))
        #expect(restoredEnv.appSettings.isGlobalHotKeysEnabled == false)
        #expect(restoredEnv.appSettings.shortcut(for: .quickNewNote) == customShortcut)
    }

    @Test("AppEnvironment.makePreview boots cleanly with MockNoteBackend")
    @MainActor
    func previewEnvironmentBootstrapsWorkspace() async {
        let env = AppEnvironment.makePreview()
        #expect(env.appSettings.shortcut(for: .quickNewNote) == .defaultNewNote)

        await env.workspaceStore.refreshPermission()
        #expect(env.workspaceStore.permissionState == .authorized)

        await env.workspaceStore.loadFolders()
        #expect(!env.workspaceStore.folders.isEmpty)
        #expect(env.workspaceStore.activeFolderID != nil)

        await env.workspaceStore.refreshActiveWorkspace()
        #expect(!env.workspaceStore.notes.isEmpty)
    }

    @MainActor
    @Test("A late editor callback during quit cleanup must be reviewed before teardown",
          arguments: ["unchanged", "editor", "local", "timeout", "override", "forceTimeout", "pending"])
    func lateQuitEdit(_ mode: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let store = WorkspaceStore(backend: MockNoteBackend(), metadataStore: InMemoryMetadataStore(), history: history)
        let id = NoteID("mock://detached/late")
        let body = HistoryBody("<div>最后一笔 📝</div>", "最后一笔 📝")
        let token = UUID()
        var dirty = mode == "pending"
        store.registerPendingEditCommitter(for: id, token: token, isDirty: { dirty }) {
            guard dirty else { return }
            dirty = false
            history.stage(body, for: id)
        }
        defer { store.unregisterPendingEditCommitter(token: token) }
        var prompts = 0, cleanups = 0
        let timedOut = mode == "timeout" || mode == "forceTimeout"
        let forceQuit = mode == "override" || mode == "forceTimeout"
        let proceed = await AppDelegate.prepareToQuit(store: store, completed: !timedOut) {
            await Task.yield()
            cleanups += 1
            if mode == "editor" { dirty = true }
            if mode == "local" || mode == "override" { history.stage(body, for: id) }
        } confirm: {
            prompts += 1
            return forceQuit
        }
        #expect(proceed == (mode == "unchanged" || forceQuit))
        #expect(cleanups == (mode == "timeout" || mode == "pending" ? 0 : 1))
        #expect(prompts == (mode == "unchanged" ? 0 : 1))
        #expect(!dirty)
        if mode == "local" || mode == "editor" || mode == "pending" {
            await store.flushAllSaves()
            let disk = HistoryArchive(directory: directory)
            let entry = try #require(try await disk.entries(for: id).first)
            #expect(try await disk.body(for: entry.id).exactlyMatches(body))
        }
        await history.flush()
    }

    @MainActor
    @Test("Failed local draft flush before or after cleanup surfaces failure before allowing quit")
    func localDraftFailureDuringQuit() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "QuitFail-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let store = WorkspaceStore(backend: MockNoteBackend(), metadataStore: InMemoryMetadataStore(), history: history)
        let id = NoteID("mock://quit/fail")
        let initialBody = HistoryBody("<div>已落盘草稿</div>", "已落盘草稿")
        let failedBody = HistoryBody("<div>磁盘满未落盘</div>", "磁盘满未落盘")

        // Initialize the SQLite schema, then block subsequent inserts to simulate a full/read-only disk.
        history.stage(initialBody, for: id)
        await history.flush()
        #expect(history.failure == nil)

        func blockHistoryWrites() throws {
            let dbPath = directory.appending(path: "versions.sqlite").path
            var db: OpaquePointer?
            guard sqlite3_open(dbPath, &db) == SQLITE_OK else {
                Issue.record("Failed to open SQLite DB at \(dbPath)")
                return
            }
            defer { sqlite3_close(db) }
            let sql = "CREATE TRIGGER noWrites BEFORE INSERT ON versions BEGIN SELECT RAISE(ABORT,'full'); END;"
            #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        }

        // Case 1: User confirmed a 4s Apple Notes timeout while local disk was healthy,
        // then a late draft arrives during cleanup and fails to write to SQLite.
        // prepareToQuit must NOT silently exit; it must re-prompt with history.failure != nil.
        var promptStates: [Bool] = []
        let proceedAfterCleanupFailure = await AppDelegate.prepareToQuit(store: store, completed: false) {
            try? blockHistoryWrites()
            history.stage(failedBody, for: id)
        } confirm: {
            let failedNow = store.history?.failure != nil
            promptStates.append(failedNow)
            // Confirm the initial timeout prompt (when disk was still healthy),
            // then decline once local history write failure is reported.
            return !failedNow
        }
        #expect(!proceedAfterCleanupFailure)
        #expect(promptStates == [false, true])
        #expect(history.failure != nil)

        // Case 2: Subsequent quit attempt with failed local draft surfaces failure BEFORE cleanup
        // and cancels quit when declined.
        var cleanupsOnFailure = 0
        var sawFailureInPrompt = false
        let proceedOnExistingFailure = await AppDelegate.prepareToQuit(store: store, completed: false) {
            cleanupsOnFailure += 1
        } confirm: {
            sawFailureInPrompt = store.history?.failure != nil
            return false
        }
        #expect(!proceedOnExistingFailure)
        #expect(sawFailureInPrompt)
        #expect(cleanupsOnFailure == 0)
        await history.flush()
    }

    @MainActor
    @Test("A timeout confirmation keeps the editor queue intact until the last quit decision",
          arguments: [false, true])
    func finalQuitDecision(forceQuit: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let backend = MockNoteBackend()
        let history = NoteHistory(directory: directory)
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore(),
                                   debounceDuration: .seconds(60), history: history)
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let id = NoteID("mock://note/1")
        let original = try await store.loadNoteContent(id: id)
        let local = HistoryBody("<div>本地修改</div>", "本地修改")
        store.scheduleSave(noteID: id, htmlBody: local.html, optimisticPlainText: local.text)
        await history.flush()
        try #require(history.failure == nil && store.hasPendingSave(for: id))

        var db: OpaquePointer?
        try #require(sqlite3_open(directory.appending(path: "versions.sqlite").path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        var prompts: [Bool] = []
        let canQuit = await AppDelegate.prepareToQuit(store: store, completed: false) {
            let sql = "CREATE TRIGGER full BEFORE INSERT ON versions BEGIN SELECT RAISE(ABORT,'full'); END;"
            #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
            history.stage(HistoryBody("<div>稍后输入</div>", "稍后输入"), for: NoteID("mock://note/2"))
        } confirm: {
            prompts.append(history.failure != nil)
            return prompts.count == 1 || forceQuit
        }
        #expect(prompts == [false, true])
        #expect(canQuit == forceQuit)
        #expect(store.hasPendingSave(for: id) == !forceQuit)
        if !forceQuit {
            #expect(!store.agentMayAccess(id, in: MockNoteBackend.sampleWorkspaceFolderID))
        }

        try #require(sqlite3_exec(db, "DROP TRIGGER full", nil, nil, nil) == SQLITE_OK)
        await store.flushAllSaves()
        #expect(history.failure == nil)
        let remote = try await backend.fetchNoteContent(id: id)
        #expect(remote.plainText == (forceQuit ? original.plainText : local.text))
        #expect(await backend.recordedUpdateAttempts() == (forceQuit ? 0 : 1))
        #expect(!store.hasPendingSave(for: id))
        #expect(store.conflictedDrafts[id] == nil)
        if forceQuit {
            let draft = try #require(try await history.archive.entries(for: id).first { $0.kind == .draft })
            #expect(try await history.archive.body(for: draft.id).exactlyMatches(local))
        }
    }

    @Test("Returning from quit retries interrupted bootstrap exactly once and restores activation observers",
          arguments: [true, false])
    @MainActor
    func cancelQuitDuringBootstrap(firstReplyBeforeReturn: Bool) async throws {
        let suite = "com.stickynote.tests.bootstrap.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let (started, signal) = AsyncStream<Void>.makeStream()
        let (waiting, release) = AsyncStream<Void>.makeStream()
        defer { signal.finish(); release.finish() }
        // An in-flight Notes reply may arrive even after cancellation.
        let reply = Task { for await _ in waiting { break } }
        let backend = MockNoteBackend(beforeSummaryDelivery: { _ in
            signal.yield()
            await reply.value
        })
        let env = AppEnvironment(appSettings: AppSettings(defaults: defaults),
                                 backend: backend, metadataStore: InMemoryMetadataStore())
        let delegate = AppDelegate()
        defer { delegate.pauseWorkspaceSyncForQuit() }
        delegate.startWorkspaceSync(using: env)
        let first = try #require(delegate.bootstrapTask)
        for await _ in started { break }
        delegate.pauseWorkspaceSyncForQuit()
        if firstReplyBeforeReturn {
            release.finish()
            await first.value
        }
        #expect(!delegate.isObservingActivation)
        #expect(env.workspaceStore.notes.isEmpty)

        delegate.startWorkspaceSync(using: env)
        release.finish()
        await first.value
        await delegate.bootstrapTask?.value
        #expect(await backend.recordedSummaryFetchCount() == 2)
        #expect(!env.workspaceStore.notes.isEmpty)
        #expect(delegate.isObservingActivation)
        #expect(delegate.bootstrapTask == nil)

        // A subsequent cancelled quit after startup only needs to resume periodic sync.
        delegate.pauseWorkspaceSyncForQuit()
        delegate.startWorkspaceSync(using: env)
        #expect(delegate.bootstrapTask == nil)
        #expect(delegate.isObservingActivation)
        #expect(await backend.recordedSummaryFetchCount() == 2)
    }

    @Test("DeckController.toggleDeck switches cleanly between rest, fanned, and expanded states")
    @MainActor
    func deckControllerToggleCycle() async {
        let env = AppEnvironment.makePreview()
        await env.workspaceStore.loadFolders()
        await env.workspaceStore.refreshActiveWorkspace()

        let controller = DeckController(
            workspaceStore: env.workspaceStore,
            themeManager: env.themeManager,
            appSettings: env.appSettings
        )
        defer { controller.teardown() }

        #expect(controller.stateMachine.phase == .rest)
        controller.toggleDeck()
        #expect(controller.stateMachine.phase == .fanned)

        controller.toggleDeck()
        #expect(controller.stateMachine.phase == .rest)

        if let firstID = env.workspaceStore.notes.first?.id {
            controller.openNote(firstID)
            #expect(controller.stateMachine.phase == .expanded(firstID))

            controller.toggleDeck()
            #expect(controller.stateMachine.phase == .rest)
        }
    }

    @MainActor
    @Test("An edit arriving during the final recovery flush is checked before the window closes")
    func quitDuringFinalHistoryWrite() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let store = WorkspaceStore(backend: MockNoteBackend(), metadataStore: InMemoryMetadataStore(), history: history)
        let id = NoteID("late")
        try await history.archive.clearSavedVersions()
        var db: OpaquePointer?
        try #require(sqlite3_open(directory.appending(path: "versions.sqlite").path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
            CREATE TRIGGER failLate BEFORE INSERT ON versions WHEN NEW.note='late'
            BEGIN SELECT RAISE(ABORT,'full'); END;
            BEGIN IMMEDIATE;
            """
        try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        var dirty = false, ready = false, warned = false
        let token = UUID()
        store.registerPendingEditCommitter(for: id, token: token, isDirty: { dirty }) {
            guard dirty else { return }
            dirty = false
            history.stage(HistoryBody("last input"), for: id)
        }
        defer { store.unregisterPendingEditCommitter(token: token) }
        let quitting = Task {
            await AppDelegate.prepareToQuit(store: store, completed: true) {
                history.stage(HistoryBody("other"), for: NoteID("other"), kind: .external)
                ready = true
            } confirm: {
                warned = history.failure != nil
                return false
            }
        }
        while !ready { await Task.yield() }
        dirty = true
        try #require(sqlite3_exec(db, "ROLLBACK", nil, nil, nil) == SQLITE_OK)
        #expect(await quitting.value == false)
        #expect(warned)
        #expect(history.hasUnsavedDrafts)
        try #require(sqlite3_exec(db, "DROP TRIGGER failLate", nil, nil, nil) == SQLITE_OK)
        await history.flush()
        let row = try #require(try await history.archive.entries(for: id).first)
        #expect(try await history.archive.body(for: row.id).html == "last input")
    }
}
