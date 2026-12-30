import AppKit
import SwiftUI
import Testing
@testable import StickyNote

@MainActor
@Suite("Text-only editing safeguards")
struct FormatReviewTests {
    private let id = NoteID("mock://note/1")

    private func note(_ html: String) -> NoteContent {
        NoteContent(id: id, title: "甲", htmlBody: html, plainText: "甲",
                    attachmentCount: 0, isLocked: false, modifiedAt: Date(timeIntervalSince1970: 25))
    }

    @Test("Selection changes publish one coherent toolbar state while Find keeps both hits")
    func selectionAndFind() async throws {
        let view = RichNoteNSTextView(editorFrame: NSRect(x: 0, y: 0, width: 300, height: 120))
        let editor = RichNoteTextViewCoordinator()
        editor.textView = view
        let text = NSMutableAttributedString(string: "甲\n1. ", attributes: view.typography.attributes())
        text.append(NSAttributedString(string: "甲", attributes: view.typography.attributes(isBold: true)))
        view.textStorage?.setAttributedString(text)
        var formats: [(NoteInlineStyle, NoteParagraphFormat)] = []
        var counts: [Int] = []
        editor.onFormattingChanged = { formats.append(($0, $1)) }
        editor.onMatchesUpdated = { counts.append($0) }
        for start in [0, 5] {
            view.setSelectedRange(NSRange(location: start, length: 1))
            editor.refreshInlineTraits()
        }
        editor.updateFindHighlights(query: "甲", activeMatchIndex: 0)
        editor.updateFindHighlights(query: "甲", activeMatchIndex: 1)
        editor.updateFindHighlights(query: "", activeMatchIndex: 0)
        let deadline = ContinuousClock.now + .seconds(1)
        while formats.isEmpty && .now < deadline { await Task.yield() }
        #expect(formats.count == 1)
        #expect(formats.first?.0.traits == .boldFontMask && formats.first?.1 == .list(.number))
        editor.lastAppliedNoteID = id
        editor.perform(.toggleUnderline, for: id)
        editor.perform(.toggleStrikethrough, for: id)
        while formats.count < 2 && .now < deadline { await Task.yield() }
        #expect(formats.last?.0 == NoteInlineStyle(traits: .boldFontMask, canItalicize: false, underline: true, strikethrough: true))
        #expect(counts == [2, 0])
        #expect(view.selectedRange() == NSRange(location: 5, length: 1))
    }

    @Test("A newly styled receipt cannot authorize another edit still waiting in the queue")
    func newStyleWhileSaving() async throws {
        let (entered, started) = AsyncStream<Void>.makeStream()
        let (resume, release) = AsyncStream<Void>.makeStream()
        defer { started.finish(); release.finish() }
        let backend = MockNoteBackend(beforeUpdateDelivery: {
            started.yield()
            for await _ in resume { break }
        })
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        _ = try await store.loadNoteContent(id: id)
        let styled = "<div style='color:red'>甲</div>"
        await backend.normalizeNextWrite(to: styled)
        store.scheduleSave(noteID: id, htmlBody: "<div>甲</div>", optimisticPlainText: "甲")
        let flush = Task { await store.flushAllSaves() }
        for await _ in entered { break }
        store.scheduleSave(noteID: id, htmlBody: "<div>甲乙</div>", optimisticPlainText: "甲乙")
        release.finish()
        await flush.value
        await store.flushAllSaves()
        #expect(store.conflictedDrafts[id]?.localPlainText == "甲乙")
        #expect(try await backend.fetchNoteContent(id: id).htmlBody == styled)
        #expect(await backend.recordedUpdateAttempts() == 1)
    }

    @Test("A delayed list receipt with a system fallback font can drain the second toggle",
          arguments: [".PingFangUITextSC-Regular", ".AppleColorEmojiUI"])
    func listFontReceipt(_ face: String) async throws {
        let inspector = ContentSafetyInspector()
        for attr in ["face='\(face)'", "  face=\"\(face)\"", "\tFACE = '\(face)' ", " face=\(face)"] {
            let body = "<font \(attr)>甲</font>"
            #expect(inspector.inspectHTML(body, purpose: .review).isEditable)
            #expect(inspector.inspectHTML(body).isEditable)
            for other in ["color='red'", "style='color:red'", "size='4'", "data-extra='x'", "face='\(face)'"] {
                for attrs in [attr + " " + other, other + " " + attr] {
                    let html = "<font \(attrs)>甲</font>"
                    #expect(!inspector.inspectHTML(html).isEditable)
                }
            }
        }

        let (entered, started) = AsyncStream<Void>.makeStream()
        let (resume, release) = AsyncStream<Void>.makeStream()
        defer { started.finish(); release.finish() }
        let backend = MockNoteBackend(beforeUpdateDelivery: {
            started.yield()
            for await _ in resume { break }
        })
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        await backend.simulateExternalEdit(id: id, htmlBody: "<div><h1>甲</h1></div>", plainText: "甲")
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        _ = try await store.loadNoteContent(id: id)
        let list = "<ul class=\"Apple-dash-list\"><li>甲</li></ul>"
        await backend.normalizeNextWrite(to: list.replacing("甲", with: "<font  face='\(face)'>甲</font>"))
        store.scheduleSave(noteID: id, htmlBody: list, optimisticPlainText: "– 甲")
        let flush = Task { await store.flushAllSaves() }
        for await _ in entered { break }
        store.scheduleSave(noteID: id, htmlBody: "<div>甲</div>", optimisticPlainText: "甲")
        release.finish()
        await flush.value
        await store.flushAllSaves()
        #expect(await backend.recordedUpdateAttempts() == 2)
        #expect(store.conflictedDrafts[id] == nil)
        #expect(try await backend.fetchNoteContent(id: id).htmlBody == "<div>甲</div>")
    }

    @Test("A local list decision survives restart without storing text or granting access to remote overwrites")
    func listReviewRevision() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let backend = MockNoteBackend()
        let source = "<ul><li>初稿</li></ul>"
        let exported = "<ul>\n<li>初稿</li>\n</ul>\n"
        let store = WorkspaceStore(backend: backend, metadataStore: LocalMetadataStore(fileURL: url))
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        _ = try await store.loadNoteContent(id: id)
        await backend.normalizeNextWrite(to: exported)
        store.scheduleSave(noteID: id, htmlBody: source, optimisticPlainText: "初稿")
        let pending = try #require(store.cachedNoteContent(for: id))
        #expect(store.editorListReview(for: id)?.matches(pending) == true)
        #expect(store.note(for: id)?.uiState.listReview == nil)
        await store.flushAllSaves()
        let saved = try await backend.fetchNoteContent(id: id)
        #expect(saved.htmlBody == exported)
        #expect(try !String(contentsOf: url, encoding: .utf8).contains("初稿"))

