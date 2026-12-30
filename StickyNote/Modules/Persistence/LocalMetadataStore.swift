import Foundation
import os

/// Persists UI-only metadata (`NoteUIState`) keyed by Apple Notes `NoteID` as a compact JSON file.
///
/// Note bodies are intentionally never stored here; Apple Notes remains the single source of truth.
/// In production (`immediateDiskWrites: false`), disk persistence is coalesced and executed off
/// `@MainActor` so rapid colour/pin/frame/reorder updates incur 0ms main-thread I/O stalls.
@MainActor
final class LocalMetadataStore: NoteMetadataStoreProtocol {
    private nonisolated static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.indie.mo.StickyNote",
        category: "LocalMetadataStore"
    )

    private let fileURL: URL
    private let immediateDiskWrites: Bool
    private var cache: [NoteID: NoteUIState] = [:]
    // Failed snapshots remain eligible for the next explicit flush. Only a new edit
    // should restart a flush already in progress when storage is unavailable.
    private enum PendingWrite { case none, changed, retryOnFlush }
    private var pendingWrite = PendingWrite.none
    private var scheduledFlushTask: Task<Void, Never>?
    private var inFlightWriteTask: Task<Void, Never>?
    // Only the writer that actually creates the directory may mark it ready.
    private nonisolated let diskWriteLock = OSAllocatedUnfairLock(initialState: false)
    private nonisolated let latestWriteGeneration = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    init(
        fileURL: URL? = nil,
        immediateDiskWrites: Bool = true
    ) {
        self.fileURL = fileURL ?? Self.defaultFileURL()
        self.immediateDiskWrites = immediateDiskWrites
        self.cache = Self.loadFromDisk(at: self.fileURL)
    }

    isolated deinit {
        scheduledFlushTask?.cancel()
    }

    func uiState(for id: NoteID) -> NoteUIState? {
        cache[id]
    }

    func save(_ state: NoteUIState, for id: NoteID) {
        let clean = Self.sanitized(state)
        guard cache[id] != clean else { return }
        cache[id] = clean
        scheduleOrPersist()
    }

    func saveBatch(_ states: [NoteID: NoteUIState]) {
        guard !states.isEmpty else { return }
        var didChange = false
        for (id, state) in states {
            let clean = Self.sanitized(state)
            if cache[id] != clean {
                cache[id] = clean
                didChange = true
            }
        }
        guard didChange else { return }
        scheduleOrPersist()
    }

    func removeState(for id: NoteID) {
        guard cache.removeValue(forKey: id) != nil else { return }
        scheduleOrPersist()
    }

    /// Awaits any coalesced or in-flight background metadata write before app exit.
    func flushPendingWrites() async {
        scheduledFlushTask?.cancel()
        scheduledFlushTask = nil
        dispatchBackgroundWrite()
        while let pending = inFlightWriteTask {
            await pending.value
            if pendingWrite == .changed {
                dispatchBackgroundWrite()
            }
        }
    }

    /// Synchronously writes any pending dirty snapshot (used as a last-resort safeguard in `applicationWillTerminate`).
    func flushPendingWritesSync() {
        scheduledFlushTask?.cancel()
        scheduledFlushTask = nil
        // Always flush synchronously when dirty OR when a detached background write was dispatched
        // (even if the detached task has not yet entered `diskWriteLock`), superseding its generation.
        guard pendingWrite != .none || inFlightWriteTask != nil else { return }
        let snapshot = buildSnapshot()
        let targetURL = fileURL
        latestWriteGeneration.withLock { $0 &+= 1 }
        inFlightWriteTask = nil
        let saved = diskWriteLock.withLock { directoryReady in
            Self.writeSnapshotToDisk(
                snapshot: snapshot,
                fileURL: targetURL,
                directoryReady: &directoryReady
            )
        }
        pendingWrite = saved ? .none : .retryOnFlush
    }

    private func scheduleOrPersist() {
        pendingWrite = .changed
        if immediateDiskWrites {
            flushPendingWritesSync()
            return
        }

        guard scheduledFlushTask == nil else { return }
        scheduledFlushTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(150))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.scheduledFlushTask = nil
            self.dispatchBackgroundWrite()
        }
    }

    private func dispatchBackgroundWrite() {
        guard pendingWrite != .none else { return }
        let previousWrite = inFlightWriteTask
        let snapshot = buildSnapshot()
        let targetURL = fileURL
        pendingWrite = .none
        let generation = latestWriteGeneration.withLock { current -> UInt64 in
            current &+= 1
            return current
        }
        let lock = diskWriteLock
        let generationLock = latestWriteGeneration

        inFlightWriteTask = Task.detached(priority: .utility) { [weak self] in
            // Strictly serialize background writes so an older snapshot can never overwrite a newer one.
            await previousWrite?.value
            let saved = lock.withLock { directoryReady in
                guard generationLock.withLock({ $0 == generation }) else { return false }
                return Self.writeSnapshotToDisk(
                    snapshot: snapshot,
                    fileURL: targetURL,
                    directoryReady: &directoryReady
                )
            }
            await self?.finishBackgroundWrite(generation: generation, saved: saved)
        }
    }

    private func finishBackgroundWrite(generation: UInt64, saved: Bool) {
        guard latestWriteGeneration.withLock({ $0 == generation }) else { return }
        inFlightWriteTask = nil
        if !saved && pendingWrite == .none {
            pendingWrite = .retryOnFlush
        }
    }

    private func buildSnapshot() -> [String: NoteUIState] {
        var rawMap: [String: NoteUIState] = [:]
        rawMap.reserveCapacity(cache.count)
        for (id, value) in cache {
            rawMap[id.rawValue] = value
        }
        return rawMap
    }

    private nonisolated static func writeSnapshotToDisk(
        snapshot: [String: NoteUIState],
        fileURL: URL,
        directoryReady: inout Bool
    ) -> Bool {
        do {
            if !directoryReady {
                let directoryURL = fileURL.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
                directoryReady = true
            }
            let data = try JSONEncoder().encode(snapshot)
            try data.write(to: fileURL, options: .atomic)
            return true
        } catch {
            directoryReady = false
            // Persistence errors are non-fatal for UI metadata; log for diagnostics without interrupting editing.
            Self.logger.error("Failed to persist UI metadata: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    private nonisolated static func sanitized(_ state: NoteUIState) -> NoteUIState {
        var copy = state
        if let rect = copy.floatingFrame,
           !(rect.x.isFinite && rect.y.isFinite && rect.width.isFinite && rect.height.isFinite) {
            copy.floatingFrame = nil
        }
        return copy
    }

    private static func loadFromDisk(at url: URL) -> [NoteID: NoteUIState] {
        guard let data = try? Data(contentsOf: url) else {
            return [:]
        }
        let decoder = JSONDecoder()
        let rawMap: [String: NoteUIState]
        if let decoded = try? decoder.decode([String: NoteUIState].self, from: data) {
            rawMap = decoded
        } else {
            // Decode entry-by-entry so one corrupt record never wipes all UI state.
            guard let jsonObject = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                logger.error("Corrupted UI metadata JSON at \(url.lastPathComponent, privacy: .public); starting fresh.")
                return [:]
            }
            rawMap = jsonObject.compactMapValues { value in
                guard JSONSerialization.isValidJSONObject(value),
                      let entryData = try? JSONSerialization.data(withJSONObject: value) else { return nil }
                return try? decoder.decode(NoteUIState.self, from: entryData)
            }
        }
        var recovered: [NoteID: NoteUIState] = [:]
        recovered.reserveCapacity(rawMap.count)
        var needsRanking = false
        for (key, state) in rawMap {
            if state.deckOrder == .min || state.deckOrder == .max { needsRanking = true }
            recovered[NoteID(key)] = sanitized(state)
        }
        if needsRanking {
            // Clamping individual values would tie previously distinct cards.
            // Assign equal ranks only to equal original values across folders.
            let orders = Set(recovered.values.map(\.deckOrder)).sorted()
            let ranks = Dictionary(uniqueKeysWithValues: zip(orders, orders.indices))
            return recovered.mapValues { state in
                var copy = state
                copy.deckOrder = ranks[state.deckOrder] ?? 0
                return copy
            }
        }
        return recovered
    }

    static func defaultFileURL() -> URL {
        URL.applicationSupportDirectory
            .appending(path: "StickyNote", directoryHint: .isDirectory)
            .appending(path: "ui-metadata.json", directoryHint: .notDirectory)
    }
}
