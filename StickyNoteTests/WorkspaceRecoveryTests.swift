import AppKit
import Foundation
import SQLite3
import SwiftUI
import Testing
@testable import StickyNote

@MainActor
@Suite("Workspace connection and recovery")
struct WorkspaceRecoveryTests {
    @Test("Live editors recover from same-second replacements and a failed background read",
          arguments: ["manual", "probe", "retry", "manualRetry", "bodyOnly", "backdated"])
    func externalContent(_ mode: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        // AppKit may keep the hosting tree alive past the end of this test.
        // Close the SQLite handle before removing its directory, even on failure.
        do {
            try await exerciseExternalContent(mode, history: history)
        } catch {
            await history.flush()
            await history.archive.close()
            throw error
        }
        await history.archive.close()
    }

    private func exerciseExternalContent(_ mode: String, history: NoteHistory) async throws {
        _ = NSApplication.shared
        let suite = "StickyNote.external.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let backend = MockNoteBackend()
        let env = AppEnvironment(appSettings: AppSettings(defaults: defaults), backend: backend,
                                 metadataStore: InMemoryMetadataStore(), history: history)
        let store = env.workspaceStore
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let id = NoteID("mock://note/1")
        let host = NSHostingView(rootView: NoteEditorView(noteID: id).withAppEnvironment(env))
        host.sizingOptions = []
        let window = editorTestWindow(width: 440, height: 325, hosting: host)
        defer {
            window.contentView = nil
            window.close()
        }
        func waitFor(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            try #require(condition(), sourceLocation: sourceLocation)
        }
        try await waitFor { store.hasOpenEditors && mountedEditor(in: host) != nil }
        let original = try #require(store.cachedNoteContent(for: id))
        let view = try #require(mountedEditor(in: host))
        let retry = mode == "retry" || mode == "manualRetry"
        let when = original.modifiedAt.addingTimeInterval(mode == "backdated" ? -10 : retry ? 5 : 0)
        let count = await backend.recordedSummaryFetchCount()
        for text in ["外部修改一", "外部修改二"] {
            let bodyOnly = mode == "bodyOnly" || mode == "backdated"
            let title = bodyOnly ? original.title : text
            let plain = bodyOnly ? "\(title)\n\(text)" : text
            let html = bodyOnly ? "<div>\(title)</div><div>\(text)</div>" : "<div>\(text)</div>"
            await backend.simulateExternalEdit(id: id, htmlBody: html, plainText: plain, modifiedAt: when)
            if retry && text == "外部修改一" {
                await backend.failNextRead(with: .scriptExecutionFailed("短暂不可用"))
                _ = await store.checkOpenEditorsFreshness()
                try await waitFor { store.lastLoadErrorRevision != nil }
                #expect(!view.string.contains(text))
            }
            if mode == "manual" || mode == "manualRetry" {
                try #require(await store.refreshActiveWorkspace())
            } else {
                for _ in 0..<4 { _ = await store.checkOpenEditorsFreshness() }
            }
            try await waitFor { view.string.contains(text) }
            #expect(store.cachedNoteContent(for: id)?.plainText == plain)
            #expect(store.note(for: id)?.title == title)
            if bodyOnly { #expect(store.note(for: id)?.snippet == text) }
            #expect(store.lastLoadErrorRevision == nil)
        }
        if mode == "probe" { #expect(await backend.recordedSummaryFetchCount() == count) }
        #expect(await backend.recordedUpdateAttempts() == 0)
        let selection = NSRange(location: 0, length: 2)
        view.setSelectedRange(selection)
        for _ in 0..<4 { _ = await store.checkOpenEditorsFreshness() }
        #expect(view.selectedRange() == selection)
        await history.flush()
        let entries = try await history.archive.entries(for: id)
        #expect(entries.map(\.kind) == [.external, .external])
        let earliest = try #require(entries.last)
        #expect(try await history.archive.body(for: earliest.id).html == original.htmlBody)
    }

    @Test("Only connections outside settings may open the initial guidance window")
    func workspaceConnectionFailure() async throws {
        let empty = WorkspaceStore(backend: MockNoteBackend(folders: []), metadataStore: InMemoryMetadataStore())
        try #require(await empty.connectWorkspace(promptIfNeeded: false) == false)
        #expect(AppDelegate.connectionFailureUI(for: empty, inSettings: false) == .onboarding)
        #expect(AppDelegate.connectionFailureUI(for: empty, inSettings: true) == .inline)
        #expect(AppDelegate.connectionFailureUI(for: empty, inSettings: false, visibleTab: .workspace) == .inline)
        #expect(AppDelegate.connectionFailureUI(for: empty, inSettings: false, visibleTab: .general) == .onboarding)
        let denied = WorkspaceStore(backend: MockNoteBackend(permissionState: .denied), metadataStore: InMemoryMetadataStore())
        try #require(await denied.connectWorkspace(promptIfNeeded: false) == false)
        #expect(AppDelegate.connectionFailureUI(for: denied, inSettings: false) == .onboarding)
        #expect(AppDelegate.connectionFailureUI(for: denied, inSettings: true) == .inline)
        let bound = WorkspaceStore(backend: MockNoteBackend(), metadataStore: InMemoryMetadataStore())
        try #require(await bound.connectWorkspace(promptIfNeeded: false))
        #expect(AppDelegate.connectionFailureUI(for: bound, inSettings: true) == .inline)
    }

    @Test("Presenting workspace settings during connection must not start a second folder load",
          arguments: [false, true])
    func settingsDuringBootstrap(_ busy: Bool) async throws {
        _ = NSApplication.shared
        let suite = "StickyNote.bootstrap.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let backend = MockNoteBackend()
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        await store.refreshPermission()
        let request = PermissionRequestState()
        request.isRequesting = busy
        var refreshes = 0
        var mounted = false
        let view = WorkspaceSettingsTabView(onOpenAutomationSettings: {}, onRequestPermission: {},
                                            onRefresh: { refreshes += 1 }, requestState: request)
            .environment(store).environment(AppSettings(defaults: defaults)).environment(ThemeManager())
            .onAppear { mounted = true }
        let window = SettingsWindowView.makeWindow(hosting: view)
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderFront(nil)
        defer { window.close() }
        let limit = ContinuousClock.now + .seconds(2)
        // The page evaluates the guard synchronously during its appearance, including the busy path.
        while !mounted && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(mounted)
        #expect(refreshes == (busy ? 0 : 1))
        #expect(store.folders.isEmpty)
    }

    @Test("An unreachable MCP workspace can be dismissed only after saving the exact local conflict")
    func detachedConflict() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = NoteHistory(directory: directory)
        let backend = MockNoteBackend()
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore(), history: history)
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let source = try #require(store.activeFolderID)
        let id = NoteID("mock://note/1")
        _ = try await store.loadNoteContent(id: id)
        await backend.simulateExternalEdit(id: id, htmlBody: "<div>remote</div>", plainText: "remote")
        store.scheduleSave(noteID: id, htmlBody: "<div>local</div>", optimisticPlainText: "local")
        await store.flushAllSaves()
        let draft = try #require(store.conflictedDrafts[id])
        await #expect(throws: NoteBackendError.self) { try await store.dismissDetachedConflict(draft) }
        #expect(try await backend.fetchNoteContent(id: id).plainText == "remote")

        store.hasAgentAccess = { true }
        await backend.simulateExternalDeleteFolder(id: source)
        _ = await store.loadFolders()
        let original = try #require(store.conflictsOutsideDeck.first)
        func canQuit() async -> Bool {
            await AppDelegate.prepareToQuit(store: store, completed: true, cleanup: {}, confirm: { false })
        }
        #expect(await canQuit() == false)
        store.updateConflictedDraft(noteID: id, localHTMLBody: "<div>latest</div>", localPlainText: "latest",
                                    title: "latest", snippet: "")
        await history.flush()
        await #expect(throws: NoteBackendError.self) { try await store.dismissDetachedConflict(original) }
        let current = try #require(store.conflictsOutsideDeck.first)
        let cancelled = Task { try await store.dismissDetachedConflict(current) }
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(store.conflictsOutsideDeck.first?.localPlainText == "latest")

        var db: OpaquePointer?
        try #require(sqlite3_open(directory.appending(path: "versions.sqlite").path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        try #require(sqlite3_exec(db, "CREATE TRIGGER full BEFORE INSERT ON versions BEGIN SELECT RAISE(ABORT,'full'); END;",
                                  nil, nil, nil) == SQLITE_OK)
        await #expect(throws: HistoryError.self) { try await store.dismissDetachedConflict(current) }
        #expect(store.conflictedDrafts[id]?.localPlainText == "latest")
        #expect(await canQuit() == false)
        try #require(sqlite3_exec(db, "DROP TRIGGER full", nil, nil, nil) == SQLITE_OK)
        try await store.dismissDetachedConflict(current)
        #expect(store.conflictedDrafts.isEmpty)
        #expect(await canQuit())
        let versions = try await history.archive.entries(for: id)
        #expect(!versions.contains { $0.kind == .draft })
        let version = try #require(versions.first)
        #expect(try await history.archive.body(for: version.id).html == "<div>latest</div>")
    }
}
