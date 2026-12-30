import AppKit
import CoreText
import Foundation

/// Central typography and attribute factory translating `ThemeSurfaceTokens` and font size into AppKit text styles.
///
/// Caches immutable `NSParagraphStyle`, `NSFont`, and common attribute dictionaries so decoding or restyling
/// long notes allocates near-zero objects on `@MainActor`.
@MainActor
struct NoteTypography {
    private struct FontCacheKey: Hashable {
        let blockStyle: NoteBlockStyle
        let baseFontSizeTenths: Int
        let isBold: Bool
        let isItalic: Bool
        let isMonospace: Bool
    }

    static let textInset = NSSize(width: 15, height: 12)
    static let linePadding: CGFloat = 5

    static func columnWidth(for size: CGFloat) -> CGFloat {
        40 * size + 2 * (textInset.width + linePadding)
    }

    // TextKit adds extra minimum height above the baseline, but the caret
    // and quote background use the entire line box. Keep the natural font
    // height and put the remaining leading between baselines.
    private static func paragraph(_ block: NoteBlockStyle, size: CGFloat) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byWordWrapping
        style.lineBreakStrategy = .standard
        let em = pointSize(for: block, base: size)
        let font = NSFont.systemFont(ofSize: em, weight: block.isHeading ? .semibold : .regular)
        let lineHeight: CGFloat
        switch block {
        case .title:
            lineHeight = round(em * 1.32)
            style.paragraphSpacing = round(size * 0.40)
        case .heading:
            lineHeight = round(em * 1.38)
            style.paragraphSpacingBefore = round(size * 0.9)
            style.paragraphSpacing = round(size * 0.25)
        case .quote:
            style.firstLineHeadIndent = em
            style.headIndent = em
            style.tailIndent = -round(em * 0.65)
            lineHeight = round(em * 1.60)
            style.paragraphSpacingBefore = round(em * 0.25)
            style.paragraphSpacing = round(em * 0.35)
        case .body:
            lineHeight = round(em * 1.60)
            style.paragraphSpacing = round(size * 0.40)
        }
        style.minimumLineHeight = (font.ascender - font.descender + font.leading).rounded()
        style.lineSpacing = max(0, lineHeight - style.minimumLineHeight)
        return style.copy() as? NSParagraphStyle ?? style
    }

    static func pointSize(for block: NoteBlockStyle, base: CGFloat) -> CGFloat {
        switch block {
        case .title: base + min(6, round(base / 3))
        case .heading: base + min(3, round(base / 7))
        case .body, .quote: base
        }
    }

    private static var fontCache: [FontCacheKey: NSFont] = [:]

    let tokens: ThemeSurfaceTokens
    let baseFontSize: CGFloat
    let primaryTextColor: NSColor
    let secondaryTextColor: NSColor
    let accentColor: NSColor

    let numberFont: NSFont
    private let baseFontSizeTenths: Int
    private typealias Block = (paragraph: NSParagraphStyle, attributes: [NSAttributedString.Key: Any])
    private let title: Block
    private let heading: Block
    private let body: Block
    private let quote: Block

    init(tokens: ThemeSurfaceTokens, baseFontSize: Double) {
        self.tokens = tokens
        let cgSize = CGFloat(baseFontSize)
        self.baseFontSize = cgSize
        numberFont = NSFont.monospacedDigitSystemFont(ofSize: cgSize, weight: .regular)
        let tenths = Int((baseFontSize * 10.0).rounded())
        self.baseFontSizeTenths = tenths
        let primary = tokens.primaryText.nsColor
        primaryTextColor = primary
        secondaryTextColor = tokens.secondaryText.nsColor
        accentColor = tokens.accent.nsColor

        func block(_ style: NoteBlockStyle) -> Block {
            let paragraph = Self.paragraph(style, size: cgSize)
            let font = Self.cachedFont(for: style, baseFontSize: cgSize, tenths: tenths,
                                       isBold: false, isItalic: false, isMonospace: false)
            return (paragraph, [.font: font, .paragraphStyle: paragraph,
                                .foregroundColor: primary, .noteBlockStyle: style.rawValue])
        }
        title = block(.title)
        heading = block(.heading)
        body = block(.body)
        quote = block(.quote)
    }

    private func block(for style: NoteBlockStyle) -> Block {
        switch style {
        case .title: title
        case .heading: heading
        case .body: body
        case .quote: quote
        }
    }

    /// Returns a cached system or monospaced font matching the requested block style and inline traits.
    func font(
        for blockStyle: NoteBlockStyle,
        isBold: Bool = false,
        isItalic: Bool = false,
        isMonospace: Bool = false
    ) -> NSFont {
        Self.cachedFont(
            for: blockStyle,
            baseFontSize: baseFontSize,
            tenths: baseFontSizeTenths,
            isBold: isBold,
            isItalic: isItalic,
            isMonospace: isMonospace
        )
    }

    /// Returns a shared immutable paragraph style for each block style (zero per-line heap allocation).
    func paragraphStyle(for blockStyle: NoteBlockStyle) -> NSParagraphStyle {
        block(for: blockStyle).paragraph
    }

    /// A substitute font can render a glyph without supporting its chosen
    /// emphasis. Keep the original face for typing, toggling and exporting.
    static func sourceFont(in attributes: [NSAttributedString.Key: Any]) -> NSFont? {
        attributes[.noteSourceFont] as? NSFont ?? attributes[.font] as? NSFont
    }

    static func inlineTraits(in attributes: [NSAttributedString.Key: Any]) -> NSFontTraitMask {
        let font = sourceFont(in: attributes)
        var traits = font.map { NSFontManager.shared.traits(of: $0) } ?? []
        if (attributes[.obliqueness] as? NSNumber)?.doubleValue ?? 0 != 0 {
            traits.insert(.italicFontMask)
        }
        return traits.intersection([.boldFontMask, .italicFontMask])
    }

    static func setting(_ trait: NSFontTraitMask, enabled: Bool, on font: NSFont) -> NSFont {
        let manager = NSFontManager.shared
        let current = manager.traits(of: font)
        guard current.contains(trait) != enabled else { return font }
        if !enabled { return manager.convert(font, toNotHaveTrait: trait) }
        let converted = manager.convert(font, toHaveTrait: trait)
        guard !manager.traits(of: converted).contains(trait) else { return converted }
        let requested = current.union(trait)
        let base = NSFont.systemFont(ofSize: font.pointSize, weight: requested.contains(.boldFontMask) ? .bold : .regular)
        return requested.contains(.italicFontMask) ? manager.convert(base, toHaveTrait: .italicFontMask) : base
    }

    // Use the first scalar of each grapheme, not the input language or the
    // fallback face. Keep variation selectors attached to their ideograph.
    static func italicRanges(in text: String, at offset: Int, upright: Bool = false, firstOnly: Bool = false) -> [NSRange] {
        var result: [NSRange] = []
        var cursor = offset, start: Int?, end = offset
        for character in text {
            let scalar = character.unicodeScalars.first!
            let chinese: Bool
            switch scalar.value {
            case 0x2014, 0x2018...0x2019, 0x201C...0x201D, 0x2026,
                 0x2E80...0x2FDF, 0x3000...0x303F, 0x3100...0x312F, 0x31A0...0x31BF,
                 0xFE10...0xFE1F, 0xFE30...0xFE6F, 0xFF01...0xFF0F, 0xFF1A...0xFF20,
                 0xFF3B...0xFF40, 0xFF5B...0xFF65:
                chinese = true
            default:
                chinese = scalar.properties.isIdeographic
            }
            let next = cursor + character.utf16.count
            if chinese != upright {
                if let start { result.append(NSRange(location: start, length: end - start)) }
                start = nil
            } else if upright || !character.isWhitespace {
                if firstOnly { return [NSRange(location: cursor, length: next - cursor)] }
                if start == nil { start = cursor }
                end = next
            }
            cursor = next
        }
        if let start { result.append(NSRange(location: start, length: end - start)) }
        return result
    }

    /// Keep the Notes style as export-only metadata on imported Chinese text.
    /// Local typing and paste never create this attribute.
    static func keepChineseUpright(in storage: NSMutableAttributedString, range: NSRange, imported: Bool = false) {
        guard range.length > 0 else { return }
        storage.enumerateAttributes(in: range, options: .longestEffectiveRangeNotRequired) { attrs, run, _ in
            guard inlineTraits(in: attrs).contains(.italicFontMask), let font = sourceFont(in: attrs) else { return }
            let parts = italicRanges(in: storage.mutableString.substring(with: run), at: run.location, upright: true)
            guard !parts.isEmpty else { return }
            var upright = attrs
            upright[.font] = setting(.italicFontMask, enabled: false, on: font)
            upright[.noteSourceFont] = nil
            upright[.obliqueness] = nil
            if imported { upright[.noteImportedItalic] = true }
            for part in parts { storage.setAttributes(upright, range: part) }
        }
    }

    /// Let AppKit choose faces for full-width punctuation, language variants
    /// and emoji. TextKit 2 ignores obliqueness, so shear only upright outlines.
    /// The transform leaves the baseline and glyph advances unchanged.
    func resolveEmphasis(in storage: NSTextStorage, editedRange: NSRange) {
        guard editedRange.length > 0, NSMaxRange(editedRange) <= storage.length else { return }
        typealias Attributes = [NSAttributedString.Key: Any]
        // Two links can share the same fallback face without sharing a
        // destination. Keep substitutions local to their source style.
        final class Substitutions {
            var runs = TextRunCache<Attributes?>()
        }
        typealias Source = (font: NSFont, traits: NSFontTraitMask, attributes: Attributes, substitutions: Substitutions)
        var requested = TextRunCache<Source?>()
        var slanted: [NSFont: NSFont] = [:]
        let manager = NSFontManager.shared
        requested.enumerate(storage, in: editedRange) { attrs in
            guard attrs[.noteSourceFont] == nil, let font = attrs[.font] as? NSFont else { return nil }
            let traits = manager.traits(of: font).intersection([.boldFontMask, .italicFontMask])
            return traits.isEmpty ? nil : (font, traits, attrs, Substitutions())
        } visit: { original, range in
            guard let original else { return }
            storage.fixFontAttribute(in: range)
            original.substitutions.runs.enumerate(storage, in: range) { attrs in
                guard let face = attrs[.font] as? NSFont else { return nil }
                let missing = original.traits.subtracting(manager.traits(of: face))
                guard !missing.isEmpty else { return nil }

                // Only copy the chosen face. Keeping AppKit's transient fallback
                // metadata would fragment the next change of weight.
                var attributes = original.attributes
                attributes[.font] = face
                attributes[.noteSourceFont] = original.font
                if missing.contains(.italicFontMask), !CTFontGetSymbolicTraits(face).contains(.traitColorGlyphs) {
                    if let cached = slanted[face] {
                        attributes[.font] = cached
                    } else {
                        var transform = CGAffineTransform(a: 1, b: 0, c: 0.16, d: 1, tx: 0, ty: 0)
                        let font = CTFontCreateCopyWithAttributes(face, 0, &transform, nil) as NSFont
                        attributes[.font] = font
                        if slanted.count < 32 { slanted[face] = font }
                    }
                }
                return attributes
            } visit: { attributes, glyphs in
                if let attributes { storage.setAttributes(attributes, range: glyphs) }
            }
        }
    }

    /// A user can type into a marker, merge two lines, or change a digit's
    /// face. Restore only the font we supplied, preserving explicit styling.
    func clearNumberMarker(in attributes: inout [NSAttributedString.Key: Any]) {
        guard attributes.removeValue(forKey: .noteNumberMarker) != nil,
              let current = attributes[.font] as? NSFont else { return }
        if current == numberFont {
            attributes[.font] = font(for: .body)
        } else {
            // NSFontManager preserves tabular digits when toggling bold or italic.
            let traits = NSFontManager.shared.traits(of: current)
            let bold = traits.contains(.boldFontMask)
            let italic = traits.contains(.italicFontMask)
            var generated = numberFont
            if bold { generated = Self.setting(.boldFontMask, enabled: true, on: generated) }
            if italic { generated = Self.setting(.italicFontMask, enabled: true, on: generated) }
            if current == generated { attributes[.font] = font(for: .body, isBold: bold, isItalic: italic) }
        }
    }

    private struct NumberMarker: Hashable {
        let digits: Int
        let length: Int
    }

    /// Indent wrapped text by the actual width of its marker, including the space.
    /// Restrict marker and indentation changes to the affected paragraphs.
    func alignListItems(in storage: NSTextStorage, editedRange: NSRange, reconcileMarkers: Bool) {
        let text = storage.mutableString
        guard text.length > 0, NSMaxRange(editedRange) <= text.length else { return }
        // A newline inserted inside a marker moves its tail into the following
        // paragraph. Include that paragraph even if the edit ends at its start.
        let end = NSMaxRange(editedRange)
        let extended = NSRange(location: editedRange.location, length: editedRange.length + (end < text.length ? 1 : 0))
        // U+2028 separates editor lines without starting an NSString paragraph.
        let affected = text.lineRange(for: extended)
        var cursor = affected.location
        var continuations = ListContinuationCursor()
        // Splitting a numbered row can leave tabular digits in the body.
        var markerRuns = TextRunCache<[NSAttributedString.Key: Any]?>()
        func clearMarkers(_ range: NSRange) {
            markerRuns.enumerate(storage, in: range) { current in
                guard current[.noteNumberMarker] != nil else { return nil }
                var result = current
                clearNumberMarker(in: &result)
                return result
            } visit: { result, run in
                if let result { storage.setAttributes(result, range: run) }
            }
        }
        // Measure recurring markers once. Distinct numbers that measure the
        // same width can also share an immutable hanging indent.
        var styles: [String: NSParagraphStyle] = [:]
        let bodyFont = font(for: .body)
        // Preserve all authored formatting. Numerals are tabular only when
        // the full marker (including punctuation and spacing) is plain text.
        enum Face { case body, marker, custom }
        var faces = TextRunCache<Face>()
        let numberAttributes: [NSAttributedString.Key: Any] = [.font: numberFont, .noteNumberMarker: true]
        func styleNumber(_ marker: NumberMarker, at index: Int) -> Bool {
            var position = index
            var needsFont = false
            while position < index + marker.length {
                var end = 0
                let face = faces.value(in: storage, at: position, end: &end) { attributes in
                    guard attributes[.link] == nil, attributes[.kern] == nil, attributes[.noteMonospace] == nil,
                          attributes[.obliqueness] == nil else { return .custom }
                    let current = attributes[.font] as? NSFont
                    if current == bodyFont { return .body }
                    if current == numberFont, attributes[.noteNumberMarker] != nil { return .marker }
                    return .custom
                }
                if face == .custom { return false }
                if face != .marker { needsFont = true }
                position = end
            }
            if needsFont {
                storage.addAttributes(numberAttributes, range: NSRange(location: index, length: marker.length))
            }
            return true
        }
        var numeric: [NumberMarker: NSParagraphStyle] = [:]
        var byWidth: [CGFloat: NSParagraphStyle] = [:]
        // A long pasted list often shares a single paragraph style.
        var pending: (style: NSParagraphStyle, range: NSRange)?
        func applyPending() {
            if let pending { storage.addAttribute(.paragraphStyle, value: pending.style, range: pending.range) }
        }
        while cursor < NSMaxRange(affected) {
            let line = text.lineRange(for: NSRange(location: cursor, length: 0))
            defer { cursor = NSMaxRange(line) }
            let current = storage.attribute(.paragraphStyle, at: cursor, effectiveRange: nil) as? NSParagraphStyle
            let block = storage.attribute(.noteBlockStyle, at: cursor, effectiveRange: nil) as? String
            guard block == nil || block == NoteBlockStyle.body.rawValue else {
                if reconcileMarkers || storage.attribute(.noteNumberMarker, at: cursor, effectiveRange: nil) != nil {
                    clearMarkers(line)
                }
                continue
            }
            var prefix = storage.paragraphMarker(in: line)
            if prefix != nil, continuations.contains(storage, at: cursor) { prefix = nil }
            var number: NumberMarker?
            var richNumber = false
            if let prefix, let first = prefix.utf8.first, (48...57).contains(first) {
                let key = NumberMarker(digits: prefix.utf8.prefix(while: { $0 != 46 }).count, length: prefix.utf8.count)
                if styleNumber(key, at: cursor) {
                    number = key
                } else {
                    richNumber = true
                }
            }
            if reconcileMarkers || richNumber || cursor >= end {
                let keep = number?.length ?? 0
                clearMarkers(NSRange(location: cursor + keep, length: line.length - keep))
            }
            guard let marker = prefix else {
                if let current, current.headIndent > 0 {
                    storage.addAttribute(.paragraphStyle, value: body.paragraph, range: line)
                }
                continue
            }
            let style: NSParagraphStyle
            if let number, let cached = numeric[number] {
                style = cached
            } else if number == nil, !richNumber, let cached = styles[marker] {
                style = cached
            } else {
                let width: CGFloat
                if richNumber {
                    width = storage.attributedSubstring(from: NSRange(location: cursor, length: marker.utf8.count)).size().width
                } else {
                    width = (marker as NSString).size(withAttributes: [.font: number == nil ? bodyFont : numberFont]).width
                }
                if let cached = byWidth[width] {
                    style = cached
                } else {
                    guard let item = body.paragraph.mutableCopy() as? NSMutableParagraphStyle else { continue }
                    // Give a dot, dash or single digit the same text
                    // column without inserting spaces into the saved note.
                    item.headIndent = max(round(baseFontSize * 1.15), width.rounded(.up))
                    item.firstLineHeadIndent = item.headIndent - width
                    item.paragraphSpacing = round(baseFontSize * 0.18)
                    guard let frozen = item.copy() as? NSParagraphStyle else { continue }
                    style = frozen
                    byWidth[width] = frozen
                }
                if let number { numeric[number] = style }
                else if !richNumber, styles.count < 32 { styles[marker] = style }
            }
            guard current != style else { continue }
            if let old = pending, old.style === style, NSMaxRange(old.range) == cursor {
                pending?.range.length += line.length
            } else {
                applyPending()
                pending = (style, line)
            }
        }
        applyPending()
    }

    /// Default typing attributes for newly entered text in the given block style.
    func attributes(
        for blockStyle: NoteBlockStyle = .body,
        isBold: Bool = false,
        isItalic: Bool = false,
        isUnderline: Bool = false,
        isStrikethrough: Bool = false,
        isMonospace: Bool = false,
        linkURL: URL? = nil
    ) -> [NSAttributedString.Key: Any] {
        // Fast path for the 90%+ plain runs without inline decorations.
        if !isBold && !isItalic && !isUnderline && !isStrikethrough && !isMonospace && linkURL == nil {
            return block(for: blockStyle).attributes
        }

        var attrs: [NSAttributedString.Key: Any] = [
            .font: font(
                for: blockStyle,
                isBold: isBold,
                isItalic: isItalic,
                isMonospace: isMonospace
            ),
            .paragraphStyle: paragraphStyle(for: blockStyle),
            .foregroundColor: primaryTextColor,
            .noteBlockStyle: blockStyle.rawValue,
        ]

        if isMonospace {
            attrs[.noteMonospace] = true
        }

        if isUnderline {
            attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
        }

        if isStrikethrough {
            attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            attrs[.strikethroughColor] = secondaryTextColor
        }

        if let linkURL {
            attrs[.link] = linkURL
            attrs[.foregroundColor] = accentColor
            attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
        }

        return attrs
    }

    /// Restyles an existing `typingAttributes` dictionary for a theme or font-size change while preserving inline traits.
    func restyledTypingAttributes(from existing: [NSAttributedString.Key: Any]) -> [NSAttributedString.Key: Any] {
        let blockRaw = existing[.noteBlockStyle] as? String
        let blockStyle = blockRaw.flatMap(NoteBlockStyle.init(rawValue:)) ?? .body
        let existingFont = existing[.font] as? NSFont
        let traits = Self.inlineTraits(in: existing)
        let isBold = traits.contains(.boldFontMask)
        let isItalic = traits.contains(.italicFontMask)
        let isMonospace = (existing[.noteMonospace] as? Bool) == true || (existingFont?.isFixedPitch == true)
        let isUnderline = Self.hasExplicitUnderline(existing)
        let isStrikethrough = Self.hasExplicitStrike(existing)

        return attributes(
            for: blockStyle,
            isBold: isBold,
            isItalic: isItalic,
            isUnderline: isUnderline,
            isStrikethrough: isStrikethrough,
            isMonospace: isMonospace
        )
    }

    static func hasExplicitUnderline(_ attributes: [NSAttributedString.Key: Any]) -> Bool {
        attributes[.link] == nil && (attributes[.underlineStyle] as? Int ?? 0) != 0
    }

    static func hasExplicitStrike(_ attributes: [NSAttributedString.Key: Any]) -> Bool {
        (attributes[.strikethroughStyle] as? Int ?? 0) != 0
    }

    /// Keep normal edits local. Undo can restore a run copied before the user
    /// changed the paper or zoom, so it only needs the affected paragraphs.
    func restyle(_ attributedString: NSMutableAttributedString, editedRange: NSRange? = nil,
                 as replacement: NoteBlockStyle? = nil) {
        let text = attributedString.mutableString
        guard text.length > 0 else { return }
        let affected = editedRange.map { text.lineRange(for: $0) } ?? NSRange(location: 0, length: text.length)
        let end = NSMaxRange(affected)
        var start = affected.location
        var style = NoteBlockStyle.body
        var styles: [NoteBlockStyle: TextStyleTransform] = [:]
        func restyleThrough(_ end: Int) {
            guard start < end else { return }
            let range = NSRange(location: start, length: end - start)
            styles[style, default: .init()].apply(to: attributedString, in: range) { original in
                // AppKit can keep a second source font for substituted glyphs.
                // Rebuild the font from semantic traits only, or Core Text can
                // still draw CJK text at the old size after a block change.
                var attributes = original.filter { !($0.value is NSFont) }
                attributes[.noteNumberMarker] = nil
                let traits = Self.inlineTraits(in: original)
                let oldStyle = (original[.noteBlockStyle] as? String).flatMap(NoteBlockStyle.init)
                let keepBold = replacement == nil || oldStyle?.isHeading != true
                let mono = (original[.noteMonospace] as? Bool) == true || (original[.font] as? NSFont)?.isFixedPitch == true
                attributes[.font] = font(
                    for: style,
                    isBold: keepBold && traits.contains(.boldFontMask),
                    isItalic: traits.contains(.italicFontMask),
                    isMonospace: mono
                )
                attributes[.paragraphStyle] = paragraphStyle(for: style)
                attributes[.noteBlockStyle] = style.rawValue
                attributes[.foregroundColor] = attributes[.link] == nil ? primaryTextColor : accentColor
                if Self.hasExplicitStrike(attributes) {
                    attributes[.strikethroughColor] = secondaryTextColor
                }
                return attributes
            }
            start = end
        }

        attributedString.beginEditing()
        var cursor = start
        while cursor < end {
            let paragraph = text.lineRange(for: NSRange(location: cursor, length: 0))
            let block = replacement ?? (attributedString.attribute(.noteBlockStyle, at: cursor, effectiveRange: nil)
                as? String).flatMap(NoteBlockStyle.init) ?? .body
            if block != style {
                restyleThrough(cursor)
                style = block
            }
            cursor = NSMaxRange(paragraph)
        }
        restyleThrough(end)
        attributedString.endEditing()
    }

    private static func cachedFont(
        for blockStyle: NoteBlockStyle,
        baseFontSize: CGFloat,
        tenths: Int,
        isBold: Bool,
        isItalic: Bool,
        isMonospace: Bool
    ) -> NSFont {
        let effectiveBold = blockStyle.isHeading || isBold
        let key = FontCacheKey(
            blockStyle: blockStyle,
            baseFontSizeTenths: tenths,
            isBold: effectiveBold,
            isItalic: isItalic,
            isMonospace: isMonospace
        )
        if let existing = fontCache[key] {
            return existing
        }

        let pointSize = Self.pointSize(for: blockStyle, base: baseFontSize)
        let weight: NSFont.Weight = switch blockStyle {
        case .title, .heading: .semibold
        case .body, .quote: isBold ? .bold : .regular
        }

        let baseFont: NSFont = if isMonospace {
            NSFont.monospacedSystemFont(ofSize: max(10.5, (pointSize * 0.92 * 2).rounded() / 2), weight: weight)
        } else {
            NSFont.systemFont(ofSize: pointSize, weight: weight)
        }

        let resolved = isItalic
            ? NSFontManager.shared.convert(baseFont, toHaveTrait: .italicFontMask)
            : baseFont
        if fontCache.count > 128 {
            fontCache.removeAll(keepingCapacity: true)
        }
        fontCache[key] = resolved
        return resolved
    }
}

