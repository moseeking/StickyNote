import Foundation

/// Semantic paragraph-level block styles supported by StickyNote's lightweight rich text editor.
nonisolated enum NoteBlockStyle: String, Hashable, Sendable {
    case title
    case heading
    case body
    case quote

    var isHeading: Bool { self == .title || self == .heading }
}

extension NSAttributedString.Key {
    /// Stores the `NoteBlockStyle.rawValue` on a paragraph so encoding and theme restyling preserve headings.
    nonisolated static let noteBlockStyle = NSAttributedString.Key("com.stickynote.blockStyle")

    /// A literal pasted or typed bullet is plain text. Keep the original
    /// list structure only for a marker that belongs to a real list.
    static let noteBulletMarker = NSAttributedString.Key("com.stickynote.bulletMarker")

    /// Set only on a generated en dash and its separating space. A pasted
    /// or hand-typed dash is ordinary text unless the user applies a list.
    nonisolated static let noteDashMarker = NSAttributedString.Key("com.stickynote.dashMarker")

    /// A run containing a manual line break within a single imported list item.
    nonisolated static let noteListBreak = NSAttributedString.Key("com.stickynote.listBreak")

    /// A trailing empty paragraph has no glyph. Its preceding line break
    /// keeps its own block style and carries the next paragraph's choice separately.
    nonisolated static let noteTrailingQuote = NSAttributedString.Key("com.stickynote.trailingQuote")

    /// Tabular digits used for an ordered marker are presentation only.
    nonisolated static let noteNumberMarker = NSAttributedString.Key("com.stickynote.numberMarker")

    /// The author's font when TextKit substitutes a face without the chosen emphasis.
    nonisolated static let noteSourceFont = NSAttributedString.Key("com.stickynote.sourceFont")

    /// Preserve pre-existing Chinese italics on writeback without displaying or inheriting them.
    nonisolated static let noteImportedItalic = NSAttributedString.Key("com.stickynote.importedItalic")

    /// Marks inline code independently of font family changes.
    nonisolated static let noteMonospace = NSAttributedString.Key("com.stickynote.monospace")
}
