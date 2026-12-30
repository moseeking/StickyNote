import AppKit
import SwiftUI
import Testing
@testable import StickyNote

@MainActor
@Suite("Live editor language changes")
struct LiveEditorLanguageTests {
    // Observe the locale that actually reached the mounted editor tree.
    private struct LanguageProbe: View {
        @Environment(\.locale) private var locale
        let report: (String?) -> Void

        var body: some View {
            Color.clear.onChange(of: locale, initial: true) { report(locale.language.languageCode?.identifier) }
        }
    }

    @Test("Deferred AppKit layout observes the locale that created the root view", .deckDisplay, IsolatedLanguage())
    func deferredLayout() async {
        let local = AppLocalization.shared
        let launch = AppLocalization.launchLanguage
        let alternate = launch == "en" ? "zh-Hans" : "en"
        local.apply(alternate)
        var codes: [String] = []
        let root = LanguageProbe { if let code = $0 { codes.append(code) } }.modifier(AppLocaleModifier())

        // AppKit can create and update the view in a later turn of the main run loop,
        // outside the task that constructed it. Never change the process-wide locale.
        let outside: Bool = await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                let host = NSHostingView(rootView: root)
                let window = editorTestWindow(width: 180, height: 120, hosting: host)
                for language in [alternate, launch, alternate] {
                    local.apply(language)
                    host.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                }
                window.close()
                continuation.resume(returning: AppLocalization.shared !== local)
            }
        }
        #expect(outside)
        #expect(codes == (launch == "en" ? ["zh", "en", "zh"] : ["en", "zh", "en"]))
    }

    @Test("Changing language preserves the live document, marked text, undo and scroll position", .deckDisplay, IsolatedLanguage())
    func preservesEditingSession() async throws {
        let suite = "StickyNote.LiveEditor.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let directory = URL.temporaryDirectory.appending(path: suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let history = NoteHistory(directory: directory)
        let settings = AppSettings(defaults: defaults, defaultsDomain: suite)
        defer { settings.selectLanguage(.system) }
        let backend = MockNoteBackend()
        let env = AppEnvironment(appSettings: settings, backend: backend,
                                 metadataStore: InMemoryMetadataStore(), history: history)
        let store = env.workspaceStore
        let id = NoteID("mock://note/1")
        let lines = (1...60).map { "Line \($0) 📝 中文" }
        let original = lines.joined(separator: "\n")
        await backend.simulateExternalEdit(id: id, htmlBody: lines.map { "<div>\($0)</div>" }.joined(), plainText: original)
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        var code: String?
        let host = NSHostingView(rootView: NoteEditorView(noteID: id)
            .overlay { LanguageProbe { code = $0 }.allowsHitTesting(false) }
            .withAppEnvironment(env))
        host.sizingOptions = []
        let window = editorTestWindow(width: 380, height: 275, hosting: host)
        defer { window.close() }

        func waitFor(_ ready: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while !ready() && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
            }
            try #require(ready())
        }

        var failure: Error?
        do {
            try await waitFor { code != nil && mountedEditor(in: host)?.string == original }
            let systemCode = try #require(code)
            let editor = try #require(mountedEditor(in: host))
            let clip = try #require(editor.enclosingScrollView?.contentView)
            try #require(window.makeFirstResponder(editor))
            let selection = (original as NSString).range(of: "Line 40")
            editor.setSelectedRange(selection)
            // Keep the selection well inside the viewport so AppKit won't
            // automatically reveal another line at the start of composition.
            editor.scrollRangeToVisible(selection)
            try await waitFor { clip.bounds.minY > 0 }
            clip.scroll(to: NSPoint(x: 0, y: clip.bounds.minY + 72))
            window.displayIfNeeded()

            func change(_ choice: AppLanguage, to expectedCode: String) {
                let text = editor.string
                let range = editor.selectedRange()
                let marked = editor.markedRange()
                let offset = clip.bounds.minY
                settings.selectLanguage(choice)
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                #expect(code == expectedCode)
                #expect(mountedEditor(in: host) === editor)
                #expect(window.firstResponder === editor)
                #expect(editor.string == text)
                #expect(editor.selectedRange() == range)
                #expect(editor.markedRange() == marked)
                #expect(abs(clip.bounds.minY - offset) < 1, "Unexpected scroll during \(choice)")
            }

            change(.english, to: "en")
            editor.setMarkedText("pinyin", selectedRange: NSRange(location: 3, length: 0), replacementRange: selection)
            #expect(editor.hasMarkedText())
            change(.simplifiedChinese, to: "zh")
            change(.system, to: systemCode)
            await store.flushAllSaves()
            #expect(await backend.recordedUpdateAttempts() == 0)
            #expect(editor.committedSnapshot()?.string == original)
            editor.insertText("拼音", replacementRange: NSRange(location: NSNotFound, length: 0))
            let edited = original.replacingOccurrences(of: "Line 40", with: "拼音")
            try #require(editor.string == edited && !editor.hasMarkedText())
            await store.flushAllSaves()
            let undo = try #require(editor.undoManager)
            try #require(undo.canUndo)
            change(.english, to: "en")
            change(.simplifiedChinese, to: "zh")
            change(.system, to: systemCode)
            await store.flushAllSaves()
            #expect(await backend.recordedUpdateAttempts() == 1)
            #expect(try await backend.fetchNoteContent(id: id).plainText == edited)
            try #require(editor.undoManager === undo && undo.canUndo)
            undo.undo()
            #expect(editor.string == original)
            undo.redo()
            #expect(editor.string == edited)
        } catch { failure = error }
        window.contentView = nil
        await store.flushAllSaves()
        await history.archive.close()
        if let failure { throw failure }
    }
}