        let next = WorkspaceStore(backend: backend, metadataStore: LocalMetadataStore(fileURL: url))
        try #require(await next.connectWorkspace(promptIfNeeded: false))
        let content = try await next.loadNoteContent(id: id)
        let review = try #require(next.editorListReview(for: id))
        #expect(review.matches(content))
        #expect(next.replacementSafety(of: content) == .readOnly(.unverifiedList))
        let folder = try #require(next.activeFolderID)
        await #expect(throws: NoteBackendError.noteProtected(id)) {
            try await next.writeForAgent(content, in: folder, html: "<div>替换</div>", text: "替换")
        }
        #expect(await backend.recordedUpdateAttempts() == 1)
        for (date, html, text) in [
            (saved.modifiedAt, source, saved.plainText),
            (saved.modifiedAt, exported, saved.plainText + " "),
            (saved.modifiedAt.addingTimeInterval(1), exported, saved.plainText)
        ] {
            let changed = NoteContent(id: id, title: saved.title, htmlBody: html, plainText: text,
                                      attachmentCount: 0, isLocked: false, modifiedAt: date)
            #expect(!review.matches(changed))
            #expect(next.acceptLoadedContent(changed))
            #expect(next.editorListReview(for: id) == nil)
            #expect(next.acceptLoadedContent(saved))
            #expect(next.editorListReview(for: id) == nil)
            next.confirmEditorList(saved, reason: .unverifiedList)
            #expect(next.editorListReview(for: id)?.matches(saved) == true)
        }
    }

    @Test("Only ambiguous plain bullets can be confirmed for editing")
    func review() throws {
        let codec = AppleNotesHTMLCodec()
        let samples: [(String, NoteProtectionReason)] = [
            ("<BLOCKQUOTE type='cite'><div>甲</div></BLOCKQUOTE>", .blockQuote),
            ("<ul><li><blockquote>甲</blockquote></li></ul>", .blockQuote),
            ("<ul class='Apple&#45;todo-list'><li>甲</li></ul>", .complexHTML(tags: ["checklist"])),
            ("<ul><li>甲</li></ul>", .unverifiedList),
            ("<div><mark>甲</mark></div>", .highlight),
            ("<ul><li style='background&#45;color:red'>甲</li></ul>", .highlight),
            ("<h4 align='right'>甲</h4>", .unsupportedFormatting),
            ("<font face='Songti'>甲</font>", .unsupportedFormatting),
            ("<div style='font-weight:700;/* note */ text-align:center'>甲</div>", .unsupportedFormatting),
            ("<span style='text-decoration: underline dotted red'>甲</span>", .unsupportedFormatting),
            ("<span style='font-size:18px'>甲</span>", .unsupportedFormatting),
            ("<div data-custom-format='yes'>甲</div>", .unsupportedFormatting),
            ("<span class='highlight'>甲</span>", .unsupportedFormatting),
            ("<ul><li><details>甲</details></li></ul>", .unsupportedStructure),
            ("<table><tr><td>甲</td></tr></table>", .complexHTML(tags: ["table"])),
            ("<sup>甲</sup>", .superscriptOrSubscript),
            ("<ol reversed><li>甲</li></ol>", .customListNumbering),
            ("<a href='file:///other'>甲</a>", .unsupportedLinks)
        ]
        for (html, expected) in samples {
            let content = note(html)
            #expect(EditorViewState.loaded(content, using: codec) == .readOnly(content, expected), "\(html)")
            #expect(expected.canConfirmEditing == (expected == .unverifiedList))
            #expect(!expected.localizedSummary.isEmpty)
            if [.textColor, .highlight, .unsupportedFormatting].contains(expected) {
                #expect(expected.localizedSummary.contains(expectedCopy("不支持", "support")))
            } else {
                #expect(expected.localizedSummary.contains(expectedCopy("可能", "could")))
            }
        }
        for html in ["<html><head><meta charset='UTF-8'></head><body><div>甲</div></body></html>",
                     "<div>☐ 甲</div>", "<div>&gt; 甲</div>", "<div title='<blockquote>'>甲</div>",
                     "<!-- <blockquote> --><div>甲</div>", "<ol><li>甲</li></ol>",
                     "<ul class='Apple-dash-list'><li>甲</li></ul>",
                     "<span style='font-style: italic; font-weight:700; text-decoration: underline'>甲</span>",
                     "<div><h1>甲</h1></div><div><b>乙</b> <i>丙</i></div>"] {
            let content = note(html)
            #expect(EditorViewState.loaded(content, using: codec) == .editable(content), "\(html)")
        }
    }

    @Test("Only structures the editor can reproduce are editable, even with a remembered list decision")
    func formatCombinations() async throws {
        let codec = AppleNotesHTMLCodec()
        let unsupported = [
            "<h1 style='font-weight:normal'>甲</h1>",
            "<h2><span style='font-weight:400'>甲</span></h2>",
            "<ol><li><h1>甲</h1></li></ol>",
            "<ul><li><div>甲</div><div>乙</div></li></ul>",
            "<ol><li><p>甲</p><p>乙</p></li></ol>",
            "<ol><li>甲</li></ol>\n<ol><li>乙</li></ol>",
            "<ul class='Apple-dash-list' style='list-style:disc'><li>甲</li></ul>",
            "<li>甲</li>", "<ul>甲</ul>", "<div><i>甲</div>", "<b>甲</i>", "<u>甲",
            "<a/href='https://example.com'>甲</a>", "<a href=''>甲</a>",
            "<a href='https://a.test' href='https://b.test'>甲</a>",
            "<a href='https://a.test'><a href='https://b.test'>甲</a></a>",
            "<span style='font-style:italic !other'>甲</span>",
            "<span style='font-style:italic' style='font-weight:700'>甲</span>",
            "<ul><li><span style='new-effect:1'>甲</span></li></ul>",
            "<div>甲</div><!-- unclosed", "<div>甲</div><span style='color:red'",
            "<div>甲</div><future-format>乙</future-format>",
            "<div><b><font face='.AppleSystemUIFontBold'>甲</font></b></div>",
            "<div><b><span style='font-size:24px'>甲</span></b>乙</div>",
            "<ol><li><div>甲</div>乙</li></ol>",
            "<ol><li>甲<p>乙</p></li></ol>",
            "<ol><li><div style='font-weight:700'>甲</div></li></ol>",
            "<ol><li><b><div>甲</div></b></li></ol>",
            "<ol>甲<li>乙</li></ol>", "<ol><div>甲</div><li>乙</li></ol>",
            "<h2><ol><li>甲</li></ol></h2>",
            "<h1><h2>甲</h2></h1>",
            "<a href='https://example.org' style='text-decoration:none'>甲</a>"
        ]
        for html in unsupported {
            let original = note(html)
            let remembered = NoteListReview(date: original.modifiedAt, html: html, text: original.plainText)
            let state = EditorViewState.loaded(original, using: codec).applyingListReview(remembered)
            guard case .readOnly(_, let reason) = state else {
                Issue.record("Unsafe format remained editable: \(html)")
                continue
            }
            #expect(!reason.canConfirmEditing)
            #expect(!ContentSafetyInspector().inspectHTML(html).isEditable)
            #expect(HistoryBody(html, original.plainText).restoreHTML == html)
        }
        let supported = [
            "<div><b><font face='.AppleSystemUIFontBold'><span style='font-size:24px'>甲</span></font></b></div>",
            "<h1>甲<i><u><s>乙</s></u></i></h1><h2>丙</h2>",
            "<ol><li><p>甲</p></li><li><div>乙</div></li></ol>",
            "<ol><li>甲</li></ol><div><br></div><ol><li>乙</li></ol>",
            "<ul class='Apple-dash-list'><li><b>甲</b>乙</li></ul>",
            "<b><ul class='Apple-dash-list'><li>甲</li></ul></b>",
            "<div><a title='color:red' href='https://a.test/?color=red'>甲</a><code>乙</code></div>",
            "<span style='font-weight:700 !important; text-decoration:underline line-through'>甲</span>",
            "<div>&lt;span style='color:red'&gt;甲&lt;/span&gt;</div>", "<div>1 < 2</div>"
        ]
        for html in supported {
            #expect(EditorViewState.loaded(note(html), using: codec) == .editable(note(html)), "\(html)")
        }

        // Invoke the worker directly so the editor's own preflight can't mask a missing guard.
        let worker = try JXAScriptRunnerTests.testWorker(handlers: """
        inspect: rows => rows.map(html => hasProtectedComplexMarkup(html, true))
        """)
        let runner = JXAScriptRunner()
        let rows = unsupported + supported
        let result: [Bool] = try await runner.runWorkerJSON(workerScript: worker, operation: "inspect", payload: rows)
        await runner.shutdownWorker()
        try #require(result.count == rows.count)
        for (index, blocked) in result.enumerated() {
            #expect(blocked == (index < unsupported.count), "\(rows[index])")
        }
    }

    @Test("Neither a list approval nor an agent override unlocks colored text",
          arguments: [
            "<font face='PingFang' color='#D53538'>甲</font>",
            "<font/color='red' face='.PingFangUITextSC-Regular'>甲</font>",
            "<font/title='ok'style='color:red' face='.AppleColorEmojiUI'>甲</font>",
            "<div><b><font color='#3355CC'><span style='font-size: 24px'>甲</span></font></b></div>",
            "<UL><LI><span style='co&#108;or: #CCC'>甲</span></LI></UL>",
            "<span/style='color:red'>甲</span>",
            "<div class='custom'><em STYLE='font-style:italic; /* note */ COLOR: red !important'>甲</em></div>",
            "<ol><li style='-webkit-text-fill-color:rgb(1,2,3)'>甲</li></ol>"
          ])
    func color(_ html: String) async throws {
        let backend = MockNoteBackend()
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        await backend.simulateExternalEdit(id: id, htmlBody: html, plainText: "甲")
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let original = try await store.loadNoteContent(id: id)
        let review = NoteListReview(date: original.modifiedAt, html: html, text: "甲")
        let state = EditorViewState.loaded(original, using: AppleNotesHTMLCodec()).applyingListReview(review)
        #expect(state == .readOnly(original, .textColor))
        #expect(ContentSafetyInspector().inspect(original) == .readOnly(.textColor))
        #expect(!store.confirmEditorList(original, reason: .unverifiedList))
        let folder = try #require(store.activeFolderID)
        await #expect(throws: NoteBackendError.noteProtected(id)) {
            try await store.writeForAgent(original, in: folder, html: "<div>乙</div>", text: "乙", confirmedPlainList: true)
        }
        #expect(await backend.recordedUpdateAttempts() == 0)
    }

    @Test("A matching legacy quote remains visible and protected without changing history")
    func localQuote() throws {
        let source = "<blockquote>甲</blockquote>"
        let original = note(source)
        let flat = note("<div>甲</div>")
        let layout = try #require(AppleNotesHTMLCodec.quoteLayout(submitted: source, saved: flat.htmlBody,
                                                                  text: flat.plainText, modifiedAt: flat.modifiedAt))
        let codec = AppleNotesHTMLCodec(quoteLayout: layout)
        #expect(EditorViewState.loaded(flat, using: codec) == .readOnly(flat, .localQuote))
        #expect(codec.inspectSafety(of: flat).canArchiveBody)
        #expect(codec.inspectSafety(of: original).canArchiveBody)
        let tokens = PaperTheme().surfaceTokens(for: .yellow, isDarkAppearance: false)
        let display = codec.decodeToAttributedString(content: flat, tokens: tokens, baseFontSize: 15)
        try #require(display.string == "甲")
        #expect(display.attribute(.noteBlockStyle, at: 0, effectiveRange: nil) as? String == "quote")
        let other = note("<div>乙</div>")
        #expect(EditorViewState.loaded(other, using: codec) == .editable(other))
    }

    @Test("Conflict resolution cannot overwrite a protected or unconfirmed version",
          arguments: ["<blockquote>外部</blockquote>", "<mark>外部</mark>", "<ul><li>外部</li></ul>",
                      "<font color='#D53538'>外部</font>", "<ul><li style='color:red'>外部</li></ul>"])
    func conflict(_ html: String) async throws {
        let suite = "StickyNote.Review.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let backend = MockNoteBackend()
        let env = AppEnvironment(appSettings: AppSettings(defaults: defaults), backend: backend,
                                 metadataStore: InMemoryMetadataStore())
        let store = env.workspaceStore
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        _ = try await store.loadNoteContent(id: id)
        await backend.simulateExternalEdit(id: id, htmlBody: html, plainText: "外部")
        store.scheduleSave(noteID: id, htmlBody: "<div>草稿</div>", optimisticPlainText: "草稿")
        await store.flushAllSaves()
        let remote = try await store.reviewRemoteVersion(for: id)
        let before = await backend.recordedUpdateAttempts()
        do {
            try await store.resolveUsingLocal(remote)
            Issue.record("Overwrote protected content")
        } catch NoteBackendError.noteProtected(let protectedID) {
            #expect(protectedID == id)
        }
        #expect(await backend.recordedUpdateAttempts() == before)
        #expect(try await backend.fetchNoteContent(id: id).htmlBody == html)
        #expect(store.conflictedDrafts[id]?.localPlainText == "草稿")
        let reason = try #require(store.replacementSafety(of: remote).protectionReason)
        if reason.canConfirmEditing {
            try await store.resolveUsingLocal(remote, confirming: reason)
            #expect(try await backend.fetchNoteContent(id: id).plainText == "草稿")
            #expect(await backend.recordedUpdateAttempts() == before + 1)
        } else {
            await #expect(throws: NoteBackendError.self) { try await store.resolveUsingLocal(remote, confirming: reason) }
            #expect(await backend.recordedUpdateAttempts() == before)
        }
    }
}

