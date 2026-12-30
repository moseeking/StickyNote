import SwiftUI

// AppKit can render on a later run-loop turn, outside the task that created
// the root. Keep that task's language source and observe its current locale.
struct AppLocaleModifier: ViewModifier {
    private let localization = AppLocalization.shared

    func body(content: Content) -> some View {
        content.environment(\.locale, localization.locale)
    }
}

extension View {
    /// Injects StickyNote's shared `@Observable` environment objects into any SwiftUI root view.
    @MainActor
    func withAppEnvironment(_ environment: AppEnvironment) -> some View {
        self
            .environment(environment.workspaceStore)
            .environment(environment.themeManager)
            .environment(environment.appSettings)
            .environment(environment.mcpService)
            .modifier(AppLocaleModifier())
    }
}
