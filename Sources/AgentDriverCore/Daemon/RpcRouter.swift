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
    /// Set once part of a mutating request has taken effect, so a failure must not be re-executed on retry.
    public var partiallyApplied = false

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
                case .failed(let error):
                    var data = error.data
                    data["replayed"] = true
                    throw DriverError(error.errorClass, error.message, hint: error.hint, data: data)
                case .reserved:
                    reservedIdemKey = key
                }
            }
            defer {
                if let key = reservedIdemKey {
                    idempotency.release(key: key)
                }
            }

            let result: [String: Any]
            do {
                result = try route.handler(ctx)
            } catch let derr as DriverError {
                // A kill-switch or shutdown interrupts mid-operation, so treat it as partially applied too.
                if let key = reservedIdemKey, ctx.partiallyApplied || ctx.isCancelled() {
                    idempotency.putFailure(key: key, fingerprint: fingerprint, error: derr)
                    reservedIdemKey = nil
                }
                throw derr
            }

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
            let pinned = TargetQuery(pid: resolved.pid, windowId: winInfo.windowId)
            let runWindowOp: () throws -> ([String: Any], Int?) = {
                try self.lanes.withWindowQueue(pid: resolved.pid, windowId: winInfo.windowId) {
                    var (res, invWid) = try self.driver.windowOp(target: pinned, op: op, rect: rect, force: force, guards: ctx.guards)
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
        register("ui.batch", isMutating: true) { [unowned self] ctx in try self.handleBatch(ctx) }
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
        let roleList = (ctx.params["roles"] as? [String]) ?? []
        let roleSet: Set<String>? = roleList.isEmpty ? nil : Set(roleList.map { $0.lowercased() })
        let hasFilter = !((query ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) || !(roleSet ?? []).isEmpty
        let maxNodes = max(1, min((ctx.params["max_nodes"] as? NSNumber)?.intValue ?? 250, 300))
        let visitBudget = (ctx.params["visit_budget"] as? NSNumber)?.intValue ?? 12000
        let maxDepth = (ctx.params["max_depth"] as? NSNumber)?.intValue ?? 64
        let maxChars = max(512, min((ctx.params["max_chars"] as? NSNumber)?.intValue ?? 6800, 7200))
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
                resolved: resolved,
                windowInfo: winInfo,
                scope: scope,
                scopeHandle: scopeHandle,
                offset: offset,
                visitBudget: visitBudget,
                maxDepth: maxDepth,
                includeBounds: includeBounds,
                keepA11y: ctx.guards.keepA11y,
                bypassPagination: hasFilter,
                roleFilter: roleSet,
                queryFilter: query
            )
            self.lifecycle?.persistState()
            let out = self.snapshots.render(
                capture: raw,
                wantDiff: wantDiff,
                baseRev: baseRev,
                scoped: isScoped,
                scope: (scope == "web") ? "web" : "window",
                query: query,
                roles: roleSet,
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
        let returnDiffFlag = (ctx.params["return_diff"] as? Bool) ?? true
        let rawOpHint = ((ctx.params["op"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let (resolved, winInfo) = (rawOpHint == "read" || !returnDiffFlag)
            ? try driver.resolveWindowFast(ctx.targetQuery)
            : try driver.resolveWindow(ctx.targetQuery)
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
        let exitEarly = ctx.params["settle_ms"] == nil
        let needsFocusLane = (op == "click" || op == "double_click" || op == "right_click")
        let mayOpenWindow = Self.windowOpeningActOps.contains(op)

        let performAct: () throws -> [String: Any] = {
            try self.lanes.withWindowQueue(pid: resolved.pid, windowId: winInfo.windowId) {
                let entry = try self.resolveRefOrAttachFreshDiff(
                    targetQuery: TargetQuery(pid: resolved.pid, windowId: winInfo.windowId), pid: resolved.pid, windowId: winInfo.windowId, rev: rev, ref: ref, guards: ctx.guards
                )
                guard let handle = entry.handle else {
                    throw DriverError(.staleRef, "Ref \(ref) has no live platform handle.")
                }
                let windowsBefore = (returnDiff && mayOpenWindow) ? self.driver.appWindowIds(pid: resolved.pid) : nil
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
                    resolved: resolved, resolvedWinInfo: winInfo, targetQ: actedTargetQ, baseRev: rev, returnDiff: returnDiff, settleMs: settleMs, settleSession: settleSession, guards: ctx.guards, extra: ["ref": ref, "op": op], windowsBefore: windowsBefore, exitEarlyIfQuiet: exitEarly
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
        let exitEarly = ctx.params["settle_ms"] == nil
        let baseRev = wid > 0 ? snapshots.currentRev(pid: resolved.pid, windowId: wid) : 0
        let pinned = ctx.targetQuery.windowId != nil || !(ctx.targetQuery.windowTitle ?? "").isEmpty

        return try lanes.withWindowQueue(pid: resolved.pid, windowId: wid) {
            let windowsBefore = self.driver.appWindowIds(pid: resolved.pid)
            let settleSession: PostActionSettleSession? = (returnDiff && settleMs > 0)
                ? self.driver.beginPostActionSettle(target: resolved)
                : nil
            defer { settleSession?.cancel() }

            let invoked = try self.driver.invokeMenuBar(target: resolved, path: path)
            var extra: [String: Any] = ["invoked_menu": invoked]
            if returnDiff && settleMs > 0 {
                let opened = !(self.windowDelta(pid: resolved.pid, before: windowsBefore)?.opened.isEmpty ?? true)
                // Menu items dispatch asynchronously (e.g. NSDocumentController.newDocument:); never early-exit
                // on silence until either a new window is already visible or the full settleMs cap elapses.
                settleSession?.wait(settleMs: settleMs, quietMs: opened ? 40 : 120, anchorAtWaitStart: true, exitEarlyIfQuiet: opened && exitEarly)
            }
            let delta = self.windowDelta(pid: resolved.pid, before: windowsBefore)
            delta?.annotate(&extra)

            // A menu that opened exactly one window (File > New) answers with that window. Default
            // window resolution lags behind the app here, so it must be addressed by id.
            if !pinned, let opened = delta?.opened, opened.count == 1 {
                let created = resolved.withWindowId(opened[0])
                ctx.targetWindowId = opened[0]
                return self.buildPostMutationResponse(
                    resolved: created, targetQ: TargetQuery(pid: resolved.pid, windowId: opened[0]), baseRev: nil, returnDiff: returnDiff, settleMs: 0, guards: ctx.guards, extra: extra
                )
            }
            return self.buildPostMutationResponse(
                resolved: resolved, targetQ: ctx.targetQuery, baseRev: baseRev > 0 ? baseRev : nil, returnDiff: returnDiff, settleMs: 0, guards: ctx.guards, extra: extra
            )
        }
    }

    struct WindowDelta {
        let opened: [Int]
        let closed: [Int]

        func annotate(_ out: inout [String: Any]) {
            if !opened.isEmpty { out["windows_opened"] = opened }
            if !closed.isEmpty { out["windows_closed"] = closed }
        }
    }

    /// `nil` when either observation is unavailable; an unreadable app is never treated as "no windows".
    private func windowDelta(pid: Int32, before: Set<Int>?) -> WindowDelta? {
        guard let before = before, let after = driver.appWindowIds(pid: pid) else { return nil }
        return WindowDelta(opened: after.subtracting(before).sorted(), closed: before.subtracting(after).sorted())
    }

    private static let windowOpeningActOps: Set<String> = ["press", "click", "double_click", "right_click", "confirm", "select", "toggle", "show_menu"]
    private static let windowOpeningInputOps: Set<String> = ["hotkey", "key_press", "click_xy"]

    private static func isMutatingBatchStep(_ step: [String: Any]) -> Bool {
        switch ((step["cmd"] as? String) ?? "").lowercased() {
        case "act":
            return ((step["op"] as? String) ?? "").lowercased() != "read"
        case "input", "menu", "window":
            return true
        default:
            return false
        }
    }

    /// `node.value` is already `[REDACTED]` for secure fields.
    private static func copyReadValue(_ node: [String: Any], into item: inout [String: Any]) {
        item["value_length"] = node["value_length"] ?? 0
        if let value = node["value"] as? String {
            item["value"] = SnapshotEngine.truncateText(value, limit: 2000)
        }
        if (node["redacted"] as? Bool) == true { item["redacted"] = true }
    }

    private func handleInput(_ ctx: RpcRequestContext) throws -> [String: Any] {
        let returnDiffHint = (ctx.params["return_diff"] as? Bool) ?? false
        let (resolved, winInfo) = returnDiffHint
            ? try driver.resolveWindow(ctx.targetQuery)
            : try driver.resolveWindowFast(ctx.targetQuery)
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
        let explicitSettleMs = (ctx.params["settle_ms"] as? NSNumber)?.intValue
        // `paste` already performs event-driven AXValueChanged settlement synchronously before restoring
        // clipboard & focus; avoid a redundant outer 200ms post-focus-restore settle unless caller opted in.
        let settleMs = explicitSettleMs ?? (op == "paste" ? 0 : 200)

        // Maintain canonical lock order: focusClipboardLane -> windowQueue.
        // Arm AXObserver inside locks right before performInput so queued waits cannot taint or expire settle.
        let (resp, windowClosed): ([String: Any], Bool) = try lanes.withFocusClipboardLane {
            try self.lanes.withWindowQueue(pid: resolved.pid, windowId: winInfo.windowId) {
                let settleSession: PostActionSettleSession? = (returnDiff && settleMs > 0)
                    ? self.driver.beginPostActionSettle(target: resolved)
                    : nil
                defer { settleSession?.cancel() }

                let baseRev = self.snapshots.currentRev(pid: resolved.pid, windowId: winInfo.windowId)
                let windowsBefore = (returnDiff && Self.windowOpeningInputOps.contains(op)) ? self.driver.appWindowIds(pid: resolved.pid) : nil
                var inputParams = ctx.params
                inputParams["_window_bounds"] = winInfo.bounds.toDict()
                let outcome = try self.driver.performInput(target: resolved, op: op, params: inputParams, guards: ctx.guards, cancelFlag: ctx.isCancelled)
                if ["key_down", "key_up", "mouse_down", "mouse_up"].contains(op) {
                    self.lifecycle?.persistState()
                }
                if returnDiff {
                    let actedTargetQ = TargetQuery(pid: resolved.pid, windowId: resolved.windowId)
                    var extra = outcome.toDict()
                    extra["op"] = op
                    var out = self.buildPostMutationResponse(
                        resolved: resolved,
                        resolvedWinInfo: winInfo,
                        targetQ: actedTargetQ,
                        baseRev: baseRev > 0 ? baseRev : nil,
                        returnDiff: true,
                        settleMs: settleMs,
                        settleSession: settleSession,
                        guards: ctx.guards,
                        extra: extra,
                        windowsBefore: windowsBefore,
                        exitEarlyIfQuiet: ctx.params["settle_ms"] == nil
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

    private func handleBatch(_ ctx: RpcRequestContext) throws -> [String: Any] {
        guard let rawSteps = ctx.params["steps"] as? [Any], !rawSteps.isEmpty else {
            throw DriverError(.config, "ui.batch requires non-empty 'steps' array (1..20 items).")
        }
        guard rawSteps.count <= 20 else {
            throw DriverError(.config, "ui.batch supports at most 20 steps per call (got \(rawSteps.count)).")
        }

        let topRev = (ctx.params["rev"] as? NSNumber)?.intValue
        let returnDiff = (ctx.params["return_diff"] as? Bool) ?? true
        let settleMs = (ctx.params["settle_ms"] as? NSNumber)?.intValue ?? 200
        let batchQuery = ctx.params["query"] as? String
        let batchRoleList = (ctx.params["roles"] as? [String]) ?? []
        let batchRoleSet: Set<String>? = batchRoleList.isEmpty ? nil : Set(batchRoleList.map { $0.lowercased() })

        var steps: [[String: Any]] = []
        steps.reserveCapacity(rawSteps.count)
        var needsFocusLane = false
        var lastMutatingIdx = -1
        var firstStepCmd = ""

        for (idx, item) in rawSteps.enumerated() {
            guard let step = item as? [String: Any],
                  let rawCmd = step["cmd"] as? String else {
                throw DriverError(
                    .config,
                    "Batch step \(idx) must be a JSON object with string 'cmd'.",
                    hint: "Example: [{\"cmd\":\"act\",\"ref\":\"@e1\",\"op\":\"press\"}]"
                )
            }
            let cmd = rawCmd.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if idx == 0 { firstStepCmd = cmd }
            switch cmd {
            case "act":
                let refStr = (step["ref"] as? String) ?? ""
                let matchDict = step["match"] as? [String: Any]
                if !refStr.isEmpty {
                    guard topRev != nil else {
                        throw DriverError(.config, "Batch step \(idx) uses 'ref', which requires top-level --rev <N> (or use late-binding 'match').")
                    }
                } else if let m = matchDict {
                    let hasRole = !((m["role"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    let hasLabel = !((m["label"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    let hasQuery = !((m["query"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    guard hasRole || hasLabel || hasQuery else {
                        throw DriverError(.config, "Batch step \(idx) (act match) requires at least one of 'role', 'label', or 'query'.")
                    }
                } else {
                    throw DriverError(.config, "Batch step \(idx) (act) requires either 'ref' (e.g. '@e1') or 'match' (e.g. {\"role\":\"btn\",\"label\":\"Delete\"}).")
                }
                let op = ((step["op"] as? String) ?? ((step["value"] != nil) ? "set_value" : "press"))
                    .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if op == "click" || op == "double_click" || op == "right_click" {
                    needsFocusLane = true
                }
                if op != "read" { lastMutatingIdx = idx }
            case "input":
                let op = ((step["op"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !op.isEmpty, op != "release_all" else {
                    throw DriverError(.config, "Batch step \(idx) (input) requires valid 'op' (e.g. type|paste|hotkey|key_press|click_xy).")
                }
                needsFocusLane = true
                lastMutatingIdx = idx
            case "menu":
                guard let path = step["path"] as? [String], !path.isEmpty else {
                    throw DriverError(.config, "Batch step \(idx) (menu) requires non-empty 'path' string array.", hint: "Example: {\"cmd\":\"menu\",\"path\":[\"File\",\"New\"]}")
                }
                lastMutatingIdx = idx
            case "window":
                let op = ((step["op"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard ["focus", "raise", "move", "resize", "minimize", "unminimize", "close"].contains(op) else {
                    throw DriverError(.config, "Batch step \(idx) (window) requires valid 'op' (focus|raise|move|resize|minimize|unminimize|close).", hint: "Example: {\"cmd\":\"window\",\"op\":\"close\"}")
                }
                if op == "focus" { needsFocusLane = true }
                lastMutatingIdx = idx
            case "wait":
                let until = ((step["until"] as? String) ?? "ax_change").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard ["ax_change", "ax_changed", "idle", "text", "text_appears", "human_idle"].contains(until) else {
                    throw DriverError(.config, "Batch step \(idx) (wait) unsupported until='\(until)'.")
                }
                if (until == "text" || until == "text_appears") && ((step["text"] as? String) ?? "").isEmpty {
                    throw DriverError(.config, "Batch step \(idx) (wait text) requires non-empty 'text'.")
                }
            case "sleep":
                guard let ms = (step["ms"] as? NSNumber)?.intValue, (10...2000).contains(ms) else {
                    throw DriverError(.config, "Batch step \(idx) (sleep) requires integer 'ms' in 10..2000.")
                }
            default:
                throw DriverError(.config, "Batch step \(idx) unsupported cmd='\(cmd)'. Allowed: act|input|menu|window|wait|sleep.")
            }
            steps.append(step)
        }

        let initialWin = try? driver.resolveWindow(ctx.targetQuery)
        let resolved: CanonicalTarget
        let winInfo: WindowInfo?
        if let pair = initialWin {
            resolved = pair.0
            winInfo = pair.1
        } else if firstStepCmd == "menu" {
            // Allow 0-window apps to open a document first via `menu` (e.g. File > New -> type -> window close).
            resolved = try driver.resolveApp(ctx.targetQuery)
            winInfo = nil
        } else {
            let pair = try driver.resolveWindow(ctx.targetQuery)
            resolved = pair.0
            winInfo = pair.1
        }
        let initialWid = winInfo?.windowId ?? 0
        ctx.targetPid = resolved.pid
        ctx.targetWindowId = initialWid > 0 ? initialWid : nil
        try driver.assertNotSelfControl(target: resolved, peerPid: ctx.peerPid, guards: ctx.guards)

        let runBatch: () throws -> ([String: Any], Int?) = {
            try self.lanes.withWindowQueue(pid: resolved.pid, windowId: initialWid) {
                var activeResolved = resolved
                var activeWinInfo = winInfo
                let baseRev = topRev ?? (initialWid > 0 ? self.snapshots.currentRev(pid: resolved.pid, windowId: initialWid) : 0)
                var stepResults: [[String: Any]] = []
                stepResults.reserveCapacity(steps.count)
                var finalSettleSession: PostActionSettleSession? = nil
                var closedWid: Int? = nil
                let batchWindowsBefore = returnDiff ? self.driver.appWindowIds(pid: resolved.pid) : nil
                defer { finalSettleSession?.cancel() }

                // Per-step restores cannot work: later steps see the target as "previous" app. Restore once, at the end.
                let priorFrontPid = needsFocusLane ? self.driver.frontmostPid() : nil
                let keepFocusOnTarget = steps.contains { step in
                    (step["restore_focus"] as? Bool) == false
                        || (((step["cmd"] as? String) ?? "").lowercased() == "window" && ((step["op"] as? String) ?? "").lowercased() == "focus")
                }
                defer {
                    if let prior = priorFrontPid, prior != resolved.pid, !keepFocusOnTarget, self.driver.frontmostPid() == resolved.pid {
                        self.driver.activate(pid: prior)
                    }
                }

                for (idx, step) in steps.enumerated() {
                    if ctx.isCancelled() {
                        throw DriverError(
                            .actionFailed,
                            "Batch cancelled by kill_switch or daemon shutdown at step \(idx).",
                            data: ["failed_step": idx, "completed_steps": idx]
                        )
                    }
                    if Self.isMutatingBatchStep(step) && self.driver.isScreenLocked() {
                        throw DriverError(
                            .screenLocked,
                            "macOS screen was locked during the batch; remaining steps were not run.",
                            data: ["failed_step": idx, "completed_steps": idx, "step_results": stepResults]
                        )
                    }
                    if returnDiff && settleMs > 0 && idx == lastMutatingIdx {
                        finalSettleSession = self.driver.beginPostActionSettle(target: activeResolved)
                    }
                    let cmd = ((step["cmd"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    do {
                        switch cmd {
                        case "act":
                            guard let aw = activeWinInfo else {
                                throw DriverError(.targetNotFound, "No active window available for 'act' step.")
                            }
                            let op = ((step["op"] as? String) ?? ((step["value"] != nil) ? "set_value" : "press"))
                                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                            if let matchDict = step["match"] as? [String: Any] {
                                let matchTimeoutMs = max(0, min((step["timeout_ms"] as? NSNumber)?.intValue ?? 1000, 60000))
                                let matched = try self.waitForLateBoundMatch(
                                    resolved: activeResolved, winInfo: aw, match: matchDict, guards: ctx.guards,
                                    timeoutMs: matchTimeoutMs, isCancelled: ctx.isCancelled
                                )
                                guard let handle = matched.platformHandle else {
                                    throw DriverError(.targetNotFound, "Matched element '\(matched.label)' has no live platform handle.")
                                }
                                if op == "read" {
                                    let nodeDict = try self.driver.readSemanticNode(target: activeResolved, handle: handle, expectedRole: matched.shortRole)
                                    var item: [String: Any] = ["step": idx, "cmd": "act", "op": "read", "matched_role": matched.shortRole, "matched_label": matched.label, "ok": true]
                                    Self.copyReadValue(nodeDict, into: &item)
                                    stepResults.append(item)
                                } else {
                                    _ = try self.driver.performSemanticAction(
                                        target: activeResolved,
                                        handle: handle,
                                        expectedRole: matched.shortRole,
                                        expectedLabel: matched.label,
                                        op: op,
                                        value: step["value"] as? String,
                                        guards: ctx.guards
                                    )
                                    stepResults.append(["step": idx, "cmd": "act", "op": op, "matched_role": matched.shortRole, "matched_label": matched.label, "ok": true])
                                }
                            } else {
                                let rev = topRev!
                                let ref = (step["ref"] as? String) ?? ""
                                let entry = try self.resolveRefOrAttachFreshDiff(
                                    targetQuery: TargetQuery(pid: activeResolved.pid, windowId: aw.windowId), pid: activeResolved.pid, windowId: aw.windowId, rev: rev, ref: ref, guards: ctx.guards
                                )
                                guard let handle = entry.handle else {
                                    throw DriverError(.staleRef, "Ref \(ref) has no live platform handle.")
                                }
                                if op == "read" {
                                    let nodeDict = try self.driver.readSemanticNode(target: activeResolved, handle: handle, expectedRole: entry.shortRole)
                                    var item: [String: Any] = ["step": idx, "cmd": "act", "op": "read", "ref": ref, "ok": true]
                                    Self.copyReadValue(nodeDict, into: &item)
                                    stepResults.append(item)
                                } else {
                                    _ = try self.driver.performSemanticAction(
                                        target: activeResolved,
                                        handle: handle,
                                        expectedRole: entry.shortRole,
                                        expectedLabel: entry.label,
                                        op: op,
                                        value: step["value"] as? String,
                                        guards: ctx.guards
                                    )
                                    stepResults.append(["step": idx, "cmd": "act", "op": op, "ref": ref, "ok": true])
                                }
                            }
                        case "input":
                            guard let aw = activeWinInfo else {
                                throw DriverError(.targetNotFound, "No active window available for 'input' step.")
                            }
                            let op = ((step["op"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                            var inputParams = step
                            inputParams["restore_focus"] = (step["restore_focus"] as? Bool) ?? false
                            inputParams["allow_focus_fallback"] = (step["allow_focus_fallback"] as? Bool) ?? true
                            inputParams["_window_bounds"] = aw.bounds.toDict()
                            let outcome = try self.driver.performInput(
                                target: activeResolved, op: op, params: inputParams, guards: ctx.guards, cancelFlag: ctx.isCancelled
                            )
                            stepResults.append(["step": idx, "cmd": "input", "op": op, "ok": true, "method_used": outcome.methodUsed])
                        case "menu":
                            let path = (step["path"] as? [String]) ?? []
                            let isLastStep = idx == steps.count - 1
                            let pinned = ctx.targetQuery.windowId != nil && activeWinInfo != nil
                            let windowsBefore = self.driver.appWindowIds(pid: activeResolved.pid)
                            let menuSettle: PostActionSettleSession? = isLastStep
                                ? nil
                                : self.driver.beginPostActionSettle(target: activeResolved)
                            defer { menuSettle?.cancel() }
                            let invoked = try self.driver.invokeMenuBar(target: activeResolved, path: path)
                            menuSettle?.wait(settleMs: 350, quietMs: 80, anchorAtWaitStart: true, exitEarlyIfQuiet: false)
                            // Unless the caller pinned --window-id, later steps follow the window this menu created,
                            // wherever it sits in the z-order.
                            if !pinned {
                                let grace = (activeWinInfo == nil || self.driver.opensWindowsAsynchronously(activeResolved)) ? 0.5 : 0
                                let deadline = Date().addingTimeInterval(grace)
                                var createdId: Int? = nil
                                repeat {
                                    if let opened = self.windowDelta(pid: activeResolved.pid, before: windowsBefore)?.opened, opened.count == 1 {
                                        createdId = opened[0]
                                        break
                                    }
                                    if Date() >= deadline { break }
                                    Thread.sleep(forTimeInterval: 0.03)
                                } while true
                                if let wid = createdId,
                                   let (_, info) = try? self.driver.resolveWindow(TargetQuery(pid: activeResolved.pid, windowId: wid)),
                                   info.windowId == wid {
                                    activeResolved = activeResolved.withWindowId(wid, title: info.title)
                                    activeWinInfo = info
                                    ctx.targetWindowId = wid
                                }
                            }
                            var resItem: [String: Any] = ["step": idx, "cmd": "menu", "invoked_menu": invoked, "ok": true]
                            if let wid = activeResolved.windowId { resItem["window_id"] = wid }
                            stepResults.append(resItem)
                        case "window":
                            guard let aw = activeWinInfo else {
                                throw DriverError(.targetNotFound, "No active window available for 'window' step.")
                            }
                            let op = ((step["op"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                            let force = (step["force"] as? Bool) ?? false
                            let rect = RectDTO.fromDict(step["rect"] as? [String: Any])
                            let winTargetQ = TargetQuery(pid: activeResolved.pid, windowId: aw.windowId)
                            let (winRes, invalidatedWid) = try self.driver.windowOp(
                                target: winTargetQ, op: op, rect: rect, force: force, guards: ctx.guards
                            )
                            if let inv = invalidatedWid {
                                self.snapshots.invalidateWindow(pid: activeResolved.pid, windowId: inv)
                            }
                            var resItem: [String: Any] = ["step": idx, "cmd": "window", "op": op, "ok": true]
                            if let cs = winRes["close_status"] as? String { resItem["close_status"] = cs }
                            stepResults.append(resItem)
                            if op == "close" && (winRes["close_status"] as? String) == "closed" {
                                // Safety short-circuit: never execute trailing steps against a closed or unrelated window.
                                self.snapshots.removeWindow(pid: activeResolved.pid, windowId: aw.windowId)
                                closedWid = aw.windowId
                                var shortOut: [String: Any] = [
                                    "ok": true,
                                    "action_ok": true,
                                    "target": activeResolved.toDict(),
                                    "diff_status": "window_closed",
                                    "completed_steps": idx + 1,
                                    "step_results": stepResults
                                ]
                                if idx < steps.count - 1 { shortOut["short_circuited"] = true }
                                return (shortOut, closedWid)
                            }
                        case "wait":
                            let rawUntil = ((step["until"] as? String) ?? "ax_change").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                            let timeoutMs = max(100, min((step["timeout_ms"] as? NSNumber)?.intValue ?? 10000, 60000))
                            if rawUntil == "human_idle" {
                                let idleMs = max(100, (step["idle_ms"] as? NSNumber)?.intValue ?? 3000)
                                try self.driver.waitForHumanIdle(thresholdMs: idleMs, maxWaitMs: timeoutMs, ignore: false)
                                stepResults.append(["step": idx, "cmd": "wait", "until": "human_idle", "ok": true])
                            } else {
                                let normUntil = (rawUntil == "ax_changed") ? "ax_change" : ((rawUntil == "text_appears") ? "text" : rawUntil)
                                let stallMs = (step["stall_ms"] as? NSNumber)?.intValue ?? 0
                                let idleMs = (step["idle_ms"] as? NSNumber)?.intValue
                                let waitRes = try self.driver.waitForEvent(
                                    target: activeResolved,
                                    until: normUntil,
                                    timeoutMs: timeoutMs,
                                    stallMs: stallMs,
                                    idleMs: idleMs,
                                    watchFile: nil,
                                    textNeedle: step["text"] as? String,
                                    keepA11y: ctx.guards.keepA11y,
                                    cancelFlag: ctx.isCancelled
                                )
                                stepResults.append(["step": idx, "cmd": "wait", "until": waitRes.until, "ok": true, "elapsed_ms": waitRes.elapsedMs])
                            }
                        case "sleep":
                            let ms = (step["ms"] as? NSNumber)?.intValue ?? 100
                            let deadline = Date().addingTimeInterval(Double(ms) / 1000.0)
                            while Date() < deadline {
                                if ctx.isCancelled() {
                                    throw DriverError(.actionFailed, "Batch sleep cancelled at step \(idx).")
                                }
                                Thread.sleep(forTimeInterval: min(0.02, max(0.0, deadline.timeIntervalSinceNow)))
                            }
                            stepResults.append(["step": idx, "cmd": "sleep", "ms": ms, "ok": true])
                        default:
                            break
                        }
                        if Self.isMutatingBatchStep(step) {
                            ctx.partiallyApplied = true
                        }
                    } catch let derr as DriverError {
                        var data = derr.data
                        data["failed_step"] = idx
                        data["completed_steps"] = idx
                        data["step_results"] = stepResults
                        throw DriverError(derr.errorClass, "Batch failed at step \(idx) (\(cmd)): \(derr.message)", hint: derr.hint, data: data)
                    }
                }

                var extra: [String: Any] = [
                    "completed_steps": steps.count,
                    "step_results": stepResults
                ]
                self.windowDelta(pid: activeResolved.pid, before: batchWindowsBefore)?.annotate(&extra)
                let sameWindow = (activeResolved.windowId ?? 0) == initialWid
                let out = self.buildPostMutationResponse(
                    resolved: activeResolved,
                    resolvedWinInfo: activeWinInfo,
                    targetQ: TargetQuery(pid: activeResolved.pid, windowId: activeResolved.windowId),
                    baseRev: (sameWindow && baseRev > 0) ? baseRev : nil,
                    returnDiff: returnDiff,
                    settleMs: settleMs,
                    anchorAtWaitStart: !sameWindow,
                    settleSession: finalSettleSession,
                    query: batchQuery,
                    roles: batchRoleSet,
                    guards: ctx.guards,
                    extra: extra,
                    exitEarlyIfQuiet: ctx.params["settle_ms"] == nil
                )
                let closed = (out["diff_status"] as? String) == "window_closed"
                if closed, let wid = activeWinInfo?.windowId {
                    self.snapshots.removeWindow(pid: activeResolved.pid, windowId: wid)
                    closedWid = wid
                }
                return (out, closedWid)
            }
        }

        let (resp, closedWid) = needsFocusLane
            ? try lanes.withFocusClipboardLane(runBatch)
            : try runBatch()
        if let wid = closedWid {
            lanes.removeWindow(pid: resolved.pid, windowId: wid)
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
        case "window", "window_opened": until = "window"
        default:
            throw DriverError(
                .config,
                "Unsupported wait --until condition '\(rawUntil)'.",
                hint: "Valid --until values: ax_change, idle, text (requires --text), file_change (requires --watch-file <path>), human_idle, window."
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
        let stallMs = (ctx.params["stall_ms"] as? NSNumber)?.intValue ?? 0
        let explicitIdleMs = (ctx.params["idle_ms"] as? NSNumber)?.intValue
        let returnDiff = (ctx.params["return_diff"] as? Bool) ?? false
        let waitQuery = ctx.params["query"] as? String
        let waitRoleList = (ctx.params["roles"] as? [String]) ?? []
        let waitRoleSet: Set<String>? = waitRoleList.isEmpty ? nil : Set(waitRoleList.map { $0.lowercased() })

        if until == "idle", let im = explicitIdleMs, im < 100 {
            throw DriverError(.config, "wait --until idle requires --idle-ms >= 100.")
        }

        if until == "human_idle" {
            let idleMs = explicitIdleMs ?? 3000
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
                    var out: [String: Any] = [
                        "ok": true,
                        "matched": true,
                        "until": "human_idle",
                        "elapsed_ms": elapsed,
                        "events_seen": 0,
                        "human_idle_ms": curIdle,
                        "idle_threshold_ms": idleMs,
                        "last_activity_at": JsonCodec.isoNow()
                    ]
                    if returnDiff && ctx.params["target"] != nil,
                       let (resolved, winInfo) = try? driver.resolveWindow(ctx.targetQuery) {
                        let baseRev = snapshots.currentRev(pid: resolved.pid, windowId: winInfo.windowId)
                        let diffOut = try lanes.withWindowQueue(pid: resolved.pid, windowId: winInfo.windowId) {
                            self.buildPostMutationResponse(
                                resolved: resolved,
                                resolvedWinInfo: winInfo,
                                targetQ: TargetQuery(pid: resolved.pid, windowId: winInfo.windowId),
                                baseRev: baseRev > 0 ? baseRev : nil,
                                returnDiff: true,
                                settleMs: 0,
                                query: waitQuery,
                                roles: waitRoleSet,
                                guards: ctx.guards,
                                extra: [:]
                            )
                        }
                        for (k, v) in diffOut where k != "action_ok" && out[k] == nil { out[k] = v }
                        if let freshRev = diffOut["rev"] { out["rev"] = freshRev }
                    }
                    return out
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

        if until == "window" {
            let app = try driver.resolveApp(ctx.targetQuery)
            ctx.targetPid = app.pid
            let preIds = driver.appWindowIds(pid: app.pid) ?? Set((try? driver.listWindows(target: TargetQuery(pid: app.pid)))?.map { $0.windowId } ?? [])
            let start = Date()
            let deadline = start.addingTimeInterval(Double(max(100, timeoutMs)) / 1000.0)
            while true {
                if ctx.isCancelled() {
                    throw DriverError(.actionFailed, "Wait cancelled by kill_switch or daemon shutdown.")
                }
                let curIds = driver.appWindowIds(pid: app.pid) ?? Set((try? driver.listWindows(target: TargetQuery(pid: app.pid)))?.map { $0.windowId } ?? [])
                let opened = curIds.subtracting(preIds).sorted()
                if let newWid = opened.first {
                    let elapsed = Int(Date().timeIntervalSince(start) * 1000)
                    let resolvedNew = app.withWindowId(newWid)
                    var out: [String: Any] = [
                        "ok": true,
                        "matched": true,
                        "until": "window_opened",
                        "elapsed_ms": elapsed,
                        "events_seen": opened.count,
                        "window_id": newWid,
                        "windows_opened": opened,
                        "target": resolvedNew.toDict(),
                        "last_activity_at": JsonCodec.isoNow()
                    ]
                    if returnDiff {
                        let diffOut = try lanes.withWindowQueue(pid: app.pid, windowId: newWid) {
                            self.buildPostMutationResponse(
                                resolved: resolvedNew,
                                targetQ: TargetQuery(pid: app.pid, windowId: newWid),
                                baseRev: nil,
                                returnDiff: true,
                                settleMs: 0,
                                query: waitQuery,
                                roles: waitRoleSet,
                                guards: ctx.guards,
                                extra: [:]
                            )
                        }
                        for (k, v) in diffOut where k != "action_ok" && out[k] == nil { out[k] = v }
                        if let freshRev = diffOut["rev"] { out["rev"] = freshRev }
                        if let freshTarget = diffOut["target"] { out["target"] = freshTarget }
                    }
                    return out
                }
                if Date() >= deadline {
                    throw DriverError(.timeout, "Timed out waiting for a new window in '\(app.name)' after \(timeoutMs)ms.")
                }
                let remainingMs = max(20, min(150, Int(deadline.timeIntervalSinceNow * 1000.0)))
                if let s = driver.beginPostActionSettle(target: app) {
                    s.wait(settleMs: remainingMs, quietMs: 20, anchorAtWaitStart: false)
                } else {
                    Thread.sleep(forTimeInterval: 0.03)
                }
            }
        }

        let hasTarget = (ctx.params["target"] != nil)

        if until == "file_change" && !hasTarget {
            let synthetic = CanonicalTarget(bundleId: "", name: "", appPath: "", pid: 0)
            let waitRes = try driver.waitForEvent(
                target: synthetic, until: until, timeoutMs: timeoutMs, stallMs: stallMs, idleMs: explicitIdleMs, watchFile: watchFile, textNeedle: textNeedle, keepA11y: ctx.guards.keepA11y, cancelFlag: ctx.isCancelled
            )
            var out = waitRes.toDict()
            out["ok"] = true
            return out
        }

        let (resolved, winInfo) = try driver.resolveWindow(ctx.targetQuery)
        ctx.targetPid = resolved.pid
        ctx.targetWindowId = winInfo.windowId

        let waitRes = try driver.waitForEvent(
            target: resolved, until: until, timeoutMs: timeoutMs, stallMs: stallMs, idleMs: explicitIdleMs, watchFile: watchFile, textNeedle: textNeedle, keepA11y: ctx.guards.keepA11y, cancelFlag: ctx.isCancelled
        )
        var out = waitRes.toDict()
        out["ok"] = true
        out["target"] = resolved.toDict()
        if returnDiff {
            let baseRev = snapshots.currentRev(pid: resolved.pid, windowId: winInfo.windowId)
            let diffOut = try lanes.withWindowQueue(pid: resolved.pid, windowId: winInfo.windowId) {
                self.buildPostMutationResponse(
                    resolved: resolved,
                    resolvedWinInfo: winInfo,
                    targetQ: TargetQuery(pid: resolved.pid, windowId: winInfo.windowId),
                    baseRev: baseRev > 0 ? baseRev : nil,
                    returnDiff: true,
                    settleMs: 0,
                    query: waitQuery,
                    roles: waitRoleSet,
                    guards: ctx.guards,
                    extra: [:]
                )
            }
            for (k, v) in diffOut where k != "action_ok" && out[k] == nil {
                out[k] = v
            }
            if let freshRev = diffOut["rev"] { out["rev"] = freshRev }
            if let freshTarget = diffOut["target"] { out["target"] = freshTarget }
        } else {
            out["rev"] = snapshots.currentRev(pid: resolved.pid, windowId: winInfo.windowId)
        }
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
        let includeBlocks = (ctx.params["include_blocks"] as? Bool) ?? true
        let fast = (ctx.params["fast"] as? Bool) ?? false
        try VisionValidation.validateMinConfidence(minConf)
        let (target, ocr) = try driver.ocrWindow(
            target: ctx.targetQuery,
            languages: langs,
            keepImage: keepImage,
            minConfidence: minConf,
            query: query,
            offset: offset,
            maxBlocks: maxBlocks,
            maxChars: maxChars,
            includeBlocks: includeBlocks,
            fast: fast
        )
        ctx.targetPid = target.pid
        ctx.targetWindowId = target.windowId
        var out = ocr.toDict(includeBlocks: includeBlocks)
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

    /// Strictly unique (`count == 1`) late-binding semantic locator used inside `ui.batch` steps so
    /// newly spawned controls (e.g. Save/Delete modal sheets) can be acted on without an extra LLM turn.
    /// Zero matches are retried until `timeoutMs`; ambiguity fails immediately.
    private func waitForLateBoundMatch(
        resolved: CanonicalTarget,
        winInfo: WindowInfo,
        match: [String: Any],
        guards: GuardContext,
        timeoutMs: Int,
        isCancelled: () -> Bool
    ) throws -> SemanticNode {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000.0)
        while true {
            do {
                return try resolveLateBoundMatch(resolved: resolved, winInfo: winInfo, match: match, guards: guards)
            } catch let error as DriverError where error.errorClass == .targetNotFound {
                if Date() >= deadline || isCancelled() { throw error }
            }
            Thread.sleep(forTimeInterval: 0.04)
        }
    }

    private func resolveLateBoundMatch(
        resolved: CanonicalTarget,
        winInfo: WindowInfo,
        match: [String: Any],
        guards: GuardContext
    ) throws -> SemanticNode {
        let rawRole = (match["role"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let roleSet: Set<String>? = {
            let parts = rawRole.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            return parts.isEmpty ? nil : Set(parts)
        }()
        let label = (match["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let query = (match["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let contains = (match["contains"] as? Bool) ?? false
        let inSheet = (match["in_sheet"] as? Bool) ?? false

        let raw = try driver.captureRawTree(
            resolved: resolved,
            windowInfo: winInfo,
            scope: inSheet ? "sheet" : "window",
            scopeHandle: nil,
            offset: 0,
            visitBudget: 12000,
            maxDepth: 64,
            includeBounds: false,
            keepA11y: guards.keepA11y,
            bypassPagination: true,
            roleFilter: roleSet,
            queryFilter: !label.isEmpty ? label : (!query.isEmpty ? query : nil)
        )

        let labelLower = label.lowercased()
        let queryLower = query.lowercased()
        var matches: [SemanticNode] = []
        func walk(_ node: SemanticNode) {
            if node.platformHandle != nil {
                var ok = true
                if let rs = roleSet, !rs.contains(node.shortRole.lowercased()) { ok = false }
                if ok && !label.isEmpty {
                    if contains {
                        let hitLabel = node.label.lowercased().contains(labelLower)
                        let hitVal = (node.value?.lowercased().contains(labelLower) ?? false)
                        if !hitLabel && !hitVal { ok = false }
                    } else if node.label.caseInsensitiveCompare(label) != .orderedSame {
                        ok = false
                    }
                }
                if ok && !query.isEmpty {
                    let hitLabel = node.label.lowercased().contains(queryLower)
                    let hitVal = (node.value?.lowercased().contains(queryLower) ?? false)
                    if !hitLabel && !hitVal { ok = false }
                }
                if ok { matches.append(node) }
            }
            for c in node.children { walk(c) }
        }
        walk(raw.root)

        let desc = "role='\(rawRole)' label='\(label)' query='\(query)' in_sheet=\(inSheet)"
        if matches.isEmpty {
            throw DriverError(
                .targetNotFound,
                "Batch match found 0 elements for \(desc).",
                hint: "Run 'snapshot' to inspect available controls before retrying."
            )
        }
        if matches.count > 1 {
            let cands: [[String: Any]] = matches.prefix(8).map { ["role": $0.shortRole, "label": $0.label] }
            throw DriverError(
                .ambiguous,
                "Batch match was ambiguous (\(matches.count) elements matched \(desc)); refusing to guess.",
                hint: "Tighten match with exact 'label', 'role', or 'in_sheet': true.",
                data: ["candidates": cands]
            )
        }
        return matches[0]
    }

    private func buildPostMutationResponse(
        resolved: CanonicalTarget,
        resolvedWinInfo: WindowInfo? = nil,
        targetQ: TargetQuery,
        baseRev: Int?,
        returnDiff: Bool,
        settleMs: Int,
        quietMs: Int = 40,
        anchorAtWaitStart: Bool = false,
        settleSession: PostActionSettleSession? = nil,
        query: String? = nil,
        roles: Set<String>? = nil,
        guards: GuardContext,
        extra: [String: Any],
        windowsBefore: Set<Int>? = nil,
        exitEarlyIfQuiet: Bool = false
    ) -> [String: Any] {
        var out: [String: Any] = ["ok": true, "action_ok": true, "target": resolved.toDict()]
        for (k, v) in extra { out[k] = v }

        guard returnDiff else {
            out["diff_status"] = "skipped"
            return out
        }

        if settleMs > 0 {
            if let session = settleSession {
                session.wait(settleMs: settleMs, quietMs: quietMs, anchorAtWaitStart: anchorAtWaitStart, exitEarlyIfQuiet: exitEarlyIfQuiet)
            } else {
                driver.waitPostActionSettle(target: resolved, settleMs: settleMs)
            }
        }

        // Report, but never silently switch to, windows an action opened: the caller chose its target.
        if let pid = resolved.pid > 0 ? resolved.pid : nil, let delta = windowDelta(pid: pid, before: windowsBefore) {
            delta.annotate(&out)
            if !delta.opened.isEmpty && out["hint"] == nil {
                out["hint"] = "A new window opened; pass --window-id \(delta.opened[0]) to act on it."
            }
        }

        do {
            let preferredScope = resolved.windowId.map { snapshots.currentScope(pid: resolved.pid, windowId: $0) } ?? "window"
            let captureScope = (preferredScope == "web") ? "web_auto" : "window"
            let hasFilter = !((query ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) || !(roles ?? []).isEmpty
            let raw: RawTreeCapture
            if let wi = resolvedWinInfo {
                raw = try driver.captureRawTree(
                    resolved: resolved,
                    windowInfo: wi,
                    scope: captureScope,
                    scopeHandle: nil,
                    offset: 0,
                    visitBudget: 12000,
                    maxDepth: 64,
                    includeBounds: false,
                    keepA11y: guards.keepA11y,
                    bypassPagination: hasFilter,
                    roleFilter: roles,
                    queryFilter: query
                )
            } else {
                raw = try driver.captureRawTree(
                    target: targetQ, scope: captureScope, scopeHandle: nil, offset: 0,
                    visitBudget: 12000, maxDepth: 64, includeBounds: false, keepA11y: guards.keepA11y, bypassPagination: hasFilter
                )
            }
            let isSheetRoot = (raw.root.shortRole == "sheet" || raw.root.shortRole == "dialog")
            let effectiveScope = isSheetRoot
                ? "sheet"
                : ((captureScope == "web_auto" && raw.root.shortRole == "web") ? "web" : "window")
            let snap = snapshots.render(
                capture: raw,
                wantDiff: !isSheetRoot && !hasFilter && baseRev != nil,
                baseRev: isSheetRoot ? nil : baseRev,
                scoped: isSheetRoot,
                scope: effectiveScope,
                query: query,
                roles: roles,
                maxNodes: isSheetRoot ? 60 : 250,
                maxChars: isSheetRoot ? 2400 : 6800,
                maxValChars: 120,
                includeBounds: false
            )
            out["target"] = raw.target.toDict()
            out["diff_status"] = "ok"
            if isSheetRoot {
                out["sheet_opened"] = true
                if out["hint"] == nil {
                    out["hint"] = "Modal sheet opened; for NSOpenPanel file selection use 'batch' (cmd+shift+g -> type path -> return -> return) in 1 call, or press a sheet button via @eN."
                }
            }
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
