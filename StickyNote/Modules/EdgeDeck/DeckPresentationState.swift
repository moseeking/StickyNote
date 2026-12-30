import Foundation
import SwiftUI
import Observation

/// Observable UI presentation state shared between `DeckController` and `DeckRootView`.
@MainActor
@Observable
final class DeckPresentationState {
    // Keep the old rail mounted until its paper has been picked up.
    var displayedEdge: DeckEdge

    init(displayedEdge: DeckEdge) {
        self.displayedEdge = displayedEdge
    }

    /// Stage the old surface while AppKit changes the canvas around it.
    var presentedFan: Bool?
    /// Use bitmap shadow coordinates only while capturing a workspace transition.
    var capturingWorkspace = false
    // Keep the editor mounted until its closing image has been captured.
    var presentedEditorID: NoteID?
    var isReturningTab = false
    var isSortingTab = false
    /// Both endpoints stay fixed even if the user reverses the animation.
    var overflowLayout: DeckOverflowLayout?
    var isShowingAllTabs: Bool = false
    // A scrolled stack first returns to the top, then folds. The list still
    // draws all rows during that scroll, but closing windows need the final slot.
    @ObservationIgnored var stackArrivalTime: CFTimeInterval = 0
    var isReturningToStackStart = false {
        didSet {
            if isReturningToStackStart {
                stackArrivalTime = CACurrentMediaTime() + DeckOverflowLayout.scrollDuration + DeckOverflowLayout.foldDuration
            }
        }
    }
    var willShowAllTabs: Bool { isShowingAllTabs && !isReturningToStackStart }
    // Restored only when the fan mounts again. Scrolling needn't redraw the deck.
    @ObservationIgnored var fanScrollOffset: CGPoint = .zero
    var floatingNoteIDs: Set<NoteID> = []
    // The window no longer exists, but its tab stays vacant until insertion.
    var returningNoteIDs: Set<NoteID> = []
    var returnCandidate: PaperDestination?
    var landing: PaperLanding?
    /// Tracks which fanned tab is currently slid out as an inline hover preview card.
    var hoveredTabNoteID: NoteID?
    /// Preserved when the optimistic draft acquires its permanent Notes identifier.
    var padTransition: DeckPadTransition?
}

enum PaperDestination: Equatable {
    case tab(NoteID), overflow, clip
}

struct PaperLanding {
    let destination: PaperDestination
    let token = UUID()

    /// Positive travel presses the paper into the stack, behind the bezel.
    nonisolated static func offset(_ travel: CGFloat, edge: DeckEdge, scale: CGFloat, clipped: Bool) -> CGSize {
        let distance = travel * min(1.2, scale) * (clipped ? 0.65 : 1)
        switch edge {
        case .left: return CGSize(width: -distance, height: 0)
        case .right: return CGSize(width: distance, height: 0)
        case .bottom: return CGSize(width: 0, height: distance)
        }
    }
}
