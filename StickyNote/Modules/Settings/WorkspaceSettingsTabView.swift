import SwiftUI

struct WorkspaceSettingsTabView: View {
    @Environment(WorkspaceStore.self) private var workspaceStore
    @Environment(AppSettings.self) private var appSettings

    let onOpenAutomationSettings: () -> Void
    let onRequestPermission: () -> Void
    let onRefresh: () -> Void
    let requestState: PermissionRequestState

    // Resolve the selection against the current choices so a missing folder never
    // becomes an invalid tag. Archive also excludes the active workspace itself.
    private func folderPicker(_ title: String, folders: [NoteFolder], selected: NoteFolderID?,
                              placeholder: String?, help: String,
                              change: @escaping @MainActor @Sendable (NoteFolderID?) -> Void) -> some View {
        let folder = folders.first { $0.id == selected }
        let selection = Binding(get: { folder?.id }, set: change)
        return SettingsRow(title) {
            Picker(title, selection: selection) {
                if let placeholder { Text(placeholder).tag(NoteFolderID?.none) }
                ForEach(folders) { Text($0.displayName).tag(Optional($0.id)) }
            }
            .labelsHidden()
            .truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .help(folder?.displayName ?? help)
        }
    }

    private var syncing: Bool {
        requestState.isRequesting || workspaceStore.isLoadingFolders || workspaceStore.isLoadingNotes
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsSectionCardView {
                HStack(spacing: 16) {
                    WorkspacePaperStack()
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Apple 备忘录").font(AppTypography.section)
                        Group {
                            if syncing {
                                Text("正在同步…")
                            } else if workspaceStore.activeFolder != nil {
                                Text("\(workspaceStore.notes.count) 张便签")
                            } else {
                                Text("未连接工作区")
                            }
                        }
                        .font(AppTypography.detail)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    }
                    Spacer()
                    Button("刷新", systemImage: "arrow.clockwise", action: onRefresh)
                        .disabled(syncing || workspaceStore.permissionState != .authorized)
                }
            }

            SettingsSectionCardView {
                let folders = workspaceStore.folders
                let prompt = folders.isEmpty ? localized("暂无文件夹") : localized("选择文件夹")
                folderPicker(localized("同步文件夹"), folders: folders, selected: workspaceStore.activeFolderID,
                             placeholder: workspaceStore.activeFolder == nil ? prompt : nil,
                             help: localized("选择要同步的备忘录文件夹")) { id in
                    guard let id, id != workspaceStore.activeFolderID else { return }
                    Task { await workspaceStore.switchWorkspace(to: id) }
                }
                .disabled(folders.isEmpty)
                Divider()
                folderPicker(localized("归档文件夹"), folders: folders.filter { $0.id != workspaceStore.activeFolderID },
                             selected: workspaceStore.archiveFolderID,
                             placeholder: localized("未设置"), help: localized("选择归档位置")) { id in
                    appSettings.archiveFolderID = id
                    workspaceStore.setArchiveFolder(id)
                }
            }

            SettingsSectionCardView(localized("同步状态")) {
                SettingsRow(localized("自动化权限")) {
                    switch workspaceStore.permissionState {
                    case .authorized:
                        Label {
                            Text("已授权")
                        } icon: {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        }
                    case .denied:
                        Button("打开系统设置", systemImage: "arrow.up.right", action: onOpenAutomationSettings)
                            .buttonStyle(.link)
                    case .notDetermined:
                        Button("授权并连接", systemImage: "shield", action: onRequestPermission)
                    case .unavailable(let detail):
                        Button("重试连接", systemImage: "arrow.clockwise", action: onRequestPermission)
                            .help(detail.text)
                    }
                }
                if let lastSyncedAt = workspaceStore.lastSyncedAt {
                    Divider()
                    SettingsRow(localized("上次同步")) {
                        Text(lastSyncedAt, format: .dateTime.hour().minute().second())
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                if let errorMessage = workspaceStore.lastErrorMessage {
                    SettingsWarning(message: errorMessage)
                        .textSelection(.enabled)
                }
            }
        }
        .onAppear {
            // Check bootstrap state in this appearance pass. The delegate schedules the asynchronous refresh.
            guard !syncing, workspaceStore.permissionState == .authorized,
                  workspaceStore.folders.isEmpty else { return }
            onRefresh()
        }
    }
}

struct WorkspacePaperStack: View {
    @Environment(ThemeManager.self) private var theme
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack {
            slip(.sky).rotationEffect(.degrees(-13)).offset(x: -6, y: -3)
            slip(.mint).rotationEffect(.degrees(10)).offset(x: 5, y: -1)
            slip(.yellow)
                .overlay(alignment: .leading) {
                    VStack(alignment: .leading, spacing: 4) {
                        Capsule().frame(width: 25, height: 2)
                        Capsule().frame(width: 18, height: 2)
                        Capsule().frame(width: 22, height: 2)
                    }
                    .foregroundStyle(.black.opacity(0.28))
                    .padding(.leading, 7)
                    .padding(.top, 5)
                }
                .rotationEffect(.degrees(-4))
                .offset(y: 4)
            PaperPin(size: 22).offset(x: 6, y: -14)
        }
        .frame(width: 62, height: 54)
        .accessibilityHidden(true)
    }

    private func slip(_ color: NoteColor) -> some View {
        RoundedRectangle(cornerRadius: 5)
            .fill(theme.deckPaper(for: color, scheme: scheme).headerFill.swiftUIColor)
            .frame(width: 42, height: 36)
            .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(.white.opacity(0.5)) }
            .shadow(color: .black.opacity(0.14), radius: 2, y: 2)
    }
}
