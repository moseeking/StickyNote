import AppKit
import Testing
@testable import StickyNote

@MainActor
@Suite("Apple Notes heading exports")
struct NotesHeadingTests {
    private let id = NoteID("mock://note/1")
    private let codec = AppleNotesHTMLCodec()
    private let tokens = PaperTheme().surfaceTokens(for: .yellow, isDarkAppearance: false)
    private let text = "标题 ABC\n✨小节\n正文"
    private let canonical = "<div><h1>标题 ABC</h1></div><div><h2>✨小节</h2></div><div>正文</div>"

    private func run(_ size: Int, _ value: String) -> String {
        #"<b><font face=".AppleSystemUIFontBold"><span style="font-size: \#(size)px">\#(value)</span></font></b>"#
    }

    // Notes splits mixed scripts into runs and may style the final placeholder as a heading.
    private var exported: String {
        """
        <div>\(run(24, "标题"))\(run(24, " ABC"))</div>
        <div>\(run(18, "✨"))\(run(18, "小节"))\(run(18, "<br>"))</div>
        <div>正文<br></div>

        """
    }

    private func note(_ html: String, plain: String) -> NoteContent {
        NoteContent(id: id, title: "标题", htmlBody: html, plainText: plain,
                    attachmentCount: 0, isLocked: false, modifiedAt: .now)
    }

    @Test("Semantic and system headings preserve paragraph styles without a format warning")
    func roundTrip() throws {
        let regular = exported.replacingOccurrences(of: "正文", with: #"<font face=".PingFangUITextSC-Regular">正文</font>"#)
        for html in [canonical, exported, regular] {
            let original = note(html, plain: text + "\n")
            #expect(EditorViewState.loaded(original, using: codec) == .editable(original), "\(html)")
            let display = codec.decodeToAttributedString(content: original, tokens: tokens, baseFontSize: 15)
            try #require(display.string == text)
            let styles: [NoteBlockStyle] = [.title, .heading, .body]
            for (line, style) in zip(text.components(separatedBy: "\n"), styles) {
                let range = (text as NSString).range(of: line)
                display.enumerateAttributes(in: range) { attrs, _, _ in
                    #expect(attrs[.noteBlockStyle] as? String == style.rawValue)
                    #expect((attrs[.font] as? NSFont)?.pointSize == NoteTypography.pointSize(for: style, base: 15))
                }
            }
            #expect(codec.encodeToAppleNotesHTML(attributedString: display, fallbackTitle: "") == canonical)
        }
    }

    @Test("Equivalent Notes font exports preserve the title and heading level")
    func equivalentHeadingMarkup() throws {
        for (face, size) in [
            ("face='.AppleSystemUIFontBold'", "style='font-size: 24px'"),
            ("  FACE = \".AppleSystemUIFontBold\" ", " style = 'font-size:24px;' "),
            ("\tface=.AppleSystemUIFontBold", "STYLE=' font-size : 24px ; '")
        ] {
            let html = "<div><b><font \(face)><span \(size)>甲</span></font></b></div>"
            for (saved, level) in [(html, 1), (html.replacing("24px", with: "18px"), 2)] {
                let content = note(saved, plain: "甲\n")
                let expected = "<div><h\(level)>甲</h\(level)></div>"
                #expect(EditorViewState.loaded(content, using: codec) == .editable(content))
                #expect(AppleNotesHTMLCodec.restoringSystemHeadings(in: saved) == expected)
                _ = try AppleNotesHTMLCodec.verifyBlockStyles(submitted: expected, saved: saved,
                                                              text: "甲\n", modifiedAt: .now)
            }
            for variant in [html.replacing("<font ", with: "<font color='blue' "),
                            html.replacing("24px", with: "24px;color:red"),
                            html.replacing("<span ", with: "<span data-extra='x' "),
                            html.replacing("24px", with: "21px"),
                            html.replacing("UIFontBold", with: "UIFont")] {
                #expect(!ContentSafetyInspector().inspectHTML(variant).isEditable)
            }
        }
    }

    @Test("Notes strike exports retain the whole heading and only the decorated characters",
          arguments: [1, 2])
    func decoratedHeadings(level: Int) async throws {
        let size = level == 1 ? 24 : 18
        func span(_ value: String) -> String {
            #"<span style="font-size: \#(size)px">\#(value)</span>"#
        }
        let mark = "<b><strike>\(span("标题"))</strike></b>"
        let end = "<b>\(span("<br>"))</b>"
        let combined = "<b><i><u><strike>\(span("标题"))</strike></u></i></b>"
        for (export, sent, plain) in [
            (mark + end, "<s>标题</s>", "标题"),
            (mark + "<b>\(span("Test"))</b>", "<s>标题</s>Test", "标题Test"),
            (combined + end, "<i><u><s>标题</s></u></i>", "标题"),
            (mark + mark + end, "<s>标题\u{2028}标题</s>", "标题\u{2028}标题")
        ] {
            let html = "<div>\(export)</div>\n<div>尾行<br></div>\n"
            let submitted = "<div><h\(level)>\(sent)</h\(level)></div><div>尾行</div>"
            let backend = MockNoteBackend()
            let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
            try #require(await store.connectWorkspace(promptIfNeeded: false))
            _ = try await store.loadNoteContent(id: id)
            await backend.normalizeNextWrite(to: html)
            store.scheduleSave(noteID: id, htmlBody: submitted, optimisticPlainText: plain + "\n尾行")
            await store.flushAllSaves()
            #expect(await backend.recordedUpdateAttempts() == 1)
            #expect(!store.hasPendingSave(for: id) && store.conflictedDrafts[id] == nil)
            // The Notes export can omit the soft break from HTML only.
            let saved = note(html, plain: plain + "\n尾行\n")
            #expect(EditorViewState.loaded(saved, using: codec) == .editable(saved))
            let display = codec.decodeToAttributedString(content: saved, tokens: tokens, baseFontSize: 15)
            #expect(codec.encodeToAppleNotesHTML(attributedString: display, fallbackTitle: "") == submitted)
        }
        for invalid in [
            mark.replacing("</strike>", with: "</s>") + end,
            mark.replacing("<strike>", with: "<strike style='color:red'>") + end,
            mark + end.replacing("\(size)px", with: "21px"),
            mark + "正文", mark.replacing("font-size:", with: "color:red;font-size:") + end
        ] {
            #expect(!ContentSafetyInspector().inspectHTML("<div>\(invalid)</div>").isEditable)
        }
    }

    @Test("Custom or partial typography still requires explicit review")
    func customFormatting() {
        let title = run(24, "标题")
        let manual = #"<b><span style="font-size: 24px">正文</span></b>"#
        let samples = [
            run(27, "标题正文"), title + "正文", title + manual, manual,
            #"<b><span style="font-size: 27px">正文</span></b><b><span style="font-size: 24px"><br></span></b>"#,
            title + "<font color='#3355CC'>正文</font>", title + "<font face='Songti'>正文</font>"
        ]
        for markup in samples {
            let content = note("<div>\(markup)</div>", plain: markup.contains("标题") ? "标题正文" : "正文")
            #expect(EditorViewState.loaded(content, using: codec) ==
                .readOnly(content, markup.contains("color=") ? .textColor : .unsupportedFormatting), "\(markup)")
        }
    }

