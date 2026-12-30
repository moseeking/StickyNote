import AppKit
import Carbon.HIToolbox
import Foundation

extension ShortcutCommand {
    /// Only views without a settings environment should assume built-in keys.
    @MainActor
    func binding(in settings: AppSettings?) -> HotKeyShortcut? {
        guard let settings else { return defaultShortcut }
        return settings.shortcut(for: self)
    }
}

/// Only the editor receiving the event can change its pin, including when
/// the edge panel accepts keyboard input without activating the app.
@MainActor
protocol NotePinShortcutTarget: NSWindow {
    var shortcutSettings: AppSettings? { get }
    var onTogglePin: (() -> Void)? { get }
}

extension NotePinShortcutTarget {
    func isCloseShortcut(_ event: NSEvent) -> Bool {
        event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock) == .command
            && event.charactersIgnoringModifiers?.lowercased() == "w"
    }

    func handleEditorShortcut(_ event: NSEvent, noteID: NoteID?, close: (() -> Void)?) -> Bool {
        if isCloseShortcut(event) {
            close?()
            return true
        }
        if handlePinShortcut(event) { return true }
        guard ShortcutCommand.find.binding(in: shortcutSettings)?.matches(event) == true else { return false }
        NotificationCenter.default.post(
            name: .stickyNoteRequestFind,
            object: self,
            userInfo: noteID.map { [Notification.stickyNoteFindTargetNoteIDKey: $0] }
        )
        return true
    }

    func handlePinShortcut(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, canBecomeKey, let onTogglePin,
              event.windowNumber == windowNumber || (event.windowNumber == 0 && isKeyWindow),
              ShortcutCommand.togglePin.binding(in: shortcutSettings)?.matches(event) == true
        else { return false }
        if !event.isARepeat { onTogglePin() }
        return true
    }
}

