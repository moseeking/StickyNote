import AppKit
import QuartzCore
import simd

/// Shared vertices keep neighbouring pieces of ink together. Only the small
/// set of crease poses is computed on the CPU. Core Animation does the rest.
enum PaperCrumple {
    private struct Vertex {
        let flat: CGPoint
        let ball: SIMD3<Double>
        let buckle: CGPoint
        let delay: Double

        init(_ i: Int, _ j: Int, count: Int) {
            let u = Double(i) / Double(count), v = Double(j) / Double(count)
            flat = CGPoint(x: u, y: v)
            let x = 2 * u - 1, y = 2 * v - 1
            let seed = Double(i * 73 + j * 127 + i * j * 39)
            let angle = atan2(y, x)
            // Round the corners, with an uneven rim and ridges of varying height.
            let px = x * sqrt(1 - y * y / 2), py = y * sqrt(1 - x * x / 2)
            let dome = sqrt(max(0, 1 - px * px - py * py))
            let rim = 0.93 + 0.055 * sin(5 * angle) + 0.052 * cos(9 * angle + 0.6)
            let jitter = (0.045 + 0.05 * dome) * 8 / Double(count)
            ball = SIMD3(px * rim + jitter * sin(seed), py * rim + jitter * cos(7 * seed),
                         0.64 * dome + 0.15 * sin(2.8 * seed))
            buckle = CGPoint(x: 0.045 * cos(seed) - 0.06 * y * x * x,
                             y: 0.048 * sin(seed) + 0.09 * x * y * y)
            delay = 0.12 * dome + 0.045 * (1 + sin(angle * 3))
        }

        func point(_ time: Double, in size: CGSize) -> CGPoint {
            let t = min(1, max(0, (time - delay) / (0.68 - delay)))
            let u = t * t * (3 - 2 * t)
            let wrinkle = 4 * u * (1 - u)
            return CGPoint(x: (flat.x + u * (0.5 + ball.x / 2 - flat.x) + wrinkle * buckle.x) * size.width,
                           y: (flat.y + u * (0.5 + ball.y / 2 - flat.y) + wrinkle * buckle.y) * size.height)
        }
    }

    static func fold(_ image: CGImage, onto carrier: CALayer,
                     animate: (CALayer, String, [Any], [NSNumber]?) -> Void) {
        let size = carrier.bounds.size
        let n = min(size.width, size.height) < 96 ? 4 : 8
        let step = 1 / CGFloat(n)
        let w = size.width * step, h = size.height * step
        let times: [NSNumber] = [0, 0.09, 0.14, 0.19, 0.24, 0.29, 0.34, 0.39, 0.44, 0.49, 0.54, 0.59, 0.64, 0.68, 1]
        let sx = CGFloat(image.width) / size.width, sy = CGFloat(image.height) / size.height
        let vertices = (0...n).map { row in (0...n).map { Vertex($0, row, count: n) } }
        for j in 0..<n {
            for i in 0..<n {
                // Bleed adjacent patches over the antialiased seams. Crop once
                // per pair instead of filtering an entire editor per triangle.
                let cell = CGRect(x: CGFloat(i) * w, y: CGFloat(j) * h, width: w, height: h)
                let bleed = min(1.8, min(w, h) * 0.09)
                let patch = cell.insetBy(dx: -bleed, dy: -bleed).intersection(carrier.bounds)
                let pixels = CGRect(x: patch.minX * sx, y: (size.height - patch.maxY) * sy,
                                    width: patch.width * sx, height: patch.height * sy).integral
                guard let crop = image.cropping(to: pixels) else { continue }
                // Split each cell across one of the two diagonals. The anchor
                // is the right angle, so the other vertices define both axes.
                for a in 0...1 {
                    let b = (i * 13 + j * 17 + i * j + a) % 2
                    let origin = vertices[j + b][i + a]
                    let x = vertices[j + b][i + 1 - a], y = vertices[j + 1 - b][i + a]
                    let dx = a == 0 ? w : -w, dy = b == 0 ? h : -h
                    let facet = CALayer()
                    let corner = CGPoint(x: (a == 0 ? cell.minX : cell.maxX) - pixels.minX / sx,
                                         y: (b == 0 ? cell.minY : cell.maxY) - size.height + pixels.maxY / sy)
                    facet.bounds.size = CGSize(width: pixels.width / sx, height: pixels.height / sy)
                    facet.anchorPoint = CGPoint(x: corner.x / facet.bounds.width, y: corner.y / facet.bounds.height)
                    let triangle = CGMutablePath()
                    triangle.move(to: corner)
                    triangle.addLine(to: CGPoint(x: corner.x + dx, y: corner.y))
                    triangle.addLine(to: CGPoint(x: corner.x, y: corner.y + dy))
                    triangle.closeSubpath()
                    // Cut the paper once. Live layer masks would require an
                    // offscreen pass per facet for every frame of the flight.
                    guard let texture = CGContext(data: nil, width: crop.width, height: crop.height,
                                                  bitsPerComponent: 8, bytesPerRow: 0,
                                                  space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { continue }
                    texture.scaleBy(x: sx, y: sy)
                    texture.addPath(triangle)
                    texture.setLineWidth(bleed * 2)
                    texture.drawPath(using: .fillStroke)
                    texture.setBlendMode(.sourceIn)
                    texture.draw(crop, in: facet.bounds)
                    facet.contents = texture.makeImage()
                    carrier.addSublayer(facet)
                    animate(facet, "transform", times.map { time in
                        let p = origin.point(time.doubleValue, in: size)
                        let q = x.point(time.doubleValue, in: size), r = y.point(time.doubleValue, in: size)
                        let map = CGAffineTransform(a: (q.x - p.x) / dx, b: (q.y - p.y) / dx,
                                                    c: (r.x - p.x) / dy, d: (r.y - p.y) / dy, tx: p.x, ty: p.y)
                        return NSValue(caTransform3D: CATransform3DMakeAffineTransform(map))
                    }, times)

                    // The same light catches the high folds and shades the valleys.
                    var normal = simd_normalize(simd_cross(x.ball - origin.ball, y.ball - origin.ball))
                    if normal.z < 0 { normal = -normal }
                    let light = simd_dot(normal, SIMD3(-0.52, 0.67, 0.53))
                    let shade = CALayer()
                    shade.frame = facet.bounds
                    texture.setFillColor(gray: light > 0.52 ? 1 : 0, alpha: 1)
                    texture.fill(facet.bounds)
                    shade.contents = texture.makeImage()
                    facet.addSublayer(shade)
                    let strength = min(0.52, abs(light - 0.52) * (light > 0.52 ? 0.96 : 0.47))
                    animate(shade, "opacity", [0, 0, strength * 0.46, strength, strength],
                            [0, NSNumber(value: origin.delay * 0.6), 0.36, 0.64, 1])
                }
            }
        }
    }
}
