import AgentDriverCore
import Foundation

/// Deterministic in-memory `PlatformDriver` mock used by the Phase 2 cross-platform conformance test suite.
/// Proves `AgentDriverCore` (RpcRouter, SnapshotEngine, LaneScheduler, IdempotencyCache) works with zero OS/GUI calls.
final class MockPlatformDriver: PlatformDriver {
    let platformName = "mock"
    let archName = "arm64"

    var perms = PermissionStatus(accessibility: true, postEvent: true, screenRecording: false)
    var screenLocked = false
    var selfControlPid: Int32 = 9999
    var closeWindowOnAction = false
    var closeOpensSheet = false
    var menuCreatesNewWindowId: Int? = nil
    var roleChangedOnAction = false
    var performActionCalls = 0
    var performInputCalls = 0
    var lastCaptureBypassPagination: Bool? = nil
    var beginSettleCalls = 0
    var waitSettleCalls = 0
    var cancelSettleCalls = 0
    var lastSettleAnchorAtWaitStart: Bool? = nil
    var lastAdapterCall: (name: String, args: [String: Any])?
    var lastWaitStallMs: Int? = nil
    var lastWaitIdleMs: Int? = nil
    var lastWaitKeepA11y: Bool? = nil
    var lastOcrQuery: String? = nil
    var lastOcrOffset: Int? = nil
    var lastOcrMaxBlocks: Int? = nil
    var lastOcrMaxChars: Int? = nil
    var lastOcrIncludeBlocks: Bool? = nil
    var closeWindowReturnsClosed = false
    var defaultWindowLagsAfterMenu = false
    var lastWindowOpTarget: TargetQuery? = nil
    var treeNodes: [SemanticNode]
    private var menuInvoked = false

    let canonicalTarget = CanonicalTarget(
        bundleId: "com.example.mockapp",
        name: "MockApp",
        appPath: "/Applications/MockApp.app",
        pid: 4242,
        windowId: 1001,
        windowTitle: "Main Window"
    )

    let dummyHandleA = NSObject()
    let dummyHandleB = NSObject()

    init() {
        self.treeNodes = [
            SemanticNode(
                stableKey: "btn:save", rawRole: "AXButton", shortRole: "btn", label: "Save",
                bounds: RectDTO(x: 10, y: 10, w: 80, h: 30), isActionable: true, platformHandle: dummyHandleA
            ),
            SemanticNode(
                stableKey: "txt:title", rawRole: "AXTextField", shortRole: "txt", label: "Title",
                value: "Draft", states: ["focused"], bounds: RectDTO(x: 10, y: 50, w: 200, h: 30),
                isActionable: true, platformHandle: dummyHandleB
            )
        ]
    }

    func permissionStatus() -> PermissionStatus { perms }
    func isScreenLocked() -> Bool { screenLocked }
    func detectCallerHost(peerPid: Int32, envHints: [String: String]) -> String? { envHints["TERM_PROGRAM"] }

    func assertNotSelfControl(target: CanonicalTarget, peerPid: Int32, guards: GuardContext) throws {
        if target.pid == selfControlPid && !guards.allowSelfControl {
            throw DriverError(.selfControlBlocked, "Refusing self-control for pid \(target.pid).")
        }
    }

    func listApps(runningOnly: Bool) throws -> [AppInfo] {
        [AppInfo(bundleId: canonicalTarget.bundleId, name: canonicalTarget.name, appPath: canonicalTarget.appPath, pid: canonicalTarget.pid, frontmost: true, hidden: false, windowCount: 1)]
    }

    func resolveApp(_ query: TargetQuery) throws -> CanonicalTarget {
        if let p = query.pid, p == selfControlPid {
            return CanonicalTarget(bundleId: "com.example.host", name: "Host", appPath: "/Host.app", pid: p)
        }
        return CanonicalTarget(bundleId: canonicalTarget.bundleId, name: canonicalTarget.name, appPath: canonicalTarget.appPath, pid: canonicalTarget.pid)
    }

    func appOp(target: TargetQuery, op: String, force: Bool) throws -> [String: Any] {
        ["ok": true, "op": op, "target": canonicalTarget.toDict()]
    }

