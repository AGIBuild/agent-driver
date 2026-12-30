import AgentDriverCore
import XCTest

final class CoreConformanceTests: XCTestCase {

    // MARK: - 1. SnapshotEngine Unit Tests

    func testSnapshotEngineStableRefMonotonicIdsAndDiff() {
        let engine = SnapshotEngine()
        let target = CanonicalTarget(bundleId: "com.test.app", name: "TestApp", appPath: "/TestApp.app", pid: 100, windowId: 500, windowTitle: "Editor")
        let h1 = NSObject(); let h2 = NSObject(); let h3 = NSObject()
        let h4 = NSObject(); let h5 = NSObject(); let h6 = NSObject(); let h7 = NSObject()

        let unchanged: [SemanticNode] = [
            SemanticNode(stableKey: "btn:a", rawRole: "AXButton", shortRole: "btn", label: "Cut", isActionable: true, platformHandle: h3),
            SemanticNode(stableKey: "btn:b", rawRole: "AXButton", shortRole: "btn", label: "Copy", isActionable: true, platformHandle: h4),
            SemanticNode(stableKey: "btn:c", rawRole: "AXButton", shortRole: "btn", label: "Paste", isActionable: true, platformHandle: h5),
            SemanticNode(stableKey: "btn:d", rawRole: "AXButton", shortRole: "btn", label: "Undo", isActionable: true, platformHandle: h6)
        ]

        let r1 = SemanticNode(stableKey: "win:0", rawRole: "AXWindow", shortRole: "win", label: "Editor", isContainer: true, children: [
            SemanticNode(stableKey: "btn:save", rawRole: "AXButton", shortRole: "btn", label: "Save", isActionable: true, platformHandle: h1),
            SemanticNode(stableKey: "txt:body", rawRole: "AXTextArea", shortRole: "txt", label: "Body", value: "Hello", states: ["focused"], isActionable: true, platformHandle: h2)
        ] + unchanged)

        let snap1 = engine.render(
            capture: RawTreeCapture(target: target, windowState: "normal", root: r1, visitedNodes: 8, truncatedByBudget: false),
            wantDiff: false, baseRev: nil, scoped: false, query: nil, maxNodes: 250, maxChars: 8000, maxValChars: 120, includeBounds: false
        )
        XCTAssertEqual(snap1.rev, 1)
        XCTAssertEqual(snap1.mode, "full")
        XCTAssertTrue(snap1.tree.contains("@e1 btn \"Save\""))
        XCTAssertTrue(snap1.tree.contains("@e2 txt \"Body\" val=\"Hello\""))
        XCTAssertFalse(snap1.axBlindSuspected)

        // 1 removed (- @e1), 1 modified (~ @e2), 1 added (+ @e7), 4 unchanged -> 3/6 = 50% <= 60% diff threshold
        let r2 = SemanticNode(stableKey: "win:0", rawRole: "AXWindow", shortRole: "win", label: "Editor", isContainer: true, children: [
            SemanticNode(stableKey: "txt:body", rawRole: "AXTextArea", shortRole: "txt", label: "Body", value: "Hello World", states: ["focused"], isActionable: true, platformHandle: h2)
        ] + unchanged + [
            SemanticNode(stableKey: "btn:send", rawRole: "AXButton", shortRole: "btn", label: "Send", isActionable: true, platformHandle: h7)
        ])

        let diff = engine.render(
            capture: RawTreeCapture(target: target, windowState: "normal", root: r2, visitedNodes: 8, truncatedByBudget: false),
            wantDiff: true, baseRev: 1, scoped: false, query: nil, maxNodes: 250, maxChars: 8000, maxValChars: 120, includeBounds: false
        )
        XCTAssertEqual(diff.rev, 2)
        XCTAssertEqual(diff.mode, "diff")
        XCTAssertTrue(diff.tree.contains("- @e1"), "Removed button must appear as - @e1")
        XCTAssertTrue(diff.tree.contains("~ @e2"), "Modified stable field must keep @e2")
        XCTAssertTrue(diff.tree.contains("+ @e7"), "New button must get monotonic @e7 (never reuse @e1)")
    }

    // MARK: - 2. Framing, CliArgs & IdempotencyCache

    func testRpcFramingRoundTripAndBoundsCheck() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer { close(fds[0]); close(fds[1]) }

        let payload = Data("{\"jsonrpc\":\"2.0\",\"id\":\"1\",\"method\":\"system.ping\"}".utf8)
        try RpcFraming.writeFrame(fd: fds[0], payload: payload)
        let received = try RpcFraming.readFrame(fd: fds[1], timeoutMs: 1000)
        XCTAssertEqual(received, payload)

