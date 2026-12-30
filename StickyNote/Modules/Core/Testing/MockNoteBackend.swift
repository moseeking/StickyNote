#if DEBUG
import Foundation

/// In-memory actor implementation of `NoteBackendProtocol` for unit tests and SwiftUI previews.
actor MockNoteBackend: NoteBackendProtocol {
    nonisolated struct StoredNote: Sendable {
        var summary: NoteSummary
        var htmlBody: String
        var plainText: String
        var attachmentCount: Int

        mutating func setBody(_ html: String, text: String, at date: Date) {
            htmlBody = html
            plainText = text
            summary = summary.updating(title: MockNoteBackend.extractFirstLine(from: text),
                                       snippet: MockNoteBackend.extractSnippet(from: text),
                                       modifiedAt: date)
        }

        func checkVersion(_ date: Date?, html: String?, text: String?) throws {
            if date.map({ $0 != summary.modifiedAt }) == true ||
                html.map({ !$0.utf8.elementsEqual(htmlBody.utf8) }) == true ||
                AppleNotesHTMLCodec.referenceBaseline(html, text)
                    .map({ !$0.utf8.elementsEqual(plainText.utf8) }) == true {
                throw NoteBackendError.conflictDetected(summary.id, remoteModifiedAt: summary.modifiedAt)
            }
        }
    }

    private var permissionState: NotesPermissionState
    private var folders: [NoteFolder]
    private var notes: [NoteID: StoredNote]
    private var openedInNotesIDs: [NoteID] = []
    private var nextUpdateError: NoteBackendError?
    private var nextReadError: NoteBackendError?
    private var nextSavedHTML: String?

    /// Simulate Notes normalizing a successful write, including the next write baseline.
    func normalizeNextWrite(to html: String) { nextSavedHTML = html }
    private var updateAttempts = 0
    private var nextGeneratedID = 100
    private let includeHTMLDigests: Bool
    private var summaryFetchCount = 0
    private var folderStateProbeCount = 0
    private let beforeSummaryDelivery: (@Sendable (NoteFolderID) async -> Void)?
    private let beforeRead: (@Sendable () async -> Void)?
    private let beforeCreate: (@Sendable () async -> Void)?
    private let beforeUpdate: (@Sendable () async -> Void)?
    private let beforeUpdateDelivery: (@Sendable () async -> Void)?
    private let beforeCreateDelivery: (@Sendable (NoteID) async -> Void)?
    private let beforeDelete: (@Sendable () async -> Void)?

    init(
        permissionState: NotesPermissionState = .authorized,
        folders: [NoteFolder] = MockNoteBackend.defaultSampleFolders(),
        notes: [StoredNote] = MockNoteBackend.defaultSampleNotes(),
        includeHTMLDigests: Bool = true,
        beforeSummaryDelivery: (@Sendable (NoteFolderID) async -> Void)? = nil,
        beforeRead: (@Sendable () async -> Void)? = nil,
        beforeCreate: (@Sendable () async -> Void)? = nil,
        beforeUpdate: (@Sendable () async -> Void)? = nil,
        beforeUpdateDelivery: (@Sendable () async -> Void)? = nil,
        beforeCreateDelivery: (@Sendable (NoteID) async -> Void)? = nil,
        beforeDelete: (@Sendable () async -> Void)? = nil
    ) {
        self.includeHTMLDigests = includeHTMLDigests
        self.beforeSummaryDelivery = beforeSummaryDelivery
        self.beforeRead = beforeRead
        self.beforeCreate = beforeCreate
        self.beforeUpdate = beforeUpdate
        self.beforeUpdateDelivery = beforeUpdateDelivery
        self.beforeCreateDelivery = beforeCreateDelivery
        self.beforeDelete = beforeDelete
        self.permissionState = permissionState
        self.folders = folders
        self.notes = Dictionary(uniqueKeysWithValues: notes.map { ($0.summary.id, $0) })
    }

    func checkPermission() async -> NotesPermissionState {
        permissionState
    }

    func setPermissionState(_ state: NotesPermissionState) {
        permissionState = state
    }

    func fetchFolders() async throws -> [NoteFolder] {
        try requireAuthorization()
        let counts = notes.values.reduce(into: [NoteFolderID: Int]()) {
            $0[$1.summary.folderID, default: 0] += 1
        }
        return folders.map { folder in
            NoteFolder(id: folder.id, name: folder.name, accountName: folder.accountName,
                       isDefault: folder.isDefault, noteCount: counts[folder.id] ?? 0)
        }
    }

    func fetchNoteSummaries(in folderID: NoteFolderID, isBackground: Bool = false) async throws -> [NoteSummary] {
        try requireFolder(folderID)
        summaryFetchCount += 1
        let result = notes.values
            .filter { $0.summary.folderID == folderID }
            .map { stored in
                var row = stored.summary
                if !row.isLocked {
                    row.listedTextDigest = NoteContent.digest(stored.plainText)
                    row.listedHTMLDigest = includeHTMLDigests ? NoteContent.digest(stored.htmlBody) : nil
                }
                return row
            }
            .sorted { $0.modifiedAt > $1.modifiedAt }
        await beforeSummaryDelivery?(folderID)
        return result
    }

    func fetchFolderNoteStates(in folderID: NoteFolderID) async throws -> [NoteID: Date] {
        try requireFolder(folderID)
        folderStateProbeCount += 1
        var states: [NoteID: Date] = [:]
        for stored in notes.values where stored.summary.folderID == folderID {
            states[stored.summary.id] = stored.summary.modifiedAt
        }
        return states
    }

    private var nextReadDelivery: (@Sendable () async -> Void)?

    func delayNextReadDelivery(_ delivery: @escaping @Sendable () async -> Void) {
        nextReadDelivery = delivery
    }

    func failNextRead(with error: NoteBackendError) {
        nextReadError = error
    }

    func fetchNoteContent(id: NoteID, in folderID: NoteFolderID? = nil) async throws -> NoteContent {
        await beforeRead?()
        try requireAuthorization()
        if let error = nextReadError {
            nextReadError = nil
            throw error
        }
        let stored = try storedNote(id, in: folderID)
        let locked = stored.summary.isLocked
        let snapshot = NoteContent(id: id, title: stored.summary.title, htmlBody: locked ? "" : stored.htmlBody,
                                   plainText: locked ? "" : stored.plainText, attachmentCount: locked ? 0 : stored.attachmentCount,
                                   isLocked: locked, modifiedAt: stored.summary.modifiedAt)
        let delivery = nextReadDelivery
        nextReadDelivery = nil
        await delivery?()
        return snapshot
    }

    func fetchNoteModifiedDates(ids: [NoteID]) async throws -> [NoteID: Date] {
        try requireAuthorization()
        var dates: [NoteID: Date] = [:]
        for id in ids {
            dates[id] = notes[id]?.summary.modifiedAt
        }
        return dates
    }

    func createNote(in folderID: NoteFolderID, title: String, htmlBody: String) async throws -> NoteSummary {
        try await createNoteWithRevision(in: folderID, title: title, htmlBody: htmlBody).summary
    }

    func createNoteWithRevision(
        in folderID: NoteFolderID,
        title: String,
        htmlBody: String,
        validateAccess: NoteAccessCheck? = nil
    ) async throws -> (summary: NoteSummary, htmlBody: String?, plainText: String?) {
        await beforeCreate?()
        try await validateAccess?()
        try requireFolder(folderID)
        let body = nextSavedHTML ?? NoteContent.initialHTML(title: title, htmlBody: htmlBody)
        nextSavedHTML = nil
        let stored = insertNote(in: folderID, title: title, htmlBody: body, modifiedAt: Date())
        await beforeCreateDelivery?(stored.summary.id)
        return (stored.summary, body, stored.plainText)
    }

    func failNextUpdate(with error: NoteBackendError) {
        nextUpdateError = error
    }

    func recordedUpdateAttempts() -> Int { updateAttempts }

    func updateNoteBody(
        id: NoteID, htmlBody: String, expectedModifiedAt: Date? = nil, expectedHTMLBody: String? = nil,
        expectedPlainText: String? = nil, in folderID: NoteFolderID? = nil, validateAccess: NoteAccessCheck? = nil
    ) async throws -> NoteRevision {
        await beforeUpdate?()
        try await validateAccess?()
        updateAttempts += 1
        if let error = nextUpdateError {
            nextUpdateError = nil
            throw error
        }
        try requireAuthorization()
        var stored = try storedNote(id, in: folderID)
        if stored.summary.isLocked {
            throw NoteBackendError.noteLocked(id)
        }
        if stored.attachmentCount > 0 || !ContentSafetyInspector().inspectHTML(stored.htmlBody).isEditable {
            throw NoteBackendError.noteProtected(id)
        }
        try stored.checkVersion(expectedModifiedAt, html: expectedHTMLBody, text: expectedPlainText)
        let now = Date()
        let htmlBody = nextSavedHTML ?? htmlBody
        nextSavedHTML = nil
        let plainText = Self.stripHTMLTags(from: htmlBody)
        stored.setBody(htmlBody, text: plainText, at: now)
        notes[id] = stored
        await beforeUpdateDelivery?()
        return NoteRevision(modifiedAt: now, htmlBody: htmlBody, plainText: plainText)
    }

    func deleteNote(
        id: NoteID, in folderID: NoteFolderID? = nil, expectedModifiedAt: Date? = nil,
        expectedHTMLBody: String? = nil, expectedPlainText: String? = nil, expectedLocked: Bool = false
    ) async throws {
        await beforeDelete?()
        try requireAuthorization()
        let stored = try storedNote(id, in: folderID)
        guard stored.summary.isLocked == expectedLocked,
              !expectedLocked || (expectedModifiedAt != nil && folderID != nil && expectedHTMLBody == nil && expectedPlainText == nil) else {
            throw NoteBackendError.conflictDetected(id, remoteModifiedAt: stored.summary.modifiedAt)
        }
        try stored.checkVersion(expectedModifiedAt, html: expectedHTMLBody, text: expectedPlainText)
        notes.removeValue(forKey: id)
    }

    func moveNote(id: NoteID, to folderID: NoteFolderID, from sourceFolderID: NoteFolderID? = nil) async throws {
        try requireFolder(folderID)
        var stored = try storedNote(id, in: sourceFolderID)
        stored.summary = stored.summary.updating(modifiedAt: Date(), folderID: folderID)
        notes[id] = stored
    }

    func openInNotesApp(id: NoteID) async throws {
        try requireAuthorization()
        guard notes[id] != nil else {
            throw NoteBackendError.noteNotFound(id)
        }
        openedInNotesIDs.append(id)
    }

    /// Exposes recorded open requests for unit test assertions.
    func recordedOpenedNoteIDs() -> [NoteID] {
        openedInNotesIDs
    }

    /// Exposes summary fetch counts so tests can verify fast-path probes avoid full refreshes when possible.
    func recordedSummaryFetchCount() -> Int {
        summaryFetchCount
    }

    /// Exposes folder state probe counts for unit test assertions.
    func recordedFolderStateProbeCount() -> Int {
        folderStateProbeCount
    }

    func simulateLock(_ id: NoteID, locked: Bool, modifiedAt: Date? = nil) {
        guard var stored = notes[id] else { return }
        stored.summary = stored.summary.updating(modifiedAt: modifiedAt, isLocked: locked)
        notes[id] = stored
    }

    /// Simulates deleting a note directly inside Apple Notes (moving it to Recently Deleted).
    func simulateExternalDelete(id: NoteID) {
        notes.removeValue(forKey: id)
    }

    /// Simulates moving a note to another folder directly inside Apple Notes.
    func simulateExternalMove(id: NoteID, to folderID: NoteFolderID, modifiedAt: Date? = nil) {
        guard var stored = notes[id] else { return }
        stored.summary = stored.summary.updating(modifiedAt: modifiedAt, folderID: folderID)
        notes[id] = stored
    }

    /// Simulates a new note created directly inside Apple Notes (or synced from iCloud).
    @discardableResult
    func simulateExternalCreate(
        in folderID: NoteFolderID,
        title: String,
        htmlBody: String,
        modifiedAt: Date = Date()
    ) -> NoteSummary {
        insertNote(in: folderID, title: title, htmlBody: htmlBody, modifiedAt: modifiedAt).summary
    }

    private func insertNote(in folderID: NoteFolderID, title: String, htmlBody: String, modifiedAt: Date) -> StoredNote {
        nextGeneratedID += 1
        let noteID = NoteID("mock://note/\(nextGeneratedID)")
        let plainText = Self.stripHTMLTags(from: htmlBody)
        let resolvedTitle = title.isEmpty ? Self.extractFirstLine(from: plainText) : title
        let summary = NoteSummary(
            id: noteID,
            folderID: folderID,
            title: resolvedTitle,
            snippet: Self.extractSnippet(from: plainText),
            createdAt: modifiedAt,
            modifiedAt: modifiedAt,
            isLocked: false
        )
        let stored = StoredNote(summary: summary, htmlBody: htmlBody, plainText: plainText, attachmentCount: 0)
        notes[noteID] = stored
        return stored
    }

    /// Simulates deleting a folder directly inside Apple Notes.
    func simulateExternalDeleteFolder(id: NoteFolderID) {
        folders.removeAll { $0.id == id }
        notes = notes.filter { $0.value.summary.folderID != id }
    }

    /// Simulates an external edit arriving from iPhone or native Apple Notes.
    func simulateExternalEdit(id: NoteID, htmlBody: String, plainText: String? = nil, modifiedAt: Date = Date()) {
        guard var stored = notes[id] else { return }
        stored.setBody(htmlBody, text: plainText ?? Self.stripHTMLTags(from: htmlBody), at: modifiedAt)
        notes[id] = stored
    }

    private func requireFolder(_ folderID: NoteFolderID) throws {
        try requireAuthorization()
        guard folders.contains(where: { $0.id == folderID }) else {
            throw NoteBackendError.folderNotFound(folderID)
        }
    }

    private func storedNote(_ id: NoteID, in folderID: NoteFolderID?) throws -> StoredNote {
        guard let stored = notes[id], folderID == nil || stored.summary.folderID == folderID else {
            throw NoteBackendError.noteNotFound(id)
        }
        return stored
    }

    private var interruptNext = false

    /// Simulate the Notes worker stopping while its caller is still active.
    func interruptNextRequest() { interruptNext = true }

    private func requireAuthorization() throws {
        if interruptNext {
            interruptNext = false
            throw CancellationError()
        }
        if !permissionState.isAuthorized {
            throw NoteBackendError.permissionDenied
        }
    }

    private nonisolated static func stripHTMLTags(from html: String) -> String {
        // Simulate decoded plaintext including list markers and intentional
        // whitespace. Bridge tests use independent Apple Event fixtures.
        AppleNotesHTMLCodec.historyText(in: html).text
    }

    private nonisolated static func extractFirstLine(from text: String) -> String {
        text.split(separator: "\n", maxSplits: 1)
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private nonisolated static func extractSnippet(from text: String) -> String {
        let lines = text.split(separator: "\n").map(String.init)
        guard lines.count > 1 else { return "" }
        return lines.dropFirst().joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated static let sampleWorkspaceFolderID = NoteFolderID("mock://folder/stickynote")
    nonisolated static let sampleWorkFolderID = NoteFolderID("mock://folder/work")
    nonisolated static let sampleArchiveFolderID = NoteFolderID("mock://folder/archive")

    nonisolated static func defaultSampleFolders() -> [NoteFolder] {
        [
            NoteFolder(id: sampleWorkspaceFolderID, name: "StickyNote", accountName: "iCloud", isDefault: false, noteCount: 4),
            NoteFolder(id: sampleWorkFolderID, name: "工作灵感", accountName: "iCloud", isDefault: false, noteCount: 1),
            NoteFolder(id: sampleArchiveFolderID, name: "归档", accountName: "iCloud", isDefault: false, noteCount: 0),
        ]
    }

    nonisolated static func defaultSampleNotes() -> [StoredNote] {
        let now = Date()
        func sample(
            _ id: Int, _ title: String, _ lines: [String],
            created: TimeInterval, modified: TimeInterval,
            folder: NoteFolderID = sampleWorkspaceFolderID, markup: String? = nil,
            attachments: Int = 0, locked: Bool = false
        ) -> StoredNote {
            let summary = NoteSummary(
                id: NoteID("mock://note/\(id)"), folderID: folder, title: title,
                snippet: lines.joined(separator: " "), createdAt: now.addingTimeInterval(-created),
                modifiedAt: now.addingTimeInterval(-modified), isLocked: locked
            )
            let body = markup ?? lines.map { "<div>\($0)</div>" }.joined()
            return StoredNote(
                summary: summary,
                htmlBody: locked ? "" : "<div><h1>\(title)</h1></div>" + body,
                plainText: locked ? "" : ([title] + lines).joined(separator: "\n"),
                attachmentCount: attachments
            )
        }

        return [
            sample(1, "今日待办清单", ["☐ 核对液态玻璃主题对比度", "☑ 确认 M0 模块拆分"],
                   created: 7200, modified: 120),
            sample(2, "随手记 · 咖啡豆配方", ["浅烘埃塞水洗 15g，92°C 分三段注水"],
                   created: 14400, modified: 600, markup: "<div><b>浅烘埃塞水洗</b> 15g，92°C 分三段注水</div>"),
            sample(3, "含附件的会议记录", ["包含白板照片，应触发只读保护"],
                   created: 28800, modified: 1800, attachments: 2),
            sample(4, "银行卡与密钥（已加锁）", [], created: 86400, modified: 3600, locked: true),
            sample(5, "Q3 产品迭代想法", ["侧边便签支持多工作区一键切换"],
                   created: 50000, modified: 900, folder: sampleWorkFolderID),
        ]
    }
}
#endif
