import AppKit

/// Brings a regular window forward from a menu on the nonactivating edge panel.
@MainActor
final class AuxiliaryWindowPresenter {
    private let activate: @MainActor () -> Void
    private weak var requestedWindow: NSWindow?
    private var activationDeadline: ContinuousClock.Instant?

    init(activate: @escaping @MainActor () -> Void = { NSApp.activate() }) {
        self.activate = activate
    }

    func present(_ window: NSWindow) {
        requestedWindow = window
        activationDeadline = nil
        // The menu's tracking loop can restore the old key window on dismissal.
        // Wait for normal event delivery, including when the menu is nested.
        RunLoop.main.perform(inModes: [.default]) { [weak self, weak window] in
            MainActor.assumeIsolated {
                guard let self, let window, self.requestedWindow === window,
                      self.activationDeadline == nil else { return }
                self.show(window)
            }
        }
    }

    func cancel(_ window: NSWindow) {
        guard requestedWindow === window else { return }
        requestedWindow = nil
        activationDeadline = nil
    }

    private func show(_ window: NSWindow) {
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(window.frame) }) {
            window.center()
        }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        guard !NSApp.isActive else {
            cancel(window)
            return
        }

        // Set the target before requesting activation. Never raise all detached notes.
        window.orderFrontRegardless()
        activationDeadline = .now + .seconds(1)
        activate()
    }

    func applicationDidBecomeActive() {
        guard let window = requestedWindow, let deadline = activationDeadline else { return }
        cancel(window)
        // An unrelated activation much later must not steal focus from an editor.
        guard .now <= deadline, window.isVisible, !window.isMiniaturized,
              !window.isKeyWindow else { return }
        window.makeKeyAndOrderFront(nil)
    }
}
