import AppKit
import SwiftUI

/// Ink controls sit directly on the lower paper margin.
struct NoteEditorFooterBarView: View {
    @Environment(ThemeManager.self) private var themeManager
    @Environment(AppSettings.self) private var appSettings
    @Environment(WorkspaceStore.self) private var workspaceStore
    @Environment(\.deckPaperScheme) private var deckPaperScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    let noteID: NoteID
    let noteColor: NoteColor
    let tokens: ThemeSurfaceTokens
    let isEditable: Bool
    var protection: NoteProtectionReason? = nil
    let isPerformingAction: Bool
    let onSelectColor: (NoteColor) -> Void
    let currentBlockStyle: () -> NoteBlockStyle?
    let inlineStyle: NoteInlineStyle
    let paragraph: NoteParagraphFormat
    let onExecuteCommand: (NoteEditorCommand) -> Void
    var deletionRevision: () -> Int = { 0 }
    let onDelete: () -> Void
    let onOpenInNotes: (() -> Void)?

    @State private var isShowingColorPicker = false
    @State private var isShowingTypePicker = false
    @State private var selectedStyle: NoteBlockStyle?
    @State private var deleteTarget: DeleteTarget?
    @State private var isColorHovered = false
    @State private var isJumpHovered = false

    // A refresh can replace the same note while confirmation is on screen.
    private struct DeleteTarget: Equatable {
        let noteID: NoteID
        let revision: Int
    }

    private var currentTarget: DeleteTarget {
        DeleteTarget(noteID: noteID, revision: deletionRevision())
    }

    private var deletePresented: Binding<Bool> {
        Binding(get: { deleteTarget == currentTarget },
                set: { if !$0 { deleteTarget = nil } })
    }

