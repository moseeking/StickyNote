import Foundation
import Observation

/// Serialize local snapshots in UI order, including callbacks from an editor
/// being detached. Remote writes await protection of the actual preimage.
@Observable @MainActor
final class NoteHistory {
    let archive: HistoryArchive
    private(set) var revision = 0
    private(set) var hasUnreviewedDrafts = false
    private var launchReadFailed = false
    private var failedIDs = Set<NoteID>()
    var failureMessage: AppMessage? {
        !launchReadFailed && failedIDs.isEmpty ? nil : .resource("未能写入本地恢复记录，请检查存储空间并拷贝未保存的内容。")
    }
    var failure: String? { failureMessage?.text }
    private struct Snapshot {
        let body: HistoryBody
        let kind: HistoryEntry.Kind
        var replacing: NoteID?
    }

    // Only the last draft waiting behind earlier work can be extended.
    // Once a write starts (or a barrier follows) its snapshot is immutable.
    private final class WaitingDraft {
        let id: NoteID
        var snapshot: Snapshot

        init(id: NoteID, snapshot: Snapshot) {
            self.id = id
            self.snapshot = snapshot
        }
    }
    @ObservationIgnored private var waitingDraft: WaitingDraft?

    private enum Completion {
        case confirm(HistoryBody, savedHTML: String?, promotedTo: NoteID?)
        case retire(HistoryEntry.Kind)
    }

    // A failed local save must not disappear behind a successful, smaller
    // preimage save. Keep only the latest affected snapshots during an outage.
    @ObservationIgnored private var retries: [NoteID: [Snapshot]] = [:]
    @ObservationIgnored private var completions: [NoteID: Completion] = [:]
    @ObservationIgnored private var tail: Task<Void, Error>?
    @ObservationIgnored private var pendingDraftWrites = 0
    @ObservationIgnored private var pendingExternalWrites: [NoteID: Int] = [:]

    /// Paused edits bypass the remote queue. Track their local writes even
    /// when a new one is enqueued while a previous flush is suspended.
    var hasUnsavedDrafts: Bool {
        pendingDraftWrites > 0 || retries.values.contains { $0.contains { $0.kind == .draft } }
    }

    /// Only the disappearing folder's checkpoints must hold its editors open.
    func hasUnsavedExternalVersions(where includes: (NoteID) -> Bool) -> Bool {
        pendingExternalWrites.keys.contains(where: includes) ||
            retries.contains { includes($0.key) && $0.value.contains { $0.kind == .external } }
    }

    init(directory: URL = URL.applicationSupportDirectory.appending(path: "StickyNote/History")) {
        archive = HistoryArchive(directory: directory)
    }

    func prepareForLaunch() async {
        do { hasUnreviewedDrafts = try await archive.prepareForLaunch() }
        catch { launchReadFailed = true }
    }

    func acknowledgeRecoveryList() {
        hasUnreviewedDrafts = false
        launchReadFailed = false
    }

    func stage(_ body: HistoryBody, for id: NoteID, kind: HistoryEntry.Kind = .draft, replacingDraft oldID: NoteID? = nil) {
        let snapshot = Snapshot(body: body, kind: kind, replacing: oldID)
        if kind == .draft, let waitingDraft, waitingDraft.id == id,
           waitingDraft.snapshot.replacing == oldID,
           body.exactlyMatches(waitingDraft.snapshot.body) || body.retainsText(of: waitingDraft.snapshot.body) {
            waitingDraft.snapshot = snapshot
            return
        }
        enqueue(for: id, snapshot: snapshot)
    }

    func confirm(_ body: HistoryBody, for id: NoteID, savedHTML: String? = nil, promotedTo: NoteID? = nil) {
        enqueue(for: id, completion: .confirm(body, savedHTML: savedHTML, promotedTo: promotedTo))
    }

    func retire(_ id: NoteID, as kind: HistoryEntry.Kind) {
        enqueue(for: id, completion: .retire(kind))
    }

    func flush() async {
        waitingDraft = nil
        while let current = tail {
            _ = await current.result
            if tail == current { break }
        }
        // A bounded retry also covers a quit after storage became available.
        let pending = Set(retries.keys).union(completions.keys)
        if !pending.isEmpty {
            for id in pending { enqueue(for: id) }
            while let current = tail {
                _ = await current.result
                if tail == current { break }
            }
        }
    }

    /// A clear must not race an earlier checkpoint and make it reappear.
    /// Keep incomplete work in the queue until the failure is resolved.
    func clearSavedVersions() async throws {
        waitingDraft = nil
        let task = Task { [previous = tail] in
            _ = await previous?.result
            guard retries.isEmpty, completions.isEmpty else { throw HistoryError.unavailable }
            try await archive.clearSavedVersions()
            revision += 1
        }
        tail = task
        try await task.value
    }

    func remove(_ entry: HistoryEntry) async throws {
        try await enqueue(for: NoteID(entry.note)) { try await $0.remove(entry: entry.id) }.value
    }

