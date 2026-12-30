import SwiftUI

enum DeckSortEvent {
    case move(CGFloat), drop(CGFloat), cancel, detach
}

/// The hit boxes never follow the spring. Only the papers between the two
/// slots change position, by exactly one step, just like remove + insert.
nonisolated struct DeckSortLayout: Equatable {
    @MainActor static let slide = Animation.spring(duration: 0.135, bounce: 0.01)

    let source: Int
    let destination: Int

    func slot(for index: Int) -> Int {
        if index == source { return destination }
        if source < index && index <= destination { return index - 1 }
        if destination <= index && index < source { return index + 1 }
        return index
    }

    /// Remove the held sheet first. At a fractional position only the
    /// neighbour being crossed can be partway between its two slots.
    func projectedSlot(for index: Int, gap: CGFloat) -> CGFloat {
        if index == source { return gap }
        let compact = CGFloat(index < source ? index : index - 1)
        return compact + min(1, max(0, compact + 1 - gap))
    }

    /// A side paper is taller than two steps. Make room for the whole
    /// preceding sheet and a small gap, using the existing canvas margins.
    func separation(for index: Int, gap: CGFloat, scale: CGFloat) -> CGFloat {
        let overlap = DeckGeometry.sheetHeight - 2 * DeckGeometry.tabStep
        let spread = min(DeckGeometry.stackInset(bottom: false) - 1, (overlap + 8) / 2)
        return min(1, max(-1, projectedSlot(for: index, gap: gap) - gap)) * spread * scale
    }

    /// Keep a clear pocket near a seat, even with a slightly unsteady hand.
    static func gap(at position: CGFloat) -> CGFloat {
        let base = floor(position)
        let t = min(1, max(0, (position - base - 0.15) / 0.70))
        return base + t * t * (3 - 2 * t)
    }

    static func destination(position: CGFloat, current: Int, count: Int) -> Int {
        let last = max(0, count - 1)
        // A small dead band prevents the same two papers exchanging places
        // repeatedly when the pointer rests on a seam.
        if current <= last && abs(position - CGFloat(current)) < 0.56 { return current }
        return Int(min(CGFloat(last), max(0, position.rounded())))
    }
}

/// Only the paper and the placement modifiers observe continuous motion.
/// The lazy rail itself updates when the destination changes.
@MainActor @Observable
final class DeckTabSort {
    private(set) var session = 0
    private var scrollOffset: CGFloat = 0
    @ObservationIgnored private var scrollLimit: CGFloat = 0
    @ObservationIgnored private var scrollTimer: Timer?
    @ObservationIgnored private var increment: CGFloat = 0
    @ObservationIgnored private(set) var beganOnPreview = false
    @ObservationIgnored private(set) var beganLast = false
    @ObservationIgnored private var start: CGFloat = 0
    @ObservationIgnored private var step: CGFloat = 1
    private(set) var id: NoteID?
    private(set) var destination = 0
    private(set) var along: CGFloat = 0
    private(set) var settling = false
    private(set) var scrolling = false
    var lifted = false

    var paperOffset: CGFloat { along + scrollOffset }
    var gap: CGFloat { settling ? CGFloat(destination) : DeckSortLayout.gap(at: paperOffset / step) }

    func updateViewport(offset: CGFloat, limit: CGFloat, count: Int) {
        if id != nil, !settling, offset != scrollOffset { scrolling = true }
        scrollOffset = offset
        scrollLimit = max(0, limit)
        if id != nil, !settling {
            destination = DeckSortLayout.destination(position: (along + offset) / step, current: destination, count: count)
        }
    }

    func begin(id: NoteID, index: Int, step: CGFloat, preview: Bool, last: Bool = false) {
        stopScrolling()
        session &+= 1
        scrolling = false
        lifted = false
        beganLast = last
        beganOnPreview = preview
        self.id = id
        self.step = step
        destination = index
        start = CGFloat(index) * step - scrollOffset
        along = start
        settling = false
    }

