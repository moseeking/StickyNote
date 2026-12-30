import Foundation
import os
import Testing
@testable import StickyNote

@Suite("Apple Notes concurrent edits")
@MainActor
struct NotesConflictTests {
    let id = NoteID("mock://note/1")
    let backend = MockNoteBackend()
    let failure = NoteBackendError.scriptExecutionFailed("AppleEvent 处理程序失败。(-10000)")
    let local = "<div>便签里的草稿</div>"
    let external = "<div>备忘录里的内容</div>"

    private func preview(_ html: String, _ text: String) -> String {
        AppleNotesHTMLCodec.conflictPreview(in: html, plainText: text,
            protection: ContentSafetyInspector().inspectHTML(html, purpose: .review).protectionReason)
    }

    @Test("A paused draft keeps the verified warning and replaces it after an explicit retry")
    func pausedWarning() async throws {
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        _ = try await store.loadNoteContent(id: id)
        await backend.failNextUpdate(with: .scriptExecutionFailed(.readback(.bold)))
        store.scheduleSave(noteID: id, htmlBody: "<div><b>AB</b></div>", optimisticPlainText: "AB")
        await store.flushAllSaves()
        #expect(store.conflictedDrafts[id]?.readbackWarning == .bold)
        let remote = try await store.reviewRemoteVersion(for: id)
        let retry = NoteBackendError.scriptExecutionFailed(.readback(.formatting))
        await backend.failNextUpdate(with: retry)
        await #expect(throws: retry) { try await store.resolveUsingLocal(remote) }
        #expect(store.conflictedDrafts[id]?.readbackWarning == .formatting)
        #expect(store.conflictedDrafts[id]?.localPlainText == "AB")
    }

    @Test("Both conflict columns show the same structural list after Notes omits the labels",
          arguments: [true, false])
    func listComparison(_ dash: Bool) {
        let start = dash ? #"<ul class="Apple-dash-list">"# : "<ol>"
        let end = dash ? "</ul>" : "</ol>"
        let local = "<div><h1>TEST</h1></div>\(start)<li>牛奶</li><li>面包</li>\(end)"
        let remote = """
        <div><b><font face=".AppleSystemUIFontBold"><span style="font-size: 24px">TEST</span></font></b></div>
        \(start)
        <li><font face=".PingFangUITextSC-Regular">牛奶</font><br></li>
        <li><font face=".PingFangUITextSC-Regular">面包</font><br></li>
        \(end)

        """
        let original = "TEST\n牛奶\n面包\n"
        let visible = dash ? "TEST\n– 牛奶\n– 面包" : "TEST\n1. 牛奶\n2. 面包"
        #expect(preview(local, visible) == visible)
        #expect(preview(remote, original) == visible)
        #expect(HistoryBody(remote, original).displayText.sameUTF8(as: original))
        #expect(preview(remote, "TEST\n牛奶\n面包！\n") == "TEST\n牛奶\n面包！\n")
        #expect(preview(remote, "TEST\n") == "TEST\n")
    }

