import SwiftUI

/// Keep the sheet controls in the same ink as the editor toolbar.
struct NoteTrafficLightsView: View {
    let tokens: ThemeSurfaceTokens
    let onClose: (() -> Void)?
    let onDetachToFloating: (() -> Void)?

    var body: some View {
        HStack(spacing: 2) {
            if let onClose {
                EditorToolbarIconButton(
                    title: localized("关闭便签"), systemImage: "xmark", tokens: tokens,
                    help: localized("关闭或收起便签（⌘W）"), action: onClose
                )
            }
            if let onDetachToFloating {
                EditorToolbarIconButton(
                    title: localized("独立悬浮打开"), systemImage: "rectangle.portrait.on.rectangle.portrait",
                    tokens: tokens, help: localized("脱离边缘卡组为独立悬浮窗"), action: onDetachToFloating
                )
            }
        }
    }
}
