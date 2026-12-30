import AppKit
import QuartzCore

/// The paper and its container share one clock in bottom-up screen points.
/// Keep the opening clear of the Dock, the menu bar and adjacent displays.
nonisolated struct PaperRemovalPath {
    let kind: NoteRemoval
    let page: CGRect
    let container: CGRect
    var duration: TimeInterval { kind == .archive ? 0.90 : 0.83 }
    static let packed = 0.48
    static let release = 0.55
    static let impact = 0.79

    init(kind: NoteRemoval, page: CGRect, screen: CGRect) {
        self.kind = kind
        self.page = page
        let width = min(108, max(76, min(page.width, page.height) * 0.255),
                        screen.width * 0.65, screen.height * 0.34)
        let margin = min(56, width * 0.7, min(screen.width, screen.height) * 0.14)
        let centerX = min(screen.maxX - width / 2 - margin, max(screen.minX + width / 2 + margin, page.midX))
        let bottom = min(screen.maxY - 2.2 * width, max(screen.minY + margin, page.midY - 1.85 * width))
        container = CGRect(x: centerX - width / 2, y: bottom, width: width, height: width * 0.86)
    }

    var packet: CGSize {
        let w = container.width
        return kind == .archive ? CGSize(width: w * 0.40, height: w * 0.24) : CGSize(width: w * 0.35, height: w * 0.35)
    }

    var landing: CGPoint {
        CGPoint(x: container.midX,
                y: container.minY + container.width * 0.275)
    }

    func pose(at time: CGFloat) -> (center: CGPoint, size: CGSize, tilt: CGFloat) {
        let fold = DeckFoldLayout.fade(time, from: 0, to: Self.packed)
        let fall = min(1, max(0, (time - Self.release) / (Self.impact - Self.release)))
        let lift = max(page.midY + 10, container.minY + 1.40 * container.width)
        let peak = min(lift, container.minY + 2.05 * container.width)
        let height = page.midY + (peak - page.midY) * fold + (landing.y - peak) * fall * fall
        let center = CGPoint(x: page.midX + (landing.x - page.midX) * fold, y: height)
        // Two half-folds leave a quarter of the original sheet exposed.
        let factor: CGFloat = kind == .archive ? 2 : 1
        let size = CGSize(width: page.width * (1 - fold) + packet.width * factor * fold,
                          height: page.height * (1 - fold) + packet.height * factor * fold)
        let tilt = kind == .archive
            ? -0.09 * fold + sin(.pi * fold) * 0.045
            : -0.14 * sin(.pi * fold) + 0.18 * fold + 1.13 * fall
        return (center, size, tilt)
    }
}

struct PaperRemovalAnimation {
    let path: PaperRemovalPath
    let image: CGImage
    let stock: CGColor

    func install(in root: CALayer, origin: CGPoint, scale: CGFloat) {
        let bin = path.container.offsetBy(dx: -origin.x, dy: -origin.y)
        let parts = PaperReceptacle.make(path.kind, width: bin.width, scale: scale)
        let paper = CALayer()
        paper.bounds.size = path.page.size
        root.addSublayer(parts.back)
        root.addSublayer(paper)
        root.addSublayer(parts.front)

        let animate = PaperKeyframes(duration: path.duration)
        // The two rims travel as one. The paper goes between them and
        // disappears below the front lip before the container settles.
        for part in [parts.back, parts.front] {
            part.frame = bin
            let levels: [CGFloat] = [-13, -13, 0, 0, -3, 0, -10]
            animate(part, "position", levels.map { CGPoint(x: bin.midX, y: bin.midY + $0) },
                    [0, 0.23, 0.45, 0.77, 0.82, 0.88, 1])
            animate(part, "opacity", [0, 0, 1, 1, 0], [0, 0.25, 0.42, 0.87, 1])
            animate(part, "transform.scale", [0.84, 0.84, 1, 1, 0.94], [0, 0.23, 0.45, 0.87, 1])
        }
        parts.back.shadowColor = NSColor.black.cgColor
        parts.back.shadowOpacity = 0.23
        parts.back.shadowRadius = 5
        parts.back.shadowOffset = CGSize(width: 0, height: -3)
        let poses = (0...60).map { path.pose(at: CGFloat($0) / 60) }
        animate(paper, "position", poses.map { CGPoint(x: $0.center.x - origin.x, y: $0.center.y - origin.y) })
        animate(paper, "transform", poses.map {
            let rotation = CATransform3DMakeRotation($0.tilt, 0, 0, 1)
            return NSValue(caTransform3D: CATransform3DScale(rotation, $0.size.width / path.page.width,
                                                           $0.size.height / path.page.height, 1))
        })
        // The system Trash has a translucent front. Lose the sharp folds
        // just as the ball crosses the near rim, before it hits the bottom.
        let fade: [NSNumber] = path.kind == .delete ? [0, 0.75, 0.79, 1] : [0, 0.79, 0.81, 1]
        animate(paper, "opacity", [1, 1, 0, 0], fade)

        switch path.kind {
        case .archive:
            fold(into: paper, animate: animate)
        case .delete:
            // The existing mesh reaches its final crumpled pose at 68%.
            // Finish that motion before releasing the ball over the basket.
            PaperCrumple.fold(image, onto: paper) { layer, key, values, times in
                let mapped = times?.map { tick in
                    tick.doubleValue == 1 ? tick : NSNumber(value: tick.doubleValue * PaperRemovalPath.packed / 0.68)
                }
                animate(layer, key, values, mapped)
            }
        }
    }

