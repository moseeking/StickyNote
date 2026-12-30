import SwiftUI

/// Coordinates in a 24 pt square. The collar sits above the paper even at
/// full insertion. Once the tip touches down only the exposed shaft shortens.
nonisolated struct PaperPinPose {
    static let collarRadius: CGFloat = 4.3
    static let neckHeight: CGFloat = 6.7
    static let seatedAngle: CGFloat = 23
    private static let seatedShaft: CGFloat = 3.6

    /// Keep the hole fixed through the stroke. The collar, needle and cast
    /// shadow carry more visual weight than the highlight on the tilted cap.
    static let punctureOffset: CGPoint = {
        let balance = collarRadius + seatedShaft + neckHeight / 6
        return CGPoint(x: -balance * sin(seatedAngle * .pi / 180), y: 10)
    }()

    let contact: CGFloat
    let press: CGFloat
    let angle: CGFloat
    let lift: CGFloat
    let shaft: CGFloat
    let rebound: CGFloat
    let opacity: CGFloat

    init(insertion: CGFloat) {
        func smooth(_ value: CGFloat) -> CGFloat {
            let t = min(1, max(0, value))
            return t * t * (3 - 2 * t)
        }
        contact = smooth(insertion / 0.40)
        press = smooth((insertion - 0.40) / 0.38)
        let impact = sin(.pi * smooth((insertion - 0.68) / 0.16))
        let settle = sin(.pi * smooth((insertion - 0.84) / 0.16))
        rebound = 0.9 * impact - 0.38 * settle
        lift = 3.6 * (1 - contact)
        angle = Self.seatedAngle + 6 * (1 - press) + 3.5 * (1 - contact)
        shaft = Self.seatedShaft + 6.2 * (1 - press)
        opacity = smooth(insertion / 0.18)
    }

    /// Beside horizontal text, the tip and its shadow pull the pin below
    /// the line. Finish the optical lift by contact so the hole stays put.
    func puncture(forHorizontalTitle horizontal: Bool) -> CGPoint {
        var point = Self.punctureOffset
        if horizontal { point.y -= 1.45 * contact }
        return point
    }
}

