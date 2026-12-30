import AppKit
import Foundation

/// AppKit interaction overlay for each edge-deck sticky tab, coordinating single-click opening,
/// native `NSDraggingSession` drags (paste plain text into editors, trash onto macOS Dock Trash,
/// or detach to a standalone floating window on unresponsive spots), and internal tab reordering.
@MainActor
final class DeckTabDragNSView: NSView {
    private static let dragThreshold: CGFloat = 6
    var tracking = MouseDragTracking()

    var paper: DeckTabPaper?
    var edge: DeckEdge = .right
    var isPreview = false
    var noteID: NoteID = NoteID("")

    var onOpen: (() -> Void)?
    var onPrefetchContent: (() -> Void)?
    var onResolvePlainText: (() -> String?)?
    var onPressChanged: ((Bool) -> Void)?
    var onSort: ((DeckSortEvent) -> Void)?
    var onDragStateChanged: ((Bool) -> Void)?
    var onDropTargetChanged: ((Bool) -> Void)?
    var onReorder: ((NoteID) -> Void)?
    var onDetachToFloating: ((CGPoint) -> Void)?
    var onDeleteNote: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([DeckTabDragSessionSource.deckTabPasteboardType])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            super.mouseDown(with: event)
            return
        }
        guard let sourceWindow = window else {
            super.mouseDown(with: event)
            return
        }

        let panel = sourceWindow as? DeckPanel
        let generation = panel?.trackingGeneration
        func isCurrent() -> Bool {
            window === sourceWindow && sourceWindow.isVisible && !isHiddenOrHasHiddenAncestor
                && panel?.trackingGeneration == generation && panel?.stateMachine?.phase.isFanned != false
        }
        guard isCurrent() else { return }

        // Prefetch full note body immediately on press so lazy `.string` delivery has the entire note
        // ready by the time the user drops onto an external editor.
        onPrefetchContent?()
        onPressChanged?(true)

        let startMouse = event.cgEvent?.unflippedLocation ?? NSEvent.mouseLocation
        let capturedNoteID = noteID
        let capturedTitle = paper?.note.displayTitle ?? ""
        let capturedSnippet = paper?.note.displaySnippet ?? ""
        let capturedLocked = paper?.note.isLocked ?? true
        let capturedTokens = paper?.tokens
        let capturedOpen = onOpen
        let capturedPress = onPressChanged
        let capturedResolveText = onResolvePlainText ?? { nil }
        let capturedSort = onSort
        let capturedDragState = onDragStateChanged ?? { _ in }
        let capturedDetach = onDetachToFloating ?? { _ in }
        let capturedDelete = onDeleteNote ?? {}
        let fallbackDeckFrame = sourceWindow.frame

        let dragEdge = edge
        let horizontal = dragEdge == .bottom
        var sorting = false
        var pressed = true
        defer {
            if pressed { capturedPress?(false) }
            if sorting { capturedSort?(.cancel) }
        }

        while let nextEvent = tracking.nextEvent(while: isCurrent) {
            let currentMouse = nextEvent.cgEvent?.unflippedLocation ?? NSEvent.mouseLocation
            // Preserve the grab point even on the overhanging half of a preview.
            let travel = horizontal ? currentMouse.x - startMouse.x : startMouse.y - currentMouse.y
            if nextEvent.type == .leftMouseUp {
                if pressed {
                    capturedPress?(false)
                    pressed = false
                }
                if sorting {
                    sorting = false
                    capturedSort?(.drop(travel))
                    return
                }
                guard window === sourceWindow else { return }
                let releaseLocal = convert(sourceWindow.convertPoint(fromScreen: currentMouse), from: nil)
                if bounds.insetBy(dx: -12, dy: -12).contains(releaseLocal) {
                    capturedOpen?()
                }
                break
            }

            // `.leftMouseDragged`
            let dx = abs(currentMouse.x - startMouse.x)
            let dy = abs(currentMouse.y - startMouse.y)
            guard sorting || hypot(dx, dy) >= Self.dragThreshold else { continue }
            if pressed {
                capturedPress?(false)
                pressed = false
            }

            // Along the edge, move cards locally without exporting their text
            // or creating a floating note. Pulling away still starts a native drag.
            let along = horizontal ? dx : dy
            let across = horizontal ? dy : dx
            if (sorting || along >= across) && across < 54 {
                sorting = true
                capturedSort?(.move(travel))
                continue
            }

            let sessionSource = DeckTabDragSessionSource(
                noteID: capturedNoteID,
                isLocked: capturedLocked,
                resolveSourceDeckFrame: { [weak sourceWindow] in
                    sourceWindow?.frame ?? fallbackDeckFrame
                },
                resolvePlainText: capturedResolveText,
                onDragStateChanged: capturedDragState,
                onDetachToFloating: capturedDetach,
                onDeleteNote: capturedDelete
            )

            // The original hit area can disappear as the hover card retracts.
            // Start the native session from the stable panel content instead.
            guard let host = sourceWindow.contentView else { return }
            let startLocal = host.convert(sourceWindow.convertPoint(fromScreen: currentMouse), from: nil)
            let pasteboardItem = sessionSource.makePasteboardItem()
            let draggingItem = NSDraggingItem(pasteboardWriter: pasteboardItem)
            let draggingFrame = DeckTabDragImageRenderer.frame(at: startLocal, flipped: host.isFlipped)
            if let capturedTokens {
                let previewImage = DeckTabDragImageRenderer.makePreviewImage(
                    title: capturedTitle,
                    snippet: !capturedLocked && capturedResolveText() == nil
                        ? localized("正在准备全文，若未粘贴，请稍后再拖。")
                        : capturedSnippet,
                    isLocked: capturedLocked,
                    tokens: capturedTokens
                )
                draggingItem.setDraggingFrame(draggingFrame, contents: previewImage)
            } else {
                draggingItem.setDraggingFrame(draggingFrame, contents: nil)
            }

            // AppKit takes over the same drag. Keep the tab lifted across
            // this handoff. The session now owns the matching end callback.
            if sorting {
                sorting = false
                capturedSort?(.detach)
            }
            sessionSource.retainForActiveSession()
            let session = host.beginDraggingSession(with: [draggingItem], event: nextEvent, source: sessionSource)
            // Disable slide-back animation so dropping onto an unresponsive spot detaches immediately
            // into a standalone floating window right where the user released the mouse.
            session.animatesToStartingPositionsOnCancelOrFail = false
            break
        }
    }

    // MARK: - NSDraggingDestination (Internal Tab Reordering)

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard let draggedID = extractDraggedNoteID(from: sender), draggedID != noteID else {
            return []
        }
        onDropTargetChanged?(true)
        return .move
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard let draggedID = extractDraggedNoteID(from: sender), draggedID != noteID else {
            return []
        }
        return .move
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        onDropTargetChanged?(false)
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        onDropTargetChanged?(false)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        onDropTargetChanged?(false)
        guard let draggedID = extractDraggedNoteID(from: sender), draggedID != noteID else {
            return false
        }
        onReorder?(draggedID)
        return true
    }

    private func extractDraggedNoteID(from sender: any NSDraggingInfo) -> NoteID? {
        guard let data = sender.draggingPasteboard.data(forType: DeckTabDragSessionSource.deckTabPasteboardType),
              let item = try? JSONDecoder().decode(DeckTabTransferItem.self, from: data) else {
            return nil
        }
        return item.noteID
    }
}
