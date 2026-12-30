import CoreGraphics
import Testing
@testable import StickyNote

@Suite("Stacked paper")
struct DeckPaperOverlapTests {
    @Test("At handoff every tab has a full sheet behind the next visible seam")
    func completeSheets() {
        for edge in DeckEdge.allCases {
            let bottom = edge == .bottom
            let full = bottom ? DeckGeometry.bottomSheetWidth : DeckGeometry.sheetHeight
            let step = bottom ? DeckGeometry.bottomTabStep : DeckGeometry.tabStep
            for scale: CGFloat in [0.7, 1, 1.8] {
                for t in [DeckFoldLayout.handoffStart, 0.9, 1] {
                    let fold = DeckFoldLayout(progress: t, count: 4, showAll: false,
                                              edge: edge, scale: scale, canvasLength: 720 * scale)
                    for i in 0..<4 {
                        let paper = fold.paper(i)
                        #expect(abs(paper.height - full) < 0.001)
                        #expect(paper == fold.sheet(i))
                        if i > 0 {
                            let overlap = fold.paper(i - 1).maxY - paper.minY
                            #expect(abs(overlap - (full - step)) < 0.001)
                        }
                    }
                }
            }
        }
    }

    @Test("The viewport hides the end of a paper without moving its seam or shortening the sheet")
    func partialEnd() throws {
        for edge in DeckEdge.allCases {
            let fold = DeckFoldLayout(progress: 1, count: 100, showAll: true, edge: edge,
                                      scale: 1, canvasLength: 605)
            let full = edge == .bottom ? DeckGeometry.bottomSheetWidth : DeckGeometry.sheetHeight
            let index = try #require((0..<fold.tabCount).first {
                let paper = fold.paper($0)
                return !paper.isEmpty && paper.maxY > fold.viewportEnd
            })
            #expect(abs(fold.paper(index).height - full) < 0.001)
            #expect(fold.sheet(index).minY == fold.paper(index).minY)
            #expect(fold.sheet(index).maxY == fold.viewportEnd)
            #expect(fold.sheet(index).height < full)
        }
    }
}
