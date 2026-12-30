import Foundation
import Testing
@testable import StickyNote

@Suite("WorkspaceStore & SyncCoordinator")
struct WorkspaceStoreTests {
    @Test("Read-only is a per-note preference, including for metadata written before the switch existed")
    @MainActor
    func readOnlyMetadata() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let legacy = #"{"mock://note/1":{"color":"mint","deckOrder":0,"isPinned":true}}"#
        try Data(legacy.utf8).write(to: file)
        let id = NoteID("mock://note/1")
        let backend = MockNoteBackend()
        let store = WorkspaceStore(backend: backend, metadataStore: LocalMetadataStore(fileURL: file))
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        #expect(store.note(for: id)?.uiState == NoteUIState(color: .mint, isPinned: true))
        let editor = UUID()
        store.registerPendingEditCommitter(for: id, token: editor, isDirty: { true }, commit: {})
        #expect(!store.setReadOnly(true, for: id))
        #expect(store.note(for: id)?.uiState.isReadOnly == false)
        store.unregisterPendingEditCommitter(token: editor)
        #expect(store.setReadOnly(true, for: id))
        let reopened = WorkspaceStore(backend: backend, metadataStore: LocalMetadataStore(fileURL: file))
        try #require(await reopened.connectWorkspace(promptIfNeeded: false))
        #expect(reopened.notes.filter { $0.uiState.isReadOnly }.map(\.id) == [id])
        #expect(reopened.note(for: id)?.isLocked == false)
        reopened.setReadOnly(false, for: id)
        #expect(LocalMetadataStore(fileURL: file).uiState(for: id) == NoteUIState(color: .mint, isPinned: true))
        #expect(await backend.recordedUpdateAttempts() == 0)
    }

    @Test("Enabling read-only commits only this note and carries its buffered edit and preference through promotion")
    @MainActor
    func readOnlyDraft() async throws {
        let metadata = InMemoryMetadataStore()
        let backend = MockNoteBackend()
        let store = WorkspaceStore(backend: backend, metadataStore: metadata, debounceDuration: .seconds(30))
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let draft = try #require(store.beginOptimisticNoteCreation())
        let editor = UUID(), other = UUID()
        var commits = 0
        store.registerPendingEditCommitter(for: draft.id, token: editor) {
            #expect(store.note(for: draft.id)?.uiState.isReadOnly == false)
            commits += 1
            store.scheduleSave(noteID: draft.id, htmlBody: "<div>输入</div>", optimisticPlainText: "输入")
        }
        store.registerPendingEditCommitter(for: NoteID("mock://note/1"), token: other) {
            Issue.record("Committed an unrelated editor")
        }
        store.setReadOnly(true, for: draft.id)
        store.setReadOnly(true, for: draft.id)
        store.unregisterPendingEditCommitter(token: editor)
        store.unregisterPendingEditCommitter(token: other)
        #expect(commits == 1)
        let id = try #require(await store.awaitDraftResolution(for: draft.id))
        await store.flushAllSaves()
        #expect(metadata.uiState(for: draft.id) == nil)
        #expect(metadata.uiState(for: id)?.isReadOnly == true)
        #expect(try await backend.fetchNoteContent(id: id).plainText == "输入")
        #expect(await backend.recordedUpdateAttempts() == 1)
        store.setReadOnly(false, for: draft.id)
        #expect(store.note(for: id)?.uiState.isReadOnly == false)
    }

    @Test("The deletion signal fires once after backend success while the last paper is still present")
    @MainActor
    func deletionHandoff() async throws {
        let backend = MockNoteBackend()
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        await store.loadFolders()
        await store.refreshActiveWorkspace()
        let id = try #require(store.notes.first?.id)
        var captured: [NoteID] = []
        store.onWillRemoveNote = { [weak store] deleting, kind in
            #expect(kind == .delete)
            #expect(store?.note(for: deleting) != nil)
            captured.append(deleting)
        }
        await backend.setPermissionState(.denied)
        await #expect(throws: NoteBackendError.self) { try await store.deleteNote(id: id) }
        #expect(captured.isEmpty)
        #expect(store.note(for: id) != nil)
        await backend.setPermissionState(.authorized)
        try await store.deleteNote(id: id)
        #expect(captured == [id])
        #expect(store.note(for: id) == nil)
    }

    @Test("Archive animates exactly once after the move succeeds, before removing the source paper")
    @MainActor
    func archiveHandoff() async throws {
        let backend = MockNoteBackend()
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        await store.loadFolders()
        store.setArchiveFolder(MockNoteBackend.sampleArchiveFolderID)
        await store.refreshActiveWorkspace()
        let id = try #require(store.notes.first?.id)
        var captured: [NoteID] = []
        store.onWillRemoveNote = { [weak store] note, kind in
            #expect(kind == .archive)
            #expect(store?.note(for: note) != nil)
            captured.append(note)
        }
        await backend.setPermissionState(.denied)
        await #expect(throws: NoteBackendError.self) { try await store.archiveNote(id: id) }
        #expect(captured.isEmpty)
        #expect(store.note(for: id) != nil)
        await backend.setPermissionState(.authorized)
        try await store.archiveNote(id: id)
        #expect(captured == [id])
        #expect(store.note(for: id) == nil)
    }

    @Test("Note lookup tracks moves, in-place edits, insertion and deletion")
    @MainActor
    func indexedNoteMutations() async throws {
        let store = WorkspaceStore(backend: MockNoteBackend(), metadataStore: InMemoryMetadataStore())
        await store.loadFolders()
        await store.refreshActiveWorkspace()
        let first = try #require(store.notes.first)
        store.reorderNote(id: first.id, toIndex: Int.max)
        store.togglePin(for: first.id)
        store.setColor(.sky, for: first.id)
        let frame = NoteRect(x: 15, y: 31, width: 360, height: 400)
        store.updateFloatingFrame(frame, for: first.id)
        let inserted = try await store.createNote(title: "插入", htmlBody: "<div>测试</div>")
        #expect(store.note(for: inserted.id)?.deckOrder == 0)
        #expect(store.note(for: first.id)?.deckOrder == store.notes.count - 1)
        try await store.deleteNote(id: inserted.id)
        #expect(store.note(for: inserted.id) == nil)
        let moved = try #require(store.note(for: first.id))
        #expect(moved.isPinned != first.isPinned)
        #expect(moved.color == .sky)
        #expect(moved.uiState.floatingFrame == frame)
        for (index, note) in store.notes.enumerated() {
            #expect(store.note(for: note.id) == note)
            #expect(note.deckOrder == index)
        }
    }

    @Test("Extreme JSON orders retain distinct ranks, presentation and manual order on disk",
          arguments: [false, true])
    @MainActor
    func restoreExtremeOrders(corruptPeer: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appending(path: "ui.json")
        let ids = (1...4).map { NoteID("mock://note/\($0)") }
        let frame = NoteRect(x: -5, y: 1, width: 400, height: 220)
        let raw = [
            ids[0].rawValue: NoteUIState(color: .mint, deckOrder: .max, isPinned: true, floatingFrame: frame),
            ids[1].rawValue: NoteUIState(deckOrder: .min + 1),
            ids[2].rawValue: NoteUIState(deckOrder: .min),
            ids[3].rawValue: NoteUIState(deckOrder: .max - 1)
        ]
        var data = try JSONEncoder().encode(raw)
        if corruptPeer { data.insert(contentsOf: #""bad":null,"#.utf8, at: 1) }
        try data.write(to: file)
        let metadata = LocalMetadataStore(fileURL: file)
        let expected = [ids[2], ids[1], ids[3], ids[0]]
        let ranks = try expected.map { try #require(metadata.uiState(for: $0)?.deckOrder) }
        #expect(ranks == ranks.sorted() && Set(ranks).count == ids.count)
        #expect(!ranks.contains(.min) && !ranks.contains(.max))
        let backend = MockNoteBackend()
        let store = WorkspaceStore(backend: backend, metadataStore: metadata)
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        #expect(store.notes.map(\.id) == expected)
        let inserted = try await store.createNote(title: "新的")
        #expect(store.notes.map(\.id) == [inserted.id] + expected)
        store.reorderNote(id: inserted.id, toIndex: 2)
        let reopened = WorkspaceStore(backend: backend, metadataStore: LocalMetadataStore(fileURL: file))
        try #require(await reopened.connectWorkspace(promptIfNeeded: false))
        #expect(reopened.notes.map(\.id) == [ids[2], ids[1], inserted.id, ids[3], ids[0]])
        #expect(reopened.notes.map(\.deckOrder) == Array(0...4))
        let retained = try #require(reopened.note(for: ids[0]))
        #expect(retained.color == .mint && retained.isPinned && retained.uiState.floatingFrame == frame)
    }

    @Test("Newly discovered notes append in order when only one or no ranks remain",
          arguments: [Int.max, Int.max - 1])
    @MainActor
    func allocateFinalRanks(_ upper: Int) async throws {
        let ids = (1...4).map { NoteID("mock://note/\($0)") }
        let metadata = InMemoryMetadataStore(initialStates: [
            ids[0]: NoteUIState(deckOrder: upper), ids[2]: NoteUIState(deckOrder: upper - 1)
        ])
        let backend = MockNoteBackend()
        let store = WorkspaceStore(backend: backend, metadataStore: metadata)
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let expected = [ids[2], ids[0], ids[1], ids[3]]
        #expect(store.notes.map(\.id) == expected)
        #expect(expected.map { metadata.uiState(for: $0)?.deckOrder } == [0, 1, 2, 3])
        try #require(await store.refreshActiveWorkspace())
        #expect(store.notes.map(\.id) == expected)
    }

    @Test("Consecutive optimistic insertions can cross the lower limit before promotion")
    @MainActor
    func allocateFirstRanks() async throws {
        let metadata = InMemoryMetadataStore(initialStates: [NoteID("mock://note/1"): NoteUIState(deckOrder: .min + 1)])
        let store = WorkspaceStore(backend: MockNoteBackend(), metadataStore: metadata)
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let expected = store.notes.map(\.id)
        let one = try #require(store.beginOptimisticNoteCreation(title: "甲"))
        let two = try #require(store.beginOptimisticNoteCreation(title: "乙"))
        #expect(store.notes.map(\.id) == [two.id, one.id] + expected)
        #expect(metadata.uiState(for: one.id) == nil && metadata.uiState(for: two.id) == nil)
        let first = try #require(await store.awaitDraftResolution(for: one.id))
        let second = try #require(await store.awaitDraftResolution(for: two.id))
        try #require(await store.refreshActiveWorkspace())
        #expect(store.notes.map(\.id) == [second, first] + expected)
        #expect(store.notes.map(\.deckOrder) == Array(0...5))
    }

    @Test("Reordering across neighbours survives refresh and a new workspace store")
    @MainActor
    func persistManualOrder() async {
        let backend = MockNoteBackend()
        let metadata = InMemoryMetadataStore()
        let store = WorkspaceStore(backend: backend, metadataStore: metadata)
        await store.loadFolders()
        await store.refreshActiveWorkspace()
        let ids = store.notes.map(\.id)
        guard ids.count == 4 else { Issue.record("Expected four mock notes"); return }
        store.reorderNote(id: ids[0], toIndex: 2)
        store.reorderNote(id: ids[3], toIndex: 1)
        let expected = [ids[1], ids[3], ids[2], ids[0]]
        await store.refreshActiveWorkspace()
        #expect(store.notes.map(\.id) == expected)
        let reopened = WorkspaceStore(backend: backend, metadataStore: metadata)
        await reopened.loadFolders()
        await reopened.refreshActiveWorkspace()
        #expect(reopened.notes.map(\.id) == expected)
    }

    @Test("Loads folders, auto-selects StickyNote workspace, and switches between folders")
    @MainActor
    func loadsAndSwitchesWorkspaces() async {
        let backend = MockNoteBackend()
        let metadata = InMemoryMetadataStore()
        let store = WorkspaceStore(
            backend: backend,
            metadataStore: metadata,
            debounceDuration: .milliseconds(25)
        )

        await store.loadFolders()
        #expect(store.folders.count == 3)
        #expect(store.activeFolderID == MockNoteBackend.sampleWorkspaceFolderID)

        await store.refreshActiveWorkspace()
        #expect(store.notes.count == 4)

        await store.switchWorkspace(to: MockNoteBackend.sampleWorkFolderID)
        #expect(store.activeFolderID == MockNoteBackend.sampleWorkFolderID)
        #expect(store.notes.count == 1)
        #expect(store.notes.first?.title == "Q3 产品迭代想法")
    }

    @Test("Debounced saves coalesce rapid edits and flush writes immediately")
    @MainActor
    func debouncedSaveAndFlush() async throws {
        let backend = MockNoteBackend()
        let metadata = InMemoryMetadataStore()
        let store = WorkspaceStore(
            backend: backend,
            metadataStore: metadata,
            debounceDuration: .milliseconds(120)
        )

        await store.loadFolders()
        await store.refreshActiveWorkspace()

        let targetID = NoteID("mock://note/1")
        store.scheduleSave(noteID: targetID, htmlBody: "<div><h1>第一版</h1></div>")
        store.scheduleSave(noteID: targetID, htmlBody: "<div><h1>最终版</h1></div><div>最新内容</div>")
        #expect(store.hasPendingSave(for: targetID) == true)

        await store.flushSave(noteID: targetID)
        #expect(store.hasPendingSave(for: targetID) == false)

        let saved = try await backend.fetchNoteContent(id: targetID)
        #expect(saved.title == "最终版")
        #expect(saved.plainText.contains("最新内容"))
    }

    @Test("Terminal write errors clear pending save state cleanly")
    @MainActor
    func terminalWriteErrorClearsPendingSave() async {
        let backend = MockNoteBackend()
        let metadata = InMemoryMetadataStore()
        let store = WorkspaceStore(
            backend: backend,
            metadataStore: metadata,
            debounceDuration: .milliseconds(50)
        )

        await store.loadFolders()
        await store.refreshActiveWorkspace()

        let lockedID = NoteID("mock://note/4")
        store.scheduleSave(noteID: lockedID, htmlBody: "<div>attempt</div>")
        #expect(store.hasPendingSave(for: lockedID) == true)

        await store.flushSave(noteID: lockedID)
        #expect(store.hasPendingSave(for: lockedID) == false)
        #expect(store.lastErrorMessage != nil)
    }

    @Test("Detects external modifications from Apple Notes during incremental refresh")
    @MainActor
    func detectsExternalModifications() async {
        let backend = MockNoteBackend()
        let metadata = InMemoryMetadataStore()
        let store = WorkspaceStore(
            backend: backend,
            metadataStore: metadata,
            debounceDuration: .milliseconds(25)
        )

        await store.loadFolders()
        await store.refreshActiveWorkspace()

        let noteID = NoteID("mock://note/2")
        let futureDate = Date().addingTimeInterval(60)
        await backend.simulateExternalEdit(
            id: noteID,
            htmlBody: "<div><h1>来自 iPhone 的修改</h1></div><div>更新了研磨度</div>",
            modifiedAt: futureDate
        )

        await store.refreshActiveWorkspace()
        let updated = store.notes.first { $0.id == noteID }
        #expect(updated?.title == "来自 iPhone 的修改")
        #expect(store.externalChangeRevisions[noteID] == futureDate)
    }

    @Test("Supports creating, colouring, pinning, reordering, archiving, and deleting notes")
    @MainActor
    func noteOperationsAndMetadataSync() async throws {
        let backend = MockNoteBackend()
        let metadata = InMemoryMetadataStore()
        let store = WorkspaceStore(
            backend: backend,
            metadataStore: metadata,
            debounceDuration: .milliseconds(25)
        )

        await store.loadFolders()
        store.setArchiveFolder(MockNoteBackend.sampleArchiveFolderID)
        await store.refreshActiveWorkspace()

        let created = try await store.createNote(
            title: "临时想法",
            htmlBody: "<div><h1>临时想法</h1></div><div>测试正文</div>"
        )
        #expect(store.notes.first?.id == created.id)

        let originalColor = created.color
        store.cycleColor(for: created.id)
        store.togglePin(for: created.id)
        #expect(metadata.uiState(for: created.id)?.color == originalColor.next())
        #expect(metadata.uiState(for: created.id)?.isPinned == true)

        store.reorderNote(id: created.id, toIndex: 2)
        #expect(store.notes[2].id == created.id)

        try await store.archiveNote(id: created.id)
        #expect(!store.notes.contains { $0.id == created.id })
        let archived = try await backend.fetchNoteSummaries(in: MockNoteBackend.sampleArchiveFolderID)
        #expect(archived.contains { $0.id == created.id })

        let deleteTarget = NoteID("mock://note/2")
        try await store.deleteNote(id: deleteTarget)
        #expect(!store.notes.contains { $0.id == deleteTarget })
        #expect(metadata.uiState(for: deleteTarget) == nil)
    }
}
