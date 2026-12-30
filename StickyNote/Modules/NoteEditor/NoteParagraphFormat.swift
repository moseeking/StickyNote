import AppKit

/// Includes existing bullet lists imported from Notes. New commands use NoteListChoice.
nonisolated enum NoteListStyle: Sendable {
    case bullet, dash, number
}

nonisolated enum NoteParagraphFormat: Equatable, Sendable {
    case plain
    case quote  // Legacy or native content, for display only.
    case list(NoteListStyle)

    var listStyle: NoteListStyle? {
        if case .list(let style) = self { return style }
        return nil
    }
}

/// Formatting walks consecutive lines. Remember the last checked row so
/// a long item with many marker-like continuations is still a linear pass.
struct ListContinuationCursor {
    private var previous: (location: Int, active: Bool)?

    mutating func contains(_ text: NSMutableAttributedString, at start: Int) -> Bool {
        let active = text.isListContinuation(at: start, previous: previous)
        previous = (start, active)
        return active
    }
}

extension NSMutableAttributedString {
    func paragraphMarker(in line: NSRange) -> String? {
        guard let prefix = MarkdownInputRules.listMarker(in: mutableString, line: line) else { return nil }
        if prefix.first == "•", attribute(.noteBulletMarker, at: line.location, effectiveRange: nil) == nil { return nil }
        if prefix.first == "–", attribute(.noteDashMarker, at: line.location, effectiveRange: nil) == nil { return nil }
        return prefix
    }

    fileprivate func hasListBreak(before start: Int) -> Bool {
        guard start > 0, start <= length else { return false }
        let ch = mutableString.character(at: start - 1)
        return (ch == 0x2028 || ch == 10) && attribute(.noteListBreak, at: start - 1, effectiveRange: nil) != nil
    }

    /// Keep the original separator for Undo and reversible block changes.
    /// It only joins rows while they still belong to the same list item.
    func isListContinuation(at start: Int, previous: (location: Int, active: Bool)? = nil) -> Bool {
        guard hasListBreak(before: start) else { return false }
        let text = mutableString
        func block(at index: Int) -> String {
            attribute(.noteBlockStyle, at: index, effectiveRange: nil) as? String ?? NoteBlockStyle.body.rawValue
        }
        let style = block(at: min(start, length - 1))
        var row = NSRange(location: start, length: 0)
        repeat {
            if let previous, row.location == previous.location { return previous.active }
            row = text.lineRange(for: NSRange(location: row.location - 1, length: 0))
            guard block(at: row.location) == style else { return false }
        } while hasListBreak(before: row.location)
        return paragraphMarker(in: row) != nil
    }
}

extension FormattingCommands {
    private struct Line {
        let range: NSRange
        let format: NoteParagraphFormat
        let prefix: Int
        let number: Int?
    }

    private static func line(in storage: NSTextStorage, at index: Int) -> Line {
        let text = storage.mutableString
        let range = text.lineRange(for: NSRange(location: index, length: 0))
        let plain = Line(range: range, format: .plain, prefix: 0, number: nil)
        guard range.length > 0 else { return plain }
        let start = range.location
        let raw = storage.attribute(.noteBlockStyle, at: start, effectiveRange: nil) as? String
        if raw == NoteBlockStyle.quote.rawValue {
            return Line(range: range, format: .quote, prefix: 0, number: nil)
        }
        guard raw == nil || raw == NoteBlockStyle.body.rawValue,
              storage.attribute(.link, at: start, effectiveRange: nil) == nil,
              storage.attribute(.noteMonospace, at: start, effectiveRange: nil) == nil,
              let marker = storage.paragraphMarker(in: range),
              !storage.isListContinuation(at: start) else { return plain }
        let format: NoteParagraphFormat
        var number: Int?
        switch marker.first {
        case "•": format = .list(.bullet)
        case "–": format = .list(.dash)
        default:
            number = Int(marker.prefix(while: \.isNumber))
            format = .list(.number)
        }
        // Leave authored spaces after the marker in the edited content.
        let length = marker.utf16.prefix(while: { $0 != 32 }).count + 1
        return Line(range: range, format: format, prefix: length, number: number)
    }

    static func paragraphFormat(in view: NSTextView) -> NoteParagraphFormat {
        let start = view.selectedRange().location
        guard let storage = view.textStorage, start <= storage.length else { return .plain }
        let current = line(in: storage, at: start)
        if current.range.length == 0 {
            return view.typingAttributes[.noteBlockStyle] as? String == NoteBlockStyle.quote.rawValue ? .quote : .plain
        }
        return current.format
    }

