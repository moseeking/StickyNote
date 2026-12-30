import Foundation
import Testing
@testable import StickyNote

@Suite("Core Models and Mock Backend")
struct CoreContractsTests {
    @Test("NoteColor cycles through all cases and wraps around")
    func noteColorCyclesCorrectly() {
        var current = NoteColor.yellow
        var visited: [NoteColor] = []

        for _ in NoteColor.allCases {
            visited.append(current)
            current = current.next()
        }

        #expect(visited == NoteColor.allCases)
        #expect(current == .yellow)
    }

    @Test("NoteSummary falls back to placeholder title when blank")
    func noteSummaryDisplayTitleFallback() {
        let summary = NoteSummary(
            id: NoteID("test://1"),
            folderID: NoteFolderID("folder://1"),
            title: "   \n  ",
            snippet: "",
            createdAt: Date(),
            modifiedAt: Date(),
            isLocked: false
        )
        #expect(summary.displayTitle == expectedCopy("无标题便签", "Untitled Note"))
    }

    @Test("New note HTML escapes plain titles only when no explicit body was provided")
    func initialHTML() {
        #expect(NoteContent.initialHTML(title: "", htmlBody: "  \n") == "<div><br></div>")
        #expect(NoteContent.initialHTML(title: "<A & B>", htmlBody: "") ==
            "<div><h1>&lt;A &amp; B&gt;</h1></div><div><br></div>")
        let body = " \n<div>正文 &amp; 正文</div> "
        #expect(NoteContent.initialHTML(title: "标题", htmlBody: body) == body)
    }

    @Test("MockNoteBackend supports CRUD, move (archive), delete and permission checks")
    func mockNoteBackendLifecycle() async throws {
        let backend = MockNoteBackend()

        let permission = await backend.checkPermission()
        #expect(permission == .authorized)

        let folders = try await backend.fetchFolders()
        #expect(folders.count == 3)

        let created = try await backend.createNote(
            in: MockNoteBackend.sampleWorkspaceFolderID,
            title: "新便签",
            htmlBody: "<div><h1>新便签</h1></div><div>第一行内容</div>"
        )
        #expect(created.title == "新便签")

        _ = try await backend.updateNoteBody(
            id: created.id,
            htmlBody: "<div><h1>更新后标题</h1></div><div>已修改正文</div>"
        )
        let content = try await backend.fetchNoteContent(id: created.id)
        #expect(content.title == "更新后标题")
        #expect(content.plainText.contains("已修改正文"))

        try await backend.moveNote(id: created.id, to: MockNoteBackend.sampleArchiveFolderID)
        let archivedNotes = try await backend.fetchNoteSummaries(in: MockNoteBackend.sampleArchiveFolderID)
        #expect(archivedNotes.contains { $0.id == created.id })

        try await backend.openInNotesApp(id: created.id)
        let openedIDs = await backend.recordedOpenedNoteIDs()
        #expect(openedIDs == [created.id])

        try await backend.deleteNote(id: created.id)
        let afterDelete = try await backend.fetchNoteSummaries(in: MockNoteBackend.sampleArchiveFolderID)
        #expect(!afterDelete.contains { $0.id == created.id })
    }

    @Test("MockNoteBackend rejects edits on locked notes and when permission is denied")
    func mockNoteBackendErrorGuards() async {
        let backend = MockNoteBackend()
        let lockedID = NoteID("mock://note/4")

        await #expect(throws: NoteBackendError.noteLocked(lockedID)) {
            try await backend.updateNoteBody(id: lockedID, htmlBody: "<div>hack</div>")
        }

        await backend.setPermissionState(.denied)
        await #expect(throws: NoteBackendError.permissionDenied) {
            try await backend.fetchFolders()
        }
    }

    @Test("InMemoryMetadataStore removes only the requested note state")
    @MainActor
    func inMemoryMetadataStoreRemoval() {
        let store = InMemoryMetadataStore()
        let keepID = NoteID("mock://note/1")
        let staleID = NoteID("mock://note/old")

        store.save(NoteUIState(color: .mint, deckOrder: 1, isPinned: true), for: keepID)
        store.save(NoteUIState(color: .rose, deckOrder: 2, isPinned: false), for: staleID)

        store.removeState(for: staleID)

        #expect(store.uiState(for: keepID)?.color == .mint)
        #expect(store.uiState(for: keepID)?.isPinned == true)
        #expect(store.uiState(for: staleID) == nil)
    }
}
