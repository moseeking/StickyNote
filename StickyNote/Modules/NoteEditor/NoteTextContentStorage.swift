import AppKit

/// TextKit invalidates and typesets a whole paragraph for every keystroke.
/// For unusually long paragraphs, provide smaller layout elements over the
/// original UTF-16 ranges. The backing storage has no extra line breaks.
nonisolated final class NoteTextContentStorage: NSTextContentStorage {
    private static let longParagraph = 16_384
    private static let sectionLength = 4_096
    private static let sentenceEnds = CharacterSet(charactersIn: "。！？!?")

    // A layout fragment holds only a weak reference to its element.
    // Retain the sections for the lifetime of the source paragraph.
    private let cache = NSMapTable<NSTextParagraph, NSArray>(
        keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory
    )

    fileprivate var navigatingText = false

    override func enumerateTextElements(
        from start: (any NSTextLocation)?,
        options: NSTextContentManager.EnumerationOptions = [],
        using visit: (NSTextElement) -> Bool
    ) -> (any NSTextLocation)? {
        if navigatingText {
            return super.enumerateTextElements(from: start, options: options, using: visit)
        }
        var stop: (any NSTextLocation)?
        let end = super.enumerateTextElements(from: start, options: options) { element in
            guard let paragraph = element as? NSTextParagraph,
                  let range = paragraph.elementRange,
                  offset(from: range.location, to: range.endLocation) > Self.longParagraph,
                  let parts = sections(of: paragraph, range: range)
            else { return visit(element) }

            let reverse = options.contains(.reverse)
            for index in parts.indices {
                let part = parts[reverse ? parts.count - 1 - index : index]
                guard let piece = part.elementRange else { continue }
                if let start {
                    if reverse && offset(from: start, to: piece.location) >= 0 { continue }
                    if !reverse && offset(from: start, to: piece.endLocation) <= 0 { continue }
                }
                guard visit(part) else {
                    stop = reverse ? piece.location : piece.endLocation
                    return false
                }
            }
            return true
        }
        return stop ?? end
    }

    private func sections(of paragraph: NSTextParagraph, range: NSTextRange) -> [Section]? {
        if let parts = cache.object(forKey: paragraph) as? [Section],
           let first = parts.first?.elementRange, let last = parts.last?.elementRange,
           first.location.compare(range.location) == .orderedSame,
           last.endLocation.compare(range.endLocation) == .orderedSame {
            return parts
        }
        let text = paragraph.attributedString
        guard text.length == offset(from: range.location, to: range.endLocation) else { return nil }
        let string = text.string as NSString
        var sections = [Section]()
        var start = 0
        while start < text.length {
            // Avoid a short last section. Prefer a word boundary when
            // available and keep the entire composed character together.
            var end = text.length
            if end - start > Self.sectionLength + Self.sectionLength / 4 {
                end = start + Self.sectionLength
                let tail = NSRange(location: end - 160, length: 160)
                let sentence = string.rangeOfCharacter(from: Self.sentenceEnds, options: .backwards, range: tail)
                let boundary = sentence.location == NSNotFound
                    ? string.range(of: " ", options: .backwards, range: tail) : sentence
                if boundary.location != NSNotFound { end = NSMaxRange(boundary) }
                while end < text.length, string.character(at: end) == 32 { end += 1 }
                end = NSMaxRange(string.rangeOfComposedCharacterSequence(at: end - 1))
            }
            guard let a = location(range.location, offsetBy: start),
                  let b = location(range.location, offsetBy: end) else { return nil }
            let data = text.attributedSubstring(from: NSRange(location: start, length: end - start))
            let piece = Section(attributedString: displayText(data, first: start == 0, last: end == text.length))
            piece.textContentManager = self
            piece.elementRange = NSTextRange(location: a, end: b)
            if end == text.length { piece.separator = paragraph.paragraphSeparatorRange }
            sections.append(piece)
            start = end
        }
        cache.setObject(sections as NSArray, forKey: paragraph)
        return sections
    }

    // Apply paragraph spacing and first-line indents only at real boundaries.
    // Change the layout copy so typing, copying and saving retain the style.
    private func displayText(_ text: NSAttributedString, first: Bool, last: Bool) -> NSAttributedString {
        guard let style = text.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle,
              let adjusted = style.mutableCopy() as? NSMutableParagraphStyle else { return text }
        if !first {
            adjusted.paragraphSpacingBefore = 0
            adjusted.firstLineHeadIndent = style.headIndent
        }
        if !last { adjusted.paragraphSpacing = 0 }
        let result = NSMutableAttributedString(attributedString: text)
        result.addAttribute(.paragraphStyle, value: adjusted, range: NSRange(location: 0, length: text.length))
        return result
    }

    // A soft wrap still needs a separator range, with length zero.
    private final class Section: NSTextParagraph {
        var separator: NSTextRange?

        override var paragraphContentRange: NSTextRange? {
            guard let range = elementRange else { return nil }
            return NSTextRange(location: range.location, end: separator?.location ?? range.endLocation)
        }

        override var paragraphSeparatorRange: NSTextRange? {
            guard let end = elementRange?.endLocation else { return nil }
            return separator ?? NSTextRange(location: end, end: end)
        }
    }
}

/// Option-arrow navigation must use actual words and paragraphs. Let
/// TextKit keep using its visual line fragments for up/down and hit testing.
nonisolated final class NoteTextLayoutManager: NSTextLayoutManager {
    override func enumerateSubstrings(
        from location: any NSTextLocation,
        options: NSString.EnumerationOptions,
        using block: (String?, NSTextRange, NSTextRange?, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {
        let unit = options.subtracting([.reverse, .substringNotRequired, .localized])
        let content = textContentManager as? NoteTextContentStorage
        let previous = content?.navigatingText ?? false
        content?.navigatingText = unit == .byParagraphs || unit == .byWords || unit == .bySentences
        defer { content?.navigatingText = previous }
        super.enumerateSubstrings(from: location, options: options, using: block)
    }
}
