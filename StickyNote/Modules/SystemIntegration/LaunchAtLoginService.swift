import Foundation
import ServiceManagement

/// Manages macOS launch-at-login registration via modern `SMAppService.mainApp`.
@MainActor
struct LaunchAtLoginService {
    var status: SMAppService.Status {
        SMAppService.mainApp.status
    }

    /// Only `.enabled` means StickyNote will actually launch at login.
    ///
    /// `.requiresApproval` is also returned when the user revokes consent in System Settings, so it must
    /// never be presented as "on".
    var isEnabled: Bool {
        status == .enabled
    }

    var requiresApproval: Bool {
        status == .requiresApproval
    }

    var statusDescription: String? {
        switch status {
        case .enabled, .notRegistered:
            return nil
        case .requiresApproval:
            return localized("请在系统的登录项中允许 StickyNote 自动启动。")
        case .notFound:
            return localized("请将 StickyNote 移到「应用程序」文件夹后重试。")
        @unknown default:
            return localized("无法获取登录项状态。")
        }
    }

    func setEnabled(_ enabled: Bool) throws {
        let current = status
        if enabled {
            guard current != .enabled else { return }
            if current == .requiresApproval {
                // Already registered but awaiting / revoked approval: guide the user to Login Items.
                openSystemSettingsLoginItems()
                return
            }
            try SMAppService.mainApp.register()
            if SMAppService.mainApp.status == .requiresApproval {
                openSystemSettingsLoginItems()
            }
        } else {
            guard current == .enabled || current == .requiresApproval else { return }
            try SMAppService.mainApp.unregister()
        }
    }

    func openSystemSettingsLoginItems() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
