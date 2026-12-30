import SwiftUI

/// First-launch and recovery onboarding sheet guiding macOS Automation permission for Apple Notes.
struct PermissionOnboardingView: View {
    @Environment(WorkspaceStore.self) private var workspaceStore

    let requestState: PermissionRequestState
    let onAuthorizeAndConnect: () -> Void
    let onOpenAutomationSettings: () -> Void
    let onDismiss: () -> Void

    private var isBusy: Bool {
        requestState.isRequesting || workspaceStore.isLoadingFolders || workspaceStore.isLoadingNotes
    }

    private var isConnected: Bool {
        workspaceStore.canCreateNote && workspaceStore.lastErrorMessage == nil && !isBusy
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                WorkspacePaperStack()

                VStack(alignment: .leading, spacing: 4) {
                    Text("连接 Apple 备忘录")
                        .font(AppTypography.pageTitle)

                    Text("将在后台打开「备忘录」，读取所选工作区的便签。")
                        .font(AppTypography.control)
                        .lineSpacing(3)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            SettingsSectionCardView {
                Label("读取文件夹列表，方便你随时切换工作区", systemImage: "folder.badge.gearshape")
                Label("锁定正文不显示，含附件或表格的便签仅供查看", systemImage: "lock.shield")
                Label("草稿和历史版本保存在本机，可在偏好设置中管理", systemImage: "clock.arrow.circlepath")
                Label("删除后移入「最近删除」，归档后移入指定文件夹", systemImage: "archivebox")
            }
            .labelStyle(.titleAndIcon)
            .fixedSize(horizontal: false, vertical: true)
            .lineSpacing(3)

            Group {
                if let error = workspaceStore.lastErrorMessage, !isBusy, workspaceStore.permissionState == .authorized {
                    SettingsWarning(message: error)
                        .lineLimit(5)
                        .help(error)
                        .textSelection(.enabled)
                } else {
                    let message = isBusy ? localized("正在连接备忘录并载入工作区…") : statusMessage
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        if isBusy {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: statusIconName)
                                .foregroundStyle(statusColor)
                        }
                        Text(verbatim: message)
                            .font(AppTypography.control)
                            .lineSpacing(3)
                            .lineLimit(5)
                            .fixedSize(horizontal: false, vertical: true)
                            .help(message)
                    }
                }
            }
            .padding(.horizontal, 4)
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack {
                Button("打开系统设置", systemImage: "gearshape", action: onOpenAutomationSettings)
                    .buttonStyle(.bordered)

                Spacer()

                if isConnected {
                    Button("开始使用", systemImage: "checkmark", action: onDismiss)
                        .buttonStyle(.borderedProminent)
                } else {
                    Button(
                        connectTitle,
                        systemImage: "checkmark.shield",
                        action: onAuthorizeAndConnect
                    )
                    .buttonStyle(.borderedProminent)
                    .disabled(isBusy)
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 24)
        .padding(.top, 36)
        .frame(width: 460)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var connectTitle: String {
        if isBusy { return localized("正在连接…") }
        return workspaceStore.permissionState == .notDetermined
            ? localized("授权并连接备忘录") : localized("重新连接")
    }

    private var statusIconName: String {
        switch workspaceStore.permissionState {
        case .authorized:
            return isConnected ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
        case .denied:
            return "exclamationmark.triangle.fill"
        case .notDetermined:
            return "questionmark.circle.fill"
        case .unavailable:
            return "xmark.octagon.fill"
        }
    }

    private var statusColor: Color {
        switch workspaceStore.permissionState {
        case .authorized:
            return isConnected ? .green : .orange
        case .denied, .unavailable:
            return .orange
        case .notDetermined:
            return .accentColor
        }
    }

    private var statusMessage: String {
        switch workspaceStore.permissionState {
        case .authorized:
            if workspaceStore.activeFolder == nil {
                return localized("未找到可用文件夹。请在「备忘录」中完成账户设置或创建文件夹，然后重新连接。")
            }
            return localized("已连接备忘录，可以开始记录。")
        case .denied:
            return localized("在「隐私与安全性 → 自动化」中允许 StickyNote 访问「备忘录」，然后点「重新连接」。")
        case .notDetermined:
            return localized("点「授权并连接备忘录」后，在系统弹窗中点「好」。")
        case .unavailable(let detail):
            return localized("当前无法检测权限：\(detail.text)")
        }
    }
}

#if DEBUG
#Preview("Onboarding — Not Determined") {
    PermissionOnboardingView(
        requestState: PermissionRequestState(),
        onAuthorizeAndConnect: {},
        onOpenAutomationSettings: {},
        onDismiss: {}
    )
    .withAppEnvironment(.makePreview(permissionState: .notDetermined))
}
#endif
