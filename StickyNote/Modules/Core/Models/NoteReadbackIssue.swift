import Foundation

/// Only these fixed diagnostics can reach a draft. Never interpret Apple Event
/// error text or note contents as formatted copy.
nonisolated enum NoteReadbackIssue: String, CaseIterable, Sendable {
    case italic, bold, boldItalic, underline, strike, monospace, scriptPosition
    case boldUnderline, italicUnderline, boldItalicUnderline
    case boldStrike, italicStrike, boldItalicStrike, underlineStrike
    case boldUnderlineStrike, italicUnderlineStrike, boldItalicUnderlineStrike
    case heading, numbering, quote, quoteLost, rule, link
    case unverified, content, plainText, changed, formatting

    var message: LocalizedStringResource {
        switch self {
        case .italic: "Apple 备忘录**未保留部分斜体**。请核对两个版本。"
        case .bold: "Apple 备忘录**未保留部分粗体**。请核对两个版本。"
        case .boldItalic: "Apple 备忘录**未保留部分粗体和斜体**。请核对两个版本。"
        case .underline: "Apple 备忘录**未保留部分下划线**。请核对两个版本。"
        case .strike: "两个版本的**删除线范围不同**。请检查哪些文字被划掉了。"
        case .boldUnderline: "两个版本的**粗体和下划线范围不同**。请核对相关文字。"
        case .italicUnderline: "两个版本的**斜体和下划线范围不同**。请核对相关文字。"
        case .boldItalicUnderline: "两个版本的**粗体、斜体和下划线范围不同**。请核对相关文字。"
        case .boldStrike: "两个版本的**粗体和删除线范围不同**。请核对相关文字。"
        case .italicStrike: "两个版本的**斜体和删除线范围不同**。请核对相关文字。"
        case .boldItalicStrike: "两个版本的**粗体、斜体和删除线范围不同**。请核对相关文字。"
        case .underlineStrike: "两个版本的**下划线和删除线范围不同**。请核对相关文字。"
        case .boldUnderlineStrike: "两个版本的**粗体、下划线和删除线范围不同**。请核对相关文字。"
        case .italicUnderlineStrike: "两个版本的**斜体、下划线和删除线范围不同**。请核对相关文字。"
        case .boldItalicUnderlineStrike: "两个版本的**粗体、斜体、下划线和删除线范围不同**。请核对相关文字。"
        case .monospace: "Apple 备忘录**未保留部分等宽字体**。请核对两个版本。"
        case .scriptPosition: "两个版本的**上标或下标不同**。请核对数字和符号的位置。"
        case .heading: "两个版本的**标题层级或位置不同**。请核对相关段落。"
        case .numbering: "两个版本的**列表编号或符号不同**。请核对列表顺序和层级。"
        case .quote: "两个版本的**引用范围不同**。请核对引用的段落。"
        case .quoteLost: "Apple 备忘录**未保留原有引用**。请核对引用的段落。"
        case .rule: "两个版本的**分隔线数量或位置不同**。请核对段落分隔。"
        case .link: "两个版本的**链接地址或范围不同**。请在 Apple 备忘录中核对链接。"
        case .unverified: "**无法确认保存结果**。请先核对 Apple 备忘录中的内容。"
        case .content: "Apple 备忘录中的**正文与提交内容不一致**。请核对两个版本。"
        case .plainText: "Apple 备忘录返回的**纯文本与提交内容不一致**。请核对两个版本。"
        case .changed: "核对期间，**备忘录再次发生变化**。请重新读取后再选择版本。"
        case .formatting: "两个版本的**文字格式不同**。请在 Apple 备忘录中核对格式。"
        }
    }
}
