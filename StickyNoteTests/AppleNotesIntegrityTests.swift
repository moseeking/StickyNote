import Foundation
import Testing
@testable import StickyNote

/// Execute the shipping handlers, their JSON framing and Apple Event error mapping.
/// The Notes application object is replaced before the worker starts.
@Suite("Apple Notes data integrity")
struct AppleNotesIntegrityTests {
    private func script(_ notes: String, handlers: String = "") throws -> String {
        let result = AppleNotesScripts.persistentNotesWorker
            .replacing("const notesApp = Application('com.apple.Notes');", with: notes)
            .replacing("const _handlers = {", with: "const _handlers = { " + handlers)
        try #require(!result.contains("Application("))
        return result
    }

    @Test("Italic runs can include a list placeholder without adding a line to the read or receipt")
    @MainActor func styledLineEndings() async throws {
        let worker = try script("const notesApp = {};", handlers: #"""
        line: ([sent, html, text]) => {
          const note = {id:()=>'n', name:()=>'', passwordProtected:()=>false, attachments:[],
            body:()=>html, plaintext:()=>text, modificationDate:()=>new Date(1000)};
          let read = false, save = false;
          try { read = readNoteContent(note, {noteID:'n'}).htmlBody === html; } catch (_) {}
          try { save = confirmSavedBody(note, sent).plainText === text; } catch (_) {}
          return [read, save, baselineMatches(note, {noteID:'n', expectedHTMLBody:html})];
        },
        """#)
        let runner = JXAScriptRunner()
        let codec = AppleNotesHTMLCodec()
        let tokens = PaperTheme().surfaceTokens(for: .yellow, isDarkAppearance: false)
        for (open, end, label) in [("<ol>", "</ol>", "1. "), ("<ul>", "</ul>", "• "),
                                   ("<ul class='Apple-dash-list'>", "</ul>", "– ")] {
            let sent = open + "<li><i>甲<br>乙</i></li>" + end
            for (separator, tail, suffix) in [("\n", "\n", "\n"), ("\r\n", "\r\n", "\r\n"),
                                               ("\n", "", "\n"), ("\n", "\n", ""), ("\n", "", "")] {
                let html = open + separator + "<li><i>甲<br>乙<br></i></li>" + separator + end + tail
                let text = "甲\u{2028}乙" + suffix
                let content = NoteContent(id: NoteID("n"), title: "", htmlBody: html, plainText: text,
                                          attachmentCount: 0, isLocked: false, modifiedAt: .now)
                let editor = codec.decodeToAttributedString(content: content, tokens: tokens, baseFontSize: 15)
                #expect(editor.string == label + "甲\u{2028}乙")
                #expect(AppleNotesHTMLCodec.referenceBaseline(html, text)?.sameUTF8(as: text) == true)
                let result: [Bool] = try await runner.runWorkerJSON(workerScript: worker, operation: "line",
                                                                   payload: [sent, html, text])
                #expect(result == [true, true, false])
                for wrong in [text + "字", "\n" + text, text + "\n\n"] {
                    let negative: [Bool] = try await runner.runWorkerJSON(workerScript: worker, operation: "line",
                                                                         payload: [sent, html, wrong])
                    #expect(negative == [false, false, false])
                }
            }
        }
        // A final real blank is present whether Notes supplies an extra
        // plaintext terminator or not. Other row differences must still fail.
        for ordered in [false, true] {
            let text = "甲\u{2028}乙"
            let run = "<i>甲<br>乙<br></i>"
            let source = ordered ? "<ol>\n<li>\(run)</li>\n</ol>\n" : "<div>\(run)</div>\n"
            let sent = ordered ? "<ol><li><i>甲<br>乙</i></li></ol>" : "<div><i>\(text)</i></div>"
            let blank = "<div><br></div>"
            let html = source + blank + "\n"
            for suffix in ["\n", "\n\n", "\r\n"] {
                let raw = text + suffix
                let content = NoteContent(id: NoteID("n"), title: "", htmlBody: html, plainText: raw,
                                          attachmentCount: 0, isLocked: false, modifiedAt: .now)
                let editor = codec.decodeToAttributedString(content: content, tokens: tokens, baseFontSize: 15)
                #expect(editor.string == (ordered ? "1. " : "") + text + "\n")
                #expect(AppleNotesHTMLCodec.referenceBaseline(html, raw)?.sameUTF8(as: raw) == true)
                let valid: [Bool] = try await runner.runWorkerJSON(workerScript: worker, operation: "line",
                                                                  payload: [sent + blank, html, raw])
                #expect(valid == [true, true, false])
                let missing: [Bool] = try await runner.runWorkerJSON(workerScript: worker, operation: "line",
                                                                    payload: [sent, html, raw])
                #expect(missing == [true, false, false])
            }
            for styled in ["<i><br></i>", "<b><i><br></i></b>", "<span><u><br></u></span>"] {
                let wrapped = source + "<div>\(styled)</div>\n"
                let raw = text + "\n"
                let content = NoteContent(id: NoteID("n"), title: "", htmlBody: wrapped, plainText: raw,
                                          attachmentCount: 0, isLocked: false, modifiedAt: .now)
                let editor = codec.decodeToAttributedString(content: content, tokens: tokens, baseFontSize: 15)
                #expect(editor.string == (ordered ? "1. " : "") + raw)
                let result: [Bool] = try await runner.runWorkerJSON(workerScript: worker, operation: "line",
                                                                   payload: [sent + blank, wrapped, raw])
                #expect(result == [true, true, false])
            }
            for nonempty in ["<i>字<br></i>", "<b><i> <br></i></b>", "<i><br><br></i>"] {
                let wrapped = source + "<div>\(nonempty)</div>\n"
                let invalid: [Bool] = try await runner.runWorkerJSON(workerScript: worker, operation: "line",
                                                                    payload: [sent + blank, wrapped, text + "\n"])
                #expect(invalid == [false, false, false])
            }
            for wrong in [text, text + "\n\n\n", text + "\n字", text + "字\n"] {
                let invalid: [Bool] = try await runner.runWorkerJSON(workerScript: worker, operation: "line",
                                                                    payload: [sent + blank, html, wrong])
                #expect(invalid == [false, false, false])
            }
        }
        let long = String(repeating: "中文 English 🪴", count: 1200)
        for kept in [true, false] {
            let sent = "<div><i>\(long)</i></div>"
            let returned = kept ? "<div><em>\(long)</em></div>" : "<div>\(long)</div>"
            let result: [Bool] = try await runner.runWorkerJSON(workerScript: worker, operation: "line",
                                                               payload: [sent, returned, long])
            #expect(result == [true, kept, true])
        }
        await runner.shutdownWorker()
    }

    @Test("A delayed Notes timestamp can settle during readback, never between writes")
    func delayedWriteDate() async throws {
        let worker = try script("const notesApp = {};", handlers: #"""
        edit: mode => {
          let html = '<div>标题</div>', text = '标题\n', date = 2000, writes = 0;
          let checks = 0, locked = false, folder = 'f';
          const note = {
            id: () => 'n', container: () => ({ id: () => folder }), passwordProtected: () => locked,
            attachments: [],
            modificationDate: () => {
              if (writes === 1 && ++checks === 2 && date !== 2000) {
                if (mode === 'body') html = '<div>他端</div>';
                if (mode === 'text') text = '他端\n';
                if (mode === 'lock') locked = true;
                if (mode === 'move') folder = 'other';
                if (mode === 'attachment') note.attachments.push({});
              } else if (writes === 1 && checks === 3 && mode === 'drift') date += 1000;
              return new Date(date);
            },
            plaintext: () => {
              if (writes === 1 && checks === 1 && !['same','immediate','later'].includes(mode)) {
                date = mode === 'rollback' ? 1000 : 3000;
              }
              return text;
            },
            get body() { return () => html; },
            set body(value) { ++writes; html = value; if (mode === 'immediate') date += 1000; }
          };
          function write(body, expected) {
            return writeVerifiedBody(note, {noteID:'n', folderID:'f', htmlBody:body,
              expectedHTMLBody:expected.htmlBody, expectedPlainText:expected.plainText,
              expectedModifiedAtMs:expected.modifiedAtMs});
          }
          let first;
          try {
            first = write(mode === 'repeat' ? html : '<div><h1>标题</h1></div>', {htmlBody:html, plainText:text, modifiedAtMs:date});
          } catch (_) { return ['unconfirmed', String(writes)]; }
          if (mode === 'later') date += 1000;
          try {
            write('<ul class="Apple-dash-list"><li>标题</li></ul>', first);
            return ['saved', String(writes)];
          } catch (e) { return [String(e).includes('ERR_CONFLICT') ? 'conflict' : 'error', String(writes)]; }
        },
        """#)
        let runner = JXAScriptRunner()
        for mode in ["same", "immediate", "delayed", "repeat", "later", "body", "text", "move", "lock", "attachment", "drift", "rollback"] {
            let result: [String] = try await runner.runWorkerJSON(workerScript: worker, operation: "edit",
                                                                  payload: mode, allowCrashRetry: false)
            let expected = switch mode {
            case "same", "immediate", "delayed", "repeat": ["saved", "2"]
            case "later": ["conflict", "1"]
            default: ["unconfirmed", "1"]
            }
            #expect(result == expected, "\(mode)")
        }
        await runner.shutdownWorker()
    }

    @Test("Quote boundaries follow the verified text, including blank and repeated paragraphs")
    func quoteReadback() async throws {
        let worker = try script("const notesApp = {};", handlers: #"""
        quoteChecks: pairs => pairs.map(([source, saved, plain]) => {
          const note = { body: () => saved, plaintext: () => plain, modificationDate: () => new Date(2000) };
          function check(allow) {
            try { return confirmSavedBody(note, source, allow).quoteFlattened ? 'local' : 'exact'; }
            catch (_) { return 'reject'; }
          }
          return [check(), check(true)];
        }),
        """#)
        let runner = JXAScriptRunner()
        // Each placement has identical text. The importer can freely split
        // adjacent blocks or regroup them under a single blockquote.
        let rows = ["重复", "", "重复", ""]
        func body(_ mask: Int, merge: Bool) -> String {
            let html = rows.enumerated().map { i, text in
                let line = "<div>" + (text.isEmpty ? "<br>" : text) + "</div>"
                return mask & (1 << i) == 0 ? line : "<blockquote>\(line)</blockquote>"
            }.joined()
            return merge ? html.replacing("</blockquote><blockquote>", with: "") : html
        }
        var pairs = [[String]](), wanted = [[String]]()
        let exact = ["exact", "exact"], flattened = ["reject", "local"], rejected = ["reject", "reject"]
        for original in 0..<16 {
            for actual in 0..<16 {
                pairs.append([body(original, merge: false), body(actual, merge: true), rows.joined(separator: "\n")])
                wanted.append(original == actual ? exact : actual == 0 ? flattened : rejected)
            }
        }
        let quote = "<blockquote>甲<br>乙</blockquote>"
        let plain = "<div>甲</div><div>乙</div>"
        let variants = [
            (quote, "<BLOCKQUOTE><p>甲</p><div>乙</div></BLOCKQUOTE>", "甲\n乙", exact),
            (quote, "<blockquote><span style='white-space:pre-wrap'>甲\n乙</span></blockquote>", "甲\n乙", exact),
            (quote, plain, "甲\n乙", flattened),
            (quote, plain, "甲\n错", rejected),
            (quote, "<blockquote>甲</blockquote><div>乙</div>", "甲\n乙", rejected),
            (quote, "<blockquote>甲<br>乙", "甲\n乙", rejected),
            ("<blockquote><div><br></div></blockquote>", "<div><br></div>", "", flattened),
            ("<div><br></div>", "<blockquote><br></blockquote>", "", rejected),
            ("<div>甲</div>", "<div title='<blockquote>'>甲</div><!-- <blockquote> -->", "甲", exact),
            ("<div>é&gt;</div><blockquote>🧋</blockquote>",
             "<div>e\u{301}&amp;gt;</div><blockquote><p>🧋</p></blockquote>", "é>\n🧋", exact),
            ("<div>é&gt;</div><blockquote>🧋</blockquote>",
             "<blockquote>e\u{301}&amp;gt;</blockquote><div>🧋</div>", "é>\n🧋", rejected),
            ("<blockquote><b>甲</b></blockquote>", "<div>甲</div>", "甲", rejected),
            ("<blockquote><b>甲</b></blockquote>", "<div><strong>甲</strong></div>", "甲", flattened),
            ("<blockquote><ul><li>甲</li></ul></blockquote><div>乙</div>",
             "<ul><li>甲</li></ul><blockquote>乙</blockquote>", "• 甲\n乙", rejected)
        ]
        for (source, saved, plain, expected) in variants {
            pairs.append([source, saved, plain])
            wanted.append(expected)
        }
        let results: [[String]] = try await runner.runWorkerJSON(workerScript: worker, operation: "quoteChecks", payload: pairs)
        await runner.shutdownWorker()
        try #require(results.count == wanted.count)
        for i in wanted.indices { #expect(results[i] == wanted[i], "\(pairs[i])") }
    }

    @Test("Create and update report local-only quotes only with explicit permission")
    func quoteWriteResponse() async throws {
        let worker = try script(#"""
        let saved;
        const folder = { id: () => 'folder', name: () => '测试' };
        function page(body) {
          return {id: () => 'n', name: () => '甲', container: () => folder, attachments: [],
            passwordProtected: () => false, modificationDate: () => new Date(2000),
            get body() { return () => body; }, set body(_) { body = saved; },
            plaintext: () => importedText(body)};
        }
        const notesApp = { folders: {byId: () => folder}, make: () => page(saved),
          notes: {byId: () => page('<div>原文</div>')} };
        """#, handlers: #"""
        writes: pair => {
          saved = pair[1];
          const payload = {noteID: 'n', folderID: 'folder', expectedModifiedAtMs: 2000,
              expectedHTMLBody: '<div>原文</div>', htmlBody: pair[0]};
          function run(operation, allow) {
            try {
              const result = operation({...payload, allowLocalQuoteFallback: allow});
              if (result.htmlBody !== saved || result.plainText !== '甲\n乙') { return 'wrong baseline'; }
              return result.quoteFlattened ? 'local' : 'exact';
            } catch (_) { return 'reject'; }
          }
          return [handleCreateNote, handleUpdateNoteBody].map(fn => [run(fn), run(fn,'true'), run(fn,true)]);
        },
        """#)
        let runner = JXAScriptRunner()
        let input = "<blockquote><div>甲</div></blockquote><div>乙</div>"
        for (saved, expected) in [
            (input, ["exact", "exact", "exact"]),
            ("<div>甲</div><div>乙</div>", ["reject", "reject", "local"]),
            ("<div>甲</div><blockquote>乙</blockquote>", ["reject", "reject", "reject"]),
            ("<blockquote>甲<br>乙</blockquote>", ["reject", "reject", "reject"])
        ] {
            let verdict: [[String]] = try await runner.runWorkerJSON(workerScript: worker,
                operation: "writes", payload: [input, saved])
            #expect(verdict == [expected, expected])
        }
        await runner.shutdownWorker()
    }

    @Test("All Unicode punctuation, symbols and marks survive single-character numeric readback")
    func unicodeCoverage() async throws {
        // Send batches to avoid spawning a process or making a round trip for each character.
        let worker = try script("const notesApp = {};", handlers: #"""
        symbols: values => values.filter(point => {
          const raw = String.fromCodePoint(point);
          const body = '<div>' + raw.replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&#62;') + '</div>';
          const note = {modificationDate: () => new Date(3000), plaintext: () => raw};
          for (const entity of ['&#' + point + ';', '&#x' + point.toString(16) + ';']) {
            note.body = () => '<div>\n<span>' + entity + '</span>\n<br></div>';
            try { confirmSavedBody(note,body); } catch (_) { return true; }
          }
          return sameText(importedText(body), '') || sameText(importedText(body), '文');
        }),
        """#)
        let runner = JXAScriptRunner()
        var points: [UInt32] = []
        for value: UInt32 in 0...0x10ffff {
            guard let scalar = Unicode.Scalar(value) else { continue }
            switch scalar.properties.generalCategory {
            case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation,
                 .initialPunctuation, .finalPunctuation, .otherPunctuation, .mathSymbol, .currencySymbol,
                 .modifierSymbol, .otherSymbol, .nonspacingMark, .spacingMark, .enclosingMark:
                points.append(value)
            default: break
            }
        }
        #expect(points.count > 11_000)
        for start in stride(from: 0, to: points.count, by: 512) {
            let batch = points[start..<min(start + 512, points.count)]
            let failures: [UInt32] = try await runner.runWorkerJSON(
                workerScript: worker, operation: "symbols", payload: Array(batch))
            #expect(failures.isEmpty)
            let expected = batch.compactMap(Unicode.Scalar.init).map(String.init).joined(separator: "|")
            for radix in [10, 16] {
                let prefix = radix == 10 ? "&#" : "&#x"
                let html = batch.map { prefix + String($0, radix: radix) + ";" }.joined(separator: "|")
                #expect(AppleNotesHTMLCodec.historyText(in: html).text.utf8.elementsEqual(expected.utf8))
            }
        }
        await runner.shutdownWorker()
    }

    @Test("Named references preserve exact case and literal entity text is decoded only once")
    func namedCharacters() async throws {
        let names = HTMLCharacterReferences.names
        try #require(names.count == 2125)
        let worker = try script("const notesApp = {};", handlers: "decode: html => importedText(html),")
        let runner = JXAScriptRunner()
        let keys = names.keys.sorted()
        let references = keys.map { "&" + $0 + ";" }.joined(separator: "|")
        let values = keys.compactMap { $0 == "nbsp" ? " " : names[$0] }.joined(separator: "|")
        for (html, expected) in [
            (references, values),
            (references.replacing("&", with: "&amp;"), references),
            ("&Gt;&gt;&GT;&rArr;&rarr;&sum;&check;&ne;&le;&sup2;", "≫>>⇒→∑✓≠≤²"),
            ("&notDefined;&#xD800;&#0;&#x110000;&amp;gt;", "&notDefined;&#xD800;&#0;&#x110000;&gt;")
        ] {
            let text = AppleNotesHTMLCodec.historyText(in: html).text
            #expect(text.utf8.elementsEqual(expected.utf8))
            let output: String = try await runner.runWorkerJSON(workerScript: worker, operation: "decode", payload: html)
            #expect(output.utf8.elementsEqual(expected.precomposedStringWithCanonicalMapping.utf8))
        }
        await runner.shutdownWorker()
    }

    @Test("A missing or inconsistent property cannot produce an editable blank note")
    func incompleteReads() async throws {
        let worker = try script(#"""
        const notesApp = { notes: { byId: id => {
          let reads = 0;
          return {
            id: () => id, name: () => '测试',
            container: () => ({ id: () => 'folder', name: () => '测试' }),
            passwordProtected: () => id === 'unknown' ? undefined : id === 'locked',
            attachments: { length: id === 'invalid' ? -1 : 0 },
            modificationDate: () => new Date(id === 'undated' ? 0 : 2000),
            body: () => {
              if (id === 'locked') throw new Error('locked content was accessed');
              if (id === 'missing') return null;
              if (id === 'blank') return '<div><br></div>';
              if (id === 'mixed' && reads++ > 0) return 'externally changed';
              return id === 'empty' ? '' : '<div>正文</div>';
            },
            plaintext: () => {
              if (id === 'partial') throw {message:'unavailable', errorNumber:-10000};
              return id === 'empty' || id === 'noText' ? '' : '正文';
            }
          };
        }}};
        """#)
        let runner = JXAScriptRunner()
        func read(_ id: String) async throws -> AppleNotesContentDTO {
            try await runner.runWorkerJSON(workerScript: worker, operation: "fetchNoteContent",
                                           payload: NoteIDRequestPayload(noteID: id))
        }
        for id in ["unknown", "missing", "mixed", "invalid", "partial", "undated", "blank", "noText"] {
            await #expect(throws: NoteBackendError.self, "\(id)") { try await read(id) }
        }
        let locked = try await read("locked")
        #expect(locked.isLocked && locked.htmlBody.isEmpty && locked.plainText.isEmpty)
        #expect(try await read("empty").plainText == "")
        #expect(try await read("normal").plainText == "正文")
        await runner.shutdownWorker()
    }

    @Test("Incomplete bulk or per-note results never turn into deletions or mismatched summaries")
    func incompleteMembership() async throws {
        let worker = try script(#"""
        const notesApp = { folders: { byId: id => {
          let calls = 0;
          const notes = () => ['a','b'].map(key => ({
            id: () => key, name: () => key,
            creationDate: () => new Date(1000), passwordProtected: () => false,
            plaintext: () => 'title\ntext',
            modificationDate: () => { if (key === 'b') throw {message:'busy', errorNumber:-10000}; return new Date(2000); }
          }));
          Object.defineProperty(notes, 'length', {value:2});
          notes.id = () => {
            if (id === 'missing') throw new Error('bulk not available');
            if (id === 'duplicate') return ['a','a'];
            if (id === 'short') return ['a'];
            if (id === 'changed' && calls++ % 2 === 1) return ['b','a'];
            return ['a','b'];
          };
          Object.defineProperty(notes, 'name', {value:() => ['A','B']});
          notes.creationDate = () => [new Date(1000),new Date(1000)];
          notes.modificationDate = () => id === 'short' ? [new Date(2000)] : [new Date(2000),new Date(2000)];
          notes.passwordProtected = () => [false,true];
          notes.plaintext = () => ['title\n' + 'a'.repeat(139) + '🚀', 'locked\nsecret'];
          return {id: () => id, name: () => 'test', notes: notes};
        }}};
        """#)
        let runner = JXAScriptRunner()
        for id in ["missing", "duplicate", "short", "changed"] {
            let payload = FolderRequestPayload(folderID: id)
            await #expect(throws: NoteBackendError.self, "\(id) states") {
                let _: [String: Double] = try await runner.runWorkerJSON(
                    workerScript: worker, operation: "fetchFolderNoteStates", payload: payload
                )
            }
            await #expect(throws: NoteBackendError.self, "\(id) summaries") {
                let _: [AppleNotesSummaryDTO] = try await runner.runWorkerJSON(
                    workerScript: worker, operation: "fetchNoteSummaries", payload: payload
                )
            }
        }
        let summaries: [AppleNotesSummaryDTO] = try await runner.runWorkerJSON(
            workerScript: worker, operation: "fetchNoteSummaries", payload: FolderRequestPayload(folderID: "healthy")
        )
        #expect(summaries.map(\.id) == ["a", "b"])
        #expect(summaries.first?.snippet == String(repeating: "a", count: 139))
        #expect(summaries.last?.snippet == "")
        await runner.shutdownWorker()
    }

    @Test("A small unlocked listing can bind exact HTML without reading it during polling or per row")
    func listedBodyEvidence() async throws {
        let worker = try script(#"""
        let reads = 0;
        const notesApp = {folders: {byId: id => {
          const count = id === 'many' ? 33 : 2;
          const rows = fn => Array.from({length: count}, (_, i) => fn(i));
          return {id: () => id, name: () => 'test', notes: {
            length: count, id: () => rows(i => String(i)), name: () => rows(() => '标题'),
            creationDate: () => rows(() => new Date(1000)), modificationDate: () => rows(() => new Date(2000)),
            passwordProtected: () => rows(i => id === 'mixed' && i === 1),
            plaintext: () => rows(() => id === 'large' ? 'x'.repeat(140000) : '标题\nA'),
            body: () => {
              ++reads;
              if (id === 'failure') throw new Error('unavailable');
              if (id === 'short') return ['unexpected'];
              return ['<div>标题</div><div>A</div>', '<div>标题</div><div><b>A</b></div>'];
            }
          }};
        }}};
        """#, handlers: "reads: () => reads,")
        let runner = JXAScriptRunner()
        var expectedReads = 0
        for folder in ["normal", "mixed", "many", "large", "failure", "short"] {
            let payload = FolderRequestPayload(folderID: folder)
            let _: [String: Double] = try await runner.runWorkerJSON(
                workerScript: worker, operation: "fetchFolderNoteStates", payload: payload)
            let rows: [AppleNotesSummaryDTO] = try await runner.runWorkerJSON(
                workerScript: worker, operation: "fetchNoteSummaries", payload: payload)
            if ["normal", "failure", "short"].contains(folder) { expectedReads += 1 }
            let calls: Int = try await runner.runWorkerJSON(workerScript: worker, operation: "reads", payload: payload)
            #expect(calls == expectedReads)
            if folder == "normal" {
                #expect(rows.map { $0.toDomain().listedHTMLDigest } ==
                    ["<div>标题</div><div>A</div>", "<div>标题</div><div><b>A</b></div>"].map(NoteContent.digest))
            } else {
                #expect(rows.allSatisfy { $0.listedHTMLDigest == nil })
            }
            #expect(rows.first?.listedTextDigest != nil)
            if folder == "mixed" { #expect(rows.last?.listedTextDigest == nil) }
        }
        await runner.shutdownWorker()
    }

    @Test("Folder and fallback row identities must survive the entire membership read")
    func changedFolderObjects() async throws {
        let worker = try script(#"""
        const notesApp = { folders: { byId: id => {
          let changed = false;
          const notes = () => {
            if (id === 'empty') { changed = true; return []; }
            return [{
              id: () => changed ? 'other-note' : 'original-note',
              modificationDate: () => { changed = true; return new Date(2000); },
              name: () => 'title', creationDate: () => new Date(1000),
              passwordProtected: () => false, plaintext: () => 'title'
            }];
          };
          Object.defineProperty(notes, 'length', {value: id === 'empty' ? 0 : 1});
          if (id === 'bulk') {
            notes.id = () => ['original-note'];
            notes.modificationDate = () => { changed = true; return [new Date(2000)]; };
            Object.defineProperty(notes, 'name', {value: () => ['title']});
            notes.creationDate = () => [new Date(1000)];
            notes.passwordProtected = () => [false];
            notes.plaintext = () => ['title'];
          }
          return {id: () => changed && id !== 'fallback' ? 'other-folder' : id, name: () => 'test', notes};
        }}};
        """#)
        for op in ["fetchNoteSummaries", "fetchFolderNoteStates"] {
            let runner = JXAScriptRunner()
            for id in ["empty", "bulk", "fallback"] {
                let payload = FolderRequestPayload(folderID: id)
                await #expect(throws: NoteBackendError.self, "\(id) \(op)") {
                    if op == "fetchNoteSummaries" {
                        let _: [AppleNotesSummaryDTO] = try await runner.runWorkerJSON(
                            workerScript: worker, operation: op, payload: payload
                        )
                    } else {
                        let _: [String: Double] = try await runner.runWorkerJSON(
                            workerScript: worker, operation: op, payload: payload
                        )
                    }
                }
            }
            await runner.shutdownWorker()
        }
    }

    @Test("Literal comparisons cannot hide a protected element from the worker's write guard")
    func protectedMarkupAfterComparison() async throws {
        let worker = try script("const notesApp = {};", handlers: "guardBody: p => hasProtectedComplexMarkup(p.html),")
        let runner = JXAScriptRunner()
        for (html, expected) in [("<div>1 < 2 and it's safe</div>", false),
                                 ("1 < 2 <table>data</table>", true), ("a<b<img src='photo'>", true),
                                 ("1 < 2 and it's < table>data</table>", true),
                                 ("<a title='x < y'>safe</a>", false)] {
            let protected: Bool = try await runner.runWorkerJSON(
                workerScript: worker, operation: "guardBody", payload: ["html": html]
            )
            #expect(protected == expected)
        }
        await runner.shutdownWorker()
    }

    @Test("The Notes worker rejects replacement of explicit quotes and checks before the setter")
    func protectedEditorFeatures() async throws {
        let worker = try script("const notesApp = {};", handlers: #"""
        replace: html => {
          let writes = 0, body = html;
          const note = {id: () => 'n', container: () => ({id: () => 'f'}), passwordProtected: () => false,
            attachments: [], modificationDate: () => new Date(2000), plaintext: () => importedText(body),
            get body() {return () => body;}, set body(next) {writes++; body = next;}};
          try {
            writeVerifiedBody(note, {noteID:'n',folderID:'f',expectedHTMLBody:html,expectedPlainText:importedText(html),
              expectedModifiedAtMs:2000,htmlBody:'<div>乙</div>'});
          } catch (err) { if (!String(err).includes('STICKYNOTE_ERR_HAS_ATTACHMENTS')) return -1; }
          return writes;
        },
        """#)
        let runner = JXAScriptRunner()
        for (html, count) in [("<BLOCKQUOTE type='cite'>甲</BLOCKQUOTE>", 0),
                              ("<ul><li data-checked>甲</li></ul>", 0),
                              ("<future-format>甲</future-format>", 0),
                              ("<a href='file:///notes'>甲</a>", 0),
                              ("<div data-new-style='true'>甲</div>", 0),
                              ("<font face='Courier'>甲</font>", 0),
                              ("<h2 style='font-weight:normal'>甲</h2>", 0),
                              ("<span style='font-weight:500'>甲</span>", 0),
                              ("<li>甲</li>", 0), ("<div><b>甲</div>", 0),
                              ("<ul><li><h1>甲</h1></li></ul>", 0),
                              ("<b><i><u><s>甲</s></u></i></b>", 1),
                              ("<ul class='Apple&#45;todo-list'><li>甲</li></ul>", 0),
                              ("<div title='<blockquote>'>甲</div><!-- <blockquote> -->", 1)] {
            let writes: Int = try await runner.runWorkerJSON(workerScript: worker, operation: "replace", payload: html)
            #expect(writes == count, "\(html)")
        }
        await runner.shutdownWorker()
    }

    @Test("Reversed and typed labels stay in history but block lossy edits before the setter")
    func protectCustomListNumbering() async throws {
        let worker = try script("const notesApp = {};", handlers: #"""
        inspect: html => {
          let body = html, text = '甲\n乙', writes = 0, confirmed = false;
          const note = { id: () => 'n', container: () => ({ id: () => 'f' }),
            passwordProtected: () => false, attachments: [], modificationDate: () => new Date(2000),
            get body() { return () => body; }, plaintext: () => text,
            set body(next) { writes++; body = next; text = importedText(next); } };
          try {
            writeVerifiedBody(note, { noteID: 'n', folderID: 'f', expectedHTMLBody: html,
              expectedModifiedAtMs: 2000, expectedPlainText: text, htmlBody: '<div>甲</div><div>乙！</div>' });
            confirmed = true;
          } catch (_) {}
          return [hasProtectedComplexMarkup(html), hasProtectedComplexMarkup(html, true), !!writes, confirmed];
        },
        copy: pair => {
          const note = { modificationDate: () => new Date(2000), body: () => pair[1], plaintext: () => '甲\n乙' };
          try { confirmSavedBody(note, pair[0]); return true; } catch (_) { return false; }
        },
        """#)
        let runner = JXAScriptRunner()
        let items = "<li>甲</li><li>乙</li></ol>"
        let protected = ["<ol reversed>", "<OL START=8 REVERSED='false'>", "<ol type=A>", "<ol type='i'>",
                         "<ol type='&#97;'>", "<ol type='i' type='1'>"].map { $0 + items }
            + ["<ol><li type=I>甲</li><li>乙</li></ol>",
               "<ol style='list-style-type:upper-roman'><li>甲</li><li>乙</li></ol>",
               "<ol style='list-style: lower-alpha !important; list-style-type: decimal'>" + items,
               "<ol><li style='list&#45;style-type:upper-alpha'>甲</li><li>乙</li></ol>",
               "<ul style='list-style:lower-roman'><li>甲</li><li>乙</li></ul>",
               "<ol style='/* note */ list-style-type/**/:lower-alpha'>" + items,
               "<ol style=\"--a:'/*';list-style:upper-roman;--b:'*/'\">" + items,
               "<ol style='list-style: inside\nupper-roman'>" + items,
               "<ul><li style='list-style-type:decimal'>甲</li><li>乙</li></ul>"]
        let ordinary = ["<ol>", "<ol type='1' start=8>", "<ol TYPE=&#49;>", "<ol title='reversed type=A'>",
                        "<ol style='list-style-type: decimal'>", "<ol style='list-style:lower-roman;list-style-type:decimal'>",
                        "<ol title='list-style-type: upper-alpha'>", "<ol style=\"font-family:'A;list-style:upper-alpha;B'\">",
                        "<!-- <ol reversed> --><ol>", "<ol data-reversed data-type='A'>"].map { $0 + items }
            + ["<ol><li><a href='https://example.org/?reversed&amp;type=A'>甲</a></li><li>乙</li></ol>",
               "<ol><li style='list-style-type:decimal'>甲</li><li>乙</li></ol>",
               "<ul><li style='list-style-type:disc'>甲</li><li>乙</li></ul>",
               "<ol style='/* list-style:lower-alpha */ list-style:decimal'>" + items]
        for html in protected + ordinary {
            let locked = protected.contains(html)
            let status = ContentSafetyInspector().inspectHTML(html)
            // A safe label alone cannot authorize removal of unrelated
            // font declarations, custom attributes or a non-1 start.
            let expected: NoteProtectionStatus
            if locked { expected = .readOnly(.customListNumbering) }
            else if html.contains("start=8") { expected = .readOnly(.explicitNumbering) }
            else if html.contains("font-family") || html.contains("data-reversed") || html.contains("lower-roman;") {
                expected = .readOnly(.unsupportedFormatting)
            } else { expected = .editable }
            #expect(status == expected, "\(html)")
            #expect(status.canArchiveBody)
            #expect(HistoryBody(html, "甲\n乙").restoreHTML == html)
            let checks: [Bool] = try await runner.runWorkerJSON(workerScript: worker, operation: "inspect", payload: html)
            #expect(checks == [false, !expected.isEditable, expected.isEditable, expected.isEditable], "\(html)")
        }
        for (replacement, valid) in [("<ol>", false), ("<ol type='a'>", false), ("<OL TYPE='A'>", true)] {
            let result: Bool = try await runner.runWorkerJSON(workerScript: worker, operation: "copy",
                payload: ["<ol type=A>" + items, replacement + items])
            #expect(result == valid)
        }
        for (source, saved, valid) in [
            ("<ol reversed start=1>" + items, "<ol reversed>" + items, false),
            ("<ol reversed start=2>" + items, "<ol reversed>" + items, true),
            ("<ol reversed start='&#56;'>" + items, "<ol reversed>" + items, false),
            ("<ol reversed><li value=1>甲</li><li>乙</li></ol>", "<ol reversed>" + items, false),
            ("<ol reversed start=8><li>甲</li><li value=9>乙</li></ol>", "<ol reversed start=8>" + items, false),
            ("<ol reversed start=8><li>甲</li><li value=7>乙</li></ol>", "<ol reversed start=8>" + items, true),
            ("<ol start='&#56;'>" + items, "<ol>" + items, false),
            ("<ol><li value='&#x38;'>甲</li><li>乙</li></ol>", "<ol>" + items, false),
            ("<ol style='list-style:upper-roman'>" + items, "<ol>" + items, false),
            ("<ol style='list-style/**/: inside\nupper-roman'>" + items, "<ol>" + items, false),
            ("<ol type=A><li type=1>甲</li><li>乙</li></ol>", "<ol type=A>" + items, false),
            ("<ol style=\"list-style-type:'/*甲*/'\">" + items, "<ol style=\"list-style-type:'/*乙*/'\">" + items, false),
            ("<ol style=\"list-style-type:'甲;乙'\">" + items, "<ol style=\"list-style-type:'甲;丙'\">" + items, false),
            ("<ul><li style='list-style:decimal'>甲</li><li>乙</li></ul>", "<ul><li>甲</li><li>乙</li></ul>", false),
            ("<ol style='list-style:upper-roman'>" + items, "<ol style='list-style-type: upper-roman'>" + items, true)
        ] {
            let result: Bool = try await runner.runWorkerJSON(workerScript: worker, operation: "copy", payload: [source, saved])
            #expect(result == valid, "Readback of \(source) as \(saved)")
        }
        await runner.shutdownWorker()
        #expect(ContentSafetyInspector().inspectHTML("<div>&lt;ol reversed type=A&gt;</div>") == .editable)
    }

    @Test("CSS character references, comments and priority preserve line breaks through an edit")
    func encodedWhiteSpace() async throws {
        let worker = try script("const notesApp = {};", handlers: #"""
        edit: p => {
          let html = p.source, text = '甲\n乙', writes = 0;
          const note = { id: () => 'n', container: () => ({id: () => 'f'}), passwordProtected: () => false,
            attachments: [], modificationDate: () => new Date(2000), plaintext: () => text,
            get body() { return () => html; }, set body(value) { writes++; html = value; text = importedText(html); } };
          writeVerifiedBody(note, {noteID:'n',folderID:'f',expectedHTMLBody:html,expectedPlainText:text,
                                   expectedModifiedAtMs:2000,htmlBody:p.output});
          return [String(writes),text];
        },
        """#)
        let runner = JXAScriptRunner()
        let codec = AppleNotesHTMLCodec()
        let tokens = PaperTheme().surfaceTokens(for: .mint, isDarkAppearance: false)
        for css in ["white-space:pre-wrap", "white&#45;space:/**/pre-wrap", "whit&#101;-space:pre-wrap",
                    "white&#x2d;space:pre-wrap !important; white-space:normal", "white-space:pre&#45;wrap"] {
            let html = "<div style='\(css)'>甲\n乙</div>"
            let note = NoteContent(id: NoteID("n"), title: "甲", htmlBody: html, plainText: "甲\n乙",
                                   attachmentCount: 0, isLocked: false, modifiedAt: .now)
            let text = codec.decodeToAttributedString(content: note, tokens: tokens, baseFontSize: 16)
            #expect(text.string == note.plainText)
            let edited = NSMutableAttributedString(attributedString: text)
            edited.append(NSAttributedString(string: "！"))
            let output = codec.encodeToAppleNotesHTML(attributedString: edited, fallbackTitle: "")
            let result: [String] = try await runner.runWorkerJSON(workerScript: worker, operation: "edit",
                                                                 payload: ["source": html, "output": output])
            #expect(result == ["1", "甲\n乙！"])
        }
        await runner.shutdownWorker()
    }

    @Test("Nested list protection is specific to updates and does not skip native read checks")
    func protectNestedLists() async throws {
        let worker = try script("const notesApp = {};", handlers: """
        inspect: p => [hasProtectedComplexMarkup(p.html), hasProtectedComplexMarkup(p.html, true)],
        """)
        let runner = JXAScriptRunner()
        for (html, nested) in [
            ("<ul><li>一<ol><li>二</li></ol></li></ul>", true),
            ("<OL start='3'><li>一<UL><li>二</li></UL></li></OL>", true),
            ("<ol><li><span title='<ul>'>一</span></li></ol><ul><li>二</li></ul>", false),
            ("<ul><li><!-- <ol> -->普通分项</li></ul>", false)
        ] {
            let protection: [Bool] = try await runner.runWorkerJSON(
                workerScript: worker, operation: "inspect", payload: ["html": html]
            )
            #expect(protection == [false, nested])
            #expect(ContentSafetyInspector().inspectHTML(html).isEditable == !nested)
        }
        await runner.shutdownWorker()
    }

    @Test("Checklist markers are attributes or complete decoded tokens, never labels, URLs or comments")
    func protectNativeChecklistMarkers() async throws {
        let worker = try script("const notesApp = {};", handlers: """
        inspect: html => [hasProtectedComplexMarkup(html), hasProtectedComplexMarkup(html, true)],
        """)
        let runner = JXAScriptRunner()
        let protected = [
            "<ul class='Apple&#45;todo-list'><li>牛奶</li></ul>",
            "<UL CLASS='other&#9;APPLE-TODO-LIST-ITEM more'><li>牛奶</li></UL>",
            "<ul class=Apple-checklist><li>牛奶</li></ul>",
            "<li class='Apple&#x2D;checklist-item'>牛奶</li>",
            "<li data-checked>牛奶</li>", "<li hidden DATA-CHECKED = false>牛奶</li>",
            "<li title='>' data-checked=''>牛奶</li>", "<span aria-checked='true'>牛奶</span>",
            "<span ROLE=checkb&#111;x>牛奶</span>", "<INPUT type=checkbox checked>牛奶"
        ]
        let ordinary = [
            "<ul><li>牛奶</li></ul>", "<ul class=Apple-dash-list><li>牛奶</li></ul>",
            "<div>☐ 牛奶</div><div>☑ 咖啡</div>", "<!-- <li data-checked> --><div>Apple-todo-list</div>",
            "<div class='Apple-checklist-item-extra' data-checked-by='me' role=checkboxes>牛奶</div>",
            "<a href='https://example.org/Apple-todo-list?data-checked=1' title='role=checkbox'>牛奶</a>",
            "<div title='class=\"Apple-checklist\" data-checked <input>'>牛奶</div>",
            "<div title= data-checked class='Apple&amp;#45;todo-list'>牛奶</div>"
        ]
        for html in protected + ordinary {
            let checks: [Bool] = try await runner.runWorkerJSON(workerScript: worker, operation: "inspect", payload: html)
            let locked = protected.contains(html)
            let status = ContentSafetyInspector().inspectHTML(html)
            #expect(checks == [locked, !status.isEditable], "\(html)")
            #expect((status.protectionReason?.isNativeChecklist == true) == locked, "\(html)")
            if !locked {
                let custom = html.contains("class='Apple")
                #expect(status == (custom ? .readOnly(.unsupportedFormatting) : .editable), "\(html)")
            }
        }
        await runner.shutdownWorker()
    }

    @Test("Checklist replacement, MCP append and history copy stop before Notes can drop the controls")
    func checklistWriteGuards() async throws {
        let worker = try script(#"""
        const folder = { id: () => 'f', name: () => '测试' };
        const calls = [];
        function mockNote(body, operation) {
          return { id: () => 'n', container: () => folder, attachments: [], passwordProtected: () => false,
            modificationDate: () => new Date(2000), plaintext: () => importedText(body),
            get body() { return () => body; }, set body(value) { calls.push(operation); body = value; } };
        }
        const notesApp = { folders: { byId: () => folder }, make: args => {
          calls.push('create');
          return mockNote(args.withProperties.body);
        }};
        """#, handlers: #"""
        exercise: html => {
          const ordinary = '<ul><li>牛奶</li></ul>';
          calls.length = 0;
          function save(operation, source, next) {
            const request = { noteID: 'n', folderID: 'f', expectedHTMLBody: source, expectedModifiedAtMs: 2000,
                              htmlBody: next, expectedPlainText: importedText(source) };
            if (operation === 'append') { request.expectedAppendText = importedText(next); }
            try { writeVerifiedBody(mockNote(source, operation), request); calls.push('saved'); } catch (_) {}
          }
          save('edit', html, '<ul><li>牛奶！</li></ul>');
          save('append', html, html + '<div>咖啡</div>');
          save('replace', ordinary, html);
          try { handleCreateNote({ folderID: 'f', htmlBody: html }); calls.push('created'); } catch (_) {}
          // A flattened list can have exactly the same plaintext.
          const readback = html.startsWith('<ul') ? ordinary : html;
          try { confirmSavedBody(mockNote(readback), html); calls.push('verified'); } catch (_) {}
          return calls;
        },
        """#)
        let runner = JXAScriptRunner()
        let protected = ["<ul class='Apple&#45;todo-list'><li>牛奶</li></ul>", "<ul><li data-checked>牛奶</li></ul>"]
        let ordinary = ["<ul><li>牛奶</li></ul>", "<div>☐ 牛奶</div>", "<div>☑ 牛奶</div>"]
        let accepted = ["edit", "saved", "append", "saved", "replace", "saved", "create", "created", "verified"]
        for html in protected + ordinary {
            let calls: [String] = try await runner.runWorkerJSON(workerScript: worker, operation: "exercise", payload: html)
            #expect(calls == (protected.contains(html) ? [] : accepted), "\(html)")
        }
        await runner.shutdownWorker()
    }

    @Test("Title and heading receipts preserve levels across system font runs and semantic tags")
    func headingReadback() async throws {
        let worker = try script("const notesApp = {};", handlers: #"""
        check: p => {
          const note = { body: () => p[1], plaintext: () => '标题ABC\n乙\n丙\n', modificationDate: () => new Date(2000) };
          try { confirmSavedBody(note, p[0]); return true; } catch (_) { return false; }
        },
        """#)
        let runner = JXAScriptRunner()
        func run(_ size: Int, _ text: String) -> String {
            #"<b><font face=".AppleSystemUIFontBold"><span style="font-size: \#(size)px">\#(text)</span></font></b>"#
        }
        let sent = "<div><h1>标题ABC</h1></div><div><h2>乙</h2></div><div>丙</div>"
        let system = "<div>\(run(24, "标题"))\(run(24, "ABC"))</div>\n<div>\(run(18, "乙"))</div>\n<div>丙</div>\n"
        for (from, to, valid) in [
            (sent, system, true), (system, sent, true),
            (sent, "<div>标题ABC</div><div>乙</div><div>丙</div>", false),
            (sent, system.replacing("24px", with: "18px"), false),
            (sent, sent.replacing("<h2>乙</h2>", with: "乙"), false),
            (sent, sent.replacing("丙", with: "<h2>丙</h2>"), false),
            (sent, sent.replacing("h2>", with: "h3>"), false)
        ] {
            let accepted: Bool = try await runner.runWorkerJSON(workerScript: worker, operation: "check", payload: [from, to])
            #expect(accepted == valid, "\(from) → \(to)")
        }
        await runner.shutdownWorker()
    }

    @Test("Converting the last title or heading to body must take effect")
    func removingLastHeading() async throws {
        let worker = try script("const notesApp = {};", handlers: #"""
        edit: p => {
          const note = { body: () => p[1], plaintext: () => 'Title\nText\n', modificationDate: () => new Date(2000) };
          try { confirmSavedBody(note, '<div>Title</div><div>Text</div>', false, p[0]); return true; }
          catch (_) { return false; }
        },
        """#)
        let runner = JXAScriptRunner()
        let plain = "<div>Title</div>\n<div>Text</div>\n"
        let automatic = "<div><b>Title</b></div>\n<div>Text</div>\n"
        let title = "<div><h1>Title</h1></div><div>Text</div>"
        let heading = #"<div>Title</div><div><b><font face=".AppleSystemUIFontBold"><span style="font-size: 18px">Text</span></font></b></div>"#
        for (original, received, ok) in [
            (title, title, false), (heading, heading, false), (heading, title, false),
            (title, plain, true), (heading, plain, true), (title, automatic, true), (plain, title, true)
        ] {
            let accepted: Bool = try await runner.runWorkerJSON(workerScript: worker, operation: "edit",
                                                               payload: [original, received])
            #expect(accepted == ok)
        }
        await runner.shutdownWorker()
    }

    @Test("The Notes worker identifies the actual style mismatch without exposing document text")
    func styleDiagnostics() async throws {
        let worker = try script("const notesApp = {};", handlers: #"""
        check: ([sent, saved]) => confirmSavedBody({
          body: () => saved, plaintext: () => 'AB', modificationDate: () => new Date(2000)
        }, sent),
        """#)
        let runner = JXAScriptRunner()
        let plain = "<div>AB</div>"
        let examples: [(String, String, NoteReadbackIssue)] = [
            ("<div><i>AB</i></div>", plain, .italic),
            ("<div><b>AB</b></div>", plain, .bold),
            ("<div><b><i>AB</i></b></div>", "<div><i>AB</i></div>", .bold),
            ("<div><b><i>AB</i></b></div>", "<div><b>AB</b></div>", .italic),
            ("<div><b>A</b><i>B</i></div>", plain, .boldItalic),
            ("<div><u>AB</u></div>", plain, .underline),
            ("<div><s>AB</s></div>", plain, .strike),
            (plain, "<div><strike>AB</strike></div>", .strike),
            ("<div><b><u>AB</u></b></div>", plain, .boldUnderline),
            ("<div><i><u>AB</u></i></div>", plain, .italicUnderline),
            ("<div><b><i><u>AB</u></i></b></div>", plain, .boldItalicUnderline),
            ("<div><b><s>AB</s></b></div>", plain, .boldStrike),
            ("<div><i><s>AB</s></i></div>", plain, .italicStrike),
            ("<div><b><i><s>AB</s></i></b></div>", plain, .boldItalicStrike),
            ("<div><u><s>AB</s></u></div>", plain, .underlineStrike),
            ("<div><b><u><s>AB</s></u></b></div>", plain, .boldUnderlineStrike),
            ("<div><i><u><s>AB</s></u></i></div>", plain, .italicUnderlineStrike),
            ("<div><b><i><u><s>AB</s></u></i></b></div>", plain, .boldItalicUnderlineStrike),
            ("<div><b>A</b><u>B</u></div>", plain, .boldUnderline),
            ("<div><b><i><u>AB</u></i></b></div>", "<div><b>AB</b></div>", .italicUnderline),
            ("<div><b>AB</b></div>", "<div><strike>AB</strike></div>", .boldStrike),
            ("<div><b><s>AB</s></b></div>", "<div><s>AB</s></div>", .bold),
            ("<h1><u>AB</u></h1>", plain, .heading),
            ("<div><code>AB</code></div>", plain, .monospace),
            ("<div><sup>AB</sup></div>", plain, .scriptPosition),
            ("<h1>AB</h1>", plain, .heading),
            ("<div><a href='https://example.com'>AB</a></div>", plain, .link),
            ("<div>ABC</div>", plain, .content)
        ]
        for (sent, saved, expected) in examples {
            do {
                let _: AppleNotesTimestampDTO = try await runner.runWorkerJSON(
                    workerScript: worker, operation: "check", payload: [sent, saved])
                Issue.record("Accepted changed markup for \(expected)")
            } catch let error as NoteBackendError {
                #expect(error.readbackWarning == expected, "\(error)")
            }
        }
        await runner.shutdownWorker()
        for raw in ["**private**", "STICKYNOTE_ERR_READBACK[bold] private", "STICKYNOTE_ERR_READBACK[unknown]"] {
            #expect(JXAScriptRunner.mapScriptError(raw).readbackWarning == nil)
        }
    }

    @Test("Strikethrough readback rejects missing, retained, moved and extended lines")
    func strikeReadback() async throws {
        let worker = try script("const notesApp = {};", handlers: #"""
        check: ([sent, saved]) => {
          const note = {body: () => saved, plaintext: () => '甲甲\n', modificationDate: () => new Date(2000)};
          try { confirmSavedBody(note, sent); return true; } catch (_) { return false; }
        },
        """#)
        let runner = JXAScriptRunner()
        for block in ["h1", "h2", "div"] {
            let selected = "<\(block)><s>甲</s>甲</\(block)>"
            let plain = "<\(block)>甲甲</\(block)>"
            let correct = "<\(block)><strike>甲</strike>甲</\(block)>"
            for (sent, saved, accepted) in [
                (selected, correct, true), (plain, plain, true), (selected, plain, false),
                (plain, correct, false), (selected, "<\(block)>甲<strike>甲</strike></\(block)>", false),
                (selected, "<\(block)><strike>甲甲</strike></\(block)>", false)
            ] {
                let result: Bool = try await runner.runWorkerJSON(
                    workerScript: worker, operation: "check", payload: [sent, saved]
                )
                #expect(result == accepted, "\(sent) → \(saved)")
            }
        }
        await runner.shutdownWorker()
    }

    @Test("A readback must preserve the edit before it can become the next write baseline")
    func mismatchedReadback() async throws {
        let worker = try script(#"""
        const calls = [];
        const notesApp = { notes: { byId: id => {
          let html = id === 'checklist' ? '<div data-checked = "1">旧</div>' : '<div>旧</div>';
          return {
            id: () => id, name: () => '测试',
            container: () => ({ id: () => 'folder', name: () => '测试' }),
            passwordProtected: () => id === 'unknown' ? null : id === 'locked',
            attachments: {length: id === 'image' ? 1 : 0},
            modificationDate: () => new Date(2000),
            get body() { return () => html; },
            plaintext: () => html === '<div>旧</div>' ? '旧' : '标题\n文字 & 🚀',
            set body(value) {
              calls.push(id);
              if (id === 'stale') return;
              if (id === 'partial') html = '<div>标题</div>';
              else if (id === 'raced') html = '<div>另一个人的更改</div>';
              else html = '<div><h1>标题</h1></div>\n<div>文字&nbsp;&amp;&nbsp;&#x1f680;</div>';
            }
          };
        }}};
        """#, handlers: "calls: () => calls,")
        let runner = JXAScriptRunner()
        func write(_ id: String) async throws -> AppleNotesTimestampDTO {
            try await runner.runWorkerJSON(
                workerScript: worker, operation: "updateNoteBody",
                payload: UpdateNoteRequestPayload(
                    noteID: id, htmlBody: "<h1>标题</h1><div>文字 &amp; 🚀</div>",
                    expectedModifiedAtMs: 2000,
                    expectedHTMLBody: id == "checklist" ? "<div data-checked = \"1\">旧</div>" : "<div>旧</div>",
                    folderID: "folder"
                ), allowCrashRetry: false
            )
        }
        for id in ["unknown", "locked", "image", "checklist", "stale", "partial", "raced"] {
            await #expect(throws: NoteBackendError.self, "\(id)") { try await write(id) }
        }
        await #expect(throws: NoteBackendError.noteProtected(NoteID("nested"))) {
            let _: AppleNotesTimestampDTO = try await runner.runWorkerJSON(
                workerScript: worker, operation: "updateNoteBody",
                payload: UpdateNoteRequestPayload(
                    noteID: "nested", htmlBody: "<div>新</div>", expectedModifiedAtMs: 2000,
                    expectedHTMLBody: "<ul><li>甲<ul><li>乙</li></ul></li></ul>", folderID: "folder"
                ), allowCrashRetry: false
            )
        }
        let saved = try await write("normalized")
        #expect(saved.htmlBody?.contains("&#x1f680;") == true)
        let calls: [String] = try await runner.runWorkerJSON(
            workerScript: worker, operation: "calls", payload: EmptyScriptPayload()
        )
        #expect(calls == ["stale", "partial", "raced", "normalized"])
        await runner.shutdownWorker()
    }

    @Test("Link destinations survive Notes wrapping, entity conversion and automatic URL detection")
    func linksInReadback() async throws {
        let worker = try script("const notesApp = {};", handlers: #"""
        check: pair => confirmSavedBody({
          body: () => pair[1], plaintext: () => pair[2], modificationDate: () => new Date(3000)
        }, pair[0]),
        """#)
        let runner = JXAScriptRunner()
        let original = #"<a href="https://a.test/?a=1&amp;b=2">甲</a> 和 <a href="notes:42">乙</a>"#
        func check(_ saved: String, from expected: String) async throws -> AppleNotesTimestampDTO {
            try await runner.runWorkerJSON(workerScript: worker, operation: "check", payload: [expected, saved, AppleNotesHTMLCodec.historyText(in: saved).text])
        }
        for html in ["甲 和 乙", original.replacing("a.test", with: "b.test"),
                     original.replacing("notes:42", with: "notes:43"),
                     #"<a href="notes:42">甲</a> 和 <a href="https://a.test/?a=1&amp;b=2">乙</a>"#,
                     #"<a title=' href="https://a.test/?a=1&amp;b=2"' href="https://b.test/">甲</a> 和 <a href="notes:42">乙</a>"#] {
            await #expect(throws: NoteBackendError.self) { try await check(html, from: original) }
        }
        let wrapped = #"<div><A title=">" HREF='https://a.test/?a=1&#38;b=2'><b>甲</b></A> 和 <a href=notes:42>乙</a></div>"#
        #expect(try await check(wrapped, from: original).htmlBody == wrapped)
        let root = #"<a href="https://a.test?x=1#top">甲</a>"#
        let canonical = root.replacing("test?", with: "test/?")
        #expect(try await check(canonical, from: root).htmlBody == canonical)
        for changed in ["https://b.test/?x=1#top", "http://a.test/?x=1#top", "https://a.test/path?x=1#top",
                        "https://a.test/?x=2#top", "https://a.test/?x=1#end", "https://a.test:444/?x=1#top"] {
            let altered = #"<a href="\#(changed)">甲</a>"#
            await #expect(throws: NoteBackendError.self) { try await check(altered, from: root) }
        }
        let detected = #"<a href="https://a.test/">https://a.test/</a>"#
        #expect(try await check(detected, from: "https://a.test/").htmlBody == detected)
        await runner.shutdownWorker()
    }

    @Test("An append cannot issue an Apple Event when the Notes import loses the requested paragraph")
    func appendBeforeWriting() async throws {
        let worker = try script(#"""
        let writes = 0;
        const notesApp = { notes: { byId: id => {
          let html = '<div>原文</div>';
          return {
            id: () => id, container: () => ({id: () => 'folder'}),
            passwordProtected: () => false, attachments: [], modificationDate: () => new Date(3000),
            get body() { return () => html; },
            plaintext: () => importedText(html),
            set body(value) { writes++; html = value; }
          };
        }}};
        """#, handlers: "writes: () => writes,")
        let runner = JXAScriptRunner()
        func submit(_ html: String) async throws -> AppleNotesTimestampDTO {
            let payload = UpdateNoteRequestPayload(
                noteID: "append", htmlBody: html, expectedModifiedAtMs: 3000,
                expectedHTMLBody: "<div>原文</div>", folderID: "folder", expectedAppendText: "原文\n新尾段"
            )
            return try await runner.runWorkerJSON(workerScript: worker, operation: "updateNoteBody",
                                                  payload: payload, allowCrashRetry: false)
        }
        for hidden in ["<div>原文</div><!-- <div>新尾段</div> -->", "<div title='<div>新尾段</div>'>原文</div>",
                       "<div>新尾段</div>", "<div>原文</div><div>错误</div>"] {
            await #expect(throws: NoteBackendError.self) { try await submit(hidden) }
        }
        let attempts: Int = try await runner.runWorkerJSON(
            workerScript: worker, operation: "writes", payload: EmptyScriptPayload()
        )
        #expect(attempts == 0)
        #expect(try await submit("<div>原文</div><div>新尾段</div>").plainText == "原文\n新尾段")
        await runner.shutdownWorker()
    }

    @Test("Notes sees MCP's appended paragraphs and rejects a reply containing only the original")
    func appendReadback() async throws {
        let worker = try script("const notesApp = {};", handlers: #"""
        inspect: input => {
          const submitted = bodyForNotes(input[0]);
          const saved = { body: () => '<div>原文</div>', plaintext: () => '原文',
                          modificationDate: () => new Date(3000) };
          let rejected = false;
          try { confirmSavedBody(saved, submitted); } catch (error) { rejected = true; }
          return [importedText(submitted), String(rejected)];
        },
        """#)
        let runner = JXAScriptRunner()
        for html in [
            "<div>原文</div><!-- </body> -->", "<div title='</html>'>原文</div>",
            "<html><body><div>原文</div></body ></html ><!-- </body> -->"
        ] {
            let note = NoteContent(id: NoteID("mock://append"), title: "原文", htmlBody: html, plainText: "原文",
                                   attachmentCount: 0, isLocked: false, modifiedAt: .now)
            let result = try #require(AppleNotesHTMLCodec.appendingParagraphs(
                "<div>新尾段</div><div>&gt;</div>", text: "新尾段\n>", to: note
            ))
            let checked: [String] = try await runner.runWorkerJSON(
                workerScript: worker, operation: "inspect", payload: [result.html]
            )
            #expect(checked == ["原文\n新尾段\n>", "true"])
            #expect(AppleNotesHTMLCodec.appendingParagraphs("<!-- 新尾段 -->", text: "新尾段", to: note) == nil)
        }
        await runner.shutdownWorker()
    }

    @Test("A font fallback cannot hide color from the editor or the last check before writing")
    func protectTextColor() async throws {
        let worker = try script("const notesApp = {};", handlers: """
        inspect: html => [hasProtectedComplexMarkup(html), hasProtectedComplexMarkup(html, true)],
        """)
        let runner = JXAScriptRunner()
        for (html, protected) in [
            ("<font/color='red' face='.PingFangUITextSC-Regular'>甲</font>", true),
            ("<font/title='ok'color='red' face='.AppleColorEmojiUI'>甲</font>", true),
            ("<font face='.AppleColorEmojiUI'style='color:red'>甲</font>", true),
            ("<span style='text-decoration-color:red'>甲</span>", true),
            ("<span style='text-decoration:line-through red'>甲</span>", true),
            ("<span style='-webkit-text-stroke: 1px red'>甲</span>", true),
            ("<span style='text-shadow:0 0 0 red'>甲</span>", true),
            ("<span style='text-decoration:underline line-through !important'>甲</span>", false),
            ("<font face='.AppleColorEmojiUI'>甲</font>", false),
            ("<a title='color=red' href='https://example.org/?color=red'>甲</a>", false)
        ] {
            let result: [Bool] = try await runner.runWorkerJSON(workerScript: worker, operation: "inspect", payload: html)
            #expect(result == [false, protected], "\(html)")
            #expect(ContentSafetyInspector().inspectHTML(html).isEditable == !protected, "\(html)")
        }
        await runner.shutdownWorker()
    }

    @Test("Horizontal rules stay in history and cannot be flattened by an edit")
    func horizontalRules() async throws {
        let worker = try script("const notesApp = {};", handlers: """
        inspect: html => [hasProtectedComplexMarkup(html), hasProtectedComplexMarkup(html, true)],
        """)
        let runner = JXAScriptRunner()
        for (middle, isRule) in [
            ("<hr>", true), ("<HR />", true), ("<hr class='divider'/>", true),
            ("&lt;hr&gt;", false), ("<!-- <hr> -->", false), ("<span title='<hr>'>—</span>", false)
        ] {
            let html = "<div>甲</div>" + middle + "<div>乙</div>"
            let status = ContentSafetyInspector().inspectHTML(html)
            #expect(status.isEditable == !isRule)
            #expect(status.canArchiveBody)
            if isRule { #expect(HistoryBody(html, "甲\n乙").restoreHTML == html) }
            let result: [Bool] = try await runner.runWorkerJSON(workerScript: worker, operation: "inspect", payload: html)
            #expect(result == [false, isRule])
        }
        await runner.shutdownWorker()
    }

    @Test("Superscript and subscript remain readable but cannot be replaced by a lossy edit")
    func protectVerticalAlignment() async throws {
        let worker = try script("const notesApp = {};", handlers: """
        inspect: html => [hasProtectedComplexMarkup(html), hasProtectedComplexMarkup(html, true)],
        """)
        let runner = JXAScriptRunner()
        for (html, protected) in [
            ("A<sup>2</sup>", true), ("H<SUB>2</SUB>O", true),
            ("<span style='color:red; VeRtical-Align : SuPer !important;'>2</span>", true),
            ("<span STYLE=vertical-align:sub>2</span>", true),
            ("<span style='vertical&#45;align:super'>2</span>", true),
            ("<span style='vertical-align:sub! important'>2</span>", true),
            ("<span title=\" style='vertical-align:sub'\">2</span>", false),
            ("<span style='vertical-align:baseline'>2</span>", true),
            ("<a href='https://example.org/?vertical-align:super'>2</a>", false),
            ("&lt;sup&gt;2&lt;/sup&gt;", false)
        ] {
            let result: [Bool] = try await runner.runWorkerJSON(workerScript: worker, operation: "inspect", payload: html)
            #expect(result == [false, protected], "\(html)")
        }
        await runner.shutdownWorker()
    }

    @Test("Verified writes keep explicit inline styles and links on the same text ranges")
    func inlineReadbackRanges() async throws {
        let worker = try script("const notesApp = {};", handlers: #"""
        check: pair => confirmSavedBody({
          body: () => pair[1], plaintext: () => pair[2], modificationDate: () => new Date(3000)
        }, pair[0]),
        """#)
        let runner = JXAScriptRunner()
        func check(_ submitted: String, _ saved: String, _ plain: String) async throws -> AppleNotesTimestampDTO {
            try await runner.runWorkerJSON(workerScript: worker, operation: "check", payload: [submitted, saved, plain])
        }
        let a = "<a href='https://example.org'>A</a>"
        for (source, saved, plain) in [
            ("<div><b>AA</b></div>", "<div>AA</div>", "AA"),
            ("<div>\(a)A</div>", "<div>A\(a)</div>", "AA"),
            ("<b>A</b>A", "A<strong>A</strong>", "AA"),
            ("<b>A</b>A", "<span title=\" style='font-weight:bold'\">A</span>A", "AA"),
            ("<span style='font-weight:700'>A</span>A", "AA", "AA"),
            ("<span style='font-weight:700!important;font-weight:400'>A</span>A", "AA", "AA"),
            ("<span style='font&#45;weight:700'>A</span>A", "AA", "AA"),
            ("<b>AA</b>", "<b>A<span style='font-weight:normal'>A</span></b>", "AA"),
            ("<b>AA</b>", "<span style='font-weight:normal!important;font-weight:700'>AA</span>", "AA"),
            ("<s>AA</s>", "<span style='text-decoration:line-through;text-decoration:none'>AA</span>", "AA"),
            ("<u>AA</u>", "<span style='text-decoration-line:underline;text-decoration:none'>AA</span>", "AA"),
            ("<s>AA</s>", "<s style='TEXT-DECORATION-LINE: NONE'>AA</s>", "AA"),
            ("<u>AA</u>", "<u style='text-decoration:none ! IMPORTANT;text-decoration-line:underline'>AA</u>", "AA"),
            ("<u>AA</u>", "<u style='text-decoration:line-through'>AA</u>", "AA"),
            ("A<sup>2</sup>", "A2", "A2"),
            ("A<sub>2</sub>", "A2", "A2"),
            ("A<sup>2</sup>", "A<sub>2</sub>", "A2"),
            ("A<span style='vertical-align:super'>2</span>", "A2", "A2"),
            ("A2", "A<sup>2</sup>", "A2"),
            ("<div>甲</div><hr><div>乙</div>", "<div>甲</div><div>乙</div>", "甲\n乙"),
            ("A<hr/>A", "AA<hr>", "AA"),
            ("AA", "A<hr>A", "AA"),
            ("<b>AA</b>", "<b>A</b>A", "AA"),
            ("<b><i>AA</i></b>", "<strong>A<em>A</em></strong>", "AA"),
            ("<div>A</div><div>\(a)</div>", "<div>\(a)</div><div>A</div>", "A\nA"),
            ("<i>&gt;</i>&gt;", "&amp;gt;<i>&amp;gt;</i>", ">>"),
            ("<u><s>甲乙</s></u>", "<u>甲<s>乙</s></u>", "甲乙"),
            ("<u>甲</u><s>甲</s>", "<s>甲</s><u>甲</u>", "甲甲"),
            ("<u>A</u>", "A", "A"), ("<s>A</s>", "A", "A"), ("<code>A</code>", "A", "A")
        ] {
            await #expect(throws: NoteBackendError.self, "\(source) → \(saved)") { try await check(source, saved, plain) }
        }
        for (source, saved, plain) in [
            ("<b>AA</b>", "<div><strong>A</strong><b>A</b></div>\n", "AA\n"),
            ("<i><s>A</s></i>", "<del><em>A</em></del>", "A"),
            ("<b><i>AA</i></b>", "<span style='font-weight:700; FONT-STYLE:italic !important'>AA</span>", "AA"),
            ("<span style='font-weight:bold;font-style:italic'>AA</span>", "<em><strong>AA</strong></em>", "AA"),
            ("<b>AA</b>", "<span style='font-weight:700!important;font-weight:400'>AA</span>", "AA"),
            ("A<sup>2</sup>", "A<span style='vertical-align:super'>2</span>", "A2"),
            ("<div>甲</div><hr><div>乙</div>", "<div>甲</div><HR /><div>乙</div>", "甲\n乙"),
            ("A<span style='vertical&#45;align:sub'>2</span>", "A<sub>2</sub>", "A2"),
            ("<u><s>中文 A</s></u>", "<span style='text-decoration:line-through underline'>中文 A</span>", "中文 A"),
            ("<s><u>A</u></s>", "<span style='text-decoration:underline line-through'>A</span>", "A"),
            ("<s>A</s>", "<span style='text-decoration:line-through'><u style='text-decoration:none'>A</u></span>", "A"),
            ("<u>A</u>", "<span style='text-decoration-line:UNDERLINE!important;text-decoration:none'>A</span>", "A"),
            ("<s>A</s>", "<span style='text-decoration:none!important;text-decoration-line:line-through!important'>A</span>", "A"),
            ("<s style='text-decoration:none'>A</s>", "A", "A"),
            ("<a href='notes:1'><b>&gt;</b></a>", "<a href='notes:1'><b>&amp;<span>gt;</span></b></a>", ">"),
            ("<code>A</code>", "<tt>A</tt>", "A"),
            ("<ol><li><i>AA</i></li></ol>", "<ol>\n<li><em>AA</em></li>\n</ol>\n", "\t1\tAA\n"),
            ("é\(a)", "e\u{301}<a href='https://example.org/'><b>A</b></a>", "éA"),
            ("<b>&gt;</b>\(a)", "<strong>&amp;gt;</strong>\(a)", ">A"),
            ("<div><b>甲 乙</b></div>", "<div><b>甲</b>&nbsp;<strong>乙</strong></div>", "甲 乙")
        ] {
            #expect(try await check(source, saved, plain).htmlBody == saved)
        }
        await runner.shutdownWorker()
    }

    @Test("A cold worker recognizes a localized trash folder before listing folders")
    func coldDelete() async throws {
        let worker = try script(#"""
        let deleted = false, lookups = 0;
        const mockBundle = () => ({
          isNil: () => false,
          localizedStringForKeyValueTable: () => { lookups++; return $('Nedávno smazané'); }
        });
        const note = {
          id: () => 'note', passwordProtected: () => true, modificationDate: () => new Date(2000),
          container: () => ({
            id: () => deleted ? 'trash' : 'work',
            name: () => deleted ? 'Nedávno smazané' : 'work'
          })
        };
        const notesApp = {
          notes: { byId: () => note, whose: () => () => [note] },
          delete: () => { if (deleted) throw new Error('unexpected second delete'); deleted = true; }
        };
        """#, handlers: "lookups: () => lookups,")
            .replacing("$.NSBundle.bundleWithPath(bundlePaths[i])", with: "mockBundle()")
        let runner = JXAScriptRunner()
        func remove() async throws {
            try await runner.runWorkerVoid(
                workerScript: worker, operation: "deleteNote",
                payload: DeleteNoteRequestPayload(noteID: "note", folderID: "work", expectedModifiedAtMs: 2000,
                                                  expectedHTMLBody: nil, expectedLocked: true)
            )
        }
        try await remove()
        await #expect(throws: NoteBackendError.noteNotFound(NoteID("note"))) { try await remove() }
        let count: Int = try await runner.runWorkerJSON(
            workerScript: worker, operation: "lookups", payload: EmptyScriptPayload()
        )
        #expect(count == 2)
        await runner.shutdownWorker()
    }

    @Test("The delete worker never reads locked text or trusts a stale lock or missing timestamp")
    func lockedDeletionGuard() async throws {
        let worker = try script(#"""
        const calls = [];
        const removed = new Set();
        function lookup(id) {
          if (removed.has(id)) return null;
          let locks = 0, dates = 0;
          return {
            id: () => id, name: () => 'Locked', container: () => ({id: () => 'folder'}),
            passwordProtected: () => id !== 'unlocked' && (id !== 'changed' || ++locks === 1),
            modificationDate: () => new Date(id === 'redated' && ++dates > 1 ? 3000 : 2000),
            body: () => { calls.push('body'); return ''; },
            plaintext: () => { calls.push('text'); return ''; }
          };
        }
        const notesApp = {
          notes: {byId: lookup, whose: () => () => []},
          delete: note => { calls.push(note.id()); removed.add(note.id()); }
        };
        """#, handlers: "calls: () => calls,")
        let runner = JXAScriptRunner()
        func remove(_ id: String) async throws {
            try await runner.runWorkerVoid(workerScript: worker, operation: "deleteNote",
                payload: DeleteNoteRequestPayload(noteID: id, folderID: id == "moved" ? "other" : "folder",
                    expectedModifiedAtMs: id == "undated" ? nil : 2000, expectedHTMLBody: id == "empty" ? "" : nil,
                    expectedLocked: id != "empty"))
        }
        for id in ["moved", "unlocked", "changed", "redated", "undated", "empty"] {
            await #expect(throws: NoteBackendError.self) { try await remove(id) }
        }
        try await remove("locked")
        let calls: [String] = try await runner.runWorkerJSON(
            workerScript: worker, operation: "calls", payload: EmptyScriptPayload())
        #expect(calls == ["locked"])
        await runner.shutdownWorker()
    }

    @Test("Delete and archive require a stable destination and verified outcome with no replay")
    func destructiveScope() async throws {
        let worker = try script(#"""
        const calls = [];
        const locations = {moved:'other'};
        function lookup(id) {
          if (locations[id] === 'absent') return null;
          if (locations[id] === 'unknown') throw {message:'busy', errorNumber:-10000};
          let read = false;
          return {
            id: () => id, name: () => '测试', passwordProtected: () => false,
            container: () => ({
              id: () => locations[id] || 'folder',
              name: () => locations[id] === 'trash' ? '最近删除' : '测试'
            }),
            modificationDate: () => new Date(2000),
            plaintext: () => '旧',
            body: () => {
              const changed = id === 'revised' || (id === 'racing' && read);
              read = true;
              return changed ? '<div>新内容</div>' : '<div>旧</div>';
            },
            attachments: []
          };
        }
        const notesApp = {
          notes: { byId: lookup, whose: filter => () => {
            const note = lookup(filter.id);
            return note ? [note] : [];
          } },
          folders: { byId: id => {
            let resolved = false;
            return {
              id: () => resolved && id === 'retargeted' ? 'other' : id,
              name: () => { resolved = true; return '目标'; }
            };
          } },
          move: (note, target) => {
            const id = note.id();
            calls.push('move-' + id);
            if (id === 'ignored') return;
            locations[id] = id === 'redirected' ? 'other' : id === 'lost' ? 'absent' : target.to.id();
          },
          delete: note => {
            const id = note.id();
            calls.push('delete-' + id);
            if (id === 'ignored') return;
            locations[id] = id === 'trash' || id === 'unknown' ? id : 'absent';
            if (id === 'uncertain') throw {message:'timeout', errorNumber:-10000};
          }
        };
        """#, handlers: "calls: () => calls, locations: () => locations,")
        let runner = JXAScriptRunner()
        func remove(_ id: String) async throws {
            try await runner.runWorkerVoid(
                workerScript: worker, operation: "deleteNote",
                payload: DeleteNoteRequestPayload(noteID: id, folderID: "folder", expectedModifiedAtMs: 2000,
                                                  expectedHTMLBody: "<div>旧</div>")
            )
        }
        func archive(_ id: String, to destination: String = "archive") async throws {
            try await runner.runWorkerVoid(
                workerScript: worker, operation: "moveNote",
                payload: MoveNoteRequestPayload(noteID: id, destinationFolderID: destination, folderID: "folder")
            )
        }
        for id in ["revised", "racing"] {
            let conflict = NoteBackendError.conflictDetected(NoteID(id), remoteModifiedAt: Date(timeIntervalSince1970: 2))
            await #expect(throws: conflict) {
                try await remove(id)
            }
        }
        for id in ["moved", "uncertain", "ignored", "unknown"] {
            await #expect(throws: NoteBackendError.self, "delete \(id)") { try await remove(id) }
        }
        for id in ["moved", "ignored", "redirected", "lost"] {
            await #expect(throws: NoteBackendError.self, "archive \(id)") { try await archive(id) }
        }
        await #expect(throws: NoteBackendError.self) { try await archive("unsafe", to: "retargeted") }
        try await remove("original")
        try await remove("trash")
        try await archive("filed")
        let calls: [String] = try await runner.runWorkerJSON(
            workerScript: worker, operation: "calls", payload: EmptyScriptPayload()
        )
        #expect(calls == ["delete-uncertain", "delete-ignored", "delete-unknown",
                          "move-ignored", "move-redirected", "move-lost", "delete-original", "delete-trash", "move-filed"])
        let locations: [String: String] = try await runner.runWorkerJSON(
            workerScript: worker, operation: "locations", payload: EmptyScriptPayload()
        )
        #expect(locations["original"] == "absent" && locations["trash"] == "trash")
        #expect(locations["filed"] == "archive" && locations["unsafe"] == nil && locations["racing"] == nil)
        await runner.shutdownWorker()
    }

    @Test("Malformed JSON cannot leak raw notes or acknowledge a subsequent request")
    func workerCorruption() async throws {
        let worker = try script("const notesApp = {};", handlers: #"""
        malformed: () => 'private-note-content',
        duplicate: () => {
          _writeResponse({ok:true, data:'first'});
          return 'unexpected';
        },
        echo: value => value,
        """#)
        let runner = JXAScriptRunner()
        do {
            let _: Int = try await runner.runWorkerJSON(
                workerScript: worker, operation: "malformed", payload: EmptyScriptPayload()
            )
            Issue.record("Unexpected success")
        } catch NoteBackendError.scriptExecutionFailed(let message) {
            #expect(!message.text.contains("private-note-content"))
        }
        _ = try? await runner.runWorkerJSON(
            workerScript: worker, operation: "duplicate", payload: EmptyScriptPayload()
        ) as String
        try await Task.sleep(for: .milliseconds(60))
        let received: String = try await runner.runWorkerJSON(
            workerScript: worker, operation: "echo", payload: "new request"
        )
        #expect(received == "new request")
        await runner.shutdownWorker()
    }

    @Test("Created notes use a verified canonical first revision, including empty notes")
    func createdRevision() async throws {
        let worker = try script(#"""
        const calls = [];
        const notesApp = {
          folders: {byId: id => {
            let resolved = false;
            return {
              id: () => resolved && id === 'retargeted' ? 'other' : id,
              name: () => { resolved = true; return 'test'; }
            };
          }},
          make: options => {
            calls.push(options.at.id());
            let read = false;
            return {
              id: () => 'created',
              plaintext: () => options.withProperties.body === '<div><br></div>' ? '' : '01. 开头\n8. 内容\n1. 末尾',
              container: () => options.at.id() === 'moved' ? {id: () => 'elsewhere'} : options.at,
              body: () => {
                if (options.at.id() === 'truncated') return '<div><br></div>';
                if (options.at.id() === 'failed') throw {message:'busy', errorNumber:-10000};
                if (options.at.id() === 'racing' && read) return '<div>另一台设备</div>';
                read = true;
                return '<div>' + options.withProperties.body + '</div>';
              },
              modificationDate: () => new Date(options.at.id() === 'undated' ? 0 : 3000)
            };
          }
        };
        """#, handlers: "calls: () => calls,")
        let runner = JXAScriptRunner()
        func create(_ id: String, _ html: String) async throws -> AppleNotesSummaryDTO {
            try await runner.runWorkerJSON(
                workerScript: worker, operation: "createNote",
                payload: CreateNoteRequestPayload(folderID: id, htmlBody: html), allowCrashRetry: false
            )
        }
        let html = "<div>01. 开头</div><div>8. 内容</div><ol><li>末尾</li></ol>"
        for id in ["truncated", "failed", "undated", "moved", "racing", "retargeted"] {
            await #expect(throws: NoteBackendError.self, "\(id)") { try await create(id, html) }
        }
        let created = try await create("ok", html)
        #expect(created.htmlBody == "<div>" + html + "</div>")
        #expect(created.snippet == "8. 内容 1. 末尾")
        let blank = try await create("ok", "<div><br></div>")
        #expect(blank.modifiedAtMs == 3000)
        #expect(blank.snippet.isEmpty)
        let calls: [String] = try await runner.runWorkerJSON(
            workerScript: worker, operation: "calls", payload: EmptyScriptPayload()
        )
        #expect(calls == ["truncated", "failed", "undated", "moved", "racing", "ok", "ok"])
        await runner.shutdownWorker()
    }

    @Test("A timed-out mutation is not replayed and the next request gets a fresh worker")
    func interruptedWorker() async throws {
        let worker = try script("const notesApp = {}; let requests = 0;", handlers: """
        count: () => ++requests,
        slow: () => { $.NSThread.sleepForTimeInterval(2); return true; },
        reject: () => false,
        """)
        let runner = JXAScriptRunner()
        func count() async throws -> Int {
            try await runner.runWorkerJSON(workerScript: worker, operation: "count", payload: EmptyScriptPayload())
        }
        #expect(try await count() == 1)
        #expect(try await count() == 2)
        await #expect(throws: NoteBackendError.self) {
            try await runner.runWorkerVoid(
                workerScript: worker, operation: "reject", payload: EmptyScriptPayload()
            )
        }
        await #expect(throws: NoteBackendError.self) {
            try await runner.runWorkerVoid(
                workerScript: worker, operation: "slow", payload: EmptyScriptPayload(), timeout: .milliseconds(100)
            )
        }
        #expect(try await count() == 1)
        await runner.shutdownWorker()
    }

    @Test("Multi-chunk request and reply framing preserves Unicode and never consumes the next line")
    func largeUnicodePayload() async throws {
        let worker = try script("const notesApp = {};", handlers: "echo: value => value,")
        let runner = JXAScriptRunner()
        for size in [16, 131_072, 15, 100_000, 4] {
            let text = String(repeating: "🚀\n测试é", count: size)
            let echoed: String = try await runner.runWorkerJSON(workerScript: worker, operation: "echo", payload: text)
            #expect(echoed.utf8.elementsEqual(text.utf8))
        }
        await runner.shutdownWorker()
    }

    @Test("A delayed acknowledgement cannot confirm another mutation")
    func wrongOperation() async throws {
        let worker = try script("const notesApp = {};", handlers: "mutate: () => true,")
            .replacing("requestID: requestID, ok: true", with: "requestID: 'previous', ok: true")
        let runner = JXAScriptRunner()
        await #expect(throws: NoteBackendError.self) {
            try await runner.runWorkerVoid(workerScript: worker, operation: "mutate", payload: EmptyScriptPayload())
        }
        await runner.shutdownWorker()
    }

    @Test("The workspace list must not accept changed account or folder membership as a deletion")
    func stableWorkspaceListing() async throws {
        let worker = try script(#"""
        let mode, changed;
        const sub = {id: () => 'sub', name: () => 'child', folders: () => [], notes: []};
        const root = {
          id: () => 'root', name: () => 'main', notes: [],
          container: () => ({ id: () => 'a' }),
          folders: () => {
            changed = true;
            if (mode === 'null') return null;
            if (mode === 'partial') return {};
            return [sub];
          }
        };
        const folders = () => mode === 'fallback' && changed ? [] : [root];
        const account = {id: () => 'a', name: () => 'test', folders: folders, defaultFolder: () => root};
        const notesApp = {
          accounts: () => mode === 'account' && changed ? [] : [account]
        };
        """#, handlers: #"""
        enumerate: value => {
          mode = value; changed = false;
          if (mode === 'fallback') delete folders.id;
          else folders.id = () => mode === 'bulk' && changed ? ['changed'] : ['root'];
          return handleFetchFolders();
        },
        """#)
        let runner = JXAScriptRunner()
        func read(_ mode: String) async throws -> [AppleNotesFolderDTO] {
            try await runner.runWorkerJSON(workerScript: worker, operation: "enumerate", payload: mode)
        }
        for mode in ["partial", "null", "bulk", "fallback", "account"] {
            await #expect(throws: NoteBackendError.self, "\(mode)") { try await read(mode) }
        }
        #expect(try await read("valid").map(\.id) == ["root", "sub"])
        await runner.shutdownWorker()
    }

    @Test("Writes detect retargeting, protection changes and same-second edits before and after the mutation")
    func retargetedWrite() async throws {
        let worker = try script(#"""
        const calls = [];
        const notesApp = {notes: {byId: id => {
          let switched = false, written = false;
          let html = '<div>原文</div>';
          return {
            id: () => switched && id === 'changed' ? 'wrong' : id,
            passwordProtected: () => switched && id === 'locked',
            get attachments() { return switched && id === 'attached' ? [1] : []; },
            container: () => ({id: () => switched && id === 'moved' ? 'other' : 'folder', name: () => 'test'}),
            modificationDate: () => {
              if (switched && (written ? id === 'readback' : id === 'racing')) html = '<div>外部编辑</div>';
              return new Date(switched && id === 'newer' ? 3000 : 2000);
            },
            plaintext: () => written ? '已修改' : '原文',
            get body() { return () => { switched = true; return html; }; },
            set body(value) { calls.push(id); html = value; written = true; }
          };
        }}};
        """#, handlers: "calls: () => calls,")
        let runner = JXAScriptRunner()
        func write(_ id: String) async throws -> AppleNotesTimestampDTO {
            try await runner.runWorkerJSON(workerScript: worker, operation: "updateNoteBody",
                payload: UpdateNoteRequestPayload(noteID: id, htmlBody: "<div>已修改</div>",
                    expectedModifiedAtMs: 2000, expectedHTMLBody: "<div>原文</div>", folderID: "folder"),
                allowCrashRetry: false)
        }
        for id in ["changed", "moved", "locked", "attached", "newer"] {
            await #expect(throws: NoteBackendError.self) { try await write(id) }
        }
        let conflict = NoteBackendError.conflictDetected(NoteID("racing"), remoteModifiedAt: Date(timeIntervalSince1970: 2))
        await #expect(throws: conflict) {
            try await write("racing")
        }
        await #expect(throws: NoteBackendError.self) { try await write("readback") }
        #expect(try await write("valid").htmlBody == "<div>已修改</div>")
        let calls: [String] = try await runner.runWorkerJSON(
            workerScript: worker, operation: "calls", payload: EmptyScriptPayload())
        #expect(calls == ["readback", "valid"])
        await runner.shutdownWorker()
    }

    @Test("Readback preserves intentional blank paragraphs and indentation through wrapper changes")
    func significantSpacing() async throws {
        let worker = try script("const notesApp = {};", handlers: #"""
        check: pair => confirmSavedBody({
          body: () => pair[1], plaintext: () => pair[2], modificationDate: () => new Date(3000)
        }, pair[0]),
        """#)
        let runner = JXAScriptRunner()
        func check(_ expected: String, _ saved: String) async throws -> AppleNotesTimestampDTO {
            try await runner.runWorkerJSON(workerScript: worker, operation: "check", payload: [expected, saved, AppleNotesHTMLCodec.historyText(in: saved).text])
        }
        let title = "<div><h1>说明</h1></div>"
        let line = "<div>&nbsp;&nbsp;let n = 1</div>"
        let spaced = title + "<div><br></div>" + line
        for lost in [title + line, spaced.replacing("&nbsp;", with: ""), title + "<div>let n = 1</div>"] {
            await #expect(throws: NoteBackendError.self) { try await check(spaced, lost) }
        }
        let wrapped = "<h1>说明</h1>\n<div><br/></div>\n<div>&#160;&#160;let n = 1</div>"
        #expect(try await check(spaced, wrapped).htmlBody == wrapped)
        _ = try await check("<div>上</div><div>下</div>", "<div>上<br>下</div>")
        _ = try await check("<div><br></div>", "")
        await runner.shutdownWorker()
    }

    @Test("Folder listing rejects unreadable rows and per-note fallback still handles genuine empty folders")
    func folderEnumeration() async throws {
        let worker = try script(#"""
        const notesApp = {
          accounts: () => [{
            folders: () => [
              {id: () => 'good', name: () => 'test', folders: () => []},
              {id: () => { throw new Error('temporarily unavailable'); }}
            ]
          }],
          folders: {byId: id => {
            const notes = () => id === 'empty' ? [] : [{
              id: () => 'note', modificationDate: () => new Date(2000), creationDate: () => new Date(1000),
              passwordProtected: () => false, name: () => 'title', plaintext: () => 'title\nsnippet'
            }];
            Object.defineProperty(notes, 'length', {value:id === 'one' ? 1 : 0});
            return { id: () => id, name: () => 'test', notes: notes };
          }}
        };
        """#)
        let runner = JXAScriptRunner()
        await #expect(throws: NoteBackendError.self) {
            let _: [AppleNotesFolderDTO] = try await runner.runWorkerJSON(
                workerScript: worker, operation: "fetchFolders", payload: EmptyScriptPayload()
            )
        }
        func rows(_ folder: String) async throws -> [AppleNotesSummaryDTO] {
            try await runner.runWorkerJSON(workerScript: worker, operation: "fetchNoteSummaries",
                                           payload: FolderRequestPayload(folderID: folder))
        }
        #expect(try await rows("empty").isEmpty)
        #expect(try await rows("one").first?.snippet == "snippet")
        await #expect(throws: NoteBackendError.self) { try await rows("inconsistent") }
        await runner.shutdownWorker()
    }

    @Test("Lossy spaces and nested list blocks stop before either Apple Event")
    func losslessImport() async throws {
        let worker = try script(#"""
        let writes = 0;
        const folder = {id: () => 'folder', name: () => '本机'};
        const notesApp = {
            notes: {byId: id => ({
                id: () => id, container: () => folder, passwordProtected: () => false,
                attachments: [], modificationDate: () => new Date(2000),
                plaintext: () => '原文', get body() { return () => '<div>原文</div>'; },
                set body(value) { writes++; }
            })},
            folders: {byId: () => folder},
            make: () => { writes++; throw new Error('unexpected creation'); }
        };
        """#, handlers: "writes: () => writes, prepare: bodyForNotes,")
        let runner = JXAScriptRunner()
        for html in ["<div>\u{feff}</div>", "<div>甲\u{c}乙</div>", "<div>&#xFEFF;</div>",
                     "<div>甲&#12;乙</div>", "<div>甲\u{a0}乙\u{feff}</div>",
                     "<ul><li><blockquote>甲<br>乙</blockquote></li></ul>", "<ol><li><h2>标题</h2></li></ol>"] {
            await #expect(throws: NoteBackendError.self) {
                try await runner.runWorkerVoid(workerScript: worker, operation: "updateNoteBody",
                    payload: UpdateNoteRequestPayload(noteID: "note", htmlBody: html, expectedModifiedAtMs: 2000,
                        expectedHTMLBody: "<div>原文</div>", folderID: "folder"))
            }
            await #expect(throws: NoteBackendError.self) {
                try await runner.runWorkerVoid(workerScript: worker, operation: "createNote",
                    payload: CreateNoteRequestPayload(folderID: "folder", htmlBody: html))
            }
        }
        let writes: Int = try await runner.runWorkerJSON(workerScript: worker, operation: "writes", payload: EmptyScriptPayload())
        #expect(writes == 0)
        func prepare(_ html: String) async throws -> String {
            try await runner.runWorkerJSON(workerScript: worker, operation: "prepare", payload: html)
        }
        for value in ["甲\u{200b}乙", "a  b", "  开头", "结尾 ", "A\tB"] {
            let actual = try await prepare("<div>\(value)</div>\n")
            #expect(actual == "<div><span style=\"white-space:pre-wrap\">\(value)</span></div>\n")
            #expect(try await prepare(actual) == actual)
        }
        let link = #"<a href="https://example.org/?n=&#160;">字面量 &amp;#160;</a>"#
        #expect(try await prepare(link) == link)
        let span = #"<span style="white-space:pre-wrap">"#
        #expect(try await prepare("<div>A&Tab;B</div>") == "<div>\(span)A&Tab;B</span></div>")
        let head = "<head><style>.tag::before { content: '\u{a0}' }</style></head>"
        #expect(try await prepare(head + "<div>A\u{a0}B</div>") == head + "<div>A B</div>")
        for token in ["\u{a0}", "&#160;", "&#xA0;", "&#X00a0;", "&#0160;", "&NonBreakingSpace;"] {
            #expect(try await prepare("<div>甲\(token)乙</div>") == "<div>甲 乙</div>")
            let padded = "<div>\(span) 甲  乙 </span></div>"
            let value = "<div>\(token)甲 \(token)乙\(token)</div>"
            #expect(try await prepare(value) == padded)
            #expect(try await prepare(padded) == padded)
        }
        let rich = "<a href='https://example.org/?q=&#160;' title='a\u{a0}b'>A\u{a0}B</a><!--&#160;-->&amp;#160;&amp;NonBreakingSpace;"
        #expect(try await prepare(rich) == rich.replacing("A\u{a0}B", with: "A B"))
        #expect(try await prepare("<ol><li><div>甲&#160;乙</div></li></ol>") == "<ol><li>甲 乙</li></ol>")
        for scalar in ["\u{202f}", "\u{3000}", "\u{2007}", "\u{200d}", "\u{200c}", "\u{2060}", "\u{fe0f}", "\u{ad}"] {
            let html = "<div>甲\(scalar)乙</div>"
            #expect(try await prepare(html).sameUTF8(as: html))
        }
        for tag in ["div", "p"] {
            let body = "<b>甲</b><br><i>乙</i>"
            let wrapped = "<ol><li><\(tag)>\(body)</\(tag)></li></ol>"
            #expect(try await prepare(wrapped) == "<ol><li>\(body)</li></ol>")
        }
        await runner.shutdownWorker()
    }

    @Test("Notes normalizes nonbreaking spaces only on submission, never on a prior revision")
    func normalizedSpaceReceipt() async throws {
        let worker = try script(#"""
        const folder = {id: () => 'f', name: () => 'mock'};
        let html, text, writes, mode;
        function accept(value) {
          ++writes;
          html = value;
          text = mode === 'lost' ? 'AB' : mode === 'second' ? 'next' : 'A B';
        }
        const note = { id: () => 'n', container: () => folder, name: () => text,
          passwordProtected: () => false, attachments: [], modificationDate: () => new Date(2000),
          plaintext: () => text, get body() { return () => html; }, set body(value) { accept(value); }
        };
        const notesApp = { folders: {byId: () => folder}, notes: {byId: () => note},
          make: args => { accept(args.withProperties.body); return note; }
        };
        """#, handlers: #"""
        run: action => {
          mode = action; writes = 0;
          html = '<div>old</div>'; text = 'old';
          const data = {folderID:'f', noteID:'n', expectedModifiedAtMs:2000, expectedHTMLBody:html,
                        expectedPlainText:text, htmlBody:'<div>A\u00a0B</div>'};
          if (mode === 'append') data.expectedAppendText = 'A\u00a0B';
          if (mode === 'missing') data.expectedAppendText = 'A\u00a0B!';
          if (mode === 'conflict') {
            data.expectedHTMLBody = html = '<div>A B</div>';
            data.expectedPlainText = 'A B'; text = 'A\u00a0B';
          }
          try {
            const first = mode === 'create' ? handleCreateNote(data) : handleUpdateNoteBody(data);
            if (first.htmlBody !== '<div>A B</div>' || first.plainText !== 'A B') return 'wrong receipt';
            if (mode === 'repeat') {
              mode = 'second';
              handleUpdateNoteBody({...data, expectedHTMLBody:first.htmlBody, expectedPlainText:first.plainText,
                                    htmlBody:'<div>next</div>'});
            }
            return 'ok/' + writes;
          } catch(e) {return 'blocked/' + writes;}
        },
        """#)
        let runner = JXAScriptRunner()
        for (mode, expected) in [("create", "ok/1"), ("append", "ok/1"), ("repeat", "ok/2"),
                                 ("missing", "blocked/0"), ("conflict", "blocked/0"), ("lost", "blocked/1")] {
            let actual: String = try await runner.runWorkerJSON(workerScript: worker, operation: "run",
                                                               payload: mode, allowCrashRetry: false)
            #expect(actual == expected, "\(mode)")
        }
        await runner.shutdownWorker()
    }

    @Test("Only the submitted copy may change spacing when recovering a flattened quote")
    func quotedSpacing() {
        let original = "<blockquote><div>32\u{a0}GB</div></blockquote>"
        let date = Date()
        for text in ["32 GB", "32\u{a0}GB", "32GB", "32  GB", "32\u{202F}GB"] {
            let saved = "<div>\(text)</div>"
            let layout = AppleNotesHTMLCodec.quoteLayout(submitted: original, saved: saved, text: text, modifiedAt: date)
            if text == "32 GB" || text == "32\u{a0}GB" {
                #expect(layout?.indices == [0])
            } else {
                #expect(layout == nil)
            }
        }
    }

    @Test("Identify the first unsupported space without treating other spacing as unsafe")
    func unsupportedDraftSpaces() {
        var draft = ConflictedNoteDraft(noteID: NoteID("test"), localHTMLBody: "", localPlainText: "",
                                        title: "", snippet: "", remoteModifiedAt: .now)
        draft.localPlainText = "主标题\n🧭\u{200b}\t  文字  &nbsp;"
        #expect(draft.unsupportedCharacterName == nil)
        draft.localPlainText += "\u{a0}GB"
        #expect(draft.unsupportedCharacterName == nil)
        draft.localPlainText += "\u{feff}正文"
        #expect(draft.unsupportedCharacterName == expectedCopy("零宽不换行空格", "zero-width nonbreaking space"))
        draft.localPlainText = "文\u{c}字"
        #expect(draft.unsupportedCharacterName == expectedCopy("换页符", "form feed"))
    }

    @Test("Ambiguous Notes references require matching plaintext on both sides of the write")
    func referenceRoundTrip() async throws {
        let worker = try script(#"""
        let html, plain, output, writes;
        const notesApp = { notes: { byId: id => ({
          id: () => id, container: () => ({ id: () => 'folder', name: () => '测试' }),
          passwordProtected: () => false, attachments: [], modificationDate: () => new Date(2000),
          plaintext: () => plain, get body() { return () => html; },
          set body(value) {
            writes++;
            [html, plain] = writes === 1 ? output : [value, '继续'];
          }
        })}};
        """#, handlers: #"""
        seed: values => {
          [html, plain] = values;
          output = values.slice(2); writes = 0;
          return true;
        },
        count: () => writes,
        confirmSpace: () => confirmSavedBody(notesApp.notes.byId('note'), '<div>&#160;</div>'),
        """#)
        let runner = JXAScriptRunner()
        let empty = "<div><br></div>", symbol = "<div>&#62;</div>", next = "<div>继续</div>"
        func seed(_ saved: String, _ text: String, original: String = "<div><br></div>", plain: String = "") async throws {
            try await runner.runWorkerVoid(workerScript: worker, operation: "seed", payload: [original, plain, saved, text])
        }
        func write(_ html: String, from body: String, text: String) async throws -> AppleNotesTimestampDTO {
            try await runner.runWorkerJSON(
                workerScript: worker, operation: "updateNoteBody",
                payload: UpdateNoteRequestPayload(noteID: "note", htmlBody: html, expectedModifiedAtMs: 2000,
                    expectedHTMLBody: body, folderID: "folder", expectedPlainText: text), allowCrashRetry: false
            )
        }
        for (submitted, saved, plain) in [
            ("<div>尾部</div>", "<div>尾部<br></div>\n", "尾部\n"),
            (symbol, "<div>&gt</div>", ">"),
            ("<a href='notes:1'>&gt;</a>&amp;gt;", "<a href='notes:1'>&amp;gt;</a>&amp;gt;", ">&gt;"),
            ("&gt;<a href='notes:1'>&amp;gt;</a>", "&amp;gt;<a href='notes:1'>&amp;gt;</a>", ">&gt;"),
            ("<div>&#62;;</div>", "<div>&gt;</div>\n", ">;\n"),
            ("<div>&lt;imes;&gt;cc;</div>", "<div>&ltimes;&gtcc;</div>\n", "<imes;>cc;\n"),
            ("<ul><li>&#62;;</li><li>&amp;;</li></ul>", "<ul>\n<li>&gt;</li>\n<li>&amp;</li>\n</ul>\n", ">;\n&;\n"),
            ("<a href='notes:1'>&#62;;</a>", "<a href='notes:1'>&gt;</a>", ">;"),
            ("<div><br></div><div><br></div>", "<div>&amp;NewLine;</div>", "\n"),
            ("<div>\t</div>", "<div>&Tab</div>", "\t"),
            (symbol, "<div>&amp;gt;</div>", ">"),
            (symbol, "<div>&#62</div>", ">"),
            (symbol, "<div>&amp;#x3E;</div>", ">"),
            ("<a href='notes:1'>&gt;</a>", "<a href='notes:1'>&gt</a>", ">"),
            ("<div>甲&amp;gt; &gt;乙</div>", "<div>甲&amp;gt; &amp;gt乙</div>", "甲&gt; >乙"),
            ("<div>&amp;gt</div>", "<div>&amp;gt</div>", "&gt")
        ] {
            try await seed(saved, plain)
            let revision = try await write(submitted, from: empty, text: "")
            let raw = try #require(revision.htmlBody)
            #expect(revision.plainText == plain)
            #expect(raw == saved)
            let content: AppleNotesContentDTO = try await runner.runWorkerJSON(
                workerScript: worker, operation: "fetchNoteContent",
                payload: NoteIDRequestPayload(noteID: "note", folderID: "folder"))
            #expect(content.plainText == plain)
            #expect(content.htmlBody == saved)
            #expect(try await write(next, from: raw, text: plain).htmlBody == next)
        }
        for (submitted, saved, plain) in [
            ("<ul><li>&gt;</li></ul>", "<ul><li>&amp;gt;</li></ul>", "\t•\t&gt;\n"),
            (symbol, "<div>&gt</div>", "&gt"),
            ("<a href='notes:1'>&gt;</a>&amp;gt;", "&amp;gt;<a href='notes:1'>&amp;gt;</a>", ">&gt;"),
            ("<div>1. 甲</div>", "<ol><li>甲</li></ol>", "甲\n"),
            ("<div>• 甲</div>", "<ul><li>甲</li></ul>", "甲\n"),
            (symbol, "<div>&gt;</div>", ">;"),
            ("<div>&#62;;</div>", "<div>&gt;</div>", ">"),
            ("<div>&#62;;</div>", "<div>&gt;</div>", ">;尾"),
            ("<div>&amp;gt</div>", "<div>&gt</div>", ">"),
            ("<div>&amp;gt;</div>", "<div>&amp;gt;</div>", ">"),
            ("<a href='notes:1'>&gt;</a>", "<a href='notes:2'>&gt</a>", ">")
        ] {
            try await seed(saved, plain)
            await #expect(throws: NoteBackendError.self) { try await write(submitted, from: empty, text: "") }
        }
        // Existing ambiguous exports must remain readable, but the actual
        // Notes importer changes a newly submitted U+00A0 into a plain space.
        let spaced = "<div>&amp;nbsp;</div>"
        try await seed(next, "继续", original: spaced, plain: "\u{a0}")
        let savedSpace: AppleNotesTimestampDTO = try await runner.runWorkerJSON(
            workerScript: worker, operation: "confirmSpace", payload: EmptyScriptPayload())
        #expect(savedSpace.plainText == "\u{a0}")
        let content: AppleNotesContentDTO = try await runner.runWorkerJSON(
            workerScript: worker, operation: "fetchNoteContent",
            payload: NoteIDRequestPayload(noteID: "note", folderID: "folder"))
        #expect(content.plainText == "\u{a0}")
        #expect(content.htmlBody == spaced)
        #expect(try await write(next, from: spaced, text: "\u{a0}").htmlBody == next)

        let ambiguous = "<div>&gt;</div>"
        for (original, changed) in [(">", ">;"), (">;", ">")] {
            #expect(AppleNotesHTMLCodec.referenceBaseline(ambiguous, original) == original)
            try await seed(next, "继续", original: ambiguous, plain: changed)
            await #expect(throws: NoteBackendError.self) { try await write(next, from: ambiguous, text: original) }
            let count: Int = try await runner.runWorkerJSON(
                workerScript: worker, operation: "count", payload: EmptyScriptPayload())
            #expect(count == 0)
        }
        let stale = "<div>&amp;gt</div>"
        try await seed(next, "继续", original: stale, plain: "&gt")
        await #expect(throws: NoteBackendError.self) { try await write(next, from: stale, text: ">") }
        let writes: Int = try await runner.runWorkerJSON(
            workerScript: worker, operation: "count", payload: EmptyScriptPayload())
        #expect(writes == 0)
        await runner.shutdownWorker()
    }

    @Test("A second nonempty version cannot be displayed, overwritten, deleted, or acknowledged")
    func nonemptySplitRevision() async throws {
        let worker = try script(#"""
        const calls = [];
        const deleted = new Set();
        const folder = { id: () => 'folder', name: () => '测试' };
        const make = id => {
          let saved = id === 'created', reads = 0;
          return {
            id: () => id, container: () => folder, name: () => '标题',
            passwordProtected: () => false, attachments: [],
            modificationDate: () => new Date(2000),
            plaintext: () => {
              reads++;
              if (id === 'preError' || (id === 'postError' && saved)) throw new Error('busy');
              if (id === 'before' || id === 'remove' || (id === 'changed' && reads > 1) ||
                  (saved && (id === 'after' || id === 'created' || (id === 'afterRace' && reads > 1)))) {
                return '外部版本';
              }
              return saved ? '提交' : '原文';
            },
            get body() { return () => saved ? '<div>提交</div>' : '<div>原文</div>'; },
            set body(value) { calls.push(id); saved = true; reads = 0; }
          };
        };
        const notesApp = {
          notes: {byId: id => deleted.has(id) ? null : make(id), whose: () => () => []},
          folders: {byId: () => folder},
          make: () => { calls.push('created'); return make('created'); },
          delete: note => { calls.push(note.id()); deleted.add(note.id()); }
        };
        """#, handlers: "calls: () => calls,")
        let runner = JXAScriptRunner()
        func read(_ id: String) async throws -> AppleNotesContentDTO {
            try await runner.runWorkerJSON(workerScript: worker, operation: "fetchNoteContent",
                                           payload: NoteIDRequestPayload(noteID: id, folderID: "folder"))
        }
        func write(_ id: String) async throws -> AppleNotesTimestampDTO {
            try await runner.runWorkerJSON(workerScript: worker, operation: "updateNoteBody",
                payload: UpdateNoteRequestPayload(noteID: id, htmlBody: "<div>提交</div>",
                    expectedModifiedAtMs: 2000, expectedHTMLBody: "<div>原文</div>", folderID: "folder"),
                allowCrashRetry: false)
        }
        for id in ["before", "changed"] {
            await #expect(throws: NoteBackendError.self, "read \(id)") { try await read(id) }
        }
        #expect(try await read("stable").plainText == "原文")
        for id in ["before", "preError", "changed", "after", "afterRace", "postError"] {
            await #expect(throws: NoteBackendError.self, "write \(id)") { try await write(id) }
        }
        #expect(try await write("stable").htmlBody == "<div>提交</div>")
        await #expect(throws: NoteBackendError.self) {
            try await runner.runWorkerVoid(workerScript: worker, operation: "deleteNote",
                payload: DeleteNoteRequestPayload(noteID: "remove", folderID: "folder",
                    expectedModifiedAtMs: 2000, expectedHTMLBody: "<div>原文</div>"))
        }
        await #expect(throws: NoteBackendError.self) {
            let _: AppleNotesSummaryDTO = try await runner.runWorkerJSON(workerScript: worker, operation: "createNote",
                payload: CreateNoteRequestPayload(folderID: "folder", htmlBody: "<div>提交</div>"),
                allowCrashRetry: false)
        }
        let calls: [String] = try await runner.runWorkerJSON(
            workerScript: worker, operation: "calls", payload: EmptyScriptPayload())
        #expect(calls == ["after", "afterRace", "postError", "stable", "created"])
        await runner.shutdownWorker()
    }

    @Test("Reads tolerate wrappers and reference repairs but never changed visible text")
    func snapshotAgreement() async throws {
        let worker = try script("const notesApp = {};", handlers: #"""
        pair: p => readNoteContent({
          id: () => 'note', name: () => '', passwordProtected: () => false,
          attachments: [], modificationDate: () => new Date(1000),
          body: () => p[0], plaintext: () => p[1]
        }, {noteID: 'note'}),
        """#)
        let runner = JXAScriptRunner()
        func check(_ html: String, _ text: String) async throws -> AppleNotesContentDTO {
            try await runner.runWorkerJSON(workerScript: worker, operation: "pair", payload: [html, text])
        }
        for (html, plain) in [
            ("<div><h1>说明</h1></div>\n<div>内容&nbsp;é</div>", "说明\r\n内容 e\u{301}\r\n"),
            ("<div>甲&amp;gt; &amp;gt乙</div>", "甲&gt; >乙\n"),
            ("<ul><li>甲</li></ul><ol start='12'><li>乙</li></ol>", "\t•\t甲\n\t12\t乙\n"),
            ("<div>\n<span>&gt;</span>\n<br></div>", "> \n"),
            ("<div>甲&#13;乙</div>", "甲\r乙\n"),
            ("<div>x&nbsp;&gt</div>", "x\u{a0}>\n"),
            ("<blockquote><div><br></div></blockquote><div>☑ 任务</div>", "\n☑ 任务"),
            ("<ol start='9'><li>甲</li><li value='12'>乙</li></ol>", "9. 甲\n12. 乙"),
            ("<div>32&#160;GB</div>", "32\u{a0}GB"),
            ("<div>&amp;gt;</div>", ">"),
            ("<div>&amp;gt;</div>", "&gt;"),
            ("<div>&amp;#x3E;</div>", ">\r\n"),
            ("<div><br></div>", "\n"),
            ("<table><tr><td>内容</td></tr></table>", "只读表格的降级文本")
        ] {
            let value = try await check(html, plain)
            #expect(value.htmlBody == html && value.plainText == plain)
        }
        for (html, plain) in [
            ("<ol start='9'><li>甲</li></ol>", "\t1\t甲\n"), ("<div>• 甲</div>", "\t•\t甲\n"),
            ("<ol><li>甲<br>乙</li></ol>", "\t1\t甲乙\n"),
            ("<ol><li>甲<br><br>乙</li></ol>", "\t1\t甲\u{2028}乙\n"),
            ("<ol><li><div>甲<br>乙</div></li><li>丙</li></ol>", "\t1\t甲\n\t2\t乙\n\t2\t丙\n"),
            ("<ul><li>甲<br>乙</li></ul>", "\t•\t甲\u{2028}丙\n"),
            ("<ul><li><h1>甲</h1></li></ul>", "\t•\t甲\u{2028}\n"),
            ("<ul><li><h1><br></h1></li></ul>", "\t•\t\u{2028}\u{2028}\n"),
            ("<ul><li><blockquote>甲</blockquote></li></ul>", "\t•\t甲\u{2028}\n"),
            ("<ul><li><blockquote><div>甲</div></blockquote></li></ul>", "\t•\t乙\u{2028}\n"),
            ("<div>甲<br></div>", "甲 \n"), ("<div>甲</div>", "甲 "),
            ("<div>01. 开头</div>", "开头"), ("<div>☑ 任务</div>", "☐ 任务"),
            ("<ul><li>甲</li><li>乙</li></ul>", "• 甲"),
            ("<div>甲</div><div><br></div><div>乙</div>", "甲\n乙"),
            ("<div>32&#160;GB</div>", "32 GB"), ("<div>👩‍🔬</div>", "👩🔬"),
            ("<div>甲&amp;gt;乙</div>", "甲>丙"), ("<div>甲</div>", "甲\n\n")
        ] {
            await #expect(throws: NoteBackendError.self, "\(html)") { try await check(html, plain) }
        }
        await runner.shutdownWorker()
    }

    @MainActor
    @Test("Notes can export the same ordinary paragraph HTML for different line and paragraph separators")
    func paragraphSeparators() async throws {
        let worker = try script("const notesApp = {};", handlers: #"""
        verifyRows: p => {
          let text = p[1];
          const note = {id: () => 'n', name: () => '', passwordProtected: () => false, attachments: [],
            modificationDate: () => new Date(2000), body: () => p[0], plaintext: () => text};
          const expected = {noteID: 'n', expectedHTMLBody: p[0], expectedPlainText: p[1]};
          function safe(f) { try {return !!f()} catch (_) {return false} }
          const check = () => [safe(() => readNoteContent(note, expected)), safe(() => baselineMatches(note, expected)),
              safe(() => confirmSavedBody(note, p[2])), safe(() => confirmSavedBody(note, p[3]))];
          const ok = check();
          text = p[4];
          const changed = check();
          text = '改' + p[1];
          return ok.concat(changed, check());
        },
        """#)
        let runner = JXAScriptRunner()
        let codec = AppleNotesHTMLCodec()
        let tokens = PaperTheme().surfaceTokens(for: .yellow, isDarkAppearance: false)
        let ls = "\u{2028}", ps = "\u{2029}"
        for (body, first, second) in [
            ("<div>甲<br></div>\n", "甲", "甲" + ls),
            ("<div><br></div>\n", ls, ls + ls),
            ("<div>甲<br>乙<br></div>\n", "甲" + ls + "乙", "甲" + ls + ls + "乙"),
            ("<div>甲<br></div>\n<div>乙<br></div>\n", "甲\n乙", "甲" + ps + "乙"),
            ("<div>甲<br></div>\n<div>&gt;</div>\n", "甲\n>;", "甲" + ps + ">;"),
            ("<div><b>甲</b><b><br></b></div>\n<div><i>乙</i><br></div>\n", "甲\n乙", "甲" + ps + "乙")
        ] {
            for (source, changed) in [(first, second), (second, first)] {
                let plain = source + "\n"
                let note = NoteContent(id: NoteID("n"), title: "", htmlBody: body, plainText: plain,
                                       attachmentCount: 0, isLocked: false, modifiedAt: .now)
                let document = codec.decodeToAttributedString(content: note, tokens: tokens, baseFontSize: 15)
                #expect(document.string.utf8.elementsEqual(source.utf8))
                #expect(AppleNotesHTMLCodec.referenceBaseline(body, plain) == plain)
                let output = codec.encodeToAppleNotesHTML(attributedString: document, fallbackTitle: "")
                let copy = HistoryBody(body, plain).restoreHTML
                let result: [Bool] = try await runner.runWorkerJSON(workerScript: worker, operation: "verifyRows",
                    payload: [body, plain, output, copy, changed + "\n"])
                #expect(result == [true, true, true, true, true, false, false, false, false, false, false, false],
                        "\(source.debugDescription), \(output.debugDescription)")
            }
        }
        await runner.shutdownWorker()
    }


    @MainActor
    @Test("Mixed list references preserve literal semicolons, links and hand-typed numbers")
    func mixedListReferences() {
        let codec = AppleNotesHTMLCodec()
        let theme = PaperTheme().surfaceTokens(for: .yellow, isDarkAppearance: false)
        let link = #"<a href="https://example.org/?one=1&amp;two=2">"#
        let html = "<ol>\n<li><b>1. 甲</b>&gt;</li>\n<li>\(link)&ampgt;</a></li>\n"
            + "<li>📝e\u{301}&ltimes;&quot;&amp<br></li>\n<li><br></li>\n</ol>\n"
        let plain = "1. 甲\u{2028}>;\n&gt;\n📝e\u{301}<imes;\";&\n\n"
        let expected = "1. 1. 甲\u{2028}>;\n2. &gt;\n3. 📝e\u{301}<imes;\";&\n4. "
        let note = NoteContent(id: NoteID("n"), title: "", htmlBody: html, plainText: plain,
                               attachmentCount: 0, isLocked: false, modifiedAt: .now)
        let document = codec.decodeToAttributedString(content: note, tokens: theme, baseFontSize: 15)
        #expect(document.string.utf8.elementsEqual(expected.utf8))
        let copy = HistoryBody(html, plain).restoreHTML
        #expect(copy.contains(link))
        #expect(copy.contains("<b>1. 甲</b>"))
        let output = codec.encodeToAppleNotesHTML(attributedString: document, fallbackTitle: "")
        for candidate in [output, copy] {
            #expect(AppleNotesHTMLCodec.historyText(in: candidate).text.utf8.elementsEqual(expected.utf8))
            #expect(candidate.contains("https://example.org/?one=1&amp;two=2"))
        }
        #expect(AppleNotesHTMLCodec.referenceBaseline(html, plain) == plain)
    }

    @Test("One mismatched item prevents deciding the meaning of a semicolon for the whole list")
    func mismatchedListReferences() {
        let html = "<ul>\n<li>&gt;</li>\n<li>尾</li>\n</ul>\n"
        for (plain, expected) in [(">;\n尾\n", ">;"), (">\n尾\n", ">"), (">;\n改\n", ">")] {
            let copy = AppleNotesHTMLCodec.htmlForReuse(html, plainText: plain)
            #expect(AppleNotesHTMLCodec.historyText(in: copy).text == "• \(expected)\n• 尾")
        }
    }

    @MainActor
    @Test("Notes can drop soft breaks in exported list HTML. Verify the complete plaintext including empty items.")
    func notesSoftBreaks() async throws {
        let worker = try script("const notesApp = {};", handlers: #"""
        verifyList: p => {
          let text = p[2];
          const note = {id: () => 'n', name: () => '', passwordProtected: () => false, attachments: [],
            modificationDate: () => new Date(2000), body: () => p[1], plaintext: () => text};
          const payload = {noteID:'n', expectedHTMLBody:p[1], expectedPlainText:p[2]};
          function safe(f) { try { return !!f(); } catch (_) { return false; } }
          const read = () => readNoteContent(note, payload);
          const confirm = () => confirmSavedBody(note, p[0]);
          const baseline = () => baselineMatches(note, payload);
          const out = [safe(read), safe(confirm), safe(baseline)];
          text = '\u2028' + p[2];
          out.push(safe(confirm), safe(baseline));
          text = p[2].replace('丙', '丁');
          return out.concat([safe(read), safe(confirm), safe(baseline)]);
        },
        """#)
        let runner = JXAScriptRunner()
        let codec = AppleNotesHTMLCodec()
        let theme = PaperTheme().surfaceTokens(for: .yellow, isDarkAppearance: false)
        for (source, html) in [
            ("甲", "甲<br>"), ("", "<br>"), ("\u{2028}", "<br>"),
            ("甲\u{2028}乙","甲<br>乙<br>"), ("甲\u{2028}\u{2028}乙","甲<br>乙<br>"),
            ("甲\u{2028}>;", "<font face=\".PingFangUITextSC-Regular\">甲</font>&gt;"),
            ("甲\u{2028}>", "甲&gt"), ("📝\u{2028}2. 中", "📝2. 中<br>"),
            ("中\u{2028}🍋", "中🍋<br>"), ("甲\u{2028}\u{2028}", "甲<br>"),
            ("a\u{2028}b", "a\u{2028}b")
        ] {
            let body = "<ol>\n<li>\(html)</li>\n<li>丙<br></li>\n</ol>\n"
            let plain = source + "\n丙\n"
            let note = NoteContent(id: NoteID("n"), title: "", htmlBody: body, plainText: plain,
                                   attachmentCount: 0, isLocked: false, modifiedAt: .now)
            let document = codec.decodeToAttributedString(content: note, tokens: theme, baseFontSize: 15)
            let expected = "1. " + source + "\n2. 丙"
            #expect(document.string == expected)
            #expect(AppleNotesHTMLCodec.referenceBaseline(body, plain) == plain)
            let copy = HistoryBody(body, plain).restoreHTML
            #expect(AppleNotesHTMLCodec.historyText(in: copy).text == expected)
            let output = codec.encodeToAppleNotesHTML(attributedString: document, fallbackTitle: "")
            if source.isEmpty { #expect(output == "<ol><li></li><li>丙</li></ol>") }
            for request in [output, copy] {
                let result: [Bool] = try await runner.runWorkerJSON(workerScript: worker,
                    operation: "verifyList", payload: [request, body, plain])
                #expect(result == [true,true,true,false,false,false,false,false], "\(request.debugDescription)")
            }
        }
        await runner.shutdownWorker()
    }

    @Test("Dash edits and appends use the structural label for verification, without relaxing checklist or CSS checks")
    func editDashList() async throws {
        let worker = try script("const notesApp = {};", handlers: #"""
        edit: p => {
          let html = p.source, text = p.text, writes = 0, ok = false;
          const note = { id: () => 'n', container: () => ({id: () => 'f'}), passwordProtected: () => false,
            attachments: [], modificationDate: () => new Date(2000), plaintext: () => text,
            get body() { return () => html; }, set body(value) { writes++; html = p.saved || value; text = p.after; } };
          try {
            writeVerifiedBody(note, {noteID:'n',folderID:'f',expectedHTMLBody:html,expectedPlainText:text,
              expectedModifiedAtMs:2000,htmlBody:p.output,expectedAppendText:p.append});
            ok = true;
          } catch (_) {}
          return [writes, Number(ok)];
        },
        """#)
        let runner = JXAScriptRunner()
        let source = "<ul class='Apple&#45;dash-list'><li>甲</li></ul>"
        let output = #"<ul class="Apple-dash-list"><li>甲！</li></ul>"#
        let bullet = "<ul><li>甲！</li></ul>"
        func edit(_ html: String, _ text: String, _ submitted: String, _ saved: String, _ after: String,
                  append: String? = nil) async throws -> [Int] {
            var payload = ["source": html, "text": text, "output": submitted, "saved": saved, "after": after]
            payload["append"] = append
            return try await runner.runWorkerJSON(workerScript: worker, operation: "edit", payload: payload)
        }
        for prefix in ["", "– ", "\t–\t", "• ", "- ", "\t•\t", "\t-\t"] {
            let result = try await edit(source, prefix + "甲", output, source.replacing("甲", with: "甲！"), prefix + "甲！")
            #expect(result == [1, 1], "\(prefix.debugDescription)")
        }
        // Notes' HTML can omit repeated soft breaks. Read the original
        // plus its exact plaintext baseline, then check the edited readback.
        let soft = "<ul class='Apple-dash-list'>\n<li>甲<br>乙</li>\n</ul>\n"
        let sent = "<ul class='Apple-dash-list'><li>甲<br><br>乙！</li></ul>"
        let saved = soft.replacing("乙", with: "乙！")
        let row = "甲\u{2028}\u{2028}乙\n"
        for prefix in ["", "– ", "\t–\t", "• ", "- ", "\t•\t", "\t-\t"] {
            let plain = prefix + row
            #expect(AppleNotesHTMLCodec.referenceBaseline(soft, plain) == plain)
            let edited = plain.replacing("乙", with: "乙！")
            #expect(try await edit(soft, plain, sent, saved, edited) == [1, 1], "\(prefix.debugDescription)")
            #expect(try await edit(soft, plain, sent, saved, edited.replacing("\u{2028}\u{2028}", with: "\u{2028}")) == [1, 0])
        }
        let manual = soft.replacing("甲", with: "– 甲")
        let marked = sent.replacing("甲", with: "– 甲")
        for prefix in ["", "– ", "\t•\t"] {
            let plain = prefix + "– " + row
            #expect(try await edit(manual, plain, marked, manual.replacing("乙", with: "乙！"),
                                   plain.replacing("乙", with: "乙！")) == [1, 1])
        }
        #expect(try await edit(manual, row, sent, saved, row) == [0, 0])
        #expect(try await edit(soft, "– " + row.replacing("甲", with: "丙"), sent, saved, row) == [0, 0])
        let two = soft.replacing("</ul>", with: "<li>尾</li>\n</ul>")
        #expect(try await edit(two, "– " + row + "尾\n", sent, saved, row) == [0, 0])
        let appended = source + "<div>尾</div>"
        #expect(try await edit(source, "甲", appended, "", "甲\n尾", append: "– 甲\n尾") == [1, 1])
        #expect(try await edit(source, "甲", appended, "", "甲\n尾", append: "• 甲\n尾") == [0, 0])
        #expect(try await edit(source, "甲", output, bullet, "甲！") == [1, 0])
        #expect(try await edit(source, "甲", bullet, output, "甲！") == [1, 0])
        let mixed = source.replacing("Apple&#45;", with: "other Apple&#45;")
        #expect(try await edit(mixed, "甲", output, "", "甲！") == [0, 0])
        for extra in ["data-checked", "style='list-style-type:circle'"] {
            let protected = source.replacing("<li>", with: "<li \(extra)>")
            #expect(try await edit(protected, "甲", output, "", "甲！") == [0, 0])
        }
        await runner.shutdownWorker()
    }

    @Test("Dash lists accept Notes' plain projections but never change to bullets or literal text on readback")
    func dashListReadback() async throws {
        let worker = try script("const notesApp = {};", handlers: #"""
        dash: p => {
          const note = {id: () => 'n', name: () => '', passwordProtected: () => false, attachments: [],
            modificationDate: () => new Date(2000), body: () => p[1], plaintext: () => p[2]};
          function safe(f) { try { return !!f(); } catch (_) { return false; } }
          return [safe(() => readNoteContent(note, {noteID:'n'})),
                  safe(() => baselineMatches(note, {noteID:'n',expectedHTMLBody:p[1],expectedPlainText:p[2]})),
                  safe(() => confirmSavedBody(note, p[0]))];
        },
        """#)
        let runner = JXAScriptRunner()
        let dash = #"<ul class="Apple-dash-list"><li>甲</li><li>乙</li></ul>"#
        let encoded = "<UL CLASS='green&#9;apple&#x2D;DASH-list blue'>\n<li>甲<br></li>\n<li>乙<br></li>\n</UL>\n"
        let bullet = "<ul><li>甲</li><li>乙</li></ul>"
        let literal = "<div>– 甲</div><div>– 乙</div>"
        for (input, html, plain, valid, confirmed) in [
            (dash, encoded, "甲\n乙\n", true, true),
            (dash, encoded, "– 甲\n– 乙", true, true),
            (dash, encoded, "\t–\t甲\n\t–\t乙\n", true, true),
            (dash, encoded, "• 甲\n• 乙", true, true),
            (dash, encoded, "- 甲\n- 乙", true, true),
            (dash, encoded, "– 甲\n乙", false, false),
            (dash, encoded, "– 甲\n• 乙", false, false),
            (dash, encoded, "\t–\t甲\n\t–\t丙", false, false),
            (dash, bullet, "甲\n乙", true, false),
            (bullet, encoded, "• 甲\n• 乙", true, false),
            (dash + literal, literal + dash, "– 甲\n– 乙\n– 甲\n– 乙", true, false),
            (dash + literal, dash + literal, "• 甲\n• 乙\n– 甲\n– 乙", true, true),
            (dash + literal, dash + literal, "• 甲\n• 乙\n• 甲\n• 乙", false, false),
            (dash, literal, "– 甲\n– 乙", true, false),
            (literal, dash, "– 甲\n– 乙", true, false),
            (literal, literal, "– 甲\n– 乙", true, true),
            (literal, literal, "甲\n乙", false, false),
            (dash, "<ul title='class=Apple-dash-list'><li>甲</li><li>乙</li></ul>", "甲\n乙", true, false),
            (dash, "<ul class='Apple-dash-list-extra'><li>甲</li><li>乙</li></ul>", "甲\n乙", true, false),
            (dash, "<ul class='Apple&amp;#45;dash-list'><li>甲</li><li>乙</li></ul>", "甲\n乙", true, false),
            (dash, dash.replacing("<ul ", with: "<ul style='list-style:circle' "), "甲\n乙", true, false),
            (dash + bullet, dash + bullet, "\t–\t甲\n\t–\t乙\n\t•\t甲\n\t•\t乙", true, true),
            (dash + bullet, dash + bullet, "– 甲\n– 乙\n– 甲\n– 乙", false, false)
        ] {
            let result: [Bool] = try await runner.runWorkerJSON(
                workerScript: worker, operation: "dash", payload: [input, html, plain]
            )
            #expect(result == [valid, valid, confirmed], "\(input) → \(html), \(plain.debugDescription)")
        }
        await runner.shutdownWorker()
    }

    @Test("Notes can omit all generated list markers, never typed content or a subset of labels")
    func notesListLabels() async throws {
        let worker = try script("const notesApp = {};", handlers: #"""
        verify: p => {
          const note = {id: () => 'n', name: () => '', passwordProtected: () => false, attachments: [],
            modificationDate: () => new Date(2000), body: () => p[1], plaintext: () => p[2]};
          const payload = {noteID:'n', expectedHTMLBody:p[1], expectedPlainText:p[2]};
          function safe(f) { try { return !!f(); } catch (_) { return false; } }
          return [safe(() => readNoteContent(note, payload)), safe(() => baselineMatches(note, payload)),
                  safe(() => confirmSavedBody(note, p[0]))];
        },
        """#)
        let runner = JXAScriptRunner()
        let submitted = "<ul><li>苹果</li><li>香蕉</li></ul>"
        let saved = "<ul>\n<li><font face=\".PingFangUITextSC-Regular\">苹果</font><br></li>\n<li>香蕉<br></li>\n</ul>\n"
        let ordered = "<ol><li>甲</li><li>乙</li></ol>"
        let mixed = "<div>1. 原文</div><ul><li>• 手写</li><li><br></li></ul><ol><li>乙</li></ol>"
        for (input, html, plain, valid) in [
            (submitted, saved, "苹果\n香蕉\n", true),
            (ordered, ordered, "甲\n乙\n", true),
            (mixed, mixed, "1. 原文\n• 手写\n\n乙\n", true),
            (submitted, saved, "• 苹果\n香蕉\n", false),
            (submitted, saved, "苹果\n• 香蕉\n", false),
            (ordered, ordered, "1. 甲\n乙\n", false),
            (ordered, ordered, "甲\n丙\n", false),
            (mixed, mixed, "原文\n手写\n\n乙\n", false),
            (mixed, mixed, "1. 原文\n• 手写\n乙\n", false),
            ("<li>甲</li>", "<li>甲</li>", "甲\n", false)
        ] {
            let result: [Bool] = try await runner.runWorkerJSON(
                workerScript: worker, operation: "verify", payload: [input, html, plain])
            #expect(result == [valid, valid, valid], "\(plain)")
        }
        // Losing list structure and labels is still a different submitted text.
        let wrong: [Bool] = try await runner.runWorkerJSON(
            workerScript: worker, operation: "verify",
            payload: [submitted, "<div>苹果</div><div>香蕉</div>", "苹果\n香蕉\n"])
        #expect(wrong == [true, true, false])
        await runner.shutdownWorker()
    }

    @MainActor
    @Test("Native list labels and break padding preserve repaired symbols and literal references independently")
    func referencesWithNativeLayout() async throws {
        let worker = try script("const notesApp = {};", handlers: #"""
        roundTrip: p => {
          const note = {
            id: () => 'n', name: () => '', passwordProtected: () => false, attachments: [],
            modificationDate: () => new Date(2000), body: () => p[0], plaintext: () => p[1]
          };
          const payload = {noteID:'n', expectedHTMLBody:p[0], expectedPlainText:p[1]};
          function safe(f) { try { return !!f(); } catch (_) { return false; } }
          return [
            safe(() => readNoteContent(note, payload)), safe(() => baselineMatches(note, payload)),
            safe(() => confirmSavedBody(note, p[2])),
            safe(() => baselineMatches(note, {...payload, expectedPlainText: '其他版本'}))
          ];
        },
        """#)
        let runner = JXAScriptRunner()
        let codec = AppleNotesHTMLCodec()
        let tokens = PaperTheme().surfaceTokens(for: .sky, isDarkAppearance: false)
        let cases = [
            ("<ul><li>&gt;</li><li>&amp;</li></ul>", ">;\n&;\n", "• >;\n• &;"),
            ("<ul><li>&gt</li><li>&amp;gt;</li></ul>", ">\n&gt;\n", "• >\n• &gt;"),
            ("<div>&gt</div><ol><li>甲</li><li>&amp;gt;</li></ol>", ">\n甲\n>\n", ">\n1. 甲\n2. >"),
            ("<div>&gt</div><ul><li>正文</li></ul>", ">\n\t•\t正文\n", ">\n• 正文"),
            ("<ul><li>甲<br>&amp;gt;</li></ul>", "\t•\t甲\u{2028}>\n", "• 甲\n>"),
            ("<ol><li><div>甲<br>&amp;gt;</div></li><li>乙</li></ol>", "\t1\t甲\n\t2\t>\n\t3\t乙\n", "1. 甲\n>\n2. 乙"),
            ("<ul><li><h1><br></h1></li><li>&amp;gt;</li></ul>", "\t•\t\u{2028}\n\t•\t>\n", "• \n• >"),
            ("<ul><li><blockquote><div>&amp;gt;</div></blockquote></li></ul>", "\t•\t>\u{2028}\n", "• >"),
            ("<ul><li>&amp;gt;</li></ul>", "\t•\t>\n", "• >"),
            ("<ol start='8'><li>&gt</li><li>&amp;gt;</li></ol>", "\t8\t>\n\t9\t&gt;\n", "8. >\n9. &gt;"),
            ("<div>\n<span>&gt</span>\n<br></div>", "> \n", ">"),
            ("<ul><li>甲<ul><li>&amp;gt;</li></ul></li></ul>", "\t•\t甲\n\t◦\t>\n", "• 甲\n• >"),
            ("<ol><li>&amp;gt;</li><li>&gt</li></ol>", "\t1\t&gt;\n\t2\t>\n", "1. &gt;\n2. >"),
            ("<div>&amp;<span>gt;</span></div>", ">", ">"),
            ("<div>&amp;g<b>t;</b> &amp;gt;</div>", "> &gt;", "> &gt;")
        ]
        for (html, plain, expected) in cases {
            let note = NoteContent(id: NoteID("n"), title: "", htmlBody: html, plainText: plain,
                                   attachmentCount: 0, isLocked: false, modifiedAt: .now)
            let decoded = codec.decodeToAttributedString(content: note, tokens: tokens, baseFontSize: 15)
            #expect(decoded.string == expected)
            #expect(AppleNotesHTMLCodec.historyText(in: HistoryBody(html, plain).restoreHTML).text == expected)
            #expect(AppleNotesHTMLCodec.referenceBaseline(html, plain) == plain)
            // A plain bullet cannot gain quote styling on readback.
            let submitted: String
            if html.contains("<blockquote>") {
                submitted = html.replacing("&amp;gt;", with: "&gt;")
            } else if html.contains("<li>") && !plain.contains("\t") {
                // Use the actual imported marker. A typed bullet is literal text.
                submitted = codec.encodeToAppleNotesHTML(attributedString: decoded, fallbackTitle: "")
            } else {
                submitted = HistoryBody("", expected).restoreHTML
            }
            let ok: [Bool] = try await runner.runWorkerJSON(
                workerScript: worker, operation: "roundTrip", payload: [html, plain, submitted])
            #expect(ok == [true, true, true, false], "\(html)")
            for wrong in [plain.replacing(">", with: "&gt;"), plain.replacing(">", with: "<")] {
                let checks: [Bool] = try await runner.runWorkerJSON(
                    workerScript: worker, operation: "roundTrip", payload: [html, wrong, submitted])
                #expect(!checks[2] && !checks[3], "\(html)")
            }
        }
        await runner.shutdownWorker()
    }
}
