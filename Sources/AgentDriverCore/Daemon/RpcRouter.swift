import Darwin
import Foundation

/// Per-request execution context shared with registered RPC handlers.
public final class RpcRequestContext {
    public let method: String
    public let params: [String: Any]
    public let peerPid: Int32
    public let guards: GuardContext
    public let targetQuery: TargetQuery
    public let isCancelled: () -> Bool
    public var targetPid: Int32?
    public var targetWindowId: Int?

    public init(method: String, params: [String: Any], peerPid: Int32, isCancelled: @escaping () -> Bool) {
        self.method = method
        self.params = params
        self.peerPid = peerPid
        self.guards = GuardContext.fromParams(params)
        self.targetQuery = TargetQuery.fromDict(params["target"] as? [String: Any])
        self.isCancelled = isCancelled
    }
}

/// Lifecycle hooks provided by DaemonServer to control handlers (shutdown, kill-switch, state persistence).
public protocol DaemonLifecycleDelegate: AnyObject {
    func persistState()
    func triggerKillSwitch()
    func requestShutdown(reason: String)
    func currentKillGeneration() -> Int
    func isShuttingDown() -> Bool
}

/// Command/Handler Registry + centralized Middleware (screen lock, idempotency, structured logging)
/// covering Phase 1 (12 RPCs), Phase 2 (`adapter.list`/`adapter.exec`), and Phase 3 (`vision.capture`/`vision.ocr`).
public final class RpcRouter {
    public struct Route {
        public let isControl: Bool
        public let isMutating: (RpcRequestContext) -> Bool
        public let handler: (RpcRequestContext) throws -> [String: Any]
    }

    private let driver: PlatformDriver
    private let snapshots: SnapshotEngine
    private let lanes: LaneScheduler
    private let idempotency: IdempotencyCache
    private let logger: DaemonLogger
    public weak var lifecycle: DaemonLifecycleDelegate?
    private var routes: [String: Route] = [:]

    public init(
        driver: PlatformDriver,
        snapshots: SnapshotEngine,
        lanes: LaneScheduler,
        idempotency: IdempotencyCache,
        logger: DaemonLogger,
        lifecycle: DaemonLifecycleDelegate?
    ) {
        self.driver = driver
        self.snapshots = snapshots
        self.lanes = lanes
        self.idempotency = idempotency
        self.logger = logger
        self.lifecycle = lifecycle
        registerBuiltInRoutes()
    }

    public func register(
        _ method: String,
        isControl: Bool = false,
        isMutating: Bool = false,
        mutatingPredicate: ((RpcRequestContext) -> Bool)? = nil,
        handler: @escaping (RpcRequestContext) throws -> [String: Any]
    ) {
        routes[method] = Route(
            isControl: isControl,
            isMutating: mutatingPredicate ?? { _ in isMutating },
            handler: handler
        )
    }

