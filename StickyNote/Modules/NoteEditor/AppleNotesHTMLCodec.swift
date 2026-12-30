import AppKit
import Foundation

/// Fast, deterministic bidirectional codec between Apple Notes HTML and themed `NSAttributedString`.
///
/// Strips foreign fonts, backgrounds, and colors on read so every note matches the active
/// StickyNote theme while preserving structure (headings, lists, inline emphasis, safe links).
@MainActor
struct AppleNotesHTMLCodec {
    private let safetyInspector = ContentSafetyInspector()
    private let quoteLayout: NoteQuoteLayout?
    // Only a marker originating in an HTML list is structural. An ordinary
    // heading or quote beginning with “1. ” or “• ” remains literal text.
    private static let listBlock = NSAttributedString.Key("com.stickynote.listBlock")

    private nonisolated enum ListBlock: Hashable {
        case item, paragraph, division
        case heading(level: Int)
        case quote(paragraph: Bool)
    }

    // The source wrapper determines whether a trailing <br> is a placeholder
    // or a real line separator in AppKit. A plain Return must still end the item.
    private nonisolated struct ListMarkup: Hashable {
        let block: ListBlock
        let terminalBreak: Bool
        let wasEmpty: Bool
    }

    init(quoteLayout: NoteQuoteLayout? = nil) {
        self.quoteLayout = quoteLayout
    }

    func inspectSafety(of content: NoteContent, purpose: ContentSafetyInspector.Purpose = .editing) -> NoteProtectionStatus {
        let status = safetyInspector.inspect(content, purpose: purpose)
        if let quoteLayout, quoteLayout.matches(content),
           status.isEditable || status.protectionReason?.canConfirmEditing == true {
            return .readOnly(.localQuote)
        }
        return status
    }

    func decodeToAttributedString(
        content: NoteContent,
        tokens: ThemeSurfaceTokens,
        baseFontSize: Double
    ) -> NSAttributedString {
        let typography = NoteTypography(tokens: tokens, baseFontSize: baseFontSize)
        if content.isLocked {
            var attributes = typography.attributes(for: .body)
            attributes[.foregroundColor] = typography.secondaryTextColor
            return NSAttributedString(string: NoteProtectionReason.passwordProtected.localizedSummary,
                                      attributes: attributes)
        }

        if content.htmlBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return decodePlainTextFallback(content.plainText, typography: typography)
        }

        // Never invent ascending labels for a list the editor cannot reproduce.
        let protection = safetyInspector.inspectHTML(content.htmlBody).protectionReason
        if protection == .customListNumbering {
            let text = content.plainText.isEmpty
                ? Self.lineText(Self.parseHTMLToLines(content.htmlBody, omitListMarkers: true))
                : content.plainText
            return decodePlainTextFallback(text, typography: typography)
        }

        // Native check marks are a read-only display projection. Never insert
        // them into the persisted HTML, save baseline or history fingerprint.
        let showChecks = protection?.isNativeChecklist == true
        let displayHTML = Self.restoringSystemHeadings(in: content.htmlBody)
        let (html, parsed) = showChecks ? (displayHTML, nil) :
            Self.preparedHTML(displayHTML, plainText: content.plainText)
        var lines = parsed ?? Self.parseHTMLToLines(html, showChecks: showChecks)
        if let quoteLayout, quoteLayout.matches(content), protection == nil,
           !lines.contains(where: { $0.blockStyle == .quote }) {
            for index in quoteLayout.indices where lines.indices.contains(index) && lines[index].blockStyle == .body {
                lines[index].blockStyle = .quote
            }
        }
        if lines.isEmpty {
            return NSAttributedString()
        }

        let result = NSMutableAttributedString()
        let bodyNewline = NSAttributedString(string: "\n", attributes: typography.attributes(for: .body))
        let titleNewline = NSAttributedString(string: "\n", attributes: typography.attributes(for: .title))
        let quoteNewline = NSAttributedString(string: "\n", attributes: typography.attributes(for: .quote))
        let headingNewline = NSAttributedString(string: "\n", attributes: typography.attributes(for: .heading))

