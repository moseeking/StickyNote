import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import StickyNote

// Evaluate AppKit conditions on its own actor during test planning. An
// unavailable display or animation then appears as a skip in the test report.
extension Trait where Self == ConditionTrait {
    static var deckDisplay: Self {
        .enabled("Requires a macOS display") {
            await MainActor.run {
                _ = NSApplication.shared
                return NSScreen.main != nil
            }
        }
    }

    static var deckMotion: Self {
        .enabled("Requires Reduce Motion to be off") {
            await MainActor.run { !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
        }
    }

    static var deckTransparency: Self {
        .enabled("Requires standard transparency and contrast") {
            await MainActor.run {
                let system = NSWorkspace.shared
                return !system.accessibilityDisplayShouldReduceTransparency
                    && !system.accessibilityDisplayShouldIncreaseContrast
            }
        }
    }
}

// These fixtures dispatch their own hover events. A real AppKit tracking-area
// exit (for example when another panel covers the pointer) must not race them.
@MainActor private protocol ScriptedHoverHost {
    func useScriptedHover()
}

extension DeckHostingView: ScriptedHoverHost {
    fileprivate func useScriptedHover() { onPointerHoverChanged = nil }
}

@Suite("Edge Deck")
struct EdgeDeckTests {
    @Test("A long paste bounds paper layout without truncating the note or splitting characters")
    func boundedPaperText() {
        let title = String(repeating: "a", count: 159) + "👩🏻‍💻" + String(repeating: "甲", count: 8_192)
        let snippet = String(repeating: "中", count: 383) + "e\u{0301}" + String(repeating: "乙", count: 8_192)
        let note = WorkspaceNote(
            summary: NoteSummary(id: NoteID("test"), folderID: NoteFolderID("test"),
                                 title: title, snippet: snippet, createdAt: .now, modifiedAt: .now, isLocked: false),
            uiState: NoteUIState()
        )
        #expect(note.displayTitle == title.prefix(160) + "…")
        #expect(note.displaySnippet == snippet.prefix(384) + "…")
        #expect(note.title.utf8.elementsEqual(title.utf8))
        #expect(note.snippet.utf8.elementsEqual(snippet.utf8))
    }

    @Test("Every projected slot agrees with one final removal and insertion")
    func sortSlots() {
        for count in [1, 2, 5, 12, 24] {
            let indices = Array(0..<count)
            for from in indices {
                for to in indices {
                    let layout = DeckSortLayout(source: from, destination: to)
                    var result = indices
                    result.insert(result.remove(at: from), at: to)
                    #expect(result.map { layout.slot(for: $0) } == indices)
                    #expect(result.map { layout.projectedSlot(for: $0, gap: CGFloat(to)) } == indices.map { CGFloat($0) })
                }
            }
        }
    }

    @Test("Sorting uses drag distance, holds the seam, and follows scrolling without pointer movement")
    @MainActor
    func sortProjection() {
        for scale in [0.7, 1, 1.8] {
            for step in [DeckGeometry.tabStep * scale, DeckGeometry.bottomTabStep * scale] {
                let sort = DeckTabSort()
                sort.begin(id: NoteID("first"), index: 1, step: step, preview: true)
                for (fraction, slot) in [(0.10, 1), (0.53, 1), (0.6, 2), (0.49, 2), (0.42, 1), (-8, 0), (12, 4)] {
                    sort.move(fraction * step, count: 5)
                    #expect(sort.destination == slot)
                }
                sort.updateViewport(offset: 0, limit: 19 * step, count: 24)
                sort.move(step * 8, count: 24)
                let held = sort.along
                sort.updateViewport(offset: 19 * step, limit: 19 * step, count: 24)
                #expect(sort.destination == 23)
                #expect(sort.along == held)
                sort.land(at: 23)
                sort.move(-step, count: 24)
                #expect(sort.destination == 23)
                sort.reset()
                #expect(sort.id == nil && !sort.settling)
            }
        }
    }

    @Test("A single neighbour slides into the vacancy, and a stale landing cannot interrupt a second drag")
    @MainActor
    func continuousSorting() {
        let sort = DeckTabSort()
        let id = NoteID("repeat")
        let step = DeckGeometry.tabStep
        for (source, destination) in [(0, 3), (3, 0)] {
            sort.begin(id: id, index: source, step: step, preview: true)
            let layout = DeckSortLayout(source: source, destination: destination)
            for tick in 0...60 {
                sort.move((CGFloat(tick) / 20 - CGFloat(source)) * step, count: 4)
                let positions = (0...3).filter { $0 != source }.map { layout.projectedSlot(for: $0, gap: sort.gap) }
                #expect(zip(positions, positions.dropFirst()).allSatisfy { $1 - $0 >= 0.999 })
                #expect(positions.filter { $0.rounded() != $0 }.count <= 1)
                if tick == 30 { #expect(positions == [0, 1.5, 3]) }
            }
            let previous = sort.session
            sort.land(at: destination)
            sort.begin(id: id, index: destination, step: step, preview: true)
            sort.land(at: source)
            #expect(!sort.finishLanding(session: previous))
            #expect(sort.id == id && sort.settling)
            #expect(sort.finishLanding(session: sort.session))
            #expect(sort.id == nil)
        }
    }

    @Test("A live lift reveals the entire uncovered sheet and commits order only at release",
          .deckDisplay, .deckMotion, .deckTransparency,
          arguments: DeckEdge.allCases)
    @MainActor
    func sortInPanel(edge: DeckEdge) async throws {
        let (settings, clearSettings) = try makeTestSettings()
        defer { clearSettings() }
        settings.deckEdge = edge
        settings.deckRestStyle = .alwaysOpen
        settings.deckScale = 1
        let metadata = InMemoryMetadataStore()
        let store = WorkspaceStore(backend: MockNoteBackend(), metadataStore: metadata)
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let order = store.notes.map(\.id)
        let id = try #require(order.first)
        let deck = DeckController(workspaceStore: store, themeManager: ThemeManager(), appSettings: settings)
        defer { deck.teardown() }
        deck.show()
        let panel = try #require(deck.panel)
        panel.contentView?.layoutSubtreeIfNeeded()
        let target = try #require(deck.paperSlot(for: order[2]))
        func findTab(_ view: NSView?, id: NoteID) -> DeckTabDragNSView? {
            guard let view else { return nil }
            if let tab = view as? DeckTabDragNSView, tab.noteID == id, !tab.isPreview { return tab }
            return view.subviews.lazy.compactMap { findTab($0, id: id) }.first
        }
        let action = try #require(findTab(panel.contentView, id: id)?.onSort)
        let bottom = edge == .bottom
        let travel = (bottom ? DeckGeometry.bottomTabStep : DeckGeometry.tabStep) * 2
        action(.move(travel))
        #expect(deck.presentationState.isSortingTab && deck.stateMachine.isDragging)
        #expect((bottom ? panel.frame.height : panel.frame.width) >= (bottom ? 180 : 202))
        var snapshot = try #require(PaperSnapshot.capture(panel))
        var bitmap = NSBitmapImageRep(cgImage: snapshot.image)
        func opacity(_ depth: CGFloat, at along: CGFloat) throws -> CGFloat {
            let point = CGPoint(x: bottom ? target.minX + along : edge == .right ? panel.frame.maxX - depth : panel.frame.minX + depth,
                                y: bottom ? panel.frame.minY + depth : target.maxY - along)
            let x = Int((point.x - snapshot.frame.minX) * CGFloat(bitmap.pixelsWide) / snapshot.frame.width)
            let y = Int((snapshot.frame.maxY - point.y) * CGFloat(bitmap.pixelsHigh) / snapshot.frame.height)
            return try #require(bitmap.colorAt(x: x, y: y)).alphaComponent
        }
        // The preceding sheet must extend past its old visible strip, all the
        // way to its rounded end. Only the space between actual sheets is clear.
        let step = travel / 2
        let length = bottom ? DeckGeometry.bottomSheetWidth : DeckGeometry.sheetHeight
        let layout = DeckSortLayout(source: 0, destination: 2)
        let start = -step + (bottom ? 0 : layout.separation(for: 2, gap: 2, scale: 1))
        func waitForLift(at along: CGFloat) async -> Bool {
            await Self.waitUntil(timeout: .seconds(2)) {
                guard let current = PaperSnapshot.capture(panel) else { return false }
                snapshot = current
                bitmap = NSBitmapImageRep(cgImage: current.image)
                guard let depth = try? opacity(172, at: along), depth > 0.9 else { return false }
                if along < 0 { return true }
                let tail = (try? opacity(12, at: start + length - 6)) ?? 0
                let gap = (try? opacity(12, at: start + length + 4)) ?? 1
                return tail > 0.9 && gap < 0.5
            }
        }
        try #require(await waitForLift(at: travel / 4))
        #expect(store.notes.map(\.id) == order)
        #expect(try opacity(110, at: travel / 4) > 0.9)
        for offset in stride(from: CGFloat(6), through: length - 6, by: 4) {
            #expect(try opacity(12, at: start + offset) > 0.9)
        }
        #expect(try opacity(12, at: start + length + 4) < 0.5)
        #expect(try opacity(12, at: step + 22) > 0.9)
        action(.cancel)
        #expect(store.notes.map(\.id) == order)
        try #require(await Self.waitUntil(timeout: .seconds(2)) { !deck.presentationState.isSortingTab })
        #expect(!deck.stateMachine.isDragging)
        action(.move(travel))
        action(.drop(travel))
        #expect(store.notes[2].id == id)
        #expect(metadata.uiState(for: id)?.deckOrder == 2)
        #expect(!deck.stateMachine.isDragging)

        // Re-enter through the same AppKit callback before the new row has been laid out.
        action(.move(-step))
        try #require(await waitForLift(at: -step / 2))
        #expect(deck.presentationState.isSortingTab && deck.stateMachine.isDragging)
        #expect(try opacity(172, at: -step / 2) > 0.9)
        deck.stateMachine.pointerEnteredDeck()
        action(.drop(-step))
        deck.stateMachine.clickedOutsideDeck()
        #expect(store.notes[1].id == id)
        #expect(await Self.waitUntil(timeout: .seconds(1)) {
            !deck.presentationState.isSortingTab && deck.presentationState.hoveredTabNoteID == nil
        })

        let dragging = try #require(findTab(panel.contentView, id: id)?.onDragStateChanged)
        let setTarget = try #require(findTab(panel.contentView, id: order[1])?.onDropTargetChanged)
        dragging(true)
        setTarget(true)
        #expect(deck.stateMachine.isDragging)
        dragging(false)
        #expect(!deck.stateMachine.isDragging)
    }

    @Test("Oversize floating editors shrink before the preview appears, even on an off-screen drop")
    func largeWindowReturns() {
        for edge in DeckEdge.allCases {
            let slot: CGRect = switch edge {
            case .left: CGRect(x: -1920, y: 620, width: 35, height: 62)
            case .right: CGRect(x: -35, y: 620, width: 35, height: 62)
            case .bottom: CGRect(x: -1100, y: 80, width: 110, height: 35)
            }
            for scale: CGFloat in [0.7, 1, 1.8] {
                let placement = DeckSheetPlacement(edge: edge, scale: scale, slot: slot, row: slot, rail: slot)
                for size in [CGSize(width: 1860, height: 192), CGSize(width: 232, height: 910),
                             CGSize(width: 1860, height: 910), CGSize(width: 232, height: 192)] {
                    let page = CGRect(x: slot.midX - size.width / 2, y: slot.maxY - size.height,
                                      width: size.width, height: size.height)
                    let start = placement.returning(from: page, floating: true, at: 0)
                    #expect(start.frame == page)
                    for i in 0...19 {
                        let pose = placement.returning(from: page, floating: true, at: CGFloat(i) / 36)
                        if edge == .bottom { #expect(pose.frame.maxY >= slot.maxY) }
                        if i >= 13 {
                            #expect(pose.frame.width <= 1.85 * placement.lifted.width)
                            #expect(pose.frame.height <= 1.85 * placement.lifted.height)
                        }
                    }
                    #expect(placement.returning(from: page, floating: true, at: 1).frame == placement.docked)
                }
            }
        }
    }

    @Test("A shifted return canvas clips against the shelf instead of the overlay window")
    @MainActor
    func bottomShelfClipping() throws {
        let note = WorkspaceNote(summary: try #require(MockNoteBackend.defaultSampleNotes().first).summary,
                                 uiState: NoteUIState())
        let tokens = ThemeManager().deckPaper(for: note.color, scheme: .dark)
        let context = try #require(CGContext(data: nil, width: 500, height: 900,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let page = PaperSnapshot(image: try #require(context.makeImage()),
                                 frame: CGRect(x: 200, y: 120, width: 500, height: 900))
        let slot = CGRect(x: 350, y: 80, width: 110, height: 35)
        let placement = DeckSheetPlacement(edge: .bottom, scale: 1, slot: slot, row: slot, rail: slot)
        let tab = DeckTabTransition(direction: .close(placement, floating: true), source: slot,
                                    edge: .bottom, scale: 1, tokens: tokens, note: note, lifted: false, last: false)
        let area = tab.canvasFrame(page: page.frame, panel: slot).offsetBy(dx: 0, dy: -64)
        let root = CALayer()
        root.frame = CGRect(origin: .zero, size: area.size)
        tab.install(in: root, origin: area.origin, page: page)
        let mask = try #require(root.mask)
        #expect(mask.masksToBounds)
        let samples = try #require((mask.animation(forKey: "bounds") as? CAKeyframeAnimation)?.values as? [NSValue])
        #expect(samples.first?.rectValue == root.bounds)
        let end = try #require(samples.last?.rectValue)
        #expect(end.minY + area.minY == slot.minY)
        #expect(end.maxY + area.minY == area.maxY)
    }

    @Test("A floating page crossing a second display stays visible until it reaches the clip or overflow stack")
    @MainActor
    func crossDisplayCompactReturn() throws {
        let note = WorkspaceNote(summary: try #require(MockNoteBackend.defaultSampleNotes().first).summary,
                                 uiState: NoteUIState())
        let tokens = ThemeManager().deckPaper(for: note.color, scheme: .dark)
        let context = try #require(CGContext(data: nil, width: 316, height: 356,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try #require(context.makeImage())
        for edge in DeckEdge.allCases {
            let slot: CGRect = switch edge {
            case .left: CGRect(x: 0, y: 500, width: 20, height: 40)
            case .right: CGRect(x: 1900, y: 500, width: 20, height: 40)
            case .bottom: CGRect(x: 960, y: 0, width: 40, height: 20)
            }
            let point: CGPoint = switch edge {
            case .left: CGPoint(x: -1660, y: 200)
            case .right: CGPoint(x: 3260, y: 200)
            case .bottom: CGPoint(x: 300, y: -1020)
            }
            let page = PaperSnapshot(image: image, frame: CGRect(origin: point, size: CGSize(width: 316, height: 356)))
            let placement = DeckSheetPlacement(edge: edge, scale: 1, slot: slot, row: nil, rail: slot)
            for receiver in [DeckCompactReturn.Target.clip, .overflow] {
                var tab = DeckTabTransition(direction: .close(placement, floating: true), source: slot,
                    edge: edge, scale: 1, tokens: tokens, note: note, lifted: false, last: false)
                tab.compactTarget = receiver
                let area = tab.canvasFrame(page: page.frame, panel: slot)
                let root = CALayer()
                root.frame = CGRect(origin: .zero, size: area.size)
                tab.install(in: root, origin: area.origin, page: page)
                let bounds = try #require(root.mask?.animation(forKey: "bounds") as? CAKeyframeAnimation)
                let frames = try #require(bounds.values as? [NSValue])
                let times = try #require(bounds.keyTimes?.map(\.doubleValue))
                let route = DeckCompactReturn(page: page.frame, placement: placement, target: receiver)
                var lost = 0
                for i in 0...25 {
                    let t = Double(i) / 36
                    let j = try #require(times.firstIndex { $0 > t })
                    let p = (t - times[j-1]) / (times[j] - times[j-1])
                    let a = frames[j-1].rectValue, b = frames[j].rectValue
                    let clip = CGRect(x: area.minX + a.minX + (b.minX - a.minX) * p,
                                      y: area.minY + a.minY + (b.minY - a.minY) * p,
                                      width: a.width + (b.width - a.width) * p,
                                      height: a.height + (b.height - a.height) * p)
                    if !clip.intersects(route.pose(at: t).frame) { lost += 1 }
                }
                #expect(lost == 0, "\(edge) \(receiver) lost \(lost) samples before reaching the stack")
            }
        }
    }

    @Test("Editor meets the visible tab halfway and stays on the docked edge of a long stack")
    func editorFollowsVisibleStrip() {
        let screen = CGRect(x: -1980, y: 60, width: 1920, height: 1080)
        for edge in [DeckEdge.left, .right, .bottom] {
            let bottom = edge == .bottom
            for scale in [0.7, 1.0, 1.8] {
                let home = DeckGeometry.panelFrame(for: .expanded(NoteID("test")), edge: edge,
                    restStyle: .alwaysOpen, scale: scale, noteCount: 30, isShowingAllTabs: true,
                    visibleFrame: screen)
                let center = bottom ? home.midX : home.midY
                let length = bottom ? home.width : home.height
                let span = bottom ? screen.width : screen.height
                for delta in [0, -80, 80, 48 - span / 2, span / 2 - 48] {
                    let slot = bottom
                        ? CGRect(x: center + delta - 18, y: home.minY, width: 36, height: 30)
                        : CGRect(x: edge == .left ? home.minX : home.maxX - 30,
                                 y: center + delta - 18, width: 30, height: 36)
                    let frame = DeckGeometry.editorFrame(home, near: slot, edge: edge, in: screen)
                    let shifted = bottom ? frame.midX : frame.midY
                    #expect(screen.contains(frame) && frame.size == home.size)
                    #expect(bottom ? home.minY == frame.minY : home.minX == frame.minX)
                    #expect(frame.contains(slot))
                    #expect(abs(shifted - center - delta) <= abs(delta))
                    if abs(delta) <= 80 {
                        #expect(abs(shifted - center - delta / 2) <= 0.5)
                    } else {
                        let travel = max(0, (span - length) / 2 - DeckGeometry.screenInset)
                        let expected = min(travel, max(abs(delta) / 2, abs(delta) - length / 3))
                        #expect(abs(abs(shifted - center) - expected) <= 0.5)
                    }
                }
                #expect(DeckGeometry.editorFrame(home, near: .null, edge: edge, in: screen) == home)
            }
        }
    }

    @Test("Landing presses into the bezel and rebounds along the same axis at a smaller distance")
    func paperLandingDirection() {
        for edge in [DeckEdge.left, .right, .bottom] {
            let press = PaperLanding.offset(2.5, edge: edge, scale: 1, clipped: false)
            let rebound = PaperLanding.offset(-1.1, edge: edge, scale: 1, clipped: false)
            switch edge {
            case .left: #expect(press.width < 0 && press.height == 0 && rebound.width > 0)
            case .right: #expect(press.width > 0 && press.height == 0 && rebound.width < 0)
            case .bottom: #expect(press.height > 0 && press.width == 0 && rebound.height < 0)
            }
            let distance = abs(press.width + press.height)
            #expect(distance <= 3 && distance > abs(rebound.width + rebound.height))
            let clip = PaperLanding.offset(2.5, edge: edge, scale: 1, clipped: true)
            #expect(abs(clip.width + clip.height) < distance)
        }
    }