    @Test("Only generated labels are restored and the conflict review keeps actual text differences")
    func comparisonBoundaries() {
        let numbered = "<OL start='7'><LI>1. 甲</LI><LI value='9'>乙</LI></OL>"
        #expect(preview(numbered, "1. 甲\n乙") == "7. 1. 甲\n9. 乙")
        #expect(preview(numbered, "7. 1. 甲\n9. 乙") == "7. 1. 甲\n9. 乙")
        #expect(preview("<ol><li>甲</li></ol><div><br></div>", "甲\n\n") == "1. 甲\n")
        #expect(preview("<ol><li>甲</li></ol>", "甲\n\n") == "甲\n\n")
        #expect(preview("<ol><li>甲</li></ol>", "甲 \n") == "甲 \n")
        #expect(preview("<ol><li>é</li></ol>", "e\u{301}\n").sameUTF8(as: "e\u{301}\n"))
        #expect(preview("<div>– 手写</div>", "– 手写\n") == "– 手写\n")
        let dash = "<ul class='Apple-dash-list'>\n<li>A&amp;B</li>\n</ul>\n"
        #expect(preview(dash, "A&B\n") == "– A&B")
        #expect(preview(dash, "- A&B\n") == "- A&B\n")
        for html in ["<ol reversed><li>甲</li></ol>", "<ul><li>甲</li></ul>",
                     "<ul class='Apple-todo-list'><li>甲</li></ul>", "<ol><li data-checked>甲</li></ol>"] {
            #expect(preview(html, "甲\n") == "甲\n")
        }
        #expect(AppleNotesHTMLCodec.conflictPreview(in: numbered, plainText: "1. 甲\n乙",
                                                   protection: .passwordProtected) == localized("已加锁"))
    }

    private func open() async throws -> (WorkspaceStore, NoteContent) {
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        await store.connectWorkspace(promptIfNeeded: false)
        return (store, try await store.loadNoteContent(id: id))
    }

    private func conflict() async throws -> (WorkspaceStore, NoteContent) {
        let (store, initial) = try await open()
        await backend.simulateExternalEdit(id: id, htmlBody: external, modifiedAt: initial.modifiedAt)
        store.scheduleSave(noteID: id, htmlBody: local, optimisticPlainText: "便签里的草稿")
        await store.flushSave(noteID: id)
        #expect(store.conflictedDrafts[id]?.isWriteUnconfirmed == false)
        #expect(store.conflictedDrafts[id]?.localHTMLBody == local)
        let reviewed = try await store.reviewRemoteVersion(for: id)
        #expect(reviewed.htmlBody == external)
        return (store, reviewed)
    }

    @Test("Read-only keeps both versions, blocks local replacement and allows adopting Notes")
    func readOnlyConflict() async throws {
        let (store, reviewed) = try await conflict()
        let attempts = await backend.recordedUpdateAttempts()
        try #require(store.setReadOnly(true, for: id))
        await #expect(throws: NoteBackendError.noteProtected(id)) {
            try await store.resolveUsingLocal(reviewed)
        }
        #expect(store.conflictedDrafts[id]?.localHTMLBody == local)
        #expect(try await store.resolveUsingRemote(reviewed) == reviewed)
        #expect(store.note(for: id)?.uiState.isReadOnly == true)
        #expect(await backend.recordedUpdateAttempts() == attempts)
    }

    @Test("A new Automation grant cannot authorize queued, buffered or offline edits",
          arguments: ["queued", "coalesced", "buffered", "denied", "bufferedDuringDenial", "flushWhileDenied"])
    func interruptedGrant(_ stage: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore(),
                                   debounceDuration: .seconds(20), history: history)
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let original = try await store.loadNoteContent(id: id)
        var dirty = stage == "buffered"
        let token = UUID()
        defer { store.unregisterPendingEditCommitter(token: token) }
        store.registerPendingEditCommitter(for: id, token: token, isDirty: { dirty }, commit: {
            guard dirty else { return }
            dirty = false
            store.scheduleSave(noteID: id, htmlBody: local, optimisticPlainText: "便签里的草稿")
        })
        if stage == "queued" || stage == "coalesced" {
            store.scheduleSave(noteID: id, htmlBody: local, optimisticPlainText: "便签里的草稿")
        }
        await backend.setPermissionState(.denied)
        await store.refreshPermission()
        if stage == "bufferedDuringDenial" { dirty = true }
        if stage == "denied" || stage == "flushWhileDenied" {
            store.scheduleSave(noteID: id, htmlBody: local, optimisticPlainText: "便签里的草稿")
        }
        if stage == "flushWhileDenied" { await store.flushAllSaves() }
        await backend.setPermissionState(.authorized)
        await store.refreshPermission()
        let moreTyping = stage == "coalesced"
        let latest = moreTyping ? "<div>继续输入</div>" : local
        if moreTyping { store.scheduleSave(noteID: id, htmlBody: latest, optimisticPlainText: "继续输入") }
        let concurrent = Task { await store.flushSave(noteID: id) }
        await store.flushAllSaves()
        await concurrent.value
        await history.flush()
        #expect(try await backend.fetchNoteContent(id: id) == original)
        #expect(await backend.recordedUpdateAttempts() == 0)
        #expect(store.conflictedDrafts[id]?.localHTMLBody == latest)
        let entry = try #require(try await history.archive.entries(for: id).first { $0.kind == .draft })
        #expect(try await history.archive.body(for: entry.id).html == latest)
        let reviewed = try await store.reviewRemoteVersion(for: id)
        try await store.resolveUsingLocal(reviewed)
        await history.flush()
        let remaining = try await history.archive.entries(for: id)
        #expect(!remaining.contains { $0.kind == .draft })
        #expect(history.failure == nil)
        #expect(try await backend.fetchNoteContent(id: id).htmlBody == latest)
        #expect(await backend.recordedUpdateAttempts() == 1)
    }

    @Test("An active remote choice excludes a second decision and expires when permission changes",
          arguments: ["concurrent", "permission"])
    func delayedDecision(_ interruption: String) async throws {
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (waiting, resume) = AsyncStream<Void>.makeStream()
        defer { signal.finish(); resume.finish() }
        let delayed = MockNoteBackend(beforeRead: {
            signal.yield()
            for await _ in waiting { break }
        })
        let store = WorkspaceStore(backend: delayed, metadataStore: InMemoryMetadataStore())
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        resume.yield()
        let original = try await store.loadNoteContent(id: id)
        for await _ in started { break }
        await delayed.simulateExternalEdit(id: id, htmlBody: external, modifiedAt: original.modifiedAt)
        store.scheduleSave(noteID: id, htmlBody: local, optimisticPlainText: "便签里的草稿")
        await store.flushSave(noteID: id)
        resume.yield()
        let reviewed = try await store.reviewRemoteVersion(for: id)
        for await _ in started { break }
        let decision = Task { try await store.resolveUsingRemote(reviewed) }
        for await _ in started { break }
        if interruption == "concurrent" {
            await #expect(throws: CancellationError.self) { try await store.resolveUsingLocal(reviewed) }
            resume.finish()
            #expect(try await decision.value == reviewed)
            #expect(store.conflictedDrafts[id] == nil)
        } else {
            await delayed.setPermissionState(.denied)
            await store.refreshPermission()
            await delayed.setPermissionState(.authorized)
            await store.refreshPermission()
            resume.finish()
            await #expect(throws: CancellationError.self) { try await decision.value }
            #expect(store.conflictedDrafts[id]?.localHTMLBody == local)
        }
        #expect(try await delayed.fetchNoteContent(id: id) == reviewed)
        #expect(await delayed.recordedUpdateAttempts() == 1)
    }

    @Test("Returning the missing original to its folder re-enables comparison even without a new timestamp")
    func restoredConflict() async throws {
        let (store, original) = try await open()
        let home = try #require(store.activeFolderID)
        let other = MockNoteBackend.sampleWorkFolderID
        await backend.simulateExternalMove(id: id, to: other)
        store.scheduleSave(noteID: id, htmlBody: local)
        await store.flushSave(noteID: id)
        try #require(store.conflictedDrafts[id]?.isDeletedRemotely == true)
        await backend.simulateExternalMove(id: id, to: home)
        await store.checkWorkspaceChangesIfNeeded()
        #expect(store.conflictedDrafts[id]?.isDeletedRemotely == false)
        #expect(store.conflictedDrafts[id]?.localHTMLBody == local)
        #expect(try await store.reviewRemoteVersion(for: id) == original)
        #expect(try await backend.fetchNoteContent(id: id) == original)
        #expect(await backend.recordedUpdateAttempts() == 1)
    }

    @Test("Review displays decoded symbols and neither choice can replace an equivalent-looking newer original")
    func exactRemoteRevision() async throws {
        let (store, initial) = try await conflict()
        let first = "<div>32 K &#62; 0</div><ul><li>&amp;gt;</li></ul>"
        let changed = first.replacing("K", with: "K")
        await backend.simulateExternalEdit(id: id, htmlBody: first, modifiedAt: initial.modifiedAt)
        let reviewed = try await store.reviewRemoteVersion(for: id)
        #expect(reviewed.plainText.utf8.elementsEqual("32 K > 0\n• &gt;".utf8))
        await backend.simulateExternalEdit(id: id, htmlBody: changed, modifiedAt: initial.modifiedAt)
        await #expect(throws: NoteBackendError.self) { try await store.resolveUsingRemote(reviewed) }
        await #expect(throws: NoteBackendError.self) { try await store.resolveUsingLocal(reviewed) }
        #expect(store.conflictedDrafts[id]?.localHTMLBody == local)
        let fresh = try await store.reviewRemoteVersion(for: id)
        #expect(fresh.htmlBody.utf8.elementsEqual(changed.utf8))
    }

    @Test("A stale save-as-new request cannot discard typing after the user clicked")
    func staleRecreation() async throws {
        let (store, _) = try await open()
        store.scheduleSave(noteID: id, htmlBody: local)
        await backend.simulateExternalDelete(id: id)
        await store.flushSave(noteID: id)
        let draft = try #require(store.conflictedDrafts[id])
        let latest = "<div>新编辑</div><div>不可丢失 🍅</div>"
        let latestText = "新编辑\n不可丢失 🍅"
        let before = store.notes.count
        store.scheduleSave(noteID: id, htmlBody: latest, optimisticTitle: "新编辑", optimisticPlainText: latestText)
        #expect(await store.recreateExternallyDeletedNote(from: id, htmlBody: draft.localHTMLBody, title: draft.title) == nil)
        #expect(store.notes.count == before)
        #expect(store.conflictedDrafts[id]?.localHTMLBody == latest)
        let copy = try #require(await store.recreateExternallyDeletedNote(from: id, htmlBody: latest, title: "新编辑"))
        #expect(store.cachedNoteContent(for: copy.id)?.plainText == latestText)
        #expect(try await backend.fetchNoteContent(id: copy.id).htmlBody == latest)
    }

    @Test("Promoting a temporary ID keeps IME edits protected before the editor registers its new ID",
          arguments: ["archive", "delete"])
    func promotedWhileComposing(_ action: String) async throws {
        let (store, _) = try await open()
        let folder = try #require(store.activeFolderID)
        store.setArchiveFolder(MockNoteBackend.sampleWorkFolderID)
        let draft = try #require(store.beginOptimisticNoteCreation())
        let token = UUID()
        defer { store.unregisterPendingEditCommitter(token: token) }
        store.registerPendingEditCommitter(for: draft.id, token: token, isDirty: { true }, commit: {})
        let promoted = try #require(await store.awaitDraftResolution(for: draft.id))
        #expect(store.hasPendingSave(for: promoted))
        store.registerPendingEditCommitter(for: draft.id, token: token, isDirty: { true }, commit: {})
        #expect(store.hasPendingSave(for: promoted))
        if action == "archive" {
            await #expect(throws: NoteBackendError.self) { try await store.archiveNote(id: promoted) }
        } else {
            await #expect(throws: NoteBackendError.self) { try await store.deleteNote(id: promoted) }
        }
        #expect(store.note(for: promoted)?.folderID == folder)
        #expect(try await backend.fetchNoteContent(id: promoted, in: folder).id == promoted)
    }

    @Test("An edit made by the promoted editor supersedes its temporary buffered body")
    func editOnPromotion() async throws {
        let (store, _) = try await open()
        let draft = try #require(store.beginOptimisticNoteCreation())
        let fresh = "<div>接着编辑</div>"
        store.scheduleSave(noteID: draft.id, htmlBody: local)
        store.onDraftNotePromoted = { [weak store] _, realID in
            store?.scheduleSave(noteID: realID, htmlBody: fresh)
        }
        let promoted = try #require(await store.awaitDraftResolution(for: draft.id))
        try #require(store.cachedNoteContent(for: promoted)?.htmlBody == fresh)
        await store.flushAllSaves()
        #expect(try await backend.fetchNoteContent(id: promoted).htmlBody == fresh)
        #expect(await backend.recordedUpdateAttempts() == 1)
    }

    @Test("Only one save-as-new can proceed and any typing during creation stays on the original draft")
    func overlappingRecovery() async throws {
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (waiting, resume) = AsyncStream<Void>.makeStream()
        defer { signal.finish(); resume.finish() }
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let delayed = MockNoteBackend(beforeCreate: {
            let count = attempts.withLock { $0 += 1; return $0 }
            guard count == 1 else { return }
            signal.yield()
            for await _ in waiting { break }
        })
        let store = WorkspaceStore(backend: delayed, metadataStore: InMemoryMetadataStore())
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        _ = try await store.loadNoteContent(id: id)
        await delayed.simulateExternalDelete(id: id)
        store.scheduleSave(noteID: id, htmlBody: local)
        await store.flushSave(noteID: id)
        let count = store.notes.count
        let first = Task {
            defer { signal.finish() }
            return await store.recreateExternallyDeletedNote(from: id, htmlBody: local, title: "旧稿")
        }
        for await _ in started { break }
        #expect(await store.recreateExternallyDeletedNote(from: id, htmlBody: local, title: "旧稿") == nil)
        #expect(attempts.withLock { $0 } == 1)
        await #expect(throws: CancellationError.self) { try await store.discardExternallyDeletedNote(id: id) }
        store.scheduleSave(noteID: id, htmlBody: external)
        resume.finish()
        #expect(await first.value == nil)
        #expect(store.conflictedDrafts[id]?.localHTMLBody == external)
        #expect(store.notes.count == count + 1)
    }

    @Test("Apple Event -10000 pauses the queue across close, refresh, reopen and continued typing")
    func failedWriteStaysPaused() async throws {
        let (store, initial) = try await open()
        await backend.failNextUpdate(with: failure)
        store.scheduleSave(noteID: id, htmlBody: local, optimisticPlainText: "便签里的草稿")
        await store.flushSave(noteID: id)
        #expect(store.conflictedDrafts[id]?.isWriteUnconfirmed == true)
        #expect(!store.hasPendingSave(for: id))
        #expect(store.cachedNoteContent(for: id) == nil)
        await backend.simulateExternalEdit(id: id, htmlBody: external, modifiedAt: initial.modifiedAt)
        await store.flushAllSaves()
        await store.refreshActiveWorkspace()
        store.prefetchNoteContent(id: id)
        let edited = "<div>继续编辑</div>"
        store.scheduleSave(noteID: id, htmlBody: edited, optimisticPlainText: "继续编辑")
        await store.flushSave(noteID: id)
        #expect(store.conflictedDrafts[id]?.localHTMLBody == edited)
        #expect(try await store.reviewRemoteVersion(for: id).htmlBody == external)
        #expect(await backend.recordedUpdateAttempts() == 1)
        #expect(!store.hasPendingSave(for: id))
    }

    @Test("Adopting Notes retries a torn read and accepts only a settled date for identical content")
    func adoptAfterReadback() async throws {
        let (store, reviewed) = try await conflict()
        let later = reviewed.modifiedAt.addingTimeInterval(1)
        await backend.simulateExternalEdit(id: id, htmlBody: reviewed.htmlBody, plainText: reviewed.plainText, modifiedAt: later)
        await backend.failNextRead(with: .changedDuringRead)
        let adopted = try await store.resolveUsingRemote(reviewed)
        #expect(adopted.modifiedAt == later && adopted.matchesPayload(reviewed))
        #expect(store.conflictedDrafts[id] == nil)
        #expect(await backend.recordedUpdateAttempts() == 1)
    }

    @Test("A new style, plain-text change or clock rollback still invalidates a remote choice",
          arguments: ["style", "text", "earlier"])
    func rejectDifferentPayload(_ mode: String) async throws {
        let (store, reviewed) = try await conflict()
        let html = mode == "style" ? "<i>" + reviewed.htmlBody + "</i>" : reviewed.htmlBody
        let text = mode == "text" ? reviewed.plainText + "\n" : reviewed.plainText
        await backend.simulateExternalEdit(id: id, htmlBody: html, plainText: text,
                                           modifiedAt: reviewed.modifiedAt.addingTimeInterval(mode == "earlier" ? -1 : 1))
        await #expect(throws: NoteBackendError.self) { try await store.resolveUsingRemote(reviewed) }
        #expect(store.conflictedDrafts[id]?.localHTMLBody == local)
        #expect(await backend.recordedUpdateAttempts() == 1)
    }

    @Test("A stable projection error blocks stale exports and keeps new input local until reviewed")
    func unverifiedBody() async throws {
        let (store, original) = try await open()
        let mismatch = NoteBackendError.scriptExecutionFailed(.script("无法确认备忘录正文，富文本和纯文本的空行不一致"))
        await backend.failNextRead(with: mismatch)
        await #expect(throws: mismatch) { try await store.loadNoteContent(id: id) }
        store.clearError(for: id)
        #expect(store.unverifiedReads[id] == mismatch)
        #expect(store.plainTextForDrag(id: id) == nil)
        store.scheduleSave(noteID: id, htmlBody: local, optimisticPlainText: "便签里的草稿")
        await store.flushAllSaves()
        #expect(store.conflictedDrafts[id]?.localHTMLBody == local)
        #expect(await backend.recordedUpdateAttempts() == 0)
        let reviewed = try await store.reviewRemoteVersion(for: id)
        #expect(try await store.resolveUsingRemote(reviewed).matchesSnapshot(original))
        #expect(store.unverifiedReads[id] == nil)
    }

    @Test("A failed read never discards the draft, successful adoption only reads and resets the baseline")
    func remoteChoice() async throws {
        let (store, reviewed) = try await conflict()
        await backend.setPermissionState(.denied)
        do {
            _ = try await store.resolveUsingRemote(reviewed)
            Issue.record("Reading Notes should have failed")
        } catch NoteBackendError.permissionDenied {}
        #expect(store.conflictedDrafts[id]?.localHTMLBody == local)
        await backend.setPermissionState(.authorized)
        let loaded = try await store.resolveUsingRemote(reviewed)
        #expect(loaded == reviewed)
        #expect(store.permissionState == .authorized)
        #expect(store.conflictedDrafts[id] == nil)
        #expect(store.cachedNoteContent(for: id) == reviewed)
        #expect(await backend.recordedUpdateAttempts() == 1)
        store.scheduleSave(noteID: id, htmlBody: "<div>接着写</div>")
        await store.flushSave(noteID: id)
        #expect(try await backend.fetchNoteContent(id: id).plainText == "接着写")
    }

    @Test("Both choices require review again if Notes changes during confirmation, even in the same second")
    func confirmationRaces() async throws {
        let (store, reviewed) = try await conflict()
        let newer = "<div>备忘录又改了</div>"
        await backend.simulateExternalEdit(id: id, htmlBody: newer, modifiedAt: reviewed.modifiedAt)
        do {
            try await store.resolveUsingLocal(reviewed)
            Issue.record("Newer remote content must not be replaced")
        } catch NoteBackendError.conflictDetected {}
        do {
            _ = try await store.resolveUsingRemote(reviewed)
            Issue.record("The reviewed version has changed")
        } catch NoteBackendError.conflictDetected {}
        #expect(store.conflictedDrafts[id]?.localHTMLBody == local)
        #expect(try await backend.fetchNoteContent(id: id).htmlBody == newer)
        let updated = try await store.reviewRemoteVersion(for: id)
        try await store.resolveUsingLocal(updated)
        #expect(store.conflictedDrafts[id] == nil)
        #expect(try await backend.fetchNoteContent(id: id).htmlBody == local)
    }

    @Test("An unseen background read cannot authorize an edit based on the old displayed body")
    func revalidationRace() async throws {
        let (store, displayed) = try await open()
        let token = UUID()
        store.registerOpenEditor(noteID: id, token: token)
        defer { store.unregisterOpenEditor(token: token) }
        await backend.simulateExternalEdit(id: id, htmlBody: external, modifiedAt: displayed.modifiedAt)
        let fresh = try await store.loadNoteContent(id: id, forceReload: true)
        #expect(fresh.htmlBody == external)
        // A keystroke arrives before the editor can present the fetched revision.
        #expect(store.cachedNoteContent(for: id) == displayed)
        store.scheduleSave(noteID: id, htmlBody: local)
        store.acceptLoadedContent(fresh)
        await store.flushSave(noteID: id)
        #expect(store.conflictedDrafts[id]?.localHTMLBody == local)
        #expect(try await backend.fetchNoteContent(id: id).htmlBody == external)
    }

    @Test("A failed explicit replacement is never retried without a new confirmation")
    func failedReplacement() async throws {
        let (store, reviewed) = try await conflict()
        await backend.failNextUpdate(with: failure)
        do {
            try await store.resolveUsingLocal(reviewed)
            Issue.record("The simulated Apple Event should fail")
        } catch NoteBackendError.scriptExecutionFailed {}
        #expect(!store.hasPendingSave(for: id))
        await store.flushSave(noteID: id)
        await store.flushAllSaves()
        #expect(await backend.recordedUpdateAttempts() == 2)
        #expect(try await backend.fetchNoteContent(id: id) == reviewed)
        #expect(store.conflictedDrafts[id]?.localHTMLBody == local)
    }

    @Test("Successive edits use the most recent confirmed body, including on a newly created note")
    func subsequentSaves() async throws {
        let (store, _) = try await open()
        let created = try await store.createNote(title: "新便签")
        for body in [local, "<div>第二次输入</div>"] {
            store.scheduleSave(noteID: created.id, htmlBody: body)
            await store.flushSave(noteID: created.id)
            #expect(try await backend.fetchNoteContent(id: created.id).htmlBody == body)
        }
        let baseline = try await backend.fetchNoteContent(id: created.id)
        await backend.simulateExternalEdit(id: created.id, htmlBody: external, modifiedAt: baseline.modifiedAt)
        store.scheduleSave(noteID: created.id, htmlBody: local)
        await store.flushSave(noteID: created.id)
        #expect(store.conflictedDrafts[created.id] != nil)
        #expect(try await backend.fetchNoteContent(id: created.id).htmlBody == external)
    }

    @Test("Real JXA worker checks original markup and reads back normalized HTML without sending Apple Events")
    func workerGuards() async throws {
        let stub = #"""
        let html = '<div>外部</div>';
        const notesApp = { notes: { byId: id => ({
          id: () => id, passwordProtected: () => false, attachments: [],
          modificationDate: () => new Date(id === 'unknown' ? 0 : 2000),
          get body() { return () => html; },
          plaintext: () => html.slice(5, -6),
          set body(text) {
            if (id === 'busy') { throw { message: 'AppleEvent 处理程序失败。', errorNumber: -10000 }; }
            html = '<div>' + text + '</div>';
          }
        }) } };
        """#
        let script = AppleNotesScripts.persistentNotesWorker.replacing(
            "const notesApp = Application('com.apple.Notes');", with: stub
        )
        try #require(!script.contains("Application("))
        let runner = JXAScriptRunner()
        func attempt(_ note: String, _ body: String, _ baseline: String) async throws -> AppleNotesTimestampDTO {
            try await runner.runWorkerJSON(
                workerScript: script, operation: "updateNoteBody",
                payload: UpdateNoteRequestPayload(
                    noteID: note, htmlBody: body, expectedModifiedAtMs: 2000, expectedHTMLBody: baseline
                ),
                allowCrashRetry: false
            )
        }
        let original = "<div>外部</div>"
        do {
            _ = try await attempt("a", "旧内容", "<div>另一个版本</div>")
            Issue.record("Same-second body mismatch should not write")
        } catch NoteBackendError.conflictDetected(let id, let date) {
            #expect(id == NoteID("a"))
            #expect(date == Date(timeIntervalSince1970: 2))
        }
        for id in ["unknown", "busy"] {
            do {
                _ = try await attempt(id, "不能写入", original)
                Issue.record("Missing timestamp or Apple Event failure was ignored")
            } catch NoteBackendError.scriptExecutionFailed(let detail) {
                if id == "busy" { #expect(detail.text.contains("-10000")) }
            }
        }
        let saved = try await attempt("a", "本地", original)
        #expect(saved.htmlBody == "<div>本地</div>")
        let next = try await attempt("a", "再次保存", try #require(saved.htmlBody))
        #expect(next.htmlBody == "<div>再次保存</div>")
        await runner.shutdownWorker()
    }

    @Test("Adopting Notes keeps the original HTML and guards a change only visible in plaintext")
    func ambiguousOriginal() async throws {
        let (store, initial) = try await conflict()
        let html = "<div>&amp;gt</div>"
        await backend.simulateExternalEdit(id: id, htmlBody: html, plainText: ">", modifiedAt: initial.modifiedAt)
        let review = try await store.reviewRemoteVersion(for: id)
        #expect(HistoryBody(review.htmlBody, review.plainText).displayText == ">")
        let remote = try await store.resolveUsingRemote(review)
        #expect(remote.htmlBody == html)
        #expect(store.conflictedDrafts[id] == nil)
        await backend.simulateExternalEdit(id: id, htmlBody: html, plainText: "&gt", modifiedAt: initial.modifiedAt)
        await #expect(throws: NoteBackendError.self) { try await store.deleteNote(id: id) }
        store.scheduleSave(noteID: id, htmlBody: "<div>&gt;2</div>", optimisticPlainText: ">2")
        await store.flushSave(noteID: id)
        #expect(store.conflictedDrafts[id]?.localPlainText == ">2")
        #expect(try await backend.fetchNoteContent(id: id).plainText == "&gt")
        let fresh = try await store.reviewRemoteVersion(for: id)
        try await store.resolveUsingLocal(fresh)
        #expect(try await backend.fetchNoteContent(id: id).plainText == ">2")
    }
}
