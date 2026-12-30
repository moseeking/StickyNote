import AppKit
import Testing
@testable import StickyNote

@MainActor
@Suite("Floating window lifecycle")
struct FloatingWindowLifecycleTests {
    @Test("Finish composition before seeding a floating editor or replacing the deck document", .deckDisplay,
          arguments: ["button", "drag", "switch", "collapse"])
    func handoffComposition(_ action: String) async throws {
        _ = NSApplication.shared
        let (settings, clearSettings) = try makeTestSettings()
        defer { clearSettings() }
        settings.deckRestStyle = .alwaysOpen
        let backend = MockNoteBackend()
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let note = try await store.createNote(htmlBody: "<div>原文</div>", plainText: "原文")
        let theme = ThemeManager()
        let manager = FloatingWindowManager(workspaceStore: store, themeManager: theme, appSettings: settings)
        let deck = DeckController(workspaceStore: store, themeManager: theme, appSettings: settings)
        deck.connectFloatingWindows(manager)
        defer { manager.closeAllFloatingNotes(); deck.teardown() }
        let previous = Set(NSApp.windows)
        deck.show()
        deck.stateMachine.pointerEnteredDeck()
        deck.openNote(note.id)
        let panel = try #require(NSApp.windows.first { $0 is DeckPanel && !previous.contains($0) })
        let limit = ContinuousClock.now + .seconds(2)
        while mountedEditor(in: panel.contentView)?.string != "原文", ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(10))
        }
        let text = try #require(mountedEditor(in: panel.contentView))
        try #require(panel.makeFirstResponder(text))
        text.insertText("中文", replacementRange: NSRange(location: 0, length: 2))
        text.setMarkedText("かな", selectedRange: NSRange(location: 2, length: 0),
                           replacementRange: NSRange(location: 2, length: 0))
        try #require(text.hasMarkedText())
        switch action {
        case "button": deck.onRequestDetachToFloating?(note.id, nil)
        case "drag":
            let point = CGPoint(x: panel.frame.midX, y: panel.frame.maxY - 18)
            let context = HeaderDetachDragContext(startMouse: point, currentMouse: CGPoint(x: point.x - 200, y: point.y),
                                                  headerTopY: panel.frame.maxY, sourceWindowFrame: panel.frame)
            let handoff = try #require(deck.onRequestLiveDetachDrag?(note.id, context))
            let frame = handoff.window.frame
            let screens = NSScreen.screens.map(\.visibleFrame)
            let screen = try #require(FloatingWindowGeometry.preferredScreen(for: frame, in: screens))
            handoff.onFinishDrag(nil)
            #expect(handoff.window.frame == FloatingWindowGeometry.settleDroppedFrame(frame, within: screen))
        case "switch": deck.createAndOpenNewNote()
        default: deck.toggleDeck()
        }
        #expect(!text.hasMarkedText())
        #expect(store.cachedNoteContent(for: note.id)?.plainText == "中文かな")
        let detached = action == "button" || action == "drag"
        if detached {
            let floating = try #require(NSApp.windows.compactMap { $0 as? FloatingNotePanel }.first { $0.delegate === manager })
            floating.contentView?.layoutSubtreeIfNeeded()
            let target = try #require(mountedEditor(in: floating.contentView))
            try #require(target.string == "中文かな")
            target.insertText("。", replacementRange: NSRange(location: 4, length: 0))
        }
        await store.flushAllSaves()
        let expected = detached ? "中文かな。" : "中文かな"
        #expect(try await backend.fetchNoteContent(id: note.id).htmlBody == "<div>\(expected)</div>")
        #expect(store.conflictedDrafts.isEmpty)
    }

    @Test("Detached paper flies above the deck without pinning its window", .deckDisplay, .deckMotion,
          arguments: [false, true])
    func detachLevel(_ pinned: Bool) throws {
        let panel = FloatingNotePanel(noteID: NoteID("mock://flight"),
            contentRect: CGRect(x: 160, y: 160, width: 340, height: 320))
        defer { panel.close() }
        panel.applyPinState(isPinned: pinned, showOverFullScreen: false)
        let level = panel.level
        let source = try #require(PaperSnapshot.capture(panel))
        for deckLevel: NSWindow.Level in [.floating, .statusBar] {
            let flight = try #require(NotePaperFlight.detach(source, into: panel, stock: NSColor.yellow.cgColor,
                                                            deckLevel: deckLevel))
            defer { flight.finish() }
            let overlay = try #require(panel.childWindows?.first)
            #expect(overlay.collectionBehavior.contains(.fullScreenPrimary))
            #expect(!overlay.collectionBehavior.contains(.fullScreenAuxiliary))
            #expect(overlay.level > max(level, deckLevel))
            #expect(panel.level == level)
            panel.arrival = flight
            panel.applyPinState(isPinned: pinned, showOverFullScreen: true)
            #expect(overlay.collectionBehavior.contains(.fullScreenAuxiliary))
            panel.applyPinState(isPinned: !pinned, showOverFullScreen: false)
            #expect(overlay.collectionBehavior.contains(.fullScreenPrimary))
            #expect(overlay.level > max(panel.level, deckLevel))
            panel.applyPinState(isPinned: pinned, showOverFullScreen: false)
            #expect(overlay.level > max(panel.level, deckLevel))
            #expect(panel.level == level)
        }
    }

    @Test("Same-frame typing survives an agent update and opening in Notes",
          arguments: ["type", "flush", "compose"], [true, false])
    func deliveryAndTyping(_ action: String, reveal: Bool) async throws {
        _ = NSApplication.shared
        let suite = "StickyNoteTests.remoteDelivery.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let backend = MockNoteBackend()
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let note = try await store.createNote(htmlBody: "<div>起初</div>", plainText: "起初")
        let manager = FloatingWindowManager(workspaceStore: store, themeManager: ThemeManager(),
                                            appSettings: AppSettings(defaults: defaults))
        defer { manager.closeAllFloatingNotes() }
        manager.openFloatingNote(id: note.id)
        let panel = try #require(NSApp.windows.compactMap { $0 as? FloatingNotePanel }.first {
            $0.noteID == note.id && $0.delegate === manager
        })
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        let limit = ContinuousClock.now + .seconds(2)
        while mountedEditor(in: panel.contentView)?.string != "起初", ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(10))
        }
        let editor = try #require(mountedEditor(in: panel.contentView))
        panel.makeFirstResponder(editor)
        if reveal {
            NotificationCenter.default.post(name: .stickyNoteRequestOpenInNotes, object: nil,
                                            userInfo: [Notification.stickyNoteFindTargetNoteIDKey: note.id])
        } else {
            let remote = try await store.readForAgent(note.id, in: note.folderID)
            _ = try await store.writeForAgent(remote, in: note.folderID, html: "<div>远端</div>", text: "远端")
        }
        // Do not yield to SwiftUI between delivery and input.
        let end = NSRange(location: editor.string.utf16.count, length: 0)
        if action == "compose" {
            editor.setMarkedText("shu", selectedRange: NSRange(location: 3, length: 0), replacementRange: end)
        } else {
            editor.insertText("输入", replacementRange: end)
            if action == "flush" { store.commitPendingEditorEdits(for: note.id) }
        }
        try await Task.sleep(for: .milliseconds(70))
        if action == "compose" {
            try #require(editor.hasMarkedText())
            editor.insertText("输入", replacementRange: editor.markedRange())
        }
        await store.flushSave(noteID: note.id)
        if reveal { #expect(await backend.recordedOpenedNoteIDs() == [note.id]) }
        let expected = reveal ? "起初输入" : "远端输入"
        #expect(editor.string == expected)
        #expect(store.conflictedDrafts[note.id] == nil)
        #expect(try await backend.fetchNoteContent(id: note.id).htmlBody == "<div>\(expected)</div>")
    }

    @Test("A minimum bottom-docked window still shows the note when Find and a conflict coexist")
    func minimumPaperWithConflict() async throws {
        _ = NSApplication.shared
        let (settings, clearSettings) = try makeTestSettings()
        defer { clearSettings() }
        settings.deckEdge = .bottom
        settings.editorFontSize = 24
        let backend = MockNoteBackend()
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        await store.loadFolders()
        await store.switchWorkspace(to: MockNoteBackend.sampleWorkspaceFolderID)
        let id = NoteID("mock://note/2")
        let original = try await store.loadNoteContent(id: id)
        let manager = FloatingWindowManager(workspaceStore: store, themeManager: ThemeManager(), appSettings: settings)
        defer { manager.closeAllFloatingNotes() }
        manager.openFloatingNote(id: id)
        let panel = try #require(NSApp.windows.compactMap { $0 as? FloatingNotePanel }.first {
            $0.noteID == id && $0.delegate === manager
        })
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        panel.setFrame(CGRect(origin: panel.frame.origin, size: FloatingWindowGeometry.minimumSize), display: true)
        func waitUntil(_ predicate: () -> Bool) async throws {
            let limit = ContinuousClock.now + .seconds(2)
            while !predicate(), ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(predicate())
        }
        try await waitUntil { mountedEditor(in: panel.contentView)?.string.isEmpty == false }
        let editor = try #require(mountedEditor(in: panel.contentView))
        let viewport = try #require(editor.enclosingScrollView?.contentView)
        let remote = "<div>修改后的远端正文</div>"
        let local = "本地草稿 > 15:00"
        await backend.simulateExternalEdit(id: id, htmlBody: remote, modifiedAt: original.modifiedAt)
        editor.insertText(local, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        await store.flushAllSaves()
        try await waitUntil { store.conflictedDrafts[id] != nil }
        editor.onRequestFind?()
        try await waitUntil { firstTestView(NSTextField.self, in: panel.contentView) != nil }
        try await Task.sleep(for: .milliseconds(300))
        #expect(viewport.bounds.height >= 64)
        #expect(editor.string == local)
        #expect(store.conflictedDrafts[id]?.localPlainText == local)
        #expect(try await backend.fetchNoteContent(id: id).htmlBody == remote)
    }

    @Test("The full-screen preference updates live windows without changing ordinary desktop membership", .deckDisplay)
    func fullScreenPreference() async throws {
        let (settings, clear) = try makeTestSettings()
        defer { clear() }
        settings.showOverFullScreenApps = false
        let backend = MockNoteBackend()
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let note = try await store.createNote(htmlBody: "<div>原文</div>", plainText: "原文")
        let theme = ThemeManager()
        let manager = FloatingWindowManager(workspaceStore: store, themeManager: theme, appSettings: settings)
        let deck = DeckController(workspaceStore: store, themeManager: theme, appSettings: settings)
        defer { manager.closeAllFloatingNotes(); deck.teardown() }
        deck.show()
        let rail = try #require(deck.panel)
        manager.openFloatingNote(id: note.id)
        let sheet = try #require(NSApp.windows.compactMap { $0 as? FloatingNotePanel }.first { $0.delegate === manager })
        let deadline = ContinuousClock.now + .seconds(2)
        while mountedEditor(in: sheet.contentView)?.string != "原文", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let editor = try #require(mountedEditor(in: sheet.contentView))
        try #require(sheet.makeFirstResponder(editor))
        let selection = NSRange(location: 1, length: 1)
        editor.setSelectedRange(selection)
        for (enabled, pinned) in [(false, false), (true, false), (true, true), (false, true), (false, false)] {
            if store.note(for: note.id)?.isPinned != pinned { store.togglePin(for: note.id) }
            settings.showOverFullScreenApps = enabled
            let limit = ContinuousClock.now + .seconds(1)
            while (rail.collectionBehavior.contains(.fullScreenAuxiliary) != enabled ||
                   sheet.collectionBehavior.contains(.fullScreenAuxiliary) != enabled ||
                   sheet.collectionBehavior.contains(.canJoinAllSpaces) != pinned), ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(5))
            }
            for window in [rail as NSWindow, sheet] {
                #expect(window.collectionBehavior.contains(.fullScreenPrimary) == !enabled)
                #expect(window.collectionBehavior.contains(.fullScreenAuxiliary) == enabled)
            }
            #expect(rail.collectionBehavior.contains(.canJoinAllSpaces))
            #expect(sheet.collectionBehavior.contains(.canJoinAllSpaces) == pinned)
            #expect(sheet.collectionBehavior.contains(.moveToActiveSpace) == !pinned)
            #expect(sheet.firstResponder === editor && editor.selectedRange() == selection)
            #expect(editor.string == "原文")
        }
        #expect(await backend.recordedUpdateAttempts() == 0)
    }

    @Test("Reopen without intervening edits and while a pin change is queued")
    func reopen() async throws {
        _ = NSApplication.shared
        let (settings, clearSettings) = try makeTestSettings()
        defer { clearSettings() }
        settings.showOverFullScreenApps = true
        let backend = MockNoteBackend()
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        await store.loadFolders()
        await store.switchWorkspace(to: MockNoteBackend.sampleWorkspaceFolderID)
        let id = NoteID("mock://note/1")
        _ = try await store.loadNoteContent(id: id)
        let manager = FloatingWindowManager(workspaceStore: store, themeManager: ThemeManager(), appSettings: settings)
        defer { manager.closeAllFloatingNotes() }

        func open() throws -> FloatingNotePanel {
            manager.openFloatingNote(id: id)
            return try #require(NSApp.windows.compactMap { $0 as? FloatingNotePanel }.first {
                $0.noteID == id && $0.delegate === manager && $0.isVisible
            })
        }

        func waitFor(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(1)
            while !condition(), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(condition())
        }

        for _ in 0..<4 {
            let panel = try open()
            panel.close()
            #expect(manager.floatingNoteIDs.isEmpty)
        }
        let previous = try open()
        store.togglePin(for: id)
        manager.closeFloatingNote(id: id)
        let current = try open()
        #expect(previous !== current)
        try await waitFor { current.level == .statusBar }
        settings.showOverFullScreenApps = false
        try await waitFor { current.level == NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1) }
        store.togglePin(for: id)
        try await waitFor { current.level == .normal }

        await backend.simulateExternalDelete(id: id)
        _ = await store.refreshActiveWorkspace()
        try await waitFor { manager.floatingNoteIDs.isEmpty }
        #expect(!current.isVisible)
        #expect(await backend.recordedUpdateAttempts() == 0)
    }
}
