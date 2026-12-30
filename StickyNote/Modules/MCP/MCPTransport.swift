import CoreFoundation
import CryptoKit
import Darwin
import Dispatch
import Foundation
import os

/// MCP clients launch a tiny stdio relay. Only the running GUI owns the workspace.
/// A local Mach port keeps the bridge off the network. Its discoverable name is
/// not a credential: authenticate both directions with the configured secret.
nonisolated final class MCPTransport {
    typealias Handler = @Sendable (Data) async -> Data?

    private static let maxLineSize = 2 * 1024 * 1024
    private static let maxReplySize = 8 * 1024 * 1024
    private static let maximumTimeout: TimeInterval = 45
    private let port: CFMessagePort
    private let receiver: Receiver

    private enum Failure: LocalizedError {
        case invalidToken, registration, unavailable, tooLarge, noReply, input

        var errorDescription: String? {
            switch self {
            case .invalidToken: localized("未配置有效的 STICKYNOTE_MCP_TOKEN，请重新复制 MCP 配置。")
            case .registration: localized("无法启用本机 MCP 通道，请检查是否已运行另一份 StickyNote。")
            case .unavailable: localized("请打开 StickyNote，启用 MCP 并检查连接配置是否已过期。")
            case .tooLarge: localized("MCP 请求超过 2 MiB。")
            case .noReply: localized("MCP 未能确认操作结果，请先检查便签内容，避免重复写入。")
            case .input: localized("无法读取标准输入。")
            }
        }
    }

    private struct Credentials: Sendable {
        let name: String
        let key: SymmetricKey

        init(_ token: String) throws {
            guard token.wholeMatch(of: /[0-9a-f]{64}/) != nil else { throw Failure.invalidToken }
            let digest = SHA256.hash(data: Data(token.utf8))
            name = "com.indie.mo.StickyNote.mcp." + digest.map { String(format: "%02x", $0) }.joined()
            key = SymmetricKey(data: SHA256.hash(data: Data(("StickyNote MCP v1 " + token).utf8)))
        }
    }

    init(token: String, handler: @escaping Handler) throws {
        let credentials = try Credentials(token)
        let receiver = Receiver(key: credentials.key, handler: handler)
        var context = CFMessagePortContext(
            version: 0, info: Unmanaged.passUnretained(receiver).toOpaque(),
            retain: { raw in
                if let raw { _ = Unmanaged<Receiver>.fromOpaque(raw).retain() }
                return raw
            },
            release: { raw in
                if let raw { Unmanaged<Receiver>.fromOpaque(raw).release() }
            },
            copyDescription: nil
        )
        var reused = DarwinBoolean(false)
        guard let local = CFMessagePortCreateLocal(nil, credentials.name as CFString, { _, _, raw, info in
            guard let raw, let info, CFDataGetLength(raw) <= MCPTransport.maxLineSize + 64 else { return nil }
            let receiver = Unmanaged<Receiver>.fromOpaque(info).takeUnretainedValue()
            guard let reply = receiver.respond(to: raw as Data) else { return nil }
            return Unmanaged.passRetained(reply as CFData)
        }, &context, &reused), !reused.boolValue else { throw Failure.registration }

        self.port = local
        self.receiver = receiver
        CFMessagePortSetDispatchQueue(local, DispatchQueue(label: "StickyNote.MCP", qos: .userInitiated))
    }

    func stop() {
        receiver.stop()
        CFMessagePortInvalidate(port)
    }

    deinit { stop() }

    /// Queue time counts towards the client's deadline. An authenticated client
    /// cannot extend the GUI's maximum wait or revive a request that expired.
    static func boundedDeadline(_ proposed: UInt64, now: DispatchTime = .now()) -> DispatchTime? {
        guard proposed > now.uptimeNanoseconds else { return nil }
        return DispatchTime(uptimeNanoseconds: min(proposed, (now + maximumTimeout).uptimeNanoseconds))
    }

    /// CFMessagePort's callback is synchronous. Wait only on its private dispatch queue,
    /// never in AppKit or on the cooperative executor running the async workspace code.
    private final class Receiver: Sendable {
        private struct State {
            var stopped = false
            var current: Task<Void, Never>?
        }
        private let state = OSAllocatedUnfairLock(initialState: State())
        private let key: SymmetricKey
        private let handler: Handler

        init(key: SymmetricKey, handler: @escaping Handler) {
            self.key = key
            self.handler = handler
        }

        func stop() {
            let current = state.withLock {
                $0.stopped = true
                return $0.current
            }
            current?.cancel()
        }

        func respond(to packet: Data) -> Data? {
            guard let box = try? ChaChaPoly.SealedBox(combined: packet),
                  let request = try? ChaChaPoly.open(box, using: key),
                  request.count > 8, request.count <= maxLineSize + 8 else { return nil }
            // Include queue time in the deadline, so an abandoned queued write
            // cannot start after the stdio process has already reported a timeout.
            let proposed = request.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
            guard let deadline = boundedDeadline(proposed) else { return nil }
            let done = DispatchSemaphore(value: 0)
            let result = OSAllocatedUnfairLock<Data?>(initialState: nil)
            let accepted = state.withLock { state in
                guard !state.stopped else { return false }
                state.current = Task.detached(priority: .userInitiated) { [handler] in
                    defer { done.signal() }
                    guard !Task.isCancelled, DispatchTime.now() < deadline else { return }
                    let reply = await handler(Data(request.dropFirst(8))) ?? Data()
                    if reply.count <= maxReplySize { result.withLock { $0 = reply } }
                }
                return true
            }
            guard accepted else { return nil }
            let completed = done.wait(timeout: deadline) == .success
            let task = state.withLock {
                defer { $0.current = nil }
                return $0.current
            }
            guard completed else { task?.cancel(); return nil }
            guard !state.withLock({ $0.stopped }), let reply = result.withLock({ $0 }) else { return nil }
            return try? ChaChaPoly.seal(reply, using: key, authenticating: Data(box.nonce)).combined
        }
    }

    /// One synchronous request per line, with no automatic resends even on transport failure.
    private static func exchange(_ line: Data, credentials: Credentials, timeout: TimeInterval) throws -> Data {
        guard let remote = CFMessagePortCreateRemote(nil, credentials.name as CFString) else {
            throw Failure.unavailable
        }
        var deadline = (DispatchTime.now() + timeout).uptimeNanoseconds
        var payload = withUnsafeBytes(of: &deadline) { Data($0) }
        payload.append(line)
        let box = try ChaChaPoly.seal(payload, using: credentials.key)
        var response: Unmanaged<CFData>?
        let status = CFMessagePortSendRequest(
            remote, 1, box.combined as CFData, min(2, timeout), timeout + 1,
            CFRunLoopMode.defaultMode.rawValue, &response
        )
        guard status == kCFMessagePortSuccess, let data = response?.takeRetainedValue(),
              CFDataGetLength(data) <= maxReplySize + 64,
              let sealed = try? ChaChaPoly.SealedBox(combined: data as Data),
              let reply = try? ChaChaPoly.open(sealed, using: credentials.key, authenticating: Data(box.nonce))
        else { throw Failure.noReply }
        return reply
    }

    /// This mode must run before SwiftUI or the Notes backend is initialized.
    static func runStdio() -> Int32 {
        do {
            let token = ProcessInfo.processInfo.environment["STICKYNOTE_MCP_TOKEN"] ?? ""
            try relay(token: token, input: .standardInput, output: .standardOutput)
            return EXIT_SUCCESS
        } catch {
            let message = "StickyNote MCP: \(error.localizedDescription)\n"
            try? FileHandle.standardError.write(contentsOf: Data(message.utf8))
            return EXIT_FAILURE
        }
    }

    /// A write may have completed before the reply was lost. Return one error
    /// with the original request ID and keep reading without replaying the write.
    private static func failureReply(_ failure: Failure, line: Data) throws -> Data {
        var id: Any = NSNull()
        if let request = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
            if request["method"] is String, request["id"] == nil { return Data() }
            if let value = request["id"] as? String {
                id = value
            } else if let number = request["id"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                      number is Int {
                id = number
            }
        }
        let error: [String: Any] = ["code": -32001, "message": failure.localizedDescription]
        return try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "error": error])
    }

    static func relay(token: String, input: FileHandle, output: FileHandle,
                      timeout: TimeInterval = maximumTimeout) throws {
        let credentials = try Credentials(token)
        let timeout = min(timeout, maximumTimeout)
        _ = fcntl(output.fileDescriptor, F_SETNOSIGPIPE, 1)
        var buffer = [UInt8](repeating: 0, count: 16384)
        var line = Data()
        var oversized = false
        while true {
            let count = read(input.fileDescriptor, &buffer, buffer.count)
            if count == 0 { return }
            if count < 0 {
                if errno == EINTR { continue }
                throw Failure.input
            }
            var chunk = buffer.prefix(count)
            while !chunk.isEmpty {
                let end = chunk.firstIndex(of: 10) ?? chunk.endIndex
                // Discard the entire oversized frame, including any embedded
                // suffix that might look like another command.
                if line.count + chunk.distance(from: chunk.startIndex, to: end) > maxLineSize {
                    oversized = true
                    line.removeAll(keepingCapacity: true)
                }
                if !oversized { line.append(contentsOf: chunk[..<end]) }
                guard end < chunk.endIndex else { break }
                chunk = chunk[(end + 1)...]
                if line.last == 13 { line.removeLast() }
                if oversized || !line.isEmpty {
                    try autoreleasepool {
                        var reply: Data
                        if oversized {
                            reply = try failureReply(.tooLarge, line: line)
                        } else {
                            do {
                                reply = try exchange(line, credentials: credentials, timeout: timeout)
                            } catch Failure.noReply {
                                reply = try failureReply(.noReply, line: line)
                            }
                        }
                        if !reply.isEmpty {
                            reply.append(10)
                            try output.write(contentsOf: reply)
                        }
                    }
                    oversized = false
                    line.removeAll(keepingCapacity: true)
                }
            }
        }
    }
}
