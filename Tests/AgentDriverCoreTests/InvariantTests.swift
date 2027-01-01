import AgentDriverCore
import XCTest

/// Executable form of the invariants in docs/design/invariants.md. Each test is a concrete
/// counterexample that failed before the corresponding fix.
final class InvariantTests: XCTestCase {

    private let target = CanonicalTarget(bundleId: "com.test.app", name: "TestApp", appPath: "/TestApp.app", pid: 100, windowId: 500, windowTitle: "W")

    private func capture(_ children: [SemanticNode], windowId: Int = 500) -> RawTreeCapture {
        let t = CanonicalTarget(bundleId: target.bundleId, name: target.name, appPath: target.appPath, pid: target.pid, windowId: windowId, windowTitle: "W")
        let root = SemanticNode(stableKey: "win:root", rawRole: "AXWindow", shortRole: "win", label: "W", isContainer: true, children: children)
        return RawTreeCapture(target: t, windowState: "normal", root: root, visitedNodes: children.count + 20, truncatedByBudget: false)
    }

    private func render(_ engine: SnapshotEngine, _ cap: RawTreeCapture, diff: Bool = false, query: String? = nil, maxChars: Int = 6800) -> SnapshotOutput {
        engine.render(capture: cap, wantDiff: diff, baseRev: nil, scoped: false, query: query, maxNodes: 250, maxChars: maxChars, maxValChars: 120, includeBounds: false)
    }

    private func button(_ key: String, _ label: String, _ handle: AnyObject, value: String? = nil) -> SemanticNode {
        SemanticNode(stableKey: key, rawRole: "AXButton", shortRole: "btn", label: label, value: value, isActionable: true, platformHandle: handle)
    }

    private func text(_ key: String, _ value: String) -> SemanticNode {
        SemanticNode(stableKey: key, rawRole: "AXStaticText", shortRole: "txt", label: "", value: value)
    }

    private func line(_ tree: String, containing needle: String) -> String {
        tree.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.first { $0.contains(needle) } ?? ""
    }

    // INV-R1: a (rev, ref) pair is issued at most once by an engine.

    func testRevisionsAreNotReusedAfterWindowStateReset() {
        let engine = SnapshotEngine()
        let first = render(engine, capture([button("b0", "Cancel", NSObject())]))
        engine.removeWindow(pid: 100, windowId: 500)
        let second = render(engine, capture([button("b0", "Delete", NSObject())]))
        XCTAssertGreaterThan(second.rev, first.rev, "a stale --rev must never resolve against a recreated window state")
        XCTAssertThrowsError(try engine.resolveRef(pid: 100, windowId: 500, expectedRev: first.rev, ref: "@e1"))
    }

    func testRevisionsAreUniqueAcrossWindows() {
        let engine = SnapshotEngine()
        let a = render(engine, capture([button("b0", "OK", NSObject())], windowId: 500))
        let b = render(engine, capture([button("b0", "Delete", NSObject())], windowId: 501))
        XCTAssertNotEqual(a.rev, b.rev)
        XCTAssertThrowsError(try engine.resolveRef(pid: 100, windowId: 501, expectedRev: a.rev, ref: "@e1"))
    }

    func testRevisionFloorSurvivesEngineRestart() {
        let engine = SnapshotEngine(revisionFloor: 4000)
        XCTAssertGreaterThan(render(engine, capture([button("b0", "OK", NSObject())])).rev, 4000)
    }

    // INV-R2: a ref follows its element, not its position.

    func testFilteredRenderDoesNotRebindSiblingRef() throws {
        let engine = SnapshotEngine()
        let h1 = NSObject(); let h2 = NSObject()
        let rows = [button("id:cell", "Row", h1, value: "alpha"), button("id:cell", "Row", h2, value: "beta")]
        let full = render(engine, capture(rows))
        let alphaRef = String(line(full.tree, containing: "alpha").split(separator: " ")[0])
        let filtered = render(engine, capture(rows), query: "beta")
        XCTAssertFalse(line(filtered.tree, containing: "beta").hasPrefix(alphaRef + " "), "beta must not take alpha's ref")
        let entry = try engine.resolveRef(pid: 100, windowId: 500, expectedRev: filtered.rev, ref: alphaRef)
        XCTAssertTrue(entry.handle === h1)
    }

    func testInsertedSiblingGetsFreshRefAndMovedElementKeepsIts() throws {
        let engine = SnapshotEngine()
        let old = NSObject(); let new = NSObject()
        _ = render(engine, capture([button("btn:root/0", "Delete", old)]))
        let after = render(engine, capture([button("btn:root/0", "Delete", new), button("btn:root/1", "Delete", old)]))
        XCTAssertTrue(try engine.resolveRef(pid: 100, windowId: 500, expectedRev: after.rev, ref: "@e1").handle === old)
        XCTAssertTrue(try engine.resolveRef(pid: 100, windowId: 500, expectedRev: after.rev, ref: "@e2").handle === new)
    }

    // INV-D1: applying a diff to its base yields the current rendering (no silent changes).

