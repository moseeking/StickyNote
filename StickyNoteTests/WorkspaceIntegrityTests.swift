import Foundation
import Testing
@testable import StickyNote

@Suite("v1 data integrity")
@MainActor
struct WorkspaceIntegrityTests {
    let backend = MockNoteBackend()
    let home = MockNoteBackend.sampleWorkspaceFolderID
    let other = MockNoteBackend.sampleWorkFolderID
    let id = NoteID("mock://note/1")
    let local = "<div>待保存 🇨🇳 · α</div>"

    func prepare() async throws -> WorkspaceStore {
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore(), debounceDuration: .seconds(15))
        await store.loadFolders()
        await store.switchWorkspace(to: home)
        _ = try await store.loadNoteContent(id: id)
        return store
    }

    @Test("A listing guards deletion before any editor has reviewed the body",
          arguments: ["title", "snippet", "samePreview", "tail", "hover", "poll", "unchanged"])
    func deleteFromList(_ mode: String) async throws {
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let prefix = mode == "tail" ? String(repeating: "🧩", count: 90) : ""
        let old = "Title\n\(prefix)A B"
        let new = switch mode {
        case "title": "New\nA B"
        case "snippet", "tail": "Title\n\(prefix)A C"
        case "unchanged": old
        default: "Title\nA\nB"
        }
        await backend.simulateExternalEdit(id: id, htmlBody: old, plainText: old, modifiedAt: date)
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        #expect(store.cachedNoteContent(for: id) == nil)
        await backend.simulateExternalEdit(id: id, htmlBody: new, plainText: new, modifiedAt: date)
        if mode == "hover" || mode == "unchanged" {
            _ = try await store.loadNoteContent(id: id, prefetch: true)
        }
        if mode == "poll" { _ = await store.refreshActiveWorkspace() }
        if mode != "unchanged" {
            for _ in 0..<2 {
                await #expect(throws: NoteBackendError.conflictDetected(id, remoteModifiedAt: date)) {
                    try await store.deleteNote(id: id)
                }
            }
            #expect(try await backend.fetchNoteContent(id: id).plainText == new)
            _ = try await store.loadNoteContent(id: id)
        }
        try await store.deleteNote(id: id)
        #expect(store.note(for: id) == nil)
    }

    @Test("Deleting an unopened note checks formatting even when time, title and full text match",
          arguments: ["cold", "hover", "hoverBefore", "refresh", "refreshAfterHover", "unchanged"])
    func sameSecondFormattingDeletion(_ mode: String) async throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        let text = "Title\n内容"
        let before = "<div>Title</div><div>内容</div>"
        let after = mode == "unchanged" ? before : "<div>Title</div><div><b>内容</b></div>"
        await backend.simulateExternalEdit(id: id, htmlBody: before, plainText: text, modifiedAt: date)
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let shown = try #require(store.note(for: id)?.summary)
        if mode == "hoverBefore" { _ = try await store.loadNoteContent(id: id, prefetch: true) }
        await backend.simulateExternalEdit(id: id, htmlBody: after, plainText: text, modifiedAt: date)
        if mode == "hover" || mode == "refreshAfterHover" {
            _ = try await store.loadNoteContent(id: id, prefetch: true)
        }
        if mode.hasPrefix("refresh") { try #require(await store.refreshActiveWorkspace()) }
        if mode != "unchanged" {
            for menu in [shown, store.note(for: id)?.summary] {
                await #expect(throws: NoteBackendError.conflictDetected(id, remoteModifiedAt: date)) {
                    try await store.deleteNote(id: id, presented: menu)
                }
            }
            #expect(try await backend.fetchNoteContent(id: id).htmlBody == after)
            #expect(store.conflictedDrafts[id] == nil)
            _ = try await store.loadNoteContent(id: id, forceReload: true)
        }
        try await store.deleteNote(id: id, presented: store.note(for: id)?.summary)
        #expect(store.note(for: id) == nil)
    }

    @Test("An incomplete listing requires viewing the page, not just hovering or retrying")
    func incompleteDeletionBaseline() async throws {
        let backend = MockNoteBackend(includeHTMLDigests: false)
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let menu = try #require(store.note(for: id)?.summary)
        for hover in [false, true] {
            if hover { _ = try await store.loadNoteContent(id: id, prefetch: true) }
            await #expect(throws: NoteBackendError.deletionNeedsReview) {
                try await store.deleteNote(id: id, presented: menu)
            }
            #expect(store.lastErrorMessage == NoteBackendError.deletionNeedsReview.localizedDescription)
            _ = try await backend.fetchNoteContent(id: id)
        }
        _ = try await store.loadNoteContent(id: id)
        try await store.deleteNote(id: id)
        #expect(store.note(for: id) == nil)
    }

    @Test("Refreshing a newer format-only revision still requires a review before deletion",
          arguments: [false, true])
    func formatChangeDeletion(hover: Bool) async throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        await backend.simulateExternalEdit(id: id, htmlBody: "<div>A</div>", plainText: "A", modifiedAt: date)
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        if hover { _ = try await store.loadNoteContent(id: id, prefetch: true) }
        let newer = date.addingTimeInterval(1)
        await backend.simulateExternalEdit(id: id, htmlBody: "<div><b>A</b></div>", plainText: "A", modifiedAt: newer)
        try #require(await store.refreshActiveWorkspace())
        await #expect(throws: NoteBackendError.conflictDetected(id, remoteModifiedAt: newer)) {
            try await store.deleteNote(id: id)
        }
        _ = try await store.loadNoteContent(id: id)
        try await store.deleteNote(id: id)
    }

    @Test("A stale context menu cannot delete a note that locked during hover")
    func staleMenuLock() async throws {
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let menu = try #require(store.note(for: id)?.summary)
        await backend.simulateLock(id, locked: true, modifiedAt: menu.modifiedAt)
        _ = try await store.loadNoteContent(id: id, prefetch: true)
        await #expect(throws: NoteBackendError.conflictDetected(id, remoteModifiedAt: menu.modifiedAt)) {
            try await store.deleteNote(id: id, presented: menu)
        }
        let current = try #require(store.note(for: id)?.summary)
        #expect(current.isLocked)
        try await store.deleteNote(id: id, presented: current)
    }

    @Test("An agent write does not authorize deleting a previously unopened replacement")
    func unseenAgentWrite() async throws {
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let original = try await backend.fetchNoteContent(id: id)
        let saved = try await store.writeForAgent(original, in: home, html: "<div>new</div>", text: "new")
        await #expect(throws: NoteBackendError.conflictDetected(id, remoteModifiedAt: saved.modifiedAt)) {
            try await store.deleteNote(id: id)
        }
        #expect(try await backend.fetchNoteContent(id: id).plainText == "new")
    }

    @Test("Closing during a body read cannot accept the response on the editor's behalf")
    func closeDuringExternalRead() async throws {
        let store = try await prepare()
        let token = UUID()
        let current = try #require(store.cachedNoteContent(for: id))
        store.registerOpenEditor(noteID: id, token: token)
        await backend.simulateExternalEdit(id: id, htmlBody: "<div>new</div>", plainText: "new",
                                           modifiedAt: current.modifiedAt)
        await backend.delayNextReadDelivery { @MainActor in store.unregisterOpenEditor(token: token) }
        do {
            _ = try await store.loadNoteContent(id: id)
        } catch is CancellationError { }
        await #expect(throws: NoteBackendError.conflictDetected(id, remoteModifiedAt: current.modifiedAt)) {
            try await store.deleteNote(id: id)
        }
        #expect(try await backend.fetchNoteContent(id: id).plainText == "new")
    }

    @Test("Missed notifications and a hover prefetch never authorize deleting an unseen revision",
          arguments: ["newer", "sameSecond", "agent", "closed", "agentClosed"])
    func missedDeliveryDeletion(_ source: String) async throws {
        let store = try await prepare()
        let original = try #require(store.cachedNoteContent(for: id))
        let token = UUID()
        let open = source != "closed" && source != "agentClosed"
        if open { store.registerOpenEditor(noteID: id, token: token) }
        let html = "<div>replacement</div>"
        if source.hasPrefix("agent") {
            _ = try await store.writeForAgent(original, in: home, html: html, text: "replacement")
        } else {
            let date = original.modifiedAt.addingTimeInterval(source == "sameSecond" ? 0 : 4)
            await backend.simulateExternalEdit(id: id, htmlBody: html, plainText: "replacement", modifiedAt: date)
        }
        for _ in 0..<(source == "newer" ? 1 : 4) {
            _ = await store.checkOpenEditorsFreshness()
        }
        if open { store.unregisterOpenEditor(token: token) }
        for step in ["unread", "hover", "mount"] {
            if step == "hover" { _ = try await store.loadNoteContent(id: id, prefetch: true) }
            if step == "mount" {
                store.registerOpenEditor(noteID: id, token: token)
                _ = try await store.loadNoteContent(id: id)
                store.unregisterOpenEditor(token: token)
            }
            do {
                try await store.deleteNote(id: id)
                Issue.record("Deleted an unseen replacement at step \(step)")
                return
            } catch NoteBackendError.conflictDetected { }
            #expect(try await backend.fetchNoteContent(id: id).htmlBody == html)
        }
        if open {
            store.registerOpenEditor(noteID: id, token: token)
            store.didDisplayCachedContent(try #require(store.cachedNoteContent(for: id)))
            store.unregisterOpenEditor(token: token)
        } else {
            _ = try await store.loadNoteContent(id: id)
        }
        try await store.deleteNote(id: id)
        #expect(store.note(for: id) == nil)
    }

    @Test("Only a unique unchanged quote survives another paragraph's remote edit",
          arguments: ["tail", "insert", "changed", "duplicate", "native", "heading", "locked"])
    func localQuoteRevision(_ mode: String) async throws {
        let store = try await prepare()
        let plain = "<div>开头</div><div>引文</div><div>尾段</div>"
        let quoted = plain.replacing("<div>引文</div>", with: "<blockquote>引文</blockquote>")
        await backend.normalizeNextWrite(to: plain)
        store.scheduleSave(noteID: id, htmlBody: quoted, optimisticPlainText: "开头\n引文\n尾段")
        await store.flushAllSaves()
        let saved = try await backend.fetchNoteContent(id: id)
        let layout = try #require(store.note(for: id)?.uiState.quoteLayout)
        #expect(layout.matches(saved))
        let metadata = try JSONEncoder().encode(try #require(store.note(for: id)).uiState)
        #expect(!String(decoding: metadata, as: UTF8.self).contains("引文"))
        let restored = try JSONDecoder().decode(NoteUIState.self, from: metadata)
        let reopened = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore(initialStates: [id: restored]))
        try #require(await reopened.connectWorkspace(promptIfNeeded: false))
        let html = switch mode {
        case "insert": "<div>插入</div>" + plain
        case "changed": plain.replacing("引文", with: "改写")
        case "duplicate": plain + "<div>引文</div>"
        case "native": plain.replacing("<div>尾段</div>", with: "<blockquote>尾段</blockquote>")
        case "heading": plain.replacing("<div>引文</div>", with: "<h2>引文</h2>")
        default: plain.replacing("尾段", with: "尾段！")
        }
        let new = NoteContent(id: id, title: "开头", htmlBody: html,
                              plainText: AppleNotesHTMLCodec.historyText(in: html).text, attachmentCount: 0,
                              isLocked: mode == "locked", modifiedAt: saved.modifiedAt)
        #expect(!layout.matches(new))
        try #require(reopened.acceptLoadedContent(new))
        let current = reopened.note(for: id)?.uiState.quoteLayout
        if mode == "tail" || mode == "insert" {
            #expect(current?.indices == [mode == "insert" ? 2 : 1])
            #expect(current?.matches(new) == true)
        } else {
            #expect(current == nil)
        }
        if mode == "locked" {
            #expect(reopened.cachedNoteContent(for: id) == nil)
        } else {
            #expect(reopened.cachedNoteContent(for: id)?.htmlBody == html)
        }
    }

    @Test("An existing native quote disappearing on write needs review, even when the text survived")
    func lostRemoteQuote() async throws {
        let original = "<blockquote>引文</blockquote><div>正文</div>"
        let edit = original.replacing("正文", with: "正文！")
        await backend.simulateExternalEdit(id: id, htmlBody: original, plainText: "引文\n正文")
        let store = try await prepare()
        await backend.normalizeNextWrite(to: "<div>引文</div><div>正文！</div>")
        store.scheduleSave(noteID: id, htmlBody: edit, optimisticPlainText: "引文\n正文！")
        await store.flushAllSaves()
        #expect(store.conflictedDrafts[id]?.localHTMLBody == edit)
        #expect(store.note(for: id)?.uiState.quoteLayout == nil)
        #expect(await backend.recordedUpdateAttempts() == 1)
    }

    @Test("An unexpected quote map cannot be acknowledged or layered onto another paragraph",
          arguments: ["move", "grow", "partial", "gained"])
    func unexpectedQuoteRange(_ mode: String) async throws {
        let store = try await prepare()
        let first = "<blockquote>甲</blockquote>", second = "<blockquote>乙</blockquote>"
        let a = "<div>甲</div>", b = "<div>乙</div>"
        let submitted = mode == "partial" ? first + second : (mode == "gained" ? a + b : first + b)
        let saved = mode == "grow" ? first + second : (mode == "move" ? a + second : first + b)
        if mode != "gained" {
            #expect(AppleNotesHTMLCodec.lostQuoteStyle(submitted: submitted, saved: saved))
        }
        #expect(AppleNotesHTMLCodec.quoteLayout(submitted: submitted, saved: saved,
                                               text: "甲\n乙", modifiedAt: .now) == nil)
        await backend.normalizeNextWrite(to: saved)
        store.scheduleSave(noteID: id, htmlBody: submitted, optimisticPlainText: "甲\n乙")
        await store.flushAllSaves()
        await store.flushAllSaves()
        #expect(store.conflictedDrafts[id]?.localHTMLBody == submitted)
        #expect(store.note(for: id)?.uiState.quoteLayout == nil)
        #expect(await backend.recordedUpdateAttempts() == 1)
    }

    @Test("Conflict review reaches another workspace without losing the live text", arguments: [false, true])
    func reviewOtherWorkspace(missing: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore(),
                                   history: NoteHistory(directory: directory))
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        _ = try await store.loadNoteContent(id: id)
        await backend.simulateExternalEdit(id: id, htmlBody: "<div>remote</div>", plainText: "remote")
        store.scheduleSave(noteID: id, htmlBody: local, optimisticPlainText: "本机")
        await store.flushAllSaves()
        try #require(store.conflictedDrafts[id] != nil)
        #expect(store.conflictsOutsideDeck.isEmpty)
        await store.switchWorkspace(to: other)
        if missing {
            await backend.simulateExternalDeleteFolder(id: home)
            _ = await store.loadFolders()
        }
        let draft = try #require(store.conflictsOutsideDeck.first)
        #expect(draft.localHTMLBody == local)
        #expect(draft.sourceFolderID == home)
        let navigation = SettingsNavigation()
        navigation.showRecovery()
        #expect(navigation.tab == .history)
        if !missing {
            await store.switchWorkspace(to: home)
            #expect(store.note(for: id) != nil)
            #expect(store.conflictsOutsideDeck.isEmpty)
            #expect(store.conflictedDrafts[id]?.localHTMLBody == local)
        }
    }

    @Test("One editor batch covers all windows and reports a missing folder for recovery")
    func editorProbeRecovery() async throws {
        let store = try await prepare()
        let tokens = [UUID(), UUID()]
        for token in tokens { store.registerOpenEditor(noteID: id, token: token) }
        #expect(store.hasOpenEditors)
        let initial = await backend.recordedFolderStateProbeCount()
        #expect(await store.checkOpenEditorsFreshness() == false)
        #expect(await backend.recordedFolderStateProbeCount() == initial + 1)
        await backend.simulateExternalDeleteFolder(id: home)
        #expect(await store.checkOpenEditorsFreshness())
        for token in tokens { store.unregisterOpenEditor(token: token) }
        #expect(!store.hasOpenEditors)
    }

    @Test("An undelivered revision cannot monopolize probes or advance another editor's baseline",
          arguments: [-20.0, 20.0])
    func refreshFairness(_ delta: Double) async throws {
        let store = try await prepare()
        let first = try #require(store.cachedNoteContent(for: id))
        let second = try await store.loadNoteContent(id: NoteID("mock://note/2"))
        let tokens = [UUID(), UUID()]
        store.registerOpenEditor(noteID: id, token: tokens[0])
        store.registerOpenEditor(noteID: second.id, token: tokens[1])
        defer { for token in tokens { store.unregisterOpenEditor(token: token) } }
        // No receiving view acknowledges the first replacement. It stays
        // eligible for retry throughout the second page's same-second edit.
        await backend.simulateExternalEdit(id: id, htmlBody: "<div>第一份</div>",
                                           modifiedAt: first.modifiedAt.addingTimeInterval(delta))
        try #require(await store.refreshActiveWorkspace(isBackground: true))
        try #require(store.externalChangeRevisions[id] != nil)
        if delta < 0 {
            #expect(store.agentNotePage(in: home, query: first.title, offset: 0, limit: 20).total == 0)
        }
        let initialReads = await backend.recordedSummaryFetchCount()
        let replacement = "<div>第二份</div>"
        await backend.simulateExternalEdit(id: second.id, htmlBody: replacement, modifiedAt: second.modifiedAt)
        for _ in 0..<8 { _ = await store.checkOpenEditorsFreshness() }
        #expect(await backend.recordedSummaryFetchCount() == initialReads)
        #expect(store.externalChangeRevisions[second.id] == second.modifiedAt)
        #expect(store.cachedNoteContent(for: second.id) == nil)
        store.scheduleSave(noteID: second.id, htmlBody: local)
        await store.flushAllSaves()
        #expect(store.conflictedDrafts[second.id] != nil)
        #expect(try await backend.fetchNoteContent(id: second.id).htmlBody == replacement)
    }

    @Test("An earlier Notes timestamp triggers verification while preserving the reviewed deletion baseline",
          arguments: ["manual", "background", "probe", "retry", "direct", "cold"])
    func clockReversal(_ mode: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore(), history: history)
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let original = try await backend.fetchNoteContent(id: id)
        if mode != "cold" { _ = try await store.loadNoteContent(id: id) }
        let stamp = original.modifiedAt.addingTimeInterval(mode == "probe" ? -1 : -600)
        let html = "<div>新标题</div><div>新地址</div>"
        await backend.simulateExternalEdit(id: id, htmlBody: html, modifiedAt: stamp)
        if mode == "retry" {
            await backend.failNextRead(with: .scriptExecutionFailed("稍后重试"))
            _ = await store.refreshActiveWorkspace()
            #expect(store.plainTextForDrag(id: id) == nil)
            #expect(store.agentNotePage(in: home, query: original.title, offset: 0, limit: 20).total == 0)
        }
        switch mode {
        case "direct":
            _ = try await store.loadNoteContent(id: id, forceReload: true)
        case "probe":
            _ = await store.checkWorkspaceChangesIfNeeded()
        default:
            try #require(await store.refreshActiveWorkspace(isBackground: mode == "background"))
        }
        #expect(store.note(for: id)?.modifiedAt == stamp)
        #expect(store.note(for: id)?.title == "新标题")
        #expect(store.note(for: id)?.snippet == "新地址")
        #expect(store.agentNotePage(in: home, query: "新地址", offset: 0, limit: 20).total == 1)
        let drag = store.plainTextForDrag(id: id)
        #expect(drag == nil || drag == "新标题\n新地址")
        let before = await backend.recordedSummaryFetchCount()
        for _ in 0..<3 { _ = await store.checkWorkspaceChangesIfNeeded() }
        #expect(await backend.recordedSummaryFetchCount() == before)
        if mode != "direct" && mode != "cold" {
            for _ in 0..<2 {
                await #expect(throws: NoteBackendError.conflictDetected(id, remoteModifiedAt: stamp)) {
                    try await store.deleteNote(id: id)
                }
            }
        }
        let current = try await store.loadNoteContent(id: id)
        #expect(current.htmlBody == html)
        await history.flush()
        if mode != "cold" {
            let versions = try await history.archive.entries(for: id)
            let previous = try #require(versions.first { $0.kind == .external })
            #expect(try await history.archive.body(for: previous.id).html == original.htmlBody)
        }
        try await store.deleteNote(id: id)
        #expect(store.note(for: id) == nil)
        await history.flush()
        await history.archive.close()
    }

    @Test("A restored original supersedes an earlier snapshot even if its title and date match the visible row",
          arguments: ["delayed", "failed", "poll"])
    func restoredOriginal(_ mode: String) async throws {
        let store = try await prepare()
        let original = try #require(store.cachedNoteContent(for: id))
        let date = original.modifiedAt.addingTimeInterval(-10)
        await backend.simulateExternalEdit(id: id, htmlBody: "<div>中间版本</div>", modifiedAt: date)
        @MainActor @Sendable func restore() async {
            await backend.simulateExternalEdit(id: id, htmlBody: original.htmlBody,
                                               plainText: original.plainText, modifiedAt: original.modifiedAt)
            if mode == "poll" {
                _ = await store.checkWorkspaceChangesIfNeeded()
            } else {
                #expect(await store.refreshActiveWorkspace())
            }
        }
        if mode == "delayed" {
            await backend.delayNextReadDelivery(restore)
        } else {
            await backend.failNextRead(with: .scriptExecutionFailed("临时错误"))
        }
        _ = await store.refreshActiveWorkspace()
        if mode != "delayed" { await restore() }
        #expect(store.cachedNoteContent(for: id) == original)
        #expect(store.note(for: id)?.modifiedAt == original.modifiedAt)
        #expect(store.plainTextForDrag(id: id) == original.plainText)
        #expect(store.agentNotePage(in: home, query: original.title, offset: 0, limit: 20).total == 1)
    }

    @Test("A delayed listing cannot roll back a verified body even if the listing's date looks newer",
          arguments: [-10.0, 10.0])
    func listingOvertaken(_ delta: Double) async throws {
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (waiting, resume) = AsyncStream<Void>.makeStream()
        defer { signal.finish(); resume.finish() }
        actor Gate {
            var held = false
            func hold() { held = true }
            func take() -> Bool { defer { held = false }; return held }
        }
        let gate = Gate()
        let delayed = MockNoteBackend(beforeSummaryDelivery: { _ in
            if await gate.take() {
                signal.yield()
                for await _ in waiting { break }
            }
        })
        let store = WorkspaceStore(backend: delayed, metadataStore: InMemoryMetadataStore())
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let old = try await store.loadNoteContent(id: id)
        await gate.hold()
        let listing = Task { await store.refreshActiveWorkspace() }
        for await _ in started { break }
        let stamp = old.modifiedAt.addingTimeInterval(delta)
        await delayed.simulateExternalEdit(id: id, htmlBody: "<div>确认的版本</div>", modifiedAt: stamp)
        _ = try await store.loadNoteContent(id: id, forceReload: true)
        resume.finish()
        _ = await listing.value
        #expect(store.note(for: id)?.title == "确认的版本")
        #expect(store.note(for: id)?.modifiedAt == stamp)
        #expect(store.plainTextForDrag(id: id) == "确认的版本")
    }

    @Test("Forgetting a settled revision frees its counter but preserves a queued edit")
    func releaseEditCounter() async throws {
        let writer = NotesSyncCoordinator(backend: backend, debounceDuration: .seconds(15))
        let note = try await backend.fetchNoteContent(id: id)
        writer.recordConfirmedModifiedAt(note.modifiedAt, htmlBody: note.htmlBody, for: id)
        writer.scheduleSave(noteID: id, htmlBody: local)
        writer.forgetRevision(for: id)
        #expect(writer.editCounter(for: id) == 1)
        try await writer.flush(noteID: id)
        writer.forgetRevision(for: id)
        #expect(writer.editCounter(for: id) == 0)
        #expect(try await backend.fetchNoteContent(id: id).htmlBody == local)
    }

    @Test("Draft aliases survive refresh but expire on departure, and late input stays local",
          arguments: ["archive", "delete", "external", "switch"])
    func retirePromotion(_ action: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore(), history: history)
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        store.setArchiveFolder(MockNoteBackend.sampleArchiveFolderID)
        let draft = try #require(store.beginOptimisticNoteCreation())
        let real = try #require(await store.awaitDraftResolution(for: draft.id))
        try #require(await store.refreshActiveWorkspace())
        #expect(store.promotedOrigin(for: real) == draft.id)
        #expect(store.resolvedNoteID(for: draft.id) == real)
        switch action {
        case "archive": try await store.archiveNote(id: draft.id)
        case "delete": try await store.deleteNote(id: draft.id)
        case "external":
            await backend.simulateExternalDelete(id: real)
            try #require(await store.refreshActiveWorkspace())
        default:
            await store.switchWorkspace(to: other)
            await store.switchWorkspace(to: home)
            #expect(store.note(for: real) != nil)
        }
        #expect(store.promotedOrigin(for: real) == nil)
        #expect(await store.awaitDraftResolution(for: draft.id) == nil)
        store.scheduleSave(noteID: draft.id, htmlBody: local, optimisticPlainText: "待保存 🇨🇳 · α")
        // A late callback can miss the quit flush and has no remote save.
        #expect(store.hasUnfinishedEdits)
        await store.flushAllSaves()
        #expect(!store.hasUnfinishedEdits)
        #expect(await backend.recordedUpdateAttempts() == 0)
        let copy = try #require(try await history.archive.entries().first { $0.note == draft.id.rawValue })
        #expect(try await history.archive.body(for: copy.id).html == local)
    }

    @Test("A background permission denial suspends creation and preserves edits through reconnection")
    func revokedPermission() async throws {
        let store = try await prepare()
        let original = try await backend.fetchNoteContent(id: id)
        store.scheduleSave(noteID: id, htmlBody: local)
        await backend.setPermissionState(.denied)
        await store.checkWorkspaceChangesIfNeeded()
        #expect(store.permissionState == .denied && !store.canCreateNote)
        #expect(store.cachedNoteContent(for: id)?.htmlBody == local)
        await store.flushSave(noteID: id)
        await backend.setPermissionState(.authorized)
        #expect(await store.connectWorkspace(promptIfNeeded: false))
        #expect(store.canCreateNote && store.conflictedDrafts[id]?.localHTMLBody == local)
        #expect(try await store.reviewRemoteVersion(for: id) == original)
        // The denied queue is paused before dispatching another Apple Event.
        #expect(await backend.recordedUpdateAttempts() == 0)
    }

    @Test("Input or revoked access during deletion preflight cancels the request",
          arguments: ["edit", "reauthorize", "rollback", "moreTyping", "composition"])
    func editDuringDeletion(_ interruption: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (waiting, resume) = AsyncStream<Void>.makeStream()
        defer { signal.finish(); resume.finish() }
        let delayed = MockNoteBackend(beforeRead: {
            signal.yield()
            for await _ in waiting { break }
        })
        let store = WorkspaceStore(backend: delayed, metadataStore: InMemoryMetadataStore(),
                                   debounceDuration: .seconds(15), history: NoteHistory(directory: directory))
        await store.loadFolders()
        await store.switchWorkspace(to: home)
        resume.yield()
        let original = try await store.loadNoteContent(id: id)
        for await _ in started { break }
        let queued = interruption != "edit" && interruption != "reauthorize"
        if queued { store.scheduleSave(noteID: id, htmlBody: local, optimisticPlainText: "待保存 🇨🇳 · α") }
        let deletion = Task {
            defer { signal.finish() }
            try await store.deleteNote(id: id)
        }
        for await _ in started { break }
        if interruption != "edit" {
            try #require(store.isRemovingNote(id) && !store.hasPendingSave(for: id))
            await delayed.setPermissionState(.denied)
            await store.refreshPermission()
            await delayed.setPermissionState(.authorized)
            await store.refreshPermission()
            let latest = interruption == "moreTyping" ? "<div>继续输入</div>" : local
            let token = UUID()
            if interruption == "composition" {
                store.registerPendingEditCommitter(for: id, token: token, isDirty: { true }, commit: {})
            }
            if interruption == "moreTyping" {
                store.scheduleSave(noteID: id, htmlBody: latest, optimisticPlainText: "继续输入")
                await store.flushAllSaves()
            }
            resume.finish()
            await #expect(throws: CancellationError.self) { try await deletion.value }
            store.unregisterPendingEditCommitter(token: token)
            await store.flushAllSaves()
            #expect(store.note(for: id) != nil)
            #expect(await delayed.recordedUpdateAttempts() == 0)
            #expect(try await delayed.fetchNoteContent(id: id) == original)
            #expect(store.conflictedDrafts[id]?.localHTMLBody == (queued ? latest : nil))
            return
        }
        store.scheduleSave(noteID: id, htmlBody: local, optimisticPlainText: "待保存 🇨🇳 · α")
        resume.finish()
        await #expect(throws: NoteBackendError.self) { try await deletion.value }
        #expect(store.hasPendingSave(for: id))
        await store.flushAllSaves()
        #expect(try await delayed.fetchNoteContent(id: id).htmlBody == local)
    }

    @Test("Promoting an optimistic draft does not renew permission for buffered edits",
          arguments: ["queued", "denied", "coalesced", "fresh", "deleted", "quit"])
    func draftGrant(_ stage: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let (assigned, signal) = AsyncStream<NoteID>.makeStream()
        let (waiting, gate) = AsyncStream<Void>.makeStream()
        defer { signal.finish(); gate.finish() }
        let delayed = MockNoteBackend(beforeCreateDelivery: { id in
            signal.yield(id)
            for await _ in waiting { break }
        })
        let store = WorkspaceStore(backend: delayed, metadataStore: InMemoryMetadataStore(),
                                   debounceDuration: .seconds(30), history: history)
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let draft = try #require(store.beginOptimisticNoteCreation()).id
        var iterator = assigned.makeAsyncIterator()
        let real = try #require(await iterator.next())
        let original = try await delayed.fetchNoteContent(id: real)
        if stage == "deleted" { try await store.deleteNote(id: draft) }
        if stage == "queued" || stage == "coalesced" || stage == "quit" {
            store.scheduleSave(noteID: draft, htmlBody: local, optimisticPlainText: "待保存 🇨🇳 · α")
        }
        if stage == "quit" {
            store.cancelAllPendingSaves()
        } else {
            await delayed.setPermissionState(.denied)
            await store.refreshPermission()
            if stage == "denied" {
                store.scheduleSave(noteID: draft, htmlBody: local, optimisticPlainText: "待保存 🇨🇳 · α")
            }
            await delayed.setPermissionState(.authorized)
            await store.refreshPermission()
        }
        let moreTyping = stage == "coalesced" || stage == "fresh"
        let latest = moreTyping ? "<div>继续输入</div>" : local
        if moreTyping { store.scheduleSave(noteID: draft, htmlBody: latest, optimisticPlainText: "继续输入") }
        gate.finish()
        if stage == "deleted" {
            #expect(await store.awaitDraftResolution(for: draft) == nil)
            await store.flushAllSaves()
            #expect(store.lastErrorMessage?.contains(expectedCopy("未自动删除", "wasn’t deleted automatically")) == true)
            #expect(try await delayed.fetchNoteContent(id: real) == original)
            return
        }
        try #require(await store.awaitDraftResolution(for: draft) == real)
        await store.flushAllSaves()
        if stage == "fresh" {
            #expect(try await delayed.fetchNoteContent(id: real).htmlBody == latest)
            #expect(await delayed.recordedUpdateAttempts() == 1)
            #expect(store.conflictedDrafts[real] == nil)
        } else {
            #expect(await delayed.recordedUpdateAttempts() == 0)
            #expect(try await delayed.fetchNoteContent(id: real) == original)
            #expect(store.conflictedDrafts[real]?.localHTMLBody == latest)
            let entry = try #require(try await history.archive.entries(for: real).first { $0.kind == .draft })
            #expect(try await history.archive.body(for: entry.id).html == latest)
            #expect(try await history.archive.entries(for: draft).isEmpty)
        }
    }

    @Test("Open pages and previously displayed notes survive pressure from other editors and hover previews",
          arguments: ["open", "hover"])
    func preserveUnderCachePressure(_ scenario: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore(), history: history)
        var others: [NoteID] = []
        for n in 0..<40 {
            let row = await backend.simulateExternalCreate(in: home, title: "测试", htmlBody: "<div>\(n)</div>")
            others.append(row.id)
        }
        await store.loadFolders()
        await store.switchWorkspace(to: home)
        let original = try await store.loadNoteContent(id: id)
        let token = UUID()
        if scenario == "open" { store.registerOpenEditor(noteID: id, token: token) }
        defer { store.unregisterOpenEditor(token: token) }
        for otherID in others {
            _ = try await store.loadNoteContent(id: otherID, prefetch: scenario == "hover")
        }
        #expect(store.cachedNoteContent(for: id) == original)
        #expect(others.filter { store.cachedNoteContent(for: $0) != nil }.count == 31)
        await backend.simulateExternalDelete(id: id)
        await store.checkWorkspaceChangesIfNeeded()
        await history.flush()
        let entries = try await history.archive.entries()
        #expect(entries.map(\.kind) == [.external])
        let entry = try #require(entries.first)
        #expect(try await history.archive.body(for: entry.id).html == original.htmlBody)
    }

    @Test("Archiving cannot move an editor with uncommitted input out of its workspace")
    func archiveDuringComposition() async throws {
        let store = try await prepare()
        store.setArchiveFolder(other)
        let token = UUID()
        store.registerPendingEditCommitter(for: id, token: token, isDirty: { true }, commit: {})
        await #expect(throws: NoteBackendError.self) { try await store.archiveNote(id: id) }
        #expect(try await backend.fetchNoteContent(id: id, in: home).id == id)
        #expect(store.note(for: id)?.folderID == home)
        store.unregisterPendingEditCommitter(token: token)
        store.scheduleSave(noteID: id, htmlBody: local)
        try await store.archiveNote(id: id)
        #expect(try await backend.fetchNoteContent(id: id, in: other).htmlBody == local)
        #expect(store.note(for: id) == nil)
    }

    @Test("A moved original blocks stale actions", arguments: ["delete", "archive", "edit"])
    func movedOriginal(_ operation: String) async throws {
        let store = try await prepare()
        let original = try await backend.fetchNoteContent(id: id)
        await backend.simulateExternalMove(id: id, to: other)
        do {
            if operation == "edit" {
                store.scheduleSave(noteID: id, htmlBody: local)
                await store.flushAllSaves()
                #expect(store.conflictedDrafts[id]?.localHTMLBody == local)
            } else {
                if operation == "delete" {
                    try await store.deleteNote(id: id)
                } else {
                    store.setArchiveFolder(MockNoteBackend.sampleArchiveFolderID)
                    try await store.archiveNote(id: id)
                }
                Issue.record("A stale action was accepted")
            }
        } catch NoteBackendError.noteNotFound {}
        let remote = try await backend.fetchNoteContent(id: id, in: other)
        #expect(remote.htmlBody == original.htmlBody)
    }

    @Test("A cancelled read from the previous folder cannot evict a note in its new folder")
    func moveDuringRead() async throws {
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (waiting, resume) = AsyncStream<Void>.makeStream()
        defer { signal.finish(); resume.finish() }
        let delayed = MockNoteBackend(beforeRead: {
            signal.yield()
            for await _ in waiting { break }
        })
        let store = WorkspaceStore(backend: delayed, metadataStore: InMemoryMetadataStore())
        await store.loadFolders()
        await store.switchWorkspace(to: home)
        let original = Task { try await store.loadNoteContent(id: id) }
        for await _ in started { break }
        await delayed.simulateExternalMove(id: id, to: other)
        await store.switchWorkspace(to: other)
        resume.finish()
        await #expect(throws: CancellationError.self) { try await original.value }
        #expect(store.note(for: id)?.folderID == other)
        #expect(store.lastErrorMessage == nil)
        let reopened = try await store.loadNoteContent(id: id)
        #expect(reopened.id == id && !reopened.htmlBody.isEmpty)
    }

    @Test("An LRU eviction never authorizes an unseen same-second replacement",
          arguments: ["unchanged", "canonical", "plaintext", "list", "marker", "soft", "paragraph", "hover", "repeated hover"])
    func deletionAfterEviction(_ scenario: String) async throws {
        let stamp = Date.now
        let div = scenario == "soft" || scenario == "paragraph"
        let before = scenario == "marker" ? "<ul><li>甲</li></ul>" : div ? "<div>甲<br></div>\n<div>乙<br></div>\n" : scenario == "list" ? "<ul>\n<li>甲<br>乙<br></li>\n</ul>\n" :
            (scenario == "plaintext" ? "<div>&amp;gt</div>" : "<div>K</div>")
        let after = scenario == "canonical" ? "<div>K</div>" :
            (div || ["plaintext", "list", "unchanged", "marker"].contains(scenario) ? before : "<div>外部修改</div>")
        let originalText = scenario == "marker" ? "• 甲" : div ? "甲\n乙\n" : scenario == "list" ? "甲\u{2028}乙\n" : (scenario == "plaintext" ? ">" : "K")
        await backend.simulateExternalEdit(id: id, htmlBody: before, plainText: originalText, modifiedAt: stamp)
        var others: [NoteID] = []
        for index in 0..<40 {
            let row = await backend.simulateExternalCreate(in: home, title: "缓存", htmlBody: "<div>\(index)</div>")
            others.append(row.id)
        }
        let store = try await prepare()
        for next in others { _ = try await store.loadNoteContent(id: next) }
        try #require(store.cachedNoteContent(for: id) == nil)
        if scenario != "unchanged" {
            let editedText: String? = switch scenario {
            case "marker": "甲"
            case "soft": "甲\u{2028}\n乙\n"
            case "paragraph": "甲\u{2029}乙\n"
            case "list": "甲\u{2028}\u{2028}乙\n"
            default: nil
            }
            await backend.simulateExternalEdit(id: id, htmlBody: after, plainText: editedText, modifiedAt: stamp)
            if scenario.contains("hover") {
                _ = try await store.loadNoteContent(id: id, prefetch: true)
                if scenario == "repeated hover" {
                    for next in others { _ = try await store.loadNoteContent(id: next) }
                    try #require(store.cachedNoteContent(for: id) == nil)
                }
            }
            for _ in 0..<2 {
                await #expect(throws: NoteBackendError.conflictDetected(id, remoteModifiedAt: stamp)) {
                    try await store.deleteNote(id: id)
                }
            }
            let reviewed = try await store.loadNoteContent(id: id, forceReload: true)
            #expect(reviewed.htmlBody.utf8.elementsEqual(after.utf8))
        }
        try await store.deleteNote(id: id)
        #expect(store.note(for: id) == nil)
    }

    @Test("Reusing an editor token preserves another window and a pending write's original revision",
          arguments: [true, false])
    func switchDuringEviction(otherWindow: Bool) async throws {
        let store = try await prepare()
        let token = UUID(), floating = UUID()
        let otherID = NoteID("mock://note/2")
        store.registerOpenEditor(noteID: id, token: token)
        if otherWindow { store.registerOpenEditor(noteID: id, token: floating) }
        defer {
            store.unregisterOpenEditor(token: token)
            store.unregisterOpenEditor(token: floating)
        }
        let seen = try #require(store.cachedNoteContent(for: id))
        let newer = seen.modifiedAt.addingTimeInterval(10)
        await backend.simulateExternalEdit(id: id, htmlBody: "<div>远端修改</div>", modifiedAt: newer)
        await store.refreshActiveWorkspace()
        try #require(store.cachedNoteContent(for: id) == nil)
        if !otherWindow { store.scheduleSave(noteID: id, htmlBody: local) }
        store.registerOpenEditor(noteID: otherID, token: token)
        if otherWindow { store.scheduleSave(noteID: id, htmlBody: local) }
        await store.flushAllSaves()
        #expect(store.conflictedDrafts[id]?.localHTMLBody == local)
        #expect(try await backend.fetchNoteContent(id: id).htmlBody == "<div>远端修改</div>")
    }

    @Test("Late creation replies preserve independent edits under the ID that refresh discovered",
          arguments: ["summary", "prefetch", "pending", "saved", "conflict", "cancelled", "direct"])
    func refreshBeforeCreationReply(_ mode: String) async throws {
        let (assigned, signal) = AsyncStream<NoteID>.makeStream()
        let (waiting, gate) = AsyncStream<Void>.makeStream()
        defer { signal.finish(); gate.finish() }
        let delayed = MockNoteBackend(beforeCreateDelivery: { id in
            signal.yield(id)
            for await _ in waiting { break }
        })
        let store = WorkspaceStore(backend: delayed, metadataStore: InMemoryMetadataStore(), debounceDuration: .seconds(30))
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        var openedOnboarding = false
        store.onDraftCreationFailed = { openedOnboarding = true }
        let direct = mode == "direct" ? Task { try await store.createNote(title: "原稿") } : nil
        let draft = direct == nil ? store.beginOptimisticNoteCreation() : nil
        try #require(draft != nil || direct != nil)
        if let draft {
            store.scheduleSave(noteID: draft.id, htmlBody: local, optimisticPlainText: "待保存 🇨🇳 · α")
        }
        var iterator = assigned.makeAsyncIterator()
        let real = try #require(await iterator.next())
        try #require(await store.refreshActiveWorkspace())
        try #require(store.note(for: real) != nil)
        if mode == "summary" || mode == "prefetch" {
            if mode == "prefetch" { _ = try await store.loadNoteContent(id: real, prefetch: true) }
            let temp = try #require(draft?.id)
            gate.finish()
            #expect(await store.awaitDraftResolution(for: temp) == real)
            await store.flushAllSaves()
            #expect(try await delayed.fetchNoteContent(id: real).htmlBody == local)
            #expect(store.conflictedDrafts.isEmpty)
            return
        }
        _ = try await store.loadNoteContent(id: real)
        let newer = "<div>稍后的编辑</div>"
        store.scheduleSave(noteID: real, htmlBody: newer, optimisticPlainText: "稍后的编辑")
        if mode == "conflict" { await delayed.simulateExternalEdit(id: real, htmlBody: "<div>外部修改</div>") }
        if mode == "saved" || mode == "conflict" { await store.flushSave(noteID: real) }
        if mode == "cancelled", let draft { try await store.deleteNote(id: draft.id) }
        gate.finish()
        if let direct {
            await #expect(throws: NoteBackendError.self) { _ = try await direct.value }
        } else if let draft {
            #expect(await store.awaitDraftResolution(for: draft.id) == nil)
            if mode == "cancelled" {
                #expect(store.note(for: draft.id) == nil)
            } else {
                #expect(store.conflictedDrafts[draft.id]?.localHTMLBody == local)
                #expect(store.conflictedDrafts[draft.id]?.isDeletedRemotely == true)
            }
        }
        await store.flushAllSaves()
        #expect(!openedOnboarding)
        let remote = try await delayed.fetchNoteContent(id: real)
        if mode == "conflict" {
            #expect(store.conflictedDrafts[real]?.localHTMLBody == newer)
            #expect(remote.htmlBody == "<div>外部修改</div>")
        } else {
            #expect(remote.htmlBody == newer)
            #expect(store.cachedNoteContent(for: real)?.htmlBody == newer)
        }
    }

    @Test("A reordered draft survives refresh and a full cache of open editors", arguments: [true, false])
    func reorderPendingDraft(denyCreation: Bool) async throws {
        let (waiting, gate) = AsyncStream<Void>.makeStream()
        defer { gate.finish() }
        let delayed = MockNoteBackend(beforeCreate: {
            for await _ in waiting { break }
        })
        let metadata = InMemoryMetadataStore()
        let store = WorkspaceStore(backend: delayed, metadataStore: metadata, debounceDuration: .seconds(15))
        for index in 0..<32 {
            _ = await delayed.simulateExternalCreate(in: home, title: "窗口", htmlBody: "<div>\(index)</div>")
        }
        await store.loadFolders()
        await store.switchWorkspace(to: home)
        var tokens: [UUID] = []
        defer { for token in tokens { store.unregisterOpenEditor(token: token) } }
        for note in store.notes.prefix(32) {
            _ = try await store.loadNoteContent(id: note.id)
            let token = UUID()
            store.registerOpenEditor(noteID: note.id, token: token)
            tokens.append(token)
        }

        let draft = try #require(store.beginOptimisticNoteCreation(title: denyCreation ? "今天的计划" : ""))
        #expect(store.cachedNoteContent(for: draft.id) != nil)
        store.reorderNote(id: draft.id, toIndex: 2)
        if !denyCreation {
            store.scheduleSave(noteID: draft.id, htmlBody: local, optimisticPlainText: "待保存 🇨🇳 · α")
        }
        let order = store.notes.map(\.id)
        #expect(await store.refreshActiveWorkspace())
        #expect(store.notes.map(\.id) == order)
        if denyCreation { await delayed.setPermissionState(.denied) }
        gate.finish()
        let result = await store.awaitDraftResolution(for: draft.id)
        if denyCreation {
            #expect(store.conflictedDrafts[draft.id]?.localPlainText == "今天的计划")
            #expect(store.notes.map(\.id) == order)
        } else {
            let promoted = try #require(result)
            #expect(store.cachedNoteContent(for: promoted)?.htmlBody == local)
            await store.flushAllSaves()
            #expect(try await delayed.fetchNoteContent(id: promoted).htmlBody == local)
            #expect(store.notes.firstIndex { $0.id == promoted } == 2)
            #expect(metadata.uiState(for: promoted)?.deckOrder == 2)
        }
    }

    @Test("A missed MCP delivery must retry, never authorize an editor still showing the older version",
          arguments: [false, true])
    func missedAgentDelivery(_ resume: Bool) async throws {
        let store = try await prepare()
        let token = UUID()
        store.registerOpenEditor(noteID: id, token: token)
        defer { store.unregisterOpenEditor(token: token) }
        let initial = try await store.readForAgent(id, in: home)
        _ = try await store.writeForAgent(initial, in: home, html: "<div>v2</div>", text: "v2")
        // Simulate a reader resuming after the first notification has already been sent.
        let observer = NotificationCenter.default.addObserver(forName: .stickyNoteRemoteContent, object: nil,
                                                              queue: nil) { notification in
            guard resume, notification.object as? WorkspaceStore === store,
                  let page = notification.userInfo?["content"] as? NoteContent else { return }
            MainActor.assumeIsolated { _ = store.acceptLoadedContent(page) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        for _ in 0..<4 { _ = await store.checkOpenEditorsFreshness() }
        #expect(store.cachedNoteContent(for: id)?.plainText == (resume ? "v2" : nil))
        store.scheduleSave(noteID: id, htmlBody: "<div>v3</div>", optimisticPlainText: "v3")
        await store.flushAllSaves()
        #expect(try await backend.fetchNoteContent(id: id).plainText == (resume ? "v3" : "v2"))
        #expect(store.conflictedDrafts[id]?.localPlainText == (resume ? nil : "v3"))
    }

    @Test("An immediate agent-write eviction keeps the correct deletion guard")
    func evictAfterAgentWrite() async throws {
        let store = try await prepare()
        var tokens: [UUID] = []
        for index in 0..<32 {
            let row = await backend.simulateExternalCreate(in: home, title: "窗口", htmlBody: "<div>\(index)</div>")
            let token = UUID()
            tokens.append(token)
            store.registerOpenEditor(noteID: row.id, token: token)
            store.acceptLoadedContent(try await backend.fetchNoteContent(id: row.id))
        }
        defer { for token in tokens { store.unregisterOpenEditor(token: token) } }
        let remote = try await store.readForAgent(id, in: home)
        let saved = try await store.writeForAgent(remote, in: home, html: local, text: "待保存 🇨🇳 · α")
        try #require(store.cachedNoteContent(for: id) == nil)
        await backend.simulateExternalEdit(id: id, htmlBody: "<div>其他设备</div>", modifiedAt: saved.modifiedAt)
        await #expect(throws: NoteBackendError.conflictDetected(id, remoteModifiedAt: saved.modifiedAt)) {
            try await store.deleteNote(id: id)
        }
        #expect(try await backend.fetchNoteContent(id: id).htmlBody == "<div>其他设备</div>")
    }

    @Test("A same-second external edit requires a fresh deletion decision",
          arguments: ["none", "manual", "addition", "hover"])
    func newerRemote(_ action: String) async throws {
        let store = try await prepare()
        let original = try await backend.fetchNoteContent(id: id)
        await backend.simulateExternalEdit(id: id, htmlBody: "<div>远端新版</div>", modifiedAt: original.modifiedAt)
        if action == "addition" {
            _ = await backend.simulateExternalCreate(in: home, title: "另一条", htmlBody: "<div>另一条</div>")
            await store.checkWorkspaceChangesIfNeeded()
        } else if action != "none" {
            try #require(await store.refreshActiveWorkspace())
            if action == "hover" { _ = try await store.loadNoteContent(id: id, prefetch: true) }
        }
        await #expect(throws: NoteBackendError.conflictDetected(id, remoteModifiedAt: original.modifiedAt)) {
            try await store.deleteNote(id: id)
        }
        let remote = try await backend.fetchNoteContent(id: id)
        #expect(remote.htmlBody == "<div>远端新版</div>")
        _ = try await store.loadNoteContent(id: id)
        try await store.deleteNote(id: id)
        #expect(store.note(for: id) == nil)
    }

    @Test("A late unlock response cannot reopen a page locked again during the read", arguments: [0.0, -8.0])
    func lockOvertakesRead(_ offset: TimeInterval) async throws {
        let store = try await prepare()
        let stamp = try #require(store.note(for: id)?.modifiedAt)
        await backend.simulateLock(id, locked: true, modifiedAt: stamp)
        try #require(await store.refreshActiveWorkspace())
        try #require(store.note(for: id)?.isLocked == true)

        await backend.simulateLock(id, locked: false, modifiedAt: stamp)
        await backend.delayNextReadDelivery { @MainActor [backend, id] in
            await backend.simulateLock(id, locked: true, modifiedAt: stamp.addingTimeInterval(offset))
            #expect(await store.refreshActiveWorkspace())
        }
        let page = try await store.loadNoteContent(id: id)
        #expect(page.isLocked && page.plainText.isEmpty && page.htmlBody.isEmpty)
        #expect(store.note(for: id)?.isLocked == true)
        #expect(store.plainTextForDrag(id: id) == nil)
        #expect(await backend.recordedUpdateAttempts() == 0)
    }

    @Test("A body delivered after a summary change cannot revive a stale tab",
          arguments: ["cold", "warm", "snippet", "mounted", "regular", "twice", "readFailure", "earlier"])
    func delayedRead(_ mode: String) async throws {
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let first = try await backend.fetchNoteContent(id: id)
        if mode == "warm" { _ = try await store.loadNoteContent(id: id) }
        let token = UUID()
        if mode == "mounted" { store.registerOpenEditor(noteID: id, token: token) }
        defer { store.unregisterOpenEditor(token: token) }
        let title = mode == "snippet" ? first.title : "替换后"
        let text = "\(title)\n新正文"
        let stamp = first.modifiedAt.addingTimeInterval(mode == "regular" ? 4 : mode == "earlier" ? -4 : 0)
        await backend.delayNextReadDelivery { @MainActor [backend, id] in
            await backend.simulateExternalEdit(id: id, htmlBody: "<div>\(title)</div><div>新正文</div>",
                                               plainText: text, modifiedAt: stamp)
            #expect(await store.refreshActiveWorkspace())
            if mode == "twice" {
                await backend.delayNextReadDelivery { @MainActor in
                    await backend.simulateExternalEdit(id: id, htmlBody: "<div>第三版</div>", modifiedAt: stamp)
                    #expect(await store.refreshActiveWorkspace())
                }
            } else if mode == "readFailure" {
                await backend.failNextRead(with: .scriptExecutionFailed("暂时不可用"))
            }
        }
        let returned = try? await store.loadNoteContent(id: id, prefetch: mode != "mounted")
        let latest = mode == "twice" ? "第三版" : text
        #expect(store.note(for: id)?.title == (mode == "twice" ? "第三版" : title))
        switch mode {
        case "regular", "twice", "readFailure":
            #expect(returned == nil && store.plainTextForDrag(id: id) == nil)
        case "mounted":
            #expect(returned?.plainText == latest)
        default:
            #expect(returned?.plainText == latest && store.plainTextForDrag(id: id) == latest)
        }
        _ = try await store.loadNoteContent(id: id, prefetch: true)
        if mode != "mounted" { #expect(store.plainTextForDrag(id: id) == latest) }
        if mode == "warm" {
            await #expect(throws: NoteBackendError.conflictDetected(id, remoteModifiedAt: stamp)) {
                try await store.deleteNote(id: id)
            }
        }
    }

    @Test("A changed summary never exports stale text, including after a failed hover read")
    func staleDrag() async throws {
        let store = try await prepare()
        let original = try #require(store.cachedNoteContent(for: id))
        await backend.simulateExternalEdit(id: id, htmlBody: "<div>新版</div>", modifiedAt: original.modifiedAt)
        await backend.failNextRead(with: .scriptExecutionFailed("暂时不可用"))
        try #require(await store.refreshActiveWorkspace())
        #expect(store.plainTextForDrag(id: id) == nil)
        _ = try? await store.loadNoteContent(id: id, prefetch: true)
        let payload = store.plainTextForDrag(id: id)
        #expect(payload == nil || payload == "新版")
        _ = try await store.loadNoteContent(id: id, prefetch: true)
        #expect(store.plainTextForDrag(id: id) == "新版")
        await #expect(throws: NoteBackendError.conflictDetected(id, remoteModifiedAt: original.modifiedAt)) {
            try await store.deleteNote(id: id)
        }
    }

    @Test("Locked deletion checks the reviewed date and lock, never a concealed body",
          arguments: ["cold", "prefetched", "open", "external", "changed", "unlocked", "moved"])
    func lockedRemoval(_ mode: String) async throws {
        let mounted = mode == "external" || mode == "changed"
        let original = try await backend.fetchNoteContent(id: id)
        if !mounted { await backend.simulateLock(id, locked: true) }
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        if mounted {
            _ = try await store.loadNoteContent(id: id)
            store.registerOpenEditor(noteID: id, token: UUID())
            let date = mode == "changed" ? original.modifiedAt.addingTimeInterval(2) : original.modifiedAt
            await backend.simulateLock(id, locked: true, modifiedAt: date)
            try #require(await store.refreshActiveWorkspace())
        } else if mode != "cold" {
            let hidden = try await store.loadNoteContent(id: id, prefetch: mode == "prefetched")
            #expect(hidden.isLocked && hidden.htmlBody.isEmpty && hidden.plainText.isEmpty)
        }
        try #require(store.note(for: id)?.isLocked == true)
        if mode == "unlocked" { await backend.simulateLock(id, locked: false) }
        if mode == "moved" { await backend.simulateExternalMove(id: id, to: other) }
        if ["unlocked", "moved", "changed"].contains(mode) {
            await #expect(throws: NoteBackendError.self) { try await store.deleteNote(id: id) }
            _ = try await backend.fetchNoteContent(id: id)
        } else {
            try await store.deleteNote(id: id)
            await #expect(throws: NoteBackendError.noteNotFound(id)) { try await backend.fetchNoteContent(id: id) }
        }
    }

    @Test("A newly locked original is never treated as the empty unlocked body seen before deletion")
    func lockedDuringDeletion() async throws {
        let store = try await prepare()
        let locked = NoteID("mock://note/4")
        let current = try await backend.fetchNoteContent(id: locked)
        let previous = NoteContent(id: locked, title: "原先未锁定", htmlBody: "", plainText: "", attachmentCount: 0,
                                   isLocked: false, modifiedAt: current.modifiedAt)
        store.acceptLoadedContent(previous)
        try #require(store.note(for: locked)?.isLocked == false && current.isLocked)
        await #expect(throws: NoteBackendError.noteLocked(locked)) { try await store.deleteNote(id: locked) }
        #expect(store.cachedNoteContent(for: locked) == nil)
        #expect(try await backend.fetchNoteContent(id: locked) == current)
    }

    @Test("Same-second replacements require a new deletion decision even for canonically equivalent scalars",
          arguments: ["K", "Ω", "Å", "e\u{301}"], [true, false])
    func exactDeletionRevision(_ symbol: String, withHistory: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = withHistory ? NoteHistory(directory: directory) : nil
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore(), history: history)
        let before = "<div>单位 \(symbol)</div>"
        let after = before.precomposedStringWithCanonicalMapping
        try #require(before == after && !before.utf8.elementsEqual(after.utf8))
        let stamp = Date.now
        await backend.simulateExternalEdit(id: id, htmlBody: before, modifiedAt: stamp)
        await store.loadFolders()
        await store.switchWorkspace(to: home)
        _ = try await store.loadNoteContent(id: id)
        await backend.simulateExternalEdit(id: id, htmlBody: after, modifiedAt: stamp)
        for _ in 0..<2 {
            await #expect(throws: NoteBackendError.conflictDetected(id, remoteModifiedAt: stamp)) {
                try await store.deleteNote(id: id)
            }
        }
        let current = try await backend.fetchNoteContent(id: id)
        #expect(current.htmlBody.utf8.elementsEqual(after.utf8))
        if let history { #expect(try await history.archive.entries().isEmpty) }
        let reopened = try await store.loadNoteContent(id: id, forceReload: true)
        #expect(reopened.htmlBody.utf8.elementsEqual(after.utf8))
        try await store.deleteNote(id: id)
        #expect(store.note(for: id) == nil)
        guard let history else { return }
        await history.flush()
        let rows = try await history.archive.entries(for: id)
        let original = try #require(rows.first { $0.kind == .external })
        let removed = try #require(rows.first { $0.kind == .removed })
        #expect(try await history.archive.body(for: original.id).html.utf8.elementsEqual(before.utf8))
        #expect(try await history.archive.body(for: removed.id).html.utf8.elementsEqual(after.utf8))
    }

    @Test("Choosing the remote version only adopts the exact bytes shown during review")
    func exactReviewedRevision() async throws {
        let store = try await prepare()
        store.scheduleSave(noteID: id, htmlBody: local)
        await backend.simulateExternalEdit(id: id, htmlBody: "<div>K</div>")
        await store.flushSave(noteID: id)
        let reviewed = try await store.reviewRemoteVersion(for: id)
        let latest = "<div>K</div>"
        await backend.simulateExternalEdit(id: id, htmlBody: latest, modifiedAt: reviewed.modifiedAt)
        await #expect(throws: NoteBackendError.conflictDetected(id, remoteModifiedAt: reviewed.modifiedAt)) {
            try await store.resolveUsingRemote(reviewed)
        }
        try #require(store.conflictedDrafts[id]?.localHTMLBody == local)
        let fresh = try await store.reviewRemoteVersion(for: id)
        let chosen = try await store.resolveUsingRemote(fresh)
        #expect(chosen.htmlBody.utf8.elementsEqual(latest.utf8))
    }

    @Test("Saving a copy must not retire a canonically equivalent edit made during creation")
    func exactLocalDraft() async throws {
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (waiting, resume) = AsyncStream<Void>.makeStream()
        defer { signal.finish(); resume.finish() }
        let delayed = MockNoteBackend(beforeCreate: {
            signal.yield()
            for await _ in waiting { break }
        })
        let store = WorkspaceStore(backend: delayed, metadataStore: InMemoryMetadataStore())
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        _ = try await store.loadNoteContent(id: id)
        await delayed.simulateExternalDelete(id: id)
        let first = "<div>K</div>"
        store.scheduleSave(noteID: id, htmlBody: first, optimisticPlainText: "K")
        await store.flushSave(noteID: id)
        let copy = Task {
            defer { signal.finish() }
            return await store.recreateExternallyDeletedNote(from: id, htmlBody: first, title: "K")
        }
        for await _ in started { break }
        let latest = "<div>K</div>"
        store.scheduleSave(noteID: id, htmlBody: latest, optimisticPlainText: "K")
        resume.finish()
        #expect(await copy.value == nil)
        let draft = try #require(store.conflictedDrafts[id])
        #expect(draft.localHTMLBody.utf8.elementsEqual(latest.utf8))
    }

    @Test("Deleted remote drafts remain reachable after a folder round trip")
    func folderRoundTrip() async throws {
        let store = try await prepare()
        store.scheduleSave(noteID: id, htmlBody: local, optimisticTitle: "暂存", optimisticPlainText: "待保存 🇨🇳 · α")
        await backend.simulateExternalDelete(id: id)
        await store.switchWorkspace(to: other)
        #expect(store.note(for: id) == nil)
        await store.switchWorkspace(to: home)
        #expect(store.note(for: id) != nil)
        #expect(store.conflictedDrafts[id]?.localHTMLBody == local)
        #expect(store.conflictedDrafts[id]?.isDeletedRemotely == true)
        #expect(!store.agentMayAccess(id, in: home))
    }

    @Test("An ordinary delete action cannot discard a conflict")
    func protectConflict() async throws {
        let store = try await prepare()
        store.scheduleSave(noteID: id, htmlBody: local)
        await backend.simulateExternalEdit(id: id, htmlBody: "<div>手机</div>")
        await store.flushSave(noteID: id)
        await #expect(throws: NoteBackendError.self) { try await store.deleteNote(id: id) }
        #expect(store.conflictedDrafts[id]?.localHTMLBody == local)
        let remote = try await backend.fetchNoteContent(id: id)
        #expect(remote.htmlBody == "<div>手机</div>")
    }

    @Test("A delayed folder reply or window preparation cannot replace newer edits, selection or access decisions",
          arguments: ["typing", "cancel", "reselect", "revoked", "removed"], [false, true])
    func interruptedWorkspaceChange(_ interruption: String, duringPreparation: Bool) async throws {
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (waiting, resume) = AsyncStream<Void>.makeStream()
        defer { signal.finish(); resume.finish() }
        let destination = other
        let pause: @Sendable () async -> Void = {
            signal.yield()
            for await _ in waiting { break }
        }
        let delayed = MockNoteBackend(beforeSummaryDelivery: { folder in
            if folder == destination && !duringPreparation { await pause() }
        })
        let store = WorkspaceStore(backend: delayed, metadataStore: InMemoryMetadataStore(), debounceDuration: .seconds(15))
        #expect(await store.connectWorkspace(promptIfNeeded: false))
        let original = try await store.loadNoteContent(id: id)
        store.setArchiveFolder(destination)
        if duringPreparation { store.onPrepareWorkspaceSwitch = { await pause() } }
        let change = Task { await store.switchWorkspace(to: destination) }
        for await _ in started { break }
        #expect(store.activeFolder?.id == home && store.archiveFolderID == destination)
        #expect(store.agentMayAccess(id, in: home))
        #expect(!store.agentMayAccess(id, in: destination))
        switch interruption {
        case "typing":
            store.scheduleSave(noteID: id, htmlBody: local)
        case "cancel":
            change.cancel()
        case "revoked":
            await delayed.setPermissionState(.denied)
            await store.refreshPermission()
        case "removed":
            await delayed.simulateExternalDeleteFolder(id: destination)
            #expect(await store.loadFolders())
        default:
            await store.switchWorkspace(to: home)
        }
        resume.finish()
        await change.value
        #expect(store.activeFolder?.id == home)
        #expect(store.archiveFolderID == (interruption == "removed" ? nil : destination))
        if interruption == "revoked" {
            #expect(store.permissionState == .denied && !store.canCreateNote)
            #expect(!store.agentMayAccess(id, in: home))
        }
        #expect(!store.isLoadingNotes)
        if interruption == "typing" {
            #expect(store.hasPendingSave(for: id) && !store.agentMayAccess(id, in: home))
            #expect(store.cachedNoteContent(for: id)?.htmlBody == local)
            await store.flushAllSaves()
            #expect(try await delayed.fetchNoteContent(id: id, in: home).htmlBody == local)
            #expect(await delayed.recordedUpdateAttempts() == 1)
        } else {
            #expect(store.cachedNoteContent(for: id) == original)
            #expect(await delayed.recordedUpdateAttempts() == 0)
        }
    }

    @Test("A failed workspace change leaves the last working folder, note list and editor intact",
          arguments: ["gone", "denied"])
    func failedWorkspaceChange(_ reason: String) async throws {
        let store = try await prepare()
        let before = store.notes
        let editor = try #require(store.cachedNoteContent(for: id))
        store.setArchiveFolder(other)
        if reason == "gone" {
            await backend.simulateExternalDeleteFolder(id: other)
        } else {
            await backend.setPermissionState(.denied)
        }
        await store.switchWorkspace(to: other)
        #expect(store.activeFolderID == home)
        #expect(store.archiveFolderID == other)
        #expect(store.notes == before)
        #expect(store.cachedNoteContent(for: id) == editor)
        #expect(store.lastErrorMessage != nil && !store.isLoadingNotes)
        if reason == "denied" {
            #expect(store.permissionState == .denied)
            #expect(!store.agentMayAccess(id, in: home))
            await backend.setPermissionState(.authorized)
            #expect(await store.connectWorkspace(promptIfNeeded: false))
            #expect(store.activeFolderID == home && store.note(for: id) != nil)
            await store.switchWorkspace(to: other)
            #expect(store.activeFolderID == other && store.archiveFolderID == nil)
        }
    }

    @Test("A missing folder leaves an editor composing until its confirmed text can be preserved",
          arguments: [false, true])
    func folderLossDuringComposition(agentEnabled: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore(),
                                   debounceDuration: .seconds(15), history: history)
        store.hasAgentAccess = { agentEnabled }
        #expect(await store.connectWorkspace(promptIfNeeded: false))
        let original = try await store.loadNoteContent(id: id)
        let token = UUID()
        store.registerPendingEditCommitter(for: id, token: token, isDirty: { true }, commit: {})
        await backend.simulateExternalDeleteFolder(id: home)
        #expect(!(await store.reloadWorkspace()))
        #expect(store.activeFolderID == home && store.activeFolder == nil)
        #expect(store.note(for: id) != nil && store.cachedNoteContent(for: id) == original)
        #expect(!store.canCreateNote && !store.agentMayAccess(id, in: home))
        #expect(await backend.recordedUpdateAttempts() == 0)
        store.unregisterPendingEditCommitter(token: token)
        store.scheduleSave(noteID: id, htmlBody: local, optimisticPlainText: "待保存 🇨🇳 · α")
        await store.flushAllSaves()
        #expect(store.conflictedDrafts[id]?.localHTMLBody == local)
        #expect(store.conflictedDrafts[id]?.sourceFolderID == home)
        let disk = HistoryArchive(directory: directory)
        var bodies = Set<String>()
        for entry in try await disk.entries() {
            bodies.insert(try await disk.body(for: entry.id).html)
        }
        #expect(bodies.contains(original.htmlBody) && bodies.contains(local))
    }

    @Test("Loss of an entire workspace archives displayed paper, never a hover or a protected note",
          arguments: [false, true])
    func removedFolderRecovery(agentEnabled: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore(), history: history)
        store.hasAgentAccess = { agentEnabled }
        #expect(await store.connectWorkspace(promptIfNeeded: false))
        let displayed = try await store.loadNoteContent(id: id)
        let hover = await backend.simulateExternalCreate(in: home, title: "略过", htmlBody: "<div>略过</div>")
        await store.refreshActiveWorkspace()
        _ = try await store.loadNoteContent(id: hover.id, prefetch: true)
        for row in store.notes where row.isLocked {
            _ = try await store.loadNoteContent(id: row.id)
        }
        await backend.simulateExternalDeleteFolder(id: home)
        #expect(await store.checkWorkspaceChangesIfNeeded())
        await store.reloadWorkspace()
        await store.reloadWorkspace()
        await history.flush()
        let disk = HistoryArchive(directory: directory)
        let entries = try await disk.entries()
        #expect(entries.map(\.kind) == [.external])
        let saved = try #require(entries.first)
        #expect(try await disk.body(for: saved.id).html == displayed.htmlBody)
        #expect(await backend.recordedUpdateAttempts() == 0)
        if agentEnabled {
            #expect(store.activeFolderID == home && !store.canCreateNote)
        }
    }

    @Test("A missing workspace cannot silently redirect an agent to another account")
    func missingAgentWorkspace() async throws {
        let store = try await prepare()
        store.hasAgentAccess = { true }
        await backend.simulateExternalDeleteFolder(id: home)
        let connected = await store.reloadWorkspace()
        #expect(!connected)
        #expect(store.activeFolderID == home)
        #expect(store.activeFolder == nil)
        #expect(!store.canCreateNote)
        #expect(store.notes.isEmpty)
        await store.switchWorkspace(to: other)
        #expect(store.activeFolderID == other)
        #expect(store.canCreateNote)
    }

    @Test("New input arriving while deleteNote waits for an in-flight save aborts deletion and preserves the new edit")
    func deleteAbortsWhenNewInputArrivesDuringInFlightSave() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (enteredUpdate, markEnteredUpdate) = AsyncStream<Void>.makeStream()
        let (releaseUpdate, allowUpdateFinish) = AsyncStream<Void>.makeStream()
        defer { markEnteredUpdate.finish(); allowUpdateFinish.finish() }

        let heldBackend = MockNoteBackend(
            beforeUpdateDelivery: {
                markEnteredUpdate.yield()
                for await _ in releaseUpdate { break }
            }
        )
        let history = NoteHistory(directory: directory)
        let store = WorkspaceStore(
            backend: heldBackend,
            metadataStore: InMemoryMetadataStore(),
            debounceDuration: .milliseconds(10),
            history: history
        )
        #expect(await store.connectWorkspace(promptIfNeeded: false))
        _ = try await store.loadNoteContent(id: id)

        // Start an in-flight write (T1) before Delete is clicked.
        store.scheduleSave(noteID: id, htmlBody: "<div>first edit</div>", optimisticPlainText: "first edit")
        for await _ in enteredUpdate { break }

        // User clicks Delete while T1 is in flight.
        let deleteTask = Task { try await store.deleteNote(id: id) }
        await Task.yield()

        // While deleteNote is waiting on T1, user types a brand-new edit (T2).
        store.scheduleSave(noteID: id, htmlBody: "<div>brand new input</div>", optimisticPlainText: "brand new input")
        allowUpdateFinish.finish()

        await #expect(throws: NoteBackendError.self) {
            try await deleteTask.value
        }

        // The note must NOT be deleted and T2 must flush cleanly to the backend.
        await store.flushAllSaves()
        await history.flush()
        #expect(store.note(for: id) != nil)
        let saved = try await heldBackend.fetchNoteContent(id: id)
        #expect(saved.htmlBody == "<div>brand new input</div>")
    }

    @Test("Deleting a note with an already-in-flight save and no newer input settles cleanly without false conflict")
    func deleteSucceedsWithInFlightSaveAndNoNewInput() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let (enteredUpdate, markEnteredUpdate) = AsyncStream<Void>.makeStream()
        let (releaseUpdate, allowUpdateFinish) = AsyncStream<Void>.makeStream()
        defer { markEnteredUpdate.finish(); allowUpdateFinish.finish() }

        let heldBackend = MockNoteBackend(
            beforeUpdateDelivery: {
                markEnteredUpdate.yield()
                for await _ in releaseUpdate { break }
            }
        )
        let history = NoteHistory(directory: directory)
        let store = WorkspaceStore(
            backend: heldBackend,
            metadataStore: InMemoryMetadataStore(),
            debounceDuration: .milliseconds(10),
            history: history
        )
        #expect(await store.connectWorkspace(promptIfNeeded: false))
        _ = try await store.loadNoteContent(id: id)

        store.scheduleSave(noteID: id, htmlBody: "<div>edit before delete</div>", optimisticPlainText: "edit before delete")
        for await _ in enteredUpdate { break }

        let deleteTask = Task { try await store.deleteNote(id: id) }
        await Task.yield()
        allowUpdateFinish.finish()

        try await deleteTask.value
        await history.flush()
        #expect(store.note(for: id) == nil)
    }

    @Test("New input that flushes during deletion preflight read aborts deletion without false remote conflict or stale rollback")
    func deleteAbortsWhenNewInputFlushesDuringPreflightRead() async throws {
        let (startedRead, signalRead) = AsyncStream<Void>.makeStream()
        let (waitingRead, resumeRead) = AsyncStream<Void>.makeStream()
        defer { signalRead.finish(); resumeRead.finish() }

        let delayedBackend = MockNoteBackend(
            beforeRead: {
                signalRead.yield()
                for await _ in waitingRead { break }
            }
        )
        let store = WorkspaceStore(
            backend: delayedBackend,
            metadataStore: InMemoryMetadataStore(),
            debounceDuration: .seconds(15)
        )
        #expect(await store.connectWorkspace(promptIfNeeded: false))
        resumeRead.yield()
        _ = try await store.loadNoteContent(id: id)
        for await _ in startedRead { break }

        // Queue a debounced draft (T1) before Delete is clicked so deleteNote captures discardedDraft = T1.
        store.scheduleSave(noteID: id, htmlBody: "<div>stale draft before delete</div>", optimisticPlainText: "stale draft before delete")
        let deleteTask = Task { try await store.deleteNote(id: id) }
        for await _ in startedRead { break }

        // User types T2 and flushes it completely while deleteNote is suspended in fetchNoteContent.
        store.scheduleSave(noteID: id, htmlBody: "<div>flushed during read</div>", optimisticPlainText: "flushed during read")
        await store.flushSave(noteID: id)
        resumeRead.finish()

        do {
            try await deleteTask.value
            Issue.record("Expected deleteNote to abort when new input flushed during preflight read")
        } catch let error as NoteBackendError {
            if case .conflictDetected = error {
                Issue.record("Local edit should abort deletion cleanly, not trigger conflictDetected")
            }
        }
        // T1 must NOT be rolled back over the newer flushed T2.
        await store.flushAllSaves()
        #expect(store.note(for: id) != nil)
        #expect(store.conflictedDrafts[id] == nil)
        let saved = try await delayedBackend.fetchNoteContent(id: id)
        #expect(saved.htmlBody == "<div>flushed during read</div>")
    }

    @Test("Early deleteNote failures record user-facing error feedback on WorkspaceStore")
    func deleteFailureRecordsFeedbackForEarlyGuards() async throws {
        let store = try await prepare()
        await backend.simulateExternalEdit(id: id, htmlBody: "<div>远端修改</div>", plainText: "远端修改")
        store.scheduleSave(noteID: id, htmlBody: "<div>本地修改</div>", optimisticPlainText: "本地修改")
        await store.flushSave(noteID: id)
        try #require(store.conflictedDrafts[id] != nil)
        store.clearError(for: id)
        #expect(store.lastErrorMessage == nil)

        await #expect(throws: NoteBackendError.self) {
            try await store.deleteNote(id: id)
        }
        #expect(store.lastErrorNoteID == id)
        #expect(store.lastErrorMessage?.isEmpty == false)
    }
}