    public func handle(reqId: Any, method: String, params: [String: Any], peerPid: Int32) -> (response: [String: Any], shouldClose: Bool) {
        let start = Date()
        let reqIdStr = "\(reqId)"

        guard let route = routes[method] else {
            let derr = DriverError(.config, "Unknown JSON-RPC method '\(method)'.")
            logger.log(reqId: reqIdStr, method: method, targetPid: nil, windowId: nil, durMs: 0, exitCode: derr.errorClass.exitCode.rawValue, errorClass: derr.errorClass.rawValue)
            return (["jsonrpc": "2.0", "id": reqId, "error": derr.toRpcErrorDict()], false)
        }

        let startGen = lifecycle?.currentKillGeneration() ?? 0
        let ctx = RpcRequestContext(method: method, params: params, peerPid: peerPid) { [weak self] in
            guard let lc = self?.lifecycle else { return false }
            return lc.isShuttingDown() || lc.currentKillGeneration() != startGen
        }

        do {
            // Middleware 1: Fail-closed screen-lock guard for all non-control methods
            if !route.isControl && driver.isScreenLocked() {
                throw DriverError(
                    .screenLocked,
                    "macOS screen is locked; desktop automation refused (fail-closed).",
                    hint: "Unlock the Mac screen and retry."
                )
            }

            // Middleware 2: 60s idempotency lookup + atomic in-flight reservation for mutating methods
            let mutating = route.isMutating(ctx)
            let idemKey = (params["idempotency_key"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let fingerprint = (mutating && !(idemKey ?? "").isEmpty)
                ? JsonCodec.serialize(["m": method, "p": params])
                : ""
            var reservedIdemKey: String? = nil
            if mutating, let key = idemKey, !key.isEmpty {
                switch try idempotency.lookupOrReserve(key: key, fingerprint: fingerprint) {
                case .hit(let cached):
                    var replayed = cached
                    replayed["replayed"] = true
                    let durMs = Int(Date().timeIntervalSince(start) * 1000)
                    logger.log(reqId: reqIdStr, method: method, targetPid: ctx.targetPid, windowId: ctx.targetWindowId, durMs: durMs, exitCode: 0, errorClass: nil)
                    return (["jsonrpc": "2.0", "id": reqId, "result": replayed], false)
                case .reserved:
                    reservedIdemKey = key
                }
            }
            defer {
                if let key = reservedIdemKey {
                    idempotency.release(key: key)
                }
            }

            let result = try route.handler(ctx)

            if let key = reservedIdemKey {
                idempotency.put(key: key, fingerprint: fingerprint, response: result)
                reservedIdemKey = nil
            }

            let durMs = Int(Date().timeIntervalSince(start) * 1000)
            if method != "system.ping" {
                logger.log(reqId: reqIdStr, method: method, targetPid: ctx.targetPid, windowId: ctx.targetWindowId, durMs: durMs, exitCode: 0, errorClass: nil)
            }
            return (["jsonrpc": "2.0", "id": reqId, "result": result], method == "system.shutdown")
        } catch let derr as DriverError {
            let durMs = Int(Date().timeIntervalSince(start) * 1000)
            logger.log(reqId: reqIdStr, method: method, targetPid: ctx.targetPid, windowId: ctx.targetWindowId, durMs: durMs, exitCode: derr.errorClass.exitCode.rawValue, errorClass: derr.errorClass.rawValue)
            return (["jsonrpc": "2.0", "id": reqId, "error": derr.toRpcErrorDict()], false)
        } catch {
            let derr = DriverError(.actionFailed, error.localizedDescription)
            let durMs = Int(Date().timeIntervalSince(start) * 1000)
            logger.log(reqId: reqIdStr, method: method, targetPid: ctx.targetPid, windowId: ctx.targetWindowId, durMs: durMs, exitCode: 1, errorClass: "action_failed")
            return (["jsonrpc": "2.0", "id": reqId, "error": derr.toRpcErrorDict()], false)
        }
    }

    // MARK: - Route Registration

    private func registerBuiltInRoutes() {
        // Phase 1: Control Lane
        register("system.ping", isControl: true) { [unowned self] _ in
            [
                "ok": true,
                "protocol_version": BuildInfo.protocolVersion,
                "platform": self.driver.platformName,
                "arch": self.driver.archName,
                "driver_version": BuildInfo.driverVersion,
                "build_sha256": BuildInfo.buildSha256,
                "daemon_pid": Int(getpid()),
                "permissions": self.driver.permissionStatus().toDict(),
                "human_idle_ms": self.driver.humanIdleMs(),
                "log_path": BuildInfo.logPath
            ]
        }

        register("system.kill_switch", isControl: true) { [unowned self] _ in
            self.lifecycle?.triggerKillSwitch()
            return ["ok": true, "killed": true, "released_inputs": true]
        }

        register("system.request_permissions", isControl: true) { [unowned self] ctx in
            let withVision = (ctx.params["with_vision"] as? Bool) ?? false
            let perms = self.driver.requestPermissionPrompts(withVision: withVision)
            return ["ok": true, "permissions": perms.toDict()]
        }

        register("system.shutdown", isControl: true) { ctx in
            ["ok": true, "shutting_down": true, "daemon_pid": Int(getpid()), "reason": (ctx.params["reason"] as? String) ?? "manual"]
        }

        // Phase 1: OS & UI Primitives
        register("os.apps") { [unowned self] ctx in
            let runningOnly = (ctx.params["running_only"] as? Bool) ?? true
            let apps = try self.driver.listApps(runningOnly: runningOnly)
            return ["ok": true, "apps": apps.map { $0.toDict() }]
        }

        register("os.app", isMutating: true) { [unowned self] ctx in
            let op = ((ctx.params["op"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let force = (ctx.params["force"] as? Bool) ?? false
            if op != "launch" {
                let resolved = try self.driver.resolveApp(ctx.targetQuery)
                ctx.targetPid = resolved.pid
                try self.driver.assertNotSelfControl(target: resolved, peerPid: ctx.peerPid, guards: ctx.guards)
            }
            return try self.driver.appOp(target: ctx.targetQuery, op: op, force: force)
        }

        register("os.windows") { [unowned self] ctx in
            let filter: TargetQuery? = (ctx.params["target"] != nil) ? ctx.targetQuery : nil
            let wins = try self.driver.listWindows(target: filter)
            return ["ok": true, "windows": wins.map { $0.toDict() }]
        }

        register("os.window_op", isMutating: true) { [unowned self] ctx in
            let op = ((ctx.params["op"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let force = (ctx.params["force"] as? Bool) ?? false
            let rect = RectDTO.fromDict(ctx.params["rect"] as? [String: Any])
            let (resolved, winInfo) = try self.driver.resolveWindow(ctx.targetQuery)
            ctx.targetPid = resolved.pid
            ctx.targetWindowId = winInfo.windowId
            try self.driver.assertNotSelfControl(target: resolved, peerPid: ctx.peerPid, guards: ctx.guards)

            // Maintain canonical lock order: focusClipboardLane -> windowQueue
            let runWindowOp: () throws -> ([String: Any], Int?) = {
                try self.lanes.withWindowQueue(pid: resolved.pid, windowId: winInfo.windowId) {
                    var (res, invWid) = try self.driver.windowOp(target: ctx.targetQuery, op: op, rect: rect, force: force, guards: ctx.guards)
                    if let wid = invWid {
                        if op == "close" {
                            self.snapshots.removeWindow(pid: resolved.pid, windowId: wid)
                        } else {
                            self.snapshots.invalidateWindow(pid: resolved.pid, windowId: wid)
                        }
                    }
                    if op == "close", (res["close_status"] as? String) == "sheet_opened" {
                        let sheetTarget = TargetQuery(pid: resolved.pid, windowId: winInfo.windowId)
                        let prevRev = self.snapshots.currentRev(pid: resolved.pid, windowId: winInfo.windowId)
                        if let raw = try? self.driver.captureRawTree(
                            target: sheetTarget, scope: "window", scopeHandle: nil, offset: 0,
                            visitBudget: 12000, maxDepth: 64, includeBounds: false, keepA11y: ctx.guards.keepA11y
                        ) {
                            let snap = self.snapshots.render(
                                capture: raw,
                                wantDiff: prevRev > 0,
                                baseRev: prevRev > 0 ? prevRev : nil,
                                scoped: false,
                                query: nil,
                                maxNodes: 250,
                                maxChars: 6800,
                                maxValChars: 120,
                                includeBounds: false
                            )
                            res["target"] = raw.target.toDict()
                            for (k, v) in snap.toDict() { res[k] = v }
                        }
                    }
                    return (res, (op == "close") ? invWid : nil)
                }
            }
            let (res, closedWid) = (op == "focus" || op == "raise")
                ? try self.lanes.withFocusClipboardLane(runWindowOp)
                : try runWindowOp()
            if let wid = closedWid {
                self.lanes.removeWindow(pid: resolved.pid, windowId: wid)
            }
            self.lifecycle?.persistState()
            return res
        }

        register("ui.snapshot") { [unowned self] ctx in try self.handleSnapshot(ctx) }
        register("ui.act", mutatingPredicate: { ctx in
            ((ctx.params["op"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != "read"
        }) { [unowned self] ctx in try self.handleAct(ctx) }
        register("ui.menu", isMutating: true) { [unowned self] ctx in try self.handleMenu(ctx) }
        register("ui.input", isMutating: true) { [unowned self] ctx in try self.handleInput(ctx) }
        register("ui.wait") { [unowned self] ctx in try self.handleWait(ctx) }

        // Phase 2: Allowlisted In-Process Adapters
        register("adapter.list") { [unowned self] _ in
            ["ok": true, "adapters": self.driver.listAdapters().map { $0.toDict() }]
        }

        register("adapter.exec", mutatingPredicate: { [unowned self] ctx in
            guard let name = ctx.params["name"] as? String else { return false }
            return self.driver.adapterIsMutating(name) ?? false
        }) { [unowned self] ctx in
            try self.handleAdapterExec(ctx)
        }

        // Phase 3: Opt-in Local Vision (ScreenCaptureKit + Apple Vision OCR)
        register("vision.capture") { [unowned self] ctx in try self.handleVisionCapture(ctx) }
        register("vision.ocr") { [unowned self] ctx in try self.handleVisionOcr(ctx) }
    }

    // MARK: - Domain RPC Handlers

    private func handleSnapshot(_ ctx: RpcRequestContext) throws -> [String: Any] {
        let (resolved, winInfo) = try driver.resolveWindow(ctx.targetQuery)
        ctx.targetPid = resolved.pid
        ctx.targetWindowId = winInfo.windowId

        let scope = (ctx.params["scope"] as? String) ?? "window"
        let offset = (ctx.params["offset"] as? NSNumber)?.intValue ?? 0
        let baseRev = (ctx.params["base_rev"] as? NSNumber)?.intValue
        let wantDiff = (ctx.params["diff"] as? Bool) ?? (baseRev != nil)
        let query = ctx.params["query"] as? String
        let maxNodes = (ctx.params["max_nodes"] as? NSNumber)?.intValue ?? 250
        let visitBudget = (ctx.params["visit_budget"] as? NSNumber)?.intValue ?? 12000
        let maxDepth = (ctx.params["max_depth"] as? NSNumber)?.intValue ?? 64
        let maxChars = (ctx.params["max_chars"] as? NSNumber)?.intValue ?? 6800
        let maxValChars = (ctx.params["max_val_chars"] as? NSNumber)?.intValue ?? 120
        let includeBounds = (ctx.params["include_bounds"] as? Bool) ?? false

        return try lanes.withWindowQueue(pid: resolved.pid, windowId: winInfo.windowId) {
            var scopeHandle: AnyObject? = nil
            var isScoped = (scope != "window" && scope != "web")
            if scope.hasPrefix("@e") {
                scopeHandle = try self.snapshots.resolveScopeHandle(pid: resolved.pid, windowId: winInfo.windowId, ref: scope)
                isScoped = true
            }
            let raw = try self.driver.captureRawTree(
                target: ctx.targetQuery,
                scope: scope,
                scopeHandle: scopeHandle,
                offset: offset,
                visitBudget: visitBudget,
                maxDepth: maxDepth,
                includeBounds: includeBounds,
                keepA11y: ctx.guards.keepA11y
            )
            self.lifecycle?.persistState()
            let out = self.snapshots.render(
                capture: raw,
                wantDiff: wantDiff,
                baseRev: baseRev,
                scoped: isScoped,
                scope: (scope == "web") ? "web" : "window",
                query: query,
                maxNodes: maxNodes,
                maxChars: maxChars,
                maxValChars: maxValChars,
                includeBounds: includeBounds
            )
            var dict = out.toDict()
            dict["ok"] = true
            dict["target"] = raw.target.toDict()
            return dict
        }
    }

    private func handleAct(_ ctx: RpcRequestContext) throws -> [String: Any] {
        let (resolved, winInfo) = try driver.resolveWindow(ctx.targetQuery)
        ctx.targetPid = resolved.pid
        ctx.targetWindowId = winInfo.windowId

        guard let rev = (ctx.params["rev"] as? NSNumber)?.intValue,
              let ref = ctx.params["ref"] as? String,
              let rawOp = ctx.params["op"] as? String else {
            throw DriverError(.config, "ui.act requires 'rev', 'ref', and 'op'.", data: ["field_violations": [["field": "rev|ref|op", "reason": "required"]]])
        }
        let op = rawOp.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if op == "read" {
            return try self.lanes.withWindowQueue(pid: resolved.pid, windowId: winInfo.windowId) {
                let entry = try self.resolveRefOrAttachFreshDiff(
                    targetQuery: ctx.targetQuery, pid: resolved.pid, windowId: winInfo.windowId, rev: rev, ref: ref, guards: ctx.guards
                )
                guard let handle = entry.handle else {
                    throw DriverError(.staleRef, "Ref \(ref) has no live platform handle.")
                }
                var nodeDict = try self.driver.readSemanticNode(target: resolved, handle: handle, expectedRole: entry.shortRole)
                nodeDict["ok"] = true
                nodeDict["op"] = "read"
                nodeDict["ref"] = ref
                nodeDict["rev"] = rev
                nodeDict["target"] = resolved.toDict()
                return nodeDict
            }
        }

        try driver.assertNotSelfControl(target: resolved, peerPid: ctx.peerPid, guards: ctx.guards)

        let value = ctx.params["value"] as? String
        let returnDiff = (ctx.params["return_diff"] as? Bool) ?? true
        let settleMs = (ctx.params["settle_ms"] as? NSNumber)?.intValue ?? 200
        let needsFocusLane = (op == "click" || op == "double_click" || op == "right_click")

        let performAct: () throws -> [String: Any] = {
            try self.lanes.withWindowQueue(pid: resolved.pid, windowId: winInfo.windowId) {
                let entry = try self.resolveRefOrAttachFreshDiff(
                    targetQuery: ctx.targetQuery, pid: resolved.pid, windowId: winInfo.windowId, rev: rev, ref: ref, guards: ctx.guards
                )
                guard let handle = entry.handle else {
                    throw DriverError(.staleRef, "Ref \(ref) has no live platform handle.")
                }
                let settleSession: PostActionSettleSession? = (returnDiff && settleMs > 0)
                    ? self.driver.beginPostActionSettle(target: resolved)
                    : nil
                defer { settleSession?.cancel() }

                _ = try self.driver.performSemanticAction(
                    target: resolved,
                    handle: handle,
                    expectedRole: entry.shortRole,
                    expectedLabel: entry.label,
                    op: op,
                    value: value,
                    guards: ctx.guards
                )
                let actedTargetQ = TargetQuery(pid: resolved.pid, windowId: resolved.windowId)
                let resp = self.buildPostMutationResponse(
                    resolved: resolved, targetQ: actedTargetQ, baseRev: rev, returnDiff: returnDiff, settleMs: settleMs, settleSession: settleSession, guards: ctx.guards, extra: ["ref": ref, "op": op]
                )
                if (resp["diff_status"] as? String) == "window_closed" {
                    self.snapshots.removeWindow(pid: resolved.pid, windowId: winInfo.windowId)
                    self.lanes.removeWindow(pid: resolved.pid, windowId: winInfo.windowId)
                }
                return resp
            }
        }
        return needsFocusLane ? try lanes.withFocusClipboardLane(performAct) : try performAct()
    }

    private func handleMenu(_ ctx: RpcRequestContext) throws -> [String: Any] {
        let optWin = try? driver.resolveWindow(ctx.targetQuery)
        let resolved: CanonicalTarget = try optWin.map { $0.0 } ?? driver.resolveApp(ctx.targetQuery)
        let wid = optWin?.1.windowId ?? 0
        ctx.targetPid = resolved.pid
        ctx.targetWindowId = wid > 0 ? wid : nil
        try driver.assertNotSelfControl(target: resolved, peerPid: ctx.peerPid, guards: ctx.guards)

        guard let path = ctx.params["path"] as? [String], !path.isEmpty else {
            throw DriverError(.config, "ui.menu requires non-empty 'path' array.", data: ["field_violations": [["field": "path", "reason": "non-empty string array required"]]])
        }
        let returnDiff = (ctx.params["return_diff"] as? Bool) ?? true
        let settleMs = (ctx.params["settle_ms"] as? NSNumber)?.intValue ?? 250
        let baseRev = wid > 0 ? snapshots.currentRev(pid: resolved.pid, windowId: wid) : 0

        return try lanes.withWindowQueue(pid: resolved.pid, windowId: wid) {
            let settleSession: PostActionSettleSession? = (returnDiff && settleMs > 0)
                ? self.driver.beginPostActionSettle(target: resolved)
                : nil
            defer { settleSession?.cancel() }

            let invoked = try self.driver.invokeMenuBar(target: resolved, path: path)
            return self.buildPostMutationResponse(
                resolved: resolved, targetQ: ctx.targetQuery, baseRev: baseRev > 0 ? baseRev : nil, returnDiff: returnDiff, settleMs: settleMs, quietMs: 120, anchorAtWaitStart: true, settleSession: settleSession, guards: ctx.guards, extra: ["invoked_menu": invoked]
            )
        }
    }

    private func handleInput(_ ctx: RpcRequestContext) throws -> [String: Any] {
        let (resolved, winInfo) = try driver.resolveWindow(ctx.targetQuery)
        ctx.targetPid = resolved.pid
        ctx.targetWindowId = winInfo.windowId
        try driver.assertNotSelfControl(target: resolved, peerPid: ctx.peerPid, guards: ctx.guards)

        guard let rawOp = ctx.params["op"] as? String, !rawOp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DriverError(.config, "ui.input requires 'op'.", data: ["field_violations": [["field": "op", "reason": "required"]]])
        }
        let op = rawOp.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if op == "release_all" {
            driver.releaseAllHeld()
            return ["ok": true, "target": resolved.toDict(), "op": op, "released": true]
        }
        let returnDiff = (ctx.params["return_diff"] as? Bool) ?? false
        let settleMs = (ctx.params["settle_ms"] as? NSNumber)?.intValue ?? 200

        // Maintain canonical lock order: focusClipboardLane -> windowQueue.
        // Arm AXObserver inside locks right before performInput so queued waits cannot taint or expire settle.
        let (resp, windowClosed): ([String: Any], Bool) = try lanes.withFocusClipboardLane {
            try self.lanes.withWindowQueue(pid: resolved.pid, windowId: winInfo.windowId) {
                let settleSession: PostActionSettleSession? = (returnDiff && settleMs > 0)
                    ? self.driver.beginPostActionSettle(target: resolved)
                    : nil
                defer { settleSession?.cancel() }

                let baseRev = self.snapshots.currentRev(pid: resolved.pid, windowId: winInfo.windowId)
                var inputParams = ctx.params
                inputParams["_window_bounds"] = winInfo.bounds.toDict()
                let outcome = try self.driver.performInput(target: resolved, op: op, params: inputParams, guards: ctx.guards, cancelFlag: ctx.isCancelled)
                if returnDiff {
                    let actedTargetQ = TargetQuery(pid: resolved.pid, windowId: resolved.windowId)
                    var extra = outcome.toDict()
                    extra["op"] = op
                    var out = self.buildPostMutationResponse(
                        resolved: resolved,
                        targetQ: actedTargetQ,
                        baseRev: baseRev > 0 ? baseRev : nil,
                        returnDiff: true,
                        settleMs: settleMs,
                        settleSession: settleSession,
                        guards: ctx.guards,
                        extra: extra
                    )
                    let closed = (out["diff_status"] as? String) == "window_closed"
                    if closed {
                        self.snapshots.removeWindow(pid: resolved.pid, windowId: winInfo.windowId)
                    }
                    let nonEmptyText = !((ctx.params["text"] as? String) ?? "").isEmpty
                    if (op == "type" || op == "paste"),
                       nonEmptyText,
                       (out["diff_status"] as? String) == "ok",
                       (out["mode"] as? String) == "diff",
                       (out["changed_count"] as? Int) == 0 {
                        out["no_change_detected"] = true
                        out["warning"] = "No Accessibility tree change was observed after '\(op)' (changed: 0)."
                        out["hint"] = "Background post_to_pid may be ignored when no editable control is focused or by unfocused non-AppKit windows. Focus an editable @eN ref with 'act --op focus', or retry with 'input --op paste' or 'act --op set_value'."
                    }
                    return (out, closed)
                }
                var out = outcome.toDict()
                out["ok"] = true
                out["target"] = resolved.toDict()
                out["op"] = op
                return (out, false)
            }
        }
        if windowClosed {
            lanes.removeWindow(pid: resolved.pid, windowId: winInfo.windowId)
        }
        return resp
    }

    private func handleWait(_ ctx: RpcRequestContext) throws -> [String: Any] {
        let rawUntil = ((ctx.params["until"] as? String) ?? "ax_change").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let until: String
        switch rawUntil {
        case "ax_change", "ax_changed": until = "ax_change"
        case "idle": until = "idle"
        case "text", "text_appears": until = "text"
        case "file_change", "file_changed": until = "file_change"
        case "human_idle": until = "human_idle"
        default:
            throw DriverError(
                .config,
                "Unsupported wait --until condition '\(rawUntil)'.",
                hint: "Valid --until values: ax_change, idle, text (requires --text), file_change (requires --watch-file <path>), human_idle."
            )
        }

        let watchFile = (ctx.params["watch_file"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let textNeedle = ctx.params["text"] as? String
        if until == "file_change" && (watchFile ?? "").isEmpty {
            throw DriverError(
                .config,
                "wait --until file_change requires --watch-file <path>.",
                hint: "Example: agent-driver wait --until file_change --watch-file /tmp/watch.txt"
            )
        }
        if until == "text" && (textNeedle ?? "").isEmpty {
            throw DriverError(
                .config,
                "wait --until text requires --text <substring>.",
                hint: "Example: agent-driver wait --app TextEdit --until text --text \"Done\""
            )
        }

        let timeoutMs = (ctx.params["timeout_ms"] as? NSNumber)?.intValue ?? 10000
        let defaultStallMs = (until == "idle") ? 5000 : 0
        let stallMs = (ctx.params["stall_ms"] as? NSNumber)?.intValue ?? defaultStallMs

        if until == "human_idle" {
            let idleMs = (ctx.params["idle_ms"] as? NSNumber)?.intValue ?? 3000
            guard idleMs >= 100 else {
                throw DriverError(.config, "wait --until human_idle requires --idle-ms >= 100.")
            }
            let start = Date()
            let deadline = start.addingTimeInterval(Double(max(100, timeoutMs)) / 1000.0)
            while true {
                if ctx.isCancelled() {
                    throw DriverError(.actionFailed, "Wait cancelled by kill_switch or daemon shutdown.")
                }
                let curIdle = driver.humanIdleMs()
                if curIdle >= idleMs {
                    let elapsed = Int(Date().timeIntervalSince(start) * 1000)
                    return [
                        "ok": true,
                        "matched": true,
                        "until": "human_idle",
                        "elapsed_ms": elapsed,
                        "events_seen": 0,
                        "human_idle_ms": curIdle,
                        "idle_threshold_ms": idleMs,
                        "last_activity_at": JsonCodec.isoNow()
                    ]
                }
                if Date() >= deadline {
                    throw DriverError(
                        .timeout,
                        "Human input remained active (human_idle_ms=\(curIdle) < \(idleMs)) after \(timeoutMs)ms.",
                        hint: "Increase --timeout-ms or lower --idle-ms.",
                        data: ["human_idle_ms": curIdle, "idle_threshold_ms": idleMs]
                    )
                }
                Thread.sleep(forTimeInterval: 0.1)
            }
        }

        let hasTarget = (ctx.params["target"] != nil)

        if until == "file_change" && !hasTarget {
            let synthetic = CanonicalTarget(bundleId: "", name: "", appPath: "", pid: 0)
            let waitRes = try driver.waitForEvent(
                target: synthetic, until: until, timeoutMs: timeoutMs, stallMs: stallMs, watchFile: watchFile, textNeedle: textNeedle, keepA11y: ctx.guards.keepA11y, cancelFlag: ctx.isCancelled
            )
            var out = waitRes.toDict()
            out["ok"] = true
            return out
        }

        let (resolved, winInfo) = try driver.resolveWindow(ctx.targetQuery)
        ctx.targetPid = resolved.pid
        ctx.targetWindowId = winInfo.windowId

        let waitRes = try driver.waitForEvent(
            target: resolved, until: until, timeoutMs: timeoutMs, stallMs: stallMs, watchFile: watchFile, textNeedle: textNeedle, keepA11y: ctx.guards.keepA11y, cancelFlag: ctx.isCancelled
        )
        var out = waitRes.toDict()
        out["ok"] = true
        out["target"] = resolved.toDict()
        out["rev"] = snapshots.currentRev(pid: resolved.pid, windowId: winInfo.windowId)
        return out
    }

    private func handleAdapterExec(_ ctx: RpcRequestContext) throws -> [String: Any] {
        guard let name = ctx.params["name"] as? String, !name.isEmpty else {
            throw DriverError(.config, "adapter.exec requires 'name'.", hint: "Run 'agent-driver adapter list' to see registered adapters.")
        }
        guard let isMutating = driver.adapterIsMutating(name) else {
            let names = driver.listAdapters().map { $0.name }.joined(separator: ", ")
            throw DriverError(.config, "Unknown adapter '\(name)'.", hint: "Registered allowlisted adapters: \(names)")
        }
        let hasTarget = (ctx.params["target"] != nil)
        if isMutating && hasTarget {
            let resolved = try driver.resolveApp(ctx.targetQuery)
            ctx.targetPid = resolved.pid
            try driver.assertNotSelfControl(target: resolved, peerPid: ctx.peerPid, guards: ctx.guards)
        }
        let args = (ctx.params["args"] as? [String: Any]) ?? [:]
        var out = try driver.executeAdapter(name: name, target: hasTarget ? ctx.targetQuery : nil, args: args, peerPid: ctx.peerPid, guards: ctx.guards)
        self.lifecycle?.persistState()
        out["ok"] = true
        out["adapter"] = name
        return out
    }

    private func handleVisionCapture(_ ctx: RpcRequestContext) throws -> [String: Any] {
        let format = try VisionValidation.normalizeFormat((ctx.params["format"] as? String) ?? "png")
        let outPath = ctx.params["output_path"] as? String
        _ = try VisionValidation.validateOutputPath(outPath, format: format, createCapturesDir: false)
        let maxDim = (ctx.params["max_dim"] as? NSNumber)?.intValue ?? 2048
        let (target, capture) = try driver.captureWindow(target: ctx.targetQuery, format: format, outputPath: outPath, maxDimension: maxDim)
        ctx.targetPid = target.pid
        ctx.targetWindowId = target.windowId
        var out = capture.toDict()
        out["ok"] = true
        out["target"] = target.toDict()
        return out
    }

    private func handleVisionOcr(_ ctx: RpcRequestContext) throws -> [String: Any] {
        let langs = (ctx.params["languages"] as? [String]) ?? ["en-US", "zh-Hans"]
        let keepImage = (ctx.params["keep_image"] as? Bool) ?? false
        let minConf = (ctx.params["min_confidence"] as? NSNumber)?.doubleValue ?? 0.35
        let query = ctx.params["query"] as? String
        let offset = max(0, (ctx.params["offset"] as? NSNumber)?.intValue ?? 0)
        let maxBlocks = max(1, (ctx.params["max_blocks"] as? NSNumber)?.intValue ?? 80)
        let maxChars = max(512, (ctx.params["max_chars"] as? NSNumber)?.intValue ?? 6800)
        try VisionValidation.validateMinConfidence(minConf)
        let (target, ocr) = try driver.ocrWindow(
            target: ctx.targetQuery,
            languages: langs,
            keepImage: keepImage,
            minConfidence: minConf,
            query: query,
            offset: offset,
            maxBlocks: maxBlocks,
            maxChars: maxChars
        )
        ctx.targetPid = target.pid
        ctx.targetWindowId = target.windowId
        var out = ocr.toDict()
        out["ok"] = true
        out["target"] = target.toDict()
        return out
    }

    private func resolveRefOrAttachFreshDiff(
        targetQuery: TargetQuery,
        pid: Int32,
        windowId: Int,
        rev: Int,
        ref: String,
        guards: GuardContext
    ) throws -> RefEntry {
        do {
            return try snapshots.resolveRef(pid: pid, windowId: windowId, expectedRev: rev, ref: ref)
        } catch let stale as DriverError where stale.errorClass == .staleRef {
            if let freshRaw = try? driver.captureRawTree(
                target: targetQuery, scope: "window", scopeHandle: nil, offset: 0,
                visitBudget: 12000, maxDepth: 64, includeBounds: false, keepA11y: guards.keepA11y
            ) {
                let diffOut = snapshots.render(
                    capture: freshRaw, wantDiff: true, baseRev: rev, scoped: false, query: nil,
                    maxNodes: 250, maxChars: 6800, maxValChars: 120, includeBounds: false
                )
                var d = stale.data
                d["rev"] = diffOut.rev
                d["base_rev"] = rev
                d["mode"] = diffOut.mode
                d["tree"] = diffOut.tree
                let msg = "Ref \(ref) is stale (requested rev \(rev); refreshed to rev \(diffOut.rev))."
                throw DriverError(.staleRef, msg, hint: "Use updated @eN refs from rev \(diffOut.rev) (\(diffOut.mode)) and retry.", data: d)
            }
            throw stale
        }
    }

    private func buildPostMutationResponse(
        resolved: CanonicalTarget,
        targetQ: TargetQuery,
        baseRev: Int?,
        returnDiff: Bool,
        settleMs: Int,
        quietMs: Int = 40,
        anchorAtWaitStart: Bool = false,
        settleSession: PostActionSettleSession? = nil,
        guards: GuardContext,
        extra: [String: Any]
    ) -> [String: Any] {
        var out: [String: Any] = ["ok": true, "action_ok": true, "target": resolved.toDict()]
        for (k, v) in extra { out[k] = v }

        guard returnDiff else {
            out["diff_status"] = "skipped"
            return out
        }

        if settleMs > 0 {
            if let session = settleSession {
                session.wait(settleMs: settleMs, quietMs: quietMs, anchorAtWaitStart: anchorAtWaitStart)
            } else {
                driver.waitPostActionSettle(target: resolved, settleMs: settleMs)
            }
        }

        do {
            let preferredScope = resolved.windowId.map { snapshots.currentScope(pid: resolved.pid, windowId: $0) } ?? "window"
            let captureScope = (preferredScope == "web") ? "web_auto" : "window"
            let raw = try driver.captureRawTree(
                target: targetQ, scope: captureScope, scopeHandle: nil, offset: 0,
                visitBudget: 12000, maxDepth: 64, includeBounds: false, keepA11y: guards.keepA11y
            )
            let effectiveScope = (captureScope == "web_auto" && raw.root.shortRole == "web") ? "web" : "window"
            let snap = snapshots.render(
                capture: raw, wantDiff: baseRev != nil, baseRev: baseRev, scoped: false, scope: effectiveScope, query: nil,
                maxNodes: 250, maxChars: 6800, maxValChars: 120, includeBounds: false
            )
            out["target"] = raw.target.toDict()
            out["diff_status"] = "ok"
            for (k, v) in snap.toDict() { out[k] = v }
        } catch let derr as DriverError where derr.errorClass == .targetNotFound {
            out["diff_status"] = "window_closed"
        } catch {
            out["diff_status"] = "error"
            out["diff_error"] = error.localizedDescription
        }
        return out
    }
}