    // Popovers follow the desktop, even when the paper uses light-mode ink.
    private var popoverScheme: ColorScheme { deckPaperScheme ?? colorScheme }

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            // Leave a gap between formatting and Delete even on the narrowest paper.
            let count: CGFloat = (isEditable ? 8 : 2) + (onOpenInNotes == nil ? 0 : 1)
            let maxSlot: CGFloat = width < 228 && !isEditable ? 21 : EditorToolbarIconButton.size
            let slot = max(18, min(maxSlot, floor((width - 22) / count)))
            toolbar(compact: width < (isEditable ? 296 : 264), slot: slot)
                .environment(\.editorIconWidth, slot)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(height: 43)
    }

    private func emphasisButton(_ title: String, icon: String, active: Bool?,
                                command: NoteEditorCommand, shortcut: ShortcutCommand) -> some View {
        EditorToolbarIconButton(
            title: title, systemImage: icon, tokens: tokens, isActive: active == true,
            isDisabled: isPerformingAction || active == nil,
            help: (active == true ? localized("取消\(title)") : title) + appSettings.shortcutHint(for: shortcut)
        ) { onExecuteCommand(command) }
    }

    private func toolbar(compact: Bool, slot: CGFloat) -> some View {
        let swatch = themeManager.deckPaper(for: noteColor, scheme: popoverScheme)
        return HStack(spacing: compact ? 0 : 4) {
            Button {
                isShowingColorPicker.toggle()
            } label: {
                RoundedRectangle(cornerRadius: 2)
                    .fill(swatch.headerFill.swiftUIColor)
                    .animation(reduceMotion ? nil : PaperMotion.ink, value: noteColor)
                    .frame(width: 15, height: 16)
                    .overlay {
                        RoundedRectangle(cornerRadius: 2)
                            .strokeBorder(.white.opacity(0.84), lineWidth: 1)
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 2)
                            .stroke(swatch.primaryText.swiftUIColor.opacity(0.27), lineWidth: 0.6)
                    }
                    .shadow(color: .black.opacity(0.15), radius: 1, y: 1)
                    .rotationEffect(.degrees(reduceMotion || isColorHovered || isShowingColorPicker ? 0 : -5))
                    .scaleEffect(!reduceMotion && (isColorHovered || isShowingColorPicker) ? 1.08 : 1.0)
                    .frame(width: slot, height: 26)
                    .contentShape(.circle)
            }
            .buttonStyle(StickyTactileButtonStyle())
            .accessibilityLabel("切换便签纸颜色")
            .help("更换便签纸颜色（当前：\(noteColor.displayName)）")
            .onHover { hovering in
                withAnimation(reduceMotion ? nil : PaperMotion.lift) {
                    isColorHovered = hovering
                }
            }
            .popover(isPresented: $isShowingColorPicker, arrowEdge: .top) {
                NoteColorSwatchPopoverView(selectedColor: noteColor) { chosen in
                    onSelectColor(chosen)
                    isShowingColorPicker = false
                }
                .environment(\.colorScheme, popoverScheme)
            }

            if isEditable {
                HStack(spacing: compact ? 0 : 2) {
                    NoteListButton(popoverScheme: popoverScheme,
                                   allowsHover: !isShowingColorPicker && !isShowingTypePicker && !deletePresented.wrappedValue,
                                   tokens: tokens, active: paragraph.listStyle,
                                   disabled: isPerformingAction, perform: onExecuteCommand)
                        .id(noteID)

                    EditorToolbarIconButton(
                        title: localized("选择字号和段落样式"),
                        systemImage: "textformat.size",
                        tokens: tokens,
                        isActive: isShowingTypePicker,
                        isDisabled: isPerformingAction,
                        help: localized("选择当前段落的字号和样式")
                    ) {
                        selectedStyle = currentBlockStyle()
                        isShowingTypePicker.toggle()
                    }
                    .popover(isPresented: $isShowingTypePicker, arrowEdge: .top) {
                        ParagraphStylePicker(selection: selectedStyle, baseSize: appSettings.editorFontSize, paper: swatch) { style in
                            isShowingTypePicker = false
                            onExecuteCommand(.setBlockStyle(style))
                        }
                        .environment(\.colorScheme, popoverScheme)
                    }

                    emphasisButton(localized("粗体"), icon: "bold", active: inlineStyle.traits.contains(.boldFontMask),
                                   command: .toggleBold, shortcut: .bold)
                    emphasisButton(localized("斜体"), icon: "italic",
                                   active: inlineStyle.canItalicize ? inlineStyle.traits.contains(.italicFontMask) : nil,
                                   command: .toggleItalic, shortcut: .italic)
                    emphasisButton(localized("下划线"), icon: "underline", active: inlineStyle.underline,
                                   command: .toggleUnderline, shortcut: .underline)
                    emphasisButton(localized("删除线"), icon: "strikethrough", active: inlineStyle.strikethrough,
                                   command: .toggleStrikethrough, shortcut: .strikethrough)
                }
            } else if let protection, let label = protection.readOnlyLabel {
                Spacer(minLength: 4)
                Text(label)
                    .font(AppTypography.detail.weight(.semibold))
                    .foregroundStyle(tokens.formatWarning.swiftUIColor)
                    .lineLimit(1)
                    .allowsTightening(true)
                    .minimumScaleFactor(0.8)
                    .help(Text(verbatim: protection.localizedSummary))
            }

            Spacer(minLength: compact ? 8 : 4)

            EditorToolbarIconButton(
                title: localized("删除便签"),
                systemImage: "trash",
                tokens: tokens,
                isDestructive: true,
                isDisabled: isPerformingAction || workspaceStore.conflictedDrafts[noteID] != nil,
                help: localized("删除到 Apple 备忘录「最近删除」")
            ) {
                deleteTarget = currentTarget
            }
            .popover(isPresented: deletePresented, arrowEdge: .top) {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("删除这张便签？")
                            .font(AppTypography.section)
                            .foregroundStyle(.primary)
                        Text(workspaceStore.isPendingDraftNote(noteID)
                             ? localizedWarning("这张便签尚未同步，**删除后无法恢复**。")
                             : localizedWarning("这张便签也会**从 Apple 备忘录中删除**。"))
                            .font(AppTypography.detail)
                            .lineSpacing(3)
                            .foregroundStyle(.primary.opacity(0.8))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: 8) {
                        Spacer()
                        Button {
                            deleteTarget = nil
                        } label: {
                            Text("取消")
                                .frame(width: 58, height: 26)
                                .background(.primary.opacity(0.10), in: Capsule())
                                .contentShape(.capsule)
                        }
                        .keyboardShortcut(.cancelAction)
                        // A destructive-role button can ignore clicks in a
                        // nonactivating popover. This is the explicit second
                        // click, never the default action for Return.
                        Button {
                            let target = deleteTarget
                            deleteTarget = nil
                            // A click can arrive before SwiftUI dismisses an obsolete popover.
                            guard target == currentTarget, workspaceStore.conflictedDrafts[noteID] == nil else { return }
                            onDelete()
                        } label: {
                            Text("删除")
                                .foregroundStyle(.white)
                                .frame(width: 58, height: 26)
                                .background(Color(red: 0.81, green: 0.18, blue: 0.16), in: Capsule())
                                .contentShape(.capsule)
                        }
                    }
                    .font(AppTypography.control.weight(.medium))
                    .buttonStyle(StickyTactileButtonStyle())
                }
                .padding(12)
                .frame(width: 218)
                .environment(\.colorScheme, popoverScheme)
            }

            if let onOpenInNotes {
                Button(action: onOpenInNotes) {
                    let jump: CGFloat = isJumpHovered && !reduceMotion ? 1 : 0
                    let arrow = Image(systemName: "arrow.up.right").offset(x: jump, y: -jump)
                    ViewThatFits(in: .horizontal) {
                        if !compact || (!isEditable && protection?.readOnlyLabel == nil) {
                            HStack(spacing: 3) {
                                Text("备忘录")
                                arrow
                            }
                            .fixedSize()
                        }
                        arrow
                            .frame(width: 14)
                    }
                    .font(AppTypography.detail.weight(.semibold))
                    .foregroundStyle(isJumpHovered ? tokens.primaryText.swiftUIColor : tokens.secondaryText.swiftUIColor)
                    .padding(.horizontal, max(0, (slot - 14) / 2))
                    .frame(height: 26)
                    .background(tokens.headerFill.swiftUIColor.opacity(isJumpHovered ? 0.55 : 0), in: Capsule())
                    .contentShape(.capsule)
                }
                .buttonStyle(StickyTactileButtonStyle())
                .accessibilityLabel("在 Apple 备忘录中打开")
                .disabled(isPerformingAction)
                .opacity(isPerformingAction ? 0.45 : 1.0)
                .help("直接跳转至 Apple 备忘录中查看或编辑此笔记\(appSettings.shortcutHint(for: .openInNotes))")
                .onHover { hovering in
                    withAnimation(reduceMotion ? nil : PaperMotion.hover) {
                        isJumpHovered = isPerformingAction ? false : hovering
                    }
                }
            }
        }
        .frame(height: 26)
        .compositingGroup()
        .padding(.horizontal, 2)
        .padding(.top, 7)
        .overlay(alignment: .top) {
            Rectangle().fill(tokens.primaryText.swiftUIColor.opacity(0.12)).frame(height: 0.5)
        }
        .padding(.horizontal, compact ? 5 : 13)
        .padding(.bottom, 10)
        .onChange(of: isEditable) { _, editable in
            if !editable { isShowingTypePicker = false }
        }
        .onChange(of: noteID) { oldID, newID in
            guard workspaceStore.promotedOrigin(for: newID) != oldID else { return }
            isShowingColorPicker = false
            isShowingTypePicker = false
            deleteTarget = nil
        }
    }
}