    @Test("A final-line edit retains both headings and compares the original HTML on save",
          arguments: [false, true])
    func editBody(replacedRemotely: Bool) async throws {
        let backend = MockNoteBackend()
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        await backend.simulateExternalEdit(id: id, htmlBody: exported, plainText: text + "\n")
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let loaded = try await store.loadNoteContent(id: id)
        #expect(loaded.htmlBody == exported)
        let display = codec.decodeToAttributedString(content: loaded, tokens: tokens, baseFontSize: 15)
        let edit = NSMutableAttributedString(attributedString: display)
        edit.mutableString.append("！")
        let html = codec.encodeToAppleNotesHTML(attributedString: edit, fallbackTitle: "")
        #expect(html == canonical.replacingOccurrences(of: "正文", with: "正文！"))
        #expect(await backend.recordedUpdateAttempts() == 0)
        if replacedRemotely {
            // Identical visible text, heading levels and date. Only the source HTML changed.
            await backend.simulateExternalEdit(id: id, htmlBody: canonical, plainText: loaded.plainText,
                                               modifiedAt: loaded.modifiedAt)
        }
        store.scheduleSave(noteID: id, htmlBody: html, optimisticPlainText: edit.string)
        await store.flushSave(noteID: id)
        let remote = try await backend.fetchNoteContent(id: id)
        if replacedRemotely {
            #expect(remote.htmlBody == canonical)
            #expect(store.conflictedDrafts[id]?.localHTMLBody == html)
        } else {
            #expect(store.conflictedDrafts[id] == nil)
            #expect(await backend.recordedUpdateAttempts() == 1)
            #expect(remote.htmlBody == html)
            #expect(remote.plainText == text + "！")
        }
    }

    @Test("Conflict labels locate the first paragraph that changed heading level without changing text")
    func conflictHeadingLabels() {
        let local = "<div><h1>标题 ABC</h1></div><div>✨小节</div><div>正文</div>"
        #expect(AppleNotesHTMLCodec.firstHeadingDifference(local: local, remote: exported) ==
                .init(paragraph: 2, local: .body, remote: .heading))
        #expect(AppleNotesHTMLCodec.firstHeadingDifference(local: canonical, remote: exported) == nil)
        #expect(AppleNotesHTMLCodec.firstHeadingDifference(local: local, remote: exported + "<div>字</div>") == nil)
        let prefix = "<div>重复</div><div><br></div>"
        #expect(AppleNotesHTMLCodec.firstHeadingDifference(local: prefix + "<div><h2>重复</h2></div>",
            remote: prefix + "<h1>重复</h1>") == .init(paragraph: 3, local: .heading, remote: .title))
    }

    @Test("A normalized receipt must preserve heading levels and positions before clearing a draft")
    func headingReadback() async throws {
        let flat = "<div>标题 ABC</div><div>✨小节</div><div>正文！</div>"
        let sent = canonical.replacing("正文", with: "正文！")
        let received = exported.replacing("正文", with: "正文！")
        let variants = [
            received, flat, received.replacing("24px", with: "18px"),
            sent.replacing("<h2>✨小节</h2>", with: "✨小节"),
            sent.replacing("h2>", with: "h3>"),
            sent.replacing("正文！", with: "<h2>正文！</h2>")
        ]
        for html in variants {
            let backend = MockNoteBackend()
            let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
            await backend.simulateExternalEdit(id: id, htmlBody: exported, plainText: text + "\n")
            try #require(await store.connectWorkspace(promptIfNeeded: false))
            _ = try await store.loadNoteContent(id: id)
            await backend.normalizeNextWrite(to: html)
            store.scheduleSave(noteID: id, htmlBody: sent, optimisticPlainText: text + "！")
            await store.flushAllSaves()
            await store.flushAllSaves()
            #expect(await backend.recordedUpdateAttempts() == 1)
            #expect(store.conflictedDrafts[id]?.localHTMLBody == (html == received ? nil : sent), "\(html)")
        }
    }
}