    @Test("The tab and editor transitions land on the measured frames in both directions")
    func tabTransitionGeometry() {
        let fan = CGRect(x: -1260, y: 180, width: 220, height: 620)
        let editor = CGRect(x: -1440, y: 260, width: 394, height: 434)
        for edge in [DeckEdge.left, .right, .bottom] {
            let bottom = edge == .bottom
            let strip = bottom ? CGRect(x: fan.minX + 20, y: fan.minY, width: 110, height: 39)
                : CGRect(x: edge == .right ? fan.maxX - 39 : fan.minX, y: fan.maxY - 100, width: 39, height: 62)
            // Geometry is measured in top-down deck coordinates during the lift.
            let paper = bottom ? CGRect(x: 20, y: 478, width: 136, height: 156)
                : CGRect(x: edge == .right ? 50 : -8, y: 38, width: 178, height: 134)
            let source = DeckTabRoute.source(paper: paper, fan: fan, strip: strip, edge: edge)
            #expect(fan.contains(source) && source.contains(strip))
            #expect(source.size == (bottom ? CGSize(width: 136, height: 142) : CGSize(width: 170, height: 134)))
            let tucked = paper.offsetBy(dx: bottom ? 0 : edge == .left ? -137 : 137, dy: bottom ? 108 : 0)
            let slip = DeckTabRoute.source(paper: tucked, fan: fan, strip: strip, edge: edge)
            #expect(strip.contains(slip) && !slip.isEmpty)
            #expect(DeckTabRoute.source(paper: .null, fan: fan, strip: strip, edge: edge) == strip)
            for start in [source, slip] {
                let route = DeckTabRoute(start: start, end: editor, edge: edge)
                #expect(route.frame(at: 0) == start)
                #expect(route.frame(at: 0.35).width > start.width)
                #expect(route.frame(at: 0.35).height > start.height)
                #expect(route.frame(at: 0.8) == editor)
                #expect(route.frame(at: 1) == editor)
                #expect(route.frame(at: 0, closing: true) == editor)
                let returning = route.frame(at: 0.48, closing: true)
                #expect(start.width < returning.width && returning.width < editor.width)
                #expect(start.height < returning.height && returning.height < editor.height)
                let aligned = route.frame(at: 0.60, closing: true)
                if bottom {
                    #expect(aligned.minX == start.minX && aligned.width == start.width)
                    #expect(aligned.minY == start.minY)
                } else {
                    #expect(aligned.minY == start.minY && aligned.height == start.height)
                    if edge == .right { #expect(abs(aligned.maxX - start.maxX) < 0.001) }
                    else { #expect(aligned.minX == start.minX) }
                }
                #expect(route.frame(at: 20.0 / 24, closing: true) == start)
                #expect(route.frame(at: 0.84, closing: true) == start)
                #expect(route.frame(at: 1, closing: true) == start)
            }
        }
    }

    @Test("Editor and floating returns insert a full preview under the following sheets")
    @MainActor
    func stationaryReceivingDeck() throws {
        let note = WorkspaceNote(summary: try #require(MockNoteBackend.defaultSampleNotes().first).summary,
                                 uiState: NoteUIState())
        let tokens = ThemeManager().deckPaper(for: note.color, scheme: .dark)
        let context = try #require(CGContext(data: nil, width: 394, height: 434,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try #require(context.makeImage())
        let page = CGRect(x: -400, y: 100, width: 394, height: 434)
        let editor = PaperSnapshot(image: image, frame: page)
        let slots: [(DeckEdge, CGRect)] = [
            (.left, CGRect(x: -406, y: 385, width: 33, height: 62)),
            (.right, CGRect(x: -33, y: 385, width: 33, height: 62)),
            (.right, CGRect(x: -37.5, y: 82, width: 37.5, height: 134)),
            (.bottom, CGRect(x: -124, y: 84, width: 110, height: 35.5))
        ]
        for (edge, slot) in slots {
            let placement = DeckSheetPlacement(edge: edge, scale: 1, slot: slot, row: slot, rail: slot)
            for floating in [false, true] {
                let root = CALayer()
                let transition = DeckTabTransition(direction: .close(placement, floating: floating), source: slot,
                    edge: edge, scale: 1, tokens: tokens, note: note, lifted: false, last: slot.height == 134)
                let area = transition.canvasFrame(page: page, panel: slot)
                root.frame = CGRect(origin: .zero, size: area.size)
                transition.install(in: root, origin: area.origin, page: editor)
                let sheet = try #require(root.sublayers?.first)
                let preview = try #require(sheet.sublayers?.last)
                #expect(preview.name == "full-preview" && preview.contents != nil)
                #expect(preview.bounds.size == placement.lifted.size)
                #expect(root.masksToBounds)
                #expect((root.mask != nil) == (slot.height != 134))
                let positions = try #require((sheet.animation(forKey: "position") as? CAKeyframeAnimation)?.values as? [NSValue])
                let sizes = try #require((sheet.animation(forKey: "bounds.size") as? CAKeyframeAnimation)?.values as? [NSValue])
                #expect(positions.count == sizes.count && sizes.count == 37)
                let pivot = sheet.anchorPoint
                for i in positions.indices {
                    let position = positions[i].pointValue
                    let size = sizes[i].sizeValue
                    let frame = CGRect(x: position.x + area.minX - size.width * pivot.x,
                                       y: position.y + area.minY - size.height * pivot.y, width: size.width, height: size.height)
                    if i == 0 { #expect(frame == page) }
                    if i >= 20 { #expect(frame.size == placement.lifted.size) }
                    if i >= 33 { #expect(frame == placement.docked) }
                    if i == 26 {
                        #expect(frame.intersection(area).size != slot.size)
                        #expect(frame.intersects(slot))
                    }
                }
            }
        }
    }

    @Test("Floating returns distinguish clips, visible tabs and the overflow button", .deckDisplay)
    @MainActor
    func floatingClipDestination() async throws {
        let (settings, clearSettings) = try makeTestSettings()
        defer { clearSettings() }
        settings.deckTabLimit = 1
        settings.deckEdge = .right
        settings.deckRestStyle = .pill
        let store = WorkspaceStore(backend: MockNoteBackend(), metadataStore: InMemoryMetadataStore())
        await store.refreshPermission()
        await store.loadFolders()
        await store.switchWorkspace(to: MockNoteBackend.sampleWorkspaceFolderID)
        let id = try #require(store.notes.first?.id)
        let other = try #require(store.notes.dropFirst().first?.id)
        let theme = ThemeManager()
        let deck = DeckController(workspaceStore: store, themeManager: theme, appSettings: settings)
        let manager = FloatingWindowManager(workspaceStore: store, themeManager: theme, appSettings: settings)
        deck.connectFloatingWindows(manager)
        defer { deck.teardown() }
        deck.show()
        let resting = try #require(manager.returnTransition?(id))
        #expect(resting.compactTarget == .clip)

        deck.stateMachine.pointerEnteredDeck()
        deck.show()
        let fanned = try #require(manager.returnTransition?(id))
        #expect(fanned.compactTarget == nil)
        let hidden = try #require(manager.returnTransition?(other))
        #expect(hidden.compactTarget == .overflow)
        #expect(hidden.source.size == CGSize(width: 26, height: 15))
        if let page = hidden.receivingRail {
            let root = CALayer()
            root.frame = CGRect(origin: .zero, size: page.frame.size)
            hidden.install(in: root, origin: page.frame.origin, page: page)
            let sheet = try #require(root.sublayers?.first)
            #expect(sheet.sublayers?.contains { $0.name == "full-preview" } == false)
            let sizes = try #require((sheet.animation(forKey: "bounds.size") as? CAKeyframeAnimation)?.values as? [NSValue])
            let end = try #require(sizes.last?.sizeValue)
            #expect(end.width <= hidden.source.width && end.height <= hidden.source.height)
        }
        // While the outgoing rows are still mounted the rail uses the larger
        // canvas. The flight must already target the compact frame.
        guard case .close(let home, _) = hidden.direction else {
            Issue.record("Missing compact receiver")
            return
        }
        let state = deck.presentationState
        state.isShowingAllTabs = true
        deck.show()
        let large = try #require(manager.returnTransition?(other))
        guard case .close(let open, _) = large.direction else {
            Issue.record("Missing expanded receiver")
            return
        }
        // The native scroll-back precedes the fold layout. A floating
        // window closed now must already use the same compact target.
        state.isReturningToStackStart = true
        let scrolling = try #require(manager.returnTransition?(other))
        #expect(scrolling.compactTarget == .overflow && scrolling.source == hidden.source)
        #expect(scrolling.duration * DeckCompactReturn.approachTime >= scrolling.stackTravelRemaining - 0.001)
        #expect(scrolling.duration > hidden.duration)
        #expect(hidden.duration == 0.45)
        if case .close(let target, _) = scrolling.direction { #expect(target.rail == home.rail) }
        state.isReturningToStackStart = false
        state.overflowLayout = DeckOverflowLayout(compact: home.rail, expanded: open.rail, edge: .right,
            scale: 1, count: store.notes.count, canCreate: store.canCreateNote, tabLimit: 1)
        state.isShowingAllTabs = false
        let moving = try #require(manager.returnTransition?(other))
        #expect(moving.compactTarget == .overflow && moving.source == hidden.source)
        if case .close(let target, _) = moving.direction { #expect(target.rail == home.rail) }
        state.overflowLayout = nil
        deck.stateMachine.openNote(other)
        deck.show()
        let expanded = try #require(manager.returnTransition?(id))
        #expect(expanded.compactTarget == nil)
    }

    @Test("A floating return keeps its folded destination through the canvas resize", .deckDisplay, .deckMotion,
          arguments: [DeckRestStyle.pill, .hidden])
    @MainActor
    func foldedReturn(style: DeckRestStyle) async throws {
        let (settings, clearSettings) = try makeTestSettings()
        defer { clearSettings() }
        settings.deckRestStyle = style
        settings.deckEdge = .right
        let store = WorkspaceStore(backend: MockNoteBackend(), metadataStore: InMemoryMetadataStore())
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let id = try #require(store.notes.first?.id)
        let theme = ThemeManager()
        let deck = DeckController(workspaceStore: store, themeManager: theme, appSettings: settings)
        let manager = FloatingWindowManager(workspaceStore: store, themeManager: theme, appSettings: settings)
        deck.connectFloatingWindows(manager)
        defer { manager.closeAllFloatingNotes(); deck.teardown() }
        deck.show()
        deck.stateMachine.pointerEnteredDeck()
        deck.show()
        manager.openFloatingNote(id: id)
        var contacts = [NoteID]()
        manager.onPaperReturned = { contacts.append($0) }
        // Down starts folding. Up can arrive before the observation callback.
        deck.stateMachine.clickedOutsideDeck()
        manager.closeFloatingNote(id: id, animated: true)
        deck.show()
        #expect(deck.presentationState.returningNoteIDs == [id])
        for _ in 0..<100 where contacts.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(contacts == [id])
        #expect(deck.presentationState.returningNoteIDs.isEmpty)
    }

    @Test("Auto-hide waits for the last returning sheet and respects re-entry")
    @MainActor
    func deferReturnCollapse() async throws {
        let deck = DeckStateMachine(restStyle: .pill, fanCollapseDelay: .milliseconds(15))
        for reenter in [false, true] {
            deck.pointerEnteredDeck()
            deck.setReceivingPaper(true)
            deck.pointerExitedDeck()
            try await Task.sleep(for: .milliseconds(100))
            #expect(deck.phase == .fanned)
            if reenter { deck.pointerEnteredDeck() }
            deck.setReceivingPaper(false)
            #expect(deck.phase == (reenter ? .fanned : .rest))
        }
    }

    @Test("A clipped row can return along the scroll viewport without an overflow button")
    func offscreenDestinations() {
        for edge in [DeckEdge.left, .right, .bottom] {
            let layout = DeckFoldLayout(progress: 1, count: 12, showAll: true, edge: edge,
                                        scale: 1.8, canvasLength: 720, tabLimit: 12)
            #expect(layout.sheet(11).isEmpty)
            let last = layout.scrollDestination(11, offset: 0)
            let first = layout.scrollDestination(0, offset: 900)
            #expect(!first.isEmpty && !last.isEmpty)
            #expect(abs(last.maxY - layout.viewportEnd) < 0.001)
            #expect(first.minY < last.minY && first.minY >= 0)
        }
    }

    @Test("Reversing the clip edge, reordering a row or detaching it again retires only obsolete return overlays",
          .deckDisplay, .deckMotion)
    @MainActor
    func invalidatedReturnTargets() async throws {
        let (settings, clearSettings) = try makeTestSettings()
        defer { clearSettings() }
        settings.deckEdge = .left
        settings.deckRestStyle = .pill
        let store = WorkspaceStore(backend: MockNoteBackend(), metadataStore: InMemoryMetadataStore())
        await store.refreshPermission()
        await store.loadFolders()
        await store.switchWorkspace(to: MockNoteBackend.sampleWorkspaceFolderID)
        let id = try #require(store.notes.first?.id)
        let other = try #require(store.notes.dropFirst().first?.id)
        let theme = ThemeManager()
        let deck = DeckController(workspaceStore: store, themeManager: theme, appSettings: settings)
        let manager = FloatingWindowManager(workspaceStore: store, themeManager: theme, appSettings: settings)
        deck.connectFloatingWindows(manager)
        defer { manager.closeAllFloatingNotes(); deck.teardown() }
        deck.show()

        func closeWindow(_ note: NoteID) throws -> NSWindow {
            manager.openFloatingNote(id: note)
            let before = Set(NSApp.windows)
            manager.closeFloatingNote(id: note, animated: true)
            return try #require(NSApp.windows.first {
                $0.isVisible && $0.ignoresMouseEvents && !before.contains($0)
                    && $0.contentView?.layer?.animation(forKey: "paperContact") != nil
            })
        }

        let clip = try closeWindow(id)
        settings.deckEdge = .right
        deck.show()
        #expect(!clip.isVisible)
        #expect(deck.presentationState.returningNoteIDs.isEmpty)
        settings.deckRestStyle = .alwaysOpen
        deck.stateMachine.pointerEnteredDeck()
        deck.show()
        let moving = try closeWindow(id)
        let stationary = try closeWindow(other)
        store.reorderNote(id: id, toIndex: 2)
        store.reorderNote(id: other, toIndex: 1)
        try await Task.sleep(for: .milliseconds(65))
        #expect(!moving.isVisible)
        #expect(stationary.isVisible)
        manager.openFloatingNote(id: other)
        #expect(!stationary.isVisible)
        #expect(deck.presentationState.returningNoteIDs.isEmpty)
        #expect(deck.presentationState.floatingNoteIDs == [other])

        deck.openNote(id)
        deck.stateMachine.collapseToFan()
        deck.show()
        #expect(deck.presentationState.isReturningTab)
        manager.openFloatingNote(id: id)
        #expect(!deck.presentationState.isReturningTab)
        #expect(deck.presentationState.landing == nil)
    }

    @Test("A detached middle sheet is translucent through the stack until its paper returns",
          .deckDisplay, .deckMotion, .deckTransparency)
    @MainActor
    func detachedSheetOpacity() async throws {
        let (settings, clearSettings) = try makeTestSettings()
        defer { clearSettings() }
        settings.deckEdge = .right
        settings.deckRestStyle = .alwaysOpen
        let store = WorkspaceStore(backend: MockNoteBackend(), metadataStore: InMemoryMetadataStore())
        await store.refreshPermission()
        await store.loadFolders()
        await store.switchWorkspace(to: MockNoteBackend.sampleWorkspaceFolderID)
        let id = try #require(store.notes.dropFirst().first?.id)
        let theme = ThemeManager()
        let deck = DeckController(workspaceStore: store, themeManager: theme, appSettings: settings)
        let manager = FloatingWindowManager(workspaceStore: store, themeManager: theme, appSettings: settings)
        deck.connectFloatingWindows(manager)
        defer { manager.closeAllFloatingNotes(); deck.teardown() }
        deck.show()
        let panel = try #require(deck.panel)
        panel.contentView?.layoutSubtreeIfNeeded()
        let row = try #require(deck.paperSlot(for: id))
        let point = CGPoint(x: row.midX, y: row.midY)
        func alpha() throws -> CGFloat {
            let page = try #require(PaperSnapshot.capture(panel))
            let image = NSBitmapImageRep(cgImage: page.image)
            let x = Int((point.x - page.frame.minX) * CGFloat(image.pixelsWide) / page.frame.width)
            let y = Int((page.frame.maxY - point.y) * CGFloat(image.pixelsHigh) / page.frame.height)
            return try #require(image.colorAt(x: x, y: y)).alphaComponent
        }

        func findTab(in view: NSView?) -> DeckTabDragNSView? {
            guard let view else { return nil }
            if let tab = view as? DeckTabDragNSView, tab.noteID == id, !tab.isPreview { return tab }
            for child in view.subviews {
                if let tab = findTab(in: child) { return tab }
            }
            return nil
        }

        for drop in [false, true] {
            if drop {
                let tab = try #require(findTab(in: panel.contentView))
                let dragging = try #require(tab.onDragStateChanged)
                let detach = try #require(tab.onDetachToFloating)
                dragging(true)
                try #require(await Self.waitUntil(timeout: .seconds(2)) {
                    (0.55...0.85).contains((try? alpha()) ?? 0)
                })
                let lifted = try alpha()
                #expect((0.55...0.85).contains(lifted))
                let screen = try #require(panel.screen).visibleFrame
                detach(CGPoint(x: screen.midX, y: screen.midY))
                dragging(false)
                let contiguous = await Self.waitUntil(timeout: .seconds(2)) {
                    #expect(abs(((try? alpha()) ?? 0) - lifted) < 0.08)
                    return deck.presentationState.floatingNoteIDs.contains(id)
                }
                #expect(contiguous)
            } else {
                manager.openFloatingNote(id: id)
            }
            try #require(await Self.waitUntil(timeout: .seconds(2)) {
                deck.presentationState.floatingNoteIDs.contains(id) && (0.55...0.85).contains((try? alpha()) ?? 0)
            })
            let detached = try alpha()
            #expect((0.55...0.85).contains(detached))
            if drop {
                let window = try #require(NSApp.windows.compactMap { $0 as? FloatingNotePanel }.first {
                    $0.isVisible && $0.delegate === manager
                })
                window.onPaperMove?(point)
                #expect(window.onPaperDrop?(point, window.frame) == true)
            } else {
                // Recompose the moving workspace rows at their starting positions.
                // A whole-rail snapshot alone would hide a double-painted tab.
                let face = try #require(WorkspaceTurn.Face(panel: panel, edge: .right,
                                                           scale: settings.deckScale, fanned: true))
                #expect(face.pieces.count >= store.notes.count)
                let root = CALayer()
                root.bounds = CGRect(origin: .zero, size: panel.frame.size)
                root.sublayers = face.pieces
                let pixel = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                pixel.translateBy(x: panel.frame.minX - point.x, y: panel.frame.minY - point.y)
                root.render(in: pixel)
                let image = NSBitmapImageRep(cgImage: try #require(pixel.makeImage()))
                let moving = try #require(image.colorAt(x: 0, y: 0)).alphaComponent
                #expect(abs(moving - detached) < 0.08)
                manager.closeFloatingNote(id: id, animated: true)
            }
            #expect(deck.presentationState.floatingNoteIDs.isEmpty)
            #expect(deck.presentationState.returningNoteIDs == [id])
            #expect(try alpha() < 0.85)
            #expect(await Self.waitUntil(timeout: .seconds(2)) {
                deck.presentationState.returningNoteIDs.isEmpty && ((try? alpha()) ?? 0) > 0.98
            })
        }
    }

    @Test("A floating page stays proportional and disappears behind its own slip on all edges")
    func floatingClipTrajectory() {
        let page = CGRect(x: -960, y: 320, width: 316, height: 356)
        for edge in DeckEdge.allCases {
            for scale: CGFloat in [0.7, 1, 1.8] {
                let slot = edge == .bottom
                    ? CGRect(x: -320, y: 80, width: 46 * scale, height: 18 * scale)
                    : CGRect(x: edge == .left ? -1600 : -18 * scale, y: 180,
                             width: 18 * scale, height: 46 * scale)
                let placement = DeckSheetPlacement(edge: edge, scale: scale, slot: slot, row: nil, rail: slot)
                let route = DeckCompactReturn(page: page, placement: placement, target: .clip)
                #expect(route.pose(at: 0).frame == page)
                var previous = page
                for i in 1...36 {
                    let frame = route.pose(at: CGFloat(i) / 36).frame
                    #expect(frame.width <= previous.width && frame.height <= previous.height)
                    #expect(abs(frame.width / page.width - frame.height / page.height) < 0.0001)
                    previous = frame
                }
                let contact = route.pose(at: 0.85)
                #expect(contact.frame.intersects(slot) && contact.angle == 0)
                let canvas = placement.canvas(covering: page, floating: true)
                let end = route.pose(at: 1).frame
                #expect(contact.frame.size == end.size && contact.frame != end)
                #expect(!end.intersection(canvas).isEmpty)
                #expect(slot.contains(end.intersection(canvas)))
            }
        }
    }

    @Test("A folded-away floating note shrinks to a single card and slips behind the overflow chevron")
    func overflowReturnGeometry() {
        let page = CGRect(x: -680, y: 150, width: 395, height: 432)
        for edge in DeckEdge.allCases {
            for scale: CGFloat in [0.7, 1, 1.8] {
                let unit = DeckOverflowLayout.unit(scale)
                let slot = CGRect(x: edge == .left ? -1400 : -54, y: 86,
                                  width: (edge == .bottom ? 15 : 26) * unit,
                                  height: (edge == .bottom ? 26 : 15) * unit)
                let placement = DeckSheetPlacement(edge: edge, scale: scale, slot: slot, row: nil, rail: slot)
                let route = DeckCompactReturn(page: page, placement: placement, target: .overflow)
                #expect(route.pose(at: 0).frame == page)
                let arrival = route.pose(at: 0.82).frame
                let contact = route.pose(at: 0.85).frame
                let end = route.pose(at: 1).frame
                #expect(slot.contains(end))
                #expect(!slot.contains(contact) && slot.intersects(contact))
                #expect(arrival.intersection(slot).width < contact.intersection(slot).width)
                #expect(abs(end.midX - slot.midX) < 0.01 && abs(end.midY - slot.midY) < 0.01)
                #expect(abs(contact.width - end.width) < 0.01 && abs(contact.height - end.height) < 0.01)
            }
        }
    }

    @Test("Partial rows keep their original top or leading edge, including offscreen paper")
    func fullPaperBehindViewport() {
        for edge in DeckEdge.allCases {
            for scale: CGFloat in [0.7, 1, 1.8] {
                let bottom = edge == .bottom
                let row = CGRect(x: -420, y: 44, width: (bottom ? 110 : 34) * scale,
                                 height: (bottom ? 35 : 62) * scale)
                let slot = row.divided(atDistance: 18 * scale, from: bottom ? .minXEdge : .maxYEdge).remainder
                let placement = DeckSheetPlacement(edge: edge, scale: scale, slot: slot, row: row, rail: row)
                let home = placement.docked
                #expect(home.contains(slot.insetBy(dx: 0.1, dy: 0.1)))
                #expect(abs((bottom ? home.minX - row.minX : home.maxY - row.maxY)) < 0.001)
                let area = row.insetBy(dx: -400, dy: -400)
                #expect(placement.occlusions(in: area).count == 2)
                #expect(placement.occlusions(in: area).allSatisfy { !$0.intersects(slot.insetBy(dx: 0.1, dy: 0.1)) })
                let clip = DeckSheetPlacement(edge: edge, scale: scale, slot: slot, row: nil, rail: row)
                #expect(clip.docked.size == home.size)
                #expect(clip.docked.intersection(row).width < 0.001 || clip.docked.intersection(row).height < 0.001)
            }
        }
    }

    @Test("The receiving paper uses the dock edge even when the hit view still has an old inset")
    func receivingStripAnchor() {
        let rail = CGRect(x: -416, y: 210, width: 56, height: 436)
        let strip = CGRect(x: -461, y: 610, width: 39, height: 62)
        let right = DeckTabRoute.receivingStrip(strip, in: rail, edge: .right, depth: 34.5)
        let left = DeckTabRoute.receivingStrip(strip, in: rail, edge: .left, depth: 34.5)
        #expect(right == CGRect(x: -394.5, y: 610, width: 34.5, height: 36))
        #expect(left == CGRect(x: -416, y: 610, width: 34.5, height: 36))
        let shelf = CGRect(x: -420, y: 60, width: 430, height: 56)
        let bottom = DeckTabRoute.receivingStrip(CGRect(x: -450, y: 425, width: 110, height: 39),
                                                 in: shelf, edge: .bottom, depth: 35)
        #expect(bottom == CGRect(x: -420, y: 60, width: 80, height: 35))
        #expect(DeckTabRoute.receivingStrip(strip.offsetBy(dx: 0, dy: 120), in: rail,
                                            edge: .right, depth: 34.5).isNull)
    }

    @Test("Closing from any offset reaches hover size before sliding beyond the bezel")
    func tabReturnBounds() {
        let page = CGRect(x: 100, y: 96, width: 394, height: 434)
        for edge in [DeckEdge.left, .right, .bottom] {
            for offset: CGFloat in [-180, 0, 36, 380, 720] {
                let strip = edge == .bottom ? CGRect(x: page.minX + offset, y: 80, width: 110, height: 35)
                    : CGRect(x: edge == .left ? 94 : 465, y: page.minY + offset, width: 35, height: 62)
                let placement = DeckSheetPlacement(edge: edge, scale: 1, slot: strip, row: strip, rail: strip)
                let travel = page.union(placement.lifted).union(placement.docked).insetBy(dx: -0.001, dy: -0.001)
                for i in 0...60 {
                    let frame = placement.returning(from: page, floating: false, at: CGFloat(i) / 60).frame
                    #expect(travel.contains(frame))
                    if i >= 33 { #expect(frame.size == placement.docked.size) }
                    if i <= 12 {
                        #expect(abs(frame.width / page.width - frame.height / page.height) < 0.0001)
                    }
                }
            }
        }
    }

    @Test("Reversing an opening starts at the visible page and preserves the hidden tail")
    func interruptTabOpening() {
        let page = CGRect(x: 800, y: 40, width: 394, height: 434)
        for edge in [DeckEdge.left, .right, .bottom] {
            let slot = edge == .bottom ? CGRect(x: 1080, y: 30, width: 110, height: 34)
                : CGRect(x: edge == .left ? 780 : 1180, y: 280, width: 34, height: 62)
            let preview = slot.insetBy(dx: -54, dy: -35)
            let partial = DeckTabRoute(start: preview, end: page, edge: edge).frame(at: 0.26)
            let closing = DeckSheetPlacement(edge: edge, scale: 1, slot: slot, row: slot, rail: slot)
            #expect(closing.returning(from: partial, floating: false, at: 0).frame == partial)
            #expect(closing.returning(from: partial, floating: false, at: 0.5).frame.width < partial.width)
            #expect(closing.returning(from: partial, floating: false, at: 1).frame == closing.docked)
        }
    }

    @Test("A returning paper keeps both endpoints when AppKit constrains its overlay below the menu bar",
          .deckDisplay)
    @MainActor
    func constrainedReturnOverlay() throws {
        let screen = try #require(NSScreen.screens.first).visibleFrame
        let source = NSWindow(
            contentRect: CGRect(x: screen.midX - 130, y: screen.maxY - 230, width: 260, height: 220),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        source.isReleasedWhenClosed = false
        defer { source.close() }
        let existing = Set(NSApp.windows)
        let target = CGRect(x: screen.maxX - 39, y: screen.midY, width: 39, height: 62)
        let placement = DeckSheetPlacement(edge: .right, scale: 1, slot: target, row: target, rail: target)
        let note = WorkspaceNote(summary: try #require(MockNoteBackend.defaultSampleNotes().first).summary,
                                 uiState: NoteUIState())
        let transition = DeckTabTransition(direction: .close(placement, floating: true), source: target,
            edge: .right, scale: 1, tokens: ThemeManager().deckPaper(for: note.color, scheme: .light),
            note: note, lifted: false, last: false)
        let flight = NotePaperFlight.putAway(source, to: transition, deckLevel: .statusBar)
        defer { flight?.finish() }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            #expect(flight == nil)
            return
        }
        let overlay = try #require(NSApp.windows.first {
            !existing.contains($0) && $0.ignoresMouseEvents && $0.isVisible
        })
        #expect(overlay.level > .statusBar)
        let carrier = try #require(overlay.contentView?.layer?.sublayers?.first)
        let path = try #require(carrier.animation(forKey: "position") as? CAKeyframeAnimation)
        let centers = try #require(path.values as? [NSValue])
        let first = try #require(centers.first).pointValue
        let last = try #require(centers.last).pointValue
        let paper = FloatingWindowGeometry.paperRect(in: source.frame)
        #expect(overlay.convertPoint(toScreen: first) == CGPoint(x: paper.maxX, y: paper.midY))
        #expect(overlay.convertPoint(toScreen: last) == CGPoint(x: placement.docked.maxX, y: placement.docked.midY))
        flight?.finish()

        // An interrupted tear-off can be nowhere near the backing window.
        let partial = CGRect(x: screen.midX - 310, y: screen.midY - 90, width: 142, height: 155)
        let snapshot = try #require(PaperSnapshot.capture(source))
        let interrupted = PaperSnapshot(image: snapshot.image, frame: partial)
        let reverse = try #require(NotePaperFlight.putAway(source, to: transition, interrupted: interrupted,
                                                          deckLevel: .floating))
        defer { reverse.finish() }
        let handoff = try #require(NSApp.windows.first {
            !existing.contains($0) && $0.ignoresMouseEvents && $0.isVisible
        })
        let sheet = try #require(handoff.contentView?.layer?.sublayers?.first)
        let position = try #require((sheet.animation(forKey: "position") as? CAKeyframeAnimation)?.values?.first as? NSValue)
        let size = try #require((sheet.animation(forKey: "bounds.size") as? CAKeyframeAnimation)?.values?.first as? NSValue)
        #expect(handoff.convertPoint(toScreen: position.pointValue) == CGPoint(x: partial.maxX, y: partial.midY))
        #expect(size.sizeValue == partial.size)
    }

    @Test("A switch uses the docked edge, and a failed or repeated switch stays put", .deckDisplay, .deckMotion,
          arguments: DeckEdge.allCases, [0.7, 1.0, 1.8])
    @MainActor
    func workspaceTurn(edge: DeckEdge, scale: Double) async throws {
        let (settings, clearSettings) = try makeTestSettings()
        defer { clearSettings() }
        settings.deckScale = scale
        settings.deckEdge = edge
        settings.deckRestStyle = .alwaysOpen
        let store = WorkspaceStore(backend: MockNoteBackend(), metadataStore: InMemoryMetadataStore())
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let deck = DeckController(workspaceStore: store, themeManager: ThemeManager(), appSettings: settings)
        defer { deck.teardown() }
        let previous = Set(NSApp.windows)
        let panel = try Self.showWithScriptedHover(deck)
        let root = try #require(panel.contentView)
        root.layoutSubtreeIfNeeded()
        func surface() -> NSWindow? {
            NSApp.windows.first {
                !previous.contains($0) && $0.isVisible && $0.ignoresMouseEvents &&
                    $0.contentView?.layer?.sublayers?.contains { $0.name == "departure-0" } == true
            }
        }
        let visible = try #require(NSScreen.screens.first?.visibleFrame)
        let original = DeckGeometry.panelFrame(
            for: .fanned, edge: edge, restStyle: .alwaysOpen, scale: scale, noteCount: store.notes.count,
            isShowingAllTabs: false, tabLimit: settings.deckTabLimit, position: settings.deckPosition, visibleFrame: visible
        )
        try #require(await Self.waitUntil { panel.frame == original })
        let home = try #require(store.activeFolderID)
        for target in [home, NoteFolderID("mock://missing")] {
            await store.switchWorkspace(to: target)
            #expect(store.activeFolderID == home)
            #expect(root.alphaValue == 1 && surface() == nil)
        }
        let prepare = store.onWillSwitchWorkspace
        var frozen: NSWindow?
        var cover: CALayer?
        store.onWillSwitchWorkspace = {
            #expect(deck.presentationState.hoveredTabNoteID == nil)
            #expect(panel.frame == original)
            prepare?()
            // A resize or SwiftUI update can flush before the next observer pass.
            frozen = NSApp.windows.first {
                !previous.contains($0) && $0.isVisible && $0.ignoresMouseEvents &&
                    $0.contentView?.layer?.sublayers?.isEmpty == false
            }
            #expect(root.alphaValue == 0 && frozen != nil)
            // Check presentation as well as the requested state. A window
            // resize can precede the next implicit Core Animation commit.
            cover = frozen?.contentView?.layer?.sublayers?.first
            #expect(root.layer?.presentation()?.opacity == 0)
            #expect(cover?.presentation()?.contents != nil)
            #expect(cover?.presentation()?.opacity == 1)
            if let image = cover?.presentation() {
                #expect(frozen?.convertToScreen(image.frame) == original)
            }
            #expect(store.activeFolderID == home)
        }
        await store.switchWorkspace(to: MockNoteBackend.sampleWorkFolderID)
        store.onWillSwitchWorkspace = prepare
        let deadline = ContinuousClock.now + .seconds(1)
        while surface() == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(8))
        }
        let canvas = try #require(surface())
        #expect(frozen === canvas)
        #expect(canvas.frame.contains(original.union(panel.frame)))
        #expect(root.alphaValue == 0 && deck.stateMachine.isTransferring)
        let layers = try #require(canvas.contentView?.layer?.sublayers)
        #expect(layers.last === cover)
        #expect(cover?.opacity == 0)
        #expect(canvas.contentView?.layer?.presentation()?.sublayers?.isEmpty == false)
        func motion(_ name: String) throws -> CAKeyframeAnimation {
            let layer = try #require(layers.first { $0.name == name })
            return try #require(layer.animation(forKey: "workspace") as? CAKeyframeAnimation)
        }
        // Compare the actual first layer images, including the translucent
        // edges, footer and gaps. A second rendering can change the glyphs
        // even when every layer has the right bounds and opacity.
        let still = try #require(cover)
        try Self.checkWorkspaceHandoff(still, layers: layers)
        #expect(!deck.presentationState.capturingWorkspace)
        let shadows = try #require(layers.first { $0.name == "workspace-shadows" })
        #expect(layers.first === shadows)
        // Both sheets keep a shadow throughout the crossing. They share
        // the exact trajectory of their own paper, without additive opacity.
        for name in ["departure-0", "departure-1", "arrival-0"] {
            let layer = try #require(layers.first { $0.name == name })
            let cast = try #require(shadows.sublayers?.first { $0.name == name })
            let movement = try motion(name)
            let following = try #require(cast.animation(forKey: "workspace") as? CAKeyframeAnimation)
            #expect(cast.frame == layer.frame)
            #expect(cast.contents != nil && cast.opacity == 1)
            #expect((cast.compositingFilter as? CIFilter)?.name == "CIMaximumCompositing")
            #expect(following.keyPath == movement.keyPath)
            #expect(following.beginTime == movement.beginTime && following.duration == movement.duration)
            #expect((following.values as? [CGFloat]) == (movement.values as? [CGFloat]))
            #expect(layer.shadowOpacity == 0)
            #expect(layer.animationKeys() == ["workspace"] && cast.animationKeys() == ["workspace"])
        }
        let old = try motion("departure-0"), next = try motion("arrival-0")
        #expect(old.keyPath == (edge == .bottom ? "position.y" : "position.x"))
        #expect(old.keyPath == next.keyPath)
        #expect(try motion("departure-1").beginTime > old.beginTime)
        // The lower sheet is nearly seated before the visible sheet clears
        // the edge. It can never cover the outgoing title during the lift.
        #expect(layers.dropFirst().first?.name == "arrival-0")
        #expect(next.beginTime > old.beginTime)
        #expect(next.beginTime + next.duration * 0.73 <= old.beginTime + old.duration)
        let exit = try #require(old.values as? [CGFloat])
        let entry = try #require(next.values as? [CGFloat])
        #expect((exit[1] < exit[0]) == (edge == .right))
        #expect((exit[2] > exit[0]) == (edge == .right))
        #expect((entry[2] < entry[0]) == (edge == .right))
        // Interrupt the exit before the work folder comes into view. Reuse
        // the actual paper instead of flashing the not-yet-arrived folder.
        let outgoing = try #require(layers.first { $0.name == "departure-0" })
        let outgoingCast = try #require(shadows.sublayers?.first { $0.name == "departure-0" })
        await store.switchWorkspace(to: home)
        #expect(canvas.isVisible && root.alphaValue == 0)
        #expect(canvas.contentView?.layer?.sublayers?.contains(outgoing) == true)
        let limit = ContinuousClock.now + .seconds(1)
        while outgoing.animation(forKey: "workspace") == nil && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(8))
        }
        #expect(outgoing.animation(forKey: "workspace") != nil)
        #expect(outgoingCast.superlayer === shadows)
        #expect(outgoingCast.position == outgoing.position)
        #expect(outgoingCast.animation(forKey: "workspace")?.beginTime == outgoing.animation(forKey: "workspace")?.beginTime)
        panel.onInterruptTransfer?()
        #expect(root.alphaValue == 1 && !deck.stateMachine.isTransferring)
        #expect(!canvas.isVisible && canvas.contentView?.layer?.sublayers?.isEmpty != false)
        #expect(!deck.presentationState.capturingWorkspace)
        #expect(root.layer?.presentation()?.opacity == 1)
        #expect(store.activeFolderID == home)
    }

    @MainActor
    private static func checkWorkspaceHandoff(_ still: CALayer, layers: [CALayer]) throws {
        let scale = still.contentsScale
        let width = Int((still.bounds.width * scale).rounded())
        let height = Int((still.bounds.height * scale).rounded())
        func pixels(_ strips: [CALayer]) throws -> Data {
            let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                                 bytesPerRow: 4 * width, space: CGColorSpaceCreateDeviceRGB(),
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.scaleBy(x: scale, y: scale)
            for layer in strips {
                context.saveGState()
                context.translateBy(x: layer.frame.minX - still.frame.minX, y: layer.frame.minY - still.frame.minY)
                layer.render(in: context)
                context.restoreGState()
            }
            return Data(bytes: try #require(context.data), count: 4 * width * height)
        }
        let reference = CALayer()
        reference.frame = still.frame
        reference.contents = still.contents
        reference.contentsScale = scale
        let shadows = try #require(layers.first { $0.name == "workspace-shadows" })
        let casts = try #require(shadows.sublayers?.filter { $0.name?.hasPrefix("departure-") == true })
        let outgoing = layers.filter { $0 !== still && $0 !== shadows &&
            ($0.name?.hasPrefix("departure-") == true || $0.animation(forKey: "workspace") == nil)
        }
        let original = try pixels([reference])
        let assembled = try pixels(casts + outgoing)
        let samePixels = assembled == original
        #expect(samePixels)
        let shadowPixels = try pixels(casts)
        #expect(shadowPixels.contains { $0 != 0 })
    }

    @Test("A menu dismissal during hover retraction keeps the full preview on the first moving frame",
          .deckDisplay, .deckMotion,
          arguments: DeckEdge.allCases)
    @MainActor
    func workspaceDuringPreviewRetraction(edge: DeckEdge) async throws {
        try await checkPreviewTurn(edge: edge, retract: true)
    }

    @Test("A workspace switch carries the entire active preview at its screen position",
          .deckDisplay, .deckMotion, arguments: DeckEdge.allCases)
    @MainActor
    func workspaceDuringActivePreview(edge: DeckEdge) async throws {
        try await checkPreviewTurn(edge: edge, retract: false)
    }

    @MainActor
    private func checkPreviewTurn(edge: DeckEdge, retract: Bool) async throws {
        let (settings, clearSettings) = try makeTestSettings()
        defer { clearSettings() }
        settings.deckEdge = edge
        settings.deckRestStyle = .alwaysOpen
        let store = WorkspaceStore(backend: MockNoteBackend(), metadataStore: InMemoryMetadataStore())
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let deck = DeckController(workspaceStore: store, themeManager: ThemeManager(), appSettings: settings)
        defer { deck.teardown() }
        let previous = Set(NSApp.windows)
        let panel = try Self.showWithScriptedHover(deck)
        let narrow = panel.frame.size
        deck.stateMachine.pointerEnteredDeck()
        deck.presentationState.hoveredTabNoteID = try #require(store.notes.first).id
        try #require(await Self.waitUntil { panel.frame.size != narrow })
        let wide = panel.frame
        if retract {
            deck.presentationState.hoveredTabNoteID = nil
            try await Task.sleep(for: .milliseconds(35))
        }
        try #require((deck.presentationState.hoveredTabNoteID == nil) == retract)
        try #require(panel.frame == wide)
        await store.switchWorkspace(to: MockNoteBackend.sampleWorkFolderID)
        func surface() -> NSWindow? {
            NSApp.windows.first {
                !previous.contains($0) && $0.isVisible && $0.ignoresMouseEvents
                    && $0.contentView?.layer?.sublayers?.contains { $0.name == "departure-0" } == true
            }
        }
        try #require(await Self.waitUntil { surface() != nil })
        let canvas = try #require(surface())
        let layers = try #require(canvas.contentView?.layer?.sublayers)
        let papers = layers.filter { $0.name?.hasPrefix("departure-") == true }
        #expect(papers.count == 1)
        #expect(papers.first?.bounds.size == wide.size)
        let still = try #require(layers.first { $0.name == "workspace-still" })
        #expect(canvas.convertToScreen(still.frame) == wide)
        try Self.checkWorkspaceHandoff(still, layers: layers)
    }

    @Test("A slow workspace read outlives menu dismissal without folding the old rail", .deckDisplay)
    @MainActor
    func slowWorkspaceChange() async throws {
        let (settings, clearSettings) = try makeTestSettings()
        defer { clearSettings() }
        settings.deckRestStyle = .pill
        let next = MockNoteBackend.sampleWorkFolderID
        let (waiting, gate) = AsyncStream<Void>.makeStream()
        defer { gate.finish() }
        let backend = MockNoteBackend(beforeSummaryDelivery: { id in
            if id == next { for await _ in waiting { break } }
        })
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let state = DeckStateMachine(restStyle: .pill, fanCollapseDelay: .milliseconds(55))
        let deck = DeckController(workspaceStore: store, themeManager: ThemeManager(), appSettings: settings,
                                  stateMachine: state)
        defer { deck.teardown() }
        deck.show()
        state.pointerEnteredDeck()
        state.setContextMenuOpen(true)
        state.pointerExitedDeck()
        state.setContextMenuOpen(false)
        let existing = Set(NSApp.windows)
        let pending = Task { await store.switchWorkspace(to: next) }
        try await Task.sleep(for: .milliseconds(160))
        #expect(store.isSwitchingWorkspace && state.phase == .fanned)
        // A test of only the moving layers misses the gap before WindowServer
        // starts compositing a newly ordered window. It must already be in
        // place while the visible deck is still presenting the old folder.
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let panel = try #require(existing.first { $0 is DeckPanel && $0.isVisible })
            let canvas = try #require(NSApp.windows.first {
                !existing.contains($0) && $0.isVisible && $0.ignoresMouseEvents && $0.frame.contains(panel.frame)
            })
            #expect(canvas.contentView?.layer?.sublayers?.isEmpty != false)
            #expect(panel.contentView?.alphaValue == 1)
            let mount = store.onWillSwitchWorkspace
            store.onWillSwitchWorkspace = {
                mount?()
                #expect(canvas.contentView?.layer?.sublayers?.first?.name == "workspace-still")
                #expect(panel.contentView?.alphaValue == 0)
            }
        }
        gate.finish()
        await pending.value
        #expect(!store.isSwitchingWorkspace && store.activeFolderID == next)
        let limit = ContinuousClock.now + .seconds(2)
        while !state.phase.isRest && ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(15)) }
        #expect(state.phase.isRest && !state.isTransferring)
    }

    @Test("Side controls mirror the visible paper gaps, keeping the bottom shelf and hit areas intact")
    func sideControlSpacing() {
        for scale: CGFloat in [0.7, 0.85, 1, 1.25, 1.5, 1.8] {
            let layout = DeckGeometry.Controls(scale: scale, bottom: false)
            let grip = DeckGeometry.gripHeight(scale: scale)
            let pad = DeckGeometry.padSize(scale: scale)
            let height = DeckGeometry.Controls.capsule.height * layout.unit
            #expect(layout.menuSize.height == height)
            #expect(layout.menuSize.width == DeckGeometry.Controls.capsule.width * layout.unit)
            #expect(layout.depth > layout.menuSize.width / 2)
            #expect(layout.depth + layout.menuSize.width / 2 <= pad.width)
            #expect(layout.menuHit == max(18, 20 * scale))
            #expect(abs(layout.menuHit / 2 + layout.afterMenu - grip / 2) < 0.01)

            let inset = DeckGeometry.stackInset(bottom: false) * scale
            #expect(layout.inwardOffset > 0 && layout.inwardOffset < inset)
            #expect(layout.inwardOffset < layout.beforeMenu)
            let upper = (grip - height) / 2 + inset - layout.inwardOffset
            let paper = DeckPadLift.fromPad(in: CGRect(origin: .zero, size: pad), scale: scale, edge: .left)
            let stackEnd = pad.height / 2 + paper.size.height / 2 + 3 * scale
            let lower = pad.height - stackEnd + layout.beforeMenu - layout.inwardOffset + (layout.menuHit - height) / 2
            #expect(abs(upper - inset) <= 0.5)
            #expect(abs(upper - lower) < 0.01)
            if scale == 1 {
                #expect(upper == 16)
                #expect(layout.depth - layout.menuSize.width / 2 == 7)
            }
            let bottom = DeckGeometry.Controls(scale: scale, bottom: true)
            #expect(bottom.inwardOffset == 0)
            #expect(bottom.menuLength == max(18, 20 * scale) + 8 * scale)
            #expect(bottom.menuSize == CGSize(width: 26 * scale, height: 14 * scale))
        }
    }

    @Test("A hover captured during unfolding resumes after layout and only for the current strip")
    @MainActor
    func hoverAfterUnfold() async throws {
        let hover = DeckTabHover()
        let first = DeckTabHover.Target(id: NoteID("first"), isPreview: false)
        let next = DeckTabHover.Target(id: NoteID("next"), isPreview: false)
        var shown: [NoteID] = []

        // Resizing from inside the opacity change animates the whole rail by
        // the difference between its narrow and wide window bounds.
        hover.track(first)
        hover.resume { shown.append($0.id) }
        #expect(shown.isEmpty)
        hover.track(next)
        hover.resume { shown.append($0.id) }
        hover.track(nil)
        // Returning to the same ID must not revive the cancelled request.
        hover.track(first)
        hover.resume { target in
            hover.enter(target, active: nil, canSwitch: { true },
                        show: { if let id = $0 { shown.append(id) } }, prefetch: { _ in })
        }
        #expect(shown.isEmpty)
        try #require(await Self.waitUntil { !shown.isEmpty })
        #expect(shown == [first.id])
        hover.track(nil)
    }

    @Test("Skimming neighbouring strips retains the lifted paper and prefetches only the final stop")
    @MainActor
    func hoverAcrossSeams() async throws {
        let hover = DeckTabHover()
        let first = DeckTabHover.Target(id: NoteID("first"), isPreview: false)
        let second = DeckTabHover.Target(id: NoteID("second"), isPreview: false)
        let third = DeckTabHover.Target(id: NoteID("third"), isPreview: false)
        var active: NoteID?
        var changes: [NoteID?] = []
        var reads: [NoteID] = []
        func show(_ id: NoteID?) {
            if id != active { changes.append(id) }
            active = id
        }
        func enter(_ target: DeckTabHover.Target) {
            hover.enter(target, active: active, canSwitch: { true }, show: show, prefetch: { reads.append($0) })
        }
        enter(first)
        #expect(active == first.id)
        for _ in 0..<20 {
            hover.leave(first, show: show)
            enter(second)
            enter(first)
            hover.leave(second, show: show)
        }
        // Enter the extended part, receiving a late exit from its narrow strip.
        let paper = DeckTabHover.Target(id: first.id, isPreview: true)
        enter(paper)
        hover.leave(first, show: show)
        #expect(hover.target == paper)
        hover.leave(paper, show: show)
        enter(second)
        enter(third)
        hover.leave(second, show: show)
        #expect(changes == [first.id])
        try #require(await Self.waitUntil { !reads.isEmpty })
        #expect(changes == [first.id, third.id])
        #expect(reads == [third.id])
        hover.leave(third, show: show)
        #expect(await Self.waitUntil { active == nil })
    }

    @Test("A pending preview cannot reopen after an exit, a drag or a fold")
    @MainActor
    func hoverInterrupted() async throws {
        let hover = DeckTabHover()
        let next = DeckTabHover.Target(id: NoteID("next"), isPreview: false)
        var checked = false
        var shown: [NoteID?] = []
        var reads: [NoteID] = []
        func schedule(_ canSwitch: @escaping () -> Bool) {
            hover.enter(next, active: NoteID("current"), canSwitch: canSwitch,
                        show: { shown.append($0) }, prefetch: { reads.append($0) })
        }
        schedule { true }
        hover.leave(next, show: { shown.append($0) })
        schedule { true }
        hover.track(nil)
        schedule {
            checked = true
            return false
        }
        try #require(await Self.waitUntil { checked })
        #expect(shown.isEmpty && reads.isEmpty)
    }

    @Test("Only the directly hovered control is drawn and both hit targets remain live", .deckDisplay,
          arguments: DeckEdge.allCases)
    @MainActor
    func controlRegions(edge: DeckEdge) async throws {
        let (settings, clearSettings) = try makeTestSettings()
        defer { clearSettings() }
        settings.deckScale = 1
        settings.deckEdge = edge
        settings.deckRestStyle = .alwaysOpen
        let store = WorkspaceStore(backend: MockNoteBackend(), metadataStore: InMemoryMetadataStore())
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let deck = DeckController(workspaceStore: store, themeManager: ThemeManager(), appSettings: settings)
        defer { deck.teardown() }
        let panel = try Self.showWithScriptedHover(deck)
        deck.stateMachine.pointerEnteredDeck()
        let root = try #require(panel.contentView)
        root.layoutSubtreeIfNeeded()
        func regions(in view: NSView) -> [DeckControlRegion] {
            if let region = view as? DeckControlRegion { return [region] }
            return view.subviews.flatMap(regions)
        }
        let controls = regions(in: root)
        let grip = try #require(controls.first { $0 is DeckPositionHandle.Grip })
        let menu = try #require(controls.first { $0 is DeckMenuHover.Region })
        for control in [grip, menu] {
            #expect(control.visibleRect == control.bounds)
            #expect(control.trackingAreas.contains { $0.options.contains([.activeAlways, .inVisibleRect]) })
        }
        func center(_ view: NSView) -> CGPoint {
            view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        }
        let gripPoint = center(grip)
        let menuPoint = center(menu)
        if edge != .bottom {
            // Both controls, including their hit areas, move seven points
            // toward the paper at 100% without shifting the paper itself.
            #expect(abs(panel.frame.height - gripPoint.y - 20) <= 0.5)
            #expect(abs(menuPoint.y - 20) <= 0.5)
            #expect(gripPoint.x == menuPoint.x)
        }
        let middle = CGPoint(x: (gripPoint.x + menuPoint.x) / 2, y: (gripPoint.y + menuPoint.y) / 2)
        var previousControl: DeckControlRegion?
        for point in [middle, gripPoint, middle, menuPoint, middle] {
            let event = try #require(NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 1, clickCount: 0, pressure: 0))
            previousControl?.mouseExited(with: event)
            let active = controls.first { $0.visibleRect.contains($0.convert(point, from: nil)) }
            active?.mouseEntered(with: event)
            previousControl = active
            try await Task.sleep(for: .milliseconds(210))
            #expect(root.hitTest(gripPoint) === grip)
            #expect(root.hitTest(menuPoint) != nil)
            #expect(panel.hoveredControl === active)
            let snapshot = try #require(PaperSnapshot.capture(panel))
            let bitmap = NSBitmapImageRep(cgImage: snapshot.image)
            for location in [gripPoint, menuPoint] {
                let x = Int(location.x * CGFloat(bitmap.pixelsWide) / snapshot.frame.width)
                let y = Int((snapshot.frame.height - location.y) * CGFloat(bitmap.pixelsHigh) / snapshot.frame.height)
                let alpha = try #require(bitmap.colorAt(x: x, y: y)).alphaComponent
                #expect(location == point ? alpha > 0.5 : alpha < 0.05)
            }
            if point == menuPoint {
                // A native menu can consume the region's mouseExited event.
                let popup = NSMenu()
                NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: popup)
                NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: popup)
                let inside = menu.visibleRect.contains(menu.convert(panel.mouseLocationOutsideOfEventStream, from: nil))
                #expect((panel.hoveredControl === menu) == inside)
                if !inside { previousControl = nil }
            }
        }
    }

    @Test("The grip hands the visible papers to the live rail in sequence on every edge", .deckDisplay, .deckMotion)
    @MainActor
    func gripTransfer() async throws {
        let desktop = try #require(NSScreen.screens.first)
        let (settings, clearSettings) = try makeTestSettings()
        defer { clearSettings() }
        settings.deckRestStyle = .alwaysOpen
        settings.deckEdge = .left
        let store = WorkspaceStore(backend: MockNoteBackend(), metadataStore: InMemoryMetadataStore())
        await store.refreshPermission()
        await store.loadFolders()
        await store.switchWorkspace(to: MockNoteBackend.sampleWorkspaceFolderID)
        let deck = DeckController(workspaceStore: store, themeManager: ThemeManager(), appSettings: settings)
        // A closed window can release its address while the drag is still
        // running. Keep the windows themselves for the identity comparison.
        let existing = Set(NSApp.windows)
        defer { deck.teardown() }
        deck.show()
        let panel = try #require(deck.panel)
        panel.isGripButtonPressed = { true }
        let root = try #require(panel.contentView)
        let screen = try #require(panel.screen).visibleFrame
        func grip(in node: NSView) -> DeckPositionHandle.Grip? {
            if let handle = node as? DeckPositionHandle.Grip { return handle }
            for child in node.subviews {
                if let handle = grip(in: child) { return handle }
            }
            return nil
        }
        func event(_ type: NSEvent.EventType, at point: CGPoint) throws -> NSEvent {
            let event = try #require(NSEvent.mouseEvent(with: type, location: panel.convertPoint(fromScreen: point),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            event.cgEvent?.location = CGPoint(x: point.x, y: desktop.frame.maxY - point.y)
            return event
        }

        deck.stateMachine.pointerEnteredDeck()
        for edge in [DeckEdge.right, .bottom, .left] {
            root.layoutSubtreeIfNeeded()
            let handle = try #require(grip(in: root))
            let grab = handle.convert(CGPoint(x: handle.bounds.midX, y: handle.bounds.midY), to: nil)
            let point = CGPoint(x: edge == .bottom ? screen.midX : edge == .left ? screen.minX + 8 : screen.maxX - 8,
                                y: edge == .bottom ? screen.minY + 8 : screen.midY)
            handle.mouseDown(with: try event(.leftMouseDown, at: panel.convertPoint(toScreen: grab)))
            let original = handle.edge
            let middle = CGPoint(x: screen.midX, y: screen.midY)
            handle.mouseDragged(with: try event(.leftMouseDragged, at: middle))
            try await Task.sleep(for: .milliseconds(210))
            let overlay = try #require(NSApp.windows.first {
                !existing.contains($0) && $0.ignoresMouseEvents && $0.isVisible
                    && $0.contentView?.layer?.sublayers?.contains { $0.name == "tab-0" } == true
            })
            let layers = try #require(overlay.contentView?.layer?.sublayers).filter { $0.name?.hasPrefix("tab-") == true }
            // Only the grip and footer need a bitmap. A second image of the
            // whole stationary rail was stalling the first and last frames.
            let controls = try #require(overlay.contentView?.layer?.sublayers).filter { $0.contents != nil }
            #expect(controls.allSatisfy { $0.name == "grip" || $0.name == "footer" })
            try #require(layers.count >= 2)
            let expected = DeckSheetPlacement.size(edge: original, scale: settings.deckScale)
            for layer in layers {
                #expect(layer.bounds.size == expected)
                let contents = try #require(layer.sublayers?.last?.contents)
                try #require(CFGetTypeID(contents as CFTypeRef) == CGImage.typeID)
                let image = contents as! CGImage
                #expect(abs(CGFloat(image.width) / overlay.backingScaleFactor - expected.width) <= 1)
                #expect(abs(CGFloat(image.height) / overlay.backingScaleFactor - expected.height) <= 1)
                // Check the printed body away from the spine, the rounded
                // outline and the perforation. A coloured blank would pass a size check.
                let pixels = overlay.backingScaleFactor * settings.deckScale
                let body = CGRect(x: (original == .right ? 35 : 5) * pixels,
                                  y: (original == .bottom ? 36 : 6) * pixels,
                                  width: 99 * pixels, height: 78 * pixels)
                let crop = try #require(image.cropping(to: body))
                var gray = [UInt8](repeating: 255, count: 99 * 78)
                let darkPixels = try gray.withUnsafeMutableBytes { data in
                    let context = try #require(CGContext(data: data.baseAddress, width: 99, height: 78,
                        bitsPerComponent: 8, bytesPerRow: 99, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
                    context.draw(crop, in: CGRect(x: 0, y: 0, width: 99, height: 78))
                    return data.filter { $0 < 115 }.count
                }
                #expect(darkPixels > 15)
            }
            handle.mouseDragged(with: try event(.leftMouseDragged, at: point))
            handle.mouseUp(with: try event(.leftMouseUp, at: point))
            #expect(!deck.stateMachine.isDragging && deck.stateMachine.isTransferring)
            #expect(overlay.isVisible && root.alphaValue == 0)
            let first = layers[0], last = layers[layers.count - 1]
            let start = CACurrentMediaTime()
            var sawStagger = false
            while overlay.isVisible && CACurrentMediaTime() - start < 1.5 {
                #expect(root.alphaValue == 0)
                let lead = overlay.convertToScreen(first.frame).intersection(screen)
                let tail = overlay.convertToScreen(last.frame).intersection(screen)
                if !lead.isEmpty, panel.frame.contains(lead), !panel.frame.contains(tail) { sawStagger = true }
                try await Task.sleep(for: .milliseconds(12))
            }
            #expect(sawStagger)
            for layer in layers {
                #expect(layer.bounds.size == DeckSheetPlacement.size(edge: edge, scale: settings.deckScale))
            }
            #expect(!overlay.isVisible && root.alphaValue == 1)
            #expect(overlay.contentView?.layer?.sublayers?.isEmpty != false)
            #expect(settings.deckEdge == edge)
            #expect(!deck.stateMachine.isTransferring && !deck.stateMachine.isDragging)
            let next = try #require(grip(in: root))
            #expect(next.edge == edge)
            #expect(root.hitTest(next.convert(CGPoint(x: next.bounds.midX, y: next.bounds.midY), to: nil)) === next)
        }

        // Reverse a settings change mid-flight. The overlay and its paper
        // layers must survive the turn, right down to the original hit area.
        let originalFrame = panel.frame
        settings.deckEdge = .bottom
        let deadline = ContinuousClock.now + .milliseconds(200)
        while !deck.stateMachine.isTransferring && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(4))
        }
        try #require(deck.stateMachine.isTransferring)
        let surface = try #require(NSApp.windows.first {
            $0.isVisible && $0.ignoresMouseEvents && !existing.contains($0)
                && $0.contentView?.layer?.sublayers?.contains { $0.name == "tab-0" } == true
        })
        let paper = try #require(surface.contentView?.layer?.sublayers?.first { $0.name == "tab-0" })
        let initialPosition = paper.position
        try await Task.sleep(for: .milliseconds(165))
        #expect(surface.isVisible && paper.position != initialPosition)
        settings.deckEdge = .left
        try await Task.sleep(for: .milliseconds(38))
        #expect(surface.isVisible && deck.stateMachine.isTransferring)
        #expect(paper.superlayer === surface.contentView?.layer)
        #expect(deck.presentationState.displayedEdge == .left)
        try await Task.sleep(for: .milliseconds(390))
        #expect(!surface.isVisible && !deck.stateMachine.isTransferring)
        #expect(paper.superlayer == nil)
        #expect(root.alphaValue == 1 && panel.frame == originalFrame)
    }

    @Test("Opening a long stack mounts the visible drag targets without building the whole folder")
    @MainActor
    func longStackKeepsDragTargetsLocal() async throws {
        _ = NSApplication.shared
        let (settings, clearSettings) = try makeTestSettings()
        defer { clearSettings() }
        settings.deckRestStyle = .alwaysOpen
        let backend = MockNoteBackend()
        for i in 0..<80 {
            _ = await backend.simulateExternalCreate(in: MockNoteBackend.sampleWorkspaceFolderID,
                title: "Card \(i)", htmlBody: "<div>text</div>", modifiedAt: Date(timeIntervalSince1970: Double(i)))
        }
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        await store.refreshPermission()
        await store.loadFolders()
        await store.switchWorkspace(to: MockNoteBackend.sampleWorkspaceFolderID)
        let first = try #require(store.notes.first?.id)
        for edge in DeckEdge.allCases {
            settings.deckEdge = edge
            let state = DeckPresentationState(displayedEdge: edge)
            state.isShowingAllTabs = true
            let machine = DeckStateMachine(restStyle: .alwaysOpen)
            let root = DeckRootView(
                stateMachine: machine, presentationState: state,
                onOpenNote: { _, _ in }, onCreateNote: { _ in }, onRefreshWorkspace: {},
                onDetachToFloating: { _, _ in }, onBeginHeaderDetachDrag: { _, _ in nil },
                onHoverTabChanged: { _ in }, onOpenSettings: {}, onQuit: {}
            )
            .environment(store)
            .environment(ThemeManager())
            .environment(settings)
            let view = DeckHostingView(rootView: root)
            view.sizingOptions = []
            let frame = edge == .bottom ? NSRect(x: 0, y: 0, width: 800, height: 56)
                                        : NSRect(x: 0, y: 0, width: 56, height: 620)
            let window = NSPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            var mounted = Set<NoteID>()
            func scan(_ node: NSView) {
                if let tab = node as? DeckTabDragNSView { mounted.insert(tab.noteID) }
                for child in node.subviews { scan(child) }
            }
            scan(view)
            #expect(mounted.contains(first))
            #expect(mounted.count < store.notes.count / 2)
        }
    }

    @Test("A scrolled stack keeps its row during zoom and receives offscreen papers at the overflow button",
          .deckDisplay)
    @MainActor
    func scrolledStackLanding() async throws {
        let (settings, clearSettings) = try makeTestSettings()
        defer { clearSettings() }
        settings.deckRestStyle = .alwaysOpen
        let backend = MockNoteBackend()
        let folder = MockNoteBackend.sampleWorkspaceFolderID
        for i in 0..<90 {
            _ = await backend.simulateExternalCreate(in: folder, title: "Card \(i)", htmlBody: "<div>text</div>",
                                                     modifiedAt: Date(timeIntervalSince1970: Double(i)))
        }
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        await store.refreshPermission()
        await store.loadFolders()
        await store.switchWorkspace(to: folder)
        let first = try #require(store.notes.first?.id)
        let last = try #require(store.notes.last?.id)

        for edge in DeckEdge.allCases {
            let visible = try #require(store.notes.dropFirst(10).first?.id)
            settings.deckEdge = edge
            settings.deckScale = 1
            let deck = DeckController(workspaceStore: store, themeManager: ThemeManager(), appSettings: settings)
            defer { deck.teardown() }
            let state = deck.presentationState
            state.isShowingAllTabs = true
            let bottom = edge == .bottom
            let start: CGFloat = bottom ? 1080 : 600
            state.fanScrollOffset = bottom ? CGPoint(x: start, y: 0) : CGPoint(x: 0, y: start)
            let previous = Set(NSApp.windows)
            deck.show()
            for scale in [1.0, 1.5, 1.0, 0.7, 1.8, 1.0] {
                settings.deckScale = scale
                let restored = await Self.waitUntil(timeout: .seconds(2)) {
                    let offset = bottom ? state.fanScrollOffset.x : state.fanScrollOffset.y
                    return abs(offset - start * scale) <= 1 &&
                        deck.paperSlot(for: visible) != deck.paperSlot(for: last)
                }
                #expect(restored, "Failed to restore \(edge) at \(scale) with \(state.fanScrollOffset)")
                let overflow = try #require(deck.paperSlot(for: last))
                #expect(deck.paperSlot(for: first) == overflow)
                let panel = try #require(NSApp.windows.first { $0 is DeckPanel && $0.isVisible && !previous.contains($0) })
                let inset = DeckGeometry.Controls(scale: scale, bottom: edge == .bottom).menuLength + DeckGeometry.padSize(scale: scale).height
                    + DeckGeometry.overflowLength(scale: scale) / 2
                let distance = bottom ? panel.frame.maxX - overflow.midX : overflow.midY - panel.frame.minY
                #expect(abs(distance - inset) < 0.01)
            }

            // The drag timer runs only during AppKit mouse tracking. Scrolling
            // via this timer must replace the earlier zoom anchor on every edge.
            let panel = try #require(NSApp.windows.first { $0 is DeckPanel && $0.isVisible && !previous.contains($0) })
            func findTab(_ view: NSView?) -> DeckTabDragNSView? {
                guard let view else { return nil }
                if let tab = view as? DeckTabDragNSView, tab.noteID == visible, !tab.isPreview { return tab }
                return view.subviews.lazy.compactMap(findTab).first
            }
            let action = try #require(findTab(panel.contentView)?.onSort)
            func offset() -> CGFloat { bottom ? state.fanScrollOffset.x : state.fanScrollOffset.y }
            func trackScroll() {
                let end = Date(timeIntervalSinceNow: 1)
                while offset() < start + 50, Date() < end {
                    _ = RunLoop.main.run(mode: .eventTracking, before: end)
                }
            }
            let distance = max(panel.frame.width, panel.frame.height)
            action(.move(distance))
            trackScroll()
            action(.drop(distance))
            try #require(await Self.waitUntil(timeout: .seconds(1)) { !state.isSortingTab })
            let scrolled = offset()
            try #require(scrolled > start + 20)
            // Alternating between fractional strides must keep the row from
            // the completed drag, including after the native view rounds.
            for scale in [1.25, 0.7, 1.8, 1.0] {
                settings.deckScale = scale
                let stayed = await Self.waitUntil(timeout: .seconds(1)) {
                    abs(offset() - scrolled * scale) <= 1
                }
                #expect(stayed, "Lost auto-scroll position on \(edge) at \(scale) with \(offset())")
            }
        }
    }

    @Test("A long stack keeps its fractional row through an editor resize, a dock change and a new fold limit",
          .deckDisplay)
    @MainActor
    func interruptedStackReturn() async throws {
        let (settings, clearSettings) = try makeTestSettings()
        defer { clearSettings() }
        settings.deckRestStyle = .alwaysOpen
        settings.deckEdge = .left
        settings.deckScale = 1
        let backend = MockNoteBackend()
        let folder = MockNoteBackend.sampleWorkspaceFolderID
        for index in 0..<70 {
            _ = await backend.simulateExternalCreate(in: folder, title: "Card \(index)", htmlBody: "<div>text</div>")
        }
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        await store.refreshPermission()
        await store.loadFolders()
        await store.switchWorkspace(to: folder)
        let selected = try #require(store.notes.dropFirst(31).first?.id)
        let last = try #require(store.notes.last?.id)
        let deck = DeckController(workspaceStore: store, themeManager: ThemeManager(), appSettings: settings)
        defer { deck.teardown() }
        let state = deck.presentationState
        state.isShowingAllTabs = true
        let row: CGFloat = 30.5
        state.fanScrollOffset.y = row * DeckGeometry.tabStep
        let previous = Set(NSApp.windows)
        deck.show()
        let panel = try #require(NSApp.windows.first { $0 is DeckPanel && $0.isVisible && !previous.contains($0) })
        try #require(await Self.waitUntil { deck.paperSlot(for: selected) != deck.paperSlot(for: last) })
        for (edge, scale) in [(DeckEdge.left, 1.5), (.bottom, 1.5), (.right, 1.0)] {
            deck.openNote(selected)
            settings.deckEdge = edge
            settings.deckScale = scale
            try #require(await Self.waitUntil { state.displayedEdge == edge && state.presentedEditorID == selected })
            deck.stateMachine.collapseToFan()
            try #require(await Self.waitUntil(timeout: .seconds(2)) { state.presentedEditorID == nil && !state.isReturningTab })
            let bottom = edge == .bottom
            let value = bottom ? state.fanScrollOffset.x : state.fanScrollOffset.y
            let step = (bottom ? DeckGeometry.bottomTabStep : DeckGeometry.tabStep) * scale
            #expect(abs(value - row * step) < 2)
            #expect(deck.paperSlot(for: selected) != deck.paperSlot(for: last))
        }

        // Interrupt the native scroll-to-start before the small stack is built.
        let button = try #require(deck.paperSlot(for: last))
        let point = panel.convertPoint(fromScreen: CGPoint(x: button.midX, y: button.midY))
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            panel.sendEvent(event)
        }
        try #require(await Self.waitUntil { state.fanScrollOffset.y < row * DeckGeometry.tabStep - 4 })
        #expect(!state.willShowAllTabs)
        #expect(deck.paperSlot(for: selected) == deck.paperSlot(for: last))
        settings.deckTabLimit = 3
        // Once the sheet stack starts folding, resizing its visible area
        // must not scroll the retained rows back out of place.
        var lastOffset = state.fanScrollOffset.y
        var rebound: CGFloat = 0
        #expect(await Self.waitUntil(timeout: .seconds(2)) {
            let offset = state.fanScrollOffset.y
            rebound = max(rebound, offset - lastOffset)
            lastOffset = offset
            return !state.isShowingAllTabs && !state.isReturningToStackStart && state.overflowLayout == nil && state.fanScrollOffset == .zero
        })
        #expect(rebound == 0)
    }

    @Test("A folded tab refocuses its own window, dismisses the preview and reattaches on close")
    @MainActor
    func foldedTabFocus() throws {
        let (settings, clearSettings) = try makeTestSettings()
        defer { clearSettings() }
        settings.deckRestStyle = .alwaysOpen
        let store = WorkspaceStore(backend: MockNoteBackend(), metadataStore: InMemoryMetadataStore())
        let deck = DeckController(workspaceStore: store, themeManager: ThemeManager(), appSettings: settings)
        defer { deck.teardown() }
        let id = NoteID("mock://note/1")
        var focused = [NoteID]()
        deck.onRequestFocusFloatingNote = { focused.append($0) }
        deck.setFloatingNoteIDs([id])
        deck.presentationState.hoveredTabNoteID = id
        deck.openNote(id)
        #expect(deck.presentationState.hoveredTabNoteID == nil)
        #expect(deck.stateMachine.phase == .fanned)
        #expect(focused == [id])

        deck.setFloatingNoteIDs([])
        deck.openNote(id)
        #expect(deck.stateMachine.phase == .expanded(id))
        #expect(focused == [id])
    }

    // MARK: - DeckStateMachine

    @Test("DeckStateMachine transitions rest -> fanned -> rest after fan collapse timer")
    @MainActor
    func restFannedAutoCollapse() async throws {
        let machine = DeckStateMachine(
            restStyle: .pill,
            fanCollapseDelay: .milliseconds(40),
            expandedIdleDelay: .milliseconds(80)
        )
        #expect(machine.phase == .rest)

        machine.pointerEnteredDeck()
        #expect(machine.phase == .fanned)

        machine.pointerExitedDeck()
        let collapsed = await Self.waitUntil { machine.phase == .rest }
        #expect(collapsed == true)
    }

    @Test("Retracting a preview under a stationary pointer delivers one exit after layout")
    @MainActor
    func previewShrinkReconcilesHover() async {
        final class PointerWindow: NSWindow {
            override var isVisible: Bool { true }
            override var mouseLocationOutsideOfEventStream: NSPoint { NSPoint(x: 130, y: 45) }
        }
        _ = NSApplication.shared
        let wide = NSRect(x: 0, y: 0, width: 220, height: 250)
        let window = PointerWindow(contentRect: wide, styleMask: .borderless, backing: .buffered, defer: false)
        let view = DeckHostingView(rootView: Color.clear)
        view.sizingOptions = []
        let machine = DeckStateMachine()
        view.pointerState = machine
        var events: [Bool] = []
        view.onPointerHoverChanged = { inside in
            events.append(inside)
            if inside { machine.pointerEnteredDeck() } else { machine.pointerExitedDeck() }
        }
        window.contentView = view
        view.updateTrackingAreas()
        let entered = await Self.waitUntil { machine.phase == .fanned }
        #expect(entered)

        machine.clickedOutsideDeck()
        view.scheduleHoverReconciliation()
        #expect(await Self.waitUntil { machine.isPointerInside })
        #expect(events == [true, true])
        events.removeFirst()

        view.isSuppressingTrackingUpdates = true
        window.setContentSize(NSSize(width: 56, height: wide.height))
        view.updateTrackingAreas()
        #expect(events == [true])
        view.isSuppressingTrackingUpdates = false
        view.updateTrackingAreas()
        let collapsed = await Self.waitUntil { machine.phase == .rest }
        #expect(collapsed)
        #expect(!machine.isPointerInside)
        #expect(events == [true, false])
    }

    @Test("Returning to a pill cancels folding and a context menu defers it until dismissal")
    @MainActor
    func pillReentryAndMenu() async throws {
        let machine = DeckStateMachine(fanCollapseDelay: .milliseconds(50))
        machine.pointerEnteredDeck()
        machine.pointerExitedDeck()
        machine.pointerEnteredDeck()
        try await Task.sleep(for: .milliseconds(100))
        #expect(machine.phase == .fanned)
        machine.setContextMenuOpen(true)
        machine.pointerExitedDeck()
        try await Task.sleep(for: .milliseconds(100))
        #expect(machine.phase == .fanned)
        machine.setContextMenuOpen(false)
        let collapsed = await Self.waitUntil { machine.phase == .rest }
        #expect(collapsed)
    }

    @Test("Only a hovered pill uses the short exit delay")
    @MainActor
    func pillDelayScope() async throws {
        let pill = DeckStateMachine()
        let keyboard = DeckStateMachine()
        let hidden = DeckStateMachine(restStyle: .hidden)
        let returning = DeckStateMachine()
        keyboard.wakeFromRest()
        hidden.pointerEnteredDeck()
        hidden.pointerExitedDeck()
        returning.pointerEnteredDeck()
        returning.openNote(NoteID("closing"))
        returning.collapseToFan()
        returning.pointerExitedDeck()
        pill.pointerEnteredDeck()
        pill.pointerExitedDeck()
        let collapsed = await Self.waitUntil { pill.phase == .rest }
        #expect(collapsed)
        for other in [keyboard, hidden, returning] {
            #expect(other.phase == .fanned)
            other.invalidateTimers()
        }
    }

    @Test("Reading history defers collapse and stale dismissals cannot close another note")
    @MainActor
    func historyHoldsExpandedEditor() async throws {
        let machine = DeckStateMachine(expandedIdleDelay: .milliseconds(35))
        let first = NoteID("first"), second = NoteID("second")
        machine.openNote(first)
        machine.setPresented(.history, true, for: first)
        machine.clickedOutsideDeck()
        try await Task.sleep(for: .milliseconds(90))
        #expect(machine.phase == .expanded(first))
        machine.openNote(second)
        machine.setPresented(.history, true, for: second)
        machine.setPresented(.history, false, for: first)
        machine.setContextMenuOpen(true)
        machine.setContextMenuOpen(false)
        try await Task.sleep(for: .milliseconds(90))
        #expect(machine.phase == .expanded(second))
        machine.setPresented(.conflict, true, for: second)
        machine.setPresented(.history, false, for: second)
        machine.clickedOutsideDeck()
        try await Task.sleep(for: .milliseconds(90))
        #expect(machine.phase == .expanded(second))
        machine.setPresented(.conflict, false, for: second)
        #expect(await Self.waitUntil { machine.phase == .rest })
    }

    @Test("DeckStateMachine auto-collapses unpinned expanded note on idle, but protects pinned notes")
    @MainActor
    func expandedIdleAndPinGuard() async throws {
        var pinnedIDs: Set<NoteID> = []
        let machine = DeckStateMachine(
            restStyle: .pill,
            fanCollapseDelay: .milliseconds(30),
            expandedIdleDelay: .milliseconds(45),
            isNotePinned: { pinnedIDs.contains($0) }
        )

        let noteA = NoteID("note-a")
        machine.openNote(noteA)
        #expect(machine.phase == .expanded(noteA))

        let collapsedA = await Self.waitUntil { machine.phase == .rest }
        #expect(collapsedA == true)

        // Pin note B and verify it survives both idle timer and outside clicks.
        let noteB = NoteID("note-b")
        pinnedIDs.insert(noteB)
        machine.openNote(noteB)
        #expect(machine.phase == .expanded(noteB))

        machine.clickedOutsideDeck()
        #expect(machine.phase == .expanded(noteB))

        try await Task.sleep(for: .milliseconds(110))
        #expect(machine.phase == .expanded(noteB))
    }

    @Test("DeckStateMachine protects active IME composition and drag interactions from auto-collapse")
    @MainActor
    func imeAndDragGuards() async throws {
        let machine = DeckStateMachine(
            restStyle: .pill,
            fanCollapseDelay: .milliseconds(30),
            expandedIdleDelay: .milliseconds(40)
        )

        let noteID = NoteID("note-ime")
        machine.openNote(noteID)
        machine.setComposingText(true)

        machine.clickedOutsideDeck()
        try await Task.sleep(for: .milliseconds(100))
        #expect(machine.phase == .expanded(noteID))

        // Once composition finishes, idle timer resumes and collapses cleanly.
        machine.setComposingText(false)
        let collapsedAfterIME = await Self.waitUntil { machine.phase == .rest }
        #expect(collapsedAfterIME == true)

        // Dragging while fanned prevents collapse until drag ends.
        machine.pointerEnteredDeck()
        machine.setDragging(true)
        machine.pointerExitedDeck()
        try await Task.sleep(for: .milliseconds(90))
        #expect(machine.phase == .fanned)

        machine.setDragging(false)
        let collapsedAfterDrag = await Self.waitUntil { machine.phase == .rest }
        #expect(collapsedAfterDrag == true)
    }

    @Test("Switching between pill and always open responds immediately without interrupting a drag")
    @MainActor
    func changeRestStyle() {
        let machine = DeckStateMachine(restStyle: .pill)
        defer { machine.invalidateTimers() }
        machine.setRestStyle(.alwaysOpen)
        #expect(machine.phase == .fanned)
        machine.setRestStyle(.pill)
        #expect(machine.phase == .rest)
        machine.setRestStyle(.alwaysOpen)
        machine.setRestStyle(.hidden)
        #expect(machine.phase == .rest)
        machine.setRestStyle(.alwaysOpen)
        machine.setDragging(true)
        machine.setRestStyle(.pill)
        #expect(machine.phase == .fanned && machine.isDragging)
    }

    @Test("DeckStateMachine respects alwaysOpen rest style and note removal")
    @MainActor
    func alwaysOpenAndNoteRemoval() async throws {
        let machine = DeckStateMachine(
            restStyle: .alwaysOpen,
            fanCollapseDelay: .milliseconds(30),
            expandedIdleDelay: .milliseconds(40)
        )
        #expect(machine.phase == .fanned)

        machine.pointerExitedDeck()
        try await Task.sleep(for: .milliseconds(90))
        #expect(machine.phase == .fanned)

        let noteID = NoteID("note-remove")
        machine.openNote(noteID)
        #expect(machine.phase == .expanded(noteID))

        machine.noteWasRemoved(noteID)
        #expect(machine.phase == .fanned)

        machine.setRestStyle(.pill)
        let collapsedAfterRestStyleChange = await Self.waitUntil { machine.phase == .rest }
        #expect(collapsedAfterRestStyleChange == true)
    }

    // MARK: - DeckGeometry

    @Test("Grip switches edges without oscillating in the corner")
    func dragAcrossEdges() {
        let screen = CGRect(x: -1400, y: 84, width: 1400, height: 880)
        func edge(_ from: DeckEdge, _ x: CGFloat, _ y: CGFloat) -> DeckEdge {
            DeckGeometry.dockEdge(at: CGPoint(x: screen.minX + x, y: screen.minY + y),
                                  in: screen, current: from)
        }
        #expect(edge(.left, 1370, 500) == .right)
        #expect(edge(.right, 30, 500) == .left)
        #expect(edge(.left, 700, 30) == .bottom)
        #expect(edge(.right, 700, 30) == .bottom)
        #expect(edge(.bottom, 1370, 460) == .right)
        #expect(edge(.bottom, 20, 290) == .left)
        #expect(edge(.bottom, 20, 23) == .bottom)
        #expect(edge(.left, 20, 23) == .left)
        #expect(edge(.left, 20, 2) == .bottom)
        #expect(edge(.bottom, 1398, 25) == .right)
    }

    @Test("Bottom shelf stays above the Dock, scrolls on overflow and keeps the editor upright")
    func bottomFrames() {
        let screen = CGRect(x: -1280, y: 76, width: 1280, height: 780)
        for scale in [0.7, 1.0, 1.8] {
            for position in [0.0, 0.3, 0.5, 1.0] {
                func frame(_ phase: DeckPhase, all: Bool = false, preview: Bool = false) -> CGRect {
                    DeckGeometry.panelFrame(for: phase, edge: .bottom, restStyle: .pill,
                                            scale: scale, noteCount: 22, isShowingAllTabs: all,
                                            isPreviewExpanded: preview, position: position, visibleFrame: screen)
                }
                let fan = frame(.fanned)
                let editor = frame(.expanded(NoteID("test")))
                let expectedWidth = CGFloat(416 * scale).rounded()
                #expect(editor.width == expectedWidth, "Expected \(expectedWidth) for scale \(scale), got \(editor.width)")
                #expect(frame(.fanned, preview: true).minX == fan.minX)
                #expect(frame(.fanned, preview: true).height > fan.height)
                #expect(frame(.fanned, all: true).width <= screen.width - 48)
                for box in [fan, editor, frame(.fanned, all: true)] {
                    #expect(box.minY == screen.minY)
                    #expect(box.minX >= screen.minX + 16)
                    #expect(box.maxX <= screen.maxX - 16)
                    let grip = CGPoint(x: box.minX + 20, y: box.minY + 20)
                    let actual = DeckGeometry.position(at: grip, grab: 20, edge: .bottom, size: box.size, in: screen)
                    #expect(abs(actual - position) * (screen.width - box.width - 32) <= 0.501)
                }
            }
        }
    }

    @Test("Vertical placement stays inside the visible screen and round-trips through a drag")
    func deckVerticalPlacement() {
        let screen = CGRect(x: -1512, y: 52, width: 1512, height: 860)
        for edge in [DeckEdge.left, .right] {
            for phase in [DeckPhase.fanned, .expanded(NoteID("mock://1"))] {
                for scale in [0.7, 1.0, 1.8] {
                    for count in [0, 4, 18] {
                        for position in [0.0, 0.2, 0.5, 0.75, 1.0] {
                            let frame = DeckGeometry.panelFrame(
                                for: phase, edge: edge, restStyle: .pill, scale: scale,
                                noteCount: count, isShowingAllTabs: true,
                                position: position, visibleFrame: screen
                            )
                            #expect(edge == .right ? frame.maxX == screen.maxX : frame.minX == screen.minX)
                            #expect(frame.minY >= screen.minY + 16)
                            #expect(frame.maxY <= screen.maxY - 16)
                            if position == 0 { #expect(frame.maxY == screen.maxY - 16) }
                            if position == 1 { #expect(frame.minY == screen.minY + 16) }
                            let travel = screen.height - frame.height - 32
                            let restored = DeckGeometry.verticalPosition(for: frame, in: screen)
                            #expect(abs(restored - position) * travel <= 0.501)
                        }
                    }
                }
            }
        }
    }

    @Test("The folded clip and invisible wake strip share the rail centre at every dock position")
    func restTracksRail() {
        let screen = CGRect(x: -1512, y: 52, width: 1512, height: 860)
        for edge in DeckEdge.allCases {
            for scale in [0.7, 1.0, 1.8] {
                for position in [0.0, 0.2, 0.75, 1.0] {
                    for (count, all) in [(0, false), (3, false), (18, false), (18, true)] {
                        func frame(_ phase: DeckPhase, _ style: DeckRestStyle) -> CGRect {
                            DeckGeometry.panelFrame(for: phase, edge: edge, restStyle: style, scale: scale,
                                                    noteCount: count, isShowingAllTabs: all, tabLimit: 8,
                                                    position: position, visibleFrame: screen)
                        }
                        let fan = frame(.fanned, .alwaysOpen)
                        for style in [DeckRestStyle.pill, .hidden] {
                            let rest = frame(.rest, style)
                            #expect(frame(.fanned, style) == fan)
                            #expect(fan.contains(rest))
                            if edge == .bottom {
                                #expect(rest.minY == fan.minY && abs(rest.midX - fan.midX) <= 0.5)
                            } else {
                                #expect(abs(rest.midY - fan.midY) <= 0.5)
                                #expect(edge == .left ? rest.minX == fan.minX : rest.maxX == fan.maxX)
                            }
                        }
                    }
                }
            }
        }
    }

    @Test("Auto-hide slides through the bezel and reverses without drifting along it")
    func autoHideMotion() {
        for edge in DeckEdge.allCases {
            for scale in [0.7, 1.0, 1.8] {
                func distance(_ tick: Int) -> CGFloat {
                    let slide = DeckGeometry.autoHideOffset(progress: CGFloat(tick) / 60, edge: edge, scale: scale)
                    #expect(edge == .bottom ? slide.width == 0 : slide.height == 0)
                    return edge == .bottom ? slide.height : edge == .left ? -slide.width : slide.width
                }
                #expect(distance(0) > DeckGeometry.edgeStrip * scale)
                #expect(distance(60) == 0)
                #expect(distance(24) > 0 && distance(24) < distance(0))
                var previous = distance(0)
                for tick in 1...120 {
                    let value = distance(min(tick, 120 - tick))
                    #expect(tick <= 60 ? value <= previous : value >= previous)
                    #expect(abs(value - previous) < 2 * scale)
                    previous = value
                }
                #expect(previous == distance(0))
            }
        }
    }

    @Test("Fan motion is staggered, bounded and lands exactly at the stationary hit targets")
    func revealMotion() {
        for scale: CGFloat in [0.7, 1, 1.8] {
            let first = DeckGeometry.revealDepth(progress: 0.4, index: 0, scale: scale)
            let last = DeckGeometry.revealDepth(progress: 0.4, index: 4, scale: scale)
            #expect(first > 0 && last < 0)
            for index in [0, 2, 4, 5, 100] {
                let samples = (0...60).map {
                    DeckGeometry.revealDepth(progress: CGFloat($0) / 60, index: index, scale: scale)
                }
                #expect(samples.first == -12 * scale)
                #expect(samples.last == 0)
                #expect(samples.allSatisfy { $0 >= -12 * scale && $0 < 3 * scale })
                #expect(samples.contains { $0 > 0 })
            }
        }
    }

    @Test("Grip movement fans out at different speeds and keeps the carried paper on screen")
    func transferGeometry() {
        let screen = CGSize(width: 1440, height: 840)
        let local = CGRect(origin: .zero, size: screen)
        for scale: CGFloat in [0.7, 1, 1.8] {
            for point in [CGPoint(x: 0, y: screen.height), CGPoint(x: screen.width, y: 0)] {
                for count in [1, 5, 17] {
                    for horizontal in [true, false] {
                        var previous: CGFloat = -1
                        for i in 0..<count {
                            let motion = DeckTransferMotion(index: i, count: count, scale: scale)
                            let size = DeckSheetPlacement.size(edge: horizontal ? .bottom : .left, scale: scale)
                            let carry = motion.carry(at: point, screen: screen, size: size, horizontal: horizontal)
                            let rect = CGRect(x: carry.center.x - size.width / 2, y: carry.center.y - size.height / 2,
                                              width: size.width, height: size.height)
                            #expect(local.contains(rect))
                            let along = horizontal ? rect.minX : screen.height - rect.maxY
                            #expect(along > previous)
                            previous = along
                        }
                    }
                }
            }
        }
        let lead = DeckTransferMotion(index: 0, count: 5, scale: 1)
        let tail = DeckTransferMotion(index: 4, count: 5, scale: 1)
        let start = DeckTransferMotion.Pose(center: .zero)
        let goal = DeckTransferMotion.Pose(center: CGPoint(x: 1000, y: 100), lift: 1)
        let first = lead.follow(from: start, to: goal, elapsed: 0.1, dt: 1 / 60)
        let last = tail.follow(from: start, to: goal, elapsed: 0.1, dt: 1 / 60)
        #expect(first.center.x > last.center.x && last.center.x > 0)
    }

    @Test("Every transfer starts where the drag stopped and lands once, in order, without a second bounce")
    func transferSequence() {
        for edge in DeckEdge.allCases {
            for count in [1, 4, 17] {
                var previous = 0.0
                for i in 0..<count {
                    let motion = DeckTransferMotion(index: i, count: count, scale: 1)
                    let start = DeckTransferMotion.Pose(center: CGPoint(x: 420, y: 380), angle: -0.09, lift: 1)
                    let end = CGPoint(x: edge == .left ? 18 : 1422, y: edge == .bottom ? 18 : 480)
                    let route = DeckTransferMotion.Flight(motion, from: start, to: end, edge: edge,
                                                          duration: DeckTransferMotion.travelDuration(distance: 2_000))
                    #expect(route.sample(0) == start)
                    #expect(route.arrival > previous && route.arrival <= 0.54)
                    if i > 0 && count == 4 { #expect(route.arrival - previous > 0.04) }
                    previous = route.arrival
                    let landed = DeckTransferMotion.Pose(center: end, turn: 1)
                    #expect(route.sample(route.arrival) == landed)
                    #expect(route.sample(1) == landed)
                    let frames = (0...12).map { route.sample(route.arrival - Double(12 - $0) / 120) }
                    let distances = frames.map { hypot($0.center.x - end.x, $0.center.y - end.y) }
                    #expect(zip(distances, distances.dropFirst()).allSatisfy { $0 >= $1 })
                    #expect(frames.allSatisfy { $0.turn == 1 })
                }
            }
        }
    }

    @Test("Turning to the bottom swaps writing direction without a jump in the paper outline")
    func transferFaces() {
        let side = DeckSheetPlacement.size(edge: .left, scale: 1)
        let bottom = DeckSheetPlacement.size(edge: .bottom, scale: 1)
        for edge in DeckEdge.allCases {
            let start = edge == .bottom ? bottom : side
            for target in DeckEdge.allCases where edge != target {
                let end = target == .bottom ? bottom : side
                func face(at t: CGFloat) -> DeckTransferMotion.Face {
                    .init(from: start, to: end, fromEdge: edge, toEdge: target, turn: t)
                }
                #expect(face(at: 0).size == start && face(at: 1).size == end)
                #expect(face(at: 0).angle == 0 && face(at: 1).angle == 0)
                #expect(face(at: 0.5).ink == 0 && face(at: 1).ink == 1)
                func outline(_ t: CGFloat) -> CGRect {
                    let frame = face(at: t)
                    let w = frame.size.width, h = frame.size.height
                    return CGRect(x: -w / 2, y: -h / 2, width: w, height: h)
                        .applying(CGAffineTransform(rotationAngle: frame.angle))
                }
                let a = outline(0.49999), b = outline(0.50001)
                #expect(abs(a.width - b.width) + abs(a.height - b.height) < 0.01)
            }
        }
    }

    @Test("Fast flicks peel off in order, moving tails coast through mouse-up")
    func transferRelease() {
        let motion = DeckTransferMotion(index: 3, count: 4, scale: 1)
        let end = CGPoint(x: 1100, y: 200)
        let flick = DeckTransferMotion.Flight(motion, from: .init(center: .zero), to: end,
                                               edge: .right, duration: 0.38)
        #expect(flick.sample(0.05).center == .zero)
        let tail = DeckTransferMotion.Flight(motion, from: .init(center: .zero, lift: 1), to: end,
                                              edge: .right, duration: 0.38, velocity: CGVector(dx: 1500, dy: 0))
        #expect(tail.sample(1 / 60).center.x > 20)
        #expect(tail.sample(tail.arrival).center == end)
    }

    @Test("The pill's hover timer waits until the last transferred paper has landed")
    @MainActor
    func transferGuardsCollapse() async throws {
        let machine = DeckStateMachine(fanCollapseDelay: .milliseconds(35))
        machine.pointerEnteredDeck()
        machine.setDragging(true)
        machine.setTransferring(true)
        machine.pointerExitedDeck()
        machine.setDragging(false)
        try await Task.sleep(for: .milliseconds(85))
        #expect(machine.phase == .fanned)
        machine.setTransferring(false)
        try await Task.sleep(for: .milliseconds(85))
        #expect(machine.phase == .rest)
    }

    @Test("Paper previews keep a full sheet below the last tab and mirror the slide across edges")
    func paperFanPositions() {
        #expect(DeckGeometry.tabStep < DeckGeometry.sheetHeight / 2)
        for scale: CGFloat in [0.7, 1, 1.8] {
            #expect(DeckGeometry.fanStackHeight(count: 0, scale: scale) == 0)
            #expect(DeckGeometry.fanStackHeight(count: 3, scale: scale)
                    == (DeckGeometry.sheetHeight + 2 * DeckGeometry.tabStep) * scale)
            for index in 0..<3 {
                let rest = DeckGeometry.sheetOffset(index: index, selected: nil, edge: .right, scale: scale)
                let start = DeckGeometry.previewWidth * scale - rest.width
                #expect(start > 0 && start <= DeckGeometry.edgeStrip * scale)
                let right = DeckGeometry.sheetOffset(index: index, selected: 1, edge: .right, scale: scale)
                let left = DeckGeometry.sheetOffset(index: index, selected: 1, edge: .left, scale: scale)
                #expect(left.width == -right.width && left.height == right.height)
                if index == 1 {
                    #expect(right == .zero)
                } else {
                    #expect(right.width > rest.width)
                    #expect(index == 0 ? right.height < 0 : right.height > 0)
                }
            }
        }
    }

    @Test("Side hover keeps the full fan motion inside both ends of the viewport")
    func hoverClearance() {
        #expect(DeckGeometry.stackInset(bottom: true) == 10)
        #expect(DeckGeometry.stackInset(bottom: false, empty: true) == 10)
        for scale: CGFloat in [0.7, 1, 1.8] {
            let inset = DeckGeometry.stackInset(bottom: false) * scale
            for edge in [DeckEdge.left, .right] {
                for selected in 0..<5 {
                    let top = DeckGeometry.sheetOffset(index: 0, selected: selected, edge: edge, scale: scale)
                    let bottom = DeckGeometry.sheetOffset(index: 4, selected: selected, edge: edge, scale: scale)
                    #expect(top.height == -CGFloat(min(2, selected)) * 6 * scale)
                    #expect(bottom.height == CGFloat(min(2, 4 - selected)) * 6 * scale)
                    #expect(inset + top.height >= 3 * scale)
                    #expect(inset - bottom.height >= 3 * scale)
                }
            }
        }
    }

    @Test("Scrolled paper stays clipped beside the grip and add button")
    func sideShadowMask() {
        let rect = CGRect(x: 0, y: 0, width: 220, height: 340)
        func visible(_ offset: CGFloat, limit: CGFloat) -> CGRect {
            let ends = OverflowViewport.exposedEnds(offset: offset, limit: limit)
            let clip = OverflowViewport(bottom: false, topInset: 16, shadowSpace: 20, exposedEnds: ends,
                                        extensionLength: 0, progress: 1)
            return clip.path(in: rect).boundingRect
        }
        #expect(visible(0, limit: 0) == CGRect(x: 0, y: -36, width: 220, height: 396))
        #expect(visible(0.5, limit: 100) == rect.union(rect.offsetBy(dx: 0, dy: -36)))
        #expect(visible(50, limit: 100) == rect)
        #expect(visible(99.5, limit: 100) == rect.union(rect.offsetBy(dx: 0, dy: 20)))
    }

    @Test("A lifted side tab casts a fading shadow beyond both scroll boundaries",
          .deckDisplay, .deckMotion, .deckTransparency, arguments: [DeckEdge.left, .right])
    @MainActor
    func sideShadowPixels(edge: DeckEdge) async throws {
        let (settings, clearSettings) = try makeTestSettings()
        defer { clearSettings() }
        settings.deckRestStyle = .alwaysOpen
        settings.deckEdge = edge
        settings.deckScale = 1
        let backend = MockNoteBackend(notes: Array(MockNoteBackend.defaultSampleNotes().prefix(1)))
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        try #require(await store.connectWorkspace(promptIfNeeded: false))
        let deck = DeckController(workspaceStore: store, themeManager: ThemeManager(), appSettings: settings)
        defer { deck.teardown() }
        let panel = try Self.showWithScriptedHover(deck)
        let id = try #require(store.notes.first?.id)
        deck.stateMachine.pointerEnteredDeck()
        deck.presentationState.hoveredTabNoteID = id
        // Sample the middle of the lifted sheet, clear of the grip and pad.
        // AppKit inverts the vertical shadow offset when caching a view.
        for lower in [false, true] {
            deck.presentationState.capturingWorkspace = lower
            let faded = await Self.waitUntil(timeout: .seconds(2)) {
                guard let page = PaperSnapshot.capture(panel), page.frame.width >= DeckGeometry.previewWidth,
                      let slot = deck.paperSlot(for: id) else { return false }
                let bitmap = NSBitmapImageRep(cgImage: page.image)
                let x = bitmap.pixelsWide / 2
                let start = page.frame.maxY - slot.maxY
                @MainActor func opacity(_ distance: CGFloat) -> CGFloat? {
                    let point = lower ? start + DeckGeometry.sheetHeight + distance : start - distance
                    let y = Int(point * CGFloat(bitmap.pixelsHigh) / page.frame.height)
                    guard (0..<bitmap.pixelsHigh).contains(y) else { return nil }
                    return bitmap.colorAt(x: x, y: y)?.alphaComponent
                }
                guard let near = opacity(10), let tail = opacity(19), let outside = opacity(36) else { return false }
                return near > tail && tail > outside && outside == 0
            }
            #expect(faded, "Missing shadow beyond the \(lower ? "lower" : "upper") edge")
        }
    }

    @Test("Bottom hover moves the full sheet without changing its width or stealing the next strip")
    func bottomPreviewPositions() {
        for scale: CGFloat in [0.7, 1, 1.8] {
            for count in [1, 5, 9] {
                var length: CGFloat = 0
                for index in 0..<count {
                    let last = index == count - 1
                    let rest = DeckGeometry.bottomTabFrames(index: index, isLast: last, lifted: false, scale: scale)
                    let up = DeckGeometry.bottomTabFrames(index: index, isLast: last, lifted: true, scale: scale)
                    #expect(rest.strip == up.strip)
                    #expect(rest.paper.size == up.paper.size)
                    #expect(up.paper.width == DeckGeometry.bottomSheetWidth * scale)
                    #expect(up.paper.minX == rest.paper.minX)
                    #expect(up.paper.minY < up.strip.minY && up.paper.maxY > 0)
                    #expect(last ? up.strip.width == up.paper.width : up.strip.width < up.paper.width)
                    length += up.strip.width
                }
                #expect(abs(length - DeckGeometry.bottomStackWidth(count: count, scale: scale)) < 0.01)
            }
        }
    }

    @Test("Paper type fits both exposed heights throughout the deck zoom range")
    @MainActor
    func paperTypeScale() {
        for step in 14...36 {
            let scale = CGFloat(step) / 20
            let type = AppTypography.Deck(scale: scale)
            #expect(type.titleSize > type.summarySize)
            #expect(type.summarySize >= 11)
            #expect(type.spinePitch >= type.spineSize)
            #expect(CGFloat(type.spineSlots) * type.spinePitch + 7 * scale < DeckGeometry.tabStep * scale)
            #expect(type.fullSpineSlots > type.spineSlots)
            #expect(CGFloat(type.fullSpineSlots) * type.spinePitch + 10 * scale < DeckGeometry.sheetHeight * scale)
        }
    }

    @Test("Read-only previews keep measurements together, leaving words and existing spacing alone")
    @MainActor
    func measurementSpacing() {
        let text = "相机 128 GB，镜头 35 mm，Coffee 15 g / 92 °C，2 meetings · 3  GB"
        let display = AppTypography.previewText(text)
        #expect(display == "相机 128\u{00A0}GB，镜头 35\u{00A0}mm，Coffee 15\u{00A0}g / 92\u{00A0}°C，2 meetings · 3  GB")
        #expect(AppTypography.previewText(display) == display)
    }

    @Test("Short Chinese previews keep the last pair together without joining across a line break")
    @MainActor
    func previewLineEndings() {
        let display = AppTypography.previewText("看日落。")
        #expect(display == "看日\u{2060}落。")
        #expect(AppTypography.previewText(display) == display)
        #expect(AppTypography.previewText("日\n落。") == "日\n落。")
        #expect(AppTypography.previewText("出发 🏔️") == "出发 🏔️")
    }

    @Test("Spine titles keep paired digits, Latin words and composed emoji intact")
    @MainActor
    func mixedSpineTitles() {
        let date = VerticalNoteTitleView.cells(for: "12 月计划", limit: 4)
        #expect(date.map(\.text) == ["12", "月", "计", "划"])
        let mixed = VerticalNoteTitleView.cells(for: "设计 AI", limit: 4)
        #expect(mixed.last?.sideways == true)
        #expect(mixed.last?.text == "AI")
        let long = VerticalNoteTitleView.cells(for: "👩🏻‍💻工作备忘", limit: 3)
        #expect(long.map(\.text) == ["👩🏻‍💻", "工", "⋮"])
    }

    @Test("A lifted sheet stays at the same screen position across the panel resize")
    func padHandoffGeometry() {
        let screen = CGRect(x: -1512, y: 52, width: 1512, height: 908)
        for edge in DeckEdge.allCases {
            for scale in [0.7, 1.0, 1.8] {
                for count in [0, 1, 5, 18] {
                    func panel(_ phase: DeckPhase) -> CGRect {
                        DeckGeometry.panelFrame(
                            for: phase, edge: edge, restStyle: .pill, scale: scale,
                            noteCount: count, isShowingAllTabs: true, visibleFrame: screen
                        )
                    }
                    let fan = panel(.fanned)
                    let editor = panel(.expanded(NoteID("draft")))
                    let pad = DeckGeometry.padSize(scale: scale, edge: edge)
                    let tail = DeckGeometry.Controls(scale: scale, bottom: edge == .bottom).menuLength
                    let button = CGRect(
                        x: edge == .bottom ? fan.width - tail - pad.width : edge == .left ? 0 : fan.width - pad.width,
                        y: fan.height - pad.height - (edge == .bottom ? 0 : tail),
                        width: pad.width, height: pad.height
                    )
                    let lift = DeckPadLift.fromPad(in: button, scale: scale, edge: edge)
                    if edge == .bottom {
                        #expect(lift.center.x < button.midX)
                        #expect(lift.center.y == button.midY)
                        #expect(lift.offset.width == 0)
                        #expect(lift.offset.height < 0)
                    } else {
                        #expect(lift.center.x == button.midX)
                        #expect(lift.center.y < button.midY)
                    }
                    #expect(lift.center.y - lift.size.height / 2 >= button.minY)
                    let motion = DeckPadTransition(lift: lift, fan: fan, editor: editor)
                    let canvas = motion.canvas(for: editor)
                    let paper = CGRect(x: edge == .bottom ? 11 : edge == .right ? 16 : 6, y: 10,
                                       width: editor.width - 22, height: editor.height - 26)
                    let start = motion.frame(at: 0, destination: paper)
                    let expectedX = fan.minX + lift.center.x + lift.offset.width
                    let expectedY = fan.maxY - lift.center.y - lift.offset.height
                    #expect(abs(canvas.minX + start.midX - expectedX) < 0.01)
                    #expect(abs(canvas.maxY - start.midY - expectedY) < 0.01)
                    #expect(abs(start.width - lift.size.width * lift.zoom) < 0.01)
                    #expect(canvas.maxY == editor.maxY)
                    #expect(start.maxY <= canvas.height)
                    let anchor = CGPoint(x: edge == .bottom ? canvas.width / 2 : edge == .right ? canvas.width : 0,
                                         y: edge == .bottom ? canvas.height : canvas.height / 2)
                    let cover = start.applying(motion.coverTransform(at: 0, around: anchor))
                    let factor = DeckPadTransition.landingScale
                    #expect(abs(anchor.x + (cover.midX - anchor.x) * factor - start.midX) < 0.01)
                    #expect(abs(anchor.y + (cover.midY - anchor.y) * factor - start.midY) < 0.01)
                    #expect(abs(cover.width * factor - start.width) < 0.01)
                    #expect(motion.coverTransform(at: 1, around: anchor).isIdentity)
                    let angle = abs(lift.angle) * .pi / 180
                    let corner = cover.width * (cos(angle) + sin(angle)) / 2
                    #expect(cover.midX + corner <= canvas.width)
                    #expect(cover.midY + corner <= canvas.height)
                    for t in stride(from: 0.0, through: 1.0, by: 0.05) {
                        let box = motion.frame(at: t, destination: paper)
                        if edge == .bottom {
                            let baseline = start.maxY * (1 - t) + paper.maxY * t
                            #expect(abs(box.maxY - baseline) <= 3 * scale + 0.01)
                        }
                        let radians = lift.angle * (1 - t) * .pi / 180
                        let reach = (box.width * cos(radians) + box.height * abs(sin(radians))) / 2
                        #expect(box.midX - reach >= 0)
                        #expect(box.midX + reach <= canvas.width)
                    }
                    #expect(motion.frame(at: 1, destination: paper) == paper)
                }
            }
        }
    }

    @Test("A custom compact limit moves the overflow button and keeps each visible tab in the fold")
    func customTabLimit() {
        let screen = CGRect(x: -3000, y: 40, width: 3000, height: 2400)
        for edge in DeckEdge.allCases {
            let bottom = edge == .bottom
            let step = bottom ? DeckGeometry.bottomTabStep : DeckGeometry.tabStep
            for limit in AppSettings.deckTabLimitRange {
                func frame(_ count: Int, all: Bool = false) -> CGRect {
                    DeckGeometry.panelFrame(for: .fanned, edge: edge, restStyle: .pill, scale: 1, noteCount: count,
                                            isShowingAllTabs: all, tabLimit: limit, visibleFrame: screen)
                }
                func length(_ frame: CGRect) -> CGFloat { bottom ? frame.width : frame.height }
                let count = limit + 2
                let compact = frame(count)
                let expanded = frame(count, all: true)
                #expect(frame(limit) == frame(limit, all: true))
                #expect(frame(limit + 1) == compact)
                #expect(length(expanded) - length(compact) == 2 * step)
                let fold = DeckFoldLayout(progress: 1, count: count, showAll: false, edge: edge,
                                          scale: 1, canvasLength: length(compact), tabLimit: limit)
                #expect(fold.tabCount == limit)
                #expect(fold.markerCount == min(limit + 1, DeckGeometry.maxPillMarkers))
                let motion = DeckOverflowLayout(compact: compact, expanded: expanded, edge: edge,
                                                scale: 1, count: count, canCreate: true, tabLimit: limit)
                #expect(motion.visibleCount == 2)
                let origin = DeckGeometry.gripHeight(scale: 1) + DeckGeometry.stackInset(bottom: bottom)
                let button = fold.sheet(limit)
                #expect(button.minY > fold.sheet(limit - 1).maxY)
                let firstShift = motion.sheet(0, progress: 0).shift
                #expect(abs(origin + CGFloat(limit) * step + firstShift - button.minY) < 0.01)
            }
        }
    }

    @Test("Overflow sheets leave the folded stack in order and land at full size on every edge")
    func overflowPaperHandoff() {
        let screen = CGRect(x: -3200, y: 30, width: 3200, height: 2200)
        for edge in DeckEdge.allCases {
            let bottom = edge == .bottom
            for scale: CGFloat in [0.7, 1, 1.8] {
                for count in [6, 8, 12] {
                    func frame(_ all: Bool) -> CGRect {
                        DeckGeometry.panelFrame(for: .fanned, edge: edge, restStyle: .alwaysOpen, scale: scale,
                                                noteCount: count, isShowingAllTabs: all, position: 0.75, visibleFrame: screen)
                    }
                    let compact = frame(false)
                    let motion = DeckOverflowLayout(compact: compact, expanded: frame(true), edge: edge,
                                                    scale: scale, count: count, canCreate: true)
                    let fold = DeckFoldLayout(progress: 1, count: count, showAll: false, edge: edge,
                                              scale: scale, canvasLength: bottom ? compact.width : compact.height)
                    let first = AppSettings.defaultDeckTabLimit
                    let source = fold.sheet(first)
                    let step = bottom ? DeckGeometry.bottomTabStep : DeckGeometry.tabStep
                    let length = bottom ? DeckGeometry.bottomSheetWidth : DeckGeometry.sheetHeight
                    #expect(motion.visibleCount == count - first)
                    for ordinal in 0..<motion.visibleCount {
                        let start = motion.sheet(ordinal, progress: 0)
                        let end = motion.sheet(ordinal, progress: 1)
                        let seam = DeckGeometry.gripHeight(scale: scale)
                            + (DeckGeometry.stackInset(bottom: bottom) + CGFloat(ordinal + first) * step) * scale
                        #expect(abs(seam + start.shift - source.minY * scale) < 0.01)
                        #expect(abs(start.length - source.height * scale) < 0.01)
                        #expect(start.travel == 0 && end.travel == 1)
                        #expect(abs(end.shift) < 0.01 && abs(end.length - length * scale) < 0.01)
                        if ordinal > 0 {
                            let before = motion.travel(ordinal - 1, progress: 0.5)
                            #expect(before >= motion.travel(ordinal, progress: 0.5))
                        }
                    }
                    if motion.visibleCount > 1 {
                        #expect(motion.travel(0, progress: 0.1) > motion.travel(1, progress: 0.1))
                    }
                }
            }
        }
    }

    @Test("Overflow animates only the sheets visible on screen, including the partial last one")
    func overflowScreenLimit() {
        let screen = CGRect(x: 0, y: 0, width: 1280, height: 900)
        for edge in DeckEdge.allCases {
            func motion(_ count: Int) -> DeckOverflowLayout {
                func frame(_ all: Bool) -> CGRect {
                    DeckGeometry.panelFrame(for: .fanned, edge: edge, restStyle: .pill, scale: 1,
                                            noteCount: count, isShowingAllTabs: all, visibleFrame: screen)
                }
                return DeckOverflowLayout(compact: frame(false), expanded: frame(true), edge: edge,
                                          scale: 1, count: count, canCreate: true)
            }
            let rail = motion(1000)
            let expected = edge == .bottom ? 5 : 7
            #expect(rail.visibleCount == expected)
            #expect(rail.duration == motion(20).duration)
            for tick in 0...60 {
                let t = CGFloat(tick) / 60
                let last = rail.sheet(rail.visibleCount - 1, progress: t)
                #expect(last.length > 0 && last.shift.isFinite)
                #expect(last.travel >= 0 && last.travel <= 1)
            }
        }
    }

    @Test("A fold starts at the resting paper's screen coordinates and lands on the same tab seams")
    func foldAnchorsAndSeams() {
        let screen = CGRect(x: -1440, y: 31, width: 1440, height: 900)
        for edge in DeckEdge.allCases {
            let bottom = edge == .bottom
            for scale: CGFloat in [0.7, 1, 1.8] {
                for position: CGFloat in [0, 0.15, 0.5, 0.92, 1] {
                    func panel(_ phase: DeckPhase) -> CGRect {
                        DeckGeometry.panelFrame(for: phase, edge: edge, restStyle: .pill,
                                                scale: scale, noteCount: 7, isShowingAllTabs: false,
                                                position: position, visibleFrame: screen)
                    }
                    let small = panel(.rest)
                    let large = panel(.fanned)
                    func layout(_ progress: CGFloat, in frame: CGRect) -> DeckFoldLayout {
                        DeckFoldLayout(progress: progress, count: 7, showAll: false, edge: edge,
                                       scale: scale, canvasLength: bottom ? frame.width : frame.height)
                    }
                    let delta = bottom ? small.minX - large.minX : large.maxY - small.maxY
                    let rest = layout(0, in: small)
                    let start = layout(0, in: large)
                    let landed = layout(1, in: large)
                    for i in 0..<DeckGeometry.maxPillMarkers {
                        #expect(abs((start.sheet(i).minY - rest.sheet(i).minY) * scale - delta) <= 1)
                    }
                    let step = bottom ? DeckGeometry.bottomTabStep : DeckGeometry.tabStep
                    let first = DeckGeometry.gripHeight(scale: scale) / scale + DeckGeometry.stackInset(bottom: bottom)
                    for i in 0..<AppSettings.defaultDeckTabLimit {
                        #expect(abs(landed.sheet(i).minY - (first + CGFloat(i) * step)) < 0.001)
                    }
                    #expect(landed.sheet(5).minY > landed.sheet(4).maxY)
                }
            }
        }
    }

    @Test("Reversing a fold retraces continuous paper seams and keeps the empty pad centred")
    func continuousFold() {
        for edge in DeckEdge.allCases {
            let bottom = edge == .bottom
            let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
            for count in [0, 1, 2, 5, 7] {
                let frame = DeckGeometry.panelFrame(for: .fanned, edge: edge, restStyle: .pill,
                                                    scale: 1, noteCount: count, isShowingAllTabs: false,
                                                    visibleFrame: screen)
                let length = bottom ? frame.width : frame.height
                func sample(_ t: CGFloat) -> DeckFoldLayout {
                    DeckFoldLayout(progress: t, count: count, showAll: false, edge: edge,
                                   scale: 1, canvasLength: length)
                }
                if count == 0 {
                    let pad = sample(1).sheet(0)
                    #expect(pad.width == 30 && pad.height == 30)
                    #expect(abs(pad.midY - length / 2) < 10)
                }
                let visible = max(1, min(count, AppSettings.defaultDeckTabLimit))
                var previous = sample(0)
                for tick in 1...120 {
                    let layout = sample(CGFloat(min(tick, 120 - tick)) / 60)
                    for i in 0..<visible {
                        let sheet = layout.sheet(i)
                        #expect(sheet.height > 0 && sheet.minY >= 0 && sheet.maxY <= length)
                        #expect(abs(sheet.midY - previous.sheet(i).midY) < length / 25)
                        if i > 0 {
                            #expect(sheet.minY <= layout.sheet(i - 1).maxY + 0.001)
                        }
                    }
                    previous = layout
                }
            }
        }
    }

    @Test("The wire slides behind the bezel and returns to the cover before the rest panel shrinks")
    func clipPath() {
        for edge in DeckEdge.allCases {
            for length: CGFloat in [350, 600, 920] {
                func layout(_ progress: CGFloat) -> DeckFoldLayout {
                    DeckFoldLayout(progress: progress, count: 6, showAll: false, edge: edge,
                                   scale: 1, canvasLength: length)
                }
                let rest = layout(0)
                #expect(rest.clipOrigin == CGPoint(x: 0, y: rest.sheet(0).minY))
                let open = layout(DeckFoldLayout.handoffStart)
                #expect(open.clipOrigin.x < -DeckGeometry.pillTargetDepth)
                var previous = rest.clipOrigin
                for tick in 1...120 {
                    let pose = layout(CGFloat(min(tick, 120 - tick)) / 60)
                    #expect(abs(pose.clipOrigin.x - previous.x) < 1.5)
                    #expect(abs(pose.clipOrigin.y - pose.sheet(0).minY) <= 16.001)
                    previous = pose.clipOrigin
                }
                #expect(previous == rest.clipOrigin)
            }
        }
    }

    @Test("Resting paper fits inside the wake area at all edges, even with an empty or overflowing workspace")
    func pillPaperFitsWakeTarget() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        for count in [0, 1, 2, 5, 6, 20] {
            let length = DeckGeometry.pillPaperLength(count: count)
            #expect(length == DeckGeometry.pillPaperLength(count: min(max(1, count), DeckGeometry.maxPillMarkers)))
            for scale in [0.7, 1.0, 1.8] {
                for edge in DeckEdge.allCases {
                    let frame = DeckGeometry.panelFrame(
                        for: .rest, edge: edge, restStyle: .pill, scale: scale, noteCount: count,
                        isShowingAllTabs: false, visibleFrame: screen
                    )
                    let along = edge == .bottom ? frame.width : frame.height
                    let depth = edge == .bottom ? frame.height : frame.width
                    #expect(length * scale < along)
                    #expect(DeckGeometry.pillDepth * scale < depth)
                }
            }
        }
    }

    @Test("DeckGeometry docks flush to left/right screen edges and scales cleanly")
    func deckGeometryAnchoringAndSizing() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)

        let rightPill = DeckGeometry.panelFrame(
            for: .rest,
            edge: .right,
            restStyle: .pill,
            scale: 1.0,
            noteCount: 4,
            isShowingAllTabs: false,
            visibleFrame: screen
        )
        #expect(rightPill.maxX == screen.maxX)
        #expect(rightPill.midY == screen.midY)
        #expect(DeckGeometry.verticalPosition(for: rightPill.offsetBy(dx: 0, dy: 1000), in: screen) == 0)
        #expect(DeckGeometry.verticalPosition(for: rightPill.offsetBy(dx: 0, dy: -1000), in: screen) == 1)
        #expect(rightPill.width <= 30)

        let leftExpanded = DeckGeometry.panelFrame(
            for: .expanded(NoteID("n1")),
            edge: .left,
            restStyle: .pill,
            scale: 1.0,
            noteCount: 4,
            isShowingAllTabs: false,
            visibleFrame: screen
        )
        #expect(leftExpanded.minX == screen.minX)
        #expect(leftExpanded.width >= 380)
        #expect(leftExpanded.minY >= screen.minY + 16)
        #expect(leftExpanded.maxY <= screen.maxY - 16)

        let collapsedFan = DeckGeometry.panelFrame(
            for: .fanned,
            edge: .right,
            restStyle: .pill,
            scale: 1.0,
            noteCount: 10,
            isShowingAllTabs: false,
            visibleFrame: screen
        )
        let expandedFan = DeckGeometry.panelFrame(
            for: .fanned,
            edge: .right,
            restStyle: .pill,
            scale: 1.0,
            noteCount: 10,
            isShowingAllTabs: true,
            visibleFrame: screen
        )
        #expect(expandedFan.height > collapsedFan.height)
    }

    @Test("Tab tilt stays stable across redraws, mirrors across sides and lies flat on the bottom")
    func deckTabOrganicLayoutDeterminismAndVariety() {
        let ids = (0..<8).map { NoteID("mock://organic/\($0)") }
        let angles = ids.enumerated().map { index, id in
            DeckTabOrganicLayout.restingAngle(for: id, index: index, edge: .right)
        }
        // Preserve the established seed and slot sequence for live and travelling paper.
        #expect(abs(angles[0] + 0.5558659130906677) < 1e-12)
        #expect(angles.map { $0.sign } == [.minus, .plus, .minus, .plus, .plus, .minus, .minus, .plus])
        #expect(Set(angles.map { abs($0) }).count == ids.count)
        for (index, id) in ids.enumerated() {
            let angle = angles[index]
            #expect(abs(angle) >= 1.4 * 0.34 && abs(angle) <= 3.8 * 0.34)
            #expect(DeckTabOrganicLayout.restingAngle(for: id, index: index, edge: .right) == angle)
            #expect(DeckTabOrganicLayout.restingAngle(for: id, index: index + 8, edge: .right) == angle)
            #expect(DeckTabOrganicLayout.restingAngle(for: id, index: index, edge: .left) == -angle)
            #expect(DeckTabOrganicLayout.restingAngle(for: id, index: index, edge: .bottom) == 0)
        }
    }

    @Test("DeckTabDragOutcome resolves trash delete, editor/reorder acceptance, cancel, and floating detach accurately")
    func deckTabDragOutcomeResolution() {
        let deckFrame = CGRect(x: 1366, y: 200, width: 74, height: 480)
        let outsidePoint = CGPoint(x: 720, y: 500)
        let insideDeckPoint = CGPoint(x: 1390, y: 360)

        // Dropped onto macOS Dock Trash -> delete note.
        #expect(
            DeckTabDragOutcome.resolve(
                operation: .delete,
                screenPoint: CGPoint(x: 1200, y: 24),
                sourceDeckFrame: deckFrame,
                wasCancelledByEscape: false
            ) == .deleteNote
        )

        // Accepted by an external text editor (.copy) or sibling tab reorder (.move) -> keep note intact.
        #expect(
            DeckTabDragOutcome.resolve(
                operation: .copy,
                screenPoint: outsidePoint,
                sourceDeckFrame: deckFrame,
                wasCancelledByEscape: false
            ) == .deliveredOrReordered
        )
        #expect(
            DeckTabDragOutcome.resolve(
                operation: .move,
                screenPoint: insideDeckPoint,
                sourceDeckFrame: deckFrame,
                wasCancelledByEscape: false
            ) == .deliveredOrReordered
        )

        // Dropped on an unresponsive area outside the deck -> detach into standalone floating window at cursor.
        #expect(
            DeckTabDragOutcome.resolve(
                operation: [],
                screenPoint: outsidePoint,
                sourceDeckFrame: deckFrame,
                wasCancelledByEscape: false
            ) == .detachToFloating(outsidePoint)
        )

        // Dropped back over the deck itself or cancelled via Escape -> cancel without spawning a floating window.
        #expect(
            DeckTabDragOutcome.resolve(
                operation: [],
                screenPoint: insideDeckPoint,
                sourceDeckFrame: deckFrame,
                wasCancelledByEscape: false
            ) == .cancelled
        )
        #expect(
            DeckTabDragOutcome.resolve(
                operation: [],
                screenPoint: outsidePoint,
                sourceDeckFrame: deckFrame,
                wasCancelledByEscape: true
            ) == .cancelled
        )
    }

    @Test("A cold drag never exports a summary and a ready drag preserves the entire text")
    @MainActor
    func workspaceStorePlainTextForDragResolution() async throws {
        var samples = MockNoteBackend.defaultSampleNotes()
        let id = samples[0].summary.id
        let text = "今日待办清单\n" + String(repeating: "分项\n", count: 4096) + "最后一行"
        samples[0].plainText = text
        samples[0].htmlBody = "<div>" + text.replacing("\n", with: "<br>") + "</div>"
        let (started, signal) = AsyncStream<Void>.makeStream()
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let backend = MockNoteBackend(notes: samples, beforeRead: {
            signal.yield()
            for await _ in gate { break }
        })
        let store = WorkspaceStore(backend: backend, metadataStore: InMemoryMetadataStore())
        await store.loadFolders()
        await store.refreshActiveWorkspace()

        func session(_ id: NoteID) -> DeckTabDragSessionSource {
            DeckTabDragSessionSource(
                noteID: id, isLocked: store.note(for: id)?.isLocked ?? true,
                resolveSourceDeckFrame: { .zero }, resolvePlainText: { store.plainTextForDrag(id: id) },
                onDragStateChanged: { _ in }, onDetachToFloating: { _ in }, onDeleteNote: {}
            )
        }

        let prefetch = Task {
            defer { signal.finish() }
            return try await store.loadNoteContent(id: id, prefetch: true)
        }
        for await _ in started { break }
        let drag = session(id)
        let cold = drag.makePasteboardItem()
        let waiting = drag.makePasteboardItem()
        let payload = try #require(cold.data(forType: DeckTabDragSessionSource.deckTabPasteboardType))
        #expect(try JSONDecoder().decode(DeckTabTransferItem.self, from: payload).noteID == id)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        try #require(board.writeObjects([cold]))
        #expect(board.string(forType: .string) == nil)

        release.finish()
        _ = try await prefetch.value
        // An independent receiver that asks only at drop gets the completed prefetch.
        #expect(waiting.string(forType: .string)?.utf8.elementsEqual(text.utf8) == true)
        let locked = session(NoteID("mock://note/4")).makePasteboardItem()
        #expect(!locked.types.contains(.string))

        // The note may become inaccessible after AppKit has accepted the drag.
        let revoked = drag.makePasteboardItem()
        await backend.setPermissionState(.denied)
        await store.refreshPermission()
        #expect(revoked.string(forType: .string) == nil)
    }

    @Test("Grip drag recovers cleanly when mouseUp is completely lost without leaving the deck invisible or dragging stuck",
          .deckDisplay, .deckMotion)
    @MainActor
    func gripDragRecoversWhenMouseUpIsCompletelyLost() async throws {
        let desktop = try #require(NSScreen.screens.first)
        let suite = "com.stickynote.tests.grip-lost-up.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = AppSettings(defaults: defaults)
        settings.deckRestStyle = .alwaysOpen
        settings.deckEdge = .right
        let store = WorkspaceStore(backend: MockNoteBackend(), metadataStore: InMemoryMetadataStore())
        await store.refreshPermission()
        await store.loadFolders()
        await store.switchWorkspace(to: MockNoteBackend.sampleWorkspaceFolderID)

        let deck = DeckController(workspaceStore: store, themeManager: ThemeManager(), appSettings: settings)
        deck.show()
        defer { deck.teardown() }

        let panel = try #require(deck.panel)
        let root = try #require(panel.contentView)
        let screen = try #require(panel.screen).visibleFrame

        func grip(in node: NSView) -> DeckPositionHandle.Grip? {
            if let handle = node as? DeckPositionHandle.Grip { return handle }
            for child in node.subviews {
                if let handle = grip(in: child) { return handle }
            }
            return nil
        }

        func makeEvent(_ type: NSEvent.EventType, at point: CGPoint) throws -> NSEvent {
            let event = try #require(NSEvent.mouseEvent(
                with: type,
                location: panel.convertPoint(fromScreen: point),
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1
            ))
            event.cgEvent?.location = CGPoint(x: point.x, y: desktop.frame.maxY - point.y)
            return event
        }

        deck.stateMachine.pointerEnteredDeck()
        root.layoutSubtreeIfNeeded()
        let handle = try #require(grip(in: root))

        // 1. Hardware button held during drag, then released with NO mouseUp event ever delivered.
        var simulatedButtons = 1
        panel.isGripButtonPressed = { simulatedButtons & 1 != 0 }

        let grab = handle.convert(CGPoint(x: handle.bounds.midX, y: handle.bounds.midY), to: nil)
        handle.mouseDown(with: try makeEvent(.leftMouseDown, at: panel.convertPoint(toScreen: grab)))
        #expect(deck.stateMachine.isDragging)

        handle.mouseDragged(with: try makeEvent(.leftMouseDragged, at: CGPoint(x: screen.midX, y: screen.midY)))
        #expect(deck.stateMachine.isTransferring)
        #expect(root.alphaValue == 0)

        // Simulate macOS swallowing mouseUp completely: only hardware button state flips to 0.
        simulatedButtons = 0
        let recovered = await Self.waitUntil(timeout: .seconds(2)) {
            !deck.stateMachine.isDragging && !deck.stateMachine.isTransferring && root.alphaValue == 1
        }
        #expect(recovered)
        #expect(!deck.stateMachine.isDragging)
        #expect(!deck.stateMachine.isTransferring)
        #expect(root.alphaValue == 1)

        // 2. Active Space change mid-drag cancels transfer immediately even while button is still held.
        simulatedButtons = 1
        root.layoutSubtreeIfNeeded()
        let handle2 = try #require(grip(in: root))
        let notifications = NotificationCenter()
        handle2.workspaceNotifications = notifications
        let grab2 = handle2.convert(CGPoint(x: handle2.bounds.midX, y: handle2.bounds.midY), to: nil)
        handle2.mouseDown(with: try makeEvent(.leftMouseDown, at: panel.convertPoint(toScreen: grab2)))
        handle2.mouseDragged(with: try makeEvent(.leftMouseDragged, at: CGPoint(x: screen.midX, y: screen.midY)))
        #expect(deck.stateMachine.isDragging && deck.stateMachine.isTransferring)

        notifications.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        let cancelled = await Self.waitUntil(timeout: .milliseconds(500)) {
            !deck.stateMachine.isDragging && !deck.stateMachine.isTransferring && root.alphaValue == 1
        }
        #expect(cancelled)

        // Down and drag were queued, but hardware already reports up before either is dispatched.
        simulatedButtons = 0
        let handle3 = try #require(grip(in: root))
        handle3.mouseDown(with: try makeEvent(.leftMouseDown, at: panel.convertPoint(toScreen: grab2)))
        handle3.mouseDragged(with: try makeEvent(.leftMouseDragged, at: CGPoint(x: screen.midX, y: screen.midY)))
        #expect(deck.stateMachine.isDragging && deck.stateMachine.isTransferring)
        #expect(await Self.waitUntil(timeout: .seconds(2)) {
            !deck.stateMachine.isDragging && !deck.stateMachine.isTransferring && root.alphaValue == 1
        })
        #expect(panel.activeDragCanceller == nil && panel.activeDragFinisher == nil)

        // A same-edge drag has no transfer canvas to notice that the panel was hidden.
        simulatedButtons = 1
        let active = try #require(grip(in: root))
        let point = panel.convertPoint(toScreen: active.convert(.zero, to: nil))
        active.mouseDown(with: try makeEvent(.leftMouseDown, at: point))
        let staleFinish = try #require(panel.activeDragFinisher)
        deck.hide()
        #expect(!deck.stateMachine.isDragging && panel.activeDragCanceller == nil)
        deck.show()
        let next = try #require(grip(in: root))
        next.mouseDown(with: try makeEvent(.leftMouseDown, at: point))
        staleFinish()
        #expect(deck.stateMachine.isDragging)
        deck.teardown()
        #expect(!deck.stateMachine.isDragging && panel.activeDragCanceller == nil)
    }

    // MARK: - Helper

    @MainActor
    private static func showWithScriptedHover(_ deck: DeckController) throws -> DeckPanel {
        // Gate automatic per-tab previews, then take over panel-wide hover.
        // Individual grip/menu tracking areas and their hit testing stay live.
        deck.presentationState.isReturningTab = true
        deck.show()
        let panel = try #require(deck.panel)
        try #require(panel.isVisible)
        let host = try #require(panel.contentView as? any ScriptedHoverHost)
        host.useScriptedHover()
        return panel
    }

    @MainActor
    private static func waitUntil(
        timeout: Duration = .milliseconds(600),
        pollInterval: Duration = .milliseconds(10),
        condition: () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now >= deadline {
                return false
            }
            try? await Task.sleep(for: pollInterval)
        }
        return true
    }
}
