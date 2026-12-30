import SwiftUI

/// Transposes layout proposals and measured sizes for 90°-rotated vertical labels so parent stacks
/// reserve accurate vertical space and truncate text cleanly without overlapping neighboring icons.
struct RotatedVerticalLayout: Layout {
    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        guard let subview = subviews.first else { return .zero }
        let transposedProposal = ProposedViewSize(
            width: proposal.height,
            height: proposal.width
        )
        let measured = subview.sizeThatFits(transposedProposal)
        return CGSize(width: measured.height, height: measured.width)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard let subview = subviews.first else { return }
        let transposedProposal = ProposedViewSize(
            width: bounds.height,
            height: bounds.width
        )
        subview.place(
            at: CGPoint(x: bounds.midX, y: bounds.midY),
            anchor: .center,
            proposal: transposedProposal
        )
    }
}
