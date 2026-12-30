import AppKit
import SwiftUI

/// A paper cover animated by the window server while SwiftUI mounts the real text editor.
struct DeckPadUnfold: NSViewRepresentable {
    let transition: DeckPadTransition
    let tokens: ThemeSurfaceTokens
    let insets: EdgeInsets
    let anchor: UnitPoint
    let onStart: () -> Void
    let onLand: () -> Void

    func makeNSView(context: Context) -> FlightView {
        let view = FlightView()
        view.wantsLayer = true
        view.flight = self
        return view
    }

    func updateNSView(_ view: FlightView, context: Context) {}

    final class FlightView: NSView {
        var flight: DeckPadUnfold?
        private var started = false
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            guard !started, let flight, let layer, bounds.width > 0, bounds.height > 0 else { return }
            let inset = flight.insets
            let destination = CGRect(
                x: inset.leading, y: inset.top,
                width: bounds.width - inset.leading - inset.trailing,
                height: bounds.height - inset.top - inset.bottom
            )
            guard destination.width > 0, destination.height > 0 else { return }
            started = true
            let transition = flight.transition
            let pivot = CGPoint(x: flight.anchor.x * bounds.width, y: flight.anchor.y * bounds.height)
            let lift = transition.lift
            let tokens = flight.tokens
            let paper = CAShapeLayer()
            let spine = CAShapeLayer()
            let seam = CAShapeLayer()
            let corner = CAShapeLayer()
            for shape in [paper, spine, seam, corner] {
                shape.frame = bounds
                shape.contentsScale = window?.backingScaleFactor ?? 2
                layer.addSublayer(shape)
            }
            paper.fillColor = tokens.surfaceFill.nsColor.cgColor
            paper.strokeColor = NSColor.white.withAlphaComponent(0.64).cgColor
            paper.shadowOpacity = Float(tokens.shadowOpacity)
            paper.shadowRadius = 7
            paper.shadowOffset = CGSize(width: lift.edge == .bottom ? 0 : lift.edge == .right ? -3 : 3, height: 4)
            spine.fillColor = tokens.headerFill.nsColor.cgColor
            seam.strokeColor = tokens.dashedDivider.nsColor.cgColor
            seam.lineWidth = 0.85 * lift.scale
            seam.lineCap = .round
            seam.lineDashPattern = [1.6, 3.2].map { NSNumber(value: $0 * lift.scale) }
            corner.fillColor = tokens.surfaceFill.nsColor.blended(withFraction: 0.45, of: .white)?.cgColor
            corner.lineWidth = 0.6
            corner.strokeColor = tokens.border.nsColor.cgColor

            // All paths share one set of sample positions, including the first frame at the button.
            let steps = 24
            var sheets: [CGPath] = []
            var spines: [CGPath] = []
            var seams: [CGPath] = []
            var folds: [CGPath] = []
            for index in 0...steps {
                let t = CGFloat(index) / CGFloat(steps)
                let box = transition.frame(at: t, destination: destination)
                let angle = lift.angle * (1 - t) * .pi / 180
                let transform = CGAffineTransform(translationX: box.midX, y: box.midY)
                    .rotated(by: angle).translatedBy(x: -box.midX, y: -box.midY)
                    .concatenating(transition.coverTransform(at: t, around: pivot))
                let radius = lift.cornerRadius * lift.zoom * (1 - t) + DeckPaperFormat.editor.radius(lift.scale) * t
                // Unroll the crease into the final corner's quadratic curve.
                // Shrinking the cut to zero first would flash a square corner.
                let curl = 1 - DeckFoldLayout.fade(t, from: 0.05, to: 0.68)
                let peel = radius + (lift.peel * lift.zoom - radius) * curl
                let body = StickyPadDogEarSheetShape(peelSize: peel, cornerRadius: radius, creaseDepth: curl)
                let flap = StickyPadDogEarFlapShape(peelSize: peel)
                sheets.append(body.path(in: box).applying(transform).cgPath)
                folds.append(flap.path(in: box).applying(transform).cgPath)
                let left = lift.edge == .right
                let bottom = lift.edge == .bottom
                let seamCenter = min(DeckPaperFormat.editor.seamCenter(lift.scale), (bottom ? box.height : box.width) / 2)
                let strip = box.divided(atDistance: seamCenter,
                                        from: bottom ? .minYEdge : left ? .minXEdge : .maxXEdge).slice
                let edge = UnevenRoundedRectangle(
                    topLeadingRadius: left || bottom ? radius : 0, bottomLeadingRadius: left ? radius : 0,
                    bottomTrailingRadius: left || bottom ? 0 : radius, topTrailingRadius: left ? 0 : radius
                )
                spines.append(edge.path(in: strip).applying(transform).cgPath)
                var line = Path()
                if bottom {
                    line.move(to: CGPoint(x: box.minX + 5 * lift.scale, y: strip.maxY))
                    line.addLine(to: CGPoint(x: box.maxX - 5 * lift.scale, y: strip.maxY))
                } else {
                    let x = left ? strip.maxX : strip.minX
                    line.move(to: CGPoint(x: x, y: box.minY + 5 * lift.scale))
                    line.addLine(to: CGPoint(x: x, y: box.maxY - 5 * lift.scale))
                }
                seams.append(line.applying(transform).cgPath)
            }

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            CATransaction.setCompletionBlock { [weak self] in
                Task { @MainActor in
                    guard let self, self.window != nil else { return }
                    self.flight?.onLand()
                }
            }
            paper.path = sheets.last
            paper.shadowPath = sheets.last
            spine.path = spines.last
            seam.path = seams.last
            corner.opacity = 0
            animate(paper, "path", sheets)
            // The moving outline also bounds the shadow, avoiding an offscreen
            // alpha pass as the sheet lifts and settles into the editor.
            animate(paper, "shadowPath", sheets)
            animate(paper, "shadowRadius", [3, 8, 12, 10, 7])
            animate(paper, "shadowOpacity", [0.18, 0.25, 0.27, 0.21, tokens.shadowOpacity])
            animate(spine, "path", spines)
            animate(spine, "opacity", [0, 0, 0.32, 0.86, 1])
            animate(seam, "path", seams)
            animate(seam, "opacity", [0, 0, 0.2, 0.85, 1])
            animate(corner, "path", folds)
            animate(corner, "opacity", [1, 1, 0.65, 0, 0, 0])
            animate(paper, "fillColor", [tokens.headerFill.nsColor.cgColor, tokens.surfaceFill.nsColor.cgColor])
            CATransaction.commit()

            // Let the cover reach the compositor before doing any TextKit work.
            RunLoop.main.perform { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.window != nil else { return }
                    self.flight?.onStart()
                }
            }
        }

        private func animate(_ layer: CALayer, _ key: String, _ values: [Any]) {
            let animation = CAKeyframeAnimation(keyPath: key)
            animation.values = values
            animation.duration = 0.27
            animation.timingFunction = CAMediaTimingFunction(controlPoints: 0.29, 0.09, 0.32, 0.94)
            layer.add(animation, forKey: key)
        }
    }
}
