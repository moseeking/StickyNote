import Observation

/// Observable flag tracking an in-flight "authorize & connect" flow so onboarding UI can block re-entry
/// for the whole duration of the macOS TCC prompt and the subsequent folder / note bootstrap.
@MainActor
@Observable
final class PermissionRequestState {
    var isRequesting: Bool = false
}
