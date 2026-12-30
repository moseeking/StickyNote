import CryptoKit
import Foundation

/// Derived only for comparison and indexing. The recovery payload stays byte-for-byte original.
nonisolated struct HistoryContent {
    let visible: String
    let isPlain: Bool
    let isEmpty: Bool
    let needsTextFallback: Bool
    private var legacyKeyText: String?
    private var preserveSpacing = false

    private static let padding = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "\u{200B}\u{FEFF}\u{2060}"))
    private static let nonPadding = padding.inverted

    private static let placeholders = CharacterSet.newlines
        .union(CharacterSet(charactersIn: "\u{200B}\u{FEFF}\u{2060}"))

    private static func cleaned(_ text: String, legacy: Bool = false) -> String {
        // Notes supplies terminal line breaks and invisible placeholders.
        // Horizontal whitespace around actual text can be code indentation
        // or Markdown hard breaks, even when the preview looks identical.
        var value = text.trimmingCharacters(in: legacy ? padding : placeholders)
        if !legacy, value.rangeOfCharacter(from: nonPadding) == nil { return "" }
        if value.range(of: "\r", options: .literal) != nil {
            value = value.replacing("\r\n", with: "\n").replacing("\r", with: "\n")
        }
        if value.range(of: "\u{00a0}", options: .literal) != nil { value = value.replacing("\u{00a0}", with: " ") }
        return value
    }

    private static let markup = CharacterSet(charactersIn: "<&\r")

    /// Recognize exactly the plain paragraphs emitted by the editor. Any
    /// markup, entity, source indentation or blank line takes the full parser.
    private static func matchesParagraphs(_ body: HistoryBody) -> Bool {
        let text = body.text
        guard body.html.hasPrefix("<div>"), !text.isEmpty,
              text.utf8.first != 10, text.utf8.last != 10,
              text.rangeOfCharacter(from: markup, options: .literal) == nil,
              text.range(of: "\n\n", options: .literal) == nil else { return false }
        let lines = text.replacingOccurrences(of: "\n", with: "</div><div>", options: .literal)
        return Data(body.html.utf8) == Data(("<div>" + lines + "</div>").utf8)
    }

    init(_ body: HistoryBody, layout: AppleNotesHTMLCodec.HistoryLayout = .current) {
        self.init(body, layout: layout, readingHTMLKey: false)
    }

    static func verified(_ body: HistoryBody, matching key: String) -> Self? {
        let content = Self(body, layout: .current, readingHTMLKey: key.hasPrefix("h:"))
        return content.verifies(key, for: body) ? content : nil
    }

    private init(_ body: HistoryBody, layout: AppleNotesHTMLCodec.HistoryLayout, readingHTMLKey: Bool,
                 legacy: Bool = false, numbering: AppleNotesHTMLCodec.HistoryProjection = .current) {
        let source = Self.cleaned(body.text, legacy: legacy)
        // A stored HTML key covers the original HTML and the visible text.
        // For nonblank supplied text both fields are known before parsing.
        if !source.isEmpty, readingHTMLKey || Self.matchesParagraphs(body) {
            visible = source
            isEmpty = false
            needsTextFallback = false
            isPlain = !readingHTMLKey
            preserveSpacing = isPlain && body.text.containsNonbreakingSpace
            return
        }
        let markup = AppleNotesHTMLCodec.historyText(in: body.html, layout: layout, numbering: numbering)
        let rendered = Self.cleaned(markup.text, legacy: legacy)
        let blankHTML = markup.mayBeEmpty && rendered.isEmpty
        needsTextFallback = markup.canRestorePlainText && rendered.isEmpty && !source.isEmpty
        isEmpty = blankHTML && source.isEmpty
        isPlain = blankHTML || (markup.plain && (source.isEmpty || source == rendered))
        visible = source.isEmpty ? rendered : source
        preserveSpacing = isPlain && (markup.text.containsNonbreakingSpace ||
            body.text.containsNonbreakingSpace)
        // v7 hashed generated dashes as bullets in HTML-only snapshots. Keep
        // that exact key for recovery and deduplication, never for display or
        // append verification. Do not replace literal dashes in the user's text.
        if source.isEmpty, numbering == .current, rendered.contains("– "),
           body.html.range(of: "<ul", options: .caseInsensitive) != nil {
            let previous = AppleNotesHTMLCodec.historyText(in: body.html, layout: layout, legacyDashLabels: true)
            legacyKeyText = Self.cleaned(previous.text, legacy: legacy)
        }
    }

    /// Used only within a note. Confirmations independently compare the exact payload.
    func key(for body: HistoryBody) -> String {
        // The search projection folds nonbreaking spaces. Use the existing
        // HTML key for the original so a normalized receipt cannot evict it.
        key(for: body, asPlain: isPlain && !preserveSpacing)
    }

    private static func needsMarkupCheck(_ body: HistoryBody, fullMarkup: Bool) -> Bool {
        guard fullMarkup, cleaned(body.text).isEmpty else { return false }
        if body.html.range(of: "<li", options: .caseInsensitive) != nil { return true }
        return (body.html.utf8.contains(10) || body.html.utf8.contains(13)) &&
            body.html.range(of: "style", options: .caseInsensitive) != nil
    }

    /// Validate the previous key before reindexing. Never give a damaged
    /// record a fresh fingerprint just because its JSON can be decoded.
    static func upgradedIndex(for body: HistoryBody, matching stored: String, legacySpacing: Bool)
        -> (key: String, title: String, snippet: String)? {
        let fullMarkup = stored.hasPrefix("h:")
        if !legacySpacing {
            if fullMarkup {
                guard Self.needsMarkupCheck(body, fullMarkup: true) else { return nil }
            } else if !body.text.containsNonbreakingSpace && !body.html.containsNonbreakingSpace &&
                        !body.html.contains("&#") && !body.html.contains("&NonBreakingSpace;") {
                return nil
            }
        }
        let current = Self(body, layout: .current, readingHTMLKey: fullMarkup)
        let key = current.key(for: body, asPlain: current.isPlain && !fullMarkup && !current.preserveSpacing)
        if key == stored {
            guard let old = current.legacyKeyText, old != current.visible else { return nil }
            let preview = current.preview
            return (key, preview.title, preview.snippet)
        }
        let prior = legacySpacing
            ? Self(body, layout: .current, readingHTMLKey: fullMarkup, legacy: true, numbering: .throughV4)
            : current
        guard prior.verifies(stored, for: body, legacy: legacySpacing) else { return nil }
        let preview = current.preview
        return (key, preview.title, preview.snippet)
    }

    // Older builds kept empty blockquotes as formatted HTML. Verify the full
    // original markup whenever the stored key covered it, even if now blank.
    func verifies(_ stored: String, for body: HistoryBody, legacy: Bool = false) -> Bool {
        func priorLayout(_ layout: AppleNotesHTMLCodec.HistoryLayout) -> Self {
            Self(body, layout: layout, readingHTMLKey: false, legacy: legacy, numbering: .throughV4)
        }
        if key(for: body, asPlain: isPlain && !stored.hasPrefix("h:")) == stored { return true }
        // Older HTML-only versions could omit empty sibling paragraphs in one list item.
        if Self.needsMarkupCheck(body, fullMarkup: stored.hasPrefix("h:")) {
            // v5 decoded numeric entities but could either omit all markers or
            // generate them, depending on its CSS parser. Verify the complete
            // HTML and one exact historical projection, never just the title.
            if !legacy {
                for numbering in [AppleNotesHTMLCodec.HistoryProjection.v6, .v5Generated, .v5Omitted] {
                    let prior = Self(body, layout: .current, readingHTMLKey: true, numbering: numbering)
                    if prior.key(for: body, asPlain: false) == stored { return true }
                }
            }
            if priorLayout(.current).key(for: body, asPlain: false) == stored { return true }
            let prior = priorLayout(.separateListParagraphs)
            if prior.key(for: body, asPlain: false) == stored { return true }
        }
        // The prior parser put the quote on a line after the list marker.
        if stored.hasPrefix("h:"), Self.cleaned(body.text).isEmpty,
           body.html.range(of: "<blockquote", options: .caseInsensitive) != nil {
            let prior = priorLayout(.separateListQuotes)
            if prior.key(for: body, asPlain: false) == stored { return true }
        }
        // Prior snapshots flattened pre-wrap runs and put list headings on
        // a separate line. Only an exact match of the old key is valid.
        let previous = priorLayout(.separateListHeadings)
        if previous.key(for: body, asPlain: previous.isPlain && !stored.hasPrefix("h:")) == stored { return true }
        // HTML-only snapshots without a cached text field used the original
        // whitespace parser. Check that exact digest before rejecting them.
        guard Self.cleaned(body.text).isEmpty else { return false }
        let old = priorLayout(.originalSpacing)
        return old.key(for: body, asPlain: old.isPlain && !stored.hasPrefix("h:")) == stored
    }

    func key(for body: HistoryBody, asPlain: Bool) -> String {
        var hash = SHA256()
        func add(_ field: String) {
            hash.update(data: Data("\(field.utf8.count):".utf8))
            hash.update(data: Data(field.utf8))
        }
        if !asPlain { add(body.html) }
        add(legacyKeyText ?? visible)
        return (asPlain ? "p:" : "h:") + Data(hash.finalize()).base64EncodedString()
    }

    var preview: (title: String, snippet: String) {
        let (title, snippet) = AppleNotesHTMLCodec.extractTitleAndSnippet(from: String(visible.prefix(500)))
        return (String(title.prefix(100)), String(snippet.prefix(140)))
    }

    /// Only remove the middle of a monotonic typing/backspace run. A changed
    /// number, task marker, format, or a replacement starts a separate run.
    static func redundantMiddle(_ first: String, _ middle: String, _ last: String) -> Bool {
        func extends(_ before: String, _ after: String) -> Bool {
            let length = before.utf8.count
            guard length > 0, length < after.utf8.count, after.utf8.starts(with: before.utf8) else { return false }
            let suffix = after.utf8.index(after.utf8.startIndex, offsetBy: length)
            guard let start = String.Index(suffix, within: after) else { return false }
            return !after[start...].contains { $0.isNumber || "☑☐☒".contains($0) }
        }
        if extends(first, middle) && extends(middle, last) { return true }
        // A large cut after a backspace still needs its own preimage.
        return extends(last, middle) && extends(middle, first)
            && HistoryBody.canOmitMiddle(first, middle, last)
    }
}
