import Foundation

/// Explains why a note is opened in read-only protection mode to prevent data loss.
nonisolated enum NoteProtectionReason: Hashable, Sendable, Codable {
    /// The note is password-protected in Apple Notes.
    case passwordProtected
    /// The note contains one or more Apple Notes attachments (images, PDFs, drawings, scans).
    case hasAttachments(count: Int)
    /// The note HTML contains complex structural tags (such as tables or embedded objects).
    case complexHTML(tags: [String])
    /// Nested items are readable but a plain list edit would flatten the structure.
    case nestedList
    /// An ordinary unordered list and a native checklist may have identical Notes exports.
    /// A local review applies only to the exact exported revision, never to other lists.
    case unverifiedList
    case blockQuote
    case localQuote
    case unsupportedStructure
    case textColor
    case highlight
    case unsupportedFormatting
    /// Reversed and non-decimal labels cannot be expressed by the editor's list commands.
    case customListNumbering
    // Can be displayed but the editor can only save sequences starting at 1.
    case explicitNumbering
    /// Losing an exponent or an index can change the meaning of a formula.
    case superscriptOrSubscript
    case horizontalRule
    /// The note contains hyperlinks with non-whitelisted schemes (e.g. obsidian://, file://).
    case unsupportedLinks

    var isNativeChecklist: Bool {
        if case .complexHTML(let tags) = self { return tags.contains("checklist") }
        return false
    }

    // Confirmation can identify an ordinary list. It cannot authorize
    // discarding an unsupported style, even if the same note has bullets.
    var canConfirmEditing: Bool { self == .unverifiedList }

    /// Use the free space between the paper swatch and Trash to keep the
    /// reason visible even when the header can only fit a lock icon.
    var readOnlyLabel: String? {
        switch self {
        case .passwordProtected, .unverifiedList: nil
        case .textColor: localized("不支持文字颜色")
        case .highlight: localized("不支持高亮")
        case .blockQuote, .localQuote: localized("不支持引用")
        case .complexHTML where isNativeChecklist: localized("不支持清单")
        default: localized("不支持此格式")
        }
    }

    var formattedSummary: AttributedString { localizedWarning(summaryResource) }
    var localizedSummary: String { String(formattedSummary.characters) }

    var summaryResource: LocalizedStringResource {
        switch self {
        case .passwordProtected:
            "这张便签**已加锁**。请先在 Apple 备忘录中解锁。"
        case .hasAttachments(let count):
            "含 \(count) 个附件。在这里保存可能**丢失附件**。"
        case .blockQuote:
            "在这里保存可能**丢失块引用格式**。请在 Apple 备忘录中编辑。"
        case .localQuote:
            "引用样式仅保存在本机，编辑后可能**丢失引用格式**。"
        case .superscriptOrSubscript:
            "保存可能**丢失上标或下标**，改变数字或公式的含义。"
        case .horizontalRule:
            "保存可能**移除分隔线**。请在 Apple 备忘录中编辑。"
        case .unverifiedList:
            "如果这是核对清单，保存可能**丢失勾选状态**。请先确认它是普通分项列表。"
        case .textColor:
            "这里不支持**文字颜色**。请在 Apple 备忘录中编辑以保留原色。"
        case .highlight:
            "这里不支持**文字高亮或背景色**。请在 Apple 备忘录中编辑。"
        case .unsupportedFormatting:
            "这里不支持部分**字体、字号或排版**。请在 Apple 备忘录中编辑。"
        case .nestedList:
            "保存可能**丢失列表层级**。请在 Apple 备忘录中编辑多级列表。"
        case .customListNumbering, .explicitNumbering:
            "保存可能**改变列表编号或顺序**。请在 Apple 备忘录中编辑。"
        case .unsupportedLinks:
            "保存可能**丢失部分链接地址**。请在 Apple 备忘录中编辑。"
        case .complexHTML(let tags):
            if isNativeChecklist {
                "保存核对清单可能**丢失勾选状态**。请在 Apple 备忘录中编辑。"
            } else if tags.contains("table") {
                "保存表格可能**丢失单元格内容或格式**。请在 Apple 备忘录中编辑。"
            } else {
                "保存可能**丢失嵌入的对象或格式**。请在 Apple 备忘录中编辑。"
            }
        case .unsupportedStructure:
            "部分内容无法完整显示，保存可能**丢失文字或格式**。"
        }
    }
}
