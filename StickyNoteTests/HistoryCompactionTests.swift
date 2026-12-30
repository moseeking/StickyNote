import Foundation
import SQLite3
import Testing
@testable import StickyNote

@MainActor
@Suite("History compaction and recovery")
struct HistoryCompactionTests {
    private let directory = FileManager.default.temporaryDirectory.appending(path: "Compaction-" + UUID().uuidString)
    private let id = NoteID("mock://history/one")

    @Test("History compares exact bytes, including embedded NULs and equivalent Unicode spellings")
    func exactHistoryBytes() {
        let variants = ["", "a\0b", "a\0c", "é", "e\u{301}", "👩‍💻", "👨‍💻"]
        for a in variants {
            for b in variants {
                let same = a.utf8.elementsEqual(b.utf8)
                #expect(HistoryBody(a, "").exactlyMatches(HistoryBody(b, "")) == same)
                #expect(HistoryBody("", a).exactlyMatches(HistoryBody("", b)) == same)
            }
        }
    }

    @Test("Acknowledging a save keeps the original indentation and trailing spaces",
          arguments: ["    if ready:", "\tif ready:", "if ready:  ", "if  ready:", "\u{3000}if ready:"])
    func meaningfulSpacing(_ text: String) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        let original = HistoryBody("<div>\(text)</div>", text)
        let current = HistoryBody("<div>if ready:</div>", "if ready:")
        try await archive.save(current, for: id, kind: .draft)
        try await archive.save(original, for: id, kind: .original)
        try await archive.confirm(current, for: id, savedHTML: current.html)
        let reopened = HistoryArchive(directory: directory)
        let versions = try await reopened.entries(for: id)
        try #require(versions.map(\.kind) == [.synced, .original])
        #expect(try await reopened.body(for: versions[0].id).exactlyMatches(current))
        #expect(try await reopened.body(for: versions[1].id).exactlyMatches(original))
    }

    @Test("Reading back an ordinary space cannot displace the original nonbreaking space",
          arguments: [false, true])
    func retainedSpacing(_ legacy: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = HistoryBody("<div>32\u{a0}GB</div>", "32\u{a0}GB")
        let returned = HistoryBody("<div>32 GB</div>", "32 GB")
        let archive = HistoryArchive(directory: directory)
        try await archive.save(original, for: id, kind: .draft)
        try await archive.confirm(original, for: id, savedHTML: returned.html)
        await archive.close()
        if legacy {
            // Prior plain keys folded U+00A0 into U+0020.
            var db: OpaquePointer?
            try #require(sqlite3_open(directory.appending(path: "versions.sqlite").path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            let key = HistoryContent(returned).key(for: returned)
            let sql = "UPDATE versions SET fingerprint='\(key)'; PRAGMA user_version=8"
            try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        }
        try await archive.save(returned, for: id, kind: .original)
        try await archive.save(returned, for: id, kind: .original)
        await archive.close()
        let entries = try await archive.entries(for: id)
        try #require(entries.count == 2)
        #expect(try await archive.body(for: entries[1].id).exactlyMatches(original))
        #expect(try await archive.body(for: entries[0].id).exactlyMatches(returned))
    }

    @Test("An indented v3 recovery record cannot be merged with unindented text after upgrade")
    func legacySpacing() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let old = HistoryBody("<div>    return</div>", "    return\n")
        let current = HistoryBody("<div>return</div>", "return")
        let archive = HistoryArchive(directory: directory)
        try await archive.save(old, for: id, kind: .original)
        let row = try #require(try await archive.entries().first)
        let oldKey = HistoryContent(current).key(for: current)
        var db: OpaquePointer?
        try #require(sqlite3_open(directory.appending(path: "versions.sqlite").path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = "UPDATE versions SET fingerprint='\(oldKey)'; PRAGMA user_version=3"
        try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        let upgraded = HistoryArchive(directory: directory)
        #expect(try await upgraded.body(for: row.id).exactlyMatches(old))
        try await upgraded.save(current, for: id, kind: .original)
        try await upgraded.save(HistoryBody("<p>return</p>", "return\n"), for: id, kind: .original)
        #expect(try await upgraded.entries().count == 2)
        #expect(try await upgraded.body(for: row.id).exactlyMatches(old))
    }

    @Test("Queued typing coalesces before disk I/O and reopens with the exact latest rich draft")
    func queuedTyping() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let text = String(repeating: "甲🍋", count: 500)
        var last = HistoryBody("")
        for i in 1...90 {
            let value = text + String(repeating: "追", count: i) + text
            last = HistoryBody("<div><b>\(value)</b></div>", value)
            history.stage(last, for: id)
        }
        #expect(history.hasUnsavedDrafts)
        await history.flush()
        #expect(history.revision == 1)
        #expect(!history.hasUnsavedDrafts)
        let disk = HistoryArchive(directory: directory)
        let rows = try await disk.entries(for: id)
        try #require(rows.map(\.kind) == [.draft])
        #expect(try await disk.body(for: rows[0].id).exactlyMatches(last))
    }

    @Test("Acknowledgements, replacements and clearing stay ordered through a typing burst")
    func queuedBarriers() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let saved = HistoryBody("<div>预算</div>", "预算")
        let first = HistoryBody("<div>预算七元</div>", "预算七元")
        let second = HistoryBody("<div>预算一千元</div>", "预算一千元")
        history.stage(saved, for: id)
        history.confirm(saved, for: id, savedHTML: saved.html)
        history.stage(first, for: id)
        history.stage(second, for: id)
        history.stage(HistoryBody(""), for: id)
        await history.flush()
        #expect(!history.hasUnsavedDrafts)
        let disk = HistoryArchive(directory: directory)
        let rows = try await disk.entries(for: id)
        try #require(rows.map(\.kind) == [.local, .local, .synced])
        for (entry, expected) in zip(rows, [second, first, saved]) {
            #expect(try await disk.body(for: entry.id).exactlyMatches(expected))
        }
    }

    @Test("Queued changes keep formatting-only edits and other notes separate")
    func queuedFormatting() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let other = NoteID("mock://history/two")
        let start = HistoryBody("<div>正文</div>", "正文")
        let bold = HistoryBody("<div><b>正文</b></div>", "正文")
        let extended = HistoryBody("<div><b>正文甲</b></div>", "正文甲")
        history.stage(start, for: id)
        history.stage(bold, for: id)
        history.stage(extended, for: other)
        history.stage(extended, for: id)
        await history.flush()
        #expect(history.revision == 4)
        let disk = HistoryArchive(directory: directory)
        let rows = try await disk.entries(for: id)
        try #require(rows.map(\.kind) == [.draft, .local])
        #expect(try await disk.body(for: rows[0].id).exactlyMatches(extended))
        #expect(try await disk.body(for: rows[1].id).exactlyMatches(start))
        let entry = try #require(try await disk.entries(for: other).first)
        #expect(try await disk.body(for: entry.id).exactlyMatches(extended))
    }

    @Test("Normalized Notes markup and editor snapshots retain the endpoints of a typing burst",
          arguments: ["b", "i", "blockquote"])
    func normalizedTyping(tag: String) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        let initial = HistoryBody("<div>起点</div>", "起点")
        var old = initial
        var local = initial
        for i in 1...60 {
            let text = String(repeating: "甲", count: i)
            let quoted = tag == "blockquote"
            let inside = quoted ? text : "<\(tag)>\(text)</\(tag)>"
            local = HistoryBody(quoted ? "<blockquote><div>\(text)</div></blockquote>" : "<div>\(inside)</div>", text)
            try await archive.save(local, for: id, kind: .draft)
            try await archive.save(old, for: id, kind: .original)
            old = HistoryBody("<div>\(inside)<br></div>\n", text + "\n")
            try await archive.confirm(local, for: id, savedHTML: old.html)
        }
        let rows = try await archive.entries()
        #expect(rows.count <= 5)
        let first = try #require(rows.first)
        let last = try #require(rows.last)
        #expect(try await archive.body(for: first.id).exactlyMatches(local))
        #expect(try await archive.body(for: last.id).exactlyMatches(initial))
        #expect(rows.filter { $0.kind == .synced }.count == (tag == "blockquote" ? 0 : 1))
    }

    @Test("Mixed formatting and small edits retain the first and last versions across Notes normalization",
          arguments: [false, true])
    func formattingBurst(normalized: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        let first = HistoryBody("<div>计划</div>", "计划")
        var remote = first
        var local = first
        for index in 0..<20 {
            let text = "计" + String(repeating: "甲", count: index / 4) + "划"
            let tag = ["b", "i", "u", "s"][index % 4]
            let run = "<\(tag)>\(text)</\(tag)>"
            local = HistoryBody("<div>\(run)</div>", text)
            try await archive.save(local, for: id, kind: .draft)
            try await archive.save(remote, for: id, kind: .original)
            remote = normalized ? HistoryBody("<div>\(run)<br></div>\n", text + "\n") : local
            try await archive.confirm(local, for: id, savedHTML: remote.html)
        }
        let disk = HistoryArchive(directory: directory)
        let rows = try await disk.entries(for: id)
        try #require(rows.map(\.kind) == [.synced, .original])
        #expect(try await disk.body(for: rows[0].id).exactlyMatches(local))
        #expect(try await disk.body(for: rows[1].id).exactlyMatches(first))
    }

    @Test("Reverting a format before typing preserves the initial Notes body after reopening",
          arguments: [false, true], [1, 2, 8])
    func revertBeforeTyping(normalized: Bool, interval: Int) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let backend = MockNoteBackend()
        let note = NoteID("mock://note/1")
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore(), history: history)
        let plain = HistoryBody("<div>计划</div>", "计划")
        let bold = HistoryBody("<div><b>计划</b></div>", "计划")
        let changes = [bold, HistoryBody("<div><i>计划</i></div>", "计划"),
                       HistoryBody("<div><u>计划</u></div>", "计划"), plain, bold, plain,
                       HistoryBody("<div>计划甲</div>", "计划甲"), HistoryBody("<div><i>计划甲乙</i></div>", "计划甲乙")]
        await backend.simulateExternalEdit(id: note, htmlBody: plain.html, plainText: plain.text)
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        _ = try await store.loadNoteContent(id: note)
        for (index, value) in changes.enumerated() {
            store.scheduleSave(noteID: note, htmlBody: value.html, optimisticPlainText: value.text)
            if (index + 1).isMultiple(of: interval) {
                if normalized {
                    await backend.normalizeNextWrite(to: value.html.replacingOccurrences(of: "</div>", with: "<br></div>\n"))
                }
                await store.flushAllSaves()
                await history.flush()
            }
        }
        #expect(await backend.recordedUpdateAttempts() == changes.count / interval)
        await history.archive.close()
        let disk = HistoryArchive(directory: directory)
        let rows = try await disk.entries(for: note)
        let latest = try #require(rows.first)
        #expect(latest.kind == .synced)
        #expect(try await disk.body(for: latest.id).exactlyMatches(changes[7]))
        var found = false
        for row in rows where try await disk.body(for: row.id).exactlyMatches(plain) { found = true }
        #expect(found)
    }

    @Test("A format reversal survives when new input overtakes both sync receipts")
    func revertDuringSync() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        let plain = HistoryBody("<div>计划</div>", "计划")
        let bold = HistoryBody("<div><b>计划</b></div>", "计划")
        let final = HistoryBody("<div>计划甲</div>", "计划甲")
        // Only the last receipt matches a live draft. Reproduce the order
        // without a wall-clock sleep or a race with the sync debounce timer.
        try await archive.save(bold, for: id, kind: .draft)
        try await archive.save(plain, for: id, kind: .original)
        try await archive.save(plain, for: id, kind: .draft)
        try await archive.save(bold, for: id, kind: .original)
        try await archive.save(final, for: id, kind: .draft)
        try await archive.save(plain, for: id, kind: .original)
        try await archive.confirm(final, for: id, savedHTML: final.html)
        await archive.close()
        let disk = HistoryArchive(directory: directory)
        let rows = try await disk.entries(for: id)
        let latest = try #require(rows.first)
        #expect(try await disk.body(for: latest.id).exactlyMatches(final))
        var found = false
        for row in rows where try await disk.body(for: row.id).exactlyMatches(plain) { found = true }
        #expect(found)
    }

    @Test("Numeric and task-marker insertions stay separate even before the first Notes write",
          arguments: [["1", "12", "123"], ["☐", "☐☑", "☐☑☒"]])
    func rapidDraftNumbers(values: [String]) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        for value in values { history.stage(HistoryBody("<div>\(value)</div>", value), for: id) }
        await history.flush()
        #expect(try await history.archive.entries(for: id).map(\.title) == Array(values.reversed()))
    }

    @Test("The five-minute window starts at the anchor and never crosses clock rollback or restart",
          arguments: [299, 300, 301, -1, 660, -699])
    func formattingWindow(seconds: Int) async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        let now = Date()
        let first = HistoryBody("<div>计划</div>", "计划")
        let bold = HistoryBody("<div><b>计划</b></div>", "计划")
        let italic = HistoryBody("<div><i>计划</i></div>", "计划")
        try await archive.save(first, for: id, kind: .draft, now: now)
        let offset = seconds == 660 ? 650 : (seconds == -699 ? -700 : 0)
        try await archive.save(bold, for: id, kind: .draft, now: now.addingTimeInterval(Double(offset)))
        try await archive.save(italic, for: id, kind: .draft, now: now.addingTimeInterval(Double(seconds)))
        let disk = HistoryArchive(directory: directory)
        let rows = try await disk.entries(for: id)
        try #require(rows.count == ((0...300).contains(seconds) ? 2 : 3))
        #expect(try await disk.body(for: rows[0].id).exactlyMatches(italic))
        let oldest = try #require(rows.min { $0.id < $1.id })
        #expect(try await disk.body(for: oldest.id).exactlyMatches(first))
        try await disk.save(bold, for: id, kind: .draft)
        #expect(try await disk.entries(for: id).filter { $0.kind == .draft }.count == 2)
    }

    @Test("Drafts edited before the first write cannot displace the Notes original")
    func firstWriteAfterFormatting() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        let original = HistoryBody("<div>正文</div>", "正文")
        let bold = HistoryBody("<div><b>正文</b></div>", "正文")
        let italic = HistoryBody("<div><i>正文</i></div>", "正文")
        try await archive.save(bold, for: id, kind: .draft)
        try await archive.save(italic, for: id, kind: .draft)
        try await archive.save(original, for: id, kind: .original)
        try await archive.confirm(italic, for: id, savedHTML: italic.html)
        let rows = try await archive.entries(for: id)
        let start = try #require(rows.first { $0.kind == .original })
        #expect(try await archive.body(for: start.id).exactlyMatches(original))
    }

    @Test("A large cut after backspacing keeps the pre-cut text in both compaction paths")
    func cutAfterBackspace() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        let middle = "正文甲乙丙丁戊己庚辛壬"
        for text in [middle + "末", middle, "正文"] {
            try await archive.save(HistoryBody("<div>\(text)</div>", text), for: id, kind: .original)
        }
        #expect(try await archive.entries(for: id).map(\.title) == ["正文", middle, middle + "末"])
        #expect(!HistoryBody.canOmitMiddle(middle + "末", middle, "正文"))
        #expect(HistoryBody.canOmitMiddle("正文甲乙", "正文甲", "正文"))
        #expect(!HistoryBody.canOmitMiddle("正文", "正文甲", "正文"))
        #expect(!HistoryBody.canOmitMiddle("👩", "👩‍⚕️👩", "👩‍⚕️👩甲"))
    }

    @Test("A preimage survives until confirmation and sensitive edits are never treated as decoration")
    func protectedEdits() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        let first = HistoryBody("<div>计划</div>", "计划")
        let bold = HistoryBody("<div><b>计划</b></div>", "计划")
        let variants = [
            HistoryBody("<div>计划1</div>", "计划1"), HistoryBody("<div>计划☑</div>", "计划☑"),
            HistoryBody("<div>计</div>", "计"), HistoryBody("<div>计价</div>", "计价"),
            HistoryBody("<div>计划 </div>", "计划 "), HistoryBody("<div>计划</div><div>正文</div>", "计划"),
            HistoryBody("<div><a href=\"https://example.org\">计划</a></div>", "计划"),
            HistoryBody("<div><code>计划</code></div>", "计划"), HistoryBody("<div>计划甲乙丙丁戊己庚辛壬</div>", "计划甲乙丙丁戊己庚辛壬")
        ]
        for (index, next) in variants.enumerated() {
            let note = NoteID("sensitive-\(index)")
            try await archive.save(first, for: note, kind: .original)
            try await archive.save(next, for: note, kind: .draft)
            try await archive.save(bold, for: note, kind: .original)
            #expect(try await archive.entries(for: note).map(\.kind) == [.draft, .original, .original])
            try await archive.confirm(next, for: note, savedHTML: next.html)
            let rows = try await archive.entries(for: note)
            try #require(rows.map(\.kind) == [.synced, .original, .original])
            #expect(try await archive.body(for: rows[1].id).exactlyMatches(bold))
        }
    }

    @Test("Per-note history filters by ID before paging and searches renamed versions without namesakes")
    func currentNoteVersions() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        let stamp = Date.now
        let body = String(repeating: "长段落", count: 300) + "深处的约定"
        try await archive.save(HistoryBody("", "旧名\n" + body), for: id, kind: .original, now: stamp)
        try await archive.save(HistoryBody("", "同名\n已改名"), for: id, kind: .conflict, now: stamp)
        try await archive.save(HistoryBody("", "同名\n尚未同步"), for: id, kind: .draft, now: stamp)
        for i in 0..<45 {
            try await archive.save(HistoryBody("", "同名\n另一张的秘密 深处的约定"), for: NoteID("other-\(i)"), kind: .draft)
        }
        let rows = try await archive.search("  ", limit: 2, for: id)
        #expect(rows.map(\.kind) == [.draft, .conflict])
        #expect(try await archive.search("同名", for: id).map(\.id) == rows.map(\.id))
        #expect(try await archive.search("秘密", for: id).isEmpty)
        #expect(try await archive.search("", for: NoteID("no history")).isEmpty)
        let hit = try await archive.search(" 约定 ", limit: 1, for: id)
        #expect(hit.map(\.title) == ["旧名"])
        #expect(hit.first?.snippet.contains("深处的约定") == true)
        #expect(try await archive.search("旧名", for: id).map(\.id) == hit.map(\.id))
    }

    @Test("An expired duplicate cannot consume the draft checkpoint made today")
    func expiredDuplicate() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory, limits: .init(days: 1))
        let now = Date()
        let before = HistoryBody("<div>待保留</div>", "待保留")
        let latest = HistoryBody("<p>待保留</p>", before.text)
        try await archive.save(before, for: id, kind: .conflict, now: now.addingTimeInterval(-172_800))
        try await archive.save(latest, for: id, kind: .draft, now: now.addingTimeInterval(-2))
        try await archive.save(HistoryBody("替换"), for: id, kind: .draft, now: now)
        let rows = try await archive.entries(now: now)
        try #require(rows.map(\.kind) == [.draft, .conflict])
        #expect(try await archive.body(for: rows[1].id) == latest)
        #expect(abs(rows[1].date.timeIntervalSince(now)) < 0.001)
    }

    @Test("Retiring a long-lived draft survives both age and count limits during clock rollback")
    func retirementAfterClockChange() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory, limits: .init(versions: 1, days: 1))
        let now = Date()
        let draft = HistoryBody("<div>还没保存</div>", "还没保存")
        try await archive.save(draft, for: id, kind: .draft, now: now.addingTimeInterval(-172_800))
        try await archive.save(HistoryBody("未来"), for: id, kind: .original, now: now.addingTimeInterval(3600))
        try await archive.retireDraft(for: id, as: .removed, now: now)
        let rows = try await archive.entries(now: now)
        try #require(rows.map(\.kind) == [.removed])
        #expect(try await archive.body(for: rows[0].id) == draft)
    }

    @Test("Append compaction cannot mistake another writer's snapshot for intermediate typing")
    func separateWriters() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = HistoryArchive(directory: directory)
        let second = HistoryArchive(directory: directory)
        try await first.save(HistoryBody("甲"), for: id, kind: .original)
        try await second.save(HistoryBody("甲乙"), for: id, kind: .original)
        try await first.save(HistoryBody("甲乙丙"), for: id, kind: .original)
        #expect(try await second.entries().map(\.title) == ["甲乙丙", "甲乙", "甲"])
    }

    @Test("A page loads every version of selected notes in draft and recency order")
    func historyPage() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        let now = Date()
        for i in 1...24 {
            let note = NoteID("mock://\(i)")
            try await archive.save(HistoryBody("旧\(i)"), for: note, kind: .local, now: now.addingTimeInterval(-5))
            try await archive.save(HistoryBody("新\(i)"), for: note, kind: .original, now: now)
        }
        try await archive.save(HistoryBody("新1"), for: NoteID("mock://1"), kind: .draft, now: now.addingTimeInterval(-20))
        let all = try await archive.entries()
        let groups = try await archive.groups(matching: "  ", limit: 3)
        #expect(groups.map(\.id) == ["mock://1", "mock://24", "mock://23"])
        for group in groups {
            #expect(group.versions.map(\.id) == all.filter { $0.note == group.id }.map(\.id))
        }
        #expect(try await archive.groups(matching: "", limit: 0).isEmpty)
        #expect(try await archive.groups(matching: "旧2", limit: 3).map(\.id) == ["mock://24", "mock://23", "mock://22"])
        #expect(try await archive.groups(matching: "旧10", limit: 1).map(\.id) == ["mock://10"])
    }

    @Test("Blank text and empty HTML do not produce history or a launch recovery alert")
    func emptyVersions() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        let kinds: [HistoryEntry.Kind] = [.draft, .local, .original, .removed, .conflict, .external, .agent]
        let blanks = [
            HistoryBody(""),
            HistoryBody("", " \t\r\n\u{3000}\u{00a0}"),
            HistoryBody("<div><br></div><div><span> \n</span><br /></div>"),
            HistoryBody("<blockquote><div>&nbsp;</div></blockquote>", " "),
            HistoryBody("<blockquote><div><br></div></blockquote><div><br></div>", "\n"),
            HistoryBody("<div>&nbsp;&#160;&#xA0;</div>", "\u{00a0}\n")
        ]
        for kind in kinds {
            for body in blanks { try await archive.save(body, for: id, kind: kind) }
        }
        #expect(try await archive.entries().isEmpty)
        let reopened = HistoryArchive(directory: directory)
        #expect(try await !reopened.prepareForLaunch())
    }

    @Test("Replaced characters survive draft compaction, including shared UTF-8 bytes and partial emoji")
    func wholeCharacterDrafts() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        let examples = [
            ("预算七元", "预算一千元", false), ("收件人弟", "收件人张伟", false),
            ("国籍🇨🇦", "国籍🇨🇳🇺🇦", false), ("Jose", "Jose\u{301}", false),
            ("👩", "👩‍⚕️", false), ("预算七元", "预算三七元", false), ("预算七元", "预算约七元", true),
            ("🇨🇦", "🇨🇳🇨🇦", true), ("👩", "👩‍⚕️👩", true), ("甲乙", "甲中乙", true)
        ]
        for (index, example) in examples.enumerated() {
            let (old, new, inserted) = example
            let note = NoteID("mock://unicode/\(index)")
            let before = HistoryBody("<div>\(old)</div>", old)
            let after = HistoryBody("<div>\(new)</div>", new)
            try await archive.save(before, for: note, kind: .draft)
            try await archive.save(after, for: note, kind: .draft)
            try await archive.confirm(after, for: note)
            let rows = try await archive.entries(for: note)
            #expect(rows.map(\.kind) == (inserted ? [] : [.local]))
            if let row = rows.first {
                #expect(try await archive.body(for: row.id).exactlyMatches(before))
            }
        }
    }

    @Test("Clearing a pending draft preserves its last nonempty contents")
    func clearAndConfirm() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        let before = HistoryBody("<div>保留 <b>A &amp; B</b></div>", "保留 A & B")
        let empty = HistoryBody("<div><br></div>")
        try await archive.save(before, for: id, kind: .draft)
        try await archive.save(empty, for: id, kind: .draft)
        try await archive.confirm(empty, for: id)
        let versions = try await archive.entries()
        try #require(versions.count == 1)
        #expect(try await archive.body(for: versions[0].id) == before)
    }

    @Test("Neutral wrappers merge only within one note, preserving its latest source")
    func wrapperNoise() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        let before = HistoryBody("<div>春天 &amp; 夏天</div>", "春天 & 夏天")
        let latest = HistoryBody("<div><span>春天 &amp; 夏天</span></div>", before.text)
        try await archive.save(before, for: id, kind: .original)
        try await archive.save(latest, for: id, kind: .original)
        let versions = try await archive.entries()
        try #require(versions.count == 1)
        #expect(try await archive.body(for: versions[0].id) == latest)
        try await archive.save(latest, for: NoteID("mock://history/two"), kind: .original)
        #expect(try await archive.entries().count == 2)
    }

    @Test("Only literal paragraph bodies may use the plain-text shortcut")
    func literalParagraphs() throws {
        let text = "中文\n日本語 👩‍🎨\n☑\t行尾 "
        let plain = HistoryBody("<div>中文</div><div>日本語 👩‍🎨</div><div>☑\t行尾 </div>", text)
        let baseline = HistoryContent(HistoryBody("", text)).key(for: HistoryBody("", text))
        #expect(HistoryContent(plain).key(for: plain) == baseline)
        #expect(HistoryContent.verified(plain, matching: baseline)?.isPlain == true)
        for body in [
            HistoryBody("<div>甲</div><div></div><div>乙</div>", "甲\n\n乙"),
            HistoryBody("<div>甲\n乙</div>", "甲\n乙"),
            HistoryBody("<div>甲&amp;乙</div>", "甲&amp;乙"),
            HistoryBody("<div>甲<b>乙</b></div>", "甲<b>乙</b>"),
            HistoryBody("<div>甲</div><div>新内容</div>", "甲")
        ] {
            let content = HistoryContent(body)
            let key = content.key(for: body)
            #expect(!content.isPlain)
            #expect(HistoryContent.verified(body, matching: key)?.visible == content.visible)
            let changed = HistoryBody("<div>被替换的正文</div>", body.text)
            #expect(HistoryContent.verified(changed, matching: key) == nil)
            #expect(HistoryContent.verified(body, matching: baseline) == nil)
        }
    }

    @Test("Tiny edits to numbers, checkbox status, links or emphasis remain recoverable")
    func meaningfulDifferences() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        let prefix = String(repeating: "相同的长段落", count: 100)
        let bodies = [
            HistoryBody("<div>\(prefix) 101</div>", "\(prefix) 101"),
            HistoryBody("<div>\(prefix) 102</div>", "\(prefix) 102"),
            HistoryBody("<div>☐ 出发</div>", "☐ 出发"),
            HistoryBody("<div>☑ 出发</div>", "☑ 出发"),
            HistoryBody("<div><a href=\"https://example.org/a\">路线</a></div>", "路线"),
            HistoryBody("<div><a href=\"https://example.org/b\">路线</a></div>", "路线"),
            HistoryBody("<div><b>路线</b></div>", "路线"),
            HistoryBody("<div><i>路线</i></div>", "路线"),
            HistoryBody("<blockquote><div>路线</div></blockquote>", "路线"),
            HistoryBody("<div>路线</div>", "路线")
        ]
        for body in bodies { try await archive.save(body, for: id, kind: .original) }
        var recovered: [HistoryBody] = []
        for entry in try await archive.entries() {
            recovered.append(try await archive.body(for: entry.id))
        }
        for body in bodies { #expect(recovered.contains(body)) }
    }

    @Test("An uninterrupted burst of appends keeps the original and the latest full snapshot")
    func appendBurst() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let bodies = (1...20).map { index in
            let text = "出发" + String(repeating: "呀", count: index)
            return HistoryBody("<div>旅行</div><div>\(text)</div>", "旅行\n\(text)")
        }
        for (index, body) in bodies.enumerated() {
            try await archive.save(body, for: id, kind: .original, now: start.addingTimeInterval(Double(index)))
        }
        let versions = try await archive.entries(now: start.addingTimeInterval(20))
        try #require(versions.count == 2)
        #expect(try await archive.body(for: versions[0].id) == bodies.last)
        #expect(try await archive.body(for: versions[1].id) == bodies.first)
    }

    @Test("Confirming the same visible content in another session cannot clear an older draft")
    func priorSessionDraft() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let previous = HistoryArchive(directory: directory)
        let before = HistoryBody("<div>未确认</div>", "未确认")
        try await previous.save(before, for: id, kind: .draft)
        let current = HistoryArchive(directory: directory)
        let equivalent = HistoryBody("<div><span>未确认</span></div>", before.text)
        try await current.save(equivalent, for: id, kind: .draft)
        try await current.confirm(equivalent, for: id)
        try await current.clearSavedVersions()
        let versions = try await current.entries()
        try #require(versions.map(\.kind) == [.draft])
        #expect(try await current.body(for: versions[0].id) == before)
    }

    @Test("History search reaches Chinese text beyond the stored preview")
    func fullBodySearch() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        let prefix = String(repeating: "相同的段落", count: 120)
        for place in ["阿里山", "太平山"] {
            let body = HistoryBody("<div>游记</div><div>\(prefix)\(place)</div>", "游记\n\(prefix)\(place)")
            try await archive.save(body, for: id, kind: .original)
        }
        let matches = try await archive.search("阿里山")
        try #require(matches.count == 1)
        #expect(matches[0].snippet.contains("阿里山"))
        #expect(try await archive.body(for: matches[0].id).text.hasSuffix("阿里山"))
    }

    @Test("HTML-only history matches decoded visible text and excludes hidden markup")
    func htmlSearch() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        let body = HistoryBody("<div><a href=\"https://example.org/private\">Tea &amp; Coffee</a></div>")
        try await archive.save(body, for: id, kind: .agent)
        #expect(try await archive.search("tea & COFFEE").count == 1)
        for hidden in ["<div>", "href", "example.org", "amp;"] {
            #expect(try await archive.search(hidden).isEmpty)
        }
    }

    @Test("History limits apply after filtering, with drafts first and newest matches next")
    func searchOrderAndLimit() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        let now = Date()
        let rows: [(String, HistoryEntry.Kind, TimeInterval)] = [
            ("计划草稿", .draft, -60),
            ("新计划", .original, -10),
            ("旧计划", .local, -50),
            ("周计划", .external, -30),
            ("无关内容", .agent, 0),
            ("旅行清单", .removed, -5)
        ]
        for (title, kind, offset) in rows {
            let body = HistoryBody("<div>\(title)</div>", title)
            try await archive.save(body, for: NoteID("mock://history/\(title)"), kind: kind,
                                   now: now.addingTimeInterval(offset))
        }
        let matches = try await archive.search("计划", limit: 3)
        #expect(matches.map(\.title) == ["计划草稿", "新计划", "周计划"])
        let page = try await archive.entries(limit: 4)
        #expect(try await archive.search(" \n\t　", limit: 4).map(\.id) == page.map(\.id))
    }

    @Test("A formatted title still permits tail compaction, without merging numeric edits, markup changes or later sessions")
    func formattedTyping() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        let start = Date()
        for (offset, text) in ["春", "春风", "春风来", "春风来了", "春风来了呀", "春风来了呀1", "春风来了呀12"].enumerated() {
            let body = HistoryBody("<div><h1>标题</h1></div><div>\(text)</div>", "标题\n\(text)")
            try await archive.save(body, for: id, kind: .original, now: start.addingTimeInterval(Double(offset * 20)))
        }
        let versions = try await archive.entries()
        #expect(versions.map(\.snippet) == ["春风来了呀12", "春风来了呀1", "春风来了呀", "春风来了", "春"])
        let old = HistoryBody("<b>A</b>", "A")
        #expect(!HistoryBody("<i>AB</i>", "AB").extendsRichText(old))
    }

    @Test("The reason for an explicit recovery point survives equivalent background saves")
    func explicitReason() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        try await archive.save(HistoryBody("<div>正文</div>"), for: id, kind: .conflict)
        try await archive.save(HistoryBody("<p>正文</p>", "正文"), for: id, kind: .original)
        #expect(try await archive.entries().map(\.kind) == [.conflict])
        let longer = HistoryBody("<div>标题</div><div>正文里的一句话</div>", "标题")
        try await archive.save(longer, for: id, kind: .local)
        let match = try #require(try await archive.search("一句话").first)
        #expect(try await archive.preview(for: match.id).text == "标题\n正文里的一句话")
    }

    @Test("Grouping survives renames and keeps distinct notes with matching titles separate")
    func grouping() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        let other = NoteID("mock://history/two")
        let old = HistoryBody("", "原先的标题\n西湖见")
        let new = HistoryBody("", "新的标题\n明天见")
        try await archive.save(old, for: id, kind: .local)
        try await archive.save(new, for: other, kind: .external)
        try await archive.save(new, for: id, kind: .draft)
        let page = try await archive.groups(matching: "", limit: 1)
        try #require(page.count == 1)
        #expect(page[0].id == id.rawValue)
        #expect(page[0].versions.map(\.title) == ["新的标题", "原先的标题"])
        #expect(try await archive.groups(matching: "新的").count == 2)
        let matches = try await archive.groups(matching: "西湖")
        #expect(matches.map(\.id) == [id.rawValue])
        #expect(matches.first?.versions.map(\.title) == ["原先的标题"])
    }

    @Test("A full search page finds older body matches in the selected groups after renames")
    func groupedBodyMatches() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        let now = Date()
        let suffix = String(repeating: "在书房", count: 80) + "抽屉"
        let versions: [(Int, String, HistoryEntry.Kind)] = [
            (1, "原名\n" + suffix, .local), (2, "抽屉旧稿", .local), (3, "同名\n" + suffix, .local),
            (1, "未匹配", .conflict), (2, "同名\n" + suffix, .external), (4, "无关", .external),
            (1, "抽屉清单", .draft)
        ]
        for (note, text, kind) in versions {
            try await archive.save(HistoryBody("", text), for: NoteID("mock://\(note)"), kind: kind, now: now)
        }
        let first = try await archive.groups(matching: "抽屉", limit: 2)
        #expect(first.map(\.id) == ["mock://1", "mock://2"])
        #expect(first.map { $0.versions.map(\.title) } == [["抽屉清单", "原名"], ["同名", "抽屉旧稿"]])
        #expect(first.first?.versions.last?.snippet.hasSuffix("抽屉") == true)
        let more = try await archive.groups(matching: "抽屉", limit: 3)
        #expect(more.map(\.id) == ["mock://1", "mock://2", "mock://3"])
        #expect(more.prefix(2).map { $0.versions.map(\.id) } == first.map { $0.versions.map(\.id) })
        #expect(try await archive.search("抽屉").count == 5)
    }

    @Test("Promoting a temporary identity moves every local checkpoint and keeps late confirmations isolated")
    func promotion() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        let temporary = NoteID("stickynote-draft://temp")
        let old = HistoryBody("<div>旧稿</div>", "旧稿")
        let new = HistoryBody("<div>正文</div>", "正文")
        let decorated = HistoryBody("<p>正文</p>", "正文")
        try await archive.save(old, for: temporary, kind: .draft)
        try await archive.save(new, for: temporary, kind: .draft)
        try await archive.save(new, for: id, kind: .draft, replacingDraft: temporary)
        try await archive.save(decorated, for: id, kind: .draft)
        try await archive.confirm(new, for: id)
        let groups = try await archive.groups(matching: "")
        try #require(groups.count == 1)
        #expect(groups[0].id == id.rawValue)
        #expect(groups[0].versions.map(\.kind) == [.draft, .local])
        try await archive.confirm(decorated, for: id)
        #expect(try await archive.entries().map(\.title) == ["旧稿"])
    }

    @Test("Legacy title caches with trailing newlines still expose the entire history text")
    func legacyTitleSearch() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        let bodies = [
            HistoryBody("<div>标题</div><div>救援正文</div>", "标题\n"),
            HistoryBody("<div> 标题 </div><div>救援正文</div>", "标题"),
            HistoryBody("<div><br></div><div>标题</div><div>救援正文</div>", "标题")
        ]
        for body in bodies { try await archive.save(body, for: id, kind: .external) }
        let matches = try await archive.search("救援正文", for: id)
        try #require(matches.count == bodies.count)
        for (row, body) in zip(matches, bodies.reversed()) {
            let preview = try await archive.preview(for: row.id)
            #expect(preview.body.exactlyMatches(body))
            #expect(preview.text == AppleNotesHTMLCodec.historyText(in: body.html).text)
            #expect(preview.display == preview.text)
        }
        #expect(HistoryBody(bodies[0].html, "别的标题\n").displayText == "别的标题\n")
        #expect(HistoryBody(bodies[0].html, "标题\n独立正文").displayText == "标题\n独立正文")
    }

    @Test("An empty code wrapper restores supplied text while preserving the original archive payload")
    func emptyCodeRecovery() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        let text = "标题\n救援正文 & <保留>"
        let wrappers = ["<code></code>", "<div><pre></pre></div>", "<tt><br></tt>"]
        for html in wrappers {
            let body = HistoryBody(html, text)
            try await archive.save(body, for: id, kind: .local)
        }
        let rows = try await archive.entries(for: id)
        try #require(rows.count == wrappers.count)
        for (row, html) in zip(rows, wrappers.reversed()) {
            let body = try await archive.body(for: row.id)
            #expect(body.exactlyMatches(HistoryBody(html, text)))
            #expect(AppleNotesHTMLCodec.historyText(in: body.restoreHTML).text == text)
        }
        for html in ["<pre>源码</pre>", "<code><object/></code>", "<pre><a href='https://example.org'></a></pre>"] {
            #expect(HistoryBody(html, text).restoreHTML == html)
        }
    }

    @Test("Empty markup with fallback text and unrecognised markup cannot be lost")
    func preserveFallback() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = HistoryArchive(directory: directory)
        let fallback = HistoryBody("<div><br></div>", "甲 & 乙\n丙")
        #expect(fallback.restoreHTML == "<div>甲 &amp; 乙</div><div>丙</div>")
        let versions = [fallback, HistoryBody("<div><br></div>", "不同的正文"),
                        HistoryBody("<a href='https://example.org'></a>"), HistoryBody("<object/>"),
                        HistoryBody("", "<b>A</b>"), HistoryBody("<b>A</b>", "A"), HistoryBody("<div>&lt;br&gt;</div>")]
        for body in versions { try await archive.save(body, for: id, kind: .local) }
        #expect(try await archive.entries().count == versions.count)
    }

    @Test("An upgrade filters old blanks, merges neutral wrappers and preserves the prior session's recovery draft")
    func upgrade() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appending(path: "versions.sqlite").path
        var db: OpaquePointer?
        try #require(sqlite3_open(path, &db) == SQLITE_OK)
        do {
            defer { sqlite3_close(db) }
            let schema = """
                CREATE TABLE versions(id INTEGER PRIMARY KEY AUTOINCREMENT, note TEXT NOT NULL,
                stamp REAL NOT NULL, kind TEXT NOT NULL, title TEXT NOT NULL, snippet TEXT NOT NULL,
                fingerprint TEXT NOT NULL, body BLOB NOT NULL)
                """
            try #require(sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK)
            let oldSession = UUID().uuidString
            let rows: [(HistoryEntry.Kind, HistoryBody)] = [
                (.original, HistoryBody("<div>&nbsp;</div>")),
                (.local, HistoryBody("<div>出发</div>")),
                (.original, HistoryBody("<p>出发</p>", "出发")),
                (.draft, HistoryBody("<div><br></div>")),
                (.draft, HistoryBody("<div>未完成</div>", "未完成"))
            ]
            for (kind, body) in rows {
                let owner = kind == .draft ? oldSession + "/" : ""
                let data = try (JSONEncoder().encode(body) as NSData).compressed(using: .lzfse) as Data
                let hex = data.map { String(format: "%02x", $0) }.joined()
                let sql = """
                    INSERT INTO versions VALUES(NULL,'\(owner)\(id.rawValue)',\(Date.now.timeIntervalSince1970),
                    '\(kind.rawValue)','旧标题','','\(UUID().uuidString)',X'\(hex)')
                    """
                try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
            }
        }
        for _ in 0..<2 {
            let archive = HistoryArchive(directory: directory)
            #expect(try await archive.prepareForLaunch())
            let groups = try await archive.groups(matching: "")
            try #require(groups.count == 1)
            #expect(groups[0].id == id.rawValue)
            #expect(groups[0].versions.map(\.title) == ["未完成", "出发"])
            #expect(try await archive.body(for: 3).html == "<p>出发</p>")
        }
    }
}
