import AppKit
import SwiftUI

struct MCPSettingsTabView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(MCPService.self) private var service: MCPService?

    @State private var confirmingDisable = false
    @State private var confirmingRotation = false
    @State private var copiedFormat: String?
    @State private var copyFailed = false

    private var enabled: Binding<Bool> {
        Binding(
            get: { settings.mcpToken != nil },
            set: { value in
                if value { settings.setMCPEnabled(true) }
                else { confirmingDisable = true }
            }
        )
    }

    var body: some View {
        @Bindable var settings = settings
        let running = service?.isRunning == true
        VStack(alignment: .leading, spacing: 18) {
            SettingsSectionCardView(localized("访问权限")) {
                SettingsRow(localized("允许本机 Agent 连接"),
                            detail: localized("仅限当前工作区，需保持 StickyNote 运行。")) {
                    if running {
                        Label {
                            Text("运行中")
                        } icon: {
                            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        }
                        .font(AppTypography.detail)
                        .fixedSize()
                    }
                    Toggle("允许本机 Agent 连接", isOn: enabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .disabled(service == nil)
                }
                if let message = settings.mcpCredentialError ?? service?.startError {
                    SettingsWarning(message: message)
                }
                Divider()
                SettingsRow(localized("允许修改便签"),
                            detail: localized("默认只读。开启后可新建、打开和编辑便签，不能删除或归档。整篇改写会清除原有格式。")) {
                    Toggle("允许修改便签", isOn: $settings.mcpAllowsWrites)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .disabled(!running)
                }
            }

            SettingsSectionCardView(localized("客户端配置")) {
                Text("配置含访问令牌，请仅用于可信客户端。")
                    .font(AppTypography.detail)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 10) {
                    copyButton("JSON") { service?.configurationJSON }
                    copyButton("TOML") { service?.configurationTOML }
                }
                .disabled(!running)
                if copyFailed {
                    SettingsWarning(message: localized("未能复制配置，请重试。"))
                }
                Divider()
                SettingsRow(localized("访问令牌")) {
                    Button("重置令牌…") { confirmingRotation = true }
                        .disabled(settings.mcpToken == nil)
                }
            }
        }
        .alert("关闭 MCP 连接？", isPresented: $confirmingDisable) {
            Button("取消", role: .cancel) {}
            Button("关闭连接", role: .destructive) { settings.setMCPEnabled(false) }
        } message: {
            Text(localizedWarning("**当前令牌将失效**。再次开启后，请重新复制配置。"))
        }
        .alert("重置访问令牌？", isPresented: $confirmingRotation) {
            Button("取消", role: .cancel) {}
            Button("重置令牌", role: .destructive) { settings.rotateMCPToken() }
        } message: {
            Text(localizedWarning("**旧配置将立即失效**。请用新配置重新连接客户端。"))
        }
        .onChange(of: settings.mcpToken) { _, _ in
            copiedFormat = nil
            copyFailed = false
        }
        .task(id: copiedFormat) {
            guard copiedFormat != nil else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            copiedFormat = nil
        }
    }

    private func copyButton(_ format: String, configuration: @escaping () -> String?) -> some View {
        let copied = copiedFormat == format
        return Button {
            let board = NSPasteboard.general
            let item = NSPasteboardItem()
            guard let config = configuration(), item.setString(config, forType: .string) else {
                copyFailed = true
                return
            }
            // Keep credentials off Universal Clipboard and mark them for clipboard managers.
            item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
            board.prepareForNewContents(with: .currentHostOnly)
            copyFailed = !board.writeObjects([item])
            copiedFormat = copyFailed ? nil : format
        } label: {
            Label(copied ? localized("已复制 \(format)") : localized("复制 \(format)"),
                  systemImage: copied ? "checkmark" : "doc.on.doc")
                .frame(minWidth: 98)
        }
    }
}
