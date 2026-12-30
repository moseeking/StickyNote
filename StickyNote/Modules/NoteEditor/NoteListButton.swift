import AppKit
import SwiftUI

struct NoteListButton: View {
    let popoverScheme: ColorScheme
    let allowsHover: Bool
    let tokens: ThemeSurfaceTokens
    let active: NoteListStyle?
    let disabled: Bool
    let perform: (NoteEditorCommand) -> Void
    @State private var preferred = NoteListChoice.dash
    @State private var hovering = false
    @State private var showing = false

    private var style: NoteListChoice {
        NoteListChoice.allCases.first { $0.style == active } ?? preferred
    }
    // A different picker takes priority, even during the grace period on exit.
    private var hoverIntent: Bool? { allowsHover && !disabled ? hovering : nil }

    var body: some View {
        EditorToolbarIconButton(title: localized("添加或移除分项"), systemImage: style.icon, tokens: tokens,
                                isActive: active != nil || showing, isDisabled: disabled,
                                help: showing ? "" : localized("切换分项，停留可选横杠或数字")) {
            dismiss()
            perform(.toggleList(style))
        }
        .background {
            ListHoverPopover(isPresented: showing, hovering: $hovering) {
                palette
                    .environment(\.colorScheme, popoverScheme)
            }
        }
        .task(id: hoverIntent) {
            guard let reveal = hoverIntent else { dismiss(); return }
            guard reveal != showing else { return }
            // Leave time to cross the native popover arrow in either direction.
            do {
                try await Task.sleep(for: .milliseconds(reveal ? 420 : 260))
            } catch { return }
            showing = reveal
        }
        .contextMenu {
            ForEach(NoteListChoice.allCases, id: \.self) { option in
                Button(option.title, systemImage: option.icon) { select(option) }
            }
        }
        .accessibilityHint("选择横杠或数字")
        .accessibilityActions {
            ForEach(NoteListChoice.allCases, id: \.self) { option in
                Button(option.title) { select(option) }
            }
        }
    }

    private var palette: some View {
        HStack(spacing: 2) {
            ForEach(NoteListChoice.allCases, id: \.self) { option in
                ListMarkerButton(style: option, tokens: tokens, selected: active != .bullet && option == style) {
                    select(option)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .fixedSize()
    }

    private func dismiss() {
        hovering = false
        showing = false
    }

    private func select(_ style: NoteListChoice) {
        preferred = style
        dismiss()
        perform(.chooseList(style))
    }
}

/// Show the marks as they appear in the note, without the miniature lines of text.
private struct ListMarkerButton: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    let style: NoteListChoice
    let tokens: ThemeSurfaceTokens
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let ink = selected ? tokens.primaryText.swiftUIColor : Color.primary
        let fill = selected ? tokens.headerFill.swiftUIColor : ink.opacity(hovering ? 0.10 : 0)
        let tile = RoundedRectangle(cornerRadius: 12, style: .continuous)
        Button(action: action) {
            Group {
                switch style {
                case .dash:
                    Capsule().frame(width: 14, height: 2.5)
                case .number:
                    Text("1.").font(.system(size: 15, weight: .bold, design: .rounded))
                }
            }
            .frame(width: 32, height: 32)
            .foregroundStyle(ink.opacity(selected || hovering ? 1 : 0.82))
            .background {
                tile.fill(fill)
                    .overlay {
                        if selected {
                            tile.strokeBorder(contrast == .increased ? ink : tokens.border.swiftUIColor.opacity(0.65),
                                              lineWidth: contrast == .increased ? 1.5 : 0.75)
                        }
                    }
                    .shadow(color: .black.opacity(selected ? 0.13 : 0), radius: 1.5, y: 1)
            }
            .animation(reduceMotion ? nil : PaperMotion.hover, value: hovering)
            .contentShape(.rect)
        }
        .buttonStyle(StickyTactileButtonStyle())
        .focusable(false)
        .onHover { hovering = $0 }
        .accessibilityLabel(style.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(style.title)
    }
}

/// SwiftUI's transient popover consumes the first click back on the toolbar.
/// The hover palette owns its dismissal, so clicking still toggles the list.
private struct ListHoverPopover<Content: View>: NSViewRepresentable {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let isPresented: Bool
    @Binding var hovering: Bool
    @ViewBuilder let content: () -> Content

    final class Anchor: NSView {
        var popover: NSPopover?
        var hovering: Binding<Bool>?
        private weak var hoveredWindow: NSWindow?

        // Track both windows even when the edge panel is nonactivating.
        func track(_ view: NSView) {
            view.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                                owner: self, userInfo: nil))
        }

        override func mouseEntered(with event: NSEvent) {
            hoveredWindow = event.window
            hovering?.wrappedValue = true
        }

        override func mouseExited(with event: NSEvent) {
            // The other window may already have received its enter event.
            guard event.window === hoveredWindow else { return }
            hoveredWindow = nil
            hovering?.wrappedValue = false
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func dismiss() {
            popover?.close()
            popover = nil
        }
    }

    func makeNSView(context: Context) -> Anchor {
        let anchor = Anchor()
        anchor.clipsToBounds = true
        anchor.track(anchor)
        return anchor
    }

    func updateNSView(_ anchor: Anchor, context: Context) {
        anchor.hovering = $hovering
        guard isPresented, anchor.window != nil else {
            anchor.dismiss()
            return
        }
        if let popover = anchor.popover, popover.isShown,
           let host = popover.contentViewController as? NSHostingController<Content> {
            host.rootView = content()
            return
        }
        let popover = NSPopover()
        popover.behavior = .applicationDefined
        popover.animates = !reduceMotion
        let host = NSHostingController(rootView: content())
        popover.contentViewController = host
        // Size before anchoring so the arrow starts over the button.
        popover.contentSize = host.view.fittingSize
        anchor.track(host.view)
        anchor.popover = popover
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
    }

    static func dismantleNSView(_ anchor: Anchor, coordinator: ()) {
        anchor.hovering = nil
        anchor.dismiss()
    }
}
