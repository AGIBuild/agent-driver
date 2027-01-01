import AgentDriverCore
import ApplicationServices
import CoreGraphics
import Foundation

/// Facade composing all single-responsibility macOS services behind the Hexagonal `PlatformDriver` ports
/// (Phase 1 Core + Phase 2 Allowlisted Adapters + Phase 3 Opt-in Local Vision).
public final class DarwinDriver: PlatformDriver {
    public let platformName = "darwin"
    public var archName: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "unsupported"
        #endif
    }

    private let sessionGuard: DarwinSessionGuard
    private let ax: DarwinAXHelpers
    private let waiter: DarwinEventWaiter
    private let input: DarwinInput
    private let appWindows: DarwinAppWindowService
    private let adapters: DarwinAdapterRegistry
    private let vision: DarwinVisionService

    public init() {
        let sg = DarwinSessionGuard()
        let axHelper = DarwinAXHelpers()
        let eventWaiter = DarwinEventWaiter()
        let inputService = DarwinInput(sessionGuard: sg, ax: axHelper)
        let appWindowService = DarwinAppWindowService(ax: axHelper, input: inputService)
        let adapterRegistry = DarwinAdapterRegistry(ax: axHelper, appWindows: appWindowService, sessionGuard: sg, waiter: eventWaiter)
        let visionService = DarwinVisionService(appWindows: appWindowService)

        self.sessionGuard = sg
        self.ax = axHelper
        self.waiter = eventWaiter
        self.input = inputService
        self.appWindows = appWindowService
        self.adapters = adapterRegistry
        self.vision = visionService
    }

    // MARK: - SessionGuardPort

    public func permissionStatus() -> PermissionStatus { sessionGuard.permissionStatus() }
    public func requestPermissionPrompts(withVision: Bool) -> PermissionStatus {
        sessionGuard.requestPermissionPrompts(withVision: withVision)
    }
    public func isScreenLocked() -> Bool { sessionGuard.isScreenLocked() }
    public func detectCallerHost(peerPid: Int32, envHints: [String: String]) -> String? {
        sessionGuard.detectCallerHost(peerPid: peerPid, envHints: envHints)
    }
    public func assertNotSelfControl(target: CanonicalTarget, peerPid: Int32, guards: GuardContext) throws {
        try sessionGuard.assertNotSelfControl(target: target, peerPid: peerPid, guards: guards)
    }

    // MARK: - AppLifecyclePort & WindowManagerPort

    public func listApps(runningOnly: Bool) throws -> [AppInfo] { try appWindows.listApps(runningOnly: runningOnly) }
    public func resolveApp(_ query: TargetQuery) throws -> CanonicalTarget { try appWindows.resolveApp(query) }
    public func appOp(target: TargetQuery, op: String, force: Bool) throws -> [String: Any] {
        try appWindows.appOp(target: target, op: op, force: force)
    }
    public func listWindows(target: TargetQuery?) throws -> [WindowInfo] { try appWindows.listWindows(target: target) }
    public func resolveWindow(_ query: TargetQuery) throws -> (CanonicalTarget, WindowInfo) { try appWindows.resolveWindow(query) }
    public func resolveWindowFast(_ query: TargetQuery) throws -> (CanonicalTarget, WindowInfo) { try appWindows.resolveWindowFast(query) }
    public func windowOp(target: TargetQuery, op: String, rect: RectDTO?, force: Bool, guards: GuardContext) throws -> (result: [String: Any], invalidatedWindowId: Int?) {
        try appWindows.windowOp(target: target, op: op, rect: rect, force: force, guards: guards)
    }

    // MARK: - InputInjectorPort

    public func humanIdleMs() -> Int { sessionGuard.humanIdleMs() }
    public func waitForHumanIdle(thresholdMs: Int, maxWaitMs: Int, ignore: Bool) throws {
        try input.enforceHumanIdleGuard(thresholdMs: thresholdMs, maxWaitMs: maxWaitMs, ignore: ignore)
    }
    public func performInput(target: CanonicalTarget, op: String, params: [String: Any], guards: GuardContext) throws -> InputOutcome {
        try input.performInput(target: target, op: op, params: params, guards: guards, cancelFlag: { false })
    }
    public func performInput(
        target: CanonicalTarget,
        op: String,
        params: [String: Any],
        guards: GuardContext,
        cancelFlag: @escaping () -> Bool
    ) throws -> InputOutcome {
        try input.performInput(target: target, op: op, params: params, guards: guards, cancelFlag: cancelFlag)
    }
    public func releaseAllHeld() { input.releaseAllHeld() }
    public func heldInputs() -> [String] { input.heldInputs() }
    public func releaseInputs(_ tokens: [String]) { input.releaseInputs(tokens) }
    public func appWindowIds(pid: Int32) -> Set<Int>? { appWindows.appWindowIds(pid: pid) }
    public func opensWindowsAsynchronously(_ target: CanonicalTarget) -> Bool {
        DarwinAXHelpers.isLikelyChromiumOrElectron(appPath: target.appPath, bundleId: target.bundleId)
    }
    public func frontmostPid() -> Int32? { ax.frontmostPid() }
    public func activate(pid: Int32) { _ = ax.activateApp(pid: pid) }

    // MARK: - AdapterPort (Phase 2)

    public func listAdapters() -> [AdapterDescriptor] { adapters.list() }
    public func adapterIsMutating(_ name: String) -> Bool? { adapters.isMutating(name) }
    public func executeAdapter(name: String, target: TargetQuery?, args: [String: Any], peerPid: Int32, guards: GuardContext) throws -> [String: Any] {
        try adapters.execute(name: name, target: target, args: args, peerPid: peerPid, guards: guards)
    }

    // MARK: - VisionPort (Phase 3 Opt-in)

    public func captureWindow(target: TargetQuery, format: String, outputPath: String?, maxDimension: Int) throws -> (CanonicalTarget, CaptureResult) {
        try vision.captureWindow(target: target, format: format, outputPath: outputPath, maxDimension: maxDimension)
    }
    public func ocrWindow(target: TargetQuery, languages: [String], keepImage: Bool, minConfidence: Double) throws -> (CanonicalTarget, OcrResult) {
        try vision.ocrWindow(target: target, languages: languages, keepImage: keepImage, minConfidence: minConfidence)
    }
    public func ocrWindow(
        target: TargetQuery,
        languages: [String],
        keepImage: Bool,
        minConfidence: Double,
        query: String?,
        offset: Int,
        maxBlocks: Int,
        maxChars: Int
    ) throws -> (CanonicalTarget, OcrResult) {
        try vision.ocrWindow(
            target: target,
            languages: languages,
            keepImage: keepImage,
            minConfidence: minConfidence,
            query: query,
            offset: offset,
            maxBlocks: maxBlocks,
            maxChars: maxChars,
            includeBlocks: true
        )
    }

    public func ocrWindow(
        target: TargetQuery,
        languages: [String],
        keepImage: Bool,
        minConfidence: Double,
        query: String?,
        offset: Int,
        maxBlocks: Int,
        maxChars: Int,
        includeBlocks: Bool
    ) throws -> (CanonicalTarget, OcrResult) {
        try vision.ocrWindow(
            target: target,
            languages: languages,
            keepImage: keepImage,
            minConfidence: minConfidence,
            query: query,
            offset: offset,
            maxBlocks: maxBlocks,
            maxChars: maxChars,
            includeBlocks: includeBlocks,
            fast: false
        )
    }

    public func ocrWindow(
        target: TargetQuery,
        languages: [String],
        keepImage: Bool,
        minConfidence: Double,
        query: String?,
        offset: Int,
        maxBlocks: Int,
        maxChars: Int,
        includeBlocks: Bool,
        fast: Bool
    ) throws -> (CanonicalTarget, OcrResult) {
        try vision.ocrWindow(
            target: target,
            languages: languages,
            keepImage: keepImage,
            minConfidence: minConfidence,
            query: query,
            offset: offset,
            maxBlocks: maxBlocks,
            maxChars: maxChars,
            includeBlocks: includeBlocks,
            fast: fast
        )
    }

    // MARK: - SemanticTreePort

    public func exportSelfEnabledA11yPids() -> [Int32] { ax.exportSelfEnabledPids() }
    public func importSelfEnabledA11yPids(_ pids: [Int32]) { ax.importSelfEnabledPids(pids) }
    public func restoreSelfEnabledA11y(reason: String) { ax.restoreSelfEnabledA11y(reason: reason) }
    public func beginPostActionSettle(target: CanonicalTarget) -> PostActionSettleSession? {
        let extra = ax.focusedHelperPid(for: target.pid).map { [$0] } ?? []
        let session = waiter.beginPostActionSettle(target: target, additionalPids: extra)
        // Native AppKit applies AX-triggered changes synchronously before returning, so silence means nothing changed.
        if extra.isEmpty && !DarwinAXHelpers.isLikelyChromiumOrElectron(appPath: target.appPath, bundleId: target.bundleId) {
            (session as? DarwinSettleSession)?.noEventExitMs = 20
        }
        return session
    }
    public func waitPostActionSettle(target: CanonicalTarget, settleMs: Int) {
        let extra = ax.focusedHelperPid(for: target.pid).map { [$0] } ?? []
        waiter.waitPostActionSettle(target: target, settleMs: settleMs, additionalPids: extra)
    }

    public func captureRawTree(
        target: TargetQuery,
        scope: String,
        scopeHandle: AnyObject?,
        offset: Int,
        visitBudget: Int,
        maxDepth: Int,
        includeBounds: Bool,
        keepA11y: Bool
    ) throws -> RawTreeCapture {
        try captureRawTree(
            target: target,
            scope: scope,
            scopeHandle: scopeHandle,
            offset: offset,
            visitBudget: visitBudget,
            maxDepth: maxDepth,
            includeBounds: includeBounds,
            keepA11y: keepA11y,
            bypassPagination: false
        )
    }

    public func captureRawTree(
        target: TargetQuery,
        scope: String,
        scopeHandle: AnyObject?,
        offset: Int,
        visitBudget: Int,
        maxDepth: Int,
        includeBounds: Bool,
        keepA11y: Bool,
        bypassPagination: Bool
    ) throws -> RawTreeCapture {
        try requireAxTrust()
        let (resolved, winInfo) = try appWindows.resolveWindow(target)
        return try captureRawTree(
            resolved: resolved,
            windowInfo: winInfo,
            scope: scope,
            scopeHandle: scopeHandle,
            offset: offset,
            visitBudget: visitBudget,
            maxDepth: maxDepth,
            includeBounds: includeBounds,
            keepA11y: keepA11y,
            bypassPagination: bypassPagination,
            roleFilter: nil,
            queryFilter: nil
        )
    }

    public func captureRawTree(
        resolved: CanonicalTarget,
        windowInfo winInfo: WindowInfo,
        scope: String,
        scopeHandle: AnyObject?,
        offset: Int,
        visitBudget: Int,
        maxDepth: Int,
        includeBounds: Bool,
        keepA11y: Bool,
        bypassPagination: Bool,
        roleFilter: Set<String>?,
        queryFilter: String?
    ) throws -> RawTreeCapture {
        try requireAxTrust()
        let appEl = AXUIElementCreateApplication(resolved.pid)
        AXUIElementSetMessagingTimeout(appEl, 1.0)
        let hydration = waiter.beginHydrationWait(pid: resolved.pid)
        defer { hydration?.finish() }
        let newlyFlippedA11y = ax.ensureEnhancedA11yIfNeeded(
            pid: resolved.pid,
            appEl: appEl,
            bundleId: resolved.bundleId,
            appPath: resolved.appPath,
            keepA11y: keepA11y
        )

        let rootEl: AXUIElement
        if let sh = scopeHandle {
            rootEl = sh as! AXUIElement
        } else if scope == "menubar" {
            guard let mb = ax.elementAttr(appEl, kAXMenuBarAttribute) else {
                throw DriverError(.targetNotFound, "App '\(resolved.name)' has no accessible AXMenuBar.")
            }
            rootEl = mb
        } else if scope == "focused" {
            if let foc = ax.elementAttr(appEl, kAXFocusedUIElementAttribute) {
                rootEl = foc
            } else if let win = appWindows.findAxWindow(pid: resolved.pid, windowId: winInfo.windowId) {
                rootEl = win
            } else {
                throw DriverError(.targetNotFound, "No focused element or window found.")
            }
        } else if scope == "sheet" {
            guard let win = appWindows.findAxWindow(pid: resolved.pid, windowId: winInfo.windowId) else {
                throw DriverError(.targetNotFound, "Window \(winInfo.windowId) is no longer accessible.")
            }
            guard let sheetEl = ax.attachedSheetElements(of: win).first else {
                throw DriverError(.targetNotFound, "No attached modal sheet or dialog found on window \(winInfo.windowId).")
            }
            rootEl = sheetEl
        } else if scope == "web" || scope == "web_auto" {
            guard let win = appWindows.findAxWindow(pid: resolved.pid, windowId: winInfo.windowId) else {
                throw DriverError(.targetNotFound, "Window \(winInfo.windowId) is no longer accessible.")
            }
            // In automatic post-action diff mode (`web_auto`), scope strictly to an attached modal sheet
            // (e.g. NSOpenPanel) instead of dumping the full browser chrome + background page (saves ~85% tokens).
            if scope == "web_auto", let sheetEl = ax.attachedSheetElements(of: win).first {
                rootEl = sheetEl
            } else if let wa = ax.findActiveWebArea(in: win) {
                rootEl = wa
            } else if scope == "web_auto" {
                rootEl = win
            } else {
                var warmed: AXUIElement? = nil
                _ = ax.enableEnhancedA11y(pid: resolved.pid, appEl: appEl, keepA11y: keepA11y)
                let warmupStart = Date()
                let warmupDeadline = warmupStart.addingTimeInterval(2.5)
                var retriedEnable = false
                while Date() < warmupDeadline && warmed == nil {
                    _ = hydration?.waitForNextEvent(timeoutMs: 120)
                    if hydration == nil { Thread.sleep(forTimeInterval: 0.1) }
                    if !retriedEnable && Date().timeIntervalSince(warmupStart) >= 1.0 {
                        retriedEnable = true
                        _ = ax.enableEnhancedA11y(pid: resolved.pid, appEl: appEl, keepA11y: keepA11y)
                    }
                    if let refreshedWin = appWindows.findAxWindow(pid: resolved.pid, windowId: winInfo.windowId),
                       let wa = ax.findActiveWebArea(in: refreshedWin) {
                        warmed = wa
                        break
                    }
                }
                guard let foundWeb = warmed else {
                    throw DriverError(
                        .targetNotFound,
                        "No active AXWebArea found in window \(winInfo.windowId) of '\(resolved.name)'.",
                        hint: "Use default --scope window for non-browser apps."
                    )
                }
                rootEl = foundWeb
            }
        } else {
            if let win = appWindows.findAxWindow(pid: resolved.pid, windowId: winInfo.windowId) {
                rootEl = win
            } else if appWindows.isWindowPresent(pid: resolved.pid, windowId: winInfo.windowId) {
                // Brief retry on transient focus-deactivation race (e.g. immediately after paste restores prior app).
                Thread.sleep(forTimeInterval: 0.025)
                guard let win = appWindows.findAxWindow(pid: resolved.pid, windowId: winInfo.windowId) else {
                    throw DriverError(.targetNotFound, "Window \(winInfo.windowId) is no longer accessible.")
                }
                rootEl = win
            } else {
                throw DriverError(.targetNotFound, "Window \(winInfo.windowId) is no longer accessible.")
            }
        }

        let axTitle = ax.stringAttr(rootEl, kAXTitleAttribute) ?? ""
        let effectiveTarget: CanonicalTarget = ((resolved.windowTitle ?? "").isEmpty && !axTitle.isEmpty)
            ? CanonicalTarget(bundleId: resolved.bundleId, name: resolved.name, appPath: resolved.appPath, pid: resolved.pid, windowId: resolved.windowId, windowTitle: axTitle)
            : resolved

        let effectiveRoleFilter = (roleFilter?.isEmpty == false) ? roleFilter : nil
        var capture = ax.captureSemanticTree(
            rootEl: rootEl,
            target: effectiveTarget,
            windowState: winInfo.state,
            offset: offset,
            visitBudget: visitBudget,
            maxDepth: maxDepth,
            includeBounds: includeBounds,
            bypassPagination: bypassPagination,
            roleFilter: effectiveRoleFilter
        )
        // Event-driven Electron/Chromium/CEF cold hydration: wake as soon as AXChildrenChanged/AXLayoutChanged fires,
        // exiting immediately once the renderer attaches its semantic tree.
        // Never spin on a dying/closing native AppKit window (e.g. right after pressing Delete in TextEdit).
        if scope == "window", scopeHandle == nil, effectiveRoleFilter == nil, DarwinAXHelpers.isLikelyAxBlind(capture) {
            let isChromium = DarwinAXHelpers.isLikelyChromiumOrElectron(appPath: resolved.appPath, bundleId: resolved.bundleId)
            if isChromium {
                _ = newlyFlippedA11y || ax.enableEnhancedA11y(pid: resolved.pid, appEl: appEl, keepA11y: keepA11y)
                let warmupStart = Date()
                let warmupDeadline = warmupStart.addingTimeInterval(3.2)
                var retriedEnable = false
                while Date() < warmupDeadline && DarwinAXHelpers.isLikelyAxBlind(capture) {
                    if let h = hydration {
                        _ = h.waitForNextEvent(timeoutMs: 80)
                    } else {
                        Thread.sleep(forTimeInterval: 0.06)
                    }
                    if !retriedEnable && Date().timeIntervalSince(warmupStart) >= 1.0 {
                        retriedEnable = true
                        _ = ax.enableEnhancedA11y(pid: resolved.pid, appEl: appEl, keepA11y: keepA11y)
                    }
                    guard let refreshedWin = appWindows.findAxWindow(pid: resolved.pid, windowId: winInfo.windowId) else {
                        throw DriverError(.targetNotFound, "Window \(winInfo.windowId) closed during capture.")
                    }
                    // Lightweight 32-node probe during warmup; only do full budgeted capture once hydrated.
                    let probe = ax.captureSemanticTree(
                        rootEl: refreshedWin,
                        target: effectiveTarget,
                        windowState: winInfo.state,
                        offset: 0,
                        visitBudget: 32,
                        maxDepth: 10,
                        includeBounds: false,
                        bypassPagination: false,
                        roleFilter: nil
                    )
                    if !DarwinAXHelpers.isLikelyAxBlind(probe) {
                        capture = ax.captureSemanticTree(
                            rootEl: refreshedWin,
                            target: effectiveTarget,
                            windowState: winInfo.state,
                            offset: offset,
                            visitBudget: visitBudget,
                            maxDepth: maxDepth,
                            includeBounds: includeBounds,
                            bypassPagination: bypassPagination,
                            roleFilter: effectiveRoleFilter
                        )
                        break
                    }
                }
            } else if capture.visitedNodes <= 1, !appWindows.isWindowPresent(pid: resolved.pid, windowId: winInfo.windowId) {
                throw DriverError(.targetNotFound, "Window \(winInfo.windowId) is closed.")
            }
        }
        return capture
    }

    public func performSemanticAction(
        target: CanonicalTarget,
        handle: AnyObject,
        expectedRole: String,
        expectedLabel: String,
        op: String,
        value: String?,
        guards: GuardContext
    ) throws -> Bool {
        try requireAxTrust()
        let el = handle as! AXUIElement
        AXUIElementSetMessagingTimeout(el, 1.0)

        // Kernel hardening: verify handle liveness, role AND label in ONE batched Mach IPC to prevent recycled-handle mis-clicks.
        guard let (liveRole, liveLabel) = ax.liveRoleAndLabel(of: el) else {
            throw DriverError(.staleRef, "Target element is no longer valid in the Accessibility tree.")
        }
        if !expectedRole.isEmpty && liveRole != expectedRole {
            throw DriverError(
                .staleRef,
                "Target element role changed from '\(expectedRole)' to '\(liveRole)'; refusing stale action.",
                hint: "Capture a fresh snapshot and retry with updated @eN ref."
            )
        }
        // Skip strict label checks for value/placeholder-bearing inputs (tf/ta/combo/pop) whose title changes naturally;
        // enforce strict label checks on clickable controls while ignoring live Chrome memory suffixes.
        let valueBearingRoles: Set<String> = ["tf", "ta", "combo", "pop", "slider"]
        if !valueBearingRoles.contains(liveRole) {
            let normLive = DarwinAXHelpers.normalizedActionLabel(liveLabel)
            let normExpected = DarwinAXHelpers.normalizedActionLabel(expectedLabel)
            if normLive != normExpected {
                throw DriverError(
                    .staleRef,
                    "Target element label changed from '\(expectedLabel)' to '\(liveLabel)'; refusing stale action.",
                    hint: "Retry with a fresh snapshot. For labels that change continuously, use 'act --match' with \"contains\":true."
                )
            }
        }

        switch op {
        case "press", "toggle", "select":
            let hadSheetBefore: Bool = {
                guard let wid = target.windowId,
                      let preWin = appWindows.findAxWindow(pid: target.pid, windowId: wid) else {
                    return false
                }
                return ax.hasAttachedSheetOrDialog(preWin)
            }()
            let rc = AXUIElementPerformAction(el, kAXPressAction as CFString)
            if rc != .success {
                // Pressing close/action buttons that dismiss a window or open a *new* modal sheet can return -25204.
                if rc == .cannotComplete, let wid = target.windowId {
                    if !appWindows.isWindowPresent(pid: target.pid, windowId: wid) {
                        return true
                    }
                    if !hadSheetBefore,
                       let liveWin = appWindows.findAxWindow(pid: target.pid, windowId: wid),
                       ax.hasAttachedSheetOrDialog(liveWin) {
                        return true
                    }
                }
                throw DriverError(.actionFailed, "AXPress failed (AXError \(rc.rawValue)).", hint: "Try --op click if this control ignores AXPress, or run 'snapshot' to check for a newly opened dialog.")
            }
            return true
        case "focus":
            let rc = AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            guard rc == .success else { throw DriverError(.actionFailed, "Failed to set AXFocused (AXError \(rc.rawValue)).") }
            return true
        case "set_value":
            guard let v = value else { throw DriverError(.config, "ui.act op=set_value requires --value <string>.") }
            let rc = AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, v as CFTypeRef)
            guard rc == .success else { throw DriverError(.actionFailed, "AXValue set failed (AXError \(rc.rawValue)).", hint: "Use 'input --op type' or '--op paste'.") }
            return true
        case "increment":
            let rc = AXUIElementPerformAction(el, kAXIncrementAction as CFString)
            guard rc == .success else { throw DriverError(.actionFailed, "AXIncrement failed (AXError \(rc.rawValue)).") }
            return true
        case "decrement":
            let rc = AXUIElementPerformAction(el, kAXDecrementAction as CFString)
            guard rc == .success else { throw DriverError(.actionFailed, "AXDecrement failed (AXError \(rc.rawValue)).") }
            return true
        case "confirm":
            let rc = AXUIElementPerformAction(el, kAXConfirmAction as CFString)
            guard rc == .success else { throw DriverError(.actionFailed, "AXConfirm failed (AXError \(rc.rawValue)).") }
            return true
        case "show_menu":
            let rc = AXUIElementPerformAction(el, kAXShowMenuAction as CFString)
            guard rc == .success else { throw DriverError(.actionFailed, "AXShowMenu failed (AXError \(rc.rawValue)).") }
            return true
        case "scroll_to_visible":
            let rc = AXUIElementPerformAction(el, "AXScrollToVisible" as CFString)
            guard rc == .success else {
                throw DriverError(.actionFailed, "AXScrollToVisible failed (AXError \(rc.rawValue)).", hint: "Try 'input --op scroll_xy' if this control does not implement AXScrollToVisible.")
            }
            return true
        case "click", "double_click", "right_click":
            guard let rect = ax.frame(of: el), rect.w > 0, rect.h > 0 else {
                throw DriverError(.actionFailed, "Element has no valid screen frame for click.")
            }
            let center = CGPoint(x: Double(rect.x) + Double(rect.w) / 2.0, y: Double(rect.y) + Double(rect.h) / 2.0)
            _ = try input.withUnoccludedPoint(
                target: target,
                point: center,
                allowFocusFallback: true,
                restoreFocus: true,
                ignoreHumanIdle: guards.ignoreHumanIdle
            ) {
                try self.input.clickPoint(center, button: (op == "right_click") ? .right : .left, clickCount: (op == "double_click") ? 2 : 1)
            }
            return true
        default:
            throw DriverError(.config, "Unsupported ui.act op '\(op)'.")
        }
    }

    public func readSemanticNode(
        target: CanonicalTarget,
        handle: AnyObject,
        expectedRole: String
    ) throws -> [String: Any] {
        try requireAxTrust()
        let el = handle as! AXUIElement
        AXUIElementSetMessagingTimeout(el, 1.0)
        // Single batched Mach IPC instead of 10 sequential attribute reads (~8x faster).
        let attrs = ax.batchAttrs(of: el, names: [
            kAXRoleAttribute,
            kAXSubroleAttribute,
            kAXTitleAttribute,
            kAXDescriptionAttribute,
            kAXValueAttribute,
            kAXEnabledAttribute,
            kAXFocusedAttribute,
            kAXPositionAttribute,
            kAXSizeAttribute
        ])
        guard let axRole = attrs[kAXRoleAttribute] as? String else {
            throw DriverError(.staleRef, "Target element is no longer valid in the Accessibility tree.")
        }
        let subrole = (attrs[kAXSubroleAttribute] as? String) ?? ""
        let liveRole = ax.mapRole(axRole: axRole, subrole: subrole)
        if !expectedRole.isEmpty && liveRole != expectedRole {
            throw DriverError(
                .staleRef,
                "Target element role changed from '\(expectedRole)' to '\(liveRole)'; refusing stale read.",
                hint: "Capture a fresh snapshot and retry with updated @eN ref."
            )
        }
        let isSecure = (subrole == "AXSecureTextField" || axRole == "AXSecureTextField")
        let title = DarwinAXHelpers.cleanLabel(attrs[kAXTitleAttribute] as? String)
        let desc = DarwinAXHelpers.cleanLabel(attrs[kAXDescriptionAttribute] as? String)
        let rawVal: String = {
            if let s = attrs[kAXValueAttribute] as? String { return s }
            if let n = attrs[kAXValueAttribute] as? NSNumber { return n.stringValue }
            return ""
        }()
        let value: String = isSecure ? "[REDACTED]" : rawVal
        let enabled = (attrs[kAXEnabledAttribute] as? Bool) ?? (attrs[kAXEnabledAttribute] as? NSNumber)?.boolValue ?? true
        let focused = (attrs[kAXFocusedAttribute] as? Bool) ?? (attrs[kAXFocusedAttribute] as? NSNumber)?.boolValue ?? false
        var out: [String: Any] = [
            "role": liveRole,
            "ax_role": axRole,
            "title": title,
            "description": desc,
            "value": value,
            "value_length": isSecure ? 0 : value.count,
            "redacted": isSecure,
            "enabled": enabled,
            "focused": focused
        ]
        if let posRef = attrs[kAXPositionAttribute],
           let szRef = attrs[kAXSizeAttribute],
           CFGetTypeID(posRef) == AXValueGetTypeID(),
           CFGetTypeID(szRef) == AXValueGetTypeID() {
            var pt = CGPoint.zero
            var sz = CGSize.zero
            if AXValueGetValue(posRef as! AXValue, .cgPoint, &pt),
               AXValueGetValue(szRef as! AXValue, .cgSize, &sz) {
                out["bounds"] = RectDTO(x: Int(pt.x.rounded()), y: Int(pt.y.rounded()), w: Int(sz.width.rounded()), h: Int(sz.height.rounded())).toDict()
            }
        }
        return out
    }

    public func invokeMenuBar(target: CanonicalTarget, path: [String]) throws -> String {
        try requireAxTrust()
        let appEl = AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(appEl, 1.0)
        guard let mb = ax.elementAttr(appEl, kAXMenuBarAttribute) else {
            throw DriverError(.targetNotFound, "App '\(target.name)' does not expose an AXMenuBar.")
        }

        var current = mb
        var matchedPath: [String] = []
        for (idx, rawSeg) in path.enumerated() {
            let normNeedle = normalizeMenuTitle(rawSeg)
            let items = ax.children(of: current)
            guard let matched = items.first(where: { normalizeMenuTitle(ax.stringAttr($0, kAXTitleAttribute) ?? "") == normNeedle }) else {
                let avail = items.compactMap { ax.stringAttr($0, kAXTitleAttribute) }.filter { !$0.isEmpty }
                throw DriverError(.targetNotFound, "Menu item '\(rawSeg)' not found at path step \(idx + 1).", hint: "Available items: \(avail.prefix(12).joined(separator: ", "))")
            }
            let actualTitle = ax.stringAttr(matched, kAXTitleAttribute) ?? rawSeg
            matchedPath.append(actualTitle)
            if idx == path.count - 1 {
                if ax.boolAttr(matched, kAXEnabledAttribute) == false {
                    let fullPath = matchedPath.joined(separator: " > ")
                    throw DriverError(
                        .actionFailed,
                        "Menu item '\(fullPath)' is currently disabled (AXEnabled=false).",
                        hint: "Window-scoped menu items (such as File > Close) are often disabled while the app is in the background. Use 'agent-driver window --app \"\(target.name)\" --op close' or focus the window first."
                    )
                }
                let rc = AXUIElementPerformAction(matched, kAXPressAction as CFString)
                guard rc == .success else { throw DriverError(.actionFailed, "Failed to press menu item '\(actualTitle)' (AXError \(rc.rawValue)).") }
                return matchedPath.joined(separator: " > ")
            }
            guard let submenu = ax.children(of: matched).first else {
                throw DriverError(.targetNotFound, "Menu item '\(actualTitle)' has no submenu.")
            }
            current = submenu
        }
        return matchedPath.joined(separator: " > ")
    }

    public func waitForEvent(
        target: CanonicalTarget,
        until: String,
        timeoutMs: Int,
        stallMs: Int,
        watchFile: String?,
        textNeedle: String?,
        cancelFlag: () -> Bool
    ) throws -> WaitResult {
        try waitForEvent(
            target: target,
            until: until,
            timeoutMs: timeoutMs,
            stallMs: stallMs,
            watchFile: watchFile,
            textNeedle: textNeedle,
            keepA11y: false,
            cancelFlag: cancelFlag
        )
    }

    public func waitForEvent(
        target: CanonicalTarget,
        until: String,
        timeoutMs: Int,
        stallMs: Int,
        watchFile: String?,
        textNeedle: String?,
        keepA11y: Bool,
        cancelFlag: () -> Bool
    ) throws -> WaitResult {
        try waitForEvent(
            target: target,
            until: until,
            timeoutMs: timeoutMs,
            stallMs: stallMs,
            idleMs: nil,
            watchFile: watchFile,
            textNeedle: textNeedle,
            keepA11y: keepA11y,
            cancelFlag: cancelFlag
        )
    }

    public func waitForEvent(
        target: CanonicalTarget,
        until: String,
        timeoutMs: Int,
        stallMs: Int,
        idleMs: Int?,
        watchFile: String?,
        textNeedle: String?,
        keepA11y: Bool,
        cancelFlag: () -> Bool
    ) throws -> WaitResult {
        if target.pid > 0 && AXIsProcessTrusted() {
            let appEl = AXUIElementCreateApplication(target.pid)
            AXUIElementSetMessagingTimeout(appEl, 1.0)
            ax.ensureEnhancedA11yIfNeeded(
                pid: target.pid,
                appEl: appEl,
                bundleId: target.bundleId,
                appPath: target.appPath,
                keepA11y: keepA11y
            )
        }
        return try waiter.waitForEvent(
            target: target,
            until: until,
            timeoutMs: timeoutMs,
            stallMs: stallMs,
            idleMs: idleMs,
            watchFile: watchFile,
            textNeedle: textNeedle,
            textCheck: { [self] in
                guard let needle = textNeedle, !needle.isEmpty else { return false }
                let wid: Int
                if let existing = target.windowId, existing > 0 {
                    wid = existing
                } else if let (_, winInfo) = try? appWindows.resolveWindow(TargetQuery(pid: target.pid)) {
                    wid = winInfo.windowId
                } else {
                    return false
                }
                guard let axWin = appWindows.findAxWindow(pid: target.pid, windowId: wid) else {
                    return false
                }
                return ax.containsText(in: axWin, needle: needle, visitBudget: 12000, maxDepth: 64)
            },
            cancelFlag: cancelFlag
        )
    }

    private func requireAxTrust() throws {
        guard AXIsProcessTrusted() else {
            throw DriverError(.permission, "Accessibility permission is not granted for AgentDriver.app.", hint: "Run: agent-driver grant --wait-sec 120")
        }
    }

    private func normalizeMenuTitle(_ s: String) -> String {
        s.replacingOccurrences(of: "…", with: "...").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
