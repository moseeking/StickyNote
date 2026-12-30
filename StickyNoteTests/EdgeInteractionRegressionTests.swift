import AppKit
import Testing
@testable import StickyNote

@MainActor
@Suite("Edge interactions")
struct EdgeInteractionRegressionTests {
    private func waitUntil(_ condition: () -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition() {
            guard ContinuousClock.now < deadline else { return false }
            try await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    @Test("Top handles stop at the usable screen edge and resize ends once even if mouseUp is lost")
    func resizeRelease() async throws {
        _ = NSApplication.shared
        let screen = try #require(NSScreen.main).visibleFrame
        let top = try #require(NSScreen.screens.first).frame.maxY
        let start = CGRect(x: floor(screen.midX) - 170, y: floor(screen.midY) - 150, width: 340, height: 300)
        let panel = FloatingNotePanel(noteID: NoteID("mock://resize"), contentRect: start)
        defer { panel.close() }
        let view = FloatingPaperBackingView(frame: CGRect(origin: .zero, size: start.size), hostingView: NSView())
        panel.contentView = view
        var ended = 0
        view.onResizeEnded = { ended += 1 }
        view.isLeftMouseButtonDown = { false }
        func event(_ type: CGEventType, y: CGFloat) throws -> NSEvent {
            let point = CGPoint(x: start.midX, y: top - y)
            let mouse = try #require(CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left))
            return try #require(NSEvent(cgEvent: mouse))
        }
        view.mouseDown(with: try event(.leftMouseDown, y: start.maxY - FloatingWindowGeometry.topPadding - 2))
        view.mouseDragged(with: try event(.leftMouseDragged, y: screen.maxY + 120))
        #expect(view.isResizingPaper)
        #expect(panel.frame.minY == start.minY)
        #expect(FloatingWindowGeometry.paperRect(in: panel.frame).maxY == screen.maxY)
        #expect(try await waitUntil { !view.isResizingPaper })
        #expect(ended == 1)
        panel.contentView = nil
        #expect(ended == 1)
    }

    @Test("Releasing at matching local coordinates in a different window does not open a tab")
    func crossWindowClick() throws {
        _ = NSApplication.shared
        let frame = CGRect(x: 120, y: 180, width: 120, height: 150)
        let source = DeckPanel(contentRect: frame)
        let other = DeckPanel(contentRect: frame.offsetBy(dx: 300, dy: 0))
        defer { source.close(); other.close() }
        let tab = DeckTabDragNSView(frame: CGRect(origin: .zero, size: frame.size))
        source.contentView = tab
        source.alphaValue = 0
        source.ignoresMouseEvents = true
        source.orderFrontRegardless()
        var opened = 0
        tab.onOpen = { opened += 1 }
        func event(_ type: NSEvent.EventType, _ panel: NSWindow) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: CGPoint(x: 40, y: 40),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        for destination in [other, source] {
            let down = try event(.leftMouseDown, source)
            NSApp.postEvent(try event(.leftMouseUp, destination), atStart: true)
            tab.mouseDown(with: down)
            #expect(opened == (destination === source ? 1 : 0))
        }
    }

    @Test("A pending detach keeps editing available and cannot steal a replacement editor")
    func pendingDetach() async throws {
        _ = NSApplication.shared
        let (settings, clearSettings) = try makeTestSettings()
        defer { clearSettings() }
        let store = WorkspaceStore(backend: MockNoteBackend(), metadataStore: InMemoryMetadataStore())
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let other = try #require(store.notes.first?.id)
        let theme = ThemeManager()
        let deck = DeckController(workspaceStore: store, themeManager: theme, appSettings: settings)
        let manager = FloatingWindowManager(workspaceStore: store, themeManager: theme, appSettings: settings)
        defer { deck.teardown(); manager.closeAllFloatingNotes() }
        deck.connectFloatingWindows(manager)
        let draft = try #require(store.beginOptimisticNoteCreation())
        deck.stateMachine.openNote(draft.id)
        deck.onRequestDetachToFloating?(draft.id, nil)
        #expect(deck.stateMachine.phase.expandedNoteID == draft.id)
        deck.presentationState.presentedEditorID = draft.id
        deck.stateMachine.openNote(other)
        let promoted = try #require(await store.awaitDraftResolution(for: draft.id))
        #expect(deck.presentationState.presentedEditorID == promoted)
        await Task.yield()
        #expect(deck.stateMachine.phase.expandedNoteID == other)
        #expect(manager.floatingNoteIDs.isEmpty)

        let second = try #require(store.beginOptimisticNoteCreation())
        deck.stateMachine.openNote(second.id)
        deck.onRequestDetachToFloating?(second.id, nil)
        #expect(deck.stateMachine.phase.expandedNoteID == second.id)
        let confirmed = try #require(await store.awaitDraftResolution(for: second.id))
        #expect(try await waitUntil { manager.floatingNoteIDs == [confirmed] })
        #expect(deck.stateMachine.phase.expandedNoteID == nil)
    }

    @Test("A dock change interrupts folding and display changes retire the unmounted workspace canvas",
          .deckDisplay, .deckMotion)
    func changeGeometryDuringFold() async throws {
        let screen = try #require(NSScreen.screens.first).visibleFrame
        let (settings, clearSettings) = try makeTestSettings()
        defer { clearSettings() }
        settings.deckRestStyle = .pill
        settings.deckEdge = .right
        let store = WorkspaceStore(backend: MockNoteBackend(), metadataStore: InMemoryMetadataStore())
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let deck = DeckController(workspaceStore: store, themeManager: ThemeManager(), appSettings: settings)
        defer { deck.teardown() }
        deck.show()
        let panel = try #require(deck.panel)
        deck.stateMachine.pointerEnteredDeck()
        try #require(try await waitUntil { deck.presentationState.presentedFan == true })
        let openFrame = panel.frame
        deck.stateMachine.clickedOutsideDeck()
        try #require(try await waitUntil { deck.presentationState.presentedFan == false })
        #expect(panel.frame == openFrame)
        settings.deckEdge = .bottom
        settings.deckScale = 1.3
        let expected = DeckGeometry.panelFrame(for: .rest, edge: .bottom, restStyle: .pill,
            scale: settings.deckScale, noteCount: store.notes.count, isShowingAllTabs: false, visibleFrame: screen)
        try #require(try await waitUntil { deck.presentationState.displayedEdge == .bottom })
        #expect(panel.frame == expected)

        await store.onPrepareWorkspaceSwitch?()
        try #require(deck.reservedWorkspaceTurn != nil)
        deck.screenParametersDidChange()
        #expect(deck.reservedWorkspaceTurn == nil)
        #expect(panel.frame == expected)
    }

    @Test("Caps Lock leaves Command-W routed to its own editor")
    func closeWithCapsLock() throws {
        _ = NSApplication.shared
        let deck = DeckPanel(contentRect: .zero)
        let note = FloatingNotePanel(noteID: NoteID("mock://caps"), contentRect: .zero)
        defer { deck.close(); note.close() }
        deck.allowsKeyFocus = true
        var deckCloses = 0, floatingCloses = 0
        deck.onRequestCloseExpanded = { deckCloses += 1 }
        note.onRequestClose = { floatingCloses += 1 }
        for panel in [deck as NSWindow, note] {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: [.command, .capsLock], timestamp: 0, windowNumber: panel.windowNumber,
                context: nil, characters: "W", charactersIgnoringModifiers: "W", isARepeat: false, keyCode: 13))
            #expect(panel.performKeyEquivalent(with: event))
        }
        #expect(deckCloses == 1 && floatingCloses == 1)
    }

