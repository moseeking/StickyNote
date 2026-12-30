import AppKit
import SwiftUI

/// Reusable context-menu commands for switching Apple Notes workspaces and app controls.
struct DeckWorkspaceMenuContent: View {
    @Environment(WorkspaceStore.self) private var workspaceStore
    @Environment(AppSettings.self) private var appSettings

    let onCreateNote: () -> Void
    let onRefreshWorkspace: () -> Void
    let onOpenSettings: () -> Void
    let onQuit: () -> Void

    var body: some View {
        @Bindable var settings = appSettings
        // Native menus can resolve SwiftUI literals with a different locale from the app.
        Button(localized("新建便签"), systemImage: "plus", action: onCreateNote)
            .keyboardShortcut(appSettings.shortcut(for: .newNote)?.menuShortcut)
        Button(localized("刷新工作区"), systemImage: "arrow.clockwise", action: onRefreshWorkspace)
            .keyboardShortcut(appSettings.shortcut(for: .refresh)?.menuShortcut)
        Button(localized("Apple 备忘录"), systemImage: "arrow.up.forward.app") {
            NotesPermissionManager.openNotes()
        }
        .keyboardShortcut(appSettings.shortcut(for: .openInNotes)?.menuShortcut)

        Divider()

        Menu(localized("切换工作区"), systemImage: "folder") {
            if workspaceStore.folders.isEmpty {
                Text(localized("暂无可用备忘录文件夹"))
            } else {
                ForEach(workspaceStore.folders) { folder in
                    // The store publishes a new selection only after a successful load.
                    Toggle(folder.displayName, isOn: Binding(
                        get: { workspaceStore.activeFolderID == folder.id },
                        set: { selected in
                            guard selected else { return }
                            Task { await workspaceStore.switchWorkspace(to: folder.id) }
                        }
                    ))
                }
            }
        }

        Menu(localized("显示方式"), systemImage: "rectangle.on.rectangle") {
            Picker(localized("显示方式"), selection: $settings.deckRestStyle) {
                ForEach(DeckRestStyle.allCases) { style in
                    Text(style.displayName).tag(style)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }

        Divider()

        Button(localized("偏好设置…"), systemImage: "gearshape", action: onOpenSettings)
            .keyboardShortcut(",")
        Button(localized("退出"), systemImage: "power", action: onQuit)
            .keyboardShortcut("q")
    }
}

private extension HotKeyShortcut {
    @MainActor var menuShortcut: KeyboardShortcut? {
        guard let key = AppMenuBuilder.menuEquivalent(for: self).first else { return nil }
        let flags = modifierFlags
        var modifiers: EventModifiers = []
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        return KeyboardShortcut(KeyEquivalent(key), modifiers: modifiers, localization: .custom)
    }
}
