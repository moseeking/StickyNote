import SwiftUI

/// Keep the warning symbol distinct without relying on orange text on a light card.
struct SettingsWarning: View {
    let message: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(verbatim: message)
                .foregroundStyle(.primary)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(AppTypography.control)
    }
}

struct SettingsCardBackground: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 15, style: .continuous)
        shape.fill(scheme == .dark ? Color(white: 0.205) : .white)
            .shadow(color: .black.opacity(scheme == .dark ? 0.12 : 0.045), radius: 4, y: 2)
            .overlay { shape.strokeBorder(.primary.opacity(0.085), lineWidth: 0.75) }
    }
}

struct SettingsSectionCardView<Content: View>: View {
    private let title: String?
    private let content: Content

    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                Text(title)
                    .font(AppTypography.control.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 3)
                    .accessibilityAddTraits(.isHeader)
            }
            VStack(alignment: .leading, spacing: 12) {
                content
            }
            .font(AppTypography.control)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18)
            .padding(.vertical, 13)
            .background { SettingsCardBackground() }
        }
    }
}

struct SettingsRow<Control: View>: View {
    let title: String
    let detail: String?
    let control: Control

    init(_ title: String, detail: String? = nil, @ViewBuilder control: () -> Control) {
        self.title = title
        self.detail = detail
        self.control = control()
    }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail {
                    Text(AppTypography.previewText(detail))
                        .font(AppTypography.detail)
                        .lineSpacing(2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            control
        }
        .frame(minHeight: 24)
    }
}