@MainActor
@Suite("Mounted format confirmations", .serialized)
struct FormatReviewWindowTests {
    private func waitForLayout(_ host: NSView, in window: NSWindow,
                               sourceLocation: SourceLocation = #_sourceLocation,
                               until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        repeat {
            await Task.yield()
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            if ready() { return }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < deadline
        try #require(ready(), sourceLocation: sourceLocation)
    }

    private func click(_ window: NSWindow, x: CGFloat, y: CGFloat) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let click = try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            window.sendEvent(click)
        }
    }

    // These hosts omit the close and tear-off controls. The first header
    // button is the status menu. Only inspect popovers owned by this host.
    private func review(_ host: NSView, in window: NSWindow, confirm: Bool) async throws {
        await Task.yield()
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        try click(window, x: 15, y: host.bounds.height - 19)
        try await waitForLayout(host, in: window) {
            window.childWindows?.first(where: { $0.isVisible && $0.frame.width >= 250 }) != nil
        }
        let menu = try #require(window.childWindows?.first(where: { $0.isVisible && $0.frame.width >= 250 }))
        let contents = try #require(menu.contentView)
        // Let AppKit finish attaching the arrow and presenting the child
        // before sending a second mouse sequence to a different window.
        let presented = ContinuousClock.now
        try await waitForLayout(contents, in: menu) {
            contents.bounds.height > 65 && menu.alphaValue >= 0.99 &&
                (contents.layer?.animationKeys() ?? []).isEmpty &&
                presented.duration(to: .now) >= .milliseconds(220)
        }
        #expect(mountedEditor(in: host)?.isEditable == false)
        if confirm {
            // The edit action sits in the trailing corner in both languages.
            try click(menu, x: menu.frame.width - 54, y: 38)
            try await waitForLayout(host, in: window) { mountedEditor(in: host)?.isEditable == true && !menu.isVisible }
        } else {
            try click(window, x: 15, y: host.bounds.height - 19)
            try await waitForLayout(host, in: window) { !menu.isVisible }
        }
    }

    @Test("Paused sync tools stay under the pointer after reading and refreshing", .deckDisplay)
    func pausedToolbar() async throws {
        let backend = MockNoteBackend()
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        let id = NoteID("mock://note/1")
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        _ = try await store.loadNoteContent(id: id)
        let longText = String(repeating: "Remote ", count: 300)
        await backend.simulateExternalEdit(id: id, htmlBody: "<div><mark>\(longText)</mark></div>", plainText: longText)
        store.scheduleSave(noteID: id, htmlBody: "<div>Draft</div>", optimisticPlainText: "Draft")
        await store.flushAllSaves()
        let draft = try #require(store.conflictedDrafts[id])
        var copies = 0, opens = 0, refreshes = 0
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        await backend.delayNextReadDelivery { for await _ in gate {} }
        let button = NoteConflictBannerView(draft: draft, tokens: PaperTheme().surfaceTokens(for: .yellow, isDarkAppearance: false),
            isBusy: false, onUnlock: nil, onResolve: { _, _ in }, onRecreateAsNewNote: {}, onDiscardDeletedNote: {},
            onCopyLocalText: { copies += 1; return true }, onOpenInNotes: { opens += 1 }, onLocateCharacter: {})
        let host = NSHostingView(rootView: button.environment(store).environment(\.editorIconWidth, 21))
        host.sizingOptions = []
        let window = editorTestWindow(width: 190, height: 80, hosting: host)
        defer { window.close() }
        window.center()
        host.layoutSubtreeIfNeeded()
        try click(window, x: 95, y: 40)
        try await waitForLayout(host, in: window) {
            window.childWindows?.contains { $0.isVisible && $0.frame.height > 140 } == true
        }
        let menu = try #require(window.childWindows?.first { $0.isVisible && $0.frame.height > 140 })
        try await Task.sleep(for: .milliseconds(350))
        let frame = menu.frame
        release.finish()
        try await Task.sleep(for: .milliseconds(400))
        #expect(menu.frame == frame)
        // Measure from the centered content, excluding the popover's window margins.
        let right = frame.width / 2 + 356 / 2 - 14 - 15
        let y = frame.height / 2 + 426 / 2 - 14 - 15
        try click(menu, x: right - 64, y: y)
        #expect(copies == 1)
        let (reload, complete) = AsyncStream<Void>.makeStream()
        defer { complete.finish() }
        await backend.delayNextReadDelivery { @MainActor in
            refreshes += 1
            for await _ in reload {}
        }
        try click(menu, x: right - 32, y: y)
        try await waitForLayout(host, in: window) { refreshes == 1 }
        try await Task.sleep(for: .milliseconds(250))
        #expect(menu.frame == frame)
        complete.finish()
        try await Task.sleep(for: .milliseconds(250))
        #expect(menu.frame == frame)
        try click(menu, x: right, y: y)
        try await waitForLayout(host, in: window) { !menu.isVisible }
        #expect(opens == 1)
        #expect(copies == 1)
    }

    @Test("Editor popovers accept clicks on their visible controls", .deckDisplay,
          arguments: ["color", "list", "style", "delete", "history", "readOnly"])
    func popoverTargets(_ kind: String) async throws {
        let (settings, clear) = try makeTestSettings()
        defer { clear() }
        let env = AppEnvironment(appSettings: settings, backend: MockNoteBackend(), metadataStore: InMemoryMetadataStore())
        let tokens = env.themeManager.deckPaper(for: .yellow, scheme: .light, expanded: true)
        let id = NoteID("mock://note/1")
        var color: NoteColor?, command: NoteEditorCommand?, deletes = 0, opens = 0
        let controls = Group {
            switch kind {
            case "history":
                NoteHistoryButton(noteID: id, tokens: tokens)
            case "readOnly":
                NoteProtectionBannerView(noteID: id, version: 1, reason: .highlight, tokens: tokens,
                    isBusy: false, onOpenInNotes: { opens += 1 }, onUnlock: nil, onConfirm: {})
            default:
                NoteEditorFooterBarView(noteID: id, noteColor: .yellow, tokens: tokens, isEditable: true,
                    isPerformingAction: false, onSelectColor: { color = $0 }, currentBlockStyle: { .body },
                    inlineStyle: .init(), paragraph: .plain, onExecuteCommand: { command = $0 },
                    onDelete: { deletes += 1 }, onOpenInNotes: nil)
            }
        }
        let host = NSHostingView(rootView: controls.withAppEnvironment(env))
        host.sizingOptions = []
        let window = editorTestWindow(width: 356, height: 43, hosting: host)
        defer { window.close() }
        window.center()
        host.layoutSubtreeIfNeeded()
        let x: CGFloat = switch kind {
        case "color": 28
        case "style": 86
        case "delete": 328
        default: 178
        }
        if kind == "list" {
            // The palette opens on hover. Deliver the enter event to its own
            // tracking view without moving the user's pointer.
            func trackingView(in view: NSView) -> NSView? {
                if view.trackingAreas.contains(where: { $0.owner === view && $0.options.contains(.activeAlways) }) {
                    return view
                }
                for child in view.subviews {
                    if let result = trackingView(in: child) { return result }
                }
                return nil
            }
            let anchor = try #require(host.subviews.compactMap { trackingView(in: $0) }.first)
            let event = try #require(NSEvent.enterExitEvent(with: .mouseEntered, location: NSPoint(x: 58, y: 21),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, trackingNumber: 0, userData: nil))
            anchor.mouseEntered(with: event)
        } else {
            try click(window, x: x, y: 21)
        }
        try await waitForLayout(host, in: window) {
            window.childWindows?.contains { $0.isVisible && $0.frame.width > 80 } == true
        }
        let menu = try #require(window.childWindows?.first { $0.isVisible && $0.frame.width > 80 })
        try await Task.sleep(for: .milliseconds(300))
        let size = menu.frame.size
        switch kind {
        case "list":
            try click(menu, x: size.width / 2 + 17, y: size.height / 2)
            #expect(command == .chooseList(.number))
        case "color": // Fourth of six swatches
            try click(menu, x: size.width / 2 + 19, y: size.height / 2)
            #expect(color == .rose)
        case "style":
            try click(menu, x: size.width / 2, y: size.height / 2)
            #expect(command == .setBlockStyle(.heading))
        case "delete":
            try click(menu, x: size.width - 54, y: 38)
            #expect(deletes == 1)
        case "history":
            try click(menu, x: size.width - 41, y: size.height - 41)
        default:
            try click(menu, x: size.width - 42, y: size.height - 42)
            #expect(opens == 1)
        }
        try await waitForLayout(host, in: window) { !menu.isVisible }
    }

    @Test("The footer opens a linked original even while protected or paused, without writing",
          .deckDisplay, arguments: ["manual", "color", "locked", "conflict", "find", "ordinary"])
    func revealFromFooter(_ mode: String) async throws {
        let (settings, clear) = try makeTestSettings()
        defer { clear() }
        let backend = MockNoteBackend()
        let env = AppEnvironment(appSettings: settings, backend: backend, metadataStore: InMemoryMetadataStore())
        let store = env.workspaceStore
        let id = NoteID("mock://note/1")
        let html = mode == "color" ? "<font color='red'>AB</font>" : "<div>AB</div>"
        await backend.simulateExternalEdit(id: id, htmlBody: html, plainText: "AB")
        if mode == "locked" { await backend.simulateLock(id, locked: true) }
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let initial = try await store.loadNoteContent(id: id)
        if mode == "manual" { try #require(store.setReadOnly(true, for: id)) }
        if mode == "conflict" || mode == "find" {
            await backend.simulateExternalEdit(id: id, htmlBody: "<div>CD</div>", plainText: "CD",
                                               modifiedAt: initial.modifiedAt)
            store.scheduleSave(noteID: id, htmlBody: "<div>AB!</div>", optimisticPlainText: "AB!")
            await store.flushAllSaves()
            try #require(store.conflictedDrafts[id] != nil)
        }
        let draft = store.conflictedDrafts[id]
        let writes = await backend.recordedUpdateAttempts()
        let tokens = env.themeManager.deckPaper(for: .yellow, scheme: .light, expanded: true)
        let host = NSHostingView(rootView: NoteEditorView(noteID: id, initialContent: initial,
                                                        initialConflictedDraft: draft, initialTokens: tokens)
            .withAppEnvironment(env))
        host.sizingOptions = []
        let window = editorTestWindow(width: 198, height: 182, hosting: host)
        defer { window.close() }
        try await waitForLayout(host, in: window) {
            store.hasOpenEditors && (mode == "locked" || mountedEditor(in: host) != nil)
        }
        if mode == "find" {
            mountedEditor(in: host)?.onRequestFind?()
            try await waitForLayout(host, in: window) { firstTestView(NSTextField.self, in: host) != nil }
        }
        try click(window, x: host.bounds.width - 17, y: 21)
        let end = ContinuousClock.now + .seconds(1)
        while await backend.recordedOpenedNoteIDs().isEmpty && .now < end {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await backend.recordedOpenedNoteIDs() == [id])
        #expect(await backend.recordedUpdateAttempts() == writes)
        #expect(store.conflictedDrafts[id] == draft)
    }

    @Test("A same-second format change dismisses the old delete confirmation", .deckDisplay)
    func confirmCurrentRevision() async throws {
        let (settings, cleanup) = try makeTestSettings()
        defer { cleanup() }
        let backend = MockNoteBackend()
        let env = AppEnvironment(appSettings: settings, backend: backend, metadataStore: InMemoryMetadataStore())
        let store = env.workspaceStore
        let id = NoteID("mock://note/1")
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        await backend.simulateExternalEdit(id: id, htmlBody: "<div>AB</div>", plainText: "AB", modifiedAt: date)
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let host = NSHostingView(rootView: NoteEditorView(noteID: id).withAppEnvironment(env))
        host.sizingOptions = []
        let window = editorTestWindow(width: 198, height: 182, hosting: host)
        defer { window.close() }
        window.center()
        try await waitForLayout(host, in: window) { mountedEditor(in: host)?.string == "AB" }

        func showDelete() async throws -> NSWindow {
            try click(window, x: host.bounds.width - 36, y: 21)
            try await waitForLayout(host, in: window) {
                window.childWindows?.contains { $0.isVisible && $0.frame.width > 180 && $0.alphaValue >= 0.99 } == true
            }
            return try #require(window.childWindows?.first { $0.isVisible && $0.frame.width > 180 })
        }
        let original = try await showDelete()
        let newHTML = "<div><b>AB</b></div>"
        await backend.simulateExternalEdit(id: id, htmlBody: newHTML, plainText: "AB", modifiedAt: date)
        try #require(await store.refreshActiveWorkspace())
        try await waitForLayout(host, in: window) {
            store.cachedNoteContent(for: id)?.htmlBody == newHTML && !original.isVisible
        }
        #expect(try await backend.fetchNoteContent(id: id).htmlBody == newHTML)
        let reviewed = try await showDelete()
        try click(reviewed, x: reviewed.frame.width - 54, y: 38)
        try await waitForLayout(host, in: window) { store.note(for: id) == nil }
        await #expect(throws: NoteBackendError.noteNotFound(id)) { try await backend.fetchNoteContent(id: id) }
    }

    @Test("A manual lock preserves pending text and selection, blocks input, and keeps receiving Notes updates",
          .deckDisplay)
    func manualLock() async throws {
        let (settings, cleanup) = try makeTestSettings()
        defer { cleanup() }
        let backend = MockNoteBackend()
        let env = AppEnvironment(appSettings: settings, backend: backend, metadataStore: InMemoryMetadataStore())
        let store = env.workspaceStore
        let id = NoteID("mock://note/1")
        await backend.simulateExternalEdit(id: id, htmlBody: "<div>AB</div>", plainText: "AB")
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let initial = try await store.loadNoteContent(id: id)
        let tokens = env.themeManager.deckPaper(for: .yellow, scheme: .dark, expanded: true)
        let host = NSHostingView(rootView: NoteEditorView(noteID: id, initialContent: initial, initialTokens: tokens)
            .withAppEnvironment(env))
        host.sizingOptions = []
        let window = editorTestWindow(width: 198, height: 182, hosting: host)
        defer { window.close() }
        try await waitForLayout(host, in: window) { store.hasOpenEditors && mountedEditor(in: host)?.isEditable == true }
        let text = try #require(mountedEditor(in: host))
        let cursor = NSRange(location: 1, length: 0)
        text.setMarkedText("pin", selectedRange: NSRange(location: 3, length: 0), replacementRange: cursor)
        #expect(!store.setReadOnly(true, for: id))
        #expect(text.hasMarkedText())
        text.insertText("拼", replacementRange: text.markedRange())
        let selection = NSRange(location: 1, length: 1)
        text.setSelectedRange(selection)
        try await waitForLayout(host, in: window) { !text.hasMarkedText() && text.string == "A拼B" }
        try click(window, x: 12, y: host.bounds.height - 19)
        try await waitForLayout(host, in: window) { !text.isEditable }
        #expect(store.note(for: id)?.uiState.isReadOnly == true)
        #expect(text === mountedEditor(in: host))
        #expect(text.isSelectable && text.selectedRange() == selection)
        #expect(text.undoManager == nil)
        let undo = NSMenuItem(title: "", action: #selector(RichNoteNSTextView.undoEdit(_:)), keyEquivalent: "z")
        #expect(!text.validateMenuItem(undo))
        text.undoEdit(undo)
        text.redoEdit(nil)
        text.insertText("X", replacementRange: selection)
        text.setMarkedText("XX", selectedRange: cursor, replacementRange: selection)
        text.insertNewline(nil)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let type = try #require(text.writablePasteboardTypes.first { text.readablePasteboardTypes.contains($0) })
        board.clearContents()
        #expect(text.writeSelection(to: board, types: [type]))
        #expect(board.string(forType: .string) == "拼")
        #expect(!text.readSelection(from: board, type: type))
        #expect(text.string == "A拼B" && !text.hasMarkedText())
        await store.flushAllSaves()
        #expect(await backend.recordedUpdateAttempts() == 1)
        #expect(try await backend.fetchNoteContent(id: id).plainText == "A拼B")
        try await review(host, in: window, confirm: true)
        #expect(text === mountedEditor(in: host))
        #expect(text.validateMenuItem(undo))
        #expect(text.string == "A拼B" && text.selectedRange() == selection)
        #expect(store.setReadOnly(true, for: id))
        await backend.simulateExternalEdit(id: id, htmlBody: "<div>新正文</div>", plainText: "新正文")
        _ = await store.refreshActiveWorkspace()
        try await waitForLayout(host, in: window) { text.string == "新正文" && !text.isEditable }
        await backend.simulateExternalEdit(id: id, htmlBody: "<blockquote>引用</blockquote>", plainText: "引用")
        _ = await store.refreshActiveWorkspace()
        try await waitForLayout(host, in: window) { mountedEditor(in: host)?.string.contains("引用") == true }
        #expect(store.setReadOnly(false, for: id))
        try await waitForLayout(host, in: window) { mountedEditor(in: host)?.isEditable == false }
        try await review(host, in: window, confirm: false)
        #expect(mountedEditor(in: host)?.isEditable == false)
        #expect(await backend.recordedUpdateAttempts() == 1)
    }

    @Test("A colored creation receipt waits for composition and protects both versions", .deckDisplay,
          arguments: ["cancel", "empty", "commit"])
    func colorDuringPromotion(_ action: String) async throws {
        let (settings, cleanup) = try makeTestSettings()
        defer { cleanup() }
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let backend = MockNoteBackend(beforeCreateDelivery: { _ in for await _ in gate { break } })
        let env = AppEnvironment(appSettings: settings, backend: backend, metadataStore: InMemoryMetadataStore())
        let store = env.workspaceStore
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let styled = "<div><span style='color:red'>AB</span></div>"
        await backend.normalizeNextWrite(to: styled)
        let draft = try #require(store.beginOptimisticNoteCreation(title: "AB", htmlBody: "<div>AB</div>"))
        func page(_ id: NoteID) -> some View { NoteEditorView(noteID: id).withAppEnvironment(env) }
        let host = NSHostingView(rootView: page(draft.id))
        host.sizingOptions = []
        let window = editorTestWindow(width: 330, height: 290, hosting: host)
        defer { store.onDraftNotePromoted = nil; window.close() }
        try await waitForLayout(host, in: window) { mountedEditor(in: host)?.string == "AB" }
        let view = try #require(mountedEditor(in: host))
        let editor = try #require(view.delegate as? RichNoteTextViewCoordinator)
        view.setMarkedText("pin", selectedRange: NSRange(location: 3, length: 0),
                           replacementRange: NSRange(location: 1, length: 0))
        store.onDraftNotePromoted = { _, id in host.rootView = page(id) }
        release.finish()
        let real = try #require(await store.awaitDraftResolution(for: draft.id))
        try await waitForLayout(host, in: window) { editor.lastAppliedNoteID == real }
        try #require(view.hasMarkedText() && view.isEditable)
        if action == "cancel" {
            view.setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: view.markedRange())
        } else {
            view.insertText(action == "commit" ? "拼" : "", replacementRange: view.markedRange())
        }
        if action == "commit" {
            await store.flushAllSaves()
            #expect(store.conflictedDrafts[real]?.localPlainText == "A拼B")
        } else {
            try await waitForLayout(host, in: window) { mountedEditor(in: host)?.isEditable == false }
            #expect(mountedEditor(in: host)?.string == "AB")
            #expect(store.conflictedDrafts[real] == nil)
            #expect(await backend.recordedUpdateAttempts() == 0)
        }
        #expect(try await backend.fetchNoteContent(id: real).htmlBody == styled)
    }

    @Test("Returning from Notes checks color without requiring a change of application or timestamp", .deckDisplay,
          arguments: ["app", "fraction", "key", "pointer", "responder", "late", "slow", "rollback"])
    func colorOnReturn(_ trigger: String) async throws {
        let (settings, cleanup) = try makeTestSettings()
        defer { cleanup() }
        let backend = MockNoteBackend()
        let env = AppEnvironment(appSettings: settings, backend: backend, metadataStore: InMemoryMetadataStore())
        let store = env.workspaceStore
        let id = NoteID("mock://note/1")
        let date = Date(timeIntervalSince1970: 1000)
        await backend.simulateExternalEdit(id: id, htmlBody: "<div>AB</div>", plainText: "AB", modifiedAt: date)
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let host = NSHostingView(rootView: NoteEditorView(noteID: id).withAppEnvironment(env))
        host.sizingOptions = []
        let window = editorTestWindow(width: 198, height: 182, hosting: host)
        defer { window.close() }
        try await waitForLayout(host, in: window) { mountedEditor(in: host)?.isEditable == true }
        let styled = ##"<div><font color="#D53538">AB</font></div>"##
        let editor = try #require(mountedEditor(in: host))
        try #require(window.makeFirstResponder(editor))
        try #require(window.makeFirstResponder(nil))
        store.shouldRecheckEditor = { _ in true }
        let stamp = date.addingTimeInterval(trigger == "fraction" ? 0.25 : trigger == "rollback" ? -2 : 0)
        if trigger == "late" || trigger == "slow" {
            // The first read already captured the old HTML. No second system event follows.
            await backend.delayNextReadDelivery {
                await backend.simulateExternalEdit(id: id, htmlBody: styled, plainText: "AB", modifiedAt: stamp)
                if trigger == "slow" { try? await Task.sleep(for: .milliseconds(850)) }
            }
        } else {
            await backend.simulateExternalEdit(id: id, htmlBody: styled, plainText: "AB", modifiedAt: stamp)
        }
        switch trigger {
        case "key": NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        case "pointer": store.editorReturned(to: id, via: .pointer)
        case "responder", "late", "slow": try #require(window.makeFirstResponder(editor))
        case "rollback":
            try #require(window.makeFirstResponder(editor))
            _ = await store.checkOpenEditorsFreshness(returningFromNotes: true)
        default: _ = await store.checkOpenEditorsFreshness(returningFromNotes: true)
        }
        try await waitForLayout(host, in: window) { mountedEditor(in: host)?.isEditable == false }
        #expect(store.cachedNoteContent(for: id)?.htmlBody == styled)
        if trigger == "app" { try await review(host, in: window, confirm: false) }
        let view = try #require(mountedEditor(in: host))
        view.insertText("X", replacementRange: NSRange(location: 0, length: 0))
        #expect(view.string == "AB" && view.isSelectable && !view.isEditable)
        await store.flushAllSaves()
        #expect(await backend.recordedUpdateAttempts() == 0)
        #expect(try await backend.fetchNoteContent(id: id).htmlBody == styled)
    }

    @Test("Unlocking restores Undo and Redo without reloading the saved snapshot", .deckDisplay)
    func undoAcrossLock() async throws {
        let (settings, cleanup) = try makeTestSettings()
        defer { cleanup() }
        let backend = MockNoteBackend()
        let env = AppEnvironment(appSettings: settings, backend: backend, metadataStore: InMemoryMetadataStore())
        let store = env.workspaceStore
        let id = NoteID("mock://note/1")
        await backend.simulateExternalEdit(id: id, htmlBody: "<div>AB</div>", plainText: "AB")
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let initial = try await store.loadNoteContent(id: id)
        let tokens = env.themeManager.deckPaper(for: .yellow, scheme: .dark, expanded: true)
        let host = NSHostingView(rootView: NoteEditorView(noteID: id, initialContent: initial, initialTokens: tokens)
            .withAppEnvironment(env))
        host.sizingOptions = []
        let window = editorTestWindow(width: 270, height: 225, hosting: host)
        defer { window.close() }
        try await waitForLayout(host, in: window) { store.hasOpenEditors && mountedEditor(in: host)?.isEditable == true }
        let text = try #require(mountedEditor(in: host))
        window.makeFirstResponder(text)
        text.insertText("X", replacementRange: NSRange(location: 1, length: 0))
        text.breakUndoCoalescing()
        try #require(store.setReadOnly(true, for: id))
        try await waitForLayout(host, in: window) { !text.isEditable }
        await store.flushAllSaves()
        #expect(try await backend.fetchNoteContent(id: id).plainText == "AXB")
        #expect(await backend.recordedUpdateAttempts() == 1)
        try #require(store.setReadOnly(false, for: id))
        try await waitForLayout(host, in: window) { text.isEditable }
        text.undoEdit(nil)
        #expect(text.string == "AB")
        store.commitPendingEditorEdits(for: id)
        await store.flushAllSaves()
        #expect(try await backend.fetchNoteContent(id: id).plainText == "AB")
        #expect(await backend.recordedUpdateAttempts() == 2)
        text.redoEdit(nil)
        #expect(text.string == "AXB")
        store.commitPendingEditorEdits(for: id)
        await store.flushAllSaves()
        #expect(try await backend.fetchNoteContent(id: id).plainText == "AXB")
        #expect(await backend.recordedUpdateAttempts() == 3)

        // A newly introduced unsupported format must also protect the
        // mounted editor, not just the next one opened from the cache.
        await backend.normalizeNextWrite(to: "<div style='color:red'>AXYB</div>")
        text.insertText("Y", replacementRange: NSRange(location: 2, length: 0))
        store.commitPendingEditorEdits(for: id)
        await store.flushAllSaves()
        try await waitForLayout(host, in: window) { mountedEditor(in: host)?.isEditable == false }
        #expect(mountedEditor(in: host)?.string == "AXYB")
        #expect(store.conflictedDrafts[id] == nil)
        #expect(await backend.recordedUpdateAttempts() == 4)
    }

    @Test("Acknowledging a risk alone never saves or unlocks a protected original", .deckDisplay,
          arguments: ["plain", "title", "heading", "quote", "check", "bullets", "style"])
    func confirm(_ kind: String) async throws {
        let (settings, clearSettings) = try makeTestSettings()
        defer { clearSettings() }
        let backend = MockNoteBackend()
        let env = AppEnvironment(appSettings: settings, backend: backend, metadataStore: InMemoryMetadataStore())
        let store = env.workspaceStore
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let id = NoteID("mock://note/1")
        let html = switch kind {
        case "title": "<div><h1>甲</h1></div>"
        case "heading": "<div><h2>甲</h2></div>"
        case "quote": "<blockquote>甲</blockquote>"
        case "check": "<ul><li data-checked=true>甲</li></ul>"
        case "bullets": "<ul><li>甲</li></ul>"
        case "style": "<div style='color: red'>甲</div>"
        default: "<div>甲</div>"
        }
        await backend.simulateExternalEdit(id: id, htmlBody: html, plainText: "甲")
        let initial = try await store.loadNoteContent(id: id)
        let tokens = env.themeManager.deckPaper(for: .yellow, scheme: .dark, expanded: true)
        let host = NSHostingView(rootView: NoteEditorView(noteID: id, initialContent: initial, initialTokens: tokens)
            .withAppEnvironment(env).environment(\.deckPaperScheme, .dark).environment(\.colorScheme, .dark))
        host.sizingOptions = []
        let window = editorTestWindow(width: 198, height: 182, hosting: host)
        defer { window.close() }
        try await waitForLayout(host, in: window) {
            store.hasOpenEditors && (mountedEditor(in: host)?.enclosingScrollView?.bounds.height ?? 0) > 50
        }
        let before = try #require(mountedEditor(in: host))
        try #require(before.isSelectable && before.string.contains("甲"))
        if ["plain", "title", "heading"].contains(kind) {
            try #require(before.isEditable)
            #expect(await backend.recordedUpdateAttempts() == 0)
            before.insertText("乙", replacementRange: NSRange(location: 1, length: 0))
            store.commitPendingEditorEdits(for: id)
            await store.flushSave(noteID: id)
            #expect(try await backend.fetchNoteContent(id: id).htmlBody == html.replacing("甲", with: "甲乙"))
            #expect(await backend.recordedUpdateAttempts() == 1)
            return
        }
        try #require(!before.isEditable)
        let protected = kind != "bullets"
        try await review(host, in: window, confirm: !protected)
        let after = try #require(mountedEditor(in: host))
        #expect(after.isEditable == !protected)
        #expect(await backend.recordedUpdateAttempts() == 0)
        #expect(try await backend.fetchNoteContent(id: id).matchesSnapshot(initial))
        if !protected {
            after.insertText("乙", replacementRange: NSRange(location: after.string.utf16.count, length: 0))
            store.commitPendingEditorEdits(for: id)
            await store.flushSave(noteID: id)
            #expect(try await backend.fetchNoteContent(id: id).htmlBody.contains("甲乙"))
            #expect(await backend.recordedUpdateAttempts() == 1)
        }
    }
}

