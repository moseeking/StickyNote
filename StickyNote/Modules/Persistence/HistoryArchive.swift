import Darwin
import Foundation
import SQLite3

nonisolated struct HistoryEntry: Identifiable, Sendable {
    enum Kind: String, Sendable {
        case draft = "未确认草稿"
        case local = "本地旧稿"
        case synced = "上次同步"
        case original = "写入前原文"
        case conflict = "冲突取舍前"
        case agent = "Agent 改写前"
        case removed = "删除前"
        case external = "外部更新前"

        // The Chinese raw values are persistent identifiers in existing databases.
        var displayName: String {
            AppLocalization.shared.string(forKey: rawValue)
        }

        // Older builds reject the entire history page on an unknown kind.
        // Keep a compatible base kind and store the status separately.
        var storedKind: Self { self == .synced ? .local : self }
    }

    let id: Int64
    let date: Date
    let kind: Kind
    let title: String
    var snippet: String
    let note: String
}

nonisolated struct HistoryGroup: Identifiable, Sendable {
    let id: String
    var versions: [HistoryEntry]
}

nonisolated struct HistoryBody: Codable, Sendable, Equatable {
    let html: String
    let text: String
    init(_ html: String, _ text: String = "") {
        self.html = html
        self.text = text
    }

    // Some early snapshots carried a title as the plain-text cache for a
    // complete multi-paragraph HTML body. Search and preview must agree.
    var displayText: String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return AppleNotesHTMLCodec.historyText(in: html).text }
        if html.utf8.count > text.utf8.count, trimmed.rangeOfCharacter(from: .newlines) == nil {
            let rendered = AppleNotesHTMLCodec.historyText(in: html).text
            // The cached title may carry a Notes newline while the HTML
            // starts with a blank line. Compare the first nonempty line only.
            let projection = AppleNotesHTMLCodec.extractTitleAndSnippet(from: rendered)
            if projection.title == trimmed, !projection.snippet.isEmpty { return rendered }
        }
        return text
    }

    var restoreHTML: String {
        guard html.isEmpty || HistoryContent(self).needsTextFallback else {
            return AppleNotesHTMLCodec.htmlForReuse(html, plainText: text)
        }
        return text.components(separatedBy: "\n").map {
            $0.isEmpty ? "<div><br></div>" : "<div>\(AppleNotesHTMLCodec.escapeLine($0))</div>"
        }.joined()
    }

    func exactlyMatches(_ other: HistoryBody) -> Bool {
        text.sameUTF8(as: other.text) && html.sameUTF8(as: other.html)
    }

    /// Insertion anywhere in a paragraph is still typing. Preserve the old
    /// version if a character was removed, or only the formatting changed.
    func retainsText(of previous: HistoryBody) -> Bool {
        Self.isInsertion(from: previous.text, to: text, checkingText: true)
            && (previous.html.isEmpty && html.isEmpty || Self.isInsertion(from: previous.html, to: html))
    }

    func extendsRichText(_ previous: HistoryBody) -> Bool {
        // Notes appends a terminal newline to both plaintext projections.
        // Ignore it only when it is present on both sides. The HTML must
        // still differ by exactly the newly appended bytes.
        let padded = previous.text.utf8.last == 10 && text.utf8.last == 10
        let beforeText = previous.text.dropLast(padded ? 1 : 0)
        let afterText = text.dropLast(padded ? 1 : 0)
        guard !beforeText.isEmpty, afterText.utf8.starts(with: beforeText.utf8) else { return false }
        let extra = AppleNotesHTMLCodec.escapeHTML(String(afterText.dropFirst(beforeText.count)))
        let before = previous.html.utf8
        let after = html.utf8
        guard !extra.isEmpty, after.count == before.count + extra.utf8.count else { return false }
        var prefix = 0
        for (lhs, rhs) in zip(before, after) {
            if lhs != rhs { break }
            prefix += 1
        }
        let tail = after.dropFirst(prefix)
        return tail.starts(with: extra.utf8) && tail.dropFirst(extra.utf8.count).elementsEqual(before.dropFirst(prefix))
    }

    private static func isInsertion(from previous: String, to current: String,
                                    checkingText: Bool = false, smallEdit: Bool = false) -> Bool {
        let before = previous.utf8
        let after = current.utf8
        guard !before.isEmpty, before.count < after.count else { return false }
        // Bytes can match on both sides of a replaced scalar. For example,
        // 七 shares its first two bytes with 一 and its last byte with 千.
        var old = previous, new = current
        var matched = old.withUTF8 { lhs in
            new.withUTF8 { rhs -> Int in
                guard let a = lhs.baseAddress, let b = rhs.baseAddress else { return 0 }
                // The first mismatch in a long document is often the closing
                // HTML tag. Compare disjoint prefixes in bulk, then round the
                // byte position down to a Unicode scalar boundary.
                if memcmp(a, b, lhs.count) == 0 { return lhs.count }
                var lower = 0, upper = lhs.count
                while lower < upper {
                    let n = (upper - lower + 1) / 2
                    if memcmp(a + lower, b + lower, n) == 0 { lower += n }
                    else { upper = lower + n - 1 }
                }
                while lower > 0 && lhs[lower] & 0xc0 == 0x80 { lower -= 1 }
                return lower
            }
        }
        // A shared scalar can still be only part of a flag, emoji or accented
        // character. Move back one partial cluster, then require a whole suffix.
        let oldEnd = before.index(before.startIndex, offsetBy: matched)
        let newEnd = after.index(after.startIndex, offsetBy: matched)
        if String.Index(oldEnd, within: previous) == nil || String.Index(newEnd, within: current) == nil {
            guard let partial = previous[..<oldEnd].last else { return false }
            matched -= partial.utf8.count
        }
        let suffix = after.suffix(before.count - matched)
        guard String.Index(suffix.startIndex, within: current) != nil else { return false }
        if checkingText || smallEdit {
            let offset = after.index(after.startIndex, offsetBy: matched)
            guard let start = String.Index(offset, within: current) else { return false }
            let added = current[start..<suffix.startIndex]
            if smallEdit && (added.prefix(9).count > 8 || !added.allSatisfy(\.isLetter)) { return false }
            guard !added.contains(where: { $0.isNumber || "☑☐☒".contains($0) }) else { return false }
        }
        if matched == before.count { return true }
        return old.withUTF8 { lhs in
            new.withUTF8 { rhs in
                guard let a = lhs.baseAddress, let b = rhs.baseAddress else { return false }
                let size = lhs.count - matched
                return memcmp(a + matched, b + (rhs.count - size), size) == 0
            }
        }
    }

    /// Never trust the title cache alone. Notes may append a newline to the
    /// text field, but indentation and nonbreaking spaces must remain exact.
    var simpleEditText: String? {
        guard !text.isEmpty, !text.containsNonbreakingSpace,
              let rendered = AppleNotesHTMLCodec.simpleHistoryText(in: html), !rendered.isEmpty,
              rendered.sameUTF8(as: text) || (text.utf8.last == 10 && text.dropLast().utf8.elementsEqual(rendered.utf8))
        else { return nil }
        return rendered
    }

    static func canOmitMiddle(_ first: String, _ middle: String, _ last: String) -> Bool {
        if first.sameUTF8(as: middle) || isInsertion(from: first, to: middle, smallEdit: true) {
            return middle.sameUTF8(as: last) || isInsertion(from: middle, to: last, smallEdit: true)
        }
        // Keep the peak before any deletion, including type-then-erase.
        return isInsertion(from: middle, to: first, smallEdit: true)
            && isInsertion(from: last, to: middle, smallEdit: true)
    }
}

