import Darwin
import Foundation
import os

/// Long-lived `/usr/bin/osascript -l JavaScript` child process speaking newline-delimited JSON
/// over stdin/stdout pipes so repeated Apple Notes calls skip process fork/exec, dyld, JSC boot,
/// `ObjC.import('Foundation')`, and `Notes.sdef` parsing (~100x-200x faster IPC).
nonisolated final class JXAWarmWorkerProcess: Sendable {
    private nonisolated struct State: @unchecked Sendable {
        var isTerminated = false
        var wasIntentionalShutdown = false
        var stdinClosed = false
        var activeWriteCount = 0
        var processID: pid_t = 0
        var stdoutBuffer = Data()
        var stderrBuffer = Data()
        var stdoutEOF = false
        var stderrEOF = false
        var terminationStatus: Int32?
        var exitError: NoteBackendError?
        var pendingContinuation: CheckedContinuation<Data, Error>?
    }

    private let process: Process
    private let stdinHandle: FileHandle
    private let stdoutHandle: FileHandle
    private let stderrHandle: FileHandle
    private let stateLock = OSAllocatedUnfairLock(initialState: State())

    var isAlive: Bool {
        stateLock.withLock { !$0.isTerminated }
    }

    var wasIntentionalShutdown: Bool {
        stateLock.withLock { $0.wasIntentionalShutdown }
    }

    init(executableURL: URL, workerScript: String) throws {
        let proc = Process()
        proc.executableURL = executableURL
        proc.arguments = ["-l", "JavaScript", "-e", workerScript]

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        _ = Darwin.fcntl(stdinPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        self.process = proc
        self.stdinHandle = stdinPipe.fileHandleForWriting
        self.stdoutHandle = stdoutPipe.fileHandleForReading
        self.stderrHandle = stderrPipe.fileHandleForReading

        let lock = self.stateLock

        // Process exit and the two pipe callbacks can arrive in any order. Drain both
        // before failing a request so a final reply or an osascript diagnostic isn't lost.
        @Sendable func finishIfReady() {
            let failure: (CheckedContinuation<Data, Error>, NoteBackendError)? = lock.withLock { state in
                guard !state.isTerminated, state.stdoutEOF, state.stderrEOF,
                      let status = state.terminationStatus else { return nil }
                state.isTerminated = true
                let diagnostic = String(decoding: state.stderrBuffer, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let error = diagnostic.isEmpty
                    ? NoteBackendError.scriptExecutionFailed(.resource("JXA 常驻工作进程意外关闭（退出状态 \(status)）。"))
                    : JXAScriptRunner.mapScriptError(diagnostic)
                state.exitError = error
                guard let pending = state.pendingContinuation else { return nil }
                state.pendingContinuation = nil
                return (pending, error)
            }
            if let (pending, error) = failure {
                pending.resume(throwing: error)
            }
        }

        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                lock.withLock { $0.stdoutEOF = true }
                finishIfReady()
                return
            }

            let resolvedLine: (CheckedContinuation<Data, Error>, Data)? = lock.withLock { state in
                // A large note can span hundreds of reads. Only the new chunk
                // can contain the next terminator.
                guard let newlineIndex = chunk.firstIndex(of: 0x0A),
                      let cont = state.pendingContinuation else {
                    state.stdoutBuffer.append(chunk)
                    return nil
                }
                state.stdoutBuffer.append(chunk[..<newlineIndex])
                let lineData = state.stdoutBuffer
                state.stdoutBuffer = Data(chunk[chunk.index(after: newlineIndex)...])
                state.pendingContinuation = nil
                return (cont, lineData)
            }
            if let (cont, lineData) = resolvedLine {
                cont.resume(returning: lineData)
            }
        }

        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                lock.withLock { $0.stderrEOF = true }
                finishIfReady()
                return
            }
            lock.withLock { state in
                if state.stderrBuffer.count < 8192 {
                    state.stderrBuffer.append(chunk.prefix(8192 - state.stderrBuffer.count))
                }
            }
        }

        proc.terminationHandler = { terminatedProcess in
            lock.withLock { $0.terminationStatus = terminatedProcess.terminationStatus }
            finishIfReady()
        }

        try proc.run()
        let pid = proc.processIdentifier
        lock.withLock { state in
            state.processID = pid
        }
    }

    /// Sends one newline-terminated JSON request and awaits its corresponding newline-terminated JSON response.
    ///
    /// Cancelling the awaiting task immediately terminates the worker so a wedged Apple Event can never leak.
    func sendRequest(lineData: Data) async throws -> Data {
        let lock = self.stateLock
        let writeHandle = self.stdinHandle

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                enum DispatchOutcome {
                    case cancelled
                    case dead(NoteBackendError)
                    case unsolicitedReply
                    case queued
                }

                let outcome: DispatchOutcome = lock.withLock { state in
                    // Shutdown can win while the last access check is running.
                    // A recorded process failure still owns its diagnostic.
                    if Task.isCancelled || (state.wasIntentionalShutdown && state.exitError == nil) {
                        return .cancelled
                    }
                    guard !state.isTerminated, !state.stdinClosed else {
                        return .dead(state.exitError ?? .scriptExecutionFailed(.resource("JXA 常驻工作进程已关闭。")))
                    }
                    // Exactly one reply per request. A leftover line was never
                    // solicited by this caller and cannot confirm its mutation.
                    guard state.stdoutBuffer.isEmpty else { return .unsolicitedReply }
                    state.pendingContinuation = continuation
                    state.activeWriteCount += 1
                    return .queued
                }

                switch outcome {
                case .cancelled:
                    continuation.resume(throwing: CancellationError())
                    return
                case .dead(let error):
                    continuation.resume(throwing: error)
                    return
                case .unsolicitedReply:
                    self.terminate()
                    continuation.resume(throwing: NoteBackendError.scriptExecutionFailed(.resource("备忘录工作进程返回了多余的数据，请重试。")))
                    return
                case .queued:
                    break
                }

                @Sendable func performWrite() {
                    let capturedWriteError: (any Error)?
                    do {
                        try writeHandle.write(contentsOf: lineData)
                        capturedWriteError = nil
                    } catch {
                        capturedWriteError = error
                    }

                    let (shouldCloseStdin, pending, mappedError): (Bool, CheckedContinuation<Data, Error>?, (any Error)?) = lock.withLock { state in
                        state.activeWriteCount = max(0, state.activeWriteCount - 1)
                        let closeNow = (state.isTerminated || capturedWriteError != nil) && !state.stdinClosed && state.activeWriteCount == 0
                        if closeNow {
                            state.stdinClosed = true
                        }
                        guard let rawError = capturedWriteError else {
                            return (closeNow, nil, nil)
                        }
                        let cont = state.pendingContinuation
                        state.pendingContinuation = nil
                        if let exitError = state.exitError {
                            return (closeNow, cont, exitError)
                        }
                        let diagnostic = String(decoding: state.stderrBuffer, as: UTF8.self)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        let resolvedError: Error = diagnostic.isEmpty
                            ? rawError
                            : JXAScriptRunner.mapScriptError(diagnostic)
                        return (closeNow, cont, resolvedError)
                    }

                    if shouldCloseStdin {
                        try? writeHandle.close()
                    }
                    if let mappedError {
                        self.terminate()
                        pending?.resume(throwing: mappedError)
                    }
                }

                // Small requests (< 8KB) fit directly inside the 64KB kernel pipe buffer without blocking;
                // large HTML bodies stream on a detached thread so Swift's cooperative pool never stalls.
                if lineData.count < 8192 {
                    performWrite()
                } else {
                    Thread.detachNewThread {
                        performWrite()
                    }
                }
            }
        } onCancel: {
            let pending = lock.withLock { state -> CheckedContinuation<Data, Error>? in
                let cont = state.pendingContinuation
                state.pendingContinuation = nil
                return cont
            }
            self.terminate()
            pending?.resume(throwing: CancellationError())
        }
    }

    /// Gracefully closes stdin and terminates the worker process (escalating to `SIGKILL` if unresponsive).
    func terminate(intentional: Bool = false) {
        let (pidToKill, shouldCloseStdin, pending): (pid_t?, Bool, CheckedContinuation<Data, Error>?) = stateLock.withLock { state in
            if intentional {
                state.wasIntentionalShutdown = true
            }
            let closeNow = !state.stdinClosed && state.activeWriteCount == 0
            if closeNow {
                state.stdinClosed = true
            }
            if state.isTerminated {
                return (nil, closeNow, nil)
            }
            state.isTerminated = true
            let cont = state.pendingContinuation
            state.pendingContinuation = nil
            return (state.processID > 0 ? state.processID : nil, closeNow, cont)
        }

        stdoutHandle.readabilityHandler = nil
        stderrHandle.readabilityHandler = nil
        if shouldCloseStdin {
            try? stdinHandle.close()
        }
        pending?.resume(throwing: CancellationError())

        guard let pid = pidToKill else { return }
        _ = Darwin.kill(pid, SIGTERM)

        let proc = self.process
        Task.detached(priority: .utility) {
            try? await Task.sleep(for: .milliseconds(250))
            if proc.isRunning {
                _ = Darwin.kill(pid, SIGKILL)
            }
        }
    }
}
