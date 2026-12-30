import AppKit
import Testing
@testable import StickyNote

@Suite("Long editor paragraphs")
@MainActor
struct LongParagraphTests {
    private func editor() -> RichNoteNSTextView {
        let view = RichNoteNSTextView(editorFrame: NSRect(x: 0, y: 0, width: 310, height: 220))
        view.isRichText = true
        view.isVerticallyResizable = true
        view.textContainer?.widthTracksTextView = true
        return view
    }

    @Test("A visual wrap is neither a paragraph nor a word boundary")
    func navigation() throws {
        let view = editor()
        let word = String(repeating: "a", count: 21_000)
        view.string = "前\n" + word + "\n后"
        let middle = NSRange(location: 7_234, length: 0)
        for action in ["moveToBeginningOfParagraph:", "moveWordLeft:"] {
            view.setSelectedRange(middle)
            view.doCommand(by: NSSelectorFromString(action))
            #expect(view.selectedRange().location == 2)
        }
        for action in ["moveToEndOfParagraph:", "moveWordRight:"] {
            view.setSelectedRange(middle)
            view.doCommand(by: NSSelectorFromString(action))
            #expect(view.selectedRange().location == 21_002)
        }
        view.setSelectedRange(middle)
        view.moveParagraphBackwardAndModifySelection(nil)
        #expect(view.selectedRange() == NSRange(location: 2, length: 7_232))
        #expect(view.maxSize.height > view.bounds.height)
    }

    @Test("Editing across virtual wraps keeps all glyphs, composed characters, and the actual paragraph")
    func sections() throws {
        let view = editor()
        let storage = try #require(view.textStorage)
        let layout = try #require(view.textLayoutManager)
        let content = try #require(layout.textContentManager)
        let text = String(repeating: "甲", count: 4_095) + "👩🏽‍💻" + String(repeating: "漢e\u{301}🙂。", count: 3_000)
        let attrs = view.typography.attributes(for: .quote)
        storage.setAttributedString(NSAttributedString(string: text, attributes: attrs))
        let saved = NSAttributedString(attributedString: storage)
        func verify() {
            layout.ensureLayout(for: layout.documentRange)
            var offset = 0
            var count = 0
            let source = storage.string as NSString
            layout.enumerateTextLayoutFragments(from: nil, options: [.ensuresLayout]) { fragment in
                let range = fragment.rangeInElement
                let start = content.offset(from: content.documentRange.location, to: range.location)
                let end = content.offset(from: content.documentRange.location, to: range.endLocation)
                #expect(start == offset)
                guard start >= 0, start < end, end <= source.length,
                      let paragraph = fragment.textElement as? NSTextParagraph else {
                    Issue.record("Unexpected gap or missing layout element")
                    return false
                }
                #expect(source.rangeOfComposedCharacterSequence(at: start).location == start)
                let slice = source.substring(with: NSRange(location: start, length: end - start))
                #expect(paragraph.attributedString.string.utf8.elementsEqual(slice.utf8))
                let style = paragraph.attributedString.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
                if start > 0 { #expect(style?.paragraphSpacingBefore == 0) }
                if end < source.length { #expect(style?.paragraphSpacing == 0) }
                offset = end
                count += 1
                return true
            }
            #expect(count > 1)
            #expect(offset == storage.length)
        }
        verify()
        #expect(storage.isEqual(to: saved))
        let replacement = (text as NSString).range(of: "👩🏽‍💻")
        view.setSelectedRange(replacement)
        view.setMarkedText("han", selectedRange: NSRange(location: 3, length: 0), replacementRange: replacement)
        #expect(view.committedSnapshot()?.string == text)
        view.insertText("汉", replacementRange: view.markedRange())
        #expect(view.string == text.replacingOccurrences(of: "👩🏽‍💻", with: "汉"))
        verify()
        view.string = "短文"
        #expect(view.string == "短文")
        #expect(view.textLayoutManager === layout)
    }

    @Test("Changing notes resets the viewport, while refreshing the same note preserves it")
    func switchViewport() throws {
        let view = editor()
        let scroll = NSScrollView(frame: view.frame)
        let panel = NSPanel(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        panel.contentView = scroll
        view.isVerticallyResizable = false
        view.setFrameSize(NSSize(width: view.frame.width, height: 36_000))
        scroll.documentView = view
        let coordinator = RichNoteTextViewCoordinator()
        coordinator.textView = view
        let first = NoteID("long-a")
        let second = NoteID("long-b")
        let a = NSAttributedString(string: String(repeating: "第一篇正文\n", count: 1_000))
        let b = NSAttributedString(string: String(repeating: "另一篇正文\n", count: 1_200))
        coordinator.installDocument(a, in: view, for: first, version: 1)
        view.setSelectedRange(NSRange(location: 3_000, length: 0))
        view.scrollRangeToVisible(view.selectedRange())
        let y = scroll.contentView.bounds.minY
        try #require(y > 0)

        coordinator.installDocument(a, in: view, for: first, version: 2)
        #expect(view.selectedRange().location == 3_000)
        #expect(abs(scroll.contentView.bounds.minY - y) < 1)
        coordinator.installDocument(b, in: view, for: second, version: 1)
        #expect(view.selectedRange().location == 0)
        #expect(abs(scroll.contentView.bounds.minY) < 1)
        #expect(view.string == b.string)
    }
}
