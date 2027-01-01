import AgentDriverCore
import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Single owner of macOS HID & `postToPid` input injection, Human-Idle Guard, 3-Point Focus Guard,
/// and `HeldInputRegistry`. Delegates bounded clipboard snapshots to `DarwinClipboardGuard`.
public final class DarwinInput {
    private struct HeldPidKey: Hashable {
        let pid: Int32
        let keyCode: CGKeyCode
    }

    private let sessionGuard: DarwinSessionGuard
    private let ax: DarwinAXHelpers
    private let clipboardGuard = DarwinClipboardGuard()
    private let lock = NSLock()
    private var heldKeyCodes: Set<CGKeyCode> = []
    private var heldPidKeys: Set<HeldPidKey> = []
    private var heldMouseButtons: Set<CGMouseButton> = []

    public init(sessionGuard: DarwinSessionGuard, ax: DarwinAXHelpers) {
        self.sessionGuard = sessionGuard
        self.ax = ax
    }

    public func heldInputs() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return heldKeyCodes.map { "k:\($0)" }
            + heldPidKeys.map { "p:\($0.pid):\($0.keyCode)" }
            + heldMouseButtons.map { "m:\($0.rawValue)" }
    }

    public func releaseInputs(_ tokens: [String]) {
        lock.lock()
        for token in tokens {
            let parts = token.split(separator: ":")
            if parts.count == 2, let raw = UInt32(parts[1]) {
                if parts[0] == "k", let code = CGKeyCode(exactly: raw) {
                    heldKeyCodes.insert(code)
                } else if parts[0] == "m", let button = CGMouseButton(rawValue: raw) {
                    heldMouseButtons.insert(button)
                }
            } else if parts.count == 3, parts[0] == "p",
                      let pid = Int32(parts[1]), let raw = UInt32(parts[2]),
                      let code = CGKeyCode(exactly: raw) {
                heldPidKeys.insert(HeldPidKey(pid: pid, keyCode: code))
            }
        }
        lock.unlock()
        releaseAllHeld()
    }

    public func releaseAllHeld() {
        lock.lock()
        let keys = Array(heldKeyCodes)
        let pidKeys = Array(heldPidKeys)
        let buttons = Array(heldMouseButtons)
        heldKeyCodes.removeAll()
        heldPidKeys.removeAll()
        heldMouseButtons.removeAll()
        lock.unlock()

        for kc in keys {
            if let ev = CGEvent(keyboardEventSource: nil, virtualKey: kc, keyDown: false) {
                ev.post(tap: .cghidEventTap)
            }
        }
        let privSrc = CGEventSource(stateID: .privateState)
        for pk in pidKeys {
            if let ev = CGEvent(keyboardEventSource: privSrc, virtualKey: pk.keyCode, keyDown: false) {
                ev.flags = []
                ev.postToPid(pk.pid)
            }
            if let hidEv = CGEvent(keyboardEventSource: nil, virtualKey: pk.keyCode, keyDown: false) {
                hidEv.post(tap: .cghidEventTap)
            }
        }
        let loc = CGEvent(source: nil)?.location ?? .zero
        for btn in buttons {
            let upType: CGEventType = (btn == .right) ? .rightMouseUp : (btn == .center ? .otherMouseUp : .leftMouseUp)
            if let ev = CGEvent(mouseEventSource: nil, mouseType: upType, mouseCursorPosition: loc, mouseButton: btn) {
                ev.post(tap: .cghidEventTap)
            }
        }
    }

    private func recordKeyDown(_ kc: CGKeyCode, pid: Int32? = nil) {
        lock.lock()
        if let p = pid { heldPidKeys.insert(HeldPidKey(pid: p, keyCode: kc)) }
        else { heldKeyCodes.insert(kc) }
        lock.unlock()
    }

    private func recordKeyUp(_ kc: CGKeyCode, pid: Int32? = nil) {
        lock.lock()
        if let p = pid { heldPidKeys.remove(HeldPidKey(pid: p, keyCode: kc)) }
        else { heldKeyCodes.remove(kc) }
        lock.unlock()
    }

    private func recordMouseDown(_ btn: CGMouseButton) {
        lock.lock(); heldMouseButtons.insert(btn); lock.unlock()
    }

    private func recordMouseUp(_ btn: CGMouseButton) {
        lock.lock(); heldMouseButtons.remove(btn); lock.unlock()
    }

    /// Single-pass keyboard target preparation: verifies `target.windowId` is live, promotes it to
    /// main if multi-window, AND detects attached modal sheets / XPC helper focus in ONE `AXWindows` fetch.
    private func prepareKeyboardTarget(target: CanonicalTarget, checkSheet: Bool) throws -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let appEl = AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(appEl, 0.8)

        var routeViaHidForSheet = false
        if checkSheet, let focusedEl = ax.elementAttr(appEl, kAXFocusedUIElementAttribute) {
            var focPid: pid_t = 0
            if AXUIElementGetPid(focusedEl, &focPid) == .success, focPid > 0, focPid != target.pid {
                routeViaHidForSheet = true
            }
        }

        guard let wins = ax.copyAttr(appEl, kAXWindowsAttribute) as? [AXUIElement] else {
            return routeViaHidForSheet
        }
        guard let wid = target.windowId, wid > 0 else {
            if checkSheet && !routeViaHidForSheet {
                routeViaHidForSheet = wins.first.map { ax.hasAttachedSheetOrDialog($0) } ?? false
            }
            return routeViaHidForSheet
        }

        var winById: [Int: AXUIElement] = [:]
        winById.reserveCapacity(wins.count)
        for w in wins {
            if let id = ax.axWindowId(of: w) { winById[id] = w }
        }

        var effectiveWid = wid
        var targetWin = winById[wid]
        if targetWin == nil && !winById.isEmpty {
            if let hostPair = winById.first(where: { ax.attachedSheetWindowIds(for: $0.value).contains(wid) }) {
                effectiveWid = hostPair.key
                targetWin = hostPair.value
                routeViaHidForSheet = true
            } else {
                throw DriverError(
                    .targetNotFound,
                    "Target window \(wid) of '\(target.name)' is no longer present in Accessibility windows; refused to send keyboard input to another window.",
                    hint: "Run 'agent-driver windows --app \"\(target.name)\"' to obtain a live --window-id."
                )
            }
        }

        if checkSheet && !routeViaHidForSheet, let tw = targetWin {
            routeViaHidForSheet = ax.hasAttachedSheetOrDialog(tw)
        }

        guard wins.count > 1, let tw = targetWin else { return routeViaHidForSheet }

        if let mainEl = ax.elementAttr(appEl, kAXMainWindowAttribute),
           ax.axWindowId(of: mainEl) == effectiveWid {
            return routeViaHidForSheet
        }
        _ = AXUIElementSetAttributeValue(tw, kAXMainAttribute as CFString, kCFBooleanTrue)
        _ = AXUIElementPerformAction(tw, kAXRaiseAction as CFString)
        let deadline = Date().addingTimeInterval(0.05)
        var currentMain: Int? = nil
        while Date() < deadline {
            if let mainEl = ax.elementAttr(appEl, kAXMainWindowAttribute),
               let mid = ax.axWindowId(of: mainEl) {
                currentMain = mid
                if mid == effectiveWid { return routeViaHidForSheet }
            }
            Thread.sleep(forTimeInterval: 0.003)
        }
        if let mid = currentMain, mid != effectiveWid {
            throw DriverError(
                .actionFailed,
                "Target window \(effectiveWid) is not the active main window of '\(target.name)' (main is \(mid)); refused to send keyboard input to the wrong window.",
                hint: "Focus window \(effectiveWid) first with 'agent-driver window --app \"\(target.name)\" --window-id \(effectiveWid) --op focus' or use 'act --op set_value'."
            )
        }
        return routeViaHidForSheet
    }

    private func ensureTargetWindowMain(target: CanonicalTarget) throws {
        _ = try prepareKeyboardTarget(target: target, checkSheet: false)
    }

    /// Guards global HID pointer events against clicking out of target window bounds, off-screen,
    /// or through into an occluding foreground window.
    public func withUnoccludedPoint(
        target: CanonicalTarget,
        point: CGPoint,
        allowFocusFallback: Bool,
        restoreFocus: Bool,
        ignoreHumanIdle: Bool,
        _ body: () throws -> Void
    ) throws -> (focusSwitched: Bool, focusRestored: Bool) {
        try withUnoccludedPoints(
            target: target,
            points: [point],
            allowFocusFallback: allowFocusFallback,
            restoreFocus: restoreFocus,
            ignoreHumanIdle: ignoreHumanIdle,
            body
        )
    }

    public func withUnoccludedPoints(
        target: CanonicalTarget,
        points: [CGPoint],
        allowFocusFallback: Bool,
        restoreFocus: Bool,
        ignoreHumanIdle: Bool,
        requireActiveFocus: Bool = false,
        _ body: () throws -> Void
    ) throws -> (focusSwitched: Bool, focusRestored: Bool) {
        try enforceHumanIdleGuard(ignore: ignoreHumanIdle)
        let wid = target.windowId ?? 0

        func attachedSheetIdsForTarget() -> Set<Int> {
            guard wid > 0, AXIsProcessTrusted() else { return [] }
            let appEl = AXUIElementCreateApplication(target.pid)
            AXUIElementSetMessagingTimeout(appEl, 0.5)
            guard let wins = ax.copyAttr(appEl, kAXWindowsAttribute) as? [AXUIElement] else { return [] }
            if let targetWin = wins.first(where: { ax.axWindowId(of: $0) == wid }) {
                return ax.attachedSheetWindowIds(for: targetWin)
            }
            return []
        }

        func evaluatePoints() throws -> String? {
            let cgList = ax.cgWindowList()
            let sheetIds = attachedSheetIdsForTarget()
            for pt in points {
                switch ax.checkPointForWindow(point: pt, targetWindowId: wid, cgList: cgList, allowedSheetWindowIds: sheetIds) {
                case .clear:
                    continue
                case .outOfBounds(let wb):
                    throw DriverError(
                        .config,
                        "Target point (\(Int(pt.x)),\(Int(pt.y))) lies outside '\(target.name)' window \(wid) bounds [\(wb.x),\(wb.y),\(wb.w),\(wb.h)]; refused to inject HID event into another app.",
                        hint: "Pass coordinates inside the target window bounds or use semantic 'act' refs."
                    )
                case .offScreen:
                    throw DriverError(
                        .actionFailed,
                        "Target window \(wid) of '\(target.name)' is off-screen, minimized, or on another Space; refused to inject HID event.",
                        hint: "Unminimize/focus the target window first or use semantic 'act'."
                    )
                case .occluded(let owner):
                    return owner
                }
            }
            return nil
        }

        let occluder = try evaluatePoints()
        let prevFrontPid = ax.frontmostPid()
        let needsActivation = (occluder != nil) || (requireActiveFocus && prevFrontPid != target.pid)

        if !needsActivation {
            try body()
            return (false, false)
        }

        guard allowFocusFallback else {
            let pt = points.first ?? .zero
            if let occ = occluder {
                throw DriverError(
                    .actionFailed,
                    "Target point (\(Int(pt.x)),\(Int(pt.y))) in '\(target.name)' is occluded by '\(occ)'; refused to click into another window.",
                    hint: "Focus the target window first or omit --no-focus-fallback so agent-driver can transiently raise and restore focus."
                )
            }
            throw DriverError(
                .actionFailed,
                "Continuous pointer stroke on unfocused window '\(target.name)' requires active focus to prevent dropped events, but allow_focus_fallback=false.",
                hint: "Focus the target window first or omit --no-focus-fallback so agent-driver can transiently activate and restore focus."
            )
        }

        let focusSwitched = (prevFrontPid != target.pid)
        if wid > 0 {
            let appEl = AXUIElementCreateApplication(target.pid)
            AXUIElementSetMessagingTimeout(appEl, 1.0)
            if let wins = ax.copyAttr(appEl, kAXWindowsAttribute) as? [AXUIElement],
               let targetWin = wins.first(where: { ax.axWindowId(of: $0) == wid }) {
                _ = AXUIElementSetAttributeValue(targetWin, kAXMainAttribute as CFString, kCFBooleanTrue)
                _ = AXUIElementPerformAction(targetWin, kAXRaiseAction as CFString)
            }
        }
        if focusSwitched {
            _ = ax.activateApp(pid: target.pid)
        }
        let deadline = Date().addingTimeInterval(0.8)
        while Date() < deadline {
            let frontOk = !focusSwitched || ax.isAppFrontmost(pid: target.pid)
            let clearOk = (try? evaluatePoints()) == nil
            if frontOk && clearOk { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        if focusSwitched {
            // Allow newly activated AppKit/Chromium window to settle responder chain before HID mouseDown.
            Thread.sleep(forTimeInterval: 0.04)
        }

        func restoreFocusIfNeeded() -> Bool {
            guard restoreFocus, focusSwitched, let prevPid = prevFrontPid, prevPid != target.pid else { return false }
            guard ax.isAppFrontmost(pid: target.pid) else { return false }
            _ = ax.activateApp(pid: prevPid)
            let restoreDeadline = Date().addingTimeInterval(0.6)
            while Date() < restoreDeadline {
                if ax.isAppFrontmost(pid: prevPid) { break }
                Thread.sleep(forTimeInterval: 0.01)
            }
            return ax.isAppFrontmost(pid: prevPid)
        }

        do {
            if let stillOccludedBy = try evaluatePoints() {
                let pt = points.first ?? .zero
                throw DriverError(
                    .actionFailed,
                    "Target point (\(Int(pt.x)),\(Int(pt.y))) remained occluded by '\(stillOccludedBy)' after raising '\(target.name)'.",
                    hint: "Move/unocclude the window or use semantic 'act --op press' instead of coordinate click."
                )
            }
            try body()
        } catch {
            _ = restoreFocusIfNeeded()
            throw error
        }
        let focusRestored = restoreFocusIfNeeded()
        return (focusSwitched, focusRestored)
    }

    public func enforceHumanIdleGuard(thresholdMs: Int = 800, maxWaitMs: Int = 2500, ignore: Bool) throws {
        if ignore { return }
        let deadline = Date().addingTimeInterval(Double(maxWaitMs) / 1000.0)
        while Date() < deadline {
            if sessionGuard.humanIdleMs() >= thresholdMs { return }
            Thread.sleep(forTimeInterval: 0.08)
        }
        throw DriverError(
            .humanOverride,
            "Active human keyboard/mouse input detected; refused to steal focus or inject HID events.",
            hint: "Pause user input briefly and retry, or pass --ignore-human-idle if running unattended.",
            data: ["human_idle_ms": sessionGuard.humanIdleMs()]
        )
    }

    public static func resolveScreenPoint(
        x: Double,
        y: Double,
        coordSpace: String,
        windowBounds: RectDTO?
    ) throws -> CGPoint {
        guard x.isFinite, y.isFinite else {
            throw DriverError(.config, "Coordinates x and y must be finite numbers.")
        }
        switch coordSpace.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "", "screen":
            return CGPoint(x: x, y: y)
        case "window":
            guard let wb = windowBounds, wb.w > 0, wb.h > 0 else {
                throw DriverError(.config, "coord_space=window requires valid target window bounds.")
            }
            return CGPoint(x: Double(wb.x) + x, y: Double(wb.y) + y)
        case "normalized":
            guard let wb = windowBounds, wb.w > 0, wb.h > 0 else {
                throw DriverError(.config, "coord_space=normalized requires valid target window bounds.")
            }
            guard (0.0...1.0).contains(x), (0.0...1.0).contains(y) else {
                throw DriverError(.config, "Normalized coordinates must be in [0.0, 1.0], got (\(x), \(y)).")
            }
            // Clamp slightly inside right/bottom edge so x=1.0/y=1.0 stays strictly within CGRect.contains
            let maxX = max(0.0, Double(wb.w - 1))
            let maxY = max(0.0, Double(wb.h - 1))
            return CGPoint(x: Double(wb.x) + x * maxX, y: Double(wb.y) + y * maxY)
        default:
            throw DriverError(.config, "Unsupported coord_space '\(coordSpace)'. Expected screen|window|normalized.")
        }
    }

    public static func parseMouseButton(_ raw: String?) throws -> CGMouseButton {
        let norm = (raw ?? "left").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch norm {
        case "", "left": return .left
        case "right": return .right
        case "center", "middle": return .center
        default: throw DriverError(.config, "Unsupported mouse button '\(norm)'. Expected left|right|center.")
        }
    }

    public static func parseModifiers(_ raw: String?) throws -> CGEventFlags {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return [] }
        let tokens = raw.lowercased().split { $0 == "," || $0 == "+" }.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        var flags: CGEventFlags = []
        for tok in tokens {
            switch tok {
            case "cmd", "command", "meta", "super": flags.insert(.maskCommand)
            case "ctrl", "control": flags.insert(.maskControl)
            case "opt", "option", "alt": flags.insert(.maskAlternate)
            case "shift": flags.insert(.maskShift)
            default:
                throw DriverError(.config, "Unsupported modifier '\(tok)'. Expected cmd|ctrl|opt|shift.")
            }
        }
        return flags
    }

    public struct StrokeSample: Equatable {
        public let point: CGPoint
        public let isCornerVertex: Bool

        public init(point: CGPoint, isCornerVertex: Bool) {
            self.point = point
            self.isCornerVertex = isCornerVertex
        }
    }

    /// Identifies interior waypoints with a sharp turning angle (> `angleThresholdDeg`) so 60Hz OS/browser
    /// pointer-drag coalescers cannot merge an incoming corner with the outgoing rebound segment.
    public static func cornerVertexIndices(in waypoints: [CGPoint], angleThresholdDeg: Double = 15.0) -> Set<Int> {
        guard waypoints.count >= 3 else { return [] }
        let cosThreshold = cos(angleThresholdDeg * .pi / 180.0)
        var corners = Set<Int>()
        for i in 1..<(waypoints.count - 1) {
            let ax = waypoints[i].x - waypoints[i - 1].x
            let ay = waypoints[i].y - waypoints[i - 1].y
            let bx = waypoints[i + 1].x - waypoints[i].x
            let by = waypoints[i + 1].y - waypoints[i].y
            let la = hypot(ax, ay)
            let lb = hypot(bx, by)
            if la < 1e-6 || lb < 1e-6 { continue }
            let cosAngle = (ax * bx + ay * by) / (la * lb)
            if cosAngle < cosThreshold {
                corners.insert(i)
            }
        }
        return corners
    }

    /// Interpolates waypoints into ordered stroke samples while tagging sharp interior corner vertices.
    public static func buildStrokeSamples(_ waypoints: [CGPoint], explicitSteps: Int?, maxTotalPoints: Int = 4000) -> [StrokeSample] {
        guard waypoints.count >= 2 else {
            return waypoints.map { StrokeSample(point: $0, isCornerVertex: false) }
        }
        let corners = cornerVertexIndices(in: waypoints)
        let segCount = waypoints.count - 1
        let maxPerSeg = max(1, min(explicitSteps != nil ? 50 : 24, maxTotalPoints / max(1, segCount)))
        var out: [StrokeSample] = [StrokeSample(point: waypoints[0], isCornerVertex: false)]
        for i in 0..<segCount {
            let a = waypoints[i]
            let b = waypoints[i + 1]
            let steps: Int
            if let explicit = explicitSteps {
                steps = max(1, min(explicit, maxPerSeg))
            } else {
                let dist = hypot(b.x - a.x, b.y - a.y)
                steps = max(1, min(maxPerSeg, Int((dist / 24.0).rounded(.up))))
            }
            for s in 1...steps {
                let t = Double(s) / Double(steps)
                let pt = (s == steps) ? b : CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
                let isCorner = (s == steps) && corners.contains(i + 1)
                out.append(StrokeSample(point: pt, isCornerVertex: isCorner))
            }
        }
        return out
    }

    public static func interpolatePolyline(_ waypoints: [CGPoint], stepsPerSegment: Int, maxTotalPoints: Int = 4000) -> [CGPoint] {
        guard waypoints.count >= 2 else { return waypoints }
        let segCount = waypoints.count - 1
        let safeSteps = max(1, min(stepsPerSegment, max(1, maxTotalPoints / max(1, segCount))))
        var out: [CGPoint] = [waypoints[0]]
        out.reserveCapacity(min(maxTotalPoints, segCount * safeSteps + 1))
        for i in 0..<segCount {
            let a = waypoints[i]
            let b = waypoints[i + 1]
            for s in 1...safeSteps {
                let t = Double(s) / Double(safeSteps)
                out.append(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
            }
        }
        return out
    }

    /// Adaptive polyline interpolation: ~1 step per 24 pts (clamped 1..24) when `explicitSteps` is omitted,
    /// so sparse shapes draw smoothly without requiring `--steps` while dense curves keep 1:1 fidelity.
    public static func interpolatePolylineAdaptive(_ waypoints: [CGPoint], explicitSteps: Int?, maxTotalPoints: Int = 4000) -> [CGPoint] {
        buildStrokeSamples(waypoints, explicitSteps: explicitSteps, maxTotalPoints: maxTotalPoints).map { $0.point }
    }

    private static func mouseEventTypes(for button: CGMouseButton) -> (down: CGEventType, drag: CGEventType, up: CGEventType) {
        switch button {
        case .right: return (.rightMouseDown, .rightMouseDragged, .rightMouseUp)
        case .center: return (.otherMouseDown, .otherMouseDragged, .otherMouseUp)
        default: return (.leftMouseDown, .leftMouseDragged, .leftMouseUp)
        }
    }

    public func performInput(
        target: CanonicalTarget,
        op: String,
        params: [String: Any],
        guards: GuardContext,
        cancelFlag: @escaping () -> Bool = { false }
    ) throws -> InputOutcome {
        guard sessionGuard.hasPostEventAccessCached() else {
            throw DriverError(.permission, "Input Monitoring (PostEvent) permission is not granted for AgentDriver.app.", hint: "Run: agent-driver grant --wait-sec 120")
        }

        let restoreFocus = (params["restore_focus"] as? Bool) ?? true
        let allowFocusFallback = (params["allow_focus_fallback"] as? Bool) ?? true
        let coordSpace = (params["coord_space"] as? String) ?? "screen"
        let winBounds = RectDTO.fromDict(params["_window_bounds"] as? [String: Any])

        switch op {
        case "type":
            guard let text = params["text"] as? String else {
                throw DriverError(.config, "ui.input op=type requires 'text'.")
            }
            let routeViaSheet = try prepareKeyboardTarget(target: target, checkSheet: allowFocusFallback)
            if routeViaSheet && allowFocusFallback {
                return try typeViaHidForSheet(target: target, text: text, restoreFocus: restoreFocus, ignoreHumanIdle: guards.ignoreHumanIdle)
            }
            return try postUnicodeToPid(pid: target.pid, text: text)

        case "paste":
            guard let text = params["text"] as? String else {
                throw DriverError(.config, "ui.input op=paste requires 'text'.")
            }
            guard allowFocusFallback else {
                throw DriverError(.actionFailed, "Paste requires transient focus activation, but allow_focus_fallback=false.", hint: "Use --op type for background postToPid typing, or enable focus fallback.")
            }
            return try pasteWithThreePointFocusGuard(target: target, text: text, restoreFocus: restoreFocus, ignoreHumanIdle: guards.ignoreHumanIdle)

        case "hotkey", "key_press":
            guard let keys = params["keys"] as? String, !keys.isEmpty else {
                throw DriverError(.config, "ui.input op=\(op) requires 'keys'.")
            }
            let routeViaSheet = try prepareKeyboardTarget(target: target, checkSheet: allowFocusFallback)
            if routeViaSheet && allowFocusFallback {
                return try sendKeyComboViaHidForSheet(target: target, combo: keys, restoreFocus: restoreFocus, ignoreHumanIdle: guards.ignoreHumanIdle)
            }
            return try sendKeyCombo(pid: target.pid, combo: keys)

        case "key_down", "key_up":
            guard let keys = params["keys"] as? String, !keys.isEmpty else {
                throw DriverError(.config, "ui.input op=\(op) requires 'keys'.")
            }
            try ensureTargetWindowMain(target: target)
            return try sendKeyEdge(pid: target.pid, combo: keys, isDown: op == "key_down")

        case "move_xy":
            guard let x = (params["x"] as? NSNumber)?.doubleValue,
                  let y = (params["y"] as? NSNumber)?.doubleValue else {
                throw DriverError(.config, "ui.input op=move_xy requires 'x' and 'y'.")
            }
            let pt = try Self.resolveScreenPoint(x: x, y: y, coordSpace: coordSpace, windowBounds: winBounds)
            let focus = try withUnoccludedPoint(target: target, point: pt, allowFocusFallback: allowFocusFallback, restoreFocus: restoreFocus, ignoreHumanIdle: guards.ignoreHumanIdle) {
                if let moveEv = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) {
                    moveEv.post(tap: .cghidEventTap)
                }
            }
            return InputOutcome(methodUsed: "cg_move_xy", focusSwitched: focus.focusSwitched, focusRestored: focus.focusRestored, clipboardRestored: false)

        case "click_xy":
            guard let x = (params["x"] as? NSNumber)?.doubleValue,
                  let y = (params["y"] as? NSNumber)?.doubleValue else {
                throw DriverError(.config, "ui.input op=click_xy requires 'x' and 'y'.")
            }
            let button = try Self.parseMouseButton(params["button"] as? String)
            let modifiers = try Self.parseModifiers(params["modifiers"] as? String)
            let clicks = (params["clicks"] as? NSNumber)?.intValue ?? 1
            guard (1...3).contains(clicks) else {
                throw DriverError(.config, "ui.input op=click_xy '--clicks' must be 1, 2, or 3.")
            }
            let pt = try Self.resolveScreenPoint(x: x, y: y, coordSpace: coordSpace, windowBounds: winBounds)
            let focus = try withUnoccludedPoint(target: target, point: pt, allowFocusFallback: allowFocusFallback, restoreFocus: restoreFocus, ignoreHumanIdle: guards.ignoreHumanIdle) {
                try self.clickPoint(pt, button: button, clickCount: clicks, flags: modifiers)
            }
            return InputOutcome(methodUsed: "cg_click_xy", focusSwitched: focus.focusSwitched, focusRestored: focus.focusRestored, clipboardRestored: false)

        case "mouse_down", "mouse_up":
            guard let x = (params["x"] as? NSNumber)?.doubleValue,
                  let y = (params["y"] as? NSNumber)?.doubleValue else {
                throw DriverError(.config, "ui.input op=\(op) requires 'x' and 'y'.")
            }
            let button = try Self.parseMouseButton(params["button"] as? String)
            let modifiers = try Self.parseModifiers(params["modifiers"] as? String)
            let pt = try Self.resolveScreenPoint(x: x, y: y, coordSpace: coordSpace, windowBounds: winBounds)
            let evTypes = Self.mouseEventTypes(for: button)
            let isDown = (op == "mouse_down")
            let focus = try withUnoccludedPoint(target: target, point: pt, allowFocusFallback: allowFocusFallback, restoreFocus: restoreFocus, ignoreHumanIdle: guards.ignoreHumanIdle) {
                if let ev = CGEvent(mouseEventSource: nil, mouseType: isDown ? evTypes.down : evTypes.up, mouseCursorPosition: pt, mouseButton: button) {
                    ev.flags = modifiers
                    if isDown { self.recordMouseDown(button) } else { self.recordMouseUp(button) }
                    ev.post(tap: .cghidEventTap)
                }
            }
            return InputOutcome(methodUsed: "cg_\(op)", focusSwitched: focus.focusSwitched, focusRestored: focus.focusRestored, clipboardRestored: false)

        case "scroll_xy":
            guard let x = (params["x"] as? NSNumber)?.doubleValue,
                  let y = (params["y"] as? NSNumber)?.doubleValue else {
                throw DriverError(.config, "ui.input op=scroll_xy requires 'x' and 'y'.")
            }
            let dx = (params["dx"] as? NSNumber)?.int32Value ?? 0
            let dy = (params["dy"] as? NSNumber)?.int32Value ?? -3
            let pt = try Self.resolveScreenPoint(x: x, y: y, coordSpace: coordSpace, windowBounds: winBounds)
            let focus = try withUnoccludedPoint(target: target, point: pt, allowFocusFallback: allowFocusFallback, restoreFocus: restoreFocus, ignoreHumanIdle: guards.ignoreHumanIdle) {
                if let moveEv = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) { moveEv.post(tap: .cghidEventTap) }
                if let scrollEv = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) { scrollEv.post(tap: .cghidEventTap) }
            }
            return InputOutcome(methodUsed: "cg_scroll_xy", focusSwitched: focus.focusSwitched, focusRestored: focus.focusRestored, clipboardRestored: false)

        case "drag_xy":
            guard let x = (params["x"] as? NSNumber)?.doubleValue,
                  let y = (params["y"] as? NSNumber)?.doubleValue,
                  let dx = (params["dx"] as? NSNumber)?.doubleValue,
                  let dy = (params["dy"] as? NSNumber)?.doubleValue,
                  dx.isFinite, dy.isFinite else {
                throw DriverError(.config, "ui.input op=drag_xy requires finite 'x', 'y', 'dx', 'dy'.")
            }
            let button = try Self.parseMouseButton(params["button"] as? String)
            let modifiers = try Self.parseModifiers(params["modifiers"] as? String)
            let steps = max(1, min((params["steps"] as? NSNumber)?.intValue ?? 12, 200))
            let durationMs = max(10, min((params["duration_ms"] as? NSNumber)?.intValue ?? 120, 30000))
            let p0 = try Self.resolveScreenPoint(x: x, y: y, coordSpace: coordSpace, windowBounds: winBounds)
            let p1 = try Self.resolveScreenPoint(x: x + dx, y: y + dy, coordSpace: coordSpace, windowBounds: winBounds)
            let stroke = Self.interpolatePolyline([p0, p1], stepsPerSegment: steps).map {
                Self.StrokeSample(point: $0, isCornerVertex: false)
            }
            let focus = try performStroke(
                target: target,
                samples: stroke,
                guardPoints: [p0, p1],
                button: button,
                modifiers: modifiers,
                durationMs: durationMs,
                allowFocusFallback: allowFocusFallback,
                restoreFocus: restoreFocus,
                ignoreHumanIdle: guards.ignoreHumanIdle,
                cancelFlag: cancelFlag
            )
            return InputOutcome(methodUsed: "cg_drag_xy", focusSwitched: focus.focusSwitched, focusRestored: focus.focusRestored, clipboardRestored: false)

        case "draw_path":
            guard let rawArr = params["path"] as? [Any], rawArr.count >= 2 else {
                throw DriverError(.config, "ui.input op=draw_path requires 'path' array with at least 2 [x,y] points.")
            }
            guard rawArr.count <= 2000 else {
                throw DriverError(.config, "ui.input op=draw_path supports at most 2000 waypoints (got \(rawArr.count)).")
            }
            var waypoints: [CGPoint] = []
            waypoints.reserveCapacity(rawArr.count)
            for (idx, item) in rawArr.enumerated() {
                let rx: Double
                let ry: Double
                if let pair = item as? [Any], pair.count == 2,
                   let px = (pair[0] as? NSNumber)?.doubleValue,
                   let py = (pair[1] as? NSNumber)?.doubleValue {
                    rx = px; ry = py
                } else if let dict = item as? [String: Any],
                          let px = (dict["x"] as? NSNumber)?.doubleValue,
                          let py = (dict["y"] as? NSNumber)?.doubleValue {
                    rx = px; ry = py
                } else {
                    throw DriverError(.config, "Invalid draw_path waypoint at index \(idx); expected [x, y] or {\"x\": ..., \"y\": ...}.")
                }
                waypoints.append(try Self.resolveScreenPoint(x: rx, y: ry, coordSpace: coordSpace, windowBounds: winBounds))
            }
            let button = try Self.parseMouseButton(params["button"] as? String)
            let modifiers = try Self.parseModifiers(params["modifiers"] as? String)
            let explicitSteps = (params["steps"] as? NSNumber)?.intValue
            let stroke = Self.buildStrokeSamples(waypoints, explicitSteps: explicitSteps)
            let defaultDur = max(120, min(5000, stroke.count * 8))
            let durationMs = max(10, min((params["duration_ms"] as? NSNumber)?.intValue ?? defaultDur, 30000))
            let focus = try performStroke(
                target: target,
                samples: stroke,
                guardPoints: waypoints,
                button: button,
                modifiers: modifiers,
                durationMs: durationMs,
                allowFocusFallback: allowFocusFallback,
                restoreFocus: restoreFocus,
                ignoreHumanIdle: guards.ignoreHumanIdle,
                cancelFlag: cancelFlag
            )
            return InputOutcome(methodUsed: "cg_draw_path", focusSwitched: focus.focusSwitched, focusRestored: focus.focusRestored, clipboardRestored: false)

        default:
            throw DriverError(.config, "Unsupported ui.input op '\(op)'.")
        }
    }

    private func performStroke(
        target: CanonicalTarget,
        samples: [StrokeSample],
        guardPoints: [CGPoint],
        button: CGMouseButton,
        modifiers: CGEventFlags,
        durationMs: Int,
        allowFocusFallback: Bool,
        restoreFocus: Bool,
        ignoreHumanIdle: Bool,
        cancelFlag: @escaping () -> Bool
    ) throws -> (focusSwitched: Bool, focusRestored: Bool) {
        guard let first = samples.first?.point, samples.count >= 2 else {
            throw DriverError(.config, "Stroke requires at least 2 points.")
        }
        let evTypes = Self.mouseEventTypes(for: button)
        let cornerCount = samples.reduce(0) { $0 + ($1.isCornerVertex ? 1 : 0) }
        // Dwell ~1.7 60Hz frames (~28ms) at sharp vertices and emit a confirming mid-dwell drag sample
        // so OS/Chromium drag coalescing latches the exact corner vertex within <= 1px.
        let cornerDwellSec = cornerCount > 0 ? min(0.028, 0.45 / Double(cornerCount)) : 0.0
        let totalCornerDwellSec = Double(cornerCount) * cornerDwellSec
        let moveBudgetSec = max(0.0, Double(durationMs) / 1000.0 - totalCornerDwellSec)
        let stepDelay = moveBudgetSec / Double(max(1, samples.count - 1))

        // Guard both explicit waypoints AND up to 16 evenly spaced interior samples so a diagonal stroke
        // can never cross an occluding window whose edges lie strictly between two unoccluded waypoints.
        var checkedPoints = guardPoints
        if samples.count > 2 {
            let strideStep = max(1, samples.count / 16)
            var idx = strideStep
            while idx < samples.count - 1 {
                checkedPoints.append(samples[idx].point)
                idx += strideStep
            }
        }

        return try withUnoccludedPoints(
            target: target,
            points: checkedPoints,
            allowFocusFallback: allowFocusFallback,
            restoreFocus: restoreFocus,
            ignoreHumanIdle: ignoreHumanIdle,
            requireActiveFocus: true
        ) {
            let src = CGEventSource(stateID: .hidSystemState)
            let eventNum = Int64(Int32.random(in: 1...Int32.max))
            var lastPt = first
            if let moveEv = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: first, mouseButton: button) {
                moveEv.flags = modifiers
                moveEv.post(tap: .cghidEventTap)
            }
            Thread.sleep(forTimeInterval: 0.020)

            self.recordMouseDown(button)
            defer {
                if let up = CGEvent(mouseEventSource: src, mouseType: evTypes.up, mouseCursorPosition: lastPt, mouseButton: button) {
                    up.flags = modifiers
                    up.setIntegerValueField(.mouseEventClickState, value: 1)
                    up.setIntegerValueField(.mouseEventNumber, value: eventNum)
                    up.post(tap: .cghidEventTap)
                }
                self.recordMouseUp(button)
                // Flush mouseUp across WindowServer -> Chromium/AppKit compositor before restoring focus.
                Thread.sleep(forTimeInterval: 0.050)
            }
            if let down = CGEvent(mouseEventSource: src, mouseType: evTypes.down, mouseCursorPosition: first, mouseButton: button) {
                down.flags = modifiers
                down.setIntegerValueField(.mouseEventClickState, value: 1)
                down.setIntegerValueField(.mouseEventNumber, value: eventNum)
                down.post(tap: .cghidEventTap)
            }
            Thread.sleep(forTimeInterval: 0.020)

            for sample in samples.dropFirst() {
                if cancelFlag() {
                    throw DriverError(.actionFailed, "Pointer stroke cancelled by kill_switch or daemon shutdown.")
                }
                if stepDelay > 0 {
                    Thread.sleep(forTimeInterval: stepDelay)
                }
                lastPt = sample.point
                if let drag = CGEvent(mouseEventSource: src, mouseType: evTypes.drag, mouseCursorPosition: sample.point, mouseButton: button) {
                    drag.flags = modifiers
                    drag.setIntegerValueField(.mouseEventClickState, value: 1)
                    drag.setIntegerValueField(.mouseEventNumber, value: eventNum)
                    drag.post(tap: .cghidEventTap)
                }
                if sample.isCornerVertex && cornerDwellSec > 0 {
                    Thread.sleep(forTimeInterval: cornerDwellSec * 0.5)
                    if let confirm = CGEvent(mouseEventSource: src, mouseType: evTypes.drag, mouseCursorPosition: sample.point, mouseButton: button) {
                        confirm.flags = modifiers
                        confirm.setIntegerValueField(.mouseEventClickState, value: 1)
                        confirm.setIntegerValueField(.mouseEventNumber, value: eventNum)
                        confirm.post(tap: .cghidEventTap)
                    }
                    Thread.sleep(forTimeInterval: cornerDwellSec * 0.5)
                }
            }
            Thread.sleep(forTimeInterval: 0.020)
        }
    }

    private func sendKeyEdge(pid: Int32, combo: String, isDown: Bool) throws -> InputOutcome {
        let tokens = combo.lowercased().split(separator: "+").map { String($0).trimmingCharacters(in: .whitespaces) }
        var flags: CGEventFlags = []
        var keyToken: String? = nil
        for tok in tokens {
            switch tok {
            case "cmd", "command", "meta", "super": flags.insert(.maskCommand)
            case "ctrl", "control": flags.insert(.maskControl)
            case "opt", "option", "alt": flags.insert(.maskAlternate)
            case "shift": flags.insert(.maskShift)
            default: keyToken = tok
            }
        }
        guard let k = keyToken, let keyCode = Self.keyCodeFor(k) else {
            throw DriverError(.config, "Unsupported key token in '\(combo)'.")
        }
        let src = CGEventSource(stateID: .privateState)
        guard let ev = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: isDown) else {
            throw DriverError(.actionFailed, "Failed to construct key CGEvent.")
        }
        ev.flags = flags
        if isDown { recordKeyDown(keyCode, pid: pid) } else { recordKeyUp(keyCode, pid: pid) }
        ev.postToPid(pid)
        return InputOutcome(methodUsed: isDown ? "post_to_pid_key_down" : "post_to_pid_key_up", focusSwitched: false, focusRestored: false, clipboardRestored: false)
    }

    /// Splits a line into bounded UTF-16 chunks without ever splitting a surrogate pair (e.g. Emoji).
    public static func utf16Chunks(_ line: String, maxUnits: Int = 20) -> [[UInt16]] {
        let units = Array(line.utf16)
        guard !units.isEmpty else { return [] }
        let limit = max(2, maxUnits)
        var chunks: [[UInt16]] = []
        var idx = 0
        while idx < units.count {
            var end = min(units.count, idx + limit)
            if end < units.count && (0xD800...0xDBFF).contains(units[end - 1]) {
                end -= 1
            }
            if end <= idx {
                end = min(units.count, idx + 2)
            }
            chunks.append(Array(units[idx..<end]))
            idx = end
        }
        return chunks
    }

    /// Normalizes CRLF (`\r\n`) and bare CR (`\r`) into LF (`\n`) lines so embedded control chars
    /// never truncate trailing Unicode characters inside AppKit's `keyDown:` handler.
    public static func normalizedLines(_ text: String) -> [String] {
        text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
    }

    private func postUnicodeToPid(pid: Int32, text: String) throws -> InputOutcome {
        let src = CGEventSource(stateID: .privateState)
        let lines = Self.normalizedLines(text)
        for (lineIdx, line) in lines.enumerated() {
            let chunks = Self.utf16Chunks(line, maxUnits: 40)
            for (chunkIdx, rawChunk) in chunks.enumerated() {
                var chunk = rawChunk
                guard let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
                      let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) else {
                    throw DriverError(.actionFailed, "Failed to construct CGEvent for Unicode typing.")
                }
                down.flags = []
                up.flags = []
                down.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
                up.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
                down.postToPid(pid)
                up.postToPid(pid)
                if chunkIdx + 1 < chunks.count { Thread.sleep(forTimeInterval: 0.001) }
            }
            if lineIdx + 1 < lines.count {
                if !chunks.isEmpty { Thread.sleep(forTimeInterval: 0.001) }
                try postVirtualKeyToPid(pid: pid, keyCode: CGKeyCode(kVK_Return), flags: [])
                Thread.sleep(forTimeInterval: 0.001)
            }
        }
        return InputOutcome(methodUsed: "post_to_pid", focusSwitched: false, focusRestored: false, clipboardRestored: false)
    }

    private func pasteWithThreePointFocusGuard(target: CanonicalTarget, text: String, restoreFocus: Bool, ignoreHumanIdle: Bool) throws -> InputOutcome {
        let targetPid = target.pid
        try enforceHumanIdleGuard(ignore: ignoreHumanIdle)
        let savedClipboard = try clipboardGuard.capture()

        // Pre-verify & promote target window before activation so macOS activates directly onto the right window.
        try ensureTargetWindowMain(target: target)

        let prevFrontPid = ax.frontmostPid()
        let needSwitch = (prevFrontPid != targetPid)
        var focusSwitched = false
        var focusRestored = false

        if needSwitch {
            guard NSRunningApplication(processIdentifier: targetPid) != nil else {
                throw DriverError(.targetNotFound, "Target pid \(targetPid) is no longer running.")
            }
            _ = ax.activateApp(pid: targetPid)
            let deadline = Date().addingTimeInterval(1.0)
            while Date() < deadline {
                if ax.isAppFrontmost(pid: targetPid) { break }
                Thread.sleep(forTimeInterval: 0.003)
            }
            focusSwitched = true
        }

        if !ax.isAppFrontmost(pid: targetPid) {
            throw DriverError(.humanOverride, "Target pid \(targetPid) did not hold frontmost focus prior to paste.", hint: "Retry when user is not switching windows.")
        }

        let isChromiumOrElectron = DarwinAXHelpers.isLikelyChromiumOrElectron(appPath: target.appPath, bundleId: target.bundleId)
        let writtenChangeCount = clipboardGuard.writeTemporaryText(text)
        var clipboardRestored = false
        do {
            if focusSwitched {
                // Allow newly activated renderers to claim first-responder before Cmd+V.
                Thread.sleep(forTimeInterval: isChromiumOrElectron ? 0.035 : 0.010)
            }
            guard ax.isAppFrontmost(pid: targetPid) else {
                throw DriverError(
                    .humanOverride,
                    "Target pid \(targetPid) lost frontmost focus before Cmd+V injection; clipboard restored safely.",
                    hint: "Retry when user is not switching windows."
                )
            }
            // Event-driven confirmation via persistent DarwinAXObserverHub filtering STRICTLY for
            // AXValueChanged / AXSelectedTextChanged (zero per-call observer IPC, immune to Electron layout noise).
            let pasteSettle = DarwinSettleSession(pid: targetPid, valueMutationsOnly: true)
            defer { pasteSettle?.cancel() }
            try postVirtualKeyToHid(keyCode: CGKeyCode(kVK_ANSI_V), flags: .maskCommand)
            let fallbackCapMs = isChromiumOrElectron ? (focusSwitched ? 220 : 180) : (focusSwitched ? 90 : 70)
            let settleQuietMs = isChromiumOrElectron ? 25 : 15
            if let settle = pasteSettle {
                settle.wait(settleMs: fallbackCapMs, quietMs: settleQuietMs, anchorAtWaitStart: true)
            } else {
                Thread.sleep(forTimeInterval: Double(fallbackCapMs) / 1000.0)
            }
        } catch {
            _ = clipboardGuard.restore(savedClipboard, expectedChangeCount: writtenChangeCount)
            if restoreFocus && focusSwitched, let prevPid = prevFrontPid, ax.isAppFrontmost(pid: targetPid) {
                _ = ax.activateApp(pid: prevPid)
            }
            throw error
        }

        clipboardRestored = clipboardGuard.restore(savedClipboard, expectedChangeCount: writtenChangeCount)

        if restoreFocus && focusSwitched, let prevPid = prevFrontPid, ax.isAppFrontmost(pid: targetPid) {
            _ = ax.activateApp(pid: prevPid)
            let deadline = Date().addingTimeInterval(0.6)
            while Date() < deadline {
                if ax.isAppFrontmost(pid: prevPid) { break }
                Thread.sleep(forTimeInterval: 0.003)
            }
            focusRestored = ax.isAppFrontmost(pid: prevPid)
        }

        let warn: String? = clipboardRestored ? nil : "User modified clipboard during paste; skipped restore to avoid overwriting newer clipboard content."
        return InputOutcome(
            methodUsed: "focus_paste",
            focusSwitched: focusSwitched,
            focusRestored: focusRestored,
            clipboardRestored: clipboardRestored,
            clipboardWarning: warn
        )
    }

    private func withTransientAppFocus(
        target: CanonicalTarget,
        restoreFocus: Bool,
        ignoreHumanIdle: Bool,
        _ body: () throws -> Void
    ) throws -> (focusSwitched: Bool, focusRestored: Bool) {
        try enforceHumanIdleGuard(ignore: ignoreHumanIdle)
        let prevFrontPid = ax.frontmostPid()
        let focusSwitched = (prevFrontPid != target.pid)
        if focusSwitched {
            guard NSRunningApplication(processIdentifier: target.pid) != nil else {
                throw DriverError(.targetNotFound, "Target pid \(target.pid) is no longer running.")
            }
            _ = ax.activateApp(pid: target.pid)
            let deadline = Date().addingTimeInterval(0.8)
            while Date() < deadline {
                if ax.isAppFrontmost(pid: target.pid) { break }
                Thread.sleep(forTimeInterval: 0.005)
            }
            if !ax.isAppFrontmost(pid: target.pid) {
                throw DriverError(.humanOverride, "Target pid \(target.pid) did not hold frontmost focus for sheet input.", hint: "Retry when user is not switching windows.")
            }
            Thread.sleep(forTimeInterval: 0.04)
        }

        func restoreIfNeeded() -> Bool {
            guard restoreFocus, focusSwitched, let prevPid = prevFrontPid, prevPid != target.pid else { return false }
            guard ax.isAppFrontmost(pid: target.pid) else { return false }
            _ = ax.activateApp(pid: prevPid)
            let deadline = Date().addingTimeInterval(0.6)
            while Date() < deadline {
                if ax.isAppFrontmost(pid: prevPid) { break }
                Thread.sleep(forTimeInterval: 0.005)
            }
            return ax.isAppFrontmost(pid: prevPid)
        }

        do {
            try body()
        } catch {
            _ = restoreIfNeeded()
            throw error
        }
        let focusRestored = restoreIfNeeded()
        return (focusSwitched, focusRestored)
    }

    private func typeViaHidForSheet(target: CanonicalTarget, text: String, restoreFocus: Bool, ignoreHumanIdle: Bool) throws -> InputOutcome {
        let focus = try withTransientAppFocus(target: target, restoreFocus: restoreFocus, ignoreHumanIdle: ignoreHumanIdle) {
            let src = CGEventSource(stateID: .privateState)
            let lines = text.components(separatedBy: "\n")
            for (lineIdx, line) in lines.enumerated() {
                let chunks = Self.utf16Chunks(line, maxUnits: 20)
                for (chunkIdx, rawChunk) in chunks.enumerated() {
                    var chunk = rawChunk
                    guard let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
                          let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) else {
                        throw DriverError(.actionFailed, "Failed to construct HID CGEvent for sheet typing.")
                    }
                    down.flags = []
                    up.flags = []
                    down.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
                    up.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
                    down.post(tap: .cghidEventTap)
                    up.post(tap: .cghidEventTap)
                    if chunkIdx + 1 < chunks.count { Thread.sleep(forTimeInterval: 0.006) }
                }
                if lineIdx + 1 < lines.count {
                    try self.postVirtualKeyToHid(keyCode: CGKeyCode(kVK_Return), flags: [])
                }
            }
            Thread.sleep(forTimeInterval: 0.03)
        }
        return InputOutcome(methodUsed: "hid_sheet_type", focusSwitched: focus.focusSwitched, focusRestored: focus.focusRestored, clipboardRestored: false)
    }

    private func sendKeyComboViaHidForSheet(target: CanonicalTarget, combo: String, restoreFocus: Bool, ignoreHumanIdle: Bool) throws -> InputOutcome {
        let tokens = combo.lowercased().split(separator: "+").map { String($0).trimmingCharacters(in: .whitespaces) }
        var flags: CGEventFlags = []
        var keyToken: String? = nil
        for tok in tokens {
            switch tok {
            case "cmd", "command", "meta", "super": flags.insert(.maskCommand)
            case "ctrl", "control": flags.insert(.maskControl)
            case "opt", "option", "alt": flags.insert(.maskAlternate)
            case "shift": flags.insert(.maskShift)
            default: keyToken = tok
            }
        }
        guard let k = keyToken, let keyCode = Self.keyCodeFor(k) else {
            throw DriverError(.config, "Unsupported key token in '\(combo)'.")
        }
        let focus = try withTransientAppFocus(target: target, restoreFocus: restoreFocus, ignoreHumanIdle: ignoreHumanIdle) {
            try self.postVirtualKeyToHid(keyCode: keyCode, flags: flags)
            Thread.sleep(forTimeInterval: 0.03)
        }
        return InputOutcome(methodUsed: "hid_sheet_key", focusSwitched: focus.focusSwitched, focusRestored: focus.focusRestored, clipboardRestored: false)
    }

    private func sendKeyCombo(pid: Int32, combo: String) throws -> InputOutcome {
        let tokens = combo.lowercased().split(separator: "+").map { String($0).trimmingCharacters(in: .whitespaces) }
        var flags: CGEventFlags = []
        var keyToken: String? = nil
        for tok in tokens {
            switch tok {
            case "cmd", "command", "meta", "super": flags.insert(.maskCommand)
            case "ctrl", "control": flags.insert(.maskControl)
            case "opt", "option", "alt": flags.insert(.maskAlternate)
            case "shift": flags.insert(.maskShift)
            default: keyToken = tok
            }
        }
        guard let k = keyToken, let keyCode = Self.keyCodeFor(k) else {
            throw DriverError(.config, "Unsupported key token in '\(combo)'.")
        }
        try postVirtualKeyToPid(pid: pid, keyCode: keyCode, flags: flags)
        return InputOutcome(methodUsed: "post_to_pid_key", focusSwitched: false, focusRestored: false, clipboardRestored: false)
    }

    private func postVirtualKeyToPid(pid: Int32, keyCode: CGKeyCode, flags: CGEventFlags) throws {
        let src = CGEventSource(stateID: .privateState)
        guard let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) else {
            throw DriverError(.actionFailed, "Failed to construct key CGEvent.")
        }
        down.flags = flags; up.flags = flags
        // Attach explicit Unicode control character for unmodified Return/Tab so background AppKit views
        // and active IMEs deliver insertNewline:/insertTab: without dropping bare virtual-key events.
        if flags.isEmpty {
            var unicodeChar: UInt16? = nil
            if keyCode == CGKeyCode(kVK_Return) { unicodeChar = 0x000D }
            else if keyCode == CGKeyCode(kVK_Tab) { unicodeChar = 0x0009 }
            if var u = unicodeChar {
                down.keyboardSetUnicodeString(stringLength: 1, unicodeString: &u)
                up.keyboardSetUnicodeString(stringLength: 1, unicodeString: &u)
            }
        }
        recordKeyDown(keyCode, pid: pid)
        down.postToPid(pid)
        Thread.sleep(forTimeInterval: 0.002)
        up.postToPid(pid)
        recordKeyUp(keyCode, pid: pid)
    }

    private func postVirtualKeyToHid(keyCode: CGKeyCode, flags: CGEventFlags) throws {
        let src = CGEventSource(stateID: .privateState)
        guard let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) else {
            throw DriverError(.actionFailed, "Failed to construct HID key CGEvent.")
        }
        down.flags = flags; up.flags = flags
        recordKeyDown(keyCode)
        down.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: 0.008)
        up.post(tap: .cghidEventTap)
        recordKeyUp(keyCode)
    }

    public func clickPoint(_ pt: CGPoint, button: CGMouseButton, clickCount: Int, flags: CGEventFlags = []) throws {
        let evTypes = Self.mouseEventTypes(for: button)
        guard let down = CGEvent(mouseEventSource: nil, mouseType: evTypes.down, mouseCursorPosition: pt, mouseButton: button),
              let up = CGEvent(mouseEventSource: nil, mouseType: evTypes.up, mouseCursorPosition: pt, mouseButton: button) else {
            throw DriverError(.actionFailed, "Failed to create mouse CGEvent.")
        }
        down.flags = flags
        up.flags = flags
        down.setIntegerValueField(.mouseEventClickState, value: Int64(clickCount))
        up.setIntegerValueField(.mouseEventClickState, value: Int64(clickCount))
        recordMouseDown(button)
        defer {
            up.post(tap: .cghidEventTap)
            recordMouseUp(button)
        }
        down.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: 0.02)
    }

    public static func keyCodeFor(_ token: String) -> CGKeyCode? {
        switch token {
        case "enter", "return": return CGKeyCode(kVK_Return)
        case "tab": return CGKeyCode(kVK_Tab)
        case "space": return CGKeyCode(kVK_Space)
        case "esc", "escape": return CGKeyCode(kVK_Escape)
        case "backspace", "delete": return CGKeyCode(kVK_Delete)
        case "forwarddelete", "del": return CGKeyCode(kVK_ForwardDelete)
        case "up": return CGKeyCode(kVK_UpArrow)
        case "down": return CGKeyCode(kVK_DownArrow)
        case "left": return CGKeyCode(kVK_LeftArrow)
        case "right": return CGKeyCode(kVK_RightArrow)
        case "home": return CGKeyCode(kVK_Home)
        case "end": return CGKeyCode(kVK_End)
        case "pageup": return CGKeyCode(kVK_PageUp)
        case "pagedown": return CGKeyCode(kVK_PageDown)
        case "a": return CGKeyCode(kVK_ANSI_A)
        case "b": return CGKeyCode(kVK_ANSI_B)
        case "c": return CGKeyCode(kVK_ANSI_C)
        case "d": return CGKeyCode(kVK_ANSI_D)
        case "e": return CGKeyCode(kVK_ANSI_E)
        case "f": return CGKeyCode(kVK_ANSI_F)
        case "g": return CGKeyCode(kVK_ANSI_G)
        case "h": return CGKeyCode(kVK_ANSI_H)
        case "i": return CGKeyCode(kVK_ANSI_I)
        case "j": return CGKeyCode(kVK_ANSI_J)
        case "k": return CGKeyCode(kVK_ANSI_K)
        case "l": return CGKeyCode(kVK_ANSI_L)
        case "m": return CGKeyCode(kVK_ANSI_M)
        case "n": return CGKeyCode(kVK_ANSI_N)
        case "o": return CGKeyCode(kVK_ANSI_O)
        case "p": return CGKeyCode(kVK_ANSI_P)
        case "q": return CGKeyCode(kVK_ANSI_Q)
        case "r": return CGKeyCode(kVK_ANSI_R)
        case "s": return CGKeyCode(kVK_ANSI_S)
        case "t": return CGKeyCode(kVK_ANSI_T)
        case "u": return CGKeyCode(kVK_ANSI_U)
        case "v": return CGKeyCode(kVK_ANSI_V)
        case "w": return CGKeyCode(kVK_ANSI_W)
        case "x": return CGKeyCode(kVK_ANSI_X)
        case "y": return CGKeyCode(kVK_ANSI_Y)
        case "z": return CGKeyCode(kVK_ANSI_Z)
        case "0": return CGKeyCode(kVK_ANSI_0)
        case "1": return CGKeyCode(kVK_ANSI_1)
        case "2": return CGKeyCode(kVK_ANSI_2)
        case "3": return CGKeyCode(kVK_ANSI_3)
        case "4": return CGKeyCode(kVK_ANSI_4)
        case "5": return CGKeyCode(kVK_ANSI_5)
        case "6": return CGKeyCode(kVK_ANSI_6)
        case "7": return CGKeyCode(kVK_ANSI_7)
        case "8": return CGKeyCode(kVK_ANSI_8)
        case "9": return CGKeyCode(kVK_ANSI_9)
        case "-": return CGKeyCode(kVK_ANSI_Minus)
        case "=": return CGKeyCode(kVK_ANSI_Equal)
        case "[": return CGKeyCode(kVK_ANSI_LeftBracket)
        case "]": return CGKeyCode(kVK_ANSI_RightBracket)
        case "/": return CGKeyCode(kVK_ANSI_Slash)
        case ".": return CGKeyCode(kVK_ANSI_Period)
        case ",": return CGKeyCode(kVK_ANSI_Comma)
        case ";": return CGKeyCode(kVK_ANSI_Semicolon)
        case "f1": return CGKeyCode(kVK_F1)
        case "f2": return CGKeyCode(kVK_F2)
        case "f3": return CGKeyCode(kVK_F3)
        case "f4": return CGKeyCode(kVK_F4)
        case "f5": return CGKeyCode(kVK_F5)
        case "f6": return CGKeyCode(kVK_F6)
        case "f7": return CGKeyCode(kVK_F7)
        case "f8": return CGKeyCode(kVK_F8)
        case "f9": return CGKeyCode(kVK_F9)
        case "f10": return CGKeyCode(kVK_F10)
        case "f11": return CGKeyCode(kVK_F11)
        case "f12": return CGKeyCode(kVK_F12)
        default: return nil
        }
    }
}