    func listWindows(target: TargetQuery?) throws -> [WindowInfo] {
        if closeWindowOnAction && performActionCalls > 0 { return [] }
        var out = [makeWindow(canonicalTarget)]
        if menuInvoked, let newWid = menuCreatesNewWindowId {
            let newTarget = CanonicalTarget(
                bundleId: canonicalTarget.bundleId,
                name: canonicalTarget.name,
                appPath: canonicalTarget.appPath,
                pid: canonicalTarget.pid,
                windowId: newWid,
                windowTitle: "Untitled 2"
            )
            out.append(makeWindow(newTarget))
        }
        return out
    }

    func resolveWindow(_ query: TargetQuery) throws -> (CanonicalTarget, WindowInfo) {
        if let p = query.pid, p == selfControlPid {
            let t = CanonicalTarget(bundleId: "com.example.host", name: "Host", appPath: "/Host.app", pid: p, windowId: 9999, windowTitle: "Host")
            return (t, makeWindow(t))
        }
        if closeWindowOnAction && performActionCalls > 0 {
            throw DriverError(.targetNotFound, "Window \(canonicalTarget.windowId!) closed.")
        }
        if menuInvoked, let newWid = menuCreatesNewWindowId, query.windowId == newWid {
            let created = canonicalTarget.withWindowId(newWid, title: "Untitled 2")
            return (created, makeWindow(created))
        }
        return (canonicalTarget, makeWindow(canonicalTarget))
    }

    private func makeWindow(_ t: CanonicalTarget) -> WindowInfo {
        WindowInfo(
            windowId: t.windowId ?? 1001, bundleId: t.bundleId, appName: t.name, pid: t.pid,
            title: t.windowTitle ?? "Main", state: "normal", minimized: false, hidden: false,
            maximized: false, occlusionRatio: 0.0, occludedBy: [],
            bounds: RectDTO(x: 0, y: 0, w: 800, h: 600), displayId: 1
        )
    }

    func windowOp(target: TargetQuery, op: String, rect: RectDTO?, force: Bool, guards: GuardContext) throws -> (result: [String: Any], invalidatedWindowId: Int?) {
        lastWindowOpTarget = target
        if op == "close" && closeOpensSheet {
            return (["ok": true, "op": op, "close_status": "sheet_opened", "target": canonicalTarget.toDict()], nil)
        }
        if op == "close" && closeWindowReturnsClosed {
            return (["ok": true, "op": op, "close_status": "closed", "target": canonicalTarget.toDict()], canonicalTarget.windowId)
        }
        return (["ok": true, "op": op, "window_id": canonicalTarget.windowId!], op == "close" ? canonicalTarget.windowId : nil)
    }

    func captureRawTree(target: TargetQuery, scope: String, scopeHandle: AnyObject?, offset: Int, visitBudget: Int, maxDepth: Int, includeBounds: Bool, keepA11y: Bool) throws -> RawTreeCapture {
        try captureRawTree(target: target, scope: scope, scopeHandle: scopeHandle, offset: offset, visitBudget: visitBudget, maxDepth: maxDepth, includeBounds: includeBounds, keepA11y: keepA11y, bypassPagination: false)
    }

    func captureRawTree(target: TargetQuery, scope: String, scopeHandle: AnyObject?, offset: Int, visitBudget: Int, maxDepth: Int, includeBounds: Bool, keepA11y: Bool, bypassPagination: Bool) throws -> RawTreeCapture {
        lastCaptureBypassPagination = bypassPagination
        if closeWindowOnAction && performActionCalls > 0 {
            throw DriverError(.targetNotFound, "Window closed after action.")
        }
        let activeTarget: CanonicalTarget
        let lagging = defaultWindowLagsAfterMenu && target.windowId != menuCreatesNewWindowId
        if menuInvoked, let newWid = menuCreatesNewWindowId, !lagging {
            activeTarget = CanonicalTarget(
                bundleId: canonicalTarget.bundleId,
                name: canonicalTarget.name,
                appPath: canonicalTarget.appPath,
                pid: canonicalTarget.pid,
                windowId: newWid,
                windowTitle: "Untitled 2"
            )
        } else {
            activeTarget = canonicalTarget
        }
        let root = SemanticNode(
            stableKey: "win:main", rawRole: "AXWindow", shortRole: "win", label: activeTarget.windowTitle ?? "Main Window",
            bounds: RectDTO(x: 0, y: 0, w: 800, h: 600), isContainer: true, children: treeNodes
        )
        return RawTreeCapture(target: activeTarget, windowState: "normal", root: root, visitedNodes: treeNodes.count + 1, truncatedByBudget: false)
    }

