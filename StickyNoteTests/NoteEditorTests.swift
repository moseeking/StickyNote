import AppKit
import Foundation
import SwiftUI
import Testing
@testable import StickyNote

@Suite("Note Editor")
struct NoteEditorTests {
    @Test("Repeated inline styles preserve each destination and heading weight across reformatting")
    @MainActor
    func manyTextRuns() throws {
        let tokens = PaperTheme().surfaceTokens(for: .mint, isDarkAppearance: true)
        let view = RichNoteNSTextView(frame: NSRect(x: 0, y: 0, width: 260, height: 240))
        view.isEditable = true
        view.isRichText = true
        let storage = try #require(view.textStorage)
        let codec = AppleNotesHTMLCodec()
        let lines = (0..<86).map { i in
            "<div><b>甲</b><a href=\"https://example.com/\(i)\">链接</a><i>乙</i></div>"
        }.joined()
        let source = "<h2>标题</h2>" + lines
        let initial = codec.decodeToAttributedString(content: makeContent(html: source), tokens: tokens, baseFontSize: 15)
        storage.setAttributedString(initial)
        view.typography = NoteTypography(tokens: tokens, baseFontSize: 22)
        view.typography.restyle(storage)
        let saved = codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "")
        #expect(saved == "<div><h2>标题</h2></div>" + lines)
        view.setSelectedRange(NSRange(location: 0, length: storage.length))
        FormattingCommands.formatList(.dash, toggle: true, in: view, typography: view.typography)
        let converted = codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "")
        let expected = ("<div>标题</div>" + lines)
            .replacing("<div>", with: "<li>").replacing("</div>", with: "</li>")
        #expect(converted == #"<ul class="Apple-dash-list">"# + expected + "</ul>")
    }

    @Test("Editor spacing and readable width follow the user's font size")
    @MainActor
    func readingMetrics() {
        let tokens = PaperTheme().surfaceTokens(for: .mint, isDarkAppearance: false)
        let view = RichNoteNSTextView(frame: NSRect(x: 0, y: 0, width: 900, height: 500))
        let sizes: [CGFloat] = [11, 15, 24]
        for size in sizes {
            let type = NoteTypography(tokens: tokens, baseFontSize: Double(size))
            view.typography = type
            let body = type.paragraphStyle(for: .body)
            let heading = type.paragraphStyle(for: .heading)
            #expect(type.font(for: .body).pointSize == size)
            #expect(type.font(for: .body, isMonospace: true).pointSize < size)
            #expect(type.font(for: .title).pointSize > type.font(for: .heading).pointSize)
            #expect(heading.paragraphSpacingBefore > body.paragraphSpacing)
            #expect(body.paragraphSpacing > heading.paragraphSpacing)
            let title = type.paragraphStyle(for: .title)
            let quote = type.paragraphStyle(for: .quote)
            let stride = body.minimumLineHeight + body.lineSpacing
            #expect((title.minimumLineHeight + title.lineSpacing) / type.font(for: .title).pointSize < stride / size)
            #expect(stride == (size * 1.6).rounded())
            #expect(body.minimumLineHeight <= (size * 1.25).rounded())
            #expect(body.minimumLineHeight == quote.minimumLineHeight)
            #expect(body.lineSpacing == quote.lineSpacing)
            let expectedInset: CGFloat = max(15, (900 - 40 * size) / 2 - 5)
            #expect(view.textContainerInset.width == expectedInset)
            view.setFrameSize(NSSize(width: 260, height: 400))
            #expect(view.textContainerInset == NoteTypography.textInset)
            view.setFrameSize(NSSize(width: 900, height: 500))
            #expect(view.textContainerInset.width == expectedInset)
        }
    }

    @Test("List wrapping survives zoom and removing the marker restores normal indentation")
    @MainActor
    func listTypography() throws {
        let codec = AppleNotesHTMLCodec()
        let tokens = PaperTheme().surfaceTokens(for: .yellow, isDarkAppearance: false)
        let view = RichNoteNSTextView(frame: NSRect(x: 0, y: 0, width: 260, height: 300))
        let coordinator = RichNoteTextViewCoordinator()
        coordinator.textView = view
        let storage = try #require(view.textStorage)
        storage.delegate = coordinator
        let html = "<h1>计划</h1><div>☐ 预订 <b>Hotel</b> 🏔️</div><ul><li>地图</li></ul><ol><li>出发</li></ol><div><code>IMG_02</code></div>"
        let original = codec.decodeToAttributedString(content: makeContent(html: html), tokens: tokens, baseFontSize: 15)
        let expected = codec.encodeToAppleNotesHTML(attributedString: original, fallbackTitle: "")
        view.typography = NoteTypography(tokens: tokens, baseFontSize: 15)
        storage.setAttributedString(original)
        func indent(_ marker: String) throws -> CGFloat {
            let index = (storage.string as NSString).range(of: marker).location
            try #require(index != NSNotFound)
            return try #require(storage.attribute(.paragraphStyle, at: index, effectiveRange: nil) as? NSParagraphStyle).headIndent
        }
        let initial = try indent("•")
        #expect(initial > 0)
        #expect(try indent("☐") == 0)
        #expect(try indent("1.") > 0)
        #expect(try indent("计划") == 0)
        view.typography = NoteTypography(tokens: tokens, baseFontSize: 24)
        view.typography.restyle(storage)
        #expect(try indent("•") > initial)
        #expect(try indent("☐") == 0)
        #expect(storage.string == original.string)
        #expect(codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "") == expected)
        storage.deleteCharacters(in: (storage.string as NSString).range(of: "• "))
        #expect(try indent("地图") == 0)
    }

    @Test("Batched layout and zoom keep adjacent list, heading and ordinary paragraphs independent")
    @MainActor
    func mixedParagraphStyles() throws {
        let codec = AppleNotesHTMLCodec()
        let tokens = PaperTheme().surfaceTokens(for: .mint, isDarkAppearance: true)
        let view = RichNoteNSTextView(frame: NSRect(x: 0, y: 0, width: 260, height: 300))
        let coordinator = RichNoteTextViewCoordinator()
        coordinator.textView = view
        let storage = try #require(view.textStorage)
        storage.delegate = coordinator
        let html = """
        <div>☑ <s>手动</s></div><div>☑ 完成</div><div>未完成</div><h2>标题</h2>
        <ul><li>甲</li><li>乙</li></ul><div>中文</div><ul><li>丙</li></ul><div>1234567. 编号</div>
        """
        let original = codec.decodeToAttributedString(content: makeContent(html: html), tokens: tokens, baseFontSize: 15)
        storage.setAttributedString(original)
        view.typography = NoteTypography(tokens: tokens, baseFontSize: 19)
        view.typography.restyle(storage)
        let text = storage.string as NSString
        for marker in ["手动", "完成", "甲", "乙", "丙", "未完成", "标题", "中文", "编号"] {
            let index = text.range(of: marker).location
            try #require(index != NSNotFound)
            let attributes = storage.attributes(at: index, effectiveRange: nil)
            let paragraph = try #require(attributes[.paragraphStyle] as? NSParagraphStyle)
            #expect((paragraph.headIndent > 0) == ["甲", "乙", "丙"].contains(marker))
            #expect((attributes[.strikethroughStyle] != nil) == (marker == "手动"))
            #expect((attributes[.noteBlockStyle] as? String == NoteBlockStyle.heading.rawValue) == (marker == "标题"))
        }
        #expect(codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "")
            == codec.encodeToAppleNotesHTML(attributedString: original, fallbackTitle: ""))
    }

    // MARK: - ContentSafetyInspector

    @Test("Locked content shows only the unlock instructions without a strike")
    @MainActor
    func lockedPreview() {
        let content = makeContent(html: "<div>Secret</div>", isLocked: true)
        for dark in [false, true] {
            let tokens = PaperTheme().surfaceTokens(for: .yellow, isDarkAppearance: dark)
            let preview = AppleNotesHTMLCodec().decodeToAttributedString(content: content, tokens: tokens, baseFontSize: 15)
            #expect(preview.string == NoteProtectionReason.passwordProtected.localizedSummary)
            #expect(preview.attribute(.strikethroughStyle, at: 0, effectiveRange: nil) == nil)
            #expect(preview.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == tokens.secondaryText.nsColor)
        }
    }

    @Test("ContentSafetyInspector protects locked, attachment, and complex HTML notes")
    func contentSafetyInspectorProtectsComplexNotes() {
        let inspector = ContentSafetyInspector()

        let locked = makeContent(html: "<div>Secret</div>", isLocked: true)
        #expect(inspector.inspect(locked) == .readOnly(.passwordProtected))

        let withAttachments = makeContent(html: "<div>Photo</div>", attachmentCount: 2)
        #expect(inspector.inspect(withAttachments) == .readOnly(.hasAttachments(count: 2)))

        let withTableAndImage = makeContent(html: "<div><TABLE><tr><td>A</td></tr></TABLE><img src=\"x\"/></div>")
        #expect(inspector.inspect(withTableAndImage) == .readOnly(.complexHTML(tags: ["table", "img"])))

        let safeHTML = makeContent(
            html: "<div><h1>周报</h1></div><ul><li><b>重点</b>与 <i>进展</i></li></ul><div><a href=\"https://apple.com\">链接</a></div>"
        )
        #expect(inspector.inspect(safeHTML) == .editable)
    }

    @Test("ContentSafetyInspector allows only safe link schemes")
    func safeLinkSchemeValidation() throws {
        #expect(ContentSafetyInspector.isSafeLinkURL(try #require(URL(string: "https://example.com"))) == true)
        #expect(ContentSafetyInspector.isSafeLinkURL(try #require(URL(string: "http://example.com"))) == true)
        #expect(ContentSafetyInspector.isSafeLinkURL(try #require(URL(string: "mailto:hi@example.com"))) == true)
        #expect(ContentSafetyInspector.isSafeLinkURL(try #require(URL(string: "notes://showNote?identifier=123"))) == true)
        #expect(ContentSafetyInspector.isSafeLinkURL(try #require(URL(string: "javascript:alert(1)"))) == false)
        #expect(ContentSafetyInspector.isSafeLinkURL(try #require(URL(string: "file:///etc/passwd"))) == false)
    }

    // MARK: - AppleNotesHTMLCodec

    @Test("AppleNotesHTMLCodec round-trips headings, inline styles, lists, literal checkmarks, links, and entities")
    @MainActor
    func htmlCodecRoundTrip() {
        let codec = AppleNotesHTMLCodec()
        let tokens = PaperTheme().surfaceTokens(for: .yellow, isDarkAppearance: false)

        let sourceHTML = """
        <div><h1>项目清单 &amp; 灵感 🚀</h1></div>\
        <div><h2>今日重点</h2></div>\
        <div>普通 <b>粗体</b> <i>斜体</i> <s>删除线</s> <code>let x = 1 &lt; 2</code></div>\
        <div><br></div>\
        <ul><li>无序项 A</li><li>无序项 B</li></ul>\
        <ol><li>步骤一</li><li>步骤二</li></ol>\
        <div>☐ 未完成任务</div>\
        <div>☑ 已完成任务</div>\
        <div>参考 <a href="https://apple.com/macos">macOS 官网</a></div>
        """

        let decoded = codec.decodeToAttributedString(
            content: makeContent(html: sourceHTML),
            tokens: tokens,
            baseFontSize: 14
        )

        #expect(decoded.string.contains("项目清单 & 灵感 🚀"))
        #expect(decoded.string.contains("let x = 1 < 2"))
        #expect(decoded.string.contains("• 无序项 A"))
        #expect(decoded.string.contains("1. 步骤一"))
        #expect(decoded.string.contains("2. 步骤二"))
        #expect(decoded.string.contains("☐ 未完成任务"))
        #expect(decoded.string.contains("☑ 已完成任务"))

        let encoded = codec.encodeToAppleNotesHTML(attributedString: decoded, fallbackTitle: "Fallback")
        #expect(encoded.contains("<div><h1>项目清单 &amp; 灵感 🚀</h1></div>"))
        #expect(encoded.contains("<div><h2>今日重点</h2></div>"))
        #expect(encoded.contains("<b>粗体</b>"))
        #expect(encoded.contains("<i>斜体</i>"))
        #expect(encoded.contains("<s>删除线</s>"))
        #expect(encoded.contains("<code>let x = 1 &lt; 2</code>"))
        #expect(encoded.contains("<div><br></div>"))
        #expect(encoded.contains("<ul><li>无序项 A</li><li>无序项 B</li></ul>"))
        #expect(encoded.contains("<ol><li>步骤一</li><li>步骤二</li></ol>"))
        #expect(encoded.contains("<div>☐ 未完成任务</div>"))
        #expect(encoded.contains("<div>☑ 已完成任务</div>"))
        #expect(encoded.contains("<a href=\"https://apple.com/macos\">macOS 官网</a>"))
    }

    @Test("AppleNotesHTMLCodec strips foreign inline styles and unsafe links")
    @MainActor
    func htmlCodecStripsForeignStylesAndUnsafeLinks() {
        let codec = AppleNotesHTMLCodec()
        let tokens = PaperTheme().surfaceTokens(for: .mint, isDarkAppearance: false)

        let dirtyHTML = """
        <div style="font-family: 'Comic Sans MS'; font-size: 36px; background-color: #ff0000; color: #00ff00;">\
        <span style="color: magenta;">干净内容</span> \
        <a href="javascript:alert(1)">危险链接</a>\
        </div>
        """

        let decoded = codec.decodeToAttributedString(
            content: makeContent(html: dirtyHTML),
            tokens: tokens,
            baseFontSize: 15
        )

        #expect(decoded.string == "干净内容 危险链接")
        let font = decoded.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        #expect(font?.pointSize == 15)

        let linkIndex = (decoded.string as NSString).range(of: "危险链接").location
        #expect(decoded.attribute(.link, at: linkIndex, effectiveRange: nil) == nil)
    }

    @Test("AppleNotesHTMLCodec extracts first-line title and subsequent snippet")
    func titleAndSnippetExtraction() {
        let extracted = AppleNotesHTMLCodec.extractTitleAndSnippet(
            from: "\n  会议纪要  \n\n☐ 跟进设计评审\n☐ 确认发布时间\n第三行"
        )
        #expect(extracted.title == "会议纪要")
        #expect(extracted.snippet == "☐ 跟进设计评审 ☐ 确认发布时间")
    }

    // MARK: - MarkdownInputRules

    @Test("MarkdownInputRules recognizes line-start triggers and ignores partial or mid-line inputs")
    func markdownLineStartTriggers() {
        #expect(MarkdownInputRules.matchLinePrefixTrigger(lineUpToCursor: "# ") == .applyTitle)
        #expect(MarkdownInputRules.matchLinePrefixTrigger(lineUpToCursor: "## ") == .applyHeading)
        #expect(MarkdownInputRules.matchLinePrefixTrigger(lineUpToCursor: "- ") == .insertDash)
        #expect(MarkdownInputRules.matchLinePrefixTrigger(lineUpToCursor: "* ") == .insertDash)
        #expect(MarkdownInputRules.matchLinePrefixTrigger(lineUpToCursor: "1. ") == .insertOrdered(number: 1))
        #expect(MarkdownInputRules.matchLinePrefixTrigger(lineUpToCursor: "12. ") == .insertOrdered(number: 12))
        for literal in ["[] ", "[ ] ", "[x] ", "> ", "☑ ", "☐ "] {
            #expect(MarkdownInputRules.matchLinePrefixTrigger(lineUpToCursor: literal) == nil)
        }

        #expect(MarkdownInputRules.matchLinePrefixTrigger(lineUpToCursor: "#") == nil)
        #expect(MarkdownInputRules.matchLinePrefixTrigger(lineUpToCursor: "hello # ") == nil)
        #expect(MarkdownInputRules.matchLinePrefixTrigger(lineUpToCursor: "1.") == nil)
    }

    @Test("Line shortcuts consume exactly the typed prefix and keep the remaining text",
          arguments: ["# ", "## ", "- ", "* ", "1. ", "12. "])
    @MainActor
    func markdownPrefixReplacement(_ prefix: String) {
        let view = RichNoteNSTextView(frame: .zero)
        view.isEditable = true
        view.isRichText = true
        view.string = "甲\n正文🍎"
        view.setSelectedRange(NSRange(location: 2, length: 0))
        for ch in prefix { view.insertText(String(ch), replacementRange: view.selectedRange()) }
        let marker = prefix.hasPrefix("#") ? "" : prefix.hasSuffix(". ") ? prefix : "– "
        #expect(view.string == "甲\n" + marker + "正文🍎")
        #expect(view.selectedRange() == NSRange(location: 2 + marker.utf16.count, length: 0))
    }

    @Test("MarkdownInputRules continues lists on Return and exits on empty items")
    func returnKeyListContinuation() {
        #expect(MarkdownInputRules.evaluateReturnKey(currentLine: "• 买牛奶") == .continueWithPrefix("– "))
        #expect(MarkdownInputRules.evaluateReturnKey(currentLine: "• ") == .exitList)

        for literal in ["☐ 写单元测试", "☑ 已完成", "☐ ", "> 引文"] {
            #expect(MarkdownInputRules.evaluateReturnKey(currentLine: literal) == .none)
        }

        #expect(MarkdownInputRules.evaluateReturnKey(currentLine: "1. 第一步") == .continueWithPrefix("2. "))
        #expect(MarkdownInputRules.evaluateReturnKey(currentLine: "9. 第九步") == .continueWithPrefix("10. "))
        #expect(MarkdownInputRules.evaluateReturnKey(currentLine: "3. ") == .exitList)

        #expect(MarkdownInputRules.evaluateReturnKey(currentLine: "普通段落") == .none)
    }

    @Test("Localized find matches respect composed Unicode characters")
    func localizedFindMatches() {
        let matches = MarkdownInputRules.findMatchRanges(of: "swift", in: "SwiftUI and SWIFT 6 make swift apps")
        #expect(matches.count == 3)
        #expect(MarkdownInputRules.findMatchRanges(of: "不存在", in: "SwiftUI").isEmpty)
        let mixed = "Cafe\u{301} · 👨‍👨‍👧‍👦"
        #expect(MarkdownInputRules.findMatchRanges(of: "cafe", in: mixed) == [NSRange(location: 0, length: 5)])
        #expect(MarkdownInputRules.findMatchRanges(of: "👨", in: mixed) == [NSRange(location: 8, length: 11)])
    }

    // MARK: - FormattingCommands & RichNoteNSTextView

    @Test("Manual strikethrough preserves literal symbols, link destinations and accent colour")
    @MainActor
    func strikeThroughLinkedText() throws {
        let tokens = PaperTheme().surfaceTokens(for: .yellow, isDarkAppearance: false)
        let typography = NoteTypography(tokens: tokens, baseFontSize: 14)
        let textView = RichNoteNSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        textView.typography = typography
        textView.isEditable = true

        let content = NSMutableAttributedString(
            string: "☑ 查看 ",
            attributes: typography.attributes(for: .body)
        )
        let linkURL = try #require(URL(string: "https://apple.com"))
        content.append(
            NSAttributedString(
                string: "文档",
                attributes: typography.attributes(for: .body, linkURL: linkURL)
            )
        )
        let storage = try #require(textView.textStorage)
        storage.setAttributedString(content)
        let linkIndex = (textView.string as NSString).range(of: "文档").location
        try #require(linkIndex != NSNotFound)
        textView.setSelectedRange(NSRange(location: 0, length: storage.length))
        for struck in [true, false] {
            FormattingCommands.toggleStrikethrough(in: textView, typography: typography)
            #expect(textView.string == "☑ 查看 文档")
            for index in [0, 2, linkIndex] {
                #expect((storage.attribute(.strikethroughStyle, at: index, effectiveRange: nil) != nil) == struck)
            }
            #expect(storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == typography.primaryTextColor)
            #expect(storage.attribute(.foregroundColor, at: linkIndex, effectiveRange: nil) as? NSColor == typography.accentColor)
            #expect(storage.attribute(.link, at: linkIndex, effectiveRange: nil) as? URL == linkURL)
        }
    }

    @Test("Manual strikethrough survives editing a literal checkmark, restyling and saving")
    @MainActor
    func manualStrikeAfterSymbolEdit() throws {
        let codec = AppleNotesHTMLCodec()
        let tokens = PaperTheme().surfaceTokens(for: .yellow, isDarkAppearance: false)
        let typography = NoteTypography(tokens: tokens, baseFontSize: 15)
        let view = RichNoteNSTextView(frame: NSRect(x: 0, y: 0, width: 310, height: 300))
        view.typography = typography
        view.isRichText = true
        let storage = try #require(view.textStorage)
        func load(_ html: String) {
            storage.setAttributedString(codec.decodeToAttributedString(
                content: makeContent(html: html), tokens: tokens, baseFontSize: 15
            ))
            view.setSelectedRange(NSRange(location: 0, length: 0))
        }
        func savedHTML() -> String {
            codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "")
        }
        let original = "<div>☐ 先做 <s>苹果🍎</s> <a href=\"https://example.com\">记录</a></div>"
        let checked = original.replacingOccurrences(of: "☐", with: "☑")
        for html in [original, checked] {
            load(html)
            NoteTypography(tokens: tokens, baseFontSize: 21).restyle(storage)
            #expect(savedHTML() == html)
            let apple = (storage.string as NSString).range(of: "苹果")
            #expect(storage.attribute(.strikethroughStyle, at: apple.location, effectiveRange: nil) != nil)
            #expect(storage.attribute(.strikethroughStyle, at: 2, effectiveRange: nil) == nil)
            view.setSelectedRange(NSRange(location: 0, length: 2))
            view.deleteBackward(nil)
            #expect(savedHTML() == original.replacingOccurrences(of: "☐ ", with: ""))
        }
    }

    @Test("The list toolbar hides the empty hint immediately and restores it when the last item goes away")
    @MainActor
    func listEmptyHint() {
        let text = RichNoteNSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        let editor = RichNoteTextViewCoordinator()
        let id = NoteID("dash")
        editor.textView = text
        editor.lastAppliedNoteID = id
        text.delegate = editor
        text.textStorage?.delegate = editor
        editor.perform(.toggleList(.dash), for: NoteID("previous"))
        #expect(text.string.isEmpty && text.showsEmptyHint)
        editor.perform(.toggleList(.dash), for: id)
        #expect(text.string == "– " && text.selectedRange().location == 2)
        #expect(!text.showsEmptyHint)
        editor.perform(.toggleList(.dash), for: id)
        #expect(text.string.isEmpty && text.selectedRange().location == 0)
        #expect(text.showsEmptyHint)
        editor.perform(.toggleList(.dash), for: id)
        text.insertNewline(nil)
        #expect(text.string.isEmpty)
        #expect(text.showsEmptyHint)
        text.insertText("买牛奶", replacementRange: text.selectedRange())
        editor.perform(.toggleList(.dash), for: id)
        editor.perform(.toggleList(.dash), for: id)
        #expect(text.string == "买牛奶")
        #expect(!text.showsEmptyHint)
    }

    @Test("List toolbar removes the prefix, preserves the selection and leaves adjacent lines untouched")
    @MainActor
    func listToolbarRoundTrip() {
        let tokens = PaperTheme().surfaceTokens(for: .yellow, isDarkAppearance: false)
        let type = NoteTypography(tokens: tokens, baseFontSize: 15)
        let view = RichNoteNSTextView(frame: .zero)
        view.isEditable = true
        for text in ["", "第一行\n", "第一行\n买🍎\n下一行"] {
            let selection = text.contains("🍎") ? (text as NSString).range(of: "🍎")
                : NSRange(location: text.utf16.count, length: 0)
            view.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: type.attributes(for: .body)))
            view.setSelectedRange(selection)
            FormattingCommands.formatList(.dash, toggle: true, in: view, typography: type)
            #expect(view.string.contains("– "))
            #expect(view.selectedRange().location == selection.location + 2)
            FormattingCommands.formatList(.dash, toggle: true, in: view, typography: type)
            #expect(view.string == text)
            #expect(view.selectedRange() == selection)
        }
    }

    @Test("Selecting a paragraph size applies it directly and repeating a choice keeps it")
    @MainActor
    func explicitParagraphStyle() {
        let tokens = PaperTheme().surfaceTokens(for: .yellow, isDarkAppearance: false)
        let type = NoteTypography(tokens: tokens, baseFontSize: 15)
        let view = RichNoteNSTextView(frame: .zero)
        view.isEditable = true
        view.textStorage?.setAttributedString(NSAttributedString(string: "正文\n小标题\n", attributes: type.attributes(for: .body)))
        view.setSelectedRange(NSRange(location: 4, length: 0))
        for style in [NoteBlockStyle.heading, .heading, .title, .body] {
            FormattingCommands.setBlockStyle(style, in: view, typography: type)
            #expect(FormattingCommands.selectableBlockStyle(in: view) == style)
            let font = view.textStorage?.attribute(.font, at: 4, effectiveRange: nil) as? NSFont
            #expect(font?.pointSize == NoteTypography.pointSize(for: style, base: 15))
            #expect(view.textStorage?.attribute(.noteBlockStyle, at: 0, effectiveRange: nil) as? String == "body")
        }
        view.setSelectedRange(NSRange(location: view.string.utf16.count, length: 0))
        FormattingCommands.setBlockStyle(.title, in: view, typography: type)
        #expect(FormattingCommands.selectableBlockStyle(in: view) == .title)
    }

    @Test("Caret styles combine, survive cursor moves and clear independently without touching neighbouring text")
    @MainActor
    func persistentTypingTraits() throws {
        let view = RichNoteNSTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        let coordinator = RichNoteTextViewCoordinator()
        view.delegate = coordinator
        coordinator.textView = view
        let storage = try #require(view.textStorage)
        storage.delegate = coordinator
        let type = view.typography
        let caret = NSRange(location: NSNotFound, length: 0)
        view.typingAttributes = type.attributes()
        view.insertText("正文", replacementRange: caret)
        FormattingCommands.toggleBold(in: view, typography: type)
        #expect(FormattingCommands.inlineTraits(in: view) == .boldFontMask)
        view.setSelectedRange(NSRange(location: 0, length: 0))
        view.insertText("甲", replacementRange: caret)
        FormattingCommands.toggleItalic(in: view, typography: type)
        view.insertText("B", replacementRange: caret)
        FormattingCommands.toggleBold(in: view, typography: type)
        view.insertText("C", replacementRange: caret)
        FormattingCommands.toggleItalic(in: view, typography: type)
        view.insertText("丁", replacementRange: caret)
        #expect(storage.string == "甲BC丁正文")
        let expected: [NSFontTraitMask] = [.boldFontMask, [.boldFontMask, .italicFontMask], .italicFontMask, [], [], []]
        for (index, traits) in expected.enumerated() {
            view.setSelectedRange(NSRange(location: index, length: 1))
            #expect(FormattingCommands.inlineTraits(in: view) == traits)
        }
        view.setSelectedRange(NSRange(location: 1, length: 1))
        FormattingCommands.toggleItalic(in: view, typography: type)
        #expect(FormattingCommands.inlineTraits(in: view) == .boldFontMask)
        FormattingCommands.toggleItalic(in: view, typography: type)
        #expect(FormattingCommands.inlineTraits(in: view) == [.boldFontMask, .italicFontMask])
        view.setSelectedRange(NSRange(location: storage.length, length: 0))
        #expect(FormattingCommands.inlineTraits(in: view).isEmpty)
        FormattingCommands.setBlockStyle(.title, in: view, typography: type)
        #expect(FormattingCommands.inlineTraits(in: view).contains(.boldFontMask))
    }

    @Test("Italic skips Han, variation selectors and Chinese punctuation, and toggles the first eligible run")
    @MainActor
    func chineseItalics() throws {
        let view = RichNoteNSTextView(editorFrame: NSRect(x: 0, y: 0, width: 340, height: 230))
        let coordinator = RichNoteTextViewCoordinator()
        coordinator.textView = view
        view.delegate = coordinator
        let storage = try #require(view.textStorage)
        storage.delegate = coordinator
        view.isRichText = true
        let id = NoteID("mock://italic")
        let codec = AppleNotesHTMLCodec()
        let han = "「中文」𠮷，字\u{E0100}。繁體！"
        let original = "<div>\(han)ABC 123中文</div>"
        let decoded = codec.decodeToAttributedString(content: makeContent(html: original), tokens: view.typography.tokens, baseFontSize: 15)
        coordinator.installDocument(decoded, in: view, for: id, version: 1)
        var edits = 0
        coordinator.onTextEdited = { edits += 1 }
        func html() -> String { codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "") }
        view.setSelectedRange(NSRange(location: 0, length: han.utf16.count))
        #expect(!FormattingCommands.inlineStyle(in: view).canItalicize)
        coordinator.perform(.toggleItalic, for: id)
        #expect(edits == 0)
        #expect(html() == original)
        view.setSelectedRange(NSRange(location: 0, length: storage.length))
        coordinator.perform(.toggleItalic, for: id)
        #expect(edits == 1)
        #expect(html() == "<div>\(han)<i>ABC 123</i>中文</div>")
        #expect(FormattingCommands.inlineTraits(in: view).contains(.italicFontMask))
        coordinator.perform(.toggleItalic, for: id)
        #expect(html() == original)
        #expect(edits == 2)
    }

    @Test("Marked text, paste and following Latin text keep their own italic eligibility")
    @MainActor
    func italicCommitPaths() throws {
        let view = RichNoteNSTextView(editorFrame: NSRect(x: 0, y: 0, width: 300, height: 150))
        let coordinator = RichNoteTextViewCoordinator()
        coordinator.textView = view
        view.delegate = coordinator
        let storage = try #require(view.textStorage)
        storage.delegate = coordinator
        view.isRichText = true
        view.typingAttributes = view.typography.attributes()
        FormattingCommands.toggleItalic(in: view, typography: view.typography)
        let caret = NSRange(location: NSNotFound, length: 0)
        view.insertText("中A", replacementRange: caret)
        view.setMarkedText("文", selectedRange: NSRange(location: 1, length: 0), replacementRange: caret)
        view.unmarkText()
        view.insertText("B", replacementRange: caret)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("，甲C", forType: .string)
        try #require(view.readSelection(from: board, type: .string))
        #expect(storage.string == "中A文B，甲C")
        let html = AppleNotesHTMLCodec().encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "")
        #expect(html == "<div>中<i>A</i>文<i>B</i>，甲<i>C</i></div>")
    }

    @Test("Typing or pasting next to imported italics preserves only the original marks through undo and redo", .deckDisplay,
          arguments: [NSRange(location: 0, length: 0), NSRange(location: 1, length: 0),
                      NSRange(location: 2, length: 0), NSRange(location: 0, length: 2)], [false, true])
    @MainActor
    func editImportedItalic(_ range: NSRange, paste: Bool) throws {
        let view = RichNoteNSTextView(editorFrame: NSRect(x: 0, y: 0, width: 330, height: 190))
        let window = editorTestWindow(width: 330, height: 190, hosting: view)
        defer { window.close() }
        let coordinator = RichNoteTextViewCoordinator()
        coordinator.textView = view
        view.delegate = coordinator
        let storage = try #require(view.textStorage)
        storage.delegate = coordinator
        view.isRichText = true
        view.allowsUndo = true
        try #require(window.makeFirstResponder(view))
        let codec = AppleNotesHTMLCodec()
        let original = "<div><i>甲乙</i>尾</div>"
        let source = codec.decodeToAttributedString(content: makeContent(html: original), tokens: view.typography.tokens, baseFontSize: 15)
        coordinator.installDocument(source, in: view, for: NoteID("mock://paste"), version: 1)
        let undo = try #require(view.undoManager)
        undo.groupsByEvent = false
        func html() -> String { codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "") }
        #expect(html() == original)
        view.setSelectedRange(range)
        if range.length == 0 { #expect(view.typingAttributes[.noteImportedItalic] == nil) }
        undo.beginUndoGrouping()
        if paste {
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            board.setString("丙X", forType: .string)
            #expect(view.readSelection(from: board, type: .string))
        } else {
            view.insertText("丙X", replacementRange: range)
        }
        undo.endUndoGrouping()
        let left = ["", "<i>甲</i>", "<i>甲乙</i>"][range.location]
        let right = ["<i>甲乙</i>", "<i>乙</i>", ""][NSMaxRange(range)]
        let expected = "<div>\(left)丙X\(right)尾</div>"
        #expect(html() == expected)
        undo.undo()
        #expect(html() == original)
        undo.redo()
        #expect(html() == expected)
    }

    @Test("An italic action skips markers and Chinese on every line and keeps the native list")
    @MainActor
    func italicListSelection() throws {
        let view = RichNoteNSTextView(editorFrame: NSRect(x: 0, y: 0, width: 340, height: 230))
        let coordinator = RichNoteTextViewCoordinator()
        coordinator.textView = view
        view.delegate = coordinator
        let storage = try #require(view.textStorage)
        storage.delegate = coordinator
        let codec = AppleNotesHTMLCodec()
        let id = NoteID("mock://list")
        for tag in ["ol", #"ul class="Apple-dash-list""#] {
            let close = tag.prefix(2)
            let original = "<\(tag)><li>甲</li><li>乙 ABC</li></\(close)>"
            let decoded = codec.decodeToAttributedString(content: makeContent(html: original), tokens: view.typography.tokens, baseFontSize: 15)
            coordinator.installDocument(decoded, in: view, for: id, version: 1)
            view.setSelectedRange(NSRange(location: 0, length: storage.length))
            #expect(FormattingCommands.inlineStyle(in: view).canItalicize)
            coordinator.perform(.toggleItalic, for: id)
            #expect(codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "") ==
                    original.replacing("ABC", with: "<i>ABC</i>"))
            coordinator.perform(.toggleItalic, for: id)
            #expect(codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "") == original)
        }
    }

    @Test("An IME insertion rect on a wrapped list row lines up with the first marked glyph")
    @MainActor
    func indentedInputMethodPosition() throws {
        let frame = NSRect(x: 310, y: 210, width: 240, height: 180)
        let window = DeckPanel(contentRect: frame)
        defer { window.close() }
        let scroll = NSScrollView(frame: NSRect(origin: .zero, size: frame.size))
        let view = RichNoteNSTextView(frame: NSRect(x: 0, y: 0, width: frame.width, height: 1700))
        let coordinator = RichNoteTextViewCoordinator()
        view.delegate = coordinator
        coordinator.textView = view
        let storage = try #require(view.textStorage)
        storage.delegate = coordinator
        scroll.documentView = view
        window.contentView = scroll
        let layout = try #require(view.textLayoutManager)
        let unknown = NSRange(location: NSNotFound, length: 0)
        let sample = String(repeating: "之前的正文 · 🍏\n", count: 22)
        for prefix in ["☐ ", "• ", "12. "] {
            let original = sample + prefix + String(repeating: "中文段落測試", count: 7)
            storage.setAttributedString(NSAttributedString(string: original, attributes: view.typography.attributes()))
            let end = NSRange(location: storage.length, length: 0)
            view.setSelectedRange(end)
            view.setMarkedText("かな", selectedRange: NSRange(location: 2, length: 0), replacementRange: end)
            view.scrollRangeToVisible(view.selectedRange())
            let start = view.markedRange().location
            let glyph = view.firstRect(forCharacterRange: NSRange(location: start, length: 1), actualRange: nil)
            let request = NSRange(location: start, length: 0)
            var actual = unknown
            let caret = view.firstRect(forCharacterRange: request, actualRange: &actual)
            #expect(actual == request)
            #expect(abs(caret.minX - glyph.minX) < 1 && abs(caret.midY - glyph.midY) < 1)
            let insertion = view.firstRect(forCharacterRange: view.selectedRange(), actualRange: nil)
            let fallback = view.firstRect(forCharacterRange: unknown, actualRange: nil)
            #expect(abs(insertion.minX - fallback.minX) < 1 && abs(insertion.midY - fallback.midY) < 1)
            #expect(view.hasMarkedText() && view.committedSnapshot()?.string == original)
            #expect(view.textLayoutManager === layout)
            view.insertText("", replacementRange: unknown)
        }
    }

    @Test("Undo and redo keep the current paper and zoom after a rich edit",
          arguments: ["bold", "dash", "title", "strike", "underline", "delete", "ime"])
    @MainActor
    func undoAcrossThemeChange(_ operation: String) throws {
        let window = FloatingNotePanel(noteID: NoteID("mock://undo"), contentRect: NSRect(x: 0, y: 0, width: 340, height: 250))
        defer { window.close() }
        let view = RichNoteNSTextView(frame: window.frame)
        let coordinator = RichNoteTextViewCoordinator()
        view.delegate = coordinator
        coordinator.textView = view
        view.isRichText = true
        view.allowsUndo = true
        let storage = try #require(view.textStorage)
        storage.delegate = coordinator
        window.contentView = view
        let type = NoteTypography(tokens: PaperTheme().surfaceTokens(for: .yellow, isDarkAppearance: false), baseFontSize: 14)
        let resized = NoteTypography(tokens: PaperTheme().surfaceTokens(for: .yellow, isDarkAppearance: true), baseFontSize: 21)
        view.typography = type
        let source = "首段🍒\n正文日本語\n末段"
        storage.setAttributedString(NSAttributedString(string: source, attributes: type.attributes()))
        let selected = (source as NSString).range(of: "正文")
        view.setSelectedRange(selected)
        let undo = try #require(view.undoManager)
        undo.groupsByEvent = false
        undo.removeAllActions()
        let codec = AppleNotesHTMLCodec()
        let initial = codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "")
        undo.beginUndoGrouping()
        switch operation {
        case "bold": FormattingCommands.toggleBold(in: view, typography: type)
        case "dash": FormattingCommands.formatList(.dash, toggle: true, in: view, typography: type)
        case "title": FormattingCommands.setBlockStyle(.title, in: view, typography: type)
        case "underline": FormattingCommands.toggleUnderline(in: view)
        case "strike": FormattingCommands.toggleStrikethrough(in: view, typography: type)
        case "delete": view.deleteBackward(nil)
        default:
            view.setMarkedText("pin", selectedRange: NSRange(location: 3, length: 0), replacementRange: selected)
            view.insertText("拼", replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        undo.endUndoGrouping()
        let edited = codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "")
        try #require(edited != initial)
        view.typography = resized
        resized.restyle(storage)
        undo.undo()
        #expect(codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "") == initial)
        let attrs = storage.attributes(at: selected.location, effectiveRange: nil)
        #expect((attrs[.font] as? NSFont)?.pointSize == 21)
        #expect(attrs[.foregroundColor] as? NSColor == resized.primaryTextColor)
        #expect(attrs[.paragraphStyle] as? NSParagraphStyle == resized.paragraphStyle(for: .body))
        undo.redo()
        #expect(codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "") == edited)
        let font = try #require(storage.attribute(.font, at: selected.location, effectiveRange: nil) as? NSFont)
        #expect(font.pointSize == resized.font(for: operation == "title" ? .title : .body).pointSize)
    }

    @Test("IME candidates follow the insertion point when a composition range is stale or scrolled away")
    @MainActor
    func inputMethodPosition() throws {
        let frame = NSRect(x: 310, y: 210, width: 240, height: 120)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let scroll = NSScrollView(frame: NSRect(origin: .zero, size: frame.size))
        let view = RichNoteNSTextView(frame: NSRect(x: 0, y: 0, width: frame.width, height: 2500))
        view.textContainerInset = NoteTypography.textInset
        scroll.documentView = view
        window.contentView = scroll
        let unknown = NSRange(location: NSNotFound, length: 0)
        view.typingAttributes = view.typography.attributes()
        view.insertText(String(repeating: "中文📖\n", count: 30), replacementRange: unknown)

        for input in ["pinyin", String(repeating: "にほんご", count: 35)] {
            view.setMarkedText(input, selectedRange: NSRange(location: input.utf16.count, length: 0),
                               replacementRange: unknown)
            let selected = view.selectedRange()
            view.scrollRangeToVisible(selected)
            try #require(view.hasMarkedText() && view.visibleRect.minY > 0)
            let viewport = window.convertToScreen(view.convert(view.visibleRect, to: nil))
            let caret = view.firstRect(forCharacterRange: selected, actualRange: nil)
            #expect(viewport.intersects(caret))
            for request in [unknown, NSRange(location: selected.location + 1, length: 0), NSRange(location: 0, length: 1)] {
                var actual = unknown
                let anchor = view.firstRect(forCharacterRange: request, actualRange: &actual)
                #expect(actual == selected)
                #expect(abs(anchor.minX - caret.minX) < 1 && abs(anchor.midY - caret.midY) < 1)
            }
            let mark = view.firstRect(forCharacterRange: view.markedRange(), actualRange: nil)
            #expect(viewport.intersects(mark))
            scroll.contentView.scroll(to: .zero)
            let clipped = view.firstRect(forCharacterRange: selected, actualRange: nil)
            #expect(viewport.intersects(clipped))
            #expect(view.hasMarkedText() && view.selectedRange() == selected)
            view.unmarkText()
        }
    }

    @Test("Changing the marked range during reconversion preserves all previously committed text and formatting")
    @MainActor
    func reconversionSnapshot() throws {
        let view = RichNoteNSTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        let storage = try #require(view.textStorage)
        storage.setAttributedString(NSAttributedString(string: "🍇原文钟声谢谢", attributes: view.typography.attributes()))
        storage.addAttribute(.underlineStyle, value: 1, range: NSRange(location: 2, length: 3))
        let original = NSAttributedString(attributedString: storage)
        let selection = NSRange(location: 1, length: 0)
        view.setMarkedText("あ", selectedRange: selection, replacementRange: NSRange(location: 3, length: 2))
        view.setMarkedText("い", selectedRange: selection, replacementRange: NSRange(location: 2, length: 3))
        #expect(view.string == "🍇い谢谢")
        #expect(view.committedSnapshot() == original)
        view.setMarkedText("かな", selectedRange: selection, replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(view.committedSnapshot() == original)
        view.insertText("仮名", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(view.committedSnapshot()?.string == "🍇仮名谢谢")
    }

    @Test("IME commits and restyling keep Chinese upright without cancelling Latin italics")
    @MainActor
    func styledInputMethod() throws {
        let view = RichNoteNSTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        let coordinator = RichNoteTextViewCoordinator()
        view.delegate = coordinator
        coordinator.textView = view
        let storage = try #require(view.textStorage)
        storage.delegate = coordinator
        let type = view.typography
        view.typingAttributes = type.attributes()
        let caret = NSRange(location: NSNotFound, length: 0)
        FormattingCommands.toggleItalic(in: view, typography: type)
        FormattingCommands.toggleBold(in: view, typography: type)
        view.setMarkedText("pin", selectedRange: NSRange(location: 3, length: 0), replacementRange: caret)
        let commit = NSAttributedString(string: "拼", attributes: type.attributes())
        view.insertText(commit, replacementRange: caret)
        #expect(!view.hasMarkedText())
        view.insertText("A", replacementRange: caret)
        #expect(storage.string == "拼A")
        let chinese = try #require(storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        let latin = try #require(storage.attribute(.font, at: 1, effectiveRange: nil) as? NSFont)
        #expect(CTFontGetMatrix(chinese).c == 0)
        #expect(CTFontGetMatrix(latin).c == 0)
        #expect(NSFontManager.shared.traits(of: latin).contains(.italicFontMask))
        #expect(FormattingCommands.inlineTraits(in: view) == [.boldFontMask, .italicFontMask])
        // Simulate the upright fallback face AppKit substitutes for Chinese
        // characters after a native window has laid out the text.
        storage.addAttribute(.font, value: type.font(for: .body, isBold: true), range: NSRange(location: 0, length: 1))
        let initialHTML = AppleNotesHTMLCodec().encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "")
        #expect(initialHTML.contains("<b>拼</b><b><i>A</i></b>"))
        view.insertNewline(nil)
        let resized = NoteTypography(tokens: type.tokens, baseFontSize: 19)
        view.typography = resized
        resized.restyle(storage)
        view.typingAttributes = resized.restyledTypingAttributes(from: view.typingAttributes)
        view.insertText("新", replacementRange: caret)
        let font = try #require(storage.attribute(.font, at: storage.length - 1, effectiveRange: nil) as? NSFont)
        #expect(font.pointSize == 19)
        let html = AppleNotesHTMLCodec().encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "")
        #expect(html.contains("<b>拼</b><b><i>A</i></b>"))
        #expect(html.contains("<b>新</b>"))
        view.setSelectedRange(NSRange(location: 0, length: storage.length))
        FormattingCommands.toggleItalic(in: view, typography: resized)
        #expect(!AppleNotesHTMLCodec().encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "").contains("<i>"))
        let regular = try #require(storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        #expect(CTFontGetMatrix(regular).c == 0)
        view.deleteBackward(nil)
        #expect(FormattingCommands.inlineTraits(in: view) == [.boldFontMask, .italicFontMask])
    }

    @Test("Imported Han italics stay upright and survive saves, zoom and unrelated formatting")
    @MainActor
    func mixedScriptItalics() throws {
        let view = RichNoteNSTextView(frame: NSRect(x: 0, y: 0, width: 280, height: 240))
        let storage = try #require(view.textStorage)
        let coordinator = RichNoteTextViewCoordinator()
        coordinator.textView = view
        view.delegate = coordinator
        storage.delegate = coordinator
        let codec = AppleNotesHTMLCodec()
        for (text, toggled) in [
            ("你好，世界！", "<i>你好，世界！</i>"),
            ("A　Ｂ３，ㄅㄆㄇ。", "A<i>　</i>Ｂ３<i>，ㄅㄆㄇ。</i>"),
            ("「スーパー」……漢字𠮷", "<i>「</i>スーパー<i>」……漢字𠮷</i>"),
            ("한글：Latin？", "한글<i>：</i>Latin<i>？</i>"),
            ("漢\u{FE00}、字\u{E0100}。", "<i>漢\u{FE00}、字\u{E0100}。</i>")
        ] {
            let expected = "<div><i>\(text)</i></div>"
            var html = expected
            for size in [15.0, 21.0, 11.0] {
                let type = NoteTypography(tokens: view.typography.tokens, baseFontSize: size)
                view.typography = type
                let decoded = codec.decodeToAttributedString(content: makeContent(html: html), tokens: type.tokens,
                                                            baseFontSize: size)
                storage.setAttributedString(decoded)
                let all = NSRange(location: 0, length: storage.length)
                storage.ensureAttributesAreFixed(in: all)
                #expect(storage.string.utf8.elementsEqual(text.utf8))
                storage.enumerateAttributes(in: all) { attrs, _, _ in
                    let imported = attrs[.noteImportedItalic] != nil
                    #expect(NoteTypography.inlineTraits(in: attrs).contains(.italicFontMask) == !imported)
                    if let font = attrs[.font] as? NSFont, imported || NSFontManager.shared.traits(of: font).contains(.italicFontMask) {
                        #expect(CTFontGetMatrix(font).c == 0)
                    }
                }
                html = codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "")
                #expect(html == expected)
            }
            view.setSelectedRange(NSRange(location: 0, length: storage.length))
            FormattingCommands.toggleItalic(in: view, typography: view.typography)
            #expect(codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "") == "<div>\(toggled)</div>")
        }
    }

    @Test("A leading colour glyph preserves the selected emphasis without distorting emoji")
    @MainActor
    func leadingEmojiEmphasis() throws {
        let view = RichNoteNSTextView(frame: NSRect(x: 0, y: 0, width: 280, height: 240))
        let storage = try #require(view.textStorage)
        let coordinator = RichNoteTextViewCoordinator()
        coordinator.textView = view
        view.delegate = coordinator
        storage.delegate = coordinator
        let text = "⏱️时间，10 min"
        storage.setAttributedString(NSAttributedString(string: text, attributes: view.typography.attributes()))
        view.setSelectedRange(NSRange(location: 0, length: storage.length))
        let codec = AppleNotesHTMLCodec()
        FormattingCommands.toggleBold(in: view, typography: view.typography)
        FormattingCommands.toggleItalic(in: view, typography: view.typography)
        let emoji = try #require(storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        #expect(CTFontGetMatrix(emoji).c == 0)
        #expect(FormattingCommands.inlineTraits(in: view) == [.boldFontMask, .italicFontMask])
        #expect(codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "") == "<div><b><i>⏱️</i></b><b>时间，</b><b><i>10 min</i></b></div>")
        FormattingCommands.toggleBold(in: view, typography: view.typography)
        FormattingCommands.toggleItalic(in: view, typography: view.typography)
        #expect(codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "") == "<div>\(text)</div>")
    }

    @Test("Coalescing fallback fonts respects real changes in format, link and whitespace")
    @MainActor
    func coalesceOnlyIdenticalStyles() {
        let tokens = PaperTheme().surfaceTokens(for: .mint, isDarkAppearance: false)
        let codec = AppleNotesHTMLCodec()
        let source = """
        <div><i>你好，</i><i>A</i> <b>乙</b><i>！</i></div>\
        <div><a href="https://example.com/1">甲</a><a href="https://example.com/2">乙</a></div>\
        <div><i>甲 </i><i>&nbsp;乙</i></div>
        """
        let decoded = codec.decodeToAttributedString(content: makeContent(html: source), tokens: tokens, baseFontSize: 15)
        let saved = codec.encodeToAppleNotesHTML(attributedString: decoded, fallbackTitle: "")
        #expect(saved == source.replacing("</i><i>", with: ""))
    }

    @Test("A partial bold selection preserves mixed-script links through undo, redo and zoom")
    @MainActor
    func mixedSelectionUndo() throws {
        let panel = FloatingNotePanel(noteID: NoteID("mock://mixed"), contentRect: NSRect(x: 0, y: 0, width: 320, height: 280))
        defer { panel.close() }
        let view = RichNoteNSTextView(frame: panel.frame)
        let coordinator = RichNoteTextViewCoordinator()
        coordinator.textView = view
        view.delegate = coordinator
        view.allowsUndo = true
        view.isRichText = true
        panel.contentView = view
        let storage = try #require(view.textStorage)
        storage.delegate = coordinator
        let codec = AppleNotesHTMLCodec()
        let italic = view.typography.attributes(isItalic: true)
        let source = NSMutableAttributedString(string: "首", attributes: italic)
        for i in 0..<48 {
            let url = try #require(URL(string: "https://example.com/\(i)"))
            let attributes = view.typography.attributes(isItalic: true, isUnderline: i.isMultiple(of: 2), linkURL: url)
            source.append(NSAttributedString(string: "中A，日📝", attributes: attributes))
        }
        source.append(NSAttributedString(string: "末", attributes: italic))
        let original = codec.encodeToAppleNotesHTML(attributedString: source, fallbackTitle: "")
        let imported = codec.decodeToAttributedString(content: makeContent(html: original), tokens: view.typography.tokens,
                                                      baseFontSize: view.typography.baseFontSize)
        storage.setAttributedString(imported)
        let range = NSRange(location: 1, length: storage.length - 2)
        view.setSelectedRange(range)
        func html() -> String { codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "") }
        let initial = html()
        #expect(initial == original)
        let undo = try #require(view.undoManager)
        undo.removeAllActions()
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        FormattingCommands.toggleBold(in: view, typography: view.typography)
        undo.endUndoGrouping()
        let edited = html()
        #expect(initial != edited)
        view.typography = NoteTypography(tokens: view.typography.tokens, baseFontSize: 21)
        view.typography.restyle(storage)
        #expect(html() == edited)
        undo.undo()
        #expect(html() == initial)
        undo.redo()
        #expect(html() == edited)
        #expect(storage.string == source.string)
        for i in 0..<storage.length {
            let attrs = storage.attributes(at: i, effectiveRange: nil)
            let traits = NoteTypography.inlineTraits(in: attrs)
            #expect(traits.contains(.italicFontMask) == (attrs[.noteImportedItalic] == nil))
            #expect(traits.contains(.boldFontMask) == NSLocationInRange(i, range))
            #expect((attrs[.link] as? URL) == (source.attribute(.link, at: i, effectiveRange: nil) as? URL))
            #expect((attrs[.underlineStyle] as? Int) == (source.attribute(.underlineStyle, at: i, effectiveRange: nil) as? Int))
        }
    }

    @Test("FormattingCommands bold toggle and NoteTypography restyle preserve bold traits")
    @MainActor
    func boldToggleAndRestylePreservation() {
        let lightTokens = PaperTheme().surfaceTokens(for: .yellow, isDarkAppearance: false)
        let darkTokens = PaperTheme().surfaceTokens(for: .sky, isDarkAppearance: true)
        let lightTypography = NoteTypography(tokens: lightTokens, baseFontSize: 14)
        let darkTypography = NoteTypography(tokens: darkTokens, baseFontSize: 17)

        let textView = RichNoteNSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        textView.typography = lightTypography
        textView.isEditable = true
        textView.textStorage?.setAttributedString(
            NSAttributedString(string: "Hello World", attributes: lightTypography.attributes(for: .body))
        )
        textView.setSelectedRange(NSRange(location: 0, length: 5))

        FormattingCommands.toggleBold(in: textView, typography: lightTypography)
        let boldFont = textView.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        #expect(boldFont.map { NSFontManager.shared.traits(of: $0).contains(.boldFontMask) } == true)

        if let storage = textView.textStorage {
            darkTypography.restyle(storage)
        }
        let restyledBoldFont = textView.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        #expect(restyledBoldFont?.pointSize == 17)
        #expect(restyledBoldFont.map { NSFontManager.shared.traits(of: $0).contains(.boldFontMask) } == true)

        FormattingCommands.toggleBold(in: textView, typography: darkTypography)
        let unboldFont = textView.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        #expect(unboldFont.map { NSFontManager.shared.traits(of: $0).contains(.boldFontMask) } == false)
    }

    @Test("RichNoteNSTextView expands line-start triggers and continues/exits lists on Return")
    @MainActor
    func richNoteTextViewInteractiveTriggers() {
        let tokens = PaperTheme().surfaceTokens(for: .yellow, isDarkAppearance: false)
        let typography = NoteTypography(tokens: tokens, baseFontSize: 14)
        let textView = RichNoteNSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        textView.typography = typography
        textView.isEditable = true

        textView.insertText("*", replacementRange: NSRange(location: NSNotFound, length: 0))
        textView.insertText(" ", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(textView.string == "– ")

        textView.insertText("测试任务", replacementRange: NSRange(location: NSNotFound, length: 0))
        textView.insertNewline(nil)
        #expect(textView.string == "– 测试任务\n– ")

        textView.insertNewline(nil)
        #expect(textView.string == "– 测试任务\n")
    }

    @Test("Return never erases a literal number or silently renumbers an identifier")
    @MainActor
    func literalIdentifierOnReturn() throws {
        let view = RichNoteNSTextView(usingTextLayoutManager: true)
        view.isRichText = true
        view.isEditable = true
        let storage = try #require(view.textStorage)
        let coordinator = RichNoteTextViewCoordinator()
        coordinator.textView = view
        view.delegate = coordinator
        storage.delegate = coordinator
        for source in ["009. ", "00. 订单", "1234567. ", "9223372036854775807. "] {
            storage.setAttributedString(NSAttributedString(string: source, attributes: view.typography.attributes()))
            view.setSelectedRange(NSRange(location: storage.length, length: 0))
            let style = try #require(storage.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
            #expect(style.headIndent == 0)
            #expect(FormattingCommands.selectableBlockStyle(in: view) == .body)
            #expect(MarkdownInputRules.matchLinePrefixTrigger(lineUpToCursor: source) == nil)
            view.insertNewline(nil)
            #expect(view.string == source + "\n")
        }
    }

    @Test("Numbered or bulleted titles and styled prefixes retain their content and links after a save")
    @MainActor
    func preservedListLookalikes() throws {
        let codec = AppleNotesHTMLCodec()
        let tokens = PaperTheme().surfaceTokens(for: .yellow, isDarkAppearance: false)
        func decode(_ html: String) -> NSAttributedString {
            codec.decodeToAttributedString(content: makeContent(html: html), tokens: tokens, baseFontSize: 15)
        }
        let view = RichNoteNSTextView(usingTextLayoutManager: true)
        view.isRichText = true
        view.isEditable = true
        let storage = try #require(view.textStorage)
        for marker in ["1. ", "• "] {
            for literal in ["<h1>\(marker)</h1>", "<code>\(marker)</code>", "<a href=\"https://example.org\">\(marker)</a>"] {
                storage.setAttributedString(decode(literal))
                view.setSelectedRange(NSRange(location: storage.length, length: 0))
                view.insertNewline(nil)
                #expect(view.string == marker + "\n")
            }
            for tag in ["h1", "h2"] {
                let html = "<div><\(tag)>\(marker)标题</\(tag)></div>"
                #expect(codec.encodeToAppleNotesHTML(attributedString: decode(html), fallbackTitle: "") == html)
            }
            let url = try #require(URL(string: "https://example.org/list?x=1&y=2"))
            let label = "<a href=\"https://example.org/list?x=1&amp;y=2\">\(marker)</a>"
            for inline in [label, "<s>\(marker)</s>", "<b>\(marker)</b>", "<code>\(marker)</code>"] {
                let html = "<div>\(inline)正文</div>"
                let output = codec.encodeToAppleNotesHTML(attributedString: decode(html), fallbackTitle: "")
                #expect(output == html)
                if inline == label {
                    #expect(decode(output).attribute(.link, at: 0, effectiveRange: nil) as? URL == url)
                }
            }
        }
    }

    @Test("Raw comparisons and spacing around inline tags survive both editor and history decoding")
    @MainActor
    func literalComparisonsAndInlineSpacing() {
        let tokens = PaperTheme().surfaceTokens(for: .sky, isDarkAppearance: false)
        let codec = AppleNotesHTMLCodec()
        for (html, expected) in [
            ("<div>1 < 2 且 3 > 0</div>", "1 < 2 且 3 > 0"),
            ("<div>目标<br>2 < 3</div><div>终点</div>", "目标\n2 < 3\n终点"),
            ("<div>A<B</div><div>第二行</div>", "A<B\n第二行"),
            ("<div>foo\n   <i>bar</i> baz</div>", "foo bar baz"),
            ("<div><b>word\n</b>wrap</div>", "word wrap"),
            ("<div>\n     <i>first\n</i>\n</div>\n<div>第二行</div>", "first\n第二行"),
            ("<div>left\n<span>\n  </span>\nright</div>", "left right")
        ] {
            let decoded = codec.decodeToAttributedString(content: makeContent(html: html), tokens: tokens, baseFontSize: 15)
            #expect(decoded.string == expected)
            #expect(AppleNotesHTMLCodec.historyText(in: html).text == expected)
        }
        let source = NSAttributedString(string: "a\u{0085}b\u{2028}c\r\nd\n")
        let output = codec.encodeToAppleNotesHTML(attributedString: source, fallbackTitle: "")
        // Notes preserves the soft separator, unlike NEL and CRLF.
        #expect(AppleNotesHTMLCodec.historyText(in: output).text == "a\nb\u{2028}c\nd\n")
        for prefix in ["2 < 3", "x < y shouldn't", "2 < 3 don't", "x<y shouldn't"] {
            let data = makeContent(html: "<div>\(prefix)<table><tr><td>表格</td></tr></table></div>")
            #expect(codec.inspectSafety(of: data) == .readOnly(.complexHTML(tags: ["table"])))
            #expect(AppleNotesHTMLCodec.historyText(in: data.htmlBody).text.hasPrefix(prefix))
        }
    }

    @Test("Literal checkmarks never dim text when Notes collapses separator markup")
    @MainActor
    func completedNotesSeparators() {
        let codec = AppleNotesHTMLCodec()
        let tokens = PaperTheme().surfaceTokens(for: .yellow, isDarkAppearance: false)
        for separator in ["\u{2028}", "\u{2029}"] {
            let text = "☑ 已办" + separator + "☐ 待办" + separator + "☑ 完成"
            let html = separator == "\u{2028}" ? "<div>☑ 已办<br>☐ 待办<br>☑ 完成<br></div>\n"
                : "<div>☑ 已办<br></div>\n<div>☐ 待办<br></div>\n<div>☑ 完成<br></div>\n"
            let note = NoteContent(id: NoteID("breaks"), title: "", htmlBody: html, plainText: text + "\n",
                                   attachmentCount: 0, isLocked: false, modifiedAt: .now)
            let document = codec.decodeToAttributedString(content: note, tokens: tokens, baseFontSize: 15)
            #expect(document.string == text)
            for word in ["已办", "待办", "完成"] {
                let start = (document.string as NSString).range(of: word).location
                #expect(document.attribute(.strikethroughStyle, at: start, effectiveRange: nil) == nil)
                #expect(document.attribute(.foregroundColor, at: start, effectiveRange: nil) as? NSColor == tokens.primaryText.nsColor)
            }
            let output = codec.encodeToAppleNotesHTML(attributedString: document, fallbackTitle: "")
            #expect(!output.contains("<s>"))
            #expect(AppleNotesHTMLCodec.historyText(in: output).text == text)
        }
    }

    @Test("HTML preserves skipped numbering, leading zeros, combining marks and joined emoji")
    @MainActor
    func literalTextRoundTrip() {
        let codec = AppleNotesHTMLCodec()
        let tokens = PaperTheme().surfaceTokens(for: .yellow, isDarkAppearance: false)
        func decode(_ html: String) -> String {
            codec.decodeToAttributedString(content: makeContent(html: html), tokens: tokens, baseFontSize: 15).string
        }
        for source in [
            "2026. 会议\n09. 项目\n1. 一\n2. 二\n4. 四\n3. 三\n• 项目\n1. 新列表",
            "☐ mixed 👩🏽‍💻\n☑ 电影 🍿\n日文 か\u{3099}\n\n",
            "32\u{00A0}GB   24\u{202F}mm\n  \u{00A0}日文",
            "  \n    ", "\u{0301}a\n\u{200D}B", "<\u{338} &\u{301} >\u{338} 🐦‍🔥"
        ] {
            let html = codec.encodeToAppleNotesHTML(attributedString: NSAttributedString(string: source), fallbackTitle: "")
            #expect(decode(html) == source)
        }
        #expect(decode("<ol start=\"9\"><li>甲</li><li value=\"42\">乙</li><li>丙</li></ol>") == "9. 甲\n42. 乙\n43. 丙")
        #expect(decode("<div>\n  32&#160;GB&nbsp;&nbsp;大小\n</div>") == "32\u{00A0}GB  大小")
        #expect(MarkdownInputRules.matchLinePrefixTrigger(lineUpToCursor: "009. ") == nil)
        #expect(codec.inspectSafety(of: makeContent(html: "<li DATA-CHECKED \n = 'true'>正文</li>")) == .readOnly(.complexHTML(tags: ["checklist"])))
    }

    @Test("Find steps keep passive and active colors separate and invalidate UTF-16 offsets on edit")
    @MainActor
    func cachedFindNavigation() async throws {
        let view = RichNoteNSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        let coordinator = RichNoteTextViewCoordinator()
        coordinator.textView = view
        view.delegate = coordinator
        let storage = try #require(view.textStorage)
        storage.delegate = coordinator
        let original = "🍇 Café 日本語 ＣＡＦＥ " + String(repeating: "中", count: 8_200)
        storage.setAttributedString(NSAttributedString(string: original, attributes: view.typography.attributes()))
        let manager = try #require(view.layoutManager)
        func search(_ index: Int) {
            coordinator.updateFindHighlights(query: "cafe", activeMatchIndex: index, scrollToActiveMatch: false)
        }
        func alpha(_ range: NSRange) -> CGFloat? {
            (manager.temporaryAttribute(.backgroundColor, atCharacterIndex: range.location, effectiveRange: nil) as? NSColor)?.alphaComponent
        }
        search(0)
        let hits = coordinator.lastReportedMatches
        try #require(hits.count == 2)
        #expect(hits[0].location == 3)
        #expect(alpha(hits[0]) == 0.50)
        search(1)
        #expect(alpha(hits[0]) == 0.24)
        #expect(alpha(hits[1]) == 0.50)
        #expect(storage.attribute(.backgroundColor, at: 3, effectiveRange: nil) == nil)
        // Changing the query or stepping before the coalesced refresh fires must use new ranges.
        view.insertText("🌱", replacementRange: NSRange(location: 0, length: 0))
        search(0)
        #expect(coordinator.lastReportedMatches.map(\.location) == hits.map { $0.location + 2 })
        view.insertText("cafe ", replacementRange: NSRange(location: 0, length: 0))
        try await Task.sleep(for: .milliseconds(200))
        #expect(coordinator.lastReportedMatches.count == 3)
        coordinator.updateFindHighlights(query: "", activeMatchIndex: 0)
        #expect(coordinator.lastReportedMatches.isEmpty)
        #expect(alpha(NSRange(location: 0, length: 4)) == nil)
    }

    @Test("Opening, searching, hit testing and composing stay on TextKit 2 without changing the saved text")
    @MainActor
    func nativeEditorLayout() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 50, y: 60, width: 310, height: 210),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = RichNoteNSTextView(frame: window.frame)
        window.contentView = view
        view.textContainerInset = NoteTypography.textInset
        view.isRichText = true
        let coordinator = RichNoteTextViewCoordinator()
        coordinator.textView = view
        view.delegate = coordinator
        let storage = try #require(view.textStorage)
        storage.delegate = coordinator
        let original = "☐ Café 👨‍👨‍👧‍👦 ＣＡＦＥ\n" + String(repeating: "☑ 已完成\n", count: 1_500)
        storage.setAttributedString(NSAttributedString(string: original, attributes: view.typography.attributes()))
        let manager = try #require(view.textLayoutManager)
        let content = try #require(manager.textContentManager)
        coordinator.updateFindHighlights(query: "", activeMatchIndex: 0)
        try #require(view.textLayoutManager === manager)
        let box = view.firstRect(forCharacterRange: NSRange(location: 0, length: 1), actualRange: nil)
        let check = view.convert(window.convertPoint(fromScreen: CGPoint(x: box.midX, y: box.midY)), from: nil)
        #expect(view.characterIndexAtPoint(check) == 0)
        #expect(view.characterIndexAtPoint(CGPoint(x: 0, y: check.y)) == nil)
        func highlights() -> [Int: CGFloat] {
            var found = [Int: CGFloat]()
            manager.enumerateRenderingAttributes(from: content.documentRange.location, reverse: false) { _, attrs, range in
                if let color = attrs[.backgroundColor] as? NSColor {
                    found[content.offset(from: content.documentRange.location, to: range.location)] = color.alphaComponent
                }
                return true
            }
            return found
        }
        coordinator.updateFindHighlights(query: "cafe", activeMatchIndex: 0, scrollToActiveMatch: false)
        let hits = coordinator.lastReportedMatches
        try #require(hits.count == 2)
        #expect(highlights() == [hits[0].location: 0.50, hits[1].location: 0.24])
        coordinator.updateFindHighlights(query: "cafe", activeMatchIndex: 1, scrollToActiveMatch: false)
        #expect(highlights() == [hits[0].location: 0.24, hits[1].location: 0.50])
        #expect(storage.attribute(.backgroundColor, at: hits[0].location, effectiveRange: nil) == nil)
        view.setMarkedText("かな", selectedRange: NSRange(location: 2, length: 0), replacementRange: hits[1])
        coordinator.updateFindHighlights(query: "", activeMatchIndex: 0)
        #expect(highlights().isEmpty)
        #expect(view.textLayoutManager === manager)
        #expect(view.hasMarkedText())
        #expect(view.committedSnapshot()?.string == original)
        view.insertText("仮名", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(view.string == original.replacingOccurrences(of: "ＣＡＦＥ", with: "仮名"))
    }

    @Test("Long searches decorate the current viewport, follow jumps and clear during composition", arguments: ["\n", " "])
    @MainActor
    func viewportFindHighlights(separator: String) throws {
        _ = NSApplication.shared
        let rect = NSRect(x: 40, y: 80, width: 320, height: 240)
        let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let scroll = NSScrollView(frame: rect)
        window.contentView = scroll
        let view = RichNoteNSTextView(frame: scroll.bounds)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.textContainer?.widthTracksTextView = true
        scroll.documentView = view
        let coordinator = RichNoteTextViewCoordinator()
        coordinator.textView = view
        view.delegate = coordinator
        view.textStorage?.delegate = coordinator
        let original = String(repeating: "🍇 Café こんにちは" + separator, count: 800)
        view.string = original
        let layout = try #require(view.textLayoutManager)
        let content = try #require(layout.textContentManager)
        func colors() -> [Int: CGFloat] {
            scroll.layoutSubtreeIfNeeded()
            var result = [Int: CGFloat]()
            let start = content.documentRange.location
            layout.enumerateRenderingAttributes(from: start, reverse: false) { _, attributes, range in
                if let color = attributes[.backgroundColor] as? NSColor {
                    result[content.offset(from: start, to: range.location)] = color.alphaComponent
                }
                return true
            }
            return result
        }
        coordinator.updateFindHighlights(query: "cafe", activeMatchIndex: 0, scrollToActiveMatch: false)
        let hits = coordinator.lastReportedMatches
        try #require(hits.count == 800)
        for index in [0, 401, 799, 1] {
            coordinator.updateFindHighlights(query: "cafe", activeMatchIndex: index)
            let rendered = colors()
            #expect(rendered.count < hits.count / 2)
            #expect(rendered[hits[index].location] == 0.50)
        }
        view.scrollRangeToVisible(hits[610])
        #expect(colors()[hits[610].location] == 0.24)
        view.setMarkedText("かな", selectedRange: NSRange(location: 2, length: 0), replacementRange: hits[610])
        coordinator.updateFindHighlights(query: "", activeMatchIndex: 0)
        #expect(colors().isEmpty && coordinator.lastReportedMatches.isEmpty)
        #expect(view.hasMarkedText() && view.textLayoutManager === layout)
        #expect(view.committedSnapshot()?.string == original)
        view.unmarkText()

        // Replace the long document while TextKit still has its last page.
        view.scrollRangeToVisible(NSRange(location: view.string.utf16.count, length: 0))
        scroll.layoutSubtreeIfNeeded()
        view.string = String(repeating: "Café ", count: 300)
        coordinator.updateFindHighlights(query: "cafe", activeMatchIndex: 0, forceReport: true)
        #expect(coordinator.lastReportedMatches.count == 300)
        #expect(colors()[0] == 0.50)
    }

    @Test("Pasting mixed-format text keeps Unicode and list wrapping without importing foreign styles")
    @MainActor
    func plainPaste() throws {
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        let original = "• 读书 Café 🏔️\n☐ 旅行 👩‍🚀\n1. 行程\n• カフェ"
        clipboard.declareTypes([.html, .string], owner: nil)
        #expect(clipboard.setString("<h1>网页标题</h1>", forType: .html))
        #expect(clipboard.setString(original, forType: .string))
        let view = RichNoteNSTextView(frame: NSRect(x: 0, y: 0, width: 240, height: 160))
        view.isRichText = true
        view.typingAttributes = view.typography.attributes()
        let coordinator = RichNoteTextViewCoordinator()
        coordinator.textView = view
        view.delegate = coordinator
        let storage = try #require(view.textStorage)
        storage.delegate = coordinator
        try #require(view.readSelection(from: clipboard))
        #expect(view.string == original)
        let middle = (original as NSString).range(of: "旅行").location
        for index in [0, middle, storage.length - 1] {
            let paragraph = try #require(storage.attribute(.paragraphStyle, at: index, effectiveRange: nil) as? NSParagraphStyle)
            #expect(paragraph.headIndent == 0)
        }
        let number = (original as NSString).range(of: "行程").location
        let list = try #require(storage.attribute(.paragraphStyle, at: number, effectiveRange: nil) as? NSParagraphStyle)
        #expect(list.headIndent > 0)
        let html = AppleNotesHTMLCodec().encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "")
        #expect(html.contains("<ol>") && !html.contains("<ul"))
        #expect(html.contains("<div>• カフェ</div>"))
    }

    @Test("Editing literal checkmarks supports undo and redo without damaging nearby emoji")
    @MainActor
    func undoSymbolEdits() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 260),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = RichNoteNSTextView(frame: window.frame)
        window.contentView = view
        view.allowsUndo = true
        view.isRichText = true
        let body = "快速编辑🐛\n待办"
        view.textStorage?.setAttributedString(NSAttributedString(string: "☐ " + body, attributes: view.typography.attributes()))
        let undo = try #require(view.undoManager)
        undo.removeAllActions()
        undo.groupsByEvent = false
        view.setSelectedRange(NSRange(location: 0, length: 1))
        undo.beginUndoGrouping()
        view.insertText("☑", replacementRange: view.selectedRange())
        undo.endUndoGrouping()
        #expect(view.string == "☑ " + body)
        undo.undo()
        #expect(view.string == "☐ " + body)
        undo.redo()
        #expect(view.string == "☑ " + body)
        view.setSelectedRange(NSRange(location: 0, length: 2))
        undo.beginUndoGrouping()
        view.deleteBackward(nil)
        undo.endUndoGrouping()
        #expect(view.string == body)
        undo.undo()
        #expect(view.string == "☑ " + body)
        #expect(view.textStorage?.attribute(.strikethroughStyle, at: 2, effectiveRange: nil) == nil)
        undo.redo()
        #expect(view.string == body)
    }

    @Test("Replacing a document during IME composition does not publish a user edit or composition callback")
    @MainActor
    func replacingMarkedDocument() throws {
        let view = RichNoteNSTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        let coordinator = RichNoteTextViewCoordinator()
        coordinator.textView = view
        view.delegate = coordinator
        let original = NoteID("A")
        let next = NoteID("B")
        coordinator.installDocument(NSAttributedString(string: "已确认"), in: view, for: original, version: 1)
        var composition: [Bool] = []
        var edits = 0
        var previous: String?
        view.onCompositionStateChanged = { composition.append($0) }
        coordinator.onTextEdited = { edits += 1 }
        coordinator.onWillReplaceDocument = { id, editor in
            #expect(id == original)
            previous = editor.committedSnapshot()?.string
        }
        let caret = NSRange(location: 2, length: 0)
        view.setMarkedText("かな", selectedRange: caret, replacementRange: NSRange(location: 1, length: 2))
        try #require(view.hasMarkedText() && composition.last == true)
        composition.removeAll()
        coordinator.installDocument(NSAttributedString(string: "下一张"), in: view, for: next, version: 2)
        #expect(previous == "已确认")
        #expect(!view.hasMarkedText() && view.string == "下一张")
        #expect(composition.isEmpty && edits == 0)

        view.setMarkedText("候选", selectedRange: caret, replacementRange: NSRange(location: 0, length: 0))
        #expect(composition.last == true)
        view.insertText("新", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(composition.last == false && edits > 0)
        #expect(coordinator.snapshot(for: next)?.string == "新下一张")
    }

    @Test("Switch and dismantle during the edit debounce save only committed text to the correct note")
    @MainActor
    func switchAndDismantleDuringComposition() async throws {
        struct EditorHost: View {
            let id: NoteID?
            let environment: AppEnvironment
            var body: some View {
                if let id { NoteEditorView(noteID: id).withAppEnvironment(environment) }
            }
        }
        _ = NSApplication.shared
        let suite = "editor-switch.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let backend = MockNoteBackend(beforeCreateDelivery: { _ in for await _ in gate { break } })
        let env = AppEnvironment(appSettings: AppSettings(defaults: defaults), backend: backend, metadataStore: InMemoryMetadataStore())
        let store = env.workspaceStore
        await store.refreshPermission()
        await store.loadFolders()
        await store.switchWorkspace(to: MockNoteBackend.sampleWorkspaceFolderID)
        let a = NoteID("mock://note/1")
        let b = NoteID("mock://note/2")
        let originalB = try await backend.fetchNoteContent(id: b)
        let window = editorTestWindow(width: 450, height: 315)
        defer { window.close() }
        let host = NSHostingView(rootView: EditorHost(id: a, environment: env))
        host.sizingOptions = []
        window.contentView = host
        window.orderFrontRegardless()
        func editor(containing target: String) async throws -> RichNoteNSTextView {
            for _ in 0..<100 {
                if let editor = mountedEditor(in: host), editor.string.contains(target) { return editor }
                try await Task.sleep(for: .milliseconds(15))
            }
            throw CancellationError()
        }
        let first = try await editor(containing: "清单")
        first.insertText("首字😀", replacementRange: NSRange(location: 0, length: 0))
        host.rootView = EditorHost(id: b, environment: env)
        window.displayIfNeeded()
        let second = try await editor(containing: "咖啡")
        await store.flushSave(noteID: a)
        let afterA = try await backend.fetchNoteContent(id: a)
        let afterB = try await backend.fetchNoteContent(id: b)
        #expect(afterA.htmlBody.contains("首字😀"))
        #expect(afterB == originalB)
        #expect(second.undoManager?.canUndo != true)

        second.insertText("新输入", replacementRange: NSRange(location: 0, length: 0))
        second.setMarkedText("かな", selectedRange: NSRange(location: 2, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        try await Task.sleep(for: .milliseconds(210))
        await store.flushSave(noteID: b)
        let provisional = try await backend.fetchNoteContent(id: b)
        #expect(!provisional.htmlBody.contains("かな"))
        second.insertText("仮名", replacementRange: NSRange(location: NSNotFound, length: 0))
        second.insertText("关闭前", replacementRange: NSRange(location: 0, length: 0))
        second.setMarkedText("まだ", selectedRange: NSRange(location: 2, length: 0),
                             replacementRange: NSRange(location: 3, length: 3))
        host.rootView = EditorHost(id: nil, environment: env)
        window.displayIfNeeded()
        try await Task.sleep(for: .milliseconds(170))
        await store.flushSave(noteID: b)
        let closed = try await backend.fetchNoteContent(id: b)
        #expect(closed.htmlBody.contains("关闭前新输入仮名"))
        #expect(!closed.htmlBody.contains("まだ"))

        // Promote synchronously during composition. Exercise the gap between
        // updateNSView receiving the real ID and the SwiftUI load task resuming.
        let draft = try #require(store.beginOptimisticNoteCreation(title: "草稿"))
        host.rootView = EditorHost(id: draft.id, environment: env)
        window.displayIfNeeded()
        let composing = try await editor(containing: "草稿")
        composing.insertText("前", replacementRange: NSRange(location: 0, length: 0))
        let active = NSRange(location: NSNotFound, length: 0)
        let caret = NSRange(location: 2, length: 0)
        composing.setMarkedText("候选", selectedRange: caret, replacementRange: active)
        let coordinator = try #require(composing.delegate as? RichNoteTextViewCoordinator)
        defer { store.onDraftNotePromoted = nil }
        store.onDraftNotePromoted = { old, real in
            #expect(old == draft.id)
            // The registration still captures the draft ID. Replay the native
            // adoption before SwiftUI has replaced its old committer closure.
            composing.insertText("转正", replacementRange: active)
            coordinator.lastAppliedNoteID = real
            store.commitPendingEditorEdits(for: real)
            #expect(store.cachedNoteContent(for: real)?.plainText.contains("前转正草稿") == true)
            composing.setMarkedText("候选", selectedRange: caret, replacementRange: active)
            host.rootView = EditorHost(id: real, environment: env)
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            composing.insertText("确定", replacementRange: active)
            composing.setMarkedText("未选", selectedRange: caret, replacementRange: active)
            store.commitPendingEditorEdits(for: real)
            host.rootView = EditorHost(id: a, environment: env)
            window.displayIfNeeded()
        }
        release.finish()
        let realID = try #require(await store.awaitDraftResolution(for: draft.id))
        _ = try await editor(containing: "首字😀")
        await store.flushSave(noteID: realID)
        let newNote = try await backend.fetchNoteContent(id: realID)
        #expect(newNote.plainText.contains("前转正确定草稿"))
        #expect(!newNote.htmlBody.contains("候选") && !newNote.htmlBody.contains("未选"))
        #expect(try await backend.fetchNoteContent(id: a) == afterA)
    }

    @Test("Promotion adopts the live editor while a genuinely different backend body still reloads",
          arguments: ["typing", "normalized", "external"])
    @MainActor
    func promotionKeepsNativeDocument(_ route: String) async throws {
        _ = NSApplication.shared
        let suite = "editor-promotion.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (started, publish) = AsyncStream<NoteID>.makeStream()
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let backend = MockNoteBackend(beforeCreateDelivery: { id in
            publish.yield(id)
            publish.finish()
            for await _ in gate { break }
        })
        let env = AppEnvironment(appSettings: AppSettings(defaults: defaults), backend: backend,
                                 metadataStore: InMemoryMetadataStore())
        let store = env.workspaceStore
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        if route == "normalized" { await backend.normalizeNextWrite(to: "<div><br></div>\n") }
        let draft = try #require(store.beginOptimisticNoteCreation())
        var iterator = started.makeAsyncIterator()
        let real = try #require(await iterator.next())
        let window = editorTestWindow(width: 450, height: 315)
        defer { store.onDraftNotePromoted = nil; window.close() }
        func page(_ id: NoteID) -> some View {
            NoteEditorView(noteID: id, initialContent: store.cachedNoteContent(for: id),
                           initialTokens: PaperTheme().surfaceTokens(for: .yellow, isDarkAppearance: false))
                .withAppEnvironment(env)
        }
        let host = NSHostingView(rootView: page(draft.id))
        host.sizingOptions = []
        window.contentView = host
        window.orderFrontRegardless()
        for _ in 0..<80 where mountedEditor(in: host) == nil { try await Task.sleep(for: .milliseconds(10)) }
        let view = try #require(mountedEditor(in: host))
        let coordinator = try #require(view.delegate as? RichNoteTextViewCoordinator)
        let version = coordinator.lastAppliedDocumentVersion
        if route == "typing" {
            view.insertText("初稿保留", replacementRange: NSRange(location: 0, length: 0))
            view.setSelectedRange(NSRange(location: 1, length: 2))
            try await Task.sleep(for: .milliseconds(180))
            try #require(view.undoManager?.canUndo == true)
        } else if route == "normalized" {
            FormattingCommands.setBlockStyle(.heading, in: view, typography: view.typography)
        } else {
            let initial = try await backend.fetchNoteContent(id: real)
            await backend.simulateExternalEdit(id: real, htmlBody: "<div>外部修改</div>", plainText: "外部修改",
                                               modifiedAt: initial.modifiedAt)
        }
        store.onDraftNotePromoted = { _, confirmed in
            host.rootView = page(confirmed)
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
        }
        release.finish()
        try #require(await store.awaitDraftResolution(for: draft.id) == real)
        for _ in 0..<80 {
            if coordinator.lastAppliedNoteID == real && (route != "external" || view.string == "外部修改") { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(60))
        #expect(mountedEditor(in: host) === view && coordinator.lastAppliedNoteID == real)
        switch route {
        case "typing":
            #expect(coordinator.lastAppliedDocumentVersion == version)
            #expect(view.selectedRange() == NSRange(location: 1, length: 2))
            #expect(view.undoManager?.canUndo == true)
            await store.flushSave(noteID: real)
            #expect(try await backend.fetchNoteContent(id: real).plainText == "初稿保留")
        case "normalized":
            #expect(coordinator.lastAppliedDocumentVersion == version)
            #expect(view.typingAttributes[.noteBlockStyle] as? String == NoteBlockStyle.heading.rawValue)
        default:
            #expect(view.string == "外部修改")
            #expect(coordinator.lastAppliedDocumentVersion > version)
        }
    }

    @Test("A promotion restyles the live text and caret in the same frame as a font and theme change")
    @MainActor
    func promotionRestylesLiveText() async throws {
        let (settings, clearSettings) = try makeTestSettings()
        defer { clearSettings() }
        let draft = NoteID.newDraft(), real = NoteID("real")
        var editor: RichNoteTextViewCoordinator?
        func page(_ id: NoteID, size: Double, dark: Bool) -> some View {
            let tokens = PaperTheme().surfaceTokens(for: .yellow, isDarkAppearance: dark)
            let type = NoteTypography(tokens: tokens, baseFontSize: size)
            return RichNoteTextView(
                noteID: id, promotedFromNoteID: id == real ? draft : nil,
                attributedText: NSAttributedString(string: "正文", attributes: type.attributes()),
                documentVersion: 1, isEditable: true, tokens: tokens, baseFontSize: size,
                findQuery: "", activeFindMatchIndex: 0, focusRestoreToken: 0, onTextEdited: {},
                onWillReplaceDocument: nil, onRegisterEditor: { editor = $0 }, onMatchesUpdated: { _ in },
                onRequestFind: {}, onAdjustFontSize: { _ in }, onCompositionStateChanged: { _ in }
            ).environment(settings)
        }
        let host = NSHostingView(rootView: page(draft, size: 14, dark: false))
        let window = editorTestWindow(width: 300, height: 220)
        defer { window.close() }
        window.contentView = host
        window.orderFrontRegardless()
        for _ in 0..<80 where editor == nil { try await Task.sleep(for: .milliseconds(10)) }
        let view = try #require(editor?.textView)
        view.setSelectedRange(NSRange(location: 0, length: 2))
        host.rootView = page(real, size: 22, dark: true)
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        #expect(editor?.lastAppliedNoteID == real)
        #expect(editor?.lastAppliedFontSize == 22)
        #expect(editor?.lastAppliedTokens == PaperTheme().surfaceTokens(for: .yellow, isDarkAppearance: true))
        #expect((view.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.pointSize == 22)
        #expect(view.selectedRange() == NSRange(location: 0, length: 2))
    }

    @Test("A delayed note change cannot re-drain the editor already adopted by the load task")
    @MainActor
    func noteSwitchHasOneOwner() {
        let box = NoteEditorDebounceBox()
        let first = NoteID("a"), next = NoteID("b")
        #expect(box.switchSource(to: next, fallback: first) == first)
        box.activeNoteID = first
        #expect(box.switchSource(to: next) == first)
        box.activeNoteID = next
        #expect(box.switchSource(to: next, fallback: first) == nil)
        #expect(box.switchSource(to: next) == nil)
    }

    @Test("Successful retry clears only the matching read failure")
    @MainActor
    func recoveredReadError() async throws {
        let suite = "editor-retry.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let backend = MockNoteBackend()
        let env = AppEnvironment(appSettings: AppSettings(defaults: defaults), backend: backend,
                                 metadataStore: InMemoryMetadataStore())
        let store = env.workspaceStore
        let id = NoteID("mock://note/1"), other = NoteID("mock://note/2")
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        await backend.setPermissionState(.denied)
        await #expect(throws: NoteBackendError.self) { try await store.loadNoteContent(id: id) }
        let previous = try #require(store.lastLoadErrorRevision)
        #expect(!store.clearRecoveredLoadError(for: other, revision: previous))
        #expect(store.lastErrorNoteID == id)
        await #expect(throws: NoteBackendError.self) { try await store.loadNoteContent(id: id) }
        #expect(!store.clearRecoveredLoadError(for: id, revision: previous))
        #expect(store.lastErrorNoteID == id)
        let latest = try #require(store.lastLoadErrorRevision)
        await backend.setPermissionState(.authorized)
        _ = try await store.loadNoteContent(id: id)
        #expect(store.clearRecoveredLoadError(for: id, revision: latest))
        #expect(store.lastErrorNoteID == nil && store.lastErrorMessage == nil)
    }

    @Test("An uncached tab opened during a rejected delete loads the remote page without another click")
    @MainActor
    func openDuringDelete() async throws {
        _ = NSApplication.shared
        let suite = "editor-pending-delete.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let (gate, release) = AsyncStream<Void>.makeStream()
        let (reads, signal) = AsyncStream<Void>.makeStream()
        defer { signal.finish(); release.finish() }
        let backend = MockNoteBackend(beforeRead: {
            signal.yield()
            for await _ in gate { break }
        })
        let env = AppEnvironment(appSettings: AppSettings(defaults: defaults), backend: backend,
                                 metadataStore: InMemoryMetadataStore())
        let store = env.workspaceStore
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let id = NoteID("mock://note/1")
        let deletion = Task {
            defer { signal.finish() }
            try await store.deleteNote(id: id)
        }
        for await _ in reads { break }
        try #require(store.isRemovingNote(id))
        let host = NSHostingView(rootView: NoteEditorView(noteID: id).withAppEnvironment(env))
        host.sizingOptions = []
        let window = editorTestWindow(width: 440, height: 325, hosting: host)
        defer { window.close() }
        let limit = ContinuousClock.now + .seconds(3)
        while !store.hasOpenEditors && ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) }
        try #require(store.hasOpenEditors && mountedEditor(in: host) == nil)
        await backend.simulateExternalEdit(id: id, htmlBody: "<div>remote R2</div>", plainText: "remote R2",
                                           modifiedAt: Date().addingTimeInterval(20))
        release.finish()
        await #expect(throws: NoteBackendError.self) { try await deletion.value }
        while mountedEditor(in: host) == nil && ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) }
        let displayed = try #require(mountedEditor(in: host))
        #expect(displayed.string.contains("remote R2"))
        #expect(store.lastErrorMessage?.contains(expectedCopy("已取消删除", "Deletion canceled")) == true)
        #expect(store.conflictedDrafts[id] == nil)
    }

    // MARK: - Helper

    private func makeContent(
        html: String,
        plainText: String = "",
        attachmentCount: Int = 0,
        isLocked: Bool = false
    ) -> NoteContent {
        NoteContent(
            id: NoteID("test-note"),
            title: "Test",
            htmlBody: html,
            plainText: plainText,
            attachmentCount: attachmentCount,
            isLocked: isLocked,
            modifiedAt: Date()
        )
    }
}
