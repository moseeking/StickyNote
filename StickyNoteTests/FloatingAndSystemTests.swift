import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import StickyNote

@MainActor
private final class MenuRecorder: NSObject, AppMenuTarget {
    var onOpenSettings: (() -> Void)?
    var actions: [ShortcutCommand] = []

    func openSettingsWindow() { onOpenSettings?() }
    func newNoteFromMenu() { actions.append(.newNote) }
    func refreshFromMenu() { actions.append(.refresh) }
    func openFocusedNoteInAppleNotes() { actions.append(.openInNotes) }
}

@Suite("Floating Notes & System Integration")
struct FloatingAndSystemTests {
    @Test("Resizing detached paper follows a visible caret and leaves a reader alone")
    @MainActor
    func resizeCaret() throws {
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        let frame = CGRect(x: 0, y: 0, width: 560, height: 300)
        let window = FloatingNotePanel(noteID: NoteID("mock://resize-caret"), contentRect: frame)
        defer { window.close() }
        let scroll = NSScrollView(frame: frame)
        let paper = FloatingPaperBackingView(frame: frame, hostingView: scroll)
        window.contentView = paper
        let editor = RichNoteNSTextView(editorFrame: frame)
        let coordinator = RichNoteTextViewCoordinator()
        defer { withExtendedLifetime(coordinator) {} }
        coordinator.lastAppliedNoteID = window.noteID
        editor.delegate = coordinator
        editor.isVerticallyResizable = true
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        scroll.documentView = editor
        window.orderFront(nil)
        try #require(window.makeFirstResponder(editor))
        let text = String(repeating: "abcdef 汉字 ", count: 1_200)
        editor.string = text
        let caret = NSRange(location: text.utf16.count, length: 0)
        editor.setSelectedRange(caret)
        editor.scrollRangeToVisible(caret)
        window.display()
        func resize(to width: CGFloat) throws {
            let rect = FloatingWindowGeometry.paperRect(in: paper.bounds)
            let start = window.convertPoint(toScreen: CGPoint(x: rect.maxX - 2, y: rect.midY))
            let delta = width - window.frame.width
            func mouse(_ type: CGEventType, _ dx: CGFloat) throws -> NSEvent {
                let event = try #require(CGEvent(mouseEventSource: nil, mouseType: type,
                    mouseCursorPosition: CGPoint(x: start.x + dx, y: top - start.y), mouseButton: .left))
                return try #require(NSEvent(cgEvent: event))
            }
            paper.mouseDown(with: try mouse(.leftMouseDown, 0))
            paper.mouseDragged(with: try mouse(.leftMouseDragged, delta / 2))
            paper.mouseUp(with: try mouse(.leftMouseUp, delta))
            window.display()
            #expect(window.frame.width == width)
            #expect(editor.selectedRange() == caret)
        }
        try resize(to: 305)
        #expect(editor.visibleRect.maxY >= editor.bounds.maxY - 2)
        editor.scroll(.zero)
        try resize(to: 485)
        #expect(editor.visibleRect.minY == 0)
        #expect(editor.string == text)
    }

    @Test("Preferences keep their minimum after SwiftUI has measured the active page", .deckDisplay)
    @MainActor
    func preferencesMinimumSize() async throws {
        _ = NSApplication.shared
        let suite = "StickyNoteTests.preferences.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = WorkspaceStore(backend: MockNoteBackend(), metadataStore: InMemoryMetadataStore())
        let root = SettingsWindowView(
            launchAtLoginService: LaunchAtLoginService(), hotKeyManager: GlobalHotKeyManager(),
            onUpdateShortcut: { _, _ in false }, onToggleGlobalHotKeys: {}, onOpenAutomationSettings: {}
        )
        .environment(store)
        .environment(ThemeManager())
        .environment(AppSettings(defaults: defaults))
        let window = SettingsWindowView.makeWindow(hosting: root)
        defer { window.close() }
        window.orderFrontRegardless()
        window.contentView?.layoutSubtreeIfNeeded()
        // Connecting changes the pickers after the first layout and can replace NSWindow.minSize.
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        await Task.yield()
        window.contentView?.layoutSubtreeIfNeeded()
        window.setContentSize(CGSize(width: 280, height: 150))
        // A programmatic resize is clamped on the next AppKit layout pass.
        for _ in 0..<40 {
            if window.frame.size == SettingsWindowView.minimumSize { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(window.minSize == SettingsWindowView.minimumSize)
        #expect(window.frame.size == SettingsWindowView.minimumSize)
        #expect(window.contentView?.frame.size == SettingsWindowView.minimumSize)
    }

    @Test("Only the card stack accepts a returning window, even with a wide hover canvas")
    func paperDropExcludesDeckControls() {
        let screen = CGRect(x: -1720, y: 70, width: 1720, height: 1080)
        for edge in [DeckEdge.left, .right, .bottom] {
            for scale in [0.7, 1.0, 1.8] {
                for count in [3, 11] {
                    let frame = DeckGeometry.panelFrame(for: .fanned, edge: edge, restStyle: .alwaysOpen,
                        scale: scale, noteCount: count, isShowingAllTabs: false, isPreviewExpanded: true,
                        visibleFrame: screen)
                    let zone = DeckGeometry.paperDropZone(frame: frame, edge: edge, scale: scale,
                        canCreate: true, hasOverflow: count > AppSettings.defaultDeckTabLimit)
                    func pointer(_ along: CGFloat, depth: CGFloat = 8) -> CGPoint {
                        switch edge {
                        case .bottom: CGPoint(x: frame.minX + along, y: frame.minY + depth)
                        case .left: CGPoint(x: frame.minX + depth, y: frame.maxY - along)
                        case .right: CGPoint(x: frame.maxX - depth, y: frame.maxY - along)
                        }
                    }
                    let length = edge == .bottom ? frame.width : frame.height
                    let first = DeckGeometry.gripHeight(scale: scale) + 26 * scale
                    #expect(zone.contains(pointer(first)))
                    #expect(!zone.contains(pointer(first, depth: 100)))
                    #expect(!zone.contains(pointer(10)))
                    #expect(!zone.contains(pointer(length - 46 * scale)))
                    if count == 11 {
                        let pad = DeckGeometry.padSize(scale: scale).height
                        let overflow = length - pad - DeckGeometry.Controls(scale: scale, bottom: edge == .bottom).menuLength
                        #expect(zone.contains(pointer(overflow - DeckGeometry.overflowLength(scale: scale) / 2)))
                    }
                }
            }
        }
    }

    @Test("Folds and crumples finish above the opening before a downward drop on every edge")
    func packBeforeFall() {
        let screen = CGRect(x: -1440, y: 80, width: 1440, height: 850)
        for page in [CGRect(x: -400, y: 300, width: 394, height: 434),
                     CGRect(x: -1440, y: 85, width: 39, height: 62),
                     CGRect(x: -38, y: 790, width: 38, height: 134),
                     CGRect(x: -530, y: 80, width: 110, height: 36)] {
            for kind in [NoteRemoval.archive, .delete] {
                let route = PaperRemovalPath(kind: kind, page: page, screen: screen)
                let first = route.pose(at: 0), packed = route.pose(at: PaperRemovalPath.packed)
                let ready = route.pose(at: PaperRemovalPath.release)
                let falling = route.pose(at: 0.7), last = route.pose(at: 1)
                #expect(first.size == page.size && first.tilt == 0)
                #expect(screen.contains(route.container))
                #expect(ready.center == packed.center && ready.size == packed.size)
                #expect(ready.center.y - route.packet.height / 2 > route.container.maxY)
                #expect(ready.center.y > falling.center.y && falling.center.y > last.center.y)
                #expect(ready.size == last.size && abs(last.center.y - route.landing.y) < 0.001)
                #expect(abs(last.center.x - route.landing.x) < 0.001)
                #expect(route.packet.width < route.container.width * 0.6)
                #expect(last.center.y + route.packet.height / 2 < route.container.minY + route.container.width * 0.46)
            }
        }
    }

    @Test("Paper flights start and land at the supplied screen coordinates without moving the saved frame")
    func paperFlightEndpoints() {
        let page = CGRect(x: -768, y: 380, width: 344, height: 384)
        for slot in [CGRect(x: -1440, y: 205, width: 39, height: 62),
                     CGRect(x: -39, y: 820, width: 39, height: 62),
                     CGRect(x: -400, y: 76, width: 110, height: 39)] {
            for route in [PaperRoute(kind: .putAway, start: page, end: slot),
                          PaperRoute(kind: .detach, start: slot, end: page)] {
                let first = route.pose(at: 0)
                let last = route.pose(at: 1)
                #expect(first.center == CGPoint(x: route.start.midX, y: route.start.midY))
                #expect(last.center == CGPoint(x: route.end.midX, y: route.end.midY))
                #expect(first.size == route.start.size && last.size == route.end.size)
                #expect(first.tilt == 0 && last.tilt == 0)
                let mid = route.pose(at: 0.5)
                #expect(mid.size.width > slot.width && mid.size.width < page.width)
                #expect(mid.size.height > slot.height && mid.size.height < page.height)
            }
        }
    }

    @Test("The native tab image and the screen-space drop keep the same grab point")
    @MainActor
    func dragPreviewAnchor() {
        let height: CGFloat = 640
        let local = DeckTabDragImageRenderer.frame(at: CGPoint(x: 170, y: 186), flipped: true)
        let screen = DeckTabDragImageRenderer.frame(at: CGPoint(x: 170, y: height - 186))
        #expect(abs(height - local.maxY - screen.minY) < 0.01)
        #expect(local.minX == screen.minX && local.size == screen.size)
    }

    @Test("Only pinned notes stay above ordinary windows, including when full-screen support is enabled")
    @MainActor
    func detachedWindowOrdering() {
        let window = FloatingNotePanel(
            noteID: NoteID("mock://detached"),
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 400)
        )
        defer { window.close() }

        #expect(!window.styleMask.contains(.nonactivatingPanel))
        #expect(window.canBecomeKey && window.canBecomeMain)
        #expect(!window.ignoresMouseEvents && !window.hidesOnDeactivate)
        #expect(window.level == .normal)
        for fullScreen in [false, true] {
            for pinned in [false, true, false] {
                window.applyPinState(isPinned: pinned, showOverFullScreen: fullScreen)
                if pinned {
                    #expect(window.level.rawValue >= NSWindow.Level.floating.rawValue)
                } else {
                    #expect(window.level == .normal)
                    #expect(window.collectionBehavior.contains([.managed, .participatesInCycle]))
                }
                #expect(window.collectionBehavior.contains(.fullScreenAuxiliary) == fullScreen)
                #expect(window.collectionBehavior.contains(.canJoinAllSpaces) == pinned)
                #expect(window.collectionBehavior.contains(.moveToActiveSpace) != pinned)
            }
        }
    }

    @Test("The floating window paints a mouse target under the header and blank paper, excluding the shadow")
    @MainActor
    func floatingPaperBacking() throws {
        let size = FloatingWindowGeometry.defaultSize
        let backing = FloatingPaperBackingView(frame: NSRect(origin: .zero, size: size), hostingView: NSView())
        let image = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let context = try #require(NSGraphicsContext(bitmapImageRep: image))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        context.cgContext.clear(backing.bounds)
        backing.draw(backing.bounds)
        func alpha(_ x: Int, _ y: Int) -> CGFloat {
            image.colorAt(x: x, y: y)?.alphaComponent ?? -1
        }
        for x in [64, 172, 252] {
            #expect(alpha(x, 28) > 0)
            #expect(alpha(x, 190) > 0)
            #expect(alpha(x, 5) == 0)
        }
        #expect(alpha(5, 190) == 0)
        #expect(alpha(15, 11) == 0)
    }

    @Test("Changing paper updates the detached writing area in both appearances")
    @MainActor
    func floatingPaperColor() {
        let frame = CGRect(origin: .zero, size: FloatingWindowGeometry.defaultSize)
        let window = FloatingNotePanel(noteID: NoteID("mock://paper"), contentRect: frame)
        defer { window.close() }
        let editor = RichNoteNSTextView(frame: frame)
        let scroll = NSScrollView(frame: frame)
        scroll.drawsBackground = false
        scroll.documentView = editor
        window.contentView = scroll

        let theme = ThemeManager()
        for scheme: ColorScheme in [.light, .dark] {
            for color in NoteColor.allCases {
                let paper = theme.deckPaper(for: color, scheme: scheme, expanded: true)
                editor.typography = NoteTypography(tokens: paper, baseFontSize: AppSettings.defaultEditorFontSize)
                #expect(scroll.drawsBackground)
                #expect(scroll.backgroundColor == paper.surfaceFill.nsColor)
            }
        }
    }

    @Test("The detached editor accepts first mouse and edits after repeated responder changes")
    @MainActor
    func floatingEditorClickTarget() throws {
        let frame = NSRect(x: 40, y: 60, width: 400, height: 400)
        let window = FloatingNotePanel(noteID: NoteID("mock://edit"), contentRect: frame)
        defer { window.close() }
        let editor = RichNoteNSTextView(frame: NSRect(origin: .zero, size: frame.size))
        window.contentView = editor
        let click = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: NSPoint(x: 50, y: 100), modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil,
            eventNumber: 1, clickCount: 1, pressure: 1
        ))
        for count in 1...3 {
            #expect(window.makeFirstResponder(nil))
            #expect(window.firstResponder !== editor)
            #expect(window.contentView?.hitTest(click.locationInWindow) === editor)
            #expect(editor.acceptsFirstMouse(for: click))
            #expect(window.makeFirstResponder(editor))
            #expect(window.firstResponder === editor)
            let input = try #require(window.firstResponder as? NSTextInputClient)
            input.insertText("测", replacementRange: input.selectedRange())
            #expect(editor.string == String(repeating: "测", count: count))
            #expect(window.level == .normal)
        }
    }

    @Test("Both editors accept direct and menu shortcuts and exchange plain text through AppKit")
    @MainActor
    func editorClipboardShortcuts() throws {
        let frame = NSRect(x: 0, y: 0, width: 400, height: 400)
        let deck = DeckPanel(contentRect: frame)
        deck.allowsKeyFocus = true
        let floating = FloatingNotePanel(noteID: NoteID("mock://clipboard"), contentRect: frame)
        let board = NSPasteboard.withUniqueName()
        defer {
            board.releaseGlobally()
            floating.close()
            deck.close()
        }
        let plainText = NSTextView(frame: frame)
        plainText.isRichText = false
        for window: NSWindow in [deck, floating] {
            let editor = RichNoteNSTextView(frame: frame)
            editor.isRichText = true
            editor.allowsUndo = true
            window.contentView = editor
            #expect(window.makeFirstResponder(editor))
            editor.string = "便签 📝"
            let fullRange = NSRange(location: 0, length: editor.string.utf16.count)
            let selectAll = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.command, .capsLock],
                timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: "A", charactersIgnoringModifiers: "A", isARepeat: false, keyCode: UInt16(kVK_ANSI_A)
            ))
            editor.setSelectedRange(NSRange(location: 0, length: 0))
            #expect(window.performKeyEquivalent(with: selectAll))
            #expect(editor.selectedRange() == fullRange)
            editor.setSelectedRange(NSRange(location: 0, length: 0))
            editor.keyDown(with: selectAll)
            #expect(editor.selectedRange() == fullRange)

            // pasteAsPlainText intersects AppKit's plain types with the editor's
            // list before reading. Exercise that common type on a private board.
            let type = try #require(plainText.readablePasteboardTypes.first {
                editor.readablePasteboardTypes.contains($0)
            })
            #expect(!editor.readablePasteboardTypes.contains(.html))
            #expect(!editor.readablePasteboardTypes.contains(.rtf))
            board.clearContents()
            #expect(editor.writeSelection(to: board, types: [type]))
            #expect(board.string(forType: .string) == "便签 📝")
            editor.string = "旧内容"
            editor.selectAll(nil)
            #expect(editor.readSelection(from: board, type: type))
            #expect(editor.string == "便签 📝")
            editor.undoManager?.undo()
            #expect(editor.string == "旧内容")
        }
    }

    @Test("Detached title drags start beyond the pin on every edge")
    @MainActor
    func floatingTitlePinHitRegion() throws {
        let (settings, clearSettings) = try makeTestSettings()
        defer { clearSettings() }
        let store = WorkspaceStore(backend: MockNoteBackend(), metadataStore: InMemoryMetadataStore())
        let id = NoteID("mock://note/1")
        let frame = CGRect(origin: .zero, size: FloatingWindowGeometry.minimumSize)
        let paper = FloatingWindowGeometry.paperRect(in: frame)
        let half = DeckPaperFormat.editor.stripThickness(FloatingWindowGeometry.paperScale) / 2
        for edge in DeckEdge.allCases {
            settings.deckEdge = edge
            let window = FloatingNotePanel(noteID: id, contentRect: frame)
            defer { window.close() }
            let root = FloatingNoteRootView(noteID: id, startsLanded: true, onClose: {}, onNoteRemoved: { _ in })
                .environment(store).environment(settings).environment(ThemeManager())
            let view = FloatingPaperBackingView(frame: frame, hostingView: FloatingNoteHostingView(rootView: root))
            window.contentView = view
            view.layoutSubtreeIfNeeded()

            let x = edge == .left ? paper.maxX - half : paper.minX + half
            let pin = CGPoint(x: x, y: paper.maxY - half)
            let title = edge == .bottom ? CGPoint(x: x + 42, y: pin.y) : CGPoint(x: x, y: pin.y - 42)
            let pinTarget = try #require(view.hitTest(pin))
            #expect(!(pinTarget is HeaderDragNSView) && pinTarget !== view)
            #expect(view.hitTest(title) is HeaderDragNSView)
        }
    }

    @Test("Dragging a detached header uses the original grab point even with queued events")
    @MainActor
    func floatingHeaderDrag() throws {
        let screen = try #require(NSScreen.main).visibleFrame
        let frame = NSRect(x: floor(screen.midX) - 160, y: floor(screen.midY) - 140, width: 320, height: 280)
        let window = FloatingNotePanel(noteID: NoteID("mock://drag"), contentRect: frame)
        defer { window.close() }
        let header = HeaderDragNSView(frame: NSRect(x: 40, y: 230, width: 190, height: 38))
        window.contentView?.addSubview(header)
        #expect(!window.isMovableByWindowBackground && !header.mouseDownCanMoveWindow)
        // Capture screen coordinates, as WindowServer does. NSEvent.mouseEvent
        // would compute them lazily from the window's changing current origin.
        let top = try #require(NSScreen.screens.first).frame.maxY
        func mouse(_ type: CGEventType, _ dx: CGFloat, _ dy: CGFloat) throws -> NSEvent {
            let event = try #require(CGEvent(
                mouseEventSource: nil, mouseType: type,
                mouseCursorPosition: CGPoint(x: frame.minX + 120 + dx, y: top - frame.minY - 245 - dy),
                mouseButton: .left
            ))
            return try #require(NSEvent(cgEvent: event))
        }
        let down = try mouse(.leftMouseDown, 0, 0)
        let tiny = try mouse(.leftMouseDragged, 1, 0)
        let first = try mouse(.leftMouseDragged, 24, -15)
        let second = try mouse(.leftMouseDragged, 48, -30)
        let end = try mouse(.leftMouseUp, 52, -32)
        header.mouseDown(with: down)
        header.mouseDragged(with: tiny)
        #expect(window.frame == frame)
        header.mouseDragged(with: first)
        #expect(window.frame == frame.offsetBy(dx: 24, dy: -15))
        header.mouseDragged(with: second)
        #expect(window.frame == frame.offsetBy(dx: 48, dy: -30))
        header.mouseUp(with: end)
        header.mouseDragged(with: first)
        #expect(window.frame == frame.offsetBy(dx: 52, dy: -32))
    }

    // MARK: - FloatingWindowGeometry

    @Test("Paper resizes at all eight handles without drift from queued events")
    @MainActor
    func paperResize() throws {
        let screen = try #require(NSScreen.main).visibleFrame
        let top = try #require(NSScreen.screens.first).frame.maxY
        let start = CGRect(x: floor(screen.midX) - 170, y: floor(screen.midY) - 150, width: 340, height: 300)
        let window = FloatingNotePanel(noteID: NoteID("mock://resize"), contentRect: start)
        defer { window.close() }
        let view = FloatingPaperBackingView(frame: CGRect(origin: .zero, size: start.size), hostingView: NSView())
        window.contentView = view
        var saves = 0
        view.onResizeEnded = { saves += 1 }
        #expect(window.minSize == CGSize(width: 260, height: 220))
        #expect(window.maxSize.width > 1200 && window.maxSize.height > 1000)
        let paper = FloatingWindowGeometry.paperRect(in: view.bounds)
        for x in [-1, 0, 1] {
            for y in [-1, 0, 1] where x != 0 || y != 0 {
                window.setFrame(start, display: false)
                let dx = CGFloat(x), dy = CGFloat(y)
                let p = CGPoint(x: paper.midX + dx * (paper.width / 2 - 2),
                                y: paper.midY + dy * (paper.height / 2 - 2))
                #expect(view.hitTest(p) === view)
                func mouse(_ type: CGEventType, _ offset: CGFloat) throws -> NSEvent {
                    let position = CGPoint(x: start.minX + p.x + dx * offset, y: top - start.minY - p.y - dy * offset)
                    let event = try #require(CGEvent(mouseEventSource: nil, mouseType: type,
                                                     mouseCursorPosition: position, mouseButton: .left))
                    return try #require(NSEvent(cgEvent: event))
                }
                let down = try mouse(.leftMouseDown, 0)
                let shrink = try mouse(.leftMouseDragged, -130)
                let grow = try mouse(.leftMouseDragged, 35)
                let up = try mouse(.leftMouseUp, 41)
                view.mouseDown(with: down)
                view.mouseDragged(with: shrink)
                #expect(window.frame == CGRect(x: start.minX + (x < 0 ? 80 : 0), y: start.minY + (y < 0 ? 80 : 0),
                                               width: x == 0 ? 340 : 260, height: y == 0 ? 300 : 220))
                view.mouseDragged(with: grow)
                view.mouseUp(with: up)
                #expect(window.frame == CGRect(x: start.minX - (x < 0 ? 41 : 0), y: start.minY - (y < 0 ? 41 : 0),
                                               width: x == 0 ? 340 : 381, height: y == 0 ? 300 : 341))
            }
        }
        #expect(saves == 8)
    }

    @Test("A screen change keeps reachable windows still and recovers offscreen headers")
    func screenChangeRecovery() {
        let primary = CGRect(x: 0, y: 76, width: 1440, height: 800)
        let second = CGRect(x: -1744, y: -273, width: 1744, height: 1250)
        let screens = [primary, second]
        let saved = CGRect(x: -2010, y: 200, width: 344, height: 384)
        #expect(FloatingWindowGeometry.preferredScreen(for: saved, in: screens) == second)
        for (frame, destination) in [
            (CGRect(x: -1800, y: 760, width: 344, height: 384), second),
            (CGRect(x: 100, y: 840, width: 344, height: 384), primary),
            (CGRect(x: -2080, y: 140, width: 344, height: 384), primary),
            (saved, second)
        ] {
            #expect(screens.contains { $0.intersects(frame) })
            let recovered = FloatingWindowGeometry.frameAfterScreenChange(frame, in: screens)
            #expect(destination.contains(recovered))
            #expect(recovered.size == frame.size)
            #expect(FloatingWindowGeometry.frameAfterScreenChange(recovered, in: screens) == recovered)
        }
        let spanning = CGRect(x: -180, y: 180, width: 344, height: 384)
        #expect(FloatingWindowGeometry.frameAfterScreenChange(spanning, in: screens) == spanning)
        #expect(FloatingWindowGeometry.frameAfterScreenChange(saved, in: []) == saved)
        let disconnected = FloatingWindowGeometry.frameAfterScreenChange(saved, in: [primary])
        #expect(primary.contains(disconnected))
        for x in [primary.minX - 270, primary.maxX - 75] {
            let frame = CGRect(x: x, y: 170, width: 344, height: 384)
            let settled = FloatingWindowGeometry.settleDroppedFrame(frame, within: primary)
            let visible = FloatingWindowGeometry.paperRect(in: settled).intersection(primary)
            #expect(visible.width >= 120)
            #expect(FloatingWindowGeometry.frameAfterScreenChange(settled, in: [primary]) == settled)
        }
    }

    @Test("Fractional paperclip widths stay flush with the screen edge")
    func rightEdgeRounding() {
        for x in [-1440, 0, 1920] {
            let screen = CGRect(x: x, y: -222, width: 1440, height: 888)
            let clip = DeckGeometry.panelFrame(for: .rest, edge: .right, restStyle: .pill, scale: 1.5,
                noteCount: 5, isShowingAllTabs: false, visibleFrame: screen)
            #expect(clip.width == 41)
            #expect(clip.maxX == screen.maxX)
        }
    }

    @Test("FloatingWindowGeometry restores and clamps saved frames inside visible screen bounds")
    func floatingFrameClamping() {
        let large = CGRect(x: -1600, y: 80, width: 1280, height: 1080)
        let restored = FloatingWindowGeometry.resolveInitialFrame(
            savedFrame: FloatingWindowGeometry.toNoteRect(large), anchorPoint: nil,
            visibleFrame: CGRect(x: -1920, y: 0, width: 1920, height: 1200)
        )
        #expect(restored == large)
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)

        let offScreenSaved = NoteRect(x: 2000, y: -300, width: 120, height: 1500)
        let clamped = FloatingWindowGeometry.resolveInitialFrame(
            savedFrame: offScreenSaved,
            anchorPoint: nil,
            visibleFrame: screen
        )

        #expect(clamped.width == FloatingWindowGeometry.minimumSize.width)
        #expect(clamped.height <= screen.height - FloatingWindowGeometry.screenMargin * 2)
        #expect(clamped.minX >= screen.minX + FloatingWindowGeometry.screenMargin)
        #expect(clamped.maxX <= screen.maxX - FloatingWindowGeometry.screenMargin)
        #expect(clamped.minY >= screen.minY + FloatingWindowGeometry.screenMargin)
        #expect(clamped.maxY <= screen.maxY - FloatingWindowGeometry.screenMargin)
    }

    @Test("FloatingWindowGeometry cascades new windows away from overlapping origins")
    func floatingWindowCascade() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let first = FloatingWindowGeometry.resolveInitialFrame(
            savedFrame: nil,
            anchorPoint: nil,
            visibleFrame: screen,
            existingFrames: []
        )
        let second = FloatingWindowGeometry.resolveInitialFrame(
            savedFrame: nil,
            anchorPoint: nil,
            visibleFrame: screen,
            existingFrames: [first]
        )

        #expect(second.origin.x != first.origin.x || second.origin.y != first.origin.y)
        let converted = FloatingWindowGeometry.toCGRect(FloatingWindowGeometry.toNoteRect(first))
        #expect(converted == first)
    }

    @Test("FloatingWindowGeometry live header tear-off aligns pixel-for-pixel under cursor and settles safely")
    func floatingLiveHeaderDetachPlacementAndSettling() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let sourceDeckFrame = CGRect(x: 1040, y: 240, width: 400, height: 420)
        // Right edge: 16pt leading shadow + 34pt gutter -> editor paper starts at x = 1090; header top at y = 650.
        let grabPoint = CGPoint(x: 1220, y: 632)
        let currentPoint = CGPoint(x: 1210, y: 628)

        let placement = FloatingWindowGeometry.resolveLiveDetachPlacement(
            savedFrame: nil,
            grabScreenPoint: grabPoint,
            currentScreenPoint: currentPoint,
            headerTopY: 650,
            sourceWindowFrame: sourceDeckFrame,
            deckEdge: .right,
            deckScale: 1.0,
            visibleFrame: screen
        )

        // Header top of floating sheet (`maxY - 10`) tracks the exact cursor vertical delta (-4pt from 650 -> 646).
        #expect(placement.frame.maxY - 10 == 646)
        // Editor paper left edge (`minX + 14 + 34`) tracks the exact cursor horizontal delta (-10pt from 1090 -> 1080).
        #expect(placement.frame.minX + 14 + FloatingWindowGeometry.gutterWidth == 1080)
        // Recomputing origin from `currentPoint - grabOffset` matches `placement.frame.origin` exactly.
        #expect(currentPoint.x - placement.grabOffset.x == placement.frame.origin.x)
        #expect(currentPoint.y - placement.grabOffset.y == placement.frame.origin.y)

        // The left deck keeps its coloured strip on the right, clear of the grab offset.
        let mirrored = FloatingWindowGeometry.resolveLiveDetachPlacement(
            savedFrame: nil, grabScreenPoint: grabPoint, currentScreenPoint: currentPoint,
            headerTopY: 650, sourceWindowFrame: sourceDeckFrame, deckEdge: .left,
            deckScale: 1, visibleFrame: screen
        )
        #expect(mirrored.frame.minX + FloatingWindowGeometry.horizontalPadding == 1036)

        let bottom = FloatingWindowGeometry.resolveLiveDetachPlacement(
            savedFrame: nil, grabScreenPoint: grabPoint, currentScreenPoint: currentPoint,
            headerTopY: 650, sourceWindowFrame: sourceDeckFrame, deckEdge: .bottom,
            deckScale: 1.8, visibleFrame: screen
        )
        #expect(bottom.frame.minX + FloatingWindowGeometry.horizontalPadding == 1041)
        #expect(bottom.frame.maxY - FloatingWindowGeometry.topPadding - FloatingWindowGeometry.gutterWidth == 646)

        // Settling a normal on-screen drop keeps exact user position with zero jump.
        let normalDrop = CGRect(x: 420, y: 260, width: 344, height: 384)
        #expect(FloatingWindowGeometry.settleDroppedFrame(normalDrop, within: screen) == normalDrop)

        // Settling a drop tucked behind the top menu bar nudges only Y so the adhesive strip stays reachable.
        let menuBarOverlap = CGRect(x: 420, y: 600, width: 344, height: 384)
        let settled = FloatingWindowGeometry.settleDroppedFrame(menuBarOverlap, within: screen)
        #expect(settled.origin.x == 420)
        #expect(settled.maxY - 10 <= screen.maxY)
    }

    // MARK: - HotKeyShortcut & GlobalHotKeyManager

    @Test("HotKeyShortcut formats display glyphs, validates modifiers, and round-trips via Codable")
    func hotKeyShortcutFormattingAndValidation() throws {
        #expect(HotKeyShortcut.defaultNewNote.displayString == "⌥⌘N")
        #expect(ShortcutCommand.toggleDeck.defaultShortcut == nil)
        #expect(HotKeyShortcut.defaultNewNote.isValidGlobalShortcut == true)

        let plainKey = HotKeyShortcut(keyCode: UInt32(kVK_ANSI_A), carbonModifiers: 0)
        let shiftOnly = HotKeyShortcut(keyCode: UInt32(kVK_ANSI_A), carbonModifiers: UInt32(shiftKey))
        #expect(plainKey.isValidGlobalShortcut == false)
        #expect(shiftOnly.isValidGlobalShortcut == false)

        let flags: NSEvent.ModifierFlags = [.control, .shift, .command]
        let carbon = HotKeyShortcut.carbonModifiers(from: flags)
        let combo = HotKeyShortcut(keyCode: UInt32(kVK_Space), carbonModifiers: carbon)
        #expect(combo.displayString == "⌃⇧⌘Space")

        let data = try JSONEncoder().encode(combo)
        let decoded = try JSONDecoder().decode(HotKeyShortcut.self, from: data)
        #expect(decoded == combo)
    }

    @Test("GlobalHotKeyManager rejects invalid shortcuts and cleanly unregisters valid registrations")
    @MainActor
    func globalHotKeyManagerLifecycle() {
        let manager = GlobalHotKeyManager()
        let invalid = HotKeyShortcut(keyCode: UInt32(kVK_ANSI_N), carbonModifiers: 0)
        #expect(manager.register(shortcut: invalid, for: .newNote, handler: {}) == false)
        #expect(manager.registeredShortcut(for: .newNote) == nil)

        // Register a unique modifier combo unlikely to conflict on CI/developer Macs and unregister immediately.
        let testShortcut = HotKeyShortcut(
            keyCode: UInt32(kVK_ANSI_9),
            carbonModifiers: UInt32(controlKey | optionKey | shiftKey | cmdKey)
        )
        let registered = manager.register(shortcut: testShortcut, for: .toggleDeck, handler: {})
        if registered {
            #expect(manager.registeredShortcut(for: .toggleDeck) == testShortcut)
            #expect(manager.register(shortcut: nil, for: .toggleDeck, handler: {}))
            #expect(manager.registeredShortcut(for: .toggleDeck) == nil)
            #expect(manager.register(shortcut: testShortcut, for: .newNote, handler: {}))
        }
        manager.unregisterAll()
        #expect(manager.registeredShortcut(for: .toggleDeck) == nil)
    }

    @MainActor
    private func keyEvent(_ shortcut: HotKeyShortcut, in window: NSWindow? = nil, repeating: Bool = false) throws -> NSEvent {
        let key = shortcut.modifierFlags.contains(.shift) ? shortcut.menuKey.uppercased() : shortcut.menuKey
        return try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: shortcut.modifierFlags,
            timestamp: 0, windowNumber: window?.windowNumber ?? 0, context: nil,
            characters: key, charactersIgnoringModifiers: key, isARepeat: repeating, keyCode: UInt16(shortcut.keyCode)
        ))
    }

    @Test("Pin follows the receiving note, ignores key repeat and accepts a live shortcut change")
    @MainActor
    func notePinShortcut() throws {
        _ = NSApplication.shared
        let (settings, clearSettings) = try makeTestSettings()
        defer { clearSettings() }
        let original = HotKeyShortcut(keyCode: UInt32(kVK_ANSI_P), carbonModifiers: UInt32(cmdKey))
        #expect(settings.shortcut(for: .togglePin) == nil)
        #expect(ShortcutCommand.togglePin.globalAction == nil)
        let frame = NSRect(x: 0, y: 0, width: 400, height: 400)
        let deck = DeckPanel(contentRect: frame)
        let floating = FloatingNotePanel(noteID: NoteID("mock://other"), contentRect: frame)
        defer { deck.close(); floating.close() }
        deck.shortcutSettings = settings
        floating.shortcutSettings = settings
        var deckCount = 0, floatingCount = 0
        deck.onTogglePin = { deckCount += 1 }
        floating.onTogglePin = { floatingCount += 1 }
        let pin = try keyEvent(original, in: deck)
        deck.allowsKeyFocus = true
        #expect(!deck.performKeyEquivalent(with: pin))
        #expect(settings.setShortcut(original, for: .togglePin))
        deck.allowsKeyFocus = false
        #expect(!deck.performKeyEquivalent(with: pin))
        deck.allowsKeyFocus = true
        #expect(!floating.handlePinShortcut(pin))
        #expect(deck.performKeyEquivalent(with: pin))
        let held = try keyEvent(original, in: deck, repeating: true)
        #expect(deck.performKeyEquivalent(with: held))
        #expect(deckCount == 1 && floatingCount == 0)
        let custom = HotKeyShortcut(keyCode: UInt32(kVK_ANSI_K), carbonModifiers: UInt32(controlKey | optionKey))
        #expect(settings.setShortcut(custom, for: .togglePin))
        #expect(!deck.handlePinShortcut(pin))
        for window: NSWindow in [deck, floating] {
            let editor = RichNoteNSTextView(frame: frame)
            editor.shortcutSettings = settings
            editor.string = "保留选区"
            window.contentView = editor
            #expect(window.makeFirstResponder(editor))
            let selection = NSRange(location: 1, length: 2)
            editor.setSelectedRange(selection)
            let event = try keyEvent(custom, in: window)
            #expect(window.performKeyEquivalent(with: event))
            editor.keyDown(with: event)
            #expect(editor.string == "保留选区" && editor.selectedRange() == selection)
        }
        #expect(deckCount == 3 && floatingCount == 2)
        #expect(settings.setShortcut(nil, for: .togglePin))
        for window: NSWindow in [deck, floating] {
            for chord in [custom, original] {
                let event = try keyEvent(chord, in: window)
                #expect(!window.performKeyEquivalent(with: event))
            }
        }
        #expect(deckCount == 3 && floatingCount == 2)
    }

    @Test("Both open editors use reassigned shortcuts immediately, including direct keyDown delivery")
    @MainActor
    func customEditorShortcuts() throws {
        let (settings, clearSettings) = try makeTestSettings()
        defer { clearSettings() }
        let frame = NSRect(x: 0, y: 0, width: 400, height: 400)
        let deck = DeckPanel(contentRect: frame)
        deck.allowsKeyFocus = true
        deck.shortcutSettings = settings
        let floating = FloatingNotePanel(noteID: NoteID("mock://shortcuts"), contentRect: frame)
        floating.shortcutSettings = settings
        defer { deck.close(); floating.close() }

        for window: NSWindow in [deck, floating] {
            let editor = RichNoteNSTextView(frame: frame)
            editor.shortcutSettings = settings
            editor.isRichText = true
            window.contentView = editor
            #expect(window.makeFirstResponder(editor))
            let bold = HotKeyShortcut(keyCode: UInt32(kVK_ANSI_K), carbonModifiers: UInt32(controlKey | optionKey))
            let find = HotKeyShortcut(keyCode: UInt32(kVK_ANSI_G), carbonModifiers: UInt32(cmdKey | shiftKey))
            let larger = HotKeyShortcut(keyCode: UInt32(kVK_ANSI_U), carbonModifiers: UInt32(optionKey | cmdKey))
            #expect(settings.setShortcut(bold, for: .bold))
            #expect(settings.setShortcut(find, for: .find))
            #expect(settings.setShortcut(larger, for: .increaseFontSize))

            let underline = try keyEvent(#require(ShortcutCommand.underline.defaultShortcut), in: window)
            #expect(window.performKeyEquivalent(with: underline))
            #expect(FormattingCommands.inlineStyle(in: editor).underline == true)
            editor.keyDown(with: underline)
            #expect(FormattingCommands.inlineStyle(in: editor).underline == false)
            let previousBold = try keyEvent(#require(ShortcutCommand.bold.defaultShortcut), in: window)
            #expect(!editor.performKeyEquivalent(with: previousBold))
            #expect(!FormattingCommands.inlineTraits(in: editor).contains(.boldFontMask))
            editor.keyDown(with: try keyEvent(bold, in: window))
            #expect(FormattingCommands.inlineTraits(in: editor).contains(.boldFontMask))
            var sizeChange = 0.0
            editor.onAdjustFontSize = { sizeChange += $0 }
            let increase = try keyEvent(larger, in: window)
            #expect(window.performKeyEquivalent(with: increase))
            #expect(sizeChange == 1)
            var directFindCount = 0
            editor.onRequestFind = { directFindCount += 1 }
            let search = try keyEvent(find, in: window)
            #expect(window.performKeyEquivalent(with: search))
            #expect(directFindCount == 0) // The panel handled the find request before the text view.
            editor.keyDown(with: search)
            #expect(directFindCount == 1)

            #expect(settings.setShortcut(ShortcutCommand.bold.defaultShortcut, for: .italic))
            #expect(editor.performKeyEquivalent(with: previousBold))
            #expect(FormattingCommands.inlineTraits(in: editor).contains(.italicFontMask))
            #expect(FormattingCommands.inlineTraits(in: editor).contains(.boldFontMask))
            #expect(settings.setShortcut(ShortcutCommand.italic.defaultShortcut, for: .italic))
            #expect(settings.setShortcut(ShortcutCommand.bold.defaultShortcut, for: .bold))
            #expect(editor.performKeyEquivalent(with: previousBold))
            #expect(!FormattingCommands.inlineTraits(in: editor).contains(.boldFontMask))
            for command: ShortcutCommand in [.find, .bold, .italic, .underline, .strikethrough,
                                             .increaseFontSize, .decreaseFontSize] {
                let chord = settings.shortcut(for: command) ?? bold
                #expect(settings.setShortcut(chord, for: command))
                #expect(settings.setShortcut(nil, for: command))
                let event = try keyEvent(chord, in: window)
                #expect(!window.performKeyEquivalent(with: event))
                #expect(settings.setShortcut(command.defaultShortcut, for: command))
            }
            #expect(sizeChange == 1 && directFindCount == 1)
        }
    }

    // MARK: - AppMenuBuilder

    @Test("Preferences wait for menu dismissal, coalesce repeated requests and never reopen after closing")
    @MainActor
    func preferencesPresentation() throws {
        final class RecordingWindow: NSWindow {
            var orders: [RunLoop.Mode?] = []
            override var isVisible: Bool { !orders.isEmpty }
            override func makeKeyAndOrderFront(_ sender: Any?) {
                orders.append(RunLoop.current.currentMode)
            }
            override func orderFrontRegardless() {}
        }
        _ = NSApplication.shared
        let window = RecordingWindow(contentRect: NSRect(x: 100, y: 100, width: 760, height: 516),
                                     styleMask: [.titled, .closable], backing: .buffered, defer: false)
        var activations = 0
        let presenter = AuxiliaryWindowPresenter { activations += 1 }
        let target = MenuRecorder()
        target.onOpenSettings = { presenter.present(window) }
        let menu = AppMenuBuilder.buildMainMenu(target: target)
        let appMenu = try #require(menu.items.first?.submenu)
        let index = appMenu.indexOfItem(withTarget: target, andAction: #selector(AppMenuTarget.openSettingsWindow))
        try #require(index >= 0)
        appMenu.performActionForItem(at: index)
        #expect(window.orders.isEmpty)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        #expect(window.orders == [.default])

        // A late activation may restore focus once if the app was inactive.
        presenter.applicationDidBecomeActive()
        presenter.applicationDidBecomeActive()
        #expect(window.orders.count == 1 + activations)

        let previous = window.orders.count
        presenter.present(window)
        presenter.present(window)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        #expect(window.orders.count == previous + 1)
        presenter.cancel(window)
        presenter.applicationDidBecomeActive()
        presenter.present(window)
        presenter.cancel(window)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        #expect(window.orders.count == previous + 1)
    }

    @Test("The deck menu reflects keyboard settings and checks only the successfully loaded workspace")
    @MainActor
    func deckMenuSelectionAndKeys() async throws {
        _ = NSApplication.shared
        let (settings, clearSettings) = try makeTestSettings()
        defer { clearSettings() }
        var folders = MockNoteBackend.defaultSampleFolders()
        let next = NoteFolder(id: MockNoteBackend.sampleWorkFolderID, name: folders[0].name,
                              accountName: "本机", isDefault: false, noteCount: 1)
        folders[1] = next
        let backend = MockNoteBackend(folders: folders)
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let root = DeckWorkspaceMenuContent(onCreateNote: {}, onRefreshWorkspace: {}, onOpenSettings: {}, onQuit: {})
        let menu = NSHostingMenu(rootView: root.environment(store).environment(settings))

        let newNote = expectedCopy("新建便签", "New Note")
        let refresh = expectedCopy("刷新工作区", "Refresh Workspace")
        let open = expectedCopy("Apple 备忘录", "Apple Notes")
        let switchWorkspace = expectedCopy("切换工作区", "Switch Workspace")
        let preferences = expectedCopy("偏好设置…", "Settings…")
        let quit = expectedCopy("退出", "Quit")
        func workspaces() throws -> NSMenu {
            menu.update()
            let submenu = try #require(menu.item(withTitle: switchWorkspace)?.submenu)
            submenu.update()
            return submenu
        }
        let initial = try workspaces()
        #expect(menu.items.map(\.title) == [newNote, refresh, open, "", switchWorkspace,
                                            expectedCopy("显示方式", "Display Style"), "", preferences, quit])
        let modes = try #require(menu.item(withTitle: expectedCopy("显示方式", "Display Style"))?.submenu)
        modes.update()
        #expect(modes.items.map(\.title).filter { !$0.isEmpty } == [
            expectedCopy("叠放便签", "Stack Notes"), expectedCopy("保持展开", "Keep Expanded"),
            expectedCopy("自动隐藏", "Auto-Hide")
        ])
        #expect(initial.items.filter { $0.state == .on }.map(\.title) == [folders[0].displayName])
        #expect(menu.item(withTitle: newNote)?.keyEquivalent == "n")
        #expect(menu.item(withTitle: preferences)?.keyEquivalent == ",")
        #expect(menu.item(withTitle: quit)?.keyEquivalent == "q")

        for denied in [true, false] {
            await backend.setPermissionState(denied ? .denied : .authorized)
            let choices = try workspaces()
            let index = choices.indexOfItem(withTitle: next.displayName)
            try #require(index >= 0)
            choices.performActionForItem(at: index)
            let deadline = ContinuousClock.now + .seconds(1)
            while (denied ? store.permissionState != .denied : store.activeFolderID != next.id),
                  ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(8))
            }
            let selected = try workspaces().items.filter { $0.state == .on }
            #expect(selected.map(\.title) == [denied ? folders[0].displayName : next.displayName])
            #expect(denied ? store.permissionState == .denied : store.activeFolderID == next.id)
        }

        // SwiftUI refreshes an already constructed hosting menu on its next render pass.
        func updatedItem(_ title: String, key: String) async throws -> NSMenuItem {
            let deadline = ContinuousClock.now + .seconds(1)
            while menu.item(withTitle: title)?.keyEquivalent.lowercased() != key, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(8))
                menu.update()
            }
            return try #require(menu.item(withTitle: title))
        }

        let commands: [(ShortcutCommand, String, Int, Int)] = [
            (.newNote, newNote, kVK_ANSI_D, optionKey | controlKey),
            (.refresh, refresh, kVK_ANSI_Equal, controlKey | shiftKey),
            (.openInNotes, open, kVK_ANSI_O, cmdKey | shiftKey)
        ]
        for (command, title, key, flags) in commands {
            let shortcut = HotKeyShortcut(keyCode: UInt32(key), carbonModifiers: UInt32(flags))
            #expect(settings.setShortcut(shortcut, for: command))
            let key = AppMenuBuilder.menuEquivalent(for: shortcut).lowercased()
            let item = try await updatedItem(title, key: key)
            #expect(item.keyEquivalent.lowercased() == key)
            #expect(item.keyEquivalentModifierMask == shortcut.modifierFlags)
            #expect(settings.setShortcut(nil, for: command))
            let cleared = try await updatedItem(title, key: "")
            #expect(cleared.keyEquivalent.isEmpty && cleared.keyEquivalentModifierMask.isEmpty)
        }
    }

    @Test("File menu dispatches custom shortcuts including shifted Open in Notes, and releases cleared keys")
    @MainActor
    func customFileShortcuts() throws {
        _ = NSApplication.shared
        let (settings, clearSettings) = try makeTestSettings()
        defer { clearSettings() }
        let create = HotKeyShortcut(keyCode: UInt32(kVK_ANSI_D), carbonModifiers: UInt32(controlKey | optionKey))
        let refresh = HotKeyShortcut(keyCode: UInt32(kVK_ANSI_Y), carbonModifiers: UInt32(cmdKey | optionKey))
        let open = HotKeyShortcut(keyCode: UInt32(kVK_ANSI_O), carbonModifiers: UInt32(cmdKey | shiftKey))
        #expect(settings.setShortcut(create, for: .newNote))
        #expect(settings.setShortcut(refresh, for: .refresh))
        #expect(settings.setShortcut(open, for: .openInNotes))
        let target = MenuRecorder()
        let menu = AppMenuBuilder.buildMainMenu(target: target, settings: settings)
        let oldKey = try keyEvent(#require(ShortcutCommand.newNote.defaultShortcut))
        #expect(!menu.performKeyEquivalent(with: oldKey))
        let shortcuts = [create, refresh, open]
        for shortcut in shortcuts {
            let event = try keyEvent(shortcut)
            #expect(menu.performKeyEquivalent(with: event))
        }
        #expect(target.actions == [.newNote, .refresh, .openInNotes])
        let commands: [ShortcutCommand] = [.newNote, .refresh, .openInNotes]
        for command in commands { #expect(settings.setShortcut(nil, for: command)) }
        let cleared = AppMenuBuilder.buildMainMenu(target: target, settings: settings)
        let files = try #require(cleared.items[1].submenu)
        target.actions.removeAll()
        for (command, shortcut) in zip(commands, shortcuts) {
            let item = try #require(files.item(withTitle: command.title))
            #expect(item.keyEquivalent.isEmpty && item.keyEquivalentModifierMask.isEmpty)
            let event = try keyEvent(shortcut)
            #expect(!cleared.performKeyEquivalent(with: event))
            files.performActionForItem(at: files.index(of: item))
        }
        #expect(target.actions == commands)
    }

    @Test("AppMenuBuilder constructs standard Edit, File, and App shortcuts for LSUIElement mode")
    @MainActor
    func appMenuBuilderStructure() {
        let target = MenuRecorder()
        let menu = AppMenuBuilder.buildMainMenu(target: target)

        let submenus = menu.items.compactMap(\.submenu)
        #expect(submenus.count == 3)

        let allKeyEquivalents = Set(
            submenus.flatMap { $0.items.map(\.keyEquivalent) }.filter { !$0.isEmpty }
        )
        #expect(allKeyEquivalents.isDisjoint(with: ["r", "O"]))
        for requiredKey in [",", "q", "n", "w", "z", "Z", "x", "c", "v", "a"] {
            #expect(allKeyEquivalents.contains(requiredKey))
        }
    }
}
