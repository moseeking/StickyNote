import Foundation
import Observation
import Synchronization

/// One presentation language for the app. Background Notes and history workers
/// read the same locale as SwiftUI without accessing main-actor settings.
@Observable
nonisolated final class AppLocalization: Sendable {
    // The default instance is shared by the app, including background workers.
    // Tests that change language can bind their own instance for just that task tree.
    @TaskLocal static var shared = AppLocalization()
    static let launchLanguage = Bundle.main.preferredLocalizations.first ?? "zh-Hans"

    private let current = Mutex(makeLocale(launchLanguage))

    private static func makeLocale(_ language: String) -> Locale {
        var components = Locale.Components(locale: .current)
        components.languageComponents = .init(identifier: language)
        components.languageComponents.region = Locale.current.region
        return Locale(components: components)
    }

    var locale: Locale {
        access(keyPath: \.locale)
        return current.withLock { $0 }
    }

    @MainActor @discardableResult
    func apply(_ language: String) -> Bool {
        let next = Self.makeLocale(language)
        guard next != locale else { return false }
        withMutation(keyPath: \.locale) {
            current.withLock { $0 = next }
        }
        return true
    }

    func string(forKey key: String, table: String? = nil) -> String {
        Bundle.main.localizedString(forKey: key, value: key, table: table, localizations: [locale.language])
    }
}

/// Keep literal keys and interpolations visible to Xcode's string catalog.
nonisolated func localized(_ resource: LocalizedStringResource) -> String {
    var message = resource
    message.locale = AppLocalization.shared.locale
    return String(localized: message)
}

/// Only app-authored localized resources may contain emphasis. Plain text
/// consumers (help, accessibility and exported messages) use the characters.
nonisolated func localizedWarning(_ resource: LocalizedStringResource, locale: Locale = AppLocalization.shared.locale) -> AttributedString {
    var message = resource
    message.locale = locale
    return AttributedString(localized: message)
}

/// Retain the source of a message, not the language in effect when it arrived.
/// Only the app's own script diagnostics use the NotesErrors catalog.
nonisolated enum AppMessage: Equatable, Sendable {
    case resource(LocalizedStringResource)
    case verbatim(String)
    case script(String)
    case readback(NoteReadbackIssue)
    indirect case backend(NoteBackendError)
    case history(HistoryError)

    static func describing(_ error: Error) -> Self {
        switch error {
        case let error as NoteBackendError: .backend(error)
        case let error as HistoryError: .history(error)
        default: .verbatim(error.localizedDescription)
        }
    }

    var text: String {
        switch self {
        case .resource(let resource): localized(resource)
        case .verbatim(let text): text
        case .script(let key): AppLocalization.shared.string(forKey: key, table: "NotesErrors")
        case .readback(let issue): String(localizedWarning(issue.message).characters)
        case .backend(let error): error.localizedDescription
        case .history(let error): error.localizedDescription
        }
    }
}
