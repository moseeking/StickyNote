import Combine
import Foundation
import Sparkle

/// One updater for the application lifetime. A local build without a release
/// repository and public key never starts Sparkle or touches its preferences.
@MainActor
final class AppUpdates: NSObject, ObservableObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    @Published private(set) var canCheck = false
    @Published private(set) var automatic = false
    @Published private(set) var lastCheck: Date?
    @Published private(set) var availableVersion: String?
    @Published private(set) var startupFailed = false
    @Published private(set) var installDeferred = false

    private var controller: SPUStandardUpdaterController?
    private weak var store: WorkspaceStore?

    var enabled: Bool { controller != nil }
    var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "–"
    }

    // Use the same repository for manual downloads and signed Sparkle updates.
    static func releasesURL(for feed: String?) -> URL? {
        guard let feed,
              let match = feed.wholeMatch(of: #/(https:\/\/github\.com\/[a-zA-Z0-9-]+\/[a-zA-Z0-9._-]+\/releases)\/latest\/download\/appcast\.xml/#),
              URL(string: feed)?.standardized.absoluteString == feed else { return nil }
        return URL(string: String(match.1))
    }

    var releasesURL: URL? {
        Self.releasesURL(for: Bundle.main.infoDictionary?["SUFeedURL"] as? String)
    }

    static func configured(_ info: [String: Any]) -> Bool {
        guard releasesURL(for: info["SUFeedURL"] as? String) != nil,
              let key = info["SUPublicEDKey"] as? String,
              let bytes = Data(base64Encoded: key), bytes.count == 32 else { return false }
        return bytes.contains { $0 != 0 }
    }

    func start(store: WorkspaceStore) {
        guard controller == nil, Self.configured(Bundle.main.infoDictionary ?? [:]) else { return }
        self.store = store
        let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: self)
        let updater = controller.updater
        do {
            try updater.start()
            self.controller = controller
            startupFailed = false
            updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheck)
            updater.publisher(for: \.automaticallyChecksForUpdates).assign(to: &$automatic)
            updater.publisher(for: \.lastUpdateCheckDate).assign(to: &$lastCheck)
        } catch {
            startupFailed = true
        }
    }

    func setAutomatic(_ enabled: Bool) {
        controller?.updater.automaticallyChecksForUpdates = enabled
    }

    func check() {
        guard let updater = controller?.updater, updater.canCheckForUpdates else { return }
        installDeferred = false
        updater.checkForUpdates()
    }

    // Background checks only add a reminder. A manual check brings Sparkle's
    // release notes and Install / Skip choices to the front.
    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool
    ) -> Bool { false }

    func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState
    ) {
        availableVersion = update.displayVersionString
    }

    func standardUserDriverWillFinishUpdateSession() {
        availableVersion = nil
    }

    static func canInstall(in store: WorkspaceStore) -> Bool {
        !store.hasUnfinishedEdits && store.conflictedDrafts.isEmpty && store.history?.failure == nil
    }

    func updaterShouldRelaunchApplication(_ updater: SPUUpdater) -> Bool {
        guard let store, Self.canInstall(in: store) else {
            installDeferred = true
            return false
        }
        // AppDelegate still runs its normal save and termination checks.
        return true
    }
}