struct PaperPin: View, Animatable {
    let size: CGFloat
    var insertion: CGFloat = 1
    var hover: CGFloat = 0
    var isHorizontalTitle = false

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { .init(insertion, hover) }
        set { insertion = newValue.first; hover = newValue.second }
    }

    var body: some View {
        let pose = PaperPinPose(insertion: insertion)
        Canvas { context, bounds in
            guard pose.opacity > 0 else { return }
            let unit = size / 24
            // Overscan only the drawing, not the button or the tab's layout.
            context.translateBy(x: bounds.width / 2, y: bounds.height / 2)
            context.scaleBy(x: unit, y: unit)
            let puncture = pose.puncture(forHorizontalTitle: isHorizontalTitle)
            context.translateBy(x: puncture.x, y: puncture.y)
            func oval(_ x: CGFloat, _ y: CGFloat, _ rx: CGFloat, _ ry: CGFloat) -> Path {
                Path(ellipseIn: CGRect(x: x - rx, y: y - ry, width: rx * 2, height: ry * 2))
            }
            var contact = context
            contact.opacity = pose.contact
            contact.fill(oval(0, 0.5, 2, 1.25), with: .color(.white.opacity(0.78)))
            contact.fill(oval(0, 0, 1.65, 1), with: .color(.black.opacity(0.72)))

            context.rotate(by: .degrees(pose.angle))
            context.translateBy(x: 0, y: -pose.lift)
            let height = PaperPinPose.collarRadius + pose.shaft
            var shadow = context
            shadow.addFilter(.blur(radius: (2.8 - 1.45 * pose.press) * unit))
            shadow.fill(oval(2, -height + 5.5, 7, 4.6), with: .color(.black.opacity(0.13 + 0.17 * pose.press)))

            // The short taper goes into the paper first. The dark outline stays
            // legible on yellow stock, including the 12 pt compact tab.
            let halfWidth = max(1.08, 0.8 / unit)
            let taper = 3.2 - 2.4 * pose.press
            var needle = Path()
            needle.move(to: .zero)
            needle.addLine(to: CGPoint(x: -halfWidth, y: -taper))
            needle.addLine(to: CGPoint(x: -halfWidth, y: -height))
            needle.addLine(to: CGPoint(x: halfWidth, y: -height))
            needle.addLine(to: CGPoint(x: halfWidth, y: -taper))
            needle.closeSubpath()
            let steel = Color(red: 0.16, green: 0.20, blue: 0.28)
            var cast = context
            cast.translateBy(x: 1.35, y: 1.1)
            cast.addFilter(.blur(radius: 0.7 * unit))
            cast.fill(needle, with: .color(.black.opacity(0.32)))
            context.fill(needle, with: .linearGradient(Gradient(colors: [steel, .white, .gray, steel]),
                         startPoint: CGPoint(x: -halfWidth, y: 0), endPoint: CGPoint(x: halfWidth, y: 0)))
            context.stroke(needle, with: .color(steel), style: .init(lineWidth: 0.62, lineJoin: .round))

            context.translateBy(x: 0, y: -height)
            let rim = Color(red: 0.48, green: 0.04, blue: 0.055)
            let red = Color(red: 0.87, green: 0.095, blue: 0.065)
            let coral = Color(red: 1, green: 0.39, blue: 0.28)
            let enamel = GraphicsContext.Shading.linearGradient(
                Gradient(colors: [rim, coral, red, rim, red]),
                startPoint: CGPoint(x: -9, y: 0), endPoint: CGPoint(x: 9, y: 0))
            let foot = oval(0, 0, 8.1, PaperPinPose.collarRadius)
            context.fill(foot, with: enamel)
            context.stroke(foot, with: .color(rim), lineWidth: 0.9)
            context.stroke(oval(0, -0.65, 7.4, 3.65), with: .color(.white.opacity(0.46)), lineWidth: 0.75)
            context.fill(oval(0, -0.6, 5, 2.75), with: .color(rim.opacity(0.9)))
            let neck = Path(roundedRect: CGRect(x: -4, y: -8, width: 8, height: 9), cornerRadius: 2.5)
            context.fill(neck, with: .linearGradient(Gradient(colors: [rim, coral, red, rim]),
                         startPoint: CGPoint(x: -4, y: 0), endPoint: CGPoint(x: 4, y: 0)))

            // Only the head yields on impact. The tip stays in its puncture.
            context.translateBy(x: 0, y: -PaperPinPose.neckHeight + pose.rebound - 0.55 * hover)
            context.scaleBy(x: 1 + 0.04 * pose.rebound, y: 1 - 0.08 * pose.rebound)
            let cap = oval(0, 0, 6.9, 4.9)
            context.fill(cap, with: enamel)
            context.stroke(cap, with: .color(rim), lineWidth: 0.9)
            let face = oval(0, -1.4, 6.7, 4.5)
            context.fill(face, with: .radialGradient(Gradient(colors: [coral, red, rim]),
                         center: CGPoint(x: -2.8 + hover, y: -3.7), startRadius: 1, endRadius: 10))
            context.stroke(face, with: .color(rim.opacity(0.66)), lineWidth: 0.7)
            var glint = Path()
            glint.move(to: CGPoint(x: -4.8 + hover, y: -2.5))
            glint.addQuadCurve(to: CGPoint(x: -0.6 + hover, y: -4.4), control: CGPoint(x: -3.6, y: -4.4))
            context.stroke(glint, with: .color(.white.opacity(0.84)), style: StrokeStyle(lineWidth: 1.3, lineCap: .round))
        }
        // Fade the finished drawing once. Applying alpha to each stroke
        // separately leaves a dark overlap on the cap until the final frame.
        .opacity(pose.opacity)
        .frame(width: size * 1.8, height: size * 1.8)
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Sample both faces from the same reversible stroke. The last part of a
/// withdrawal eases the steel away while the outline settles on the paper.
nonisolated struct PinButtonPose {
    let insertion: CGFloat
    let outline: CGFloat

    init(progress: CGFloat) {
        let travel = min(1, max(0, (progress - 0.15) / 0.85))
        insertion = travel * travel * (2 - travel)
        let reveal = min(1, max(0, 1 - progress / 0.46))
        outline = reveal * reveal * (3 - 2 * reveal)
    }
}

/// The editor toolbar stays at a fixed height while the spine scales.
/// Only the outline follows the close button. The red pin keeps its hole.
nonisolated struct PinButtonLayout {
    let size: CGFloat
    let strip: CGFloat
    let outlineOffset: CGFloat
    let hoverOffset: CGFloat
    let height: CGFloat

    init(scale: CGFloat, horizontal: Bool) {
        size = min(30, max(15, 21 * scale))
        strip = DeckPaperFormat.editor.stripThickness(scale)
        let axis = NoteEditorHeaderView.controlsHeight / 2
        hoverOffset = horizontal ? 0 : axis - strip / 2
        // The thin needle contributes little to the optical centre of SF pin.
        outlineOffset = horizontal ? 0 : hoverOffset + size * 0.075
        // Reserve the lower end of the hover ring at small scales, leaving
        // the seated pin and the start of its animation at the old origin.
        height = horizontal ? strip : max(strip, ceil(axis + size * 0.63))
    }
}

private struct PinButtonLabel: View, Animatable {
    let layout: PinButtonLayout
    let ink: Color
    let isHovered: Bool
    let isHorizontalTitle: Bool
    var progress: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        let size = layout.size
        let pose = PinButtonPose(progress: progress)
        let lift = reduceMotion ? 0 : 1 - pose.outline
        ZStack {
            Circle()
                .fill(ink.opacity(isHovered ? 0.08 * pose.outline : 0))
                .frame(width: size * 1.26, height: size * 1.26)
                .offset(y: layout.hoverOffset)
            Image(systemName: "pin")
                .font(.system(size: size * 0.65, weight: .medium))
                .foregroundStyle(ink.opacity(isHovered ? 1 : 0.72))
                .rotationEffect(.degrees(PaperPinPose.seatedAngle + 5 * lift))
                .scaleEffect(1 - 0.12 * lift)
                .offset(x: size * 0.05 * lift, y: layout.outlineOffset * pose.outline - size * 0.11 * lift)
                .opacity(pose.outline)
            PaperPin(size: size, insertion: pose.insertion, hover: isHovered && !reduceMotion ? 1 : 0,
                     isHorizontalTitle: isHorizontalTitle)
        }
    }
}

