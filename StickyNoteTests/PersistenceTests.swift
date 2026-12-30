import Foundation
import Testing
@testable import StickyNote

@Suite("Persistence Module")
struct PersistenceTests {
    @Test("MCP starts disabled, rotates a private token and revokes access on disable")
    @MainActor
    func mcpAccessLifecycle() throws {
        let suite = "StickyNoteTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appending(path: suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let settings = AppSettings(defaults: defaults, mcpDirectory: directory)
        #expect(settings.mcpToken == nil)
        #expect(!settings.mcpAllowsWrites)
        settings.mcpAllowsWrites = true
        #expect(!settings.mcpAllowsWrites)
        settings.setMCPEnabled(true)
        let initial = try #require(settings.mcpToken)
        #expect(initial.wholeMatch(of: /[0-9a-f]{64}/) != nil)
        #expect(!settings.mcpAllowsWrites)
        #expect(!defaults.dictionaryRepresentation().values.contains { ($0 as? String) == initial })
        let file = try #require(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        #expect(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        settings.mcpAllowsWrites = true
        settings.rotateMCPToken()
        #expect(!FileManager.default.fileExists(atPath: file.path))
        // Simulate an existing credential created by an older version.
        var rotated = try #require(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        var values = URLResourceValues()
        values.isExcludedFromBackup = false
        try rotated.setResourceValues(values)
        let restored = AppSettings(defaults: defaults, mcpDirectory: directory)
        let reloaded = URL(filePath: rotated.path)
        #expect(try reloaded.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        #expect(restored.mcpToken != nil)
        #expect(restored.mcpToken != initial)
        #expect(restored.mcpToken == settings.mcpToken)
        #expect(restored.mcpAllowsWrites)
        restored.setMCPEnabled(false)
        let revoked = AppSettings(defaults: defaults, mcpDirectory: directory)
        #expect(revoked.mcpToken == nil)
        #expect(!revoked.mcpAllowsWrites)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        revoked.setMCPEnabled(true)
        #expect(revoked.mcpToken != settings.mcpToken)
        #expect(!revoked.mcpAllowsWrites)
    }

    @Test("MCP rejects credentials with unsafe permissions")
    @MainActor
    func mcpInvalidCredentials() throws {
        let suite = "StickyNoteTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appending(path: suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let settings = AppSettings(defaults: defaults, mcpDirectory: directory)
        settings.setMCPEnabled(true)
        settings.mcpAllowsWrites = true
        let file = try #require(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        let restored = AppSettings(defaults: defaults, mcpDirectory: directory)
        #expect(restored.mcpToken == nil)
        #expect(!restored.mcpAllowsWrites)
        #expect(restored.mcpCredentialError != nil)
        restored.setMCPEnabled(true)
        #expect(restored.mcpCredentialError == nil)
        #expect(restored.mcpToken != nil)
        #expect(!restored.mcpAllowsWrites)
    }

    @Test("LocalMetadataStore persists and reloads UI metadata on disk without storing bodies")
    @MainActor
    func localMetadataStoreDiskRoundTrip() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "StickyNoteTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        let metadataURL = tempDir.appending(path: "ui-metadata.json", directoryHint: .notDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let noteID = NoteID("x-coredata://note/42")
        let staleID = NoteID("x-coredata://note/old")
        let frame = NoteRect(x: 120, y: 240, width: 320, height: 380)

        let writer = LocalMetadataStore(fileURL: metadataURL)
        writer.save(
            NoteUIState(color: .sky, deckOrder: 2, isPinned: true, floatingFrame: frame),
            for: noteID
        )
        writer.save(NoteUIState(color: .rose, deckOrder: 5, isPinned: false), for: staleID)
        writer.removeState(for: staleID)

