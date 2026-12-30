import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import Testing
@testable import StickyNote

@Suite("Full-Project Review Regression Suite")
struct ReviewRegressionTests {
    @Test("AppSettings handles NaN and infinity safely without stack overflow")
    @MainActor
    func appSettingsRejectsNonFiniteNumbers() throws {
        let suiteName = "com.stickynote.tests.nonfinite.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(defaults: defaults)
        settings.deckScale = .nan
        settings.editorFontSize = .infinity
        #expect(settings.deckScale == 1.0)
        #expect(settings.editorFontSize == 15.0)

        settings.deckScale = -.infinity
        settings.editorFontSize = .nan
        #expect(settings.deckScale == 1.0)
        #expect(settings.editorFontSize == 15.0)
    }

    @Test("AppleNotesHTMLCodec safely parses Unicode attributes, underline, li/div, self-closing tags, and spaces")
    @MainActor
    func htmlCodecEdgeCasesAndUnderlineRoundTrip() throws {
        let codec = AppleNotesHTMLCodec()
        let tokens = PaperTheme().surfaceTokens(for: .yellow, isDarkAppearance: false)

        // Turkish capital dotted I (`İ` U+0130) changes UTF-8 byte length on lowercasing; must not crash.
        let trickyHTML = """
        <div><a title="İ" data-href="https://wrong.example" href="https://apple.com">Link</a></div>\
        <div><u>重点内容</u> 和  双空格</div>\
        <ul><li><div>子项一</div></li></ul>\
        <div><b/>普通文本</div>\
        <pre>line1
        line2</pre>
        """
        let content = NoteContent(
            id: NoteID("edge-case"),
            title: "Edge",
            htmlBody: trickyHTML,
            plainText: "",
            attachmentCount: 0,
            isLocked: false,
            modifiedAt: Date()
        )

        let decoded = codec.decodeToAttributedString(content: content, tokens: tokens, baseFontSize: 14)
        #expect(decoded.string.contains("Link"))
        #expect(decoded.string.contains("• 子项一"))
        #expect(decoded.string.contains("line1\nline2"))
        #expect(decoded.string.contains("和  双空格"))

        // Verify the href resolved to apple.com (not data-href) and `<b/>` did not leak bold.
        let linkURL = decoded.attribute(.link, at: 0, effectiveRange: nil) as? URL
        #expect(linkURL?.absoluteString == "https://apple.com")

        let plainRange = (decoded.string as NSString).range(of: "普通文本")
        #expect(plainRange.location != NSNotFound)
        let plainFont = decoded.attribute(.font, at: plainRange.location, effectiveRange: nil) as? NSFont
        #expect(plainFont.map { NSFontManager.shared.traits(of: $0).contains(.boldFontMask) } == false)

        let reencoded = codec.encodeToAppleNotesHTML(attributedString: decoded, fallbackTitle: "")
        #expect(reencoded.contains("<u>重点内容</u>"))
        #expect(reencoded.contains("&nbsp;"))
        #expect(reencoded.contains("<li>子项一</li>"))

        // Emptying a note with empty fallbackTitle must save blank HTML rather than resurrecting old titles.
        let emptyHTML = codec.encodeToAppleNotesHTML(attributedString: NSAttributedString(string: ""), fallbackTitle: "")
        #expect(emptyHTML == "<div><br></div>")
    }

    @Test("ContentSafetyInspector protects native Apple Notes interactive checklists as read-only")
    func protectsNativeChecklists() {
        let inspector = ContentSafetyInspector()
        let checklistContent = NoteContent(
            id: NoteID("native-check"),
            title: "Checklist",
            htmlBody: "<ul class=\"Apple-todo-list\"><li><input type=\"checkbox\">Buy milk</li></ul>",
            plainText: "Buy milk",
            attachmentCount: 0,
            isLocked: false,
            modifiedAt: Date()
        )
        let status = inspector.inspect(checklistContent)
        if case .readOnly(.complexHTML) = status {
            // Expected
        } else {
            Issue.record("Expected native checklist note to be protected read-only, got \(status)")
        }
    }

    @Test("MarkdownInputRules.findMatchRanges terminates safely on combining marks and handles full/half width")
    func findMatchRangesSafetyAndWidthInsensitivity() {
        let combiningMatches = MarkdownInputRules.findMatchRanges(of: "\u{0301}", in: "cafe\u{0301} test")
        #expect(combiningMatches.count <= 1)

        let widthMatches = MarkdownInputRules.findMatchRanges(of: "abc", in: "ＡＢＣ and abc")
        #expect(widthMatches.count == 2)
    }

    @Test("FloatingWindowGeometry honors explicit drag-detach anchorPoint while preserving saved size")
    func floatingGeometryRespectsDragAnchorOverSavedOrigin() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let saved = NoteRect(x: 100, y: 100, width: 420, height: 480)
        let anchor = CGPoint(x: 1100, y: 650)

        let frame = FloatingWindowGeometry.resolveInitialFrame(
            savedFrame: saved,
            anchorPoint: anchor,
            visibleFrame: screen
        )

