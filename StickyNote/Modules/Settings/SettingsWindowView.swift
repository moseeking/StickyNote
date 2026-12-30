import SwiftUI

@MainActor
final class SettingsWindowReference {
    weak var window: NSWindow?
}

extension EnvironmentValues {
    @Entry var settingsWindowReference: SettingsWindowReference? = nil
}

@Observable @MainActor
final class SettingsNavigation {
    var tab: SettingsTab = .workspace
    private(set) var recoveryRequest = 0

    func showRecovery() {
        tab = .history
        recoveryRequest += 1
    }
}

struct SettingsWindowView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let launchAtLoginService: LaunchAtLoginService
    let hotKeyManager: GlobalHotKeyManager
    let onUpdateShortcut: (ShortcutCommand, HotKeyShortcut?) -> Bool
    let onToggleGlobalHotKeys: () -> Void
    let onOpenAutomationSettings: () -> Void
    var onRequestPermission: () -> Void = {}
    var onRefresh: () -> Void = {}
    var requestState = PermissionRequestState()
    var navigation = SettingsNavigation()
    @ObservedObject var updates = AppUpdates()
    var onOpenDraft: (NoteID) -> Void = { _ in }

    static let minimumSize = CGSize(width: 680, height: 460)
    static let defaultSize = CGSize(width: 760, height: 516)

    static func makeWindow(hosting rootView: some View) -> NSWindow {
        let reference = SettingsWindowReference()
        let controller = NSHostingController(rootView: rootView.environment(\.settingsWindowReference, reference))
        // The full-height sidebar already reserves space for the title bar.
        // Don't add that inset again to SwiftUI's minimum window height.
        controller.safeAreaRegions = []
        let window = NSWindow(contentViewController: controller)
        reference.window = window
        window.title = localized("StickyNote 偏好设置")
        window.styleMask = [.titled, .closable, .resizable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.titlebarSeparatorStyle = .none
        window.isMovableByWindowBackground = true
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.isReleasedWhenClosed = false
        window.minSize = minimumSize
        window.setContentSize(defaultSize)
        return window
    }

    @Namespace private var selection
    private var selectedTab: SettingsTab { navigation.tab }
    @State private var hoveredTab: SettingsTab?
    @Environment(WorkspaceStore.self) private var store
    @Environment(ThemeManager.self) private var theme
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            VStack(alignment: .leading, spacing: 0) {
                Text(selectedTab.label.title)
                    .font(AppTypography.pageTitle)
                    .accessibilityAddTraits(.isHeader)
                    .frame(maxWidth: 660, alignment: .leading)
                    .padding(.horizontal, 30)
                    .frame(maxWidth: .infinity, minHeight: 62)
                ScrollView {
                    page
                        .frame(maxWidth: 660, alignment: .leading)
                        .padding(.horizontal, 30)
                        .padding(.bottom, 16)
                        .frame(maxWidth: .infinity)
                }
                .scrollIndicatorsFlash(onAppear: true)
                .id(selectedTab)
                .id(navigation.recoveryRequest)
                .transition(.opacity)
            }
            .animation(reduceMotion ? nil : PaperMotion.hover, value: selectedTab)
        }
        // NSHostingController recomputes the window minimum from each tab.
        // Give every tab the same lower bound, including during transitions.
        .frame(minWidth: Self.minimumSize.width, idealWidth: Self.defaultSize.width,
               minHeight: Self.minimumSize.height, idealHeight: Self.defaultSize.height)
        .background(scheme == .dark ? Color(nsColor: .windowBackgroundColor) : Color(white: 0.975))
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("偏好设置")
                .font(AppTypography.section)
                .foregroundStyle(.secondary)
                .padding(.leading, 12)
                .padding(.bottom, 10)
            ForEach(SettingsTab.allCases) { tab in
                let active = selectedTab == tab
                let needsReview = tab == .history && store.history?.hasUnreviewedDrafts == true
                let hasUpdate = tab == .general && updates.availableVersion != nil
                let label = tab.label
                let paper = theme.deckPaper(for: label.paper, scheme: scheme)
                Button {
                    navigation.tab = tab
                } label: {
                    HStack(spacing: 11) {
                        Image(systemName: label.symbol)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(paper.primaryText.swiftUIColor)
                            .frame(width: 26, height: 25)
                            .background(paper.headerFill.swiftUIColor, in: .rect(cornerRadius: 7))
                            .overlay {
                                RoundedRectangle(cornerRadius: 7)
                                    .strokeBorder(.white.opacity(0.32), lineWidth: 1)
                            }
                            .shadow(color: .black.opacity(0.1), radius: 1, y: 1)
                            .rotationEffect(.degrees(hoveredTab == tab && !reduceMotion ? -6 : 0))
                            .accessibilityHidden(true)
                        // Reserve the selected label and draft badge so switching tabs never moves the divider.
                        ZStack(alignment: .leading) {
                            Text(label.title).font(AppTypography.control.weight(.semibold)).hidden()
                            Text(label.title).font(AppTypography.control.weight(active ? .semibold : .regular))
                        }
                        if tab == .history || tab == .general {
                            Circle()
                                .fill(.orange)
                                .frame(width: 7, height: 7)
                                .opacity(needsReview || hasUpdate ? 1 : 0)
                                .accessibilityHidden(true)
                        }
                    }
                    .padding(.horizontal, 11)
                    .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
                    .background {
                        if active {
                            RoundedRectangle(cornerRadius: 12)
                                .fill(.white.opacity(scheme == .dark ? 0.13 : 0.92))
                                .shadow(color: .black.opacity(0.07), radius: 3, y: 1)
                                .matchedGeometryEffect(id: "selection", in: selection)
                        } else if hoveredTab == tab {
                            RoundedRectangle(cornerRadius: 12).fill(.primary.opacity(0.05))
                        }
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .onHover { inside in
                    if inside { hoveredTab = tab }
                    else if hoveredTab == tab { hoveredTab = nil }
                }
                .accessibilityAddTraits(active ? .isSelected : [])
                .accessibilityValue(needsReview ? localized("有未确认草稿") : hasUpdate ? localized("有新版本") : "")
                .help(needsReview ? localized("查看上次退出前未确认的草稿") : label.title)
            }
            Spacer(minLength: 2)
            HStack(spacing: 5) {
                Text("StickyNote").font(AppTypography.detail.weight(.semibold))
                if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                    Text(version).font(AppTypography.metadata)
                }
            }
            .foregroundStyle(.secondary)
            .padding(.leading, 12)
        }
        .padding(.horizontal, 12)
        .padding(.top, 48)
        .padding(.bottom, 16)
        .frame(minWidth: 172)
        .fixedSize(horizontal: true, vertical: false)
        .background(Color.primary.opacity(scheme == .dark ? 0.025 : 0.04))
        .animation(reduceMotion ? nil : PaperMotion.lift, value: selectedTab)
        .animation(reduceMotion ? nil : PaperMotion.hover, value: hoveredTab)
    }

    @ViewBuilder private var page: some View {
        switch selectedTab {
        case .workspace:
            WorkspaceSettingsTabView(
                onOpenAutomationSettings: onOpenAutomationSettings,
                onRequestPermission: onRequestPermission,
                onRefresh: onRefresh, requestState: requestState
            )
        case .history:
            HistorySettingsTabView(onOpenDraft: onOpenDraft)
        case .deck:
            DeckSettingsTabView()
        case .appearance:
            AppearanceSettingsTabView()
        case .shortcuts:
            ShortcutSettingsTabView(
                hotKeyManager: hotKeyManager,
                onUpdateShortcut: onUpdateShortcut,
                onToggleGlobalHotKeys: onToggleGlobalHotKeys
            )
        case .mcp:
            MCPSettingsTabView()
        case .general:
            GeneralSettingsTabView(launchAtLoginService: launchAtLoginService, updates: updates)
        }
    }
}

#if DEBUG
#Preview("Settings Window") {
    let env = AppEnvironment.makePreview()
    SettingsWindowView(
        launchAtLoginService: env.launchAtLoginService,
        hotKeyManager: env.hotKeyManager,
        onUpdateShortcut: { _, _ in true },
        onToggleGlobalHotKeys: {},
        onOpenAutomationSettings: {}
    )
    .withAppEnvironment(env)
}
#endif
