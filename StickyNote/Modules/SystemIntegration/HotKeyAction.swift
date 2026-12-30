import Carbon.HIToolbox
import Foundation

/// Logical global shortcut actions supported by StickyNote.
nonisolated enum HotKeyAction: UInt32, Hashable, Sendable {
    /// Immediately creates and opens a new note in the active workspace.
    case newNote = 1
    /// Toggles the edge deck between resting and fanned states.
    case toggleDeck = 2
}

/// All user-configurable commands. Raw values are persistent preference keys.
nonisolated enum ShortcutCommand: String, CaseIterable, Sendable {
    case quickNewNote, toggleDeck
    case newNote, refresh, openInNotes
    case togglePin, find, bold, italic, underline, strikethrough, increaseFontSize, decreaseFontSize

    var globalAction: HotKeyAction? {
        switch self {
        case .quickNewNote: .newNote
        case .toggleDeck: .toggleDeck
        default: nil
        }
    }

    var title: String {
        switch self {
        case .quickNewNote: localized("快速新建便签")
        case .toggleDeck: localized("展开或收起贴边便签")
        case .newNote: localized("新建便签")
        case .refresh: localized("刷新工作区")
        case .openInNotes: localized("在 Apple 备忘录中打开")
        case .togglePin: localized("置顶或取消置顶")
        case .find: localized("查找")
        case .bold: localized("加粗")
        case .italic: localized("斜体")
        case .underline: localized("下划线")
        case .strikethrough: localized("删除线")
        case .increaseFontSize: localized("增大字号")
        case .decreaseFontSize: localized("减小字号")
        }
    }

    var defaultShortcut: HotKeyShortcut? {
        func command(_ key: Int) -> HotKeyShortcut {
            HotKeyShortcut(keyCode: UInt32(key), carbonModifiers: UInt32(cmdKey))
        }
        switch self {
        case .quickNewNote: return .defaultNewNote
        case .newNote: return command(kVK_ANSI_N)
        case .find: return command(kVK_ANSI_F)
        case .bold: return command(kVK_ANSI_B)
        case .italic: return command(kVK_ANSI_I)
        case .underline: return command(kVK_ANSI_U)
        case .toggleDeck, .refresh, .openInNotes, .togglePin,
             .strikethrough, .increaseFontSize, .decreaseFontSize:
            return nil
        }
    }
}