    /// A toolbar or Markdown marker turns a continuation into a new item.
    /// Include the separator in the same edit so Undo restores its list metadata.
    static func listBoundary(before start: Int, in storage: NSTextStorage) -> NSAttributedString? {
        guard start > 0, storage.mutableString.character(at: start - 1) == 0x2028 ||
                storage.isListContinuation(at: start) else { return nil }
        var attributes = storage.attributes(at: start - 1, effectiveRange: nil)
        attributes[.noteListBreak] = nil
        return NSAttributedString(string: "\n", attributes: attributes)
    }

    /// Convert whole paragraphs in one undoable edit. Map both selection
    /// endpoints in UTF-16 and keep inline attributes and line breaks intact.
    static func formatList(_ choice: NoteListChoice, toggle: Bool,
                           in view: NSTextView, typography: NoteTypography) {
        let selected = view.selectedRange()
        guard view.isEditable, !view.hasMarkedText(), let storage = view.textStorage,
              selected.location != NSNotFound, NSMaxRange(selected) <= storage.length else { return }
        let text = storage.mutableString
        let range = text.lineRange(for: selected)
        var lines: [Line] = []
        var cursor = range.location
        repeat {
            let row = line(in: storage, at: cursor)
            guard row.format != .quote else { return }
            lines.append(row)
            cursor = NSMaxRange(row.range)
        } while cursor < NSMaxRange(range)

        // A click removes any selected list, including bullets imported from Notes.
        // The picker can only create dashes and numbers.
        let remove = toggle && lines.allSatisfy { $0.format.listStyle != nil }
        let attrs = typography.attributes(for: .body)

        var number = 1
        if !remove, choice == .number {
            let previous = range.location > 0 ? line(in: storage, at: range.location - 1).number : nil
            number = lines.first?.number ?? ((previous ?? 0) + 1)
            if number + lines.count > 1_000_000 { number = 1 }
        }
        var start = selected.location, end = NSMaxRange(selected)
        var boundary: NSAttributedString?
        let result = NSMutableAttributedString()
        result.beginEditing()
        for row in lines {
            let marker = remove ? "" : (choice == .dash ? "– " : "\(number). ")
            number += 1
            let prefix = row.prefix
            let payload = NSRange(location: row.range.location + prefix, length: row.range.length - prefix)
            func adjust(_ original: Int) -> Int {
                guard original >= row.range.location else { return 0 }
                return marker.utf16.count - min(original - row.range.location, prefix)
            }
            start += adjust(selected.location)
            end += adjust(NSMaxRange(selected))
            if !remove {
                if let separator = listBoundary(before: row.range.location, in: storage) {
                    if result.length == 0 { boundary = separator }
                    else { result.replaceCharacters(in: NSRange(location: result.length - 1, length: 1), with: separator) }
                }
                var label = attrs
                if choice == .dash { label[.noteDashMarker] = true }
                result.append(NSAttributedString(string: marker, attributes: label))
            }
            result.append(storage.attributedSubstring(from: payload))
        }
        if remove {
            result.removeAttribute(.noteListBreak, range: NSRange(location: 0, length: result.length))
        }
        result.endEditing()
        if result.length > 0 {
            typography.restyle(result, as: .body)
        }
        var edit = range
        // Include remaining sibling rows in the same undoable replacement.
        // Their first line now starts a separate paragraph.
        if remove {
            var endOfItem = NSMaxRange(range)
            while endOfItem < text.length, storage.hasListBreak(before: endOfItem) {
                endOfItem = NSMaxRange(text.lineRange(for: NSRange(location: endOfItem, length: 0)))
            }
            let tail = NSRange(location: NSMaxRange(range), length: endOfItem - NSMaxRange(range))
            if tail.length > 0 {
                let rows = NSMutableAttributedString(attributedString: storage.attributedSubstring(from: tail))
                rows.removeAttribute(.noteListBreak, range: NSRange(location: 0, length: rows.length))
                typography.restyle(rows)
                result.append(rows)
                edit.length += tail.length
            }
        }
        if let boundary {
            result.insert(boundary, at: 0)
            edit = NSRange(location: edit.location - 1, length: edit.length + 1)
        }
        let undo = view.undoManager
        undo?.beginUndoGrouping()
        defer { undo?.endUndoGrouping() }
        guard view.shouldChangeText(in: edit, replacementString: result.string) else { return }
        storage.replaceCharacters(in: edit, with: result)
        view.didChangeText()
        let selection = NSRange(location: start, length: end - start)
        view.setSelectedRange(selection)
        (view as? RichNoteNSTextView)?.registerParagraphSelection(before: selected, after: selection)
        if start == end { view.typingAttributes = attrs }
        view.needsDisplay = true
    }
}