    func protect(_ body: HistoryBody, for id: NoteID, kind: HistoryEntry.Kind) async throws {
        // If a preflight fails the caller cancels the associated operation.
        // Never queue its preimage to be inserted after that cancellation.
        try await enqueue(for: id) { try await $0.save(body, for: id, kind: kind) }.value
    }

    private func write(_ snapshot: Snapshot, for id: NoteID) async throws {
        if let temporary = snapshot.replacing, temporary != id {
            try await retry(for: temporary)
        }
        try await archive.save(snapshot.body, for: id, kind: snapshot.kind, replacingDraft: snapshot.replacing)
    }

    private func remember(_ snapshot: Snapshot, for id: NoteID) {
        var snapshot = snapshot
        var pending = retries[id] ?? []
        if let index = pending.lastIndex(where: { $0.kind == snapshot.kind }) {
            let prior = pending.remove(at: index)
            // Coalescing typing must not lose the migration from the temporary ID.
            if snapshot.replacing == nil { snapshot.replacing = prior.replacing }
            // Preserve the last non-empty draft when replacing or clearing it.
            // Bound the backlog to a single pair, never one copy per keystroke.
            if snapshot.kind == .draft, !snapshot.body.exactlyMatches(prior.body),
               !snapshot.body.retainsText(of: prior.body), !HistoryContent(prior.body).isEmpty {
                pending.removeAll { $0.kind == .draft }
                pending.append(prior)
            }
        }
        pending.append(snapshot)
        retries[id] = pending
    }

    // Preserve order within each kind. A failed external checkpoint must not
    // keep the next draft off disk. A remote write still waits for both.
    private func retry(for id: NoteID, before kind: HistoryEntry.Kind? = nil) async throws {
        guard retries[id] != nil || completions[id] != nil else { return }
        let pending = retries[id] ?? []
        var remaining: [Snapshot] = []
        for snapshot in pending {
            if remaining.contains(where: { $0.kind == snapshot.kind }) {
                remaining.append(snapshot)
                continue
            }
            do { try await write(snapshot, for: id) }
            catch { remaining.append(snapshot) }
        }
        if !remaining.isEmpty {
            retries[id] = remaining
            if kind == nil || remaining.contains(where: { $0.kind == kind }) {
                throw HistoryError.unavailable
            }
            return
        }
        retries[id] = nil
        // Do not replay a Notes operation. Only retry the local bookkeeping
        // after the matching draft has reached SQLite.
        if let completion = completions[id] {
            do {
                switch completion {
                case .confirm(let body, let savedHTML, let promotedTo):
                    try await archive.confirm(body, for: id, savedHTML: savedHTML, promotedTo: promotedTo)
                case .retire(let kind): try await archive.retireDraft(for: id, as: kind)
                }
                completions[id] = nil
            } catch HistoryError.damagedDraft {
                // The transaction rejected a corrupt payload. Leave it in place
                // for repair, but don't replay this impossible acknowledgement.
                completions[id] = nil
                hasUnreviewedDrafts = true
            } catch {
                if kind == nil { throw error }
                return
            }
        }
        failedIDs.remove(id)
    }

    @discardableResult
    private func enqueue(for id: NoteID, snapshot: Snapshot? = nil, completion: Completion? = nil,
                         _ operation: (@Sendable (HistoryArchive) async throws -> Void)? = nil) -> Task<Void, Error> {
        let isDraft = snapshot?.kind == .draft
        let isExternal = snapshot?.kind == .external
        let draft = isDraft ? snapshot.map { WaitingDraft(id: id, snapshot: $0) } : nil
        waitingDraft = draft
        let checkpoint = isDraft ? nil : snapshot
        if isDraft { pendingDraftWrites += 1 }
        if isExternal { pendingExternalWrites[id, default: 0] += 1 }
        let task = Task { [previous = tail] in
            defer {
                if isDraft { pendingDraftWrites -= 1 }
                if isExternal {
                    pendingExternalWrites[id]? -= 1
                    if pendingExternalWrites[id] == 0 { pendingExternalWrites[id] = nil }
                }
            }
            _ = await previous?.result
            if waitingDraft === draft { waitingDraft = nil }
            let snapshot = draft?.snapshot ?? checkpoint
            // A later draft supersedes a failed acknowledgement, even if its
            // bytes happen to match. Never retire input from another edit.
            if isDraft { completions[id] = nil }
            if let completion { completions[id] = completion }
            do {
                try await retry(for: id, before: snapshot?.kind)
                if let snapshot { try await write(snapshot, for: id) }
                try await operation?(archive)
                if retries[id] == nil && completions[id] == nil { failedIDs.remove(id) }
                revision += 1
            } catch {
                if let snapshot { remember(snapshot, for: id) }
                // Only unresolved local writes warrant a persistent warning.
                // Synchronous guard failures are reported to their caller.
                if retries[id] != nil || completions[id] != nil { failedIDs.insert(id) }
                throw HistoryError.unavailable
            }
        }
        tail = task
        return task
    }
}
