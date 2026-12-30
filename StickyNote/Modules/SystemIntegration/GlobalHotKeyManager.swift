import Carbon.HIToolbox
import Foundation
import Observation

/// Registers system-wide keyboard shortcuts using Carbon `RegisterEventHotKey` without requiring
/// macOS Accessibility permissions.
@Observable
@MainActor
final class GlobalHotKeyManager {
    private nonisolated static let signature: OSType = 0x5354_4B59 // 'STKY'

    @ObservationIgnored private var eventHandlerRef: EventHandlerRef?
    private struct Registration {
        let ref: EventHotKeyRef
        let shortcut: HotKeyShortcut
        var handler: () -> Void
    }
    private var registrations: [HotKeyAction: Registration] = [:]

    /// Carbon consumes already registered shortcuts before AppKit sees them.
    /// Forward those keys to the active recorder without executing their actions.
    @ObservationIgnored var recordingHandler: ((HotKeyShortcut) -> Void)?

    /// Runs on the main actor so Carbon (main-thread-only) cleanup never races `carbonHotKeyCallback`.
    isolated deinit {
        unregisterAll()
    }

    /// Returns the currently active shortcut registered for `action`, if any.
    func registeredShortcut(for action: HotKeyAction) -> HotKeyShortcut? {
        registrations[action]?.shortcut
    }

    /// Registers (or replaces) a global shortcut for `action`, preserving any previous binding on failure.
    @discardableResult
    func register(
        shortcut: HotKeyShortcut?,
        for action: HotKeyAction,
        handler: @escaping () -> Void
    ) -> Bool {
        guard let shortcut else {
            unregister(action: action)
            return true
        }
        guard shortcut.isValidGlobalShortcut else { return false }
        // Replacing just the handler must not surrender the Carbon reservation.
        if registrations[action]?.shortcut == shortcut {
            registrations[action]?.handler = handler
            return true
        }
        guard !registrations.values.contains(where: { $0.shortcut == shortcut }),
              installEventHandlerIfNeeded() else { return false }

        let previous = registrations[action]
        if let previous { UnregisterEventHotKey(previous.ref) }
        if let next = reserve(shortcut, for: action, handler: handler) {
            registrations[action] = next
            return true
        }

        // A conflicting replacement must not erase the previous working shortcut.
        registrations[action] = previous.flatMap { reserve($0.shortcut, for: action, handler: $0.handler) }
        removeEventHandlerIfIdle()
        return false
    }

    private func reserve(_ shortcut: HotKeyShortcut, for action: HotKeyAction,
                         handler: @escaping () -> Void) -> Registration? {
        let id = EventHotKeyID(signature: Self.signature, id: action.rawValue)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(shortcut.keyCode, shortcut.carbonModifiers, id,
                                         GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &ref)
        guard status == noErr, let ref else { return nil }
        return Registration(ref: ref, shortcut: shortcut, handler: handler)
    }

    func unregister(action: HotKeyAction) {
        if let old = registrations.removeValue(forKey: action) {
            UnregisterEventHotKey(old.ref)
        }
        removeEventHandlerIfIdle()
    }

    func unregisterAll() {
        for item in registrations.values { UnregisterEventHotKey(item.ref) }
        registrations.removeAll()
        removeEventHandlerIfIdle()
    }

    private func removeEventHandlerIfIdle() {
        guard registrations.isEmpty, let eventHandlerRef else { return }
        RemoveEventHandler(eventHandlerRef)
        self.eventHandlerRef = nil
    }

    private func installEventHandlerIfNeeded() -> Bool {
        if eventHandlerRef != nil {
            return true
        }

        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let userData = Unmanaged.passUnretained(self).toOpaque()
        var handlerRef: EventHandlerRef?
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            Self.carbonHotKeyCallback,
            1,
            &eventSpec,
            userData,
            &handlerRef
        )

        guard status == noErr, let handlerRef else {
            return false
        }
        eventHandlerRef = handlerRef
        return true
    }

    private func handleCarbonHotKeyID(_ rawID: UInt32) {
        guard let action = HotKeyAction(rawValue: rawID), let registration = registrations[action] else { return }
        if let recordingHandler {
            recordingHandler(registration.shortcut)
        } else {
            registration.handler()
        }
    }

    private nonisolated static let carbonHotKeyCallback: EventHandlerUPP = { _, eventRef, userData in
        guard let eventRef, let userData else {
            return OSStatus(eventNotHandledErr)
        }

        var hotKeyID = EventHotKeyID()
        let status = GetEventParameter(
            eventRef,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &hotKeyID
        )
        guard status == noErr, hotKeyID.signature == GlobalHotKeyManager.signature else {
            return OSStatus(eventNotHandledErr)
        }

        let rawActionID = hotKeyID.id
        let manager = Unmanaged<GlobalHotKeyManager>.fromOpaque(userData).takeUnretainedValue()
        MainActor.assumeIsolated {
            manager.handleCarbonHotKeyID(rawActionID)
        }
        return noErr
    }
}
