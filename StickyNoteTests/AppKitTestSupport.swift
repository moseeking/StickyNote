import AppKit
import Testing
@testable import StickyNote

/// Each mounted window gets its own settings, including parallel parameterized runs.
@MainActor
func makeTestSettings() throws -> (AppSettings, () -> Void) {
    let suite = "StickyNoteTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    return (AppSettings(defaults: defaults), { defaults.removePersistentDomain(forName: suite) })
}

@MainActor
func editorTestWindow(width: CGFloat, height: CGFloat, hosting host: NSView? = nil) -> NSWindow {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                          styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.alphaValue = 0
    window.ignoresMouseEvents = true
    if let host {
        window.contentView = host
        window.orderFront(nil)
    }
    return window
}

@MainActor
func firstTestView<T: NSView>(_ type: T.Type, in root: NSView?) -> T? {
    guard let root else { return nil }
    if let match = root as? T { return match }
    for child in root.subviews {
        if let match = firstTestView(type, in: child) { return match }
    }
    return nil
}

@MainActor
func mountedEditor(in root: NSView?) -> RichNoteNSTextView? {
    firstTestView(RichNoteNSTextView.self, in: root)
}