    func move(_ distance: CGFloat, count: Int, scroll: (@MainActor (CGFloat) -> Void)? = nil) {
        guard id != nil, !settling else { return }
        let end = max(0, CGFloat(count - 1) * step - scrollLimit)
        let position = start + distance
        along = min(end, max(0, position))
        destination = DeckSortLayout.destination(position: (along + scrollOffset) / step,
                                                 current: destination, count: count)
        // The original hit view may already have scrolled out of the lazy stack.
        // Continue scrolling even if the user holds the pointer perfectly still.
        let band = min(step * 0.5, end / 2)
        let direction = position < band ? -1.0 : 1.0
        let margin = direction < 0 ? position : end - position
        guard let scroll, band > 0, margin < band, direction < 0 ? scrollOffset > 0 : scrollOffset < scrollLimit else {
            stopScrolling()
            return
        }
        increment = direction * step * min(1, 1 - margin / band) * 0.16
        guard scrollTimer == nil else { return }
        let timer = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            MainActor.assumeIsolated {
                let next = min(self.scrollLimit, max(0, self.scrollOffset + self.increment))
                if next == self.scrollOffset {
                    self.stopScrolling()
                } else {
                    scroll(next)
                }
            }
        }
        scrollTimer = timer
        RunLoop.main.add(timer, forMode: .eventTracking)
    }

    private func stopScrolling() {
        scrollTimer?.invalidate()
        scrollTimer = nil
    }

    func land(at index: Int) {
        stopScrolling()
        destination = index
        along = CGFloat(index) * step - scrollOffset
        settling = true
    }

    // A quick second drag can land on the same note before the first
    // animation completes. Only the current animation may release the rail.
    func finishLanding(session: Int) -> Bool {
        guard settling, self.session == session else { return false }
        reset()
        return true
    }

    func reset() {
        stopScrolling()
        id = nil
        settling = false
    }
}

/// Travel in the same layer as the paper until auto-scrolling recycles its row.
/// Uses the live preview, including its lock, fold and typography.
struct DeckSortingPaper: View {
    @Environment(ThemeManager.self) private var theme
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let sort: DeckTabSort
    let note: WorkspaceNote
    let edge: DeckEdge
    let scale: CGFloat
    let last: Bool
    let floating: Bool
    let rowOrigin: CGFloat

    var body: some View {
        let bottom = edge == .bottom
        let right = edge == .right
        let tokens = theme.deckPaper(for: note.color, scheme: scheme)
        let wide = sort.settling ? last : sort.beganLast
        let paper = DeckTabPaper(note: note, index: sort.destination, tokens: tokens,
                                 edge: edge, scale: scale, isLast: wide, isFloating: floating)
        let size = DeckSheetPlacement.size(edge: edge, scale: scale)
        let tuck = bottom ? size.height - DeckGeometry.bottomPreviewHeight * scale : DeckSheetPlacement.sideTuck * scale
        let start = sort.beganOnPreview ? -tuck : 34 * scale - (bottom ? size.height : size.width)
        let raised = sort.lifted && !sort.settling
        let clearance: CGFloat = bottom ? 44 : sort.beganOnPreview ? 34 : 45
        let depth = sort.settling ? -tuck : raised ? clearance * scale : start
        let angle = bottom ? (raised && !reduceMotion ? -0.8 : 0) : (right ? -1.0 : 1.0) * (raised && !reduceMotion ? 0.65 : 1.5)
        let along = sort.paperOffset
        // Travel behind the lip of the stack, so the next tab naturally
        // covers the returning corner before this temporary view disappears.
        paper.sheet(showsPreview: true, fullTitle: true)
            // Only the end seat can fit a wider excerpt. Never interpolate
            // the two text layouts through partially overlapping lines.
            .animation(nil, value: wide)
            .shadow(color: .black.opacity(bottom ? 0 : 0.14), radius: 1.4 * scale, y: 1.5 * scale)
            .shadow(color: .black.opacity(bottom ? 0.24 : tokens.shadowOpacity * 1.2),
                    radius: (raised ? 10 : bottom ? 7 : 12) * scale,
                    x: bottom ? -1 : (right ? -5 : 5) * scale, y: bottom ? -3 : 6 * scale)
            .rotationEffect(.degrees(angle), anchor: bottom ? .center : right ? .leading : .trailing)
            .offset(x: bottom ? 0 : right ? -depth : depth, y: bottom ? -depth : 0)
            .animation(reduceMotion ? nil : .spring(duration: 0.18, bounce: 0.03), value: sort.lifted)
            .offset(x: bottom ? along : 0, y: bottom ? 0 : along)
            .animation(nil) { view in
                view.offset(x: bottom ? -rowOrigin : 0, y: bottom ? 0 : -rowOrigin)
            }
            .onAppear { if !sort.lifted { sort.lifted = true } }
            .id(sort.session)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
