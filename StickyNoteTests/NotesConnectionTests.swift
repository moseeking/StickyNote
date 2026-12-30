import Foundation
import Synchronization
import Testing
@testable import StickyNote

@Suite("Apple Notes connection and recovery")
@MainActor
struct NotesConnectionTests {
    @Test("A stopped worker reports an interruption without losing or replaying an edit",
          arguments: ["folders", "summaries", "read", "save", "reveal", "deleteRead", "delete", "archive", "create"])
    func workerInterrupted(_ route: String) async throws {
        let backend = MockNoteBackend()
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let id = NoteID("mock://note/1")
        let prior = try await store.loadNoteContent(id: id)
        let text = "未保存的草稿 🧩"
        store.setArchiveFolder(MockNoteBackend.sampleArchiveFolderID)
        if route == "delete" {
            await backend.delayNextReadDelivery { await backend.interruptNextRequest() }
        } else {
            await backend.interruptNextRequest()
        }
        switch route {
        case "create": await #expect(throws: NoteBackendError.interrupted) { try await store.createNote() }
        case "archive": await #expect(throws: NoteBackendError.interrupted) { try await store.archiveNote(id: id) }
        case "deleteRead", "delete": await #expect(throws: NoteBackendError.interrupted) { try await store.deleteNote(id: id) }
        case "folders": #expect(await store.loadFolders() == false)
        case "summaries": #expect(await store.refreshActiveWorkspace() == false)
        case "read": await #expect(throws: NoteBackendError.interrupted) { try await store.loadNoteContent(id: id) }
        case "reveal": await #expect(throws: NoteBackendError.interrupted) { try await store.openInNotesApp(id: id) }
        default:
            store.scheduleSave(noteID: id, htmlBody: "<div>\(text)</div>", optimisticPlainText: text)
            await store.flushAllSaves()
        }
        #expect(!Task.isCancelled)
        #expect(store.lastErrorMessage == expectedCopy("同步中断，请检查 Apple 备忘录。", "Sync interrupted. Check Apple Notes."))
        #expect(store.permissionState == .authorized)
        if route == "save" {
            await store.flushAllSaves()
            #expect(store.conflictedDrafts[id]?.localPlainText == text)
            #expect(store.conflictedDrafts[id]?.isWriteUnconfirmed == true)
            #expect(await backend.recordedUpdateAttempts() == 1)
            let remote = try await store.reviewRemoteVersion(for: id)
            #expect(remote == prior)
            try await store.resolveUsingLocal(remote)
            #expect(try await backend.fetchNoteContent(id: id).plainText == text)
            #expect(store.conflictedDrafts[id] == nil)
        } else {
            #expect(await store.reloadWorkspace())
            #expect(store.cachedNoteContent(for: id) == prior)
        }
        #expect(store.lastErrorMessage == nil)
    }

