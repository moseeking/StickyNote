import AppKit
import Foundation

/// A link supplies its own underline. With only links selected there is no
/// user-editable underline, but bold and italic still apply.
struct NoteInlineStyle: Equatable {
    var traits: NSFontTraitMask = []
    var canItalicize = true
    var underline: Bool? = false
    var strikethrough = false
}

enum NoteDecoration {
    case underline, strikethrough

    func active(in attributes: [NSAttributedString.Key: Any]) -> Bool? {
        switch self {
        case .underline: attributes[.link] == nil ? NoteTypography.hasExplicitUnderline(attributes) : nil
        case .strikethrough: NoteTypography.hasExplicitStrike(attributes)
        }
    }

    func apply(_ enabled: Bool, to attributes: inout [NSAttributedString.Key: Any], strikeColor: NSColor) {
        let value = enabled ? NSUnderlineStyle.single.rawValue : nil
        switch self {
        case .underline:
            guard attributes[.link] == nil else { return }
            attributes[.underlineStyle] = value
            attributes[.underlineColor] = nil
        case .strikethrough:
            attributes[.strikethroughStyle] = value
            attributes[.strikethroughColor] = enabled ? strikeColor : nil
        }
    }
}

/// Undo-safe rich text formatting commands shared by keyboard shortcuts and editor interactions.
@MainActor
enum FormattingCommands {
    static func inlineTraits(in textView: NSTextView) -> NSFontTraitMask {
        inlineStyle(in: textView).traits
    }

    /// Match the first editable run for each tool, or the next character at the caret.
    static func inlineStyle(in textView: NSTextView) -> NoteInlineStyle {
        let range = textView.selectedRange()
        let attributes: [NSAttributedString.Key: Any]
        var underline: Bool?
        if range.length > 0, let storage = textView.textStorage, range.location < storage.length {
            let start = inlineRanges(in: storage, selection: range, firstOnly: true).first?.location
            attributes = storage.attributes(at: start ?? range.location, effectiveRange: nil)
            if start != nil {
                underline = NoteDecoration.underline.active(in: attributes)
                if underline == nil, let first = underlineRanges(in: storage, selection: range).first {
                    underline = NoteTypography.hasExplicitUnderline(storage.attributes(at: first.location, effectiveRange: nil))
                }
            }
        } else {
            attributes = textView.typingAttributes
            underline = NoteDecoration.underline.active(in: attributes)
        }
        var style = NoteInlineStyle(traits: NoteTypography.inlineTraits(in: attributes), underline: underline,
                                    strikethrough: NoteTypography.hasExplicitStrike(attributes))
        if range.length > 0, let storage = textView.textStorage {
            style.traits.remove(.italicFontMask)
            if let first = italicRanges(in: storage, selection: range, firstOnly: true).first {
                let run = storage.attributes(at: first.location, effectiveRange: nil)
                if NoteTypography.inlineTraits(in: run).contains(.italicFontMask) { style.traits.insert(.italicFontMask) }
            } else {
                style.canItalicize = false
            }
        }
        return style
    }

    /// Toggles bold font trait on the current selection or typing attributes (`⌘B`).
    static func toggleBold(in textView: NSTextView, typography: NoteTypography) {
        toggleFontTrait(.boldFontMask, in: textView, typography: typography)
    }

    /// Toggles italic font trait on the current selection or typing attributes (`⌘I`).
    static func toggleItalic(in textView: NSTextView, typography: NoteTypography) {
        toggleFontTrait(.italicFontMask, in: textView, typography: typography)
    }

    static func toggleUnderline(in textView: NSTextView) {
        toggleDecoration(.underline, in: textView)
    }

    static func toggleStrikethrough(in textView: NSTextView, typography: NoteTypography) {
        toggleDecoration(.strikethrough, in: textView, strikeColor: typography.secondaryTextColor)
    }

    private static func toggleDecoration(_ decoration: NoteDecoration, in textView: NSTextView,
                                         strikeColor: NSColor = .secondaryLabelColor) {
        guard textView.isEditable, !textView.hasMarkedText(), let storage = textView.textStorage else { return }
        let selection = textView.selectedRange()
        guard selection.location != NSNotFound, NSMaxRange(selection) <= storage.length else { return }
        if selection.length == 0 {
            var attributes = textView.typingAttributes
            guard let active = decoration.active(in: attributes) else { return }
            (textView as? RichNoteNSTextView)?.typingStyle.decorations[decoration] = !active
            decoration.apply(!active, to: &attributes, strikeColor: strikeColor)
            textView.typingAttributes = attributes
            return
        }

        let ranges = decoration == .underline ? underlineRanges(in: storage, selection: selection)
                                              : inlineRanges(in: storage, selection: selection)
        guard let first = ranges.first,
              let active = decoration.active(in: storage.attributes(at: first.location, effectiveRange: nil)),
              textView.shouldChangeText(in: selection, replacementString: nil) else { return }
        storage.beginEditing()
        var transform = TextStyleTransform()
        for part in ranges {
            transform.apply(to: storage, in: part) { original in
                var attributes = original
                decoration.apply(!active, to: &attributes, strikeColor: strikeColor)
                return attributes
            }
        }
        storage.endEditing()
        textView.didChangeText()
    }

    private static func underlineRanges(in storage: NSTextStorage, selection: NSRange) -> [NSRange] {
        var ranges: [NSRange] = []
        for part in inlineRanges(in: storage, selection: selection) {
            storage.enumerateAttribute(.link, in: part) { link, run, _ in
                if link == nil { ranges.append(run) }
            }
        }
        return ranges
    }

