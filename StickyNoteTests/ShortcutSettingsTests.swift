import AppKit
import Carbon.HIToolbox
import Foundation
import SwiftUI
import Testing
@testable import StickyNote

@MainActor
@Suite("Custom keyboard shortcuts")
struct ShortcutSettingsTests {
    @Test("Each shortcut view can resolve its own settings window without a key or mouse event")
    func shortcutWindowOwner() async throws {
        struct Probe: View {
            @Environment(\.settingsWindowReference) private var owner
            let capture: (SettingsWindowReference?) -> Void

            var body: some View { Color.clear.onAppear { capture(owner) } }
        }
        _ = NSApplication.shared
        var references: [Int: SettingsWindowReference] = [:]
        let windows = (0 ..< 2).map { index in
            let window = SettingsWindowView.makeWindow(hosting: Probe { references[index] = $0 })
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.orderFront(nil)
            return window
        }
        defer { windows.forEach { $0.close() } }
        let deadline = ContinuousClock.now + .seconds(2)
        while references.count < windows.count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        for (index, window) in windows.enumerated() {
            #expect(references[index]?.window === window)
        }
    }

    private final class RecordingWindow: NSWindow {
        var didMakeKey: (() -> Void)?
        override func makeKey() { didMakeKey?() }
    }

    @Test("The previous key window cannot interrupt startup or leave orphan shortcut handlers")
    func recordingWindowHandoff() throws {
        let target = RecordingWindow()
        let other = NSWindow()
        let manager = GlobalHotKeyManager()
        var recording: ShortcutRecording?
        func resign(_ window: NSWindow) {
            guard recording?.owns(window) == true else { return }
            recording?.stop()
            recording = nil
        }
        var activations = 0
        target.didMakeKey = {
            activations += 1
            #expect(manager.recordingHandler == nil)
            resign(other)
        }
        defer { target.didMakeKey = nil }
        var captured: HotKeyShortcut?
        recording = ShortcutRecording(
            command: .quickNewNote, window: target, manager: manager,
            onShortcut: { captured = $0 }, onEvent: { $0 }
        )
        try #require(activations == 1)
        resign(other)
        manager.recordingHandler?(.defaultNewNote)
        #expect(captured == .defaultNewNote)
        #expect(recording?.command == .quickNewNote)
        resign(target)
        #expect(recording == nil)
        #expect(manager.recordingHandler == nil)
    }

