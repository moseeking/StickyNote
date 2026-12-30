import Foundation

/// Domain-level errors produced by a note storage backend.
nonisolated enum NoteBackendError: Error, LocalizedError, Equatable, Sendable {
    case interrupted
    case permissionDenied
    case folderNotFound(NoteFolderID)
    case noteNotFound(NoteID)
    case noteLocked(NoteID)
    case noteProtected(NoteID)
    case deletionNeedsReview
    case conflictDetected(NoteID, remoteModifiedAt: Date)
    case hostAppUnavailable(AppMessage)
    case scriptExecutionFailed(AppMessage)

    static func hostAppUnavailable(_ detail: String) -> Self { .hostAppUnavailable(.verbatim(detail)) }
    static func scriptExecutionFailed(_ detail: String) -> Self { .scriptExecutionFailed(.verbatim(detail)) }

    static let changedDuringRead = Self.scriptExecutionFailed(.script("无法确认备忘录正文，读取期间内容有变化"))

    var readbackWarning: NoteReadbackIssue? {
        guard case .scriptExecutionFailed(.readback(let issue)) = self else { return nil }
        return issue
    }

    var errorDescription: String? {
        switch self {
        case .interrupted:
            return localized("同步中断，请检查 Apple 备忘录。")
        case .permissionDenied:
            return localized("未获得控制「备忘录」的自动化权限，请在系统设置中授权。")
        case .folderNotFound:
            return localized("找不到指定的备忘录文件夹，可能已被重命名或删除。")
        case .noteNotFound:
            return localized("找不到该笔记，可能已在其他设备上删除。")
        case .noteLocked:
            return localized("该笔记已加锁，无法通过外部接口修改。")
        case .noteProtected:
            return localized("该便签包含附件或暂不支持的格式，请在 Apple 备忘录中编辑。")
        case .deletionNeedsReview:
            return localized("请先核对便签内容，再确认删除。")
        case .conflictDetected:
            return localized("该笔记已在「备忘录」或其他设备中被修改，已暂停保存以防止内容被覆盖。")
        case .hostAppUnavailable(let detail):
            return localized("无法连接到「备忘录」应用：\(detail.text)")
        case .scriptExecutionFailed(let detail):
            return localized("同步备忘录失败：\(detail.text)")
        }
    }
}
