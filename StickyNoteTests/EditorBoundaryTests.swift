import AppKit
import SwiftUI
import Synchronization
import Testing
@testable import StickyNote

@MainActor
@Suite("Editor input and find boundaries")
struct EditorBoundaryTests {
    @Test("IME input preserves title and heading weight without flattening supplied styled runs",
          arguments: [NoteBlockStyle.title, .heading], ["plain", "boldOff", "styled", "italic", "mono"])
    func headingCommit(_ block: NoteBlockStyle, _ input: String) throws {
        let view = RichNoteNSTextView(editorFrame: NSRect(x: 0, y: 0, width: 320, height: 180))
        let coordinator = RichNoteTextViewCoordinator()
        view.delegate = coordinator
        coordinator.textView = view
        let attributes = view.typography.attributes(for: block)
        if input != "plain" { view.typingStyle.set(.boldFontMask, enabled: false) }
        view.typingAttributes = attributes
        let caret = NSRange(location: 0, length: 0)
        view.setMarkedText("a", selectedRange: NSRange(location: 1, length: 0), replacementRange: caret)
        let styled = view.typography.attributes(for: block, isItalic: input == "italic", isMonospace: input == "mono")
        let incoming = input == "plain" || input == "boldOff" ? [.font: NSFont.systemFont(ofSize: 11)] : styled
        let text = NSAttributedString(string: "A", attributes: incoming)
        let prepared = view.typingStyle.applying(to: text, fallback: view.typography.font(for: block), block: block)
        let expected = try #require(styled[.font] as? NSFont)
        #expect(prepared.attribute(.font, at: 0, effectiveRange: nil) as? NSFont == expected)
        view.insertText(text, replacementRange: view.markedRange())
        let actual = try #require(view.textStorage?.attributes(at: 0, effectiveRange: nil))
        #expect(actual[.noteBlockStyle] as? String == block.rawValue)
        #expect(actual[.font] as? NSFont == expected)
        let html = AppleNotesHTMLCodec().encodeToAppleNotesHTML(attributedString: view.attributedString(), fallbackTitle: "")
        #expect(html.contains("<code>") == (input == "mono"))
        #expect(html.contains("<i>") == (input == "italic"))
    }