    @Test("The longest valid shortcut leaves the entire clear target unchanged")
    func clearButtonHasItsOwnSpace() throws {
        let (settings, clearSettings) = try makeTestSettings()
        defer { clearSettings() }
        settings.isGlobalHotKeysEnabled = false
        let manager = GlobalHotKeyManager()
        func render(_ code: Int) throws -> NSBitmapImageRep {
            let chord = HotKeyShortcut(keyCode: UInt32(code), carbonModifiers: UInt32(controlKey | optionKey | shiftKey | cmdKey))
            try #require(settings.setShortcut(chord, for: .quickNewNote))
            let view = ShortcutSettingsTabView(hotKeyManager: manager, onUpdateShortcut: { _, _ in false },
                                               onToggleGlobalHotKeys: {})
                .environment(settings).environment(\.colorScheme, .light).frame(width: 420)
            // The tab contains an AppKit switch, which ImageRenderer cannot flatten.
            let host = NSHostingView(rootView: view)
            let window = editorTestWindow(width: 420, height: ceil(host.fittingSize.height), hosting: host)
            defer { window.close() }
            host.layoutSubtreeIfNeeded()
            let image = try #require(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(host.bounds.width * 2), pixelsHigh: Int(host.bounds.height * 2),
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            ))
            image.size = host.bounds.size
            host.cacheDisplay(in: host.bounds, to: image)
            return image
        }
        let short = try render(kVK_ANSI_K)
        let long = try render(kVK_Space)
        // Right-hand button is 24×28pt, inset 18pt from the card edge.
        try #require(short.pixelsWide == 420 * 2)
        try #require(short.pixelsWide == long.pixelsWide && short.pixelsHigh == long.pixelsHigh)
        let end = short.pixelsWide - 18 * 2
        let columns = end - 24 * 2 ..< end
        let rows = 62 * 2 ..< 90 * 2
        try #require(columns.lowerBound >= 0 && columns.upperBound <= short.pixelsWide)
        try #require(rows.lowerBound >= 0 && rows.upperBound <= short.pixelsHigh)
        // Two blank or stale snapshots must not pass the button comparison.
        let label = end - 128 * 2 ..< columns.lowerBound
        let labelChanged = rows.contains { y in
            label.contains { x in short.colorAt(x: x, y: y) != long.colorAt(x: x, y: y) }
        }
        try #require(labelChanged)
        for y in rows {
            for x in columns {
                guard let a = short.colorAt(x: x, y: y), let b = long.colorAt(x: x, y: y) else {
                    Issue.record("Missing pixel at (\(x), \(y))")
                    return
                }
                if a != b {
                    Issue.record("The long shortcut extends into the clear button")
                    return
                }
            }
        }
    }

    @Test("Fresh settings bind only quick capture, new note, find, bold, italic and underline")
    func minimalDefaults() throws {
        let (settings, clearSettings) = try makeTestSettings()
        defer { clearSettings() }
        let expected: [ShortcutCommand: String] = [
            .quickNewNote: "⌥⌘N", .newNote: "⌘N", .find: "⌘F", .bold: "⌘B", .italic: "⌘I", .underline: "⌘U"
        ]
        for command in ShortcutCommand.allCases {
            #expect(settings.shortcut(for: command)?.displayString == expected[command])
            #expect(command.binding(in: nil)?.displayString == expected[command])
            #expect(settings.shortcutHint(for: command) == (expected[command].map { expectedCopy("（\($0)）", " (\($0))") } ?? ""))
        }
    }

    @Test("Clearing persists, frees the key for reuse and keeps the pin unbound on upgrade")
    func unboundCommands() throws {
        let suite = "StickyNoteTests.unbound.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        let custom = HotKeyShortcut(keyCode: UInt32(kVK_ANSI_K), carbonModifiers: UInt32(controlKey | optionKey))
        for command in ShortcutCommand.allCases {
            #expect(settings.setShortcut(custom, for: command))
            #expect(settings.setShortcut(nil, for: command))
            #expect(settings.shortcutHint(for: command).isEmpty)
            #expect(command.binding(in: settings) == nil)
            #expect(command.binding(in: nil) == command.defaultShortcut)
        }
        let cold = AppSettings(defaults: defaults)
        #expect(ShortcutCommand.allCases.allSatisfy { cold.shortcut(for: $0) == nil })
        let freed = HotKeyShortcut(keyCode: UInt32(kVK_ANSI_P), carbonModifiers: UInt32(cmdKey))
        #expect(cold.setShortcut(freed, for: .find))
        let reused = AppSettings(defaults: defaults)
        #expect(reused.shortcut(for: .togglePin) == nil)
        #expect(reused.shortcut(for: .find) == freed)
        #expect(!reused.setShortcut(freed, for: .togglePin))
        #expect(reused.setShortcut(nil, for: .find))
        for command in ShortcutCommand.allCases {
            #expect(reused.setShortcut(command.defaultShortcut, for: command))
        }
        let reset = AppSettings(defaults: defaults)
        #expect(ShortcutCommand.allCases.allSatisfy { reset.shortcut(for: $0) == $0.defaultShortcut })
    }

    @Test("Upgrading keeps custom keys and explicit opt-outs without assigning a new pin shortcut")
    func preservePinKeyOnUpgrade() throws {
        let suite = "StickyNoteTests.pinUpgrade.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = HotKeyShortcut(keyCode: UInt32(kVK_ANSI_P), carbonModifiers: UInt32(cmdKey))
        let custom = HotKeyShortcut(keyCode: UInt32(kVK_ANSI_S), carbonModifiers: UInt32(controlKey | cmdKey))
        let overrides = [ShortcutCommand.find.rawValue: original, ShortcutCommand.toggleDeck.rawValue: custom]
        defaults.set(try JSONEncoder().encode(overrides), forKey: "stickynote.shortcutOverrides")
        defaults.set(["bold"], forKey: "stickynote.unboundShortcuts")
        let settings = AppSettings(defaults: defaults)
        #expect(settings.shortcut(for: .find) == original)
        #expect(settings.shortcut(for: .toggleDeck) == custom)
        #expect(settings.shortcut(for: .bold) == nil)
        #expect(settings.shortcut(for: .togglePin) == nil)
        #expect(!settings.setShortcut(original, for: .togglePin))
        #expect(settings.setShortcut(nil, for: .toggleDeck))
        let restored = AppSettings(defaults: defaults)
        #expect(restored.shortcut(for: .toggleDeck) == nil && restored.shortcut(for: .togglePin) == nil)
        #expect(restored.shortcut(for: .find) == original && restored.shortcut(for: .bold) == nil)
    }

    @Test("Existing local and global shortcuts keep Command-U on upgrade", arguments: [ShortcutCommand.find, .quickNewNote])
    func preserveCustomUnderlineKey(_ owner: ShortcutCommand) throws {
        let suite = "StickyNoteTests.underline.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let chord = try #require(ShortcutCommand.underline.defaultShortcut)
        if owner == .quickNewNote {
            defaults.set(Int(chord.keyCode), forKey: "stickynote.newNoteHotKeyCode")
            defaults.set(Int(chord.carbonModifiers), forKey: "stickynote.newNoteHotKeyModifiers")
        } else {
            defaults.set(try JSONEncoder().encode([owner.rawValue: chord]), forKey: "stickynote.shortcutOverrides")
        }
        let settings = AppSettings(defaults: defaults)
        #expect(settings.shortcut(for: owner) == chord)
        #expect(settings.shortcut(for: .underline) == nil)
        #expect(!settings.setShortcut(chord, for: .underline))
        #expect(settings.setShortcut(nil, for: owner))
        let cold = AppSettings(defaults: defaults)
        #expect(cold.shortcut(for: .underline) == nil)
        #expect(cold.setShortcut(chord, for: .underline))
    }

    @Test("A retired checklist shortcut is free for reuse while other bindings survive an upgrade")
    func retiredChecklistShortcut() throws {
        let suite = "StickyNoteTests.retiredShortcut.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let retired = HotKeyShortcut(keyCode: UInt32(kVK_ANSI_L), carbonModifiers: UInt32(shiftKey | cmdKey))
        let custom = HotKeyShortcut(keyCode: UInt32(kVK_ANSI_K), carbonModifiers: UInt32(controlKey | optionKey))
        let overrides = ["checklist": retired, ShortcutCommand.italic.rawValue: custom]
        defaults.set(try JSONEncoder().encode(overrides), forKey: "stickynote.shortcutOverrides")
        defaults.set(["bold"], forKey: "stickynote.unboundShortcuts")

        let settings = AppSettings(defaults: defaults)
        #expect(ShortcutCommand(rawValue: "checklist") == nil)
        #expect(settings.setShortcut(retired, for: .strikethrough))
        let restored = AppSettings(defaults: defaults)
        #expect(restored.shortcut(for: .strikethrough) == retired)
        #expect(restored.shortcut(for: .italic) == custom)
        #expect(restored.shortcut(for: .bold) == nil)
    }

    @Test("Legacy quick-create can be cleared without disturbing existing key assignments")
    func legacyAndExhaustedKeys() throws {
        let suite = "StickyNoteTests.oldKeys.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(kVK_ANSI_K, forKey: "stickynote.newNoteHotKeyCode")
        defaults.set(controlKey, forKey: "stickynote.newNoteHotKeyModifiers")
        let commands = ShortcutCommand.allCases.filter { $0 != .quickNewNote && $0 != .togglePin }
        let modifiers = [0, shiftKey, optionKey, controlKey, optionKey | shiftKey,
                         controlKey | shiftKey, controlKey | optionKey, controlKey | optionKey | shiftKey]
        let overrides = Dictionary(uniqueKeysWithValues: zip(commands, modifiers).map { command, extra in
            (command.rawValue, HotKeyShortcut(keyCode: UInt32(kVK_ANSI_P), carbonModifiers: UInt32(cmdKey | extra)))
        })
        defaults.set(try JSONEncoder().encode(overrides), forKey: "stickynote.shortcutOverrides")
        let settings = AppSettings(defaults: defaults)
        #expect(settings.shortcut(for: .quickNewNote)?.keyCode == UInt32(kVK_ANSI_K))
        #expect(settings.shortcut(for: .togglePin) == nil)
        #expect(settings.setShortcut(nil, for: .quickNewNote))
        #expect(defaults.object(forKey: "stickynote.newNoteHotKeyCode") == nil)
        #expect(defaults.object(forKey: "stickynote.newNoteHotKeyModifiers") == nil)
        #expect(settings.setShortcut(nil, for: commands[0]))
        let restored = AppSettings(defaults: defaults)
        #expect(restored.shortcut(for: .togglePin) == nil && restored.shortcut(for: .quickNewNote) == nil)
        #expect(restored.setShortcut(.defaultNewNote, for: .quickNewNote))
        #expect(AppSettings(defaults: defaults).shortcut(for: .quickNewNote) == .defaultNewNote)
    }

    @Test("All commands support custom bindings, cold start and per-command reset")
    func roundTrip() throws {
        let suite = "com.stickynote.shortcut-tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        let commands = ShortcutCommand.allCases
        let keys = [kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F,
                    kVK_ANSI_G, kVK_ANSI_H, kVK_ANSI_I, kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L, kVK_ANSI_M]
        try #require(keys.count == commands.count)
        let shortcuts = keys.map { HotKeyShortcut(keyCode: UInt32($0), carbonModifiers: UInt32(controlKey | cmdKey)) }

        for (command, shortcut) in zip(commands, shortcuts) {
            #expect(settings.shortcut(for: command) == command.defaultShortcut)
            #expect(settings.setShortcut(shortcut, for: command))
        }
        let restored = AppSettings(defaults: defaults)
        for (command, shortcut) in zip(commands, shortcuts) {
            #expect(restored.shortcut(for: command) == shortcut)
            #expect(restored.setShortcut(command.defaultShortcut, for: command))
        }
        let reset = AppSettings(defaults: defaults)
        for command in commands {
            #expect(reset.shortcut(for: command) == command.defaultShortcut)
        }
    }

    @Test("Invalid keys, essential editing keys and assigned shortcuts cannot replace a saved binding")
    func shortcutsRejectConflicts() throws {
        let suite = "com.stickynote.shortcut-tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        let shortcut = HotKeyShortcut(keyCode: UInt32(kVK_ANSI_K), carbonModifiers: UInt32(controlKey | optionKey))
        #expect(settings.setShortcut(shortcut, for: .toggleDeck))
        let larger = HotKeyShortcut(keyCode: UInt32(kVK_ANSI_Equal), carbonModifiers: UInt32(controlKey))
        #expect(settings.setShortcut(larger, for: .increaseFontSize))
        let find = try #require(ShortcutCommand.find.defaultShortcut)
        for invalid in [
            .defaultNewNote, find,
            HotKeyShortcut(keyCode: UInt32(kVK_ANSI_Equal), carbonModifiers: UInt32(controlKey | shiftKey)),
            HotKeyShortcut(keyCode: UInt32(kVK_ANSI_V), carbonModifiers: UInt32(cmdKey)),
            HotKeyShortcut(keyCode: UInt32(kVK_ANSI_C), carbonModifiers: UInt32(cmdKey)),
            HotKeyShortcut(keyCode: UInt32(kVK_ANSI_A), carbonModifiers: 0),
            HotKeyShortcut(keyCode: UInt32(kVK_ANSI_B), carbonModifiers: UInt32(shiftKey)),
            HotKeyShortcut(keyCode: UInt32(kVK_Option), carbonModifiers: UInt32(cmdKey)),
            HotKeyShortcut(keyCode: UInt32.max, carbonModifiers: UInt32(cmdKey))
        ] {
            #expect(!settings.setShortcut(invalid, for: .toggleDeck))
        }
        #expect(!settings.setShortcut(shortcut, for: .find))
        #expect(AppSettings(defaults: defaults).shortcut(for: .toggleDeck) == shortcut)
    }
}