    @Test("A top resize follows the display containing the header, even if most paper is on another")
    func stackedDisplays() {
        let lower = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        let upper = CGRect(x: 0, y: 1020, width: 1100, height: 900)
        for bottom in [440, 900] {
            let start = CGRect(x: 200, y: bottom, width: 360, height: 1160 - bottom)
            let resize = FloatingPaperResize(position: .top, origin: .zero, initialFrame: start, visibleFrames: [lower, upper])
            let next = resize.frame(at: CGPoint(x: 0, y: 1))
            #expect(next.minY == start.minY && next.maxY == start.maxY + 1)
            let extreme = resize.frame(at: CGPoint(x: 0, y: 2000))
            #expect(FloatingWindowGeometry.paperRect(in: extreme).maxY == upper.maxY)
        }
    }

    @Test("Drag tracking dispatches shortcuts once, leaves queued releases intact and consumes Escape",
          arguments: ["held", "released", "invalidated", "escape"])
    func shortcutDuringDrag(_ mode: String) throws {
        let app = NSApplication.shared
        let escape = mode == "escape"
        let characters = escape ? "\u{1B}" : "f"
        let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: escape ? [] : .command, timestamp: 11, windowNumber: 0, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: escape ? 53 : 3))
        let up = try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: .zero,
            modifierFlags: [], timestamp: 12, windowNumber: 0, context: nil,
            eventNumber: 99, clickCount: 1, pressure: 0))
        var recorded: [String] = []
        var active = true
        let monitor = try #require(NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == key.keyCode, event.timestamp == key.timestamp else { return event }
            recorded.append(event.characters ?? "")
            if mode == "invalidated" { active = false }
            return nil
        })
        defer { NSEvent.removeMonitor(monitor) }
        app.postEvent(up, atStart: true)
        app.postEvent(key, atStart: true)
        let tracking = MouseDragTracking(isPressed: { mode != "released" })
        var budget = 6
        let result = tracking.nextEvent {
            budget -= 1
            return active && budget > 0
        }
        let pending = app.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .eventTracking, dequeue: true)
        let repeated = app.nextEvent(matching: .keyDown, until: .distantPast, inMode: .eventTracking, dequeue: true)
        #expect(repeated == nil && budget > 0)
        #expect(recorded == (escape ? [] : ["f"]))
        if escape || mode == "invalidated" {
            #expect(result == nil && pending?.type == .leftMouseUp)
        } else {
            #expect(result?.type == .leftMouseUp && pending == nil)
        }
    }

    @Test("The tab and expanded header leave event tracking even when AppKit consumes mouseUp")
    func missingRelease() throws {
        _ = NSApplication.shared
        let panel = DeckPanel(contentRect: CGRect(x: 160, y: 160, width: 240, height: 180))
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        defer { panel.close() }
        func mouse(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        let tab = DeckTabDragNSView()
        let header = HeaderDragNSView()
        var cancelled = false, pressed = false, dropped = false
        var dragStates: [Bool] = []
        var pull: CGFloat = 0
        tab.onPressChanged = { pressed = $0 }
        tab.onSort = { event in if case .cancel = event { cancelled = true } }
        header.onBeginLiveDetachDrag = { _ in nil }
        header.onDragStateChanged = { dragStates.append($0) }
        header.onPullOffsetChanged = { pull = $0 }
        header.onFallbackDropDetach = { _ in dropped = true }
        tab.tracking.isPressed = { false }
        header.tracking.isPressed = { false }
        panel.orderFrontRegardless()
        for view in [tab as NSView, header] {
            // Match DeckController: only the expanded header can request key focus.
            panel.allowsKeyFocus = view === header
            panel.contentView = view
            // Fail by Escape instead of hanging the test runner on a regression.
            let windowNumber = panel.windowNumber
            var timedOut = false
            let safety = Timer(timeInterval: 1, repeats: false) { _ in
                MainActor.assumeIsolated {
                    timedOut = true
                    if let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                        timestamp: 0, windowNumber: windowNumber, context: nil, characters: "\u{1B}",
                        charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53) {
                        NSApp.postEvent(escape, atStart: true)
                    }
                }
            }
            safety.fireDate = Date(timeIntervalSinceNow: 1)
            RunLoop.main.add(safety, forMode: .eventTracking)
            defer { safety.invalidate() }
            let down = try mouse(.leftMouseDown, CGPoint(x: 50, y: 50))
            let point = view === tab ? CGPoint(x: 50, y: 90) : CGPoint(x: 110, y: 50)
            NSApp.postEvent(try mouse(.leftMouseDragged, point), atStart: true)
            view.mouseDown(with: down)
            #expect(!timedOut)
        }
        #expect(cancelled && !pressed)
        #expect(dragStates == [true, false] && pull == 0 && !dropped)
    }

    @Test("Lost floating header release clears the return highlight without forcing a drop")
    func lostFloatingHeaderRelease() async throws {
        _ = NSApplication.shared
        let panel = FloatingNotePanel(noteID: NoteID("mock://header"),
            contentRect: CGRect(x: 100, y: 120, width: 320, height: 340))
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        defer { panel.close() }
        let header = HeaderDragNSView()
        panel.contentView = header
        var highlighted = false, dropped = false
        panel.onPaperMove = { highlighted = $0 != nil }
        panel.onPaperDrop = { _, _ in dropped = true; return false }
        header.tracking.isPressed = { false }
        func event(_ type: NSEvent.EventType, x: CGFloat) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: 240),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        header.mouseDown(with: try event(.leftMouseDown, x: 60))
        header.mouseDragged(with: try event(.leftMouseDragged, x: 100))
        #expect(highlighted)
        #expect(try await waitUntil { !highlighted })
        let frame = panel.frame
        header.mouseDragged(with: try event(.leftMouseDragged, x: 200))
        #expect(panel.frame == frame && !dropped)
    }

    @Test("Both grip timers wait for an already queued release before settling the deck")
    func queuedGripRelease() throws {
        _ = NSApplication.shared
        let panel = DeckPanel(contentRect: CGRect(x: 0, y: 0, width: 140, height: 280))
        defer { panel.close() }
        panel.isGripButtonPressed = { false }
        let up = try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: CGPoint(x: 85, y: 12),
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: 0))
        NSApp.postEvent(up, atStart: true)
        #expect(!panel.gripReleaseMissing)
        let delivered = NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .eventTracking, dequeue: true)
        #expect(delivered?.locationInWindow == up.locationInWindow)
        #expect(panel.gripReleaseMissing)
    }

    @Test("A queued mouseUp still reaches the floating paper after its release watchdog checks hardware")
    func queuedRelease() throws {
        _ = NSApplication.shared
        let panel = FloatingNotePanel(noteID: NoteID("mock://queued"),
            contentRect: CGRect(x: 100, y: 120, width: 320, height: 340))
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        defer { panel.close() }
        let header = HeaderDragNSView()
        panel.contentView = header
        var checked = false, cleared = false, drops = 0
        panel.onPaperMove = { cleared = $0 == nil }
        panel.onPaperDrop = { _, _ in drops += 1; return true }
        header.tracking.isPressed = { checked = true; return false }
        func event(_ type: NSEvent.EventType, x: CGFloat) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: 240),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        header.mouseDown(with: try event(.leftMouseDown, x: 60))
        header.mouseDragged(with: try event(.leftMouseDragged, x: 100))
        NSApp.postEvent(try event(.leftMouseUp, x: 110), atStart: true)
        let deadline = Date(timeIntervalSinceNow: 1)
        while !checked, Date() < deadline { RunLoop.current.run(mode: .default, before: deadline) }
        let up = try #require(NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: true))
        #expect(checked && !cleared)
        header.mouseUp(with: up)
        #expect(drops == 1)
    }

    @Test("Top corners keep a reachable header even when the remaining overlap is narrow")
    func cornerResize() {
        let screen = CGRect(x: 0, y: 0, width: 1100, height: 800)
        for left in [true, false] {
            let start = CGRect(x: left ? 840 : -200, y: 300, width: 400, height: 320)
            let resize = FloatingPaperResize(position: left ? .topLeft : .topRight, origin: .zero,
                                             initialFrame: start, visibleFrames: [screen])
            let dragged = resize.frame(at: CGPoint(x: left ? 400 : -400, y: 480))
            #expect(dragged.minY == start.minY)
            #expect(FloatingWindowGeometry.paperRect(in: dragged).maxY == screen.maxY)
            let settled = FloatingWindowGeometry.settleResize(dragged, in: [screen])
            #expect(settled.size == dragged.size)
            #expect(screen.intersection(FloatingWindowGeometry.paperRect(in: settled)).width >= 128)
        }
    }

    @Test("Hidden or replaced source views cannot start a new drag while waiting for an event")
    func invalidatedTracking() throws {
        _ = NSApplication.shared
        let panel = DeckPanel(contentRect: CGRect(x: 150, y: 160, width: 280, height: 210))
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        defer { panel.close() }
        let tab = DeckTabDragNSView()
        let header = HeaderDragNSView()
        var moves = 0
        tab.onSort = { _ in moves += 1 }
        header.onBeginLiveDetachDrag = { _ in moves += 1; return nil }
        tab.tracking.isPressed = { false }
        header.tracking.isPressed = { false }
        let number = panel.windowNumber
        for view in [tab as NSView, header] {
            // Match DeckController: only the expanded header can request key focus.
            panel.allowsKeyFocus = view === header
            for mode in 0..<3 {
                panel.contentView = view
                panel.orderFrontRegardless()
                let down = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: CGPoint(x: 60, y: 55),
                    modifierFlags: [], timestamp: 0, windowNumber: number, context: nil,
                    eventNumber: 1, clickCount: 1, pressure: 1))
                let timer = Timer(timeInterval: 0.01, repeats: false) { _ in
                    MainActor.assumeIsolated {
                        guard let source = NSApp.window(withWindowNumber: number) as? DeckPanel else { return }
                        switch mode {
                        case 0: source.orderOut(nil)
                        case 1: source.contentView = nil
                        default: source.invalidateTracking()
                        }
                        if let drag = NSEvent.mouseEvent(with: .leftMouseDragged, location: CGPoint(x: 65, y: 100),
                            modifierFlags: [], timestamp: 0, windowNumber: number, context: nil,
                            eventNumber: 2, clickCount: 1, pressure: 1) {
                            NSApp.postEvent(drag, atStart: true)
                        }
                    }
                }
                timer.fireDate = Date(timeIntervalSinceNow: 0.01)
                RunLoop.main.add(timer, forMode: .eventTracking)
                view.mouseDown(with: down)
                #expect(!timer.isValid)
                timer.invalidate()
                #expect(moves == 0)
            }
        }
    }

    @Test("A missing incoming face must return control to the transaction owner before handoff")
    func workspaceFallback() {
        _ = NSApplication.shared
        let area = CGRect(x: 200, y: 180, width: 120, height: 200)
        let panel = DeckPanel(contentRect: area)
        let turn = WorkspaceTurn(panel: panel, rail: area, edge: .left)
        defer { turn.close(); panel.close() }
        var finished = false
        CATransaction.begin()
        let started = turn.start(to: nil, scale: 1) { finished = true }
        CATransaction.commit()
        #expect(!started && !finished && !turn.isAnimating)
    }
}