private struct ParagraphStylePicker: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let selection: NoteBlockStyle?
    let baseSize: CGFloat
    let paper: ThemeSurfaceTokens
    let onSelect: (NoteBlockStyle) -> Void

    @State private var hovered: NoteBlockStyle?

    var body: some View {
        HStack(spacing: 2) {
            if selection != nil {
                swatch(.body, localized("正文"), previewSize: 14)
                swatch(.heading, localized("副标题"), previewSize: 19)
                swatch(.title, localized("标题"), previewSize: 25)
            } else {
                VStack(spacing: 5) {
                    Text("列表使用正文字号")
                        .font(AppTypography.control.weight(.medium))
                    Text("退出列表后可切换段落样式")
                        .font(AppTypography.detail)
                        .foregroundStyle(.primary.opacity(0.8))
                }
                .frame(width: 200, height: 48)
            }
        }
        .padding(7)
        .fixedSize()
    }

    private func swatch(_ style: NoteBlockStyle, _ label: String, previewSize: CGFloat) -> some View {
        let size = NoteTypography.pointSize(for: style, base: baseSize)
        let selected = style == selection
        let highlighted = hovered == style && !selected
        let ink = selected ? paper.primaryText.swiftUIColor : Color.primary
        let fill = selected ? paper.headerFill.swiftUIColor : Color.primary.opacity(highlighted ? 0.10 : 0)
        let tile = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return Button {
            onSelect(style)
        } label: {
            Text("A")
                .font(.system(size: previewSize, weight: .medium, design: .rounded))
                .foregroundStyle(ink.opacity(selected || highlighted ? 1 : 0.82))
                .alignmentGuide(.top) { $0[.firstTextBaseline] - 25 }
                .frame(width: 42, height: 36, alignment: .top)
                .background {
                    tile.fill(fill)
                        .overlay { tile.strokeBorder(paper.border.swiftUIColor.opacity(selected ? 0.65 : 0), lineWidth: 0.75) }
                        .shadow(color: .black.opacity(selected ? 0.13 : 0), radius: 1.5, y: 1)
                }
                .animation(reduceMotion ? nil : PaperMotion.hover, value: highlighted)
                .contentShape(.rect)
        }
        .buttonStyle(StickyTactileButtonStyle())
        .help(label)
        .accessibilityLabel("\(label)，\(size, format: .number) 磅")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .onHover { hovering in
            if hovering { hovered = style }
            else if hovered == style { hovered = nil }
        }
    }
}
