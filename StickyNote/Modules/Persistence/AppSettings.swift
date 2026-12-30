import Darwin
import Foundation
import Observation

enum AppLanguage: String, CaseIterable {
    case system
    case simplifiedChinese = "zh-Hans"
    case english = "en"

    var title: String {
        switch self {
        case .system: localized("跟随系统")
        case .simplifiedChinese: "简体中文"
        case .english: "English"
        }
    }

    // System Settings may include region suffixes, e.g. en-GB or zh-Hans-CN.
    init(preference: String?) {
        guard let preference else { self = .system; return }
        let language = Locale.Language(identifier: preference)
        switch language.languageCode?.identifier {
        case "en": self = .english
        case "zh" where language.script?.identifier == "Hans": self = .simplifiedChinese
        default: self = .system
        }
    }
}

/// Observable user preferences injected directly into SwiftUI via `@Environment(AppSettings.self)`.
@MainActor
@Observable
final class AppSettings {
    static let defaultEditorFontSize = 15.0
    nonisolated static let defaultDeckTabLimit = 5
    nonisolated static let deckTabLimitRange = 1...12

    private enum Key {
        static let languages = "AppleLanguages"
        static let workspaceFolderID = "stickynote.workspaceFolderID"
        static let archiveFolderID = "stickynote.archiveFolderID"
        static let deckEdge = "stickynote.deckEdge"
        static let deckRestStyle = "stickynote.deckRestStyle"
        static let deckTabLimit = "stickynote.deckTabLimit"
        static let deckHorizontalPosition = "stickynote.deckHorizontalPosition"
        static let deckVerticalPosition = "stickynote.deckVerticalPosition"
        static let deckScale = "stickynote.deckScale"
        static let editorFontSize = "stickynote.editorFontSize"
        static let showOverFullScreenApps = "stickynote.showOverFullScreenApps"
        static let launchAtLogin = "stickynote.launchAtLogin"
        static let mcpCredentialID = "stickynote.mcpCredentialID"
        static let mcpAllowsWrites = "stickynote.mcpAllowsWrites"
        static let shortcutOverrides = "stickynote.shortcutOverrides"
        static let unboundShortcuts = "stickynote.unboundShortcuts"
        static let isGlobalHotKeysEnabled = "stickynote.isGlobalHotKeysEnabled"
        static let newNoteHotKeyCode = "stickynote.newNoteHotKeyCode"
        static let newNoteHotKeyModifiers = "stickynote.newNoteHotKeyModifiers"
    }

    @ObservationIgnored
    private let defaults: UserDefaults

    /// Only the random file identifier belongs in preferences. The credential stays
    /// on this Mac, outside the app bundle and any synced builds.
    @ObservationIgnored
    private let mcpDirectory: URL
    private(set) var mcpToken: String?
    private var credentialIssue: LocalizedStringResource?
    var mcpCredentialError: String? { credentialIssue.map(localized) }
    @ObservationIgnored private var mcpWriteRevision = 0
    var mcpAllowsWrites: Bool {
        didSet {
            if mcpToken == nil && mcpAllowsWrites {
                mcpAllowsWrites = false
                return
            }
            if oldValue != mcpAllowsWrites { mcpWriteRevision += 1 }
            defaults.set(mcpAllowsWrites, forKey: Key.mcpAllowsWrites)
        }
    }

    /// A new write grant only applies to requests started after it was issued.
    func mcpWriteCheckForRequest() -> () -> Bool {
        let revision = mcpWriteRevision
        return { [self] in mcpAllowsWrites && revision == mcpWriteRevision }
    }

    func setMCPEnabled(_ enabled: Bool) {
        if enabled {
            if mcpToken == nil { rotateMCPToken() }
        } else {
            let previous = mcpCredentialURL
            defaults.removeObject(forKey: Key.mcpCredentialID)
            mcpToken = nil
            mcpAllowsWrites = false
            credentialIssue = nil
            if let previous { unlink(previous.path) }
        }
    }

