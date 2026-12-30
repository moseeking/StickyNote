import AppKit

@MainActor @objc protocol AppMenuTarget: AnyObject {
    func openSettingsWindow()
    func newNoteFromMenu()
    func refreshFromMenu()
    func openFocusedNoteInAppleNotes()
}

/// Builds the hidden `NSMenu` bar required by `LSUIElement = true` macOS apps so standard
/// responder-chain shortcuts (`⌘C`, `⌘V`, `⌘X`, `⌘Z`, `⇧⌘Z`, `⌘A`, `⌘W`, `⌘,`, `⌘Q`) work cleanly.
@MainActor
enum AppMenuBuilder {
    // NSMenu compares the shifted character itself (e.g. "O" or "+") as
    // well as the modifier mask. Ask AppKit to apply the keyboard layout.
    static func menuEquivalent(for shortcut: HotKeyShortcut) -> String {
        let key = shortcut.menuKey
        guard shortcut.modifierFlags.contains(.shift), let code = UInt16(exactly: shortcut.keyCode) else { return key }
        let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, characters: key, charactersIgnoringModifiers: key,
            isARepeat: false, keyCode: code
        )
        return event?.characters(byApplyingModifiers: .shift) ?? key.uppercased()
    }

    static let fileCommands: [(command: ShortcutCommand, action: Selector)] = [
        (.newNote, #selector(AppMenuTarget.newNoteFromMenu)),
        (.refresh, #selector(AppMenuTarget.refreshFromMenu)),
        (.openInNotes, #selector(AppMenuTarget.openFocusedNoteInAppleNotes))
    ]

    static func buildMainMenu(target: AppMenuTarget, settings: AppSettings? = nil) -> NSMenu {
        let mainMenu = NSMenu()
        func submenu(_ title: String) -> NSMenu {
            let item = NSMenuItem()
            let menu = NSMenu(title: title)
            item.submenu = menu
            mainMenu.addItem(item)
            return menu
        }

        let app = submenu("StickyNote")
        app.addItem(withTitle: localized("偏好设置…"), action: #selector(AppMenuTarget.openSettingsWindow),
                    keyEquivalent: ",").target = target
        app.addItem(.separator())
        app.addItem(withTitle: localized("退出"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q").target = NSApp

        let file = submenu(localized("文件"))
        for (command, action) in fileCommands {
            let shortcut = command.binding(in: settings)
            let item = file.addItem(withTitle: command.title, action: action,
                                    keyEquivalent: shortcut.map(menuEquivalent(for:)) ?? "")
            item.keyEquivalentModifierMask = shortcut?.modifierFlags ?? []
            item.target = target
        }
        file.addItem(.separator())
        file.addItem(withTitle: localized("关闭窗口"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")

        // Leave edit and close actions on the active window's responder chain.
        let edit = submenu(localized("编辑"))
        edit.addItem(withTitle: localized("撤销"), action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: localized("重做"), action: Selector(("redo:")), keyEquivalent: "Z")
            .keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: localized("剪切"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: localized("拷贝"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: localized("粘贴"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: localized("全选"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        return mainMenu
    }
}
