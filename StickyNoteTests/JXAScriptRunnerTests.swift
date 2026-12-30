import Foundation
import Testing
@testable import StickyNote

@Suite("JXA Script Runner")
struct JXAScriptRunnerTests {
    private nonisolated struct EchoPayload: Encodable, Sendable {
        let message: String
    }

    private nonisolated struct EchoResponse: Decodable, Sendable {
        let echoed: String
    }

    @Test("Maps realistic osascript stderr messages into exact typed NoteBackendError values")
    func mapsKnownErrors() {
        #expect(
            JXAScriptRunner.mapScriptError("execution error: Not authorized to send Apple events to Notes. (-1743)")
                == .permissionDenied
        )
        #expect(
            JXAScriptRunner.mapScriptError("execution error: Error: Error: STICKYNOTE_ERR_LOCKED[x-coredata://abc] (-2700)")
                == .noteLocked(NoteID("x-coredata://abc"))
        )
        #expect(
            JXAScriptRunner.mapScriptError("execution error: Error: Error: STICKYNOTE_ERR_HAS_ATTACHMENTS[x-coredata://att] (-2700)")
                == .noteProtected(NoteID("x-coredata://att"))
        )
        #expect(
            JXAScriptRunner.mapScriptError("execution error: Error: Error: STICKYNOTE_ERR_NOTE_NOT_FOUND[x-coredata://missing] (-2700)")
                == .noteNotFound(NoteID("x-coredata://missing"))
        )
        #expect(
            JXAScriptRunner.mapScriptError("execution error: Error: Error: STICKYNOTE_ERR_FOLDER_NOT_FOUND[x-coredata://folder] (-2700)")
                == .folderNotFound(NoteFolderID("x-coredata://folder"))
        )
    }

    @Test("Passes complex Unicode, quotes, and HTML safely via stdin JSON payload")
    func passesComplexPayloadSafely() async throws {
        let runner = JXAScriptRunner()
        let sample = "<div>\"引号\" & '单引号' \n 中文便签 🚀 \\反斜杠</div>"
        let script = try Self.testWorker(handlers: "echo: payload => ({ echoed: payload.message })")
        let response: EchoResponse = try await runner.runWorkerJSON(
            workerScript: script,
            operation: "echo",
            payload: EchoPayload(message: sample)
        )
        await runner.shutdownWorker()
        #expect(response.echoed == sample)
    }

    /// Exercise the shipping line framing and request IDs without starting Notes.
    nonisolated static func testWorker(setup: String = "", handlers: String) throws -> String {
        let script = AppleNotesScripts.persistentNotesWorker
            .replacing("const notesApp = Application('com.apple.Notes');", with: "const notesApp = {};")
            .replacing("const _handlers = {", with: "\(setup)\nconst _handlers = { \(handlers),")
        try #require(!script.contains("Application(") && script.contains(handlers))
        return script
    }

    @Test("Production worker starts and extracts multiline summaries without Apple Events")
    func productionWorkerExtractsSnippets() async throws {
        // Exercise the actual preamble, handlers and pipe protocol. Replace only the Notes object.
        let notesStub = #"""
        const notesApp = { folders: { byId: id => ({
          id: () => id, name: () => '测试',
          notes: {
            length: 1, id: () => ['note-1'], name: () => ['标题'],
            creationDate: () => [new Date(1000)], modificationDate: () => [new Date(2000)],
            passwordProtected: () => [false],
            plaintext: () => ['标题\n\n第一行\r\n第二行 🚀']
          }
        }) } };
        """#
        let script = AppleNotesScripts.persistentNotesWorker.replacing(
            "const notesApp = Application('com.apple.Notes');",
            with: notesStub
        )
        try #require(!script.contains("Application("))
        let runner = JXAScriptRunner()
        for folder in ["first", "second"] {
            let summaries: [AppleNotesSummaryDTO] = try await runner.runWorkerJSON(
                workerScript: script,
                operation: "fetchNoteSummaries",
                payload: FolderRequestPayload(folderID: folder),
                allowCrashRetry: false
            )
            #expect(summaries.map(\.folderID) == [folder])
            #expect(summaries.map(\.snippet) == ["第一行 第二行 🚀"])
            #expect(summaries.first?.toDomain().listedTextDigest == NoteContent.digest("标题\n\n第一行\r\n第二行 🚀"))
        }
        await runner.shutdownWorker()
    }

    @Test("The listing digest includes exact whitespace, Unicode and text beyond the snippet")
    func listingDigest() async throws {
        let worker = try Self.testWorker(handlers: "check: rows => rows.map(listedTextDigest)")
        let runner = JXAScriptRunner()
        let tail = "标题\n" + String(repeating: "👩🏽‍💻", count: 40)
        let values: [String?] = [nil, "", "é", "e\u{301}", " \t\n\n", "\u{a0}", tail + "甲", tail + "乙"]
        let received: [Data?] = try await runner.runWorkerJSON(
            workerScript: worker, operation: "check", payload: values
        )
        await runner.shutdownWorker()
        #expect(received == values.map { $0.map(NoteContent.digest) })
    }

    @Test("A wrong request identifier retires the out-of-sync worker before the next request")
    func discardMismatchedWorker() async throws {
        let worker = try Self.testWorker(setup: "let calls = 0;", handlers: "count: () => ++calls, mutate: () => ++calls")
            .replacing("requestID: requestID, ok: true", with: "requestID: req.op === 'mutate' ? 'stale' : requestID, ok: true")
        let runner = JXAScriptRunner()
        func send(_ op: String) async throws -> Int {
            try await runner.runWorkerJSON(workerScript: worker, operation: op, payload: EmptyScriptPayload())
        }
        try #require(try await send("count") == 1)
        await #expect(throws: NoteBackendError.self) { _ = try await send("mutate") }
        let first = try await send("count")
        let second = try await send("count")
        #expect(first == 1)
        #expect(second == 2)
        await runner.shutdownWorker()
    }

    @Test("Worker exits preserve osascript diagnostics instead of reporting a generic EOF")
    func workerReportsStartupFailure() async throws {
        let runner = JXAScriptRunner()
        do {
            let _: Bool = try await runner.runWorkerJSON(
                workerScript: "throw new Error('STICKYNOTE_INIT_FAILURE');",
                operation: "fetchFolders",
                payload: EmptyScriptPayload(),
                allowCrashRetry: false
            )
            Issue.record("Expected the worker to exit")
        } catch NoteBackendError.scriptExecutionFailed(let diagnostic) {
            #expect(diagnostic.text.contains("STICKYNOTE_INIT_FAILURE"))
        }
        await runner.shutdownWorker()
    }

    @Test("Persistent warm JXA worker reuses one process across repeated Unicode/large requests and maps errors")
    func warmWorkerReusesProcessAndHandlesErrors() async throws {
        let runner = JXAScriptRunner(workerIdleTimeout: .seconds(15))
        let testWorkerScript = try Self.testWorker(setup: "let calls = 0;", handlers: """
            echo: payload => ({ echoed: payload.message + '#' + (++calls) }),
            fail: payload => {
              ++calls;
              throw new Error('STICKYNOTE_ERR_NOTE_NOT_FOUND[' + payload.message + ']');
            }
            """)

        // 1. Multiple calls must hit the exact same live process (`calls` increments 1, 2, 3...).
        let r1: EchoResponse = try await runner.runWorkerJSON(
            workerScript: testWorkerScript,
            operation: "echo",
            payload: EchoPayload(message: "中文便签🚀")
        )
        #expect(r1.echoed == "中文便签🚀#1")

        // 2. Large >100KB multi-byte payload split across pipe chunks stays intact.
        let largeMessage = String(repeating: "便签性能🚀", count: 8000)
        let r2: EchoResponse = try await runner.runWorkerJSON(
            workerScript: testWorkerScript,
            operation: "echo",
            payload: EchoPayload(message: largeMessage)
        )
        #expect(r2.echoed == largeMessage + "#2")

        // 3. Structured error mapping works without killing the warm worker.
        do {
            let _: EchoResponse = try await runner.runWorkerJSON(
                workerScript: testWorkerScript,
                operation: "fail",
                payload: EchoPayload(message: "missing-42"),
                allowCrashRetry: false
            )
            Issue.record("Expected NoteBackendError.noteNotFound")
        } catch let error as NoteBackendError {
            #expect(error == .noteNotFound(NoteID("missing-42")))
        }

        // 4. Subsequent call still hits the same live worker (`calls == 4`).
        let r4: EchoResponse = try await runner.runWorkerJSON(
            workerScript: testWorkerScript,
            operation: "echo",
            payload: EchoPayload(message: "warm")
        )
        #expect(r4.echoed == "warm#4")

        await runner.shutdownWorker()
    }

    nonisolated static func waitForQueue(_ runner: JXAScriptRunner, count: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while await runner.queuedRequestCount < count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let queued = await runner.queuedRequestCount
        try #require(queued == count)
    }

    @Test("Cancellation during handoff preserves the live worker and releases its slot", arguments: [false, true])
    func cancellationAtHandoff(replaceWorker: Bool) async throws {
        let runner = JXAScriptRunner()
        let script = try Self.testWorker(setup: "let calls = 0;", handlers: "count: () => ++calls")
        @Sendable func call(replacing: Bool = false) async throws -> Int {
            try await runner.runWorkerJSON(
                workerScript: replacing ? script + "\n// separate worker" : script,
                operation: "count", payload: EmptyScriptPayload()
            )
        }
        try #require(try await call() == 1)
        let queued = try await runner.withExecutionSlot(isBackground: false) { slot in
            let request = Task { try await call(replacing: replaceWorker) }
            try await Self.waitForQueue(slot, count: 1)
            // Cancel and release in a single actor turn, before cancelWaiter can run.
            request.cancel()
            return request
        }
        await #expect(throws: CancellationError.self) { _ = try await queued.value }
        #expect(try await call() == 2)
        await runner.shutdownWorker()
    }

    @Test("An access grant that expires during worker startup is rechecked before sending")
    @MainActor func revokeDuringStartup() async throws {
        let runner = JXAScriptRunner()
        let script = try Self.testWorker(setup: "let calls = 0;", handlers: "write: () => ++calls")
        var valid = true
        let check: NoteAccessCheck = {
            guard valid else { throw NoteAccessChanged() }
            valid = false
        }
        await #expect(throws: NoteAccessChanged.self) {
            let _: Int = try await runner.runWorkerJSON(
                workerScript: script, operation: "write", payload: EmptyScriptPayload(),
                allowCrashRetry: false, beforeSend: check
            )
        }
        let calls: Int = try await runner.runWorkerJSON(
            workerScript: script, operation: "write", payload: EmptyScriptPayload()
        )
        #expect(calls == 1)
        await runner.shutdownWorker()
    }

    @Test("A revoked request never reaches the script or replaces a healthy worker", arguments: [false, true])
    @MainActor func revokeAtHandoff(replacing: Bool) async throws {
        @MainActor final class Grant {
            var valid = true
            func validate() throws {
                if !valid { throw NoteAccessChanged() }
            }
        }
        let grant = Grant()
        let runner = JXAScriptRunner()
        let script = try Self.testWorker(setup: "let calls = 0;", handlers: "write: () => ++calls")
        @Sendable func write(replace: Bool = false) async throws -> Int {
            try await runner.runWorkerJSON(
                workerScript: replace ? script + "\n// separate worker" : script,
                operation: "write", payload: EmptyScriptPayload(), allowCrashRetry: false, beforeSend: grant.validate
            )
        }
        try #require(try await write() == 1)
        let queued = try await runner.withExecutionSlot(isBackground: false) { slot in
            let request = Task { try await write(replace: replacing) }
            try await Self.waitForQueue(slot, count: 1)
            await MainActor.run { grant.valid = false }
            return request
        }
        await #expect(throws: NoteAccessChanged.self) { _ = try await queued.value }
        grant.valid = true
        #expect(try await write() == 2)
        await runner.shutdownWorker()
    }

    @Test("Intentional shutdown before dispatch cancels a first or reused request", arguments: [false, true])
    func shutdownBeforeDispatch(reusing: Bool) async throws {
        let script = try Self.testWorker(handlers: "ping: () => true")
        let worker = try JXAWarmWorkerProcess(executableURL: URL(filePath: "/usr/bin/osascript"), workerScript: script)
        defer { worker.terminate() }
        var line = try JSONEncoder().encode(WorkerRequestEnvelope(op: "ping", payload: EmptyScriptPayload()))
        line.append(0x0A)
        if reusing {
            let reply = try await worker.sendRequest(lineData: line)
            try #require(try JSONDecoder().decode(WorkerResponseEnvelope<Bool>.self, from: reply).data == true)
        }

        // The runner can shut down while the final access check still holds the worker.
        worker.terminate(intentional: true)
        await #expect(throws: CancellationError.self) { try await worker.sendRequest(lineData: line) }
    }

    @Test("Queued requests do not respawn a fresh JXA worker after shutdownWorker()")
    func shutdownWorkerCancelsQueuedRequestsWithoutRespawning() async throws {
        let spawnLogURL = FileManager.default.temporaryDirectory
            .appending(path: "stickynote-jxa-spawns-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: spawnLogURL) }

        let escapedPath = spawnLogURL.path
            .replacing("\\", with: "\\\\")
            .replacing("'", with: "\\'")
        let blockingWorkerScript = try Self.testWorker(setup: """
        const _fm = $.NSFileManager.defaultManager;
        const _logPath = '\(escapedPath)';
        if (!_fm.fileExistsAtPath(_logPath)) {
          _fm.createFileAtPathContentsAttributes(_logPath, $.NSData.data, $());
        }
        const _fh = $.NSFileHandle.fileHandleForWritingAtPath(_logPath);
        _fh.seekToEndOfFile;
        _fh.writeData($('spawn\\n').dataUsingEncoding($.NSUTF8StringEncoding));
        _fh.closeFile;
        """, handlers: """
        hold: payload => { $.NSThread.sleepForTimeInterval(5.0); return { echoed: payload.message }; },
        echo: payload => ({ echoed: payload.message })
        """)

        let runner = JXAScriptRunner(defaultTimeout: .seconds(5), workerIdleTimeout: .seconds(30))

        // Start R1 so it spawns the first worker and holds the execution slot.
        let r1 = Task {
            try await runner.runWorkerJSON(
                workerScript: blockingWorkerScript,
                operation: "hold",
                payload: EchoPayload(message: "first"),
                allowCrashRetry: true
            ) as EchoResponse
        }

        // Wait until the first worker process has actually spawned.
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            if let content = try? String(contentsOf: spawnLogURL, encoding: .utf8),
               content.contains("spawn") {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(try String(contentsOf: spawnLogURL, encoding: .utf8).contains("spawn"))

        // Queue R2 (background) and R3 (interactive) behind R1.
        let r2 = Task {
            try await runner.runWorkerJSON(
                workerScript: blockingWorkerScript,
                operation: "echo",
                payload: EchoPayload(message: "queued-bg"),
                isBackground: true,
                allowCrashRetry: true
            ) as EchoResponse
        }
        let r3 = Task {
            try await runner.runWorkerJSON(
                workerScript: blockingWorkerScript,
                operation: "echo",
                payload: EchoPayload(message: "queued-fg"),
                isBackground: false,
                allowCrashRetry: true
            ) as EchoResponse
        }
        try await Self.waitForQueue(runner, count: 2)

        // Intentionally shut down the worker while R1 is in-flight and R2/R3 are queued.
        await runner.shutdownWorker()

        await #expect(throws: CancellationError.self) { _ = try await r1.value }
        await #expect(throws: CancellationError.self) { _ = try await r2.value }
        await #expect(throws: CancellationError.self) { _ = try await r3.value }

        // Only the initial worker process may have spawned — neither R1 crash-retry nor queued R2/R3 may respawn.
        let spawns = try String(contentsOf: spawnLogURL, encoding: .utf8)
            .split(separator: "\n")
        #expect(spawns.count == 1)

        // A brand-new request arriving AFTER shutdown completes still spawns cleanly on demand.
        let fresh: EchoResponse = try await runner.runWorkerJSON(
            workerScript: blockingWorkerScript,
            operation: "echo",
            payload: EchoPayload(message: "after-shutdown")
        )
        #expect(fresh.echoed == "after-shutdown")
        await runner.shutdownWorker()
    }
}
