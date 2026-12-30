import AppKit
import Testing
@testable import StickyNote

@Suite("Paragraph editing and character integrity")
@MainActor
struct NoteParagraphTests {
    private let tokens = PaperTheme().surfaceTokens(for: .mint, isDarkAppearance: true)
    private let codec = AppleNotesHTMLCodec()

    private func restored(_ html: String) -> NSAttributedString {
        let content = NoteContent(id: NoteID("tester"), title: "", htmlBody: html, plainText: "",
                                  attachmentCount: 0, isLocked: false, modifiedAt: .now)
        return codec.decodeToAttributedString(content: content, tokens: tokens, baseFontSize: 15)
    }

    // Both AppKit delegates are weak. Keep the returned coordinator alive through the last edit.
    private func attachCoordinator(to view: RichNoteNSTextView) throws -> (NSTextStorage, RichNoteTextViewCoordinator) {
        let storage = try #require(view.textStorage)
        let coordinator = RichNoteTextViewCoordinator()
        coordinator.textView = view
        view.delegate = coordinator
        storage.delegate = coordinator
        return (storage, coordinator)
    }

    private func editor(_ text: String) -> RichNoteNSTextView {
        let view = RichNoteNSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 320))
        view.isEditable = true
        view.isRichText = true
        view.typography = NoteTypography(tokens: tokens, baseFontSize: 15)
        view.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: view.typography.attributes()))
        view.typingAttributes = view.typography.attributes()
        return view
    }

    @Test("Read-only numbering preserves native text without inventing ascending labels")
    func customListPreview() {
        let html = "<ol reversed><li>甲</li><li>乙</li></ol>"
        for text in ["", "甲\n乙", "2. 甲\n1. 乙"] {
            let note = NoteContent(id: NoteID("n"), title: "", htmlBody: html, plainText: text,
                                   attachmentCount: 0, isLocked: false, modifiedAt: .now)
            let result = codec.decodeToAttributedString(content: note, tokens: tokens, baseFontSize: 15)
            #expect(result.string == (text.isEmpty ? "甲\n乙" : text))
            #expect(AppleNotesHTMLCodec.historyPreview(in: html, plainText: text) == text)
        }
        #expect(restored("<ol type=1 start=8><li>甲</li><li>乙</li></ol>").string == "8. 甲\n9. 乙")
        #expect(restored("<ol start='&#56;'><li>甲</li><li value='&#x31;2'>乙</li></ol>").string == "8. 甲\n12. 乙")
        #expect(restored("<ol style='list-style: lower-alpha'><li>甲</li><li>乙</li></ol>").string == "甲\n乙")
    }

    @Test("Nested lists stay readable without silently flattening the hierarchy")
    func nestedListProtection() {
        func editable(_ html: String) -> Bool {
            let note = NoteContent(id: NoteID("n"), title: "", htmlBody: html, plainText: "",
                                   attachmentCount: 0, isLocked: false, modifiedAt: .now)
            return codec.inspectSafety(of: note).isEditable
        }
        let nested = "<UL><li>甲<ol start='2'><li>乙</li></ol></li></UL>"
        #expect(!editable(nested))
        #expect(restored(nested).string == "• 甲\n2. 乙")
        #expect(!editable("<ol><li>甲<ul><li><h1><br></h1></li></ul></li></ol>"))
        #expect(editable("<ul><li>甲</li></ul><ol><li>乙</li></ol>"))
        #expect(editable("<ul><li><!-- <ol> --><span title='<UL>'>乙</span></li></ul>"))
    }

    @Test("Native checks keep their state and surrounding lists stay ordinary in the protected preview")
    func nativeCheckPreview() throws {
        let html = "<ul class='Apple&#45;todo-list'><li>甲</li><li data-checked='true'><b>乙</b></li></ul>" +
            "<ul><li>普通</li><li><input type='checkbox' checked/> 丙</li><li data-checked='false'>丁</li></ul>"
        let text = restored(html)
        #expect(text.string == "☐ 甲\n☑ 乙\n• 普通\n☑ 丙\n☐ 丁")
        let index = (text.string as NSString).range(of: "乙").location
        try #require(index != NSNotFound)
        #expect(text.attribute(.strikethroughStyle, at: index, effectiveRange: nil) == nil)
        #expect(NoteTypography.inlineTraits(in: text.attributes(at: index, effectiveRange: nil)).contains(.boldFontMask))
        let struck = restored("<div data-checked=1><s>手动</s></div>")
        try #require(struck.string == "☑ 手动")
        #expect(struck.attribute(.strikethroughStyle, at: 2, effectiveRange: nil) != nil)
        #expect(restored("<div data-checked=1>甲</div><div role=checkbox aria-checked=false>乙</div>").string == "☑ 甲\n☐ 乙")
        #expect(restored("<ul><li aria-checked=mixed>混合</li><li><input type=checkbox>缺省</li></ul>").string == "⊟ 混合\n☐ 缺省")
        #expect(restored("<div>☐ 文本</div><div>☑ 勾选</div>").string == "☐ 文本\n☑ 勾选")
    }

    @Test("Unmarked Notes lists ask the editor for confirmation while explicit native markers cannot be overridden")
    func listReview() {
        func state(_ html: String) -> EditorViewState {
            let content = NoteContent(id: NoteID("test"), title: "", htmlBody: html, plainText: "甲",
                                      attachmentCount: 0, isLocked: false, modifiedAt: .now)
            return .loaded(content, using: codec)
        }
        for html in ["<ul><li>甲</li></ul>", "<UL>\n<LI>甲</LI>\n</UL>"] {
            guard case .readOnly(_, .unverifiedList) = state(html) else { Issue.record("Missing prompt"); continue }
            #expect(ContentSafetyInspector().inspectHTML(html).isEditable)
            #expect(codec.encodeToAppleNotesHTML(attributedString: restored(html), fallbackTitle: "") == "<ul><li>甲</li></ul>")
        }
        for html in ["<ul class='Apple-dash-list'><li>甲</li></ul>", "<div title='<ul>'>甲</div>", "<!-- <ul> --><div>甲</div>", "<ol><li>甲</li></ol>", "<div>☐ 甲</div>"] {
            guard case .editable = state(html) else { Issue.record("Unexpected list prompt"); continue }
        }
        for html in ["<ul><li data-checked>甲</li></ul>", "<ul class='Apple&#45;todo-list'><li>甲</li></ul>",
                     "<div ROLE=checkbox>甲</div>", "<input type='checkbox' checked/>甲", "<span data-checked/>甲"] {
            guard case .readOnly(_, let reason) = state(html), reason.isNativeChecklist else {
                Issue.record("Expected protected native checklist"); continue
            }
        }
    }

    @Test("Displaying additional native check states preserves existing HTML-only history projections")
    func nativeChecklistHistory() {
        let html = "<ol reversed><li aria-checked='true'>甲</li><li data-checked>乙</li></ol>"
        #expect(AppleNotesHTMLCodec.historyText(in: html).text == "甲\n乙")
        #expect(restored(html).string == "☑ 甲\n⊟ 乙")
        let old = "<ul class='Apple-todo-list'><li>甲</li></ul>"
        #expect(AppleNotesHTMLCodec.historyText(in: old).text == "• 甲")
        #expect(restored(old).string == "☐ 甲")
    }

    @Test("Only checklist attributes identify a checklist. Unknown attributes also block editing")
    func checklistAttributes() async throws {
        let worker = AppleNotesScripts.persistentNotesWorker
            .replacing("const notesApp = Application('com.apple.Notes');", with: "const notesApp = {};")
            .replacing("const _handlers = {", with:
                "const _handlers = {protected: cases => cases.map(html => hasProtectedComplexMarkup(html, true)),")
        try #require(!worker.contains("Application("))
        let ordinary = [
            "<a href='https://example.com/apple-todo-list'>普通链接</a>",
            "<a href=\"https://example.com?q=data-checked=1\">普通链接</a>",
            "<a title='class=\"apple-todo-list\" data-checked=1' href='https://example.com'>标题</a>",
            "<div data-class='apple-todo-list' data-checked-by='me'>普通属性</div>",
            "<div class='apple-todo-list-extra'>普通类名</div>"
        ]
        let protected = [
            "<ul CLASS='a Apple-Todo-List b'><li>清单</li></ul>",
            "<div class=apple-todo-list>清单</div>",
            "<li title='> link' DATA-CHECKED \n = 'false'>清单</li>"
        ]
        let inputs = ordinary + protected
        let runner = JXAScriptRunner()
        let checks: [Bool] = try await runner.runWorkerJSON(workerScript: worker, operation: "protected", payload: inputs)
        await runner.shutdownWorker()
        let inspector = ContentSafetyInspector()
        #expect(checks == inputs.map { !inspector.inspectHTML($0).isEditable })
        for html in ordinary {
            let expected: NoteProtectionStatus = html.hasPrefix("<div") ? .readOnly(.unsupportedFormatting) : .editable
            #expect(inspector.inspectHTML(html) == expected)
        }
        for html in protected { #expect(inspector.inspectHTML(html) == .readOnly(.complexHTML(tags: ["checklist"]))) }
    }

    @Test("Notes links survive an edit while unsupported schemes stay protected")
    func linkProtection() {
        let inspector = ContentSafetyInspector()
        for scheme in ["notes", "applenotes", "https", "http"] {
            let html = "<div><a href=\"\(scheme)://note/apple-todo-list?data-checked=1&amp;a=2\">标签</a></div>"
            #expect(inspector.inspectHTML(html) == .editable)
            let edited = NSMutableAttributedString(attributedString: restored(html))
            edited.append(NSAttributedString(string: "!"))
            #expect(codec.encodeToAppleNotesHTML(attributedString: edited, fallbackTitle: "") ==
                    html.replacing("</div>", with: "!</div>"))
        }
        for link in ["obsidian://vault", "vscode://file", "file:///tmp/a", "javascript:test", "../file", "https://["] {
            let html = "<a title='href=\"https://example.com\"' HREF='\(link)'>标签</a>"
            #expect(inspector.inspectHTML(html) == .readOnly(.unsupportedLinks))
        }
    }

    @Test("Whole-list inline styles leave generated labels outside styled runs")
    func inlineListStyles() throws {
        let view = editor("")
        let (storage, coordinator) = try attachCoordinator(to: view)
        defer { withExtendedLifetime(coordinator) {} }
        for tag in ["ul", "ol"] {
            for style in ["b", "i", "u", "s"] {
                let (first, second) = style == "i" ? ("A", "B") : ("甲", "乙")
                let html = "<\(tag)><li>\(first)</li><li>\(second)</li></\(tag)>"
                let styled = "<\(tag)><li><\(style)>\(first)</\(style)></li><li><\(style)>\(second)</\(style)></li></\(tag)>"
                let outer = restored("<\(style)>" + html + "</\(style)>")
                #expect(codec.encodeToAppleNotesHTML(attributedString: outer, fallbackTitle: "") == styled)
                storage.setAttributedString(restored(html))
                view.setSelectedRange(NSRange(location: 0, length: storage.length))
                for expected in [styled, html] {
                    switch style {
                    case "b": FormattingCommands.toggleBold(in: view, typography: view.typography)
                    case "i": FormattingCommands.toggleItalic(in: view, typography: view.typography)
                    case "u": FormattingCommands.toggleUnderline(in: view)
                    default: FormattingCommands.toggleStrikethrough(in: view, typography: view.typography)
                    }
                    #expect(codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "") == expected)
                }
            }
        }
    }

    @Test("Underline skips links even at the start of a mixed selection, while strike preserves the destination")
    func decorateMixedLinks() throws {
        let link = #"<a href="https://example.org">文档</a>"#
        let view = editor("")
        let (storage, coordinator) = try attachCoordinator(to: view)
        let id = NoteID("link")
        coordinator.installDocument(restored("<div>\(link)甲乙</div>"), in: view, for: id, version: 1)
        var edits = 0
        coordinator.onTextEdited = { edits += 1 }
        func saved() -> String { codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "") }
        view.setSelectedRange(NSRange(location: 0, length: 2))
        #expect(FormattingCommands.inlineStyle(in: view).underline == nil)
        coordinator.perform(.toggleUnderline, for: id)
        #expect(edits == 0)
        coordinator.perform(.toggleStrikethrough, for: id)
        #expect(saved().contains(#"<a href="https://example.org"><s>文档</s></a>"#))
        coordinator.perform(.toggleStrikethrough, for: id)
        view.setSelectedRange(NSRange(location: 0, length: storage.length))
        coordinator.perform(.toggleUnderline, for: id)
        #expect(saved() == "<div>\(link)<u>甲乙</u></div>")
        #expect(FormattingCommands.inlineStyle(in: view).underline == true)
        coordinator.perform(.toggleUnderline, for: id)
        #expect(saved() == "<div>\(link)甲乙</div>")
        #expect(storage.attribute(.underlineStyle, at: 0, effectiveRange: nil) as? Int == 1)
        #expect(edits == 4)
    }

    @Test("Underline and strike toggle independently through IME, line breaks and note changes")
    func typingDecorations() throws {
        let view = editor("")
        let (storage, coordinator) = try attachCoordinator(to: view)
        let id = NoteID("typing")
        coordinator.installDocument(restored(""), in: view, for: id, version: 1)
        let next = NSRange(location: NSNotFound, length: 0)
        coordinator.perform(.toggleUnderline, for: id)
        coordinator.perform(.toggleStrikethrough, for: id)
        view.setMarkedText("pin", selectedRange: NSRange(location: 3, length: 0), replacementRange: next)
        coordinator.perform(.toggleStrikethrough, for: id)
        #expect(view.committedSnapshot()?.length == 0)
        view.insertText(NSAttributedString(string: "拼", attributes: view.typography.attributes()), replacementRange: next)
        view.insertNewline(nil)
        view.insertText("A", replacementRange: next)
        coordinator.perform(.toggleUnderline, for: id)
        view.insertText("B", replacementRange: next)
        coordinator.perform(.toggleStrikethrough, for: id)
        view.insertText("C", replacementRange: next)
        let html = codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "")
        #expect(html == "<div><u><s>拼</s></u></div><div><u><s>A</s></u><s>B</s>C</div>")
        #expect(codec.encodeToAppleNotesHTML(attributedString: restored(html), fallbackTitle: "") == html)
        coordinator.perform(.toggleUnderline, for: id)
        coordinator.perform(.toggleStrikethrough, for: id)
        coordinator.installDocument(restored("<div>下一张</div>"), in: view, for: NoteID("other"), version: 2)
        #expect(FormattingCommands.inlineStyle(in: view) == NoteInlineStyle())
    }

    @Test("Sibling paragraphs stay in one list item across edits, zoom and recovery")
    func listParagraphs() throws {
        let view = editor("")
        let storage = try #require(view.textStorage)
        for html in [
            "<ol><li><p>甲</p><p>乙</p></li><li>丙</li></ol>",
            "<ul><li><div>甲</div><div>乙</div></li><li>丙</li></ul>",
            "<ol><li><p>甲<br>2. 字面量</p><div><i>乙</i></div><p>• 续行</p></li><li>丙</li></ol>",
            "<ol><li><p>甲</p><p></p><p>乙</p></li><li>丙</li></ol>",
            "<ol><li><p>甲</p><p>乙</p><p><br></p></li></ol>"
        ] {
            storage.setAttributedString(restored(html))
            let original = storage.string
            view.typography.restyle(storage)
            #expect(codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "") == html)
            if html.contains("丙") { #expect(original.hasSuffix(html.contains("<ol>") ? "2. 丙" : "• 丙")) }
            #expect(AppleNotesHTMLCodec.historyText(in: html).text == original)
            let body = HistoryBody(html)
            let key = HistoryContent(body, layout: .separateListParagraphs).key(for: body)
            #expect(HistoryContent.verified(body, matching: key) != nil)
            #expect(HistoryContent.verified(HistoryBody(html.replacing("乙", with: "新")), matching: key) == nil)
            storage.replaceCharacters(in: storage.mutableString.range(of: "乙"), with: "新")
            #expect(codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "") ==
                    html.replacing("乙", with: "新"))
        }
    }

    @Test("Terminated references retain soft breaks, paragraph separators and literal semicolons")
    func entitiesWithSeparators() async throws {
        let worker = AppleNotesScripts.persistentNotesWorker
            .replacing("const notesApp = Application('com.apple.Notes');", with: "const notesApp = {};")
            .replacing("const _handlers = {", with: """
                const _handlers = {compare: pairs => pairs.map(([html, text]) =>
                    matchesNotesBody(html, text) && !matchesNotesBody(html, text + '错')),
            """)
        try #require(!worker.contains("Application("))
        let runner = JXAScriptRunner()
        let soft = "\u{2028}\u{2028}", paragraph = "\u{2029}"
        var checks: [[String]] = []
        for (encoded, visible) in [("&gt;", ">"), ("&lt;", "<"), ("&quot;", "\""), ("&amp;", "&"),
                                   ("&gt;", ">;"), ("&gt;;", ">;"), ("&gt;&amp;", ">&;"),
                                   ("&gt;<br>;", ">\u{2028};"), ("<b>&gt;</b>;", ">;"),
                                   ("&nbsp;", " "), ("&nbsp;", "\u{a0}"), (" &nbsp;", "  ")] {
            for (html, plain, prefix) in [
                ("<div>甲</div>\n<div>\(encoded)乙</div>\n", "甲\(paragraph)\(visible)乙", ""),
                ("<ul>\n<li>甲\(encoded)乙</li>\n</ul>\n", "甲\(soft)\(visible)乙", "• "),
                ("<ol>\n<li>甲\(encoded)乙<br></li>\n</ol>\n", "甲\(soft)\(visible)乙", "1. ")
            ] {
                let content = NoteContent(id: NoteID("references"), title: "", htmlBody: html,
                                          plainText: plain + "\n", attachmentCount: 0, isLocked: false, modifiedAt: .now)
                let page = codec.decodeToAttributedString(content: content, tokens: tokens, baseFontSize: 15)
                #expect(page.string == prefix + plain)
                #expect(restored(AppleNotesHTMLCodec.htmlForReuse(html, plainText: plain + "\n")).string == prefix + plain)
                checks.append([html, plain + "\n"])
            }
        }
        let results: [Bool] = try await runner.runWorkerJSON(workerScript: worker, operation: "compare", payload: checks)
        await runner.shutdownWorker()
        for i in checks.indices { #expect(results[i], "\(checks[i])") }
    }

    @Test("An existing pre-wrap separator owns the following list paragraph until the item is removed")
    func releaseListParagraphs() throws {
        let view = editor("")
        let storage = try #require(view.textStorage)
        let html = "<ol><li><p style='white-space:pre-wrap'>甲\n</p><p>☐ 乙</p><p>☑ 丙</p></li><li>丁</li></ol>"
        storage.setAttributedString(restored(html))
        #expect(codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "") ==
                "<ol><li><p>甲</p><p>☐ 乙</p><p>☑ 丙</p></li><li>丁</li></ol>")
        for label in ["☐", "☑"] {
            let start = storage.mutableString.range(of: label).location
            #expect(storage.isListContinuation(at: start))
            #expect(storage.attribute(.strikethroughStyle, at: start + 2, effectiveRange: nil) == nil)
        }
        view.setSelectedRange(NSRange(location: 0, length: 0))
        FormattingCommands.formatList(.number, toggle: true, in: view, typography: view.typography)
        #expect(view.string == "甲\n☐ 乙\n☑ 丙\n2. 丁")
        for index in [2, 6] {
            #expect(!storage.isListContinuation(at: index))
            view.setSelectedRange(NSRange(location: index, length: 0))
            #expect(FormattingCommands.paragraphFormat(in: view) == .plain)
        }
        #expect(restored(codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "")).string == view.string)
    }

    @Test("A soft break in pre-wrap does not swallow the next item at the final newline")
    func prewrappedListSeparators() {
        let source = "<ol><li><p style='white-space:pre-wrap'>甲\u{2028}乙\n</p></li><li>丙</li></ol>"
        let page = restored(source)
        let text = page.string as NSString
        let soft = text.range(of: "\u{2028}").location
        let boundary = text.range(of: "\n").location
        #expect(page.attribute(.noteListBreak, at: soft, effectiveRange: nil) != nil)
        #expect(page.attribute(.noteListBreak, at: boundary, effectiveRange: nil) == nil)
        #expect(codec.encodeToAppleNotesHTML(attributedString: page, fallbackTitle: "") ==
                "<ol><li>甲\u{2028}乙</li><li>丙</li></ol>")
    }

    @Test("Splitting or deleting a list marker releases following paragraphs without changing their symbols",
          arguments: ["title", "heading", "backspace"])
    func orphanedListSeparators(_ edit: String) throws {
        let view = editor("")
        let (storage, coordinator) = try attachCoordinator(to: view)
        defer { withExtendedLifetime(coordinator) {} }
        storage.setAttributedString(restored("<ul><li><p>甲</p><p>乙</p><p>☐ 任务</p></li></ul>"))
        let start = storage.mutableString.range(of: "☐ 任务").location
        #expect(storage.isListContinuation(at: start))
        view.setSelectedRange(storage.mutableString.range(of: "乙"))
        switch edit {
        case "title": FormattingCommands.setBlockStyle(.title, in: view, typography: view.typography)
        case "heading": FormattingCommands.setBlockStyle(.heading, in: view, typography: view.typography)
        default:
            view.setSelectedRange(NSRange(location: 2, length: 0))
            view.deleteBackward(nil)
            view.deleteBackward(nil)
        }
        let location = storage.mutableString.range(of: "☐ 任务").location
        try #require(location != NSNotFound)
        #expect(!storage.isListContinuation(at: location))
        view.setSelectedRange(NSRange(location: location, length: 0))
        #expect(FormattingCommands.paragraphFormat(in: view) == .plain)
        #expect(view.string.hasSuffix("☐ 任务"))
    }

    @Test("Checkbox glyphs in headings and quotations are literal")
    func checkboxInHeading() throws {
        let view = editor("")
        let storage = try #require(view.textStorage)
        let styles: [(String, NoteBlockStyle)] = [("h1", .title), ("h2", .heading), ("blockquote", .quote)]
        for (tag, style) in styles {
            storage.setAttributedString(restored("<\(tag)>☐ 标题</\(tag)>"))
            view.typography.restyle(storage)
            try #require(view.string == "☐ 标题")
            #expect(storage.attribute(.noteBlockStyle, at: 0, effectiveRange: nil) as? String == style.rawValue)
            #expect(codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "").contains("☐ 标题"))
        }
    }

    @Test("A literal checkmark does not override explicit strike on selections or at the caret")
    func explicitStrike() throws {
        let view = editor("")
        let storage = try #require(view.textStorage)
        storage.setAttributedString(restored("<div>☑ 任务</div>"))
        view.setSelectedRange(NSRange(location: 2, length: 2))
        for expected in ["<div>☑ <s>任务</s></div>", "<div>☑ 任务</div>"] {
            FormattingCommands.toggleStrikethrough(in: view, typography: view.typography)
            #expect(codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "") == expected)
            #expect((storage.attribute(.strikethroughStyle, at: 2, effectiveRange: nil) != nil) == expected.contains("<s>"))
        }
        view.setSelectedRange(NSRange(location: storage.length, length: 0))
        view.typingAttributes = view.typography.attributes()
        for explicit in [true, false] {
            FormattingCommands.toggleStrikethrough(in: view, typography: view.typography)
            #expect(NoteTypography.hasExplicitStrike(view.typingAttributes) == explicit)
            #expect((view.typingAttributes[.strikethroughStyle] != nil) == explicit)
        }
    }

    @Test("Mixed old snapshots keep exact quote, heading and pre-wrap recovery keys")
    func listQuoteRecovery() throws {
        let html = "<div style='white-space: pre-wrap'>甲\n乙</div>"
            + "<ul><li><h1>标题</h1></li><li><blockquote><div>引用</div></blockquote></li></ul>"
        let body = HistoryBody(html)
        let previous = HistoryContent(body, layout: .separateListQuotes)
        #expect(previous.visible == "甲\n乙\n• 标题\n• \n引用")
        let key = previous.key(for: body)
        let current = try #require(HistoryContent.verified(body, matching: key))
        #expect(current.visible == "甲\n乙\n• 标题\n• 引用")
        #expect(HistoryContent.verified(HistoryBody(html.replacing("引用", with: "其他")), matching: key) == nil)

        // The metadata belongs to the list marker, not to every quoted line.
        let literal = restored("<blockquote><div>• 普通引用</div></blockquote>")
        #expect(codec.encodeToAppleNotesHTML(attributedString: literal, fallbackTitle: "") ==
                "<blockquote><div>• 普通引用</div></blockquote>")
        let marked = NSMutableAttributedString(attributedString: restored("<ul><li><h2><br></h2></li></ul>"))
        marked.append(NSAttributedString(string: "编辑", attributes: marked.attributes(at: 0, effectiveRange: nil)))
        #expect(codec.encodeToAppleNotesHTML(attributedString: marked, fallbackTitle: "") ==
                "<ul><li><h2>编辑</h2></li></ul>")
    }

    @Test("Inherited pre-wrap and headings nested inside list items survive import, readback and restore")
    func retainedMarkup() async throws {
        let worker = AppleNotesScripts.persistentNotesWorker
            .replacing("const notesApp = Application('com.apple.Notes');", with: "const notesApp = {};")
            .replacing("const _handlers = {", with: """
                const _handlers = {compare: cases => cases.map(([html, native]) => {
                  const text = importedText(html);
                  return [text, agreesWithPlainText(html, text, native, true) ? "ok" : "rejected",
                          agreesWithPlainText(html, text, native + "丢失", true) ? "unsafe" : "safe"];
                }),
            """)
        try #require(!worker.contains("Application("))
        let runner = JXAScriptRunner()
        var payload = [[String]]()
        var targets = [[String]]()
        let samples = [
            ("<ol><li>甲<br><br>乙</li><li>丙</li></ol>", "1. 甲\n\n乙\n2. 丙"),
            ("<ul><li><span>甲<br>乙</span></li><li>丙</li></ul>", "• 甲\n乙\n• 丙"),
            ("<ul><li><h1>甲<br>乙</h1></li><li>丙</li></ul>", "• 甲\n乙\n• 丙"),
            ("<ol><li><p>甲</p><p>乙</p></li><li>丙</li></ol>", "1. 甲\n乙\n2. 丙"),
            ("<ol><li><p>甲</p> <p>乙</p></li><li>丙</li></ol>", "1. 甲\n乙\n2. 丙"),
            ("<ol><li><p>甲</p><p></p><p>乙</p></li><li>丙</li></ol>", "1. 甲\n\n乙\n2. 丙"),
            ("<ul><li><div>甲</div><div>乙</div></li><li>丙</li></ul>", "• 甲\n乙\n• 丙"),
            ("<ol><li><p>甲<br>乙</p><p>丙<br>丁</p></li><li>戊</li></ol>", "1. 甲\n乙\n丙\n丁\n2. 戊"),
            ("<ol><li><p>甲<br>乙</p></li><li>丙</li></ol>", "1. 甲\n乙\n2. 丙"),
            ("<ol><li><div>甲<br>乙</div></li><li>丙</li></ol>", "1. 甲\n乙\n2. 丙"),
            ("<ul><li><blockquote>甲<br>乙</blockquote></li></ul>", "• 甲\n乙"),
            ("<div><span style=\"white-space:pre-wrap\">甲\n\n乙</span></div>", "甲\n\n乙"),
            ("<blockquote><span style='white-space: pre-wrap'>甲\n&gt; 乙</span></blockquote>", "甲\n> 乙"),
            ("<div style='white-space: pre-wrap;'>甲<b>\n乙</b>\n丙</div>", "甲\n乙\n丙"),
            ("<div style='white-space: pre-wrap;'>甲<span style='white-space:normal'>x\ny</span>\n丙</div>", "甲x y\n丙"),
            ("<div style='white-space: pre-wrap'>甲\n</div><div>乙</div>", "甲\n乙"),
            ("<div style='white-space: pre-wrap'>甲\n\n</div><div>乙</div>", "甲\n\n乙"),
            ("<div title='white-space: pre-wrap'>甲\n乙</div>", "甲 乙"),
            ("<ul><li><h1></h1></li><li>乙</li></ul>", "• \n• 乙"),
            ("<ul><li><h1><br></h1></li><li>乙</li></ul>", "• \n• 乙"),
            ("<ol><li><h6><br></h6></li></ol>", "1. "),
            ("<ul><li><blockquote><div>甲</div></blockquote></li><li>乙</li></ul>", "• 甲\n• 乙"),
            ("<ol><li><blockquote><i>甲</i></blockquote></li></ol>", "1. 甲"),
            ("<ul><li><h1>甲</h1></li><li>乙</li></ul>", "• 甲\n• 乙"),
            ("<ol><li><h3>甲</h3></li><li>乙</li></ol>", "1. 甲\n2. 乙"),
            ("<ul><li><h2>甲 &gt; 乙</h2></li></ul>", "• 甲 > 乙")
        ]
        for (html, expected) in samples {
            let original = restored(html)
            #expect(original.string == expected)
            #expect(AppleNotesHTMLCodec.historyText(in: html).text == expected)
            let encoded = codec.encodeToAppleNotesHTML(attributedString: original, fallbackTitle: "")
            if html.contains("<li><h") || html.contains("<li><blockquote>") { #expect(encoded.replacing("&#62;", with: "&gt;") == html) }
            if html.contains("<blockquote>") { #expect(encoded.contains("<blockquote>")) }
            #expect(restored(encoded).string == expected)
            let snapshot = HistoryBody(html)
            let oldKey = HistoryContent(snapshot, layout: .separateListHeadings).key(for: snapshot)
            #expect(HistoryContent.verified(snapshot, matching: oldKey) != nil)
            #expect(HistoryContent.verified(HistoryBody(html + "<div>冲突</div>"), matching: oldKey) == nil)
            for body in [html, encoded] {
                let native = try NSAttributedString(data: Data(body.utf8), options: [
                    .documentType: NSAttributedString.DocumentType.html,
                    .characterEncoding: String.Encoding.utf8.rawValue
                ], documentAttributes: nil).string
                payload.append([body, native])
                targets.append([expected, "ok", "safe"])
            }
        }
        let cached = HistoryBody("<span style=\"white-space:pre-wrap\">甲\n乙</span>", "甲 乙")
        let previous = HistoryContent(cached, layout: .separateListHeadings).key(for: cached)
        #expect(HistoryContent.verified(cached, matching: previous) != nil)
        let result: [[String]] = try await runner.runWorkerJSON(workerScript: worker, operation: "compare", payload: payload)
        await runner.shutdownWorker()
        for i in payload.indices { #expect(result[i] == targets[i], "Unexpected readback for \(payload[i])") }
    }

    @Test("Manual list breaks survive editing, resizing and another native import")
    func listSoftBreaks() throws {
        func native(_ html: String) throws -> String {
            try NSAttributedString(data: Data(html.utf8), options: [
                .documentType: NSAttributedString.DocumentType.html,
                .characterEncoding: String.Encoding.utf8.rawValue
            ], documentAttributes: nil).string
        }
        let view = editor("")
        let (storage, coordinator) = try attachCoordinator(to: view)
        defer { withExtendedLifetime(coordinator) {} }
        for wrapper in ["", "div", "p", "h3", "blockquote"] {
            let prefix = "<ol><li>" + (wrapper.isEmpty ? "" : "<\(wrapper)>")
            let suffix = (wrapper.isEmpty ? "" : "</\(wrapper)>") + "</li><li>后项</li></ol>"
            for content in ["<br>续行", "甲<br><br>", "甲<br><i>乙</i>", "甲<br>2. 文字",
                            "<a href=\"https://example.com\">甲<br>乙</a>"] {
                let html = prefix + content + suffix
                view.typography = NoteTypography(tokens: tokens, baseFontSize: 15)
                storage.setAttributedString(restored(html))
                view.typography = NoteTypography(tokens: tokens, baseFontSize: 21)
                view.typography.restyle(storage)
                storage.ensureAttributesAreFixed(in: NSRange(location: 0, length: storage.length))
                let output = codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "")
                #expect(output == html)
                #expect(try native(output) == native(html))
                #expect(AppleNotesHTMLCodec.historyText(in: html).text == storage.string)
                #expect(restored(output).string == storage.string)
            }
        }
        storage.setAttributedString(restored("<ul><li>甲<br>乙</li><li>丙</li></ul>"))
        let end = NSMaxRange((view.string as NSString).range(of: "乙"))
        view.setSelectedRange(NSRange(location: end, length: 0))
        view.insertText("🚀", replacementRange: view.selectedRange())
        #expect(codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "") ==
                "<ul><li>甲<br>乙🚀</li><li>丙</li></ul>")
        for suffix in ["", "<li>丙</li>"] {
            let editing = NSMutableAttributedString(attributedString: restored("<ul><li>甲<br>乙</li>" + suffix + "</ul>"))
            editing.deleteCharacters(in: (editing.string as NSString).range(of: "乙"))
            let output = codec.encodeToAppleNotesHTML(attributedString: editing, fallbackTitle: "")
            #expect(output == "<ul><li>甲<br><br></li>" + suffix + "</ul>")
            #expect(restored(output).string == editing.string)
        }
        // Newlines without the marker are authored paragraph boundaries.
        #expect(codec.encodeToAppleNotesHTML(attributedString: NSAttributedString(string: "• 甲\n乙"),
                                              fallbackTitle: "") == "<div>• 甲</div><div>乙</div>")
    }

    @Test("Changing one list continuation persists the edited block, marker and undo metadata",
          arguments: ["<br>", "\u{2028}"])
    func editListContinuation(_ separator: String) throws {
        let view = editor("")
        let panel = FloatingNotePanel(noteID: NoteID("mock://continuation"), contentRect: view.frame)
        defer { panel.close() }
        panel.contentView = view
        view.allowsUndo = true
        let (storage, coordinator) = try attachCoordinator(to: view)
        defer { withExtendedLifetime(coordinator) {} }
        let undo = try #require(view.undoManager)
        undo.groupsByEvent = false
        func install(_ text: String = "乙") {
            let source = "<ul><li>甲" + separator + text + "</li><li>丙</li></ul>"
            coordinator.installDocument(restored(source), in: view, for: NoteID("list"), version: 1)
            view.setSelectedRange(NSRange(location: 4, length: 0))
        }
        func encode() -> String { codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "") }
        install()
        let original = encode()
        let split = #"<ul><li>甲</li></ul><ul class="Apple-dash-list"><li>乙</li></ul><ul><li>丙</li></ul>"#
        FormattingCommands.formatList(.dash, toggle: true, in: view, typography: view.typography)
        #expect(encode() == split)
        #expect(view.selectedRange().location == 6)
        undo.undo()
        #expect(encode() == original)
        undo.redo()
        #expect(encode() == split)
        install()
        view.selectAll(nil)
        FormattingCommands.formatList(.number, toggle: false, in: view, typography: view.typography)
        #expect(encode() == "<ol><li>甲</li><li>乙</li><li>丙</li></ol>")
        install()
        FormattingCommands.setBlockStyle(.quote, in: view, typography: view.typography)
        #expect(encode() == original)
        undo.beginUndoGrouping()
        FormattingCommands.setBlockStyle(.title, in: view, typography: view.typography)
        undo.endUndoGrouping()
        #expect(encode().contains("<h1>乙</h1>"))
        install("2. 乙")
        #expect(FormattingCommands.paragraphFormat(in: view) == .plain)
        FormattingCommands.formatList(.dash, toggle: true, in: view, typography: view.typography)
        #expect(encode().contains("<li>2. 乙</li>"))
        install()
        undo.beginUndoGrouping()
        for ch in ["-", " "] { view.insertText(ch, replacementRange: view.selectedRange()) }
        undo.endUndoGrouping()
        #expect(encode() == split)
    }

    @Test("A match ending with a null character never highlights beyond the document")
    func boundedFind() {
        let query = "q\0"
        let text = query + query + "q"
        #expect(MarkdownInputRules.findMatchRanges(of: query, in: text) == [
            NSRange(location: 0, length: 2), NSRange(location: 2, length: 2)
        ])
    }

    @Test("Blank editor to worker, Notes rewriting the symbol and the next same-second edit")
    func symbolOnly() async throws {
        let worker = AppleNotesScripts.persistentNotesWorker.replacing(
            "const notesApp = Application('com.apple.Notes');", with: #"""
            let html = '<div><br></div>', plain = '';
            const notesApp = { notes: { byId: id => ({
              id: () => id, passwordProtected: () => false, attachments: [],
              modificationDate: () => new Date(2000),
              plaintext: () => plain,
              get body() { return () => html; },
              set body(text) {
                plain = importedText(text);
                const value = text.slice(5,-6).replace(/&#62;|&gt;/g, id);
                html = '<div>\n<span>' + value + '</span>\n</div>';
              }
            }) } };
            """#)
        try #require(!worker.contains("Application("))
        let runner = JXAScriptRunner()
        var baseline = "<div><br></div>"
        var plain: String?
        for representation in [">", "&gt;", "&#x3e;", "&#62;"] {
            let view = editor("")
            for insertion in [">", " > 3 < 4 & \"'", " &gt; >\u{301} 👋🏽"] {
                view.insertText(insertion, replacementRange: view.selectedRange())
                let submit = codec.encodeToAppleNotesHTML(attributedString: view.attributedString(), fallbackTitle: "")
                let revision: AppleNotesTimestampDTO = try await runner.runWorkerJSON(
                    workerScript: worker, operation: "updateNoteBody",
                    payload: UpdateNoteRequestPayload(noteID: representation, htmlBody: submit,
                                                      expectedModifiedAtMs: 2000, expectedHTMLBody: baseline,
                                                      expectedPlainText: plain),
                    allowCrashRetry: false)
                baseline = try #require(revision.htmlBody)
                plain = revision.plainText
                #expect(restored(baseline).string.utf16.elementsEqual(view.string.utf16))
            }
        }
        await runner.shutdownWorker()
    }

    @Test("Native HTML import preserves trailing spaces and tabs, including empty checkbox prefixes")
    func editableWhitespace() throws {
        for source in ["☐ ", "☑ ", "– ", "  文本 ", "a  b ", "\t", "\tX", "a\tb", "x\t  ", "☑ > "] {
            let encoded = codec.encodeToAppleNotesHTML(attributedString: editor(source).attributedString(), fallbackTitle: "")
            let recovery = HistoryBody("", source).restoreHTML
            for html in [encoded, recovery] {
                let native = try NSAttributedString(data: Data(html.utf8), options: [
                    .documentType: NSAttributedString.DocumentType.html,
                    .characterEncoding: String.Encoding.utf8.rawValue
                ], documentAttributes: nil).string
                #expect(native == source || native == source + "\n")
                #expect(restored(html).string == source)
                let parsed = AppleNotesHTMLCodec.historyText(in: html)
                #expect(parsed.text == source && parsed.plain)
            }
        }
    }

    @Test("Whitespace in preformatted notes and before a combining mark agrees with Notes readback")
    func verbatimReadback() async throws {
        let worker = AppleNotesScripts.persistentNotesWorker
            .replacing("const notesApp = Application('com.apple.Notes');", with: "const notesApp = {};")
            .replacing("const _handlers = {", with: "const _handlers = {read: arr => arr.map(importedText),")
        try #require(!worker.contains("Application("))
        let samples = [
            ("<pre>甲\n</pre><div>乙</div>", "甲\n\n乙"),
            ("<pre>甲\r\n\r\n</pre>", "甲\n\n"),
            ("<pre>\n</pre>", "\n"),
            ("<div>字\n<i> \u{301}</i></div>", "字 \u{301}")
        ]
        let runner = JXAScriptRunner()
        let rendered: [String] = try await runner.runWorkerJSON(
            workerScript: worker, operation: "read", payload: samples.map { $0.0 })
        await runner.shutdownWorker()
        #expect(rendered == samples.map { $0.1 })
        for (html, expected) in samples {
            #expect(restored(html).string == expected)
            #expect(AppleNotesHTMLCodec.historyText(in: html).text == expected)
            let snapshot = HistoryBody(html)
            let old = HistoryContent(snapshot, layout: .originalSpacing).key(for: snapshot)
            #expect(HistoryContent(snapshot).verifies(old, for: snapshot))
        }
    }

    @Test("Only equivalent symbols and wrapper whitespace may pass readback")
    func characterGuard() async throws {
        let worker = AppleNotesScripts.persistentNotesWorker
            .replacing("const notesApp = Application('com.apple.Notes');", with: "const notesApp = {};")
            .replacing("const _handlers = {", with: """
              const _handlers = {verify: pair => confirmSavedBody({
                body: () => pair[1], plaintext: () => pair[2], modificationDate: () => new Date(2000)
              }, pair[0]),
              """)
        try #require(!worker.contains("Application("))
        let runner = JXAScriptRunner()
        func verify(_ expected: String, _ actual: String) async throws -> AppleNotesTimestampDTO {
            try await runner.runWorkerJSON(workerScript: worker, operation: "verify", payload: [expected, actual, AppleNotesHTMLCodec.historyText(in: actual).text])
        }
        for (text, entity) in [(">", "&gt;"), ("<", "&#60;"), ("&", "&amp;"), ("\"", "&quot;"), ("'", "&apos;"),
                               ("–", "&ndash;"), ("•", "&bull;"), ("→", "&rarr;"), ("🚀", "&#128640;"), ("©", "&copy;")] {
            let html = codec.encodeToAppleNotesHTML(attributedString: editor(text).attributedString(), fallbackTitle: "")
            let saved = "<div>\n<span>\(entity)</span>\n<br></div>"
            #expect(try await verify(html, saved).htmlBody == saved)
            #expect(restored(saved).string == text)
        }
        for (expected, actual) in [("&amp;gt;", "&gt;"), ("&gt;", ""), ("&gt;", "&lt;"), ("&gt;", "&amp;gt;"),
                                   ("&amp;<b>gt;</b>", "&gt;"), ("&gt;<br><br>", "&gt;"),
                                   ("&lt;em&gt;", "<em></em>"), ("A  B", "A B"), ("<pre>a\nb</pre>", "<pre>a b</pre>"),
                                   ("&rarr;", "&rArr;"), ("&amp;alpha;", "&alpha;"), ("32&#160;GB", "32 GB"),
                                   ("👩‍🔬", "👩🔬"), ("AB", "A<div>B</div>"), ("AB", "A<script>B</script>"),
                                   ("<ol><li>甲</li></ol>", "<ul><li>甲</li></ul>"),
                                   ("<ul><li>甲</li></ul>", "<div>甲</div>")] {
            await #expect(throws: NoteBackendError.self) { try await verify(expected, actual) }
        }
        _ = try await verify("<ul><li>甲</li></ul>", "<div>• 甲</div>")
        _ = try await verify("<ol start='9'><li>甲</li><li value='12'>乙</li></ol>",
                             "<div>9. 甲</div><div>12. 乙</div>")
        await runner.shutdownWorker()
    }

    @Test("An equivalent-looking external revision still replaces the editor's cached scalars")
    func exactSnapshot() {
        func content(_ string: String) -> NoteContent {
            NoteContent(id: NoteID("snapshot"), title: "", htmlBody: "<div>\(string)</div>", plainText: string,
                        attachmentCount: 0, isLocked: false, modifiedAt: Date(timeIntervalSince1970: 2))
        }
        for (old, new) in [("K", "K"), ("Ω", "Ω"), ("a\u{301}", "á")] {
            #expect(content(old).matchesSnapshot(content(old)))
            #expect(!content(old).matchesSnapshot(content(new)))
        }
    }

    @Test("Only structural dashes produce Apple-dash-list, including when an unrelated line changes")
    func dashLists() throws {
        let dash = #"<ul class="Apple-dash-list">"#
        let items = "<li>牛奶</li><li>面包</li></ul>"
        func encode(_ text: NSAttributedString) -> String {
            codec.encodeToAppleNotesHTML(attributedString: text, fallbackTitle: "")
        }
        for raw in [dash, "<ul class=Apple-dash-list>", "<UL CLASS='first&#9;APPLE&#x2D;DASH-list last'>"] {
            let html = raw + items + "<div>– 原文</div>"
            for plain in ["牛奶\n面包", "– 牛奶\n– 面包", "\t–\t牛奶\n\t–\t面包", "• 牛奶\n• 面包", "- 牛奶\n- 面包"] {
                let note = NoteContent(id: NoteID("dash"), title: "", htmlBody: html, plainText: plain + "\n– 原文",
                                       attachmentCount: 0, isLocked: false, modifiedAt: .now)
                let shown = codec.decodeToAttributedString(content: note, tokens: tokens, baseFontSize: 15)
                #expect(shown.string == "– 牛奶\n– 面包\n– 原文")
                let view = editor("")
                view.textStorage?.setAttributedString(shown)
                view.insertText("！", replacementRange: NSRange(location: shown.length, length: 0))
                #expect(encode(view.attributedString()) == dash + items + "<div>– 原文！</div>")
            }
            #expect(AppleNotesHTMLCodec.historyText(in: html).text == "– 牛奶\n– 面包\n– 原文")
        }
        for raw in ["<ul>", "<ul class=Apple-dash-list-extra>", "<ul title='class=Apple-dash-list'>",
                    "<ul class='Apple&amp;#45;dash-list'>"] {
            #expect(encode(restored(raw + items)) == "<ul>" + items)
        }
        let wrapped = dash + "<li><p>甲</p><p>☐ 乙</p></li><li>丙<br>续行</li></ul>"
        let text = NSMutableAttributedString(attributedString: restored(wrapped))
        #expect(encode(text) == wrapped)
        #expect(text.isListContinuation(at: 4))
        let manual = editor("– 原文")
        manual.setSelectedRange(NSRange(location: manual.string.utf16.count, length: 0))
        #expect(FormattingCommands.paragraphFormat(in: manual) == .plain)
        manual.insertNewline(nil)
        #expect(manual.string == "– 原文\n")
        #expect(encode(manual.attributedString()) == "<div>– 原文</div><div><br></div>")
    }

    @Test("Dash list entities and soft breaks reconcile against exact Notes plaintext")
    func dashEntities() {
        let list = "<ul class='Apple&#45;dash-list'>\n"
        func display(_ body: String, _ text: String) -> String {
            let note = NoteContent(id: NoteID("dash"), title: "", htmlBody: list + "<li>" + body + "</li>\n</ul>\n",
                                   plainText: text + "\n", attachmentCount: 0, isLocked: false, modifiedAt: .now)
            return codec.decodeToAttributedString(content: note, tokens: tokens, baseFontSize: 15).string
        }
        for prefix in ["", "– ", "\t–\t", "- ", "• ", "\t•\t", "\t-\t"] {
            #expect(display("&gt;", prefix + ">;") == "– >;")
            #expect(display("&amp;gt;", prefix + ">") == "– >")
            #expect(display("甲<br>乙", prefix + "甲\u{2028}\u{2028}乙") == "– 甲\u{2028}\u{2028}乙")
            #expect(display("– 甲<br>&gt;", prefix + "– 甲\u{2028}\u{2028}>;") == "– – 甲\u{2028}\u{2028}>;")
        }
    }

    @Test("Toolbar dashes keep their structure across Return, inline formatting, zoom, clipboard and undo")
    func dashEdits() throws {
        let view = editor("甲")
        let panel = FloatingNotePanel(noteID: NoteID("mock://dash"), contentRect: view.frame)
        defer { panel.close() }
        panel.contentView = view
        view.allowsUndo = true
        let (storage, coordinator) = try attachCoordinator(to: view)
        defer { withExtendedLifetime(coordinator) {} }
        let undo = try #require(view.undoManager)
        let dash = #"<ul class="Apple-dash-list">"#
        func encode() -> String { codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "") }
        view.setSelectedRange(NSRange(location: 1, length: 0))
        FormattingCommands.formatList(.dash, toggle: false, in: view, typography: view.typography)
        #expect(encode() == dash + "<li>甲</li></ul>")
        view.insertNewline(nil)
        view.insertText("乙", replacementRange: view.selectedRange())
        #expect(encode() == dash + "<li>甲</li><li>乙</li></ul>")
        view.selectAll(nil)
        FormattingCommands.toggleBold(in: view, typography: view.typography)
        view.typography = NoteTypography(tokens: tokens, baseFontSize: 21)
        view.typography.restyle(storage)
        #expect(encode() == dash + "<li><b>甲</b></li><li><b>乙</b></li></ul>")

        let clip = NSPasteboard.withUniqueName()
        defer { clip.releaseGlobally() }
        view.selectAll(nil)
        clip.clearContents()
        let type = try #require(view.writablePasteboardTypes.first { view.readablePasteboardTypes.contains($0) })
        try #require(view.writeSelection(to: clip, types: [type]))
        #expect(clip.string(forType: .string) == "– 甲\n– 乙")
        storage.setAttributedString(NSAttributedString(string: "原稿", attributes: view.typography.attributes()))
        view.selectAll(nil)
        undo.removeAllActions()
        undo.beginUndoGrouping()
        let pasted = view.readSelection(from: clip, type: .string)
        undo.endUndoGrouping()
        try #require(pasted)
        let copy = dash + "<li>甲</li><li>乙</li></ul>"
        #expect(encode() == copy)
        undo.undo()
        #expect(view.string == "原稿")
        undo.redo()
        #expect(encode() == copy)
        clip.clearContents()
        clip.setString("– 普通", forType: .string)
        view.selectAll(nil)
        try #require(view.readSelection(from: clip, type: .string))
        #expect(encode() == "<div>– 普通</div>")
    }

    @Test("Heading conversions draw Chinese and Latin text at body size on the first edit",
          arguments: [NoteBlockStyle.title, .heading], ["dash", "number", "typedDash", "typedNumber", "body"])
    func headingToBody(_ heading: NoteBlockStyle, _ action: String) throws {
        let text = "中文Title"
        let page = text + "\n下一行"
        let view = RichNoteNSTextView(editorFrame: NSRect(x: 0, y: 0, width: 300, height: 120))
        view.typography = NoteTypography(tokens: tokens, baseFontSize: 15)
        view.allowsUndo = true
        let undo = try #require(view.undoManager)
        undo.groupsByEvent = false
        let (storage, coordinator) = try attachCoordinator(to: view)
        defer { withExtendedLifetime(coordinator) {} }
        let id = NoteID("heading")
        coordinator.installDocument(NSAttributedString(string: page, attributes: view.typography.attributes()),
                                    in: view, for: id, version: 1)
        let layout = try #require(view.textLayoutManager)
        undo.beginUndoGrouping()
        coordinator.perform(.setBlockStyle(heading), for: id)
        undo.endUndoGrouping()
        layout.ensureLayout(for: layout.documentRange)

        // A run's .font can already be body-sized while Core Text still
        // draws its substituted CJK glyphs with the previous heading face.
        func glyphWidth(_ value: NSAttributedString) -> Double {
            CTLineGetTypographicBounds(CTLineCreateWithAttributedString(value), nil, nil, nil)
        }
        let normal = glyphWidth(NSAttributedString(string: text, attributes: view.typography.attributes()))
        func currentWidth() -> Double {
            glyphWidth(storage.attributedSubstring(from: storage.mutableString.range(of: text)))
        }
        let original = currentWidth()
        try #require(original > normal)
        let numbered = action == "number" || action == "typedNumber"
        let marker = action == "body" ? "" : numbered ? "1. " : "– "
        var widths: [Double] = []
        coordinator.onTextEdited = {
            guard storage.string == marker + page,
                  storage.attribute(.noteBlockStyle, at: 0, effectiveRange: nil) as? String == NoteBlockStyle.body.rawValue
            else { return }
            widths.append(currentWidth())
        }
        undo.beginUndoGrouping()
        if action.hasPrefix("typed") {
            for ch in numbered ? "1. " : "- " {
                view.insertText(String(ch), replacementRange: view.selectedRange())
            }
        } else if action == "body" {
            coordinator.perform(.setBlockStyle(.body), for: id)
        } else {
            view.setSelectedRange(storage.mutableString.range(of: text))
            coordinator.perform(.toggleList(numbered ? .number : .dash), for: id)
        }
        undo.endUndoGrouping()
        coordinator.onTextEdited = nil
        let selected = action == "dash" || action == "number" ? text.utf16.count : 0
        let selection = NSRange(location: marker.utf16.count, length: selected)
        #expect(storage.string == marker + page)
        #expect(view.selectedRange() == selection)
        #expect(widths == [normal])
        #expect((view.typingAttributes[.font] as? NSFont)?.pointSize == view.typography.baseFontSize)
        undo.undo()
        try #require(storage.string == page)
        #expect(currentWidth() == original)
        #expect(view.selectedRange() == NSRange(location: 0, length: selected))
        undo.redo()
        try #require(storage.string == marker + page)
        #expect(view.selectedRange() == selection)
        #expect(currentWidth() == normal)
        undo.beginUndoGrouping()
        view.insertText("Q", replacementRange: view.selectedRange())
        undo.endUndoGrouping()
        #expect(view.string.hasSuffix("\n下一行"))
    }

    @Test("One click toggles membership, picker changes style and Return continues or exits")
    func listSelection() throws {
        let raw = "前段\n咖啡☕️\n  试饮\n末段"
        let view = editor(raw)
        let selected = (raw as NSString).range(of: "咖啡☕️\n  试饮")
        view.setSelectedRange(selected)
        func set(_ style: NoteListChoice, toggle: Bool = false) {
            FormattingCommands.formatList(style, toggle: toggle, in: view, typography: view.typography)
        }
        set(.dash, toggle: true)
        #expect(view.string == "前段\n– 咖啡☕️\n–   试饮\n末段")
        set(.number)
        #expect(view.string == "前段\n1. 咖啡☕️\n2.   试饮\n末段")
        let html = codec.encodeToAppleNotesHTML(attributedString: view.attributedString(), fallbackTitle: "")
        #expect(restored(html).string == view.string)
        set(.dash, toggle: true)
        #expect(view.string == raw)
        #expect(view.selectedRange() == selected)
        for style in NoteListChoice.allCases {
            let line = editor("")
            FormattingCommands.formatList(style, toggle: true, in: line, typography: line.typography)
            line.insertText("第一行", replacementRange: line.selectedRange())
            line.insertNewline(nil)
            let first = (style == .dash ? "– " : "1. ") + "第一行\n"
            #expect(line.string == first + (style == .dash ? "– " : "2. "))
            line.insertNewline(nil)
            #expect(line.string == first)
        }

        let imported = editor("")
        imported.textStorage?.setAttributedString(restored("<ul><li>甲</li><li>乙</li></ul>"))
        #expect(imported.string == "• 甲\n• 乙")
        imported.selectAll(nil)
        FormattingCommands.formatList(.dash, toggle: true, in: imported, typography: imported.typography)
        #expect(imported.string == "甲\n乙")
    }

    @Test("List layout keeps the caret next to a manually inserted or removed marker",
          arguments: ["☐ ", "☑ ", "• ", "– ", "12. "])
    func editMarkerCaret(_ prefix: String) throws {
        let view = editor("原有正文")
        let (storage, coordinator) = try attachCoordinator(to: view)
        defer { withExtendedLifetime(coordinator) {} }
        view.setSelectedRange(NSRange(location: 0, length: 0))
        view.insertText(prefix, replacementRange: view.selectedRange())
        #expect(view.selectedRange() == NSRange(location: prefix.utf16.count, length: 0))
        #expect(view.string == prefix + "原有正文")
        view.deleteBackward(nil)
        #expect(view.selectedRange() == NSRange(location: prefix.utf16.count - 1, length: 0))
        #expect(view.string == String(prefix.dropLast()) + "原有正文")
        #expect(storage.attribute(.strikethroughStyle, at: storage.length - 1, effectiveRange: nil) == nil)
    }

    @Test("Editing or merging numbered lines never transfers the marker font into body text")
    func numberEdits() throws {
        let view = editor("")
        let (storage, coordinator) = try attachCoordinator(to: view)
        defer { withExtendedLifetime(coordinator) {} }
        let type = view.typography
        func verify(_ text: String, prefix: Int) throws {
            try #require(storage.string == text)
            for index in 0..<storage.length {
                let attrs = storage.attributes(at: index, effectiveRange: nil)
                #expect((attrs[.noteNumberMarker] != nil) == (index < prefix))
                #expect(attrs[.font] as? NSFont == (index < prefix ? type.numberFont : type.font(for: .body)))
            }
            let style = try #require(storage.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
            #expect((style.headIndent > 0) == (prefix > 0))
        }

        storage.setAttributedString(NSAttributedString(string: "12. body", attributes: type.attributes()))
        try verify("12. body", prefix: 4)
        view.setSelectedRange(NSRange(location: 1, length: 0))
        view.insertText("3", replacementRange: view.selectedRange())
        try verify("132. body", prefix: 5)
        #expect(view.selectedRange().location == 2)
        view.insertText("x", replacementRange: view.selectedRange())
        try verify("13x2. body", prefix: 0)
        view.deleteBackward(nil)
        try verify("132. body", prefix: 5)
        view.setSelectedRange(NSRange(location: 5, length: 0))
        view.deleteBackward(nil)
        try verify("132.body", prefix: 0)
        storage.setAttributedString(NSAttributedString(string: "12. split", attributes: type.attributes()))
        view.setSelectedRange(NSRange(location: 2, length: 0))
        view.insertText("\n", replacementRange: view.selectedRange())
        try verify("12\n. split", prefix: 0)
        storage.setAttributedString(NSAttributedString(string: "☑ 3. abc", attributes: type.attributes()))
        view.setSelectedRange(NSRange(location: 0, length: 2))
        view.deleteBackward(nil)
        try verify("3. abc", prefix: 3)
        #expect(storage.attribute(.strikethroughStyle, at: 0, effectiveRange: nil) == nil)

        storage.setAttributedString(NSAttributedString(string: "9. abc\n10. def", attributes: type.attributes()))
        view.setSelectedRange(NSRange(location: 7, length: 0))
        view.deleteBackward(nil)
        try verify("9. abc10. def", prefix: 3)
        view.setSelectedRange(NSRange(location: storage.length, length: 0))
        view.insertNewline(nil)
        #expect(view.string == "9. abc10. def\n10. ")
        #expect(view.typingAttributes[.noteNumberMarker] == nil)
        view.insertText("z", replacementRange: view.selectedRange())
        #expect(storage.attribute(.font, at: storage.length - 1, effectiveRange: nil) as? NSFont == type.font(for: .body))
    }

    @Test("Rich markers, authored fonts and list HTML survive layout and zoom")
    func numberMarkup() throws {
        let view = editor("")
        let (storage, coordinator) = try attachCoordinator(to: view)
        defer { withExtendedLifetime(coordinator) {} }
        let source = restored("<h1>1. 标题</h1><div><b>12</b>. 粗体</div><div><code>1. </code>代码</div><div><a href=\"https://example.com/\">1. </a>链接</div><ol><li>甲</li><li>🪴</li></ol>")
        let html = codec.encodeToAppleNotesHTML(attributedString: source, fallbackTitle: "")
        storage.setAttributedString(source)
        for size in [11.0, 15, 24] {
            view.typography = NoteTypography(tokens: tokens, baseFontSize: size)
            view.typography.restyle(storage)
            #expect(codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "") == html)
            for needle in ["1. 标题", "12. 粗体", "1. 代码", "1. 链接", "1. 甲", "2. 🪴"] {
                let start = storage.mutableString.range(of: needle).location
                try #require(start != NSNotFound)
                let auto = storage.attribute(.noteNumberMarker, at: start, effectiveRange: nil) != nil
                #expect(auto == (needle == "1. 甲" || needle == "2. 🪴"))
            }
        }

        let type = view.typography
        storage.setAttributedString(NSAttributedString(string: "12. text", attributes: type.attributes()))
        let authored = try #require(NSFont(name: "Helvetica-Bold", size: 17))
        storage.addAttribute(.font, value: authored, range: NSRange(location: 1, length: 1))
        #expect(storage.attribute(.font, at: 1, effectiveRange: nil) as? NSFont == authored)
        #expect(storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont == type.font(for: .body))
        #expect(storage.attribute(.noteNumberMarker, at: 1, effectiveRange: nil) == nil)
        storage.setAttributedString(NSAttributedString(string: "1. abc", attributes: type.attributes()))
        view.setSelectedRange(NSRange(location: 0, length: 1))
        FormattingCommands.toggleBold(in: view, typography: type)
        #expect(storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont == type.font(for: .body, isBold: true))
        FormattingCommands.toggleBold(in: view, typography: type)
        #expect(storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont == type.numberFont)
        FormattingCommands.applyBlockStyle(.heading, toLineAt: 0, in: view, typography: type)
        #expect(storage.attribute(.noteNumberMarker, at: 0, effectiveRange: nil) == nil)
        #expect(storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont == type.font(for: .heading))
        let manual = view.styledTypingAttributes([.font: type.numberFont])
        #expect(manual[.font] as? NSFont == type.numberFont)
    }

    @Test("Pasting a sequence, zooming and redoing retains tabular markers and native list markup")
    func numberPaste() throws {
        let view = editor("旧稿")
        let panel = FloatingNotePanel(noteID: NoteID("mock://numbers"), contentRect: view.frame)
        defer { panel.close() }
        panel.contentView = view
        view.allowsUndo = true
        let (storage, coordinator) = try attachCoordinator(to: view)
        defer { withExtendedLifetime(coordinator) {} }
        let undo = try #require(view.undoManager)
        undo.groupsByEvent = false
        let clip = NSPasteboard.withUniqueName()
        defer { clip.releaseGlobally() }
        let rows = (1...24).map { "\($0). 行\($0) 123" }
        let text = rows.joined(separator: "\n")
        clip.setString(text, forType: .string)
        view.selectAll(nil)
        undo.beginUndoGrouping()
        let pasted = view.readSelection(from: clip, type: .string)
        undo.endUndoGrouping()
        try #require(pasted)
        func verify() throws {
            try #require(storage.string == text)
            var widths: [Int: CGFloat] = [:]
            var cursor = 0
            for row in rows {
                let prefix = String(row.prefix { $0 != " " }) + " "
                let attributes = storage.attributes(at: cursor, effectiveRange: nil)
                let style = try #require(attributes[.paragraphStyle] as? NSParagraphStyle)
                let width = (prefix as NSString).size(withAttributes: [.font: view.typography.numberFont]).width
                #expect(abs(style.headIndent - style.firstLineHeadIndent - width) < 0.01)
                if let other = widths[prefix.count] { #expect(width == other) }
                widths[prefix.count] = width
                #expect(attributes[.font] as? NSFont == view.typography.numberFont)
                #expect(storage.attribute(.noteNumberMarker, at: cursor + prefix.count, effectiveRange: nil) == nil)
                cursor += row.utf16.count + 1
            }
            let html = codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "")
            #expect(html.hasPrefix("<ol>") && html.hasSuffix("</ol>"))
            #expect(restored(html).string == text)
        }
        try verify()
        view.typography = NoteTypography(tokens: tokens, baseFontSize: 22)
        view.typography.restyle(storage)
        try verify()
        undo.undo()
        #expect(view.string == "旧稿")
        undo.redo()
        try verify()
    }

    @Test("Pasted checkmarks stay ordinary text through zoom, undo and redo",
          arguments: ["\n", "\u{2028}", "\u{2029}"])
    func pasteLiteralSymbols(separator: String) throws {
        let view = editor("旧内容")
        let window = FloatingNotePanel(noteID: NoteID("mock://paste"), contentRect: view.frame)
        defer { window.close() }
        window.contentView = view
        view.allowsUndo = true
        let (storage, coordinator) = try attachCoordinator(to: view)
        defer { withExtendedLifetime(coordinator) {} }
        let undo = try #require(view.undoManager)
        undo.groupsByEvent = false
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        let lines = (0..<64).map { ($0.isMultiple(of: 2) ? "☑ " : "☐ ") + "一条清单 👩‍🔬" }
        let text = lines.joined(separator: separator)
        clipboard.setString(text, forType: .string)
        view.selectAll(nil)
        undo.beginUndoGrouping()
        let pasted = view.readSelection(from: clipboard, type: .string)
        undo.endUndoGrouping()
        try #require(pasted)
        func verify() throws {
            try #require(view.string == text)
            for (index, line) in lines.enumerated() {
                let start = index * (line.utf16.count + 1)
                #expect(storage.attribute(.strikethroughStyle, at: start, effectiveRange: nil) == nil)
                #expect(storage.attribute(.strikethroughStyle, at: start + 1, effectiveRange: nil) == nil)
                let body = storage.attributes(at: start + 2, effectiveRange: nil)
                #expect(body[.strikethroughStyle] == nil)
                #expect(body[.foregroundColor] as? NSColor == view.typography.primaryTextColor)
                #expect((body[.paragraphStyle] as? NSParagraphStyle)?.headIndent == 0)
            }
            #expect(!codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "").contains("<s>"))
        }
        try verify()
        view.typography = NoteTypography(tokens: tokens, baseFontSize: 22)
        view.typography.restyle(storage)
        try verify()
        undo.undo()
        #expect(view.string == "旧内容")
        undo.redo()
        try verify()
    }

    @Test("Soft line breaks isolate titles and headings through zoom, undo and redo",
          arguments: [NoteBlockStyle.title, .heading])
    func softLineBreaks(_ style: NoteBlockStyle) throws {
        let text = "开场👩‍🔬\u{2028}二行目 e\u{301}\u{2028}尾声"
        let view = editor(text)
        let window = FloatingNotePanel(noteID: NoteID("mock://lines"), contentRect: view.frame)
        defer { window.close() }
        window.contentView = view
        view.allowsUndo = true
        let (storage, coordinator) = try attachCoordinator(to: view)
        defer { withExtendedLifetime(coordinator) {} }
        let undo = try #require(view.undoManager)
        undo.groupsByEvent = false
        let row = (text as NSString).range(of: "二行目")
        view.setSelectedRange(row)
        undo.beginUndoGrouping()
        FormattingCommands.setBlockStyle(style, in: view, typography: view.typography)
        undo.endUndoGrouping()
        func verify(_ middle: NoteBlockStyle) {
            #expect(view.string.utf8.elementsEqual(text.utf8))
            for i in [0, row.location, storage.length - 1] {
                let block = storage.attribute(.noteBlockStyle, at: i, effectiveRange: nil) as? String
                #expect(block == (i == row.location ? middle : .body).rawValue)
            }
        }
        verify(style)
        view.typography = NoteTypography(tokens: tokens, baseFontSize: 22)
        view.typography.restyle(storage)
        verify(style)
        undo.undo()
        verify(.body)
        undo.redo()
        verify(style)
    }

    @Test("Editing a literal checkmark preserves authored strikes and links")
    func editCompletedPrefix() throws {
        let view = editor("")
        let (storage, coordinator) = try attachCoordinator(to: view)
        defer { withExtendedLifetime(coordinator) {} }
        let html = "<div>☑ 已完成 <s>保留</s> <a href=\"https://example.org/\">链接</a></div>"
        storage.setAttributedString(restored(html))
        view.setSelectedRange(NSRange(location: 0, length: 2))
        view.deleteBackward(nil)
        #expect(view.selectedRange() == NSRange(location: 0, length: 0))
        try #require(view.string == "已完成 保留 链接")
        #expect(storage.attribute(.strikethroughStyle, at: 0, effectiveRange: nil) == nil)
        #expect(storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == view.typography.primaryTextColor)
        #expect(codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "") == html.replacingOccurrences(of: "☑ ", with: ""))
        view.insertText("☑ ", replacementRange: view.selectedRange())
        #expect(storage.attribute(.strikethroughStyle, at: 2, effectiveRange: nil) == nil)
        #expect(storage.attribute(.foregroundColor, at: storage.length - 1, effectiveRange: nil) as? NSColor == view.typography.accentColor)
        #expect(codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "") == html)
    }

    @Test("Dash and number changes undo and redo without dropping emoji or literal symbols")
    func undoParagraphs() throws {
        let text = "中文 👩‍🔬\n3 > 2"
        let view = editor(text)
        let window = FloatingNotePanel(noteID: NoteID("mock://paragraphs"), contentRect: view.frame)
        defer { window.close() }
        window.contentView = view
        view.allowsUndo = true
        let undo = try #require(view.undoManager)
        undo.groupsByEvent = false
        undo.removeAllActions()
        view.setSelectedRange(NSRange(location: 0, length: text.utf16.count))
        let dashes = "– 中文 👩‍🔬\n– 3 > 2"
        let numbered = "1. 中文 👩‍🔬\n2. 3 > 2"
        FormattingCommands.formatList(.dash, toggle: true, in: view, typography: view.typography)
        #expect(view.string == dashes)
        FormattingCommands.formatList(.number, toggle: false, in: view, typography: view.typography)
        #expect(view.string == numbered)
        undo.undo()
        #expect(view.string == dashes)
        undo.undo()
        #expect(view.string == text)
        undo.redo()
        #expect(view.string == dashes)
        undo.redo()
        #expect(view.string == numbered)
    }

    @Test("Existing quotes keep literal symbols, links and inline formatting through zoom and reload")
    func quoteRoundTrip() throws {
        let text = "☑  字面量\nlet answer = 3 > 2\n例子"
        let source = "<blockquote><div>☑&nbsp; 字面量</div><div>let <b>answer</b> = 3 &gt; 2</div>"
            + "<div><a href=\"https://example.org/?a=1&amp;b=2\">例子</a></div></blockquote>"
        let link = try #require(URL(string: "https://example.org/?a=1&b=2"))
        let html = codec.encodeToAppleNotesHTML(attributedString: restored(source), fallbackTitle: "")
        #expect(html.contains("<blockquote>"))
        let reading = NSMutableAttributedString(attributedString: restored(html))
        NoteTypography(tokens: tokens, baseFontSize: 22).restyle(reading)
        try #require(reading.string == text)
        #expect(reading.attribute(.strikethroughStyle, at: 0, effectiveRange: nil) == nil)
        #expect(reading.attribute(.link, at: reading.length - 1, effectiveRange: nil) as? URL == link)
        #expect(codec.encodeToAppleNotesHTML(attributedString: reading, fallbackTitle: "").contains("<b>answer</b>"))
        for word in ["字面量", "answer", "例子"] {
            let location = (text as NSString).range(of: word).location
            #expect(reading.attribute(.noteBlockStyle, at: location, effectiveRange: nil) as? String == "quote")
        }
    }

    @Test("Switching from a protected quote to a blank note clears its decoration and restores the empty hint")
    func clearQuote() throws {
        let view = editor("")
        let coordinator = RichNoteTextViewCoordinator()
        coordinator.textView = view
        view.delegate = coordinator
        view.textStorage?.delegate = coordinator
        func header() throws -> Data {
            let rect = NSRect(x: 0, y: 0, width: 300, height: 60)
            let image = NSImage(size: rect.size, flipped: true) { _ in
                view.drawBackground(in: rect)
                return true
            }
            return try #require(image.tiffRepresentation)
        }
        #expect(view.showsEmptyHint)
        let blank = try header()
        let id = NoteID("protected")
        let quote = restored("<blockquote><div>甲乙</div></blockquote>")
        view.isEditable = false
        coordinator.installDocument(quote, in: view, for: id, version: 1)
        #expect(view.isQuote(at: 0) && !view.showsEmptyHint)
        #expect(try header() != blank)
        coordinator.perform(.toggleList(.number), for: id)
        coordinator.perform(.setBlockStyle(.title), for: id)
        #expect(view.string == "甲乙" && view.isQuote(at: 0))

        view.isEditable = true
        coordinator.installDocument(NSAttributedString(string: ""), in: view, for: NoteID("blank"), version: 1)
        #expect(view.string.isEmpty && view.showsEmptyHint)
        #expect(try header() == blank)
        #expect(FormattingCommands.paragraphFormat(in: view) == .plain)
        view.insertText("重写", replacementRange: view.selectedRange())
        #expect(!view.showsEmptyHint && !view.isQuote(at: 0))
    }

    @Test("Handwritten checkmarks use normal body styles without hanging indents or strikethrough")
    func stableCheckmark() throws {
        let view = editor("")
        let (storage, coordinator) = try attachCoordinator(to: view)
        defer { withExtendedLifetime(coordinator) {} }
        for size in [11.0, 15.0, 24.0] {
            let type = NoteTypography(tokens: tokens, baseFontSize: size)
            view.typography = type
            for marker in ["☐", "☑"] {
                let text = marker + " 清单"
                storage.setAttributedString(NSAttributedString(string: text, attributes: type.attributes()))
                view.setSelectedRange(NSRange(location: 2, length: 0))
                #expect(FormattingCommands.paragraphFormat(in: view) == .plain)
                #expect(FormattingCommands.selectableBlockStyle(in: view) == .body)
                #expect((storage.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.headIndent == 0)
                #expect(storage.attribute(.strikethroughStyle, at: 0, effectiveRange: nil) == nil)
                #expect(storage.attribute(.strikethroughStyle, at: 2, effectiveRange: nil) == nil)
                #expect(storage.attribute(.font, at: 1, effectiveRange: nil) as? NSFont == type.font(for: .body))
                #expect(codec.encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "") == "<div>\(text)</div>")
            }
        }
    }

    @Test("Quote style cannot be applied through the paragraph picker, including during composition")
    func quoteTyping() {
        let view = editor("")
        let coordinator = RichNoteTextViewCoordinator()
        coordinator.textView = view
        view.delegate = coordinator
        view.textStorage?.delegate = coordinator
        let id = NoteID("quote-test")
        coordinator.lastAppliedNoteID = id
        coordinator.perform(.setBlockStyle(.quote), for: id)
        #expect(view.showsEmptyHint && FormattingCommands.paragraphFormat(in: view) == .plain)
        for ch in "> 引文" { view.insertText(String(ch), replacementRange: view.selectedRange()) }
        coordinator.perform(.setBlockStyle(.quote), for: id)
        #expect(!view.isQuote(at: 0))
        view.insertNewline(nil)
        view.insertText("第二段", replacementRange: view.selectedRange())
        #expect(view.string == "> 引文\n第二段")
        #expect(FormattingCommands.paragraphFormat(in: view) == .plain)
        view.setMarkedText("拼", selectedRange: NSRange(location: 1, length: 0), replacementRange: view.selectedRange())
        let before = view.string
        coordinator.perform(.toggleList(.number), for: id)
        coordinator.perform(.setBlockStyle(.title), for: id)
        #expect(view.string == before && view.hasMarkedText())
        view.unmarkText()
    }

    @Test("Restoring old quotes distinguishes an empty trailing quotation from an ordinary empty line")
    func trailingQuoteState() throws {
        let first = "<blockquote><div>第一行</div></blockquote>"
        let empty = "<div><br></div>"
        for quoted in [true, false] {
            let html = first + (quoted ? "<blockquote>\(empty)</blockquote>" : empty)
            let reading = NSMutableAttributedString(attributedString: restored(html))
            try #require(reading.string == "第一行\n")
            #expect(reading.trailingQuote == quoted)
            NoteTypography(tokens: tokens, baseFontSize: 22).restyle(reading)
            let encoded = codec.encodeToAppleNotesHTML(attributedString: reading, fallbackTitle: "")
            #expect(encoded == html)
            #expect(restored(encoded).trailingQuote == quoted)
        }
    }

    @Test("An empty quote in history keeps its own style without affecting its neighbours")
    func blankQuoteInMiddle() throws {
        let html = "<div>前文</div><blockquote><div><br></div></blockquote><div>后文</div>"
        let view = editor("")
        view.isEditable = false
        view.textStorage?.setAttributedString(restored(html))
        try #require(view.string == "前文\n\n后文")
        #expect(!view.isQuote(at: 0))
        #expect(view.isQuote(at: 3))
        #expect(!view.isQuote(at: 4))
        #expect(codec.encodeToAppleNotesHTML(attributedString: view.attributedString(), fallbackTitle: "") == html)
    }

    @Test("An imported quote is displayed only on the matching Notes revision, even within one second")
    func confirmedQuoteLayout() throws {
        let date = Date(timeIntervalSince1970: 2400)
        let original = "<div>甲</div><blockquote><div><i>&#62;;</i></div></blockquote><div>乙</div>"
        let html = "<div>甲<br></div>\n<div><i>&gt;</i><br></div>\n<div>乙<br></div>\n"
        let text = "甲\n>;\n乙\n"
        let layout = try #require(AppleNotesHTMLCodec.quoteLayout(submitted: original, saved: html, text: text, modifiedAt: date))
        #expect(layout.indices == [1])
        var state = NoteUIState()
        state.quoteLayout = layout
        let data = try JSONEncoder().encode(state)
        #expect(!String(decoding: data, as: UTF8.self).contains("甲"))
        let read = try JSONDecoder().decode(NoteUIState.self, from: data)
        let themed = AppleNotesHTMLCodec(quoteLayout: read.quoteLayout)
        func render(_ body: String, _ plain: String, _ time: Date, attachments: Int = 0) -> String {
            let note = NoteContent(id: NoteID("n"), title: "", htmlBody: body, plainText: plain,
                                   attachmentCount: attachments, isLocked: false, modifiedAt: time)
            let decoded = themed.decodeToAttributedString(content: note, tokens: tokens, baseFontSize: 15)
            return themed.encodeToAppleNotesHTML(attributedString: decoded, fallbackTitle: "")
        }
        #expect(render(html, text, date) == original)
        #expect(!render(html, text, date.addingTimeInterval(1)).contains("blockquote"))
        #expect(!render(html, text.replacing(">;", with: ">"), date).contains("blockquote"))
        #expect(!render(html.replacing("<i>", with: "<em>"), text, date).contains("blockquote"))
        #expect(!render(html, text, date, attachments: 1).contains("blockquote"))
        #expect(AppleNotesHTMLCodec.quoteLayout(submitted: original, saved: html, text: nil, modifiedAt: date) == nil)
        #expect(AppleNotesHTMLCodec.quoteLayout(submitted: original, saved: html, text: "甲\n>\n乙\n", modifiedAt: date) == nil)
        #expect(!AppleNotesHTMLCodec.lostQuoteStyle(submitted: original, saved: original))
    }

    @Test("Review, rich text, history copies and the next edit agree on ambiguous references")
    func reviewedEntities() throws {
        for (html, plain, visible) in [
            ("&gt", ">", ">"), ("&amp;gt", ">", ">"), ("&amp;gt;", ">", ">"),
            ("&gt;", ">;", ">;"), ("&gt;", ">", ">"), ("&amp;", "&;\n", "&;"),
            ("&ltimes;", "<imes;\n", "<imes;"), ("&ltimes;", "⋉\n", "⋉"),
            ("&gt;&lt;&amp;&quot;", ">;<;&;\";", ">;<;&;\";"),
            ("&ampgt;&gt;&ampamp;&amp;", "&gt;>;&amp;&;", "&gt;>;&amp;&;"),
            ("&amp;NewLine;", "\n", "\n"), ("&amp;nbsp;", "\u{a0}", "\u{a0}"),
            ("&amp;gt;", "&gt;", "&gt;"), ("&amp;gt", "&gt", "&gt"),
            ("&lt2 &amp;gt; &#62 &quot", "<2 &gt; > \"", "<2 &gt; > \""),
            ("&amp;#x3E;", ">\r\n", ">"), ("&amp;lt;img&amp;gt;", "<img>", "<img>"),
            ("e\u{301}&gtK&amp;lt;", "é>K<", "e\u{301}>K<"),
            ("&amp;gt;\u{338}", "≯", ">\u{338}"),
            ("x&nbsp;&gt", "x\u{a0}>\n", "x >"),
            ("&gt&nbsp;&amp;lt;", ">\u{a0}<", "> <"),
            ("&gt &gt &amp;gt;", "> &gt >", "> &gt >")
        ] {
            let prefix = #"<div><a href="https://a.test/?x=1&amp;gt=2"><b>"#
            let body = prefix + html + "</b></a></div>"
            let content = NoteContent(id: NoteID("gt"), title: "", htmlBody: body, plainText: plain,
                                      attachmentCount: 0, isLocked: false, modifiedAt: .now)
            let text = codec.decodeToAttributedString(content: content, tokens: tokens, baseFontSize: 15)
            #expect(text.string.utf8.elementsEqual(visible.utf8), "\(html)")
            let attributes = text.attributes(at: 0, effectiveRange: nil)
            #expect(NoteTypography.inlineTraits(in: attributes).contains(.boldFontMask))
            #expect((attributes[.link] as? URL)?.absoluteString == "https://a.test/?x=1&gt=2")
            let copy = HistoryBody(body, plain).restoreHTML
            #expect(copy.hasPrefix(prefix))
            #expect(restored(copy).string.utf8.elementsEqual(visible.utf8), "\(html)")
            let edited = NSMutableAttributedString(attributedString: text)
            edited.append(NSAttributedString(string: "!"))
            let next = codec.encodeToAppleNotesHTML(attributedString: edited, fallbackTitle: "")
            #expect(restored(next).string.utf8.elementsEqual((visible + "!").utf8))
        }
        // An unexplained difference invalidates the whole candidate. Keep
        // the original formatting and do not replace it with partial plaintext.
        let mixed = "<div>重要 &gt</div>"
        #expect(HistoryBody(mixed, ">").restoreHTML == mixed)
        #expect(restored(mixed).string == "重要 &gt")
    }
}
