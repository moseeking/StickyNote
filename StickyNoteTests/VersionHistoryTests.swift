import AppKit
import Foundation
import SQLite3
import Testing
@testable import StickyNote

@MainActor
@Suite("Local version history")
struct VersionHistoryTests {
    let directory = FileManager.default.temporaryDirectory.appending(path: "History-" + UUID().uuidString)
    let id = NoteID("mock://note/1")
    let backend = MockNoteBackend()
    let home = MockNoteBackend.sampleWorkspaceFolderID
    let newBody = HistoryBody("<div>日记📝</div><div>A &amp; B</div>", "日记📝\nA & B")

    @Test("Removing one preview follows queued drafts and invalidates other history browsers")
    func removePreview() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        try await history.protect(newBody, for: id, kind: .original)
        let entry = try #require(try await history.archive.entries().first)
        let before = history.revision
        let draft = HistoryBody("<div>未保存</div>", "未保存")
        history.stage(draft, for: id)
        try await history.remove(entry)
        #expect(history.revision == before + 2)
        let remaining = try await history.archive.entries()
        #expect(remaining.count == 1 && remaining.first?.kind == .draft)
        let draftID = try #require(remaining.first?.id)
        #expect(try await history.archive.body(for: draftID) == draft)
        await history.archive.close()
    }

    @Test("Opening a private history database repairs existing permissions without changing its parent",
          arguments: ["new", "existing", "reopen"])
    func historyPermissions(_ scenario: String) async throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: directory) }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o750], ofItemAtPath: directory.path)
        let folder = directory.appending(path: "History")
        let database = folder.appending(path: "versions.sqlite")
        let archive = HistoryArchive(directory: folder)
        if scenario == "existing" { try fm.createDirectory(at: folder, withIntermediateDirectories: false) }
        if scenario == "reopen" {
            try await archive.save(newBody, for: id, kind: .draft)
            await archive.close()
            try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: database.path)
        }
        if scenario != "new" { try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        if scenario == "reopen" {
            let row = try #require(try await archive.entries(for: id).first)
            #expect(try await archive.body(for: row.id).exactlyMatches(newBody))
        } else {
            try await archive.save(newBody, for: id, kind: .draft)
        }
        await archive.close()
        func mode(_ url: URL) throws -> Int? {
            try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        }
        #expect(try mode(directory) == 0o750)
        #expect(try mode(folder) == 0o700)
        #expect(try mode(database) == 0o600)
    }

    @Test("A linked or owner-read-only history folder cannot redirect or authorize writes",
          arguments: ["link", "parentLink", "readOnly"])
    func unsafeHistoryDirectory(_ scenario: String) async throws {
        let fm = FileManager.default
        let target = directory.appending(path: "target")
        let physical = target.appending(path: "History")
        try fm.createDirectory(at: physical, withIntermediateDirectories: true)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: physical.path)
            try? fm.removeItem(at: directory)
        }
        let initialMode = scenario == "readOnly" ? 0o500 : 0o755
        try fm.setAttributes([.posixPermissions: initialMode], ofItemAtPath: physical.path)
        var folder = physical
        if scenario == "link" {
            folder = directory.appending(path: "History")
            try fm.createSymbolicLink(at: folder, withDestinationURL: physical)
        } else if scenario == "parentLink" {
            let link = directory.appending(path: "link")
            try fm.createSymbolicLink(at: link, withDestinationURL: target)
            folder = link.appending(path: "History")
        }
        let archive = HistoryArchive(directory: folder)
        await #expect(throws: HistoryError.self) { try await archive.save(newBody, for: id, kind: .draft) }
        await archive.close()
        let permissions = try fm.attributesOfItem(atPath: physical.path)[.posixPermissions] as? Int
        #expect(permissions == initialMode)
        #expect(try fm.contentsOfDirectory(atPath: physical.path).isEmpty)
    }

    func ready(_ history: NoteHistory) async throws -> WorkspaceStore {
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore(),
                                   debounceDuration: .seconds(90), history: history)
        await store.loadFolders()
        await store.switchWorkspace(to: home)
        _ = try await store.loadNoteContent(id: id)
        return store
    }

    @Test("A space normalized by Notes is a receipt, not permission to overwrite another edit",
          arguments: ["editor", "create", "promote", "conflict", "agent", "sameSecond"])
    func normalizedSpace(_ route: String) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let store = try await ready(history)
        let local = HistoryBody("<div>32\u{a0}GB</div>", "32\u{a0}GB")
        let normalized = "<div>32 GB</div>"
        await backend.normalizeNextWrite(to: normalized)
        var target = id
        switch route {
        case "create":
            target = try await store.createNote(title: local.text, htmlBody: local.html, plainText: local.text).id
        case "promote":
            let pending = try #require(store.beginOptimisticNoteCreation(title: local.text, htmlBody: local.html))
            target = try #require(await store.awaitDraftResolution(for: pending.id))
        case "agent":
            let remote = try await store.readForAgent(id, in: home)
            _ = try await store.writeForAgent(remote, in: home, html: local.html, text: local.text)
        default:
            if route == "conflict" {
                await backend.simulateExternalEdit(id: id, htmlBody: "<div>外部</div>", plainText: "外部")
            }
            store.scheduleSave(noteID: id, htmlBody: local.html, optimisticPlainText: local.text)
            await store.flushAllSaves()
            if route == "conflict" {
                let remote = try await store.reviewRemoteVersion(for: id)
                try await store.resolveUsingLocal(remote)
            }
        }
        await history.flush()
        let receipt = try await backend.fetchNoteContent(id: target)
        try #require(receipt.htmlBody == normalized)
        try #require(store.conflictedDrafts[target] == nil)
        _ = try await store.loadNoteContent(id: target)
        if route == "sameSecond" {
            await backend.simulateExternalEdit(id: target, htmlBody: normalized, plainText: local.text, modifiedAt: receipt.modifiedAt)
        }
        store.scheduleSave(noteID: target, htmlBody: newBody.html, optimisticPlainText: newBody.text)
        await store.flushAllSaves()
        await history.flush()
        let after = try await backend.fetchNoteContent(id: target)
        if route == "sameSecond" {
            #expect(store.conflictedDrafts[target]?.localHTMLBody == newBody.html)
            #expect(after.plainText.sameUTF8(as: local.text))
        } else {
            #expect(store.conflictedDrafts[target] == nil)
            #expect(after.htmlBody.sameUTF8(as: newBody.html))
        }
        let disk = HistoryArchive(directory: directory)
        let rows = try await disk.entries(for: target)
        var copies = 0
        for row in rows where try await disk.body(for: row.id).exactlyMatches(local) { copies += 1 }
        #expect(copies == 1)
        await disk.close()
        await history.archive.close()
    }

    @Test("Previously confirmed edits survive a failed external checkpoint and restart",
          arguments: [false, true])
    func recoverAcknowledgement(failed: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let store = try await ready(history)
        store.scheduleSave(noteID: id, htmlBody: newBody.html, optimisticPlainText: newBody.text)
        await store.flushAllSaves()
        if failed {
            try injectFault("CREATE TRIGGER noWrites BEFORE INSERT ON versions BEGIN SELECT RAISE(ABORT,'full'); END")
            await backend.simulateExternalDelete(id: id)
            await store.checkWorkspaceChangesIfNeeded()
            await history.flush()
            #expect(history.failure != nil)
            #expect(store.cachedNoteContent(for: id)?.htmlBody == newBody.html)
            await #expect(throws: HistoryError.self) { try await history.clearSavedVersions() }
        }
        let next = HistoryArchive(directory: directory)
        #expect(try await !next.prepareForLaunch())
        let matches = try await next.search("日记", for: id)
        try #require(matches.map(\.kind) == [.synced])
        #expect(try await next.body(for: matches[0].id).exactlyMatches(newBody))
        #expect(await backend.recordedUpdateAttempts() == 1)
        if failed {
            try injectFault("DROP TRIGGER noWrites")
            await history.flush()
            #expect(try await next.search("日记", for: id).map(\.kind) == [.external])
        }
        try await history.clearSavedVersions()
        #expect(try await next.entries().isEmpty)
    }

    @Test("Promotion moves the temporary ID's preimages without acknowledging a newer draft or another session")
    func promotionOwnsItsHistory() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = HistoryArchive(directory: directory)
        let second = HistoryArchive(directory: directory)
        let temporary = NoteID.newDraft()
        let seed = HistoryBody("<div>seed</div>", "seed")
        let other = HistoryBody("<div>other</div>", "other")
        try await first.save(seed, for: temporary, kind: .removed)
        try await first.save(newBody, for: temporary, kind: .draft)
        try await second.save(other, for: temporary, kind: .draft)
        try await first.confirm(seed, for: temporary, savedHTML: seed.html, promotedTo: id)

        let reopened = HistoryArchive(directory: directory)
        let moved = try await reopened.entries(for: id)
        #expect(moved.map(\.kind) == [.draft, .removed])
        let live = try #require(moved.first)
        #expect(try await reopened.body(for: live.id).exactlyMatches(newBody))
        let remaining = try await reopened.entries(for: temporary)
        try #require(remaining.count == 1)
        #expect(try await reopened.body(for: remaining[0].id).exactlyMatches(other))
    }

    @Test("An older writer cannot replace or relabel a later verified edit", arguments: [false, true])
    func olderWriter(sameText: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = HistoryArchive(directory: directory)
        let second = HistoryArchive(directory: directory)
        let before = sameText ? newBody : HistoryBody("<div>很早</div>", "很早")
        try await first.save(before, for: id, kind: .draft)
        try await second.save(newBody, for: id, kind: .draft)
        try await second.confirm(newBody, for: id, savedHTML: newBody.html)
        try await first.confirm(before, for: id, savedHTML: before.html)
        let entries = try await first.entries()
        #expect(entries.count == (sameText ? 1 : 2))
        try #require(entries.filter { $0.kind == .synced }.count == 1)
        let latest = try #require(entries.first { $0.kind == .synced })
        #expect(try await first.body(for: latest.id).exactlyMatches(newBody))
    }

    @Test("Overlapping confirmations preserve the latest authored edit in either reply order",
          arguments: [false, true], ["normal", "count", "bytes"])
    func overlappingWriters(reverse: Bool, budget: String) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = HistoryBody("<div>A</div>", "A")
        let last = HistoryBody("<div>B</div>", "B")
        let bytes = try (JSONEncoder().encode(last) as NSData).compressed(using: .lzfse).count
        let limits = HistoryArchive.Limits(versions: budget == "count" ? 1 : 50, days: 90,
                                           bytes: budget == "bytes" ? bytes + bytes / 2 : 4096)
        let a = HistoryArchive(directory: directory, limits: limits)
        let b = HistoryArchive(directory: directory, limits: limits)
        try await a.save(first, for: id, kind: .draft)
        try await b.save(last, for: id, kind: .draft)
        if reverse { try await b.confirm(last, for: id, savedHTML: last.html) }
        try await a.confirm(first, for: id, savedHTML: first.html)
        if !reverse { try await b.confirm(last, for: id, savedHTML: last.html) }
        let disk = HistoryArchive(directory: directory, limits: limits)
        let rows = try await disk.entries()
        try #require(rows.map(\.kind) == (budget == "normal" ? [.synced, .local] : [.synced]))
        #expect(try await disk.body(for: rows[0].id).exactlyMatches(last))
        if rows.count == 2 { #expect(try await disk.body(for: rows[1].id).exactlyMatches(first)) }
    }

    @Test("Retention protects the original before an optional synced copy", arguments: [1, 5])
    func syncedBudget(_ count: Int) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory, limits: .init(versions: count, days: 90, bytes: 1024))
        let large = String(repeating: "大", count: 64) + (0..<200).map { _ in UUID().uuidString }.joined()
        let edit = count == 1 ? HistoryBody("改写") : HistoryBody(large, large)
        try await archive.save(edit, for: id, kind: .draft)
        try await archive.save(newBody, for: id, kind: .original)
        try await archive.confirm(edit, for: id, savedHTML: edit.html)
        let rows = try await archive.entries()
        try #require(rows.map(\.kind) == [.original])
        #expect(try await archive.body(for: rows[0].id).exactlyMatches(newBody))
    }

    @Test("An optional edit larger than the remaining space beside its preimage cannot empty unrelated history")
    func overfullPair() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let text = (0..<50).map { _ in UUID().uuidString }.joined()
        let original = HistoryBody(text, text)
        let edit = HistoryBody(text + "!", text + "!")
        let bytes = try (JSONEncoder().encode(original) as NSData).compressed(using: .lzfse).count
        let limits = HistoryArchive.Limits(versions: 50, days: 90, bytes: bytes + bytes / 2)
        let archive = HistoryArchive(directory: directory, limits: limits)
        try await archive.save(newBody, for: NoteID("another"), kind: .conflict)
        try await archive.save(edit, for: id, kind: .draft)
        try await archive.save(original, for: id, kind: .original)
        try await archive.confirm(edit, for: id, savedHTML: edit.html)
        let rows = try await archive.entries()
        try #require(rows.map(\.kind) == [.original, .conflict])
        #expect(try await archive.body(for: rows[0].id).exactlyMatches(original))
        #expect(try await archive.body(for: rows[1].id).exactlyMatches(newBody))
    }

    @Test("Older readers see a local version while new readers preserve acknowledgement and draft status")
    func compatibleAcknowledgement() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let other = NoteID("pending")
        let archive = HistoryArchive(directory: directory)
        try await archive.save(quoted, for: other, kind: .draft)
        try await archive.save(newBody, for: id, kind: .draft)
        try await archive.confirm(newBody, for: id, savedHTML: newBody.html)
        let row = try #require(try await archive.entries(for: id).first)
        #expect(row.kind == .synced)
        // Simulate the interim preview and verify the upgrade in both directions.
        try injectFault("""
            CREATE TEMP TABLE legacy(kind TEXT CHECK(kind IN ('本地旧稿', '未确认草稿')));
            INSERT INTO legacy SELECT kind FROM versions;
            UPDATE versions SET kind='上次同步' WHERE isSynced=1;
            ALTER TABLE versions DROP COLUMN sourceDraft;
            ALTER TABLE versions DROP COLUMN isSynced;
            PRAGMA user_version=1;
            """)
        let upgraded = HistoryArchive(directory: directory)
        #expect(try await upgraded.prepareForLaunch())
        let versions = try await upgraded.entries()
        #expect(versions.map(\.kind) == [.draft, .synced])
        #expect(versions.last?.id == row.id)
        #expect(try await upgraded.body(for: row.id).exactlyMatches(newBody))
        try injectFault("""
            CREATE TEMP TABLE legacy(kind TEXT CHECK(kind IN ('本地旧稿', '未确认草稿')));
            INSERT INTO legacy SELECT kind FROM versions;
            """)
    }

    @Test("Clearing queued confirmations keeps pending drafts and cannot resurrect old data")
    func orderedClear() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        history.stage(newBody, for: id)
        history.confirm(newBody, for: id, savedHTML: newBody.html)
        history.stage(quoted, for: NoteID("another"))
        try await history.clearSavedVersions()
        await history.flush()
        let disk = HistoryArchive(directory: directory)
        let entries = try await disk.entries()
        try #require(entries.map(\.kind) == [.draft])
        #expect(try await disk.body(for: entries[0].id).exactlyMatches(quoted))
    }

    let quoted = HistoryBody("<blockquote><div>引文</div></blockquote>", "引文")
    let flattened = "<div>引文<br></div>"

    @Test("Legacy quote recovery keeps the exact draft and cannot replace another note revision",
          arguments: ["save", "local", "remote", "failed", "intact", "plain", "create", "promote"])
    func quotedReadback(_ action: String) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let store = try await ready(history)
        let body = action == "plain" ? HistoryBody("<div>引文</div>", "引文") : quoted
        var target = id
        await backend.normalizeNextWrite(to: action == "intact" ? "<blockquote>引文</blockquote>" : flattened)
        if action == "promote" {
            let draft = try #require(store.beginOptimisticNoteCreation(title: body.text, htmlBody: body.html))
            target = try #require(await store.awaitDraftResolution(for: draft.id))
        } else if action == "create" {
            target = try await store.createNote(title: body.text, htmlBody: body.html, plainText: body.text).id
        } else {
            if ["local", "remote", "failed"].contains(action) {
                await backend.simulateExternalEdit(id: id, htmlBody: "<div>外部</div>", plainText: "外部")
            }
            store.scheduleSave(noteID: id, htmlBody: body.html, optimisticPlainText: body.text)
            await store.flushAllSaves()
            if action == "local" || action == "remote" {
                let remote = try await store.reviewRemoteVersion(for: id)
                if action == "local" {
                    let attempts = await backend.recordedUpdateAttempts()
                    await #expect(throws: NoteBackendError.noteProtected(id)) {
                        try await store.resolveUsingLocal(remote)
                    }
                    #expect(await backend.recordedUpdateAttempts() == attempts)
                    #expect(try await backend.fetchNoteContent(id: id).matchesSnapshot(remote))
                    #expect(store.conflictedDrafts[id]?.localHTMLBody == body.html)
                } else {
                    _ = try await store.resolveUsingRemote(remote)
                }
            }
        }
        await history.flush()
        let disk = HistoryArchive(directory: directory)
        let rows = try await disk.entries(for: target)
        let retained = ["save", "create", "promote"].contains(action)
        let copies = rows.filter { $0.kind == .local }
        #expect(copies.count == (retained ? 1 : 0))
        if let copy = copies.first { #expect(try await disk.body(for: copy.id).exactlyMatches(body)) }
        let pending = action == "failed" || action == "local"
        #expect(rows.contains { $0.kind == .draft } == pending)
        if pending {
            let draft = try #require(rows.first { $0.kind == .draft })
            #expect(try await disk.body(for: draft.id).exactlyMatches(body))
        }
        #expect(rows.contains { $0.kind == .conflict } == (action == "remote"))
        #expect((store.conflictedDrafts[target] != nil) == pending)
        if retained {
            // Never substitute the preserved quote for the backend's write guard.
            #expect(try await backend.fetchNoteContent(id: target).htmlBody == flattened)
            store.scheduleSave(noteID: target, htmlBody: newBody.html, optimisticPlainText: newBody.text)
            await store.flushAllSaves()
            #expect(try await backend.fetchNoteContent(id: target).htmlBody == newBody.html)
        }
    }

    @Test("Keeping a flattened quote is atomic, idempotent and confined to the exact writer and draft",
          arguments: ["retry", "newer", "other", "duplicate"])
    func quoteCheckpoint(_ action: String) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let previous = HistoryArchive(directory: directory)
        if action == "other" { try await previous.save(quoted, for: id, kind: .draft) }
        history.stage(quoted, for: id)
        await history.flush()
        if action == "duplicate" {
            // The same local checkpoint may already have been captured on a prior edit.
            try await history.archive.save(quoted, for: id, kind: .local)
        }
        try injectFault("""
            CREATE TRIGGER failedQuote BEFORE INSERT ON versions WHEN NEW.kind='本地旧稿'
            BEGIN SELECT RAISE(ABORT, 'full'); END
            """)
        history.confirm(quoted, for: id, savedHTML: flattened)
        await history.flush()
        #expect(history.failure != nil)
        let interrupted = try await history.archive.entries(for: id).filter { $0.kind == .draft }
        // The query merges identical drafts from different sessions.
        try #require(interrupted.count == 1)
        #expect(try await history.archive.body(for: interrupted[0].id).exactlyMatches(quoted))
        try injectFault("DROP TRIGGER failedQuote")
        if action == "newer" {
            history.stage(newBody, for: id)
        }
        await history.flush()
        history.confirm(quoted, for: id, savedHTML: flattened)
        await history.flush()
        #expect(history.failure == nil)
        let disk = HistoryArchive(directory: directory)
        if action == "other" {
            // The other writer's draft still hides the matching checkpoint.
            #expect(try await disk.entries(for: id).map(\.kind) == [.draft])
            try await previous.confirm(quoted, for: id)
        }
        let rows = try await disk.entries(for: id)
        let drafts = rows.filter { $0.kind == .draft }
        let copies = rows.filter { $0.kind == .local }
        try #require(copies.count == 1)
        #expect(try await disk.body(for: copies[0].id).exactlyMatches(quoted))
        #expect(drafts.count == (action == "newer" ? 1 : 0))
        if let draft = drafts.first { #expect(try await disk.body(for: draft.id).exactlyMatches(newBody)) }
    }

    @Test("A nested list remains intact across rejected writes, deletion and external refresh",
          arguments: ["delete", "reload"])
    func nestedListBackup(_ action: String) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let html = "<ul><li>父项<ol><li>子项</li></ol></li></ul>"
        let plain = "• 父项\n1. 子项"
        await backend.simulateExternalEdit(id: id, htmlBody: html, plainText: plain)
        let store = try await ready(history)
        let page = try await store.readForAgent(id, in: home)
        #expect(ContentSafetyInspector().inspect(page) == .readOnly(.nestedList))
        await #expect(throws: NoteBackendError.noteProtected(id)) {
            try await store.writeForAgent(page, in: home, html: "<div>新</div>", text: "新")
        }
        await #expect(throws: NoteBackendError.noteProtected(id)) {
            try await backend.updateNoteBody(id: id, htmlBody: "<div>新</div>", expectedModifiedAt: page.modifiedAt,
                                             expectedHTMLBody: html, expectedPlainText: plain, in: home)
        }
        #expect(try await backend.fetchNoteContent(id: id) == page)
        if action == "delete" {
            try await store.deleteNote(id: id)
        } else {
            await backend.simulateExternalEdit(id: id, htmlBody: "<div>外部更改</div>")
            _ = try await store.loadNoteContent(id: id, forceReload: true)
        }
        await history.flush()
        let versions = try await history.archive.entries(for: id)
        let snapshot = try #require(versions.first)
        #expect(snapshot.kind == (action == "delete" ? .removed : .external))
        let body = try await history.archive.body(for: snapshot.id)
        #expect(body.restoreHTML == html)
        #expect(body.text == plain)
        #expect(!ContentSafetyInspector().inspectHTML(html + "<img src='x'>").canArchiveBody)
    }

    @Test("A note with unsupported-scheme links stays read-only yet keeps full history backups across delete and reload",
          arguments: ["delete", "reload"])
    func unsupportedLinkBackup(_ action: String) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let html = "<div><a href=\"obsidian://open?vault=Notes&amp;file=Inbox\">打开 Obsidian</a></div>"
        let plain = "打开 Obsidian"
        await backend.simulateExternalEdit(id: id, htmlBody: html, plainText: plain)
        let store = try await ready(history)
        let page = try await store.readForAgent(id, in: home)
        let status = ContentSafetyInspector().inspect(page)
        #expect(status == .readOnly(.unsupportedLinks))
        #expect(!status.isEditable)
        #expect(status.canArchiveBody)
        await #expect(throws: NoteBackendError.noteProtected(id)) {
            try await store.writeForAgent(page, in: home, html: "<div>新</div>", text: "新")
        }
        await #expect(throws: NoteBackendError.noteProtected(id)) {
            try await backend.updateNoteBody(id: id, htmlBody: "<div>新</div>", expectedModifiedAt: page.modifiedAt,
                                             expectedHTMLBody: html, expectedPlainText: plain, in: home)
        }
        #expect(try await backend.fetchNoteContent(id: id) == page)
        if action == "delete" {
            try await store.deleteNote(id: id)
        } else {
            await backend.simulateExternalEdit(id: id, htmlBody: "<div>外部更改</div>")
            _ = try await store.loadNoteContent(id: id, forceReload: true)
        }
        await history.flush()
        let versions = try await history.archive.entries(for: id)
        let snapshot = try #require(versions.first)
        #expect(snapshot.kind == (action == "delete" ? .removed : .external))
        let body = try await history.archive.body(for: snapshot.id)
        #expect(body.restoreHTML == html)
        #expect(body.text == plain)
        #expect(!ContentSafetyInspector().inspectHTML(html + "<img src='x'>").canArchiveBody)
        #expect(ContentSafetyInspector().inspectHTML("<div><a href=\"applenotes://showNote\">备忘录</a></div>") == .editable)
    }

    @Test("Uninterrupted typing has a bounded encoding delay that resets on save")
    func typingDeadline() {
        let box = NoteEditorDebounceBox()
        let start = ContinuousClock.now
        #expect(box.encodeDeadline(now: start) == start + .milliseconds(140))
        box.encodeTask = Task {}
        #expect(box.encodeDeadline(now: start + .milliseconds(1900)) == start + .seconds(2))
        #expect(box.encodeDeadline(now: start + .seconds(3)) == start + .seconds(2))
        box.encodeTask = nil
        #expect(box.encodeDeadline(now: start + .seconds(4)) == start + .milliseconds(4140))
    }

    @Test("Crash checkpoints never start a Notes write, consume marked text, or cross note IDs")
    func localCheckpoint() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let store = try await ready(history)
        let box = NoteEditorDebounceBox()
        let codec = AppleNotesHTMLCodec()
        let text = RichNoteNSTextView(frame: NSRect(x: 0, y: 0, width: 280, height: 220))
        let editor = RichNoteTextViewCoordinator()
        editor.textView = text
        editor.lastAppliedNoteID = id
        box.editor = editor
        box.activeNoteID = id
        box.encodeTask = Task {}
        let now = ContinuousClock.now
        #expect(box.recoveryDeadline(for: id, now: now) == now)
        text.insertText("已输入 > 🚀", replacementRange: text.selectedRange())
        let committed = text.string
        text.setMarkedText("拼", selectedRange: NSRange(location: 1, length: 0), replacementRange: text.selectedRange())
        box.checkpoint(for: id, codec: codec, store: store, now: now)
        #expect(text.hasMarkedText())
        #expect(box.recoveryDeadline(for: id, now: now) == now + .milliseconds(32))
        await history.flush()
        let disk = HistoryArchive(directory: directory)
        let row = try #require(try await disk.entries().first)
        #expect(row.kind == .draft)
        #expect(try await disk.body(for: row.id).text == committed)
        #expect(!store.hasPendingSave(for: id))
        #expect(await backend.recordedUpdateAttempts() == 0)
        text.unmarkText()
        box.revision += 1
        let other = NoteID("mock://other")
        box.checkpoint(for: other, codec: codec, store: store)
        await history.flush()
        #expect(try await disk.entries(for: other).isEmpty)
        let latest = try #require(box.takePendingBody(for: id, codec: codec))
        #expect(latest.text == committed + "拼")
        #expect(box.recoveryDeadline(for: id, now: now) == now)
        #expect(box.encodeTask == nil)
    }

    @Test("A selected draft replaced twice within one run loop retains its uncommitted preimage")
    func immediateReplacement() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let store = try await ready(history)
        let box = NoteEditorDebounceBox()
        let codec = AppleNotesHTMLCodec()
        let text = RichNoteNSTextView(frame: NSRect(x: 0, y: 0, width: 280, height: 220))
        let editor = RichNoteTextViewCoordinator()
        editor.textView = text
        editor.lastAppliedNoteID = id
        text.delegate = editor
        box.editor = editor
        box.activeNoteID = id
        editor.onTextEdited = {
            box.revision += 1
            box.encodeTask = Task {}
        }
        editor.onWillReplaceSelection = { box.checkpoint(for: $0, codec: codec, store: store) }
        text.insertText("不可漏掉的粘贴", replacementRange: text.selectedRange())
        text.selectAll(nil)
        text.insertText("第二份草稿", replacementRange: text.selectedRange())
        box.checkpoint(for: id, codec: codec, store: store)
        await history.flush()
        let disk = HistoryArchive(directory: directory)
        let rows = try await disk.entries()
        let live = try #require(rows.first { $0.kind == .draft })
        let replaced = try #require(rows.first { $0.kind == .local })
        #expect(rows.count == 2)
        #expect(try await disk.body(for: live.id).text == "第二份草稿")
        #expect(try await disk.body(for: replaced.id).text == "不可漏掉的粘贴")
        #expect(await backend.recordedUpdateAttempts() == 0)
    }

    @Test("A multiline plain-text recovery preserves the whole body when dragged and edited")
    func multilineRecovery() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let store = try await ready(history)
        let version = HistoryBody("", "题目\n\nA < B & C\n🍋")
        let copy = try await store.createNote(title: "题目", htmlBody: version.restoreHTML, plainText: version.text)
        #expect(store.plainTextForDrag(id: copy.id) == version.text)
        #expect(try await backend.fetchNoteContent(id: copy.id).htmlBody == "<div>题目</div><div><br></div><div>A &lt; B &amp; C</div><div>🍋</div>")
        store.scheduleSave(noteID: copy.id, htmlBody: newBody.html, optimisticPlainText: newBody.text)
        await store.flushAllSaves()
        let rows = try await history.archive.entries()
        try #require(rows.map(\.kind) == [.synced, .original])
        #expect(try await history.archive.body(for: rows[0].id).exactlyMatches(newBody))
        #expect(try await history.archive.body(for: rows[1].id).text == version.text)
    }

    @Test("The last visible revision survives removal, move and a failed reopen",
          arguments: ["probe", "refresh", "open", "move"])
    func externalLoss(_ route: String) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let store = try await ready(history)
        store.scheduleSave(noteID: id, htmlBody: newBody.html, optimisticPlainText: newBody.text)
        await store.flushAllSaves()
        let synced = try await history.archive.entries()
        try #require(synced.map(\.kind) == [.synced, .original])
        #expect(try await history.archive.body(for: synced[0].id).exactlyMatches(newBody))
        if route == "move" {
            await backend.simulateExternalMove(id: id, to: MockNoteBackend.sampleWorkFolderID)
        } else {
            await backend.simulateExternalDelete(id: id)
        }
        switch route {
        case "probe": await store.checkWorkspaceChangesIfNeeded()
        case "open":
            await #expect(throws: NoteBackendError.self) {
                try await store.loadNoteContent(id: id, forceReload: true)
            }
        default: await store.refreshActiveWorkspace()
        }
        #expect(store.note(for: id) == nil)
        await history.flush()
        let disk = HistoryArchive(directory: directory)
        let entry = try #require(try await disk.entries().first { $0.kind == .external })
        #expect(try await disk.body(for: entry.id).exactlyMatches(newBody))
        #expect(await backend.recordedUpdateAttempts() == 1)
    }

    @Test("Removing a hover-only prefetch or changing workspaces never archives untouched notes")
    func unseenRemoval() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore(), history: history)
        await store.loadFolders()
        await store.switchWorkspace(to: home)
        _ = try await store.loadNoteContent(id: id, prefetch: true)
        await backend.simulateExternalDelete(id: id)
        await store.refreshActiveWorkspace()
        await store.switchWorkspace(to: MockNoteBackend.sampleWorkFolderID)
        await history.flush()
        #expect(try await history.archive.entries().isEmpty)
    }

    @Test("A crash before confirmation retains the latest local edit and the replaced draft")
    func restart() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let store = try await ready(history)
        for i in 1...20 {
            let text = String(repeating: "甲", count: i)
            store.scheduleSave(noteID: id, htmlBody: "<div>\(text)</div>", optimisticPlainText: text)
        }
        store.scheduleSave(noteID: id, htmlBody: newBody.html, optimisticPlainText: newBody.text)
        await history.flush()
        store.cancelAllPendingSaves()
        let disk = HistoryArchive(directory: directory)
        let entries = try await disk.entries()
        try #require(entries.count == 2)
        #expect(entries.map(\.kind) == [.draft, .local])
        #expect(try await disk.body(for: entries[0].id) == newBody)
        #expect(try await disk.body(for: entries[1].id).text == String(repeating: "甲", count: 20))
        #expect(await backend.recordedUpdateAttempts() == 0)
        try await disk.clearSavedVersions()
        #expect(try await disk.entries().map(\.kind) == [.draft])
        try await disk.remove(entry: entries[0].id)
        #expect(try await disk.entries().isEmpty)
    }

    @Test("The previous Apple Notes body survives a write and can be restored without modifying the original")
    func restoreCopy() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let store = try await ready(history)
        let before = try await backend.fetchNoteContent(id: id)
        store.scheduleSave(noteID: id, htmlBody: newBody.html, optimisticPlainText: newBody.text)
        await store.flushAllSaves()
        let entries = try await history.archive.entries()
        try #require(entries.map(\.kind) == [.synced, .original])
        #expect(try await history.archive.body(for: entries[0].id).exactlyMatches(newBody))
        let copy = try await history.archive.body(for: entries[1].id)
        #expect(copy.html == before.htmlBody)
        let result = try await store.createNote(title: before.title, htmlBody: copy.html)
        #expect(result.id != id)
        #expect(try await backend.fetchNoteContent(id: result.id).htmlBody == before.htmlBody)
        #expect(try await backend.fetchNoteContent(id: id).htmlBody == newBody.html)
        try await store.deleteNote(id: id)
        await history.flush()
        let deletion = try #require(try await history.archive.entries().first)
        #expect(deletion.kind == .removed)
        #expect(try await history.archive.body(for: deletion.id).html == newBody.html)
    }

    @Test("Each conflict choice keeps the side that the user replaced", arguments: [false, true])
    func choices(useLocal: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let store = try await ready(history)
        store.scheduleSave(noteID: id, htmlBody: newBody.html, optimisticPlainText: newBody.text)
        await backend.simulateExternalEdit(id: id, htmlBody: "<div>另一台 Mac</div>")
        await store.flushAllSaves()
        let reviewed = try await store.reviewRemoteVersion(for: id)
        if useLocal {
            try await store.resolveUsingLocal(reviewed)
        } else {
            _ = try await store.resolveUsingRemote(reviewed)
        }
        await history.flush()
        let versions = try await history.archive.entries()
        #expect(!versions.contains { $0.kind == .draft })
        let old = try #require(versions.first { $0.kind == .conflict })
        #expect(try await history.archive.body(for: old.id).html == (useLocal ? reviewed.htmlBody : newBody.html))
    }

    @Test("Agent writes are also covered and must recheck authorization after history I/O")
    func agent() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let store = try await ready(history)
        let remote = try await store.readForAgent(id, in: home)
        do {
            _ = try await store.writeForAgent(remote, in: home, html: newBody.html, text: newBody.text) {
                throw CancellationError()
            }
            Issue.record("revoked access")
        } catch is CancellationError {}
        #expect(await backend.recordedUpdateAttempts() == 0)
        _ = try await store.writeForAgent(remote, in: home, html: newBody.html, text: newBody.text)
        let versions = try await history.archive.entries()
        try #require(versions.map(\.kind) == [.agent])
        #expect(try await history.archive.body(for: versions[0].id).html == remote.htmlBody)
    }

    @Test("MCP replacing an unseen external change protects both the page and the Notes revision",
          arguments: ["open", "closed", "format", "fault"])
    func agentAfterExternalEdit(_ mode: String) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let store = try await ready(history)
        store.scheduleSave(noteID: id, htmlBody: newBody.html, optimisticPlainText: newBody.text)
        await store.flushAllSaves()
        let prior = try #require(store.cachedNoteContent(for: id))
        let token = UUID()
        if mode != "closed" { store.registerOpenEditor(noteID: id, token: token) }
        defer { store.unregisterOpenEditor(token: token) }
        let replacement = mode == "format" ? "<div><b>日记📝</b></div><div>A &amp; B</div>" : "<div>外部新版本</div>"
        await backend.simulateExternalEdit(id: id, htmlBody: replacement,
                                          plainText: mode == "format" ? newBody.text : "外部新版本",
                                          modifiedAt: prior.modifiedAt)
        let remote = try await store.readForAgent(id, in: home)
        #expect(store.cachedNoteContent(for: id) == prior)
        if mode == "fault" {
            try injectFault("""
                CREATE TRIGGER rejectOld BEFORE INSERT ON versions WHEN NEW.kind = '外部更新前'
                BEGIN SELECT RAISE(ABORT,'disk full'); END
                """)
            await #expect(throws: HistoryError.self) {
                try await store.writeForAgent(remote, in: home, html: "<div>代理修改</div>", text: "代理修改")
            }
            #expect(await backend.recordedUpdateAttempts() == 1)
            #expect(try await backend.fetchNoteContent(id: id) == remote)
            #expect(store.cachedNoteContent(for: id) == prior)
            try injectFault("DROP TRIGGER rejectOld")
            await history.flush()
        }
        _ = try await store.writeForAgent(remote, in: home, html: "<div>代理修改</div>", text: "代理修改")
        #expect(await backend.recordedUpdateAttempts() == 2)
        let disk = HistoryArchive(directory: directory)
        let rows = try await disk.entries(for: id)
        let local = try #require(rows.first { $0.kind == .external })
        let original = try #require(rows.first { $0.kind == .agent })
        #expect(try await disk.body(for: local.id).exactlyMatches(newBody))
        #expect(try await disk.body(for: original.id).exactlyMatches(HistoryBody(remote.htmlBody, remote.plainText)))
    }

    @Test("Late MCP acknowledgements cannot replace an intervening edit or a reloaded workspace",
          arguments: ["same second", "switch back", "newer", "untouched"])
    func delayedAgentDelivery(_ mode: String) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (waiting, resume) = AsyncStream<Void>.makeStream()
        defer { resume.finish() }
        let delayed = MockNoteBackend(beforeUpdateDelivery: {
            signal.yield()
            for await _ in waiting { break }
        })
        let store = WorkspaceStore(backend: delayed, metadataStore: InMemoryMetadataStore(),
                                   history: NoteHistory(directory: directory))
        await store.loadFolders()
        await store.switchWorkspace(to: home)
        let first = try await store.loadNoteContent(id: id)
        let update = Task {
            defer { signal.finish() }
            return try await store.writeForAgent(first, in: home, html: "<div>代理改写</div>", text: "代理改写")
        }
        for await _ in started { break }
        let saved = try await delayed.fetchNoteContent(id: id)
        if mode == "switch back" {
            await store.switchWorkspace(to: MockNoteBackend.sampleWorkFolderID)
            await store.switchWorkspace(to: home)
        }
        if mode != "untouched" {
            let date = saved.modifiedAt.addingTimeInterval(mode == "newer" ? 10 : 0)
            await delayed.simulateExternalEdit(id: id, htmlBody: newBody.html, plainText: newBody.text, modifiedAt: date)
            _ = try await store.loadNoteContent(id: id, forceReload: true)
        }
        resume.yield()
        let result = try await update.value
        #expect(result.htmlBody == saved.htmlBody)
        let latest = try await delayed.fetchNoteContent(id: id)
        #expect(store.cachedNoteContent(for: id)?.htmlBody == latest.htmlBody)
        #expect(store.note(for: id)?.title == latest.title)
        #expect(await delayed.recordedUpdateAttempts() == 1)
    }

    @Test("Launch cleanup retains and flags previous drafts without creating an unused database")
    func startup() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let one = HistoryArchive(directory: directory)
        #expect(try await !one.prepareForLaunch())
        #expect(!FileManager.default.fileExists(atPath: directory.path))
        try await one.save(newBody, for: id, kind: .original, now: .now.addingTimeInterval(-91 * 86400))
        try await one.save(newBody, for: id, kind: .draft)
        let history = NoteHistory(directory: directory)
        await history.prepareForLaunch()
        #expect(history.hasUnreviewedDrafts)
        #expect(try await history.archive.entries().map(\.kind) == [.draft])
        history.acknowledgeRecoveryList()
        #expect(!history.hasUnreviewedDrafts)
    }

    @Test("A minute of autosaves cannot displace an earlier conflict")
    func autosaveFlood() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory, limits: .init(versions: 3))
        let t = Date(timeIntervalSince1970: 1_800_000_000)
        try await archive.save(HistoryBody("<div><br></div>"), for: id, kind: .original, now: t)
        #expect(try await archive.entries(now: t).isEmpty)
        try await archive.save(newBody, for: id, kind: .conflict, now: t)
        for i in 1...55 {
            try await archive.save(HistoryBody("<div>v\(i)</div>", "v\(i)"), for: id, kind: .original, now: t.addingTimeInterval(Double(i)))
        }
        let list = try await archive.entries(now: t.addingTimeInterval(60))
        #expect(list.map(\.title) == ["v55", "v1", "日记📝"])
    }

    @Test("A late acknowledgement and count, age and byte pruning never remove pending work")
    func retention() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory, limits: .init(versions: 3, days: 1, bytes: 1024))
        try await archive.save(newBody, for: id, kind: .draft)
        try await archive.confirm(HistoryBody("old"), for: id)
        for i in 0..<12 {
            let body = HistoryBody("<div>\(i)</div>")
            try await archive.save(body, for: id, kind: .original)
            try await archive.save(body, for: id, kind: .original)
        }
        #expect(try await archive.entries().count == 4)
        for i in 0..<50 {
            try await archive.save(HistoryBody(UUID().uuidString), for: NoteID(String(i)), kind: .local)
        }
        let trimmed = try await archive.entries()
        #expect(trimmed.count < 50 && trimmed.count > 1)
        let later = try await archive.entries(now: Date().addingTimeInterval(2 * 86400))
        #expect(later.map(\.kind) == [.draft])
    }

    @Test("Storage failure blocks a destructive write and leaves a visible local draft")
    func blockedBackup() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("not a folder".utf8).write(to: directory)
        let history = NoteHistory(directory: directory)
        let store = try await ready(history)
        store.scheduleSave(noteID: id, htmlBody: newBody.html, optimisticPlainText: newBody.text)
        await store.flushAllSaves()
        #expect(await backend.recordedUpdateAttempts() == 0)
        #expect(store.conflictedDrafts[id]?.localHTMLBody == newBody.html)
        #expect(history.failure != nil)
    }

    @Test("A later session cannot coalesce away last session's unconfirmed draft")
    func isolatedDrafts() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let previous = HistoryArchive(directory: directory)
        let first = HistoryBody("<b>Hi</b>", "Hi")
        try await previous.save(first, for: id, kind: .draft)
        let current = HistoryArchive(directory: directory)
        let second = HistoryBody("<div>Hi 2</div>", "Hi 2")
        try await current.save(second, for: id, kind: .draft)
        try await current.confirm(second, for: id)
        try await current.clearSavedVersions()
        let entries = try await current.entries()
        try #require(entries.map(\.kind) == [.draft])
        #expect(try await current.body(for: entries[0].id) == first)
    }

    @Test("Oversize drafts and clock rollback cannot evict the new preimage")
    func limitsAndClock() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let current = HistoryArchive(directory: directory, limits: .init(versions: 1, days: 90, bytes: 1024))
        let large = (0..<100).map { _ in UUID().uuidString }.joined()
        try await current.save(HistoryBody("future"), for: id, kind: .original, now: .now.addingTimeInterval(3600))
        try await current.save(newBody, for: id, kind: .original)
        try await current.save(HistoryBody(large, large), for: id, kind: .draft)
        try await current.save(HistoryBody("cut", "cut"), for: id, kind: .draft)
        let versions = try await current.entries()
        #expect(versions.count == 3)
        let saved = try #require(versions.first { $0.kind == .original })
        #expect(try await current.body(for: saved.id) == newBody)
    }

    @Test("Continuous mid-paragraph insertion coalesces and remote refresh checkpoints edited content")
    func typingAndExternalRefresh() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let store = try await ready(history)
        for i in 1...80 {
            let s = "甲" + String(repeating: "中", count: i) + "乙"
            store.scheduleSave(noteID: id, htmlBody: "<div>\(s)</div>", optimisticPlainText: s)
        }
        await store.flushAllSaves()
        let rows = try await history.archive.entries()
        try #require(rows.map(\.kind) == [.synced, .original])
        let lastEdit = try await backend.fetchNoteContent(id: id)
        #expect(try await history.archive.body(for: rows[0].id).html == lastEdit.htmlBody)
        await backend.simulateExternalEdit(id: id, htmlBody: "<div>changed</div>", modifiedAt: .now.addingTimeInterval(5))
        await store.refreshActiveWorkspace()
        await history.flush()
        let external = try #require(try await history.archive.entries().first { $0.kind == .external })
        #expect(try await history.archive.body(for: external.id).html == lastEdit.htmlBody)
    }

    private func injectFault(_ sql: String) throws {
        var db: OpaquePointer?
        let path = directory.appending(path: "versions.sqlite").path
        try #require(sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        defer { sqlite3_close(db) }
        try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
    }

    @Test("History never invents decimal labels for custom lists", arguments: ["", "甲\n乙", "2. 甲\n1. 乙"])
    func customListPreview(_ plain: String) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        let body = HistoryBody("<ol reversed><li>甲</li><li>乙</li></ol>", plain)
        try await archive.save(body, for: id, kind: .original)
        let row = try #require(try await archive.entries(for: id).first)
        let preview = try await archive.preview(for: row.id)
        let expected = plain.isEmpty ? "甲\n乙" : plain
        #expect(row.title + "\n" + row.snippet == expected)
        #expect(preview.text == expected && preview.display == expected)
        #expect(preview.body.exactlyMatches(body))
        #expect(preview.body.restoreHTML == body.html)
        await archive.close()
    }

    @Test("v7 dash previews update only the labels of intact HTML-only records")
    func dashPreviewIndex() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        let body = HistoryBody("<ul class='Apple&#45;dash-list'><li>甲</li><li>– 乙</li></ul>")
        let other = NoteID("mock://other")
        let bullet = NoteID("mock://bullet")
        try await archive.save(body, for: id, kind: .draft)
        try await archive.save(HistoryBody(body.html.replacing("甲", with: "丙")), for: other, kind: .original)
        try await archive.save(HistoryBody("<ul><li>甲</li><li>– 乙</li></ul>"), for: bullet, kind: .original)
        let damaged = try #require(try await archive.entries(for: other).first)
        await archive.close()

        // The third record really uses bullets. A second, damaged row
        // claims the same fingerprint as the draft. Neither may be changed.
        try injectFault("""
            UPDATE versions SET title='• 甲',snippet='• – 乙';
            UPDATE versions SET fingerprint='h:SZKhHI9wC1ghxCmthqpmKtWsHU3TaoasEwEd7ikNI0Y=' WHERE id=\(damaged.id);
            CREATE TRIGGER only_labels BEFORE UPDATE OF body,fingerprint,kind,owner,stamp ON versions
                BEGIN SELECT RAISE(ABORT,'payload changed'); END;
            CREATE TRIGGER untouched BEFORE UPDATE ON versions WHEN OLD.id>=\(damaged.id)
                BEGIN SELECT RAISE(ABORT,'unrelated row'); END;
            PRAGMA user_version=7;
            """)
        let row = try #require(try await archive.entries(for: id).first)
        #expect(row.kind == .draft && row.title == "– 甲" && row.snippet == "– – 乙")
        #expect(try await archive.body(for: row.id).exactlyMatches(body))
        #expect(try await archive.search("• 甲", for: id).isEmpty)
        #expect(try await archive.entries(for: bullet).first?.title == "• 甲")
        await #expect(throws: HistoryError.self) { try await archive.body(for: damaged.id) }
        await archive.close()
    }

    @Test("Old list indexes are corrected only after checking the original fingerprint", arguments: [3, 4])
    func oldListIndex(_ version: Int) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        let body = HistoryBody("<ol reversed><li>甲</li><li>乙</li></ol>")
        try await archive.save(body, for: id, kind: .draft)
        let original = try #require(try await archive.entries(for: id).first)
        try await archive.save(HistoryBody("<ol reversed><li>改</li></ol>"), for: NoteID("other"), kind: .draft)
        let other = try #require(try await archive.entries(for: NoteID("other")).first)
        await archive.close()
        // Both rows claim the same old hash, but only the first has the correct original bytes.
        try injectFault("""
            UPDATE versions SET title='1. 甲',snippet='2. 乙',
                fingerprint='h:1ZaBvghQ9eOqCbCsdrdueQOg0b5DTELHaxpniV2m7AQ=';
            PRAGMA user_version=\(version);
            """)
        let row = try #require(try await archive.entries(for: id).first)
        #expect(row.id == original.id && row.title == "甲" && row.snippet == "乙")
        #expect(try await archive.search("1. 甲", for: id).isEmpty)
        #expect(try await archive.body(for: row.id).exactlyMatches(body))
        await #expect(throws: HistoryError.self) { try await archive.body(for: other.id) }
        await archive.close()
    }

    @Test("Preview archives retain drafts when CSS or list labels change", arguments: [5, 6])
    func previousListIndex(_ version: Int) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        // Recorded by the v5 writer, including the old CSS whitespace parser.
        let cases = [
            ("<ul><li style='list-style-type:disc'>甲</li><li>乙</li></ul>",
             "h:Zwn3rRGBJA43r53wgo95HepoMsvaziuV7xyA5Re9XTI=", "• 甲\n• 乙"),
            ("<ol start='&#56;' style='/* note */ list-style-type:upper-roman'><li>甲</li><li>乙</li></ol>",
             "h:mGUIahFFfaGAXlFeN18tgqTQn77Oqg/uyicAk53Fnk8=", "甲\n乙"),
            ("<div style='white-space:/**/pre-wrap'>甲\n乙</div>",
             "h:FGM+vGNkzCwPFhfS07yGA5/mtxNkUstkiyMOtaX4M30=", "甲\n乙"),
            ("<ol reversed style='white-space:/**/pre-wrap'><li>甲\n乙</li></ol>",
             "h:8UcXLnqkITF//FUxwGahcSVcbDq1JdWcINjMp3K68dM=", "甲\n乙"),
            ("<div style='white&#45;space:/**/pre-wrap'>甲\n乙</div>",
             "h:y6applAwuLiiWyB4/UuN9MWYDaaEeO88HUjY5jh6XPM=", "甲\n乙")
        ]
        for (i, sample) in cases.enumerated() {
            try await archive.save(HistoryBody(sample.0), for: NoteID("old/\(i)"), kind: .draft)
        }
        await archive.close()
        for (i, sample) in cases.enumerated() {
            try injectFault("UPDATE versions SET fingerprint='\(sample.1)',title='旧标题' WHERE note='old/\(i)'")
        }
        try injectFault("PRAGMA user_version=\(version)")
        for _ in 0..<2 {
            let archive = HistoryArchive(directory: directory)
            try #require(try await archive.prepareForLaunch())
            for (i, sample) in cases.enumerated() {
                let row = try #require(try await archive.entries(for: NoteID("old/\(i)")).first)
                let preview = try await archive.preview(for: row.id)
                #expect(row.kind == .draft && row.title + "\n" + row.snippet == sample.2)
                #expect(preview.body.html == sample.0 && preview.body.text.isEmpty)
                #expect(preview.text == sample.2 && preview.display == sample.2)
            }
            #expect(try await archive.search("乙").count == cases.count)
            await archive.close()
        }
    }

    @Test("An unreadable active draft cannot block the next edit or take another revision's contents")
    func damagedActiveDraft() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        history.stage(newBody, for: id)
        await history.flush()
        let first = try #require(try await history.archive.entries().first)
        try injectFault("UPDATE versions SET body=X''")
        let latest = HistoryBody("", "还在编辑的新内容")
        history.stage(latest, for: id)
        await history.flush()
        let disk = HistoryArchive(directory: directory)
        let rows = try await disk.entries()
        #expect(rows.contains { $0.id == first.id })
        let edit = try #require(rows.first { $0.title == latest.text })
        #expect(try await disk.body(for: edit.id) == latest)
        history.confirm(latest, for: id)
        await history.flush()
        #expect(try await disk.entries().map(\.id) == [first.id])
    }

    @Test("Confirming, extending or removing a draft preserves another session's damaged duplicate",
          arguments: ["confirm", "type", "remove"])
    func damagedPeerDraft(_ action: String) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let previous = HistoryArchive(directory: directory)
        let current = HistoryArchive(directory: directory)
        try await previous.save(newBody, for: id, kind: .draft)
        let old = try #require(try await previous.entries().first)
        try await current.save(newBody, for: id, kind: .draft)
        let latest = try #require(try await current.entries().first)
        try #require(old.id != latest.id)
        try injectFault("UPDATE versions SET body=X'' WHERE id=\(old.id)")
        switch action {
        case "confirm": try await current.confirm(newBody, for: id)
        case "type":
            let next = HistoryBody(newBody.html.replacing("B</div>", with: "BC</div>"), newBody.text + "C")
            try await current.save(next, for: id, kind: .draft)
        default: try await current.remove(entry: latest.id)
        }
        let disk = HistoryArchive(directory: directory)
        #expect(try await disk.prepareForLaunch())
        let matches = try await disk.search("A & B", for: id)
        #expect(matches.contains { $0.id == old.id && $0.kind == .draft })
        #expect(!matches.contains { $0.id == latest.id })
        #expect(try await disk.preview(for: old.id).body.exactlyMatches(newBody))
    }

    @Test("Retention repairs a damaged duplicate before discarding a matching saved version",
          arguments: ["read", "write", "count", "bytes", "typing"])
    func pruneDamagedDraft(_ route: String) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date()
        let bytes = try (JSONEncoder().encode(newBody) as NSData).compressed(using: .lzfse).length
        let limits = HistoryArchive.Limits(versions: 1, days: 1, bytes: bytes + bytes / 2)
        let archive = HistoryArchive(directory: directory, limits: route == "typing" ? .init() : limits)
        let sample = route == "typing" ? HistoryBody("", "草稿") : newBody
        if route == "typing" {
            try await archive.save(HistoryBody("", "草"), for: id, kind: .original, now: now)
        }
        try await archive.save(sample, for: id, kind: .original, now: now)
        try await archive.save(sample, for: id, kind: .draft, now: now)
        try injectFault("UPDATE versions SET body=X'' WHERE kind='未确认草稿'")
        let later = now.addingTimeInterval(172_800)
        switch route {
        case "typing": try await archive.save(HistoryBody("", "草稿箱"), for: id, kind: .original, now: now)
        case "read": _ = try await archive.entries(now: later)
        case "write": try await archive.save(HistoryBody("", "新便签"), for: NoteID("new"), kind: .original, now: later)
        case "count": try await archive.save(HistoryBody("", "新原件"), for: id, kind: .original, now: now)
        default:
            try await archive.save(sample, for: NoteID("other"), kind: .original, now: now)
        }
        let disk = HistoryArchive(directory: directory)
        #expect(try await disk.prepareForLaunch(now: now))
        let draft = try #require(try await disk.entries(now: now, for: id).first { $0.kind == .draft })
        #expect(try await disk.body(for: draft.id).exactlyMatches(sample))
    }

    @Test("A failed repair aborts retention and a later run can still use the only valid copy")
    func interruptedDraftRepair() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        let before = Date.now.addingTimeInterval(-91 * 86400)
        try await archive.save(newBody, for: id, kind: .original, now: before)
        try await archive.save(newBody, for: id, kind: .draft, now: before)
        try injectFault("""
            UPDATE versions SET body=X'' WHERE kind='未确认草稿';
            CREATE TRIGGER failRepair BEFORE UPDATE OF body ON versions
            BEGIN SELECT RAISE(ABORT,'full'); END
            """)
        await #expect(throws: HistoryError.self) { try await archive.entries() }
        #expect(try await archive.hasSavedVersions())
        try injectFault("DROP TRIGGER failRepair")
        let disk = HistoryArchive(directory: directory)
        #expect(try await disk.prepareForLaunch())
        #expect(try await !disk.hasSavedVersions())
        let draft = try #require(try await disk.entries().first)
        #expect(try await disk.body(for: draft.id).exactlyMatches(newBody))
    }

    @Test("Recovery repairs a mismatched but decodable draft from its own verified copy")
    func swappedDraft() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        try await archive.save(newBody, for: id, kind: .original)
        try await archive.save(newBody, for: id, kind: .draft)
        try await archive.save(HistoryBody("", "其他便签的正文"), for: NoteID("other"), kind: .external)
        try injectFault("UPDATE versions SET body=(SELECT body FROM versions WHERE note='other') WHERE kind='未确认草稿'")
        let disk = HistoryArchive(directory: directory)
        #expect(try await disk.prepareForLaunch())
        let row = try #require(try await disk.entries(for: id).first)
        #expect(try await disk.body(for: row.id).exactlyMatches(newBody))
    }

    @Test("A previous build's formatted quote remains readable without trusting a different payload")
    func previousFormattedQuote() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        try await archive.save(newBody, for: id, kind: .local)
        let row = try #require(try await archive.entries().first)
        let old = HistoryBody("<blockquote><div></div></blockquote>")
        let data = try (JSONEncoder().encode(old) as NSData).compressed(using: .lzfse) as Data
        let hex = data.map { String(format: "%02x", $0) }.joined()
        // The v1 formatter originally included the complete markup in this key.
        try injectFault("""
            UPDATE versions SET body=X'\(hex)',fingerprint='h:4xpOdhJyrPXya16vOEBUXz1ubqn836h36mqjrZ4D4R4=',
                title='',snippet='' WHERE id=\(row.id)
            """)
        #expect(try await archive.body(for: row.id).exactlyMatches(old))
        #expect(!HistoryContent(old).verifies("h:+y+LnYTzKvKACGtMQPEIGqPjfevxBdaitXsJQjbKLag=", for: old))
    }

    @Test("A readable blob from another note cannot be previewed or used to confirm a draft")
    func mismatchedWithoutFallback() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        let unrelated = HistoryBody("<div>另外一张</div>", "另外一张")
        try await archive.save(newBody, for: id, kind: .draft)
        try await archive.save(unrelated, for: NoteID("other"), kind: .external)
        try injectFault("UPDATE versions SET body=(SELECT body FROM versions WHERE note='other') WHERE kind='未确认草稿'")
        let disk = HistoryArchive(directory: directory)
        #expect(try await disk.prepareForLaunch())
        let row = try #require(try await disk.entries(for: id).first)
        await #expect(throws: HistoryError.self) { try await disk.preview(for: row.id) }
        #expect(try await disk.search(unrelated.text, for: id).isEmpty)
        await #expect(throws: HistoryError.self) { try await archive.confirm(unrelated, for: id) }
        await #expect(throws: HistoryError.self) { try await archive.retireDraft(for: id, as: .removed) }
        let edited = HistoryBody("", "续写")
        try await archive.save(edited, for: id, kind: .draft)
        let rows = try await disk.entries(for: id)
        #expect(rows.map(\.kind) == [.draft, .draft])
        let newest = try #require(rows.first)
        #expect(try await disk.body(for: newest.id).exactlyMatches(edited))
        await #expect(throws: HistoryError.self) { try await disk.body(for: row.id) }
    }

    @Test("A failed confirmation or retirement retries only after the draft is durable", arguments: [true, false], [true, false])
    func retryCompletion(retire: Bool, failInitialSave: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        _ = try await history.archive.entries()
        if !failInitialSave {
            history.stage(newBody, for: id)
            await history.flush()
        }
        try injectFault("""
            CREATE TRIGGER failDelete BEFORE DELETE ON versions BEGIN SELECT RAISE(ABORT,'full'); END;
            CREATE TRIGGER failInsert BEFORE INSERT ON versions BEGIN SELECT RAISE(ABORT,'full'); END;
            """)
        if failInitialSave { history.stage(newBody, for: id) }
        if retire { history.retire(id, as: .removed) } else { history.confirm(newBody, for: id) }
        await history.flush()
        #expect(history.failure != nil)
        try injectFault("DROP TRIGGER failDelete; DROP TRIGGER failInsert")
        await history.flush()
        await history.flush()
        #expect(history.failure == nil)
        let disk = HistoryArchive(directory: directory)
        #expect(try await !disk.prepareForLaunch())
        let rows = try await disk.entries()
        #expect(rows.map(\.kind) == (retire ? [.removed] : []))
        if let row = rows.first { #expect(try await disk.body(for: row.id).exactlyMatches(newBody)) }
    }

    @Test("Retrying a completion cannot retire newer input or another session", arguments: [true, false])
    func outdatedCompletion(retire: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let previous = HistoryArchive(directory: directory)
        let old = HistoryBody("", "上次未确认")
        try await previous.save(old, for: id, kind: .draft)
        let history = NoteHistory(directory: directory)
        history.stage(newBody, for: id)
        await history.flush()
        try injectFault("CREATE TRIGGER failDelete BEFORE DELETE ON versions BEGIN SELECT RAISE(ABORT,'full'); END")
        if retire { history.retire(id, as: .removed) } else { history.confirm(newBody, for: id) }
        await history.flush()
        #expect(history.failure != nil)
        let latest = retire ? HistoryBody("", "新的未确认草稿") : newBody
        history.stage(latest, for: id)
        await history.flush()
        try injectFault("DROP TRIGGER failDelete")
        await history.flush()
        let disk = HistoryArchive(directory: directory)
        #expect(try await disk.prepareForLaunch())
        let rows = try await disk.entries(for: id).filter { $0.kind == .draft }
        #expect(rows.map(\.title) == [HistoryContent(latest).preview.title, old.text])
    }

    @Test("A failed preflight is surfaced once and never replayed as a completed action")
    func cancelledPreflight() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        _ = try await history.archive.entries()
        try injectFault("CREATE TRIGGER failInsert BEFORE INSERT ON versions BEGIN SELECT RAISE(ABORT,'full'); END")
        await #expect(throws: HistoryError.self) {
            try await history.protect(newBody, for: id, kind: .removed)
        }
        try injectFault("DROP TRIGGER failInsert")
        await history.flush()
        #expect(history.failure == nil)
        #expect(try await history.archive.entries().isEmpty)
    }

    @Test("Further typing during a failed draft promotion still moves the temporary checkpoints")
    func failedPromotion() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let temporary = NoteID("stickynote-draft://temp")
        history.stage(HistoryBody("", "旧稿"), for: temporary)
        await history.flush()
        try injectFault("CREATE TRIGGER fullDisk BEFORE INSERT ON versions BEGIN SELECT RAISE(ABORT,'full'); END")
        history.stage(HistoryBody("", "新内容"), for: id, replacingDraft: temporary)
        history.stage(HistoryBody("", "新内容仍在编辑"), for: id)
        await history.flush()
        #expect(history.failure != nil)
        try injectFault("DROP TRIGGER fullDisk")
        await history.flush()
        #expect(history.failure == nil)
        let rows = try await history.archive.entries()
        #expect(rows.map(\.note) == [id.rawValue, id.rawValue])
        #expect(rows.map(\.kind) == [.draft, .local])
        #expect(rows.map(\.title) == ["新内容仍在编辑", "旧稿"])
    }

    @Test("An unwritable external checkpoint cannot keep a newer draft in memory only, or vice versa",
          arguments: [false, true])
    func independentDraftAndExternalRecovery(failDraft: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        _ = try await history.archive.entries()
        let old = HistoryBody("", "已被替换的原文")
        let kind = failDraft ? HistoryEntry.Kind.draft : .external
        try injectFault("""
            CREATE TRIGGER failOne BEFORE INSERT ON versions WHEN NEW.kind='\(kind.rawValue)'
            BEGIN SELECT RAISE(ABORT,'full'); END
            """)
        if failDraft {
            history.stage(newBody, for: id)
            history.stage(old, for: id, kind: .external)
        } else {
            history.stage(old, for: id, kind: .external)
            history.stage(newBody, for: id)
        }
        await history.flush()
        #expect(history.failure != nil)
        let disk = HistoryArchive(directory: directory)
        let saved = try await disk.entries()
        #expect(saved.map(\.kind) == [failDraft ? .external : .draft])
        if let row = saved.first {
            #expect(try await disk.body(for: row.id) == (failDraft ? old : newBody))
        }
        await #expect(throws: HistoryError.self) {
            try await history.protect(old, for: id, kind: .original)
        }
        try injectFault("DROP TRIGGER failOne")
        await history.flush()
        #expect(history.failure == nil)
        #expect(try await disk.entries().map(\.kind) == [.draft, .external])
    }

    @Test("A workspace cannot leave a conflicting draft in memory when local storage fails",
          arguments: [false, true])
    func switchWithUnsavedDraft(whileLoading: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let target = MockNoteBackend.sampleWorkFolderID
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (waiting, resume) = AsyncStream<Void>.makeStream()
        defer { signal.finish(); resume.finish() }
        let delayed = MockNoteBackend(beforeSummaryDelivery: { folder in
            if whileLoading && folder == target {
                signal.yield()
                for await _ in waiting { break }
            }
        })
        let store = WorkspaceStore(backend: delayed, metadataStore: InMemoryMetadataStore(),
                                   debounceDuration: .seconds(90), history: history)
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let original = try await store.loadNoteContent(id: id)
        let prior = HistoryBody("<div>早先的草稿</div>", "早先的草稿")
        _ = try await history.archive.entries()
        var turns = 0
        store.onWillSwitchWorkspace = { turns += 1 }
        if whileLoading {
            await delayed.failNextUpdate(with: .scriptExecutionFailed("offline"))
            store.scheduleSave(noteID: id, htmlBody: prior.html, optimisticPlainText: prior.text)
            await store.flushAllSaves()
            try #require(store.conflictedDrafts[id]?.localPlainText == prior.text)
        }
        try injectFault("""
            CREATE TRIGGER blockDraft BEFORE INSERT ON versions WHEN NEW.kind = '\(HistoryEntry.Kind.draft.rawValue)'
            BEGIN SELECT RAISE(ABORT, 'disk full'); END
            """)
        if whileLoading {
            let change = Task { await store.switchWorkspace(to: target) }
            for await _ in started { break }
            store.scheduleSave(noteID: id, htmlBody: newBody.html, optimisticPlainText: newBody.text)
            resume.finish()
            await change.value
        } else {
            store.scheduleSave(noteID: id, htmlBody: newBody.html, optimisticPlainText: newBody.text)
            await store.switchWorkspace(to: target)
        }
        #expect(store.activeFolderID == home && turns == 0)
        #expect(store.note(for: id) != nil && store.lastErrorMessage != nil)
        #expect(store.conflictedDrafts[id]?.localPlainText == newBody.text)
        #expect(!store.isLoadingNotes && !store.isSwitchingWorkspace)
        #expect(try await delayed.fetchNoteContent(id: id) == original)
        #expect(await delayed.recordedUpdateAttempts() == (whileLoading ? 1 : 0))
        await history.flush()
        try injectFault("DROP TRIGGER blockDraft")
        await store.switchWorkspace(to: target)
        #expect(store.activeFolderID == target && turns == 1)
        #expect(try await delayed.fetchNoteContent(id: id) == original)
        #expect(await delayed.recordedUpdateAttempts() == (whileLoading ? 1 : 0))
        let reopened = HistoryArchive(directory: directory)
        let rows = try await reopened.entries(for: id)
        let saved = try #require(rows.first { $0.kind == .draft })
        #expect(try await reopened.body(for: saved.id).exactlyMatches(newBody))
        await store.switchWorkspace(to: home)
        #expect(store.conflictedDrafts[id]?.localPlainText == newBody.text)
    }

    @Test("Failed draft persistence prevents replacing the remote original and retries after storage recovers")
    func selectiveWriteFailure() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let store = try await ready(history)
        let remote = try await backend.fetchNoteContent(id: id)
        _ = try await history.archive.entries()
        try injectFault("""
            CREATE TRIGGER failDraft BEFORE INSERT ON versions WHEN NEW.kind = '未确认草稿'
            BEGIN SELECT RAISE(ABORT, 'temporary write failure'); END;
            """)
        store.scheduleSave(noteID: id, htmlBody: newBody.html, optimisticPlainText: newBody.text)
        await store.flushAllSaves()
        #expect(history.failure != nil)
        #expect(await backend.recordedUpdateAttempts() == 0)
        #expect(try await backend.fetchNoteContent(id: id).htmlBody == remote.htmlBody)
        #expect(store.conflictedDrafts[id]?.localHTMLBody == newBody.html)
        try injectFault("DROP TRIGGER failDraft")
        await history.flush()
        #expect(history.failure == nil)
        let reopened = HistoryArchive(directory: directory)
        #expect(try await reopened.prepareForLaunch())
        let copy = try #require(try await reopened.entries().first { $0.kind == .draft })
        #expect(try await reopened.body(for: copy.id).exactlyMatches(newBody))
    }

    @Test("A failed snapshot is retried before the next replacement, not after it")
    func transientStorageFailure() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        _ = try await history.archive.entries()
        try injectFault("CREATE TRIGGER fullDisk BEFORE INSERT ON versions BEGIN SELECT RAISE(ABORT,'full'); END")
        history.stage(newBody, for: id)
        await history.flush()
        #expect(history.failure != nil)
        try injectFault("DROP TRIGGER fullDisk")
        let replacement = HistoryBody("<div>另一种想法</div>", "另一种想法")
        history.stage(replacement, for: id)
        await history.flush()
        #expect(history.failure == nil)
        let disk = HistoryArchive(directory: directory)
        let rows = try await disk.entries()
        try #require(rows.map(\.kind) == [.draft, .local])
        #expect(try await disk.body(for: rows[0].id).exactlyMatches(replacement))
        #expect(try await disk.body(for: rows[1].id).exactlyMatches(newBody))
    }

    @Test("Retrying a draft replacement preserves the previous entire Chinese character")
    func retryUnicodeReplacement() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        _ = try await history.archive.entries()
        try injectFault("CREATE TRIGGER fullDisk BEFORE INSERT ON versions BEGIN SELECT RAISE(ABORT,'full'); END")
        let old = HistoryBody("<div>预算七元</div>", "预算七元")
        let new = HistoryBody("<div>预算三千元</div>", "预算三千元")
        history.stage(old, for: id)
        history.stage(new, for: id)
        await history.flush()
        #expect(history.failure != nil)
        try injectFault("DROP TRIGGER fullDisk")
        await history.flush()
        #expect(history.failure == nil)
        let disk = HistoryArchive(directory: directory)
        let rows = try await disk.entries(for: id)
        try #require(rows.map(\.kind) == [.draft, .local])
        #expect(try await disk.body(for: rows[0].id).exactlyMatches(new))
        #expect(try await disk.body(for: rows[1].id).exactlyMatches(old))
    }

    @Test("History cleanup checks the archive independently of paging and duplicate suppression")
    func cleanupEligibility() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        for i in 0..<41 {
            try await archive.save(newBody, for: NoteID("draft/\(i)"), kind: .draft)
        }
        #expect(try await archive.groups(matching: "", limit: 41).count == 41)
        #expect(try await !archive.hasSavedVersions())
        try await archive.save(newBody, for: NoteID("draft/0"), kind: .original)
        #expect(try await archive.hasSavedVersions())
        let entries = try await archive.entries()
        #expect(entries.count == 41 && entries.allSatisfy { $0.kind == .draft })
        try await archive.clearSavedVersions()
        #expect(try await !archive.hasSavedVersions())
        #expect(try await archive.entries().map(\.id) == entries.map(\.id))
    }

    @Test("Clearing history repairs a damaged current-session draft before removing its only backup")
    func damagedCurrentDraft() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        try await archive.save(newBody, for: id, kind: .original)
        try await archive.save(newBody, for: id, kind: .draft)
        try injectFault("UPDATE versions SET body = X'' WHERE kind = '未确认草稿'")
        try await archive.clearSavedVersions()
        let rows = try await archive.entries()
        try #require(rows.map(\.kind) == [.draft])
        #expect(try await archive.body(for: rows[0].id).exactlyMatches(newBody))
    }

    @Test("An unreadable draft can recover its hidden equivalent before clearing saved history")
    func damagedDuplicate() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        try await archive.save(newBody, for: id, kind: .original)
        try await archive.save(newBody, for: id, kind: .draft)
        try injectFault("UPDATE versions SET body = X'' WHERE kind = '未确认草稿'")
        let disk = HistoryArchive(directory: directory)
        #expect(try await disk.prepareForLaunch())
        let rows = try await disk.entries()
        try #require(rows.map(\.kind) == [.draft])
        #expect(try await disk.search("A & B").count == 1)
        #expect(try await disk.preview(for: rows[0].id).body.exactlyMatches(newBody))
        try await disk.clearSavedVersions()
        #expect(try await disk.body(for: rows[0].id).exactlyMatches(newBody))
    }

    @Test("Clearing a buffer during storage failure does not discard its last non-empty text")
    func clearWhileStorageUnavailable() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        _ = try await history.archive.entries()
        try injectFault("CREATE TRIGGER fullDisk BEFORE INSERT ON versions BEGIN SELECT RAISE(ABORT,'full'); END")
        for offset in 1...12 {
            let text = String(repeating: "甲", count: offset)
            history.stage(HistoryBody("<div>\(text)</div>", text), for: id)
        }
        history.stage(newBody, for: id)
        history.stage(HistoryBody("<div><br></div>"), for: id)
        await history.flush()
        #expect(history.failure != nil)
        try injectFault("DROP TRIGGER fullDisk")
        await history.flush()
        let rows = try await history.archive.entries()
        #expect(history.failure == nil)
        #expect(rows.allSatisfy { $0.kind == .local })
        let copy = try #require(rows.first)
        #expect(try await history.archive.body(for: copy.id).exactlyMatches(newBody))
    }

    @Test("A damaged draft cannot borrow data from another note or a mismatched checkpoint")
    func degradedRecoveryIsolation() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        try await archive.save(newBody, for: id, kind: .original)
        try await archive.save(newBody, for: id, kind: .draft)
        try await archive.save(newBody, for: NoteID("mock://other"), kind: .original)
        try await archive.save(HistoryBody("错误的版本"), for: id, kind: .external)
        try injectFault("""
            UPDATE versions SET body=X'' WHERE kind='未确认草稿';
            UPDATE versions SET body=(SELECT body FROM versions WHERE kind='外部更新前')
            WHERE note='mock://note/1' AND kind='写入前原文'
            """)
        let disk = HistoryArchive(directory: directory)
        #expect(try await disk.prepareForLaunch())
        let row = try #require(try await disk.entries().first { $0.kind == .draft })
        await #expect(throws: HistoryError.self) { try await disk.body(for: row.id) }
        #expect(try await disk.groups(matching: "A & B").map(\.id) == ["mock://other"])
    }

    @Test("Loss of the active folder keeps the editor mounted until the last local version reaches disk",
          arguments: [false, true], [false, true])
    func folderLostDuringHistoryWrite(conflict: Bool, agent: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let store = try await ready(history)
        store.hasAgentAccess = { agent }
        let original = try await store.loadNoteContent(id: id)
        if conflict {
            await backend.failNextUpdate(with: .scriptExecutionFailed("offline"))
            store.scheduleSave(noteID: id, htmlBody: "<div>较早版本</div>", optimisticPlainText: "较早版本")
            await store.flushAllSaves()
            try #require(store.conflictedDrafts[id] != nil)
        }
        _ = try await history.archive.entries()
        let kind: HistoryEntry.Kind = conflict ? .draft : .external
        try injectFault("""
            CREATE TRIGGER failLocal BEFORE INSERT ON versions WHEN NEW.kind = '\(kind.rawValue)'
            BEGIN SELECT RAISE(ABORT, 'disk full'); END
            """)
        if conflict { store.scheduleSave(noteID: id, htmlBody: newBody.html, optimisticPlainText: newBody.text) }
        await backend.simulateExternalDeleteFolder(id: home)
        #expect(!(await store.reloadWorkspace()))
        #expect(store.activeFolderID == home && store.activeFolder == nil && store.note(for: id) != nil)
        #expect(!store.canCreateNote && !store.agentMayAccess(id, in: home))
        #expect(store.lastErrorMessage != nil)
        if conflict {
            #expect(store.conflictedDrafts[id]?.localPlainText == newBody.text)
        } else {
            #expect(store.cachedNoteContent(for: id) == original)
        }
        await history.flush()
        try #require(history.failure != nil)
        await store.switchWorkspace(to: MockNoteBackend.sampleWorkFolderID)
        #expect(store.activeFolderID == home && store.note(for: id) != nil)
        #expect(!store.canCreateNote && !store.agentMayAccess(id, in: home))
        try injectFault("DROP TRIGGER failLocal")
        await store.reloadWorkspace()
        let disk = HistoryArchive(directory: directory)
        let saved = try #require(try await disk.entries(for: id).first(where: { $0.kind == kind }))
        let expected = conflict ? newBody : HistoryBody(original.htmlBody, original.plainText)
        #expect(try await disk.body(for: saved.id).exactlyMatches(expected))
        #expect(history.failure == nil)
        if conflict && !agent {
            // An orphaned local draft remains available for explicit recovery.
            #expect(store.activeFolderID != home && store.note(for: id) != nil)
            #expect(store.conflictedDrafts[id]?.sourceFolderID == home)
            #expect(store.conflictedDrafts[id]?.isDeletedRemotely == true)
            #expect(store.conflictedDrafts[id]?.localPlainText == newBody.text)
        } else {
            #expect(store.note(for: id) == nil)
        }
        #expect(await backend.recordedUpdateAttempts() == (conflict ? 1 : 0))
    }

    @Test("Unrelated external checkpoints cannot block a switch between available workspaces")
    func externalFailureDuringOrdinarySwitch() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let store = try await ready(history)
        _ = try await history.archive.entries()
        try injectFault("""
            CREATE TRIGGER failLocal BEFORE INSERT ON versions WHEN NEW.kind = '外部更新前'
            BEGIN SELECT RAISE(ABORT, 'disk full'); END
            """)
        history.stage(newBody, for: id, kind: .external)
        await history.flush()
        try #require(history.failure != nil)
        await store.switchWorkspace(to: MockNoteBackend.sampleWorkFolderID)
        #expect(store.activeFolderID == MockNoteBackend.sampleWorkFolderID)
        #expect(history.failure != nil)
        try injectFault("DROP TRIGGER failLocal")
        await history.flush()
        #expect(history.failure == nil)
    }

    @Test("A displayed version is durable before an external refresh or a new read can release the page",
          arguments: ["probe", "refresh", "missing", "edit", "format", "read"])
    func durableExternalPreimage(_ action: String) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let store = try await ready(history)
        store.scheduleSave(noteID: id, htmlBody: newBody.html, optimisticPlainText: newBody.text)
        await store.flushAllSaves()
        let original = try #require(store.cachedNoteContent(for: id))
        let token = UUID()
        if action == "format" { store.registerOpenEditor(noteID: id, token: token) }
        defer { store.unregisterOpenEditor(token: token) }
        switch action {
        case "probe", "refresh", "missing":
            await backend.simulateExternalDelete(id: id)
            if action == "probe" { await store.checkWorkspaceChangesIfNeeded() }
            if action == "refresh" { await store.refreshActiveWorkspace() }
            if action == "missing" { _ = try? await store.loadNoteContent(id: id) }
            #expect(store.note(for: id) == nil)
        default:
            let replacement = action == "format" ? "<div><i>日记📝</i></div><div>A &amp; B</div>" : "<div>改写</div>"
            await backend.simulateExternalEdit(id: id, htmlBody: replacement,
                                                modifiedAt: original.modifiedAt.addingTimeInterval(20))
            if action == "edit" { await store.checkWorkspaceChangesIfNeeded() }
            else {
                let fresh = try await store.loadNoteContent(id: id, forceReload: true)
                if action == "format" { #expect(store.acceptLoadedContent(fresh)) }
                #expect(fresh.htmlBody == replacement)
            }
        }
        // A separate connection must find the exact preimage without waiting
        // on the original writer, even for formatting-only replacements.
        #expect(!history.hasUnsavedExternalVersions { $0 == id })
        let disk = HistoryArchive(directory: directory)
        let row = try #require(try await disk.entries(for: id).first { $0.kind == .external })
        #expect(try await disk.body(for: row.id).exactlyMatches(newBody))
        #expect(await backend.recordedUpdateAttempts() == 1)
    }

    @Test("A late delivery cannot install a new editor page until the displayed version is safe")
    func gateLateEditorDelivery() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let store = try await ready(history)
        let displayed = try #require(store.cachedNoteContent(for: id))
        await backend.simulateExternalEdit(id: id, htmlBody: newBody.html)
        let delivery = try await backend.fetchNoteContent(id: id)
        #expect(!store.acceptLoadedContent(delivery))
        #expect(store.cachedNoteContent(for: id) == displayed)
        await history.flush()
        #expect(store.acceptLoadedContent(delivery))
        #expect(store.cachedNoteContent(for: id) == delivery)
        let row = try #require(try await history.archive.entries(for: id).first { $0.kind == .external })
        #expect(try await history.archive.body(for: row.id).html == displayed.htmlBody)
        #expect(await backend.recordedUpdateAttempts() == 0)
    }

    @Test("A failing external backup keeps just the affected page and retries it before switching",
          arguments: ["delete", "update", "read"])
    func failedExternalBackup(_ action: String) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let store = try await ready(history)
        let old = try #require(store.cachedNoteContent(for: id))
        let other = NoteID("mock://note/2")
        let second = try await store.loadNoteContent(id: other)
        _ = try await history.archive.entries()
        try injectFault("""
            CREATE TRIGGER blockOne BEFORE INSERT ON versions
            WHEN NEW.kind = '外部更新前' AND NEW.note = 'mock://note/1'
            BEGIN SELECT RAISE(ABORT,'disk full'); END
            """)
        await backend.simulateExternalDelete(id: other)
        if action == "delete" { await backend.simulateExternalDelete(id: id) }
        else { await backend.simulateExternalEdit(id: id, htmlBody: newBody.html) }
        if action == "read" {
            await #expect(throws: HistoryError.self) { try await store.loadNoteContent(id: id, forceReload: true) }
        }
        await store.checkWorkspaceChangesIfNeeded()
        #expect(store.cachedNoteContent(for: id) == old && store.note(for: id) != nil)
        #expect(store.note(for: other) == nil && store.lastErrorMessage != nil)
        #expect(!store.agentMayAccess(id, in: home))
        #expect(store.agentMayAccess(NoteID("mock://note/3"), in: home))
        let backup = try #require(try await history.archive.entries(for: other).first)
        #expect(try await history.archive.body(for: backup.id).html == second.htmlBody)
        await store.switchWorkspace(to: MockNoteBackend.sampleWorkFolderID)
        #expect(store.activeFolderID == home && store.cachedNoteContent(for: id) == old)
        try injectFault("DROP TRIGGER blockOne")
        await store.switchWorkspace(to: MockNoteBackend.sampleWorkFolderID)
        #expect(store.activeFolderID == MockNoteBackend.sampleWorkFolderID)
        let row = try #require(try await history.archive.entries(for: id).first)
        #expect(try await history.archive.body(for: row.id).html == old.htmlBody)
        #expect(history.failure == nil)
        #expect(await backend.recordedUpdateAttempts() == 0)
    }

    @Test("Input or a revoked grant during an external backup invalidates a pending read or removal",
          arguments: ["edit", "marked", "revoke", "delete", "refresh"])
    func externalReentry(_ action: String) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let store = try await ready(history)
        let old = try #require(store.cachedNoteContent(for: id))
        _ = try await history.archive.entries()
        if action == "delete" { await backend.simulateExternalDelete(id: id) }
        else { await backend.simulateExternalEdit(id: id, htmlBody: "<div>远端</div>") }
        var db: OpaquePointer?
        let path = directory.appending(path: "versions.sqlite").path
        try #require(sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        defer { sqlite3_close(db) }
        try #require(sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK)
        let read = Task<NoteContent?, Never> {
            if action == "delete" { await store.checkWorkspaceChangesIfNeeded(); return nil }
            if action == "refresh" { await store.refreshActiveWorkspace(); return nil }
            return try? await store.loadNoteContent(id: id, forceReload: true)
        }
        let end = ContinuousClock.now + .seconds(1)
        while !history.hasUnsavedExternalVersions(where: { $0 == id }), ContinuousClock.now < end {
            await Task.yield()
        }
        try #require(history.hasUnsavedExternalVersions { $0 == id })
        let token = UUID()
        defer { store.unregisterPendingEditCommitter(token: token) }
        switch action {
        case "revoke":
            await backend.setPermissionState(.denied)
            await store.refreshPermission()
        case "marked":
            store.registerPendingEditCommitter(for: id, token: token, isDirty: { true }, commit: {})
        default:
            store.scheduleSave(noteID: id, htmlBody: newBody.html, optimisticPlainText: newBody.text)
        }
        // This connection only holds the writer reservation. A COMMIT can
        // race the archive's readers for an exclusive lock despite no writes.
        let release = sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
        try #require(release == SQLITE_OK)
        #expect(await read.value == nil)
        let expected = action == "revoke" || action == "marked" ? old.htmlBody : newBody.html
        #expect(store.note(for: id) != nil && store.cachedNoteContent(for: id)?.htmlBody == expected)
        #expect(await backend.recordedUpdateAttempts() == 0)
        store.cancelAllPendingSaves()
        await history.flush()
        await history.archive.close()
    }

    @Test("An unreadable active draft cannot wedge later acknowledgements and cleanup", arguments: [true, false])
    func damagedAcknowledgement(confirm: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        history.stage(newBody, for: id)
        await history.flush()
        try injectFault("UPDATE versions SET body=X'1234'")
        if confirm { history.confirm(newBody, for: id, savedHTML: newBody.html) }
        else { history.retire(id, as: .removed) }
        await history.flush()
        #expect(history.failure == nil)
        try await history.protect(HistoryBody("next"), for: id, kind: .removed)
        try await history.clearSavedVersions()
        let remaining = try await history.archive.entries(for: id)
        #expect(remaining.map(\.kind) == [.draft])
        history.stage(HistoryBody("new edit"), for: id)
        await history.flush()
        #expect(history.failure == nil)
        let latest = try #require(try await history.archive.entries(for: id).first)
        #expect(try await history.archive.body(for: latest.id).html == "new edit")
    }

    @Test("Large preimages remain recoverable without evicting ordinary versions or retrying forever")
    func oversizedPreimage() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory, limits: .init(bytes: 1024))
        try await archive.save(newBody, for: id, kind: .original)
        let large = HistoryBody((0..<200).map { _ in UUID().uuidString }.joined())
        try await archive.save(large, for: id, kind: .external)
        let replacement = HistoryBody(large.html + "new")
        try await archive.save(replacement, for: id, kind: .removed)
        let rows = try await archive.entries(for: id)
        try #require(rows.map(\.kind) == [.removed, .original])
        #expect(try await archive.body(for: rows[0].id) == replacement)
        #expect(try await archive.body(for: rows[1].id) == newBody)
        try await archive.clearSavedVersions()
        #expect(try await archive.entries().isEmpty)
    }

    @Test("Clearing checkpoints releases pages without deleting unsaved drafts")
    func incrementalReclamation() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        try await archive.save(newBody, for: id, kind: .draft)
        let large = HistoryBody((0..<6000).map { _ in UUID().uuidString }.joined())
        try await archive.save(large, for: id, kind: .original)
        let url = directory.appending(path: "versions.sqlite")
        func fileSize() throws -> Int {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            return try #require(attributes[.size] as? NSNumber).intValue
        }
        let before = try fileSize()
        try await archive.clearSavedVersions()
        let after = try fileSize()
        #expect(after < before)
        let row = try #require(try await archive.entries(for: id).first)
        #expect(try await archive.body(for: row.id) == newBody)
    }
}
