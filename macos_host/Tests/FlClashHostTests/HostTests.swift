import Darwin
import Foundation
import XCTest
@testable import FlClashHostCore

final class HostTests: XCTestCase {
    func testConcordHandshakeRoundTripAndRejection() throws {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer {
            close(fds[0])
            close(fds[1])
        }

        let token = ConcordHandshake.generateSessionToken()
        XCTAssertEqual(token.count, 32)

        let exp = expectation(description: "responder")
        var responderError: Error?
        DispatchQueue.global().async {
            do {
                try ConcordHandshake.respond(fd: fds[1], token: token)
            } catch {
                responderError = error
            }
            exp.fulfill()
        }

        try ConcordHandshake.initiate(fd: fds[0], token: token)
        wait(for: [exp], timeout: 5)
        XCTAssertNil(responderError)

        // Verify mismatched token fails closed.
        var badFds: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &badFds), 0)
        defer {
            close(badFds[0])
            close(badFds[1])
        }
        let expBad = expectation(description: "bad responder")
        var badResponderError: Error?
        DispatchQueue.global().async {
            do {
                try ConcordHandshake.respond(fd: badFds[1], token: ConcordHandshake.generateSessionToken())
            } catch {
                badResponderError = error
            }
            expBad.fulfill()
        }
        XCTAssertThrowsError(try ConcordHandshake.initiate(fd: badFds[0], token: token))
        wait(for: [expBad], timeout: 5)
        XCTAssertNotNil(badResponderError)
    }

    func testJsonRpcSurgicalIdRewritePreservesEncodedOpenPrefix() throws {
        let original = #"{"jsonrpc":"2.0","id":1000042,"result":{"sub":7,"snapshot":{"order":["GLOBAL"],"groups":[]}}}"#
        let data = Data(original.utf8)

        let found = JsonRpcFrameCodec.findTopLevelIntIdRange(in: data)
        XCTAssertEqual(found?.1, 1_000_042)
        XCTAssertEqual(JsonRpcFrameCodec.inspectOpenedSub(in: data), 7)

        let rewritten = try XCTUnwrap(JsonRpcFrameCodec.rewriteTopLevelId(in: data, to: 1))
        let rewrittenStr = String(data: rewritten, encoding: .utf8)
        XCTAssertEqual(
            rewrittenStr,
            #"{"jsonrpc":"2.0","id":1,"result":{"sub":7,"snapshot":{"order":["GLOBAL"],"groups":[]}}}"#
        )
    }

    func testEventSubInspection() {
        let event = #"{"jsonrpc":"2.0","method":"$/event","params":{"sub":12,"data":[]}}"#
        XCTAssertEqual(JsonRpcFrameCodec.inspectEventSub(in: Data(event.utf8)), 12)
    }

    func testSessionSnapshotMergesSelectionsWithoutPollutingHost() throws {
        let baseApply: [String: Any] = [
            "source": [
                "compose": [
                    "selection": ["Proxy": "NodeA"],
                    "host": [
                        "externalController": "",
                    ],
                ],
            ],
        ]
        var snap = LastSessionSnapshot(
            applyParamsJSON: try JSONSerialization.data(withJSONObject: baseApply),
            mode: "global",
            tunEnabled: true,
            selections: ["Proxy": "NodeB", "Streaming": "JP-1"]
        )
        let merged = try XCTUnwrap(snap.mergedApplyParams())
        let source = try XCTUnwrap(merged["source"] as? [String: Any])
        let compose = try XCTUnwrap(source["compose"] as? [String: Any])
        let selection = try XCTUnwrap(compose["selection"] as? [String: String])
        let host = try XCTUnwrap(compose["host"] as? [String: Any])

        XCTAssertEqual(selection["Proxy"], "NodeB")
        XCTAssertEqual(selection["Streaming"], "JP-1")
        XCTAssertNil(host["mode"], "mode must be applied via config.patch, not HostSettings")
        XCTAssertNil(host["tun"], "tun must be applied via config.patch, not HostSettings")

        snap.mode = "direct"
        XCTAssertEqual(snap.mode, "direct")
    }

    /// Regression test for menu bar Start/Stop proxy toggling and clean full shutdown.
    func testRealFlClashCoreToggleStartStopAndCleanShutdown() throws {
        let corePath = "/Applications/FlClash.app/Contents/MacOS/FlClashCore"
        guard FileManager.default.isExecutableFile(atPath: corePath) else {
            throw XCTSkip("FlClashCore binary not present at \(corePath)")
        }

        let tmpDir = "/tmp/fcl-toggle-\(getpid())"
        try? FileManager.default.removeItem(atPath: tmpDir)
        try FileManager.default.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
        let homeDir = "\(tmpDir)/home"
        try FileManager.default.createDirectory(atPath: homeDir, withIntermediateDirectories: true)
        let profilePath = "\(homeDir)/config.yaml"
        try "mixed-port: 0\nmode: rule\nrules:\n  - MATCH,DIRECT\n".write(
            toFile: profilePath,
            atomically: true,
            encoding: .utf8
        )

        let storeDir = URL(fileURLWithPath: tmpDir).appendingPathComponent("store", isDirectory: true)
        let broker = CoreBroker(
            corePath: corePath,
            runtimeDir: tmpDir,
            store: SessionStore(baseDir: storeDir)
        )
        defer {
            broker.shutdown()
            try? FileManager.default.removeItem(atPath: tmpDir)
        }

        try broker.start(replayLastSession: false)
        let corePid = broker.currentState().corePid
        XCTAssertGreaterThan(corePid, 0)

        // Initialize and apply a minimal valid profile.
        _ = try broker.sendHostRpcSync(method: "core.init", params: ["home": homeDir], timeout: 10)
        _ = try broker.sendHostRpcSync(
            method: "config.apply",
            params: ["source": ["whole": ["path": profilePath]]],
            timeout: 15
        )
        broker.refreshRuntimeStateSync()
        XCTAssertEqual(broker.currentState().engineState, "configured")

        // 1. Start proxy via toggleEngineRunning()
        let startExp = expectation(description: "start proxy")
        var startOk = false
        broker.toggleEngineRunning { ok in
            startOk = ok
            startExp.fulfill()
        }
        wait(for: [startExp], timeout: 10)
        XCTAssertTrue(startOk)
        XCTAssertEqual(broker.currentState().engineState, "running")

        // 2. Stop proxy via toggleEngineRunning()
        let stopExp = expectation(description: "stop proxy")
        var stopOk = false
        broker.toggleEngineRunning { ok in
            stopOk = ok
            stopExp.fulfill()
        }
        wait(for: [stopExp], timeout: 10)
        XCTAssertTrue(stopOk)
        XCTAssertEqual(broker.currentState().engineState, "configured")

        // 3. Start proxy again via toggleEngineRunning()
        let restartExp = expectation(description: "start proxy again")
        var restartOk = false
        broker.toggleEngineRunning { ok in
            restartOk = ok
            restartExp.fulfill()
        }
        wait(for: [restartExp], timeout: 10)
        XCTAssertTrue(restartOk)
        XCTAssertEqual(broker.currentState().engineState, "running")

        // 4. Full shutdown must terminate FlClashCore cleanly and unlink host.sock quickly.
        let t0 = Date()
        broker.shutdown()
        let elapsed = Date().timeIntervalSince(t0)
        XCTAssertLessThan(elapsed, 2.5, "shutdown took too long: \(elapsed)s")
        XCTAssertFalse(FileManager.default.fileExists(atPath: broker.hostSocketPath))
        XCTAssertNotEqual(kill(corePid, 0), 0, "FlClashCore PID \(corePid) still alive after shutdown")
    }

    /// End-to-end integration test against the real installed `FlClashCore` binary:
    /// 1. `CoreBroker` spawns `FlClashCore`, authenticates over `concord-ipc/1`, runs `core.hello`.
    /// 2. Simulated `FlClashUI` attaches over `host.sock`, exchanges RPCs, then detaches.
    /// 3. Verifies `FlClashCore` stays alive with the same PID and serves a second UI re-attach cleanly.
    func testRealFlClashCoreBrokerAttachDetachReattach() throws {
        let corePath = "/Applications/FlClash.app/Contents/MacOS/FlClashCore"
        guard FileManager.default.isExecutableFile(atPath: corePath) else {
            throw XCTSkip("FlClashCore binary not present at \(corePath)")
        }

        let tmpDir = "/tmp/fcl-test-\(getpid())"
        try? FileManager.default.removeItem(atPath: tmpDir)
        let storeDir = URL(fileURLWithPath: tmpDir).appendingPathComponent("store", isDirectory: true)
        let broker = CoreBroker(
            corePath: corePath,
            runtimeDir: tmpDir,
            store: SessionStore(baseDir: storeDir)
        )
        defer {
            broker.shutdown()
            try? FileManager.default.removeItem(atPath: tmpDir)
        }

        try broker.start(replayLastSession: false)
        let initialPid = broker.currentState().corePid
        XCTAssertGreaterThan(initialPid, 0)
        XCTAssertTrue(broker.currentState().coreRunning)

        // Helper to simulate one Flutter UI attach -> RPC -> detach cycle.
        func runUISession(label: String) throws {
            let uiSock = "\(tmpDir)/ui-\(label).sock"
            let sessionId = ConcordHandshake.generateSessionToken()
            let serverFd = try UnixSocket.bindAndListen(path: uiSock, backlog: 2)
            defer {
                close(serverFd)
                unlink(uiSock)
            }

            let acceptExp = expectation(description: "accept-\(label)")
            var acceptedFd: Int32 = -1
            var handshakeErr: Error?
            DispatchQueue.global().async {
                do {
                    let fd = try UnixSocket.acceptClient(serverFd: serverFd, timeoutMs: 5_000)
                    try ConcordHandshake.respond(fd: fd, token: sessionId)
                    acceptedFd = fd
                } catch {
                    handshakeErr = error
                }
                acceptExp.fulfill()
            }

            // Send `attach` command over `host.sock` just like `HostBrokerClient`.
            let ctrlFd = try UnixSocket.connect(path: broker.hostSocketPath)
            defer { close(ctrlFd) }
            let attachReq = try JSONSerialization.data(withJSONObject: [
                "cmd": "attach",
                "address": uiSock,
                "sessionId": sessionId,
            ]) + Data([0x0A])
            try UnixSocket.writeAll(fd: ctrlFd, data: attachReq)
            let attachReply = try UnixSocket.readLine(fd: ctrlFd)
            XCTAssertTrue(attachReply.contains("\"ok\":true"), "attach failed: \(attachReply)")

            wait(for: [acceptExp], timeout: 5)
            XCTAssertNil(handshakeErr)
            XCTAssertGreaterThanOrEqual(acceptedFd, 0)
            defer { close(acceptedFd) }

            // 1. UI sends `core.hello` -> answered from broker cache with UI's own id=1.
            let helloReq = #"{"jsonrpc":"2.0","id":1,"method":"core.hello","params":{"protocol":{"min":1,"max":1},"client":{"name":"flclash","version":"test"}}}"#
            try IpcFraming.writeFrame(fd: acceptedFd, payload: Data(helloReq.utf8))
            let helloResp = try IpcFraming.readFrame(fd: acceptedFd)
            let helloStr = try XCTUnwrap(String(data: helloResp, encoding: .utf8))
            XCTAssertTrue(helloStr.hasPrefix(#"{"jsonrpc":"2.0","id":1,"result":"#), "unexpected hello: \(helloStr)")

            // 2. UI sends `engine.state` -> multiplexed to real `FlClashCore`, id rewritten back to 2.
            let stateReq = #"{"jsonrpc":"2.0","id":2,"method":"engine.state"}"#
            try IpcFraming.writeFrame(fd: acceptedFd, payload: Data(stateReq.utf8))
            let stateResp = try IpcFraming.readFrame(fd: acceptedFd)
            let stateStr = try XCTUnwrap(String(data: stateResp, encoding: .utf8))
            XCTAssertTrue(stateStr.hasPrefix(#"{"jsonrpc":"2.0","id":2,"result":{"sub":"#), "unexpected engine.state: \(stateStr)")

            // 3. UI detaches (simulates entering lightweight mode & exiting Flutter).
            let detachFd = try UnixSocket.connect(path: broker.hostSocketPath)
            defer { close(detachFd) }
            try UnixSocket.writeAll(fd: detachFd, data: Data("{\"cmd\":\"detach\"}\n".utf8))
            let detachReply = try UnixSocket.readLine(fd: detachFd)
            XCTAssertTrue(detachReply.contains("\"ok\":true"))
        }

        try runUISession(label: "first")

        // Core must still be alive with the exact same PID after UI exits!
        XCTAssertEqual(broker.currentState().corePid, initialPid)
        XCTAssertTrue(broker.currentState().coreRunning)

        // Host RPC still works seamlessly while in lightweight mode.
        let hostState = try broker.sendHostRpcSync(method: "core.capabilities", params: nil, timeout: 5)
        let hostStateStr = try XCTUnwrap(String(data: hostState, encoding: .utf8))
        XCTAssertTrue(hostStateStr.contains("\"result\""), "host RPC failed: \(hostStateStr)")

        // Re-attach a second UI session without restarting Core.
        try runUISession(label: "second")
        XCTAssertEqual(broker.currentState().corePid, initialPid)
    }
}
