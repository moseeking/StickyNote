import AppKit
import SwiftUI

struct GeneralSettingsTabView: View {
    @Environment(AppSettings.self) private var appSettings

    let launchAtLoginService: LaunchAtLoginService
    @ObservedObject var updates: AppUpdates

    @State private var launchErrorMessage: String?
    @State private var loginStatusDescription: String?
    @State private var requiresLoginApproval: Bool = false

    private var launchAtLoginBinding: Binding<Bool> {
        Binding(
            get: { appSettings.launchAtLogin },
            set: { newValue in
                do {
                    try launchAtLoginService.setEnabled(newValue)
                    appSettings.launchAtLogin = launchAtLoginService.isEnabled
                    launchErrorMessage = nil
                    refreshLoginStatus()
                } catch {
                    launchErrorMessage = error.localizedDescription
                    refreshLoginStatus()
                }
            }
        )
    }

    private var updateDetail: String? {
        if updates.startupFailed { return localized("更新服务启动失败，请重新打开应用。") }
        guard updates.enabled else {
            return updates.releasesURL == nil ? localized("尚未配置更新来源") : nil
        }
        if updates.installDeferred { return localized("请先保存便签并处理同步冲突，再重新检查更新。") }
        if let version = updates.availableVersion { return localized("发现新版本 \(version)") }
        guard let date = updates.lastCheck else { return nil }
        let stamp = date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened)
            .locale(AppLocalization.shared.locale))
        return localized("上次检查：\(stamp)")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsSectionCardView {
                SettingsRow(localized("语言")) {
                    Picker(localized("语言"), selection: Binding(
                        get: { appSettings.language }, set: appSettings.selectLanguage
                    )) {
                        ForEach(AppLanguage.allCases, id: \.self) { language in
                            Text(verbatim: language.title).tag(language)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                Divider()
                SettingsRow(localized("登录时自动启动"), detail: loginStatusDescription) {
                    Toggle("登录时自动启动", isOn: launchAtLoginBinding)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }
                if requiresLoginApproval {
                    Button("打开登录项设置") {
                        launchAtLoginService.openSystemSettingsLoginItems()
                    }
                    .buttonStyle(.link)
                    .font(AppTypography.detail)
                }
                if let launchErrorMessage {
                    SettingsWarning(message: launchErrorMessage)
                }
            }

            SettingsSectionCardView(localized("关于")) {
                SettingsRow("StickyNote " + updates.version, detail: updateDetail) {
                    if !updates.enabled, let url = updates.releasesURL {
                        Link(destination: url) {
                            Label(localized("查看 GitHub 发布页"), systemImage: "arrow.up.right")
                        }
                    } else {
                        Button(updates.availableVersion == nil ? localized("检查更新…") : localized("查看更新…")) {
                            updates.check()
                        }
                        .disabled(!updates.canCheck)
                    }
                }
                if updates.enabled {
                    Divider()
                    SettingsRow(localized("自动检查更新")) {
                        Toggle("自动检查更新", isOn: Binding(get: { updates.automatic }, set: updates.setAutomatic))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .help(localized("每天检查一次，安装前会询问你。"))
                    }
                }
                Divider()
                SettingsRow(localized("开发者")) {
                    Text(verbatim: "mosey")
                }
                Divider()
                SettingsRow(localized("主开发")) {
                    Text(verbatim: "ChatGPT 6.3")
                }
                Divider()
                SettingsRow(localized("辅助测试")) {
                    Text(verbatim: "Gemini Neno")
                }
            }
        }
        .onChange(of: AppLocalization.shared.locale) { loginStatusDescription = launchAtLoginService.statusDescription }
        .onAppear {
            launchErrorMessage = nil
            appSettings.refreshLanguage()
            refreshLoginStatus()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshLoginStatus()
        }
    }

    private func refreshLoginStatus() {
        let systemEnabled = launchAtLoginService.isEnabled
        if appSettings.launchAtLogin != systemEnabled {
            appSettings.launchAtLogin = systemEnabled
        }
        loginStatusDescription = launchAtLoginService.statusDescription
        requiresLoginApproval = launchAtLoginService.requiresApproval
    }
}