    func rotateMCPToken() {
        let previous = mcpCredentialURL
        let id = UUID()
        let file = mcpDirectory.appending(path: id.uuidString)
        var random = SystemRandomNumberGenerator()
        let token = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max, using: &random)) }.joined()
        do {
            try FileManager.default.createDirectory(at: mcpDirectory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let fd = open(file.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
            do {
                let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                try handle.write(contentsOf: Data(token.utf8))
                try handle.close()
                try excludeCredentialFromBackup(file)
            } catch {
                unlink(file.path)
                throw error
            }
        } catch {
            credentialIssue = "无法保存新令牌，请检查应用支持目录的写入权限。"
            return
        }
        // Activate only after a successful write, so a failed rotation does not
        // silently revoke a working configuration.
        defaults.set(id.uuidString, forKey: Key.mcpCredentialID)
        mcpToken = token
        credentialIssue = nil
        if let previous { unlink(previous.path) }
    }

    private var mcpCredentialURL: URL? {
        guard let rawID = defaults.string(forKey: Key.mcpCredentialID),
              let id = UUID(uuidString: rawID) else { return nil }
        return mcpDirectory.appending(path: id.uuidString)
    }

    private func excludeCredentialFromBackup(_ file: URL) throws {
        var url = file
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    private func restoreMCPAccess() {
        guard let url = mcpCredentialURL else { return }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              attributes[.posixPermissions] as? Int == 0o600,
              attributes[.size] as? Int == 64,
              let token = try? String(contentsOf: url, encoding: .utf8),
              token.wholeMatch(of: /[0-9a-f]{64}/) != nil else {
            credentialIssue = "无法读取访问令牌，已停用 MCP。重新开启可生成新令牌。"
            defaults.removeObject(forKey: Key.mcpCredentialID)
            defaults.removeObject(forKey: Key.mcpAllowsWrites)
            return
        }
        // Upgrade existing credentials in place without changing clients' tokens.
        do {
            try excludeCredentialFromBackup(url)
        } catch {
            credentialIssue = "无法将访问令牌排除在备份之外，已停用 MCP。请检查文件权限。"
            return
        }
        mcpToken = token
        mcpAllowsWrites = defaults.bool(forKey: Key.mcpAllowsWrites)
    }

    /// Currently active Apple Notes folder acting as the sticky workspace.
    var workspaceFolderID: NoteFolderID? {
        didSet {
            if let workspaceFolderID {
                defaults.set(workspaceFolderID.rawValue, forKey: Key.workspaceFolderID)
            } else {
                defaults.removeObject(forKey: Key.workspaceFolderID)
            }
        }
    }

    /// Destination Apple Notes folder used when archiving notes from the deck.
    var archiveFolderID: NoteFolderID? {
        didSet {
            if let archiveFolderID {
                defaults.set(archiveFolderID.rawValue, forKey: Key.archiveFolderID)
            } else {
                defaults.removeObject(forKey: Key.archiveFolderID)
            }
        }
    }

    /// Screen edge where the deck docks.
    var deckEdge: DeckEdge {
        didSet {
            defaults.set(deckEdge.rawValue, forKey: Key.deckEdge)
        }
    }

    /// Deck resting appearance when not hovered.
    var deckRestStyle: DeckRestStyle {
        didSet {
            defaults.set(deckRestStyle.rawValue, forKey: Key.deckRestStyle)
        }
    }

    /// Number of individual tabs before the remaining notes are stacked.
    var deckTabLimit: Int {
        didSet {
            let limit = Self.clampedTabLimit(deckTabLimit)
            if limit != deckTabLimit { deckTabLimit = limit }
            defaults.set(deckTabLimit, forKey: Key.deckTabLimit)
        }
    }

    private static func clampedTabLimit(_ value: Int) -> Int {
        min(deckTabLimitRange.upperBound, max(deckTabLimitRange.lowerBound, value))
    }

    /// Fraction of available travel, from the top to the bottom of the visible screen.
    var deckVerticalPosition: Double {
        didSet {
            let value = Self.clamp(deckVerticalPosition, min: 0, max: 1, fallback: 0.5)
            if value != deckVerticalPosition { deckVerticalPosition = value }
            defaults.set(value, forKey: Key.deckVerticalPosition)
        }
    }

    private var deckHorizontalPosition: Double {
        didSet { defaults.set(deckHorizontalPosition, forKey: Key.deckHorizontalPosition) }
    }

    /// Position along the active edge, measured from the top or left.
    var deckPosition: Double {
        get { deckEdge == .bottom ? deckHorizontalPosition : deckVerticalPosition }
        set {
            if deckEdge == .bottom {
                deckHorizontalPosition = Self.clamp(newValue, min: 0, max: 1, fallback: 0.5)
            } else {
                deckVerticalPosition = newValue
            }
        }
    }

    /// Proportional scale factor for the edge deck (0.7...1.8).
    var deckScale: Double {
        didSet {
            let clamped = Self.clamp(deckScale, min: 0.7, max: 1.8, fallback: 1.0)
            if !deckScale.isFinite || clamped != deckScale {
                deckScale = clamped
                return
            }
            defaults.set(clamped, forKey: Key.deckScale)
        }
    }

    /// Base editor body font size in points (11...24).
    var editorFontSize: Double {
        didSet {
            let clamped = Self.clamp(editorFontSize, min: 11.0, max: 24.0, fallback: Self.defaultEditorFontSize)
            if !editorFontSize.isFinite || clamped != editorFontSize {
                editorFontSize = clamped
                return
            }
            defaults.set(clamped, forKey: Key.editorFontSize)
        }
    }

    /// Raises the deck panel to `.statusBar` level so it remains reachable over full-screen spaces.
    var showOverFullScreenApps: Bool {
        didSet {
            defaults.set(showOverFullScreenApps, forKey: Key.showOverFullScreenApps)
        }
    }

    // Keep the native per-app preference for future launches. The live scene
    // also needs an explicit locale because Bundle.main keeps its launch language.
    @ObservationIgnored private let defaultsDomain: String?
    @ObservationIgnored var onLanguageChange: (() -> Void)?
    private var systemLanguage: String {
        guard defaults === UserDefaults.standard,
              let global = defaults.persistentDomain(forName: UserDefaults.globalDomain),
              let preferences = global[Key.languages] as? [String] else { return AppLocalization.launchLanguage }
        return Bundle.preferredLocalizations(from: ["zh-Hans", "en"], forPreferences: preferences).first ?? "zh-Hans"
    }

    private(set) var language = AppLanguage.system

    private func applyLanguage(_ choice: AppLanguage) {
        let changed = choice != language
        if changed { language = choice }
        // The system preference may have changed without changing the picker.
        let localeChanged = AppLocalization.shared.apply(choice == .system ? systemLanguage : choice.rawValue)
        if changed || localeChanged { onLanguageChange?() }
    }

    private func savedLanguage() -> AppLanguage {
        guard let defaultsDomain else { return language }
        let domain = defaults.persistentDomain(forName: defaultsDomain)
        let languages = domain?[Key.languages] as? [String]
        return AppLanguage(preference: languages?.first)
    }

    func refreshLanguage() {
        applyLanguage(savedLanguage())
    }

    func selectLanguage(_ choice: AppLanguage) {
        guard choice != language else { return }
        if choice == .system {
            defaults.removeObject(forKey: Key.languages)
        } else {
            defaults.set([choice.rawValue], forKey: Key.languages)
        }
        applyLanguage(choice)
    }

    /// Mirrors the user's launch-at-login preference.
    var launchAtLogin: Bool {
        didSet {
            defaults.set(launchAtLogin, forKey: Key.launchAtLogin)
        }
    }

    /// Enables or disables global Carbon keyboard shortcuts.
    var isGlobalHotKeysEnabled: Bool {
        didSet {
            defaults.set(isGlobalHotKeysEnabled, forKey: Key.isGlobalHotKeysEnabled)
        }
    }

    /// Preserve both legacy preferences but observe a single complete chord.
    private var quickNewNoteOverride: HotKeyShortcut?
    private var shortcutOverrides: [String: HotKeyShortcut]
    // Missing overrides use defaults. Keep explicit opt-outs separate so
    // older builds can still decode all existing custom shortcuts.
    private var unboundShortcuts: Set<String>

    func shortcut(for command: ShortcutCommand) -> HotKeyShortcut? {
        guard !unboundShortcuts.contains(command.rawValue) else { return nil }
        if command == .quickNewNote { return quickNewNoteOverride ?? command.defaultShortcut }
        return shortcutOverrides[command.rawValue] ?? command.defaultShortcut
    }

    func shortcutHint(for command: ShortcutCommand) -> String {
        shortcut(for: command).map { localized("（\($0.displayString)）") } ?? ""
    }

    func shortcutConflict(_ shortcut: HotKeyShortcut?, for command: ShortcutCommand) -> String? {
        guard let shortcut else { return nil }
        guard shortcut.isValidGlobalShortcut else { return localized("请搭配 ⌘、⌥ 或 ⌃ 使用。") }
        guard !shortcut.menuKey.isEmpty else { return localized("请使用字母、数字、标点、空格、回车或 Tab 键。") }
        guard !shortcut.isReserved else { return localized("此组合已保留给系统或常用编辑操作。") }
        for other in ShortcutCommand.allCases where other != command {
            guard let current = self.shortcut(for: other) else { continue }
            if current.accepts(shortcut) || shortcut.accepts(current) {
                return localized("此组合已用于「\(other.title)」。")
            }
        }
        return nil
    }

    @discardableResult
    func setShortcut(_ shortcut: HotKeyShortcut?, for command: ShortcutCommand) -> Bool {
        guard shortcutConflict(shortcut, for: command) == nil else { return false }
        guard shortcut != self.shortcut(for: command) else { return true }
        let override = shortcut == command.defaultShortcut ? nil : shortcut
        if command == .quickNewNote {
            quickNewNoteOverride = override
            defaults.set(override.map { Int($0.keyCode) }, forKey: Key.newNoteHotKeyCode)
            defaults.set(override.map { Int($0.carbonModifiers) }, forKey: Key.newNoteHotKeyModifiers)
        } else if shortcutOverrides[command.rawValue] != override {
            shortcutOverrides[command.rawValue] = override
            defaults.set(try? JSONEncoder().encode(shortcutOverrides), forKey: Key.shortcutOverrides)
        }
        let changed = shortcut == nil
            ? unboundShortcuts.insert(command.rawValue).inserted
            : unboundShortcuts.remove(command.rawValue) != nil
        if changed { defaults.set(unboundShortcuts.sorted(), forKey: Key.unboundShortcuts) }
        return true
    }

    init(defaults: UserDefaults = .standard, mcpDirectory: URL? = nil, defaultsDomain: String? = nil) {
        self.defaults = defaults
        self.defaultsDomain = defaultsDomain ?? (defaults === UserDefaults.standard ? Bundle.main.bundleIdentifier : nil)
        let base = defaults === UserDefaults.standard ? URL.applicationSupportDirectory : FileManager.default.temporaryDirectory
        self.mcpDirectory = mcpDirectory ?? base.appending(path: "StickyNote/MCP", directoryHint: .isDirectory)
        self.mcpAllowsWrites = false
        self.unboundShortcuts = Set(defaults.stringArray(forKey: Key.unboundShortcuts) ?? [])
        self.shortcutOverrides = defaults.data(forKey: Key.shortcutOverrides)
            .flatMap { try? JSONDecoder().decode([String: HotKeyShortcut].self, from: $0) } ?? [:]

        if let rawWorkspaceID = defaults.string(forKey: Key.workspaceFolderID), !rawWorkspaceID.isEmpty {
            self.workspaceFolderID = NoteFolderID(rawWorkspaceID)
        } else {
            self.workspaceFolderID = nil
        }

        if let rawArchiveID = defaults.string(forKey: Key.archiveFolderID), !rawArchiveID.isEmpty {
            self.archiveFolderID = NoteFolderID(rawArchiveID)
        } else {
            self.archiveFolderID = nil
        }

        self.deckEdge = defaults.string(forKey: Key.deckEdge)
            .flatMap(DeckEdge.init(rawValue:)) ?? .right

        self.deckRestStyle = defaults.string(forKey: Key.deckRestStyle)
            .flatMap(DeckRestStyle.init(rawValue:)) ?? .pill
        let savedLimit = defaults.object(forKey: Key.deckTabLimit) as? Int ?? Self.defaultDeckTabLimit
        self.deckTabLimit = Self.clampedTabLimit(savedLimit)

        let horizontal = defaults.object(forKey: Key.deckHorizontalPosition) as? Double ?? 0.5
        self.deckHorizontalPosition = Self.clamp(horizontal, min: 0, max: 1, fallback: 0.5)
        let position = defaults.object(forKey: Key.deckVerticalPosition) as? Double ?? 0.5
        self.deckVerticalPosition = Self.clamp(position, min: 0, max: 1, fallback: 0.5)

        let savedScale = defaults.object(forKey: Key.deckScale) as? Double ?? 1.0
        self.deckScale = Self.clamp(savedScale, min: 0.7, max: 1.8, fallback: 1.0)

        let savedFontSize = defaults.object(forKey: Key.editorFontSize) as? Double ?? Self.defaultEditorFontSize
        self.editorFontSize = Self.clamp(savedFontSize, min: 11.0, max: 24.0, fallback: Self.defaultEditorFontSize)

        self.showOverFullScreenApps = defaults.object(forKey: Key.showOverFullScreenApps) as? Bool ?? true
        self.launchAtLogin = defaults.object(forKey: Key.launchAtLogin) as? Bool ?? false
        self.isGlobalHotKeysEnabled = defaults.object(forKey: Key.isGlobalHotKeysEnabled) as? Bool ?? true

        if let savedCode = defaults.object(forKey: Key.newNoteHotKeyCode) as? Int,
           let parsedCode = UInt32(exactly: savedCode),
           let savedModifiers = defaults.object(forKey: Key.newNoteHotKeyModifiers) as? Int,
           let parsedModifiers = UInt32(exactly: savedModifiers) {
            let saved = HotKeyShortcut(keyCode: parsedCode, carbonModifiers: parsedModifiers)
            if saved.isValidGlobalShortcut { quickNewNoteOverride = saved }
        }

        // An existing custom binding takes priority over the newly added ⌘U default.
        if shortcutOverrides[ShortcutCommand.underline.rawValue] == nil,
           let key = shortcut(for: .underline), shortcutConflict(key, for: .underline) != nil {
            setShortcut(nil, for: .underline)
        }

        language = savedLanguage()
        restoreMCPAccess()
    }

    private static func clamp(
        _ value: Double,
        min lower: Double,
        max upper: Double,
        fallback: Double
    ) -> Double {
        guard value.isFinite else { return fallback }
        return Swift.min(Swift.max(value, lower), upper)
    }
}
