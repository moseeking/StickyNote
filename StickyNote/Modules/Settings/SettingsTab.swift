import Foundation

enum SettingsTab: CaseIterable, Identifiable {
    case workspace, history, deck, appearance, shortcuts, mcp, general

    var id: Self { self }

    var label: (title: String, symbol: String, paper: NoteColor) {
        switch self {
        case .workspace: (localized("工作区"), "folder", .yellow)
        case .history: (localized("历史版本"), "clock.arrow.circlepath", .mint)
        case .deck: (localized("停靠与显示"), "sidebar.right", .sky)
        case .appearance: (localized("外观与字号"), "paintpalette", .rose)
        case .shortcuts: (localized("快捷键"), "keyboard", .lavender)
        case .mcp: (localized("MCP 连接"), "cable.connector", .ivory)
        case .general: (localized("通用"), "gearshape", .mint)
        }
    }
}