    func performSemanticAction(target: CanonicalTarget, handle: AnyObject, expectedRole: String, expectedLabel: String, op: String, value: String?, guards: GuardContext) throws -> Bool {
        if roleChangedOnAction {
            throw DriverError(.staleRef, "Target element role changed from '\(expectedRole)' to 'img'; refusing stale action.")
        }
        performActionCalls += 1
        return true
    }

    func readSemanticNode(target: CanonicalTarget, handle: AnyObject, expectedRole: String) throws -> [String: Any] {
        let longText = String(repeating: "long-content-", count: 30)
        return [
            "role": expectedRole,
            "ax_role": "AXTextArea",
            "title": "Body",
            "description": "",
            "value": longText,
            "value_length": longText.count,
            "redacted": false,
            "enabled": true,
            "focused": true
        ]
    }

    func appWindowIds(pid: Int32) -> Set<Int>? {
        var ids: Set<Int> = [canonicalTarget.windowId!]
        if menuInvoked, let newWid = menuCreatesNewWindowId { ids.insert(newWid) }
        return ids
    }

    func invokeMenuBar(target: CanonicalTarget, path: [String]) throws -> String {
        menuInvoked = true
        return path.joined(separator: " > ")
    }

    final class MockSettleSession: PostActionSettleSession {
        private unowned let driver: MockPlatformDriver
        private var cancelled = false
        init(driver: MockPlatformDriver) { self.driver = driver }
        func wait(settleMs: Int, quietMs: Int, anchorAtWaitStart: Bool) {
            driver.waitSettleCalls += 1
            driver.lastSettleAnchorAtWaitStart = anchorAtWaitStart
        }
        func cancel() {
            if !cancelled {
                cancelled = true
                driver.cancelSettleCalls += 1
            }
        }
    }

    func beginPostActionSettle(target: CanonicalTarget) -> PostActionSettleSession? {
        beginSettleCalls += 1
        return MockSettleSession(driver: self)
    }

    func waitPostActionSettle(target: CanonicalTarget, settleMs: Int) {}
    func exportSelfEnabledA11yPids() -> [Int32] { [] }
    func importSelfEnabledA11yPids(_ pids: [Int32]) {}
    func restoreSelfEnabledA11y(reason: String) {}

    var mockHumanIdleMs = 5000
    func humanIdleMs() -> Int { mockHumanIdleMs }
    func waitForHumanIdle(thresholdMs: Int, maxWaitMs: Int, ignore: Bool) throws {}

    func performInput(target: CanonicalTarget, op: String, params: [String: Any], guards: GuardContext) throws -> InputOutcome {
        performInputCalls += 1
        return InputOutcome(methodUsed: "postToPid", focusSwitched: false, focusRestored: false, clipboardRestored: false)
    }

    func releaseAllHeld() {}

    func waitForEvent(target: CanonicalTarget, until: String, timeoutMs: Int, stallMs: Int, watchFile: String?, textNeedle: String?, cancelFlag: () -> Bool) throws -> WaitResult {
        lastWaitStallMs = stallMs
        return WaitResult(matched: true, until: until, elapsedMs: 12, eventsSeen: 1, lastActivityAt: "2026-12-30T00:00:00Z")
    }

    func waitForEvent(target: CanonicalTarget, until: String, timeoutMs: Int, stallMs: Int, watchFile: String?, textNeedle: String?, keepA11y: Bool, cancelFlag: () -> Bool) throws -> WaitResult {
        lastWaitStallMs = stallMs
        lastWaitKeepA11y = keepA11y
        return WaitResult(matched: true, until: until, elapsedMs: 12, eventsSeen: 1, lastActivityAt: "2026-12-30T00:00:00Z")
    }