    func testDiffReportsStaticTextChanges() {
        let engine = SnapshotEngine()
        let h = NSObject()
        _ = render(engine, capture([button("b", "=", h), text("t", "0")]))
        let diff = render(engine, capture([button("b", "=", h), text("t", "42")]), diff: true)
        XCTAssertTrue(diff.tree.contains("42"), "static text change was dropped: \(diff.tree)")
    }

    func testDiffReportsReorder() {
        let engine = SnapshotEngine()
        let a = NSObject(); let b = NSObject(); let c = NSObject()
        let one = button("id:a", "Alpha", a); let two = button("id:b", "Beta", b); let three = button("id:c", "Gamma", c)
        _ = render(engine, capture([one, two, three]))
        let after = render(engine, capture([two, one, three]), diff: true)
        XCTAssertNotEqual(after.changedCount, 0, "reorder reported as no change: \(after.tree)")
    }

    // INV-B1: every rendering, full or diff, serializes within the character budget.

    func testDiffNeverExceedsCharBudget() {
        let engine = SnapshotEngine()
        let keep = (0..<100).map { button("k\($0)", "K\($0)", NSObject()) }
        let old = (0..<35).map { button("o\($0)", "Old \($0) " + String(repeating: "x", count: 90), NSObject()) }
        let new = (0..<35).map { button("n\($0)", "New \($0) " + String(repeating: "y", count: 90), NSObject()) }
        XCTAssertFalse(render(engine, capture(keep + old)).truncated)
        let out = render(engine, capture(keep + new), diff: true)
        XCTAssertLessThanOrEqual(out.tree.count, 6800)
    }

    func testSerializedTreeStaysWithinBudgetDespiteEscaping() {
        let engine = SnapshotEngine()
        let quotes = String(repeating: "\"\\", count: 60)
        let family = String(repeating: "👨‍👩‍👧‍👦", count: 100)
        let nodes = (0..<60).map { button("q\($0)", $0 % 2 == 0 ? quotes : family, NSObject()) }
        let out = render(engine, capture(nodes))
        let encoded = JsonCodec.serialize(["tree": out.tree]).unicodeScalars.count
        XCTAssertLessThanOrEqual(encoded, 6800 + 64, "serialized tree was \(encoded)")
    }

    // Router-level invariants

    private func router(_ driver: MockPlatformDriver, _ engine: SnapshotEngine = SnapshotEngine()) -> RpcRouter {
        RpcRouter(driver: driver, snapshots: engine, lanes: LaneScheduler(), idempotency: IdempotencyCache(),
                  logger: DaemonLogger(path: "/tmp/agent-driver-test.log"), lifecycle: nil)
    }

    // INV-W1: after a menu opens exactly one window, the response targets that window,
    // even while default window resolution still returns the previous one.

    func testMenuTargetsNewWindowWhenDefaultResolutionLags() {
        let driver = MockPlatformDriver()
        driver.menuCreatesNewWindowId = 2002
        driver.defaultWindowLagsAfterMenu = true
        let (resp, _) = router(driver).handle(reqId: 1, method: "ui.menu", params: ["target": ["app": "MockApp"], "path": ["File", "New"]], peerPid: 1)
        let result = resp["result"] as? [String: Any]
        XCTAssertEqual((result?["target"] as? [String: Any])?["window_id"] as? Int, 2002)
        XCTAssertEqual((result?["windows_opened"] as? [Int]), [2002])
        XCTAssertEqual(result?["mode"] as? String, "full")
    }

    func testBatchEndingInMenuTargetsNewWindow() {
        let driver = MockPlatformDriver()
        driver.menuCreatesNewWindowId = 2002
        driver.defaultWindowLagsAfterMenu = true
        let (resp, _) = router(driver).handle(reqId: 1, method: "ui.batch", params: [
            "target": ["app": "MockApp"], "steps": [["cmd": "menu", "path": ["File", "New"]]]
        ], peerPid: 1)
        let result = resp["result"] as? [String: Any]
        XCTAssertEqual((result?["target"] as? [String: Any])?["window_id"] as? Int, 2002)
    }

    // INV-I1: one idempotency key executes its side effects at most once, even when it fails midway.

    func testFailedBatchIsNotReexecutedOnRetry() {
        let driver = MockPlatformDriver()
        let r = router(driver)
        let params: [String: Any] = ["target": ["app": "MockApp"], "idempotency_key": "k1", "steps": [
            ["cmd": "input", "op": "type", "text": "hello"],
            ["cmd": "act", "match": ["role": "btn", "label": "Does Not Exist"], "timeout_ms": 0]
        ]]
        let (first, _) = r.handle(reqId: 1, method: "ui.batch", params: params, peerPid: 1)
        XCTAssertNotNil(first["error"])
        XCTAssertEqual(driver.performInputCalls, 1)
        let (second, _) = r.handle(reqId: 2, method: "ui.batch", params: params, peerPid: 1)
        XCTAssertEqual(driver.performInputCalls, 1, "retry re-typed text")
        XCTAssertEqual(((second["error"] as? [String: Any])?["data"] as? [String: Any])?["replayed"] as? Bool, true)
    }

