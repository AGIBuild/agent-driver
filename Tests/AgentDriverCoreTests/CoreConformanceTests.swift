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

        // Non-finite numbers (NaN / Inf) must throw DriverError(.config), never SIGABRT Foundation
        XCTAssertThrowsError(try RpcFraming.writeJson(fd: fds[0], dict: ["min_confidence": Double.nan])) { err in
            XCTAssertEqual((err as? DriverError)?.errorClass, .config)
        }
        XCTAssertThrowsError(try RpcFraming.writeJson(fd: fds[0], dict: ["min_confidence": Double.infinity])) { err in
            XCTAssertEqual((err as? DriverError)?.errorClass, .config)
        }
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
        // Atomic in-flight reservation blocks concurrent duplicate retries with .busy (-32008)
        if case .reserved = try cache.lookupOrReserve(key: "k-live", fingerprint: "fp-live") {
        } else {
            XCTFail("Expected .reserved")
        }
        XCTAssertThrowsError(try cache.lookupOrReserve(key: "k-live", fingerprint: "fp-live")) { err in
            XCTAssertEqual((err as? DriverError)?.errorClass, .busy)
        }
        XCTAssertThrowsError(try cache.lookupOrReserve(key: "k-live", fingerprint: "fp-other")) { err in
            XCTAssertEqual((err as? DriverError)?.errorClass, .config)
        }
        cache.release(key: "k-live")
        if case .reserved = try cache.lookupOrReserve(key: "k-live", fingerprint: "fp-live") {
        } else {
            XCTFail("Expected .reserved after release")
        }
        cache.put(key: "k-live", fingerprint: "fp-live", response: ["ok": true])
        if case .hit(let res) = try cache.lookupOrReserve(key: "k-live", fingerprint: "fp-live") {
            XCTAssertEqual(res["ok"] as? Bool, true)
        } else {
            XCTFail("Expected .hit after put")
        }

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

        // Idempotent replay must NOT call performSemanticAction a second time and must set replayed=true
        let (replay, _) = router.handle(reqId: "a2", method: "ui.act", params: actParams, peerPid: 1)
        let replayRes = replay["result"] as? [String: Any]
        XCTAssertEqual(replayRes?["action_ok"] as? Bool, true)
        XCTAssertEqual(replayRes?["replayed"] as? Bool, true)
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
        XCTAssertTrue((err?["message"] as? String)?.contains("refreshed to rev 3") == true)
    }

    func testCliSubcommandHelpAndStrictFlagValidation() throws {
        let driver = MockPlatformDriver()
        for args in [
            ["agent-driver", "input", "--help"],
            ["agent-driver", "wait", "--help"],
            ["agent-driver", "windows", "--help"],
            ["agent-driver", "act", "-h"],
            ["agent-driver", "help", "wait"]
        ] {
            XCTAssertEqual(CliClient(args: args, driver: driver).run(), ExitCode.ok.rawValue, "Expected exit 0 for \(args)")
        }

        XCTAssertFalse(CliArgs(raw: ["agent-driver", "input", "--app", "TextEdit", "--op", "type", "--text", "--help"]).hasHelpFlag)

        let badWait = CliArgs(raw: ["agent-driver", "wait", "--until", "file_change", "--watch", "/tmp/a.txt"])
        XCTAssertThrowsError(try badWait.validateFlags(subcmd: "wait", valueFlags: ["--until", "--watch-file"], includeTarget: true)) { err in
            XCTAssertEqual((err as? DriverError)?.errorClass, .config)
        }

        let goodArgs = CliArgs(raw: ["agent-driver", "input", "--app", "TextEdit", "--op", "click_xy", "--x", "-100", "--y", "-50"])
        XCTAssertNoThrow(try goodArgs.validateFlags(subcmd: "input", valueFlags: ["--op", "--x", "--y"], includeTarget: true))

        let json = JsonCodec.serialize(["path": "/Users/test/AgentDriver.app"])
        XCTAssertTrue(json.contains("/Users/test/AgentDriver.app"))
        XCTAssertFalse(json.contains("\\/"))
    }

    func testRouterWaitValidationAndFileOnlyMode() {
        let driver = MockPlatformDriver()
        let router = makeRouter(driver)

        let (badCond, _) = router.handle(reqId: "w1", method: "ui.wait", params: [
            "target": ["app": "MockApp"], "until": "invalid_probe"
        ], peerPid: 1)
        XCTAssertEqual((badCond["error"] as? [String: Any])?["code"] as? Int, ErrorClass.config.rpcCode)

        let (missingFile, _) = router.handle(reqId: "w2", method: "ui.wait", params: [
            "until": "file_change"
        ], peerPid: 1)
        XCTAssertEqual((missingFile["error"] as? [String: Any])?["code"] as? Int, ErrorClass.config.rpcCode)

        let (fileOnly, _) = router.handle(reqId: "w3", method: "ui.wait", params: [
            "until": "file_change", "watch_file": "/tmp/agent-driver-test.txt"
        ], peerPid: 1)
        XCTAssertEqual((fileOnly["result"] as? [String: Any])?["matched"] as? Bool, true)
    }

    func testRouterMenuUpdatesTargetWindowAndWindowCloseSheetAttachesTree() {
        let driver = MockPlatformDriver()
        driver.menuCreatesNewWindowId = 2002
        driver.closeOpensSheet = true
        let router = makeRouter(driver)

        let (menuResp, _) = router.handle(reqId: "m1", method: "ui.menu", params: [
            "target": ["app": "MockApp"], "path": ["File", "New"], "settle_ms": 50
        ], peerPid: 1)
        let menuTarget = (menuResp["result"] as? [String: Any])?["target"] as? [String: Any]
        XCTAssertEqual(menuTarget?["window_id"] as? Int, 2002)
        XCTAssertEqual(driver.lastSettleAnchorAtWaitStart, true, "ui.menu settle must anchor quiet debounce at waitStart")

        let (closeResp, _) = router.handle(reqId: "c1", method: "os.window_op", params: [
            "target": ["app": "MockApp"], "op": "close"
        ], peerPid: 1)
        let closeRes = closeResp["result"] as? [String: Any]
        XCTAssertEqual(closeRes?["close_status"] as? String, "sheet_opened")
        XCTAssertNotNil(closeRes?["tree"])
        XCTAssertNotNil(closeRes?["rev"])
    }

    func testCommandSpecSchemaAndLeadingFlagPositional() {
        let driver = MockPlatformDriver()
        XCTAssertEqual(CliClient(args: ["agent-driver", "schema"], driver: driver).run(), ExitCode.ok.rawValue)
        XCTAssertEqual(CliClient(args: ["agent-driver", "schema", "wait"], driver: driver).run(), ExitCode.ok.rawValue)
        XCTAssertNotNil(CommandSpec.byName["schema"])
        XCTAssertNotNil(CommandSpec.byName["act"]?.renderHelp().contains("scroll_to_visible"))
        let topHelp = CommandSpec.renderTopLevelHelp()
        XCTAssertLessThanOrEqual(topHelp.count, 5000, "Generated top-level --help must stay compact")
        for spec in CommandSpec.catalog {
            XCTAssertTrue(topHelp.contains("  \(spec.name)"), "Top-level --help must list command '\(spec.name)'")
        }
        XCTAssertTrue(topHelp.contains("web.probe"))
        XCTAssertTrue(topHelp.contains("draw_path"))
        XCTAssertTrue(topHelp.contains("human_idle"))
        XCTAssertTrue(topHelp.contains("pipe"))

        // Compact full schema deduplicates shared target/guard options and includes error_codes
        let fullSchema = CommandSpec.fullSchemaDict()
        let serialized = JsonCodec.serialize(fullSchema)
        XCTAssertLessThan(serialized.count, 7000, "Full schema must stay compact (<7KB), got \(serialized.count)")
        XCTAssertTrue(serialized.contains("workspace.summary"), "Full schema must advertise built-in adapters for 1-step discovery")
        XCTAssertTrue(serialized.contains("ide.probe"))
        let groups = fullSchema["shared_option_groups"] as? [String: Any]
        XCTAssertNotNil(groups?["target"])
        XCTAssertNotNil(groups?["guard"])
        let errorCodes = fullSchema["error_codes"] as? [String: String]
        XCTAssertEqual(errorCodes?["-32001"], "config")
        XCTAssertEqual(errorCodes?["-32010"], "stale_ref")

        let commands = fullSchema["commands"] as? [[String: Any]] ?? []
        let waitSummary = commands.first(where: { ($0["name"] as? String) == "wait" })
        XCTAssertEqual(waitSummary?["inherits"] as? [String], ["target", "guard"])
        let waitSummaryOpts = waitSummary?["options"] as? [String: Any] ?? [:]
        XCTAssertNil(waitSummaryOpts["--app"], "Full schema must not duplicate --app inside each command")
        XCTAssertNotNil(waitSummaryOpts["--until"] as? [String], "Enum options must expose allowed values")

        // Single-command schema stays self-contained with shared options expanded
        let expandedWait = CommandSpec.byName["wait"]!.toSchemaDict(expandShared: true)
        let expandedFlags = (expandedWait["options"] as? [[String: Any]] ?? []).compactMap { $0["flag"] as? String }
        XCTAssertTrue(expandedFlags.contains("--app"))
        XCTAssertTrue(expandedFlags.contains("--idempotency-key"))

        // Leading value flags must not confuse positional(0)
        let leadingFlag = CliArgs(raw: ["agent-driver", "--app", "TextEdit", "snapshot", "--diff"])
        XCTAssertEqual(leadingFlag.positional(0), "snapshot")
    }

    func testCliStrictEnumIntAndValueFileValidation() throws {
        let driver = MockPlatformDriver()
        // Invalid enum value fails client-side with -32001 (exit 1)
        XCTAssertEqual(CliClient(args: ["agent-driver", "input", "--app", "MockApp", "--op", "teleport"], driver: driver).run(), ExitCode.error.rawValue)
        XCTAssertEqual(CliClient(args: ["agent-driver", "wait", "--app", "MockApp", "--until", "moon_phase"], driver: driver).run(), ExitCode.error.rawValue)
        // Invalid integer & non-finite double fail client-side with -32001 (exit 1) without crashing
        XCTAssertEqual(CliClient(args: ["agent-driver", "act", "--app", "MockApp", "--rev", "not-an-int", "--ref", "@e1", "--op", "press"], driver: driver).run(), ExitCode.error.rawValue)
        XCTAssertEqual(CliClient(args: ["agent-driver", "windows", "--app", "MockApp", "--window-id", "abc"], driver: driver).run(), ExitCode.error.rawValue)
        XCTAssertEqual(CliClient(args: ["agent-driver", "vision", "ocr", "--app", "MockApp", "--min-confidence", "nan"], driver: driver).run(), ExitCode.error.rawValue)
        XCTAssertEqual(CliClient(args: ["agent-driver", "vision", "ocr", "--app", "MockApp", "--min-confidence", "inf"], driver: driver).run(), ExitCode.error.rawValue)
        // Cross-action vision / adapter flags fail fast instead of being silently ignored
        XCTAssertEqual(CliClient(args: ["agent-driver", "vision", "ocr", "--app", "MockApp", "--out", "/tmp/a.png"], driver: driver).run(), ExitCode.error.rawValue)
        XCTAssertEqual(CliClient(args: ["agent-driver", "vision", "capture", "--app", "MockApp", "--lang", "en-US"], driver: driver).run(), ExitCode.error.rawValue)
        XCTAssertEqual(CliClient(args: ["agent-driver", "adapter", "list", "--name", "workspace.summary"], driver: driver).run(), ExitCode.error.rawValue)
        // -h after --path must show help instead of being consumed as a menu segment
        XCTAssertTrue(CliArgs(raw: ["agent-driver", "menu", "--path", "File", "-h"]).hasHelpFlag)
        // Legacy wait --until alias accepted by CommandSpec validation
        let waitSpec = CommandSpec.byName["wait"]!
        let aliasArgs = CliArgs(raw: ["agent-driver", "wait", "--until", "file_changed", "--watch-file", "/tmp/a.txt"])
        XCTAssertNoThrow(try aliasArgs.validateFlags(
            subcmd: "wait",
            valueFlags: waitSpec.valueFlags,
            boolFlags: waitSpec.boolFlags,
            intFlags: waitSpec.intFlags,
            doubleFlags: waitSpec.doubleFlags,
            enumRules: waitSpec.enumRules,
            includeTarget: waitSpec.includeTarget,
            includeCommon: waitSpec.includeCommon
        ))
        // Unreadable --value-file throws config error rather than silently returning nil
        let missingFileArgs = CliArgs(raw: ["agent-driver", "input", "--app", "MockApp", "--op", "type", "--value-file", "/tmp/nonexistent-agent-driver-file-xyz.txt"])
        XCTAssertThrowsError(try missingFileArgs.resolveValueArg()) { err in
            XCTAssertEqual((err as? DriverError)?.errorClass, .config)
        }
        // hasHelpFlag ignores -h/--help when passed as the value of any declared value flag
        XCTAssertFalse(CliArgs(raw: ["agent-driver", "wait", "--watch-file", "--help"]).hasHelpFlag)
        XCTAssertFalse(CliArgs(raw: ["agent-driver", "input", "--app", "MockApp", "--op", "type", "--idempotency-key", "-h"]).hasHelpFlag)

        // Flag-aware parsing must never misread a string value as another flag
        let trickyArgs = CliArgs(raw: ["agent-driver", "input", "--text", "--pretty", "--value", "--app", "--app", "TextEdit", "--op", "type"])
        XCTAssertFalse(trickyArgs.hasFlag("--pretty"))
        XCTAssertFalse(trickyArgs.pretty)
        XCTAssertEqual(trickyArgs.value("--text"), "--pretty")
        XCTAssertEqual(trickyArgs.value("--app"), "TextEdit")
        XCTAssertEqual(trickyArgs.value("--op"), "type")

        let menuMulti = CliArgs(raw: ["agent-driver", "menu", "--path", "File", "New", "--app", "TextEdit"])
        XCTAssertEqual(menuMulti.positional(0), "menu")
        XCTAssertNil(menuMulti.positional(1))
        XCTAssertEqual(menuMulti.multiValues("--path"), ["File", "New"])

        // Exact decimal serialization (no 0.85999999999999999 IEEE-754 drift)
        let win = WindowInfo(
            windowId: 1, bundleId: "com.test", appName: "Test", pid: 1, title: "T", state: "behind_other_windows",
            minimized: false, hidden: false, maximized: false, occlusionRatio: 0.86, occludedBy: ["Code"],
            bounds: RectDTO(x: 0, y: 0, w: 100, h: 100), displayId: 1
        )
        let winJson = JsonCodec.serialize(win.toDict())
        XCTAssertTrue(winJson.contains("\"occlusion_ratio\":0.86"), "Got: \(winJson)")
        XCTAssertFalse(winJson.contains("0.8599"))
    }

    func testRouterActReadUntruncatedAndInputReturnDiff() {
        let driver = MockPlatformDriver()
        let snapshots = SnapshotEngine()
        let lanes = LaneScheduler()
        let router = RpcRouter(
            driver: driver,
            snapshots: snapshots,
            lanes: lanes,
            idempotency: IdempotencyCache(),
            logger: DaemonLogger(path: "/tmp/agent-driver-test.log"),
            lifecycle: nil
        )

        _ = router.handle(reqId: "s1", method: "ui.snapshot", params: ["target": ["app": "MockApp"]], peerPid: 1)
        // Mixed-case "READ" must normalize cleanly as non-mutating read
        let (readResp, _) = router.handle(reqId: "r1", method: "ui.act", params: [
            "target": ["app": "MockApp"], "rev": 1, "ref": "@e2", "op": "READ"
        ], peerPid: 1)
        let readRes = readResp["result"] as? [String: Any]
        XCTAssertEqual(readRes?["ok"] as? Bool, true)
        XCTAssertEqual(readRes?["op"] as? String, "read")
        XCTAssertGreaterThan((readRes?["value_length"] as? Int) ?? 0, 200)
        XCTAssertEqual(driver.performActionCalls, 0, "read op must not trigger mutating action")

        // input --return-diff attaches incremental diff in a single RPC and warns when changed_count == 0
        let (inResp, _) = router.handle(reqId: "i1", method: "ui.input", params: [
            "target": ["app": "MockApp"], "op": "type", "text": "hello", "return_diff": true, "settle_ms": 50
        ], peerPid: 1)
        let inRes = inResp["result"] as? [String: Any]
        XCTAssertEqual(inRes?["ok"] as? Bool, true)
        XCTAssertEqual(inRes?["diff_status"] as? String, "ok")
        XCTAssertEqual(inRes?["mode"] as? String, "diff")
        XCTAssertEqual(inRes?["rev"] as? Int, 2)
        XCTAssertEqual(inRes?["changed_count"] as? Int, 0)
        XCTAssertEqual(inRes?["no_change_detected"] as? Bool, true)
        XCTAssertNotNil(inRes?["warning"] as? String)
        XCTAssertNotNil(inRes?["hint"] as? String)
        XCTAssertEqual(driver.beginSettleCalls, 1, "Pre-armed settle session must start when settle_ms > 0")
        XCTAssertEqual(driver.waitSettleCalls, 1)
        XCTAssertEqual(driver.cancelSettleCalls, 1)

        // Empty text must NOT trigger a false no_change_detected warning
        let (emptyResp, _) = router.handle(reqId: "i2", method: "ui.input", params: [
            "target": ["app": "MockApp"], "op": "type", "text": "", "return_diff": true, "settle_ms": 0
        ], peerPid: 1)
        let emptyRes = emptyResp["result"] as? [String: Any]
        XCTAssertNil(emptyRes?["no_change_detected"])

        // Closing window via sheet_opened after baseline rev returns compact incremental diff
        driver.closeOpensSheet = true
        let (sheetClose, _) = router.handle(reqId: "c2", method: "os.window_op", params: [
            "target": ["app": "MockApp"], "op": "close"
        ], peerPid: 1)
        let sheetRes = sheetClose["result"] as? [String: Any]
        XCTAssertEqual(sheetRes?["close_status"] as? String, "sheet_opened")
        XCTAssertEqual(sheetRes?["mode"] as? String, "diff")

        // Closing window cleanly prunes SnapshotEngine and LaneScheduler entries
        driver.closeOpensSheet = false
        _ = router.handle(reqId: "c3", method: "os.window_op", params: [
            "target": ["app": "MockApp"], "op": "close"
        ], peerPid: 1)
        XCTAssertEqual(snapshots.trackedWindowCount, 0)
        XCTAssertEqual(lanes.trackedQueueCount, 0)
    }

    func testSnapshotEngineSecureRedactionQueryTruncationAndPruning() {
        let engine = SnapshotEngine()
        let t1 = CanonicalTarget(bundleId: "com.test.a", name: "AppA", appPath: "/A.app", pid: 101, windowId: 1, windowTitle: "Login")
        let t2 = CanonicalTarget(bundleId: "com.test.b", name: "AppB", appPath: "/B.app", pid: 202, windowId: 2, windowTitle: "Other")
        let root = SemanticNode(stableKey: "win", rawRole: "AXWindow", shortRole: "win", label: "Login", isContainer: true, children: [
            SemanticNode(stableKey: "tf:pw", rawRole: "AXTextField", shortRole: "tf", label: "Password", value: "s3cr3t-password", isSecure: true, isActionable: true),
            SemanticNode(stableKey: "btn:ok", rawRole: "AXButton", shortRole: "btn", label: "Sign In", isActionable: true),
            SemanticNode(stableKey: "txt:long", rawRole: "AXStaticText", shortRole: "txt", label: String(repeating: "x", count: 120), isActionable: false)
        ])

        let full = engine.render(
            capture: RawTreeCapture(target: t1, windowState: "normal", root: root, visitedNodes: 10, truncatedByBudget: false),
            wantDiff: false, baseRev: nil, scoped: false, query: nil, maxNodes: 250, maxChars: 8000, maxValChars: 120, includeBounds: false
        )
        XCTAssertTrue(full.tree.contains("[REDACTED]"))
        XCTAssertFalse(full.tree.contains("s3cr3t-password"))

        let filtered = engine.render(
            capture: RawTreeCapture(target: t1, windowState: "normal", root: root, visitedNodes: 10, truncatedByBudget: false),
            wantDiff: false, baseRev: nil, scoped: false, query: "sign in", maxNodes: 250, maxChars: 8000, maxValChars: 120, includeBounds: false
        )
        XCTAssertTrue(filtered.tree.contains("Sign In"))
        XCTAssertFalse(filtered.tree.contains("Password"))

        let tight = engine.render(
            capture: RawTreeCapture(target: t1, windowState: "normal", root: root, visitedNodes: 10, truncatedByBudget: false),
            wantDiff: false, baseRev: nil, scoped: false, query: nil, maxNodes: 250, maxChars: 170, maxValChars: 120, includeBounds: false
        )
        XCTAssertTrue(tight.truncated)
        XCTAssertTrue(tight.tree.contains("# truncated: true"))
        XCTAssertLessThanOrEqual(tight.tree.count, 170, "Truncated tree including footer must respect maxChars")

        // Duplicate AXIdentifier siblings must receive distinct stable @eN refs across revisions (no collision)
        let hA = NSObject(); let hB = NSObject()
        let dupEngine = SnapshotEngine()
        let dupRoot = SemanticNode(stableKey: "win", rawRole: "AXWindow", shortRole: "win", label: "Tabs", isContainer: true, children: [
            SemanticNode(stableKey: "id:closeTab", rawRole: "AXButton", shortRole: "btn", label: "Close", isActionable: true, platformHandle: hA),
            SemanticNode(stableKey: "id:closeTab", rawRole: "AXButton", shortRole: "btn", label: "Close", isActionable: true, platformHandle: hB)
        ])
        let d1 = dupEngine.render(
            capture: RawTreeCapture(target: t1, windowState: "normal", root: dupRoot, visitedNodes: 10, truncatedByBudget: false),
            wantDiff: false, baseRev: nil, scoped: false, query: nil, maxNodes: 250, maxChars: 8000, maxValChars: 120, includeBounds: false
        )
        let d2 = dupEngine.render(
            capture: RawTreeCapture(target: t1, windowState: "normal", root: dupRoot, visitedNodes: 10, truncatedByBudget: false),
            wantDiff: false, baseRev: nil, scoped: false, query: nil, maxNodes: 250, maxChars: 8000, maxValChars: 120, includeBounds: false
        )
        XCTAssertTrue(d1.tree.contains("@e1 btn \"Close\""))
        XCTAssertTrue(d1.tree.contains("@e2 btn \"Close\""))
        XCTAssertTrue(d2.tree.contains("@e1 btn \"Close\""), "Rev 2 must keep @e1 distinct from @e2")
        XCTAssertTrue(d2.tree.contains("@e2 btn \"Close\""))
        let resolvedA = try? dupEngine.resolveRef(pid: t1.pid, windowId: 1, expectedRev: 2, ref: "@e1")
        let resolvedB = try? dupEngine.resolveRef(pid: t1.pid, windowId: 1, expectedRev: 2, ref: "@e2")
        XCTAssertTrue(resolvedA?.handle === hA)
        XCTAssertTrue(resolvedB?.handle === hB)

        // --query must preserve existing refs rather than wiping non-matching refs
        _ = dupEngine.render(
            capture: RawTreeCapture(target: t1, windowState: "normal", root: dupRoot, visitedNodes: 10, truncatedByBudget: false),
            wantDiff: false, baseRev: nil, scoped: false, query: "nomatch", maxNodes: 250, maxChars: 8000, maxValChars: 120, includeBounds: false
        )
        XCTAssertNotNil(try? dupEngine.resolveRef(pid: t1.pid, windowId: 1, expectedRev: 3, ref: "@e1"))

        // Collapsible wrapper must still emit all siblings even when capture.truncatedByBudget == true
        let wrapRoot = SemanticNode(stableKey: "win", rawRole: "AXWindow", shortRole: "win", label: "Doc", isContainer: true, children: [
            SemanticNode(stableKey: "grp:0", rawRole: "AXGroup", shortRole: "grp", label: "", isActionable: false, children: [
                SemanticNode(stableKey: "btn:a", rawRole: "AXButton", shortRole: "btn", label: "Alpha", isActionable: true),
                SemanticNode(stableKey: "btn:b", rawRole: "AXButton", shortRole: "btn", label: "Beta", isActionable: true),
                SemanticNode(stableKey: "btn:c", rawRole: "AXButton", shortRole: "btn", label: "Gamma", isActionable: true)
            ])
        ])
        let wrapOut = SnapshotEngine().render(
            capture: RawTreeCapture(target: t1, windowState: "normal", root: wrapRoot, visitedNodes: 12000, truncatedByBudget: true),
            wantDiff: false, baseRev: nil, scoped: false, query: nil, maxNodes: 250, maxChars: 8000, maxValChars: 120, includeBounds: false
        )
        XCTAssertTrue(wrapOut.truncated)
        XCTAssertTrue(wrapOut.tree.contains("Alpha"))
        XCTAssertTrue(wrapOut.tree.contains("Beta"))
        XCTAssertTrue(wrapOut.tree.contains("Gamma"))

        _ = engine.render(
            capture: RawTreeCapture(target: t2, windowState: "normal", root: root, visitedNodes: 10, truncatedByBudget: false),
            wantDiff: false, baseRev: nil, scoped: false, query: nil, maxNodes: 250, maxChars: 8000, maxValChars: 120, includeBounds: false
        )
        XCTAssertEqual(engine.trackedWindowCount, 2)
        engine.pruneDeadProcesses { $0 == 101 }
        XCTAssertEqual(engine.trackedWindowCount, 1)
    }

    func testLaneSchedulerFocusBusyTimeout() throws {
        let lanes = LaneScheduler()
        let acquired = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)

        DispatchQueue.global().async {
            _ = try? lanes.withFocusClipboardLane(timeoutMs: 1000) {
                acquired.signal()
                _ = release.wait(timeout: .now() + .seconds(2))
            }
        }
        XCTAssertEqual(acquired.wait(timeout: .now() + .seconds(1)), .success)
        defer { release.signal() }

        XCTAssertThrowsError(try lanes.withFocusClipboardLane(timeoutMs: 60) { 1 }) { err in
            XCTAssertEqual((err as? DriverError)?.errorClass, .busy)
        }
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

        // Path traversal & invalid format must fail fast with -32001 BEFORE Screen Recording TCC check
        let (traversal, _) = router.handle(reqId: "v0a", method: "vision.capture", params: [
            "target": ["app": "MockApp"], "output_path": "/tmp/../etc/escape.png"
        ], peerPid: 1)
        XCTAssertEqual((traversal["error"] as? [String: Any])?["code"] as? Int, ErrorClass.config.rpcCode)

        let (badFmt, _) = router.handle(reqId: "v0b", method: "vision.capture", params: [
            "target": ["app": "MockApp"], "format": "bmp"
        ], peerPid: 1)
        XCTAssertEqual((badFmt["error"] as? [String: Any])?["code"] as? Int, ErrorClass.config.rpcCode)

        let (badConf, _) = router.handle(reqId: "v0c", method: "vision.ocr", params: [
            "target": ["app": "MockApp"], "min_confidence": 1.5
        ], peerPid: 1)
        XCTAssertEqual((badConf["error"] as? [String: Any])?["code"] as? Int, ErrorClass.config.rpcCode)

        // Screen Recording OFF -> fail-closed permission error
        let (denied, _) = router.handle(reqId: "v1", method: "vision.ocr", params: [
            "target": ["app": "MockApp"]
        ], peerPid: 1)
        XCTAssertEqual((denied["error"] as? [String: Any])?["code"] as? Int, ErrorClass.permission.rpcCode)

        // Screen Recording ON -> returns @o1 OCR blocks
        driver.perms = PermissionStatus(accessibility: true, postEvent: true, screenRecording: true)
        let (ocr, _) = router.handle(reqId: "v2", method: "vision.ocr", params: [
            "target": ["app": "MockApp"], "languages": ["en-US", "zh-Hans"]
        ], peerPid: 1)
        let ocrRes = ocr["result"] as? [String: Any]
        let blocks = ocrRes?["blocks"] as? [[String: Any]]
        XCTAssertEqual(blocks?.first?["ref"] as? String, "@o1")
        XCTAssertEqual(blocks?.first?["text"] as? String, "Submit")
    }

    func testRouterWaitHumanIdleAndInvalidIdleMs() {
        let driver = MockPlatformDriver()
        let router = makeRouter(driver)

        // Immediate match when humanIdleMs >= idle_ms (target optional)
        driver.mockHumanIdleMs = 4500
        let (okResp, _) = router.handle(reqId: "hi1", method: "ui.wait", params: [
            "until": "human_idle", "idle_ms": 3000, "timeout_ms": 500
        ], peerPid: 1)
        let okRes = okResp["result"] as? [String: Any]
        XCTAssertEqual(okRes?["matched"] as? Bool, true)
        XCTAssertEqual(okRes?["until"] as? String, "human_idle")
        XCTAssertEqual(okRes?["human_idle_ms"] as? Int, 4500)

        // Timeout when human remains active
        driver.mockHumanIdleMs = 200
        let (toResp, _) = router.handle(reqId: "hi2", method: "ui.wait", params: [
            "until": "human_idle", "idle_ms": 3000, "timeout_ms": 220
        ], peerPid: 1)
        XCTAssertEqual((toResp["error"] as? [String: Any])?["code"] as? Int, ErrorClass.timeout.rpcCode)

        // Invalid idle_ms < 100 fails closed with config
        let (badResp, _) = router.handle(reqId: "hi3", method: "ui.wait", params: [
            "until": "human_idle", "idle_ms": 50
        ], peerPid: 1)
        XCTAssertEqual((badResp["error"] as? [String: Any])?["code"] as? Int, ErrorClass.config.rpcCode)
    }

    func testSnapshotEngineLiveStatusDiffWithoutPerturbingRefs() {
        let engine = SnapshotEngine()
        let target = CanonicalTarget(bundleId: "com.google.Chrome", name: "Google Chrome", appPath: "", pid: 42, windowId: 7, windowTitle: "OpsFlow")
        let rev1Root = SemanticNode(stableKey: "win", rawRole: "AXWindow", shortRole: "win", label: "OpsFlow", isContainer: true, children: [
            SemanticNode(stableKey: "id:title", rawRole: "AXTextField", shortRole: "tf", label: "Title", value: "", isActionable: true),
            SemanticNode(stableKey: "id:submit", rawRole: "AXButton", shortRole: "btn", label: "Submit", isActionable: true),
            SemanticNode(stableKey: "id:cancel", rawRole: "AXButton", shortRole: "btn", label: "Cancel", isActionable: true),
            SemanticNode(stableKey: "id:status-text", rawRole: "AXStaticText", shortRole: "txt", label: "", value: "Idle", isActionable: false, isLiveStatus: true)
        ])
        let out1 = engine.render(
            capture: RawTreeCapture(target: target, windowState: "foreground_top", root: rev1Root, visitedNodes: 8, truncatedByBudget: false),
            wantDiff: false, baseRev: nil, scoped: false, query: nil, maxNodes: 250, maxChars: 8000, maxValChars: 120, includeBounds: false
        )
        XCTAssertEqual(out1.emittedNodes, 3)

        // Update live status text + add an alert banner while keeping DOM-id anchored sibling refs identical
        let rev2Root = SemanticNode(stableKey: "win", rawRole: "AXWindow", shortRole: "win", label: "OpsFlow", isContainer: true, children: [
            SemanticNode(stableKey: "id:alert", rawRole: "AXStaticText", shortRole: "txt", label: "", value: "Validation Error", isActionable: false, isLiveStatus: true),
            SemanticNode(stableKey: "id:title", rawRole: "AXTextField", shortRole: "tf", label: "Title", value: "", isActionable: true),
            SemanticNode(stableKey: "id:submit", rawRole: "AXButton", shortRole: "btn", label: "Submit", isActionable: true),
            SemanticNode(stableKey: "id:cancel", rawRole: "AXButton", shortRole: "btn", label: "Cancel", isActionable: true),
            SemanticNode(stableKey: "id:status-text", rawRole: "AXStaticText", shortRole: "txt", label: "", value: "Saved #1", isActionable: false, isLiveStatus: true)
        ])
        let out2 = engine.render(
            capture: RawTreeCapture(target: target, windowState: "foreground_top", root: rev2Root, visitedNodes: 9, truncatedByBudget: false),
            wantDiff: true, baseRev: 1, scoped: false, query: nil, maxNodes: 250, maxChars: 8000, maxValChars: 120, includeBounds: false
        )
        XCTAssertEqual(out2.mode, "diff")
        XCTAssertEqual(out2.emittedNodes, 3, "Live status nodes must not consume @eN refs")
        XCTAssertTrue(out2.tree.contains("+ txt val=\"Validation Error\""), "Got: \(out2.tree)")
        XCTAssertTrue(out2.tree.contains("~ txt val=\"Saved #1\""), "Got: \(out2.tree)")
        XCTAssertFalse(out2.tree.contains("@e4"), "DOM-id anchored refs @e1..@e3 must remain stable")

        // Verify --scope web supports incremental --diff cleanly across revisions
        let webEngine = SnapshotEngine()
        let w1 = webEngine.render(
            capture: RawTreeCapture(target: target, windowState: "foreground_top", root: rev1Root, visitedNodes: 8, truncatedByBudget: false),
            wantDiff: false, baseRev: nil, scoped: false, scope: "web", query: nil, maxNodes: 250, maxChars: 8000, maxValChars: 120, includeBounds: false
        )
        XCTAssertEqual(w1.mode, "full")
        XCTAssertEqual(webEngine.currentScope(pid: target.pid, windowId: 7), "web")
        let w2 = webEngine.render(
            capture: RawTreeCapture(target: target, windowState: "foreground_top", root: rev2Root, visitedNodes: 9, truncatedByBudget: false),
            wantDiff: true, baseRev: 1, scoped: false, scope: "web", query: nil, maxNodes: 250, maxChars: 8000, maxValChars: 120, includeBounds: false
        )
        XCTAssertEqual(w2.mode, "diff", "--scope web --diff must emit compact diff when activeScope == web")
        XCTAssertTrue(w2.tree.contains("+ txt val=\"Validation Error\""))

        // Verify schema advertises --scope web, ide.probe vs web.probe distinction, and stays under 7KB budget
        let schemaJson = JsonCodec.serialize(CommandSpec.fullSchemaDict())
        XCTAssertLessThan(schemaJson.count, 7000)
        XCTAssertTrue(schemaJson.contains("web.probe"))
        XCTAssertTrue(schemaJson.contains("ide.probe (IDE/Electron)"))
    }

    func testRouterWaitDefaultStallMsAndOcrBudgetForwarding() {
        let driver = MockPlatformDriver()
        driver.perms = PermissionStatus(accessibility: true, postEvent: true, screenRecording: true)
        let router = makeRouter(driver)

        // wait --until text must default stall_ms to 0 (disabled) so slow >5s responses never false-stall,
        // while forwarding keep_a11y cleanly.
        _ = router.handle(reqId: "wt1", method: "ui.wait", params: [
            "target": ["app": "MockApp"], "until": "text", "text": "READY", "timeout_ms": 12000, "keep_a11y": true
        ], peerPid: 1)
        XCTAssertEqual(driver.lastWaitStallMs, 0)
        XCTAssertEqual(driver.lastWaitKeepA11y, true)

        // Explicit stall_ms on text wait is preserved intact.
        _ = router.handle(reqId: "wt2", method: "ui.wait", params: [
            "target": ["app": "MockApp"], "until": "text", "text": "READY", "timeout_ms": 12000, "stall_ms": 4000
        ], peerPid: 1)
        XCTAssertEqual(driver.lastWaitStallMs, 4000)

        // wait --until idle defaults stall_ms to 0 (no false 5s stall during silent thinking),
        // forwards --idle-ms, and preserves explicit --stall-ms when requested.
        _ = router.handle(reqId: "wt3", method: "ui.wait", params: [
            "target": ["app": "MockApp"], "until": "idle", "idle_ms": 2500, "timeout_ms": 45000
        ], peerPid: 1)
        XCTAssertEqual(driver.lastWaitStallMs, 0)
        XCTAssertEqual(driver.lastWaitIdleMs, 2500)

        _ = router.handle(reqId: "wt4", method: "ui.wait", params: [
            "target": ["app": "MockApp"], "until": "idle", "stall_ms": 5000, "timeout_ms": 10000
        ], peerPid: 1)
        XCTAssertEqual(driver.lastWaitStallMs, 5000)

        // wait --return-diff attaches fresh rev + tree/diff directly in one turn
        let (waitDiffResp, _) = router.handle(reqId: "wt5", method: "ui.wait", params: [
            "target": ["app": "MockApp"], "until": "text", "text": "READY", "return_diff": true
        ], peerPid: 1)
        let waitDiffRes = waitDiffResp["result"] as? [String: Any]
        XCTAssertEqual(waitDiffRes?["matched"] as? Bool, true)
        XCTAssertEqual(waitDiffRes?["diff_status"] as? String, "ok")
        XCTAssertNotNil(waitDiffRes?["tree"] as? String)
        XCTAssertEqual(waitDiffRes?["rev"] as? Int, 1)

        // vision.ocr forwards budget/pagination params, omits blocks when include_blocks=false, and rejects --query on capture.
        let (ocrResp, _) = router.handle(reqId: "vo1", method: "vision.ocr", params: [
            "target": ["app": "MockApp"], "query": "Sub", "offset": 2, "max_blocks": 25, "max_chars": 4000, "include_blocks": false
        ], peerPid: 1)
        let ocrRes = ocrResp["result"] as? [String: Any]
        XCTAssertEqual(ocrRes?["total_count"] as? Int, 1)
        XCTAssertEqual(ocrRes?["truncated"] as? Bool, false)
        XCTAssertNil(ocrRes?["blocks"], "include_blocks=false must omit redundant JSON blocks array")
        XCTAssertEqual(driver.lastOcrIncludeBlocks, false)
        XCTAssertEqual(driver.lastOcrQuery, "Sub")
        XCTAssertEqual(driver.lastOcrOffset, 2)
        XCTAssertEqual(driver.lastOcrMaxBlocks, 25)
        XCTAssertEqual(driver.lastOcrMaxChars, 4000)

        XCTAssertEqual(
            CliClient(args: ["agent-driver", "vision", "capture", "--app", "MockApp", "--query", "foo"], driver: driver).run(),
            ExitCode.error.rawValue
        )
    }

    func testSnapshotPrunesRedundantChildTextAndRouterClampsMaxChars() {
        let engine = SnapshotEngine()
        let target = CanonicalTarget(bundleId: "com.openai.codex", name: "ChatGPT", appPath: "", pid: 10, windowId: 20, windowTitle: "ChatGPT")
        let root = SemanticNode(stableKey: "win", rawRole: "AXWindow", shortRole: "win", label: "ChatGPT", isContainer: true, children: [
            SemanticNode(stableKey: "h1", rawRole: "AXHeading", shortRole: "heading", label: "Projects", value: "2", children: [
                SemanticNode(stableKey: "h1_t", rawRole: "AXStaticText", shortRole: "txt", label: "", value: "Projects")
            ]),
            SemanticNode(stableKey: "b1", rawRole: "AXButton", shortRole: "btn", label: "New chat", isActionable: true, children: [
                SemanticNode(stableKey: "b1_t", rawRole: "AXStaticText", shortRole: "txt", label: "", value: "New chat"),
                SemanticNode(stableKey: "b1_badge", rawRole: "AXStaticText", shortRole: "txt", label: "", value: "3")
            ]),
            SemanticNode(stableKey: "b2", rawRole: "AXButton", shortRole: "btn", label: "Status", isActionable: true, children: [
                SemanticNode(stableKey: "b2_live", rawRole: "AXStaticText", shortRole: "txt", label: "", value: "Status", isLiveStatus: true)
            ])
        ])
        let out = engine.render(
            capture: RawTreeCapture(target: target, windowState: "foreground_top", root: root, visitedNodes: 8, truncatedByBudget: false),
            wantDiff: false, baseRev: nil, scoped: false, query: nil, maxNodes: 250, maxChars: 6800, maxValChars: 120, includeBounds: false
        )
        XCTAssertTrue(out.tree.contains("heading \"Projects\""))
        XCTAssertFalse(out.tree.contains("txt val=\"Projects\""), "Redundant child txt duplicating heading label must be pruned")
        XCTAssertTrue(out.tree.contains("@e1 btn \"New chat\""))
        XCTAssertFalse(out.tree.contains("txt val=\"New chat\""), "Redundant child txt duplicating button label must be pruned")
        XCTAssertTrue(out.tree.contains("txt val=\"3\""), "Distinct child txt badge must be preserved")
        XCTAssertTrue(out.tree.contains("txt val=\"Status\""), "Live status child txt must never be pruned")

        // Router must clamp caller-supplied oversized max_chars (e.g. 20000) to protect context budget <= 8200
        let driver = MockPlatformDriver()
        driver.treeNodes = (1...180).map { idx in
            SemanticNode(
                stableKey: "btn:\(idx)", rawRole: "AXButton", shortRole: "btn",
                label: "Long Sidebar Conversation Title Item Number \(idx) With Extra Words",
                isActionable: true
            )
        }
        let router = makeRouter(driver)
        let (resp, _) = router.handle(reqId: "clamp1", method: "ui.snapshot", params: [
            "target": ["app": "MockApp"], "max_chars": 20000, "max_nodes": 500
        ], peerPid: 1)
        let json = JsonCodec.serialize(resp["result"] as? [String: Any] ?? [:])
        XCTAssertLessThanOrEqual(json.count, 8200, "Clamped snapshot JSON exceeded 8200 chars: \(json.count)")
    }

    func testSnapshotRoleFilterPushDownAndRouterBatchFailFast() {
        let driver = MockPlatformDriver()
        let router = makeRouter(driver)

        // Normal snapshot keeps pagination enabled (bypassPagination == false)
        _ = router.handle(reqId: "s0", method: "ui.snapshot", params: ["target": ["app": "MockApp"]], peerPid: 1)
        XCTAssertEqual(driver.lastCaptureBypassPagination, false)

        // --role / --query pushes bypassPagination == true to driver and filters cleanly while preserving refs
        let (roleResp, _) = router.handle(reqId: "s1", method: "ui.snapshot", params: [
            "target": ["app": "MockApp"], "roles": ["btn"]
        ], peerPid: 1)
        XCTAssertEqual(driver.lastCaptureBypassPagination, true)
        let roleTree = (roleResp["result"] as? [String: Any])?["tree"] as? String ?? ""
        XCTAssertTrue(roleTree.contains("btn \"Save\""))
        XCTAssertFalse(roleTree.contains("txt \"Title\""))

        // Batch validation: act without --rev rejected; >20 steps rejected; unknown cmd rejected
        let (noRev, _) = router.handle(reqId: "b0", method: "ui.batch", params: [
            "target": ["app": "MockApp"], "steps": [["cmd": "act", "ref": "@e1", "op": "press"]]
        ], peerPid: 1)
        XCTAssertEqual((noRev["error"] as? [String: Any])?["code"] as? Int, ErrorClass.config.rpcCode)

        let tooMany = Array(repeating: ["cmd": "sleep", "ms": 10] as [String: Any], count: 21)
        let (overCap, _) = router.handle(reqId: "b1", method: "ui.batch", params: [
            "target": ["app": "MockApp"], "steps": tooMany
        ], peerPid: 1)
        XCTAssertEqual((overCap["error"] as? [String: Any])?["code"] as? Int, ErrorClass.config.rpcCode)

        // Batch happy path: act + input + sleep with single final diff + idempotency replay
        let batchParams: [String: Any] = [
            "target": ["app": "MockApp"],
            "rev": 2,
            "settle_ms": 20,
            "idempotency_key": "batch-idem-1",
            "steps": [
                ["cmd": "act", "ref": "@e2", "op": "set_value", "value": "Updated"],
                ["cmd": "input", "op": "key_press", "keys": "return"],
                ["cmd": "sleep", "ms": 15],
                ["cmd": "act", "ref": "@e1", "op": "press"]
            ]
        ]
        let (okBatch, _) = router.handle(reqId: "b2", method: "ui.batch", params: batchParams, peerPid: 1)
        let okRes = okBatch["result"] as? [String: Any]
        XCTAssertEqual(okRes?["ok"] as? Bool, true)
        XCTAssertEqual(okRes?["completed_steps"] as? Int, 4)
        XCTAssertEqual(okRes?["diff_status"] as? String, "ok")
        XCTAssertEqual(driver.performActionCalls, 2)
        XCTAssertEqual(driver.performInputCalls, 1)
        XCTAssertEqual(driver.beginSettleCalls, 1, "Batch must arm settle only once before final mutating step")

        // Idempotency replay does not re-execute batch steps
        let (replayBatch, _) = router.handle(reqId: "b3", method: "ui.batch", params: batchParams, peerPid: 1)
        XCTAssertEqual((replayBatch["result"] as? [String: Any])?["replayed"] as? Bool, true)
        XCTAssertEqual(driver.performActionCalls, 2)

        // Fail-fast on stale_ref reports failed_step & completed_steps accurately
        driver.roleChangedOnAction = true
        let (failBatch, _) = router.handle(reqId: "b4", method: "ui.batch", params: [
            "target": ["app": "MockApp"],
            "rev": 3,
            "steps": [
                ["cmd": "sleep", "ms": 10],
                ["cmd": "act", "ref": "@e1", "op": "press"],
                ["cmd": "input", "op": "type", "text": "must-not-run"]
            ]
        ], peerPid: 1)
        let failErr = failBatch["error"] as? [String: Any]
        let failData = failErr?["data"] as? [String: Any]
        XCTAssertEqual(failErr?["code"] as? Int, ErrorClass.staleRef.rpcCode)
        XCTAssertEqual(failData?["failed_step"] as? Int, 1)
        XCTAssertEqual(failData?["completed_steps"] as? Int, 1)
        XCTAssertEqual(driver.performInputCalls, 1, "Step 2 after failed step 1 must never execute")

        // Schema with batch + --role + --return-diff + --include-blocks stays strictly compact (< 6,700 chars)
        let schemaJson = JsonCodec.serialize(CommandSpec.fullSchemaDict())
        XCTAssertTrue(schemaJson.contains("\"name\":\"batch\""))
        XCTAssertTrue(schemaJson.contains("\"--role\""))
        XCTAssertTrue(schemaJson.contains("\"--return-diff\""))
        XCTAssertTrue(schemaJson.contains("\"--include-blocks\""))
        XCTAssertLessThan(schemaJson.count, 6700, "Compact schema grew too large: \(schemaJson.count)")
    }

    func testIncludeBoundsSnapshotDiffStaysCompactAndBatchMenuWindowShortCircuit() {
        // 1. Snapshot with includeBounds=true followed by diff with includeBounds=false must NOT regress to mode=full
        let engine = SnapshotEngine()
        let target = CanonicalTarget(bundleId: "com.openai.codex", name: "ChatGPT", appPath: "", pid: 10, windowId: 20, windowTitle: "ChatGPT")
        let nodes = (1...12).map { i in
            SemanticNode(
                stableKey: "id:btn-\(i)", rawRole: "AXButton", shortRole: "btn", label: "Item \(i)",
                bounds: RectDTO(x: 10, y: i * 32, w: 120, h: 28), isActionable: true
            )
        }
        let root = SemanticNode(stableKey: "win", rawRole: "AXWindow", shortRole: "win", label: "ChatGPT", isContainer: true, children: nodes)
        let cap = RawTreeCapture(target: target, windowState: "foreground_top", root: root, visitedNodes: 13, truncatedByBudget: false)

        let snapBounds = engine.render(
            capture: cap, wantDiff: false, baseRev: nil, scoped: false, query: nil,
            maxNodes: 250, maxChars: 6800, maxValChars: 120, includeBounds: true
        )
        XCTAssertEqual(snapBounds.mode, "full")
        XCTAssertTrue(snapBounds.tree.contains("[10,32,120,28]"))

        let diffNoBounds = engine.render(
            capture: cap, wantDiff: true, baseRev: snapBounds.rev, scoped: false, query: nil,
            maxNodes: 250, maxChars: 6800, maxValChars: 120, includeBounds: false
        )
        XCTAssertEqual(diffNoBounds.mode, "diff", "Switching includeBounds=true -> false must stay in incremental diff mode")
        XCTAssertEqual(diffNoBounds.changedCount, 0)

        // 2. Batch v2 executes menu -> input -> window close and short-circuits safely when window closes
        let driver = MockPlatformDriver()
        driver.closeWindowReturnsClosed = true
        let router = makeRouter(driver)
        let (batchResp, _) = router.handle(reqId: "bm1", method: "ui.batch", params: [
            "target": ["app": "MockApp"],
            "steps": [
                ["cmd": "menu", "path": ["File", "New"]],
                ["cmd": "input", "op": "type", "text": "Hello"],
                ["cmd": "window", "op": "close"],
                ["cmd": "input", "op": "type", "text": "must-not-run-after-close"]
            ]
        ], peerPid: 1)
        let res = batchResp["result"] as? [String: Any]
        XCTAssertEqual(res?["ok"] as? Bool, true)
        XCTAssertEqual(res?["diff_status"] as? String, "window_closed")
        XCTAssertEqual(res?["completed_steps"] as? Int, 3)
        XCTAssertEqual(res?["short_circuited"] as? Bool, true)
        XCTAssertEqual(driver.performInputCalls, 1, "Trailing input after window_closed must be short-circuited")
    }

    func testSnapshotFourRevRingDiffAndBatchStrictUniqueMatch() {
        // 1. 4-revision ring buffer allows --diff --base-rev 1 even after rev 2 was recorded
        let engine = SnapshotEngine()
        let target = CanonicalTarget(bundleId: "com.google.Chrome", name: "Chrome", appPath: "", pid: 10, windowId: 20, windowTitle: "SPA")
        func makeCap(_ status: String) -> RawTreeCapture {
            let root = SemanticNode(stableKey: "web", rawRole: "AXWebArea", shortRole: "web", label: "SPA", isContainer: true, children: [
                SemanticNode(stableKey: "id:n", rawRole: "AXTextField", shortRole: "tf", label: "Name", isActionable: true),
                SemanticNode(stableKey: "id:e", rawRole: "AXTextField", shortRole: "tf", label: "Email", isActionable: true),
                SemanticNode(stableKey: "id:s", rawRole: "AXButton", shortRole: "btn", label: "Submit", isActionable: true),
                SemanticNode(stableKey: "id:st", rawRole: "AXStaticText", shortRole: "txt", label: "", value: status, isLiveStatus: true)
            ])
            return RawTreeCapture(target: target, windowState: "foreground_top", root: root, visitedNodes: 5, truncatedByBudget: false)
        }
        let r1 = engine.render(capture: makeCap("idle"), wantDiff: false, baseRev: nil, scoped: false, scope: "web", query: nil, maxNodes: 250, maxChars: 6800, maxValChars: 120, includeBounds: false)
        XCTAssertEqual(r1.rev, 1)
        let r2 = engine.render(capture: makeCap("validation failed"), wantDiff: true, baseRev: 1, scoped: false, scope: "web", query: nil, maxNodes: 250, maxChars: 6800, maxValChars: 120, includeBounds: false)
        XCTAssertEqual(r2.rev, 2)
        XCTAssertEqual(r2.mode, "diff")
        // Requesting diff against base_rev=1 when currentRev==2 must stay mode=diff via ring history
        let r3 = engine.render(capture: makeCap("validation failed"), wantDiff: true, baseRev: 1, scoped: false, scope: "web", query: nil, maxNodes: 250, maxChars: 6800, maxValChars: 120, includeBounds: false)
        XCTAssertEqual(r3.rev, 3)
        XCTAssertEqual(r3.mode, "diff", "Ring buffer must diff against recent base_rev=1 instead of falling back to mode=full")
        XCTAssertTrue(r3.tree.contains("~ txt val=\"validation failed\""))

        // 2. ui.batch late-binding match: unique (count==1) succeeds without --rev; 0 fails target_not_found; >1 fails ambiguous
        let driver = MockPlatformDriver()
        let router = makeRouter(driver)
        let (okMatch, _) = router.handle(reqId: "m1", method: "ui.batch", params: [
            "target": ["app": "MockApp"],
            "steps": [
                ["cmd": "act", "match": ["role": "btn", "label": "Save"], "op": "press"]
            ]
        ], peerPid: 1)
        let okRes = okMatch["result"] as? [String: Any]
        XCTAssertEqual(okRes?["ok"] as? Bool, true)
        XCTAssertEqual(okRes?["completed_steps"] as? Int, 1)
        XCTAssertEqual(driver.performActionCalls, 1)

        // 0 matches -> fail-closed target_not_found (-32002)
        let (zeroMatch, _) = router.handle(reqId: "m2", method: "ui.batch", params: [
            "target": ["app": "MockApp"],
            "steps": [
                ["cmd": "act", "match": ["role": "btn", "label": "NonExistent"], "op": "press"]
            ]
        ], peerPid: 1)
        XCTAssertEqual((zeroMatch["error"] as? [String: Any])?["code"] as? Int, ErrorClass.targetNotFound.rpcCode)

        // >1 matches -> fail-closed ambiguous (-32003) with candidates, never guesses .first
        driver.treeNodes.append(SemanticNode(
            stableKey: "btn:save2", rawRole: "AXButton", shortRole: "btn", label: "Save",
            isActionable: true, platformHandle: NSObject()
        ))
        let (ambigMatch, _) = router.handle(reqId: "m3", method: "ui.batch", params: [
            "target": ["app": "MockApp"],
            "steps": [
                ["cmd": "act", "match": ["role": "btn", "label": "Save"], "op": "press"]
            ]
        ], peerPid: 1)
        let ambigErr = ambigMatch["error"] as? [String: Any]
        XCTAssertEqual(ambigErr?["code"] as? Int, ErrorClass.ambiguous.rpcCode)
        XCTAssertEqual(driver.performActionCalls, 1, "Ambiguous match must never execute action")

        // 3. Batch menu step creating a new window binds strictly to the newly created window ID (not pre-existing 1001)
        let menuDriver = MockPlatformDriver()
        menuDriver.menuCreatesNewWindowId = 2002
        let menuRouter = makeRouter(menuDriver)
        let (menuBatch, _) = menuRouter.handle(reqId: "m4", method: "ui.batch", params: [
            "target": ["app": "MockApp"],
            "steps": [
                ["cmd": "menu", "path": ["File", "New"]],
                ["cmd": "input", "op": "type", "text": "isolated"]
            ]
        ], peerPid: 1)
        let menuRes = menuBatch["result"] as? [String: Any]
        let step0 = (menuRes?["step_results"] as? [[String: Any]])?.first
        XCTAssertEqual(step0?["window_id"] as? Int, 2002, "Batch menu must rebind to newly created window 2002, not pre-existing 1001")
    }

    func testRepeatedMultiValueFlagsAndPasteSkipsRedundantOuterSettle() throws {
        // Repeated `--path` and `--path=` forms accumulate segments identically to `--path File New`
        let repeated = CliArgs(raw: ["agent-driver", "menu", "--app", "TextEdit", "--path", "File", "--path", "New", "--settle-ms", "400"])
        XCTAssertEqual(repeated.multiValues("--path"), ["File", "New"])

        let eqRepeated = CliArgs(raw: ["agent-driver", "menu", "--app", "TextEdit", "--path=File", "--path=New"])
        XCTAssertEqual(eqRepeated.multiValues("--path"), ["File", "New"])

        let grouped = CliArgs(raw: ["agent-driver", "menu", "--app", "TextEdit", "--path", "File", "New"])
        XCTAssertEqual(grouped.multiValues("--path"), ["File", "New"])

        // Default `ui.input op=paste --return-diff` skips redundant outer settleSession (already settled inside paste)
        let driver = MockPlatformDriver()
        let router = makeRouter(driver)
        _ = router.handle(reqId: "p1", method: "ui.input", params: [
            "target": ["app": "MockApp"], "op": "paste", "text": "hello", "return_diff": true
        ], peerPid: 1)
        XCTAssertEqual(driver.beginSettleCalls, 0, "Default paste must not arm redundant outer settleSession")

        // Explicit --settle-ms on paste is still honored
        _ = router.handle(reqId: "p2", method: "ui.input", params: [
            "target": ["app": "MockApp"], "op": "paste", "text": "hello", "return_diff": true, "settle_ms": 150
        ], peerPid: 1)
        XCTAssertEqual(driver.beginSettleCalls, 1, "Explicit settle_ms on paste must still arm settleSession")
    }
}