    func waitForEvent(target: CanonicalTarget, until: String, timeoutMs: Int, stallMs: Int, idleMs: Int?, watchFile: String?, textNeedle: String?, keepA11y: Bool, cancelFlag: () -> Bool) throws -> WaitResult {
        lastWaitStallMs = stallMs
        lastWaitIdleMs = idleMs
        lastWaitKeepA11y = keepA11y
        return WaitResult(matched: true, until: until, elapsedMs: 12, eventsSeen: 1, lastActivityAt: "2026-12-30T00:00:00Z")
    }

    // MARK: - Phase 2 AdapterPort

    func listAdapters() -> [AdapterDescriptor] {
        [
            AdapterDescriptor(name: "mock.readonly", summary: "Read-only mock adapter", isMutating: false),
            AdapterDescriptor(name: "mock.mutate", summary: "Mutating mock adapter", isMutating: true)
        ]
    }

    func adapterIsMutating(_ name: String) -> Bool? {
        switch name {
        case "mock.readonly": return false
        case "mock.mutate": return true
        default: return nil
        }
    }

    func executeAdapter(name: String, target: TargetQuery?, args: [String: Any], peerPid: Int32, guards: GuardContext) throws -> [String: Any] {
        guard name == "mock.readonly" || name == "mock.mutate" else {
            throw DriverError(.config, "Unknown adapter '\(name)'.")
        }
        lastAdapterCall = (name, args)
        return ["adapter": name, "ok": true, "echo": args["ping"] ?? "pong"]
    }

    // MARK: - Phase 3 VisionPort

    func captureWindow(target: TargetQuery, format: String, outputPath: String?, maxDimension: Int) throws -> (CanonicalTarget, CaptureResult) {
        guard perms.screenRecording else {
            throw DriverError(.permission, "Screen Recording permission not granted.", hint: "Run: agent-driver grant --with-vision --wait-sec 120")
        }
        return (canonicalTarget, CaptureResult(path: "/tmp/mock.png", format: format, width: 800, height: 600, byteCount: 4096, windowBounds: RectDTO(x: 0, y: 0, w: 800, h: 600)))
    }

    func ocrWindow(target: TargetQuery, languages: [String], keepImage: Bool, minConfidence: Double) throws -> (CanonicalTarget, OcrResult) {
        try ocrWindow(target: target, languages: languages, keepImage: keepImage, minConfidence: minConfidence, query: nil, offset: 0, maxBlocks: 80, maxChars: 6800)
    }

    func ocrWindow(target: TargetQuery, languages: [String], keepImage: Bool, minConfidence: Double, query: String?, offset: Int, maxBlocks: Int, maxChars: Int) throws -> (CanonicalTarget, OcrResult) {
        try ocrWindow(target: target, languages: languages, keepImage: keepImage, minConfidence: minConfidence, query: query, offset: offset, maxBlocks: maxBlocks, maxChars: maxChars, includeBlocks: true)
    }

    func ocrWindow(target: TargetQuery, languages: [String], keepImage: Bool, minConfidence: Double, query: String?, offset: Int, maxBlocks: Int, maxChars: Int, includeBlocks: Bool) throws -> (CanonicalTarget, OcrResult) {
        guard perms.screenRecording else {
            throw DriverError(.permission, "Screen Recording permission not granted.", hint: "Run: agent-driver grant --with-vision --wait-sec 120")
        }
        lastOcrQuery = query
        lastOcrOffset = offset
        lastOcrMaxBlocks = maxBlocks
        lastOcrMaxChars = maxChars
        lastOcrIncludeBlocks = includeBlocks
        let block = OcrBlock(ref: "@o1", text: "Submit", confidence: 0.99, windowRect: RectDTO(x: 100, y: 200, w: 80, h: 30), screenCenterX: 140, screenCenterY: 215)
        return (canonicalTarget, OcrResult(blocks: [block], totalCount: 1, truncated: false, compactText: "# win:1001 ocr_blocks:1\n@o1 \"Submit\" [100,200,80,30] click=(140,215)", imageWidth: 800, imageHeight: 600, capturePath: keepImage ? "/tmp/mock.png" : nil))
    }
}
