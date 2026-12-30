import SwiftUI

/// Lift the top sheet in place. The editor continues from its measured position.
struct DeckNewNoteButtonView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.deckReveal) private var reveal
    @Environment(ThemeManager.self) private var themeManager
    @Environment(\.colorScheme) private var colorScheme

    let edge: DeckEdge
    let scale: Double
    let tabCount: Int
    let nextColor: NoteColor
    let canCreateNote: Bool
    @Binding var lifting: Bool
    var onTearStarted: (() -> Void)? = nil
    let action: (DeckPadLift?) -> Void

    @State private var isHovered = false
    @State private var buttonFrame: CGRect = .zero

    var body: some View {
        let unit = CGFloat(min(max(scale, 0.7), 1.8))
        let target = DeckGeometry.padSize(scale: unit, edge: edge)
        let lift = DeckPadLift.fromPad(in: buttonFrame, scale: unit, edge: edge)
        let hover = isHovered && !reduceMotion
        let inward: CGFloat = edge == .bottom ? 0 : edge == .right ? -1 : 1
        let depth = reduceMotion ? 0 : DeckGeometry.revealDepth(
            progress: reveal, index: tabCount, scale: unit
        )
        let top = themeManager.deckPaper(for: nextColor, scheme: colorScheme)
        let label = canCreateNote ? localized("撕一张新便签") : localized("连接备忘录以新建便签")

        Button {
            triggerTearOff(lift)
        } label: {
            ZStack {
                // Reveal the stack along the dock axis, lifting toward the desktop.
                ZStack {
                    ForEach([2, 1], id: \.self) { layer in
                        let n = CGFloat(layer)
                        let depth = (3 * (n - 1) + (hover ? n * 0.85 : 0)) * unit
                        let inset = (hover ? 0.5 : 1.1) * n * unit
                        let size = CGSize(width: lift.size.width - (edge == .bottom ? 0 : inset * 2),
                                          height: lift.size.height - (edge == .bottom ? inset * 2 : 0))
                        stock(layer == 1 ? nextColor.next() : nextColor.next().next(), size: size,
                              radius: lift.cornerRadius)
                            .rotationEffect(.degrees(hover && !lifting ? (layer == 1 ? -3 : 4) : 0))
                            .offset(x: edge == .bottom ? depth : 0, y: edge == .bottom ? 0 : depth)
                    }
                }
                .offset(lifting ? DeckPadLift.retreat(scale: unit, edge: edge) : .zero)

                DeckTearablePadSheetView(
                    tokens: top,
                    scale: unit,
                    cornerRadius: lift.cornerRadius,
                    peelSize: lifting ? lift.peel : (hover ? 9.5 : 6.5) * unit,
                    isHovered: hover,
                    isPeeling: lifting
                )
                .frame(width: lift.size.width, height: lift.size.height)
                .scaleEffect(lifting ? lift.zoom : 1)
                .rotationEffect(.degrees(lifting ? lift.angle : (hover ? lift.angle * 0.4 : 0)))
                .offset(lifting ? lift.offset : CGSize(width: hover ? 2 * inward * unit : 0, height: hover ? -2 * unit : 0))
                .offset(x: lift.center.x - buttonFrame.midX, y: lift.center.y - buttonFrame.midY)
            }
            .offset(x: depth * inward, y: edge == .bottom ? -depth : 0)
            .frame(width: target.width, height: target.height)
            .contentShape(.rect)
        }
        .buttonStyle(PadPressStyle())
        .accessibilityLabel(label)
        .help(label)
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .named("deckPanel"))
        } action: { frame in
            buttonFrame = frame
        }
        .onHover { hovering in
            guard !lifting else { return }
            withAnimation(reduceMotion ? nil : PaperMotion.lift) {
                isHovered = hovering
            }
        }
        .onDisappear {
            lifting = false
            isHovered = false
        }
    }

    private func stock(_ color: NoteColor, size: CGSize, radius: CGFloat) -> some View {
        let paper = themeManager.deckPaper(for: color, scheme: colorScheme)
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return shape.fill(paper.headerFill.swiftUIColor)
            .overlay { PaperFiberTextureView().clipShape(shape).opacity(0.44) }
            .overlay { shape.strokeBorder(.white.opacity(0.68), lineWidth: 0.7) }
            .frame(width: size.width, height: size.height)
            .deckShadow(color: .black.opacity(0.19), radius: 0.8, x: edge == .bottom ? 1 : 0, y: 1)
    }

    private func triggerTearOff(_ lift: DeckPadLift) {
        guard !lifting else { return }
        guard canCreateNote, !reduceMotion, !buttonFrame.isEmpty else {
            action(nil)
            return
        }
        onTearStarted?()
        // Keep moving through the handoff to DeckPadUnfold.
        withAnimation(.timingCurve(0.32, 0, 0.66, 0.52, duration: 0.14), completionCriteria: .logicallyComplete) {
            lifting = true
        } completion: {
            guard lifting else { return }
            // Keep the lifted pose until the new panel has replaced this one.
            // A previously hovered tab can retract and resize the panel during the lift.
            action(.fromPad(in: buttonFrame, scale: lift.scale, edge: lift.edge))
            lifting = false
        }
    }
}

private struct PadPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .animation(configuration.isPressed ? PaperMotion.press : PaperMotion.lift) { label in
                label.scaleEffect(configuration.isPressed && !reduceMotion ? 0.975 : 1)
            }
    }
}
