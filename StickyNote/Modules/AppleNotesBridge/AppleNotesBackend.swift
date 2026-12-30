import AppKit
import Foundation

/// Production `NoteBackendProtocol` implementation bridging directly to macOS Apple Notes via JXA.
actor AppleNotesBackend: NoteBackendProtocol {
    private let runner: JXAScriptRunner
    private let permissionManager: NotesPermissionManager

    init(
        runner: JXAScriptRunner = JXAScriptRunner(),
        permissionManager: NotesPermissionManager = NotesPermissionManager()
    ) {
        self.runner = runner
        self.permissionManager = permissionManager
    }

    func checkPermission() async -> NotesPermissionState {
        await permissionManager.checkStatus(promptIfNeeded: false)
    }

    func prepareConnection(promptIfNeeded: Bool) async -> NotesPermissionState {
        await permissionManager.prepareConnection(promptIfNeeded: promptIfNeeded)
    }

    /// Gracefully terminates the persistent warm JXA worker when Notes.app quits or StickyNote terminates.
    func shutdownWorker() async {
        await runner.shutdownWorker()
    }

    func fetchFolders() async throws -> [NoteFolder] {
        let dtos: [AppleNotesFolderDTO] = try await runner.runWorkerJSON(
            operation: "fetchFolders",
            payload: EmptyScriptPayload()
        )
        return dtos.map { $0.toDomain() }
    }

    func fetchNoteSummaries(in folderID: NoteFolderID, isBackground: Bool) async throws -> [NoteSummary] {
        let dtos: [AppleNotesSummaryDTO] = try await runner.runWorkerJSON(
            operation: "fetchNoteSummaries",
            payload: FolderRequestPayload(folderID: folderID.rawValue),
            isBackground: isBackground
        )
        return dtos
            .map { $0.toDomain() }
            .sorted { $0.modifiedAt > $1.modifiedAt }
    }

    func fetchFolderNoteStates(in folderID: NoteFolderID) async throws -> [NoteID: Date] {
        let rawMap: [String: Double] = try await runner.runWorkerJSON(
            operation: "fetchFolderNoteStates",
            payload: FolderRequestPayload(folderID: folderID.rawValue),
            isBackground: true
        )
        return Self.modificationDates(rawMap, includeUnknown: true)
    }

    func fetchNoteContent(id: NoteID, in folderID: NoteFolderID?) async throws -> NoteContent {
        let dto: AppleNotesContentDTO = try await runner.runWorkerJSON(
            operation: "fetchNoteContent",
            payload: NoteIDRequestPayload(noteID: id.rawValue, folderID: folderID?.rawValue)
        )
        return dto.toDomain()
    }

    func fetchNoteModifiedDates(ids: [NoteID]) async throws -> [NoteID: Date] {
        guard !ids.isEmpty else { return [:] }
        let rawMap: [String: Double] = try await runner.runWorkerJSON(
            operation: "fetchNoteModifiedDates",
            payload: NoteIDsRequestPayload(noteIDs: ids.map(\.rawValue)),
            isBackground: true
        )
        return Self.modificationDates(rawMap, includeUnknown: false)
    }

    // Folder membership must survive a missing timestamp. An open editor
    // cannot use that timestamp as evidence of a newer body.
    private static func modificationDates(_ values: [String: Double], includeUnknown: Bool) -> [NoteID: Date] {
        var dates = Dictionary<NoteID, Date>(minimumCapacity: values.count)
        for (id, ms) in values where includeUnknown || ms > 0 {
            dates[NoteID(id)] = Date(timeIntervalSince1970: ms > 0 ? ms / 1000 : 0)
        }
        return dates
    }

    nonisolated static func requireCreationAccess(_ state: NotesPermissionState) throws {
        // A cancelled launch can return .unavailable before control comes back here.
        try Task.checkCancellation()
        switch state {
        case .authorized: break
        case .denied, .notDetermined: throw NoteBackendError.permissionDenied
        case .unavailable(let reason): throw NoteBackendError.hostAppUnavailable(reason)
        }
    }

    func createNoteWithRevision(
        in folderID: NoteFolderID,
        title: String,
        htmlBody: String,
        validateAccess: NoteAccessCheck? = nil
    ) async throws -> (summary: NoteSummary, htmlBody: String?, plainText: String?) {
        // Only an explicit create may restart Notes. Do this on the backend path so
        // the editor need not wait for launch or a full workspace refresh. The worker
        // validates this exact folder ID before making the note and never substitutes one.
        if NSRunningApplication.runningApplications(
            withBundleIdentifier: NotesPermissionManager.notesBundleIdentifier
        ).isEmpty {
            try await validateAccess?()
            try Self.requireCreationAccess(await prepareConnection(promptIfNeeded: false))
        }

        let effectiveBody = NoteContent.initialHTML(title: title, htmlBody: htmlBody)
        let dto: AppleNotesSummaryDTO = try await runner.runWorkerJSON(
            operation: "createNote",
            payload: CreateNoteRequestPayload(
                folderID: folderID.rawValue,
                htmlBody: effectiveBody,
                allowLocalQuoteFallback: true
            ),
            allowCrashRetry: false,
            beforeSend: validateAccess
        )
        let summary = dto.toDomain()
        if dto.quoteFlattened == true {
            try requireLocalQuotes(effectiveBody, dto.htmlBody, dto.plainText, summary.modifiedAt)
        }
        return (summary, dto.htmlBody, dto.plainText)
    }

    func updateNoteBody(
        id: NoteID, htmlBody: String, expectedModifiedAt: Date?, expectedHTMLBody: String?,
        expectedPlainText: String?, in folderID: NoteFolderID?, validateAccess: NoteAccessCheck? = nil
    ) async throws -> NoteRevision {
        try await submitBody(id: id, htmlBody: htmlBody, expectedModifiedAt: expectedModifiedAt,
                             expectedHTMLBody: expectedHTMLBody, expectedPlainText: expectedPlainText,
                             in: folderID, expectedAppendText: nil, validateAccess: validateAccess)
    }

    func appendNoteBody(_ original: NoteContent, htmlBody: String, expectedText: String,
                        in folderID: NoteFolderID, validateAccess: NoteAccessCheck? = nil) async throws -> NoteRevision {
        try await submitBody(id: original.id, htmlBody: htmlBody, expectedModifiedAt: original.modifiedAt,
                             expectedHTMLBody: original.htmlBody, expectedPlainText: original.plainText,
                             in: folderID, expectedAppendText: expectedText, validateAccess: validateAccess)
    }

    private func submitBody(
        id: NoteID, htmlBody: String, expectedModifiedAt: Date?, expectedHTMLBody: String?,
        expectedPlainText: String?, in folderID: NoteFolderID?, expectedAppendText: String?,
        validateAccess: NoteAccessCheck?
    ) async throws -> NoteRevision {
        guard let expectedModifiedAt, expectedModifiedAt.timeIntervalSince1970 > 0,
              let expectedHTMLBody else {
            throw NoteBackendError.scriptExecutionFailed(.resource("无法核对原文，已暂停写入。"))
        }
        guard ContentSafetyInspector().inspectHTML(expectedHTMLBody).isEditable else {
            throw NoteBackendError.noteProtected(id)
        }
        let dto: AppleNotesTimestampDTO = try await runner.runWorkerJSON(
            operation: "updateNoteBody",
            payload: UpdateNoteRequestPayload(
                noteID: id.rawValue, htmlBody: htmlBody,
                expectedModifiedAtMs: (expectedModifiedAt.timeIntervalSince1970 * 1000).rounded(),
                expectedHTMLBody: expectedHTMLBody, folderID: folderID?.rawValue,
                expectedPlainText: AppleNotesHTMLCodec.referenceBaseline(expectedHTMLBody, expectedPlainText),
                expectedAppendText: expectedAppendText,
                allowLocalQuoteFallback: expectedAppendText == nil
            ),
            allowCrashRetry: false,
            beforeSend: validateAccess
        )
        guard let savedBody = dto.htmlBody, dto.modifiedAtMs > 0 else {
            throw NoteBackendError.scriptExecutionFailed(.resource("无法确认写入结果。"))
        }
        if dto.quoteFlattened == true {
            try requireLocalQuotes(htmlBody, savedBody, dto.plainText, dto.date)
        }
        return NoteRevision(modifiedAt: dto.date, htmlBody: savedBody, plainText: dto.plainText)
    }

    private func requireLocalQuotes(_ submitted: String, _ saved: String?, _ text: String?, _ date: Date) throws {
        guard AppleNotesHTMLCodec.quoteLayout(submitted: submitted, saved: saved, text: text, modifiedAt: date) != nil else {
            throw NoteBackendError.scriptExecutionFailed(.readback(.quoteLost))
        }
    }

    func deleteNote(
        id: NoteID, in folderID: NoteFolderID?, expectedModifiedAt: Date?, expectedHTMLBody: String?,
        expectedPlainText: String?, expectedLocked: Bool
    ) async throws {
        try await runner.runWorkerVoid(
            operation: "deleteNote",
            payload: DeleteNoteRequestPayload(
                noteID: id.rawValue, folderID: folderID?.rawValue,
                expectedModifiedAtMs: expectedModifiedAt.map { ($0.timeIntervalSince1970 * 1000).rounded() },
                expectedHTMLBody: expectedHTMLBody,
                expectedPlainText: expectedPlainText, expectedLocked: expectedLocked
            )
        )
    }

    func moveNote(id: NoteID, to folderID: NoteFolderID, from sourceFolderID: NoteFolderID?) async throws {
        try await runner.runWorkerVoid(
            operation: "moveNote",
            payload: MoveNoteRequestPayload(
                noteID: id.rawValue,
                destinationFolderID: folderID.rawValue,
                folderID: sourceFolderID?.rawValue
            )
        )
    }

    func openInNotesApp(id: NoteID) async throws {
        try await runner.runWorkerVoid(
            operation: "openInNotesApp",
            payload: NoteIDRequestPayload(noteID: id.rawValue)
        )
    }
}
