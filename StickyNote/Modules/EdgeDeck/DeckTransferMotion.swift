import CoreGraphics
import Foundation

/// AppKit coordinates in the screen-sized overlay. The time spread stays
/// bounded even in a large folder.
nonisolated struct DeckTransferMotion {
    let index: Int
    let count: Int
    let scale: CGFloat

    var order: CGFloat { CGFloat(index) / CGFloat(max(1, count - 1)) }
    var phase: CGFloat { count > 1 ? 2 * order - 1 : 0 }
    var delay: Double { min(0.138, Double(max(0, count - 1)) * 0.041) * order }
    var lag: Double { 0.023 + order * 0.070 }

    struct Pose: Equatable {
        var center: CGPoint
        var angle: CGFloat = 0
        var lift: CGFloat = 0
        var turn: CGFloat = 0
    }

    // Keep the farthest sheet below 540 ms even in a fully expanded stack.
    static func travelDuration(distance: CGFloat) -> Double {
        0.27 + 0.085 * min(1, distance / 850)
    }

    static func ease(_ t: CGFloat) -> CGFloat {
        let t = min(1, max(0, t))
        return t * t * (3 - 2 * t)
    }

    func carry(at point: CGPoint, screen: CGSize, size: CGSize, horizontal: Bool) -> Pose {
        let unit = min(1.25, scale)
        let length = (horizontal ? DeckGeometry.bottomSheetWidth : DeckGeometry.sheetHeight) * scale
        let room = (horizontal ? screen.width : screen.height) - length
        let stride = min((horizontal ? 126 : 108) * scale, max(0, room - 36) / CGFloat(max(1, count - 1)))
        let total = CGFloat(max(0, count - 1)) * stride
        let start = horizontal ? point.x + 16 * unit : screen.height - point.y + 27 * unit
        let inset = 18 + length / 2
        let origin = min(inset + max(0, room - total - 36), max(inset, start + length / 2))
        let along = origin + CGFloat(index) * stride - (length - (horizontal ? size.width : size.height)) / 2
        let bow = (1 - phase * phase) * 24 * unit
        let x = horizontal ? along : point.x - bow
        let y = horizontal ? point.y - 14 * unit + bow : screen.height - along
        let marginX = min(screen.width / 2, size.width / 2 + (horizontal ? 16 : 57) * unit)
        let marginY = min(screen.height / 2, size.height / 2 + (horizontal ? 62 : 14) * unit)
        return Pose(center: CGPoint(x: min(screen.width - marginX, max(marginX, x)),
                                    y: min(screen.height - marginY, max(marginY, y))),
                    angle: -phase * 0.095, lift: 1)
    }

    func follow(from pose: Pose, to target: Pose, elapsed: Double, dt: Double) -> Pose {
        let active = max(0, min(dt, elapsed - delay * 0.45))
        let amount = 1 - exp(-active / lag)
        let lift = Self.ease((elapsed - delay * 0.45) / 0.145)
        let x = pose.center.x + (target.center.x - pose.center.x) * amount
        let y = pose.center.y + (target.center.y - pose.center.y) * amount
        let lean = min(0.10, max(-0.10, (target.center.x - x) * 0.00056))
        return Pose(center: CGPoint(x: x, y: y), angle: pose.angle + (target.angle + lean - pose.angle) * amount, lift: lift)
    }

    /// Turn the piece of paper through a quarter circle on a change of
    /// axis. At the midpoint the local axes swap, but the outline stays
    /// continuous in screen space. At contact the transform is identity.
    struct Face {
        let size: CGSize
        let angle: CGFloat
        let showsTarget: Bool
        let ink: CGFloat

        init(from source: CGSize, to target: CGSize, fromEdge: DeckEdge, toEdge: DeckEdge, turn: CGFloat) {
            let rotate = (fromEdge == .bottom) != (toEdge == .bottom)
            let w = rotate ? target.height : target.width
            let h = rotate ? target.width : target.height
            let width = source.width + (w - source.width) * turn
            let height = source.height + (h - source.height) * turn
            showsTarget = turn >= 0.5
            size = rotate && showsTarget ? CGSize(width: height, height: width)
                                        : CGSize(width: width, height: height)
            let direction: CGFloat = fromEdge == .left || toEdge == .right ? 1 : -1
            angle = rotate ? direction * .pi / 2 * (showsTarget ? turn - 1 : turn) : 0
            ink = fromEdge == toEdge ? 1 : DeckTransferMotion.ease(abs(turn - 0.5) / 0.16)
        }
    }

    struct Flight {
        let motion: DeckTransferMotion
        let start: Pose
        let end: CGPoint
        let edge: DeckEdge
        let duration: Double
        let velocity: CGVector

        init(_ motion: DeckTransferMotion, from: Pose, to: CGPoint, edge: DeckEdge, duration: Double,
             velocity: CGVector = .zero) {
            self.motion = motion
            start = from
            end = to
            self.edge = edge
            self.velocity = velocity
            self.duration = duration + motion.order * 0.045
        }

        var arrival: Double { duration + motion.delay }

        func sample(_ elapsed: Double) -> Pose {
            if elapsed >= arrival { return Pose(center: end, turn: 1) }
            // A quick flick peels off in sequence. In a continuous drag
            // each slip is already moving, so keep its speed on release.
            let wait = (1 - start.lift) * motion.delay
            let span = arrival - wait
            let t = min(1, max(0, (elapsed - wait) / span))
            func coast(_ speed: CGFloat, _ distance: CGFloat, _ time: Double) -> CGFloat {
                let tangent = min(max(0, 2 * distance), max(min(0, 2 * distance), speed * span))
                let v = min(1, time)
                return tangent * v * (1 - v) * (1 - v)
            }
            let p = DeckTransferMotion.ease(t)
            let arc = 4 * p * (1 - p)
            let u = min(1.25, motion.scale)
            let side: CGFloat = edge == .right ? -1 : 1
            let spread = motion.phase
            let run = end.x - start.center.x
            let rise = end.y - start.center.y
            // Clear the stack, align along the new rail, then slide straight
            // into the slot. Position and velocity both settle at contact.
            let align = DeckTransferMotion.ease(t / 0.87)
            let bend = 4 * align * (1 - align)
            let x: CGFloat
            let y: CGFloat
            if edge == .bottom {
                x = start.center.x + run * align + spread * 22 * u * bend
                y = start.center.y + rise * p + (54 + 21 * spread) * u * arc
            } else {
                x = start.center.x + run * p + side * (19 + 9 * spread) * u * arc
                y = start.center.y + rise * align + (28 - 27 * spread) * u * bend
            }
            let lift = max(start.lift, DeckTransferMotion.ease(t / 0.26))
                * (1 - DeckTransferMotion.ease((t - 0.69) / 0.31))
            let rotationTime = (elapsed - motion.delay) / duration
            let turn = DeckTransferMotion.ease((rotationTime - 0.14) / 0.46)
            let dx = coast(velocity.dx, run, edge == .bottom ? t / 0.87 : t)
            let dy = coast(velocity.dy, rise, edge == .bottom ? t : t / 0.87)
            return Pose(center: CGPoint(x: x + dx, y: y + dy),
                        angle: start.angle * (1 - align) + (0.11 * spread + 0.046 * side) * bend,
                        lift: lift, turn: turn)
        }
    }
}
