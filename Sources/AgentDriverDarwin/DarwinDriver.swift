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

    private let sessionGuard = DarwinSessionGuard()
    private let ax = DarwinAXHelpers()
    private let waiter = DarwinEventWaiter()
    private lazy var input = DarwinInput(sessionGuard: sessionGuard, ax: ax)
    private lazy var appWindows = DarwinAppWindowService(ax: ax, input: input)
    private lazy var adapters = DarwinAdapterRegistry(ax: ax, appWindows: appWindows, sessionGuard: sessionGuard)
    private lazy var vision = DarwinVisionService(appWindows: appWindows)

    public init() {}

    // MARK: - SessionGuardPort

    public func permissionStatus() -> PermissionStatus { sessionGuard.permissionStatus() }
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
    public func windowOp(target: TargetQuery, op: String, rect: RectDTO?, force: Bool, guards: GuardContext) throws -> (result: [String: Any], invalidatedWindowId: Int?) {
        try appWindows.windowOp(target: target, op: op, rect: rect, force: force, guards: guards)
    }

    // MARK: - InputInjectorPort

    public func humanIdleMs() -> Int { sessionGuard.humanIdleMs() }
    public func waitForHumanIdle(thresholdMs: Int, maxWaitMs: Int, ignore: Bool) throws {
        try input.enforceHumanIdleGuard(thresholdMs: thresholdMs, maxWaitMs: maxWaitMs, ignore: ignore)
    }
    public func performInput(target: CanonicalTarget, op: String, params: [String: Any], guards: GuardContext) throws -> InputOutcome {
        try input.performInput(target: target, op: op, params: params, guards: guards)
    }
    public func releaseAllHeld() { input.releaseAllHeld() }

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

    // MARK: - SemanticTreePort

    public func exportSelfEnabledA11yPids() -> [Int32] { ax.exportSelfEnabledPids() }
    public func importSelfEnabledA11yPids(_ pids: [Int32]) { ax.importSelfEnabledPids(pids) }
    public func restoreSelfEnabledA11y(reason: String) { ax.restoreSelfEnabledA11y(reason: reason) }
    public func waitPostActionSettle(target: CanonicalTarget, settleMs: Int) { waiter.waitPostActionSettle(target: target, settleMs: settleMs) }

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
        try requireAxTrust()
        let (resolved, winInfo) = try appWindows.resolveWindow(target)
        let appEl = AXUIElementCreateApplication(resolved.pid)
        AXUIElementSetMessagingTimeout(appEl, 1.0)
        ax.ensureEnhancedA11yIfNeeded(pid: resolved.pid, appEl: appEl, bundleId: resolved.bundleId)

        let rootEl: AXUIElement
        if let sh = scopeHandle {
            rootEl = sh as! AXUIElement
        } else if scope == "menubar" {
            guard let mb = ax.copyAttr(appEl, kAXMenuBarAttribute) else {
                throw DriverError(.targetNotFound, "App '\(resolved.name)' has no accessible AXMenuBar.")
            }
            rootEl = mb as! AXUIElement
        } else if scope == "focused" {
            if let foc = ax.copyAttr(appEl, kAXFocusedUIElementAttribute) {
                rootEl = foc as! AXUIElement
            } else if let win = appWindows.findAxWindow(pid: resolved.pid, windowId: winInfo.windowId) {
                rootEl = win
            } else {
                throw DriverError(.targetNotFound, "No focused element or window found.")
            }
        } else {
            guard let win = appWindows.findAxWindow(pid: resolved.pid, windowId: winInfo.windowId) else {
                throw DriverError(.targetNotFound, "Window \(winInfo.windowId) is no longer accessible.")
            }
            rootEl = win
        }

        let axTitle = ax.stringAttr(rootEl, kAXTitleAttribute) ?? ""
        let effectiveTarget: CanonicalTarget = ((resolved.windowTitle ?? "").isEmpty && !axTitle.isEmpty)
            ? CanonicalTarget(bundleId: resolved.bundleId, name: resolved.name, appPath: resolved.appPath, pid: resolved.pid, windowId: resolved.windowId, windowTitle: axTitle)
            : resolved

        return ax.captureSemanticTree(
            rootEl: rootEl,
            target: effectiveTarget,
            windowState: winInfo.state,
            offset: offset,
            visitBudget: visitBudget,
            maxDepth: maxDepth,
            includeBounds: includeBounds
        )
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

        // Kernel hardening: verify both handle liveness AND live role identity to prevent recycled-handle mis-clicks
        guard let liveRole = ax.liveShortRole(of: el) else {
            throw DriverError(.staleRef, "Target element is no longer valid in the Accessibility tree.")
        }
        if !expectedRole.isEmpty && liveRole != expectedRole {
            throw DriverError(
                .staleRef,
                "Target element role changed from '\(expectedRole)' to '\(liveRole)'; refusing stale action.",
                hint: "Capture a fresh snapshot and retry with updated @eN ref."
            )
        }

        switch op {
        case "press", "toggle", "select":
            let rc = AXUIElementPerformAction(el, kAXPressAction as CFString)
            guard rc == .success else { throw DriverError(.actionFailed, "AXPress failed (AXError \(rc.rawValue)).", hint: "Try --op click if this control ignores AXPress.") }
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
        case "click", "double_click", "right_click":
            guard let rect = ax.frame(of: el), rect.w > 0, rect.h > 0 else {
                throw DriverError(.actionFailed, "Element has no valid screen frame for click.")
            }
            try input.enforceHumanIdleGuard(ignore: guards.ignoreHumanIdle)
            let center = CGPoint(x: Double(rect.x) + Double(rect.w) / 2.0, y: Double(rect.y) + Double(rect.h) / 2.0)
            try input.clickPoint(center, button: (op == "right_click") ? .right : .left, clickCount: (op == "double_click") ? 2 : 1)
            return true
        default:
            throw DriverError(.config, "Unsupported ui.act op '\(op)'.")
        }
    }

    public func invokeMenuBar(target: CanonicalTarget, path: [String]) throws -> String {
        try requireAxTrust()
        let appEl = AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(appEl, 1.0)
        guard let mbRef = ax.copyAttr(appEl, kAXMenuBarAttribute) else {
            throw DriverError(.targetNotFound, "App '\(target.name)' does not expose an AXMenuBar.")
        }

        var current = mbRef as! AXUIElement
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
        try waiter.waitForEvent(
            target: target,
            until: until,
            timeoutMs: timeoutMs,
            stallMs: stallMs,
            watchFile: watchFile,
            textNeedle: textNeedle,
            textCheck: { [self] in
                guard let needle = textNeedle?.lowercased(), !needle.isEmpty,
                      let raw = try? captureRawTree(
                        target: TargetQuery(pid: target.pid, windowId: target.windowId),
                        scope: "window", scopeHandle: nil, offset: 0, visitBudget: 3000, maxDepth: 24, includeBounds: false, keepA11y: false
                      ) else { return false }
                return treeContainsText(raw.root, needle: needle)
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

    private func treeContainsText(_ node: SemanticNode, needle: String) -> Bool {
        if node.label.lowercased().contains(needle) { return true }
        if let v = node.value, v.lowercased().contains(needle) { return true }
        return node.children.contains { treeContainsText($0, needle: needle) }
    }
}
