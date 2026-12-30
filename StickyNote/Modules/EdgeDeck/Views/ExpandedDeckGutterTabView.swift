import AppKit
import SwiftUI

/// Side tear-off paper gutter on an expanded deck note; dragging inward pulls & tilts the entire
/// sticky sheet with elastic resistance until it tears free into a floating window.
struct ExpandedDeckGutterTabView: View {
    let noteID: NoteID
    let tokens: ThemeSurfaceTokens
    let edge: DeckEdge
    let scale: Double
    let onCollapseToFan: () -> Void
    let onDetachToFloating: (CGPoint) -> Void
    let onDragStateChanged: (Bool) -> Void
    let onPullOffsetChanged: (CGFloat) -> Void

    @GestureState private var activeDragTranslation: CGSize? = nil

    private let detachThreshold: CGFloat = 52

    private var isActivelyDragging: Bool {
        activeDragTranslation != nil
    }

    private var visualPullOffset: CGFloat {
        let widthDelta = activeDragTranslation?.width ?? 0
        switch edge {
        case .right:
            return min(0, max(-24, widthDelta * 0.38))
        case .left:
            return max(0, min(24, widthDelta * 0.38))
        case .bottom:
            return min(0, max(-24, (activeDragTranslation?.height ?? 0) * 0.38))
        }
    }

    var body: some View {
        EditorPaperSpine(noteID: noteID, tokens: tokens, edge: edge, scale: scale, attached: true) { label in
            Button(action: onCollapseToFan) { label }
                .buttonStyle(.plain)
                .help("点击收起，向屏幕内侧拖动可撕出独立便签")
                .highPriorityGesture(
                    DragGesture(minimumDistance: 6)
                        .updating($activeDragTranslation) { value, state, _ in
                            state = value.translation
                        }
                        .onEnded { value in
                            let inwardDelta = switch edge {
                            case .bottom: -value.translation.height
                            case .right: -value.translation.width
                            case .left: value.translation.width
                            }
                            if inwardDelta >= detachThreshold {
                                onDetachToFloating(NSEvent.mouseLocation)
                            }
                        }
                )
                .onChange(of: visualPullOffset) { _, newOffset in
                    onPullOffsetChanged(newOffset)
                }
                .onChange(of: isActivelyDragging) { _, dragging in
                    onDragStateChanged(dragging)
                    if !dragging {
                        onPullOffsetChanged(0)
                    }
                }
                .onDisappear {
                    onPullOffsetChanged(0)
                    onDragStateChanged(false)
                }
        }
    }
}

/// The same labelled strip stays with the sheet when it leaves the deck.
struct EditorPaperSpine<Content: View>: View {
    @Environment(WorkspaceStore.self) private var store
    let noteID: NoteID
    let tokens: ThemeSurfaceTokens
    let edge: DeckEdge
    let scale: CGFloat
    let attached: Bool
    @ViewBuilder let interactiveTitle: (EditorSpineTitle) -> Content

    var body: some View {
        let note = store.note(for: noteID)
        let stack = edge == .bottom ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
        stack {
            // The drag surface and collapse gesture must never cover the pin.
            StickyPushpinView(isPinned: note?.isPinned == true, attached: attached,
                              isHorizontalTitle: edge == .bottom, scale: scale, ink: tokens.primaryText.swiftUIColor) {
                store.togglePin(for: noteID)
            }
            interactiveTitle(EditorSpineTitle(title: note?.displayTitle ?? localized("便签"), tokens: tokens,
                                              edge: edge, scale: scale, attached: attached))
        }
    }
}

struct EditorSpineTitle: View {
    let title: String
    let tokens: ThemeSurfaceTokens
    let edge: DeckEdge
    let scale: CGFloat
    let attached: Bool

    var body: some View {
        if edge == .bottom {
            HStack(spacing: 10) {
                Text(title)
                    .font(AppTypography.Deck(scale: scale).titleFont)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if attached {
                    Image(systemName: "chevron.down").font(.caption.weight(.semibold))
                }
            }
            .foregroundStyle(tokens.primaryText.swiftUIColor)
            .padding(.trailing, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(.rect)
        } else {
            verticalLabel
        }
    }

    private var verticalLabel: some View {
        let labelSize = AppTypography.Deck(scale: scale).summarySize
        let pitch = labelSize * 1.32
        return VStack(spacing: 4) {
            GeometryReader { space in
                VerticalNoteTitleView(
                    title: title,
                    textColor: tokens.secondaryText.swiftUIColor,
                    maxCharacters: min(18, max(1, Int(space.size.height / pitch))),
                    edge: edge,
                    size: labelSize,
                    pitch: pitch
                )
                .frame(maxWidth: .infinity, alignment: .top)
            }

            Group {
                if attached {
                    Image(systemName: edge == .right ? "chevron.right" : "chevron.left")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(tokens.primaryText.swiftUIColor.opacity(0.72))
                } else {
                    VStack(spacing: 3) {
                        ForEach(0..<3, id: \.self) { _ in
                            Capsule()
                                .fill(tokens.primaryText.swiftUIColor.opacity(0.22))
                                .frame(width: 10 * scale, height: 1.5)
                                .shadow(color: .white.opacity(0.48), radius: 0, y: 1)
                        }
                    }
                }
            }
            .padding(.bottom, 19)
            .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(.rect)
    }
}
