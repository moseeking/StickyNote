import Foundation
import Testing
@testable import StickyNote

@Suite("MCP tools and workspace guards")
@MainActor
struct MCPServerTests {
    private typealias Object = [String: Any]
    private let backend: MockNoteBackend
    private let store: WorkspaceStore
    private let server: MCPServer
    private let id = NoteID("mock://note/1")

    init() {
        backend = MockNoteBackend()
        store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore(), debounceDuration: .seconds(30))
        server = MCPServer(store: store)
    }

    private func request(_ method: String, _ params: Object = [:], access: MCPServer.Access = .write) async throws -> Object {
        let message: Object = ["jsonrpc": "2.0", "method": method, "params": params, "id": "id-笔记"]
        let encoded = try JSONSerialization.data(withJSONObject: message)
        let reply = await server.response(to: encoded) { access }
        let data = try #require(reply)
        let response = try #require(JSONSerialization.jsonObject(with: data) as? Object)
        #expect(response["id"] as? String == "id-笔记")
        return response
    }

    private func call(_ name: String, _ args: Object, access: MCPServer.Access = .write, failure: String? = nil) async throws -> Object {
        let response = try await request("tools/call", ["name": name, "arguments": args], access: access)
        let result = try #require(response["result"] as? Object)
        #expect(result["isError"] as? Bool == (failure != nil))
        let block = try #require((result["content"] as? [Object])?.first)
        let text = try #require(block["text"] as? String)
        if let failure {
            #expect(text.hasPrefix(failure))
            return [:]
        }
        let object = try #require(result["structuredContent"] as? Object)
        let decoded = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? NSDictionary
        #expect(decoded == object as NSDictionary)
        return object
    }

    @Test("Handshake, modern discovery, read-only tool advertisement and invalid invocation")
    func protocolSurface() async throws {
        let initReply = try await request("initialize", ["protocolVersion": "2025-06-18"])
        #expect((initReply["result"] as? Object)?["protocolVersion"] as? String == "2025-06-18")
        let discovery = try await request("server/discover")
        #expect((discovery["result"] as? Object)?["resultType"] as? String == "complete")
        let unsupported = try await request("ping", ["_meta": ["io.modelcontextprotocol/protocolVersion": "2099-01-01"]])
        #expect((unsupported["error"] as? Object)?["code"] as? Int == -32022)
        let reply = try await request("tools/list", access: .read)
        let tools = try #require((reply["result"] as? Object)?["tools"] as? [Object])
        #expect(tools.compactMap { $0["name"] as? String } == ["list_notes", "get_note"])
        let invalid = try await request("tools/call", ["name": "set_note_pin", "arguments": ["id": id.rawValue, "pinned": 1]])
        #expect((invalid["error"] as? Object)?["code"] as? Int == -32602)
        let command: Object = ["jsonrpc": "2.0", "method": "tools/call", "params": ["name": "create_note", "arguments": ["text": "ignored"]] as Object]
        await store.connectWorkspace(promptIfNeeded: false)
        let data = try JSONSerialization.data(withJSONObject: command)
        let ignored = await server.response(to: data) { .write }
        #expect(ignored == nil)
        let before = store.notes
        _ = try await call("create_note", ["text": "blocked"], access: .read, failure: "read_only")
        #expect(store.notes == before)
        #expect(store.notes.count == 4)
    }

    @Test("Search, read and dragging agree after a snippet changes independently of the timestamp",
          arguments: [-10.0, 0.0, 10.0])
    func snippetRefresh(_ delta: Double) async throws {
        let stamp = Date(timeIntervalSince1970: 1_790_000_000)
        func replace(_ address: String, at date: Date) async {
            await backend.simulateExternalEdit(id: id, htmlBody: "<div>出行</div><div>\(address)</div>",
                                               plainText: "出行\n\(address)", modifiedAt: date)
        }
        await replace("旧地址", at: stamp)
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        _ = try await store.loadNoteContent(id: id)
        await replace("新地址", at: stamp.addingTimeInterval(delta))
        let old = try await call("list_notes", ["query": "旧地址"], access: .read)
        #expect(old["total"] as? Int == 0)
        let drag = store.plainTextForDrag(id: id)
        #expect(drag == nil || drag == "出行\n新地址")
        let page = try await call("get_note", ["id": id.rawValue], access: .read)
        #expect(page["text"] as? String == "出行\n新地址")
        let new = try await call("list_notes", ["query": "新地址"], access: .read)
        #expect(new["total"] as? Int == 1)
    }

    @Test("Pagination counts only visible matches and never includes editor buffers, even across pages")
    func privatePages() async throws {
        let folder = MockNoteBackend.sampleWorkspaceFolderID
        for i in 0..<12 {
            _ = await backend.simulateExternalCreate(
                in: folder, title: "样本 \(i)", htmlBody: "<div>样本</div>",
                modifiedAt: Date(timeIntervalSince1970: Double(1_000 + i))
            )
        }
        #expect(await store.connectWorkspace(promptIfNeeded: false))
        let rows = store.notes.filter { $0.title.contains("样本") }
        try #require(rows.count == 12)
        let token = UUID()
        store.registerPendingEditCommitter(for: rows[5].id, token: token, isDirty: { true }, commit: {})
        defer { store.unregisterPendingEditCommitter(token: token) }
        store.scheduleSave(noteID: rows[1].id, htmlBody: "<div>样本内容</div>")
        defer { store.cancelAllPendingSaves() }
        let expected = rows.filter { $0.id != rows[1].id && $0.id != rows[5].id }.map(\.id.rawValue)
        for offset in [0, 3, 6, 9, 100] {
            let result = try await call("list_notes", ["query": "样本", "offset": offset, "limit": 3], access: .read)
            let items = try #require(result["notes"] as? [Object])
            #expect(items.compactMap { $0["id"] as? String } == Array(expected.dropFirst(offset).prefix(3)))
            #expect(result["total"] as? Int == 10)
            #expect(result["nextOffset"] as? Int == (offset < 9 ? offset + 3 : nil))
        }
        #expect(await backend.recordedUpdateAttempts() == 0)
        #expect(store.agentNotePage(in: MockNoteBackend.sampleWorkFolderID, query: "", offset: 0, limit: 1).total == 0)
        await backend.setPermissionState(.denied)
        await store.refreshPermission()
        #expect(store.agentNotePage(in: folder, query: "", offset: 0, limit: 1).total == 0)
    }

    @Test("Listing omits private drafts, pending edits, locked notes and notes in another folder")
    func scope() async throws {
        await store.connectWorkspace(promptIfNeeded: false)
        store.scheduleSave(noteID: id, htmlBody: "<div>我正在编辑</div>", optimisticTitle: "本地")
        let list = try await call("list_notes", [:], access: .read)
        #expect(list["total"] as? Int == 2)
        let notes = try #require(list["notes"] as? [Object])
        #expect(Set(notes.compactMap { $0["id"] as? String }) == ["mock://note/2", "mock://note/3"])
        for number in [1, 4, 5] {
            _ = try await call("get_note", ["id": "mock://note/\(number)"], access: .read, failure: "unavailable")
        }
        #expect(await backend.recordedUpdateAttempts() == 0)
        await backend.failNextUpdate(with: .scriptExecutionFailed("(-10000)"))
        await store.flushSave(noteID: id)
        _ = try await call("get_note", ["id": id.rawValue], failure: "unavailable")
        #expect(store.conflictedDrafts[id]?.localHTMLBody == "<div>我正在编辑</div>")
        let moved = NoteID("mock://note/2")
        await backend.simulateExternalMove(id: moved, to: MockNoteBackend.sampleWorkFolderID)
        _ = try await call("get_note", ["id": moved.rawValue], failure: "unavailable")
    }

    @Test("Append preserves rich text and escapes input. Stale replacement fails even within one second")
    func safeUpdates() async throws {
        await store.connectWorkspace(promptIfNeeded: false)
        let original = try await backend.fetchNoteContent(id: id)
        let read = try await call("get_note", ["id": id.rawValue])
        let rev = try #require(read["revision"] as? String)
        let edited = try await call("append_note", ["id": id.rawValue, "text": "第二段\n<img>", "revision": rev])
        let saved = try await backend.fetchNoteContent(id: id)
        #expect(saved.htmlBody.hasPrefix(original.htmlBody))
        #expect(saved.htmlBody.hasSuffix("<div>第二段</div><div>&lt;img&gt;</div>"))
        let another = try #require(edited["revision"] as? String)
        await backend.simulateExternalEdit(id: id, htmlBody: "<div>最新</div>", modifiedAt: saved.modifiedAt)
        _ = try await call("update_note", ["id": id.rawValue, "text": "旧文", "revision": another], failure: "version_conflict")
        #expect(try await backend.fetchNoteContent(id: id).plainText == "最新")
        #expect(await backend.recordedUpdateAttempts() == 1)
        #expect(store.conflictedDrafts.isEmpty)
    }

    @Test("Creation, idempotent pinning, color and opening use the active deck")
    func deckActions() async throws {
        await store.connectWorkspace(promptIfNeeded: false)
        var opened: NoteID?
        server.openNote = { opened = $0 }
        let created = try await call("create_note", ["text": "测试\n下一行 🎉"])
        let raw = try #require(created["id"] as? String)
        let newID = NoteID(raw)
        #expect(store.notes.first?.id == newID)
        let read = try await call("get_note", ["id": raw])
        #expect(read["text"] as? String == "测试\n下一行 🎉")
        for _ in 0..<2 { _ = try await call("set_note_pin", ["id": raw, "pinned": true]) }
        _ = try await call("set_note_color", ["id": raw, "color": "mint"])
        _ = try await call("open_note", ["id": raw])
        #expect(opened == newID)
        #expect(store.note(for: newID)?.isPinned == true)
        #expect(store.note(for: newID)?.color == .mint)
        let rev = try #require(read["revision"] as? String)
        _ = try await call("update_note", ["id": raw, "text": "新版", "revision": rev])
        #expect(store.cachedNoteContent(for: newID)?.plainText == "新版")
        #expect(try await backend.fetchNoteContent(id: newID).plainText == "新版")
    }

    @Test("Protected notes and failed Apple Events cannot be force-written or silently queued")
    func protectedAndFailed() async throws {
        await store.connectWorkspace(promptIfNeeded: false)
        for (raw, failure) in [("mock://note/3", "protected"), (id.rawValue, "notes_error")] {
            let result = try await call("get_note", ["id": raw])
            let rev = try #require(result["revision"] as? String)
            if raw == id.rawValue { await backend.failNextUpdate(with: .scriptExecutionFailed("(-10000)")) }
            _ = try await call("update_note", ["id": raw, "text": "拒绝", "revision": rev], failure: failure)
        }
        await store.flushAllSaves()
        #expect(await backend.recordedUpdateAttempts() == 1)
        #expect(store.conflictedDrafts.isEmpty)
        #expect(store.pendingSaveNoteIDs.isEmpty)
    }

    @Test("Local read-only allows reads and presentation changes, never approved list writes",
          arguments: ["append_note", "update_note"])
    func noteReadOnly(_ tool: String) async throws {
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        await backend.simulateExternalEdit(id: id, htmlBody: "<ul><li>牛奶</li></ul>", plainText: "牛奶")
        store.setReadOnly(true, for: id)
        let page = try await call("get_note", ["id": id.rawValue])
        #expect(page["editable"] as? Bool == false)
        #expect(page["readOnly"] as? Bool == true)
        #expect(page["text"] as? String == "牛奶")
        let revision = try #require(page["revision"] as? String)
        let args: Object = ["id": id.rawValue, "revision": revision, "text": "面包", "confirmPlainList": true]
        _ = try await call("set_note_pin", ["id": id.rawValue, "pinned": true])
        _ = try await call(tool, args, failure: "read_only")
        let remote = try await backend.fetchNoteContent(id: id)
        await #expect(throws: NoteBackendError.noteProtected(id)) {
            try await store.writeForAgent(remote, in: MockNoteBackend.sampleWorkspaceFolderID,
                                          html: "<div>面包</div>", text: "面包", confirmedPlainList: true)
        }
        #expect(await backend.recordedUpdateAttempts() == 0)
        store.setReadOnly(false, for: id)
        let resumed = try await call("get_note", ["id": id.rawValue])
        #expect(resumed["editable"] as? Bool == true)
        #expect(resumed["pinned"] as? Bool == true)
        _ = try await call(tool, args)
        #expect(await backend.recordedUpdateAttempts() == 1)
    }

    @Test("An agent cannot replace or append to a note with a verified local quote")
    func appendToFlattenedQuote() async throws {
        await store.loadFolders()
        await store.switchWorkspace(to: MockNoteBackend.sampleWorkspaceFolderID)
        _ = try await store.loadNoteContent(id: id)
        let source = "<div>起</div><blockquote><div>引文</div></blockquote>"
        await backend.normalizeNextWrite(to: "<div>起<br></div>\n<div>引文<br></div>\n")
        store.scheduleSave(noteID: id, htmlBody: source, optimisticPlainText: "起\n引文")
        await store.flushAllSaves()
        let prior = try #require(store.note(for: id)?.uiState.quoteLayout)
        let original = try await backend.fetchNoteContent(id: id)
        #expect(prior.matches(original))
        let start = await backend.recordedUpdateAttempts()
        for action in ["append_note", "update_note"] {
            let read = try await call("get_note", ["id": id.rawValue])
            #expect(read["editable"] as? Bool == false)
            let rev = try #require(read["revision"] as? String)
            _ = try await call(action, ["id": id.rawValue, "revision": rev, "text": "尾部",
                                        "confirmPlainList": true], failure: "protected")
        }
        #expect(await backend.recordedUpdateAttempts() == start)
        #expect(try await backend.fetchNoteContent(id: id).matchesSnapshot(original))
        #expect(store.note(for: id)?.uiState.quoteLayout == prior)
    }

    @Test("MCP format warnings always use English, independent of the app language", IsolatedLanguage())
    func protocolWarnings() async throws {
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        await backend.simulateExternalEdit(id: id, htmlBody: "<blockquote>甲</blockquote>", plainText: "甲")
        for language in ["en", "zh-Hans"] {
            AppLocalization.shared.apply(language)
            let quote = try await call("get_note", ["id": id.rawValue])
            let attachments = try await call("get_note", ["id": "mock://note/3"])
            #expect(quote["formatWarning"] as? String == "Block quotes are read-only. Saving could remove formatting.")
            #expect(attachments["formatWarning"] as? String == "Saving here could remove 2 attachments.")
        }
    }

    @Test("Formatting review cannot be bypassed by confirming an ordinary list")
    func formatReview() async throws {
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        for html in ["<blockquote>甲</blockquote>", "<div style='color:red'>甲</div>",
                     "<ul><li><mark>甲</mark></li></ul>", "<details>甲</details>",
                     "<ul><li><h1>甲</h1></li></ul>", "<h2 style='font-weight:normal'>甲</h2>",
                     "<li>甲</li>", "<div><b>甲</div>", "<a/href='https://a.test'>甲</a>"] {
            await backend.simulateExternalEdit(id: id, htmlBody: html, plainText: "甲")
            let read = try await call("get_note", ["id": id.rawValue])
            #expect(read["editable"] as? Bool == false)
            #expect(read["formatWarning"] as? String != nil)
            let rev = try #require(read["revision"] as? String)
            for action in ["append_note", "update_note"] {
                _ = try await call(action, ["id": id.rawValue, "revision": rev, "text": "尾部",
                                            "confirmPlainList": true], failure: "protected")
            }
        }
        #expect(await backend.recordedUpdateAttempts() == 0)
    }

    @Test("The production Notes worker checks the actual folder for both reads and writes")
    func workerScope() async throws {
        let stub = #"""
        const notesApp = { notes: { byId: id => ({
          id: () => id, passwordProtected: () => false, attachments: [],
          container: () => ({ id: () => 'other', name: () => 'Other' }),
          modificationDate: () => new Date(1000), body: () => 'original',
          plaintext: () => { if (id === 'partial') throw new Error('unreadable'); return 'original'; }
        }) } };
        """#
        let script = AppleNotesScripts.persistentNotesWorker.replacing(
            "const notesApp = Application('com.apple.Notes');", with: stub
        )
        try #require(!script.contains("Application("))
        let runner = JXAScriptRunner()
        do {
            let _: AppleNotesContentDTO = try await runner.runWorkerJSON(
                workerScript: script, operation: "fetchNoteContent",
                payload: NoteIDRequestPayload(noteID: "test", folderID: "current")
            )
            Issue.record("Read a note after it left the authorized folder")
        } catch NoteBackendError.noteNotFound {}
        do {
            let _: AppleNotesTimestampDTO = try await runner.runWorkerJSON(
                workerScript: script, operation: "updateNoteBody",
                payload: UpdateNoteRequestPayload(
                    noteID: "test", htmlBody: "replacement", expectedModifiedAtMs: 1000,
                    expectedHTMLBody: "original", folderID: "current"
                ),
                allowCrashRetry: false
            )
            Issue.record("Wrote to another folder")
        } catch NoteBackendError.noteNotFound {}
        do {
            let _: AppleNotesContentDTO = try await runner.runWorkerJSON(
                workerScript: script, operation: "fetchNoteContent",
                payload: NoteIDRequestPayload(noteID: "partial", folderID: "other")
            )
            Issue.record("An incomplete read must not be treated as an empty note")
        } catch NoteBackendError.scriptExecutionFailed {}
        let valid: AppleNotesContentDTO = try await runner.runWorkerJSON(
            workerScript: script, operation: "fetchNoteContent",
            payload: NoteIDRequestPayload(noteID: "complete", folderID: "other")
        )
        #expect(valid.plainText == "original")
        await runner.shutdownWorker()
    }

    @Test("A symbol and its spelling need distinct revisions even with identical Notes HTML")
    func appendAfterEntityRewrite() async throws {
        await store.connectWorkspace(promptIfNeeded: false)
        let html = "<div><b>&amp;gt</b></div>"
        let time = Date()
        await backend.simulateExternalEdit(id: id, htmlBody: html, plainText: "&gt", modifiedAt: time)
        let first = try await call("get_note", ["id": id.rawValue])
        let old = try #require(first["revision"] as? String)
        await backend.simulateExternalEdit(id: id, htmlBody: html, plainText: ">", modifiedAt: time)
        _ = try await call("update_note", ["id": id.rawValue, "text": "旧", "revision": old], failure: "version_conflict")
        let next = try await call("get_note", ["id": id.rawValue])
        let revision = try #require(next["revision"] as? String)
        _ = try await call("append_note", ["id": id.rawValue, "text": "尾", "revision": revision])
        let saved = try await backend.fetchNoteContent(id: id)
        #expect(saved.plainText == ">\n尾")
        #expect(saved.htmlBody.contains("<b>&gt;</b>"))
        #expect(await backend.recordedUpdateAttempts() == 1)
    }

    private func requestData(_ name: String, _ args: Object) throws -> Data {
        let params: Object = ["name": name, "arguments": args]
        let message: Object = ["jsonrpc": "2.0", "method": "tools/call", "id": 1, "params": params]
        return try JSONSerialization.data(withJSONObject: message)
    }

    @Test("MCP mutations recheck the original grant after waiting for Notes",
          arguments: ["create_note", "update_note", "append_note"],
          ["readOnly", "revoked", "switch", "return", "reauthorize", "noteReadOnly", "noteReopened", "unchanged"])
    func interruptedDispatch(_ tool: String, _ mode: String) async throws {
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (waiting, resume) = AsyncStream<Void>.makeStream()
        defer { signal.finish(); resume.finish() }
        let wait: @Sendable () async -> Void = {
            signal.yield()
            for await _ in waiting { break }
        }
        let delayed = MockNoteBackend(beforeCreate: wait, beforeUpdate: wait)
        let workspace = WorkspaceStore(backend: delayed, metadataStore: InMemoryMetadataStore())
        try #require(await workspace.connectWorkspace(promptIfNeeded: false))
        let home = try #require(workspace.activeFolderID)
        let other = MockNoteBackend.sampleWorkFolderID
        let original = try await delayed.fetchNoteSummaries(in: home)
        let elsewhere = try await delayed.fetchNoteSummaries(in: other)
        let service = MCPServer(store: workspace)
        let originalPage = try await delayed.fetchNoteContent(id: id)
        var arguments: Object = ["text": "修改"]
        let creating = tool == "create_note"
        if !creating {
            let read = try await service.response(to: requestData("get_note", ["id": id.rawValue])) { .write }
            let decoded = try JSONSerialization.jsonObject(with: #require(read)) as? Object
            let content = (decoded?["result"] as? Object)?["structuredContent"] as? Object
            arguments["revision"] = try #require(content?["revision"] as? String)
            arguments["id"] = id.rawValue
        }
        let data = try requestData(tool, arguments)
        var grant: MCPServer.Access? = .write
        let request = Task {
            defer { signal.finish() }
            return await service.response(to: data) { grant }
        }
        var readiness = started.makeAsyncIterator()
        try #require(await readiness.next() != nil)
        switch mode {
        case "readOnly": grant = .read
        case "noteReadOnly", "noteReopened":
            workspace.setReadOnly(true, for: id)
            if mode == "noteReopened" { workspace.setReadOnly(false, for: id) }
        case "revoked": grant = nil
        case "switch", "return":
            await workspace.switchWorkspace(to: other)
            try #require(workspace.activeFolderID == other)
            if mode == "return" { await workspace.switchWorkspace(to: home) }
        case "reauthorize":
            await delayed.setPermissionState(.denied)
            await workspace.refreshPermission()
            await delayed.setPermissionState(.authorized)
            await workspace.refreshPermission()
        default: break
        }
        let previousError = workspace.lastErrorMessage
        resume.finish()
        let reply = await request.value
        let response = try JSONSerialization.jsonObject(with: #require(reply)) as? Object
        let result = try #require(response?["result"] as? Object)
        let blocked = mode != "unchanged" && !(creating && (mode == "noteReadOnly" || mode == "noteReopened"))
        #expect(result["isError"] as? Bool == blocked)
        if blocked {
            let message = (result["content"] as? [Object])?.first?["text"] as? String
            #expect(message?.hasPrefix("access_changed:") == true)
            #expect(workspace.lastErrorMessage == previousError)
        }
        #expect(try await delayed.fetchNoteSummaries(in: home).count == original.count + (!blocked && creating ? 1 : 0))
        #expect(await delayed.recordedUpdateAttempts() == (!blocked && !creating ? 1 : 0))
        if blocked {
            #expect(try await delayed.fetchNoteContent(id: id).htmlBody == originalPage.htmlBody)
        }
        #expect(try await delayed.fetchNoteSummaries(in: other) == elsewhere)
    }

    @Test("An interrupted write cannot resume after workspace or permission changes",
          arguments: ["workspace", "permission", "writeAccess", "noteReopened", "typing"])
    func interruptedWrite(_ change: String) async throws {
        let home = MockNoteBackend.sampleWorkspaceFolderID
        let other = MockNoteBackend.sampleWorkFolderID
        let folders = [home, other].map {
            NoteFolder(id: $0, name: "StickyNote", accountName: "测试", isDefault: false, noteCount: 0)
        }
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (waiting, resume) = AsyncStream<Void>.makeStream()
        defer { signal.finish(); resume.finish() }
        let delayed = MockNoteBackend(folders: folders, beforeRead: {
            signal.yield()
            for await _ in waiting { break }
        })
        let workspace = WorkspaceStore(backend: delayed, metadataStore: InMemoryMetadataStore())
        await workspace.loadFolders()
        await workspace.switchWorkspace(to: home)
        let service = MCPServer(store: workspace)
        resume.yield()
        let read = try await service.response(to: requestData("get_note", ["id": id.rawValue])) { .write }
        for await _ in started { break }
        let decoded = try JSONSerialization.jsonObject(with: #require(read)) as? Object
        let content = (decoded?["result"] as? Object)?["structuredContent"] as? Object
        let rev = try #require(content?["revision"] as? String)
        let update = try requestData("update_note", ["id": id.rawValue, "text": "替换", "revision": rev])
        let suite = "StickyNoteTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appending(path: suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let settings = AppSettings(defaults: defaults, mcpDirectory: directory)
        settings.setMCPEnabled(true)
        settings.mcpAllowsWrites = true
        let canWrite = settings.mcpWriteCheckForRequest()
        try #require(canWrite())
        let writing = Task { await service.response(to: update) { canWrite() ? .write : .read } }
        for await _ in started { break }
        let editor = UUID()
        defer { workspace.unregisterPendingEditCommitter(token: editor) }
        switch change {
        case "workspace":
            await workspace.switchWorkspace(to: other)
            #expect(workspace.activeFolderID == other)
            await workspace.switchWorkspace(to: home)
        case "writeAccess":
            settings.mcpAllowsWrites = false
            settings.mcpAllowsWrites = true
            #expect(settings.mcpWriteCheckForRequest()())
        case "noteReopened":
            workspace.setReadOnly(true, for: id)
            workspace.setReadOnly(false, for: id)
        case "permission":
            await delayed.setPermissionState(.denied)
            await workspace.refreshPermission()
            await delayed.setPermissionState(.authorized)
            await workspace.refreshPermission()
        default:
            workspace.registerPendingEditCommitter(for: id, token: editor, isDirty: { true }, commit: {})
        }
        resume.finish()
        let reply = await writing.value
        let response = try JSONSerialization.jsonObject(with: #require(reply)) as? Object
        #expect((response?["result"] as? Object)?["isError"] as? Bool == true)
        #expect(await delayed.recordedUpdateAttempts() == 0)
        #expect(try await delayed.fetchNoteContent(id: id).plainText == content?["text"] as? String)
    }

    @Test("MCP appends inside the real document, never inside comments or attributes",
          arguments: [
              ("<div>原文</div>", ""),
              ("<div>原文</div><!-- </body> -->", ""),
              ("<div>原文</div><!-- </html> -->", ""),
              ("<div>原文</div><!--\u{301} > </body> -->", ""),
              ("<html><body><div>原文</div><!--\u{fe0f} > </html> -->", "</body></html>"),
              ("<div title='</body>'>原文</div>", ""),
              ("<div title=\"a > </html>\">原文</div>", ""),
              ("<html><body><div>原文</div>", "</body></html><!-- </body> -->"),
              ("<html><body><div>原文</div>", "</body ></html >"),
              ("<HTML><BoDy><div>原文</div>", "</BODY\t>\n</HTML>"),
              ("<html><div>原文</div>", "</html><!-- </html> -->"),
              ("<html><head><style>p:after{content:'</body>'}</style></head><body><div>原文</div>", "</body></html>"),
              ("<div>原文</div>\n", "")
          ])
    func appendBoundary(prefix: String, suffix: String) async throws {
        let source = prefix + suffix
        await backend.simulateExternalEdit(id: id, htmlBody: source, plainText: "原文")
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let first = try await call("get_note", ["id": id.rawValue])
        let revision = try #require(first["revision"] as? String)
        let tail = "新尾段\n</body> & >"
        // A style sheet may affect the whole note. Still test the HTML
        // insertion point, but do not give MCP permission to simplify it.
        if prefix.contains("<style>") {
            let original = try await backend.fetchNoteContent(id: id)
            let addition = "<div>新尾段</div><div>&lt;/body&gt; &amp; &gt;</div>"
            let combined = try #require(AppleNotesHTMLCodec.appendingParagraphs(addition, text: tail, to: original))
            #expect(combined.0 == prefix + addition + suffix)
            _ = try await call("append_note", ["id": id.rawValue, "text": tail, "revision": revision], failure: "protected")
            #expect(await backend.recordedUpdateAttempts() == 0)
            return
        }
        let result = try await call("append_note", ["id": id.rawValue, "text": tail, "revision": revision])
        let saved = try await backend.fetchNoteContent(id: id)
        #expect(saved.htmlBody == prefix + "<div>新尾段</div><div>&lt;/body&gt; &amp; &gt;</div>" + suffix)
        #expect(saved.plainText == "原文\n" + tail)
        #expect(await backend.recordedUpdateAttempts() == 1)
        let check = try await call("get_note", ["id": id.rawValue])
        #expect(check["text"] as? String == saved.plainText)
        #expect(result["revision"] as? String == check["revision"] as? String)
    }

    @Test("An ambiguous append fails before any write", arguments: [
        "<div>原文</div><!-- </body>", "<div title='</body>>原文</div>",
        "<div>原文</div><style>p { color: red }", "<div>原文</div><script>",
        "<div>原文</div><textarea>", "<html><body>原文</body><body>乙</body></html>",
        "<body>原文</body>尾", "<html><body>原文</html></body>",
        "<div>原文</div><a href='https://example.org'>", "<div><a href='https://example.org'>原文",
        "<div>原文</div><b>", "<div>原文</div><span style='text-decoration:line-through'>",
        "<html><body><div><b>原文</div></body></html>", "<div>原文</div><blockquote>",
        "<ul><li>原文</li>", "<div>原文</div><a href='https://example.org'/>",
        "<div>原文</div><div hidden>", "<div>原文</div><div style='display:none'>",
        "<body><div>原文</div><!--\u{301} ></body><!-- -->",
        "<body><div>原文</div><!--\u{fe0f} ></body><!-- -->",
        "<body><div>原文</div><!--></body><!-- -->",
        "<body><div>原文</div><!---></body><!-- -->",
        "<body><div>原文</div><span title=don't></body><!-- '><!-- -->",
        "<body><div>原文</div><meta title=don't></body><!-- '><!-- -->"
    ])
    func ambiguousAppend(_ html: String) async throws {
        await backend.simulateExternalEdit(id: id, htmlBody: html, plainText: "原文")
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let first = try await call("get_note", ["id": id.rawValue])
        let revision = try #require(first["revision"] as? String)
        _ = try await call("append_note", ["id": id.rawValue, "text": "新尾段", "revision": revision],
                           failure: "protected")
        #expect(await backend.recordedUpdateAttempts() == 0)
        #expect(try await backend.fetchNoteContent(id: id).htmlBody == html)
    }

    @Test("Append consumes only a sole placeholder and keeps intentional blank lines", arguments: [
        ("<div><br></div>", "尾声"), ("<br>", "尾声"), ("<p><br></p>", "尾声"),
        ("<html><body><div><BR /></div></body></html>", "尾声"),
        ("", "尾声"), ("<div></div>", "尾声"), ("<div>正文</div>", "正文\n尾声"),
        ("<div>正文</div><div><br></div>", "正文\n\n尾声"),
        ("<br><br>", "\n\n尾声"), ("<div><br></div><div>标题</div>", "\n标题\n尾声")
    ])
    func appendEmpty(_ html: String, expected: String) async throws {
        await backend.simulateExternalEdit(id: id, htmlBody: html)
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let first = try await call("get_note", ["id": id.rawValue])
        let revision = try #require(first["revision"] as? String)
        _ = try await call("append_note", ["id": id.rawValue, "text": "尾声", "revision": revision])
        #expect(try await backend.fetchNoteContent(id: id).plainText == expected)
        #expect(await backend.recordedUpdateAttempts() == 1)
    }

    @Test("The first append to a newly promoted empty note starts on the first line")
    func firstAppend() async throws {
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let draft = try #require(store.beginOptimisticNoteCreation())
        let permanent = try #require(await store.awaitDraftResolution(for: draft.id))
        let first = try await call("get_note", ["id": permanent.rawValue])
        let revision = try #require(first["revision"] as? String)
        _ = try await call("append_note", ["id": permanent.rawValue, "text": "第一段", "revision": revision])
        let saved = try await backend.fetchNoteContent(id: permanent)
        #expect(saved.plainText == "第一段")
        #expect(saved.htmlBody == "<div>第一段</div>")
        #expect(await backend.recordedUpdateAttempts() == 1)
    }

    @Test("Agent reads distinguish known native checks from ambiguous Notes exports")
    func agentChecklist() async throws {
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        for html in ["<ul class='Apple&#45;todo-list'><li>牛奶</li></ul>", "<ul><li data-checked>牛奶</li></ul>"] {
            await backend.simulateExternalEdit(id: id, htmlBody: html, plainText: "牛奶")
            let page = try await call("get_note", ["id": id.rawValue])
            #expect(page["editable"] as? Bool == false)
            let revision = try #require(page["revision"] as? String)
            for tool in ["update_note", "append_note"] {
                for confirmation in [false, true] {
                    _ = try await call(tool, ["id": id.rawValue, "revision": revision, "text": "面包",
                                              "confirmPlainList": confirmation], failure: "protected")
                }
            }
        }
        #expect(await backend.recordedUpdateAttempts() == 0)
        await backend.simulateExternalEdit(id: id, htmlBody: "<ul><li>牛奶</li></ul>", plainText: "牛奶")
        let page = try await call("get_note", ["id": id.rawValue])
        #expect(page["listWarning"] as? String != nil)
        #expect(page["editable"] as? Bool == true)
    }

    @Test("Unmarked lists need explicit confirmation for each MCP write", arguments: ["append_note", "update_note"])
    func ambiguousAgentList(_ tool: String) async throws {
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let original = "<ul><li>牛奶</li></ul>"
        await backend.simulateExternalEdit(id: id, htmlBody: original, plainText: "牛奶")
        let first = try await call("get_note", ["id": id.rawValue])
        let revision = try #require(first["revision"] as? String)
        var args: Object = ["id": id.rawValue, "revision": revision, "text": "面包"]
        _ = try await call(tool, args, failure: "protected")
        args["confirmPlainList"] = false
        _ = try await call(tool, args, failure: "protected")
        for invalid in [1 as Any, "true"] {
            args["confirmPlainList"] = invalid
            let response = try await request("tools/call", ["name": tool, "arguments": args])
            #expect((response["error"] as? Object)?["code"] as? Int == -32602)
        }
        #expect(await backend.recordedUpdateAttempts() == 0)
        #expect(try await backend.fetchNoteContent(id: id).htmlBody == original)
        args["confirmPlainList"] = true
        _ = try await call(tool, args)
        _ = try await call(tool, args, failure: "version_conflict")
        let saved = try await backend.fetchNoteContent(id: id)
        #expect(saved.htmlBody == (tool == "append_note" ? original : "") + "<div>面包</div>")
        #expect(await backend.recordedUpdateAttempts() == 1)
    }

    @Test("Appending paragraphs preserves long rich Notes HTML and literal symbols")
    func richAppend() async throws {
        #expect(await store.connectWorkspace(promptIfNeeded: false))
        let block = #"<div><a href="https://example.org/?a=1&amp;b=2"><b>甲 &amp; &gt; 乙</b></a></div><ul><li><i>次级</i></li></ul>"#
        let body = "<html><body>" + String(repeating: block, count: 120)
        await backend.simulateExternalEdit(id: id, htmlBody: body + "</body></html>")
        let first = try await call("get_note", ["id": id.rawValue])
        let revision = try #require(first["revision"] as? String)
        #expect(first["listWarning"] != nil)
        _ = try await call("append_note", ["id": id.rawValue, "text": "尾\nA > &", "revision": revision,
                                           "confirmPlainList": true])
        let saved = try await backend.fetchNoteContent(id: id)
        #expect(saved.htmlBody == body + "<div>尾</div><div>A &gt; &amp;</div></body></html>")
        #expect(saved.plainText.hasSuffix("尾\nA > &"))
    }

    @Test("Dash labels stay structural in the default append guard and HTML-only recovery")
    func appendToDashList() async throws {
        let html = "<ul class='Apple&#45;dash-list'><li>甲</li><li>– 乙</li></ul>"
        let prior = HistoryBody(html)
        let visible = "– 甲\n– – 乙"
        let projection = HistoryContent(prior)
        // Captured with the v7 renderer. The literal second dash belongs to the text.
        let key = "h:SZKhHI9wC1ghxCmthqpmKtWsHU3TaoasEwEd7ikNI0Y="
        #expect(projection.key(for: prior) == key)
        #expect(HistoryContent.verified(prior, matching: key)?.visible == visible)
        #expect(HistoryContent.verified(HistoryBody(html.replacing("乙", with: "丙")), matching: key) == nil)
        #expect(prior.displayText == visible)
        #expect(projection.preview.title == "– 甲")
        await backend.simulateExternalEdit(id: id, htmlBody: html, plainText: "甲\n– 乙")
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let read = try await call("get_note", ["id": id.rawValue])
        let rev = try #require(read["revision"] as? String)
        _ = try await call("append_note", ["id": id.rawValue, "revision": rev, "text": "尾段"])
        let remote = try await backend.fetchNoteContent(id: id)
        #expect(remote.htmlBody == html + "<div>尾段</div>")
        #expect(remote.plainText == visible + "\n尾段")
        #expect(await backend.recordedUpdateAttempts() == 1)
    }
}
