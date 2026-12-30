import AppKit
import QuartzCore

/// Two small textures let the paper pass behind the front rim without
/// clipping the part that still sticks out of the box or basket.
@MainActor
enum PaperReceptacle {
    static func make(_ kind: NoteRemoval, width: CGFloat, scale: CGFloat) -> (back: CALayer, front: CALayer) {
        let size = CGSize(width: width, height: width * 0.86)
        let density = max(2, scale)
        let trash = kind == .delete ? trashImage() : nil
        let dark = NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        func half(front: Bool) -> CALayer {
            let layer = CALayer()
            layer.frame = CGRect(origin: .zero, size: size)
            layer.contentsScale = density
            layer.minificationFilter = .trilinear
            guard let context = CGContext(data: nil, width: Int(ceil(size.width * density)),
                height: Int(ceil(size.height * density)), bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return layer }
            context.scaleBy(x: CGFloat(context.width) / 100, y: CGFloat(context.height) / 86)
            context.setLineJoin(.round)
            context.setLineCap(.round)
            if kind == .delete {
                guard let trash else { return layer }
                // Split across the straight near lip. Use disjoint, pixel-aligned slices
                // to avoid doubling the alpha of the system's frosted glass.
                let cut = round(0.74 * CGFloat(context.height)) * 86 / CGFloat(context.height)
                context.clip(to: CGRect(x: 0, y: front ? 0 : cut, width: 100, height: front ? cut : 86 - cut))
                context.interpolationQuality = .high
                context.draw(trash, in: CGRect(x: 0, y: -8, width: 100, height: 100))
            } else {
                let art = Artwork(c: context)
                art.box(front: front)
                art.finishKraft(dark: dark)
            }
            layer.contents = context.makeImage()
            return layer
        }
        return (half(front: false), half(front: true))
    }

    // Ask AppKit at the time of removal so the icon follows system appearance.
    private static func trashImage() -> CGImage? {
        var rect = CGRect(x: 0, y: 0, width: 256, height: 256)
        let image = NSImage(named: NSImage.trashEmptyName) ?? NSImage(systemSymbolName: "trash.fill", accessibilityDescription: nil)
        return image?.cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }

    private struct Artwork {
        let c: CGContext
        typealias Point = (CGFloat, CGFloat)

        func color(_ rgb: Int, _ alpha: CGFloat = 1) -> CGColor {
            CGColor(red: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                    blue: CGFloat(rgb & 255) / 255, alpha: alpha)
        }

        func shape(_ vertices: Point...) -> CGPath {
            let path = CGMutablePath()
            path.addLines(between: vertices.map { CGPoint(x: $0.0, y: $0.1) })
            if vertices.count > 2 { path.closeSubpath() }
            return path
        }

        func fill(_ path: CGPath, _ rgb: Int, _ alpha: CGFloat = 1) {
            c.addPath(path)
            c.setFillColor(color(rgb, alpha))
            c.fillPath()
        }

        func stroke(_ path: CGPath, _ rgb: Int, _ width: CGFloat, _ alpha: CGFloat = 1) {
            c.addPath(path)
            c.setLineWidth(width)
            c.setStrokeColor(color(rgb, alpha))
            c.strokePath()
        }