    @Test("Mixed commits keep CJK fallback, explicit code spans and the original caret style", .deckDisplay,
          arguments: [NoteBlockStyle.title, .heading, .body], [false, true])
    func codeContinuation(_ block: NoteBlockStyle, monoCaret: Bool) throws {
        let view = RichNoteNSTextView(editorFrame: NSRect(x: 0, y: 0, width: 320, height: 200))
        let window = editorTestWindow(width: 320, height: 200, hosting: view)
        defer { window.close() }
        let coordinator = RichNoteTextViewCoordinator()
        coordinator.textView = view
        view.delegate = coordinator
        let storage = try #require(view.textStorage)
        storage.delegate = coordinator
        view.isRichText = true
        try #require(window.makeFirstResponder(view))
        let plain = view.typography.attributes(for: block)
        let code = view.typography.attributes(for: block, isItalic: true, isMonospace: true)
        let caret = monoCaret ? code : plain
        storage.setAttributedString(NSAttributedString(string: "AB", attributes: plain))
        view.setSelectedRange(NSRange(location: 1, length: 0))
        view.typingAttributes = caret
        view.setMarkedText("a", selectedRange: NSRange(location: 1, length: 0), replacementRange: view.selectedRange())
        let input = NSMutableAttributedString(string: "P", attributes: plain)
        input.append(NSAttributedString(string: "中X", attributes: code))
        view.insertText(input, replacementRange: view.markedRange())
        #expect(view.typingAttributes[.font] as? NSFont == caret[.font] as? NSFont)
        view.insertText("Y", replacementRange: view.selectedRange())
        try #require(storage.string == "AP中XYB")
        let glyph = storage.attributes(at: 2, effectiveRange: nil)
        let face = try #require(glyph[.font] as? NSFont)
        #expect(face.pointSize == (code[.font] as? NSFont)?.pointSize)
        #expect(glyph[.noteMonospace] as? Bool == true)
        #expect(!NoteTypography.inlineTraits(in: glyph).contains(.italicFontMask))
        #expect(CTFontGetMatrix(face).c == 0)
        #expect(storage.attribute(.font, at: 3, effectiveRange: nil) as? NSFont == code[.font] as? NSFont)
        #expect(storage.attribute(.font, at: 4, effectiveRange: nil) as? NSFont == caret[.font] as? NSFont)
        let html = AppleNotesHTMLCodec().encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "")
        #expect(html.contains(monoCaret ? "AP<code>中</code><i><code>XY</code></i>B" : "AP<code>中</code><i><code>X</code></i>YB"))
    }

    @Test("Mixed heading input preserves its sizes through composition, undo and redo", .deckDisplay,
          arguments: [NoteBlockStyle.title, .heading], [false, true])
    func mixedHeadingUndo(_ block: NoteBlockStyle, marked: Bool) throws {
        let panel = FloatingNotePanel(noteID: NoteID("mock://mixed"), contentRect: NSRect(x: 0, y: 0, width: 330, height: 250))
        defer { panel.close() }
        let view = RichNoteNSTextView(editorFrame: panel.frame)
        let coordinator = RichNoteTextViewCoordinator()
        view.delegate = coordinator
        coordinator.textView = view
        view.isRichText = true
        view.allowsUndo = true
        let storage = try #require(view.textStorage)
        storage.delegate = coordinator
        panel.contentView = view
        let plain = view.typography.attributes(for: block)
        let mono = view.typography.attributes(for: block, isMonospace: true)
        storage.setAttributedString(NSAttributedString(string: "A🍒B", attributes: plain))
        let selected = NSRange(location: 1, length: 2)
        view.setSelectedRange(selected)
        view.typingAttributes = plain
        let undo = try #require(view.undoManager)
        undo.groupsByEvent = false
        undo.removeAllActions()
        undo.beginUndoGrouping()
        if marked {
            view.setMarkedText("xyz", selectedRange: NSRange(location: 3, length: 0), replacementRange: selected)
        }
        let input = NSMutableAttributedString(string: "X", attributes: mono)
        input.append(NSAttributedString(string: "Y", attributes: plain))
        view.insertText(input, replacementRange: NSRange(location: NSNotFound, length: 0))
        undo.endUndoGrouping()
        #expect(!view.hasMarkedText())
        #expect(view.selectedRange() == NSRange(location: 3, length: 0))
        func verify() throws {
            try #require(storage.string == "AXYB")
            for index in 0..<4 {
                let expected = index == 1 ? mono : plain
                #expect(storage.attribute(.font, at: index, effectiveRange: nil) as? NSFont == expected[.font] as? NSFont)
            }
            let html = AppleNotesHTMLCodec().encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "")
            #expect(html.contains("A<code>X</code>YB"))
        }
        try verify()
        undo.undo()
        #expect(view.string == "A🍒B")
        undo.redo()
        try verify()
    }

    @Test("External lock preserves marked text until commit and keeps earlier local edits",
          .deckDisplay, arguments: [false, true])
    func lockDuringInput(_ edited: Bool) async throws {
        let (settings, cleanup) = try makeTestSettings()
        defer { cleanup() }
        let backend = MockNoteBackend()
        let environment = AppEnvironment(appSettings: settings, backend: backend, metadataStore: InMemoryMetadataStore())
        let store = environment.workspaceStore
        let id = NoteID("mock://note/1")
        await backend.simulateExternalEdit(id: id, htmlBody: "<div>原文</div>", plainText: "原文")
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let deck = DeckStateMachine(expandedIdleDelay: .milliseconds(50))
        deck.pointerEnteredDeck()
        deck.openNote(id)
        let host = NSHostingView(rootView: NoteEditorView(noteID: id, onCompositionStateChanged: deck.setComposingText)
            .withAppEnvironment(environment))
        host.sizingOptions = []
        let window = editorTestWindow(width: 368, height: 280, hosting: host)
        defer { window.close() }
        try await wait { mountedEditor(in: host)?.string == "原文" }
        let view = try #require(mountedEditor(in: host))
        try #require(window.makeFirstResponder(view))
        let prefix = edited ? "已确认" : ""
        if edited { view.insertText(prefix, replacementRange: NSRange(location: 0, length: 0)) }
        view.setMarkedText("pinyin", selectedRange: NSRange(location: 1, length: 0),
                           replacementRange: NSRange(location: prefix.utf16.count, length: 1))
        try #require(view.hasMarkedText() && deck.isComposingText)
        await backend.simulateLock(id, locked: true, modifiedAt: Date().addingTimeInterval(10))
        try #require(await store.refreshActiveWorkspace())
        await store.flushAllSaves()
        #expect(store.conflictedDrafts[id]?.localPlainText == (edited ? "已确认原文" : nil))
        if !edited { #expect(await backend.recordedUpdateAttempts() == 0) }
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        try #require(deck.isComposingText && view.hasMarkedText())
        deck.pointerExitedDeck()
        view.insertText("拼音", replacementRange: view.markedRange())
        await store.flushAllSaves()
        #expect(!deck.isComposingText && !view.hasMarkedText())
        #expect(store.conflictedDrafts[id]?.localPlainText == prefix + "拼音文")
        try await wait { deck.phase != .expanded(id) }
        await backend.simulateLock(id, locked: false)
        #expect(try await backend.fetchNoteContent(id: id).plainText == "原文")
    }

    @Test("Cancelling marked text honors a deferred Notes lock without saving a phantom edit",
          .deckDisplay, arguments: ["clear", "empty", "selection", "earlier", "unmark", "delete", "unlock", "remote"],
          [false, true])
    func lockAtCompositionEnd(_ mode: String, sameSecond: Bool) async throws {
        let (settings, cleanup) = try makeTestSettings()
        defer { cleanup() }
        let backend = MockNoteBackend()
        let env = AppEnvironment(appSettings: settings, backend: backend, metadataStore: InMemoryMetadataStore())
        let store = env.workspaceStore
        let id = NoteID("mock://note/1")
        await backend.simulateExternalEdit(id: id, htmlBody: "<div>AB</div>", plainText: "AB")
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let original = try #require(store.note(for: id)?.modifiedAt)
        var composing = false
        let host = NSHostingView(rootView: NoteEditorView(noteID: id, onCompositionStateChanged: { composing = $0 })
            .withAppEnvironment(env))
        host.sizingOptions = []
        let window = editorTestWindow(width: 368, height: 280, hosting: host)
        defer { window.close() }
        try await wait { mountedEditor(in: host)?.string == "AB" }
        let view = try #require(mountedEditor(in: host))
        try #require(window.makeFirstResponder(view))
        if mode == "earlier" { view.insertText("X", replacementRange: NSRange(location: 0, length: 0)) }
        let selection = NSRange(location: 1, length: mode == "selection" ? 1 : 0)
        view.setSelectedRange(selection)
        view.setMarkedText("pin", selectedRange: NSRange(location: 3, length: 0), replacementRange: selection)
        await backend.simulateLock(id, locked: true, modifiedAt: original.addingTimeInterval(sameSecond ? 0 : 4))
        try #require(await store.refreshActiveWorkspace())
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        try #require(store.note(for: id)?.isLocked == true && view.hasMarkedText() && composing)
        let unlocked = mode == "unlock" || mode == "remote"
        let remote = mode == "remote" ? "Updated" : "AB"
        if unlocked {
            let date = original.addingTimeInterval(sameSecond ? 0 : 5)
            if mode == "remote" {
                await backend.simulateExternalEdit(id: id, htmlBody: "<div>Updated</div>", plainText: remote, modifiedAt: date)
            }
            await backend.simulateLock(id, locked: false, modifiedAt: date)
            try #require(await store.refreshActiveWorkspace())
            host.layoutSubtreeIfNeeded()
            try #require(view.hasMarkedText() && view.string == "ApinB")
        }
        let expected: String?
        switch mode {
        case "clear", "unlock", "remote":
            view.setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: view.markedRange())
            expected = nil
        case "unmark":
            view.unmarkText()
            expected = "ApinB"
        case "delete":
            view.insertText("", replacementRange: NSRange(location: 0, length: 4))
            expected = "B"
        default:
            view.insertText("", replacementRange: NSRange(location: NSNotFound, length: 0))
            expected = mode == "earlier" ? "XAB" : mode == "selection" ? "A" : nil
        }
        #expect(!composing && !view.hasMarkedText())
        if expected == nil { #expect(!store.hasPendingSave(for: id)) }
        await store.flushAllSaves()
        #expect(store.conflictedDrafts[id]?.localPlainText == expected)
        if unlocked {
            try await wait {
                store.note(for: id)?.isLocked == false && mountedEditor(in: host)?.string == remote
            }
            #expect(mountedEditor(in: host)?.isEditable == true)
            #expect(await backend.recordedUpdateAttempts() == 0)
            return
        }
        if expected == nil {
            try await wait { mountedEditor(in: host) == nil }
            #expect(!view.isEditable && view.string != "AB")
            #expect(await backend.recordedUpdateAttempts() == 0)
        }
        await backend.simulateLock(id, locked: false)
        #expect(try await backend.fetchNoteContent(id: id).plainText == "AB")
        if expected == nil {
            try #require(await store.refreshActiveWorkspace())
            try await wait { mountedEditor(in: host)?.string == "AB" }
            #expect(mountedEditor(in: host)?.isEditable == true)
        }
    }

    @Test("A visible locked page shares the idle rotation and notices a same-date unlock", .deckDisplay)
    func pollLockedPage() async throws {
        let (settings, cleanup) = try makeTestSettings()
        defer { cleanup() }
        let reads = Mutex(0)
        let backend = MockNoteBackend(beforeRead: { reads.withLock { $0 += 1 } })
        let env = AppEnvironment(appSettings: settings, backend: backend, metadataStore: InMemoryMetadataStore())
        let store = env.workspaceStore
        let id = NoteID("mock://note/1")
        await backend.simulateExternalEdit(id: id, htmlBody: "<div>AB</div>", plainText: "AB")
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let date = try #require(store.note(for: id)?.modifiedAt)
        let host = NSHostingView(rootView: NoteEditorView(noteID: id).withAppEnvironment(env))
        host.sizingOptions = []
        let window = editorTestWindow(width: 368, height: 280, hosting: host)
        defer { window.close() }
        try await wait { mountedEditor(in: host)?.string == "AB" }
        await backend.simulateLock(id, locked: true, modifiedAt: date)
        try #require(await store.refreshActiveWorkspace())
        try await wait { mountedEditor(in: host) == nil }
        let start = reads.withLock { $0 }
        let summaries = await backend.recordedSummaryFetchCount()
        for _ in 0..<3 { await store.checkWorkspaceChangesIfNeeded() }
        #expect(reads.withLock { $0 } == start + 1)
        #expect(mountedEditor(in: host) == nil)
        await backend.simulateLock(id, locked: false, modifiedAt: date)
        for _ in 0..<3 { await store.checkWorkspaceChangesIfNeeded() }
        try await wait { mountedEditor(in: host)?.string == "AB" }
        #expect(reads.withLock { $0 } == start + 2)
        #expect(await backend.recordedSummaryFetchCount() == summaries)
        #expect(await backend.recordedUpdateAttempts() == 0)
    }

    @Test("Conflict resolution and editor replacement are atomic for both typing and composition",
          .deckDisplay, arguments: [false, true])
    func editingAtResolution(_ composing: Bool) async throws {
        let (settings, cleanup) = try makeTestSettings()
        defer { cleanup() }
        let backend = MockNoteBackend()
        let environment = AppEnvironment(appSettings: settings, backend: backend, metadataStore: InMemoryMetadataStore())
        let store = environment.workspaceStore
        let id = NoteID("mock://note/1")
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        _ = try await store.loadNoteContent(id: id)
        await backend.simulateExternalEdit(id: id, htmlBody: "<div>Remote</div>", plainText: "Remote")
        store.scheduleSave(noteID: id, htmlBody: "<div>Draft</div>", optimisticPlainText: "Draft")
        await store.flushAllSaves()
        try #require(store.conflictedDrafts[id] != nil)

        let deck = DeckStateMachine(expandedIdleDelay: .milliseconds(50))
        deck.pointerEnteredDeck()
        deck.openNote(id)
        let host = NSHostingView(rootView: NoteEditorView(noteID: id, onCompositionStateChanged: deck.setComposingText)
            .withAppEnvironment(environment))
        host.sizingOptions = []
        let window = editorTestWindow(width: 368, height: 280, hosting: host)
        defer { window.close() }
        try await wait { mountedEditor(in: host)?.string == "Draft" }
        let view = try #require(mountedEditor(in: host))
        try #require(window.makeFirstResponder(view))
        let remote = try await store.reviewRemoteVersion(for: id)
        _ = try await store.resolveUsingRemote(remote)
        // The next key can arrive before SwiftUI observes the cleared conflict.
        #expect(view.string == "Remote")
        let caret = NSRange(location: 1, length: 0)
        if composing {
            view.setMarkedText("pin", selectedRange: caret, replacementRange: caret)
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            try #require(deck.isComposingText && view.hasMarkedText())
            #expect(view.committedSnapshot()?.string == "Remote")
            view.insertText("拼", replacementRange: view.markedRange())
        } else {
            view.insertText("X", replacementRange: caret)
        }
        await store.flushAllSaves()
        let expected = composing ? "R拼emote" : "RXemote"
        #expect(view.string == expected)
        #expect(try await backend.fetchNoteContent(id: id).plainText == expected)
        #expect(store.conflictedDrafts[id] == nil)
        #expect(!deck.isComposingText && !view.hasMarkedText())
        deck.pointerExitedDeck()
        try await wait { deck.phase != .expanded(id) }
    }

    @Test("Find preserves the selected result when the field submits an unchanged query", .deckDisplay)
    func repeatedQuery() async throws {
        let (settings, cleanup) = try makeTestSettings()
        defer { cleanup() }
        let backend = MockNoteBackend()
        let environment = AppEnvironment(appSettings: settings, backend: backend, metadataStore: InMemoryMetadataStore())
        let store = environment.workspaceStore
        let id = NoteID("mock://note/1")
        let source = "HIT first HIT second HIT"
        await backend.simulateExternalEdit(id: id, htmlBody: "<div>\(source)</div>", plainText: source)
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let host = NSHostingView(rootView: NoteEditorView(noteID: id).withAppEnvironment(environment))
        host.sizingOptions = []
        let window = editorTestWindow(width: 368, height: 280, hosting: host)
        defer { window.close() }
        try await wait { mountedEditor(in: host)?.string == source }
        let view = try #require(mountedEditor(in: host))
        let coordinator = try #require(view.delegate as? RichNoteTextViewCoordinator)
        try #require(window.makeFirstResponder(view))
        view.onRequestFind?()
        try await wait { firstTestView(NSTextField.self, in: host) != nil }
        let field = try #require(firstTestView(NSTextField.self, in: host))
        try #require(window.makeFirstResponder(field))
        let input = try #require(field.currentEditor() as? NSTextView)
        input.insertText("HIT", replacementRange: NSRange(location: 0, length: 0))
        try await wait { coordinator.lastReportedMatches.count == 3 }
        input.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await wait { coordinator.lastFindNavigationToken >= 1 }
        #expect(coordinator.lastAppliedActiveMatchIndex == 1)
        input.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await wait { coordinator.lastFindNavigationToken >= 2 }
        #expect(coordinator.lastAppliedActiveMatchIndex == 2)
        try #require(window.makeFirstResponder(view))
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        #expect(coordinator.lastAppliedActiveMatchIndex == 2)
        try #require(window.makeFirstResponder(field))
        let resumed = try #require(field.currentEditor() as? NSTextView)
        resumed.insertText("first", replacementRange: NSRange(location: 0, length: 3))
        try await wait { coordinator.lastAppliedFindQuery == "first" }
        #expect(coordinator.lastAppliedActiveMatchIndex == 0)
    }

    @Test("Editing away the active final match never scrolls away from the caret", .deckDisplay)
    func findDuringInput() async throws {
        let (settings, cleanup) = try makeTestSettings()
        defer { cleanup() }
        let tokens = PaperTheme().surfaceTokens(for: .yellow, isDarkAppearance: false)
        let original = "HIT\n" + String(repeating: "正文\n", count: 100) + "HIT"
        let document = NSAttributedString(string: original, attributes: NoteTypography(tokens: tokens, baseFontSize: 14).attributes())
        var activeIndex = 1
        var navigation = 0
        func page() -> some View {
            RichNoteTextView(
                noteID: NoteID("find"), promotedFromNoteID: nil, attributedText: document, documentVersion: 1,
                isEditable: true, tokens: tokens, baseFontSize: 14, findQuery: "HIT",
                activeFindMatchIndex: activeIndex, findNavigationToken: navigation, focusRestoreToken: 0, onTextEdited: {},
                onWillReplaceDocument: nil, onRegisterEditor: { _ in },
                onMatchesUpdated: { if activeIndex >= $0 { activeIndex = 0 } },
                onRequestFind: {}, onAdjustFontSize: { _ in }, onCompositionStateChanged: { _ in }
            ).environment(settings)
        }
        let host = NSHostingView(rootView: page())
        host.sizingOptions = []
        let window = editorTestWindow(width: 368, height: 280, hosting: host)
        defer { window.close() }
        try await wait { mountedEditor(in: host) != nil }
        let view = try #require(mountedEditor(in: host))
        try #require(window.makeFirstResponder(view))
        let clip = try #require(view.enclosingScrollView?.contentView)
        let end = NSRange(location: original.utf16.count, length: 0)
        view.setSelectedRange(end)
        view.scrollRangeToVisible(end)
        try await wait { clip.bounds.minY > 500 }
        let offset = clip.bounds.minY
        view.deleteBackward(nil)
        try #require(activeIndex == 0)
        host.rootView = page()
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        #expect(view.selectedRange().location == end.location - 1)
        #expect(clip.bounds.minY > offset - 50)
        navigation += 1
        host.rootView = page()
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        #expect(clip.bounds.minY < 50)
    }

    private func wait(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !predicate() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(predicate())
    }
}