        let oversized = Data(repeating: 0x41, count: BuildInfo.maxFrameBytes + 1)
        XCTAssertThrowsError(try RpcFraming.writeFrame(fd: fds[0], payload: oversized))
    }

    func testCliArgsNegativeRectAndSubcommandParsing() throws {
        let parsed = CliArgs(raw: ["agent-driver", "window", "move", "--app", "TextEdit", "--rect=-1920,-200,800,600", "--pretty"])
        XCTAssertEqual(parsed.positional(0), "window")
        XCTAssertEqual(parsed.positional(1), "move")
        XCTAssertEqual(parsed.value("--app"), "TextEdit")
        XCTAssertEqual(parsed.value("--rect"), "-1920,-200,800,600")
        XCTAssertTrue(parsed.pretty)
        let rect = try parsed.rectDict("--rect")
        XCTAssertEqual(rect?["x"], -1920)
        XCTAssertEqual(rect?["y"], -200)
        XCTAssertEqual(rect?["w"], 800)
        XCTAssertEqual(rect?["h"], 600)
    }

    func testIdempotencyCacheReplayAndConflict() throws {
        let cache = IdempotencyCache()
        cache.put(key: "k1", fingerprint: "fp-a", response: ["ok": true])
        let hit = try cache.lookup(key: "k1", fingerprint: "fp-a")
        XCTAssertEqual(hit?["ok"] as? Bool, true)
        XCTAssertThrowsError(try cache.lookup(key: "k1", fingerprint: "fp-b")) { err in
            XCTAssertEqual((err as? DriverError)?.errorClass, .config)
        }
    }

    func testExitCodeMapping() {
        XCTAssertEqual(ErrorClass.timeout.exitCode, .timeout)
        XCTAssertEqual(ErrorClass.stalled.exitCode, .timeout)
        XCTAssertEqual(ErrorClass.circuitBreaker.exitCode, .circuitBreaker)
        XCTAssertEqual(ErrorClass.interactiveBlocker.exitCode, .interactiveBlocker)
        XCTAssertEqual(ErrorClass.humanOverride.exitCode, .humanOverride)
        XCTAssertEqual(ErrorClass.permission.exitCode, .error)
    }

    // MARK: - 3. Phase 2 Cross-Platform RpcRouter Conformance Suite (via MockPlatformDriver)

    private func makeRouter(_ driver: MockPlatformDriver) -> RpcRouter {
        RpcRouter(
            driver: driver,
            snapshots: SnapshotEngine(),
            lanes: LaneScheduler(),
            idempotency: IdempotencyCache(),
            logger: DaemonLogger(path: "/tmp/agent-driver-test.log"),
            lifecycle: nil
        )
    }

    func testRouterScreenLockFailsClosed() {
        let driver = MockPlatformDriver()
        driver.screenLocked = true
        let router = makeRouter(driver)

        let (resp, _) = router.handle(reqId: "1", method: "ui.snapshot", params: ["target": ["app": "MockApp"]], peerPid: 1)
        let err = resp["error"] as? [String: Any]
        let data = err?["data"] as? [String: Any]
        XCTAssertEqual(err?["code"] as? Int, ErrorClass.screenLocked.rpcCode)
        XCTAssertEqual(data?["error_class"] as? String, "screen_locked")
    }

    func testRouterSelfControlRefusedUnlessOverride() {
        let driver = MockPlatformDriver()
        let router = makeRouter(driver)

        let (blocked, _) = router.handle(reqId: "2", method: "ui.input", params: [
            "target": ["pid": 9999], "op": "type", "text": "hello"
        ], peerPid: 1)
        XCTAssertEqual((blocked["error"] as? [String: Any])?["code"] as? Int, ErrorClass.selfControlBlocked.rpcCode)

        let (allowed, _) = router.handle(reqId: "3", method: "ui.input", params: [
            "target": ["pid": 9999], "op": "type", "text": "hello",
            "allow_self_control": true
        ], peerPid: 1)
        XCTAssertNotNil(allowed["result"])
    }

    func testRouterSnapshotActWindowClosedAndIdempotencyReplay() {
        let driver = MockPlatformDriver()
        driver.closeWindowOnAction = true
        let router = makeRouter(driver)

        let (snapResp, _) = router.handle(reqId: "s", method: "ui.snapshot", params: ["target": ["app": "MockApp"]], peerPid: 1)
        let rev = (snapResp["result"] as? [String: Any])?["rev"] as? Int
        XCTAssertEqual(rev, 1)

        let actParams: [String: Any] = [
            "target": ["app": "MockApp"],
            "ref": "@e1",
            "rev": 1,
            "op": "press",
            "settle_ms": 0,
            "idempotency_key": "req-save-1"
        ]
        let (actResp, _) = router.handle(reqId: "a1", method: "ui.act", params: actParams, peerPid: 1)
        let actRes = actResp["result"] as? [String: Any]
        XCTAssertEqual(actRes?["action_ok"] as? Bool, true)
        XCTAssertEqual(actRes?["diff_status"] as? String, "window_closed")
        XCTAssertEqual(driver.performActionCalls, 1)

        // Idempotent replay must NOT call performSemanticAction a second time
        let (replay, _) = router.handle(reqId: "a2", method: "ui.act", params: actParams, peerPid: 1)
        XCTAssertEqual((replay["result"] as? [String: Any])?["action_ok"] as? Bool, true)
        XCTAssertEqual(driver.performActionCalls, 1)
    }

    func testRouterStaleRefOnRoleChange() {
        let driver = MockPlatformDriver()
        driver.roleChangedOnAction = true
        let router = makeRouter(driver)

        _ = router.handle(reqId: "s", method: "ui.snapshot", params: ["target": ["app": "MockApp"]], peerPid: 1)
        let (actResp, _) = router.handle(reqId: "a", method: "ui.act", params: [
            "target": ["app": "MockApp"], "ref": "@e1", "rev": 1, "op": "press"
        ], peerPid: 1)
        let err = actResp["error"] as? [String: Any]
        XCTAssertEqual(err?["code"] as? Int, ErrorClass.staleRef.rpcCode)
    }

    func testRouterStaleRefAutoDiffOnRevisionMismatch() {
        let driver = MockPlatformDriver()
        let router = makeRouter(driver)

        _ = router.handle(reqId: "s1", method: "ui.snapshot", params: ["target": ["app": "MockApp"]], peerPid: 1)
        _ = router.handle(reqId: "s2", method: "ui.snapshot", params: ["target": ["app": "MockApp"]], peerPid: 1)
        let (actResp, _) = router.handle(reqId: "a", method: "ui.act", params: [
            "target": ["app": "MockApp"], "ref": "@e1", "rev": 1, "op": "press"
        ], peerPid: 1)
        let err = actResp["error"] as? [String: Any]
        let data = err?["data"] as? [String: Any]
        XCTAssertEqual(err?["code"] as? Int, ErrorClass.staleRef.rpcCode)
        XCTAssertNotNil(data?["tree"], "stale_ref revision mismatch must attach auto-diff tree payload")
        XCTAssertEqual(data?["rev"] as? Int, 3)
    }

    func testRouterPhase2AdapterAllowlistAndExecution() {
        let driver = MockPlatformDriver()
        let router = makeRouter(driver)

        let (listResp, _) = router.handle(reqId: "l", method: "adapter.list", params: [:], peerPid: 1)
        let adapters = (listResp["result"] as? [String: Any])?["adapters"] as? [[String: Any]]
        XCTAssertEqual(adapters?.count, 2)

        let (execResp, _) = router.handle(reqId: "e1", method: "adapter.exec", params: [
            "name": "mock.readonly", "args": ["ping": "hello"]
        ], peerPid: 1)
        let execRes = execResp["result"] as? [String: Any]
        XCTAssertEqual(execRes?["echo"] as? String, "hello")

        let (unknownResp, _) = router.handle(reqId: "e2", method: "adapter.exec", params: [
            "name": "shell.exec"
        ], peerPid: 1)
        XCTAssertEqual((unknownResp["error"] as? [String: Any])?["code"] as? Int, ErrorClass.config.rpcCode)
    }

    func testRouterPhase3VisionOptInFailClosedAndSuccess() {
        let driver = MockPlatformDriver()
        let router = makeRouter(driver)

        // Screen Recording OFF -> fail-closed permission error
        let (denied, _) = router.handle(reqId: "v1", method: "vision.ocr", params: [
            "target": ["app": "MockApp"]
        ], peerPid: 1)
        XCTAssertEqual((denied["error"] as? [String: Any])?["code"] as? Int, ErrorClass.permission.rpcCode)

        // Screen Recording ON -> returns @o1 OCR blocks
        driver.perms = PermissionStatus(accessibility: true, postEvent: true, screenRecording: true)
        let (ocr, _) = router.handle(reqId: "v2", method: "vision.ocr", params: [
            "target": ["app": "MockApp"], "lang": ["en-US", "zh-Hans"]
        ], peerPid: 1)
        let ocrRes = ocr["result"] as? [String: Any]
        let blocks = ocrRes?["blocks"] as? [[String: Any]]
        XCTAssertEqual(blocks?.first?["ref"] as? String, "@o1")
        XCTAssertEqual(blocks?.first?["text"] as? String, "Submit")
    }
}
