import Foundation

/// Executes JavaScript for Automation (JXA) scripts against Apple Notes asynchronously via `/usr/bin/osascript`.
///
/// Dynamic inputs are streamed over `stdin` as UTF-8 JSON rather than interpolated into JavaScript source
/// or stuffed into environment variables, eliminating escaping bugs, injection risks, and `ARG_MAX` limits.
actor JXAScriptRunner {
    private let osascriptURL = URL(filePath: "/usr/bin/osascript")
    private let defaultTimeout: Duration
    private let workerIdleTimeout: Duration
    private var isExecutingRequest = false
    private var interactiveWaiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []
    private var backgroundWaiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []
    private var warmWorker: (process: JXAWarmWorkerProcess, script: String)?
    private var workerIdleTask: Task<Void, Never>?

    init(
        defaultTimeout: Duration = .seconds(12),
        workerIdleTimeout: Duration = .seconds(90)
    ) {
        self.defaultTimeout = defaultTimeout
        self.workerIdleTimeout = workerIdleTimeout
    }

    isolated deinit {
        workerIdleTask?.cancel()
        warmWorker?.process.terminate()
    }

    private struct WorkerTimeoutError: Error {}

    private var workerShutdownToken: Int = 0

    /// Gracefully shuts down the persistent warm JXA worker (e.g. when Notes.app quits or app terminates).
    /// Also cancels any queued waiters so they do not immediately respawn a fresh worker process
    /// (and passively relaunch Notes.app) right after an intentional shutdown.
    func shutdownWorker() {
        workerShutdownToken &+= 1
        workerIdleTask?.cancel()
        workerIdleTask = nil
        warmWorker?.process.terminate(intentional: true)
        warmWorker = nil

        let pending = interactiveWaiters + backgroundWaiters
        interactiveWaiters.removeAll()
        backgroundWaiters.removeAll()
        for waiter in pending {
            waiter.continuation.resume(throwing: CancellationError())
        }
    }

    /// Executes an operation on the persistent warm JXA worker and decodes its typed JSON response.
    func runWorkerJSON<Payload: Encodable & Sendable, Response: Decodable & Sendable>(
        workerScript: String = AppleNotesScripts.persistentNotesWorker,
        operation: String,
        payload: Payload,
        timeout: Duration? = nil,
        isBackground: Bool = false,
        allowCrashRetry: Bool = true,
        beforeSend: NoteAccessCheck? = nil
    ) async throws -> Response {
        let request = WorkerRequestEnvelope(op: operation, payload: payload)
        var lineData = try JSONEncoder().encode(request)
        lineData.append(0x0A)
        let envelope: WorkerResponseEnvelope<Response> = try await executeWorkerRequest(
            workerScript: workerScript,
            requestID: request.requestID,
            lineData: lineData,
            timeout: timeout ?? defaultTimeout,
            isBackground: isBackground,
            allowCrashRetry: allowCrashRetry,
            beforeSend: beforeSend
        )
        if envelope.ok {
            guard let data = envelope.data else {
                throw NoteBackendError.scriptExecutionFailed(.resource("备忘录工作进程返回空数据。"))
            }
            return data
        }
        throw Self.mapScriptError(envelope.error ?? "")
    }

    /// Executes a void-returning mutation on the persistent warm JXA worker.
    func runWorkerVoid<Payload: Encodable & Sendable>(
        workerScript: String = AppleNotesScripts.persistentNotesWorker,
        operation: String,
        payload: Payload,
        timeout: Duration? = nil,
        isBackground: Bool = false
    ) async throws {
        let confirmed: Bool = try await runWorkerJSON(
            workerScript: workerScript,
            operation: operation,
            payload: payload,
            timeout: timeout,
            isBackground: isBackground,
            allowCrashRetry: false
        )
        guard confirmed else { throw NoteBackendError.scriptExecutionFailed(.resource("备忘录未确认操作结果，请核对。")) }
    }

    private func decodeResponse<Response: Decodable>(_ outputData: Data) throws -> Response {
        do {
            return try JSONDecoder().decode(Response.self, from: outputData)
        } catch {
            // The payload can contain private content from this note or an entire workspace.
            throw NoteBackendError.scriptExecutionFailed(.resource("无法解析备忘录返回的数据，请重新读取。"))
        }
    }

    private func executeWorkerRequest<Response: Decodable & Sendable>(
        workerScript: String,
        requestID: String,
        lineData: Data,
        timeout: Duration,
        isBackground: Bool,
        allowCrashRetry: Bool,
        beforeSend: NoteAccessCheck?
    ) async throws -> WorkerResponseEnvelope<Response> {
        try await withExecutionSlot(isBackground: isBackground) { runner in
            runner.workerIdleTask?.cancel()
            runner.workerIdleTask = nil
            defer { runner.scheduleWorkerIdleShutdown() }

            let generation = runner.workerShutdownToken
            while true {
                try Task.checkCancellation()
                let worker: JXAWarmWorkerProcess
                let reused: Bool
                if let existing = runner.warmWorker, existing.process.isAlive, existing.script == workerScript {
                    worker = existing.process
                    reused = true
                } else {
                    // Don't replace a healthy process for a revoked request. Launch
                    // can take time, so sendWithTimeout also checks at dispatch.
                    if let beforeSend {
                        try await beforeSend()
                        try Task.checkCancellation()
                        guard runner.workerShutdownToken == generation else { throw CancellationError() }
                    }
                    runner.warmWorker?.process.terminate()
                    worker = try JXAWarmWorkerProcess(executableURL: runner.osascriptURL, workerScript: workerScript)
                    runner.warmWorker = (worker, workerScript)
                    reused = false
                }
                let line: Data
                do {
                    line = try await runner.sendWithTimeout(
                        worker: worker, lineData: lineData, timeout: timeout, beforeSend: beforeSend
                    )
                } catch {
                    // In-flight cancellation terminates sendRequest. Cancellation before it
                    // starts leaves the worker healthy, still owned and eligible for idle shutdown.
                    if error is WorkerTimeoutError { worker.terminate() }
                    let died = !worker.isAlive
                    if died, runner.warmWorker?.process === worker {
                        runner.warmWorker = nil
                    }
                    if error is WorkerTimeoutError {
                        throw NoteBackendError.scriptExecutionFailed(.resource("与「备忘录」通信超时，请确认备忘录应用未卡死。"))
                    }
                    // Only one retry: the next iteration starts a fresh worker.
                    guard reused, died, allowCrashRetry, !(error is CancellationError), !Task.isCancelled,
                          !worker.wasIntentionalShutdown, runner.workerShutdownToken == generation else {
                        throw error
                    }
                    continue
                }
                // Check framing while this request still owns the slot. A stale or unreadable
                // reply cannot confirm the operation and must never trigger a crash retry.
                do {
                    let envelope: WorkerResponseEnvelope<Response> = try runner.decodeResponse(line)
                    if envelope.requestID != nil || workerScript == AppleNotesScripts.persistentNotesWorker {
                        guard envelope.requestID == requestID else {
                            throw NoteBackendError.scriptExecutionFailed(.resource("备忘录返回的操作标识不匹配，请核对同步结果。"))
                        }
                    }
                    return envelope
                } catch {
                    worker.terminate()
                    if runner.warmWorker?.process === worker {
                        runner.warmWorker = nil
                    }
                    throw error
                }
            }
        }
    }

    private func sendWithTimeout(
        worker: JXAWarmWorkerProcess,
        lineData: Data,
        timeout: Duration,
        beforeSend: NoteAccessCheck?
    ) async throws -> Data {
        try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                try Task.checkCancellation()
                // Launching Notes and waiting for the worker can outlive the original grant.
                try await beforeSend?()
                return try await worker.sendRequest(lineData: lineData)
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw WorkerTimeoutError()
            }
            guard let result = try await group.next() else {
                throw NoteBackendError.scriptExecutionFailed(.resource("脚本任务意外终止。"))
            }
            group.cancelAll()
            return result
        }
    }

    private func scheduleWorkerIdleShutdown() {
        workerIdleTask?.cancel()
        guard warmWorker != nil else {
            workerIdleTask = nil
            return
        }
        let idleTimeout = self.workerIdleTimeout
        workerIdleTask = Task { [weak self] in
            do {
                try await Task.sleep(for: idleTimeout)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            await self.shutdownWorkerIfIdle()
        }
    }

    private func shutdownWorkerIfIdle() {
        guard !isExecutingRequest, queuedRequestCount == 0 else {
            return
        }
        shutdownWorker()
    }

    var queuedRequestCount: Int { interactiveWaiters.count + backgroundWaiters.count }

    /// Serialize requests to Notes, with interactive requests first.
    func withExecutionSlot<Value: Sendable>(
        isBackground: Bool,
        operation: @Sendable (isolated JXAScriptRunner) async throws -> Value
    ) async throws -> Value {
        let generation = workerShutdownToken
        try Task.checkCancellation()
        if isExecutingRequest {
            let waiterID = UUID()
            try await withTaskCancellationHandler {
                try await waitForExecutionSlot(id: waiterID, isBackground: isBackground)
            } onCancel: {
                Task { await self.cancelWaiter(id: waiterID) }
            }
        } else {
            isExecutingRequest = true
        }
        // A successful resume transfers ownership even if cancellation beat cancelWaiter.
        defer { releaseExecutionSlot() }
        try Task.checkCancellation()
        guard generation == workerShutdownToken else { throw CancellationError() }
        return try await operation(self)
    }

    private func waitForExecutionSlot(id: UUID, isBackground: Bool) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            if Task.isCancelled {
                continuation.resume(throwing: CancellationError())
                return
            }
            if !isExecutingRequest {
                isExecutingRequest = true
                continuation.resume()
                return
            }
            if isBackground {
                backgroundWaiters.append((id: id, continuation: continuation))
            } else {
                interactiveWaiters.append((id: id, continuation: continuation))
            }
        }
    }

    private func cancelWaiter(id: UUID) {
        if let index = interactiveWaiters.firstIndex(where: { $0.id == id }) {
            let waiter = interactiveWaiters.remove(at: index)
            waiter.continuation.resume(throwing: CancellationError())
            return
        }
        if let index = backgroundWaiters.firstIndex(where: { $0.id == id }) {
            let waiter = backgroundWaiters.remove(at: index)
            waiter.continuation.resume(throwing: CancellationError())
        }
    }

    private func releaseExecutionSlot() {
        if !interactiveWaiters.isEmpty {
            let next = interactiveWaiters.removeFirst()
            next.continuation.resume()
        } else if !backgroundWaiters.isEmpty {
            let next = backgroundWaiters.removeFirst()
            next.continuation.resume()
        } else {
            isExecutingRequest = false
        }
    }

    /// Maps raw `osascript` stderr messages and bracketed JXA error codes into typed `NoteBackendError` values.
    nonisolated static func mapScriptError(_ stderr: String) -> NoteBackendError {
        // Always parse explicit StickyNote error markers first so CoreData UUIDs containing `-1743` or `-600`
        // cannot be misclassified as permission or host-unavailable errors.
        let prefix = "STICKYNOTE_ERR_READBACK["
        if stderr.hasPrefix(prefix), stderr.hasSuffix("]"),
           let issue = NoteReadbackIssue(rawValue: String(stderr.dropFirst(prefix.count).dropLast())) {
            return .scriptExecutionFailed(.readback(issue))
        }
        if let rawConflict = extractBracketedValue(prefix: "STICKYNOTE_ERR_CONFLICT", from: stderr) {
            let parts = rawConflict.split(separator: "|", maxSplits: 1)
            let id = String(parts.first ?? "")
            let remoteMs = parts.count > 1 ? Double(parts[1]) ?? 0 : 0
            let remoteDate = remoteMs > 0 ? Date(timeIntervalSince1970: remoteMs / 1000.0) : Date()
            return .conflictDetected(NoteID(id), remoteModifiedAt: remoteDate)
        }
        if let id = extractBracketedValue(prefix: "STICKYNOTE_ERR_LOCKED", from: stderr) {
            return .noteLocked(NoteID(id))
        }
        if let id = extractBracketedValue(prefix: "STICKYNOTE_ERR_HAS_ATTACHMENTS", from: stderr) {
            return .noteProtected(NoteID(id))
        }
        if let id = extractBracketedValue(prefix: "STICKYNOTE_ERR_NOTE_NOT_FOUND", from: stderr) {
            return .noteNotFound(NoteID(id))
        }
        if let id = extractBracketedValue(prefix: "STICKYNOTE_ERR_FOLDER_NOT_FOUND", from: stderr) {
            return .folderNotFound(NoteFolderID(id))
        }
        if stderr.contains("(-1743)")
            || stderr.localizedStandardContains("not authorized to send Apple events")
            || stderr == "-1743"
        {
            return .permissionDenied
        }
        if stderr.contains("(-600)") || stderr.contains("(-10810)") {
            return .hostAppUnavailable(stderr)
        }
        // Match only our own script messages. Leave native errors and their codes intact.
        return .scriptExecutionFailed(stderr.isEmpty ? .resource("未知脚本错误") : .script(stderr))
    }

    private nonisolated static func extractBracketedValue(prefix: String, from stderr: String) -> String? {
        let marker = "\(prefix)["
        guard let markerRange = stderr.range(of: marker) else {
            return nil
        }
        let remainder = stderr[markerRange.upperBound...]
        guard let closingIndex = remainder.firstIndex(of: "]") else {
            return nil
        }
        return String(remainder[..<closingIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
