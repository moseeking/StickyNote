import SwiftUI

/// Status controls share the same compact fallback on narrow papers.
struct NoteStatusLabel: View {
    let tokens: ThemeSurfaceTokens
    var paused = false
    var protection: NoteProtectionReason?

    var body: some View {
        let warning = protection != nil && protection != .unverifiedList && protection != .passwordProtected
        let ink = warning ? tokens.formatWarning.swiftUIColor : tokens.primaryText.swiftUIColor
        ViewThatFits(in: .horizontal) {
            label(paused ? localized("同步已暂停") : localized("只读"))
            label(nil)
        }
        .font(AppTypography.metadata.weight(.semibold))
        .foregroundStyle(ink)
        .frame(height: 24)
        .background(ink.opacity(0.065), in: .capsule)
        .contentShape(.capsule)
    }

    private func label(_ caption: String?) -> some View {
        HStack(spacing: 4) {
            if paused {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
            } else {
                Image(systemName: "lock.fill")
            }
            if let caption { Text(caption) }
            Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
        }
        .padding(.horizontal, caption == nil ? 4 : 7)
        .fixedSize()
    }
}

/// Popovers have their own target size, independent of the width of the paper.
/// Keep both pointer tracking and clicks on the same stationary rectangle.
struct NoteStatusTool: View {
    let title: String
    let symbol: String
    let tokens: ThemeSurfaceTokens
    @Environment(\.isEnabled) private var isEnabled
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        let ink = tokens.primaryText.swiftUIColor
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(hovered && isEnabled ? ink : tokens.secondaryText.swiftUIColor)
                .frame(width: 30, height: 30)
                .background(ink.opacity(hovered && isEnabled ? 0.09 : 0), in: .rect(cornerRadius: 8))
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(title)
        .accessibilityLabel(title)
    }
}

/// Both popovers keep the Notes shortcut at the same trailing position.
struct NoteStatusHeader<Tools: View>: View {
    let title: String
    let tokens: ThemeSurfaceTokens
    @Binding var isPresented: Bool
    let onOpenInNotes: (() -> Void)?
    @ViewBuilder let tools: () -> Tools

    var body: some View {
        HStack(spacing: 2) {
            Text(title)
                .font(AppTypography.section)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            HStack(spacing: 2) {
                tools()
                if let onOpenInNotes {
                    NoteStatusTool(title: localized("在 Apple 备忘录中打开"), symbol: "arrow.up.right", tokens: tokens) {
                        isPresented = false
                        onOpenInNotes()
                    }
                }
            }
            .fixedSize()
        }
    }
}

struct NoteStatusAction: View {
    let title: String
    let tokens: ThemeSurfaceTokens
    var symbol: String?
    var primary = false
    let perform: () -> Void
    @State private var hovered = false

    var body: some View {
        let ink = tokens.primaryText.swiftUIColor
        Button(action: perform) {
            HStack(spacing: 5) {
                if let symbol { Image(systemName: symbol) }
                Text(title)
            }
            .font(AppTypography.detail.weight(.medium))
            .foregroundStyle(primary ? tokens.surfaceFill.swiftUIColor : ink)
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(ink.opacity(primary ? 1 : (hovered ? 0.16 : 0.09)), in: .rect(cornerRadius: 6))
            .contentShape(.rect)
            .fixedSize()
        }
        .buttonStyle(StickyTactileButtonStyle())
        .onHover { hovered = $0 }
    }
}

/// Keep the same warning visible when comparing a draft with the Notes version.
struct NoteProtectionMessage: View {
    let reason: NoteProtectionReason?
    let tokens: ThemeSurfaceTokens

    private var summary: AttributedString {
        reason?.formattedSummary ?? localizedWarning("这张便签在**本机只读**。Apple 备忘录中的更新仍会同步到这里。")
    }

    var explanation: String { String(summary.characters) }

    var body: some View {
        let warn = reason.map { !$0.canConfirmEditing && $0 != .passwordProtected } ?? false
        Text(summary)
            .font(AppTypography.detail)
            .foregroundStyle((warn ? tokens.formatWarning : tokens.primaryText).swiftUIColor)
    }
}

/// The explanation stays available without taking space away from the document.
struct NoteProtectionBannerView: View {
    @Environment(DeckStateMachine.self) private var deck: DeckStateMachine?
    @State private var showing = false
    let noteID: NoteID
    let version: Int
    let reason: NoteProtectionReason?
    let tokens: ThemeSurfaceTokens
    let isBusy: Bool
    let onOpenInNotes: (() -> Void)?
    let onUnlock: (() -> Void)?
    let onConfirm: () -> Void

    var body: some View {
        let message = NoteProtectionMessage(reason: reason, tokens: tokens)
        Button { showing.toggle() } label: {
            NoteStatusLabel(tokens: tokens, protection: reason)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("只读模式")
        .accessibilityHint(message.explanation)
        .help(Text(verbatim: message.explanation))
        .popover(isPresented: $showing, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                NoteStatusHeader(title: localized("只读模式"), tokens: tokens, isPresented: $showing,
                                 onOpenInNotes: onOpenInNotes) {}
                    .disabled(isBusy)
                message.fixedSize(horizontal: false, vertical: true)
                if let onUnlock {
                    editAction(reason == nil ? localized("恢复编辑") : localized("取消手动只读"), "lock.open", onUnlock)
                } else if let reason, reason.canConfirmEditing {
                    editAction(localized("按分项编辑"), "pencil", onConfirm)
                }
            }
            .padding(14)
            .frame(width: 264)
            .foregroundStyle(tokens.primaryText.swiftUIColor)
            .background(tokens.surfaceFill.swiftUIColor)
        }
        .onChange(of: version) { showing = false }
        .onChange(of: onUnlock != nil) { showing = false }
        .onChange(of: showing) { _, open in deck?.setPresented(.readOnly, open, for: noteID) }
        .onDisappear { deck?.setPresented(.readOnly, false, for: noteID) }
    }

    private func editAction(_ title: String, _ symbol: String, _ action: @escaping () -> Void) -> some View {
        NoteStatusAction(title: title, tokens: tokens, symbol: symbol) {
            showing = false
            action()
        }
        .disabled(isBusy)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}
