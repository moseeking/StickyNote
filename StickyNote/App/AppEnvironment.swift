import Foundation

/// Central composition container holding StickyNote's long-lived `@Observable` services and bridges.
@MainActor
final class AppEnvironment {
    let appSettings: AppSettings
    let themeManager: ThemeManager
    let workspaceStore: WorkspaceStore
    let mcpService: MCPService
    let metadataStore: any NoteMetadataStoreProtocol
    let backend: any NoteBackendProtocol
    let hotKeyManager: GlobalHotKeyManager
    let launchAtLoginService: LaunchAtLoginService

    init(
        appSettings: AppSettings,
        backend: any NoteBackendProtocol,
        metadataStore: any NoteMetadataStoreProtocol,
        hotKeyManager: GlobalHotKeyManager = GlobalHotKeyManager(),
        launchAtLoginService: LaunchAtLoginService = LaunchAtLoginService(),
        history: NoteHistory? = nil
    ) {
        self.appSettings = appSettings
        self.backend = backend
        self.metadataStore = metadataStore
        self.themeManager = ThemeManager()
        self.workspaceStore = WorkspaceStore(
            backend: backend,
            metadataStore: metadataStore,
            history: history
        )
        self.mcpService = MCPService(settings: appSettings, store: workspaceStore)
        self.hotKeyManager = hotKeyManager
        self.launchAtLoginService = launchAtLoginService

        self.workspaceStore.configureFolders(
            workspaceFolderID: appSettings.workspaceFolderID,
            archiveFolderID: appSettings.archiveFolderID
        )
        self.workspaceStore.hasAgentAccess = { appSettings.mcpToken != nil }
    }

    /// Production composition wired directly to Apple Notes via JXA and Application Support metadata.
    static func makeLive() -> AppEnvironment {
        AppEnvironment(
            appSettings: AppSettings(),
            backend: AppleNotesBackend(),
            metadataStore: LocalMetadataStore(immediateDiskWrites: false),
            history: NoteHistory()
        )
    }

    #if DEBUG
    /// Deterministic in-memory composition for SwiftUI Previews and unit tests.
    static func makePreview(
        permissionState: NotesPermissionState = .authorized
    ) -> AppEnvironment {
        let suiteName = "com.stickynote.preview"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            preconditionFailure("Preview defaults unavailable")
        }
        defaults.removePersistentDomain(forName: suiteName)
        let settings = AppSettings(defaults: defaults)
        return AppEnvironment(
            appSettings: settings,
            backend: MockNoteBackend(permissionState: permissionState),
            metadataStore: InMemoryMetadataStore()
        )
    }
    #endif
}
