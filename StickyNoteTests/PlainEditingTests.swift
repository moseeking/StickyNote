import AppKit
import Testing
@testable import StickyNote

@MainActor
@Suite("Literal text editing")
struct PlainEditingTests {
    private let id = NoteID("mock://plain-text")

    private func editor(_ coordinator: RichNoteTextViewCoordinator, html: String = "") -> RichNoteNSTextView {
        let view = RichNoteNSTextView(editorFrame: NSRect(x: 0, y: 0, width: 340, height: 180))
        view.isRichText = true
        view.isEditable = true
        view.isAutomaticDashSubstitutionEnabled = false
        coordinator.textView = view
        view.delegate = coordinator
        view.textStorage?.delegate = coordinator
        let content = NoteContent(id: id, title: "", htmlBody: html, plainText: "",
                                  attachmentCount: 0, isLocked: false, modifiedAt: .now)
        let text = AppleNotesHTMLCodec().decodeToAttributedString(
            content: content, tokens: view.typography.tokens, baseFontSize: Double(view.typography.baseFontSize)
        )
        coordinator.installDocument(text, in: view, for: id, version: 1)
        return view
    }

    @Test("Typing bracket and quote prefixes never consumes the prefix or continues it on Return",
          arguments: ["[] ", "[ ] ", "[x] ", "> ", ">> ", "☐ ", "☑ ", "• "])
    func typePrefix(_ prefix: String) throws {
        let coordinator = RichNoteTextViewCoordinator()
        let view = editor(coordinator)
        for character in prefix {
            view.insertText(String(character), replacementRange: view.selectedRange())
        }
        #expect(view.string == prefix)
        #expect(FormattingCommands.paragraphFormat(in: view) == .plain)
        view.insertNewline(nil)
        #expect(view.string == prefix + "\n")
        view.insertText(prefix + "正文", replacementRange: view.selectedRange())
        let storage = try #require(view.textStorage)
        try #require(view.string == prefix + "\n" + prefix + "正文")
        #expect(storage.attribute(.strikethroughStyle, at: storage.length - 1, effectiveRange: nil) == nil)
        #expect(!view.isQuote(at: storage.length - 1))
        view.insertNewline(nil)
        #expect(view.string == prefix + "\n" + prefix + "正文\n")
    }

    @Test("Imported handwritten markers stay editable as text and survive an explicit list round trip",
          arguments: ["• 计划", "☐ 计划", "☑ 计划", "- [ ] 计划", "- [x] 计划", "[] 计划"])
    func existingText(_ line: String) throws {
        let coordinator = RichNoteTextViewCoordinator()
        let html = "<div>\(line)</div>"
        let view = editor(coordinator, html: html)
        let storage = try #require(view.textStorage)
        try #require(view.string == line)
        view.setSelectedRange(NSRange(location: storage.length, length: 0))
        #expect(FormattingCommands.paragraphFormat(in: view) == .plain)
        #expect(storage.attribute(.strikethroughStyle, at: storage.length - 1, effectiveRange: nil) == nil)
        coordinator.perform(.chooseList(.dash), for: id)
        #expect(view.string == "– " + line)
        coordinator.perform(.toggleList(.dash), for: id)
        #expect(AppleNotesHTMLCodec().encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "") == html)
        view.insertNewline(nil)
        #expect(view.string == line + "\n")
    }