    /// List paragraphs have a fixed body style in the Apple Notes HTML representation.
    static func selectableBlockStyle(in textView: NSTextView) -> NoteBlockStyle? {
        guard textView.isEditable, let storage = textView.textStorage else { return nil }
        let location = textView.selectedRange().location
        guard location <= storage.length else { return nil }
        let text = storage.string as NSString
        let line = text.lineRange(for: NSRange(location: location, length: 0))
        let content = trimmedLineEndingRange(line, in: text)
        let raw = content.length > 0
            ? storage.attribute(.noteBlockStyle, at: content.location, effectiveRange: nil) as? String
            : textView.typingAttributes[.noteBlockStyle] as? String
        let style = raw.flatMap(NoteBlockStyle.init(rawValue:)) ?? .body
        if style == .body, storage.paragraphMarker(in: content) != nil,
           !storage.isListContinuation(at: content.location) { return nil }
        return style
    }

    static func setBlockStyle(_ style: NoteBlockStyle, in textView: NSTextView, typography: NoteTypography) {
        guard let current = selectableBlockStyle(in: textView), current != style else { return }
        applyBlockStyle(style, toLineAt: textView.selectedRange().location, in: textView, typography: typography)
    }

    /// Applies a paragraph-level block style (`.title`, `.heading`, `.body`) to the line at `location`,
    /// preserving inline italic and monospace traits (and explicit body bold without carrying heading weight).
    static func applyBlockStyle(
        _ blockStyle: NoteBlockStyle,
        toLineAt location: Int,
        in textView: NSTextView,
        typography: NoteTypography
    ) {
        guard blockStyle != .quote, textView.isEditable, let storage = textView.textStorage else { return }
        let nsString = storage.string as NSString
        let clamped = min(max(location, 0), nsString.length)
        let lineRange = nsString.lineRange(for: NSRange(location: clamped, length: 0))

        if lineRange.length > 0 {
            guard textView.shouldChangeText(in: lineRange, replacementString: nil) else { return }
            typography.restyle(storage, editedRange: lineRange, as: blockStyle)
            textView.didChangeText()
        }

        textView.typingAttributes = typography.attributes(for: blockStyle)
    }

    // MARK: - Private Helpers

    // Style the item contents, not generated labels. A separate action on
    // part of a number is still an explicit formatting edit to authored text.
    private static func inlineRanges(in storage: NSTextStorage, selection: NSRange, firstOnly: Bool = false) -> [NSRange] {
        let text = storage.mutableString
        let end = min(NSMaxRange(selection), text.length)
        var start = selection.location
        var row = start
        var parts: [NSRange] = []
        while row < end {
            let line = text.lineRange(for: NSRange(location: row, length: 0))
            let marker = AppleNotesHTMLCodec.listMarkerLength(in: storage, line: line)
            let body = line.location + marker
            if marker > 0, start < body, body <= end {
                if start < line.location { parts.append(NSRange(location: start, length: line.location - start)) }
                start = body
            }
            row = NSMaxRange(line)
            if firstOnly && (!parts.isEmpty || start < row) { break }
        }
        if start < end { parts.append(NSRange(location: start, length: end - start)) }
        return parts
    }

    private static func italicRanges(in storage: NSTextStorage, selection: NSRange, firstOnly: Bool = false) -> [NSRange] {
        var result: [NSRange] = []
        for part in inlineRanges(in: storage, selection: selection) {
            let text = storage.mutableString.substring(with: part)
            result += NoteTypography.italicRanges(in: text, at: part.location, firstOnly: firstOnly)
            if firstOnly && !result.isEmpty { break }
        }
        return result
    }

    private static func toggleFontTrait(
        _ trait: NSFontTraitMask,
        in textView: NSTextView,
        typography: NoteTypography
    ) {
        guard textView.isEditable, !textView.hasMarkedText(), let storage = textView.textStorage else { return }
        let range = textView.selectedRange()
        guard range.location != NSNotFound, NSMaxRange(range) <= storage.length else { return }

        if range.length == 0 {
            let enabled = !inlineTraits(in: textView).contains(trait)
            var attrs = textView.typingAttributes
            let currentFont = NoteTypography.sourceFont(in: attrs) ?? typography.font(for: .body)
            attrs[.noteSourceFont] = nil
            (textView as? RichNoteNSTextView)?.typingStyle.set(trait, enabled: enabled)
            attrs[.font] = NoteTypography.setting(trait, enabled: enabled, on: currentFont)
            textView.typingAttributes = attrs
            return
        }

        let ranges = trait == .italicFontMask ? italicRanges(in: storage, selection: range)
                                               : inlineRanges(in: storage, selection: range)
        guard let first = ranges.first else { return }
        let enabled = !NoteTypography.inlineTraits(in: storage.attributes(at: first.location, effectiveRange: nil)).contains(trait)
        guard textView.shouldChangeText(in: range, replacementString: nil) else { return }
        storage.beginEditing()
        var transform = TextStyleTransform()
        for part in ranges {
            transform.apply(to: storage, in: part) { original in
                var attrs = original
                let font = NoteTypography.sourceFont(in: original) ?? typography.font(for: .body)
                attrs[.font] = NoteTypography.setting(trait, enabled: enabled, on: font)
                attrs[.noteSourceFont] = nil
                if trait == .italicFontMask && !enabled { attrs[.obliqueness] = nil }
                return attrs
            }
        }
        storage.endEditing()
        textView.didChangeText()
    }

    static func trimmedLineEndingRange(_ lineRange: NSRange, in nsString: NSString) -> NSRange {
        var length = lineRange.length
        while length > 0 {
            let char = nsString.character(at: lineRange.location + length - 1)
            if char == 0x0A || char == 0x0D || char == 0x2028 || char == 0x2029 {
                length -= 1
            } else {
                break
            }
        }
        return NSRange(location: lineRange.location, length: length)
    }
}