    /// Fold the bottom up, then the right half over the left. The hinge
    /// positions stay on the original creases while the carrier shrinks.
    private func fold(into paper: CALayer, animate: PaperKeyframes) {
        let size = paper.bounds.size
        let half = CGSize(width: size.width / 2, height: size.height / 2)
        let book = CALayer()
        book.frame = paper.bounds
        paper.addSublayer(book)
        let mid = CGPoint(x: half.width, y: half.height)
        let tucked = CGPoint(x: mid.x, y: mid.y * 0.5)
        let folded = CGPoint(x: mid.x * 1.5, y: tucked.y)
        animate(book, "position", [mid, mid, tucked, tucked, folded, folded], [0, 0.025, 0.24, 0.26, 0.48, 1])

        func reverseFace(_ rect: CGRect, flipped: Bool = false) -> CALayer {
            let back = CAGradientLayer()
            back.frame = rect
            back.backgroundColor = stock
            back.colors = [NSColor.white.withAlphaComponent(0.34).cgColor, NSColor.white.withAlphaComponent(0.07).cgColor,
                           NSColor.black.withAlphaComponent(0.095).cgColor]
            back.startPoint = CGPoint(x: 0.5, y: flipped ? 0 : 1)
            back.endPoint = CGPoint(x: 0.5, y: flipped ? 1 : 0)
            back.cornerRadius = min(4, rect.width * 0.04)
            back.borderWidth = max(0.7, rect.width * 0.009)
            back.borderColor = NSColor.white.withAlphaComponent(0.55).cgColor
            return back
        }

        func turn(_ flap: CALayer, from: CGFloat, to: CGFloat, vertical: Bool) {
            let steps = (0...14).map { CGFloat($0) / 14 }
            let keyTimes = [NSNumber(value: 0)] + steps.map { NSNumber(value: from + (to - from) * $0) } + [NSNumber(value: 1)]
            let transforms = ([0] + steps + [1]).map { t -> NSValue in
                var perspective = CATransform3DIdentity
                perspective.m34 = -1 / (max(size.width, size.height) * 3)
                let angle = -CGFloat.pi * t * t * (3 - 2 * t)
                return NSValue(caTransform3D: CATransform3DRotate(perspective, angle, vertical ? 0 : 1, vertical ? 1 : 0, 0))
            }
            animate(flap, "transform", transforms, keyTimes)
            let back = reverseFace(flap.bounds, flipped: !vertical)
            if vertical {
                // A narrow second leaf catches the light as the packet turns.
                let leaf = CALayer()
                leaf.frame = CGRect(x: 0, y: 0, width: flap.bounds.width, height: flap.bounds.height * 0.075)
                leaf.backgroundColor = NSColor.white.withAlphaComponent(0.4).cgColor
                leaf.borderColor = NSColor.black.withAlphaComponent(0.12).cgColor
                leaf.borderWidth = max(0.5, flap.bounds.height * 0.012)
                back.addSublayer(leaf)
            }
            flap.addSublayer(back)
            let flip = NSNumber(value: (from + to) / 2)
            animate(back, "opacity", [0, 0, 1, 1], [0, flip, NSNumber(value: flip.doubleValue + 0.001), 1])
            let shade = CALayer()
            shade.frame = flap.bounds
            shade.backgroundColor = NSColor.black.cgColor
            flap.addSublayer(shade)
            animate(shade, "opacity", [0, 0, 0.20, 0, 0], [0, NSNumber(value: from), flip, NSNumber(value: to), 1])
        }

        // The first crease spans the whole width. Splitting into columns
        // earlier would open a gap between two independent projections.
        let open = CALayer()
        open.frame = book.bounds
        book.addSublayer(open)
        for row in 0...1 {
            let part = CALayer()
            part.contents = image
            // These unflipped macOS layers use bottom-up unit coordinates.
            part.contentsRect = CGRect(x: 0, y: CGFloat(1 - row) / 2, width: 1, height: 0.5)
            part.bounds.size = CGSize(width: size.width, height: half.height)
            part.anchorPoint = CGPoint(x: 0.5, y: CGFloat(row))
            part.position = mid
            open.addSublayer(part)
            if row == 1 { turn(part, from: 0.025, to: 0.245, vertical: false) }
        }
        let closed = CALayer()
        closed.frame = CGRect(x: 0, y: mid.y, width: size.width, height: half.height)
        book.addSublayer(closed)
        closed.addSublayer(reverseFace(CGRect(origin: .zero, size: half)))
        let hinge = CALayer()
        hinge.anchorPoint = CGPoint(x: 0, y: 0.5)
        hinge.bounds.size = half
        hinge.position = CGPoint(x: mid.x, y: half.height / 2)
        closed.addSublayer(hinge)
        hinge.addSublayer(reverseFace(hinge.bounds))
        animate(open, "opacity", [1, 1, 0, 0], [0, 0.25, 0.251, 1])
        animate(closed, "opacity", [0, 0, 1, 1], [0, 0.25, 0.251, 1])
        turn(hinge, from: 0.26, to: PaperRemovalPath.packed, vertical: true)
    }
}