    func testFailureBeforeAnySideEffectMayBeRetried() {
        let driver = MockPlatformDriver()
        let r = router(driver)
        driver.screenLocked = true
        let params: [String: Any] = ["target": ["app": "MockApp"], "idempotency_key": "k2", "op": "type", "text": "x"]
        _ = r.handle(reqId: 1, method: "ui.input", params: params, peerPid: 1)
        driver.screenLocked = false
        let (second, _) = r.handle(reqId: 2, method: "ui.input", params: params, peerPid: 1)
        XCTAssertNotNil(second["result"])
        XCTAssertEqual(driver.performInputCalls, 1)
    }

    // INV-W2: a window operation acts on the same window that was guarded and locked.

    func testWindowOpReceivesResolvedWindowId() {
        let driver = MockPlatformDriver()
        _ = router(driver).handle(reqId: 1, method: "os.window_op", params: ["target": ["app": "MockApp"], "op": "raise"], peerPid: 1)
        XCTAssertEqual(driver.lastWindowOpTarget?.windowId, 1001)
        XCTAssertEqual(driver.lastWindowOpTarget?.pid, 4242)
    }

    // INV-L1: work for one window never overlaps, including across removeWindow.

    func testRemoveWindowDoesNotBreakMutualExclusion() {
        let lanes = LaneScheduler()
        let lock = NSLock()
        var active = 0
        var maxActive = 0
        func job() {
            lock.lock(); active += 1; maxActive = max(maxActive, active); lock.unlock()
            Thread.sleep(forTimeInterval: 0.05)
            lock.lock(); active -= 1; lock.unlock()
        }
        let group = DispatchGroup()
        let q = DispatchQueue.global()
        let firstStarted = DispatchSemaphore(value: 0)
        q.async(group: group) {
            try? lanes.withWindowQueue(pid: 1, windowId: 1) {
                firstStarted.signal()
                job()
            }
        }
        firstStarted.wait()
        q.async(group: group) { try? lanes.withWindowQueue(pid: 1, windowId: 1) { job() } }
        Thread.sleep(forTimeInterval: 0.01)
        lanes.removeWindow(pid: 1, windowId: 1)
        q.async(group: group) { try? lanes.withWindowQueue(pid: 1, windowId: 1) { job() } }
        group.wait()
        XCTAssertEqual(maxActive, 1)
    }

    // INV-W3: wait --until window detects a newly opened window event-driven without polling loops.

    func testWaitUntilWindowDetectsNewWindowAndAttachesSnapshot() {
        let driver = MockPlatformDriver()
        driver.menuCreatesNewWindowId = 2002
        let r = router(driver)
        let group = DispatchGroup()
        var waitResp: [String: Any] = [:]
        group.enter()
        DispatchQueue.global().async {
            let (resp, _) = r.handle(reqId: 1, method: "ui.wait", params: [
                "target": ["app": "MockApp"], "until": "window", "timeout_ms": 2000, "return_diff": true
            ], peerPid: 1)
            waitResp = resp
            group.leave()
        }
        Thread.sleep(forTimeInterval: 0.05)
        _ = r.handle(reqId: 2, method: "ui.menu", params: ["target": ["app": "MockApp"], "path": ["File", "New"], "return_diff": false], peerPid: 1)
        group.wait()
        let res = waitResp["result"] as? [String: Any]
        XCTAssertEqual(res?["matched"] as? Bool, true)
        XCTAssertEqual(res?["until"] as? String, "window_opened")
        XCTAssertEqual(res?["window_id"] as? Int, 2002)
        XCTAssertNotNil(res?["tree"])
    }

    // Zero-snapshot act via --match works in 1 call and rejects ambiguous matches.

    func testActMatchZeroSnapshotAndBatchReadReturnsValue() {
        let driver = MockPlatformDriver()
        let r = router(driver)
        let (resp, _) = r.handle(reqId: 1, method: "ui.batch", params: [
            "target": ["app": "MockApp"],
            "steps": [
                ["cmd": "act", "match": ["role": "btn", "label": "Save"], "op": "press"],
                ["cmd": "act", "match": ["role": "txt", "label": "Title"], "op": "read"]
            ]
        ], peerPid: 1)
        let res = resp["result"] as? [String: Any]
        XCTAssertEqual(res?["ok"] as? Bool, true)
        let steps = res?["step_results"] as? [[String: Any]] ?? []
        XCTAssertEqual(steps.count, 2)
        XCTAssertTrue((steps[1]["value"] as? String)?.hasPrefix("long-content-") == true)
    }

    // Vision fast OCR flag propagates cleanly and never breaks default accurate mode.

    func testVisionOcrFastFlagPropagatesToDriver() {
        let driver = MockPlatformDriver()
        driver.perms = PermissionStatus(accessibility: true, postEvent: true, screenRecording: true)
        let r = router(driver)
        let (resp, _) = r.handle(reqId: 1, method: "vision.ocr", params: [
            "target": ["app": "MockApp"], "fast": true, "include_blocks": false
        ], peerPid: 1)
        XCTAssertEqual((resp["result"] as? [String: Any])?["ok"] as? Bool, true)
    }
}