        func paint(_ path: CGPath, _ stops: [Int], _ from: Point, _ to: Point) {
            let colors = stops.map { color($0) } as CFArray
            guard let ramp = CGGradient(colorsSpace: nil, colors: colors, locations: nil) else { return }
            c.saveGState()
            c.addPath(path)
            c.clip()
            c.drawLinearGradient(ramp, start: CGPoint(x: from.0, y: from.1),
                                 end: CGPoint(x: to.0, y: to.1),
                                 options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            c.restoreGState()
        }

        func finishKraft(dark: Bool) {
            // Tint only the cardboard pixels. A fixed grain avoids shimmering
            // if the two halves are rasterised again at a different size.
            c.setBlendMode(.sourceAtop)
            if dark {
                c.setFillColor(color(0x4a290f, 0.28))
                c.fill(CGRect(x: 0, y: 0, width: 100, height: 86))
            }
            var seed: UInt32 = 4639
            func sample() -> CGFloat {
                seed = seed &* 1664525 &+ 1013904223
                return CGFloat(seed >> 16) / 65536
            }
            for ink in [0xffffff, 0x492209] {
                c.setFillColor(color(ink, 0.068))
                for _ in 0..<1050 {
                    c.addRect(CGRect(x: 100 * sample(), y: 86 * sample(), width: 0.82, height: 0.43))
                }
                c.fillPath()
            }
        }

        /// A gently tapered front and folded cardboard flaps, seen from the
        /// same low angle as the system Trash. The opening is centred on x=50.
        func box(front: Bool) {
            func rounded(_ vertices: [Point], radius: CGFloat) -> CGPath {
                let points = vertices.map { CGPoint(x: $0.0, y: $0.1) }
                let path = CGMutablePath()
                let a = points[0], b = points[1]
                path.move(to: CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2))
                for i in 1...points.count {
                    path.addArc(tangent1End: points[i % points.count],
                                tangent2End: points[(i + 1) % points.count], radius: radius)
                }
                path.closeSubpath()
                return path
            }

            if !front {
                let back = rounded([(18, 67), (21, 82), (79, 82), (82, 67)], radius: 2)
                paint(back, [0xf9dfb3, 0xe9c38d, 0xb58752], (50, 82), (50, 67))
                stroke(back, 0xffedd2, 0.85, 0.8)
                let inside = rounded([(13, 51), (19, 69), (81, 69), (87, 51)], radius: 1.5)
                paint(inside, [0xb5824e, 0x83562f, 0x4e311b], (50, 69), (50, 51))
                for flipped in [false, true] {
                    c.saveGState()
                    if flipped {
                        c.translateBy(x: 100, y: 0)
                        c.scaleBy(x: -1, y: 1)
                    }
                    fill(shape((13, 51), (19, 69), (21, 51)), 0x3e2008, 0.42)
                    let ear = rounded([(13, 51), (19, 69), (9, 75), (0.8, 57)], radius: 1.5)
                    paint(ear, [0xfbe4c0, 0xeec791, 0xd6a067], (6, 70), (14, 59))
                    stroke(ear, 0xffe2b5, 0.95)
                    c.restoreGState()
                }
                stroke(shape((19, 69.5), (81, 69.5)), 0xffebcc, 0.9, 0.9)
                return
            }

            let face = rounded([(13, 54), (87, 54), (83, 4), (17, 4)], radius: 5)
            paint(face, [0x955f31, 0xd2a16a, 0xeab980, 0xf0c68f, 0xd49f66], (50, 43), (50, 3))
            stroke(face, 0x9b612d, 0.65, 0.8)
            c.saveGState()
            c.setAlpha(0.46)
            paint(face, [0xffe5c3, 0xd5a16b, 0xeabb86, 0xe7b880, 0xdbab76, 0xb27a48, 0xf4ca91], (15, 20), (85, 20))
            c.restoreGState()
            stroke(shape((17, 33), (18.8, 10)), 0xffdfab, 0.85, 0.55)
            stroke(shape((83, 33), (81.2, 10)), 0x945824, 0.75, 0.36)

            // Contact shadow under the folded lip.
            let flap = rounded([(13.5, 53), (86.5, 53), (90.5, 37), (9.5, 37)], radius: 2)
            c.saveGState()
            c.setShadow(offset: CGSize(width: 0, height: -2), blur: 3.5, color: color(0x542b0e, 0.45))
            fill(flap, 0xaf733d)
            c.restoreGState()
            paint(flap, [0xffe6bb, 0xf3cd97, 0xe5b378], (50, 53), (50, 37))
            stroke(flap, 0xc98f53, 0.65)
            stroke(shape((15, 52.5), (85, 52.5)), 0xffefd1, 1.4)
            stroke(shape((12, 38), (88, 38)), 0xffdda2, 1.1)

            // A punched finger slot with the raw, lighter lower cut edge.
            let slot = CGRect(x: 36, y: 18, width: 28, height: 8)
            let lip = CGPath(roundedRect: slot.offsetBy(dx: 0, dy: -1.2), cornerWidth: 4, cornerHeight: 4, transform: nil)
            fill(lip, 0xffdfb2, 0.95)
            let hole = CGPath(roundedRect: slot, cornerWidth: 4, cornerHeight: 4, transform: nil)
            paint(hole, [0x4f321b, 0x774923, 0xa06c37], (50, 26), (50, 18))
            stroke(hole, 0x8c5527, 0.55)
        }
    }
}