        #expect(frame.width == 420)
        #expect(frame.height == 480)
        #expect(frame.origin.x > 600)
    }

    @Test("WorkspaceStore clears archiveFolderID when switching workspace into it and tracks pendingSaveNoteIDs")
    @MainActor
    func workspaceSwitchClearsConflictingArchiveFolder() async {
        let backend = MockNoteBackend()
        let store = WorkspaceStore(
            backend: backend,
            metadataStore: InMemoryMetadataStore(),
            debounceDuration: .milliseconds(200)
        )

        await store.loadFolders()
        store.setArchiveFolder(MockNoteBackend.sampleArchiveFolderID)
        #expect(store.archiveFolderID == MockNoteBackend.sampleArchiveFolderID)

        await store.switchWorkspace(to: MockNoteBackend.sampleArchiveFolderID)
        #expect(store.activeFolderID == MockNoteBackend.sampleArchiveFolderID)
        #expect(store.archiveFolderID == nil)
    }

    @Test("JXAScriptRunner maps STICKYNOTE_ERR markers even when CoreData UUID contains -1743 or -600")
    func jxaErrorMappingIgnoresUUIDSubstrings() {
        let lockedWith1743 = "execution error: Error: Error: STICKYNOTE_ERR_LOCKED[x-coredata://AAAA-1743-BBBB/ICNote/p1] (-2700)"
        #expect(JXAScriptRunner.mapScriptError(lockedWith1743) == .noteLocked(NoteID("x-coredata://AAAA-1743-BBBB/ICNote/p1")))

        let missingWith600 = "execution error: Error: Error: STICKYNOTE_ERR_NOTE_NOT_FOUND[x-coredata://AAAA-600-BBBB/ICNote/p2] (-2700)"
        #expect(JXAScriptRunner.mapScriptError(missingWith600) == .noteNotFound(NoteID("x-coredata://AAAA-600-BBBB/ICNote/p2")))
    }

    @Test("JXAScriptRunner handles scripts that exit without reading stdin without SIGPIPE crash")
    func jxaScriptRunnerNoSigpipeOnIgnoredStdin() async throws {
        nonisolated struct LargePayload: Encodable, Sendable {
            let blob: String
        }
        let runner = JXAScriptRunner()
        // Reply without reading a payload larger than the pipe buffer. The blocked
        // background write must survive the worker exiting and closing its input.
        let script = #"""
        ObjC.import('Foundation');
        $.NSFileHandle.fileHandleWithStandardOutput.writeData(
          $('{"ok":true,"data":true}\n').dataUsingEncoding($.NSUTF8StringEncoding));
        """#
        let response: Bool = try await runner.runWorkerJSON(
            workerScript: script,
            operation: "ignored",
            payload: LargePayload(blob: String(repeating: "A", count: 128 * 1024)),
            allowCrashRetry: false
        )
        #expect(response)
        await runner.shutdownWorker()
    }

    @Test("NotesSyncCoordinator serializes concurrent flushes without deadlock and surfaces terminal errors")
    @MainActor
    func syncCoordinatorConcurrentFlushAndErrorPropagation() async throws {
        let backend = MockNoteBackend()
        let coordinator = NotesSyncCoordinator(backend: backend, debounceDuration: .milliseconds(30))
        let noteID = NoteID("mock://note/1")

        coordinator.scheduleSave(noteID: noteID, htmlBody: "<div><h1>First</h1></div>")

        async let flush1 = coordinator.flush(noteID: noteID)
        coordinator.scheduleSave(noteID: noteID, htmlBody: "<div><h1>Second</h1></div>")
        async let flush2 = coordinator.flush(noteID: noteID)

        let date1 = try await flush1
        let date2 = try await flush2
        #expect(date1 != nil || date2 != nil)
        #expect(coordinator.hasPendingSave(for: noteID) == false)

        let stored = try await backend.fetchNoteContent(id: noteID)
        #expect(stored.title == "Second")

        // Protected note with attachments must throw `.noteProtected` rather than overwriting.
        let protectedID = NoteID("mock://note/3")
        coordinator.scheduleSave(noteID: protectedID, htmlBody: "<div>overwrite</div>")
        var caughtProtected = false
        do {
            _ = try await coordinator.flush(noteID: protectedID)
        } catch let error as NoteBackendError {
            if case .noteProtected(let id) = error, id == protectedID {
                caughtProtected = true
            }
        }
        #expect(caughtProtected == true)
        #expect(coordinator.hasPendingSave(for: protectedID) == false)
    }

    @Test("LocalMetadataStore survives single corrupt entry and sanitizes non-finite floatingFrame")
    @MainActor
    func localMetadataStoreFaultToleranceAndSanitization() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "stickynote-meta-test-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let fileURL = tempDir.appending(path: "ui-metadata.json", directoryHint: .notDirectory)

        let mixedJSON = """
        {
          "valid-note": { "color": "mint", "deckOrder": 2, "isPinned": true },
          "corrupt-note": { "color": "nonexistent-color", "deckOrder": "bad" }
        }
        """
        try Data(mixedJSON.utf8).write(to: fileURL)

        let store = LocalMetadataStore(fileURL: fileURL)
        #expect(store.uiState(for: NoteID("valid-note"))?.color == .mint)
        #expect(store.uiState(for: NoteID("valid-note"))?.isPinned == true)
        #expect(store.uiState(for: NoteID("corrupt-note")) == nil)

        // Saving a non-finite rect must sanitize floatingFrame to nil instead of poisoning JSON encoding.
        let badRect = NoteRect(x: .nan, y: 100, width: .infinity, height: 300)
        store.save(NoteUIState(color: .sky, deckOrder: 0, isPinned: false, floatingFrame: badRect), for: NoteID("note-nan"))
        #expect(store.uiState(for: NoteID("note-nan"))?.floatingFrame == nil)

        let reloaded = LocalMetadataStore(fileURL: fileURL)
        #expect(reloaded.uiState(for: NoteID("note-nan"))?.color == .sky)
        #expect(reloaded.uiState(for: NoteID("valid-note"))?.color == .mint)
    }

    @Test("ContentSafetyInspector ignores plain text checklist markers, HTML comments, and quoted attributes")
    func contentSafetyInspectorNoFalsePositives() {
        let inspector = ContentSafetyInspector()
        let safeText = NoteContent(
            id: NoteID("safe-markers"),
            title: "Notes about HTML",
            htmlBody: """
            <!-- <table><tr><td>commented out</td></tr></table> -->
            <div>Mentioning data-checked= and apple-todo-list in plain text is safe.</div>
            <div><a title="&lt;img src=x&gt; <table class='x'>" href="https://apple.com">Link</a></div>
            """,
            plainText: "Mentioning data-checked= and apple-todo-list",
            attachmentCount: 0,
            isLocked: false,
            modifiedAt: Date()
        )
        #expect(inspector.inspect(safeText) == .editable)
    }

    @Test("AppleNotesHTMLCodec handles inter-tag newlines, pretty-print indents, head/script skipping, quoted href, CRLF, and entities")
    @MainActor
    func htmlCodecAdditionalEdgeCases() {
        let codec = AppleNotesHTMLCodec()
        let tokens = PaperTheme().surfaceTokens(for: .yellow, isDarkAppearance: false)

        let html = """
        <head><style>li { color: red; }</style><script><ul><li>nope</li></ul></script></head>
        <div><b>Hello</b>\n<i>World</i></div>
        <div>\n    Indented\n</div>
        <div><a title="see href='https://evil.example'" href=" https://apple.com ">Apple</a></div>
        <div>&copy; 2026 &rarr; &#0;OK</div>
        """
        let decoded = codec.decodeToAttributedString(
            content: NoteContent(
                id: NoteID("codec-extra"),
                title: "Extra",
                htmlBody: html,
                plainText: "",
                attachmentCount: 0,
                isLocked: false,
                modifiedAt: Date()
            ),
            tokens: tokens,
            baseFontSize: 14
        )

        #expect(!decoded.string.contains("• "))
        #expect(decoded.string.contains("Hello World"))
        #expect(decoded.string.contains("\nIndented\n") || decoded.string.hasPrefix("Hello World\nIndented\n"))
        #expect(decoded.string.contains("© 2026 → &#0;OK"))
        #expect(!decoded.string.contains("\0"))

        let appleRange = (decoded.string as NSString).range(of: "Apple")
        #expect(appleRange.location != NSNotFound)
        let resolvedURL = decoded.attribute(.link, at: appleRange.location, effectiveRange: nil) as? URL
        #expect(resolvedURL?.absoluteString == "https://apple.com")

        // Plain text fallback must not double-split CRLF.
        let crlfDecoded = codec.decodeToAttributedString(
            content: NoteContent(
                id: NoteID("crlf"),
                title: "CRLF",
                htmlBody: "",
                plainText: "Line 1\r\nLine 2",
                attachmentCount: 0,
                isLocked: false,
                modifiedAt: Date()
            ),
            tokens: tokens,
            baseFontSize: 14
        )
        #expect(crlfDecoded.string == "Line 1\nLine 2")
    }

    @Test("MarkdownInputRules.evaluateReturnKey avoids Int.max overflow on huge ordered list numbers")
    func orderedListHugeNumberDoesNotOverflow() {
        let result = MarkdownInputRules.evaluateReturnKey(currentLine: "9223372036854775807. huge item")
        #expect(result == .none)
    }

    @Test("Undoing list and strikethrough commands leaves a typed checkmark intact")
    @MainActor
    func undoListAndStrike() throws {
        let tokens = PaperTheme().surfaceTokens(for: .yellow, isDarkAppearance: false)
        let typography = NoteTypography(tokens: tokens, baseFontSize: 14)
        let window = FloatingNotePanel(noteID: NoteID("mock://undo"), contentRect: NSRect(x: 0, y: 0, width: 320, height: 220))
        defer { window.close() }
        let textView = RichNoteNSTextView(frame: window.frame)
        textView.typography = typography
        textView.isEditable = true
        textView.isRichText = true
        textView.allowsUndo = true
        window.contentView = textView

        let text = "☑ Atomic Undo Task"
        let storage = try #require(textView.textStorage)
        storage.setAttributedString(NSAttributedString(string: text, attributes: typography.attributes()))
        let undo = try #require(textView.undoManager)
        undo.groupsByEvent = false
        undo.removeAllActions()
        textView.setSelectedRange((text as NSString).range(of: "Atomic"))
        undo.beginUndoGrouping()
        FormattingCommands.toggleStrikethrough(in: textView, typography: typography)
        undo.endUndoGrouping()
        FormattingCommands.formatList(.dash, toggle: true, in: textView, typography: typography)
        func verify(_ expected: String, struck: Bool) throws {
            try #require(storage.string == expected)
            let index = (expected as NSString).range(of: "Atomic").location
            #expect((storage.attribute(.strikethroughStyle, at: index, effectiveRange: nil) != nil) == struck)
            #expect(storage.attribute(.strikethroughStyle, at: index - 2, effectiveRange: nil) == nil)
            #expect(storage.attribute(.strikethroughStyle, at: storage.length - 1, effectiveRange: nil) == nil)
        }
        try verify("– " + text, struck: true)
        undo.undo()
        try verify(text, struck: true)
        undo.undo()
        try verify(text, struck: false)
        undo.redo()
        try verify(text, struck: true)
        undo.redo()
        try verify("– " + text, struck: true)
    }

    @Test("DeckStateMachine wakeFromRest, reconcilePinState, and clickedOutsideDeck manage pointer & timers cleanly")
    @MainActor
    func deckStateMachineAdditionalGuards() async throws {
        var pinned = true
        let machine = DeckStateMachine(
            restStyle: .pill,
            fanCollapseDelay: .milliseconds(35),
            expandedIdleDelay: .milliseconds(40),
            isNotePinned: { _ in pinned }
        )

        // wakeFromRest should fan open WITHOUT falsely sticking isPointerInside = true.
        machine.wakeFromRest()
        #expect(machine.phase == .fanned)
        #expect(machine.isPointerInside == false)

        // Unpinning an expanded note while pointer is outside must start the collapse timer via reconcilePinState.
        let noteID = NoteID("pin-toggle")
        machine.openNote(noteID)
        try await Task.sleep(for: .milliseconds(80))
        #expect(machine.phase == .expanded(noteID))

        pinned = false
        machine.reconcilePinState()
        try await Task.sleep(for: .milliseconds(120))
        #expect(machine.phase == .rest)
    }

    @Test("HotKeyShortcut rejects stray modifier bits and modifier-only keyCodes")
    func hotKeyShortcutStrictValidation() {
        let modifierOnly = HotKeyShortcut(keyCode: UInt32(kVK_Command), carbonModifiers: UInt32(optionKey | cmdKey))
        #expect(modifierOnly.isValidGlobalShortcut == false)

        let strayBits = HotKeyShortcut(keyCode: UInt32(kVK_ANSI_N), carbonModifiers: UInt32(cmdKey) | 0x8000_0000)
        #expect(strayBits.isValidGlobalShortcut == false)
    }

    @Test("DeckGeometry widens fanned canvas for hover preview and preserves min width at low scale")
    func deckGeometryHoverPreviewExpansionAndMinScaleWidth() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let slimFrame = DeckGeometry.panelFrame(
            for: .fanned,
            edge: .right,
            restStyle: .pill,
            scale: 0.7,
            noteCount: 4,
            isShowingAllTabs: false,
            isPreviewExpanded: false,
            visibleFrame: screen
        )
        let previewFrame = DeckGeometry.panelFrame(
            for: .fanned,
            edge: .right,
            restStyle: .pill,
            scale: 1.0,
            noteCount: 4,
            isShowingAllTabs: false,
            isPreviewExpanded: true,
            visibleFrame: screen
        )

        #expect(slimFrame.width >= 46)
        #expect(slimFrame.maxX == screen.maxX)
        #expect(previewFrame.width >= 200)
        #expect(previewFrame.maxX == screen.maxX)

        // Height and originY must stay 100% identical across hover preview transitions (zero vertical jitter).
        let slim1x = DeckGeometry.panelFrame(
            for: .fanned,
            edge: .right,
            restStyle: .pill,
            scale: 1.0,
            noteCount: 4,
            isShowingAllTabs: false,
            isPreviewExpanded: false,
            visibleFrame: screen
        )
        #expect(slim1x.height == previewFrame.height)
        #expect(slim1x.origin.y == previewFrame.origin.y)
    }

    @Test("WorkspaceStore.setColor persists explicit note colour selection")
    @MainActor
    func workspaceStoreDirectColorSelection() async {
        let metadata = InMemoryMetadataStore()
        let store = WorkspaceStore(
            backend: MockNoteBackend(),
            metadataStore: metadata
        )
        await store.loadFolders()
        await store.refreshActiveWorkspace()

        let noteID = NoteID("mock://note/1")
        store.setColor(.lavender, for: noteID)
        #expect(store.notes.first(where: { $0.id == noteID })?.color == .lavender)
        #expect(metadata.uiState(for: noteID)?.color == .lavender)
    }

    @Test("Optimistic concurrency prevents overwriting newer Apple Notes edits and preserves conflict draft")
    @MainActor
    func optimisticConcurrencyConflictProtectionAndForceOverwrite() async throws {
        let backend = MockNoteBackend()
        let store = WorkspaceStore(
            backend: backend,
            metadataStore: InMemoryMetadataStore(),
            debounceDuration: .milliseconds(25)
        )
        await store.loadFolders()
        await store.refreshActiveWorkspace()

        let noteID = NoteID("mock://note/2")
        let loaded = try await store.loadNoteContent(id: noteID)

        // Simulate Apple Notes modifying the note 2 seconds later while StickyNote still holds `loaded.modifiedAt`.
        let remoteDate = loaded.modifiedAt.addingTimeInterval(2.0)
        await backend.simulateExternalEdit(
            id: noteID,
            htmlBody: "<div><h1>Apple Notes 最新修改</h1></div><div>不能被覆盖</div>",
            modifiedAt: remoteDate
        )

        // User edits in StickyNote with stale baseline -> write must be blocked with a preserved conflict draft.
        store.scheduleSave(
            noteID: noteID,
            htmlBody: "<div><h1>本地冲突修改</h1></div>",
            expectedModifiedAt: loaded.modifiedAt,
            optimisticTitle: "本地冲突修改",
            optimisticSnippet: "",
            optimisticPlainText: "本地冲突修改"
        )
        await store.flushSave(noteID: noteID)

        let remoteAfterBlockedWrite = try await backend.fetchNoteContent(id: noteID)
        #expect(remoteAfterBlockedWrite.title == "Apple Notes 最新修改")
        #expect(store.conflictedDrafts[noteID]?.localHTMLBody == "<div><h1>本地冲突修改</h1></div>")

        // Explicit user-confirmed overwrite succeeds and clears the conflict draft.
        let reviewed = try await store.reviewRemoteVersion(for: noteID)
        try await store.resolveUsingLocal(reviewed)
        #expect(store.note(for: noteID)?.modifiedAt != loaded.modifiedAt)
        #expect(store.conflictedDrafts[noteID] == nil)

        let remoteAfterOverwrite = try await backend.fetchNoteContent(id: noteID)
        #expect(remoteAfterOverwrite.title == "本地冲突修改")
    }

    @Test("Clearing a note to empty HTML does not resurrect old plainText from cache")
    @MainActor
    func clearingNoteDoesNotResurrectDeletedText() async throws {
        let codec = AppleNotesHTMLCodec()
        let tokens = PaperTheme().surfaceTokens(for: .yellow, isDarkAppearance: false)
        let cleared = NoteContent(
            id: NoteID("cleared"),
            title: "",
            htmlBody: "<div><br></div>",
            plainText: "Old deleted text that must not resurrect",
            attachmentCount: 0,
            isLocked: false,
            modifiedAt: Date()
        )
        let decoded = codec.decodeToAttributedString(content: cleared, tokens: tokens, baseFontSize: 14)
        #expect(decoded.string.isEmpty)
    }

    @Test("JXAScriptRunner maps STICKYNOTE_ERR_CONFLICT with timestamp into conflictDetected")
    func jxaMapsConflictError() {
        let stderr = "execution error: Error: Error: STICKYNOTE_ERR_CONFLICT[x-coredata://note/1|1700000000000] (-2700)"
        let mapped = JXAScriptRunner.mapScriptError(stderr)
        #expect(mapped == .conflictDetected(NoteID("x-coredata://note/1"), remoteModifiedAt: Date(timeIntervalSince1970: 1_700_000_000)))
    }

    @Test("FormattingCommands.setBlockStyle returns to non-bold body and ignores list lines")
    @MainActor
    func directBlockStyleDoesNotLeavePermanentBold() {
        let tokens = PaperTheme().surfaceTokens(for: .yellow, isDarkAppearance: false)
        let typography = NoteTypography(tokens: tokens, baseFontSize: 14)
        let textView = RichNoteNSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 180))
        textView.typography = typography
        textView.isEditable = true

        textView.textStorage?.setAttributedString(
            NSAttributedString(string: "Plain Heading Test", attributes: typography.attributes(for: .body))
        )
        textView.setSelectedRange(NSRange(location: 0, length: 0))

        #expect(FormattingCommands.selectableBlockStyle(in: textView) == .body)
        FormattingCommands.setBlockStyle(.title, in: textView, typography: typography)
        #expect(textView.textStorage?.attribute(.noteBlockStyle, at: 0, effectiveRange: nil) as? String == NoteBlockStyle.title.rawValue)

        FormattingCommands.setBlockStyle(.heading, in: textView, typography: typography)
        #expect(textView.textStorage?.attribute(.noteBlockStyle, at: 0, effectiveRange: nil) as? String == NoteBlockStyle.heading.rawValue)

        FormattingCommands.setBlockStyle(.body, in: textView, typography: typography)
        #expect(textView.textStorage?.attribute(.noteBlockStyle, at: 0, effectiveRange: nil) as? String == NoteBlockStyle.body.rawValue)
        let bodyFont = textView.textStorage?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        #expect(bodyFont.map { NSFontManager.shared.traits(of: $0).contains(.boldFontMask) } == false)

        // Only actual list markers reserve the paragraph's body size.
        for prefix in ["• ", "1. ", "☐ ", "☑ "] {
            let list = prefix == "1. "
            textView.textStorage?.setAttributedString(
                NSAttributedString(string: prefix + "Task Item", attributes: typography.attributes())
            )
            textView.setSelectedRange(NSRange(location: 0, length: 0))
            #expect(FormattingCommands.selectableBlockStyle(in: textView) == (list ? nil : .body))
            FormattingCommands.setBlockStyle(.title, in: textView, typography: typography)
            let expected: NoteBlockStyle = list ? .body : .title
            #expect(textView.textStorage?.attribute(.noteBlockStyle, at: 0, effectiveRange: nil) as? String == expected.rawValue)
            #expect(textView.string == prefix + "Task Item")
        }
    }

    @Test("WorkspaceStore.commitPendingEditorEdits drains registered committers before flushSave")
    @MainActor
    func pendingEditorCommitterDrainsBeforeFlush() async throws {
        let backend = MockNoteBackend()
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        await store.loadFolders()
        await store.refreshActiveWorkspace()

        let noteID = NoteID("mock://note/1")
        let token = UUID()
        var didCommit = false
        store.registerPendingEditCommitter(for: noteID, token: token) {
            guard !didCommit else { return }
            didCommit = true
            store.scheduleSave(
                noteID: noteID,
                htmlBody: "<div><h1>退出前提交</h1></div>",
                optimisticTitle: "退出前提交",
                optimisticPlainText: "退出前提交"
            )
        }

        await store.flushAllSaves()
        store.unregisterPendingEditCommitter(token: token)

        #expect(didCommit == true)
        let saved = try await backend.fetchNoteContent(id: noteID)
        #expect(saved.title == "退出前提交")
    }

    @Test("JXAScriptRunner prioritizes interactive requests ahead of background polls and handles waiter cancellation")
    func jxaScriptRunnerPrioritizesInteractiveOverBackground() async throws {
        let runner = JXAScriptRunner(defaultTimeout: .seconds(5))
        let worker = try JXAScriptRunnerTests.testWorker(
            setup: "const order = [];",
            handlers: "record: tag => { order.push(tag); return order; }"
        )
        @Sendable func record(_ tag: String, background: Bool) async throws -> [String] {
            try await runner.runWorkerJSON(
                workerScript: worker, operation: "record", payload: tag, isBackground: background
            )
        }

        // Hold the slot until all three requests are actually queued. The order
        // comes from the worker, independent of the Swift task wake-up order.
        let (cancelled, background, interactive) = try await runner.withExecutionSlot(isBackground: false) { slot in
            let cancelled = Task { try await record("cancelled-bg", background: true) }
            let background = Task { try await record("bg", background: true) }
            try await JXAScriptRunnerTests.waitForQueue(slot, count: 2)
            let interactive = Task { try await record("interactive", background: false) }
            try await JXAScriptRunnerTests.waitForQueue(slot, count: 3)
            cancelled.cancel()
            return (cancelled, background, interactive)
        }
        await #expect(throws: CancellationError.self) { _ = try await cancelled.value }
        #expect(try await interactive.value == ["interactive"])
        #expect(try await background.value == ["interactive", "bg"])
        await runner.shutdownWorker()
    }

    @Test("WorkspaceStore preserves pending draft, plainText, and OCC baseline when deleteNote fails")
    @MainActor
    func workspaceStorePreservesDraftAndOCCBaselineOnFailedDelete() async throws {
        let backend = MockNoteBackend()
        let store = WorkspaceStore(
            backend: backend,
            metadataStore: InMemoryMetadataStore(),
            debounceDuration: .seconds(10)
        )
        await store.loadFolders()
        await store.refreshActiveWorkspace()

        let noteID = try #require(store.notes.first?.id)
        let original = try await store.loadNoteContent(id: noteID)

        // Queue a local edit referencing the original OCC timestamp.
        store.scheduleSave(
            noteID: noteID,
            htmlBody: "<div><h1>未保存编辑</h1></div>",
            expectedModifiedAt: original.modifiedAt,
            optimisticTitle: "未保存编辑",
            optimisticPlainText: "未保存编辑"
        )

        // Simulate an external modification in Apple Notes + transient delete failure.
        await backend.simulateExternalEdit(
            id: noteID,
            htmlBody: "<div><h1>远端新版</h1></div>",
            modifiedAt: original.modifiedAt.addingTimeInterval(30)
        )
        await backend.setPermissionState(.denied)

        do {
            try await store.deleteNote(id: noteID)
            Issue.record("Expected deleteNote to throw simulated error")
        } catch {
            // Expected failure
        }

        // Restore permission; flushing the restored save MUST still trip OCC conflict instead of blindly overwriting!
        await backend.setPermissionState(.authorized)
        #expect(store.hasPendingSave(for: noteID) == true)

        await store.flushSave(noteID: noteID)
        let conflict = try #require(store.conflictedDrafts[noteID])
        #expect(conflict.localHTMLBody == "<div><h1>未保存编辑</h1></div>")
        #expect(conflict.localPlainText == "未保存编辑")
    }

    @Test("WorkspaceStore respects dirty 140ms editor buffer during freshness probes and promotes it into conflict drafts")
    @MainActor
    func workspaceStoreDirtyEditorBlocksFreshnessAndPromotesToConflictDraft() async throws {
        let backend = MockNoteBackend()
        let store = WorkspaceStore(
            backend: backend,
            metadataStore: InMemoryMetadataStore(),
            debounceDuration: .milliseconds(20)
        )
        await store.loadFolders()
        await store.refreshActiveWorkspace()

        let noteID = try #require(store.notes.first?.id)
        let loaded = try await store.loadNoteContent(id: noteID)

        var editorIsDirty = true
        let token = UUID()
        store.registerPendingEditCommitter(
            for: noteID,
            token: token,
            isDirty: { editorIsDirty },
            commit: {
                editorIsDirty = false
                if store.conflictedDrafts[noteID] != nil {
                    store.updateConflictedDraft(
                        noteID: noteID,
                        localHTMLBody: "<div><h1>最新 140ms 按键</h1></div>",
                        localPlainText: "最新 140ms 按键",
                        title: "最新 140ms 按键",
                        snippet: ""
                    )
                }
            }
        )
        defer { store.unregisterPendingEditCommitter(token: token) }

        #expect(store.hasPendingSave(for: noteID) == true)

        // External edit arrives while the user is mid-keystroke (inside the 140ms buffer).
        await backend.simulateExternalEdit(
            id: noteID,
            htmlBody: "<div><h1>远端改动</h1></div>",
            modifiedAt: loaded.modifiedAt.addingTimeInterval(15)
        )

        // Exercise the same batch probe as the mounted editor during a dirty keystroke.
        store.registerOpenEditor(noteID: noteID, token: token)
        defer { store.unregisterOpenEditor(token: token) }
        let before = await backend.recordedFolderStateProbeCount()
        _ = await store.checkOpenEditorsFreshness()
        #expect(await backend.recordedFolderStateProbeCount() == before + 1)
        #expect(store.externalChangeRevisions[noteID] == nil)

        // Now an earlier debounced save hits OCC conflict while the editor has fresher 140ms buffered keystrokes.
        store.scheduleSave(
            noteID: noteID,
            htmlBody: "<div><h1>较早按键</h1></div>",
            expectedModifiedAt: loaded.modifiedAt,
            optimisticPlainText: "较早按键"
        )
        try await Task.sleep(for: .milliseconds(90))

        // The committer must have been invoked automatically on conflict to promote the fresher 140ms buffer!
        let conflict = try #require(store.conflictedDrafts[noteID])
        #expect(conflict.localPlainText == "最新 140ms 按键")
        #expect(conflict.localHTMLBody == "<div><h1>最新 140ms 按键</h1></div>")
    }

    @Test("Restyling typing attributes preserves manual strikethrough and updates its ink")
    @MainActor
    func restyledStrikeAttributes() throws {
        let lightTokens = PaperTheme().surfaceTokens(for: .mint, isDarkAppearance: false)
        let darkTokens = PaperTheme().surfaceTokens(for: .mint, isDarkAppearance: true)
        let initialTypography = NoteTypography(tokens: lightTokens, baseFontSize: 14)
        let updatedTypography = NoteTypography(tokens: darkTokens, baseFontSize: 16)

        let existing = initialTypography.attributes(for: .body, isStrikethrough: true)
        let restyled = updatedTypography.restyledTypingAttributes(from: existing)

        let fg = try #require(restyled[.foregroundColor] as? NSColor)
        let strike = restyled[.strikethroughStyle] as? Int
        #expect(fg == updatedTypography.primaryTextColor)
        #expect(restyled[.strikethroughColor] as? NSColor == updatedTypography.secondaryTextColor)
        #expect(strike == NSUnderlineStyle.single.rawValue)
    }

    @Test("Optimistic note creation opens in 0ms, preserves edits/color/pin typed mid-creation, and promotes ID seamlessly")
    @MainActor
    func optimisticNoteCreationPromotesEditsAndMetadataSeamlessly() async throws {
        let backend = MockNoteBackend()
        let store = WorkspaceStore(
            backend: backend,
            metadataStore: InMemoryMetadataStore(),
            debounceDuration: .milliseconds(20)
        )
        await store.loadFolders()
        await store.refreshActiveWorkspace()

        var promotedPair: (draft: NoteID, real: NoteID)?
        store.onDraftNotePromoted = { draftID, realID in
            promotedPair = (draftID, realID)
        }

        // Synchronous 0ms creation inserts draft immediately at index 0 with seeded cache.
        let draft = try #require(store.beginOptimisticNoteCreation())
        #expect(store.notes.first?.id == draft.id)
        #expect(store.isPendingDraftNote(draft.id) == true)
        #expect(store.cachedNoteContent(for: draft.id) != nil)

        // User immediately types, changes color, and pins the sticky note BEFORE Apple Notes returns.
        store.setColor(.mint, for: draft.id)
        store.togglePin(for: draft.id)
        store.scheduleSave(
            noteID: draft.id,
            htmlBody: "<div><h1>零延迟输入</h1></div><div>立刻生效</div>",
            optimisticTitle: "零延迟输入",
            optimisticSnippet: "立刻生效",
            optimisticPlainText: "零延迟输入\n立刻生效"
        )

        // Wait for promotion & flush all saves to backend.
        let confirmedID = try #require(await store.awaitDraftResolution(for: draft.id))
        #expect(confirmedID != draft.id)
        #expect(promotedPair?.draft == draft.id)
        #expect(promotedPair?.real == confirmedID)
        #expect(store.promotedOrigin(for: confirmedID) == draft.id)

        await store.flushSave(noteID: confirmedID)

        let promotedNote = try #require(store.notes.first(where: { $0.id == confirmedID }))
        #expect(promotedNote.color == .mint)
        #expect(promotedNote.isPinned == true)
        #expect(promotedNote.title == "零延迟输入")

        let persisted = try await backend.fetchNoteContent(id: confirmedID)
        #expect(persisted.title == "零延迟输入")
        #expect(persisted.htmlBody.contains("立刻生效"))
    }

    @Test("Deleting an optimistic draft mid-creation removes it in 0ms and cleans up the backend note once created")
    @MainActor
    func deletingOptimisticDraftBeforeCreationCleansUpBackend() async throws {
        let backend = MockNoteBackend()
        let store = WorkspaceStore(
            backend: backend,
            metadataStore: InMemoryMetadataStore(),
            debounceDuration: .milliseconds(20)
        )
        await store.loadFolders()
        await store.refreshActiveWorkspace()

        let initialCount = store.notes.count
        let draft = try #require(store.beginOptimisticNoteCreation())
        #expect(store.notes.count == initialCount + 1)

        // User immediately deletes the draft before the backend task finishes.
        try await store.deleteNote(id: draft.id)
        #expect(store.notes.count == initialCount)
        #expect(store.notes.contains(where: { $0.id == draft.id }) == false)

        // Allow background creation + cleanup deletion to settle.
        _ = await store.awaitDraftResolution(for: draft.id)
        try await Task.sleep(for: .milliseconds(60))

        let folderID = try #require(store.activeFolderID)
        let backendSummaries = try await backend.fetchNoteSummaries(in: folderID)
        #expect(backendSummaries.count == initialCount)
    }

    @Test("External deletion in Apple Notes removes note in 1 lightweight probe without redundant summary fetch")
    @MainActor
    func externalDeleteReflectedImmediatelyViaLightweightProbe() async throws {
        let backend = MockNoteBackend()
        let store = WorkspaceStore(
            backend: backend,
            metadataStore: InMemoryMetadataStore()
        )
        await store.loadFolders()
        await store.refreshActiveWorkspace()

        let targetID = try #require(store.notes.first?.id)
        _ = try await store.loadNoteContent(id: targetID)
        #expect(store.cachedNoteContent(for: targetID) != nil)

        let summaryFetchesBefore = await backend.recordedSummaryFetchCount()
        let initialCount = store.notes.count

        // Delete directly in Apple Notes without going through StickyNote.
        await backend.simulateExternalDelete(id: targetID)

        let folderMissing = await store.checkWorkspaceChangesIfNeeded(minInterval: .zero)
        #expect(folderMissing == false)
        #expect(store.notes.count == initialCount - 1)
        #expect(store.notes.contains(where: { $0.id == targetID }) == false)
        #expect(store.cachedNoteContent(for: targetID) == nil)
        // Pure deletion must complete via the 1-round-trip lightweight probe with zero full summary refetch.
        #expect(await backend.recordedSummaryFetchCount() == summaryFetchesBefore)

        // Subsequent unchanged probe stays a zero-churn no-op.
        _ = await store.checkWorkspaceChangesIfNeeded(minInterval: .zero)
        #expect(await backend.recordedSummaryFetchCount() == summaryFetchesBefore)
    }

    @Test("External folder move out and move in (even with unchanged modifiedAt) reflect immediately")
    @MainActor
    func externalMoveOutAndMoveInReflectedImmediately() async throws {
        let backend = MockNoteBackend()
        let store = WorkspaceStore(
            backend: backend,
            metadataStore: InMemoryMetadataStore()
        )
        await store.loadFolders()
        await store.refreshActiveWorkspace()

        let movedOutID = try #require(store.notes.first?.id)
        let movedInID = NoteID("mock://note/5") // Initially lives in `sampleWorkFolderID`
        #expect(store.notes.contains(where: { $0.id == movedInID }) == false)

        let summaryFetchesBeforeMoveOut = await backend.recordedSummaryFetchCount()

        // 1. Move a note OUT of the active folder in Apple Notes (keeping modifiedAt unchanged).
        await backend.simulateExternalMove(id: movedOutID, to: MockNoteBackend.sampleWorkFolderID)
        await store.checkWorkspaceChangesIfNeeded(minInterval: .zero)

        #expect(store.notes.contains(where: { $0.id == movedOutID }) == false)
        #expect(await backend.recordedSummaryFetchCount() == summaryFetchesBeforeMoveOut)

        // 2. Move another note INTO the active folder in Apple Notes (keeping its older modifiedAt unchanged).
        let activeFolderID = try #require(store.activeFolderID)
        await backend.simulateExternalMove(id: movedInID, to: activeFolderID)
        await store.checkWorkspaceChangesIfNeeded(minInterval: .zero)

        #expect(store.notes.contains(where: { $0.id == movedInID }) == true)
        #expect(await backend.recordedSummaryFetchCount() == summaryFetchesBeforeMoveOut + 1)
    }

    @Test("External deletion of a note with unsaved local edits preserves draft and allows saving as new note")
    @MainActor
    func externalDeleteWithUnsavedEditsPreservesDraftAndRecreatesCleanly() async throws {
        let backend = MockNoteBackend()
        let store = WorkspaceStore(
            backend: backend,
            metadataStore: InMemoryMetadataStore(),
            debounceDuration: .seconds(5)
        )
        await store.loadFolders()
        await store.refreshActiveWorkspace()

        let targetID = try #require(store.notes.first?.id)
        store.setColor(.rose, for: targetID)
        store.togglePin(for: targetID)
        let loaded = try await store.loadNoteContent(id: targetID)

        // User has unsaved local edits buffered in StickyNote.
        store.scheduleSave(
            noteID: targetID,
            htmlBody: "<div><h1>绝不能丢失的草稿</h1></div><div>重要正文</div>",
            expectedModifiedAt: loaded.modifiedAt,
            optimisticTitle: "绝不能丢失的草稿",
            optimisticSnippet: "重要正文",
            optimisticPlainText: "绝不能丢失的草稿\n重要正文"
        )

        // Meanwhile, the note is deleted externally in Apple Notes.
        await backend.simulateExternalDelete(id: targetID)

        // Probe must NOT silently discard the dirty note while unsaved edits are pending.
        await store.checkWorkspaceChangesIfNeeded(minInterval: .zero)
        #expect(store.notes.contains(where: { $0.id == targetID }) == true)

        // When the pending save flushes and hits `.noteNotFound`, it converts into a remotely-deleted recovery draft.
        await store.flushSave(noteID: targetID)
        let recoveryDraft = try #require(store.conflictedDrafts[targetID])
        #expect(recoveryDraft.isDeletedRemotely == true)
        #expect(recoveryDraft.localPlainText == "绝不能丢失的草稿\n重要正文")
        #expect(store.notes.contains(where: { $0.id == targetID }) == true)

        // Subsequent probes keep the recovery draft alive without losing it or re-triggering summary fetches.
        let summaryFetchesBefore = await backend.recordedSummaryFetchCount()
        await store.checkWorkspaceChangesIfNeeded(minInterval: .zero)
        #expect(store.notes.contains(where: { $0.id == targetID }) == true)
        #expect(await backend.recordedSummaryFetchCount() == summaryFetchesBefore)

        // Recreating as a new note preserves colour/pin and cleans up the deleted ghost ID.
        let recreated = try #require(
            await store.recreateExternallyDeletedNote(
                from: targetID,
                htmlBody: recoveryDraft.localHTMLBody,
                title: "绝不能丢失的草稿"
            )
        )
        #expect(recreated.id != targetID)
        #expect(recreated.color == .rose)
        #expect(recreated.isPinned == true)
        #expect(store.notes.contains(where: { $0.id == targetID }) == false)
        #expect(store.conflictedDrafts[targetID] == nil)
        #expect(store.notes.contains(where: { $0.id == recreated.id }) == true)
    }

    @Test("External edit and external active-folder deletion are detected by workspace probe")
    @MainActor
    func externalEditAndFolderDeletionDetectedByWorkspaceProbe() async throws {
        let backend = MockNoteBackend()
        let store = WorkspaceStore(
            backend: backend,
            metadataStore: InMemoryMetadataStore()
        )
        await store.loadFolders()
        await store.refreshActiveWorkspace()

        let targetID = try #require(store.notes.first?.id)
        let loaded = try await store.loadNoteContent(id: targetID)
        let futureDate = loaded.modifiedAt.addingTimeInterval(10)

        // 1. External edit in Apple Notes triggers background summary refresh & externalChangeRevisions.
        await backend.simulateExternalEdit(
            id: targetID,
            htmlBody: "<div><h1>远端最新标题</h1></div><div>已同步更新</div>",
            modifiedAt: futureDate
        )
        let missingAfterEdit = await store.checkWorkspaceChangesIfNeeded(minInterval: .zero)
        #expect(missingAfterEdit == false)
        #expect(store.notes.first(where: { $0.id == targetID })?.title == "远端最新标题")
        #expect(store.externalChangeRevisions[targetID] == futureDate)
        #expect(store.cachedNoteContent(for: targetID) == nil)

        // 2. Deleting the entire active workspace folder reports `true` so AppDelegate can recover.
        let activeFolderID = try #require(store.activeFolderID)
        await backend.simulateExternalDeleteFolder(id: activeFolderID)
        let folderMissing = await store.checkWorkspaceChangesIfNeeded(minInterval: .zero)
        #expect(folderMissing == true)
    }
}