/// A physical key and modifiers shared by AppKit commands and Carbon hot keys.
nonisolated struct HotKeyShortcut: Hashable, Sendable, Codable {
    let keyCode: UInt32
    let carbonModifiers: UInt32

    /// Default shortcut for quickly creating a new sticky note (`⌥⌘N`).
    static let defaultNewNote = HotKeyShortcut(
        keyCode: UInt32(kVK_ANSI_N),
        carbonModifiers: UInt32(optionKey | cmdKey)
    )

    /// Requires at least one global modifier (`⌘`, `⌥`, or `⌃`), no stray modifier bits,
    /// and a non-modifier key so plain typing is never hijacked.
    var isValidGlobalShortcut: Bool {
        let requiredMask = UInt32(cmdKey | optionKey | controlKey)
        let allowedMask = UInt32(cmdKey | optionKey | controlKey | shiftKey)
        guard (carbonModifiers & ~allowedMask) == 0 else { return false }
        guard !Self.modifierOnlyKeyCodes.contains(Int(keyCode)) else { return false }
        return (carbonModifiers & requiredMask) != 0
    }

    private static let modifierOnlyKeyCodes: Set<Int> = [
        kVK_Command, kVK_RightCommand,
        kVK_Shift, kVK_RightShift,
        kVK_Option, kVK_RightOption,
        kVK_Control, kVK_RightControl,
        kVK_CapsLock, kVK_Function,
    ]

    var modifierFlags: NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        if carbonModifiers & UInt32(controlKey) != 0 { flags.insert(.control) }
        if carbonModifiers & UInt32(optionKey) != 0 { flags.insert(.option) }
        if carbonModifiers & UInt32(shiftKey) != 0 { flags.insert(.shift) }
        if carbonModifiers & UInt32(cmdKey) != 0 { flags.insert(.command) }
        return flags
    }

    var menuKey: String {
        switch Int(keyCode) {
        case kVK_Space: return " "
        case kVK_Return: return "\r"
        case kVK_Tab: return "\t"
        case kVK_Escape: return ""
        default:
            let symbol = Self.keySymbol(for: keyCode)
            return symbol.count == 1 ? symbol.lowercased() : ""
        }
    }

    @MainActor
    static func from(_ event: NSEvent) -> Self {
        Self(keyCode: UInt32(event.keyCode), carbonModifiers: carbonModifiers(from: event.modifierFlags))
    }

    @MainActor
    func matches(_ event: NSEvent) -> Bool {
        accepts(Self.from(event))
    }

    // The original size shortcuts also accepted Control-Plus and Control-Underscore.
    func accepts(_ other: Self) -> Bool {
        if self == other { return true }
        return carbonModifiers == UInt32(controlKey)
            && (keyCode == kVK_ANSI_Equal || keyCode == kVK_ANSI_Minus)
            && keyCode == other.keyCode
            && other.carbonModifiers == UInt32(controlKey | shiftKey)
    }

    var isReserved: Bool {
        switch modifierFlags {
        case .command: return ["a", "c", "v", "x", "z", "q", "w", ",", "h", "m", "\t", " "].contains(menuKey)
        case [.command, .shift]: return ["z", "\t"].contains(menuKey)
        case [.command, .option, .shift]: return menuKey == "v"
        case [.command, .option]: return menuKey == "h"
        case .control: return menuKey == " "
        default: return false
        }
    }

    /// Human-readable macOS shortcut glyphs (e.g. `"⌥⌘N"`).
    var displayString: String {
        var result = ""
        if (carbonModifiers & UInt32(controlKey)) != 0 { result.append("⌃") }
        if (carbonModifiers & UInt32(optionKey)) != 0 { result.append("⌥") }
        if (carbonModifiers & UInt32(shiftKey)) != 0 { result.append("⇧") }
        if (carbonModifiers & UInt32(cmdKey)) != 0 { result.append("⌘") }
        result.append(Self.keySymbol(for: keyCode))
        return result
    }

    /// Converts AppKit `NSEvent.ModifierFlags` into Carbon modifier bits.
    static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var mask: UInt32 = 0
        if flags.contains(.command) { mask |= UInt32(cmdKey) }
        if flags.contains(.option) { mask |= UInt32(optionKey) }
        if flags.contains(.control) { mask |= UInt32(controlKey) }
        if flags.contains(.shift) { mask |= UInt32(shiftKey) }
        return mask
    }

    // Physical ANSI keys keep their labels when the active input method changes.
    private static let keySymbols: [Int: String] = [
        kVK_ANSI_A: "A", kVK_ANSI_B: "B", kVK_ANSI_C: "C", kVK_ANSI_D: "D", kVK_ANSI_E: "E",
        kVK_ANSI_F: "F", kVK_ANSI_G: "G", kVK_ANSI_H: "H", kVK_ANSI_I: "I", kVK_ANSI_J: "J",
        kVK_ANSI_K: "K", kVK_ANSI_L: "L", kVK_ANSI_M: "M", kVK_ANSI_N: "N", kVK_ANSI_O: "O",
        kVK_ANSI_P: "P", kVK_ANSI_Q: "Q", kVK_ANSI_R: "R", kVK_ANSI_S: "S", kVK_ANSI_T: "T",
        kVK_ANSI_U: "U", kVK_ANSI_V: "V", kVK_ANSI_W: "W", kVK_ANSI_X: "X", kVK_ANSI_Y: "Y",
        kVK_ANSI_Z: "Z",
        kVK_ANSI_0: "0", kVK_ANSI_1: "1", kVK_ANSI_2: "2", kVK_ANSI_3: "3", kVK_ANSI_4: "4",
        kVK_ANSI_5: "5", kVK_ANSI_6: "6", kVK_ANSI_7: "7", kVK_ANSI_8: "8", kVK_ANSI_9: "9",
        kVK_ANSI_Equal: "=", kVK_ANSI_Minus: "-", kVK_ANSI_Comma: ",", kVK_ANSI_Period: ".",
        kVK_ANSI_LeftBracket: "[", kVK_ANSI_RightBracket: "]", kVK_ANSI_Semicolon: ";",
        kVK_ANSI_Quote: "'", kVK_ANSI_Slash: "/", kVK_ANSI_Backslash: "\\", kVK_ANSI_Grave: "\u{60}",
        kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Escape: "⎋",
    ]

    private static func keySymbol(for keyCode: UInt32) -> String {
        keySymbols[Int(keyCode)] ?? "Key(\(keyCode))"
    }
}
