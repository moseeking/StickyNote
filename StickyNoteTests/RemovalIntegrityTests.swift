import Foundation
import SQLite3
import Testing
@testable import StickyNote

@Suite("Removal and draft promotion")
@MainActor
struct RemovalIntegrityTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)

    @Test("Quitting can see cleanup of a draft deleted before its creation receipt")
    func pendingDraftCleanup() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let (held, release) = AsyncStream<Void>.makeStream()
        let (created, assigned) = AsyncStream<NoteID>.makeStream()
        let (deleting, began) = AsyncStream<Void>.makeStream()
        let (waiting, finish) = AsyncStream<Void>.makeStream()
        defer { release.finish(); assigned.finish(); began.finish(); finish.finish() }
        let backend = MockNoteBackend(beforeCreateDelivery: { id in
            assigned.yield(id)
            for await _ in held { break }
        }, beforeDelete: {
            began.yield()
            for await _ in waiting { break }
        })
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore(),
                                   history: NoteHistory(directory: directory))
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let draft = try #require(store.beginOptimisticNoteCreation(title: "seed"))
        var ids = created.makeAsyncIterator()
        let real = try #require(await ids.next())
        try await store.deleteNote(id: draft.id)
        release.finish()
        for await _ in deleting { break }
        await store.history?.flush()
        #expect(store.hasUnfinishedEdits)
        #expect(await AppDelegate.prepareToQuit(store: store, completed: true, cleanup: {}, confirm: { false }) == false)
        finish.finish()
        await store.flushAllSaves()
        #expect(!store.hasUnfinishedEdits)
        await #expect(throws: NoteBackendError.noteNotFound(real)) { try await backend.fetchNoteContent(id: real) }
    }

    @Test("An externally missing note keeps its displayed body across archive or delete",
          arguments: [false, true], [false, true])
    func missingNote(archive: Bool, failBackup: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let backend = MockNoteBackend()
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore(), history: history)
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        store.setArchiveFolder(MockNoteBackend.sampleWorkFolderID)
        let id = NoteID("mock://note/1")
        let original = try await store.loadNoteContent(id: id)
        await backend.simulateExternalDelete(id: id)
        try await history.archive.clearSavedVersions()
        var db: OpaquePointer?
        try #require(sqlite3_open(directory.appending(path: "versions.sqlite").path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        if failBackup {
            try #require(sqlite3_exec(db, "CREATE TRIGGER full BEFORE INSERT ON versions BEGIN SELECT RAISE(ABORT,'full'); END;",
                                      nil, nil, nil) == SQLITE_OK)
        }
        do {
            if archive { try await store.archiveNote(id: id) }
            else { try await store.deleteNote(id: id) }
            Issue.record("The missing note must not be reported as a successful operation")
        } catch NoteBackendError.noteNotFound {
            #expect(!failBackup)
        } catch HistoryError.unavailable {
            #expect(failBackup)
        }
        await history.flush()
        if failBackup {
            #expect(store.note(for: id) != nil)
            #expect(store.cachedNoteContent(for: id)?.htmlBody == original.htmlBody)
            #expect(history.failure != nil)
            try #require(sqlite3_exec(db, "DROP TRIGGER full", nil, nil, nil) == SQLITE_OK)
            await history.flush()
            _ = await store.checkWorkspaceChangesIfNeeded()
        }
        let versions = try await history.archive.entries(for: id)
        let version = try #require(versions.first)
        #expect(version.kind == .external)
        #expect(try await history.archive.body(for: version.id).html == original.htmlBody)
        #expect(store.note(for: id) == nil)
    }

    @Test("Losing the whole folder during a delete preflight keeps the last visible copy",
          arguments: [false, true])
    func missingWorkspace(_ switchFolder: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (waiting, resume) = AsyncStream<Void>.makeStream()
        defer { signal.finish(); resume.finish() }
        let backend = MockNoteBackend(beforeRead: {
            signal.yield()
            for await _ in waiting { break }
        })
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore(), history: history)
        store.hasAgentAccess = { true }
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let home = try #require(store.activeFolderID)
        let id = NoteID("mock://note/1")
        resume.yield()
        let original = try await store.loadNoteContent(id: id)
        for await _ in started { break }
        let deletion = Task {
            defer { signal.finish() }
            try await store.deleteNote(id: id)
        }
        for await _ in started { break }
        await backend.simulateExternalDeleteFolder(id: home)
        if switchFolder { await store.switchWorkspace(to: MockNoteBackend.sampleWorkFolderID) }
        else { _ = await store.loadFolders() }
        #expect(store.cachedNoteContent(for: id)?.htmlBody == original.htmlBody)
        resume.finish()
        await #expect(throws: NoteBackendError.self) { try await deletion.value }
        await history.flush()
        let versions = try await history.archive.entries(for: id)
        let saved = try #require(versions.first)
        #expect(try await history.archive.body(for: saved.id).html == original.htmlBody)
        #expect(!store.hasUnfinishedEdits)
    }

    @Test("Deletion protects new input while SQLite is busy and the draft becomes a real note",
          arguments: ["buffer", "normalized", "conflict", "typed", "untouched"])
    func promotionDuringDelete(_ action: String) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let (gate, delivery) = AsyncStream<Void>.makeStream()
        defer { delivery.finish() }
        let backend = MockNoteBackend(beforeCreate: { for await _ in gate { break } })
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore(),
                                   debounceDuration: .seconds(60), history: history)
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        if action == "normalized" { await backend.normalizeNextWrite(to: "<div><span>seed</span></div>") }
        let draft = try #require(store.beginOptimisticNoteCreation(title: "seed", htmlBody: "<div>seed</div>")).id
        if action == "conflict" {
            store.scheduleSave(noteID: draft, htmlBody: "<div>typed</div>", optimisticPlainText: "typed")
        }
        await history.flush()
        try await history.archive.clearSavedVersions()
        var db: OpaquePointer?
        try #require(sqlite3_open(directory.appending(path: "versions.sqlite").path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        try #require(sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK)
        let (started, signal) = AsyncStream<Void>.makeStream()
        let token = UUID()
        var dirty = false
        store.registerPendingEditCommitter(for: draft, token: token, isDirty: { dirty }) {
            signal.yield()
            if dirty {
                dirty = false
                store.scheduleSave(noteID: draft, htmlBody: "<div>late</div>", optimisticPlainText: "late")
            }
        }
        defer { signal.finish(); store.unregisterPendingEditCommitter(token: token) }
        let deletion = Task {
            defer { signal.finish() }
            try await store.deleteNote(id: draft)
        }
        for await _ in started { break }
        if action == "conflict" { await backend.setPermissionState(.denied) }
        if action == "typed" { store.scheduleSave(noteID: draft, htmlBody: "<div>late</div>", optimisticPlainText: "late") }
        delivery.finish()
        let real = await store.awaitDraftResolution(for: draft)
        if action == "buffer" { dirty = true }
        try #require(sqlite3_exec(db, "ROLLBACK", nil, nil, nil) == SQLITE_OK)
        let result = await deletion.result
        await store.flushAllSaves()
        if action == "conflict" {
            guard case .failure(NoteBackendError.conflictDetected) = result else {
                Issue.record("Expected a sync conflict, got \(result)")
                return
            }
            #expect(store.conflictedDrafts[draft]?.localPlainText == "typed")
            return
        }
        let promoted = try #require(real)
        if action == "normalized" || action == "untouched" {
            try result.get()
            #expect(store.note(for: promoted) == nil)
            #expect(try await history.archive.entries(for: draft).isEmpty)
            let retained = try await history.archive.entries(for: promoted)
            #expect(retained.filter { $0.kind == .removed }.count == 1)
        } else {
            if case .success = result { Issue.record("Deleted text typed after the request") }
            #expect(store.note(for: promoted) != nil)
            #expect(try await backend.fetchNoteContent(id: promoted).plainText == "late")
        }
    }

    @Test("Reads cannot authorize a stale rollback while deletion has paused the writer",
          arguments: ["reload", "prefetch", "poll", "mounted", "newer", "missingRead", "missingOpen", "quit"],
          [false, true])
    func competingRead(_ scenario: String, sameSecond: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let (reads, started) = AsyncStream<Void>.makeStream()
        let (wait, release) = AsyncStream<Void>.makeStream()
        defer { started.finish(); release.finish() }
        actor ReadIndex {
            var value = 0
            func next() -> Int { value += 1; return value }
        }
        let index = ReadIndex()
        let backend = MockNoteBackend(beforeRead: {
            if await index.next() == 2 {
                started.yield()
                for await _ in wait { break }
            }
        })
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore(),
                                   debounceDuration: .seconds(60), history: history)
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let id = NoteID("mock://note/1")
        let original = try await store.loadNoteContent(id: id)
        store.scheduleSave(noteID: id, htmlBody: "<div>E1</div>", optimisticTitle: "E1", optimisticPlainText: "E1")
        let deletion = Task {
            defer { started.finish() }
            try await store.deleteNote(id: id)
        }
        var paused = false
        for await _ in reads { paused = true; break }
        try #require(paused)
        if scenario == "quit" {
            store.cancelAllPendingSaves()
            deletion.cancel()
            release.finish()
            await #expect(throws: CancellationError.self) { try await deletion.value }
            await store.flushAllSaves()
            #expect(await backend.recordedUpdateAttempts() == 0)
            #expect(try await backend.fetchNoteContent(id: id) == original)
            let saved = try #require(try await history.archive.entries(for: id).first { $0.kind == .draft })
            #expect(try await history.archive.body(for: saved.id).text == "E1")
            return
        }
        let missing = scenario.hasPrefix("missing")
        if missing {
            await backend.simulateExternalDelete(id: id)
        } else {
            let date = original.modifiedAt.addingTimeInterval(sameSecond ? 0 : 3)
            await backend.simulateExternalEdit(id: id, htmlBody: "<div>R2</div>", plainText: "R2", modifiedAt: date)
        }
        switch scenario {
        case "missingOpen":
            _ = try? await store.openInNotesApp(id: id)
        case "mounted":
            let remote = try await backend.fetchNoteContent(id: id)
            #expect(!store.acceptLoadedContent(remote))
            // The backup guard alone could reject the first attempt. Retry
            // after the journal has settled to exercise the version guard.
            await history.flush()
            #expect(!store.acceptLoadedContent(remote))
        default:
            if scenario == "poll" { _ = await store.refreshActiveWorkspace(isBackground: true) }
            _ = try? await store.loadNoteContent(id: id, forceReload: true, prefetch: scenario == "prefetch")
        }
        #expect(store.note(for: id)?.title == "E1")
        #expect(store.cachedNoteContent(for: id)?.plainText == "E1")
        let expected = scenario == "newer" ? "E2" : "E1"
        if scenario == "newer" {
            store.scheduleSave(noteID: id, htmlBody: "<div>E2</div>", optimisticTitle: "E2", optimisticPlainText: "E2")
        }
        release.finish()
        await #expect(throws: NoteBackendError.self) { try await deletion.value }
        await store.flushAllSaves()
        if !missing {
            #expect(try await backend.fetchNoteContent(id: id).plainText == "R2")
        }
        let conflict = try #require(store.conflictedDrafts[id])
        #expect(conflict.title == expected && conflict.localPlainText == expected)
        #expect(conflict.isDeletedRemotely == missing)
        #expect(store.note(for: id)?.title == expected)
        #expect(!store.conflictsOutsideDeck.contains { $0.noteID == id })
    }

    @Test("Cancelling archive leaves no action error and does not remove the note")
    func archiveCancellation() async throws {
        let store = WorkspaceStore(backend: MockNoteBackend(), metadataStore: InMemoryMetadataStore())
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        store.setArchiveFolder(MockNoteBackend.sampleWorkFolderID)
        let id = NoteID("mock://note/1")
        let archive = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await store.archiveNote(id: id)
        }
        await #expect(throws: CancellationError.self) { try await archive.value }
        #expect(store.lastErrorMessage == nil)
        #expect(store.note(for: id) != nil)
        #expect(!store.hasUnfinishedEdits)
    }
}
