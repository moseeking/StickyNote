import CoreGraphics
import Foundation

/// Pure window placement and clamping math for independent floating sticky note windows.
nonisolated enum FloatingWindowGeometry {
    static let defaultSize = CGSize(width: 344, height: 384)
    static let minimumSize = CGSize(width: 260, height: 220)
    static let screenMargin: CGFloat = 16
    static let cascadeStep: CGFloat = 28

    // Shared by the SwiftUI paper, AppKit backing and drag placement.
    static let topPadding: CGFloat = 10
    static let bottomPadding: CGFloat = 18
    static let horizontalPadding: CGFloat = 14
    // The detached window resizes independently of the edge deck zoom.
    static let paperScale: CGFloat = 1
    static let paperRadius = DeckPaperFormat.editor.radius(paperScale)
    static let gutterWidth = DeckPaperFormat.editor.gutterWidth(paperScale)

    static func paperRect(in bounds: CGRect) -> CGRect {
        CGRect(
            x: bounds.minX + horizontalPadding, y: bounds.minY + bottomPadding,
            width: max(0, bounds.width - 2 * horizontalPadding),
            height: max(0, bounds.height - topPadding - bottomPadding)
        )
    }

    /// Computes a visible, non-overlapping initial frame for a floating note window.
    ///
    /// When an explicit `anchorPoint` is provided (for example from a drag-to-detach gesture),
    /// the window opens near the pointer while preserving any previously saved size.
    static func resolveInitialFrame(
        savedFrame: NoteRect?,
        anchorPoint: CGPoint?,
        visibleFrame: CGRect,
        existingFrames: [CGRect] = []
    ) -> CGRect {
        if let savedFrame, anchorPoint == nil {
            return clamp(toCGRect(savedFrame), within: visibleFrame)
        }

        let size = openingSize(savedFrame, within: visibleFrame)

        var candidate: CGRect
        if let anchorPoint {
            candidate = CGRect(
                x: anchorPoint.x - size.width * 0.5,
                y: anchorPoint.y - size.height * 0.72,
                width: size.width,
                height: size.height
            )
        } else {
            candidate = CGRect(
                x: visibleFrame.midX - size.width * 0.5,
                y: visibleFrame.midY - size.height * 0.5,
                width: size.width,
                height: size.height
            )
        }

        candidate = clamp(candidate, within: visibleFrame)

        // Cascade slightly if another floating window already occupies nearly the same origin.
        var attempts = 0
        while attempts < 8 && existingFrames.contains(where: { isNearlySameOrigin($0, candidate) }) {
            candidate.origin.x += cascadeStep
            candidate.origin.y -= cascadeStep
            candidate = clamp(candidate, within: visibleFrame)
            attempts += 1
        }

        return CGRect(
            x: round(candidate.origin.x),
            y: round(candidate.origin.y),
            width: round(candidate.width),
            height: round(candidate.height)
        )
    }

    /// Computes a pixel-matched initial frame and cursor grab offset when tearing an expanded note
    /// directly out of the EdgeDeck by dragging its top adhesive header strip.
    static func resolveLiveDetachPlacement(
        savedFrame: NoteRect?,
        grabScreenPoint: CGPoint,
        currentScreenPoint: CGPoint,
        headerTopY: CGFloat,
        sourceWindowFrame: CGRect,
        deckEdge: DeckEdge,
        deckScale: Double,
        visibleFrame: CGRect
    ) -> (frame: CGRect, grabOffset: CGPoint) {
        let bounded = openingSize(savedFrame, within: visibleFrame)
        let size = CGSize(width: round(bounded.width), height: round(bounded.height))

        // Match `FloatingNoteRootView`'s shadow padding (top: 10, horizontal: 14) and `ExpandedDeckNoteView`'s
        // paper sheet insets so the torn-off sticky note spawns pixel-locked under the user's cursor.
        let deckGutterWidth = DeckPaperFormat.editor.gutterWidth(deckScale)
        let editorLeftX = deckEdge == .right
            ? sourceWindowFrame.minX + 16 + deckGutterWidth
            : sourceWindowFrame.minX + (deckEdge == .bottom ? 11 : 6)

        let rawGrabX = grabScreenPoint.x - editorLeftX
        let maxEditorGrabX = max(44, size.width - horizontalPadding * 2 - (deckEdge == .bottom ? 0 : gutterWidth) - 44)
        let clampedEditorGrabX = min(max(rawGrabX, 44), maxEditorGrabX)
        let grabOffsetX = round(clampedEditorGrabX + horizontalPadding + (deckEdge == .right ? gutterWidth : 0))

        let offsetFromHeaderTop = min(max(headerTopY - grabScreenPoint.y, 4), 34)
        let grabOffsetY = round(size.height - topPadding - (deckEdge == .bottom ? gutterWidth : 0) - offsetFromHeaderTop)

        let origin = CGPoint(
            x: round(currentScreenPoint.x - grabOffsetX),
            y: round(currentScreenPoint.y - grabOffsetY)
        )
        return (
            frame: CGRect(origin: origin, size: size),
            grabOffset: CGPoint(x: grabOffsetX, y: grabOffsetY)
        )
    }

    // Three toolbar buttons can cover the first 91 points on the
    // exposed side. Leave a usable grip even when part of the note is offscreen.
    private static let minVisibleHeaderWidth: CGFloat = 128
    private static let minVisibleHeaderHeight: CGFloat = 42

    /// Prefer the centre as before. At a desktop gap or after a screen
    /// change, pick the screen still showing the largest area of paper.
    static func preferredScreen(for frame: CGRect, in screens: [CGRect]) -> CGRect? {
        let center = CGPoint(x: frame.midX, y: frame.midY)
        if let centered = screens.first(where: { $0.contains(center) }) { return centered }
        let paper = paperRect(in: frame)
        var result = screens.first
        var best: CGFloat = 0
        for screen in screens {
            let overlap = screen.intersection(paper)
            guard !overlap.isEmpty else { continue }
            let area = overlap.width * overlap.height
            if area > best {
                result = screen
                best = area
            }
        }
        return result
    }

    /// A shadow or a corner of the text area alone cannot move the window.
    /// Preserve intentionally straddling windows when their grip is accessible.
    static func frameAfterScreenChange(_ frame: CGRect, in screens: [CGRect]) -> CGRect {
        let paper = paperRect(in: frame)
        for screen in screens where paper.maxY <= screen.maxY && paper.maxY - minVisibleHeaderHeight >= screen.minY {
            if screen.intersection(paper).width >= minVisibleHeaderWidth { return frame }
        }
        guard let target = preferredScreen(for: frame, in: screens) else { return frame }
        return clamp(frame, within: target)
    }

    /// Keep the opposite edge fixed when the header straddles two vertically stacked displays.
    static func topResizeHeight(for frame: CGRect, in screens: [CGRect]) -> CGFloat {
        let paper = paperRect(in: frame)
        var closest: CGFloat?
        var leastHorizontalCorrection = CGFloat.infinity
        for screen in screens {
            // Dragging a top corner can shrink the visible header below the grab width.
            // Still enforce the vertical limit on the nearest screen while resizing.
            let overlap = min(paper.maxX, screen.maxX) - max(paper.minX, screen.minX)
            let correction = max(0, minVisibleHeaderWidth - overlap)
            guard correction <= leastHorizontalCorrection else { continue }
            let lower = max(minimumSize.height, screen.minY + minVisibleHeaderHeight + topPadding - frame.minY)
            let upper = screen.maxY + topPadding - frame.minY
            guard lower <= upper else { continue }
            let height = min(upper, max(lower, frame.height))
            if correction == leastHorizontalCorrection, let closest,
               abs(closest - frame.height) <= abs(height - frame.height) { continue }
            leastHorizontalCorrection = correction
            closest = height
        }
        return closest ?? frame.height
    }

    /// A corner resize may also leave too little horizontal grip. Preserve the
    /// user's size and move only as far as needed to make one header reachable.
    static func settleResize(_ frame: CGRect, in screens: [CGRect]) -> CGRect {
        func distance(_ candidate: CGRect) -> CGFloat {
            hypot(candidate.minX - frame.minX, candidate.minY - frame.minY)
        }
        return screens.map { settleDroppedFrame(frame, within: $0) }
            .min { distance($0) < distance($1) } ?? frame
    }

    /// Keeps the user's exact dropped position unless the top header strip would become unreachable
    /// (for example tucked behind the macOS menu bar or off-screen).
    static func settleDroppedFrame(_ frame: CGRect, within visibleFrame: CGRect) -> CGRect {
        let maxOriginY = visibleFrame.maxY - frame.height + topPadding
        let minOriginY = visibleFrame.minY - frame.height + topPadding + minVisibleHeaderHeight
        let settledY = min(max(frame.origin.y, minOriginY), maxOriginY)

        let minOriginX = visibleFrame.minX - frame.width + horizontalPadding + minVisibleHeaderWidth
        let maxOriginX = visibleFrame.maxX - horizontalPadding - minVisibleHeaderWidth
        let settledX = min(max(frame.origin.x, minOriginX), maxOriginX)

        return CGRect(
            x: round(settledX),
            y: round(settledY),
            width: round(frame.width),
            height: round(frame.height)
        )
    }

    private static func openingSize(_ savedFrame: NoteRect?, within visibleFrame: CGRect) -> CGSize {
        let size = savedFrame.map { CGSize(width: $0.width, height: $0.height) } ?? defaultSize
        return boundedSize(size, within: visibleFrame)
    }

    private static func boundedSize(_ size: CGSize, within visibleFrame: CGRect) -> CGSize {
        let maxWidth = max(minimumSize.width, visibleFrame.width - screenMargin * 2)
        let maxHeight = max(minimumSize.height, visibleFrame.height - screenMargin * 2)
        return CGSize(width: min(max(size.width, minimumSize.width), maxWidth),
                      height: min(max(size.height, minimumSize.height), maxHeight))
    }

    /// Clamps a window frame so its size respects min/max bounds and stays fully inside `visibleFrame`.
    static func clamp(_ frame: CGRect, within visibleFrame: CGRect) -> CGRect {
        let size = boundedSize(frame.size, within: visibleFrame)
        let width = size.width, height = size.height
        let minX = visibleFrame.minX + screenMargin
        let maxX = max(minX, visibleFrame.maxX - width - screenMargin)
        let minY = visibleFrame.minY + screenMargin
        let maxY = max(minY, visibleFrame.maxY - height - screenMargin)

        let x = min(max(frame.origin.x, minX), maxX)
        let y = min(max(frame.origin.y, minY), maxY)
        return CGRect(x: round(x), y: round(y), width: round(width), height: round(height))
    }

    static func toNoteRect(_ rect: CGRect) -> NoteRect {
        NoteRect(
            x: Double(round(rect.origin.x)),
            y: Double(round(rect.origin.y)),
            width: Double(round(rect.size.width)),
            height: Double(round(rect.size.height))
        )
    }

    static func toCGRect(_ rect: NoteRect) -> CGRect {
        CGRect(x: rect.x, y: rect.y, width: rect.width, height: rect.height)
    }

    private static func isNearlySameOrigin(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.origin.x - rhs.origin.x) < 16 && abs(lhs.origin.y - rhs.origin.y) < 16
    }
}
