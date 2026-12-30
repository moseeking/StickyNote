import Foundation

/// Inspects Apple Notes content for elements that cannot be safely round-tripped via HTML `body`.
///
/// Scans UTF-8 tags without interpreting marker text in comments or the note body.
nonisolated struct ContentSafetyInspector: Sendable {
    private static let complexTagOrder: [String] = [
        "table",
        "img",
        "object",
        "iframe",
        "svg",
        "canvas",
        "audio",
        "video",
        "embed",
        "attachment",
        "input",
    ]

    private static let protectedTagSet = Set(complexTagOrder + ["sup", "sub", "blockquote"])

    static let allowedLinkSchemes: Set<String> = [
        "http",
        "https",
        "mailto",
        "tel",
        "notes",
        "applenotes",
    ]

    /// Evaluates whether `content` may be edited directly or must open in read-only protection mode.
    func inspect(_ content: NoteContent, purpose: Purpose = .editing) -> NoteProtectionStatus {
        if content.isLocked {
            return .readOnly(.passwordProtected)
        }

        if content.attachmentCount > 0 {
            return .readOnly(.hasAttachments(count: content.attachmentCount))
        }

        return inspectHTML(content.htmlBody, purpose: purpose)
    }

    /// Limit editable links to schemes the editor can round-trip safely.
    static func isSafeLinkURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return allowedLinkSchemes.contains(scheme)
    }

    enum Purpose { case editing, review, historyNumbering }

    // The text editor has a deliberately small output vocabulary. Treat new
    // structures and presentation as unsafe by default. Only the exact
    // system styles recognized by the codec are safe to round-trip.
    static let textTags: Set<String> = [
        "html", "head", "meta", "title", "body", "div", "p", "br", "span", "h1", "h2",
        "b", "strong", "i", "em", "u", "s", "strike", "del", "code", "tt", "a", "ul", "ol", "li"
    ]
    private static let appearanceTags: Set<String> = [
        "font", "mark", "small", "big", "center", "h3", "h4", "h5", "h6", "pre", "ins", "style"
    ]

    // Only complete, single-attribute font tags skip the general attribute parser.
    static let fallbackFaces = [".PingFangUITextSC-Regular", ".AppleColorEmojiUI"]
    private static let fallbackTags = Set(fallbackFaces.flatMap { face in
        [ArraySlice("font face=\"\(face)\"".utf8), ArraySlice("font face='\(face)'".utf8)]
    })

    private static let fallbackTagLengths = Set(fallbackTags.map(\.count))

    // Validate combinations as well as individual tags. The writer can only
    // strip a single plain p/div wrapping an entire list item. Heading weight
    // and link underlining are intrinsic to the editor's paragraph/link style.
    private struct Structure {
        var elements: [String] = []
        var inHeading = false
        var inLink = false
        var inDashList = false
        var listEndsInNumber = false
        var invalid = false
        var listItemStart: Int?
        var itemWrapper: String?

        mutating func text(_ bytes: ArraySlice<UInt8>) {
            guard !bytes.isEmpty, elements.last == "ul" || elements.last == "ol" || listEndsInNumber,
                  !bytes.allSatisfy(ContentSafetyInspector.isASCIIWhitespace) else { return }
            if elements.last == "ul" || elements.last == "ol" { invalid = true }
            listEndsInNumber = false
        }

        mutating func open(_ name: String, tag: ArraySlice<UInt8>, before: Int, after: Int) {
            if (elements.last == "ol" || elements.last == "ul") && name != "li" { invalid = true }
            switch name {
            case "ol", "ul":
                if inHeading || name == "ol" && listEndsInNumber { invalid = true }
                listEndsInNumber = false
                inDashList = name == "ul" && tag.count > 2 && AppleNotesHTMLCodec.isDashList(String(decoding: tag, as: UTF8.self))
            case "li":
                if elements.last != "ol" && elements.last != "ul" { invalid = true }
                listItemStart = after
            case "h1", "h2":
                if inHeading || listItemStart != nil { invalid = true }
                inHeading = true
            case "p", "div":
                if let start = listItemStart {
                    if start != before || elements.last != "li" || tag.count != name.utf8.count { invalid = true }
                    itemWrapper = name
                }
            case "a":
                if inLink { invalid = true }
                inLink = true
            case "br": listEndsInNumber = false; return
            case "meta": return
            default: break
            }
            elements.append(name)
        }

        mutating func close(_ name: String, following: ArraySlice<UInt8>) {
            if elements.popLast() != name { invalid = true }
            switch name {
            case "h1", "h2": inHeading = false
            case "a": inLink = false
            case "ol": listEndsInNumber = true
            case "ul": inDashList = false
            case "li": listItemStart = nil
            case "p", "div":
                if itemWrapper == name {
                    if !following.starts(with: "</li>".utf8) { invalid = true }
                    itemWrapper = nil
                }
            default: break
            }
        }
    }

    private static func styleProtection(_ name: String, tag: String, structure: Structure) -> NoteProtectionReason? {
        // Keep scanning after unrelated attributes, e.g. a font face
        // preceding color or a class preceding an inline style.
        var reason: NoteProtectionReason?
        var seen = Set<String>()
        let color = AppleNotesHTMLCodec.firstAttribute(in: tag) { key, raw -> NoteProtectionReason? in
            if !seen.insert(key).inserted || raw == nil && key != "/" { reason = .unsupportedFormatting }
            switch key {
            case "title": return nil
            case "/" where name == "meta" || name == "br": return nil
            case "charset" where name == "meta" && raw?.lowercased() == "utf-8": return nil
            case "href" where name == "a":
                if (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { reason = .unsupportedLinks }
            case "start" where name == "ol":
                if AppleNotesHTMLCodec.unescapeHTML(raw ?? "") != "1" { reason = .explicitNumbering }
            case "value" where name == "li": reason = .explicitNumbering
            case "type" where name == "ol" || name == "ul" || name == "li":
                if structure.inDashList { reason = .unsupportedFormatting }
            case "color", "text": return .textColor
            case "bgcolor", "background": reason = .highlight
            case "class":
                let classes = AppleNotesHTMLCodec.unescapeHTML(raw ?? "").lowercased()
                if classes.split(whereSeparator: \.isWhitespace).contains(where: {
                    name != "ul" || $0 != "apple-dash-list"
                }) { reason = reason ?? .unsupportedFormatting }
            case "style":
                let css = AppleNotesHTMLCodec.unescapeHTML(raw ?? "").lowercased()
                if let style = styleProtection(name, css: css, structure: structure) {
                    if style == .textColor { return style }
                    if reason != .highlight { reason = style }
                }
            default: reason = reason ?? .unsupportedFormatting
            }
            return nil
        }
        if name == "a", !seen.contains("href") { reason = .unsupportedLinks }
        return color ?? reason
    }

    private static func styleProtection(_ name: String, css: String, structure: Structure) -> NoteProtectionReason? {
        var reason: NoteProtectionReason?
        for rule in AppleNotesHTMLCodec.styleDeclarations(css) {
            let parts = rule.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else {
                if !rule.allSatisfy(\.isWhitespace) { reason = reason ?? .unsupportedFormatting }
                continue
            }
            let key = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let fields = parts[1].split(separator: "!", maxSplits: 1, omittingEmptySubsequences: false)
            if fields.count == 2, fields[1].trimmingCharacters(in: .whitespacesAndNewlines) != "important" {
                reason = .unsupportedFormatting
            }
            let value = fields[0].trimmingCharacters(in: .whitespacesAndNewlines)
            switch key {
            case "color", "-webkit-text-fill-color", "-webkit-text-stroke-color", "text-decoration-color": return .textColor
            case "background", "background-color": reason = .highlight
            case "font-weight" where value == "bold" || value == "700": continue
            case "font-weight" where !structure.inHeading && (value == "normal" || value == "400"): continue
            case "font-style" where ["normal", "italic"].contains(value): continue
            case "text-decoration", "text-decoration-line":
                let lines = value.split(whereSeparator: \.isWhitespace)
                if value == "none" && !structure.inLink { continue }
                if !lines.isEmpty, lines.count == Set(lines).count,
                   lines.allSatisfy({ $0 == "underline" || $0 == "line-through" }) { continue }
                reason = reason ?? .unsupportedFormatting
            case "list-style", "list-style-type":
                if !structure.inDashList, ["ul", "ol", "li"].contains(name), ["disc", "decimal"].contains(value) { continue }
                reason = reason ?? .unsupportedFormatting
            case "white-space" where ["normal", "pre-wrap"].contains(value): continue
            default: reason = reason ?? .unsupportedFormatting
            }
        }
        return reason
    }

    func inspectHTML(_ html: String, purpose: Purpose = .editing) -> NoteProtectionStatus {
        guard !html.isEmpty else { return .editable }

        let html = purpose != .historyNumbering ? AppleNotesHTMLCodec.restoringSystemHeadings(in: html) : html
        var detectedTagSet: Set<String> = []
        var hasChecklistMarker = false
        var hasUnsupportedLink = false
        var hasScriptPosition = false
        var hasHorizontalRule = false
        var customNumbering = false
        var unorderedLists: [Bool] = []
        var nestedList = false
        var hasUnorderedList = false
        var hasQuote = false
        var structure = Structure()
        let editing = purpose != .historyNumbering
        var styleReason: NoteProtectionReason?

        let utf8 = Array(html.utf8)
        let count = utf8.count
        var i = 0

        while i < count {
            let preceding = i
            // Fast-forward to next '<' (0x3C)
            while i < count && utf8[i] != 0x3C {
                i += 1
            }
            if editing { structure.text(utf8[preceding..<i]) }
            guard i < count else { break }
            let opening = i

            // Skip HTML comments (`<!-- ... -->`) even when they contain `>`
            if i + 3 < count,
               utf8[i + 1] == 0x21, // !
               utf8[i + 2] == 0x2D, // -
               utf8[i + 3] == 0x2D  // -
            {
                var j = i + 4
                var foundEnd = false
                while j + 2 < count {
                    if utf8[j] == 0x2D && utf8[j + 1] == 0x2D && utf8[j + 2] == 0x3E {
                        i = j + 3
                        foundEnd = true
                        break
                    }
                    j += 1
                }
                if foundEnd { continue }
                if editing { structure.invalid = true }
                break
            }

            // Locate closing '>' respecting single and double quotes
            var close = i + 1
            var quote: UInt8 = 0
            var expectsValue = false
            while close < count {
                let b = utf8[close]
                if quote != 0 {
                    if b == quote { quote = 0 }
                } else if expectsValue && (b == 0x22 || b == 0x27) {
                    quote = b
                    expectsValue = false
                } else if b == 0x3E || b == 0x3C {
                    break
                } else if !Self.isASCIIWhitespace(b) {
                    // Apostrophes in raw text aren't HTML attribute delimiters.
                    expectsValue = b == 0x3D
                }
                close += 1
            }
            let startsTag = (i + 1 < count) && ((97...122).contains(Self.asciiLower(utf8[i + 1])) || utf8[i + 1] == 0x2F)
            guard close < count else {
                if editing && startsTag { structure.invalid = true }
                break
            }
            // A literal comparison such as "2 < 3" must not hide the next table or image.
            if utf8[close] == 0x3C {
                if editing && startsTag { structure.invalid = true }
                i = close
                continue
            }

            // Skip leading whitespace inside `< ... >`
            var start = i + 1
            while start < close && Self.isASCIIWhitespace(utf8[start]) {
                start += 1
            }
            i = close + 1
            guard start < close else { continue }

            let first = utf8[start]
            // The editor displays every list item, but serializes one level
            // only. Preserve the original structure by keeping nested lists
            // readable without allowing an edit to flatten them.
            let list = first == 0x2F ? start + 1 : start
            if list + 2 <= close, asciiListName(utf8, at: list, end: close) {
                if first == 0x2F {
                    _ = unorderedLists.popLast()
                } else if utf8[close - 1] != 0x2F {
                    if !unorderedLists.isEmpty { nestedList = true }
                    let unordered = Self.asciiLower(utf8[list]) == 0x75 // <ul>
                    unorderedLists.append(unordered)
                    if unordered, purpose == .review, !hasUnorderedList {
                        let tag = String(decoding: utf8[list..<close], as: UTF8.self)
                        hasUnorderedList = !AppleNotesHTMLCodec.isDashList(tag)
                    }
                }
            }
            if editing && first == 0x2F {
                let end = utf8[(start + 1)..<close]
                let closing = end.elementsEqual("div".utf8) ? "div" :
                    String(decoding: end, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                structure.close(closing, following: utf8[i...])
            }
            // Ignore closing tags `</...>`, declarations `<!...>`, and processing instructions `<?...>`
            if first == 0x2F || first == 0x21 || first == 0x3F {
                continue
            }

            var nameEnd = start
            while nameEnd < close && !Self.isASCIIWhitespace(utf8[nameEnd]) && utf8[nameEnd] != 0x2F {
                nameEnd += 1
            }

            let nameLen = nameEnd - start
            if editing, nameLen > 0, (97...122).contains(Self.asciiLower(first)) {
                let tagBytes = utf8[start..<close]
                let isDivision = tagBytes.elementsEqual("div".utf8)
                let name = isDivision ? "div" : String(decoding: utf8[start..<nameEnd], as: UTF8.self).lowercased()
                structure.open(name, tag: tagBytes, before: opening, after: i)
                if isDivision { continue }
                if name == "a" && nameEnd == close { hasUnsupportedLink = true }
                if nameEnd < close, utf8[nameEnd] == 0x2F, name != "br" && name != "meta" {
                    structure.invalid = true
                }
                if name == "font", Self.fallbackTagLengths.contains(close - start),
                   Self.fallbackTags.contains(utf8[start..<close]) { continue }
                // A slash before the first attribute is not part of the tag name.
                // Never skip that attribute when checking for a font-only fallback.
                let fontTag = name == "font" && nameEnd < close && Self.isASCIIWhitespace(utf8[nameEnd])
                let face = fontTag ? AppleNotesHTMLCodec.soleExportAttribute(
                    "face", in: String(decoding: utf8[start..<close], as: UTF8.self)
                ) : nil
                if name != "font" || !Self.fallbackFaces.contains(face ?? "") {
                    if name == "mark", styleReason != .textColor { styleReason = .highlight }
                    if Self.appearanceTags.contains(name) {
                        styleReason = styleReason ?? .unsupportedFormatting
                    } else if !Self.textTags.contains(name) {
                        structure.invalid = true
                    }
                    if nameEnd < close, styleReason != .textColor {
                        // WebKit accepts a slash as the separator before the first attribute.
                        let attrs = utf8[nameEnd..<close]
                        let tag = name + (attrs.first == 0x2F ? " " + String(decoding: attrs.dropFirst(), as: UTF8.self)
                                                              : String(decoding: attrs, as: UTF8.self))
                        if let reason = Self.styleProtection(name, tag: tag, structure: structure),
                           styleReason != .highlight || reason == .textColor {
                            styleReason = reason
                        }
                    }
                }
            }
            if !customNumbering, nameLen == 2, nameEnd < close {
                let name = String(decoding: utf8[start..<nameEnd], as: UTF8.self).lowercased()
                if name == "ol" || name == "li" || name == "ul" {
                    let body = String(decoding: utf8[start..<close], as: UTF8.self)
                    let unordered = name == "ul" || (name == "li" && unorderedLists.last == true)
                    customNumbering = AppleNotesHTMLCodec.hasCustomNumbering(name, in: body, unordered: unordered)
                }
            }
            if nameLen == 2, Self.asciiLower(utf8[start]) == 0x68, Self.asciiLower(utf8[start + 1]) == 0x72 {
                hasHorizontalRule = true
            }
            // A flattened exponent or index changes the meaning of a formula.
            // These text-only notes still qualify for exact HTML backups.
            if (3...10).contains(nameLen),
               let matched = Self.matchProtectedTagName(utf8: utf8, start: start, end: nameEnd) {
                if matched == "blockquote" {
                    hasQuote = purpose != .historyNumbering
                } else if matched == "sup" || matched == "sub" {
                    hasScriptPosition = true
                } else {
                    detectedTagSet.insert(matched)
                }
            }

            // Protect notes containing non-whitelisted hyperlinks (e.g. obsidian://, file://)
            // so editing never silently strips their `<a href>` markup on re-encode.
            if !hasUnsupportedLink, nameLen == 1, Self.asciiLower(utf8[start]) == 0x61, nameEnd < close {
                let tagBody = String(decoding: utf8[start..<close], as: UTF8.self)
                if let rawHref = AppleNotesHTMLCodec.extractAttribute("href", fromTagBody: tagBody) {
                    let trimmedHref = AppleNotesHTMLCodec.unescapeHTML(rawHref)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmedHref.isEmpty {
                        hasUnsupportedLink = URL(string: trimmedHref).map(Self.isSafeLinkURL) != true
                    }
                }
            }

            if !hasChecklistMarker, nameEnd < close {
                let attrs = utf8[nameEnd..<close]
                let marked = attrs.contains(0x2D) || attrs.contains(0x26)
                // "role" and "input type=checkbox" need no hyphen or entity.
                if marked || nameLen == 5 || attrs.contains(0x72) || attrs.contains(0x52) {
                    let tag = String(decoding: utf8[start..<close], as: UTF8.self)
                    if purpose == .historyNumbering {
                        // Through schema 7, only these exact markers took precedence
                        // over unusual numbering in an HTML-only history key.
                        let classes = AppleNotesHTMLCodec.extractAttribute("class", fromTagBody: tag) ?? ""
                        hasChecklistMarker = AppleNotesHTMLCodec.extractAttribute("data-checked", fromTagBody: tag) != nil
                            || classes.lowercased().split(whereSeparator: \.isWhitespace).contains("apple-todo-list")
                    } else if marked || nameLen == 5 || tag.range(of: "role", options: .caseInsensitive) != nil {
                        hasChecklistMarker = Self.checklistMark(in: tag) != nil
                    }
                    if marked && !hasScriptPosition { hasScriptPosition = AppleNotesHTMLCodec.hasScriptPosition(in: tag) }
                }
            }
        }

        guard !detectedTagSet.isEmpty || hasChecklistMarker else {
            if customNumbering { return .readOnly(.customListNumbering) }
            if hasHorizontalRule { return .readOnly(.horizontalRule) }
            if hasScriptPosition { return .readOnly(.superscriptOrSubscript) }
            if hasUnsupportedLink {
                return .readOnly(.unsupportedLinks)
            }
            if nestedList { return .readOnly(.nestedList) }
            if hasQuote { return .readOnly(.blockQuote) }
            if let styleReason { return .readOnly(styleReason) }
            if structure.invalid || !structure.elements.isEmpty { return .readOnly(.unsupportedStructure) }
            if hasUnorderedList { return .readOnly(.unverifiedList) }
            return .editable
        }

        var found = Self.complexTagOrder.filter { detectedTagSet.contains($0) }
        if hasChecklistMarker {
            found.append("checklist")
        }
        return .readOnly(.complexHTML(tags: found))
    }

    private func asciiListName(_ bytes: [UInt8], at start: Int, end: Int) -> Bool {
        let first = Self.asciiLower(bytes[start])
        return (first == 0x6F || first == 0x75) && Self.asciiLower(bytes[start + 1]) == 0x6C
            && (start + 2 == end || Self.isASCIIWhitespace(bytes[start + 2]) || bytes[start + 2] == 0x2F)
    }

    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x0C
    }

    private static func asciiLower(_ byte: UInt8) -> UInt8 {
        (byte >= 0x41 && byte <= 0x5A) ? (byte + 32) : byte
    }

    private static func matchProtectedTagName(utf8: [UInt8], start: Int, end: Int) -> String? {
        var lowered = [UInt8]()
        lowered.reserveCapacity(end - start)
        for idx in start..<end {
            lowered.append(asciiLower(utf8[idx]))
        }
        let candidate = String(decoding: lowered, as: UTF8.self)
        return protectedTagSet.contains(candidate) ? candidate : nil
    }

    // A URL, title or custom attribute can contain the same words as a
    // checklist. Only the actual attribute name or a whole class token counts.
    enum ChecklistMark: String {
        case open = "☐ ", done = "☑ ", mixed = "⊟ "
    }

    static func checklistMark(in tag: String) -> ChecklistMark? {
        let body = tag.hasSuffix("/") ? String(tag.dropLast()) : tag
        func attribute(_ name: String) -> String? {
            AppleNotesHTMLCodec.extractAttribute(name, fromTagBody: body, includeBoolean: true)
                .map { AppleNotesHTMLCodec.unescapeHTML($0).trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        }
        if body.prefix(while: { !$0.isWhitespace }).lowercased() == "input",
           attribute("type") == "checkbox" {
            return attribute("checked") == nil ? .open : .done
        }
        if let value = attribute("data-checked") ?? attribute("aria-checked") {
            switch value {
            case "1", "true", "checked": return .done
            case "0", "false", "unchecked": return .open
            default: return .mixed
            }
        }
        if attribute("role")?.split(whereSeparator: \.isWhitespace).contains("checkbox") == true { return .open }
        guard let classes = attribute("class") else { return nil }
        for token in classes.split(whereSeparator: \.isWhitespace) {
            switch token {
            case "apple-todo-list", "apple-todo-list-item", "apple-checklist", "apple-checklist-item": return .open
            default: continue
            }
        }
        return nil
    }
}
