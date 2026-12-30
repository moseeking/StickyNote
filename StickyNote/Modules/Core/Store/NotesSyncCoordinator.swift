import Foundation
import os

/// One writer per note. A failed Apple Event may have taken effect, so stop the queue
/// and hand the newest edit to the workspace before any other flush can resume.
@MainActor
final class NotesSyncCoordinator {
    struct Edit {
        let htmlBody: String
        let plainText: String?
        let folderID: NoteFolderID?
        let accessRevision: Int
        let token = UUID()
    }

    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.indie.mo.StickyNote",
                                    category: "NotesSync")

    // Only fixed categories go to the system log. Apple Event errors can
    // contain document text, so never interpolate the error or an identifier.
    private static func logPause(_ error: Error, expected: Date?) {
        switch error {
        case NoteBackendError.conflictDetected(_, let remote):
            if expected == remote {
                log.notice("Save paused: original content check failed at the same timestamp")
            } else {
                log.notice("Save paused: revision timestamp changed")
            }
        case NoteBackendError.interrupted:
            log.notice("Save paused: Notes request interrupted")
        case NoteBackendError.scriptExecutionFailed(.readback):
            log.notice("Save paused: Notes readback could not be verified")
        default:
            log.notice("Save paused: write not confirmed")
        }
    }

    private let backend: any NoteBackendProtocol
    private let history: NoteHistory?
    private let debounceDuration: Duration
    private var pending: [NoteID: Edit] = [:]
    // A paused edit is not writable, but still owns the original permission
    // and folder until the delete succeeds or newer input supersedes it.
    private var pausedForDeletion: [NoteID: Edit] = [:]
    private var editCounters: [NoteID: UInt64] = [:]
    private var confirmedDates: [NoteID: Date] = [:]
    private var confirmedBodies: [NoteID: String] = [:]
    private var confirmedText: [NoteID: String] = [:]
    private var scheduledTasks: [NoteID: Task<Void, Never>] = [:]
    private var inFlightTasks: [NoteID: Task<Date?, Error>] = [:]

    private(set) var accessRevision = 0
    private(set) var permissionDenied = false

    var onPendingStateChanged: ((Set<NoteID>) -> Void)?
    var onConfirmed: ((NoteID, NoteRevision, NoteQuoteLayout?, String) throws -> Void)?
    var onRejected: ((NoteID, Edit, Error) -> Void)?

    init(backend: any NoteBackendProtocol, debounceDuration: Duration = .milliseconds(350), history: NoteHistory? = nil) {
        self.backend = backend
        self.history = history
        self.debounceDuration = debounceDuration
    }

    func hasPendingSave(for noteID: NoteID) -> Bool {
        pending[noteID] != nil
    }

    func pendingEditToken(for noteID: NoteID) -> UUID? {
        pending[noteID]?.token
    }

    func editCounter(for noteID: NoteID) -> UInt64 {
        editCounters[noteID] ?? 0
    }

    var activePendingNoteIDs: Set<NoteID> { Set(pending.keys) }

    func recordConfirmedContent(_ content: NoteContent) {
        // Notes conceals a locked body. An actual empty string is still a
        // meaningful baseline for an unlocked note.
        recordConfirmedModifiedAt(content.modifiedAt, htmlBody: content.isLocked ? nil : content.htmlBody,
                                  plainText: content.isLocked ? nil : content.plainText, for: content.id)
    }

    func recordConfirmedModifiedAt(_ date: Date, htmlBody: String?, plainText: String? = nil, for noteID: NoteID) {
        guard !hasPendingSave(for: noteID), pausedForDeletion[noteID] == nil else { return }
        confirmedDates[noteID] = date
        confirmedBodies[noteID] = htmlBody
        confirmedText[noteID] = plainText
    }

    func confirmedVersion(for id: NoteID) -> (date: Date?, body: String?, text: String?) {
        (confirmedDates[id], confirmedBodies[id], confirmedText[id])
    }

    func forgetRevision(for noteID: NoteID) {
        guard !hasPendingSave(for: noteID), pausedForDeletion[noteID] == nil else { return }
        editCounters[noteID] = nil
        confirmedDates[noteID] = nil
        confirmedBodies[noteID] = nil
        confirmedText[noteID] = nil
    }

    // A new grant must not revive edits queued before or during a denial.
    // A connection timeout alone does not change the user's permission.
    func observeAccess(_ state: NotesPermissionState) {
        guard state == .authorized || state == .denied else { return }
        let denied = state == .denied
        guard permissionDenied != denied else { return }
        permissionDenied = denied
        accessRevision += 1
    }

    func scheduleSave(
        noteID: NoteID, htmlBody: String, plainText: String? = nil,
        expectedModifiedAt: Date? = nil, folderID: NoteFolderID? = nil,
        originalAccessRevision: Int? = nil
    ) {
        if confirmedDates[noteID] == nil { confirmedDates[noteID] = expectedModifiedAt }
        // Coalesced typing cannot renew a revoked grant. Keep the first
        // revision until this queue is confirmed or handed back for review.
        let previous = pausedForDeletion.removeValue(forKey: noteID) ?? pending[noteID]
        let access = previous?.accessRevision ?? originalAccessRevision ?? accessRevision
        editCounters[noteID, default: 0] &+= 1
        pending[noteID] = Edit(htmlBody: htmlBody, plainText: plainText,
                               folderID: previous?.folderID ?? folderID, accessRevision: access)
        onPendingStateChanged?(activePendingNoteIDs)
        armDebounceTask(for: noteID)
    }

    private func armDebounceTask(for noteID: NoteID) {
        scheduledTasks[noteID]?.cancel()
        let delay = debounceDuration
        scheduledTasks[noteID] = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, !Task.isCancelled else { return }
            scheduledTasks[noteID] = nil
            // The shared writer delivers success or the rejected edit exactly once.
            _ = try? await executeSerializedWrite(for: noteID, respectDebounce: true)
        }
    }

    @discardableResult
    func flush(noteID: NoteID) async throws -> Date? {
        scheduledTasks.removeValue(forKey: noteID)?.cancel()
        return try await executeSerializedWrite(for: noteID, respectDebounce: false)
    }

    func flushAllDetailed() async -> (updatedDates: [NoteID: Date], errors: [NoteID: Error]) {
        var updatedDates: [NoteID: Date] = [:]
        var errors: [NoteID: Error] = [:]
        // Pick up edits that arrived while draining other notes, without waiting indefinitely.
        for _ in 0..<3 where !pending.isEmpty {
            for id in activePendingNoteIDs {
                if Task.isCancelled { return (updatedDates, errors) }
                do {
                    if let date = try await flush(noteID: id) {
                        updatedDates[id] = date
                        errors[id] = nil
                    }
                } catch {
                    errors[id] = error
                }
            }
        }
        return (updatedDates, errors)
    }

    @discardableResult
    func flushAll() async -> [NoteID: Date] {
        await flushAllDetailed().updatedDates
    }

    func cancelPendingSave(for noteID: NoteID) {
        scheduledTasks.removeValue(forKey: noteID)?.cancel()
        inFlightTasks.removeValue(forKey: noteID)?.cancel()
        pausedForDeletion[noteID] = nil
        if pending.removeValue(forKey: noteID) != nil { onPendingStateChanged?(activePendingNoteIDs) }
        forgetRevision(for: noteID)
    }

    enum DeletionPauseResult {
        case paused
        case newerEditArrived
    }

    /// Cancels any scheduled debounce timer for `expectedToken`, waits for an already-dispatched write
    /// to settle so it cannot race the deletion preflight read, and removes only `expectedToken` for
    /// rollback — immediately aborting without touching the queue if any newer edit arrives while waiting.
    func pauseForDeletion(
        for noteID: NoteID,
        expectedToken: UUID?,
        expectedCounter: UInt64,
        hasNewEditorEdit: () -> Bool
    ) async -> DeletionPauseResult {
        func hasNewerEdit() -> Bool {
            if editCounter(for: noteID) != expectedCounter || hasNewEditorEdit() {
                return true
            }
            if let current = pending[noteID], current.token != expectedToken {
                return true
            }
            return false
        }
        func rearmIfNeeded() {
            if pending[noteID] != nil, scheduledTasks[noteID] == nil, inFlightTasks[noteID] == nil {
                armDebounceTask(for: noteID)
            }
        }
        guard !hasNewerEdit() else {
            return .newerEditArrived
        }
        if inFlightTasks[noteID] == nil {
            scheduledTasks.removeValue(forKey: noteID)?.cancel()
        }
        while let inFlight = inFlightTasks[noteID] {
            _ = try? await inFlight.value
            if hasNewerEdit() {
                rearmIfNeeded()
                return .newerEditArrived
            }
        }
        guard !hasNewerEdit() else {
            rearmIfNeeded()
            return .newerEditArrived
        }
        if let remaining = pending[noteID] {
            guard remaining.token == expectedToken else {
                rearmIfNeeded()
                return .newerEditArrived
            }
            scheduledTasks.removeValue(forKey: noteID)?.cancel()
            pausedForDeletion[noteID] = pending.removeValue(forKey: noteID)
            onPendingStateChanged?(activePendingNoteIDs)
        }
        return .paused
    }

    /// New input consumes the paused edit even if that input has already
    /// finished saving. Never re-queue an older snapshot over it.
    func finishDeletion(for noteID: NoteID, restore: Bool) {
        guard let edit = pausedForDeletion.removeValue(forKey: noteID), restore else { return }
        pending[noteID] = edit
        onPendingStateChanged?(activePendingNoteIDs)
        armDebounceTask(for: noteID)
    }

    func cancelAll() {
        // A final quit also invalidates buffered edits still waiting for
        // their real Notes ID. A late receipt may migrate, never send, them.
        accessRevision += 1
        pausedForDeletion.removeAll()
        for id in activePendingNoteIDs { cancelPendingSave(for: id) }
    }

    private func executeSerializedWrite(for id: NoteID, respectDebounce: Bool) async throws -> Date? {
        var lastDate: Date?
        while let edit = pending[id] {
            if let task = inFlightTasks[id] {
                lastDate = try await task.value
                continue
            }
            if respectDebounce, scheduledTasks[id] != nil { break }
            let date = confirmedDates[id]
            let body = confirmedBodies[id]
            let text = confirmedText[id]
            let task = Task<Date?, Error> { @MainActor [weak self, backend, history] in
                guard !Task.isCancelled else { return nil }
                do {
                    if let history {
                        // Never take a freshly fetched body as permission to overwrite it.
                        guard let body, date != nil else { throw NoteBackendError.scriptExecutionFailed(.resource("缺少原始版本，请核对后再保存。")) }
                        try await history.protect(HistoryBody(body, text ?? ""), for: id, kind: .original)
                        try Task.checkCancellation()
                    }
                    guard self?.permissionDenied == false, self?.accessRevision == edit.accessRevision else {
                        throw NoteBackendError.scriptExecutionFailed(.resource("备忘录访问权限已变化，请重新核对版本。"))
                    }
                    let saved = try await backend.request {
                        try await $0.updateNoteBody(
                            id: id, htmlBody: edit.htmlBody, expectedModifiedAt: date, expectedHTMLBody: body,
                            expectedPlainText: text, in: edit.folderID, validateAccess: nil
                        )
                    }
                    guard let self, !Task.isCancelled else { return nil }
                    let quotes = try AppleNotesHTMLCodec.verifyBlockStyles(
                        submitted: edit.htmlBody, saved: saved.htmlBody, text: saved.plainText,
                        modifiedAt: saved.modifiedAt, previousHTML: body
                    )
                    // Publish the new baseline before releasing any concurrent flush waiters.
                    confirmedDates[id] = saved.modifiedAt
                    confirmedBodies[id] = saved.htmlBody
                    confirmedText[id] = saved.plainText ?? edit.plainText
                    if pending[id]?.token == edit.token {
                        history?.confirm(HistoryBody(edit.htmlBody, edit.plainText ?? ""), for: id,
                                         savedHTML: saved.htmlBody)
                    }
                    if pending[id]?.token == edit.token { pending[id] = nil }
                    inFlightTasks[id] = nil
                    onPendingStateChanged?(activePendingNoteIDs)
                    try onConfirmed?(id, saved, quotes, edit.htmlBody)
                    return saved.modifiedAt
                } catch {
                    guard let self, !Task.isCancelled else { return nil }
                    scheduledTasks.removeValue(forKey: id)?.cancel()
                    inFlightTasks[id] = nil
                    let latest = pending.removeValue(forKey: id) ?? edit
                    onPendingStateChanged?(activePendingNoteIDs)
                    Self.logPause(error, expected: date)
                    onRejected?(id, latest, error)
                    throw error
                }
            }
            inFlightTasks[id] = task
            lastDate = try await task.value
        }
        return lastDate
    }
}