nonisolated enum HistoryError: LocalizedError {
    case unavailable, missing, damagedDraft
    var errorDescription: String? {
        switch self {
        case .unavailable: localized("无法安全保存历史版本，已暂停本次操作。请检查本机存储空间和文件权限。")
        case .damagedDraft: localized("无法验证这份草稿，已保留原始记录。")
        case .missing: localized("此版本已清理，请刷新历史记录。")
        }
    }
}

/// Local recovery data stays separate from UI metadata. Compression, database
/// work and retention run off the UI actor. The list never reads full bodies.
actor HistoryArchive {
    nonisolated struct Limits: Sendable {
        var versions = 50
        var days = 90
        var bytes = 64 * 1024 * 1024
    }

    private let directory: URL
    private let limits: Limits
    private let session = UUID().uuidString
    private var database: OpaquePointer?
    private var lastPrune: Date?
    private var shouldReclaim = false
    private var attemptedVacuumUpgrade = false

    // SQLite matches an expression index only if the ORDER BY uses the
    // identical expression. Its only literal is a fixed enum value.
    private static let displayOrder = "kind = '\(HistoryEntry.Kind.draft.rawValue)' DESC, stamp DESC, id DESC"

    init(directory: URL, limits: Limits = Limits()) {
        self.directory = directory
        self.limits = limits
    }

    isolated deinit { close() }

    func close() {
        guard let database else { return }
        sqlite3_close_v2(database)
        self.database = nil
    }

    private func prepareDirectory() throws -> String {
        var folder = directory
        // Expand only the two system aliases used for temporary files. Do
        // not resolve a user-created link and then chmod its destination.
        var path = folder.path
        if path.hasPrefix("/var/") || path.hasPrefix("/tmp/") { path = "/private" + path }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC
        var fd = Darwin.open(path, flags)
        if fd < 0, errno == ENOENT {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            fd = Darwin.open(path, flags)
        }
        guard fd >= 0 else { throw HistoryError.unavailable }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & 0o700 == 0o700 else { throw HistoryError.unavailable }
        // Only the app's dedicated History directory may be tightened.
        // Never change the mode of an unrelated caller-supplied parent.
        if folder.lastPathComponent == "History", info.st_mode & 0o7777 != 0o700 {
            guard fchmod(fd, 0o700) == 0 else { throw HistoryError.unavailable }
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        return path
    }

    private func open() throws {
        guard database == nil else { return }
        let path = try prepareDirectory() + "/versions.sqlite"
        var handle: OpaquePointer?
        guard sqlite3_open_v2(path, &handle, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK,
              let handle else {
            sqlite3_close(handle)
            throw HistoryError.unavailable
        }
        database = handle
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
            sqlite3_busy_timeout(handle, 1_500)
            try execute("""
                PRAGMA auto_vacuum=INCREMENTAL;
                PRAGMA secure_delete=ON;
                PRAGMA synchronous=FULL;
                CREATE TABLE IF NOT EXISTS versions(
                    id INTEGER PRIMARY KEY AUTOINCREMENT, note TEXT NOT NULL, stamp REAL NOT NULL,
                    kind TEXT NOT NULL, title TEXT NOT NULL, snippet TEXT NOT NULL,
                    fingerprint TEXT NOT NULL, body BLOB NOT NULL
                );
                CREATE INDEX IF NOT EXISTS noteVersions ON versions(note, fingerprint);
                CREATE INDEX IF NOT EXISTS recent ON versions(stamp DESC);
                CREATE INDEX IF NOT EXISTS historyPage ON versions(\(Self.displayOrder));
                CREATE INDEX IF NOT EXISTS historyBudget ON versions(kind, length(body));
                CREATE TEMP TABLE editOrigins(id INTEGER PRIMARY KEY, authored REAL, restored INTEGER NOT NULL DEFAULT 0);
                CREATE TEMP TRIGGER forgetEdit AFTER DELETE ON main.versions
                BEGIN DELETE FROM editOrigins WHERE id=OLD.id; END;
                """)
            try upgradeHistory()
        } catch {
            sqlite3_close(handle)
            database = nil
            throw error
        }
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw HistoryError.unavailable }
    }

    private enum Value {
        case text(String), number(Double), integer(Int64), blob(Data)
    }

    private func query(_ sql: String, _ values: [Value] = [], row: (OpaquePointer) throws -> Void = { _ in }) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { throw HistoryError.unavailable }
        defer { sqlite3_finalize(statement) }
        let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, value) in values.enumerated() {
            let index = Int32(i + 1)
            let code: Int32 = switch value {
            case .text(let text): sqlite3_bind_text(statement, index, text, -1, copy)
            case .number(let number): sqlite3_bind_double(statement, index, number)
            case .integer(let number): sqlite3_bind_int64(statement, index, number)
            case .blob(let data): data.withUnsafeBytes { sqlite3_bind_blob64(statement, index, $0.baseAddress, UInt64(data.count), copy) }
            }
            guard code == SQLITE_OK else { throw HistoryError.unavailable }
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: try row(statement)
            case SQLITE_DONE: return
            default: throw HistoryError.unavailable
            }
        }
    }

    private func transaction(_ work: () throws -> Void) throws {
        try open()
        shouldReclaim = false
        try execute("BEGIN IMMEDIATE")
        do {
            try work()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
        if shouldReclaim { reclaimSpace(clear: false) }
    }

    // Space reclamation is maintenance. A committed delete remains successful
    // even if the disk cannot accommodate a rebuild of a legacy database.
    private func reclaimSpace(clear: Bool) {
        do {
            var unused: Int32 = 0
            try query("PRAGMA freelist_count") { unused = sqlite3_column_int($0, 0) }
            guard unused > 0, clear || unused >= 64 else { return }
            var mode: Int32 = 0
            try query("PRAGMA auto_vacuum") { mode = sqlite3_column_int($0, 0) }
            if mode == 0 {
                // Existing databases need one rebuild before incremental vacuum works.
                guard !attemptedVacuumUpgrade else { return }
                attemptedVacuumUpgrade = true
                try execute("PRAGMA auto_vacuum=INCREMENTAL; VACUUM")
            } else {
                try execute(clear ? "PRAGMA incremental_vacuum" : "PRAGMA incremental_vacuum(128)")
            }
        } catch {
            // SQLite can still reuse the free pages on subsequent writes.
        }
    }

    private func string(_ statement: OpaquePointer, _ i: Int32) -> String {
        sqlite3_column_text(statement, i).map { String(cString: $0) } ?? ""
    }

    private func unpack(_ row: OpaquePointer, at i: Int32) throws -> HistoryBody {
        guard let bytes = sqlite3_column_blob(row, i) else { throw HistoryError.unavailable }
        let compressed = NSData(bytes: bytes, length: Int(sqlite3_column_bytes(row, i)))
        let data = try compressed.decompressed(using: .lzfse)
        return try JSONDecoder().decode(HistoryBody.self, from: data as Data)
    }

    // Keep the validated comparison together with the original body only
    // for the current operation. Another process may modify any row.
    private typealias Verified = (body: HistoryBody, content: HistoryContent)

    private func decode(_ row: OpaquePointer, at i: Int32, matching key: String) throws -> Verified {
        try verified(unpack(row, at: i), matching: key)
    }

    private func verified(_ body: HistoryBody, matching key: String) throws -> Verified {
        guard let content = HistoryContent.verified(body, matching: key) else { throw HistoryError.unavailable }
        return (body, content)
    }

    private var draft: Value { .text(HistoryEntry.Kind.draft.rawValue) }

    // v0 embedded the process UUID in the note key. Keep it in a separate column
    // so a restored draft belongs to the right group without allowing another
    // process to confirm, retire or replace it. Upgrade metadata in bounded pages.
    private func upgradeHistory() throws {
        var version: Int32 = 0
        try query("PRAGMA user_version") { version = sqlite3_column_int($0, 0) }
        guard version < 9 else { return }
        try transaction {
            try query("PRAGMA user_version") { version = sqlite3_column_int($0, 0) }
            guard version < 9 else { return }
            try execute("PRAGMA user_version=9")
            // v8 and earlier folded U+00A0 into the plain-text key. Verify
            // before promoting those records to a key covering the original HTML.
            if version >= 4 { try upgradeIndex(legacySpacing: false, plainOnly: true) }
            if version == 8 { return }
            if version >= 3 { return try upgradeIndex(legacySpacing: version < 4, labelsOnly: version == 7) }
            // A checkpoint gets a fresh row ID. Preserve the authoring order
            // separately so overlapping writers cannot invert confirmations.
            try execute("ALTER TABLE versions ADD COLUMN sourceDraft INTEGER")
            if version < 2 {
                try execute("ALTER TABLE versions ADD COLUMN isSynced INTEGER NOT NULL DEFAULT 0")
                // The first preview recorded the label itself. Preserve its payload.
                try query("UPDATE versions SET kind=?, isSynced=1 WHERE kind=?",
                          [.text(HistoryEntry.Kind.local.rawValue), .text(HistoryEntry.Kind.synced.rawValue)])
            }
            try execute("UPDATE versions SET sourceDraft=id WHERE isSynced=1")
            guard version == 0 else { return try upgradeIndex(legacySpacing: true) }
            try execute("""
                ALTER TABLE versions ADD COLUMN owner TEXT;
                CREATE INDEX IF NOT EXISTS noteTime ON versions(note,id);
                """)
            let lookup = try prepareBodyLookup()
            defer { sqlite3_finalize(lookup) }
            var cursor: Int64 = 0
            while true {
                var page: [(Int64, String, String, Double)] = []
                try query("SELECT id,note,kind,stamp FROM versions WHERE id>? ORDER BY id LIMIT 64", [.integer(cursor)]) {
                    page.append((sqlite3_column_int64($0, 0), string($0, 1), string($0, 2), sqlite3_column_double($0, 3)))
                }
                guard !page.isEmpty else { break }
                for (rowID, oldKey, rawKind, stamp) in page {
                    cursor = rowID
                    // An unreadable entry must never be interpreted as blank.
                    guard let kind = HistoryEntry.Kind(rawValue: rawKind),
                          let body = try? candidate(rowID, using: lookup).body else { continue }
                    let content = HistoryContent(body)
                    if content.isEmpty {
                        try deleteRow(rowID)
                        continue
                    }
                    var note = oldKey
                    if kind == .draft {
                        let parts = oldKey.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
                        let owner = String(parts[0])
                        if parts.count == 2, UUID(uuidString: owner) != nil { note = String(parts[1]) }
                        try query("UPDATE versions SET owner=?,note=? WHERE id=?", [.text(owner), .text(note), .integer(rowID)])
                    }
                    let preview = content.preview
                    let hash = content.key(for: body)
                    try query("UPDATE versions SET fingerprint=?,title=?,snippet=? WHERE id=?",
                              [.text(hash), .text(preview.title), .text(preview.snippet), .integer(rowID)])
                    if kind != .draft {
                        try consolidate(rowID, note: note, kind: kind, stamp: stamp, key: hash, content: content)
                    }
                }
            }
        }
    }

    // v3 trimmed significant spaces, v5 could mislabel lists, and v6 missed
    // encoded white-space declarations. Upgrade the affected keys and previews
    // in one transaction without touching the compressed recovery payload.
    private func upgradeIndex(legacySpacing: Bool, labelsOnly: Bool = false, plainOnly: Bool = false) throws {
        var filter = legacySpacing ? "" : "AND fingerprint GLOB '\(plainOnly ? "p" : "h"):*'"
        // v7 already has stable fingerprints. Only an old generated bullet
        // in the cached title or snippet could need a display correction.
        if labelsOnly { filter += " AND (instr(title,'•') OR instr(snippet,'•'))" }
        var cursor: Int64 = 0
        while true {
            var changes: [(id: Int64, key: String, title: String, snippet: String)] = []
            let start = cursor
            try query("SELECT id,fingerprint,body FROM versions WHERE id>? \(filter) ORDER BY id LIMIT 64",
                      [.integer(cursor)]) { row in
                cursor = sqlite3_column_int64(row, 0)
                let stored = string(row, 1)
                guard let body = try? unpack(row, at: 2),
                      let index = HistoryContent.upgradedIndex(for: body, matching: stored, legacySpacing: legacySpacing),
                      !labelsOnly || index.key == stored else { return }
                changes.append((cursor, index.key, index.title, index.snippet))
            }
            if cursor == start { return }
            for change in changes {
                if labelsOnly {
                    try query("UPDATE versions SET title=?,snippet=? WHERE id=?",
                              [.text(change.title), .text(change.snippet), .integer(change.id)])
                } else {
                    try query("UPDATE versions SET fingerprint=?,title=?,snippet=? WHERE id=?",
                              [.text(change.key), .text(change.title), .text(change.snippet), .integer(change.id)])
                }
            }
        }
    }

    func prepareForLaunch(now: Date = .now) throws -> Bool {
        guard FileManager.default.fileExists(atPath: directory.appending(path: "versions.sqlite").path) else {
            return false
        }
        try transaction {
            try recoverDuplicateDrafts()
            try prune(now: now)
        }
        var pending = false
        try query("SELECT 1 FROM versions WHERE kind=? AND owner IS NOT ? LIMIT 1", [draft, .text(session)]) { _ in pending = true }
        return pending
    }

    // Drafts hide equivalent checkpoints in history. Before retention or
    // cleanup can remove that fallback, recover unreadable payloads using
    // only a verified equivalent from the same note. Never confirm a draft.
    private func recoverDuplicateDrafts(matching condition: String = "1", _ values: [Value] = []) throws {
        try repairDrafts(matching: """
            EXISTS (
                SELECT 1 FROM versions v WHERE v.note=d.note AND v.fingerprint=d.fingerprint AND v.id<>d.id
                    AND (\(condition))
            )
            """, values)
    }

    private func repairDrafts(matching condition: String, _ values: [Value]) throws {
        var damaged: [(Int64, String, String)] = []
        try query("""
            SELECT d.id,d.note,d.fingerprint,d.body FROM versions d
            WHERE d.kind=? AND (\(condition))
            """, [draft] + values) { row in
            let key = string(row, 2)
            guard (try? decode(row, at: 3, matching: key)) != nil else {
                damaged.append((sqlite3_column_int64(row, 0), string(row, 1), key))
                return
            }
        }
        for (rowID, note, key) in damaged {
            var fallback: Int64?
            try query("SELECT id,body FROM versions WHERE note=? AND fingerprint=? AND id<>? ORDER BY id DESC",
                      [.text(note), .text(key), .integer(rowID)]) { row in
                guard fallback == nil, (try? decode(row, at: 1, matching: key)) != nil else { return }
                fallback = sqlite3_column_int64(row, 0)
            }
            if let fallback {
                try query("UPDATE versions SET body=(SELECT body FROM versions WHERE id=?) WHERE id=?",
                          [.integer(fallback), .integer(rowID)])
            }
        }
    }

    func entries(limit: Int = 100, now: Date = .now, groupLimit: Int? = nil, for noteID: NoteID? = nil) throws -> [HistoryEntry] {
        guard limit > 0, (groupLimit ?? 1) > 0 else { return [] }
        try open()
        if lastPrune.map({ now.timeIntervalSince($0) >= 3600 }) ?? true {
            try transaction { try prune(now: now) }
        }
        var entries: [HistoryEntry] = []
        // Identical pending and saved versions share a row. Keep the separate
        // confirmation records so that a late acknowledgement is harmless.
        // Pick note IDs in display order before loading their full lists.
        // The ordered subquery must run before DISTINCT, including ties and
        // older drafts which take precedence over recent saved versions.
        let page = groupLimit == nil ? "" : """
            WHERE note IN (
                SELECT DISTINCT note FROM (
                    SELECT note FROM visible ORDER BY \(Self.displayOrder) LIMIT -1
                ) LIMIT ?
            )
            """
        // Scope the query before LIMIT, grouping and body decompression.
        // Renames keep their history and namesakes never share it.
        let scope = noteID == nil ? "" : "AND v.note=?"
        var parameters = [draft, draft]
        if let noteID { parameters.append(.text(noteID.rawValue)) }
        if let groupLimit { parameters.append(.integer(Int64(groupLimit))) }
        parameters.append(.integer(Int64(limit)))
        try query("""
            WITH visible AS NOT MATERIALIZED (
                SELECT id,stamp,kind,title,snippet,note,isSynced FROM versions v
                WHERE NOT EXISTS (
                    SELECT 1 FROM versions d WHERE d.note=v.note AND d.fingerprint=v.fingerprint
                        AND d.kind=? AND (v.kind<>? OR d.id>v.id)
                ) \(scope)
            )
            SELECT * FROM visible \(page) ORDER BY \(Self.displayOrder) LIMIT ?
            """, parameters) { row in
            guard let kind = HistoryEntry.Kind(rawValue: string(row, 2)) else { throw HistoryError.unavailable }
            entries.append(HistoryEntry(
                id: sqlite3_column_int64(row, 0),
                date: Date(timeIntervalSince1970: sqlite3_column_double(row, 1)),
                kind: kind == .local && sqlite3_column_int(row, 6) == 1 ? .synced : kind,
                title: string(row, 3), snippet: string(row, 4), note: string(row, 5)
            ))
        }
        return entries
    }

    func body(for id: Int64) throws -> HistoryBody {
        try verifiedVersion(id).body
    }

    private func verifiedVersion(_ id: Int64) throws -> Verified {
        let lookup = try prepareBodyLookup()
        defer { sqlite3_finalize(lookup) }
        let (body, key) = try candidate(id, using: lookup)
        return try verified(body, matching: key)
    }

    private func prepareBodyLookup() throws -> OpaquePointer {
        try open()
        var lookup: OpaquePointer?
        guard sqlite3_prepare_v2(database, "SELECT body,fingerprint FROM versions WHERE id=?", -1, &lookup, nil) == SQLITE_OK,
              let lookup else { throw HistoryError.unavailable }
        return lookup
    }

    // Only v0 migration can use a body without verifying its key first.
    private func candidate(_ id: Int64, using lookup: OpaquePointer) throws -> (body: HistoryBody, key: String) {
        // End each read transaction before the search yields to a pending save.
        defer { sqlite3_reset(lookup) }
        guard sqlite3_bind_int64(lookup, 1, id) == SQLITE_OK else { throw HistoryError.unavailable }
        switch sqlite3_step(lookup) {
        case SQLITE_ROW: return (try unpack(lookup, at: 0), string(lookup, 1))
        case SQLITE_DONE: throw HistoryError.missing
        default: throw HistoryError.unavailable
        }
    }

    // Leave the archive actor as soon as the version is verified. Preparing
    // a large list for display must not keep later draft writes waiting.
    @concurrent
    nonisolated func preview(for id: Int64) async throws -> (body: HistoryBody, text: String, display: String) {
        let version = try await body(for: id)
        try Task.checkCancellation()
        let text = version.displayText
        return (version, text, AppleNotesHTMLCodec.historyPreview(in: version.html, plainText: text))
    }

    /// Groups are paged independently of the number of versions within each group.
    func groups(matching query: String, limit: Int = 40) async throws -> [HistoryGroup] {
        guard limit > 0 else { return [] }
        let rows: [HistoryEntry]
        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            rows = try entries(limit: .max, groupLimit: limit)
        } else {
            rows = try await search(query, limit: .max, groupLimit: limit)
        }
        var positions: [String: Int] = [:]
        var result: [HistoryGroup] = []
        for row in rows {
            if let index = positions[row.note] {
                result[index].versions.append(row)
            } else if result.count < limit {
                positions[row.note] = result.count
                result.append(HistoryGroup(id: row.note, versions: [row]))
            }
        }
        return result
    }

    /// No plaintext full-text index. Only unpack the current candidate and give
    /// pending saves a turn during a long search. Never surface raw HTML or URLs.
    func search(_ query: String, limit: Int = 100, groupLimit: Int? = nil, for noteID: NoteID? = nil) async throws -> [HistoryEntry] {
        guard limit > 0, (groupLimit ?? 1) > 0 else { return [] }
        try Task.checkCancellation()
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return try entries(limit: limit, groupLimit: groupLimit, for: noteID) }
        let rows = try entries(limit: .max, for: noteID)
        let lookup = try prepareBodyLookup()
        defer { sqlite3_finalize(lookup) }
        var selected = Set<String>()
        var matches: [HistoryEntry] = []
        var examined = 0
        for entry in rows {
            try Task.checkCancellation()
            // Once a page is full, only older versions of its matching notes
            // can still contribute. Titles can change between versions.
            if let groupLimit, selected.count == groupLimit, !selected.contains(entry.note) { continue }
            if examined.isMultiple(of: 8) { await Task.yield() }
            examined += 1
            var match = entry
            if !entry.title.localizedStandardContains(term) {
                guard let (data, key) = try? candidate(entry.id, using: lookup) else { continue }
                let text = data.displayText
                // Skip parsing nonmatching HTML. Verify every body match
                // before copying a single character into a search result.
                guard let range = text.localizedStandardRange(of: term),
                      (try? verified(data, matching: key)) != nil else { continue }
                let preceding = text[..<range.lowerBound].suffix(13)
                let start = preceding.lastIndex(where: \.isNewline).map { text.index(after: $0) }
                let prefix = start.map { text[$0..<range.lowerBound] } ?? preceding.suffix(12)
                let suffix = text[range.lowerBound...].prefix(120).prefix(while: { !$0.isNewline })
                match.snippet = (start == nil && preceding.count > 12 ? "…" : "") + prefix + suffix
            }
            if groupLimit != nil { selected.insert(entry.note) }
            matches.append(match)
            if matches.count == limit { break }
        }
        return matches
    }

    // A preflight may already have checkpointed the seed. Move that history
    // with the live draft, without claiming another writer's active records.
    private func moveVersions(from oldID: NoteID, to id: NoteID) throws {
        guard oldID != id else { return }
        try query("UPDATE versions SET note=? WHERE note=? AND (owner=? OR owner IS NULL)",
                  [.text(id.rawValue), .text(oldID.rawValue), .text(session)])
    }

    func save(_ body: HistoryBody, for id: NoteID, kind: HistoryEntry.Kind,
              replacingDraft oldID: NoteID? = nil, now: Date = .now) throws {
        let content = HistoryContent(body)
        if content.isEmpty, kind != .draft { return }
        let key = content.key(for: body)
        let note = Value.text(id.rawValue)
        let stamp = now.timeIntervalSince1970
        try transaction {
            var checkpoint = kind != .draft
            var replacedDraft: Int64?
            if kind == .draft {
                if let oldID { try moveVersions(from: oldID, to: id) }
                var previous: [(Int64, String, Verified)] = []
                var unreadable: [Int64] = []
                try query("SELECT id,fingerprint,body FROM versions WHERE note=? AND owner=? AND kind=?",
                          [note, .text(session), draft]) {
                    let row = sqlite3_column_int64($0, 0)
                    let oldKey = string($0, 1)
                    if let old = try? decode($0, at: 2, matching: oldKey) {
                        previous.append((row, oldKey, old))
                    } else {
                        unreadable.append(row)
                    }
                }
                // A damaged record cannot participate in compaction or prevent
                // later edits from reaching disk. Leave it available for repair.
                for row in unreadable { try freezeDraft(row) }
                for (row, oldKey, old) in previous {
                    if previous.count == 1 && old.body.exactlyMatches(body) { return }
                    if oldKey == key || (!content.isEmpty && body.retainsText(of: old.body)) {
                        try removeVersion(row)
                    } else {
                        try checkpointDraft(row, for: id, as: .local, key: oldKey, content: old.content, now: now)
                        if previous.count == 1 && unreadable.isEmpty { replacedDraft = row }
                        checkpoint = true
                    }
                }
            }
            if !content.isEmpty {
                let preview = content.preview
                let compressed = try (JSONEncoder().encode(body) as NSData).compressed(using: .lzfse) as Data
                // An oversized preimage must be durable before overwriting Notes.
                // Reserve one exceptional checkpoint outside the ordinary budget,
                // replacing it atomically without evicting unrelated small versions.
                if kind != .draft, compressed.count > limits.bytes {
                    try expire("kind<>? AND length(body)>?", [draft, .integer(Int64(limits.bytes))])
                }
                try query("""
                    INSERT INTO versions(note,stamp,kind,title,snippet,fingerprint,body,owner,isSynced)
                    VALUES (?,?,?,?,?,?,?,?,?)
                    """, [note, .number(stamp), .text(kind.storedKind.rawValue), .text(preview.title),
                          .text(preview.snippet), .text(key), .blob(compressed), .text(session),
                          .integer(kind == .synced ? 1 : 0)])
                if kind != .draft {
                    try consolidate(sqlite3_last_insert_rowid(database), note: id.rawValue, kind: kind,
                                    stamp: stamp, key: key, content: content)
                } else if let replacedDraft {
                    try compactEdit(for: id, draftID: replacedDraft, latest: body, savedHTML: nil)
                }
            }
            if checkpoint { try prune(now: now, note: note) }
        }
    }

    /// Run inside the same transaction that establishes the latest preimage.
    /// Never thin across conflicts, removals, other writers, or clock rollback.
    private func consolidate(_ rowID: Int64, note: String, kind: HistoryEntry.Kind, stamp: Double,
                             key: String, content: HistoryContent) throws {
        let values: [Value] = [.text(note), .text(key), draft, .integer(rowID)]
        // Do not turn a conflict or deletion into an ordinary autosave that
        // could subsequently be thinned out as part of a typing burst.
        var priorAction: HistoryEntry.Kind?
        var restored = false
        var variants: [Int64] = []
        if kind == .original || kind == .local || kind == .synced {
            try query("""
                SELECT kind,v.id,sourceDraft,restored,EXISTS(
                    SELECT 1 FROM versions other WHERE other.note=v.note AND other.id>v.id AND other.id<?
                        AND other.kind<>? AND other.fingerprint<>v.fingerprint
                ) FROM versions v LEFT JOIN editOrigins USING(id)
                WHERE note=? AND fingerprint=? AND kind<>? AND v.id<?
                """, [.integer(rowID), draft] + values) {
                let previous = HistoryEntry.Kind(rawValue: string($0, 0))
                if previous != .original && previous != .local { priorAction = previous }
                // A -> B -> A moves A to the end during deduplication. It
                // must not then be mistaken for the middle of B -> A -> C.
                // A normal synced copy becoming a write guard is not an undo.
                // An in-flight write can be superseded before confirmation.
                // The only evidence of the reversal is then two identical
                // preimages separated by a different checkpoint.
                if sqlite3_column_int($0, 3) != 0 || sqlite3_column_int($0, 4) != 0 ||
                    (kind != .original && sqlite3_column_type($0, 2) == SQLITE_NULL) {
                    restored = true
                    if key.hasPrefix("p:") { variants.append(sqlite3_column_int64($0, 1)) }
                }
            }
        }
        if restored, priorAction == nil {
            // Notes can export the restored text with different wrappers.
            // Retain the exact earlier representation under its verified HTML key.
            if !variants.isEmpty, let current = try? body(for: rowID) {
                for oldID in variants {
                    guard let old = try? verifiedVersion(oldID), !old.body.exactlyMatches(current) else { continue }
                    let htmlKey = old.content.key(for: old.body, asPlain: false)
                    try query("""
                        UPDATE versions SET fingerprint=? WHERE id=? AND NOT EXISTS
                        (SELECT 1 FROM versions WHERE note=? AND fingerprint=? AND kind<>?)
                        """, [.text(htmlKey), .integer(oldID), .text(note), .text(htmlKey), draft])
                }
            }
            try query("INSERT INTO editOrigins(id,restored) VALUES (?,1) ON CONFLICT(id) DO UPDATE SET restored=1",
                      [.integer(rowID)])
        }
        try query("DELETE FROM versions WHERE note=? AND fingerprint=? AND kind<>? AND id<?", values)
        if let priorAction {
            try query("UPDATE versions SET kind=?, isSynced=0, sourceDraft=NULL WHERE id=?", [.text(priorAction.rawValue), .integer(rowID)])
            return
        }
        guard kind == .original || kind == .local || kind == .synced else { return }
        try thinTyping(rowID, note: note, kind: kind.storedKind, stamp: stamp, content: content)
    }

    private func thinTyping(_ rowID: Int64, note: String, kind: HistoryEntry.Kind, stamp: Double,
                            content: HistoryContent) throws {
        // The editor and Notes can supply different markup for the same
        // keystrokes. Keep the endpoints of each stream independently.
        var previous: [(id: Int64, stamp: Double)] = []
        var intervening: [Int64] = []
        var stopped = false
        try query("""
            SELECT v.id,COALESCE(authored,stamp),kind,fingerprint,owner,isSynced,restored
            FROM versions v LEFT JOIN editOrigins USING(id)
            WHERE note=? AND kind<>? AND v.id<? ORDER BY v.id DESC LIMIT 5
            """, [.text(note), draft, .integer(rowID)]) { row in
            guard !stopped, previous.count < 2 else { return }
            let rowKind = sqlite3_column_int(row, 5) == 1 ? .synced : HistoryEntry.Kind(rawValue: string(row, 2))
            let id = sqlite3_column_int64(row, 0)
            guard string(row, 4) == session, sqlite3_column_int(row, 6) == 0 else { stopped = true; return }
            if rowKind == kind, string(row, 3).hasPrefix(content.isPlain ? "p:" : "h:") {
                previous.append((id, sqlite3_column_double(row, 1)))
            } else if kind == .original && (rowKind == .local || rowKind == .synced) ||
                        kind == .local && rowKind == .original {
                intervening.append(id)
            } else { stopped = true }
        }
        guard previous.count == 2 else { return }
        let middle = previous[0], first = previous[1]
        guard first.stamp <= middle.stamp, middle.stamp <= stamp, stamp - first.stamp <= 60,
              let (a, start) = try? verifiedVersion(first.id), let (b, next) = try? verifiedVersion(middle.id),
              HistoryContent.redundantMiddle(start.visible, next.visible, content.visible) else { return }
        for id in intervening {
            guard let other = try? verifiedVersion(id).content,
                  other.visible == start.visible || other.visible == next.visible || other.visible == content.visible else { return }
        }
        if !content.isPlain {
            // Notes commonly wraps the first line in <h1>. Allow tail typing
            // only if the actual HTML changed by exactly the added text too.
            guard let c = try? body(for: rowID),
                  (b.extendsRichText(a) && c.extendsRichText(b)) ||
                  (b.extendsRichText(c) && a.extendsRichText(b)) else { return }
        }
        try expire("id=?", [.integer(middle.id)])
    }

    /// The only candidates are a superseded draft just checkpointed by save(),
    /// or a write guard after its matching confirmation survives retention.
    /// All checks and deletions run in the same transaction as the new endpoint.
    private func compactEdit(for id: NoteID, draftID: Int64, latest: HistoryBody, savedHTML: String?) throws {
        struct Point {
            let id: Int64
            let stamp: Double
            let kind: HistoryEntry.Kind
            let source: Int64?
        }
        var points: [Point] = []
        var stopped = false
        try query("""
            SELECT v.id,COALESCE(authored,stamp),kind,owner,isSynced,sourceDraft,restored
            FROM versions v LEFT JOIN editOrigins USING(id)
            WHERE note=? ORDER BY v.id DESC LIMIT 4
            """, [.text(id.rawValue)]) { row in
            guard !stopped, string(row, 3) == session,
                  let kind = HistoryEntry.Kind(rawValue: string(row, 2)),
                  kind == .original || kind == .local || (points.isEmpty && kind == .draft)
            else { stopped = true; return }
            let stamp = sqlite3_column_double(row, 1)
            // A restored version may anchor later edits, never be discarded
            // as an intermediate guard or as part of a normalized pair.
            let normalizedCopy = savedHTML != nil && points.count == 2 && kind == .local
            if sqlite3_column_int(row, 6) != 0 && (points.count == 1 || normalizedCopy) {
                stopped = true
                return
            }
            guard stamp <= (points.last?.stamp ?? stamp), (points.first?.stamp ?? stamp) - stamp <= 300
            else { stopped = true; return }
            points.append(Point(id: sqlite3_column_int64(row, 0), stamp: stamp,
                                kind: sqlite3_column_int(row, 4) == 1 ? .synced : kind,
                                source: sqlite3_column_type(row, 5) == SQLITE_NULL ? nil : sqlite3_column_int64(row, 5)))
        }
        guard points.count >= 3, points[1].id > draftID, points[2].id < draftID,
              let last = latest.simpleEditText else { return }
        let end = points[0], middle = points[1]
        var anchor = points[2]
        guard let mid = try? body(for: middle.id).simpleEditText else { return }
        if let savedHTML {
            guard end.kind == .synced, end.source == draftID, middle.kind == .original,
                  latest.html.sameUTF8(as: savedHTML) ||
                    AppleNotesHTMLCodec.simpleHistoryText(in: savedHTML)?.sameUTF8(as: last) == true else { return }
            // A demoted acknowledgement and its normalized Notes readback
            // may occupy two rows. Both must represent the same simple text.
            if anchor.kind == .local, anchor.source != nil {
                guard points.count == 4, let copy = try? body(for: anchor.id).simpleEditText,
                      copy.sameUTF8(as: mid) else { return }
                anchor = points[3]
            }
            // A local checkpoint can precede the very first write. It must
            // never take the place of the original imported from Notes.
            guard anchor.kind == .original else { return }
        } else {
            guard end.kind == .draft, middle.kind == .local, middle.source == nil else { return }
        }
        guard let first = try? body(for: anchor.id).simpleEditText,
              HistoryBody.canOmitMiddle(first, mid, last) else { return }
        try expire("id=?", [.integer(middle.id)])
        if anchor.id != points[2].id { try expire("id=?", [.integer(points[2].id)]) }
    }

    /// Keep the draft outside this writer's confirmations and retention budget.
    private func freezeDraft(_ row: Int64) throws {
        try query("UPDATE versions SET owner=? WHERE id=?", [.text(UUID().uuidString), .integer(row)])
    }

    private func checkpointDraft(_ row: Int64, for id: NoteID, as kind: HistoryEntry.Kind,
                                 key: String, content: HistoryContent, now: Date, acknowledged: Bool = false) throws {
        // A draft can outlive both the retention period and an identical
        // checkpoint. Give the replacement a fresh time and sequence before
        // deduplication and pruning. Reuse the compressed payload in SQLite.
        let stamp = now.timeIntervalSince1970
        try query("""
            INSERT INTO versions(note,stamp,kind,title,snippet,fingerprint,body,owner,isSynced,sourceDraft)
            SELECT note,?,?,title,snippet,fingerprint,body,owner,?,CASE WHEN ? THEN id END FROM versions
            WHERE id=? AND length(body)<=?
            """, [.number(stamp), .text(kind.storedKind.rawValue), .integer(kind == .synced ? 1 : 0),
                  .integer(acknowledged ? 1 : 0), .integer(row), .integer(Int64(limits.bytes))])
        if sqlite3_changes(database) == 0 {
            // An oversized *confirmed* copy cannot consume the unbounded
            // recovery allowance reserved for unique, unsaved content.
            if acknowledged { try removeVersion(row) }
            else { try freezeDraft(row) }
            return
        }
        let checkpoint = sqlite3_last_insert_rowid(database)
        // Retention starts now so even a very old draft survives retirement.
        // Compaction uses the time of the edit, including across clock changes.
        if kind == .local && !acknowledged {
            try query("INSERT INTO editOrigins(id,authored) SELECT ?,stamp FROM versions WHERE id=?",
                      [.integer(checkpoint), .integer(row)])
        }
        try deleteRow(row)
        try consolidate(checkpoint, note: id.rawValue, kind: kind, stamp: stamp, key: key, content: content)
    }

    private func currentDraft(for id: NoteID, matching expected: HistoryBody? = nil) throws
        -> (row: Int64, key: String, value: Verified, authored: Date)? {
        var record: (Int64, String, Verified, Date)?
        try query("SELECT id,fingerprint,body,stamp FROM versions WHERE note=? AND owner=? AND kind=?",
                  [.text(id.rawValue), .text(session), draft]) {
            let key = string($0, 1)
            guard let value = try? decode($0, at: 2, matching: key) else {
                throw HistoryError.damagedDraft
            }
            // A semantic history key must never authorize clearing newer input.
            if let expected, !value.body.exactlyMatches(expected) { return }
            record = (sqlite3_column_int64($0, 0), key, value, Date(timeIntervalSince1970: sqlite3_column_double($0, 3)))
        }
        return record
    }

    func confirm(_ body: HistoryBody, for id: NoteID, savedHTML: String? = nil, promotedTo: NoteID? = nil) throws {
        try transaction {
            let target = promotedTo ?? id
            let match = try currentDraft(for: id, matching: body)
            try moveVersions(from: id, to: target)
            guard let (row, key, value, authored) = match else { return }
            // Without an acknowledged Notes body this is only a dismissal
            // (for example, accepting the other side of a conflict).
            guard let savedHTML else {
                try removeVersion(row)
                return
            }
            // Keep the payload in SQLite. Promotion, acknowledgement and
            // retention either commit together or leave the draft intact.
            let now = Date()
            let lostQuote = AppleNotesHTMLCodec.lostQuoteStyle(submitted: body.html, saved: savedHTML)
            let note = Value.text(target.rawValue)
            var later = false
            var alreadyKept = false
            try query("""
                SELECT fingerprint,body FROM versions
                WHERE note=? AND isSynced=1 AND COALESCE(sourceDraft,id)>? LIMIT 1
                """, [note, .integer(row)]) { existing in
                later = true
                if string(existing, 0) == key, (try? decode(existing, at: 1, matching: key)) != nil {
                    alreadyKept = true
                }
            }
            if alreadyKept { try removeVersion(row); return }
            if !later {
                // A normal preimage write already replaces an identical
                // version. Any remaining local variant still needs protection.
                try query("""
                    UPDATE versions SET isSynced=0,sourceDraft=COALESCE(sourceDraft,id)
                    WHERE note=? AND isSynced=1
                    """, [note])
            }
            // A late reply carries the original edit date, not its arrival time.
            try checkpointDraft(row, for: target, as: lostQuote || later ? .local : .synced,
                                key: key, content: value.content, now: later ? authored : now, acknowledged: !lostQuote)
            try prune(now: now, note: note)
            if !lostQuote && !later && promotedTo == nil {
                try compactEdit(for: target, draftID: row, latest: value.body, savedHTML: savedHTML)
            }
        }
    }

    func retireDraft(for id: NoteID, as kind: HistoryEntry.Kind, now: Date = .now) throws {
        try transaction {
            if let (row, key, old, _) = try currentDraft(for: id) {
                try checkpointDraft(row, for: id, as: kind, key: key, content: old.content, now: now)
                try prune(now: now, note: .text(id.rawValue))
            }
        }
    }

    func remove(entry: Int64) throws {
        try transaction { try removeVersion(entry) }
    }

    // Even a confirmed or extended draft can be another session's last
    // readable copy. Use the note/fingerprint index on this per-edit path.
    private func removeVersion(_ entry: Int64) throws {
        try repairDrafts(matching: """
            d.id<>? AND (d.note,d.fingerprint)=(SELECT note,fingerprint FROM versions WHERE id=?)
            """, [.integer(entry), .integer(entry)])
        try deleteRow(entry)
    }

    private func deleteRow(_ entry: Int64) throws {
        try query("DELETE FROM versions WHERE id=?", [.integer(entry)])
    }

    // A page may contain only unconfirmed drafts, including drafts that
    // hide an equivalent saved version from the list.
    func hasSavedVersions() throws -> Bool {
        try open()
        var found = false
        try query("SELECT 1 FROM versions WHERE kind<>? LIMIT 1", [draft]) { _ in found = true }
        return found
    }

    func clearSavedVersions() throws {
        try transaction {
            try recoverDuplicateDrafts()
            try query("DELETE FROM versions WHERE kind<>?", [draft])
        }
        reclaimSpace(clear: true)
    }

    // Check only duplicates whose fallback is about to expire. Ordinary draft
    // writes and saves below the limits never inflate unrelated history bodies.
    private func expire(_ condition: String, _ values: [Value]) throws {
        try recoverDuplicateDrafts(matching: condition, values)
        try query("DELETE FROM versions WHERE \(condition)", values)
        if sqlite3_changes(database) > 0 { shouldReclaim = true }
    }

    private func prune(now: Date, note: Value? = nil) throws {
        if let note {
            var overCount = false
            try query("SELECT 1 FROM versions WHERE note=? AND kind<>? LIMIT 1 OFFSET ?",
                      [note, draft, .integer(Int64(limits.versions))]) { _ in overCount = true }
            if overCount {
                // Thin dense autosaves first. Retain the newest write guard even
                // after clock rollback and prefer the start of each editing minute
                // plus deliberate actions over redundant intermediate saves.
                try expire("""
                    id IN (
                        SELECT id FROM (
                            SELECT id,kind,isSynced,sourceDraft,MAX(CASE WHEN sourceDraft IS NULL THEN id END) OVER () AS newest,
                                ROW_NUMBER() OVER (PARTITION BY kind,CAST(stamp/60 AS INTEGER) ORDER BY id) AS sequence
                            FROM versions WHERE note=? AND kind<>?
                        ) ORDER BY id=newest DESC, isSynced DESC, (kind<>? OR sequence=1) DESC, COALESCE(sourceDraft,id) DESC
                        LIMIT -1 OFFSET ?)
                    """, [note, draft, .text(HistoryEntry.Kind.original.rawValue), .integer(Int64(limits.versions))])
            }
        }
        let cutoff = now.timeIntervalSince1970 - Double(limits.days) * 86400
        let age = [draft, Value.number(cutoff)]
        var expired = false
        try query("SELECT 1 FROM versions WHERE kind<>? AND stamp<? LIMIT 1", age) { _ in expired = true }
        if expired { try expire("kind<>? AND stamp<?", age) }
        var overBudget = false
        let budget = Value.integer(Int64(limits.bytes))
        try query("SELECT SUM(length(body)) FROM versions WHERE kind<>? AND length(body)<=?", [draft, budget]) {
            overBudget = sqlite3_column_int64($0, 0) > Int64(limits.bytes)
        }
        if overBudget {
            // An optional copy too large to fit beside the newest preimage
            // must not push every older version out of the running total.
            try expire("""
                id=(SELECT MAX(id) FROM versions WHERE kind<>? AND length(body)<=?) AND sourceDraft IS NOT NULL
                AND length(body) + COALESCE((
                    SELECT length(body) FROM versions WHERE kind<>? AND length(body)<=? AND sourceDraft IS NULL
                    ORDER BY id DESC LIMIT 1
                ), 0)>?
                """, [draft, budget, draft, budget, budget])
            // Protect the newest preimage, then keep acknowledged copies in
            // their original edit order, independent of reply latency.
            try expire("""
                id IN (
                    SELECT id FROM (
                        SELECT id, SUM(bytes) OVER (ORDER BY id=newest DESC, COALESCE(sourceDraft,id) DESC) AS used
                        FROM (
                            SELECT id, sourceDraft, length(body) AS bytes,
                                   MAX(CASE WHEN sourceDraft IS NULL THEN id END) OVER () AS newest
                            FROM versions WHERE kind<>? AND length(body)<=?
                        )
                    ) WHERE used>?)
                """, [draft, budget, budget])
        }
        lastPrune = now
    }
}
