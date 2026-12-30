import AppKit
import ApplicationServices
import Foundation

/// Checks and guides macOS Automation (Apple Events) permission for controlling Apple Notes.
nonisolated struct NotesPermissionManager: Sendable {
    typealias Result = (state: NotesPermissionState, isProcessNotRunning: Bool)
    private let passive: Query
    private let interactive: Query

    init(passiveTimeout: Duration = .seconds(4), probe: @escaping @Sendable (Bool) -> Result = systemPermission) {
        passive = Query(timeout: passiveTimeout) { probe(false) }
        interactive = Query(timeout: nil) { probe(true) }
    }

    static let notesBundleIdentifier = "com.apple.Notes"

    /// Foreground launch from a menu command. Background connection checks never use this.
    @MainActor
    static func openNotes() {
        let workspace = NSWorkspace.shared
        guard let url = workspace.urlForApplication(withBundleIdentifier: notesBundleIdentifier) else { return }
        workspace.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    /// Deep link to System Settings → Privacy & Security → Automation.
    static let automationSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation"
    )

    /// Queries the current Automation permission state for `com.apple.Notes`.
    ///
    /// Pass `promptIfNeeded: true` only when triggered explicitly by user onboarding or a user action.
    func checkStatus(promptIfNeeded: Bool = false) async -> NotesPermissionState {
        await checkDetailedStatus(promptIfNeeded: promptIfNeeded).state
    }

    /// Only startup and explicit reconnects may launch Notes. Passive probes must leave it closed.
    @MainActor
    func prepareConnection(promptIfNeeded: Bool) async -> NotesPermissionState {
        await Self.resolveConnection(
            promptIfNeeded: promptIfNeeded,
            check: { prompt in await checkDetailedStatus(promptIfNeeded: prompt) },
            launch: {
                let workspace = NSWorkspace.shared
                guard let url = workspace.urlForApplication(withBundleIdentifier: Self.notesBundleIdentifier) else {
                    throw NoteBackendError.hostAppUnavailable(.resource("未找到系统「备忘录」应用。"))
                }
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = false
                _ = try await workspace.openApplication(at: url, configuration: configuration)
            }
        )
    }

    @MainActor
    static func resolveConnection(
        promptIfNeeded: Bool,
        check: (Bool) async -> Result,
        launch: () async throws -> Void
    ) async -> NotesPermissionState {
        var result = await check(false)
        if result.isProcessNotRunning {
            do {
                try Task.checkCancellation()
                try await launch()
                // Launch Services can return just before the Apple Events endpoint is registered.
                for attempt in 0..<12 {
                    if attempt > 0 { try await Task.sleep(for: .milliseconds(150)) }
                    result = await check(false)
                    if !result.isProcessNotRunning { break }
                }
            } catch is CancellationError {
                return .unavailable(Task.isCancelled ? .resource("操作已取消，请稍后重试。") : .backend(.interrupted))
            } catch {
                return .unavailable(.describing(error))
            }
        }
        guard !result.isProcessNotRunning else {
            return .unavailable(.resource("备忘录尚未就绪，请打开「备忘录」完成首次设置后重试。"))
        }
        if promptIfNeeded, result.state == .notDetermined, !Task.isCancelled {
            let requested = await check(true)
            return requested.isProcessNotRunning ? .unavailable(.resource("备忘录已退出，请重试。")) : requested.state
        }
        return result.state
    }

    func checkDetailedStatus(promptIfNeeded: Bool = false) async -> Result {
        await (promptIfNeeded ? interactive : passive).check()
    }

    /// The synchronous Apple Event call can block indefinitely on a locked Mac.
    /// Keep one native thread per kind of query. A passive timeout releases callers
    /// without starting more threads or imposing a deadline on a consent dialog.
    private actor Query {
        private let timeout: Duration?
        private let probe: @Sendable () -> Result
        private var waiters: [CheckedContinuation<Result, Never>] = []
        private var busy = false
        private var timer: Task<Void, Never>?
        private var timedOut: Result { (.unavailable(.resource("检查超时，请确认 Mac 已解锁后重试。")), false) }

        init(timeout: Duration?, probe: @escaping @Sendable () -> Result) {
            self.timeout = timeout
            self.probe = probe
        }

        func check() async -> Result {
            if busy && waiters.isEmpty { return timedOut }
            return await withCheckedContinuation { waiter in
                waiters.append(waiter)
                guard !busy else { return }
                busy = true
                if let timeout {
                    timer = Task {
                        do { try await Task.sleep(for: timeout) } catch { return }
                        guard !Task.isCancelled else { return }
                        resume(timedOut)
                    }
                }
                Thread.detachNewThread { [probe] in
                    let result = probe()
                    Task { await self.finished(result) }
                }
            }
        }

        private func finished(_ result: Result) {
            timer?.cancel()
            timer = nil
            busy = false
            // Empty after timeout. Discard this late result and query afresh on retry.
            resume(result)
        }

        private func resume(_ result: Result) {
            for waiter in waiters { waiter.resume(returning: result) }
            waiters.removeAll()
        }
    }

    private static func systemPermission(promptIfNeeded: Bool) -> Result {
        let descriptor = NSAppleEventDescriptor(bundleIdentifier: notesBundleIdentifier)
        let status: OSStatus? = withExtendedLifetime(descriptor) {
            guard let target = descriptor.aeDesc else { return nil }
            return AEDeterminePermissionToAutomateTarget(target, typeWildCard, typeWildCard, promptIfNeeded)
        }
        guard let status else { return (.unavailable(.resource("无法构造 Apple Notes 目标描述符")), false) }
        switch status {
        case noErr: return (.authorized, false)
        case OSStatus(errAEEventNotPermitted): return (.denied, false)
        case OSStatus(errAEEventWouldRequireUserConsent): return (.notDetermined, false)
        case OSStatus(procNotFound): return (.notDetermined, true)
        default: return (.unavailable(.resource("系统返回状态码 \(status)")), false)
        }
    }
}
