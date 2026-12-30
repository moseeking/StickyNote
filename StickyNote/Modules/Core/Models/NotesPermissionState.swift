import Foundation

/// Current macOS Automation (Apple Events) permission state for controlling Apple Notes.
nonisolated enum NotesPermissionState: Equatable, Sendable {
    case authorized
    case denied
    case notDetermined
    case unavailable(AppMessage)

    static func unavailable(_ detail: String) -> Self { .unavailable(.verbatim(detail)) }

    var isAuthorized: Bool {
        if case .authorized = self {
            return true
        }
        return false
    }
}