/// Cocoa shares attribute dictionaries across runs. Keep the exact source
/// object alive for identity lookup during this pass only. Never retain a
/// note or grow the cache proportionally to the number of links or colors.
@MainActor
struct TextRunCache<Value> {
    private var entries: [ObjectIdentifier: (source: CFDictionary, value: Value)] = [:]

    mutating func enumerate(_ text: NSAttributedString, in range: NSRange,
                            resolve: ([NSAttributedString.Key: Any]) -> Value,
                            visit: (Value, NSRange) -> Void) {
        var start = range.location
        let limit = NSMaxRange(range)
        while start < limit {
            var end = 0
            let result = value(in: text, at: start, end: &end, resolve: resolve)
            end = min(end, limit)
            visit(result, NSRange(location: start, length: end - start))
            start = end
        }
    }

    mutating func value(in text: NSAttributedString, at offset: Int, end: inout Int,
                        resolve: ([NSAttributedString.Key: Any]) -> Value) -> Value {
        var range = CFRange()
        guard let source = CFAttributedStringGetAttributes(text, offset, &range) else {
            var fallback = NSRange()
            let attributes = text.attributes(at: offset, effectiveRange: &fallback)
            end = NSMaxRange(fallback)
            return resolve(attributes)
        }
        end = range.location + range.length
        let key = ObjectIdentifier(source)
        if let entry = entries[key] { return entry.value }
        let result = resolve(text.attributes(at: offset, effectiveRange: nil))
        if entries.count < 32, !(source as NSDictionary is NSMutableDictionary) {
            entries[key] = (source, result)
        }
        return result
    }
}

/// Font fallback can split one style into thousands of alternating runs.
/// Compare full styles once per new input, then write adjacent matches together.
@MainActor
struct TextStyleTransform {
    typealias Attributes = [NSAttributedString.Key: Any]
    private struct Style {
        let attributes: Attributes
        let comparison: NSDictionary
    }
    private var styles = TextRunCache<Style>()

    mutating func apply(to text: NSMutableAttributedString, in range: NSRange, transform: (Attributes) -> Attributes) {
        var previous: Style?
        var start = range.location
        func commit(until end: Int) {
            if let previous, end > start {
                text.setAttributes(previous.attributes, range: NSRange(location: start, length: end - start))
            }
            start = end
        }
        styles.enumerate(text, in: range) { input in
            let output = transform(input)
            let comparison = output as NSDictionary
            if let previous, previous.comparison == comparison { return previous }
            return Style(attributes: output, comparison: comparison)
        } visit: { style, run in
            if previous?.comparison !== style.comparison {
                commit(until: run.location)
                previous = style
            }
        }
        commit(until: NSMaxRange(range))
    }
}