    @Test("Both keyboard shortcuts create structural dashes, continue and exit cleanly",
          arguments: ["-", "*"])
    func dashShortcuts(_ key: String) throws {
        #expect(NoteListChoice.allCases == [.dash, .number])
        let coordinator = RichNoteTextViewCoordinator()
        let view = editor(coordinator)
        let storage = try #require(view.textStorage)
        for part in [key, " ", "甲"] { view.insertText(part, replacementRange: view.selectedRange()) }
        #expect(FormattingCommands.paragraphFormat(in: view) == .list(.dash))
        view.insertNewline(nil)
        view.insertText("乙", replacementRange: view.selectedRange())
        #expect(view.string == "– 甲\n– 乙")
        let html = AppleNotesHTMLCodec().encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "")
        #expect(html == #"<ul class="Apple-dash-list"><li>甲</li><li>乙</li></ul>"#)
        view.insertNewline(nil)
        view.insertNewline(nil)
        #expect(view.string == "– 甲\n– 乙\n")
        #expect(FormattingCommands.paragraphFormat(in: view) == .plain)
    }

    @Test("Existing bullets keep their original structure while new items use dashes")
    func importedBullets() throws {
        let coordinator = RichNoteTextViewCoordinator()
        let original = "<ul><li>甲</li><li>乙</li></ul>"
        let view = editor(coordinator, html: original)
        let storage = try #require(view.textStorage)
        func encode() -> String {
            AppleNotesHTMLCodec().encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "")
        }
        view.setSelectedRange(NSRange(location: storage.length, length: 0))
        #expect(FormattingCommands.paragraphFormat(in: view) == .list(.bullet))
        #expect(encode() == original)
        view.insertText("！", replacementRange: view.selectedRange())
        view.insertNewline(nil)
        view.insertText("丙", replacementRange: view.selectedRange())
        #expect(view.string == "• 甲\n• 乙！\n– 丙")
        #expect(encode() == original.replacing("乙", with: "乙！") + #"<ul class="Apple-dash-list"><li>丙</li></ul>"#)
        view.selectAll(nil)
        coordinator.perform(.chooseList(.number), for: id)
        #expect(encode() == "<ol><li>甲</li><li>乙！</li><li>丙</li></ol>")
        coordinator.perform(.chooseList(.dash), for: id)
        #expect(encode() == #"<ul class="Apple-dash-list"><li>甲</li><li>乙！</li><li>丙</li></ul>"#)
    }

    @Test("Clicking a handwritten box positions the caret without changing the text", arguments: ["☐", "☑"])
    func clickBox(_ symbol: String) throws {
        let app = NSApplication.shared
        let coordinator = RichNoteTextViewCoordinator()
        let line = symbol + " 原文"
        let view = editor(coordinator, html: "<div>\(line)</div>")
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = view
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderFrontRegardless()
        view.setSelectedRange(NSRange(location: line.utf16.count, length: 0))
        let rect = view.firstRect(forCharacterRange: NSRange(location: 0, length: 1), actualRange: nil)
        let point = window.convertPoint(fromScreen: NSPoint(x: rect.minX + rect.width / 4, y: rect.midY))
        try #require(view.characterIndexAtPoint(view.convert(point, from: nil)) == 0)
        var edits = 0
        coordinator.onTextEdited = { edits += 1 }
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
        }
        let down = try event(.leftMouseDown)
        app.postEvent(try event(.leftMouseUp), atStart: true)
        view.mouseDown(with: down)
        #expect(view.selectedRange().location <= 1)
        #expect(view.string == line)
        #expect(edits == 0)
    }

    @Test("A generic block style command cannot introduce a quote into an editable note")
    func rejectQuoteCommand() throws {
        let coordinator = RichNoteTextViewCoordinator()
        let view = editor(coordinator, html: "<div>正文</div>")
        let storage = try #require(view.textStorage)
        coordinator.perform(.setBlockStyle(.quote), for: id)
        #expect(AppleNotesHTMLCodec().encodeToAppleNotesHTML(attributedString: storage, fallbackTitle: "") == "<div>正文</div>")
        coordinator.perform(.setBlockStyle(.heading), for: id)
        #expect(FormattingCommands.selectableBlockStyle(in: view) == .heading)
    }

    @Test("Imported quotations remain readable, searchable and copyable without a quote command")
    func quotePreview() throws {
        let coordinator = RichNoteTextViewCoordinator()
        let view = editor(coordinator, html: "<blockquote><div>引文</div></blockquote><div>正文</div>")
        view.isEditable = false
        view.isSelectable = true
        try #require(view.string == "引文\n正文")
        #expect(view.isQuote(at: 0))
        #expect(!view.isQuote(at: 3))
        coordinator.updateFindHighlights(query: "引文", activeMatchIndex: 0, scrollToActiveMatch: false)
        let match = NSRange(location: 0, length: 2)
        #expect(coordinator.lastReportedMatches == [match])
        view.setSelectedRange(match)
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        clipboard.clearContents()
        let type = try #require(view.writablePasteboardTypes.first { view.readablePasteboardTypes.contains($0) })
        try #require(view.writeSelection(to: clipboard, types: [type]))
        #expect(clipboard.string(forType: .string) == "引文")
    }
}
