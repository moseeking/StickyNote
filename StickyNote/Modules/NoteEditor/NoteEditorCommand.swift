import Foundation

/// Notes may omit the check state from an ordinary <ul>. Only offer
/// formats with an unambiguous representation for new items.
nonisolated enum NoteListChoice: CaseIterable, Sendable {
    case dash, number

    var style: NoteListStyle { self == .dash ? .dash : .number }
    var title: String { self == .dash ? localized("横杠") : localized("数字") }
    var icon: String { self == .dash ? "list.dash" : "list.number" }
}

/// Explicit formatting actions triggered from `NoteEditorFooterBarView` and executed on the focused `RichNoteNSTextView`.
nonisolated enum NoteEditorCommand: Equatable, Sendable {
    case toggleList(NoteListChoice)
    case chooseList(NoteListChoice)
    case setBlockStyle(NoteBlockStyle)
    case toggleBold
    case toggleItalic
    case toggleUnderline
    case toggleStrikethrough
}
