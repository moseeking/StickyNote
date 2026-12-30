import SwiftUI

/// The first note is the cover. Subsequent sheets peek out in workspace order.
struct RestPillCapsuleView: View {
    @Environment(ThemeManager.self) private var theme
    @Environment(AppSettings.self) private var settings
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    let previewNotes: [WorkspaceNote]

    var progress: CGFloat = 0
    var showAll = false
    var canCreate = true

    var body: some View {
        let edge = settings.deckEdge
        let scale = settings.deckScale
        let count = previewNotes.count
        let tabLimit = settings.deckTabLimit
        let bottom = edge == .bottom
        let step = bottom ? DeckGeometry.bottomTabStep : DeckGeometry.tabStep

        Canvas { context, size in
            let length = bottom ? size.width : size.height
            let fold = DeckFoldLayout(progress: progress, count: count, showAll: showAll,
                                      edge: edge, scale: scale, canvasLength: length,
                                      canCreate: canCreate, tabLimit: tabLimit)
            // Do not draw hundreds of offscreen notes when reopening a scrolled deck.
            let paperCount = showAll ? Int(ceil(length / (step * scale))) : tabLimit + 1
            let limit = progress == 0 ? fold.markerCount : max(fold.markerCount, paperCount)
            switch edge {
            case .left: break
            case .right:
                context.translateBy(x: size.width, y: 0)
                context.scaleBy(x: -1, y: 1)
            case .bottom:
                context.translateBy(x: 0, y: size.height)
                context.rotate(by: .degrees(-90))
            }
            context.scaleBy(x: scale, y: scale)

            let clip = DeckPaperclip(scale: scale, highContrast: contrast == .increased)
            var metal = context
            let origin = fold.clipOrigin
            metal.translateBy(x: origin.x, y: origin.y)
            metal.rotate(by: .degrees(-12 * fold.clipLift))
            // The canvas edge occludes both arms together. Keep the wire opaque.
            clip.drawRearArm(in: metal)

            let angles = [-1.0, 3, -2, 1, -2, 2]
            let visible = min(max(1, count), limit)
            for layer in 0 ..< visible {
                let index = fold.coverOnTop ? visible - 1 - layer : layer
                let frame = fold.paper(index)
                guard !frame.isEmpty else { continue }
                var slip = context
                if index < fold.tabCount, fold.insertion > 0, frame.maxY > fold.viewportEnd {
                    let depth = (bottom ? size.height : size.width) / scale
                    slip.clip(to: Path(CGRect(x: 0, y: 0, width: depth, height: fold.viewportEnd)))
                }
                if index >= fold.markerCount {
                    slip.opacity = DeckFoldLayout.fade(progress, from: 0, to: 0.3)
                }
                slip.translateBy(x: frame.minX, y: frame.minY)
                slip.rotate(by: .degrees(angles[index % angles.count] * (1 - fold.travel)))
                let color = count == 0 ? NoteColor.ivory : previewNotes[index].color
                let paper = theme.deckPaper(for: color, scheme: scheme)
                drawSheet(in: slip, paper: paper, size: frame.size, index: index, fold: fold)
            }
            clip.drawLoop(in: metal)
        }
        .accessibilityHidden(true)
    }

    private func drawSheet(in context: GraphicsContext, paper: ThemeSurfaceTokens,
                           size: CGSize, index: Int, fold: DeckFoldLayout) {
        let cover = index == 0
        let scale = fold.scale
        let control = index >= fold.tabCount
        let bleed = control ? 6 * (1 - fold.travel) : 6
        let rect = CGRect(x: -bleed, y: 0, width: size.width + bleed, height: size.height)
        let peel = cover ? 7 * (1 - fold.clipLift) : 0
        let radius = control ? 4 : 4 + 6 * fold.insertion
        let sheet = StickyPadDogEarSheetShape(peelSize: peel, cornerRadius: radius).path(in: rect)
        var shadow = context
        shadow.addFilter(.shadow(color: .black.opacity(scheme == .dark ? 0.37 : 0.23),
                                 radius: 1.4 * scale, y: (1.5 - 2.5 * fold.travel) * scale))
        shadow.fill(sheet, with: .color(paper.headerFill.swiftUIColor))
        context.stroke(sheet, with: .color(.black.opacity(contrast == .increased ? 0.4 : 0.13)), lineWidth: 0.65)
        var face = context
        face.clip(to: sheet)
        face.stroke(sheet, with: .color(.white.opacity(0.55)), lineWidth: 1.5)
        guard cover, fold.clipLift < 1 else { return }
        face.opacity = 1 - fold.clipLift

        let flap = StickyPadDogEarFlapShape(peelSize: peel).path(in: rect)
        var flapShadow = face
        flapShadow.addFilter(.shadow(color: .black.opacity(0.32), radius: scale, x: -0.5 * scale, y: -0.4 * scale))
        flapShadow.fill(flap, with: .color(paper.surfaceFill.swiftUIColor))
        face.fill(flap, with: .color(.white.opacity(0.46)))

        let ink = paper.primaryText.swiftUIColor
        if previewNotes.isEmpty {
            var plus = Path()
            plus.move(to: CGPoint(x: 6, y: 34))
            plus.addLine(to: CGPoint(x: 14, y: 34))
            plus.move(to: CGPoint(x: 10, y: 30))
            plus.addLine(to: CGPoint(x: 10, y: 38))
            face.stroke(plus, with: .color(ink.opacity(0.7)), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
        } else {
            // Keep the two lines of ink horizontal on a bottom-docked note.
            if fold.bottom {
                face.translateBy(x: 13, y: 28)
                face.rotate(by: .degrees(90))
            } else {
                face.translateBy(x: -1, y: 31)
            }
            for line in 0...1 {
                let rect = CGRect(x: 0, y: CGFloat(line) * 4, width: line == 0 ? 15 : 10, height: 1.35)
                face.fill(Path(roundedRect: rect, cornerRadius: 0.7), with: .color(ink.opacity(0.32)))
            }
        }
    }
}
