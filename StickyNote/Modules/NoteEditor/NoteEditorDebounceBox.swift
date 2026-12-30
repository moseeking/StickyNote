import AppKit

/// Tracks a single editor’s queued work without invalidating SwiftUI on every keystroke.
@MainActor
final class NoteEditorDebounceBox {
    var encodeTask: Task<Void, Never>?
    private var firstEdit: ContinuousClock.Instant?

    /// Even a long burst eventually enters the remote save queue.
    func encodeDeadline(now: ContinuousClock.Instant = .now) -> ContinuousClock.Instant {
        if encodeTask == nil { firstEdit = now }
        return min(now + .milliseconds(140), (firstEdit ?? now) + .seconds(2))
    }

    // The recovery journal leads the remote debounce. A normal idle save
    // reuses its encoding, but never across a later edit, switch or promotion.
    private var recovery: (id: NoteID, revision: Int, body: HistoryBody, next: ContinuousClock.Instant)?

    func recoveryDeadline(for id: NoteID, now: ContinuousClock.Instant = .now) -> ContinuousClock.Instant {
        guard let recovery, recovery.id == id else { return now }
        return max(now, recovery.next)
    }

    private func encodedBody(
        for id: NoteID,
        acceptedEditorID: NoteID? = nil,
        codec: AppleNotesHTMLCodec
    ) -> HistoryBody? {
        if let recovery, recovery.id == id, recovery.revision == revision { return recovery.body }
        guard let snapshot = captureSnapshot(for: id, acceptedEditorID: acceptedEditorID) else { return nil }
        let html = codec.encodeToAppleNotesHTML(attributedString: snapshot, fallbackTitle: "")
        return HistoryBody(html, snapshot.string)
    }

    /// Keep a local copy even when a crash interrupts a long typing burst.
    /// Selected text about to be replaced bypasses the throttle.
    func checkpoint(for id: NoteID, codec: AppleNotesHTMLCodec, store: WorkspaceStore,
                    now: ContinuousClock.Instant = .now) {
        let target = store.resolvedNoteID(for: id)
        guard activeNoteID == id || activeNoteID == target, encodeTask != nil, let history = store.history,
              recovery?.id != id || recovery?.revision != revision,
              let body = encodedBody(for: id, acceptedEditorID: target, codec: codec) else { return }
        history.stage(body, for: target, replacingDraft: store.promotedOrigin(for: target))
        // A short note can protect ordinary typing on the next run-loop
        // turn. Give larger snapshots time for HTML encoding and SQLite.
        let interval: Duration = switch body.html.utf8.count {
        case ...4_096: .milliseconds(32)
        case ...32_768: .milliseconds(200)
        default: .milliseconds(600)
        }
        recovery = (id, revision, body, now + interval)
    }

    func takePendingBody(
        for id: NoteID,
        acceptedEditorID: NoteID? = nil,
        codec: AppleNotesHTMLCodec
    ) -> HistoryBody? {
        guard encodeTask != nil,
              let body = encodedBody(for: id, acceptedEditorID: acceptedEditorID, codec: codec) else { return nil }
        discardPendingEncode()
        return body
    }

    func discardPendingEncode() {
        recovery = nil
        encodeTask?.cancel()
        encodeTask = nil
    }

    // The load task and onChange may run in either order. Once the first
    // has adopted the new ID, a second cleanup would discard fresh typing.
    func switchSource(to id: NoteID, fallback: NoteID? = nil) -> NoteID? {
        guard let source = activeNoteID ?? fallback, source != id else { return nil }
        return source
    }

    var latestSnapshot: (id: NoteID, text: NSAttributedString)?
    // SwiftUI tasks can retain an old View value. Its captured noteID alone
    // cannot tell us whether the editor is still showing the same document.
    var activeNoteID: NoteID?
    var revision = 0
    weak var editor: RichNoteTextViewCoordinator?
    let committerToken = UUID()

    /// Captures the freshest attributed snapshot for `noteID`, reading live from the mounted `NSTextView`
    /// only when actually needed (debounce fire, note switch, quit, or conflict resolution).
    func captureSnapshot(for noteID: NoteID, acceptedEditorID: NoteID? = nil) -> NSAttributedString? {
        if let editor, editor.textView != nil, let appliedID = editor.lastAppliedNoteID,
           appliedID == noteID || appliedID == acceptedEditorID {
            guard let live = editor.snapshot(for: appliedID) else { return nil }
            latestSnapshot = (appliedID, live)
            return live
        }
        if let latest = latestSnapshot,
           latest.id == noteID || latest.id == acceptedEditorID {
            return latest.text
        }
        return nil
    }
}
