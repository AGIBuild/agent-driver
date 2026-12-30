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
    private weak var lifecycle: DaemonLifecycleDelegate?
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

            // Middleware 2: 60s idempotency lookup for mutating methods
            let mutating = route.isMutating(ctx)
            let idemKey = (params["idempotency_key"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let fingerprint = (mutating && !(idemKey ?? "").isEmpty)
                ? JsonCodec.serialize(["m": method, "p": params])
                : ""
            if mutating, let key = idemKey, !key.isEmpty {
                if let cached = try idempotency.lookup(key: key, fingerprint: fingerprint) {
                    let durMs = Int(Date().timeIntervalSince(start) * 1000)
                    logger.log(reqId: reqIdStr, method: method, targetPid: ctx.targetPid, windowId: ctx.targetWindowId, durMs: durMs, exitCode: 0, errorClass: nil)
                    return (["jsonrpc": "2.0", "id": reqId, "result": cached], false)
                }
            }

            let result = try route.handler(ctx)

            if mutating, let key = idemKey, !key.isEmpty {
                idempotency.put(key: key, fingerprint: fingerprint, response: result)
            }

            let durMs = Int(Date().timeIntervalSince(start) * 1000)
            logger.log(reqId: reqIdStr, method: method, targetPid: ctx.targetPid, windowId: ctx.targetWindowId, durMs: durMs, exitCode: 0, errorClass: nil)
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

        register("system.shutdown", isControl: true) { ctx in
            ["ok": true, "shutting_down": true, "reason": (ctx.params["reason"] as? String) ?? "manual"]
        }

        // Phase 1: OS & UI Primitives
        register("os.apps") { [unowned self] ctx in
            let runningOnly = (ctx.params["running_only"] as? Bool) ?? true
            let apps = try self.driver.listApps(runningOnly: runningOnly)
            return ["ok": true, "apps": apps.map { $0.toDict() }]
        }

        register("os.app", isMutating: true) { [unowned self] ctx in
            let op = (ctx.params["op"] as? String) ?? ""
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
            let op = (ctx.params["op"] as? String) ?? ""
            let force = (ctx.params["force"] as? Bool) ?? false
            let rect = RectDTO.fromDict(ctx.params["rect"] as? [String: Any])
            let (resolved, winInfo) = try self.driver.resolveWindow(ctx.targetQuery)
            ctx.targetPid = resolved.pid
            ctx.targetWindowId = winInfo.windowId
            try self.driver.assertNotSelfControl(target: resolved, peerPid: ctx.peerPid, guards: ctx.guards)

            let exec: () throws -> (result: [String: Any], invalidatedWindowId: Int?) = {
                try self.driver.windowOp(target: ctx.targetQuery, op: op, rect: rect, force: force, guards: ctx.guards)
            }
            let (res, invWid) = (op == "focus" || op == "raise") ? try self.lanes.withFocusClipboardLane(exec) : try exec()
            if let wid = invWid {
                self.snapshots.invalidateWindow(pid: resolved.pid, windowId: wid)
            }
            self.lifecycle?.persistState()
            return res
        }

        register("ui.snapshot") { [unowned self] ctx in try self.handleSnapshot(ctx) }
        register("ui.act", isMutating: true) { [unowned self] ctx in try self.handleAct(ctx) }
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
        let maxChars = (ctx.params["max_chars"] as? NSNumber)?.intValue ?? 8000
        let maxValChars = (ctx.params["max_val_chars"] as? NSNumber)?.intValue ?? 120
        let includeBounds = (ctx.params["include_bounds"] as? Bool) ?? false

        return try lanes.withWindowQueue(pid: resolved.pid, windowId: winInfo.windowId) {
            var scopeHandle: AnyObject? = nil
            var isScoped = (scope != "window")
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
        try driver.assertNotSelfControl(target: resolved, peerPid: ctx.peerPid, guards: ctx.guards)

        guard let rev = (ctx.params["rev"] as? NSNumber)?.intValue,
              let ref = ctx.params["ref"] as? String,
              let op = ctx.params["op"] as? String else {
            throw DriverError(.config, "ui.act requires 'rev', 'ref', and 'op'.", data: ["field_violations": [["field": "rev|ref|op", "reason": "required"]]])
        }
        let value = ctx.params["value"] as? String
        let returnDiff = (ctx.params["return_diff"] as? Bool) ?? true
        let settleMs = (ctx.params["settle_ms"] as? NSNumber)?.intValue ?? 250
        let needsFocusLane = (op == "click" || op == "double_click" || op == "right_click")

        let performAct: () throws -> [String: Any] = {
            try self.lanes.withWindowQueue(pid: resolved.pid, windowId: winInfo.windowId) {
                let entry = try self.resolveRefOrAttachFreshDiff(
                    targetQuery: ctx.targetQuery, pid: resolved.pid, windowId: winInfo.windowId, rev: rev, ref: ref, guards: ctx.guards
                )
                guard let handle = entry.handle else {
                    throw DriverError(.staleRef, "Ref \(ref) has no live platform handle.")
                }
                _ = try self.driver.performSemanticAction(
                    target: resolved,
                    handle: handle,
                    expectedRole: entry.shortRole,
                    expectedLabel: entry.label,
                    op: op,
                    value: value,
                    guards: ctx.guards
                )
                return self.buildPostMutationResponse(
                    resolved: resolved, targetQ: ctx.targetQuery, baseRev: rev, returnDiff: returnDiff, settleMs: settleMs, guards: ctx.guards, extra: ["ref": ref, "op": op]
                )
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
            let invoked = try self.driver.invokeMenuBar(target: resolved, path: path)
            return self.buildPostMutationResponse(
                resolved: resolved, targetQ: ctx.targetQuery, baseRev: baseRev > 0 ? baseRev : nil, returnDiff: returnDiff, settleMs: settleMs, guards: ctx.guards, extra: ["invoked_menu": invoked]
            )
        }
    }

    private func handleInput(_ ctx: RpcRequestContext) throws -> [String: Any] {
        let (resolved, winInfo) = try driver.resolveWindow(ctx.targetQuery)
        ctx.targetPid = resolved.pid
        ctx.targetWindowId = winInfo.windowId
        try driver.assertNotSelfControl(target: resolved, peerPid: ctx.peerPid, guards: ctx.guards)

        guard let op = ctx.params["op"] as? String, !op.isEmpty else {
            throw DriverError(.config, "ui.input requires 'op'.", data: ["field_violations": [["field": "op", "reason": "required"]]])
        }
        if op == "release_all" {
            driver.releaseAllHeld()
            return ["ok": true, "target": resolved.toDict(), "op": op, "released": true]
        }
        let outcome = try lanes.withFocusClipboardLane {
            try self.driver.performInput(target: resolved, op: op, params: ctx.params, guards: ctx.guards)
        }
        var out = outcome.toDict()
        out["ok"] = true
        out["target"] = resolved.toDict()
        out["op"] = op
        return out
    }

    private func handleWait(_ ctx: RpcRequestContext) throws -> [String: Any] {
        let (resolved, winInfo) = try driver.resolveWindow(ctx.targetQuery)
        ctx.targetPid = resolved.pid
        ctx.targetWindowId = winInfo.windowId
        let until = (ctx.params["until"] as? String) ?? "ax_change"
        let timeoutMs = (ctx.params["timeout_ms"] as? NSNumber)?.intValue ?? 10000
        let stallMs = (ctx.params["stall_ms"] as? NSNumber)?.intValue ?? 5000
        let watchFile = ctx.params["watch_file"] as? String
        let textNeedle = ctx.params["text"] as? String

        let waitRes = try driver.waitForEvent(
            target: resolved, until: until, timeoutMs: timeoutMs, stallMs: stallMs, watchFile: watchFile, textNeedle: textNeedle, cancelFlag: ctx.isCancelled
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
        let format = ((ctx.params["format"] as? String) ?? "png").lowercased()
        let outPath = ctx.params["output_path"] as? String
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
        let (target, ocr) = try driver.ocrWindow(target: ctx.targetQuery, languages: langs, keepImage: keepImage, minConfidence: minConf)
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
                    maxNodes: 250, maxChars: 8000, maxValChars: 120, includeBounds: false
                )
                var d = stale.data
                d["rev"] = diffOut.rev
                d["base_rev"] = rev
                d["tree"] = diffOut.tree
                throw DriverError(.staleRef, stale.message, hint: "Use updated @eN refs from rev \(diffOut.rev) diff and retry.", data: d)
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
        guards: GuardContext,
        extra: [String: Any]
    ) -> [String: Any] {
        var out: [String: Any] = ["ok": true, "action_ok": true, "target": resolved.toDict()]
        for (k, v) in extra { out[k] = v }

        guard returnDiff else {
            out["diff_status"] = "skipped"
            return out
        }

        driver.waitPostActionSettle(target: resolved, settleMs: settleMs)

        do {
            let raw = try driver.captureRawTree(
                target: targetQ, scope: "window", scopeHandle: nil, offset: 0,
                visitBudget: 12000, maxDepth: 64, includeBounds: false, keepA11y: guards.keepA11y
            )
            let snap = snapshots.render(
                capture: raw, wantDiff: baseRev != nil, baseRev: baseRev, scoped: false, query: nil,
                maxNodes: 250, maxChars: 8000, maxValChars: 120, includeBounds: false
            )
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
