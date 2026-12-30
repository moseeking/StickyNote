import Dispatch
import Foundation
import Testing
import os
@testable import StickyNote

@Suite("MCP local transport")
struct MCPTransportTests {
    private func token() -> String {
        String(repeating: UUID().uuidString.replacing("-", with: "").lowercased(), count: 2)
    }

    /// Simulate a stdio client on a worker queue. No AppDelegate, Notes or
    /// persistent user preferences participate in these round trips.
    private func request(_ text: String, token: String, timeout: TimeInterval = 45) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                do {
                    // A test frame can exceed the kernel pipe buffer.
                    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
                    defer { try? FileManager.default.removeItem(at: url) }
                    try Data(text.utf8).write(to: url)
                    let input = try FileHandle(forReadingFrom: url), output = Pipe()
                    defer { try? input.close() }
                    try MCPTransport.relay(
                        token: token, input: input, output: output.fileHandleForWriting, timeout: timeout
                    )
                    try output.fileHandleForWriting.close()
                    let data = output.fileHandleForReading.readDataToEndOfFile()
                    continuation.resume(returning: String(decoding: data, as: UTF8.self))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    @Test("The server rejects expired deadlines, preserves queue time and caps long waits")
    func boundedDeadline() {
        let now = DispatchTime.now()
        #expect(MCPTransport.boundedDeadline(now.uptimeNanoseconds, now: now) == nil)
        let short = now + .milliseconds(50)
        #expect(MCPTransport.boundedDeadline(short.uptimeNanoseconds, now: now) == short)
        #expect(MCPTransport.boundedDeadline(.max, now: now) == now + .seconds(45))
    }

    @Test("A timeout or oversized reply fails one request without replaying it or ending stdio",
          arguments: ["timeout", "reply", "notification"])
    func recoverableFailure(_ mode: String) async throws {
        let credential = token()
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let server = try MCPTransport(token: credential) { line in
            let first = calls.withLock { $0 += 1; return $0 == 1 }
            if first {
                if mode == "timeout" {
                    try? await Task.sleep(for: .seconds(4))
                    return nil
                }
                return Data(repeating: 65, count: 8 * 1024 * 1024 + 1)
            }
            return line
        }
        defer { server.stop() }
        let first = switch mode {
        case "timeout": #"{"jsonrpc":"2.0","method":"tools/call","id":7}"#
        case "reply": #"{"jsonrpc":"2.0","method":"tools/call","id":"op-1"}"#
        default: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#
        }
        let result = try await request(first + "\nnext\n", token: credential, timeout: 0.5)
        #expect(calls.withLock { $0 } == 2)
        let lines = result.split(separator: "\n")
        #expect(lines.last == "next")
        if mode == "notification" {
            #expect(lines.count == 1)
            return
        }
        try #require(lines.count == 2)
        let failure = try #require(JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any])
        #expect(failure["jsonrpc"] as? String == "2.0")
        #expect(failure["error"] != nil && failure["result"] == nil)
        if mode == "timeout" { #expect(failure["id"] as? Int == 7) }
        else { #expect(failure["id"] as? String == "op-1") }
    }

    @Test("An oversized stdin frame is drained through its newline without forwarding any suffix")
    func oversizedFrame() async throws {
        let credential = token()
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let server = try MCPTransport(token: credential) { line in
            calls.withLock { $0 += 1 }
            return line == Data("next".utf8) ? line : Data("unexpected".utf8)
        }
        defer { server.stop() }
        let text = String(repeating: "a", count: 2 * 1024 * 1024 + 32768) + "tail\nnext\n"
        let result = try await request(text, token: credential)
        #expect(calls.withLock { $0 } == 1)
        #expect(result.contains("\"error\"") && result.hasSuffix("\nnext\n"))
    }

    @Test("The relay preserves UTF-8 framing and suppresses notification replies")
    func framing() async throws {
        let credential = token()
        let server = try MCPTransport(token: credential) { request in
            await MainActor.run { request == Data("notify".utf8) ? nil : request }
        }
        defer { server.stop() }
        let result = try await request("第一张 📝\r\nnotify\n\n第二张\n", token: credential)
        #expect(result == "第一张 📝\n第二张\n")
    }

    @Test("Wrong credentials, duplicate listeners and revoked sessions fail closed")
    func revocation() async throws {
        let credential = token()
        let server = try MCPTransport(token: credential) { $0 }
        #expect(throws: (any Error).self) { try MCPTransport(token: credential) { $0 } }
        await #expect(throws: (any Error).self) { try await request("hello\n", token: token()) }
        await #expect(throws: (any Error).self) { try await request("hello\n", token: "invalid") }
        #expect(try await request("hello\n", token: credential) == "hello\n")
        server.stop()
        server.stop()
        await #expect(throws: (any Error).self) { try await request("hello\n", token: credential) }
    }
}
