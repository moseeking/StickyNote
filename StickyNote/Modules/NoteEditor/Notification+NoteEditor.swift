import Foundation

extension Notification.Name {
    nonisolated static let stickyNoteRemoteContent = Notification.Name("com.stickynote.editor.remoteContent")

    /// Posted by editor windows (`DeckPanel` / `FloatingNotePanel`) when the user presses `⌘F`
    /// while focus is outside the underlying `NSTextView` (for example in the Find bar or header).
    nonisolated static let stickyNoteRequestFind = Notification.Name("com.stickynote.editor.requestFind")

    /// Posted by `AppDelegate` when the user invokes Open in Notes so the active `NoteEditorView` flushes edits,
    /// honors any active conflict guard, surfaces errors, and reveals the note in Apple Notes.
    nonisolated static let stickyNoteRequestOpenInNotes = Notification.Name("com.stickynote.editor.requestOpenInNotes")
}

extension Notification {
    /// `userInfo` key identifying the specific `NoteID` targeted by `.stickyNoteRequestFind`.
    nonisolated static let stickyNoteFindTargetNoteIDKey = "noteID"
}