extension FormatReviewWindowTests {
    @Test("Only confirmed plain lists reopen directly. Unsupported styles still open read-only",
          .deckDisplay, arguments: ["bullets", "styled", "local"])
    func reopenList(_ kind: String) async throws {
        let suite = "StickyNote.ListReview.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let backend = MockNoteBackend()
        let env = AppEnvironment(appSettings: AppSettings(defaults: defaults), backend: backend,
                                 metadataStore: InMemoryMetadataStore())
        let store = env.workspaceStore
        let id = NoteID("mock://note/1")
        let original = switch kind {
        case "local": "<div>甲</div>"
        case "styled": "<ul><li style='color:red'>甲</li></ul>"
        default: "<ul><li>甲</li></ul>"
        }
        await backend.simulateExternalEdit(id: id, htmlBody: original, plainText: "甲")
        try #require(await store.connectWorkspace(promptIfNeeded: false))

        func open(_ action: String, editable: Bool) async throws {
            let initial = try await store.loadNoteContent(id: id, forceReload: true)
            let tokens = env.themeManager.deckPaper(for: .yellow, scheme: .dark, expanded: true)
            let host = NSHostingView(rootView: NoteEditorView(noteID: id, initialContent: initial, initialTokens: tokens)
                .withAppEnvironment(env).environment(\.deckPaperScheme, .dark).environment(\.colorScheme, .dark))
            host.sizingOptions = []
            let window = editorTestWindow(width: 198, height: 182, hosting: host)
            defer { window.close() }
            try await waitForLayout(host, in: window) {
                guard let text = mountedEditor(in: host), let scroll = text.enclosingScrollView else { return false }
                return store.hasOpenEditors && scroll.bounds.height > 50 && text.isEditable == editable
            }
            let view = try #require(mountedEditor(in: host))
            try #require(view.isSelectable && view.string.contains(action == "external" ? "乙" : "甲"))
            if action == "local" {
                let coordinator = try #require(view.delegate as? RichNoteTextViewCoordinator)
                view.setSelectedRange(NSRange(location: view.string.utf16.count, length: 0))
                coordinator.perform(.chooseList(.dash), for: id)
                try #require(view.string == "– 甲")
                store.commitPendingEditorEdits(for: id)
            } else if action == "confirm" || action == "check" {
                try await review(host, in: window, confirm: action == "confirm")
                #expect(mountedEditor(in: host)?.isEditable == (action == "confirm"))
            }
            window.contentView = nil
            try await waitForLayout(host, in: window) { !store.hasOpenEditors }
            await store.flushAllSaves()
            #expect(await backend.recordedUpdateAttempts() == (kind == "local" ? 1 : 0))
            if action != "local" {
                #expect(try await backend.fetchNoteContent(id: id).matchesSnapshot(initial))
            }
        }

        try await open(kind == "local" ? "local" : (kind == "styled" ? "check" : "confirm"), editable: kind == "local")
        let saved = try await backend.fetchNoteContent(id: id)
        try #require(saved.htmlBody.contains(kind == "local" ? "Apple-dash-list" : "<ul>"))
        try await open("reopen", editable: kind != "styled")
        await backend.simulateExternalEdit(id: id, htmlBody: "<ul><li>乙</li></ul>", plainText: "乙",
                                           modifiedAt: saved.modifiedAt)
        try await open("external", editable: false)
        await backend.simulateExternalEdit(id: id, htmlBody: "<ul><li data-checked=true>甲</li></ul>",
                                           plainText: "甲", modifiedAt: saved.modifiedAt)
        try await open("check", editable: false)
    }
}
