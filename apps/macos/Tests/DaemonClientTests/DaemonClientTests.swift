@testable import DaemonClient
import Darwin
import Foundation
import Testing

@Suite("DaemonClient Tests")
struct DaemonClientTests {
    @Test("Decode PingResult and LibraryIndex JSON")
    func decodeProtocolDTOs() throws {
        let pingJSON = Data(#"{"pong":true,"protocolVersion":1,"pid":4242}"#.utf8)
        let ping = try JSONDecoder().decode(PingResult.self, from: pingJSON)
        #expect(ping.pong == true)
        #expect(ping.protocolVersion == 1)
        #expect(ping.pid == 4242)

        let libJSON = Data(#"{"entries":[],"collections":[]}"#.utf8)
        let lib = try JSONDecoder().decode(LibraryIndex.self, from: libJSON)
        #expect(lib.entries.isEmpty)
        #expect(lib.collections.isEmpty)
    }

    @Test("Bundle identifier selects production vs dev work root")
    func workRootSelection() {
        let prod = DaemonClient.defaultWorkRootURL(bundleIdentifier: "app.comic.enhance").path
        let dev = DaemonClient.defaultWorkRootURL(bundleIdentifier: "app.comic.enhance.dev").path
        let nilId = DaemonClient.defaultWorkRootURL(bundleIdentifier: nil).path

        #expect(prod.hasSuffix("/app.comic.enhance/work"))
        #expect(dev.hasSuffix("/app.comic.enhance.dev/work"))
        #expect(nilId.hasSuffix("/app.comic.enhance.dev/work"))
    }

    @Test("DaemonClient auto-restarts on SIGKILL and cleans up on stop")
    func autoRestartAndZeroOrphan() async throws {
        guard let binPath = ProcessInfo.processInfo.environment["PURECOMIC_DAEMON_BIN"],
              !binPath.isEmpty else {
            return
        }

        let tempWork = FileManager.default.temporaryDirectory
            .appendingPathComponent("purecomic-swift-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempWork, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempWork) }

        let client = DaemonClient(
            binaryURL: URL(fileURLWithPath: binPath),
            workRoot: tempWork
        )
        try await client.start()

        let firstPing = try await client.ping()
        #expect(firstPing.pong == true)
        let oldPid = firstPing.pid

        // Kill daemon abruptly with SIGKILL
        let killResult = Darwin.kill(oldPid, SIGKILL)
        #expect(killResult == 0)

        // Wait up to 3s for automatic restart
        var newPid: Int32?
        for _ in 0..<30 {
            try await Task.sleep(for: .milliseconds(100))
            if let pid = await client.currentPid(), pid != oldPid {
                newPid = pid
                break
            }
        }
        let restartedPid = try #require(newPid)
        #expect(restartedPid != oldPid)

        let secondPing = try await client.ping()
        #expect(secondPing.pong == true)
        #expect(secondPing.pid == restartedPid)
        #expect(await client.getRestartCount() >= 1)

        // Stop client and verify process is gone (zero orphan)
        await client.stop()
        try await Task.sleep(for: .milliseconds(100))
        let aliveCheck = Darwin.kill(restartedPid, 0)
        #expect(aliveCheck != 0)
    }

    @Test("DaemonClient reads physical footprint and recycles when threshold exceeded")
    func footprintAndIdleRecycle() async throws {
        guard let binPath = ProcessInfo.processInfo.environment["PURECOMIC_DAEMON_BIN"],
              !binPath.isEmpty else {
            return
        }

        let tempWork = FileManager.default.temporaryDirectory
            .appendingPathComponent("purecomic-swift-recycle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempWork, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempWork) }

        let client = DaemonClient(
            binaryURL: URL(fileURLWithPath: binPath),
            workRoot: tempWork
        )
        try await client.start()

        let ping1 = try await client.ping()
        let footprint = await client.currentPhysicalFootprintBytes()
        #expect((footprint ?? 0) > 0)

        let skipped = await client.recycleIfIdleAndBloated(thresholdBytes: UInt64.max)
        #expect(skipped == false)
        #expect(await client.currentPid() == ping1.pid)

        let recycled = await client.recycleIfIdleAndBloated(thresholdBytes: 1)
        #expect(recycled == true)

        let ping2 = try await client.ping()
        #expect(ping2.pid != ping1.pid)

        await client.stop()
    }

    @Test("Protocol version mismatch rejects subsequent RPC calls")
    func protocolVersionMismatchRejectsCalls() async throws {
        let client = DaemonClient()
        try await client.verifyProtocolVersion(DaemonProtocol.supportedVersion)

        do {
            try await client.verifyProtocolVersion(DaemonProtocol.supportedVersion + 1)
            Issue.record("Expected protocolVersionMismatch error")
        } catch let error as DaemonClientError {
            #expect(error == .protocolVersionMismatch(expected: 1, actual: 2))
        }

        do {
            _ = try await client.listLibrary()
            Issue.record("Expected listLibrary to fail after protocol mismatch")
        } catch let error as DaemonClientError {
            #expect(error == .protocolVersionMismatch(expected: 1, actual: 2))
        }
    }

    @Test("DaemonClient stop completes under 400ms with zero orphan process")
    func cleanStopCompletesUnder400msWithZeroOrphan() async throws {
        guard let binPath = ProcessInfo.processInfo.environment["PURECOMIC_DAEMON_BIN"],
              !binPath.isEmpty else {
            return
        }

        let tempWork = FileManager.default.temporaryDirectory
            .appendingPathComponent("purecomic-swift-stop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempWork, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempWork) }

        let client = DaemonClient(
            binaryURL: URL(fileURLWithPath: binPath),
            workRoot: tempWork
        )
        try await client.start()
        let ping = try await client.ping()

        let clock = ContinuousClock()
        let elapsed = await clock.measure {
            await client.stop()
        }
        #expect(elapsed < .milliseconds(400), "stop took \(elapsed)")

        try await Task.sleep(for: .milliseconds(50))
        let aliveCheck = Darwin.kill(ping.pid, 0)
        #expect(aliveCheck != 0)
    }

    private func makeHangingScript(in dir: URL) throws -> URL {
        let script = dir.appendingPathComponent("hang-daemon.sh")
        let body = "#!/bin/sh\ncat >/dev/null\n"
        try Data(body.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script
    }

    @Test("RPC call times out when daemon hangs and cleans up pending entry")
    func rpcCallTimesOutWhenDaemonHangs() async throws {
        let tempWork = FileManager.default.temporaryDirectory
            .appendingPathComponent("purecomic-swift-timeout-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempWork, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempWork) }

        let bin = try makeHangingScript(in: tempWork)
        let client = DaemonClient(
            binaryURL: bin,
            workRoot: tempWork,
            defaultRequestTimeout: 0.25
        )
        try await client.start()

        do {
            _ = try await client.ping()
            Issue.record("Expected timedOut error")
        } catch let error as DaemonClientError {
            #expect(error == .timedOut(method: "system.ping", seconds: 0.25))
        }
        #expect(await client.pendingRequestCount() == 0)
        await client.stop()
    }

    @Test("RPC call propagates Swift Task cancellation and cleans up pending entry")
    func rpcCallPropagatesTaskCancellation() async throws {
        let tempWork = FileManager.default.temporaryDirectory
            .appendingPathComponent("purecomic-swift-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempWork, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempWork) }

        let bin = try makeHangingScript(in: tempWork)
        let client = DaemonClient(
            binaryURL: bin,
            workRoot: tempWork,
            defaultRequestTimeout: 30
        )
        try await client.start()

        let task = Task {
            try await client.ping()
        }
        try await Task.sleep(for: .milliseconds(60))
        task.cancel()

        do {
            _ = try await task.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        }
        #expect(await client.pendingRequestCount() == 0)
        await client.stop()
    }

    @Test("AppTerminationPolicy protects active whole-book, reader AI, and batch import work")
    func terminationPolicyProtectsActiveJobs() {
        #expect(AppTerminationPolicy.shouldTerminateAfterLastWindowClosed(wholeBookJobs: 0, readerEnhancing: false, libraryImporting: false) == true)
        #expect(AppTerminationPolicy.shouldConfirmQuit(wholeBookJobs: 0, readerEnhancing: false, libraryImporting: false) == false)
        #expect(AppTerminationPolicy.shutdownGraceTimeout(hasActiveWork: false) == 0.35)

        #expect(AppTerminationPolicy.shouldTerminateAfterLastWindowClosed(wholeBookJobs: 2) == false)
        #expect(AppTerminationPolicy.shouldTerminateAfterLastWindowClosed(wholeBookJobs: 0, readerEnhancing: true, libraryImporting: false) == false)
        #expect(AppTerminationPolicy.shouldTerminateAfterLastWindowClosed(wholeBookJobs: 0, readerEnhancing: false, libraryImporting: true) == false)
        #expect(AppTerminationPolicy.shouldConfirmQuit(wholeBookJobs: 0, readerEnhancing: true, libraryImporting: false) == true)
        #expect(AppTerminationPolicy.shouldConfirmQuit(wholeBookJobs: 0, readerEnhancing: false, libraryImporting: true) == true)
        #expect(AppTerminationPolicy.shutdownGraceTimeout(hasActiveWork: true) >= 7.0)
        #expect(AppTerminationPolicy.shutdownGraceTimeout(activeWholeBookJobs: 2) >= 7.0)
    }

    @Test("RawStdoutFrame decodes responses and daemon events in a single pass")
    func rawStdoutFrameSinglePassDecode() throws {
        let decoder = JSONDecoder()

        let respJSON = Data(#"{"id":7,"result":{"pong":true,"protocolVersion":1,"pid":123}}"#.utf8)
        if case .response(let id) = try decoder.decode(RawStdoutFrame.self, from: respJSON) {
            #expect(id == 7)
        } else {
            Issue.record("Expected .response frame")
        }

        let readyJSON = Data(#"{"event":"daemon.ready","payload":{"protocolVersion":1,"pid":999}}"#.utf8)
        if case .ready(let payload) = try decoder.decode(RawStdoutFrame.self, from: readyJSON) {
            #expect(payload.protocolVersion == 1)
            #expect(payload.pid == 999)
        } else {
            Issue.record("Expected .ready frame")
        }

        let progressJSON = Data(#"{"event":"job.progress","payload":{"jobId":"j1","stage":"enhancing","pagesDone":3,"pagesTotal":10}}"#.utf8)
        if case .progress(let payload) = try decoder.decode(RawStdoutFrame.self, from: progressJSON) {
            #expect(payload.jobId == "j1")
            #expect(payload.pagesDone == 3)
            #expect(payload.pagesTotal == 10)
        } else {
            Issue.record("Expected .progress frame")
        }

        let unknownJSON = Data(#"{"event":"future.event","payload":{"foo":"bar"}}"#.utf8)
        if case .unknownEvent(let name) = try decoder.decode(RawStdoutFrame.self, from: unknownJSON) {
            #expect(name == "future.event")
        } else {
            Issue.record("Expected .unknownEvent frame")
        }

        let emptyJSON = Data("{}".utf8)
        if case .empty = try decoder.decode(RawStdoutFrame.self, from: emptyJSON) {
            // ok
        } else {
            Issue.record("Expected .empty frame")
        }
    }
}
