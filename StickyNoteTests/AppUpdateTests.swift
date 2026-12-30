import Foundation
import Testing
@testable import StickyNote

@Suite("Release updates")
@MainActor
struct AppUpdateTests {
    @Test("Only a GitHub release feed with a configured public key is usable")
    func feed() {
        let key = Data(repeating: 7, count: 32).base64EncodedString()
        let feed = "https://github.com/moseeking/StickyNote/releases/latest/download/appcast.xml"
        func configured(_ url: String, _ publicKey: String) -> Bool {
            AppUpdates.configured(["SUFeedURL": url, "SUPublicEDKey": publicKey])
        }
        #expect(configured(feed, key))
        #expect(AppUpdates.releasesURL(for: feed)?.absoluteString == "https://github.com/moseeking/StickyNote/releases")
        let other = "https://github.com/Example/Notes-App/releases/latest/download/appcast.xml"
        #expect(AppUpdates.releasesURL(for: other)?.absoluteString == "https://github.com/Example/Notes-App/releases")
        #expect(AppUpdates.releasesURL(for: nil) == nil)
        for invalid in ["", "invalid", Data(repeating: 0, count: 32).base64EncodedString(),
                        Data(repeating: 7, count: 31).base64EncodedString()] {
            #expect(!configured(feed, invalid))
        }
        for invalid in ["", "http://github.com", "https://example.org", "https://github.com/..",
                        "https://github.com/", "https://github.com/me/project/subfolder"] {
            #expect(!configured(invalid + "/releases/latest/download/appcast.xml", key))
            #expect(AppUpdates.releasesURL(for: invalid + "/releases/latest/download/appcast.xml") == nil)
        }
        #expect(!configured(feed + "?next=untrusted", key))
        #expect(AppUpdates.releasesURL(for: feed + "?next=untrusted") == nil)
    }

    @Test("Default releases link and public signing key are bundled")
    func releaseConfiguration() throws {
        let info = try #require(Bundle.main.infoDictionary)
        let feed = try #require(info["SUFeedURL"] as? String)
        #expect(feed == "https://github.com/moseeking/StickyNote/releases/latest/download/appcast.xml")
        #expect(AppUpdates.configured(info))
    }

    @Test("Updater policy keeps installation manual and delegates active")
    func policy() throws {
        let info = try #require(Bundle.main.infoDictionary)
        for key in ["SURequireSignedFeed", "SURequireFeedBundleIdentifier", "SUVerifyUpdateBeforeExtraction"] {
            #expect(info[key] as? Bool == true)
        }
        for key in ["SUEnableAutomaticChecks", "SUAllowsAutomaticUpdates"] {
            #expect(info[key] as? Bool == false)
        }
        #expect(info["SUScheduledCheckInterval"] as? Int == 86400)
        let updates = AppUpdates()
        for selector in ["updaterShouldRelaunchApplication:", "supportsGentleScheduledUpdateReminders",
                         "standardUserDriverShouldHandleShowingScheduledUpdate:andInImmediateFocus:",
                         "standardUserDriverWillHandleShowingUpdate:forUpdate:state:",
                         "standardUserDriverWillFinishUpdateSession"] {
            #expect(updates.responds(to: NSSelectorFromString(selector)))
        }
    }

    @Test("An update cannot restart while a save or conflict is pending")
    func notes() async throws {
        let backend = MockNoteBackend()
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let id = NoteID("mock://note/1")
        _ = try await store.loadNoteContent(id: id)
        #expect(AppUpdates.canInstall(in: store))
        store.scheduleSave(noteID: id, htmlBody: "<div>First</div>", optimisticPlainText: "First")
        #expect(!AppUpdates.canInstall(in: store))
        await store.flushAllSaves()
        #expect(AppUpdates.canInstall(in: store))
        await backend.simulateExternalEdit(id: id, htmlBody: "<div>Other</div>")
        store.scheduleSave(noteID: id, htmlBody: "<div>Second</div>", optimisticPlainText: "Second")
        await store.flushAllSaves()
        try #require(store.conflictedDrafts[id] != nil)
        #expect(!AppUpdates.canInstall(in: store))
        #expect(try await backend.fetchNoteContent(id: id).plainText == "Other")
    }
}