/// A single spot on the title strip for inserting and removing a pin.
struct StickyPushpinView: View {
    let isPinned: Bool
    let attached: Bool
    let isHorizontalTitle: Bool
    let scale: CGFloat
    let ink: Color
    let onTogglePin: () -> Void
    @Environment(AppSettings.self) private var settings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    private var pinHelp: String {
        if attached {
            return isPinned ? localized("拔下图钉，恢复自动收起") : localized("钉住便签，防止自动收起")
        }
        return isPinned ? localized("取消置顶，恢复普通窗口层级") : localized("在所有桌面置顶，保持在普通窗口上方")
    }

    var body: some View {
        let layout = PinButtonLayout(scale: scale, horizontal: isHorizontalTitle)
        Button(action: onTogglePin) {
            PinButtonLabel(layout: layout, ink: ink, isHovered: isHovered,
                           isHorizontalTitle: isHorizontalTitle, progress: isPinned ? 1 : 0)
                .animation(reduceMotion ? nil : .linear(duration: isPinned ? 0.49 : 0.42), value: isPinned)
                .animation(reduceMotion ? nil : PaperMotion.hover, value: isHovered)
                .frame(width: layout.strip, height: layout.strip)
                .frame(height: layout.height, alignment: .top)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isPinned ? localized("取消置顶便签") : localized("置顶便签"))
        .accessibilityAddTraits(isPinned ? .isSelected : [])
        .help(pinHelp + settings.shortcutHint(for: .togglePin))
        .onHover { isHovered = $0 }
    }
}