        result.beginEditing()
        for (lineIndex, line) in lines.enumerated() {
            let followedByParagraph = lineIndex + 1 < lines.count && lines[lineIndex + 1].listContinuation != nil
            let markup = line.markup(followedByParagraph: followedByParagraph)
            if lineIndex > 0 && !lines[lineIndex - 1].includesBoundary {
                switch lines[lineIndex - 1].blockStyle {
                case .body: result.append(bodyNewline)
                case .title: result.append(titleNewline)
                case .heading: result.append(headingNewline)
                case .quote: result.append(quoteNewline)
                }
            }
            // A pre-wrap run can already end in the sibling paragraph's
            // separator. Mark that newline just like one inserted above.
            if line.listContinuation != nil, let markup, result.length > 0 {
                result.addAttribute(.noteListBreak, value: markup,
                                    range: NSRange(location: result.length - 1, length: 1))
            }

            for (runIndex, run) in line.runs.enumerated() {
                var attrs = typography.attributes(
                    for: line.blockStyle,
                    isBold: run.isBold,
                    isItalic: run.isItalic,
                    isUnderline: run.isUnderline,
                    isStrikethrough: run.isStrikethrough,
                    isMonospace: run.isMonospace,
                    linkURL: run.linkURL
                )
                if run.scriptPosition != 0 { attrs[.superscript] = run.scriptPosition }
                if runIndex == 0, let markup { attrs[Self.listBlock] = markup }
                if runIndex == 0, line.listBlock != nil, line.listContinuation == nil {
                    if run.text == "– " { attrs[.noteDashMarker] = true }
                    if run.text == "• " { attrs[.noteBulletMarker] = true }
                }
                if run.listBreak { attrs[.noteListBreak] = true }
                let offset = result.length
                result.append(NSAttributedString(string: run.text, attributes: attrs))
                if run.isItalic {
                    NoteTypography.keepChineseUpright(in: result, range: NSRange(location: offset, length: result.length - offset),
                                                       imported: true)
                }
                // A pre-wrap run can include both soft breaks and a final LF
                // separating two distinct items. Only mark the soft breaks.
                if !run.listBreak, line.listBlock != nil, run.text.contains("\u{2028}") {
                    for (i, unit) in run.text.utf16.enumerated() where unit == 0x2028 {
                        result.addAttribute(.noteListBreak, value: true,
                                            range: NSRange(location: offset + i, length: 1))
                    }
                }
            }
        }
        if lines.count > 1, let empty = lines.last, empty.runs.isEmpty,
           empty.blockStyle == .quote || lines[lines.count - 2].blockStyle == .quote {
            result.addAttribute(.noteTrailingQuote, value: empty.blockStyle == .quote,
                                range: NSRange(location: result.length - 1, length: 1))
        }
        // Keep the original Notes HTML as the concurrency token. Only adjust
        // visible text, so attributes and link destinations survive the repair.
        if parsed == nil, content.htmlBody.containsUTF8Byte(0x26) {
            for edit in Self.confirmedReferenceEdits(in: result.string, plainText: content.plainText, html: html).reversed() {
                result.replaceCharacters(in: edit.range, with: edit.value)
            }
        }
        result.endEditing()
        return result
    }

    func encodeToAppleNotesHTML(
        attributedString: NSAttributedString,
        fallbackTitle: String
    ) -> String {
        let fullText = attributedString.string
        if fullText.isEmpty {
            let trimmedTitle = fallbackTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedTitle.isEmpty {
                return "<div><br></div>"
            }
            return "<div><h1>\(Self.escapeHTML(trimmedTitle))</h1></div>"
        }

        let text = fullText as NSString
        var html = ""
        html.reserveCapacity(fullText.utf8.count)
        var list: NoteListStyle?
        var nextParagraph: ListMarkup?
        var expectedNumber = 1
        var cursor = 0, contentEnd = 0
        var runEnd = 0
        var tags = (open: "", close: "", block: NoteBlockStyle.body)
        var cache = TextRunCache<(open: String, close: String, block: NoteBlockStyle)>()

        // Rich text typically alternates between the same few inline styles.
        func selectRun(at index: Int) {
            guard index >= runEnd else { return }
            tags = cache.value(in: attributedString, at: index, end: &runEnd, resolve: Self.inlineTags)
        }

        while cursor < text.length || nextParagraph != nil {
            let continuation = nextParagraph
            nextParagraph = nil
            var next = cursor
            if cursor < text.length {
                text.getLineStart(nil, end: &next, contentsEnd: &contentEnd, for: NSRange(location: cursor, length: 0))
                selectRun(at: cursor)
            } else {
                // The final paragraph can be empty after deleting its text.
                contentEnd = cursor
                tags = ("", "", .body)
            }
            let empty = cursor == contentEnd
            let block = tags.block
            var item = continuation == nil ? nil : list
            var start = cursor

            // An HTML list renumbers the prefix and cannot carry styles on
            // the marker itself. Keep headings, linked markers, IDs and gaps literal.
            let first = empty || continuation != nil ? 0 : text.character(at: cursor)
            let dash = first == 0x2013 && attributedString.attribute(.noteDashMarker, at: cursor, effectiveRange: nil) != nil
            let bullet = first == 0x2022 && attributedString.attribute(.noteBulletMarker, at: cursor, effectiveRange: nil) != nil
            let possibleMarker = dash || bullet || (0x31...0x39).contains(first)
            let markup = possibleMarker
                ? attributedString.attribute(Self.listBlock, at: cursor, effectiveRange: nil) as? ListMarkup : continuation
            let nested = markup?.block
            let allowsMarker = switch nested {
            case .heading: block.isHeading
            case .quote: block == .quote
            default: block == .body
            }
            if possibleMarker, allowsMarker, tags.open.isEmpty {
                if dash || bullet, cursor + 2 <= contentEnd, cursor + 2 <= runEnd,
                   text.character(at: cursor + 1) == 0x20 {
                    item = dash ? .dash : .bullet
                    start += 2
                } else if (0x31...0x39).contains(first) {
                    let prefix = "\(expectedNumber). "
                    let length = prefix.utf16.count
                    if cursor + length <= contentEnd, cursor + length <= runEnd,
                       text.substring(with: NSRange(location: cursor, length: length)) == prefix {
                        item = .number
                        start += length
                    }
                }
            }

            // Only marked boundaries and soft breaks continue the same item.
            // A bare line starting with "2. " must not steal the next item.
            let firstEnd = contentEnd
            while contentEnd < text.length {
                let separator = text.character(at: contentEnd)
                let soft = separator == 0x2028 || (item == nil && separator == 0x2029)
                let boundary = item != nil && separator == 10
                    ? attributedString.attribute(.noteListBreak, at: contentEnd, effectiveRange: nil) : nil
                guard soft || boundary != nil else { break }
                // A new block style needs its own wrapper. Within one style
                // keep the authored separator instead of inventing a Return.
                if next < text.length {
                    let raw = attributedString.attribute(.noteBlockStyle, at: next, effectiveRange: nil) as? String
                    guard (raw ?? NoteBlockStyle.body.rawValue) == block.rawValue else { break }
                }
                // Retain sibling <p>/<div> wrappers without closing the item
                // or treating marker-like text as another numbered item.
                if let paragraph = boundary as? ListMarkup, block == .body {
                    nextParagraph = paragraph
                    break
                }
                if next == text.length { contentEnd = next; break }
                text.getLineStart(nil, end: &next, contentsEnd: &contentEnd, for: NSRange(location: next, length: 0))
            }
            if continuation == nil { expectedNumber = item == .number ? expectedNumber + 1 : 1 }
            if item != list {
                if let list { html += list == .number ? "</ol>" : "</ul>" }
                switch item {
                case .number: html += "<ol>"
                case .bullet: html += "<ul>"
                case .dash: html += #"<ul class="Apple-dash-list">"#
                case nil: break
                }
                list = item
            }
            if item != nil && continuation == nil { html += "<li>" }
            let wrapper: (open: String, close: String)
            if item != nil, case .heading(let heading) = nested {
                let level = block == .title ? 1 : max(2, min(6, heading))
                wrapper = ("<h\(level)>", "</h\(level)>")
            } else if item != nil, case .quote(let paragraph) = nested {
                wrapper = paragraph
                    ? ("<blockquote><div>", "</div></blockquote>")
                    : ("<blockquote>", "</blockquote>")
            } else if item != nil, nested == .paragraph {
                wrapper = ("<p>", "</p>")
            } else if item != nil, nested == .division {
                wrapper = ("<div>", "</div>")
            } else if item != nil {
                wrapper = ("", "")
            } else if block == .quote {
                wrapper = ("<blockquote><div>", "</div></blockquote>")
            } else if start == contentEnd || block == .body {
                wrapper = ("<div>", "</div>")
            } else if block == .title {
                wrapper = ("<div><h1>", "</h1></div>")
            } else {
                wrapper = ("<div><h2>", "</h2></div>")
            }

            html += wrapper.open
            // In Notes, <li><br></li> means a manual line break. A newly
            // authored empty item must round-trip as <li></li>.
            if start == contentEnd, item == nil { html += "<br>" }
            var index = start
            while index < contentEnd {
                selectRun(at: index)
                // TextKit splits one authored style at font substitutions.
                // Coalesce only identical markup within the same paragraph.
                let style = tags
                var end = min(contentEnd, runEnd)
                while end < contentEnd {
                    selectRun(at: end)
                    guard tags == style else { break }
                    end = min(contentEnd, runEnd)
                }
                let part = text.substring(with: NSRange(location: index, length: end - index))
                let preserve = index == start || text.character(at: index - 1) == 0x20
                    || (contentEnd > firstEnd && text.character(at: index - 1) == 10)
                html += style.open
                let last = end == contentEnd || (contentEnd > firstEnd && text.character(at: end) == 10)
                if contentEnd > firstEnd, part.containsUTF8Byte(10) {
                    let pieces = part.components(separatedBy: "\n")
                    for (i, piece) in pieces.enumerated() {
                        if i > 0 { html += "<br>" }
                        html += Self.escapeHTML(piece, preserveLeadingSpace: i > 0 || preserve,
                                                endsLine: i < pieces.count - 1 || last)
                    }
                } else {
                    html += Self.escapeHTML(part, preserveLeadingSpace: preserve, endsLine: last)
                }
                html += style.close
                index = end
            }
            // Deleting the last continuation leaves a real empty line. Keep
            // a second break as the placeholder consumed on the next import.
            let trailingLine = contentEnd > firstEnd && text.character(at: contentEnd - 1) == 10
            if item != nil, trailingLine ||
                (markup?.terminalBreak == true && (markup?.wasEmpty != true || start == contentEnd)) {
                html += "<br>"
            }
            html += wrapper.close
            if item != nil && nextParagraph == nil { html += "</li>" }
            cursor = next
        }
        if let list { html += list == .number ? "</ol>" : "</ul>" }
        if contentEnd < text.length {
            html += attributedString.trailingQuote == true
                ? "<blockquote><div><br></div></blockquote>" : "<div><br></div>"
        }
        return html
    }

    /// Extracts optimistic first-line title and second-line snippet from plain text for immediate deck updates.
    /// Scans only until 3 non-empty lines are found so long notes incur O(1) cost per keystroke.
    nonisolated static func extractTitleAndSnippet(from plainText: String) -> (title: String, snippet: String) {
        var nonEmptyLines: [String] = []
        nonEmptyLines.reserveCapacity(3)

        plainText.enumerateLines { line, stop in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                nonEmptyLines.append(trimmed)
                if nonEmptyLines.count >= 3 {
                    stop = true
                }
            }
        }

        let title = nonEmptyLines.first ?? ""
        let snippet = nonEmptyLines.dropFirst().joined(separator: " ")
        return (title, snippet)
    }

    // MARK: - Private HTML Decoding

    private nonisolated struct StyledRun {
        var text: String
        var isBold: Bool
        var isItalic: Bool
        var isUnderline: Bool
        var isStrikethrough: Bool
        var scriptPosition: Int
        var isMonospace: Bool
        var linkURL: URL?
        var listBreak = false
    }

    private nonisolated struct ParsedLine {
        var blockStyle: NoteBlockStyle = .body
        var runs: [StyledRun] = []
        var listBlock: ListBlock?
        var listContinuation: String?
        var terminalBreak = false
        var includesBoundary = false

        // Ordinary single-line list items do not need to retain a source
        // <div> or <p>. Keep these wrappers for breaks and sibling paragraphs.
        func markup(followedByParagraph: Bool) -> ListMarkup? {
            guard let block = listBlock else { return nil }
            if !terminalBreak && !followedByParagraph && listContinuation == nil {
                if block == .item { return nil }
                if (block == .division || block == .paragraph), !runs.contains(where: \.listBreak) { return nil }
            }
            return ListMarkup(block: block, terminalBreak: terminalBreak, wasEmpty: runs.count == 1)
        }
    }

    private nonisolated enum ListContext {
        case unordered(dash: Bool)
        case ordered(nextIndex: Int)
    }

    private func decodePlainTextFallback(_ plainText: String, typography: NoteTypography) -> NSAttributedString {
        guard !plainText.isEmpty else { return NSAttributedString() }
        let normalized = plainText
            .replacing("\r\n", with: "\n")
            .replacing("\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        let result = NSMutableAttributedString()
        for (index, line) in lines.enumerated() {
            if index > 0 {
                let previousStyle: NoteBlockStyle = (index - 1) == 0 ? .title : .body
                result.append(NSAttributedString(string: "\n", attributes: typography.attributes(for: previousStyle)))
            }
            let style: NoteBlockStyle = index == 0 ? .title : .body
            result.append(NSAttributedString(
                string: line,
                attributes: typography.attributes(for: style)
            ))
        }
        return result
    }

    private nonisolated static func quoteIndices(_ lines: [ParsedLine]) -> [Int] {
        lines.indices.filter { lines[$0].blockStyle == .quote }
    }

    nonisolated static func lostQuoteStyle(submitted: String, saved: String) -> Bool {
        guard submitted.hasOpeningPrefix("blockquote"),
              !submitted.sameUTF8(as: saved) else { return false }
        return quoteIndices(parseHTMLToLines(submitted)) != quoteIndices(parseHTMLToLines(saved))
    }

    private nonisolated static func sameParagraph(_ lhs: ParsedLine, _ rhs: ParsedLine) -> Bool {
        guard lhs.includesBoundary == rhs.includesBoundary else { return false }
        let submitted = lhs.runs.map(\.text).joined()
        let saved = rhs.runs.map(\.text).joined()
        return submitted.sameUTF8(as: saved) ||
            submitted.replacingOccurrences(of: "\u{a0}", with: " ", options: .literal).sameUTF8(as: saved)
    }

    /// Anchor only unique, nonblank paragraphs. Never write the paragraph
    /// itself to metadata or infer identity from a line number alone.
    private nonisolated static func quoteAnchors(_ lines: [ParsedLine]) -> [Data] {
        var first = [Data: Int]()
        var keys = Array(repeating: Data(), count: lines.count)
        for (index, line) in lines.enumerated() {
            let text = line.runs.map(\.text).joined()
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let key = NoteContent.digest((line.includesBoundary ? "1" : "0") + text)
            if let prior = first[key] {
                keys[prior] = Data()
            } else {
                first[key] = index
                if line.blockStyle == .body, line.listBlock == nil { keys[index] = key }
            }
        }
        return keys
    }

    /// Reissue a display hint only after the store accepts a new remote
    /// revision. Explicit Notes markup always wins, including moved quotes.
    nonisolated static func revalidatedQuoteLayout(
        _ prior: NoteQuoteLayout, for content: NoteContent
    ) -> NoteQuoteLayout? {
        let exact = prior.matches(content)
        if exact, prior.anchors != nil { return prior }
        guard (exact || prior.anchors != nil), ContentSafetyInspector().inspect(content).isEditable else { return nil }
        let lines = parseHTMLToLines(htmlForReuse(content.htmlBody, plainText: content.plainText))
        guard quoteIndices(lines).isEmpty else { return nil }
        let keys = quoteAnchors(lines)
        var indices = [Int]()
        if exact {
            indices = prior.indices.filter { lines.indices.contains($0) && lines[$0].blockStyle == .body }
        } else if let anchors = prior.anchors, anchors.count == prior.indices.count {
            let positions = Dictionary(uniqueKeysWithValues: keys.enumerated().compactMap { i, key in
                key.isEmpty ? nil : (key, i)
            })
            for key in anchors {
                guard let index = positions[key] else { continue }
                guard index > (indices.last ?? -1) else { return nil }
                indices.append(index)
            }
        }
        guard !indices.isEmpty else { return nil }
        return NoteQuoteLayout(indices: indices, modifiedAt: content.modifiedAt,
                               html: content.htmlBody, text: content.plainText, anchors: indices.map { keys[$0] })
    }

    nonisolated static func quoteLayout(submitted: String, saved: String?, text: String?, modifiedAt: Date) -> NoteQuoteLayout? {
        try? verifyBlockStyles(submitted: submitted, saved: saved, text: text, modifiedAt: modifiedAt)
    }

    private nonisolated static func headingRows(_ lines: [ParsedLine]) -> [Int: NoteBlockStyle] {
        var rows: [Int: NoteBlockStyle] = [:]
        for (index, line) in lines.enumerated() where line.blockStyle == .title || line.blockStyle == .heading {
            guard line.listBlock == nil,
                  line.runs.contains(where: { $0.text.contains(where: { !$0.isWhitespace }) }) else { continue }
            rows[index] = line.blockStyle
        }
        return rows
    }

    /// A heading must retain its level and position through Notes normalization.
    /// Only a complete, text-preserving quote flattening is representable locally.
    /// A partial or different quote map must never be merged with local indices.
    nonisolated static func verifyBlockStyles(
        submitted: String, saved: String?, text: String?, modifiedAt: Date, previousHTML: String? = nil
    ) throws -> NoteQuoteLayout? {
        guard let saved, !submitted.sameUTF8(as: saved) else { return nil }
        let source = restoringSystemHeadings(in: submitted)
        let checkHeadings = source.hasOpeningPrefix("h1") || source.hasOpeningPrefix("h2")
        let checkQuotes = source.hasOpeningPrefix("blockquote") || saved.hasOpeningPrefix("blockquote")
        guard checkHeadings || checkQuotes else { return nil }
        let original = parseHTMLToLines(source, strictHeadings: true)
        let returned = restoringSystemHeadings(in: saved)
        let imported = parseHTMLToLines(htmlForReuse(returned, plainText: text ?? ""), strictHeadings: true)
        if checkHeadings {
            let required = headingRows(original)
            if !required.isEmpty, required != headingRows(imported) {
                throw NoteBackendError.scriptExecutionFailed(.readback(.heading))
            }
        }
        guard checkQuotes else { return nil }
        let indices = quoteIndices(original)
        let actual = quoteIndices(imported)
        if indices == actual { return nil }
        // The local fallback must not silently downgrade a quote that
        // the original remote version was capable of representing.
        if let previousHTML, previousHTML.hasOpeningPrefix("blockquote"),
           !quoteIndices(parseHTMLToLines(previousHTML)).isEmpty {
            throw NoteBackendError.scriptExecutionFailed(.readback(.quoteLost))
        }
        guard actual.isEmpty, !indices.isEmpty, let text, original.count == imported.count,
              zip(original, imported).allSatisfy({ sameParagraph($0, $1) }),
              indices.allSatisfy({ imported[$0].blockStyle == .body }) else {
            throw NoteBackendError.scriptExecutionFailed(.readback(.quote))
        }
        let keys = quoteAnchors(imported)
        return NoteQuoteLayout(indices: indices, modifiedAt: modifiedAt, html: saved, text: text,
                               anchors: indices.map { keys[$0] })
    }

    // Historical layouts are used only to verify an existing recovery key.
    nonisolated enum HistoryLayout {
        case current, separateListParagraphs, separateListQuotes, separateListHeadings, originalSpacing
    }

    private nonisolated static func hasCustomListNumbering(_ html: String) -> Bool {
        html.hasOpeningPrefix("li") &&
            ContentSafetyInspector().inspectHTML(html, purpose: .historyNumbering) == .readOnly(.customListNumbering)
    }

    /// Notes can omit list markers from its plaintext. Include generated
    /// labels in the preview only when every other byte matches the source.
    nonisolated static func historyPreview(in html: String, plainText: String) -> String {
        guard !plainText.isEmpty, html.contains("<li>"), !hasCustomListNumbering(html) else { return plainText }
        let (resolved, verified) = preparedHTML(html, plainText: plainText)
        if let verified {
            let terminator = plainText.hasSuffix("\r\n") ? "\r\n" : plainText.hasSuffix("\n") ? "\n" : ""
            return lineText(verified) + terminator
        }
        return listPreview(parseHTMLToLines(resolved), matching: plainText, keepTerminator: true)
    }

    nonisolated struct HeadingDifference: Equatable {
        let paragraph: Int
        let local: NoteBlockStyle
        let remote: NoteBlockStyle
    }

    /// The two plaintext previews can look identical even if a heading changed.
    /// This hint never participates in the revision or overwrite decision.
    nonisolated static func firstHeadingDifference(local: String, remote: String) -> HeadingDifference? {
        guard !local.sameUTF8(as: remote) else { return nil }
        let lhs = restoringSystemHeadings(in: local), rhs = restoringSystemHeadings(in: remote)
        guard [lhs, rhs].contains(where: { $0.hasOpeningPrefix("h1") || $0.hasOpeningPrefix("h2") }) else { return nil }
        let a = parseHTMLToLines(lhs, strictHeadings: true)
        let b = parseHTMLToLines(rhs, strictHeadings: true)
        guard a.count == b.count,
              let index = a.indices.first(where: { a[$0].blockStyle != b[$0].blockStyle }),
              a[index].blockStyle.isHeading || b[index].blockStyle.isHeading,
              lineText(a).sameUTF8(as: lineText(b)) else { return nil }
        return HeadingDifference(paragraph: index + 1, local: a[index].blockStyle, remote: b[index].blockStyle)
    }

    /// Both columns compare the actual versions. Unlike a legacy history record,
    /// a one-line reply is never a title cache for a different, longer body.
    nonisolated static func conflictPreview(in html: String, plainText: String,
                                            protection: NoteProtectionReason?) -> String {
        if protection == .passwordProtected { return localized("已加锁") }
        guard !plainText.isEmpty else {
            return lineText(parseHTMLToLines(html, omitListMarkers: protection != nil))
        }
        guard protection == nil || protection == .explicitNumbering, html.hasOpeningPrefix("li") else { return plainText }
        let (resolved, parsed) = preparedHTML(html, plainText: plainText)
        let lines = parsed ?? parseHTMLToLines(resolved)
        guard lines.contains(where: { $0.listBlock != nil }) else { return plainText }
        return listPreview(lines, matching: plainText, keepTerminator: false)
    }

    private nonisolated static func listPreview(_ lines: [ParsedLine], matching plainText: String,
                                                keepTerminator: Bool) -> String {
        let body = lineText(lines, omittingListMarkers: true)
        if body.sameUTF8(as: plainText) { return lineText(lines) }
        guard plainText.utf8.last == 10, body.utf8.elementsEqual(plainText.utf8.dropLast()) else { return plainText }
        // Notes may add one final LF. Preserve any blank rows in the parsed document.
        return lineText(lines) + (keepTerminator ? "\n" : "")
    }

    // Only used to reproduce earlier HTML-only recovery keys. The original
    // HTML is always part of the key, regardless of how labels were rendered.
    nonisolated enum HistoryProjection {
        case current, throughV4, v5Generated, v5Omitted, v6
    }

    /// Share entity, list and line-break rules without constructing attributed strings.
    nonisolated static func historyText(in html: String, layout: HistoryLayout = .current,
                                        numbering: HistoryProjection = .current, legacyDashLabels: Bool = false)
        -> (text: String, plain: Bool, mayBeEmpty: Bool, canRestorePlainText: Bool) {
        var plain = true
        var mayBeEmpty = true
        var canRestorePlainText = true
        let omitMarkers = numbering == .v5Omitted ||
            ((numbering == .current || numbering == .v6) && hasCustomListNumbering(html))
        let lines = parseHTMLToLines(html, layout: layout, omitListMarkers: omitMarkers,
                                     dashMarker: legacyDashLabels || numbering != .current ? "•" : "–",
                                     historyProjection: numbering, inspectTag: { name, tag in
            switch name {
            case "html", "body", "div", "p", "br", "span":
                if name.utf8.count != tag.utf8.count && tag != preservedRun { plain = false }
            case "b", "strong", "i", "em", "u", "s", "strike", "h1", "h2", "h3", "h4", "h5", "h6", "blockquote":
                plain = false
            case "code", "tt", "pre":
                // Empty code blocks may fall back to the supplied text on
                // restore. Their original markup still belongs in history.
                plain = false
                mayBeEmpty = false
            default:
                // Keep links, list items and unfamiliar markup even without a label.
                plain = false
                mayBeEmpty = false
                canRestorePlainText = false
            }
        })
        return (lineText(lines), plain, mayBeEmpty, canRestorePlainText)
    }

    /// Only ordinary editor formatting can be discarded between two recovery
    /// points. Links, lists, code, unknown attributes and hidden data opt out.
    nonisolated static func simpleHistoryText(in html: String) -> String? {
        guard !html.contains("<!"), !html.contains("<?") else { return nil }
        var simple = true
        let lines = parseHTMLToLines(restoringSystemHeadings(in: html), inspectTag: { name, tag in
            switch name {
            case "div", "p", "br", "span", "b", "strong", "i", "em", "u", "s", "strike", "h1", "h2":
                if name.utf8.count != tag.utf8.count && tag != preservedRun { simple = false }
            default:
                simple = false
            }
        })
        return simple ? lineText(lines) : nil
    }

    private nonisolated static func lineText(_ lines: [ParsedLine], omittingListMarkers: Bool = false) -> String {
        var text = ""
        for (index, line) in lines.enumerated() {
            if index > 0 && !lines[index - 1].includesBoundary { text.append(line.listContinuation ?? "\n") }
            // Each generated list marker gets its own first run. A second
            // marker typed by the user remains part of the body.
            let start = omittingListMarkers && line.listBlock != nil ? 1 : 0
            for run in line.runs.dropFirst(start) { text.append(run.text) }
        }
        return text
    }

    private nonisolated static func parseHTMLToLines(
        _ html: String, layout: HistoryLayout = .current, nativeLayout: Bool = false, omitListMarkers: Bool = false,
        dashMarker: String = "–", historyProjection: HistoryProjection = .current, showChecks: Bool = false,
        strictHeadings: Bool = false, inspectText: ((Substring, String, NSRange) -> Void)? = nil, inspectTag: ((String, Substring) -> Void)? = nil
    ) -> [ParsedLine] {
        guard !html.isEmpty else { return [] }

        func listNumber(_ name: String, _ tag: Substring) -> Int? {
            guard let raw = Self.extractAttribute(name, fromTagBody: String(tag)) else { return nil }
            if historyProjection == .throughV4 { return Int(raw) }
            return Int(Self.unescapeHTML(raw).trimmingCharacters(in: .whitespacesAndNewlines))
        }

        var lines: [ParsedLine] = []
        var currentLine = ParsedLine()
        var visibleLength = 0
        var hasContentInCurrentLine = false
        var justOpenedListItem = false
        var afterListParagraph = false
        var pendingSpace = false

        var monoDepth = 0
        var preDepth = 0
        // Explicit white-space is inherited by inline children but does not
        // turn text into code. Most editor HTML has no raw source newlines.
        let legacySpacing = layout == .originalSpacing
        let oldBlocks = layout == .separateListHeadings || legacySpacing
        let keepListBlocks = layout == .current || layout == .separateListParagraphs
        // A character reference can occur anywhere in a CSS property name.
        // Only the legacy projections looked for its literal spelling first.
        let trackSpaces = !oldBlocks && (html.containsUTF8Byte(10) || html.containsUTF8Byte(13))
            && (historyProjection == .current || html.range(of: "white-space", options: .caseInsensitive) != nil)
        let legacyCSS = historyProjection != .current && historyProjection != .v6
        var styles: [(tag: String, style: InlineStyle)] = []
        var style = InlineStyle()
        var linkStack: [URL?] = []
        var listStack: [ListContext] = []
        var checkGroups: [ContentSafetyInspector.ChecklistMark?] = []
        var activeBlockStyle: NoteBlockStyle = .body
        var quoteDepth = 0
        var skipDepth = 0

        func flushLine(forceEmpty: Bool = false) {
            if nativeLayout && forceEmpty && pendingSpace && hasContentInCurrentLine,
               currentLine.runs.last?.text.utf8.last != 0x20 {
                currentLine.runs[currentLine.runs.count - 1].text.append(" ")
            }
            if let block = currentLine.listBlock {
                // Keep <br> inside the list item. Native Notes uses line
                // separators inside inline content, but duplicates the label
                // for a break inside a div or a bare blockquote.
                if forceEmpty {
                    pendingSpace = false
                    var separator = nativeLayout ? "\u{2028}" : "\n"
                    if nativeLayout, block == .division || block == .quote(paragraph: false) {
                        switch listStack.popLast() {
                        case .unordered(let dash):
                            listStack.append(.unordered(dash: dash))
                            separator = dash ? "\n\t\(dashMarker)\t" : (listStack.count == 2 ? "\n\t◦\t" : "\n\t•\t")
                        case .ordered(let number):
                            listStack.append(.ordered(nextIndex: number == .max ? number : number + 1))
                            separator = "\n\t\(number)\t"
                        case nil: break
                        }
                    }
                    appendSegment(separator, listBreak: true)
                    return
                }
                if currentLine.runs.last?.listBreak == true, !nativeLayout || block == .item {
                    currentLine.runs.removeLast()
                    currentLine.terminalBreak = true
                    if inspectText != nil { visibleLength -= 1 }
                }
            }
            pendingSpace = false
            if hasContentInCurrentLine || forceEmpty {
                // An explicit <br> adds its own break. At a block boundary,
                // AppKit reuses the final newline of a pre-wrap text node.
                if forceEmpty { currentLine.includesBoundary = false }
                if inspectText != nil && !currentLine.includesBoundary { visibleLength += 1 }
                lines.append(currentLine)
                currentLine = ParsedLine(blockStyle: activeBlockStyle, runs: [])
                hasContentInCurrentLine = false
            }
            justOpenedListItem = false
        }

        func appendSegment(_ text: String, marksListContent: Bool = true, listBreak: Bool = false) {
            guard !text.isEmpty || !marksListContent else { return }

            if currentLine.runs.isEmpty {
                currentLine.blockStyle = activeBlockStyle
            } else if pendingSpace && !(legacySpacing ? text.hasPrefix(" ") : text.utf8.first == 0x20)
                      && currentLine.runs.last?.text.last != " " {
                currentLine.runs[currentLine.runs.count - 1].text.append(" ")
                if inspectText != nil { visibleLength += 1 }
            }
            pendingSpace = false
            if inspectText != nil { visibleLength += text.utf16.count }

            currentLine.includesBoundary = style.preserveNewlines && preDepth == 0 && text.utf8.last == 10
            // HTML generates its own list label. Outer inline styles and
            // links belong to the item text, never to the generated prefix.
            let run = StyledRun(
                text: text,
                isBold: marksListContent && style.bold,
                isItalic: marksListContent && style.italic,
                isUnderline: marksListContent && style.underline,
                isStrikethrough: marksListContent && style.strike,
                scriptPosition: marksListContent ? style.scriptPosition : 0,
                isMonospace: marksListContent && monoDepth > 0,
                linkURL: marksListContent ? linkStack.last ?? nil : nil,
                listBreak: listBreak
            )
            currentLine.runs.append(run)
            hasContentInCurrentLine = true
            if marksListContent {
                justOpenedListItem = false
            }
        }

        func appendText(_ rawText: String) {
            guard skipDepth == 0 else { return }
            // Collapse indentation before expanding entities. This keeps our
            // &nbsp; padding distinct from a literal non-breaking space in the note.
            let normalized = rawText.containsUTF8Byte(0x0D)
                ? rawText.replacing("\r\n", with: "\n").replacing("\r", with: "\n") : rawText
            if preDepth > 0 || style.preserveNewlines {
                // A literal final newline in <pre> belongs to the text. Splitting it
                // into lines first used to discard the last empty segment.
                if !legacySpacing {
                    appendSegment(Self.unescapeHTML(normalized))
                    return
                }
                for (offset, part) in Self.unescapeHTML(normalized).components(separatedBy: "\n").enumerated() {
                    if offset > 0 { flushLine(forceEmpty: true) }
                    appendSegment(part)
                }
                return
            }
            // Whitespace between sibling block tags is indentation, not an item.
            if afterListParagraph, normalized.utf8.allSatisfy({ $0 == 32 || $0 == 9 || $0 == 10 }) { return }
            guard normalized.containsUTF8Byte(0x0A) else {
                // The generated check already supplies a separator for
                // <input type="checkbox"> label. Keep any further padding.
                if showChecks, normalized.first == " ", currentLine.runs.count == 1,
                   let prefix = currentLine.runs.first?.text,
                   ContentSafetyInspector.ChecklistMark(rawValue: prefix) != nil {
                    appendSegment(Self.unescapeHTML(String(normalized.dropFirst())))
                    return
                }
                appendSegment(Self.unescapeHTML(normalized))
                return
            }

            // A trailing source newline is indentation at a block boundary
            // but a single space when another inline word follows.
            let collapsed = Self.collapseHTMLNewlineWhitespace(
                normalized, isAtLineStart: !hasContentInCurrentLine || justOpenedListItem || currentLine.runs.last?.listBreak == true,
                lineEndsWithSpace: currentLine.runs.last?.text.last == " " || pendingSpace
            )
            appendSegment(Self.unescapeHTML(collapsed.text))
            if collapsed.trailingBreak { pendingSpace = true }
        }

        // A combining mark or joiner at the start of text can join the preceding
        // '>' into a single Swift Character. Tag syntax is defined on scalars.
        let scalars = html.unicodeScalars
        var index = scalars.startIndex
        while index < html.endIndex {
            if scalars[index] == "<" {
                // Skip HTML comments (`<!-- ... -->`) even when they contain `>`.
                if scalars[index...].starts(with: "<!--".unicodeScalars) {
                    guard let end = commentEnd(in: scalars, from: index) else { break }
                    index = end
                    continue
                }

                // A comparison is literal text. Only consume markup with a
                // valid opener and a closing angle before the next tag.
                let after = scalars.index(after: index)
                guard after < scalars.endIndex, Self.startsTag(scalars[after]),
                      let tagEnd = Self.findClosingAngleBracket(in: html, from: index) else {
                    if skipDepth == 0 { appendSegment("<") }
                    index = after
                    continue
                }

                let raw = html[after..<tagEnd]
                index = scalars.index(after: tagEnd)

                // Most lines are wrapped in simple Notes blocks. They are
                // plain for history and don't need attribute or case parsing.
                if styles.isEmpty && !afterListParagraph && currentLine.listBlock == nil && (raw == "div" || raw == "/div") {
                    if skipDepth == 0, raw == "/div" || !justOpenedListItem { flushLine() }
                    continue
                }
                if raw == "br" {
                    afterListParagraph = false
                    if skipDepth == 0 { flushLine(forceEmpty: true) }
                    continue
                }

                let rawSlice = Self.trimmedWhitespaceSlice(raw)
                guard !rawSlice.isEmpty else { continue }
                let firstChar = rawSlice[rawSlice.startIndex]
                if firstChar == "!" || firstChar == "?" {
                    continue
                }

                let isClosing = firstChar == "/"
                let isSelfClosing = !isClosing && Self.isSelfClosingTagContent(rawSlice)

                let tagBodySlice: Substring
                if isClosing {
                    tagBodySlice = Self.trimmedWhitespaceSlice(rawSlice.dropFirst())
                } else if isSelfClosing {
                    tagBodySlice = Self.trimmedWhitespaceSlice(rawSlice.dropLast())
                } else {
                    tagBodySlice = rawSlice
                }

                let nameEnd = tagBodySlice.firstIndex(where: \.isWhitespace) ?? tagBodySlice.endIndex
                let tagName = tagBodySlice[..<nameEnd].lowercased()
                inspectTag?(tagName, tagBodySlice)

                if tagName == "style" || tagName == "script" || tagName == "head" {
                    if isClosing {
                        skipDepth = max(0, skipDepth - 1)
                    } else if !isSelfClosing {
                        skipDepth += 1
                    }
                    continue
                }

                // Ignore all tags inside `<head>`, `<style>`, or `<script>` so they never leak styles or bullets.
                guard skipDepth == 0 else { continue }

                // Retain the entire inherited state so an inner normal weight or
                // repeated span ends at its own closing tag, including in lists.
                if !isSelfClosing, tagName != "br" {
                    if isClosing {
                        if let last = styles.lastIndex(where: { $0.tag == tagName }) {
                            styles.removeSubrange(last...)
                            style = styles.last?.style ?? InlineStyle()
                        }
                    } else {
                        style.apply(tagName, body: tagBodySlice, trackSpaces: trackSpaces, legacyCSS: legacyCSS)
                        if !styles.isEmpty || style != InlineStyle() {
                            styles.append((tagName, style))
                        }
                    }
                }
                let checkMark = showChecks && !isClosing && nameEnd < tagBodySlice.endIndex
                    ? ContentSafetyInspector.checklistMark(in: String(tagBodySlice)) : nil
                if showChecks && (tagName == "ul" || tagName == "ol") {
                    if isClosing { _ = checkGroups.popLast() }
                    else if !isSelfClosing { checkGroups.append(checkMark) }
                }
                let followsParagraph = afterListParagraph && !hasContentInCurrentLine
                afterListParagraph = false
                switch tagName {
                case "br":
                    flushLine(forceEmpty: true)
                case "blockquote":
                    if justOpenedListItem, keepListBlocks, !isClosing, !isSelfClosing {
                        currentLine.listBlock = .quote(paragraph: false)
                    } else {
                        flushLine()
                    }
                    if !isSelfClosing {
                        quoteDepth = max(0, quoteDepth + (isClosing ? -1 : 1))
                        activeBlockStyle = quoteDepth == 0 ? .body : .quote
                        currentLine.blockStyle = activeBlockStyle
                    }
                case "h1", "h2", "h3", "h4", "h5", "h6":
                    if isClosing {
                        flushLine()
                        activeBlockStyle = quoteDepth == 0 ? .body : .quote
                    } else if !isSelfClosing {
                        if justOpenedListItem && !oldBlocks {
                            currentLine.listBlock = .heading(level: Int(tagName.dropFirst()) ?? 2)
                        } else {
                            flushLine()
                        }
                        // Lower levels share the display font but cannot verify an h2 receipt.
                        if tagName == "h1" { activeBlockStyle = .title }
                        else { activeBlockStyle = strictHeadings && tagName != "h2" ? .body : .heading }
                        currentLine.blockStyle = activeBlockStyle
                    }
                case "div", "p":
                    if isClosing {
                        afterListParagraph = layout == .current &&
                            (currentLine.listBlock == .division || currentLine.listBlock == .paragraph)
                        if nativeLayout, tagName == "div", case .quote(true) = currentLine.listBlock,
                           !justOpenedListItem {
                            appendSegment("\u{2028}")
                        }
                        flushLine()
                    } else if !isSelfClosing && followsParagraph {
                        // Reserve an empty marker run for omitted-label projections,
                        // but leave the list counter untouched for this sibling.
                        appendSegment("", marksListContent: false)
                        justOpenedListItem = true
                        currentLine.listContinuation = nativeLayout ? "\u{2028}" : "\n"
                        currentLine.listBlock = tagName == "div" ? .division : .paragraph
                    } else if !isSelfClosing, tagName == "div", justOpenedListItem, case .quote = currentLine.listBlock {
                        currentLine.listBlock = .quote(paragraph: true)
                    } else if !isSelfClosing, justOpenedListItem, currentLine.listBlock == .item {
                        currentLine.listBlock = tagName == "div" ? .division : .paragraph
                    } else if !isSelfClosing && hasContentInCurrentLine && !justOpenedListItem {
                        flushLine()
                    }
                case "ul", "ol":
                    if isClosing || !isSelfClosing {
                        flushLine()
                        if isClosing {
                            _ = listStack.popLast()
                        } else if tagName == "ul" {
                            let dash = nameEnd != tagBodySlice.endIndex && Self.isDashList(String(tagBodySlice))
                            listStack.append(.unordered(dash: dash))
                        } else {
                            listStack.append(.ordered(nextIndex: listNumber("start", tagBodySlice) ?? 1))
                        }
                    }
                case "li":
                    if isClosing {
                        flushLine()
                    } else if !isSelfClosing {
                        flushLine()
                        activeBlockStyle = quoteDepth == 0 ? .body : .quote
                        currentLine.blockStyle = .body
                        if let mark = checkMark ?? checkGroups.last ?? nil {
                            appendSegment(mark.rawValue, marksListContent: false)
                        } else if omitListMarkers && !listStack.isEmpty {
                            // Keep the item open even if its body is empty.
                            appendSegment("", marksListContent: false)
                        } else if let lastContext = listStack.popLast() {
                            switch lastContext {
                            case .unordered(let dash):
                                listStack.append(.unordered(dash: dash))
                                let label = dash ? dashMarker : (nativeLayout && listStack.count == 2 ? "◦" : "•")
                                appendSegment(nativeLayout ? "\t\(label)\t" : label + " ", marksListContent: false)
                            case .ordered(let next):
                                let number = listNumber("value", tagBodySlice) ?? next
                                listStack.append(.ordered(nextIndex: number == .max ? number : number + 1))
                                appendSegment(nativeLayout ? "\t\(number)\t" : "\(number). ", marksListContent: false)
                            }
                        } else {
                            appendSegment("• ", marksListContent: false)
                        }
                        justOpenedListItem = true
                        if keepListBlocks && !listStack.isEmpty { currentLine.listBlock = .item }
                    }
                case "code", "tt":
                    if isClosing {
                        monoDepth = max(0, monoDepth - 1)
                    } else if !isSelfClosing {
                        monoDepth += 1
                    }
                case "pre":
                    if isClosing {
                        flushLine()
                        monoDepth = max(0, monoDepth - 1)
                        preDepth = max(0, preDepth - 1)
                    } else if !isSelfClosing {
                        flushLine()
                        monoDepth += 1
                        preDepth += 1
                    }
                case "a":
                    if isClosing {
                        _ = linkStack.popLast()
                    } else if !isSelfClosing {
                        let href = Self.extractAttribute("href", fromTagBody: String(tagBodySlice))
                        let safeURL = href
                            .map { Self.unescapeHTML($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                            .flatMap(URL.init(string:))
                            .flatMap { ContentSafetyInspector.isSafeLinkURL($0) ? $0 : nil }
                        linkStack.append(safeURL)
                    }
                default:
                    break
                }
                if let mark = checkMark, tagName != "ul", tagName != "ol", tagName != "li" {
                    // A nested checkbox describes this item, replacing its
                    // generated bullet. Never replace text supplied by the note.
                    if justOpenedListItem, currentLine.runs.count == 1 {
                        currentLine.runs[0].text = mark.rawValue
                    } else {
                        appendSegment(mark.rawValue, marksListContent: false)
                    }
                }
            } else {
                let nextTagStart = scalars[index...].firstIndex(of: "<") ?? scalars.endIndex
                let before = visibleLength
                appendText(String(scalars[index..<nextTagStart]))
                if let inspectText, visibleLength > before, let segment = currentLine.runs.last?.text {
                    let length = segment.utf16.count
                    inspectText(html[index..<nextTagStart], segment, NSRange(location: visibleLength - length, length: length))
                }
                index = nextTagStart
            }
        }

        if hasContentInCurrentLine {
            lines.append(currentLine)
        }

        // Trim a single trailing empty artifact produced by `<div><br></div>` at EOF only if nothing else precedes it.
        if lines.count == 1 && lines[0].runs.isEmpty {
            return []
        }

        return lines
    }

    // MARK: - Private HTML Encoding

    /// Share the encoder's distinction between a structural label and an
    /// authored, already-styled prefix when applying inline formatting.
    static func listMarkerLength(in storage: NSTextStorage, line: NSRange) -> Int {
        guard let marker = storage.paragraphMarker(in: line),
              marker.first == "•" || marker.first == "–" || marker.first?.isNumber == true,
              !storage.isListContinuation(at: line.location) else { return 0 }
        var run = NSRange()
        let attrs = storage.attributes(at: line.location, effectiveRange: &run)
        let tags = inlineTags(for: attrs)
        let length = marker.utf16.prefix(while: { $0 != 32 }).count + 1
        guard tags.open.isEmpty, tags.block == .body || attrs[listBlock] != nil,
              NSMaxRange(run) >= line.location + length else { return 0 }
        return length
    }

    private static func inlineTags(for attrs: [NSAttributedString.Key: Any]) -> (open: String, close: String, block: NoteBlockStyle) {
        let font = attrs[.font] as? NSFont
        let traits = NoteTypography.inlineTraits(in: attrs)
        let mono = (attrs[.noteMonospace] as? Bool) == true || (font?.isFixedPitch == true)
        let block = (attrs[.noteBlockStyle] as? String).flatMap(NoteBlockStyle.init) ?? .body
        let link = resolveSafeLinkURL(from: attrs[.link])
        var open = "", close = ""
        func wrap(_ tag: String) {
            open += "<\(tag)>"
            close = "</\(tag)>" + close
        }
        if let link {
            open = "<a href=\"\(escapeHTML(link.absoluteString))\">"
            close = "</a>"
        }
        if !block.isHeading && traits.contains(.boldFontMask) { wrap("b") }
        if traits.contains(.italicFontMask) || attrs[.noteImportedItalic] != nil { wrap("i") }
        if link == nil && (attrs[.underlineStyle] as? Int ?? 0) != 0 { wrap("u") }
        if NoteTypography.hasExplicitStrike(attrs) { wrap("s") }
        if mono { wrap("code") }
        if let position = attrs[.superscript] as? Int, position != 0 { wrap(position > 0 ? "sup" : "sub") }
        return (open, close, block)
    }

    // MARK: - String & Entity Utilities

    private nonisolated static func resolveSafeLinkURL(from linkValue: Any?) -> URL? {
        guard let linkValue else { return nil }
        let resolvedURL: URL?
        if let url = linkValue as? URL {
            resolvedURL = url
        } else if let raw = linkValue as? String {
            resolvedURL = URL(string: raw)
        } else {
            resolvedURL = nil
        }
        guard let resolvedURL, ContentSafetyInspector.isSafeLinkURL(resolvedURL) else {
            return nil
        }
        return resolvedURL
    }

    // Compare the one expected Notes attribute, not the serialization of
    // the tag. Extra, repeated or valueless attributes must keep protection.
    nonisolated static func soleExportAttribute(_ name: String, in tag: String) -> String? {
        // All supported system descriptors are ASCII. In particular NBSP
        // must not count as HTML whitespace when separating an attribute.
        guard tag.utf8.allSatisfy({ $0 < 128 && $0 != 11 }) else { return nil }
        var result: String?
        let extra = firstAttribute(in: tag) { key, raw -> Bool? in
            guard key == name, let raw, result == nil else { return true }
            result = raw
            return nil
        }
        return extra == nil ? result : nil
    }

    /// Notes exports our h1/h2 as runs of system bold, often one run per
    /// writing system. Project only complete matching paragraphs for editing
    /// and review. The original HTML remains the history and sync baseline.
    nonisolated static func restoringSystemHeadings(in html: String) -> String {
        guard html.containsUTF8Byte(0x3A), html.contains("<div><b>"), html.contains("<span") else { return html }
        let scalars = html.unicodeScalars
        var cursor = html.startIndex, copied = cursor
        var result = ""
        while let open = scalars[cursor...].firstIndex(of: "<") {
            if scalars[open...].starts(with: "<!--".unicodeScalars) {
                guard let end = commentEnd(in: scalars, from: open) else { break }
                cursor = end
                continue
            }
            let start = scalars.index(after: open)
            guard start < html.endIndex, startsTag(scalars[start]),
                  let close = findClosingAngleBracket(in: html, from: open) else {
                cursor = start
                continue
            }
            cursor = scalars.index(after: close)
            guard html[start..<close] == "div", html.utf8[cursor...].starts(with: "<b>".utf8),
                  let heading = systemHeading(in: html, from: cursor) else { continue }
            result += html[copied..<cursor]
            result += heading.html
            cursor = heading.end
            copied = cursor
        }
        guard copied != html.startIndex else { return html }
        result += html[copied...]
        return result
    }

    private nonisolated static func systemHeading(in html: String, from start: String.Index)
        -> (html: String, end: String.Index)? {
        var bytes = html.utf8[start...]
        func take(_ token: String) -> Bool {
            guard bytes.starts(with: token.utf8) else { return false }
            bytes = bytes.dropFirst(token.utf8.count)
            return true
        }

        func takeAttribute(_ key: String, from element: String) -> String? {
            guard bytes.starts(with: ("<" + element).utf8),
                  let close = findClosingAngleBracket(in: html, from: bytes.startIndex) else { return nil }
            let tag = String(decoding: bytes[..<close].dropFirst(), as: UTF8.self)
            guard tag.prefix(while: { !$0.isWhitespace }) == element,
                  let value = soleExportAttribute(key, in: tag) else { return nil }
            bytes = bytes[close...].dropFirst()
            return value
        }

        var level = 0, text = ""
        var systemFace = false, inlineTrait = false, terminalBreak = false
        var sawExportedStrike = false, endsInPlainRun = false
        while take("<b>") {
            guard !terminalBreak else { return nil }
            let face = takeAttribute("face", from: "font")
            guard face == nil || face == ".AppleSystemUIFontBold" else { return nil }
            guard level == 0 || systemFace == (face != nil) else { return nil }
            systemFace = face != nil
            // Notes serializes our <s> as <strike>, inside any italic and
            // underline wrappers. Match the actual tags again when closing.
            var traits: [String] = []
            if take("<i>") { traits.append("i") }
            if take("<u>") { traits.append("u") }
            if let strike = ["strike", "s", "del"].first(where: { take("<\($0)>") }) {
                traits.append(strike)
            }
            guard let style = takeAttribute("style", from: "span"),
                  let match = style.lowercased().wholeMatch(of: /\s*font-size\s*:\s*(24|18)px\s*;?\s*/) else { return nil }
            let size = match.1 == "24" ? 1 : 2
            guard level == 0 || level == size else { return nil }
            level = size
            var fragment = ""
            if take("<br>") {
                terminalBreak = true
            } else {
                guard let end = bytes.firstIndex(of: 60), end != bytes.startIndex else { return nil }
                fragment = String(decoding: bytes[..<end], as: UTF8.self)
                bytes = bytes[end...]
                endsInPlainRun = traits.isEmpty
                inlineTrait = inlineTrait || !traits.isEmpty
                sawExportedStrike = sawExportedStrike || traits.last == "strike"
            }
            guard take("</span>") else { return nil }
            for tag in traits.reversed() {
                guard take("</\(tag)>") else { return nil }
                if !terminalBreak {
                    let name = tag == "strike" || tag == "del" ? "s" : tag
                    fragment = "<\(name)>\(fragment)</\(name)>"
                }
            }
            guard face == nil || take("</font>"), take("</b>") else { return nil }
            text += fragment
        }
        // A struck prefix followed by a plain run can lose the final <br>
        // when another paragraph follows. All runs still need the same size.
        let splitStrike = sawExportedStrike && endsInPlainRun
        guard !text.isEmpty, systemFace || (inlineTrait && terminalBreak) || splitStrike,
              bytes.starts(with: "</div>".utf8) else { return nil }
        return ("<h\(level)>\(text)</h\(level)>", bytes.startIndex)
    }

    // A combining mark can join the last dash of "<!--" or the closing
    // angle of "-->" into a single Character. Neither changes the delimiter.
    private nonisolated static func commentEnd(
        in scalars: String.UnicodeScalarView, from start: String.Index
    ) -> String.Index? {
        let content = scalars.index(start, offsetBy: 4)
        return scalars[content...].firstRange(of: "-->".unicodeScalars)?.upperBound
    }

    private nonisolated static func startsTag(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar {
        case "A"..."Z", "a"..."z", "/", "!", "?": true
        default: false
        }
    }

    private nonisolated static func findClosingAngleBracket(
        in html: String,
        from openBracket: String.Index,
        requireQuotedAttributes: Bool = false
    ) -> String.Index? {
        let scalars = html.unicodeScalars
        var index = scalars.index(after: openBracket)
        var quote: Unicode.Scalar?
        var expectsValue = false

        while index < html.endIndex {
            let ch = scalars[index]
            if let activeQuote = quote {
                if ch == activeQuote {
                    quote = nil
                }
            } else if expectsValue && (ch == "\"" || ch == "'") {
                quote = ch
                expectsValue = false
            } else if requireQuotedAttributes && (ch == "\"" || ch == "'") {
                // A bare quote in an unquoted attribute can swallow the next
                // tag when imported by Notes. Never splice into such a page.
                return nil
            } else if ch == ">" {
                return index
            } else if ch == "<" {
                return nil
            } else if !ch.properties.isWhitespace {
                expectsValue = ch == "="
            }
            index = scalars.index(after: index)
        }
        return nil
    }

    private nonisolated static func trimmedWhitespaceSlice(_ slice: Substring) -> Substring {
        var start = slice.startIndex
        var end = slice.endIndex
        while start < end && slice[start].isWhitespace {
            start = slice.index(after: start)
        }
        while end > start {
            let prev = slice.index(before: end)
            if slice[prev].isWhitespace {
                end = prev
            } else {
                break
            }
        }
        return slice[start..<end]
    }

    private nonisolated static func isSelfClosingTagContent(_ rawTagContent: Substring) -> Bool {
        guard rawTagContent.hasSuffix("/") else { return false }
        let beforeSlash = rawTagContent.dropLast()
        guard let lastBeforeSlash = beforeSlash.last else { return false }
        // Only treat trailing `/` as self-closing when preceded by whitespace, quote, or the tag name itself
        // (never when it is the trailing slash of an unquoted attribute like `href=https://apple.com/`).
        if lastBeforeSlash.isWhitespace || lastBeforeSlash == "\"" || lastBeforeSlash == "'" {
            return true
        }
        return !beforeSlash.contains("=")
    }

    // A semicolon or comment delimiter inside a quoted label is literal.
    // Keep this tokenizer in sync with the Notes worker's styleDeclarations.
    nonisolated static func styleDeclarations(_ css: String) -> [Substring] {
        guard css.contains("/*") || css.contains("'") || css.contains("\"") ||
              css.contains("(") || css.contains("\\") else { return css.split(separator: ";") }
        var rules: [Substring] = []
        var rule = ""
        var quote: Character?
        var depth = 0
        var index = css.startIndex
        while index < css.endIndex {
            let ch = css[index]
            css.formIndex(after: &index)
            if ch == "\\", index < css.endIndex {
                rule.append(ch)
                rule.append(css[index])
                css.formIndex(after: &index)
                continue
            }
            if let delimiter = quote {
                if ch == delimiter { quote = nil }
            } else if ch == "\"" || ch == "'" {
                quote = ch
            } else if ch == "/", index < css.endIndex, css[index] == "*" {
                guard let end = css[index...].dropFirst().range(of: "*/") else { break }
                index = end.upperBound
                rule.append(" ")
                continue
            } else if ch == "(" {
                depth += 1
            } else if ch == ")", depth > 0 {
                depth -= 1
            } else if ch == ";", depth == 0 {
                rules.append(rule[...])
                rule = ""
                continue
            }
            rule.append(ch)
        }
        if !rule.isEmpty { rules.append(rule[...]) }
        return rules
    }

    // Read semantic traits only. An imported font, size or color must not
    // override the local theme. The same parser drives superscript protection.
    private nonisolated struct InlineStyle: Equatable {
        var bold = false
        var italic = false
        var underline = false
        var strike = false
        var scriptPosition = 0
        var listMarker: Substring?
        var preserveNewlines = false

        mutating func apply(_ name: String, body: Substring, trackSpaces: Bool, legacyCSS: Bool = false) {
            // A child can replace its own decorations, including a tag's
            // default, but it cannot cancel a line drawn by an ancestor.
            let parentUnderline = underline
            let parentStrike = strike
            switch name {
            case "b", "strong": bold = true
            case "i", "em": italic = true
            case "u": underline = true
            case "s", "del", "strike": strike = true
            case "sup": scriptPosition = 1
            case "sub": scriptPosition = -1
            default: break
            }
            guard body.containsUTF8Byte(61), body.containsUTF8Byte(45) || body.containsUTF8Byte(38),
                  let css = extractAttribute("style", fromTagBody: String(body)) else { return }
            var important = Set<Substring>()
            let decoded = unescapeHTML(css).lowercased()
            let declarations = legacyCSS ? decoded.split(separator: ";") : styleDeclarations(decoded)
            for declaration in declarations {
                let pair = declaration.split(separator: ":", maxSplits: 1)
                guard pair.count == 2 else { continue }
                let key = trimmedWhitespaceSlice(pair[0])
                let property: Substring = switch key {
                case "text-decoration": "text-decoration-line"
                case "list-style": "list-style-type"
                default: key
                }
                var value = trimmedWhitespaceSlice(pair[1])
                if let bang = value.lastIndex(of: "!"), trimmedWhitespaceSlice(value[bang...].dropFirst()) == "important" {
                    important.insert(property)
                    value = trimmedWhitespaceSlice(value[..<bang])
                } else if important.contains(property) { continue }
                switch property {
                case "font-weight":
                    if value == "bold" || value == "bolder" { bold = true }
                    else if value == "normal" || value == "lighter" { bold = false }
                    else if let weight = Double(value), (1...1000).contains(weight) { bold = weight >= 600 }
                case "font-style":
                    if value == "italic" || value.hasPrefix("oblique") { italic = true }
                    else if value == "normal" { italic = false }
                case "text-decoration-line":
                    let decorations = value.split(whereSeparator: \.isWhitespace)
                    underline = parentUnderline || decorations.contains("underline")
                    strike = parentStrike || decorations.contains("line-through")
                case "list-style-type" where !value.isEmpty:
                    listMarker = value
                case "vertical-align":
                    if value == "super" { scriptPosition = 1 }
                    else if value == "sub" { scriptPosition = -1 }
                    else if value == "baseline" { scriptPosition = 0 }
                case "white-space" where trackSpaces:
                    switch value {
                    case "pre", "pre-wrap", "break-spaces": preserveNewlines = true
                    case "normal", "nowrap": preserveNewlines = false
                    default: break
                    }
                default: break
                }
            }
        }
    }

    nonisolated static func isDashList(_ tag: String) -> Bool {
        guard let classes = extractAttribute("class", fromTagBody: tag) else { return false }
        return unescapeHTML(classes).lowercased().split(whereSeparator: \.isWhitespace).contains("apple-dash-list")
    }

    nonisolated static func hasCustomNumbering(_ name: String, in tag: String, unordered: Bool) -> Bool {
        // Boolean attributes are effective even when written reversed="false".
        if name == "ol", extractAttribute("reversed", fromTagBody: tag, includeBoolean: true) != nil { return true }
        if let raw = extractAttribute("type", fromTagBody: tag, includeBoolean: true), !raw.isEmpty {
            let type = unescapeHTML(raw)
            if unordered ? type.lowercased() != "disc" : type != "1" { return true }
        }
        var style = InlineStyle()
        style.apply(name, body: tag[...], trackSpaces: false)
        guard let marker = style.listMarker else { return false }
        return marker != (unordered ? "disc" : "decimal")
    }

    nonisolated static func hasScriptPosition(in tag: String) -> Bool {
        guard tag.containsUTF8Byte(38) || tag.range(of: "vertical-align", options: .caseInsensitive) != nil else { return false }
        var style = InlineStyle()
        style.apply("", body: tag[...], trackSpaces: false)
        return style.scriptPosition != 0
    }

    nonisolated static func extractAttribute(
        _ name: String, fromTagBody body: String, includeBoolean: Bool = false
    ) -> String? {
        let targetName = name.lowercased()
        return firstAttribute(in: body) { key, value in
            guard key == targetName else { return nil }
            return value ?? (includeBoolean ? "" : nil)
        }
    }

    /// Walk real attributes once. Delimiters and markup inside a quoted
    /// value never become attribute names or style declarations.
    nonisolated static func firstAttribute<T>(
        in body: String, matching match: (String, String?) -> T?
    ) -> T? {
        var cursor = body.startIndex

        // Advance past the tag name itself.
        while cursor < body.endIndex && !body[cursor].isWhitespace {
            cursor = body.index(after: cursor)
        }

        while cursor < body.endIndex {
            while cursor < body.endIndex && body[cursor].isWhitespace {
                cursor = body.index(after: cursor)
            }
            guard cursor < body.endIndex else { break }

            let attrNameStart = cursor
            while cursor < body.endIndex && !body[cursor].isWhitespace && body[cursor] != "=" {
                cursor = body.index(after: cursor)
            }
            let attrName = body[attrNameStart..<cursor].lowercased()

            while cursor < body.endIndex && body[cursor].isWhitespace {
                cursor = body.index(after: cursor)
            }

            guard cursor < body.endIndex, body[cursor] == "=" else {
                if let result = match(attrName, nil) { return result }
                continue
            }

            cursor = body.index(after: cursor)
            while cursor < body.endIndex && body[cursor].isWhitespace {
                cursor = body.index(after: cursor)
            }
            guard cursor < body.endIndex else {
                return match(attrName, nil)
            }

            let value: String
            let firstChar = body[cursor]
            if firstChar == "\"" || firstChar == "'" {
                let contentStart = body.index(after: cursor)
                guard let closingQuote = body[contentStart...].firstIndex(of: firstChar) else {
                    return nil
                }
                value = String(body[contentStart..<closingQuote])
                cursor = body.index(after: closingQuote)
            } else {
                let contentEnd = body[cursor...].firstIndex(where: \.isWhitespace) ?? body.endIndex
                value = String(body[cursor..<contentEnd])
                cursor = contentEnd
            }

            if let result = match(attrName, value) { return result }
        }
        return nil
    }

    private nonisolated static func collapseHTMLNewlineWhitespace(
        _ text: String,
        isAtLineStart: Bool,
        lineEndsWithSpace: Bool
    ) -> (text: String, trailingBreak: Bool) {
        var result = ""
        result.reserveCapacity(text.utf8.count)
        var index = text.startIndex
        while index < text.endIndex {
            let ch = text[index]
            if ch == " " || ch == "\t" || ch == "\n" {
                let runStart = index
                var sawNewline = false
                while index < text.endIndex {
                    let current = text[index]
                    if current == "\n" {
                        sawNewline = true
                        index = text.index(after: index)
                    } else if current == " " || current == "\t" {
                        index = text.index(after: index)
                    } else {
                        break
                    }
                }
                if sawNewline {
                    let isLeadingRun = runStart == text.startIndex
                    let isTrailingRun = index == text.endIndex
                    if isLeadingRun && isAtLineStart {
                        continue
                    }
                    if isTrailingRun { return (result, true) }
                    if result.isEmpty && lineEndsWithSpace {
                        continue
                    }
                    if result.last != " " {
                        result.append(" ")
                    }
                } else {
                    result.append(contentsOf: text[runStart..<index])
                }
            } else {
                result.append(ch)
                index = text.index(after: index)
            }
        }

        return (result, false)
    }

    private nonisolated static let preservedRun = #"span style="white-space:pre-wrap""#

    /// Keep whitespace in plain-text imports without turning text like "1. "
    /// into an HTML list. URLs and attribute values must use escapeHTML instead.
    nonisolated static func escapeLine(_ text: String) -> String {
        let escaped = escapeHTML(text)
        guard text.utf8.first == 32 || text.utf8.last == 32 || text.containsUTF8Byte(9) || text.contains("  ") else {
            return escaped
        }
        return "<\(preservedRun)>\(escaped)</span>"
    }

    nonisolated static func escapeHTML(_ text: String) -> String {
        escapeHTML(text, preserveLeadingSpace: false, editorText: false)
    }

    // A space run may cross an inline style boundary. Escape delimiters and
    // padding together at scalar boundaries, including before combining marks.
    private nonisolated static func escapeHTML(
        _ text: String, preserveLeadingSpace: Bool, editorText: Bool = true, endsLine: Bool = false
    ) -> String {
        let bytes = text.utf8
        guard bytes.contains(where: {
            (editorText && ($0 == 32 || $0 == 9)) || $0 == 0x26 || $0 == 0x3C || $0 == 0x3E || $0 == 0x22
        }) else { return text }
        var result = ""
        result.reserveCapacity(bytes.count + 8)
        // WebKit strips a single trailing space (including the one after ☐)
        // and collapses tabs. Preserve those runs without inserting NBSPs.
        let verbatim = editorText && ((endsLine && bytes.last == 32) || text.containsUTF8Byte(9))
        if verbatim { result += "<\(preservedRun)>" }
        var previousWasSpace = preserveLeadingSpace
        for ch in text.unicodeScalars {
            switch ch {
            case " " where previousWasSpace && !verbatim: result += "&nbsp;"
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            // Use a numeric reference in editable runs. Notes can return it as >, &gt; or a numeric entity.
            case ">": result += editorText ? "&#62;" : "&gt;"
            case "\"": result += "&quot;"
            default: result.unicodeScalars.append(ch)
            }
            previousWasSpace = editorText && ch == " "
        }
        if verbatim { result += "</span>" }
        return result
    }

    nonisolated static func unescapeHTML(_ text: String) -> String {
        guard text.containsUTF8Byte(0x26) else { return text }

        var output = ""
        output.reserveCapacity(text.utf8.count)
        let scalars = text.unicodeScalars
        var index = scalars.startIndex

        while index < text.endIndex {
            if scalars[index] == "&" {
                let afterAmp = scalars.index(after: index)
                if let semicolon = scalars[afterAmp...].prefix(32).firstIndex(of: ";") {
                    let entity = String(scalars[afterAmp..<semicolon])
                    if let decoded = decodeEntity(entity) {
                        output.append(decoded)
                        index = scalars.index(after: semicolon)
                        continue
                    }
                }
            }
            output.unicodeScalars.append(scalars[index])
            index = scalars.index(after: index)
        }
        return output
    }

    /// Only transport a second write guard for ambiguous bodies. Comparing the
    /// original plaintext prevents same-second changes hidden by identical HTML.
    nonisolated static func referenceBaseline(_ html: String?, _ text: String?) -> String? {
        guard let html, let text else { return nil }
        // The same export can represent a Return, U+2029, or a hidden
        // trailing U+2028, even if the first revision had no such break.
        if html.containsUTF8Byte(10), html.contains("<li>") || html.contains("<div>") { return text }
        if text.containsUTF8Byte(0xE2), text.contains("\u{2028}") || text.contains("\u{2029}") { return text }
        // Notes can project both space kinds to the same HTML. Only the
        // outgoing copy is normalized. Compare the exact previous plaintext.
        if text.containsUTF8Byte(0x20) || text.containsNonbreakingSpace { return text }
        guard html.containsUTF8Byte(0x26) else { return nil }
        if hasAmbiguousTerminator(html) { return text }
        let visible = historyText(in: html).text
        guard visible.containsUTF8Byte(0x26),
              HTMLCharacterReferences.residual.firstMatch(
                in: visible, range: NSRange(location: 0, length: visible.utf16.count)
              ) != nil else { return nil }
        return text
    }

    private nonisolated static func hasAmbiguousTerminator(_ html: String) -> Bool {
        html.containsUTF8Byte(0x3B) && HTMLCharacterReferences.ambiguousTerminator.firstMatch(
            in: html, range: NSRange(location: 0, length: html.utf16.count)
        ) != nil
    }

    // In Notes' line-oriented export a list wrapper occupies an HTML
    // row but contributes no row of its own to the plaintext.
    private nonisolated static func opensDashList<S: StringProtocol>(_ line: S) -> Bool {
        guard line.first == "<", line.last == ">", line.prefix(3).lowercased() == "<ul",
              line.dropFirst(3).first?.isWhitespace == true, !line.dropFirst().contains("<") else { return false }
        return isDashList(String(line.dropFirst().dropLast()))
    }

    private nonisolated static func unlabelledDashRow(_ row: String) -> String? {
        for label in ["– ", "- ", "• ", "\t–\t", "\t-\t", "\t•\t"] where row.hasPrefix(label) {
            return String(row.dropFirst(label.count))
        }
        return nil
    }

    // Mirror emptyExportParagraph in the Notes worker. Only unwrap balanced
    // inline tags around one placeholder. Spaces and extra breaks are content.
    private nonisolated static func isEmptyExportParagraph(_ line: Substring) -> Bool {
        guard line.hasPrefix("<div>"), line.hasSuffix("</div>") else { return false }
        var body = line.dropFirst(5).dropLast(6)
        while body != "<br>" {
            guard let match = body.prefixMatch(of: /<(b|strong|i|em|u|s|strike|del|code|tt|span|font|a)(?:\s(?:[^<>"']|"[^"]*"|'[^']*')*)?>/) else { return false }
            let end = "</\(match.1)>"
            guard body.hasSuffix(end) else { return false }
            body = body[match.range.upperBound...].dropLast(end.utf8.count)
        }
        return true
    }

    private nonisolated static func isListWrapper(_ line: Substring) -> Bool {
        line == "<ul>" || line == "</ul>" || line == "<ol>" || line == "</ol>" || opensDashList(line)
    }

    // Notes exports U+2029 as two <div> rows and can drop repeated
    // U+2028s. Only rejoin adjacent rows when both bodies match in full.
    private nonisolated static func restoreParagraphs(_ html: String, plainText: String) -> String {
        guard html.utf8.last == 10, plainText.utf8.last == 10, plainText.containsUTF8Byte(0xE2),
              plainText.contains("\u{2028}") || plainText.contains("\u{2029}"),
              html.contains("<div>") else { return html }
        let rows = plainText.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\u{2029}" }
        var i = 0, joining = false, output = ""
        for line in html.dropLast().split(separator: "\n", omittingEmptySubsequences: false) {
            if !joining && isListWrapper(line) {
                output += line + "\n"
                continue
            }
            guard i < rows.count - 1 else { return html }
            let row = rows[i]
            i += 1
            let joinsNext = plainText[row.endIndex] == "\u{2029}"
            if !joining && !joinsNext && (!row.contains("\u{2028}") || line.hasPrefix("<li>")) {
                output += line + "\n"
                continue
            }
            guard line.hasPrefix("<div>"), line.hasSuffix("</div>") else { return html }
            let body = notesRowBody(String(line.unicodeScalars.dropFirst(5).dropLast(6)))
            guard let restored = restoreNotesLine(body, matching: String(row), resolveReferences: true) else { return html }
            if !joining { output += "<div>" }
            output += restored
            output += joinsNext ? "\u{2029}" : "</div>\n"
            joining = joinsNext
        }
        return !joining && i == rows.count - 1 ? output : html
    }

    // A Notes export can omit both a line break and an entity terminator.
    // Resolve them together only when the entire unlabelled list matches.
    // Retain the original HTML separately for concurrency checks.
    private nonisolated static func preparedHTML(
        _ html: String, plainText: String
    ) -> (html: String, parsed: [ParsedLine]?) {
        // As in notesBreaks, only frame line-oriented exports that need
        // plaintext to disambiguate soft breaks. Never trim a real blank row.
        let needsRows = plainText.containsUTF8Byte(0xE2)
            && (plainText.contains("\u{2028}") || plainText.contains("\u{2029}"))
            && (html.containsUTF8Byte(10) || plainText.utf8.last == 10)
        func framed(_ value: String) -> String {
            let rows = value.containsUTF8Byte(13) ? value.replacing("\r\n", with: "\n") : value
            return rows.utf8.last == 10 ? rows : rows + "\n"
        }
        let source = needsRows ? framed(html) : html
        var plainText = needsRows ? framed(plainText) : plainText
        // When the last split field belongs to an actual empty paragraph,
        // it needs its own parser boundary. Ignore only structural list tags.
        if needsRows, source.hasSuffix("</div>\n"),
           let lastBreak = source.dropLast().lastIndex(of: "\n"),
           isEmptyExportParagraph(source[source.index(after: lastBreak)...].dropLast()) {
            let lines = source.dropLast().split(separator: "\n", omittingEmptySubsequences: false)
            let fields = plainText.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\u{2029}" }
            if lines.count(where: { !isListWrapper($0) }) == fields.count { plainText += "\n" }
        }
        let html = restoreParagraphs(source, plainText: plainText)
        guard html.utf8.last == 10, plainText.utf8.last == 10, html.contains("<li>") else {
            return (confirmedHTML(html, plainText: plainText), nil)
        }
        let lines = html.components(separatedBy: "\n")
        let rows = plainText.components(separatedBy: "\n")
        let ordered = lines.first == "<ol>"
        let dash = lines.first.map(opensDashList) == true
        if html.containsUTF8Byte(0x26), lines.count == rows.count + 2,
           ordered || dash || lines.first == "<ul>", lines[lines.count - 2] == (ordered ? "</ol>" : "</ul>"),
           let candidate = notesListHTML(lines, rows: rows, resolveReferences: true) {
            // The parser emits the generated marker as its own first run.
            // Check every other run against Notes, including hand-typed labels.
            let parsed = parseHTMLToLines(candidate)
            if parsed.count == rows.count - 1, parsed.indices.allSatisfy({ i in
                let line = parsed[i]
                guard line.listBlock == .item, line.runs.first?.text == (ordered ? "\(i + 1). " : dash ? "– " : "• ") else {
                    return false
                }
                let body = line.runs.dropFirst().lazy.map(\.text).joined().utf8
                if body.elementsEqual(rows[i].utf8) { return true }
                return dash && unlabelledDashRow(rows[i])?.utf8.elementsEqual(body) == true
            }) {
                return (candidate, parsed)
            }
        }
        let restored = notesListHTML(lines, rows: rows, resolveReferences: false) ?? html
        return (confirmedHTML(restored, plainText: plainText), nil)
    }

    // The placeholder can be inside a trailing italic, font or other
    // wrapper. Callers still match the row, including every real break.
    private nonisolated static func notesRowBody(_ source: String) -> String {
        guard let br = source.range(of: "<br>", options: .backwards),
              source[br.upperBound...].wholeMatch(of: /(?:<\/[a-z]+>)*/) != nil else { return source }
        var body = source
        body.removeSubrange(br)
        return body
    }

    private nonisolated static func notesListHTML(
        _ source: [String], rows: [String], resolveReferences: Bool
    ) -> String? {
        var lines = source
        var row = 0, dash = false
        for i in lines.indices {
            let line = lines[i]
            if line == "<ol>" || line == "</ol>" || line == "<ul>" || line == "</ul>" { dash = false; continue }
            if opensDashList(line) { dash = true; continue }
            guard row < rows.count else { return nil }
            let text = rows[row]
            row += 1
            guard line.hasPrefix("<li>"), line.hasSuffix("</li>") else { continue }
            // Resubmitting a decorative trailing break creates an extra line.
            if !resolveReferences && !line.contains("<br>") && !text.contains("\u{2028}") { continue }
            let body = notesRowBody(String(line.unicodeScalars.dropFirst(4).dropLast(5)))
            var restored = restoreNotesLine(body, matching: text, resolveReferences: resolveReferences)
            // Try the entire row first. A literal leading dash in a list
            // item is not a generated label and must survive the round trip.
            if restored == nil, dash, let content = unlabelledDashRow(text) {
                restored = restoreNotesLine(body, matching: content, resolveReferences: resolveReferences)
            }
            guard let restored else {
                if resolveReferences || text.contains("\u{2028}") { return nil }
                continue
            }
            lines[i] = "<li>" + restored + "</li>"
        }
        return row == rows.count ? lines.joined(separator: "\n") : nil
    }

    private nonisolated static func restoreNotesLine(
        _ body: String, matching text: String, resolveReferences: Bool
    ) -> String? {
        let source = body.unicodeScalars, target = text.unicodeScalars
        var index = source.startIndex, at = target.startIndex, result = ""
        while index < source.endIndex {
            let start = index
            var value = source[index]
            let padding = value == "&" && body[start...].hasPrefix("&nbsp;")
            if padding {
                value = " "
                index = source.index(index, offsetBy: 6)
            } else if value == "<" {
                guard let end = findClosingAngleBracket(in: body, from: index) else { return nil }
                index = source.index(after: end)
                if body[start..<index] != "<br>" {
                    result += body[start..<index]
                    continue
                }
                value = "\u{2028}"
            } else if value == "&", let name = ["lt", "gt", "amp", "quot"].first(where: {
                body[start...].hasPrefix("&" + $0)
            }), let decoded = decodeEntity(name)?.unicodeScalars.first {
                value = decoded
                index = source.index(index, offsetBy: name.utf8.count + 1)
            } else {
                if resolveReferences && value == "&" { return nil }
                index = source.index(after: index)
            }
            if value != "\u{2028}" {
                while at < target.endIndex && target[at] == "\u{2028}" {
                    result += "\u{2028}"
                    at = target.index(after: at)
                }
            }
            guard at < target.endIndex else { return nil }
            if padding, target[at] == "\u{a0}" { value = "\u{a0}" }
            guard target[at] == value else { return nil }
            if !padding, source[start] == "&", index != source.index(after: start),
               index < source.endIndex, source[index] == ";" {
                // Notes may omit the terminator. Consume it only when the
                // source has one more semicolon than the confirmed text.
                // Match across tag and break boundaries on both sides.
                var visible = target.index(after: at)
                var literal = index
                while literal < source.endIndex {
                    if source[literal] == "<", let end = findClosingAngleBracket(in: body, from: literal) {
                        literal = source.index(after: end)
                        continue
                    }
                    if source[literal] == "\u{2028}" {
                        literal = source.index(after: literal)
                        continue
                    }
                    guard source[literal] == ";" else { break }
                    while visible < target.endIndex && target[visible] == "\u{2028}" {
                        visible = target.index(after: visible)
                    }
                    guard visible < target.endIndex, target[visible] == ";" else {
                        index = source.index(after: index)
                        break
                    }
                    literal = source.index(after: literal)
                    visible = target.index(after: visible)
                }
            }
            if value == "\u{2028}" { result += "\u{2028}" }
            else if padding && value == " " { result += "&nbsp;" }
            else if resolveReferences && source[start] == "&" { result += "&#\(value.value);" }
            else { result += body[start..<index] }
            at = target.index(after: at)
        }
        guard target[at...].allSatisfy({ $0 == "\u{2028}" }) else { return nil }
        result += text[at...]
        return result
    }

    // Alternate plaintext labels apply only to HTML-generated dashes.
    // Never replace punctuation inside an authored line, attribute or URL.
    private nonisolated static func matchingDashProjection<T>(
        html: String, plain: String, match: (String) -> T?
    ) -> T? {
        guard html.hasOpeningPrefix("ul") else { return nil }
        for label in ["•", "-"] {
            let native = plain.contains("\t\(label)\t")
            if native || plain.contains(label + " ") {
                let lines = parseHTMLToLines(html, nativeLayout: native, dashMarker: label)
                if let result = match(lineText(lines)) { return result }
            }
        }
        return nil
    }

    // An actual Notes body of "&gt;" can mean ">" or ">;". Try the
    // unterminated spelling only in text nodes, never in link destinations.
    // Adopt that interpretation only when the entire plaintext confirms it.
    private nonisolated static func confirmedHTML(_ html: String, plainText: String) -> String {
        guard plainText.containsUTF8Byte(0x3B), html.containsUTF8Byte(0x26), hasAmbiguousTerminator(html) else { return html }
        var candidate = ""
        var start = html.startIndex
        _ = parseHTMLToLines(html, inspectText: { node, _, _ in
            guard node.containsUTF8Byte(0x26) else { return }
            candidate += html[start..<node.startIndex]
            candidate += HTMLCharacterReferences.escapedPrefix.stringByReplacingMatches(
                in: String(node), range: NSRange(location: 0, length: node.utf16.count), withTemplate: "$0;"
            )
            start = node.endIndex
        })
        guard start != html.startIndex else { return html }
        candidate += html[start...]
        let plain = plainText.replacing("\r\n", with: "\n").replacing("\r", with: "\n")
        if matchesNotesText(lineText(parseHTMLToLines(candidate)), plain: plain) { return candidate }
        if plain.contains("\t") || (plain.contains(" ") && (html.containsUTF8Byte(0x0A) || html.containsUTF8Byte(0x0D))),
           matchesNotesText(lineText(parseHTMLToLines(candidate, nativeLayout: true)), plain: plain) {
            return candidate
        }
        if candidate.hasOpeningPrefix("li"),
           matchesNotesText(lineText(parseHTMLToLines(candidate, omitListMarkers: true)), plain: plain) {
            return candidate
        }
        return matchingDashProjection(html: candidate, plain: plain) {
            matchesNotesText($0, plain: plain) ? candidate : nil
        } ?? html
    }

    private nonisolated struct ReferenceEdit {
        let range: NSRange
        let value: String
    }

    /// Notes may render as "&gt" or "&gt;" when plaintext is ">". Literal
    /// entities can coexist in the same run. Compare in decomposed Unicode,
    /// but apply only the confirmed edits at the original UTF-16 positions.
    private nonisolated static func confirmedReferenceEdits(
        in rendered: String, plainText: String, html: String
    ) -> [ReferenceEdit] {
        guard !plainText.isEmpty, rendered.containsUTF8Byte(0x26), rendered != plainText else { return [] }
        let matches = HTMLCharacterReferences.residual.matches(
            in: rendered, range: NSRange(location: 0, length: rendered.utf16.count)
        )
        guard !matches.isEmpty else { return [] }
        let plain = plainText.replacing("\r\n", with: "\n").replacing("\r", with: "\n")
        let edits = referenceEdits(in: rendered, matches: matches, plain: plain)
        guard edits.isEmpty else { return edits }
        // AppKit includes tabbed labels. Notes may omit all generated
        // labels. Match a complete layout, then edit the editor's ranges.
        func projectedEdits(_ candidate: String) -> [ReferenceEdit] {
            guard candidate != rendered else { return [] }
            let tokens = HTMLCharacterReferences.residual.matches(
                in: candidate, range: NSRange(location: 0, length: candidate.utf16.count)
            )
            guard tokens.count == matches.count else { return [] }
            return referenceEdits(in: candidate, matches: tokens, plain: plain, original: matches)
        }
        if plain.contains("\t") || (plain.contains(" ") && (html.containsUTF8Byte(0x0A) || html.containsUTF8Byte(0x0D))) {
            let native = projectedEdits(lineText(parseHTMLToLines(html, nativeLayout: true)))
            if !native.isEmpty { return native }
        }
        guard html.hasOpeningPrefix("li") else { return [] }
        let omitted = projectedEdits(lineText(parseHTMLToLines(html, omitListMarkers: true)))
        if !omitted.isEmpty { return omitted }
        return matchingDashProjection(html: html, plain: plain) {
            let edits = projectedEdits($0)
            return edits.isEmpty ? nil : edits
        } ?? []
    }

    private nonisolated static func referenceEdits(
        in rendered: String, matches: [NSTextCheckingResult], plain: String, original: [NSTextCheckingResult]? = nil
    ) -> [ReferenceEdit] {
        let target = plain.decomposedStringWithCanonicalMapping as NSString
        let source = rendered as NSString
        var edits: [ReferenceEdit] = []
        var candidate = ""
        var start = 0, index = 0
        for (ordinal, match) in matches.enumerated() {
            let before = source.substring(with: NSRange(location: start, length: match.range.location - start))
            index += before.decomposedStringWithCanonicalMapping.utf16.count
            candidate += before
            start = match.range.location
            func matchesTarget(_ value: String) -> Bool {
                let length = value.utf16.count
                return index + length <= target.length &&
                    target.compare(value, options: .literal, range: NSRange(location: index, length: length)) == .orderedSame
            }
            if matchesTarget(source.substring(with: match.range)) { continue }
            var key = source.substring(with: match.range(at: 1))
            // A missing terminator can run into the next word ("&gt2").
            while !key.isEmpty {
                let decoded = key == "nbsp" && matchesTarget("\u{00a0}") ? "\u{00a0}" : decodeEntity(key)
                if let value = decoded, matchesTarget(value.decomposedStringWithCanonicalMapping) {
                    let length = key.utf8.count == match.range(at: 1).length ? match.range.length : 1 + key.utf8.count
                    let range = NSRange(location: original?[ordinal].range.location ?? start, length: length)
                    edits.append(ReferenceEdit(range: range, value: value))
                    candidate += value
                    start += length
                    index += value.decomposedStringWithCanonicalMapping.utf16.count
                    break
                }
                key.removeLast()
            }
        }
        guard !edits.isEmpty else { return [] }
        candidate += source.substring(from: start)
        // Notes can pad ordinary spaces with NBSP and add one terminal newline.
        // Preserve original NBSPs and require every other scalar to agree with JXA.
        return matchesNotesText(candidate, plain: plain) ? edits : []
    }

    private nonisolated static func matchesNotesText(_ candidate: String, plain: String) -> Bool {
        if candidate == plain || candidate + "\n" == plain { return true }
        guard plain.contains("\u{a0}") else { return false }
        let expected = candidate.decomposedStringWithCanonicalMapping.unicodeScalars
        var actual = plain.decomposedStringWithCanonicalMapping.unicodeScalars
        if actual.last == "\n", actual.count == expected.count + 1 { actual.removeLast() }
        return expected.elementsEqual(actual, by: { $0 == $1 || ($0 == " " && $1 == "\u{a0}") })
    }

    /// Append without re-encoding the user's styles, links or list structure.
    /// Verify the visible change independently of the HTML sent to Notes:
    /// readback alone cannot detect a paragraph swallowed by a comment.
    nonisolated static func appendingParagraphs(_ paragraphs: String, text: String, to note: NoteContent)
        -> (html: String, text: String)? {
        let html = htmlForReuse(note.htmlBody, plainText: note.plainText)
        guard let layout = paragraphInsertionPoint(in: html) else { return nil }
        let lines = parseHTMLToLines(html)
        var expected = lineText(lines)
        if lines.last?.includesBoundary == false { expected += "\n" }
        expected += text
        // A single empty line at EOF is Notes' empty-page placeholder. It
        // becomes a real leading paragraph if left in front of the new text.
        var result = String(html[..<layout.end])
        if lines.isEmpty, let marker = layout.lineBreak {
            guard note.plainText.isEmpty || note.plainText == "\n" else { return nil }
            result = String(html[..<marker.lowerBound]) + html[marker.upperBound..<layout.end]
            if result == "<div></div>" || result == "<p></p>" { result = "" }
        }
        result += paragraphs
        result += html[layout.end...]
        guard lineText(parseHTMLToLines(result)).sameUTF8(as: expected) else { return nil }
        return (result, expected)
    }

    /// Only append outside the original elements. Otherwise a new paragraph
    /// could silently inherit a link, text style or list membership.
    private nonisolated static func paragraphInsertionPoint(in html: String)
        -> (end: String.Index, lineBreak: Range<String.Index>?)? {
        let scalars = html.unicodeScalars
        var cursor = scalars.startIndex
        var end: String.Index?
        var lineBreak: Range<String.Index>?
        var elements: [String] = []
        var rawText: String?
        while cursor < scalars.endIndex {
            let start = cursor
            cursor = scalars.index(after: start)
            guard scalars[start] == "<" else {
                if end != nil && !scalars[start].properties.isWhitespace { return nil }
                continue
            }
            if scalars[start...].starts(with: "<!--".unicodeScalars) {
                guard let after = commentEnd(in: scalars, from: start) else { return nil }
                cursor = after
                continue
            }
            guard cursor < scalars.endIndex, startsTag(scalars[cursor]) else {
                if end != nil { return nil }
                continue
            }
            guard let close = findClosingAngleBracket(in: html, from: start, requireQuotedAttributes: true) else { return nil }
            let tag = trimmedWhitespaceSlice(html[cursor..<close])
            cursor = scalars.index(after: close)
            let closing = tag.first == "/"
            let name = (closing ? tag.dropFirst() : tag).prefix { !$0.isWhitespace && $0 != "/" }.lowercased()
            if let raw = rawText {
                if closing && name == raw && tag.dropFirst().utf8.count == name.utf8.count { rawText = nil }
                continue
            }
            if end != nil && !(closing && name == "html") { return nil }
            if closing {
                guard tag.dropFirst().utf8.count == name.utf8.count, elements.popLast() == name else { return nil }
                if end == nil && (name == "body" || name == "html") { end = start }
                continue
            }
            switch name {
            case "br":
                lineBreak = start..<cursor
                continue
            case "!doctype", "area", "base", "col", "link", "meta", "param", "source", "track", "wbr":
                continue
            case "style", "script", "title", "textarea":
                rawText = name
                continue
            case "template", "plaintext", "xmp", "noscript":
                return nil
            case "html":
                guard elements.isEmpty else { return nil }
            case "head", "body":
                guard elements.isEmpty || elements.last == "html" else { return nil }
            default:
                break
            }
            // HTML ignores a trailing slash on non-void elements such as <a/>.
            guard !tag.hasSuffix("/") else { return nil }
            elements.append(name)
        }
        guard elements.isEmpty, rawText == nil else { return nil }
        return (end ?? html.endIndex, lineBreak)
    }

    /// History copies and MCP append reuse existing HTML. Only rewrite text
    /// nodes containing a verified repair, never attributes or the stored original.
    nonisolated static func htmlForReuse(_ html: String, plainText: String) -> String {
        let (html, parsed) = preparedHTML(html, plainText: plainText)
        guard parsed == nil, html.containsUTF8Byte(0x26) else { return html }
        let visible = historyText(in: html).text
        let edits = confirmedReferenceEdits(in: visible, plainText: plainText, html: html)
        guard !edits.isEmpty else { return html }
        var pending = edits[...]
        var result = ""
        var start = html.startIndex
        // A reference can straddle style tags. Edit only its intersection
        // with each text node and insert the symbol at the first character.
        _ = parseHTMLToLines(html, inspectText: { node, decoded, span in
            guard let first = pending.first, first.range.location < NSMaxRange(span) else { return }
            let text = NSMutableString(string: decoded)
            var changes: [(NSRange, String)] = []
            while let edit = pending.first, edit.range.location < NSMaxRange(span) {
                let part = NSIntersectionRange(span, edit.range)
                guard part.length > 0 else { return }
                let local = NSRange(location: part.location - span.location, length: part.length)
                changes.append((local, part.location == edit.range.location ? edit.value : ""))
                if NSMaxRange(edit.range) > NSMaxRange(span) { break }
                pending.removeFirst()
            }
            for (range, value) in changes.reversed() { text.replaceCharacters(in: range, with: value) }
            let escaped = escapeHTML(text as String).replacing("\n", with: "&#10;")
            result += html[start..<node.startIndex] + escaped
            start = node.endIndex
        })
        guard pending.isEmpty else { return html }
        result += html[start...]
        let expected = NSMutableString(string: visible)
        for edit in edits.reversed() { expected.replaceCharacters(in: edit.range, with: edit.value) }
        return historyText(in: result).text == expected as String ? result : html
    }

    private nonisolated static func decodeEntity(_ entity: String) -> String? {
        // Notes and the editor use &nbsp; for space padding. Keep numeric
        // references and real U+00A0 distinct from this layout convention.
        if entity == "nbsp" { return " " }
        guard entity.hasPrefix("#") else { return HTMLCharacterReferences.names[entity] }
        let hex = entity.hasPrefix("#x") || entity.hasPrefix("#X")
        let digits = entity.dropFirst(hex ? 2 : 1)
        guard digits.first != "+", let value = UInt32(digits, radix: hex ? 16 : 10),
              value != 0, let scalar = UnicodeScalar(value) else { return nil }
        return String(scalar)
    }
}

// The codec checks for ASCII delimiters even when no escaping is needed.
// Scan only the bytes of this slice. A combining mark after a delimiter
// must not hide it, and bridged strings may have no contiguous UTF-8 buffer.
private extension StringProtocol {
    nonisolated func containsUTF8Byte(_ byte: UInt8) -> Bool {
        utf8.withContiguousStorageIfAvailable { buffer in
            guard let start = buffer.baseAddress else { return false }
            return memchr(start, Int32(byte), buffer.count) != nil
        } ?? utf8.contains(byte)
    }
}

// HTML tag names are ASCII case-insensitive. Check only the bytes after
// '<' so a long text node is never case-folded on the main thread.
// This is a prefilter. The parser still validates tags, nesting and content.
private extension String {
    nonisolated func hasOpeningPrefix(_ lowercase: String) -> Bool {
        func fallback() -> Bool { range(of: "<" + lowercase, options: .caseInsensitive) != nil }
        return utf8.withContiguousStorageIfAvailable { bytes in
            guard var start = bytes.baseAddress else { return false }
            let end = start + bytes.count
            while let match = memchr(start, 0x3C, end - start) {
                start = UnsafeRawPointer(match).assumingMemoryBound(to: UInt8.self) + 1
                var cursor = start
                for expected in lowercase.utf8 {
                    guard cursor < end else { return false }
                    let byte = cursor.pointee
                    guard byte < 128 else { return fallback() }
                    let folded = (65...90).contains(byte) ? byte + 32 : byte
                    if folded != expected { break }
                    cursor += 1
                }
                if cursor - start == lowercase.utf8.count { return true }
            }
            return false
        } ?? fallback()
    }
}

// String equality folds canonically equivalent scalars. Revisions and
// recovery bodies must also distinguish their exact UTF-8 representation.
extension String {
    nonisolated var containsNonbreakingSpace: Bool {
        containsUTF8Byte(0xc2) && unicodeScalars.contains("\u{a0}")
    }

    nonisolated func sameUTF8(as other: String) -> Bool {
        guard utf8.count == other.utf8.count else { return false }
        var lhs = self, rhs = other
        return lhs.withUTF8 { a in
            rhs.withUTF8 { b in
                guard let p = a.baseAddress, let q = b.baseAddress else { return a.isEmpty }
                return memcmp(p, q, a.count) == 0
            }
        }
    }
}
