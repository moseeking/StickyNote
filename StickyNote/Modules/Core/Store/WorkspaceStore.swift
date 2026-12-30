import AppKit
import Foundation
import Observation

nonisolated enum NoteRemoval { case archive, delete }

/// Central `@MainActor @Observable` workspace coordinator injected into SwiftUI via `@Environment`.
///
/// Views read observable state directly and trigger explicit user intents; all backend persistence
/// flows through `NoteBackendProtocol` and `NotesSyncCoordinator`, with LRU content caching,
/// centralized batched bidirectional freshness checks, and non-destructive conflict draft storage.
@MainActor
@Observable
final class WorkspaceStore {
    let history: NoteHistory?
    private static let maxCachedContentEntries = 32

    // A successful read can already be in transit when the system revokes
    // access. Do not let it reauthorize the store or an attached agent.
    @ObservationIgnored private var accessRevision = 0
    private(set) var permissionState: NotesPermissionState = .notDetermined {
        didSet {
            // Flush the 140ms editor buffer under the previous grant. On
            // both sides of a denial, only committed text belongs in it.
            if permissionState == .denied && oldValue != .denied ||
                permissionState == .authorized && syncCoordinator.permissionDenied {
                commitPendingEditorEdits()
            }
            syncCoordinator.observeAccess(permissionState)
            if !permissionState.isAuthorized {
                accessRevision += 1
                refreshGeneration += 1
            }
        }
    }
    private(set) var folders: [NoteFolder] = []
    private(set) var activeFolderID: NoteFolderID?
    private(set) var archiveFolderID: NoteFolderID?
    // Membership, ID and order changes go through notes. In-place edits to an
    // existing row keep its index and still notify observers of noteRows.
    private var noteRows: [WorkspaceNote] = []
    private(set) var notes: [WorkspaceNote] {
        get { noteRows }
        set {
            noteRows = newValue
            rebuildNoteIndex()
        }
    }
    private(set) var pendingSaveNoteIDs: Set<NoteID> = []
    private(set) var isLoadingFolders = false
    private(set) var isLoadingNotes = false
    private(set) var isSwitchingWorkspace = false
    private(set) var lastError: AppMessage?
    var lastErrorMessage: String? { lastError?.text }
    private(set) var lastErrorNoteID: NoteID?
    private(set) var lastErrorRevision = UUID()
    // Summary refreshes and other windows can clear the global banner.
    // Keep unverified pages fenced until an actual body is accepted.
    private(set) var unverifiedReads: [NoteID: NoteBackendError] = [:]
    private(set) var lastLoadErrorRevision: UUID?
    private(set) var lastSyncedAt: Date?

    /// Tracks external modification dates seen during refreshes so open editors can reload if needed.
    private(set) var externalChangeRevisions: [NoteID: Date] = [:]

    /// Preserves unsaved local drafts when OCC detects an external edit in Apple Notes so local text
    /// survives deck collapse, switching apps to inspect Apple Notes, or switching notes.
    private(set) var conflictedDrafts: [NoteID: ConflictedNoteDraft] = [:]

    @ObservationIgnored
    private let backend: any NoteBackendProtocol
    @ObservationIgnored
    private let metadataStore: any NoteMetadataStoreProtocol
    @ObservationIgnored
    private let syncCoordinator: NotesSyncCoordinator
    @ObservationIgnored
    private var contentCache: [NoteID: NoteContent] = [:]
    @ObservationIgnored
    private var prefetchedOnly: Set<NoteID> = []
    // Keep the reviewed body for history and deletion checks. A date different
    // from the current row also means its summary awaits a verified read.
    @ObservationIgnored private var stalePreviews: [NoteID: Date] = [:]
    @ObservationIgnored private var verifiedSummaryRevision = 0
    // Only preimages requested for a currently displayed cache entry hold
    // that workspace open. An unrelated history failure is not a blocker.
    @ObservationIgnored private var stagedExternalVersions = Set<NoteID>()
    // The LRU can drop full bodies, but previously seen notes still need
    // a same-second deletion check. Never use this digest to authorize a save.
    private enum EvictedRevision {
        case page(html: Data, text: Data?)
        case listing(NoteSummary)

        init(html: String, text: String?) {
            self = .page(html: NoteContent.digest(html), text: text.map(NoteContent.digest))
        }

        func matches(_ content: NoteContent) -> Bool {
            switch self {
            case .listing(let row):
                return row.modifiedAt == content.modifiedAt && row.title.utf8.elementsEqual(content.title.utf8)
                    && row.listedTextDigest == NoteContent.digest(content.plainText)
                    && row.listedHTMLDigest == NoteContent.digest(content.htmlBody)
            case .page(let html, let text):
                guard html == NoteContent.digest(content.htmlBody) else { return false }
                return text.map { $0 == NoteContent.digest(content.plainText) } ?? true
            }
        }
    }
    @ObservationIgnored
    private var evictedRevisions: [NoteID: EvictedRevision] = [:]
    @ObservationIgnored
    private var contentCacheOrder: [NoteID] = []
    private struct ContentLoad {
        let task: Task<NoteContent, Error>
        var summaryChanged = false
        var lockObserved = false
        var deferredReview: NoteContent?

        func supersedes(_ content: NoteContent?) -> Bool {
            summaryChanged || (lockObserved && content?.isLocked != true)
        }

        func cancel() { task.cancel() }
    }
    @ObservationIgnored
    private var inFlightContentLoads: [NoteID: ContentLoad] = [:]
    @ObservationIgnored
    private var pendingEditCommitters: [UUID: (noteID: NoteID, isDirty: @MainActor () -> Bool, commit: @MainActor () -> Void)] = [:]
    private var openEditorRegistrations: [UUID: NoteID] = [:]
    var hasOpenEditors: Bool { !openEditorRegistrations.isEmpty }
    @ObservationIgnored
    private var pendingDraftTasks: [NoteID: Task<NoteID?, Never>] = [:]
    private struct BufferedDraftEdit {
        let htmlBody: String
        let title: String?
        let snippet: String?
        let plainText: String?
        let accessRevision: Int
    }
    @ObservationIgnored
    private var pendingDraftEdits: [NoteID: BufferedDraftEdit] = [:]
    @ObservationIgnored
    private var draftDeletionGrants: [NoteID: Int] = [:]
    @ObservationIgnored
    private var decisionsInProgress: Set<NoteID> = []
    private var removalsInProgress: Set<NoteID> = []
    // Only retained while a deletion is waiting for its local backup. Compare
    // each side of creation with its own snapshot, since Notes normalizes HTML.
    private struct RemovalPromotion {
        let before: NoteContent
        let after: NoteContent
        let editCounter: UInt64
    }
    @ObservationIgnored
    private var removalPromotions: [NoteID: RemovalPromotion] = [:]
    @ObservationIgnored
    private var promotedDraftOrigins: [NoteID: NoteID] = [:]
    @ObservationIgnored
    private var promotedDraftTargets: [NoteID: NoteID] = [:]
    @ObservationIgnored
    var onDraftCreationFailed: (() -> Void)?
    enum EditorReturn { case pointer, focus }
    @ObservationIgnored private var settledEditorChecks: [NoteID: Task<Void, Never>] = [:]
    @ObservationIgnored var shouldRecheckEditor: (EditorReturn) -> Bool = { _ in false }
    @ObservationIgnored
    var hasAgentAccess: () -> Bool = { false }
    @ObservationIgnored
    var onDraftNotePromoted: ((NoteID, NoteID) -> Void)?
    /// Let the deck finish preparing a surface before the synchronous switch.
    @ObservationIgnored
    var onPrepareWorkspaceSwitch: (() async -> Void)?
    /// The destination is loaded and the old rows are still mounted.
    @ObservationIgnored
    var onWillSwitchWorkspace: (() -> Void)?
    /// Only confirmed user actions have an outgoing paper to animate.
    @ObservationIgnored
    var onWillRemoveNote: ((NoteID, NoteRemoval) -> Void)?
    @ObservationIgnored
    private var refreshGeneration = 0
    @ObservationIgnored
    private var activeRefreshCount = 0
    @ObservationIgnored
    private var folderLoadGeneration = 0
    @ObservationIgnored
    private var switchGeneration = 0
    @ObservationIgnored
    private var lastWorkspaceProbeAt: Date?
    @ObservationIgnored
    private var isProbingWorkspaceChanges = false
    @ObservationIgnored
    private var needsFollowUpWorkspaceProbe = false
    private var recheckAfterNotes = false
    @ObservationIgnored private var unchangedProbes = 0
    @ObservationIgnored private var editorProbeIndex = 0
    @ObservationIgnored
    private var noteIndexByID: [NoteID: Int] = [:]

    /// O(1) lookup of a workspace note by ID (avoids O(N) scans across editors and floating panels).
    func note(for id: NoteID) -> WorkspaceNote? {
        // Observe the collection even on a miss, so a newly arrived note refreshes its view.
        let rows = noteRows
        guard let index = noteIndexByID[id] else { return nil }
        return rows[index]
    }

    var activeFolder: NoteFolder? {
        guard let activeFolderID else { return nil }
        return folders.first { $0.id == activeFolderID }
    }

    /// Colour that will be assigned to the next newly torn/created sticky note.
    var nextNewNoteColor: NoteColor {
        notes.first?.color.next() ?? .yellow
    }

    init(
        backend: any NoteBackendProtocol,
        metadataStore: any NoteMetadataStoreProtocol,
        debounceDuration: Duration = .milliseconds(350),
        history: NoteHistory? = nil
    ) {
        self.history = history
        self.backend = backend
        self.metadataStore = metadataStore
        self.syncCoordinator = NotesSyncCoordinator(
            backend: backend,
            debounceDuration: debounceDuration,
            history: history
        )
        self.syncCoordinator.onPendingStateChanged = { [weak self] activeIDs in
            guard let self, self.pendingSaveNoteIDs != activeIDs else { return }
            self.pendingSaveNoteIDs = activeIDs
        }
        self.syncCoordinator.onConfirmed = { [weak self] id, saved, quotes, submitted in
            guard let self else { return }
            recordListReceipt(for: id, submitted: submitted, saved: saved)
            setQuoteLayout(quotes, for: id)
            try acceptEditorReceipt(saved, for: id, submitted: submitted)
        }
        self.syncCoordinator.onRejected = { [weak self] id, edit, error in
            self?.preserveRejectedEdit(edit, for: id, error: error)
        }
    }

    /// Configures initial workspace and archive folder selections restored from `AppSettings`.
    func configureFolders(workspaceFolderID: NoteFolderID?, archiveFolderID: NoteFolderID?) {
        self.activeFolderID = workspaceFolderID
        if let workspaceFolderID, archiveFolderID == workspaceFolderID {
            self.archiveFolderID = nil
        } else {
            self.archiveFolderID = archiveFolderID
        }
    }

    /// Updates the archive destination folder without reloading the active workspace.
    func setArchiveFolder(_ folderID: NoteFolderID?) {
        if let folderID, folderID == activeFolderID {
            archiveFolderID = nil
        } else {
            archiveFolderID = folderID
        }
    }

    // MARK: - Open Editor & Pending Encode Coordination

    /// Registers a mounted editor's synchronous HTML-encode committer so quit, workspace switch,
    /// detach-to-floating, and Open in Notes never miss edits buffered inside a 140ms encode debounce.
    func registerPendingEditCommitter(
        for noteID: NoteID,
        token: UUID,
        isDirty: @escaping @MainActor () -> Bool = { false },
        commit: @escaping @MainActor () -> Void
    ) {
        pendingEditCommitters[token] = (noteID: resolvedNoteID(for: noteID), isDirty: isDirty, commit: commit)
    }

    /// Unregisters a previously registered pending-edit committer.
    func unregisterPendingEditCommitter(token: UUID) {
        pendingEditCommitters.removeValue(forKey: token)
    }

    /// Synchronously drains debounced editor HTML snapshots into `NotesSyncCoordinator`.
    func commitPendingEditorEdits(for noteID: NoteID? = nil) {
        let target = noteID.map { resolvedNoteID(for: $0) }
        let matching = pendingEditCommitters.values.filter { entry in
            target == nil || entry.noteID == target
        }
        for entry in matching {
            entry.commit()
        }
    }

    /// AppDelegate schedules one batched probe for the deck and all mounted editors.
    func registerOpenEditor(noteID: NoteID, token: UUID) {
        let noteID = resolvedNoteID(for: noteID)
        // One mounted editor reuses its token while changing notes. A
        // freshness check may already have removed the previous cache entry.
        if let previous = openEditorRegistrations.updateValue(noteID, forKey: token), previous != noteID {
            releaseUnusedRevision(for: previous)
        }
    }

    /// Stop pinning the revision when its last editor unmounts.
    func unregisterOpenEditor(token: UUID) {
        if let id = openEditorRegistrations.removeValue(forKey: token) {
            releaseUnusedRevision(for: id)
        }
        trimContentCache()
    }

    /// A font-only change need not change the title, text or modification date.
    /// Recheck just the returning editor without waiting for the folder poll.
    func editorReturned(to id: NoteID, via trigger: EditorReturn) {
        guard permissionState == .authorized, !isSwitchingWorkspace,
              openEditorRegistrations.values.contains(id), contentCache[id] != nil,
              !isPendingDraftNote(id), !hasPendingSave(for: id), conflictedDrafts[id] == nil,
              shouldRecheckEditor(trigger) else { return }
        // A read started before the user came back can already hold the old
        // body. Let the shared reader use its one bounded retry in that case.
        if settledEditorChecks[id] == nil {
            inFlightContentLoads[id]?.summaryChanged = true
        }
        scheduleSettledCheck(id)
        Task { [weak self] in
            guard let self, self.openEditorRegistrations.values.contains(id),
                  self.shouldRecheckEditor(.focus) else { return }
            let generation = self.refreshGeneration
            await self.revalidatePage(id)
            // A simultaneous folder refresh can supersede this read while
            // the new listing is waiting for a body with an earlier date.
            if self.refreshGeneration != generation, self.stalePreviews[id] != nil,
               self.openEditorRegistrations.values.contains(id), self.shouldRecheckEditor(.focus) {
                await self.revalidatePage(id)
            }
        }
    }