    @Test("Interruption during conflict review or resolution keeps both versions", arguments: [false, true])
    func interruptedConflict(resolve: Bool) async throws {
        let backend = MockNoteBackend()
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let id = NoteID("mock://note/1")
        let prior = try await store.loadNoteContent(id: id)
        await backend.interruptNextRequest()
        store.scheduleSave(noteID: id, htmlBody: "<div>草稿</div>", optimisticPlainText: "草稿")
        await store.flushAllSaves()
        let revision = store.lastErrorRevision
        await backend.interruptNextRequest()
        await #expect(throws: NoteBackendError.interrupted) {
            if resolve { try await store.resolveUsingLocal(prior) }
            else { _ = try await store.reviewRemoteVersion(for: id) }
        }
        #expect(store.lastErrorRevision != revision)
        #expect(store.conflictedDrafts[id]?.localPlainText == "草稿")
        #expect(try await store.reviewRemoteVersion(for: id) == prior)
    }

    @Test("The queue reports the same interruption to its caller and recovery handler")
    func interruptedFlush() async throws {
        let backend = MockNoteBackend()
        let id = NoteID("mock://note/1")
        let queue = NotesSyncCoordinator(backend: backend, debounceDuration: .seconds(30))
        queue.recordConfirmedContent(try await backend.fetchNoteContent(id: id))
        var rejected: NoteBackendError?
        queue.onRejected = { _, _, error in rejected = error as? NoteBackendError }
        await backend.interruptNextRequest()
        queue.scheduleSave(noteID: id, htmlBody: "<div>草稿</div>")
        await #expect(throws: NoteBackendError.interrupted) { try await queue.flush(noteID: id) }
        #expect(rejected == .interrupted)
        #expect(!queue.hasPendingSave(for: id))
    }

    @Test("Cancelling a creation while launching Notes takes precedence over the unavailable state")
    func cancelledCreationLaunch() async {
        let creation = Task {
            let state = await NotesPermissionManager.resolveConnection(
                promptIfNeeded: false, check: { _ in (.notDetermined, true) },
                launch: {
                    withUnsafeCurrentTask { $0?.cancel() }
                    try Task.checkCancellation()
                }
            )
            try AppleNotesBackend.requireCreationAccess(state)
        }
        await #expect(throws: CancellationError.self) { try await creation.value }
    }

    @Test("An intentionally cancelled refresh does not replace a previous sync message")
    func cancelledRefresh() async throws {
        let backend = MockNoteBackend()
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let revision = store.lastErrorRevision
        await backend.interruptNextRequest()
        let refresh = Task { await store.loadFolders() }
        refresh.cancel()
        #expect(await refresh.value == false)
        #expect(store.lastErrorRevision == revision)
        #expect(store.lastErrorMessage == nil)
    }

    @Test("An interrupted Notes launch does not expose a Swift error")
    func launchInterrupted() async {
        let result = await NotesPermissionManager.resolveConnection(
            promptIfNeeded: false,
            check: { _ in (.notDetermined, true) },
            launch: { throw CancellationError() }
        )
        guard case .unavailable(let detail) = result else { Issue.record("Expected unavailable"); return }
        #expect(detail.text == expectedCopy("同步中断，请检查 Apple 备忘录。", "Sync interrupted. Check Apple Notes."))
    }

    @Test("A stalled create leaves the draft editable and saves early input exactly once")
    func typingWhileNotesStarts() async throws {
        let (gate, latch) = AsyncStream<Void>.makeStream()
        let backend = MockNoteBackend(notes: [], beforeCreate: {
            for await _ in gate { break }
        })
        defer { latch.finish() }
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        await store.connectWorkspace(promptIfNeeded: false)
        let draft = try #require(store.beginOptimisticNoteCreation())
        let text = "刚刚输入的内容"
        store.scheduleSave(noteID: draft.id, htmlBody: "<div>\(text)</div>", optimisticPlainText: text)
        #expect(store.isPendingDraftNote(draft.id))
        #expect(store.cachedNoteContent(for: draft.id)?.plainText == text)
        let folder = try #require(store.activeFolderID)
        #expect(try await backend.fetchNoteSummaries(in: folder).isEmpty)
        latch.yield()
        let realID = try #require(await store.awaitDraftResolution(for: draft.id))
        await store.flushSave(noteID: realID)
        #expect(try await backend.fetchNoteSummaries(in: folder).map(\.id) == [realID])
        #expect(try await backend.fetchNoteContent(id: realID).plainText == text)
    }

    @Test("A folder lost during creation preserves typed text without creating in a fallback folder")
    func lostFolderDuringCreate() async throws {
        let (gate, latch) = AsyncStream<Void>.makeStream()
        let backend = MockNoteBackend(notes: [], beforeCreate: {
            for await _ in gate { break }
        })
        defer { latch.finish() }
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        await store.connectWorkspace(promptIfNeeded: false)
        let folder = try #require(store.activeFolderID)
        let draft = try #require(store.beginOptimisticNoteCreation())
        store.scheduleSave(noteID: draft.id, htmlBody: "<div>手记</div>", optimisticPlainText: "手记")
        await backend.simulateExternalDeleteFolder(id: folder)
        latch.yield()
        #expect(await store.awaitDraftResolution(for: draft.id) == nil)
        #expect(store.conflictedDrafts[draft.id]?.localPlainText == "手记")
        #expect(store.conflictedDrafts[draft.id]?.isDeletedRemotely == true)
        #expect(try await backend.fetchNoteSummaries(in: MockNoteBackend.sampleWorkFolderID).isEmpty)
    }

    @Test("A stalled silent check shares one thread, does not launch or prompt, and ignores late authorization")
    func silentTimeout() async throws {
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let calls = Mutex<[Bool]>([])
        let manager = NotesPermissionManager(passiveTimeout: .milliseconds(95)) { prompt in
            let first = calls.withLock { values in
                values.append(prompt)
                return values.count == 1
            }
            if first {
                _ = gate.wait(timeout: .now() + 3)
                return (.authorized, false)
            }
            return (.notDetermined, false)
        }
        let start = ContinuousClock.now
        let checks = (0..<64).map { _ in Task { await manager.checkStatus() } }
        let state = await NotesPermissionManager.resolveConnection(
            promptIfNeeded: true,
            check: { await manager.checkDetailedStatus(promptIfNeeded: $0) },
            launch: { Issue.record("An unavailable check must not launch Notes") }
        )
        guard case .unavailable = state else { Issue.record("A timeout must not grant or deny access"); return }
        for task in checks { #expect(await task.value == state) }
        #expect(start.duration(to: .now) < .seconds(2))
        for _ in 0..<32 { #expect(await manager.checkStatus() == state) }
        #expect(calls.withLock { $0 } == [false])
        gate.signal()
        let deadline = ContinuousClock.now + .seconds(1)
        var next = state
        while next == state && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
            next = await manager.checkStatus()
        }
        #expect(next == .notDetermined)
        #expect(calls.withLock { $0 } == [false, false])
    }

    @Test("An explicit consent dialog has no silent-query timeout")
    func interactiveDeadline() async {
        let manager = NotesPermissionManager(passiveTimeout: .milliseconds(55)) { prompt in
            guard prompt else { return (.notDetermined, false) }
            Thread.sleep(forTimeInterval: 0.18)
            return (.authorized, false)
        }
        let result = await NotesPermissionManager.resolveConnection(
            promptIfNeeded: true, check: { await manager.checkDetailedStatus(promptIfNeeded: $0) },
            launch: { Issue.record("Unexpected launch") }
        )
        #expect(result == .authorized)
    }

    @Test("Temporary permission unavailability preserves the current folder and unsynced editor")
    func timeoutPreservesDraft() async throws {
        let backend = MockNoteBackend()
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore(), debounceDuration: .seconds(30))
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let home = store.activeFolderID
        let id = try #require(store.notes.first?.id)
        _ = try await store.loadNoteContent(id: id)
        let html = "<div>尚未保存</div>"
        store.scheduleSave(noteID: id, htmlBody: html)
        await backend.setPermissionState(.unavailable("超时"))
        #expect(await !store.connectWorkspace(promptIfNeeded: false))
        #expect(store.activeFolderID == home && store.note(for: id) != nil)
        #expect(store.hasPendingSave(for: id) && !store.canCreateNote)
        #expect(store.cachedNoteContent(for: id)?.htmlBody == html)
        #expect(await backend.recordedUpdateAttempts() == 0)
        await backend.setPermissionState(.authorized)
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        await store.flushAllSaves()
        #expect(try await backend.fetchNoteContent(id: id).htmlBody == html)
    }

    @Test("Cold launch waits for the Notes Apple Events endpoint without prompting")
    func coldLaunch() async {
        var checks: [Bool] = []
        var launches = 0
        let result = await NotesPermissionManager.resolveConnection(
            promptIfNeeded: false,
            check: { prompt in
                checks.append(prompt)
                return checks.count < 3 ? (.notDetermined, true) : (.notDetermined, false)
            },
            launch: { launches += 1 }
        )
        #expect(result == .notDetermined)
        #expect(launches == 1)
        #expect(checks == [false, false, false])
    }

    @Test("A user request prompts once only after Notes is running")
    func explicitConnection() async {
        var isRunning = false
        var checks: [Bool] = []
        let result = await NotesPermissionManager.resolveConnection(
            promptIfNeeded: true,
            check: { prompt in
                checks.append(prompt)
                return (prompt ? .authorized : .notDetermined, !isRunning)
            },
            launch: { isRunning = true }
        )
        #expect(result == .authorized)
        #expect(checks == [false, false, true])
    }

    @Test("Launch failure is distinct from a permission denial")
    func launchFailure() async {
        let result = await NotesPermissionManager.resolveConnection(
            promptIfNeeded: true,
            check: { _ in (.notDetermined, true) },
            launch: { throw NoteBackendError.hostAppUnavailable("启动失败") }
        )
        guard case .unavailable(let detail) = result else { Issue.record("Expected unavailable"); return }
        #expect(detail.text == NoteBackendError.hostAppUnavailable("启动失败").localizedDescription)
    }

    @Test("A saved folder ID cannot bypass permission or folder discovery")
    func recoverAccess() async {
        let backend = MockNoteBackend(permissionState: .denied)
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        store.configureFolders(workspaceFolderID: NoteFolderID("missing"), archiveFolderID: nil)
        let denied = await store.connectWorkspace(promptIfNeeded: false)
        #expect(!denied)
        #expect(!store.canCreateNote)
        #expect(store.folders.isEmpty)
        await backend.setPermissionState(.authorized)
        let connected = await store.connectWorkspace(promptIfNeeded: true)
        #expect(connected)
        #expect(store.activeFolderID == MockNoteBackend.sampleWorkspaceFolderID)
        #expect(store.canCreateNote)
        #expect(!store.notes.isEmpty)
    }

    @Test("No folders requires recovery, an empty folder allows a first note")
    func emptyWorkspace() async throws {
        let unavailable = WorkspaceStore(
            backend: MockNoteBackend(folders: [], notes: []), metadataStore: InMemoryMetadataStore()
        )
        let connected = await unavailable.connectWorkspace(promptIfNeeded: false)
        #expect(!connected)
        #expect(!unavailable.canCreateNote)

        let backend = MockNoteBackend(notes: [])
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        let ready = await store.connectWorkspace(promptIfNeeded: false)
        #expect(ready)
        #expect(store.canCreateNote)
        #expect(store.notes.isEmpty)
        let draft = try #require(store.beginOptimisticNoteCreation())
        let realID = await store.awaitDraftResolution(for: draft.id)
        #expect(realID != nil)
        #expect(store.notes.count == 1)
        #expect(store.notes.first?.id == realID)
    }

    @Test("When Notes rejects creation, notify the UI and allow a fresh attempt after reconnect")
    func createAfterFailure() async throws {
        let backend = MockNoteBackend(notes: [])
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        await store.connectWorkspace(promptIfNeeded: false)
        var failures = 0
        store.onDraftCreationFailed = { failures += 1 }
        await backend.setPermissionState(.denied)
        let draft = try #require(store.beginOptimisticNoteCreation())
        let failedID = await store.awaitDraftResolution(for: draft.id)
        #expect(failedID == nil)
        #expect(failures == 1)
        #expect(!store.canCreateNote)
        #expect(store.notes.isEmpty)
        #expect(store.lastErrorMessage != nil)
        await backend.setPermissionState(.authorized)
        await store.connectWorkspace(promptIfNeeded: true)
        let retry = try #require(store.beginOptimisticNoteCreation())
        let newID = await store.awaitDraftResolution(for: retry.id)
        #expect(newID != nil)
        #expect(store.lastErrorMessage == nil)
        #expect(failures == 1)
    }
}
