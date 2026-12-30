import AppKit

/// Application entry point for StickyNote.
///
/// StickyNote runs as a menu-less accessory (`LSUIElement = true`) whose edge deck, floating windows,
/// global shortcuts, and preferences window are orchestrated entirely by `AppDelegate`.
///
/// A pure AppKit entry point is used deliberately: a SwiftUI `App` with a placeholder `Settings` scene
/// would replace `NSApp.mainMenu` after launch and hijack `⌘,` with an empty window.
@main
enum StickyNoteApp {
    @MainActor
    static func main() {
        if CommandLine.arguments.dropFirst().first == "--mcp" {
            exit(MCPTransport.runStdio())
        }
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        // `NSApplication.delegate` is weak; keep the delegate alive for the entire run loop.
        withExtendedLifetime(delegate) {
            application.run()
        }
    }
}