    // Notes can publish a new color after its deactivation event. Collapse
    // pointer, key window and text focus changes into a single trailing read.
    private func scheduleSettledCheck(_ id: NoteID) {
        guard let prior = contentCache[id], !isPendingDraftNote(id) else { return }
        settledEditorChecks[id]?.cancel()
        settledEditorChecks[id] = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(520)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.settledEditorChecks[id] = nil
            // The in-flight read may already have captured the previous format.
            // Keep just one follow-up and deliver it after the shared slot clears.
            if self.inFlightContentLoads[id] != nil {
                self.inFlightContentLoads[id]?.deferredReview = prior
            } else {
                await self.checkSettledEditor(prior)
            }
        }
    }

    private func checkSettledEditor(_ prior: NoteContent) async {
        let id = prior.id
        guard openEditorRegistrations.values.contains(id), shouldRecheckEditor(.focus),
              !isSwitchingWorkspace, settledEditorChecks[id] == nil,
              let current = contentCache[id], prior.matchesPayload(current) else { return }
        await revalidatePage(id)
    }

    /// Immediately runs one batched freshness & folder-membership check across open editors and the active folder.
    func checkOpenEditorsFreshness(minInterval: Duration = .zero, returningFromNotes: Bool = false) async -> Bool {
        guard permissionState == .authorized else { return false }
        if activeFolderID != nil {
            if returningFromNotes && hasOpenEditors {
                recheckAfterNotes = true
                if shouldRecheckEditor(.focus) {
                    for id in Set(openEditorRegistrations.values) { scheduleSettledCheck(id) }
                }
            }
            return await checkWorkspaceChangesIfNeeded(minInterval: minInterval)
        }
        let uniqueOpenIDs = Array(Set(openEditorRegistrations.values)).filter { id in
            !isPendingDraftNote(id) && !hasPendingSave(for: id) && conflictedDrafts[id] == nil
        }
        guard !uniqueOpenIDs.isEmpty else { return false }

        do {
            let remoteDates = try await backend.fetchNoteModifiedDates(ids: uniqueOpenIDs)
            for (id, remoteDate) in remoteDates {
                await applyFreshnessProbeResult(remoteModifiedAt: remoteDate, for: id)
            }
        } catch {
            // Keep background freshness probes silent so editing is never interrupted.
        }
        return false
    }

    /// Lightweight background probe checking folder membership (deletions, moves out, moves in, additions)
    /// and modification timestamps in 2 bulk Apple Events without pulling full note bodies when nothing changed.
    ///
    /// Returns `true` when the active workspace folder itself no longer exists in Apple Notes.
    @discardableResult
    func checkWorkspaceChangesIfNeeded(minInterval: Duration = .zero) async -> Bool {
        guard permissionState == .authorized,
              var targetFolderID = activeFolderID else {
            return false
        }

        if isProbingWorkspaceChanges {
            if minInterval == .zero {
                needsFollowUpWorkspaceProbe = true
            }
            return false
        }

        if minInterval > .zero, let lastProbe = lastWorkspaceProbeAt {
            let requiredSeconds = Double(minInterval.components.seconds)
                + Double(minInterval.components.attoseconds) / 1e18
            if Date().timeIntervalSince(lastProbe) < requiredSeconds {
                return false
            }
        }

        isProbingWorkspaceChanges = true
        defer { isProbingWorkspaceChanges = false }

        while true {
            needsFollowUpWorkspaceProbe = false
            let folderMissing = await performSingleWorkspaceProbe(folderID: targetFolderID)
            if folderMissing {
                needsFollowUpWorkspaceProbe = false
                return true
            }
            guard needsFollowUpWorkspaceProbe,
                  permissionState == .authorized,
                  let nextFolderID = activeFolderID else {
                return false
            }
            targetFolderID = nextFolderID
        }
    }

    /// Checks Automation permission state against the backend.
    func refreshPermission() async {
        let revision = accessRevision
        let state = await backend.checkPermission()
        guard revision == accessRevision else { return }
        permissionState = state
    }

    // A persisted folder ID alone does not mean Notes accepted it in this session.
    var canCreateNote: Bool {
        permissionState == .authorized && activeFolder != nil
    }

    @discardableResult
    func connectWorkspace(promptIfNeeded: Bool) async -> Bool {
        let revision = accessRevision
        let state = await backend.prepareConnection(promptIfNeeded: promptIfNeeded)
        guard !Task.isCancelled, revision == accessRevision else { return false }
        permissionState = state
        guard state == .authorized else { return false }
        return await reloadWorkspace()
    }

    @discardableResult
    func reloadWorkspace() async -> Bool {
        guard await loadFolders(), !Task.isCancelled, activeFolder != nil else { return false }
        return await refreshActiveWorkspace()
    }

    private var needsWorkspaceJournalFlush: Bool {
        guard let history else { return false }
        if history.hasUnsavedDrafts { return true }
        let missingFolder = activeFolderID != nil && activeFolder == nil
        return history.hasUnsavedExternalVersions {
            stagedExternalVersions.contains($0) || (missingFolder && noteIndexByID[$0] != nil)
        }
    }

    /// Loads all folders from Apple Notes and auto-selects a sensible workspace if none is configured yet.
    @discardableResult
    func loadFolders() async -> Bool {
        let revision = accessRevision
        folderLoadGeneration += 1
        let requestGeneration = folderLoadGeneration
        isLoadingFolders = true
        defer {
            if folderLoadGeneration == requestGeneration {
                isLoadingFolders = false
            }
        }

        do {
            let fetched = try await backend.request { try await $0.fetchFolders() }
            guard !Task.isCancelled, folderLoadGeneration == requestGeneration, revision == accessRevision else { return false }
            let previousActiveFolderID = activeFolderID
            folders = fetched
            permissionState = .authorized
            clearLastError()

            if let activeFolderID, !fetched.contains(where: { $0.id == activeFolderID }) {
                commitPendingEditorEdits()
                refreshGeneration += 1
                // Losing an account or folder bypasses per-note removal. Preserve
                // only previously displayed pages belonging to this workspace.
                for id in contentCache.keys {
                    guard let row = note(for: id), row.folderID == activeFolderID, !row.isLocked,
                          !isPendingDraftNote(id), !syncCoordinator.hasPendingSave(for: id), conflictedDrafts[id] == nil,
                          !removalsInProgress.contains(id) else { continue }
                    recordReplacedContent(for: id)
                }
                // A disappearing folder can take away the only remaining
                // copy. Keep the old rows until both drafts and displayed
                // originals are durable, even when MCP disables fallback.
                if let history, needsWorkspaceJournalFlush {
                    let selection = switchGeneration
                    let rows = refreshGeneration
                    await history.flush()
                    guard !Task.isCancelled, requestGeneration == folderLoadGeneration,
                          revision == accessRevision, selection == switchGeneration,
                          rows == refreshGeneration, self.activeFolderID == activeFolderID else { return false }
                    guard !needsWorkspaceJournalFlush else {
                        recordError(history.failureMessage ?? .resource("恢复记录仍在保存，请稍后重新连接。"))
                        return false
                    }
                }
                // An input method may still own marked text. Keep the editor
                // and its original destination until confirmation or cancellation.
                if hasUnfinishedEdits {
                    recordError(.resource("原工作区不可用。请完成当前输入，保留草稿后再重新连接或切换工作区。"))
                    return false
                }
                // An active token must not inherit a fallback workspace when an
                // account goes offline. Keep the binding until an explicit switch.
                if hasAgentAccess() {
                    notes = []
                    externalChangeRevisions.removeAll()
                    clearContentCache()
                    recordError(.resource("原工作区不可用，已暂停 MCP 访问。请重新连接或在偏好设置中选择工作区。"))
                    return false
                }
                self.activeFolderID = nil
            }
            if activeFolderID == nil {
                activeFolderID = Self.pickInitialWorkspaceFolder(from: fetched)?.id
            }
            if activeFolderID != previousActiveFolderID {
                notes = []
                externalChangeRevisions.removeAll()
                clearContentCache()
            }
            if let archiveFolderID,
               archiveFolderID == activeFolderID || !fetched.contains(where: { $0.id == archiveFolderID }) {
                self.archiveFolderID = nil
            }
            return true
        } catch {
            guard folderLoadGeneration == requestGeneration else { return false }
            handleBackendError(error)
        }
        return false
    }

    /// Switches the active workspace to another Apple Notes folder and loads its notes.
    func switchWorkspace(to folderID: NoteFolderID) async {
        switchGeneration += 1
        let request = switchGeneration
        isSwitchingWorkspace = folderID != activeFolderID
        defer { if switchGeneration == request { isSwitchingWorkspace = false } }
        let revision = accessRevision
        await flushAllSaves()
        guard !Task.isCancelled, switchGeneration == request, revision == accessRevision else { return }
        if folderID == activeFolderID {
            await refreshActiveWorkspace()
            return
        }
        await loadSummaries(in: folderID, isBackground: false, switchRequest: request)
    }

    /// Incrementally refreshes summaries for the active workspace folder while preserving local UI metadata.
    @discardableResult
    func refreshActiveWorkspace(isBackground: Bool = false) async -> Bool {
        guard let folderID = activeFolderID else {
            notes = []
            return false
        }

        return await loadSummaries(in: folderID, isBackground: isBackground)
    }

    @discardableResult
    private func loadSummaries(in folderID: NoteFolderID, isBackground: Bool, switchRequest: Int? = nil) async -> Bool {
        let origin = activeFolderID
        let revision = accessRevision
        refreshGeneration += 1
        let requestGeneration = refreshGeneration
        let initialSummaryRevision = verifiedSummaryRevision
        var isCurrent: Bool {
            guard !Task.isCancelled, activeFolderID == origin, revision == accessRevision else { return false }
            if let switchRequest { return switchRequest == switchGeneration }
            return requestGeneration == refreshGeneration
        }
        if !isBackground {
            activeRefreshCount += 1
            isLoadingNotes = true
        }
        defer {
            if !isBackground {
                activeRefreshCount = max(activeRefreshCount - 1, 0)
                isLoadingNotes = activeRefreshCount > 0
            }
        }

        do {
            let summaries = try await backend.request {
                try await $0.fetchNoteSummaries(in: folderID, isBackground: isBackground)
            }
            // Modification dates can run backwards. A page confirmed after the
            // request started takes precedence even over a later-looking date.
            guard isCurrent, switchRequest != nil || initialSummaryRevision == verifiedSummaryRevision else { return false }
            if switchRequest == nil, prepareExternalVersions(for: summaries) {
                await history?.flush()
                guard isCurrent, initialSummaryRevision == verifiedSummaryRevision else { return false }
            }
            if switchRequest != nil {
                guard folders.contains(where: { $0.id == folderID }) else { return false }
                if let onPrepareWorkspaceSwitch {
                    let listing = folderLoadGeneration
                    await onPrepareWorkspaceSwitch()
                    guard isCurrent, listing == folderLoadGeneration,
                          folders.contains(where: { $0.id == folderID }) else { return false }
                }
                // Keep the current deck, editor and archive choice until the new
                // folder has actually loaded. Editing can resume during that read.
                commitPendingEditorEdits()
                // A conflict may have changed during the read. A manual
                // switch must also respect a failed missing-folder backup.
                if let history, needsWorkspaceJournalFlush {
                    let listing = folderLoadGeneration
                    await history.flush()
                    guard isCurrent, listing == folderLoadGeneration,
                          folders.contains(where: { $0.id == folderID }) else { return false }
                    guard !needsWorkspaceJournalFlush else {
                        recordError(history.failureMessage ?? .resource("恢复记录仍在保存，请稍后再切换工作区。"))
                        return false
                    }
                }
                guard !hasUnfinishedEdits else {
                    recordError(.resource("便签仍在输入或保存，完成后请重新切换工作区。"))
                    return false
                }
                onWillSwitchWorkspace?()
                refreshGeneration += 1
                activeFolderID = folderID
                if archiveFolderID == folderID { archiveFolderID = nil }
                notes = []
                externalChangeRevisions.removeAll()
                clearContentCache()
            }
            permissionState = .authorized
            clearLastError()
            let now = Date()
            lastSyncedAt = now
            lastWorkspaceProbeAt = now
            // A restore can move the clock backwards. As with same-second edits,
            // confirm the actual body before replacing a reviewed snapshot.
            let mounted = Set(openEditorRegistrations.values)
            var recheck: [NoteID] = []
            for summary in summaries {
                let id = summary.id
                guard let previous = note(for: id), !summary.isLocked,
                      summary.modifiedAt <= previous.modifiedAt, !hasPendingSave(for: id),
                      conflictedDrafts[id] == nil, !removalsInProgress.contains(id) else { continue }
                let reversed = summary.modifiedAt < previous.modifiedAt
                if reversed && summary.modifiedAt.timeIntervalSince1970 <= 0 { continue }
                // A → B → A can look unchanged against the retained A row
                // while a response for the intervening B is still in flight.
                let changedAgain = stalePreviews[id].map { $0 != summary.modifiedAt } ?? false
                if reversed || changedAgain || !summary.title.utf8.elementsEqual(previous.title.utf8)
                    || !summary.snippet.utf8.elementsEqual(previous.snippet.utf8)
                    || (previous.summary.listedTextDigest != nil && summary.hasDifferentDigests(from: previous.summary)) {
                    // Even a cold prefetch may already hold an older body.
                    inFlightContentLoads[id]?.summaryChanged = true
                    if reversed || changedAgain || contentCache[id] != nil { stalePreviews[id] = summary.modifiedAt }
                }
                if reversed || changedAgain || (mounted.contains(id) && (!isBackground || stalePreviews[id] != nil)) {
                    recheck.append(id)
                }
            }
            mergeSummaries(summaries)
            for id in recheck {
                guard isCurrent else { break }
                await revalidatePage(id)
            }
            return true
        } catch {
            guard isCurrent else { return false }
            handleBackendError(error)
        }
        return false
    }

    /// Open the editor from cache while the remote revision is checked.
    func cachedNoteContent(for id: NoteID) -> NoteContent? {
        guard stalePreviews[id] == nil, note(for: id)?.isLocked != true else { return nil }
        guard let content = contentCache[id] else { return nil }
        touchCacheLRU(id)
        return content
    }

    // Registration alone doesn't mean the editor installed a cached page.
    func didDisplayCachedContent(_ content: NoteContent) {
        let id = content.id
        guard prefetchedOnly.contains(id) || evictedRevisions[id] != nil,
              content.matchesSnapshot(contentCache[id]) else { return }
        prefetchedOnly.remove(id)
        evictedRevisions[id] = nil
    }

    /// Drag data is requested synchronously, sometimes before hover prefetch finishes.
    /// A list summary is only a preview. Never send it in place of the full text.
    func plainTextForDrag(id: NoteID) -> String? {
        let id = resolvedNoteID(for: id)
        guard permissionState.isAuthorized, let note = note(for: id), !note.isLocked,
              !removalsInProgress.contains(id), !hasUncommittedEditorEdit(for: id) else { return nil }
        if let conflict = conflictedDrafts[id] { return conflict.localPlainText }
        guard stalePreviews[id] == nil, unverifiedReads[id] == nil,
              let cached = contentCache[id], !cached.isLocked,
              cached.modifiedAt >= note.modifiedAt else { return nil }
        return cached.plainText
    }

    /// Silently prefetches note content (e.g. after debounced tab hover) so clicking opens instantly.
    func prefetchNoteContent(id: NoteID) {
        guard permissionState == .authorized, !removalsInProgress.contains(id),
              note(for: id)?.isLocked == false, !isPendingDraftNote(id),
              conflictedDrafts[id] == nil,
              !hasPendingSave(for: id) else {
            return
        }
        if stalePreviews[id] == nil, unverifiedReads[id] == nil, let cached = contentCache[id],
           let summary = note(for: id),
           cached.modifiedAt >= summary.modifiedAt {
            return
        }
        guard inFlightContentLoads[id] == nil, !openEditorRegistrations.values.contains(id) else { return }
        Task { [weak self] in
            _ = try? await self?.loadNoteContent(id: id, prefetch: true)
        }
    }

    /// Loads the full HTML body and attachment count of a single note on demand, deduplicating concurrent fetches.
    func loadNoteContent(id: NoteID, forceReload: Bool = false, prefetch: Bool = false,
                         requireOpenEditor: Bool = false) async throws -> NoteContent {
        // Deletion can temporarily remove an edit from the save queue. A
        // simultaneous read must not authorize that edit against a newer page.
        guard !removalsInProgress.contains(id) else { throw CancellationError() }
        commitPendingEditorEdits(for: id)
        if let draft = conflictedDrafts[id] {
            throw NoteBackendError.conflictDetected(id, remoteModifiedAt: draft.remoteModifiedAt)
        }
        // If the editor disappears while a save or read is in flight, its
        // response must not turn into an explicit review by a closed window.
        let needsEditor = requireOpenEditor || openEditorRegistrations.values.contains(id)
        var source = ErrorSource.action
        do {
            if syncCoordinator.hasPendingSave(for: id) {
                try await syncCoordinator.flush(noteID: id)
            }
            guard !removalsInProgress.contains(id) else { throw CancellationError() }
            source = .read
            if let existing = inFlightContentLoads[id] {
                if !forceReload {
                    let content = try await existing.task.value
                    if !openEditorRegistrations.values.contains(id) {
                        guard !needsEditor else { throw CancellationError() }
                        if !prefetch { didDisplayCachedContent(content) }
                    }
                    return content
                }
                existing.cancel()
            }

            // Validate inside the shared task so a hover prefetch and a waiting editor
            // cannot get different answers when the user starts typing mid-read.
            let folder = activeFolderID
            let access = accessRevision
            let loadTask = Task<NoteContent, Error> {
                let content = try await readCurrentBody(id, in: folder, access: access)
                // A mounted editor must accept the version in the same MainActor turn
                // it displays it. A background read alone cannot advance its write guard.
                if !openEditorRegistrations.values.contains(id) {
                    guard !needsEditor else { throw CancellationError() }
                    guard acceptLoadedContent(content, prefetch: prefetch) else { throw CancellationError() }
                }
                return content
            }
            inFlightContentLoads[id] = ContentLoad(task: loadTask)
            defer {
                if inFlightContentLoads[id]?.task == loadTask,
                   let prior = inFlightContentLoads.removeValue(forKey: id)?.deferredReview {
                    Task { [weak self] in await self?.checkSettledEditor(prior) }
                }
            }
            return try await loadTask.value
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            handleBackendError(error, noteID: id, source: source)
            throw error
        }
    }

    // The summary and the body come from different Apple Events. If a newer
    // summary overtakes the body, share one fresh read with every waiter.
    // Limit retries so a continuously edited page cannot monopolize the worker.
    private func readCurrentBody(_ id: NoteID, in folder: NoteFolderID?, access: Int) async throws -> NoteContent {
        for attempt in 0..<2 {
            try Task.checkCancellation()
            guard accessRevision == access, activeFolderID == folder, !removalsInProgress.contains(id),
                  !hasPendingSave(for: id), conflictedDrafts[id] == nil else { throw CancellationError() }
            inFlightContentLoads[id]?.summaryChanged = false
            inFlightContentLoads[id]?.lockObserved = false
            let content: NoteContent?
            do {
                content = try await backend.request { try await $0.fetchNoteContent(id: id, in: folder) }
            } catch let error as NoteBackendError where error == .changedDuringRead && attempt == 0 {
                try await Task.sleep(for: .milliseconds(120))
                continue
            } catch NoteBackendError.noteNotFound(let missing) where missing == id {
                // Missing notes need the same stale-result check and backup
                // as replacements before the last displayed copy can go.
                content = nil
            } catch {
                try Task.checkCancellation()
                guard !removalsInProgress.contains(id) else { throw CancellationError() }
                throw error
            }
            try Task.checkCancellation()
            guard !removalsInProgress.contains(id), content == nil || content?.id == id else { throw CancellationError() }
            if inFlightContentLoads[id]?.supersedes(content) == true { continue }
            try await protectDisplayedContent(id, in: folder, access: access, before: content)
            if inFlightContentLoads[id]?.supersedes(content) == true { continue }
            guard let content else { throw NoteBackendError.noteNotFound(id) }
            return content
        }
        throw NoteBackendError.scriptExecutionFailed(.resource("备忘录仍在变化，请稍后重试。"))
    }

    // Swift String equality folds canonically equivalent spellings. A save or
    // removal is authorized only for the exact HTML returned by Apple Notes.
    private static func sameHTML(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs, let rhs else { return lhs == nil && rhs == nil }
        return lhs.utf8.elementsEqual(rhs.utf8)
    }

    private func isCurrentDraft(_ draft: ConflictedNoteDraft) -> Bool {
        guard let current = conflictedDrafts[draft.noteID], current == draft,
              !hasUncommittedEditorEdit(for: draft.noteID) else { return false }
        return Self.sameHTML(current.localHTMLBody, draft.localHTMLBody)
            && current.localPlainText.utf8.elementsEqual(draft.localPlainText.utf8)
    }

    private func replacesDisplayedContent(_ content: NoteContent) -> Bool {
        guard !content.isLocked, let old = contentCache[content.id] else { return false }
        if !Self.sameHTML(old.htmlBody, content.htmlBody) { return true }
        // List soft breaks and residual references can change even when
        // Notes returns identical HTML and the same modification time.
        return !old.plainText.utf8.elementsEqual(content.plainText.utf8)
            && AppleNotesHTMLCodec.referenceBaseline(old.htmlBody, old.plainText) != nil
    }

    // Stage once per cache entry and keep it pinned across failed writes.
    // Caller must wait while true, then recheck before replacing that page.
    @discardableResult
    private func recordReplacedContent(for id: NoteID) -> Bool {
        guard let history, !prefetchedOnly.contains(id), let old = contentCache[id] else { return false }
        if !stagedExternalVersions.contains(id) {
            guard ContentSafetyInspector().inspect(old).canArchiveBody else { return false }
            stagedExternalVersions.insert(id)
            history.stage(HistoryBody(old.htmlBody, old.plainText), for: id, kind: .external)
        }
        return externalBackupPending(id)
    }

    private func externalBackupPending(_ id: NoteID) -> Bool {
        history?.hasUnsavedExternalVersions { $0 == id } == true
    }

    private func protectDisplayedContent(_ id: NoteID, in folder: NoteFolderID?, access: Int,
                                         before content: NoteContent? = nil) async throws {
        func validate() throws {
            guard !Task.isCancelled, activeFolderID == folder, accessRevision == access,
                  !hasPendingSave(for: id), conflictedDrafts[id] == nil else { throw CancellationError() }
        }
        try validate()
        guard history != nil, content.map(replacesDisplayedContent) ?? true,
              recordReplacedContent(for: id), let original = contentCache[id] else { return }
        await history?.flush()
        try validate()
        guard original.matchesSnapshot(contentCache[id]) else { throw CancellationError() }
        if recordReplacedContent(for: id) { throw HistoryError.unavailable }
    }

    private func canDiscardDisplayedContent(_ id: NoteID) -> Bool {
        guard recordReplacedContent(for: id) else { return true }
        recordError(history?.failureMessage ?? .resource("恢复记录仍在保存，已保留原文。"), noteID: id)
        return false
    }

    /// Apply the page to a mounted editor only if its write baseline could
    /// be accepted in the same turn. A local edit or backup can win this race.
    @discardableResult
    func acceptLoadedContent(_ content: NoteContent, prefetch: Bool = false) -> Bool {
        let id = content.id
        guard !removalsInProgress.contains(id), !hasPendingSave(for: id), conflictedDrafts[id] == nil else { return false }
        if history != nil, replacesDisplayedContent(content), !canDiscardDisplayedContent(id) { return false }
        if unverifiedReads[id] != nil { unverifiedReads[id] = nil }
        if prefetch {
            if !prefetchedOnly.contains(id), let previous = contentCache[id] {
                if previous.matchesSnapshot(content) {
                    stalePreviews[id] = nil
                    return true
                }
                evictedRevisions[id] = reviewedRevision(for: id)
            }
            prefetchedOnly.insert(id)
        } else {
            prefetchedOnly.remove(id)
        }
        if let review = note(for: id)?.uiState.listReview, !review.matches(content) {
            updateUIState(for: id) { $0.listReview = nil }
        }
        if let prior = note(for: id)?.uiState.quoteLayout {
            setQuoteLayout(AppleNotesHTMLCodec.revalidatedQuoteLayout(prior, for: content), for: id)
        }
        syncCoordinator.recordConfirmedContent(content)
        storeCachedContent(content)
        if let existing = note(for: id),
           existing.title != content.title || existing.modifiedAt != content.modifiedAt ||
            existing.isLocked != content.isLocked || externalChangeRevisions[id] == content.modifiedAt {
            if prefetch, !existing.isLocked, evictedRevisions[id] == nil {
                evictedRevisions[id] = .listing(existing.summary)
            }
            let (_, snippet) = AppleNotesHTMLCodec.extractTitleAndSnippet(from: content.plainText)
            updateSummary(from: content, snippet: snippet)
        }
        return true
    }

    // A request suspended across A → B → A or permission revocation cannot
    // inherit a fresh grant just because the same folder is visible again.
    struct AgentScope: Equatable {
        let folder: NoteFolderID
        fileprivate let access: Int
        fileprivate let selection: Int
    }

    var agentScope: AgentScope? {
        guard !isSwitchingWorkspace, permissionState == .authorized, let folder = activeFolder?.id else { return nil }
        return AgentScope(folder: folder, access: accessRevision, selection: switchGeneration)
    }

    // Agent reads must never flush keystrokes or advance an open editor's
    // concurrency baseline. Check membership in Notes as well as in this UI.
    private func privateNoteIDs() -> Set<NoteID> {
        var ids = syncCoordinator.activePendingNoteIDs
        // A deleted or replaced note may remain visible solely for recovery.
        ids.formUnion(stagedExternalVersions.filter { externalBackupPending($0) })
        ids.formUnion(pendingDraftTasks.keys)
        ids.formUnion(conflictedDrafts.keys)
        ids.formUnion(removalsInProgress)
        for editor in pendingEditCommitters.values where editor.isDirty() {
            ids.insert(editor.noteID)
        }
        return ids
    }

    func agentMayAccess(_ id: NoteID, in folder: NoteFolderID) -> Bool {
        guard permissionState == .authorized, activeFolder?.id == folder,
              let row = note(for: id), row.folderID == folder, !row.isLocked else { return false }
        return !privateNoteIDs().contains(id)
    }

    // Revoke pending agent writes and explicit overwrites for this note only,
    // even if it becomes editable again before the original request resumes.
    @ObservationIgnored private var bodyWriteTokens: [NoteID: UUID] = [:]

    func bodyWriteToken(for id: NoteID) -> UUID? {
        guard note(for: id)?.uiState.isReadOnly == false else { return nil }
        if let token = bodyWriteTokens[id] { return token }
        let token = UUID()
        bodyWriteTokens[id] = token
        return token
    }

    /// No suspension between verifying access and selecting rows. Only retain
    /// the requested page, even for an empty search across a large workspace.
    func agentNotePage(in folder: NoteFolderID, query: String, offset: Int, limit: Int)
        -> (notes: [WorkspaceNote], total: Int) {
        guard permissionState == .authorized, activeFolder?.id == folder else { return ([], 0) }
        let excluded = privateNoteIDs()
        var page: [WorkspaceNote] = []
        var total = 0
        for row in noteRows {
            guard row.folderID == folder, !row.isLocked, !excluded.contains(row.id),
                  stalePreviews[row.id] == nil || stalePreviews[row.id] == row.modifiedAt,
                  query.isEmpty || row.title.localizedStandardContains(query) ||
                    row.snippet.localizedStandardContains(query) else { continue }
            if total >= offset, page.count < limit { page.append(row) }
            total += 1
        }
        return (page, total)
    }

    func readForAgent(_ id: NoteID, in folder: NoteFolderID) async throws -> NoteContent {
        guard agentMayAccess(id, in: folder) else { throw NoteBackendError.noteNotFound(id) }
        let remote = try await backend.request { try await $0.fetchNoteContent(id: id, in: folder) }
        guard remote.id == id, !remote.isLocked, agentMayAccess(id, in: folder) else {
            throw NoteBackendError.noteNotFound(id)
        }
        return remote
    }

    /// Applies the same review policy to remote overwrites as to the editor,
    /// even when a refresh or a second window has not yet updated the cache.
    func replacementSafety(of content: NoteContent) -> NoteProtectionStatus {
        let status = ContentSafetyInspector().inspect(content, purpose: .review)
        if status.isEditable || status.protectionReason?.canConfirmEditing == true,
           let prior = note(for: content.id)?.uiState.quoteLayout,
           AppleNotesHTMLCodec.revalidatedQuoteLayout(prior, for: content) != nil {
            return .readOnly(.localQuote)
        }
        return status
    }

    /// An agent proposal never enters the user's draft queue. If the user types
    /// during this Apple Event their edit retains the original version guard.
    func writeForAgent(
        _ remote: NoteContent, in folder: NoteFolderID, html: String, text: String,
        appending: Bool = false, confirmedPlainList: Bool = false, validateAccess: NoteAccessCheck? = nil
    ) async throws -> NoteRevision {
        let id = remote.id
        guard let scope = agentScope, scope.folder == folder, agentMayAccess(id, in: folder) else {
            throw NoteBackendError.noteNotFound(id)
        }
        guard let token = bodyWriteToken(for: id) else { throw NoteBackendError.noteProtected(id) }
        let displayed = contentCache[id]
        let summary = note(for: id)?.summary
        // Check the exact revision about to be written. A list confirmation
        // never authorizes replacing explicit checklist markup or attachments.
        let safety = replacementSafety(of: remote)
        guard safety.isEditable || (confirmedPlainList && safety == .readOnly(.unverifiedList)) else {
            throw NoteBackendError.noteProtected(id)
        }
        // MCP reads Notes directly. The displayed page can still be the only
        // copy of a different, previously confirmed edit, even in the same second.
        if let history {
            try await protectDisplayedContent(id, in: folder, access: accessRevision, before: remote)
            try await history.protect(HistoryBody(remote.htmlBody, remote.plainText), for: id, kind: .agent)
        }
        let checkAccess: NoteAccessCheck = { [self] in
            try validateAccess?()
            guard agentScope == scope, agentMayAccess(id, in: folder) else { throw NoteBackendError.noteNotFound(id) }
            guard bodyWriteToken(for: id) == token else { throw NoteAccessChanged() }
        }
        try checkAccess()
        let saved = try await backend.request { worker in
            if appending {
                return try await worker.appendNoteBody(
                    remote, htmlBody: html, expectedText: text, in: folder, validateAccess: checkAccess
                )
            }
            return try await worker.updateNoteBody(
                id: id, htmlBody: html, expectedModifiedAt: remote.modifiedAt,
                expectedHTMLBody: remote.htmlBody, expectedPlainText: remote.plainText, in: folder, validateAccess: checkAccess
            )
        }
        let quotes = try AppleNotesHTMLCodec.verifyBlockStyles(
            submitted: html, saved: saved.htmlBody, text: saved.plainText,
            modifiedAt: saved.modifiedAt, previousHTML: remote.htmlBody
        )
        // Direct agent writes have no editor draft to confirm.
        if let history, text.containsNonbreakingSpace, let result = saved.plainText, !result.sameUTF8(as: text) {
            history.stage(HistoryBody(html, text), for: id, kind: .local)
        }
        // A successful reply describes this write, not necessarily the current
        // page. A newer read, user save or second agent may have arrived first.
        guard agentScope == scope, agentMayAccess(id, in: folder) else { return saved }
        if let current = contentCache[id] {
            guard current.matchesSnapshot(displayed) || current.matchesSnapshot(remote) else { return saved }
        } else if displayed != nil || note(for: id)?.summary != summary {
            return saved
        }
        refreshGeneration += 1
        inFlightContentLoads.removeValue(forKey: id)?.cancel()
        let confirmedText = saved.plainText ?? text
        let (title, snippet) = AppleNotesHTMLCodec.extractTitleAndSnippet(from: confirmedText)
        let content = NoteContent(
            id: id, title: title, htmlBody: saved.htmlBody, plainText: confirmedText,
            attachmentCount: 0, isLocked: false, modifiedAt: saved.modifiedAt
        )
        updateUIState(for: id) { $0.listReview = nil }
        setQuoteLayout(quotes, for: id)
        updateSummary(from: content, snippet: snippet)
        lastSyncedAt = Date()
        if openEditorRegistrations.values.contains(id) {
            deliverToOpenEditor(content)
        } else {
            // An MCP receipt confirms the write, not that the user saw it.
            let reviewed = reviewedRevision(for: id) ?? summary.map(EvictedRevision.listing)
            prefetchedOnly.remove(id)
            syncCoordinator.recordConfirmedContent(content)
            storeCachedContent(content)
            if let reviewed { evictedRevisions[id] = reviewed }
        }
        return saved
    }

    /// Returns whether `id` is a local optimistic draft still awaiting its confirmed Apple Notes ID.
    func isPendingDraftNote(_ id: NoteID) -> Bool {
        pendingDraftTasks[id] != nil
    }

    /// Returns the draft `NoteID` that was seamlessly promoted into `realID`, if any.
    func promotedOrigin(for realID: NoteID) -> NoteID? {
        promotedDraftOrigins[realID]
    }

    /// Resolves a draft `NoteID` to its promoted real `NoteID` once backend creation finishes.
    func resolvedNoteID(for id: NoteID) -> NoteID {
        promotedDraftTargets[id] ?? id
    }

    /// Awaits promotion of a pending draft note and returns its confirmed Apple Notes ID (or `nil` if cancelled/failed).
    func awaitDraftResolution(for id: NoteID) async -> NoteID? {
        if let realID = promotedDraftTargets[id] {
            return realID
        }
        if let task = pendingDraftTasks[id] {
            return await task.value
        }
        return id.isLocalDraft ? nil : id
    }

    /// Synchronously inserts an optimistic draft sticky note in 0ms so the editor opens instantly without waiting
    /// for `/usr/bin/osascript`, then creates the real Apple Note in the background and promotes the ID seamlessly.
    @discardableResult
    func beginOptimisticNoteCreation(
        title: String = "",
        htmlBody: String = ""
    ) -> WorkspaceNote? {
        guard let folderID = activeFolderID else {
            recordError(.backend(.folderNotFound(NoteFolderID(""))))
            return nil
        }

        let draftID = NoteID.newDraft()
        let now = Date()
        let uiState = NoteUIState(color: nextNewNoteColor, deckOrder: orderForNewNote())
        let draftSummary = NoteSummary(
            id: draftID,
            folderID: folderID,
            title: title,
            snippet: "",
            createdAt: now,
            modifiedAt: now,
            isLocked: false
        )
        let draftNote = WorkspaceNote(summary: draftSummary, uiState: uiState)
        refreshGeneration += 1
        notes.insert(draftNote, at: 0)

        let initialHTML = NoteContent.initialHTML(title: title, htmlBody: htmlBody)
        if !title.isEmpty || !htmlBody.isEmpty {
            history?.stage(HistoryBody(initialHTML, title), for: draftID)
        }

        let backend = self.backend
        let createTask = Task<NoteID?, Never> { [weak self] in
            do {
                let (realSummary, createdBody, createdText) = try await backend.request {
                    try await $0.createNoteWithRevision(
                        in: folderID, title: title, htmlBody: htmlBody, validateAccess: nil
                    )
                }
                guard let self else { return realSummary.id }
                return await self.completeOptimisticDraftCreation(
                    draftID: draftID,
                    folderID: folderID,
                    initialHTML: initialHTML,
                    fallbackPlainText: title,
                    createdBody: createdBody,
                    createdText: createdText,
                    realSummary: realSummary
                )
            } catch {
                guard let self else { return nil }
                self.failOptimisticDraftCreation(draftID: draftID, error: error)
                return nil
            }
        }
        pendingDraftTasks[draftID] = createTask
        // Protect the local seed before trimming a cache full of open editors.
        storeCachedContent(draftSummary.newContent(html: initialHTML, text: title))
        return draftNote
    }

    /// Creates a new note in the active workspace folder, assigns the next colour, and places it at the top of the deck.
    @discardableResult
    func createNote(
        title: String = "",
        htmlBody: String = "",
        plainText: String? = nil,
        validateAccess: NoteAccessCheck? = nil
    ) async throws -> WorkspaceNote {
        guard let folderID = activeFolderID else {
            let error = NoteBackendError.folderNotFound(NoteFolderID(""))
            recordError(.describing(error))
            throw error
        }

        do {
            let (summary, createdBody, createdText) = try await backend.request {
                try await $0.createNoteWithRevision(
                    in: folderID, title: title, htmlBody: htmlBody, validateAccess: validateAccess
                )
            }
            try validateCreation(summary, body: createdBody, in: folderID)
            var uiState = NoteUIState(color: nextNewNoteColor, deckOrder: orderForNewNote())
            let initialHTML = NoteContent.initialHTML(title: title, htmlBody: htmlBody)
            uiState.quoteLayout = try AppleNotesHTMLCodec.verifyBlockStyles(
                submitted: initialHTML, saved: createdBody, text: createdText, modifiedAt: summary.modifiedAt
            )

            let workspaceNote = WorkspaceNote(summary: summary, uiState: uiState)
            // Only insert into the visible list if the user is still viewing the same workspace folder.
            if activeFolderID == folderID {
                refreshGeneration += 1
                notes.removeAll { $0.id == summary.id }
                notes.insert(workspaceNote, at: 0)
                // Persist metadata once in a single batch instead of writing to disk twice back-to-back.
                normalizeDeckOrder(forcePersistID: summary.id)
            } else {
                metadataStore.save(uiState, for: summary.id)
            }
            // Direct creation (including a restored copy) has no draft to confirm.
            let input = plainText ?? title
            if let history, let createdBody,
               AppleNotesHTMLCodec.lostQuoteStyle(submitted: initialHTML, saved: createdBody) ||
               (input.containsNonbreakingSpace && createdText?.sameUTF8(as: input) == false) {
                history.stage(HistoryBody(initialHTML, input), for: summary.id, kind: .local)
            }
            if activeFolderID == folderID {
                syncCoordinator.recordConfirmedModifiedAt(summary.modifiedAt, htmlBody: createdBody, plainText: createdText ?? plainText, for: summary.id)
                // Seed the in-memory cache with Apple Notes' normalized revision so reopening or
                // agent editing never flags a byte-mismatch bogus `.external` history entry.
                storeCachedContent(summary.newContent(
                    html: createdBody ?? initialHTML, text: createdText ?? plainText ?? title
                ))
            }
            lastSyncedAt = Date()
            clearLastError()
            return note(for: summary.id) ?? workspaceNote
        } catch {
            if !(error is NoteAccessChanged) { handleBackendError(error) }
            throw error
        }
    }

    /// Queues a debounced HTML save for `noteID` and optimistically updates the note's displayed title/snippet
    /// only when they actually changed (eliminating unnecessary `@Observable` redraws on every keystroke).
    func scheduleSave(
        noteID: NoteID,
        htmlBody: String,
        expectedModifiedAt: Date? = nil,
        optimisticTitle: String? = nil,
        optimisticSnippet: String? = nil,
        optimisticPlainText: String? = nil,
        originalAccessRevision: Int? = nil
    ) {
        let noteID = resolvedNoteID(for: noteID)
        // Late editor callbacks must not reopen a paused queue.
        if let draft = conflictedDrafts[noteID] {
            updateConflictedDraft(
                noteID: noteID, localHTMLBody: htmlBody,
                localPlainText: optimisticPlainText ?? draft.localPlainText,
                title: optimisticTitle ?? draft.title, snippet: optimisticSnippet ?? draft.snippet
            )
            return
        }
        prefetchedOnly.remove(noteID)
        history?.stage(HistoryBody(htmlBody, optimisticPlainText ?? ""), for: noteID,
                       replacingDraft: promotedDraftOrigins[noteID])
        inFlightContentLoads.removeValue(forKey: noteID)?.cancel()
        if let error = unverifiedReads[noteID] {
            // Keep any new input in the recovery flow. No attempt to write
            // using the visible but unverified snapshot, even at the same date.
            let edit = NotesSyncCoordinator.Edit(htmlBody: htmlBody, plainText: optimisticPlainText,
                folderID: note(for: noteID)?.folderID ?? activeFolderID, accessRevision: syncCoordinator.accessRevision)
            preserveRejectedEdit(edit, for: noteID, error: error)
            return
        }
        if let index = noteIndexByID[noteID] {
            let row = noteRows[index]
            let updated = row.summary.updating(title: optimisticTitle, snippet: optimisticSnippet)
            if updated != row.summary {
                noteRows[index] = WorkspaceNote(summary: updated, uiState: row.uiState)
            }
        }

        if let cached = contentCache[noteID] {
            storeCachedContent(cached.updating(html: htmlBody, text: optimisticPlainText, title: optimisticTitle))
        }

        // If this note is a local optimistic draft still awaiting its Apple Notes ID, buffer the edit
        // so promotion automatically schedules the write under the confirmed ID with zero lost keystrokes.
        if isPendingDraftNote(noteID) {
            pendingDraftEdits[noteID] = BufferedDraftEdit(
                htmlBody: htmlBody,
                title: optimisticTitle,
                snippet: optimisticSnippet,
                plainText: optimisticPlainText,
                accessRevision: pendingDraftEdits[noteID]?.accessRevision ?? syncCoordinator.accessRevision
            )
            return
        }

        // A late callback after removal can still be recovered from the
        // journal above. A retired local ID is never an Apple Notes target.
        guard !noteID.isLocalDraft else { return }
        let effectiveExpectedDate = expectedModifiedAt
            ?? contentCache[noteID]?.modifiedAt
            ?? note(for: noteID)?.modifiedAt

        syncCoordinator.scheduleSave(
            noteID: noteID,
            htmlBody: htmlBody,
            plainText: optimisticPlainText,
            expectedModifiedAt: effectiveExpectedDate,
            folderID: note(for: noteID)?.folderID ?? activeFolderID,
            originalAccessRevision: originalAccessRevision
        )
    }

    /// Updates a stored conflicted draft in place if the user continues editing while resolving a conflict.
    func updateConflictedDraft(
        noteID: NoteID,
        localHTMLBody: String,
        localPlainText: String,
        title: String,
        snippet: String
    ) {
        guard var draft = conflictedDrafts[noteID] else { return }
        history?.stage(HistoryBody(localHTMLBody, localPlainText), for: noteID)
        draft.localHTMLBody = localHTMLBody
        draft.localPlainText = localPlainText
        draft.title = title
        draft.snippet = snippet
        conflictedDrafts[noteID] = draft
    }

    /// Read the other version without flushing, replacing the editor's baseline, or
    /// dismissing the conflict. A read error must never discard the only local copy.
    func reviewRemoteVersion(for id: NoteID) async throws -> NoteContent {
        guard conflictedDrafts[id] != nil else { throw CancellationError() }
        do {
            let folder = conflictedDrafts[id]?.sourceFolderID ?? activeFolderID
            let access = accessRevision
            let remote: NoteContent
            do {
                remote = try await backend.request { try await $0.fetchNoteContent(id: id, in: folder) }
            } catch let error as NoteBackendError where error == .changedDuringRead {
                // Retry a torn read once. No retry for a persistent disagreement
                // between representations or for any mutation.
                try await Task.sleep(for: .milliseconds(120))
                guard access == accessRevision, let draft = conflictedDrafts[id],
                      !draft.isDeletedRemotely, (draft.sourceFolderID ?? activeFolderID) == folder
                else { throw CancellationError() }
                remote = try await backend.request { try await $0.fetchNoteContent(id: id, in: folder) }
            }
            guard remote.id == id, conflictedDrafts[id] != nil, access == accessRevision else { throw CancellationError() }
            return remote
        } catch let error as NoteBackendError {
            handleBackendError(error, noteID: id)
            throw error
        }
    }

    /// Adopt only after a successful read. Keep both versions if either changed during review.
    func resolveUsingRemote(_ reviewed: NoteContent) async throws -> NoteContent {
        let id = reviewed.id
        guard !removalsInProgress.contains(id), decisionsInProgress.insert(id).inserted else { throw CancellationError() }
        defer { decisionsInProgress.remove(id) }
        let revision = accessRevision
        commitPendingEditorEdits(for: id)
        guard let draft = conflictedDrafts[id] else { throw CancellationError() }
        try await history?.protect(HistoryBody(draft.localHTMLBody, draft.localPlainText), for: id, kind: .conflict)
        let remote = try await reviewRemoteVersion(for: id)
        try Task.checkCancellation()
        guard revision == accessRevision else { throw CancellationError() }
        // Adopting Notes never writes to it. Its timestamp can settle after
        // the preview. Only accept that advance for an exact, visible body;
        // attachments and locked contents cannot be compared byte for byte.
        let settled = remote.modifiedAt > reviewed.modifiedAt && !remote.isLocked && remote.attachmentCount == 0
        guard (remote.modifiedAt == reviewed.modifiedAt || settled),
              remote.matchesPayload(reviewed), isCurrentDraft(draft) else {
            throw NoteBackendError.conflictDetected(id, remoteModifiedAt: remote.modifiedAt)
        }
        let (_, snippet) = AppleNotesHTMLCodec.extractTitleAndSnippet(from: remote.plainText)
        setQuoteLayout(nil, for: id)
        finishResolution(remote, snippet: snippet)
        return remote
    }

    /// The user's confirmation covers just the version shown in the review UI.
    /// Never enqueue an unguarded overwrite or retry it after a failed Apple Event.
    func resolveUsingLocal(_ reviewed: NoteContent, confirming risk: NoteProtectionReason? = nil) async throws {
        let id = reviewed.id
        guard !removalsInProgress.contains(id), decisionsInProgress.insert(id).inserted else { throw CancellationError() }
        defer { decisionsInProgress.remove(id) }
        let revision = accessRevision
        commitPendingEditorEdits(for: id)
        guard let draft = conflictedDrafts[id], !draft.isDeletedRemotely else { throw CancellationError() }
        guard let token = bodyWriteToken(for: id),
              ContentSafetyInspector().inspectHTML(draft.localHTMLBody).isEditable
        else { throw NoteBackendError.noteProtected(id) }
        if let reason = replacementSafety(of: reviewed).protectionReason,
           !reason.canConfirmEditing || risk != reason {
            throw NoteBackendError.noteProtected(id)
        }
        try await history?.protect(HistoryBody(reviewed.htmlBody, reviewed.plainText), for: id, kind: .conflict)
        try Task.checkCancellation()
        guard revision == accessRevision else { throw CancellationError() }
        guard isCurrentDraft(draft) else { throw CancellationError() }
        do {
            let saved = try await backend.request {
                try await $0.updateNoteBody(
                    id: id, htmlBody: draft.localHTMLBody,
                    expectedModifiedAt: reviewed.modifiedAt, expectedHTMLBody: reviewed.htmlBody,
                    expectedPlainText: reviewed.plainText, in: draft.sourceFolderID ?? activeFolderID,
                    validateAccess: { [self] in
                        guard bodyWriteToken(for: id) == token else { throw NoteAccessChanged() }
                    }
                )
            }
            guard revision == accessRevision else { throw CancellationError() }
            guard isCurrentDraft(draft) else {
                throw NoteBackendError.conflictDetected(id, remoteModifiedAt: saved.modifiedAt)
            }
            let quotes = try AppleNotesHTMLCodec.verifyBlockStyles(
                submitted: draft.localHTMLBody, saved: saved.htmlBody, text: saved.plainText,
                modifiedAt: saved.modifiedAt, previousHTML: reviewed.htmlBody
            )
            setQuoteLayout(quotes, for: id)
            finishResolution(NoteContent(
                id: id, title: draft.title, htmlBody: saved.htmlBody, plainText: saved.plainText ?? draft.localPlainText,
                attachmentCount: 0, isLocked: false, modifiedAt: saved.modifiedAt
            ), snippet: draft.snippet, savedHTML: saved.htmlBody)
        } catch is NoteAccessChanged {
            // The overwrite never left StickyNote. Both versions are still available.
            throw NoteBackendError.noteProtected(id)
        } catch {
            conflictedDrafts[id]?.isWriteUnconfirmed = true
            conflictedDrafts[id]?.readbackWarning = (error as? NoteBackendError)?.readbackWarning
            handleBackendError(error, noteID: id)
            throw error
        }
    }

    private func finishResolution(_ content: NoteContent, snippet: String, savedHTML: String? = nil) {
        // An explicit retry can succeed before the next connection poll.
        // Both callers verified the version and access revision after I/O.
        if !permissionState.isAuthorized { permissionState = .authorized }
        let id = content.id
        inFlightContentLoads.removeValue(forKey: id)?.cancel()
        syncCoordinator.cancelPendingSave(for: id)
        if let local = conflictedDrafts[id] {
            history?.confirm(HistoryBody(local.localHTMLBody, local.localPlainText), for: id, savedHTML: savedHTML)
        }
        conflictedDrafts[id] = nil
        updateUIState(for: id) { $0.listReview = nil }
        externalChangeRevisions[id] = nil
        prefetchedOnly.remove(id)
        syncCoordinator.recordConfirmedContent(content)
        storeCachedContent(content)
        updateSummary(from: content, snippet: snippet)
        didSave(id, saved: NoteRevision(modifiedAt: content.modifiedAt, htmlBody: content.htmlBody, plainText: content.plainText))
        // A keystroke can arrive before SwiftUI observes the cleared conflict.
        // Install the selected text in registered editors in this same turn.
        if openEditorRegistrations.values.contains(id) {
            NotificationCenter.default.post(name: .stickyNoteRemoteContent, object: self, userInfo: ["content": content])
        }
    }

    private func updateSummary(from content: NoteContent, snippet: String) {
        let id = content.id
        if let index = noteIndexByID[id] {
            let previous = noteRows[index].summary
            let summary = previous.updating(title: content.title, snippet: snippet,
                                            modifiedAt: content.modifiedAt, isLocked: content.isLocked)
            if previous != summary {
                verifiedSummaryRevision &+= 1
                noteRows[index] = WorkspaceNote(summary: summary, uiState: noteRows[index].uiState)
            }
        }
    }

    /// Discards an externally deleted note's unresolved local draft and removes the ghost entry from the deck.
    func discardExternallyDeletedNote(id: NoteID) async throws {
        let resolvedID = resolvedNoteID(for: id)
        guard let draft = conflictedDrafts[resolvedID], draft.isDeletedRemotely else { throw CancellationError() }
        try await retireConflict(draft, detached: false)
    }

    /// Leave Notes untouched. Only dismiss the exact version the user reviewed.
    func dismissDetachedConflict(_ draft: ConflictedNoteDraft) async throws {
        guard history != nil else { throw HistoryError.unavailable }
        try await retireConflict(draft, detached: true)
    }

    private func retireConflict(_ draft: ConflictedNoteDraft, detached: Bool) async throws {
        let resolvedID = draft.noteID
        guard !decisionsInProgress.contains(resolvedID), removalsInProgress.insert(resolvedID).inserted else { throw CancellationError() }
        defer { finishRemoval(of: resolvedID) }
        func validate() throws {
            try Task.checkCancellation()
            guard isCurrentDraft(draft), !detached || note(for: resolvedID) == nil else {
                throw NoteBackendError.conflictDetected(resolvedID, remoteModifiedAt: draft.remoteModifiedAt)
            }
        }
        try validate()
        try await history?.protect(HistoryBody(draft.localHTMLBody, draft.localPlainText), for: resolvedID, kind: .local)
        try validate()
        removeRecoveredDraft(resolvedID)
        if detached { await history?.flush() }
    }

    private func removeRecoveredDraft(_ resolvedID: NoteID) {
        history?.retire(resolvedID, as: .local)
        refreshGeneration += 1
        conflictedDrafts.removeValue(forKey: resolvedID)
        externalChangeRevisions.removeValue(forKey: resolvedID)
        removeCachedContent(for: resolvedID)
        syncCoordinator.cancelPendingSave(for: resolvedID)
        if lastErrorNoteID == resolvedID {
            clearLastError()
        }
        notes.removeAll { $0.id == resolvedID }
    }

    /// Saves the unsaved local draft of an externally deleted note as a fresh note in the active workspace,
    /// preserving its colour and pin state, then removes the deleted ghost entry.
    @discardableResult
    func recreateExternallyDeletedNote(
        from oldID: NoteID,
        htmlBody: String,
        title: String
    ) async -> WorkspaceNote? {
        let resolvedOldID = resolvedNoteID(for: oldID)
        commitPendingEditorEdits(for: resolvedOldID)
        guard let draft = conflictedDrafts[resolvedOldID], draft.isDeletedRemotely,
              let row = note(for: resolvedOldID), row.folderID == activeFolderID else { return nil }
        // The UI captures its confirmation before the asynchronous action starts.
        // Never retire a newer draft using an older request's body.
        guard Self.sameHTML(draft.localHTMLBody, htmlBody), !hasUncommittedEditorEdit(for: resolvedOldID) else {
            recordError(.resource("草稿有新的修改，请核对后再另存。"), noteID: resolvedOldID)
            return nil
        }
        guard !decisionsInProgress.contains(resolvedOldID), removalsInProgress.insert(resolvedOldID).inserted else { return nil }
        defer { finishRemoval(of: resolvedOldID) }
        do {
            let created = try await createNote(title: title, htmlBody: htmlBody, plainText: draft.localPlainText)
            updateUIState(for: created.id) { state in
                state.color = row.uiState.color
                state.isPinned = row.uiState.isPinned
                state.floatingFrame = row.uiState.floatingFrame
            }
            commitPendingEditorEdits(for: resolvedOldID)
            guard isCurrentDraft(draft) else {
                recordError(.resource("已另存一份。原草稿还有新的修改，已为你保留。"), noteID: resolvedOldID)
                return nil
            }
            removeRecoveredDraft(resolvedOldID)
            return note(for: created.id) ?? created
        } catch {
            return nil
        }
    }

    /// Immediately flushes any pending debounced save for `noteID`.
    func flushSave(noteID: NoteID) async {
        commitPendingEditorEdits(for: noteID)
        let targetID: NoteID
        if let draftTask = pendingDraftTasks[noteID] {
            guard let resolved = await draftTask.value else { return }
            targetID = resolved
        } else {
            targetID = resolvedNoteID(for: noteID)
        }
        commitPendingEditorEdits(for: targetID)
        _ = try? await syncCoordinator.flush(noteID: targetID)
    }

    /// A removed folder or a change of workspace can leave a conflict without
    /// a visible tab. Keep its live text reachable even when history is offline.
    var conflictsOutsideDeck: [ConflictedNoteDraft] {
        conflictedDrafts.values.filter { note(for: $0.noteID) == nil }
            .sorted { $0.noteID.rawValue < $1.noteID.rawValue }
    }

    var hasBufferedEditorInput: Bool {
        pendingEditCommitters.values.contains { $0.isDirty() }
    }

    var hasUnfinishedEdits: Bool {
        // A removal may be waiting for its first read of a missing note.
        // Keep its last displayed body available until the preflight settles.
        !removalsInProgress.isEmpty || history?.hasUnsavedDrafts == true ||
            !decisionsInProgress.isEmpty || !pendingDraftTasks.isEmpty || !pendingSaveNoteIDs.isEmpty ||
            hasBufferedEditorInput
    }

    /// Flushes all pending edits across every note before quitting or changing major state.
    func flushAllSaves() async {
        commitPendingEditorEdits()
        await awaitAllPendingDraftCreations()
        commitPendingEditorEdits()
        await syncCoordinator.flushAll()
        await history?.flush()
    }

    /// Cancels all scheduled and in-flight writes (used when termination flush exceeds its timeout).
    func cancelAllPendingSaves() {
        syncCoordinator.cancelAll()
    }

    /// Deletes a note (moving it to Apple Notes' Recently Deleted folder) and cleans up local UI metadata.
    func deleteNote(id: NoteID, presented: NoteSummary? = nil) async throws {
        let revision = accessRevision
        let id = resolvedNoteID(for: id)
        guard let row = note(for: id), row.folderID == activeFolderID else { throw NoteBackendError.noteNotFound(id) }
        guard removalsInProgress.insert(id).inserted else { throw CancellationError() }
        defer { finishRemoval(of: id) }
        commitPendingEditorEdits(for: id)
        func reportDeletionFailure(_ error: Error) {
            guard !(error is CancellationError) else { return }
            if case NoteBackendError.conflictDetected = error, conflictedDrafts[id] == nil {
                // A stale delete alone does not suspend the writer.
                recordError(.resource("备忘录中的内容已更改，已取消删除。"), noteID: id)
            } else if let backendError = error as? NoteBackendError {
                handleBackendError(backendError, noteID: id, source: .removal)
            } else if error is HistoryError {
                recordError(.resource("未能写入本地恢复记录，已取消删除。"), noteID: id)
            } else {
                recordError(.describing(error), noteID: id)
            }
        }
        if let draft = conflictedDrafts[id] {
            let error = NoteBackendError.conflictDetected(id, remoteModifiedAt: draft.remoteModifiedAt)
            reportDeletionFailure(error)
            throw error
        }
        if let presented, presented != row.summary {
            let error = NoteBackendError.conflictDetected(id, remoteModifiedAt: row.modifiedAt)
            reportDeletionFailure(error)
            throw error
        }
        // A delete only covers edits already present when it was requested.
        // History protection and the remote read both yield to the editor.
        let requestedEdit = syncCoordinator.pendingEditToken(for: id)
        let requestedEditCounter = syncCoordinator.editCounter(for: id)
        let requestedDraft = pendingDraftEdits[id]?.htmlBody
        func validateDeletion(expectingNoPendingSync: Bool) throws {
            try Task.checkCancellation()
            guard revision == accessRevision, activeFolderID == row.folderID,
                  conflictedDrafts[id] == nil else { throw CancellationError() }
            guard !hasUncommittedEditorEdit(for: id),
                  Self.sameHTML(pendingDraftEdits[id]?.htmlBody, requestedDraft),
                  syncCoordinator.editCounter(for: id) == requestedEditCounter,
                  (!expectingNoPendingSync || !syncCoordinator.hasPendingSave(for: id)) else {
                throw NoteBackendError.scriptExecutionFailed(.resource("便签有新的修改，已取消删除。"))
            }
        }
        if let history, hasPendingSave(for: id) {
            let pending = pendingDraftEdits[id]
            let cached = contentCache[id]
            if let html = pending?.htmlBody ?? cached?.htmlBody {
                let body = HistoryBody(html, pending?.plainText ?? cached?.plainText ?? "")
                do {
                    try await history.protect(body, for: id, kind: .removed)
                } catch {
                    reportDeletionFailure(error)
                    throw error
                }
            }
            try Task.checkCancellation()
            let currentID = resolvedNoteID(for: id)
            if let conflict = conflictedDrafts[currentID] {
                let error = NoteBackendError.conflictDetected(currentID, remoteModifiedAt: conflict.remoteModifiedAt)
                if revision == accessRevision, activeFolderID == row.folderID {
                    handleBackendError(error, noteID: currentID)
                }
                throw error
            }
            guard revision == accessRevision, activeFolderID == row.folderID else { throw CancellationError() }
            if let promoted = promotedDraftTargets[id] {
                // Never let the recursive entry drain newer input into the set
                // of edits the user had agreed to delete.
                guard let promotion = removalPromotions[id],
                      promotion.before.matchesSnapshot(cached),
                      promotion.after.matchesSnapshot(contentCache[promoted]),
                      promotion.editCounter == syncCoordinator.editCounter(for: promoted),
                      !hasUncommittedEditorEdit(for: promoted) else {
                    let error = NoteBackendError.scriptExecutionFailed(.resource("便签有新的修改，已取消删除。"))
                    handleBackendError(error, noteID: promoted)
                    throw error
                }
                return try await deleteNote(id: promoted)
            }
            guard note(for: id) != nil else {
                let error = NoteBackendError.noteNotFound(id)
                reportDeletionFailure(error)
                throw error
            }
        }
        if isPendingDraftNote(id) {
            do {
                try validateDeletion(expectingNoPendingSync: false)
            } catch {
                reportDeletionFailure(error)
                throw error
            }
            history?.retire(id, as: .removed)
            onWillRemoveNote?(id, .delete)
            draftDeletionGrants[id] = syncCoordinator.accessRevision
            pendingDraftEdits.removeValue(forKey: id)
            refreshGeneration += 1
            removeCachedContent(for: id)
            notes.removeAll { $0.id == id }
            return
        }
        // Settle any in-flight write and pause debounced saves for `requestedEdit` only;
        // if any newer edit arrives while waiting, abort immediately without discarding it.
        let pauseResult = await syncCoordinator.pauseForDeletion(
            for: id,
            expectedToken: requestedEdit,
            expectedCounter: requestedEditCounter,
            hasNewEditorEdit: { hasUncommittedEditorEdit(for: id) }
        )
        if case .newerEditArrived = pauseResult {
            let error = NoteBackendError.scriptExecutionFailed(.resource("便签有新的修改，已取消删除。"))
            handleBackendError(error, noteID: id)
            throw error
        }
        do {
            if let draft = conflictedDrafts[id] {
                throw NoteBackendError.conflictDetected(id, remoteModifiedAt: draft.remoteModifiedAt)
            }
            try validateDeletion(expectingNoPendingSync: true)
            var version = syncCoordinator.confirmedVersion(for: id)
            if row.isLocked {
                // An open editor can retain its pre-lock revision. Keep its
                // date guard, but never request or compare the hidden body.
                guard requestedEdit == nil else { throw NoteBackendError.noteLocked(id) }
                guard version.date == nil || version.date == row.modifiedAt else {
                    throw NoteBackendError.conflictDetected(id, remoteModifiedAt: row.modifiedAt)
                }
                version = (row.modifiedAt, nil, nil)
            } else {
                // Reading the body to delete it cannot itself authorize a new
                // revision. A hover cache likewise never counts as review.
                var expected = evictedRevisions[id]
                if expected == nil, version.body == nil || prefetchedOnly.contains(id) {
                    expected = .listing(row.summary)
                }
                if case .listing(let listed) = expected, !listed.hasDeletionBaseline {
                    // The tab opens the editor on failure. A fresh delete there
                    // will be checked against the page the user actually saw.
                    throw NoteBackendError.deletionNeedsReview
                }
                let original = try await backend.request { try await $0.fetchNoteContent(id: id, in: row.folderID) }
                try validateDeletion(expectingNoPendingSync: true)
                if original.isLocked {
                    removeCachedContent(for: id)
                    throw NoteBackendError.noteLocked(id)
                }
                guard original.id == id, original.modifiedAt == (version.date ?? row.modifiedAt),
                      expected?.matches(original) ?? true,
                      version.body == nil || Self.sameHTML(original.htmlBody, version.body),
                      version.text.map({ $0.utf8.elementsEqual(original.plainText.utf8) }) ?? true else {
                    // Forgetting the prior revision would let an immediate retry
                    // adopt an unseen same-second replacement as its own baseline.
                    throw NoteBackendError.conflictDetected(id, remoteModifiedAt: original.modifiedAt)
                }
                if let history, ContentSafetyInspector().inspect(original).canArchiveBody {
                    try await history.protect(HistoryBody(original.htmlBody, original.plainText), for: id, kind: .removed)
                }
                version = (original.modifiedAt, original.htmlBody, original.plainText)
            }
            try validateDeletion(expectingNoPendingSync: true)
            try await backend.request {
                try await $0.deleteNote(
                    id: id, in: row.folderID, expectedModifiedAt: version.date ?? row.modifiedAt,
                    expectedHTMLBody: version.body, expectedPlainText: version.text, expectedLocked: row.isLocked
                )
            }
        } catch {
            // Restore the queue, not the editor. Marked text may still be
            // composed or cancelled and must not discard a previous edit.
            syncCoordinator.finishDeletion(for: id, restore: conflictedDrafts[id] == nil)
            if error is CancellationError {
                throw error
            }
            if case NoteBackendError.noteNotFound(let missing) = error, missing == id {
                try await protectMissingNote(id, in: row.folderID, access: revision)
            }
            reportDeletionFailure(error)
            throw error
        }
        syncCoordinator.finishDeletion(for: id, restore: false)
        try await preserveLateEdits(afterRemoving: id)
        history?.retire(id, as: .removed)
        finishConfirmedRemoval(id, action: .delete)
    }

    private func finishConfirmedRemoval(_ id: NoteID, action: NoteRemoval) {
        onWillRemoveNote?(id, action)
        refreshGeneration += 1
        if action == .delete { metadataStore.removeState(for: id) }
        externalChangeRevisions.removeValue(forKey: id)
        conflictedDrafts.removeValue(forKey: id)
        removeCachedContent(for: id)
        notes.removeAll { $0.id == id }
        normalizeDeckOrder()
    }

    // A failed move/delete may be the first indication of an external removal.
    // Keep the editor and cached page until SQLite confirms the checkpoint.
    private func protectMissingNote(_ id: NoteID, in folder: NoteFolderID, access: Int) async throws {
        guard conflictedDrafts[id] == nil, !hasPendingSave(for: id) else { return }
        do {
            try await protectDisplayedContent(id, in: folder, access: access)
        } catch {
            if !(error is CancellationError) { recordError(.describing(error), noteID: id) }
            throw error
        }
    }

    private func preserveLateEdits(afterRemoving id: NoteID) async throws {
        commitPendingEditorEdits(for: id)
        if hasPendingSave(for: id) { await flushSave(noteID: id) }
        if conflictedDrafts[id] != nil || hasPendingSave(for: id) { throw NoteBackendError.noteNotFound(id) }
    }

    /// Archives a note by moving it to the configured archive folder in Apple Notes.
    func archiveNote(id: NoteID) async throws {
        let revision = accessRevision
        guard let destinationID = archiveFolderID, destinationID != activeFolderID else {
            throw NoteBackendError.folderNotFound(archiveFolderID ?? NoteFolderID(""))
        }

        commitPendingEditorEdits(for: id)
        guard let id = await awaitDraftResolution(for: id) else {
            throw NoteBackendError.noteNotFound(id)
        }
        guard let row = note(for: id), row.folderID == activeFolderID else { throw NoteBackendError.noteNotFound(id) }
        guard removalsInProgress.insert(id).inserted else { throw CancellationError() }
        defer { finishRemoval(of: id) }
        commitPendingEditorEdits(for: id)
        do {
            if syncCoordinator.hasPendingSave(for: id) {
                try await syncCoordinator.flush(noteID: id)
            }
            if let draft = conflictedDrafts[id] {
                throw NoteBackendError.conflictDetected(id, remoteModifiedAt: draft.remoteModifiedAt)
            }
            // Waiting for draft promotion and flushing can yield to a new
            // composition, a different archive selection or a workspace switch.
            try Task.checkCancellation()
            guard activeFolderID == row.folderID, archiveFolderID == destinationID,
                  revision == accessRevision, !hasPendingSave(for: id) else {
                throw NoteBackendError.scriptExecutionFailed(.resource("便签仍在编辑或工作区已变化，已取消归档。"))
            }
            try await backend.request { try await $0.moveNote(id: id, to: destinationID, from: row.folderID) }
            try await preserveLateEdits(afterRemoving: id)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as NoteBackendError {
            if case .noteNotFound(let missing) = error, missing == id {
                try await protectMissingNote(id, in: row.folderID, access: revision)
            }
            handleBackendError(error, noteID: id, source: .removal)
            throw error
        } catch {
            recordError(.describing(error), noteID: id)
            throw error
        }
        finishConfirmedRemoval(id, action: .archive)
    }

    /// Opens the note in Apple's native Notes app.
    func openInNotesApp(id: NoteID) async throws {
        guard let id = await awaitDraftResolution(for: id) else {
            throw NoteBackendError.noteNotFound(id)
        }
        do {
            try await backend.request { try await $0.openInNotesApp(id: id) }
        } catch {
            handleBackendError(error, noteID: id)
            throw error
        }
    }

    /// Cycles the sticky colour of a note.
    func cycleColor(for id: NoteID) {
        updateUIState(for: id) { state in
            state.color = state.color.next()
        }
    }

    /// Sets a specific sticky colour for a note from the editor colour palette popover.
    func setColor(_ color: NoteColor, for id: NoteID) {
        updateUIState(for: id) { state in
            state.color = color
        }
    }

    /// Finish encoding existing edits before making the editor read-only.
    /// The queued save still belongs to the user and keeps its version guard.
    @discardableResult
    func setReadOnly(_ value: Bool, for id: NoteID) -> Bool {
        let id = resolvedNoteID(for: id)
        guard let row = note(for: id) else { return false }
        guard row.uiState.isReadOnly != value else { return true }
        if value {
            commitPendingEditorEdits(for: id)
            // An IME can still own marked text after draining committed input.
            guard !hasUncommittedEditorEdit(for: id) else { return false }
            bodyWriteTokens[id] = nil
        }
        updateUIState(for: id) { $0.isReadOnly = value }
        return true
    }

    /// Toggles the pinned state of a note.
    func togglePin(for id: NoteID) {
        updateUIState(for: id) { state in
            state.isPinned.toggle()
        }
    }

    /// Persists the floating window frame for a note, skipping redundant no-op updates.
    func updateFloatingFrame(_ frame: NoteRect?, for id: NoteID) {
        if let frame, !(frame.x.isFinite && frame.y.isFinite && frame.width.isFinite && frame.height.isFinite) {
            return
        }
        if let index = noteIndexByID[id] {
            guard notes[index].uiState.floatingFrame != frame else { return }
            updateUIState(for: id) { state in
                state.floatingFrame = frame
            }
            return
        }
        // Preserve recent floating frame edits even if a workspace switch cleared `notes` before the window closed.
        if var persisted = metadataStore.uiState(for: id), persisted.floatingFrame != frame {
            persisted.floatingFrame = frame
            metadataStore.save(persisted, for: id)
        }
    }

    /// Reorders a note in the edge deck and persists updated ordering weights.
    func reorderNote(id: NoteID, toIndex destinationIndex: Int) {
        guard let sourceIndex = noteIndexByID[id] else { return }
        let clampedDestination = min(max(destinationIndex, 0), max(notes.count - 1, 0))
        guard sourceIndex != clampedDestination else { return }

        var reordered = notes
        let moved = reordered.remove(at: sourceIndex)
        reordered.insert(moved, at: clampedDestination)
        normalizeDeckOrder(reordered)
    }

    /// Returns whether a note currently has unsaved local edits queued in the sync coordinator or editor debounce buffer.
    func hasPendingSave(for id: NoteID) -> Bool {
        let resolvedID = resolvedNoteID(for: id)
        return pendingDraftTasks[resolvedID] != nil
            || pendingSaveNoteIDs.contains(resolvedID)
            || syncCoordinator.hasPendingSave(for: resolvedID)
            || hasUncommittedEditorEdit(for: resolvedID)
    }

    private func hasUncommittedEditorEdit(for id: NoteID) -> Bool {
        pendingEditCommitters.values.contains { $0.noteID == id && $0.isDirty() }
    }

    // MARK: - Private Helpers

    private func performSingleWorkspaceProbe(folderID: NoteFolderID) async -> Bool {
        let observedGeneration = refreshGeneration
        let returning = recheckAfterNotes
        recheckAfterNotes = false
        do {
            let remoteStates = try await backend.fetchFolderNoteStates(in: folderID)
            lastWorkspaceProbeAt = Date()

            // Discard stale probe results if the user switched folders or mutated notes while awaiting.
            guard activeFolderID == folderID, refreshGeneration == observedGeneration else {
                return false
            }

            // Count matches once instead of allocating copies of the entire
            // workspace and four ID sets for every idle poll.
            var matched = 0
            var actionableRemovedIDs = Set<NoteID>()
            var hasExternalEdit = false
            let conflicts = conflictedDrafts
            for row in noteRows where pendingDraftTasks[row.id] == nil {
                guard let date = remoteStates[row.id] else {
                    if !removalsInProgress.contains(row.id), conflicts[row.id]?.isDeletedRemotely != true,
                       !hasPendingSave(for: row.id) {
                        actionableRemovedIDs.insert(row.id)
                    }
                    continue
                }
                matched += 1
                if removalsInProgress.contains(row.id) { continue }
                // A move back into this folder can restore the original ID
                // and timestamp. It still changes which recovery actions apply.
                if let draft = conflicts[row.id], draft.isDeletedRemotely, draft.sourceFolderID == folderID {
                    hasExternalEdit = true
                    break
                }
                guard date.timeIntervalSince1970 > 0 else { continue }
                // A known but unconfirmed rollback needs one page retry, not
                // another full folder listing on every background poll.
                let localDate = stalePreviews[row.id] ?? contentCache[row.id]?.modifiedAt ?? row.modifiedAt
                let baseline = max(localDate, conflicts[row.id]?.remoteModifiedAt ?? .distantPast)
                let delta = date.timeIntervalSince(baseline)
                if delta > 0.5 || (delta < -0.5 && conflicts[row.id] == nil), !hasPendingSave(for: row.id) {
                    hasExternalEdit = true
                    break
                }
            }
            let noAdditions = matched == remoteStates.count

            // A color-only edit can leave title, snippet and time unchanged.
            // On returning from Notes check just mounted pages, once per ID.
            // Ordinary background ticks keep the rotating idle budget.
            if returning {
                for id in Set(openEditorRegistrations.values) {
                    guard !Task.isCancelled, activeFolderID == folderID,
                          observedGeneration == refreshGeneration else { return false }
                    // Match the folder probe's tolerance. A subsecond change is
                    // too small to trigger a summary refresh but can hide a style edit.
                    if let date = remoteStates[id], let baseline = contentCache[id]?.modifiedAt ?? note(for: id)?.modifiedAt,
                       date.timeIntervalSince1970 <= 0 || abs(date.timeIntervalSince(baseline)) <= 0.5 {
                        await revalidatePage(id)
                    }
                }
            }
            if noAdditions && actionableRemovedIDs.isEmpty && !hasExternalEdit {
                if !returning { await recheckPageIfNeeded() }
                return false
            }

            // Fast path 1: Only deletions or moves-out occurred — remove immediately in 1 single round-trip.
            if noAdditions && !hasExternalEdit && !actionableRemovedIDs.isEmpty {
                var waiting = false
                for id in actionableRemovedIDs where !removalsInProgress.contains(id) {
                    if recordReplacedContent(for: id) { waiting = true }
                }
                if waiting {
                    await history?.flush()
                    guard !Task.isCancelled, activeFolderID == folderID,
                          refreshGeneration == observedGeneration else { return false }
                }
                applyExternallyRemovedNotes(actionableRemovedIDs)
                lastSyncedAt = Date()
                return false
            }

            // Fast path 2: Additions, moves-in, or external edits occurred — fetch updated summaries in background.
            await refreshActiveWorkspace(isBackground: true)
            return false
        } catch let error as NoteBackendError {
            guard activeFolderID == folderID, refreshGeneration == observedGeneration, !Task.isCancelled else {
                return false
            }
            if error == .permissionDenied { handleBackendError(error) }
            if case .folderNotFound(let missingFolderID) = error, missingFolderID == folderID {
                handleBackendError(error)
                return true
            }
            return false
        } catch {
            return false
        }
    }

    private func recheckPageIfNeeded() async {
        guard !openEditorRegistrations.isEmpty || !stalePreviews.isEmpty else { return }
        let mounted = Set(openEditorRegistrations.values)
        var pages = mounted
        for (id, date) in stalePreviews where note(for: id)?.modifiedAt != date {
            pages.insert(id)
        }
        let ids = pages.filter { id in
            guard let row = note(for: id), !row.isLocked || mounted.contains(id) else { return false }
            return inFlightContentLoads[id] == nil && !hasPendingSave(for: id) &&
                conflictedDrafts[id] == nil && !removalsInProgress.contains(id)
        }.sorted { $0.rawValue < $1.rawValue }
        guard !ids.isEmpty else { return }
        // Retry a missed delivery at the next normal poll. Otherwise rotate
        // through editors, reading at most one body every three idle polls.
        let retry = ids.filter {
            note(for: $0)?.isLocked == false && (stalePreviews[$0] != nil ||
                (contentCache[$0] == nil && externalChangeRevisions[$0] != nil) ||
                unverifiedReads[$0] != nil || (lastLoadErrorRevision != nil && lastErrorNoteID == $0))
        }
        unchangedProbes += 1
        let regular = unchangedProbes >= 3
        if regular { unchangedProbes = 0 }
        // A permanently failing page must not starve its neighbours.
        // Unlocking may not change the date. Rotate visible locked pages on
        // the same budget. The bridge checks the lock before reading any body.
        let candidates = regular ? ids.filter {
            contentCache[$0] != nil || retry.contains($0) || note(for: $0)?.isLocked == true
        } : retry
        guard !candidates.isEmpty else { return }
        let id = candidates[editorProbeIndex % candidates.count]
        if regular { editorProbeIndex &+= 1 }
        await revalidatePage(id)
    }

    private func revalidatePage(_ id: NoteID) async {
        let mounted = openEditorRegistrations.values.contains(id)
        guard permissionState == .authorized, mounted || stalePreviews[id] != nil,
              let row = note(for: id), !row.isLocked || mounted,
              !hasPendingSave(for: id), conflictedDrafts[id] == nil, !removalsInProgress.contains(id),
              inFlightContentLoads[id] == nil else { return }
        let generation = refreshGeneration
        let prior = contentCache[id]
        let failedRead = lastLoadErrorRevision
        // The normal read protects the prior version in history, coalesces
        // concurrent reads and rejects edits or folder changes during I/O.
        // A closed page may refresh its preview but a background read is
        // never evidence that the user has reviewed the replacement.
        guard let content = try? await loadNoteContent(id: id, prefetch: !mounted, requireOpenEditor: mounted),
              !Task.isCancelled, generation == refreshGeneration, !hasPendingSave(for: id),
              !removalsInProgress.contains(id), conflictedDrafts[id] == nil else { return }
        clearRecoveredLoadError(for: id, revision: failedRead)
        guard openEditorRegistrations.values.contains(id),
              prior?.matchesSnapshot(contentCache[id]) ?? (contentCache[id] == nil) else { return }
        if row.isLocked == content.isLocked, content.matchesSnapshot(prior) {
            if unverifiedReads[id] != nil { unverifiedReads[id] = nil }
            stalePreviews[id] = nil
            return
        }
        deliverToOpenEditor(content)
    }

    // Only a receiving editor can confirm a new write baseline. Leave a
    // missed delivery invalidated so the next poll retries, including MCP edits.
    private func deliverToOpenEditor(_ content: NoteContent) {
        let id = content.id
        invalidateExternalContent(for: id, modifiedAt: content.modifiedAt)
        if let row = note(for: id), content.modifiedAt < row.modifiedAt { stalePreviews[id] = content.modifiedAt }
        NotificationCenter.default.post(name: .stickyNoteRemoteContent, object: self, userInfo: ["content": content])
    }

    private func applyExternallyRemovedNotes(_ removedIDs: Set<NoteID>) {
        var idsToRemove: Set<NoteID> = []
        for id in removedIDs {
            if isPendingDraftNote(id) || hasPendingSave(for: id) {
                continue
            }
            if var conflict = conflictedDrafts[id] {
                if !conflict.isDeletedRemotely {
                    conflict.isDeletedRemotely = true
                    conflictedDrafts[id] = conflict
                }
                continue
            }
            if !removalsInProgress.contains(id), canDiscardDisplayedContent(id) { idsToRemove.insert(id) }
        }

        guard !idsToRemove.isEmpty else { return }
        refreshGeneration += 1
        for id in idsToRemove {
            forgetExternalRemoval(id)
        }
        notes.removeAll { idsToRemove.contains($0.id) }
    }

    /// An external deletion or move can remove the only confirmed copy
    /// of a previously blank note. Preserve what the user actually saw.
    private func forgetExternalRemoval(_ id: NoteID) {
        externalChangeRevisions.removeValue(forKey: id)
        removeCachedContent(for: id)
    }

    private func applyFreshnessProbeResult(remoteModifiedAt: Date, for id: NoteID) async {
        guard !removalsInProgress.contains(id), !hasPendingSave(for: id), conflictedDrafts[id] == nil else { return }
        let baseline = contentCache[id]?.modifiedAt
            ?? note(for: id)?.modifiedAt
        // 0.5s tolerance ignores float noise while catching every 1-second Apple Events timestamp update.
        guard let baseline, remoteModifiedAt.timeIntervalSince1970 > 0 else { return }
        let delta = remoteModifiedAt.timeIntervalSince(baseline)
        if delta < -0.5 {
            stalePreviews[id] = remoteModifiedAt
            inFlightContentLoads[id]?.summaryChanged = true
            await revalidatePage(id)
        } else if delta > 0.5 {
            let generation = refreshGeneration
            if recordReplacedContent(for: id) { await history?.flush() }
            guard !Task.isCancelled, refreshGeneration == generation,
                  !removalsInProgress.contains(id), !hasPendingSave(for: id), conflictedDrafts[id] == nil,
                  canDiscardDisplayedContent(id) else { return }
            invalidateExternalContent(for: id, modifiedAt: remoteModifiedAt)
            updateModifiedDate(remoteModifiedAt, for: id)
        }
    }

    /// A pending snapshot belongs to the live editor. It may be reopened
    /// before Notes replies, but must never grant a persistent decision.
    func editorListReview(for id: NoteID) -> NoteListReview? {
        guard conflictedDrafts[id] == nil else { return nil }
        if syncCoordinator.hasPendingSave(for: id) || pendingDraftEdits[id] != nil,
           let local = contentCache[id], local.htmlBody.contains("<ul>") {
            return NoteListReview(date: local.modifiedAt, html: local.htmlBody, text: local.plainText)
        }
        return note(for: id)?.uiState.listReview
    }

    @discardableResult
    func confirmEditorList(_ content: NoteContent, reason: NoteProtectionReason) -> Bool {
        let id = content.id
        guard reason == .unverifiedList, !id.isLocalDraft, !hasPendingSave(for: id), unverifiedReads[id] == nil,
              conflictedDrafts[id] == nil, stalePreviews[id] == nil,
              content.matchesSnapshot(contentCache[id]), replacementSafety(of: content) == .readOnly(.unverifiedList)
        else { return false }
        let review = NoteListReview(date: content.modifiedAt, html: content.htmlBody, text: content.plainText)
        updateUIState(for: id) { $0.listReview = review }
        return true
    }

    private func recordListReceipt(for id: NoteID, submitted: String, saved: NoteRevision) {
        // Only a successful local editor write establishes provenance. A
        // fresh receipt never approves losing newly introduced formatting.
        guard !syncCoordinator.hasPendingSave(for: id), conflictedDrafts[id] == nil else { return }
        var review: NoteListReview?
        if let text = saved.plainText, submitted.contains("<ul>"), saved.htmlBody.contains("<ul"),
           ContentSafetyInspector().inspectHTML(submitted, purpose: .review) == .readOnly(.unverifiedList) {
            review = NoteListReview(date: saved.modifiedAt, html: saved.htmlBody, text: text)
        }
        if note(for: id)?.uiState.listReview != review {
            updateUIState(for: id) { $0.listReview = review }
        }
    }

    private func setQuoteLayout(_ layout: NoteQuoteLayout?, for id: NoteID) {
        guard note(for: id)?.uiState.quoteLayout != layout else { return }
        updateUIState(for: id) { $0.quoteLayout = layout }
    }

    // Notes can introduce formatting when normalizing a save. Never let a
    // second buffered edit silently simplify that new version. Ordinary saves
    // retain the live text storage, selection, undo history and original spaces.
    private func acceptEditorReceipt(_ saved: NoteRevision, for id: NoteID, submitted: String) throws {
        let mounted = openEditorRegistrations.values.contains(id)
        let pending = hasPendingSave(for: id)
        guard (mounted || pending), !Self.sameHTML(submitted, saved.htmlBody),
              let reason = ContentSafetyInspector().inspectHTML(saved.htmlBody, purpose: .review).protectionReason,
              !(reason == .unverifiedList && submitted.contains("<ul>")) else {
            didSave(id, saved: saved)
            return
        }
        if pending {
            throw NoteBackendError.conflictDetected(id, remoteModifiedAt: saved.modifiedAt)
        }
        didSave(id, saved: saved)
        if let content = contentCache[id] {
            NotificationCenter.default.post(name: .stickyNoteRemoteContent, object: self, userInfo: ["content": content])
        }
    }

    private func didSave(_ id: NoteID, saved: NoteRevision) {
        refreshGeneration += 1
        updateModifiedDate(saved.modifiedAt, for: id)
        updateCachedRevision(saved, for: id)
        trimContentCache()
        releaseUnusedRevision(for: id)
        lastSyncedAt = Date()
        if lastErrorNoteID == id { clearLastError() }
    }

    /// Treat a failed Apple Event as indeterminate, including timeouts and worker exits.
    /// The queue has stopped. Route even the editor's still-buffered keystrokes to this draft.
    private func preserveRejectedEdit(_ edit: NotesSyncCoordinator.Edit, for id: NoteID, error: Error) {
        let cached = contentCache[id]
        let summary = note(for: id)
        let remoteDate: Date
        let unconfirmed: Bool
        if case let NoteBackendError.conflictDetected(_, date) = error {
            remoteDate = date
            unconfirmed = false
        } else {
            remoteDate = cached?.modifiedAt ?? summary?.modifiedAt ?? .distantPast
            unconfirmed = true
        }
        conflictedDrafts[id] = ConflictedNoteDraft(
            noteID: id, localHTMLBody: edit.htmlBody,
            localPlainText: edit.plainText ?? cached?.plainText ?? "",
            title: summary?.title ?? "", snippet: summary?.snippet ?? "",
            remoteModifiedAt: remoteDate, isWriteUnconfirmed: unconfirmed,
            readbackWarning: (error as? NoteBackendError)?.readbackWarning,
            sourceFolderID: edit.folderID ?? summary?.folderID
        )
        removeCachedContent(for: id)
        syncCoordinator.forgetRevision(for: id)
        if hasUncommittedEditorEdit(for: id) { commitPendingEditorEdits(for: id) }
        handleBackendError(error, noteID: id)
    }

    private func storeCachedContent(_ content: NoteContent) {
        let id = content.id
        stalePreviews[id] = nil
        // Hovering a tab cannot count as reviewing a replacement.
        if !prefetchedOnly.contains(id) { evictedRevisions[id] = nil }
        stagedExternalVersions.remove(id)
        contentCache[id] = content
        touchCacheLRU(id)
        trimContentCache()
    }

    // A mounted editor's body may be our last recoverable copy if Notes
    // removes it. Allow temporary overflow only while all pages are in use.
    private func trimContentCache() {
        guard contentCacheOrder.count > Self.maxCachedContentEntries else { return }
        let open = Set(openEditorRegistrations.values).union(removalsInProgress)
            .union(stagedExternalVersions.filter { externalBackupPending($0) })
        while contentCacheOrder.count > Self.maxCachedContentEntries {
            guard let index = contentCacheOrder.firstIndex(where: { prefetchedOnly.contains($0) && !open.contains($0) })
                ?? contentCacheOrder.firstIndex(where: { !open.contains($0) && !hasPendingSave(for: $0) })
            else { return }
            let evicted = contentCacheOrder.remove(at: index)
            if prefetchedOnly.remove(evicted) == nil, evictedRevisions[evicted] == nil,
               note(for: evicted)?.isLocked == false {
                let version = syncCoordinator.confirmedVersion(for: evicted)
                if let body = version.body {
                    evictedRevisions[evicted] = EvictedRevision(html: body, text: version.text)
                }
            }
            stagedExternalVersions.remove(evicted)
            contentCache.removeValue(forKey: evicted)
            syncCoordinator.forgetRevision(for: evicted)
        }
    }

    private func touchCacheLRU(_ id: NoteID) {
        if let existingIndex = contentCacheOrder.firstIndex(of: id) {
            contentCacheOrder.remove(at: existingIndex)
        }
        contentCacheOrder.append(id)
    }

    func isRemovingNote(_ id: NoteID) -> Bool {
        removalsInProgress.contains(id)
    }

    private func finishRemoval(of id: NoteID) {
        removalsInProgress.remove(id)
        removalPromotions[id] = nil
        releaseUnusedRevision(for: id)
        trimContentCache()
    }

    private func releaseUnusedRevision(for id: NoteID) {
        guard !openEditorRegistrations.values.contains(id) else { return }
        settledEditorChecks.removeValue(forKey: id)?.cancel()
        inFlightContentLoads[id]?.deferredReview = nil
        // A failed delete can still need this baseline to restore a discarded edit.
        guard contentCache[id] == nil, !removalsInProgress.contains(id) else { return }
        // The coordinator also protects pending and in-flight writes.
        syncCoordinator.forgetRevision(for: id)
    }

    // A summary, a hover prefetch or a missed delivery cannot stand in for
    // seeing the new body. Keep the last reviewed digest even across retries.
    private func reviewedRevision(for id: NoteID) -> EvictedRevision? {
        if let reviewed = evictedRevisions[id] { return reviewed }
        guard !prefetchedOnly.contains(id), let prior = contentCache[id], !prior.isLocked else { return nil }
        return EvictedRevision(html: prior.htmlBody, text: prior.plainText)
    }

    private func invalidateExternalContent(for id: NoteID, modifiedAt: Date) {
        // A changed timestamp can be the only evidence of an external format edit.
        let listed = note(for: id).flatMap { $0.isLocked ? nil : EvictedRevision.listing($0.summary) }
        let reviewed = reviewedRevision(for: id) ?? listed
        removeCachedContent(for: id)
        evictedRevisions[id] = reviewed
        externalChangeRevisions[id] = modifiedAt
    }

    private func removeCachedContent(for id: NoteID) {
        if unverifiedReads[id] != nil { unverifiedReads[id] = nil }
        stalePreviews[id] = nil
        inFlightContentLoads.removeValue(forKey: id)?.cancel()
        prefetchedOnly.remove(id)
        evictedRevisions[id] = nil
        stagedExternalVersions.remove(id)
        contentCache.removeValue(forKey: id)
        releaseUnusedRevision(for: id)
        contentCacheOrder.removeAll { $0 == id }
    }

    private func clearContentCache() {
        for task in settledEditorChecks.values { task.cancel() }
        settledEditorChecks.removeAll()
        unverifiedReads.removeAll()
        stalePreviews.removeAll()
        prefetchedOnly.removeAll()
        stagedExternalVersions.removeAll()
        evictedRevisions.removeAll()
        for task in inFlightContentLoads.values { task.cancel() }
        inFlightContentLoads.removeAll()
        for id in contentCache.keys { syncCoordinator.forgetRevision(for: id) }
        contentCache.removeAll()
        contentCacheOrder.removeAll()
    }

    private func invalidatesCache(_ summary: NoteSummary, previous: WorkspaceNote) -> Bool {
        summary.modifiedAt > previous.modifiedAt || summary.isLocked != previous.isLocked
            || contentCache[summary.id].map { summary.modifiedAt.timeIntervalSince($0.modifiedAt) > 0.5 } == true
    }

    // Queue the affected preimages together. The merge rechecks each cache
    // entry after this wait so one failed snapshot cannot evict its page or
    // prevent updates to other notes in the same folder.
    private func prepareExternalVersions(for summaries: [NoteSummary]) -> Bool {
        guard history != nil, !contentCache.isEmpty else { return false }
        var pending = false
        var missing = Set(contentCache.keys)
        for summary in summaries where missing.remove(summary.id) != nil {
            let id = summary.id
            guard !removalsInProgress.contains(id), !summary.isLocked,
                  let previous = note(for: id), invalidatesCache(summary, previous: previous),
                  !hasPendingSave(for: id), conflictedDrafts[id] == nil else { continue }
            if recordReplacedContent(for: id) { pending = true }
        }
        for id in missing where !hasPendingSave(for: id) && conflictedDrafts[id] == nil && !removalsInProgress.contains(id) {
            if recordReplacedContent(for: id) { pending = true }
        }
        return pending
    }

    private func mergeSummaries(_ incomingSummaries: [NoteSummary]) {
        let existingByID = Dictionary(notes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        var deduplicatedSummaries: [NoteSummary] = []
        var seenIncomingIDs: Set<NoteID> = []
        for summary in incomingSummaries where seenIncomingIDs.insert(summary.id).inserted {
            deduplicatedSummaries.append(summary)
        }

        // Pending creations count as unsaved notes. Keep them in deck order
        // because a draft may have been moved before its Apple Notes ID arrived.
        var preservedUnsavedNotes: [WorkspaceNote] = []
        var preservedUnsavedIDs: Set<NoteID> = []
        for existingNote in notes where !seenIncomingIDs.contains(existingNote.id) {
            let id = existingNote.id
            if hasPendingSave(for: id) || removalsInProgress.contains(id)
                || (conflictedDrafts[id] == nil && !canDiscardDisplayedContent(id)) {
                preservedUnsavedNotes.append(existingNote)
                preservedUnsavedIDs.insert(existingNote.id)
            } else if var conflict = conflictedDrafts[existingNote.id] {
                if !conflict.isDeletedRemotely {
                    conflict.isDeletedRemotely = true
                    conflictedDrafts[existingNote.id] = conflict
                }
                preservedUnsavedNotes.append(existingNote)
                preservedUnsavedIDs.insert(existingNote.id)
            }
        }

        // Returning from another folder must also restore local-only rows. Notes
        // cannot return a summary for a failed creation or a deleted original.
        for (id, draft) in conflictedDrafts where existingByID[id] == nil && !seenIncomingIDs.contains(id) {
            guard draft.sourceFolderID == activeFolderID ||
                  !folders.contains(where: { $0.id == draft.sourceFolderID }),
                  let folderID = activeFolderID else { continue }
            let summary = NoteSummary(
                id: id, folderID: folderID, title: draft.title, snippet: draft.snippet,
                createdAt: draft.remoteModifiedAt, modifiedAt: draft.remoteModifiedAt, isLocked: false
            )
            conflictedDrafts[id]?.isDeletedRemotely = true
            preservedUnsavedNotes.append(WorkspaceNote(summary: summary, uiState: metadataStore.uiState(for: id) ?? NoteUIState()))
        }

        externalChangeRevisions = externalChangeRevisions.filter { seenIncomingIDs.contains($0.key) }
        stalePreviews = stalePreviews.filter { seenIncomingIDs.contains($0.key) }
        // Evict cached content for notes removed externally in Apple Notes, but never evict drafts or dirty notes.
        let staleCacheIDs = Set(contentCache.keys).union(inFlightContentLoads.keys).union(evictedRevisions.keys).filter {
            !seenIncomingIDs.contains($0) && !isPendingDraftNote($0) && !preservedUnsavedIDs.contains($0)
        }
        for staleID in staleCacheIDs {
            forgetExternalRemoval(staleID)
        }

        var merged: [WorkspaceNote] = []
        var unranked: [WorkspaceNote] = []
        var colorOffset = notes.count

        for summary in deduplicatedSummaries {
            if removalsInProgress.contains(summary.id), let previous = existingByID[summary.id] {
                merged.append(previous)
                continue
            }
            if conflictedDrafts[summary.id]?.isDeletedRemotely == true,
               conflictedDrafts[summary.id]?.sourceFolderID == summary.folderID {
                conflictedDrafts[summary.id]?.isDeletedRemotely = false
            }
            let previous = existingByID[summary.id]
            let isPendingLocally = hasPendingSave(for: summary.id)

            // Detect changes originating from iPhone or native Notes.app when no local save is pending.
            if let previous, !isPendingLocally, invalidatesCache(summary, previous: previous) {
                if var activeConflict = conflictedDrafts[summary.id] {
                    if summary.modifiedAt > activeConflict.remoteModifiedAt {
                        activeConflict.remoteModifiedAt = summary.modifiedAt
                        conflictedDrafts[summary.id] = activeConflict
                    }
                } else {
                    if !summary.isLocked && !canDiscardDisplayedContent(summary.id) {
                        merged.append(previous)
                        continue
                    }
                    invalidateExternalContent(for: summary.id, modifiedAt: summary.modifiedAt)
                }
            }

            // A later poll may replace even an identical-looking snippet.
            // Keep the first list revision until an editor accepts the body.
            if let previous, !previous.isLocked, !summary.isLocked, !isPendingLocally,
               evictedRevisions[summary.id] == nil,
               contentCache[summary.id] == nil || prefetchedOnly.contains(summary.id),
               summary.hasDifferentDigests(from: previous.summary) ||
                !previous.title.utf8.elementsEqual(summary.title.utf8) {
                evictedRevisions[summary.id] = .listing(previous.summary)
            }

            let effectiveSummary: NoteSummary
            if summary.isLocked {
                // A page may unlock and relock while a read is in flight,
                // with identical timestamps and locked summaries at both ends.
                inFlightContentLoads[summary.id]?.lockObserved = true
                effectiveSummary = summary
            } else if isPendingLocally, let previous {
                effectiveSummary = previous.summary
            } else if let previous, summary.modifiedAt < previous.modifiedAt {
                // Guard against an older snapshot regressing a fresher confirmed save.
                effectiveSummary = previous.summary
            } else {
                effectiveSummary = summary
            }

            if let saved = metadataStore.uiState(for: summary.id) {
                merged.append(WorkspaceNote(summary: effectiveSummary, uiState: saved))
            } else {
                let colors = NoteColor.allCases
                // Keep discovery order. A temporary negative rank also ensures
                // normalization persists every new row, including the first.
                let state = NoteUIState(color: colors[colorOffset % colors.count], deckOrder: -1)
                colorOffset += 1
                unranked.append(WorkspaceNote(summary: effectiveSummary, uiState: state))
            }
        }

        merged.append(contentsOf: preservedUnsavedNotes)
        merged.sort { lhs, rhs in
            if lhs.deckOrder != rhs.deckOrder {
                return lhs.deckOrder < rhs.deckOrder
            }
            return lhs.modifiedAt > rhs.modifiedAt
        }

        // Reserve space for the whole batch before incrementing. Keep existing
        // cards ahead of newly discovered ones even if their ranks reach Int.max.
        var last = merged.last?.deckOrder ?? -1
        if merged.first?.deckOrder == Int.min || last >= Int.max - unranked.count {
            merged.append(contentsOf: unranked)
            normalizeDeckOrder(merged)
            return
        }
        if !unranked.isEmpty {
            var batch: [NoteID: NoteUIState] = [:]
            for var row in unranked {
                last += 1
                row.uiState.deckOrder = last
                batch[row.id] = row.uiState
                merged.append(row)
            }
            metadataStore.saveBatch(batch)
        }
        if notes != merged { notes = merged }
    }

    private func rebuildNoteIndex() {
        noteIndexByID.removeAll(keepingCapacity: true)
        noteIndexByID.reserveCapacity(notes.count)
        for (index, item) in notes.enumerated() {
            noteIndexByID[item.id] = index
        }
        for id in bodyWriteTokens.keys where noteIndexByID[id] == nil {
            bodyWriteTokens[id] = nil
        }
        // Promotion aliases only bridge editor callbacks while this row
        // belongs to the deck. A later visit opens the confirmed ID directly.
        for (id, draft) in promotedDraftOrigins where noteIndexByID[id] == nil {
            promotedDraftOrigins[id] = nil
            promotedDraftTargets[draft] = nil
        }
    }

    private func updateUIState(for id: NoteID, mutate: (inout NoteUIState) -> Void) {
        let resolvedID = resolvedNoteID(for: id)
        guard let index = noteIndexByID[resolvedID], index < notes.count else { return }
        var state = notes[index].uiState
        mutate(&state)
        guard state != notes[index].uiState else { return }
        noteRows[index].uiState = state
        // Defer disk persistence for temporary draft IDs until promotion assigns the real Apple Notes ID.
        if !isPendingDraftNote(resolvedID) {
            metadataStore.save(state, for: resolvedID)
        }
    }

    private func updateModifiedDate(_ modifiedAt: Date, for id: NoteID) {
        guard let index = noteIndexByID[id], index < notes.count else { return }
        let existing = noteRows[index].summary
        // Skip no-op assignments so hover prefetch / freshness probes never trigger unnecessary UI redraws.
        guard existing.modifiedAt != modifiedAt else { return }
        noteRows[index] = WorkspaceNote(summary: existing.updating(modifiedAt: modifiedAt),
                                        uiState: noteRows[index].uiState)
    }

    private func updateCachedRevision(_ saved: NoteRevision, for id: NoteID) {
        guard let cached = contentCache[id] else { return }
        let canAdoptNormalizedBody = !hasPendingSave(for: id)
            && conflictedDrafts[id] == nil
            && !hasUncommittedEditorEdit(for: id)
        let nextHTML = canAdoptNormalizedBody ? saved.htmlBody : cached.htmlBody
        let nextPlainText = canAdoptNormalizedBody ? (saved.plainText ?? cached.plainText) : cached.plainText
        guard cached.modifiedAt != saved.modifiedAt
            || !Self.sameHTML(cached.htmlBody, nextHTML)
            || !cached.plainText.utf8.elementsEqual(nextPlainText.utf8) else {
            return
        }
        storeCachedContent(cached.updating(html: nextHTML, text: nextPlainText, modifiedAt: saved.modifiedAt))
    }

    private func orderForNewNote() -> Int {
        guard let first = notes.first else { return 0 }
        if first.deckOrder == .min {
            // Several optimistic insertions can precede the first creation reply.
            normalizeDeckOrder()
            return -1
        }
        return first.deckOrder - 1
    }

    // Publish one coherent order. Mutating each observed element separately rebuilds
    // the entire ID index once per row and exposes intermediate positions to editors.
    private func normalizeDeckOrder(_ reordered: [WorkspaceNote]? = nil, forcePersistID: NoteID? = nil) {
        var ordered = reordered ?? notes
        var batch: [NoteID: NoteUIState] = [:]
        var changed = reordered != nil
        for index in ordered.indices {
            let noteID = ordered[index].id
            let orderChanged = ordered[index].uiState.deckOrder != index
            if orderChanged {
                ordered[index].uiState.deckOrder = index
                changed = true
            }
            if (orderChanged || noteID == forcePersistID), !isPendingDraftNote(noteID) {
                batch[noteID] = ordered[index].uiState
            }
        }
        if changed { notes = ordered }
        if !batch.isEmpty {
            metadataStore.saveBatch(batch)
        }
    }

    /// Refresh can discover a newly created note before its creation reply
    /// arrives. An editor using that ID owns its own revision and save queue.
    /// A summary or an unused hover preview alone is safe to replace.
    private func validateCreation(_ summary: NoteSummary, body: String?, in folderID: NoteFolderID) throws {
        let id = summary.id
        guard !id.rawValue.isEmpty, summary.folderID == folderID, body != nil,
              summary.modifiedAt.timeIntervalSince1970 > 0 else {
            throw NoteBackendError.scriptExecutionFailed(.resource("无法确认新建结果，请检查 Apple 备忘录。"))
        }
        guard !hasPendingSave(for: id), conflictedDrafts[id] == nil,
              !openEditorRegistrations.values.contains(id), !removalsInProgress.contains(id),
              inFlightContentLoads[id] == nil, evictedRevisions[id] == nil,
              contentCache[id] == nil || prefetchedOnly.contains(id) else {
            throw NoteBackendError.scriptExecutionFailed(.resource("新便签已在使用，请核对两份内容。"))
        }
    }

    private func completeOptimisticDraftCreation(
        draftID: NoteID,
        folderID: NoteFolderID,
        initialHTML: String,
        fallbackPlainText: String,
        createdBody: String?,
        createdText: String?,
        realSummary: NoteSummary
    ) async -> NoteID? {
        let quotes: NoteQuoteLayout?
        do {
            try validateCreation(realSummary, body: createdBody, in: folderID)
            quotes = try AppleNotesHTMLCodec.verifyBlockStyles(
                submitted: initialHTML, saved: createdBody, text: createdText, modifiedAt: realSummary.modifiedAt
            )
        } catch {
            // Keep a second local draft for recovery. Even a cancelled draft
            // must not delete a note already being used under its real ID.
            failOptimisticDraftCreation(draftID: draftID, error: error, presentOnboarding: false)
            return nil
        }

        // Drain any 140ms editor debounce buffer while `isPendingDraftNote(draftID)` is still true
        // so `scheduleSave` buffers cleanly into `pendingDraftEdits[draftID]` instead of hitting `syncCoordinator`.
        if draftDeletionGrants[draftID] == nil {
            commitPendingEditorEdits(for: draftID)
        }
        // A delayed creation receipt cannot grant permission to delete.
        if let grant = draftDeletionGrants.removeValue(forKey: draftID) {
            // Keep the task visible to quit and workspace-switch flushes
            // until the backend confirms that the new note was removed.
            defer {
                pendingDraftEdits.removeValue(forKey: draftID)
                pendingDraftTasks.removeValue(forKey: draftID)
            }
            guard let createdBody, !syncCoordinator.permissionDenied, grant == syncCoordinator.accessRevision else {
                recordError(.resource("备忘录访问权限已变化，新便签未自动删除。请检查备忘录。"))
                return nil
            }
            do {
                try await backend.deleteNote(id: realSummary.id, in: folderID,
                                             expectedModifiedAt: realSummary.modifiedAt,
                                             expectedHTMLBody: createdBody, expectedPlainText: createdText,
                                             expectedLocked: false)
            } catch {
                recordError(.resource("新便签的状态已变更，未自动删除。请检查备忘录。"))
            }
            return nil
        }

        pendingDraftTasks.removeValue(forKey: draftID)
        let bufferedEdit = pendingDraftEdits.removeValue(forKey: draftID)

        let existingIndex = noteIndexByID[draftID]
        var preservedUIState = existingIndex.map { notes[$0].uiState }
            ?? NoteUIState(color: nextNewNoteColor)
        preservedUIState.quoteLayout = quotes

        let effectiveSummary = realSummary.updating(title: bufferedEdit?.title, snippet: bufferedEdit?.snippet)
        let promotedNote = WorkspaceNote(summary: effectiveSummary, uiState: preservedUIState)

        // SwiftUI registers the promoted editor on its next pass. Keep
        // marked text, cached content and the current committer protected
        // even if a delete, archive or flush runs before that pass.
        for (token, entry) in pendingEditCommitters where entry.noteID == draftID {
            pendingEditCommitters[token]?.noteID = realSummary.id
        }
        for (token, id) in openEditorRegistrations where id == draftID {
            openEditorRegistrations[token] = realSummary.id
        }
        let cachedDraft = contentCache[draftID]
        removeCachedContent(for: draftID)
        promotedDraftOrigins[realSummary.id] = draftID
        promotedDraftTargets[draftID] = realSummary.id
        syncCoordinator.recordConfirmedModifiedAt(realSummary.modifiedAt, htmlBody: createdBody, plainText: createdText, for: realSummary.id)

        if activeFolderID == folderID {
            refreshGeneration += 1
            // A background list can see the backend ID before create returns.
            var updated = notes
            updated.removeAll { $0.id == realSummary.id || $0.id == draftID }
            updated.insert(promotedNote, at: min(existingIndex ?? 0, updated.count))
            notes = updated
            normalizeDeckOrder(forcePersistID: realSummary.id)
        } else {
            metadataStore.save(preservedUIState, for: realSummary.id)
        }

        lastSyncedAt = Date()
        clearLastError()

        if let bufferedEdit {
            scheduleSave(
                noteID: realSummary.id,
                htmlBody: bufferedEdit.htmlBody,
                expectedModifiedAt: realSummary.modifiedAt,
                optimisticTitle: bufferedEdit.title,
                optimisticSnippet: bufferedEdit.snippet,
                optimisticPlainText: bufferedEdit.plainText,
                originalAccessRevision: bufferedEdit.accessRevision
            )
        }

        // Establish the revision and pending write before the new ID faces eviction.
        if activeFolderID == folderID || bufferedEdit != nil || openEditorRegistrations.values.contains(realSummary.id) {
            storeCachedContent(effectiveSummary.newContent(
                html: bufferedEdit?.htmlBody ?? createdBody ?? cachedDraft?.htmlBody ?? initialHTML,
                text: bufferedEdit?.plainText ?? createdText ?? cachedDraft?.plainText ?? fallbackPlainText
            ))
        }

        // With a buffered edit, stage() migrates both IDs in one transaction.
        if bufferedEdit == nil {
            history?.confirm(HistoryBody(initialHTML, fallbackPlainText), for: draftID,
                             savedHTML: createdBody, promotedTo: realSummary.id)
            releaseUnusedRevision(for: realSummary.id)
        }
        if removalsInProgress.contains(draftID), let cachedDraft, let promoted = contentCache[realSummary.id] {
            removalPromotions[draftID] = RemovalPromotion(
                before: cachedDraft, after: promoted, editCounter: syncCoordinator.editCounter(for: realSummary.id)
            )
        }
        onDraftNotePromoted?(draftID, realSummary.id)
        return realSummary.id
    }

    private func failOptimisticDraftCreation(draftID: NoteID, error: Error, presentOnboarding: Bool = true) {
        // Drain the editor while the temporary ID still buffers writes locally.
        if draftDeletionGrants[draftID] == nil {
            commitPendingEditorEdits(for: draftID)
        }
        pendingDraftTasks.removeValue(forKey: draftID)
        if draftDeletionGrants.removeValue(forKey: draftID) != nil {
            pendingDraftEdits.removeValue(forKey: draftID)
            return
        }

        let edit = pendingDraftEdits.removeValue(forKey: draftID)
        let hasTypedContent = edit != nil || hasUncommittedEditorEdit(for: draftID)
            || (contentCache[draftID].map { $0.htmlBody != NoteContent.initialHTML(title: "", htmlBody: "") } ?? false)
        if hasTypedContent {
            // There is no confirmed remote ID. Keep the text through refreshes and
            // route subsequent edits to the existing copy / save-as-new recovery UI.
            let cached = contentCache[draftID]
            conflictedDrafts[draftID] = ConflictedNoteDraft(
                noteID: draftID,
                localHTMLBody: edit?.htmlBody ?? cached?.htmlBody ?? "",
                localPlainText: edit?.plainText ?? cached?.plainText ?? "",
                title: edit?.title ?? cached?.title ?? "",
                snippet: edit?.snippet ?? "",
                remoteModifiedAt: Date(),
                isDeletedRemotely: true,
                sourceFolderID: note(for: draftID)?.folderID
            )
        } else {
            removeCachedContent(for: draftID)
            notes.removeAll { $0.id == draftID }
        }

        handleBackendError(error, noteID: hasTypedContent ? draftID : nil)
        if presentOnboarding { onDraftCreationFailed?() }
    }

    private func awaitAllPendingDraftCreations() async {
        let tasks = Array(pendingDraftTasks.values)
        for task in tasks {
            _ = await task.value
        }
    }

    private enum ErrorSource { case action, read, removal }

    private func handleBackendError(_ error: Error, noteID: NoteID? = nil, source: ErrorSource = .action) {
        guard let error = error as? NoteBackendError else {
            guard !(error is CancellationError) else { return }
            recordError(.describing(error), noteID: noteID, source: source)
            return
        }
        switch error {
        case .scriptExecutionFailed(.script(let key)) where source == .read && key.hasPrefix("无法确认备忘录正文，"):
            if let noteID, note(for: noteID) != nil, !hasPendingSave(for: noteID), conflictedDrafts[noteID] == nil {
                unverifiedReads[noteID] = error
            }
        case .permissionDenied:
            permissionState = .denied
        case .conflictDetected(let id, let date):
            conflictedDrafts[id]?.remoteModifiedAt = date
            conflictedDrafts[id]?.isWriteUnconfirmed = false
        case .noteProtected(let protectedID), .noteLocked(let protectedID):
            // Evict optimistic unconfirmed HTML so reopening the note reloads true protection status from Apple Notes.
            removeCachedContent(for: protectedID)
        case .noteNotFound(let missingID):
            if conflictedDrafts[missingID] != nil {
                removeCachedContent(for: missingID)
                conflictedDrafts[missingID]?.isDeletedRemotely = true
            } else if source == .removal || !removalsInProgress.contains(missingID),
                      !hasPendingSave(for: missingID), !isPendingDraftNote(missingID) {
                guard canDiscardDisplayedContent(missingID) else { return }
                refreshGeneration += 1
                forgetExternalRemoval(missingID)
                notes.removeAll { $0.id == missingID }
            }
        default:
            break
        }
        recordError(.describing(error), noteID: noteID, source: source)
    }

    private func recordError(_ message: AppMessage, noteID: NoteID? = nil, source: ErrorSource = .action) {
        lastErrorNoteID = noteID
        lastError = message
        lastErrorRevision = UUID()
        lastLoadErrorRevision = source == .read ? lastErrorRevision : nil
    }

    /// A reopened editor can retire a previous read failure, but never a
    /// save failure or a newer error reported while this request was in flight.
    @discardableResult
    func clearRecoveredLoadError(for id: NoteID, revision: UUID?) -> Bool {
        guard let revision, lastLoadErrorRevision == revision, lastErrorRevision == revision,
              lastErrorNoteID == resolvedNoteID(for: id) else { return false }
        clearLastError()
        return true
    }

    func clearError(for noteID: NoteID) {
        if lastErrorNoteID == resolvedNoteID(for: noteID) {
            clearLastError()
        }
    }

    private func clearLastError() {
        lastError = nil
        lastErrorNoteID = nil
        lastLoadErrorRevision = nil
    }

    private static func pickInitialWorkspaceFolder(from folders: [NoteFolder]) -> NoteFolder? {
        if let stickyFolder = folders.first(where: { $0.name.localizedStandardContains("StickyNote") }) {
            return stickyFolder
        }
        if let defaultFolder = folders.first(where: \.isDefault) {
            return defaultFolder
        }
        return folders.first
    }
}
