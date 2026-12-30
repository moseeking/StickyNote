import AppKit
import Carbon.HIToolbox
import SwiftUI

/// Keep the local monitor and the Carbon callback under the same window's ownership.
@MainActor
final class ShortcutRecording {
    let command: ShortcutCommand
    private weak var window: NSWindow?
    private weak var manager: GlobalHotKeyManager?
    private var monitor: Any?

    init(
        command: ShortcutCommand, window: NSWindow, manager: GlobalHotKeyManager,
        onShortcut: @escaping (HotKeyShortcut) -> Void, onEvent: @escaping (NSEvent) -> NSEvent?
    ) {
        // makeKey can synchronously deliver the previous key window's resignation.
        window.makeKey()
        self.window = window
        self.command = command
        self.manager = manager
        manager.recordingHandler = onShortcut
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown, .rightMouseDown], handler: onEvent
        )
    }

    func owns(_ target: NSWindow?) -> Bool {
        target != nil && window === target
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        manager?.recordingHandler = nil
        manager = nil
    }

    isolated deinit { stop() }
}

struct ShortcutSettingsTabView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(\.settingsWindowReference) private var settingsWindow

    let hotKeyManager: GlobalHotKeyManager
    let onUpdateShortcut: (ShortcutCommand, HotKeyShortcut?) -> Bool
    let onToggleGlobalHotKeys: () -> Void

    @State private var recording: ShortcutRecording?
    @State private var cancelledMouseDown: (command: ShortcutCommand, eventNumber: Int)?
    @State private var error: (command: ShortcutCommand, shortcut: HotKeyShortcut?)?

    private var globalHotKeysEnabled: Binding<Bool> {
        Binding(get: { settings.isGlobalHotKeysEnabled }, set: { enabled in
            settings.isGlobalHotKeysEnabled = enabled
            // Register before the rows check the actual Carbon bindings for conflicts.
            onToggleGlobalHotKeys()
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SettingsSectionCardView {
                SettingsRow(localized("启用全局快捷键")) {
                    Toggle("启用全局快捷键", isOn: globalHotKeysEnabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }
                Divider()
                rows([.quickNewNote, .toggleDeck])
            }

            SettingsSectionCardView(localized("应用内")) {
                rows([.newNote, .refresh, .openInNotes])
            }

            SettingsSectionCardView(localized("编辑便签")) {
                rows([.togglePin, .find, .bold, .italic, .underline, .strikethrough, .increaseFontSize, .decreaseFontSize])
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { notification in
            if recording?.owns(notification.object as? NSWindow) == true { stopRecording() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            stopRecording()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
            // A non-key window can close without sending didResignKey or disappearing from SwiftUI.
            if recording?.owns(notification.object as? NSWindow) == true { stopRecording() }
        }
        .onDisappear { stopRecording() }
    }

    private func rows(_ commands: [ShortcutCommand]) -> some View {
        VStack(spacing: 8) {
            ForEach(commands, id: \.self) { command in
                let shortcut = settings.shortcut(for: command)
                SettingsRow(command.title) {
                    if let preset = command.defaultShortcut, shortcut != preset {
                        Button {
                            apply(preset, to: command)
                        } label: {
                            Image(systemName: "arrow.counterclockwise")
                                .font(AppTypography.detail.weight(.medium))
                                .frame(width: 24, height: 28)
                                .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("恢复「\(command.title)」默认快捷键")
                        .help("恢复默认快捷键 \(preset.displayString)")
                    }
                    keyField(command, shortcut: shortcut)
                }
                if let message = warning(for: command, shortcut: shortcut) {
                    SettingsWarning(message: message)
                }
            }
        }
    }

    private func keyField(_ command: ShortcutCommand, shortcut: HotKeyShortcut?) -> some View {
        let active = recording?.command == command
        let showsClearButton = shortcut != nil && !active
        let label = active ? localized("按下组合键…") : shortcut?.displayString ?? localized("未设置")
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        // Keep the entire label inside its own button, including the end of ⌃⌥⇧⌘Space.
        return HStack(spacing: 0) {
            Button {
                handleFieldTap(command)
            } label: {
                Text(verbatim: label)
                    .font(AppTypography.control.weight(shortcut == nil ? .regular : .medium))
                    .foregroundStyle(active ? Color.accentColor : shortcut == nil ? .secondary : .primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .padding(.leading, showsClearButton ? 24 : 8)
                    .padding(.trailing, showsClearButton ? 2 : 8)
                    .frame(maxWidth: .infinity, minHeight: 28)
                    .contentShape(.rect)
            }
            .accessibilityLabel("修改「\(command.title)」快捷键")
            .accessibilityValue(label)
            .help("点按后输入组合键，按 Delete 清空，按 Esc 取消")
            if showsClearButton {
                Button {
                    if consumeCancelledClick(for: command) { return }
                    apply(nil, to: command)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 28)
                        .contentShape(.rect)
                }
                .accessibilityLabel("清空「\(command.title)」快捷键")
                .help("清空快捷键")
            }
        }
        .buttonStyle(.plain)
        .frame(width: 128)
        .background(active ? Color.accentColor.opacity(0.10) : Color.primary.opacity(0.04), in: shape)
        .overlay { shape.strokeBorder(active ? Color.accentColor : Color.primary.opacity(0.13)).allowsHitTesting(false) }
    }

    private func consumeCancelledClick(for command: ShortcutCommand) -> Bool {
        if let cancelled = cancelledMouseDown,
           cancelled.command == command,
           NSApp.currentEvent?.eventNumber == cancelled.eventNumber {
            cancelledMouseDown = nil
            return true
        }
        cancelledMouseDown = nil
        return false
    }

    private func handleFieldTap(_ command: ShortcutCommand) {
        if consumeCancelledClick(for: command) { return }
        if recording?.command == command {
            stopRecording()
        } else {
            startRecording(command)
        }
    }

    private func warning(for command: ShortcutCommand, shortcut: HotKeyShortcut?) -> String? {
        if let error, error.command == command {
            if let reason = settings.shortcutConflict(error.shortcut, for: command) { return reason }
            guard let attempted = error.shortcut else { return localized("无法清空快捷键，请重试。") }
            return localized("\(attempted.displayString) 已被占用，请换一个组合。")
        }
        if let shortcut, settings.isGlobalHotKeysEnabled, let action = command.globalAction,
           hotKeyManager.registeredShortcut(for: action) != shortcut {
            return localized("无法启用此快捷键，请换一个组合。")
        }
        return nil
    }

    private func startRecording(_ command: ShortcutCommand) {
        stopRecording()
        // An accessibility press can arrive without a mouse event or with a stale event from another window.
        guard let targetWindow = settingsWindow?.window else { return }
        // Limit capture to this app, and intercept menu equivalents before they can run.
        recording = ShortcutRecording(
            command: command, window: targetWindow, manager: hotKeyManager,
            onShortcut: { apply($0, to: command) }
        ) { event in
            guard event.type == .keyDown, recording?.owns(event.window) == true else {
                if event.type == .leftMouseDown, let current = recording?.command {
                    cancelledMouseDown = (current, event.eventNumber)
                }
                stopRecording()
                return event
            }
            if !event.isARepeat {
                let primaryModifiers = event.modifierFlags.intersection([.command, .option, .control])
                if event.keyCode == kVK_Escape && primaryModifiers.isEmpty {
                    stopRecording()
                } else if (event.keyCode == kVK_Delete || event.keyCode == kVK_ForwardDelete) && primaryModifiers.isEmpty {
                    apply(nil, to: command)
                } else {
                    apply(.from(event), to: command)
                }
            }
            return nil
        }
    }

    private func stopRecording() {
        guard recording != nil || error != nil else { return }
        recording?.stop()
        recording = nil
        error = nil
    }

    private func apply(_ shortcut: HotKeyShortcut?, to command: ShortcutCommand) {
        if settings.shortcutConflict(shortcut, for: command) != nil || !onUpdateShortcut(command, shortcut) {
            error = (command, shortcut)
        } else {
            stopRecording()
        }
    }
}
