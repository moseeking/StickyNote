import AppKit
import Testing
@testable import StickyNote

@Suite("Apple Notes inline markup")
@MainActor
struct InlineMarkupTests {
    private let codec = AppleNotesHTMLCodec()

    private func decode(_ html: String) -> NSAttributedString {
        let content = NoteContent(id: NoteID("mock://markup"), title: "", htmlBody: html,
                                  plainText: AppleNotesHTMLCodec.historyText(in: html).text,
                                  attachmentCount: 0, isLocked: false, modifiedAt: .now)
        return codec.decodeToAttributedString(content: content,
                                             tokens: PaperTheme().surfaceTokens(for: .mint, isDarkAppearance: false),
                                             baseFontSize: 15)
    }

    @Test("Semantic emphasis survives Notes inline CSS and ends at the right tag")
    func emphasis() {
        for (source, expected) in [
            (#"<div><span style="font-weight:bold;font-style:italic">ABC</span></div>"#, "<div><b><i>ABC</i></b></div>"),
            ("<div STYLE='font-weight: 700'><div>甲</div>乙</div><div>丙</div>", "<div><b>甲</b></div><div><b>乙</b></div><div>丙</div>"),
            ("<div><b>X<span style='font-weight: normal; FONT-STYLE: ITALIC !important'>Y</span>Z</b></div>", "<div><b>X</b><i>Y</i><b>Z</b></div>"),
            ("<div><span style='font-style:oblique'><span>甲</span><b>乙</b></span>丙</div>", "<div><i>甲</i><b><i>乙</i></b>丙</div>"),
            ("<ul style='font-weight:600'><li>A</li><li>B</li></ul>", "<ul><li><b>A</b></li><li><b>B</b></li></ul>"),
            ("<div><span style='font-weight:700!important; font-weight:400; text-decoration:line-through underline'>A</span></div>",
             "<div><b><u><s>A</s></u></b></div>"),
            ("<div><span title='font-weight:bold' style='color:red; font-family: serif'>plain</span></div>", "<div>plain</div>")
        ] {
            // The preview still shows the supported subset, but saving a
            // custom face, color or weight would silently flatten it.
            let safety: NoteProtectionStatus
            if source.contains("color:red") { safety = .readOnly(.textColor) }
            else if source.contains("600") || source.contains("oblique") { safety = .readOnly(.unsupportedFormatting) }
            else { safety = .editable }
            #expect(ContentSafetyInspector().inspectHTML(source) == safety)
            let document = decode(source)
            #expect(codec.encodeToAppleNotesHTML(attributedString: document, fallbackTitle: "") == expected)
        }
    }

    @Test("Decoration overrides replace local lines while preserving ancestor lines")
    func decorations() {
        for (source, expected) in [
            ("<span style='text-decoration:line-through;text-decoration:none'>AA</span>", "AA"),
            ("<span style='text-decoration-line:underline;text-decoration:none'>AA</span>", "AA"),
            ("<s style='TEXT-DECORATION-LINE: none'>A</s><u style='text-decoration:none'>B</u>", "AB"),
            ("<s style='text-decoration:underline dotted red'>A</s>", "<u>A</u>"),
            ("<u style='text-decoration:line-through'>A</u>", "<s>A</s>"),
            ("<s><u style='text-decoration:none'>A</u></s><u>B</u>", "<s>A</s><u>B</u>"),
            ("<span style='text-decoration:line-through'><span style='text-decoration:none'>A</span></span>", "<s>A</s>"),
            ("<span style='text-decoration:UNDERLINE !important;text-decoration-line:none'>A</span>", "<u>A</u>"),
            ("<span style='text-decoration-line:none ! IMPORTANT;text-decoration:underline'>A</span>", "A"),
            ("<span style='text-decoration:none!important;text-decoration-line:line-through!important'>A</span>", "<s>A</s>")
        ] {
            let document = decode("<div>\(source)</div>")
            #expect(codec.encodeToAppleNotesHTML(attributedString: document, fallbackTitle: "") == "<div>\(expected)</div>", "\(source)")
        }
    }

    @Test("Indices and exponents remain visually distinct and the original HTML is recoverable")
    func scriptPositions() {
        for source in [
            "<div>A<sup>2</sup>+B<sub>3</sub></div>",
            "<div>A<SUP lang='en'>2</SUP>+B<SUB>3</SUB></div>",
            "<div>A<span style='vertical&#45;align:super'>2</span>+B<span style='vertical-align:sub!important'>3</span></div>",
            "<div>A<span style='vertical-align:super'>2</span>+B<span style='VERTICAL-ALIGN: sub'>3</span></div>"
        ] {
            let status = ContentSafetyInspector().inspectHTML(source)
            #expect(status == .readOnly(.superscriptOrSubscript))
            #expect(status.canArchiveBody)
            let document = decode(source)
            #expect(document.string == "A2+B3")
            #expect(document.attribute(.superscript, at: 1, effectiveRange: nil) as? Int == 1)
            #expect(document.attribute(.superscript, at: 2, effectiveRange: nil) == nil)
            #expect(document.attribute(.superscript, at: 4, effectiveRange: nil) as? Int == -1)
            #expect(codec.encodeToAppleNotesHTML(attributedString: document, fallbackTitle: "") == "<div>A<sup>2</sup>+B<sub>3</sub></div>")
        }
        for source in [
            "<div>&lt;sup&gt;</div>", "<!-- <SUP>2</SUP> --><div>A</div>",
            "<div title='vertical-align:super' style='vertical-align:baseline'>ok</div>",
            "<div><a href='https://example.org/?x=vertical-align:super'>link</a></div>"
        ] {
            let expected: NoteProtectionStatus = source.contains("vertical-align:baseline")
                ? .readOnly(.unsupportedFormatting) : .editable
            #expect(ContentSafetyInspector().inspectHTML(source) == expected)
        }
    }

    @Test("Replacing a page with exponents preserves the original HTML in history and blocks agent writes")
    func scriptHistory() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let backend = MockNoteBackend()
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore(), history: history)
        let id = NoteID("mock://note/1")
        let html = "<div>A<sup>2</sup>+B<sub>3</sub></div>"
        await backend.simulateExternalEdit(id: id, htmlBody: html, plainText: "A2+B3")
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let folder = try #require(store.activeFolderID)
        let page = try await store.loadNoteContent(id: id)
        await #expect(throws: NoteBackendError.noteProtected(id)) {
            try await store.writeForAgent(page, in: folder, html: "<div>X</div>", text: "X")
        }
        #expect(await backend.recordedUpdateAttempts() == 0)
        await backend.simulateExternalEdit(id: id, htmlBody: "<div>Y</div>", plainText: "Y")
        _ = try await store.loadNoteContent(id: id, forceReload: true)
        await history.flush()
        let saved = try #require(try await history.archive.entries(for: id).first)
        #expect(saved.kind == .external)
        #expect(try await history.archive.body(for: saved.id).restoreHTML == html)
        #expect(!ContentSafetyInspector().inspectHTML(html + "<img>").canArchiveBody)
    }
}