        let reader = LocalMetadataStore(fileURL: metadataURL)
        let loaded = reader.uiState(for: noteID)
        #expect(loaded?.color == .sky)
        #expect(loaded?.deckOrder == 2)
        #expect(loaded?.isPinned == true)
        #expect(loaded?.floatingFrame == frame)
        #expect(reader.uiState(for: staleID) == nil)
    }

    @Test("LocalMetadataStore async coalesced persistence flushes cleanly off MainActor")
    @MainActor
    func localMetadataStoreAsyncCoalescedFlush() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appending(path: "StickyNoteTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        let metadataURL = tempDir.appending(path: "ui-metadata.json", directoryHint: .notDirectory)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let noteID = NoteID("x-coredata://note/async-99")
        let writer = LocalMetadataStore(fileURL: metadataURL, immediateDiskWrites: false)
        // Rapid burst of updates coalesces to background I/O without blocking MainActor.
        for order in 0..<25 {
            writer.save(NoteUIState(color: .mint, deckOrder: order, isPinned: order == 24), for: noteID)
        }
        #expect(writer.uiState(for: noteID)?.deckOrder == 24)
        await writer.flushPendingWrites()

        let reader = LocalMetadataStore(fileURL: metadataURL)
        let loaded = reader.uiState(for: noteID)
        #expect(loaded?.color == .mint)
        #expect(loaded?.deckOrder == 24)
        #expect(loaded?.isPinned == true)
    }

    @Test("A failed metadata write remains pending for quit even without another edit",
          arguments: [true, false], [true, false])
    @MainActor
    func retryFailedMetadataWrite(immediate: Bool, synchronousQuit: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "ui-metadata.json")
        let note = NoteID("mock://metadata/retry")
        let state = NoteUIState(color: .sky, deckOrder: 8, isPinned: true)
        // Block directory creation deterministically, even on a privileged test host.
        try Data("blocked".utf8).write(to: directory)
        let store = LocalMetadataStore(fileURL: url, immediateDiskWrites: immediate)
        store.save(state, for: note)
        if !immediate { await store.flushPendingWrites() }
        #expect(store.uiState(for: note) == state)
        #expect(!FileManager.default.fileExists(atPath: url.path))

        try FileManager.default.removeItem(at: directory)
        if synchronousQuit {
            store.flushPendingWritesSync()
        } else {
            await store.flushPendingWrites()
        }
        #expect(LocalMetadataStore(fileURL: url).uiState(for: note) == state)
    }

    @Test("A synchronous quit flush supersedes the first queued write, including directory creation")
    @MainActor
    func firstWriteDuringQuit() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let note = NoteID("mock://metadata/first")
        for index in 0..<32 {
            let url = directory.appending(path: "\(index)/ui-metadata.json")
            let store = LocalMetadataStore(fileURL: url, immediateDiskWrites: false)
            let initial = NoteUIState(color: .sky, deckOrder: index)
            let latest = NoteUIState(color: .rose, deckOrder: index + 1, isPinned: true)
            store.save(initial, for: note)
            let background = Task { await store.flushPendingWrites() }
            await Task.yield()
            if index.isMultiple(of: 2) { store.save(latest, for: note) }
            store.flushPendingWritesSync()
            let expected = index.isMultiple(of: 2) ? latest : initial
            #expect(LocalMetadataStore(fileURL: url).uiState(for: note) == expected)
            await background.value
            #expect(LocalMetadataStore(fileURL: url).uiState(for: note) == expected)
        }
    }

    @Test("AppSettings persists preferences and clamps numeric ranges")
    @MainActor
    func appSettingsPersistenceAndClamping() {
        let suiteName = "StickyNoteTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            Issue.record("Failed to create isolated UserDefaults suite")
            return
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(defaults: defaults)
        #expect(settings.deckTabLimit == 5)
        settings.deckTabLimit = 3
        settings.workspaceFolderID = NoteFolderID("folder://workspace")
        settings.archiveFolderID = NoteFolderID("folder://archive")
        settings.deckEdge = .left
        settings.deckRestStyle = .alwaysOpen
        #expect(settings.deckVerticalPosition == 0.5)
        settings.deckVerticalPosition = 0.23
        settings.deckScale = 9.9
        settings.editorFontSize = 4.0
        settings.showOverFullScreenApps = false

        let reloaded = AppSettings(defaults: defaults)
        #expect(reloaded.deckTabLimit == 3)
        reloaded.deckTabLimit = 0
        #expect(reloaded.deckTabLimit == 1)
        reloaded.deckTabLimit = 99
        #expect(reloaded.deckTabLimit == 12)
        #expect(AppSettings(defaults: defaults).deckTabLimit == 12)
        #expect(reloaded.workspaceFolderID == NoteFolderID("folder://workspace"))
        #expect(reloaded.archiveFolderID == NoteFolderID("folder://archive"))
        #expect(reloaded.deckEdge == .left)
        #expect(reloaded.deckRestStyle == .alwaysOpen)
        #expect(reloaded.deckVerticalPosition == 0.23)
        reloaded.deckEdge = .bottom
        #expect(reloaded.deckPosition == 0.5)
        reloaded.deckPosition = 0.78
        let bottom = AppSettings(defaults: defaults)
        #expect(bottom.deckEdge == .bottom)
        #expect(bottom.deckPosition == 0.78)
        bottom.deckEdge = .right
        #expect(bottom.deckPosition == 0.23)
        reloaded.deckVerticalPosition = -1
        #expect(reloaded.deckVerticalPosition == 0)
        reloaded.deckVerticalPosition = 2
        #expect(reloaded.deckVerticalPosition == 1)
        reloaded.deckVerticalPosition = .nan
        #expect(reloaded.deckVerticalPosition == 0.5)
        #expect(reloaded.deckScale == 1.8)
        #expect(reloaded.editorFontSize == 11.0)
        #expect(reloaded.showOverFullScreenApps == false)
    }
}
