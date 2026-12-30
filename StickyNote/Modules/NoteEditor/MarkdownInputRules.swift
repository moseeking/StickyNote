import CoreFoundation
import Foundation

/// Line-start shortcuts always replace the entire prefix up to the caret.
nonisolated enum MarkdownTriggerAction: Equatable, Sendable {
    case applyTitle
    case applyHeading
    case insertDash
    case insertOrdered(number: Int)
}

nonisolated enum ListContinuationResult: Equatable, Sendable {
    case none
    case continueWithPrefix(String)
    case exitList
}

nonisolated enum MarkdownInputRules {
    /// Checks whether the text from the start of the current line up to the cursor matches a trigger.
    ///
    /// Triggered only after the user enters a trailing space so IME composition or partial tokens never fire early.
    static func matchLinePrefixTrigger(lineUpToCursor: String) -> MarkdownTriggerAction? {
        switch lineUpToCursor {
        case "# ":
            return .applyTitle
        case "## ":
            return .applyHeading
        case "- ", "* ":
            return .insertDash
        default:
            if let (number, _, remainder) = parseOrderedLine(lineUpToCursor), remainder.isEmpty {
                return .insertOrdered(number: number)
            }
            return nil
        }
    }

    /// Upper bound for ordered list auto-increment so malformed huge numbers never cause integer overflow.
    private static let maxOrderedListNumber = 999_999

    /// Evaluates Return key behaviour on a line (continue lists, or exit when item is empty).
    static func evaluateReturnKey(currentLine: String) -> ListContinuationResult {
        if currentLine.hasPrefix("• ") || currentLine.hasPrefix("– ") {
            let remainder = currentLine.dropFirst(2).trimmingCharacters(in: .whitespaces)
            return remainder.isEmpty ? .exitList : .continueWithPrefix("– ")
        }

        if let (number, _, remainder) = parseOrderedLine(currentLine) {
            if remainder.trimmingCharacters(in: .whitespaces).isEmpty {
                return .exitList
            }
            guard number < maxOrderedListNumber else {
                return .none
            }
            return .continueWithPrefix("\(number + 1). ")
        }

        return .none
    }

    /// Finds all case-, width-, and diacritic-insensitive matches of `query` inside `text` for the `⌘F` find bar.
    static func findMatchRanges(of query: String, in text: String) -> [NSRange] {
        let trimmed = query.trimmingCharacters(in: .newlines)
        guard !trimmed.isEmpty, !text.isEmpty else { return [] }

        // Keep one UTF-16 search buffer and locale across all matches. The
        // text view and the composed-character API use the same coordinates.
        let source = text as NSString
        let buffer = source as CFString
        let needle = trimmed as CFString
        let locale = Locale.current as CFLocale
        let options: CFStringCompareFlags = [.compareCaseInsensitive, .compareDiacriticInsensitive,
                                             .compareWidthInsensitive, .compareNonliteral]
        let length = source.length
        var matches: [NSRange] = []
        var cursor = 0
        var hit = CFRange()
        while cursor < length, CFStringFindWithOptionsAndLocale(
            buffer, needle, CFRange(location: cursor, length: length - cursor), options, locale, &hit
        ) {
            // A normalized match can occasionally extend past the source.
            // Never hand an invalid span to AppKit.
            guard hit.location >= cursor, hit.location < length, hit.length > 0,
                  hit.length <= length - hit.location else { break }
            let range = NSRange(location: hit.location, length: hit.length)
            let cluster = source.rangeOfComposedCharacterSequences(for: range)
            matches.append(cluster)
            cursor = NSMaxRange(cluster)
        }
        return matches
    }

    // MARK: - Helpers

    // Keep the editor, paragraph menu and hanging indents in agreement.
    // Leading zeros and long IDs are ordinary text, even on an empty line.
    static func listMarker(in text: NSString, line: NSRange) -> String? {
        guard line.length > 0 else { return nil }
        var end = line.location
        let limit = min(NSMaxRange(line), end + 12)
        switch text.character(at: end) {
        case 0x2013, 0x2022:
            end += 1
        case 0x30...0x39:
            let prefix = text.substring(with: NSRange(location: end, length: limit - end))
            guard let marker = parseOrderedLine(prefix) else { return nil }
            end += marker.prefixUTF16Length - 1
        default:
            return nil
        }
        guard end < limit, text.character(at: end) == 0x20 else { return nil }
        repeat { end += 1 } while end < limit && text.character(at: end) == 0x20
        return text.substring(with: NSRange(location: line.location, length: end - line.location))
    }

    private static func parseOrderedLine(_ line: String) -> (number: Int, prefixUTF16Length: Int, remainder: Substring)? {
        var index = line.startIndex
        var number = 0
        while index < line.endIndex, let ascii = line[index].asciiValue, (48...57).contains(ascii) {
            if index != line.startIndex && number == 0 { return nil }
            number = number * 10 + Int(ascii - 48)
            guard number <= maxOrderedListNumber else { return nil }
            index = line.index(after: index)
        }
        guard index > line.startIndex, index < line.endIndex, line[index] == "." else { return nil }
        let afterDot = line.index(after: index)
        guard afterDot < line.endIndex, line[afterDot] == " " else { return nil }

        let contentStart = line.index(after: afterDot)
        let prefix = line[line.startIndex..<contentStart]
        return (number, prefix.utf16.count, line[contentStart...])
    }
}
