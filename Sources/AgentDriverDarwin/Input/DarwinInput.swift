import AgentDriverCore
import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// Single owner of macOS HID & `postToPid` input injection, Human-Idle Guard, 3-Point Focus Guard,
/// and `HeldInputRegistry`. Delegates bounded clipboard snapshots to `DarwinClipboardGuard`.
public final class DarwinInput {
    private let sessionGuard: DarwinSessionGuard
    private let ax: DarwinAXHelpers
    private let clipboardGuard = DarwinClipboardGuard()
    private let lock = NSLock()
    private var heldKeyCodes: Set<CGKeyCode> = []
    private var heldMouseButtons: Set<CGMouseButton> = []

    public init(sessionGuard: DarwinSessionGuard, ax: DarwinAXHelpers) {
        self.sessionGuard = sessionGuard
        self.ax = ax
    }

    public func releaseAllHeld() {
        lock.lock()
        let keys = Array(heldKeyCodes)
        let buttons = Array(heldMouseButtons)
        heldKeyCodes.removeAll()
        heldMouseButtons.removeAll()
        lock.unlock()

        for kc in keys {
            if let ev = CGEvent(keyboardEventSource: nil, virtualKey: kc, keyDown: false) {
                ev.post(tap: .cghidEventTap)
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

    private func recordKeyDown(_ kc: CGKeyCode) {
        lock.lock(); heldKeyCodes.insert(kc); lock.unlock()
    }

    private func recordKeyUp(_ kc: CGKeyCode) {
        lock.lock(); heldKeyCodes.remove(kc); lock.unlock()
    }

    private func recordMouseDown(_ btn: CGMouseButton) {
        lock.lock(); heldMouseButtons.insert(btn); lock.unlock()
    }

    private func recordMouseUp(_ btn: CGMouseButton) {
        lock.lock(); heldMouseButtons.remove(btn); lock.unlock()
    }

    /// Ensures `target.windowId` is live and is the app's main window before PID-scoped keyboard injection (`post_to_pid`).
    private func ensureTargetWindowMain(target: CanonicalTarget) throws {
        guard let wid = target.windowId, wid > 0, AXIsProcessTrusted() else { return }
        let appEl = AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(appEl, 1.0)
        guard let wins = ax.copyAttr(appEl, kAXWindowsAttribute) as? [AXUIElement] else { return }

        let readableIds = wins.compactMap { ax.axWindowId(of: $0) }
        if !readableIds.isEmpty && !readableIds.contains(wid) {
            throw DriverError(
                .targetNotFound,
                "Target window \(wid) of '\(target.name)' is no longer present in Accessibility windows; refused to send keyboard input to another window.",
                hint: "Run 'agent-driver windows --app \"\(target.name)\"' to obtain a live --window-id."
            )
        }
        guard wins.count > 1 else { return }

        if let mainEl = ax.elementAttr(appEl, kAXMainWindowAttribute),
           ax.axWindowId(of: mainEl) == wid {
            return
        }
        guard let targetWin = wins.first(where: { ax.axWindowId(of: $0) == wid }) else {
            if !readableIds.isEmpty {
                throw DriverError(.targetNotFound, "Target window \(wid) of '\(target.name)' could not be located.")
            }
            return
        }
        _ = AXUIElementSetAttributeValue(targetWin, kAXMainAttribute as CFString, kCFBooleanTrue)
        _ = AXUIElementPerformAction(targetWin, kAXRaiseAction as CFString)
        Thread.sleep(forTimeInterval: 0.04)

        if let mainEl = ax.elementAttr(appEl, kAXMainWindowAttribute),
           let currentMain = ax.axWindowId(of: mainEl),
           currentMain != wid {
            throw DriverError(
                .actionFailed,
                "Target window \(wid) is not the active main window of '\(target.name)' (main is \(currentMain)); refused to send keyboard input to the wrong window.",
                hint: "Focus window \(wid) first with 'agent-driver window --app \"\(target.name)\" --window-id \(wid) --op focus' or use 'act --op set_value'."
            )
        }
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
        _ body: () throws -> Void
    ) throws -> (focusSwitched: Bool, focusRestored: Bool) {
        try enforceHumanIdleGuard(ignore: ignoreHumanIdle)
        let wid = target.windowId ?? 0

        func evaluatePoints() throws -> String? {
            let cgList = ax.cgWindowList()
            for pt in points {
                switch ax.checkPointForWindow(point: pt, targetWindowId: wid, cgList: cgList) {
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

        guard let occluder = try evaluatePoints() else {
            try body()
            return (false, false)
        }

        guard allowFocusFallback else {
            let pt = points.first ?? .zero
            throw DriverError(
                .actionFailed,
                "Target point (\(Int(pt.x)),\(Int(pt.y))) in '\(target.name)' is occluded by '\(occluder)'; refused to click into another window.",
                hint: "Focus the target window first or omit --no-focus-fallback so agent-driver can transiently raise and restore focus."
            )
        }

        let prevFrontPid = ax.frontmostPid()
        let focusSwitched = (prevFrontPid != target.pid)
        if focusSwitched {
            _ = ax.activateApp(pid: target.pid)
        }
        if wid > 0 {
            let appEl = AXUIElementCreateApplication(target.pid)
            AXUIElementSetMessagingTimeout(appEl, 1.0)
            if let wins = ax.copyAttr(appEl, kAXWindowsAttribute) as? [AXUIElement],
               let targetWin = wins.first(where: { ax.axWindowId(of: $0) == wid }) {
                _ = AXUIElementPerformAction(targetWin, kAXRaiseAction as CFString)
                _ = AXUIElementSetAttributeValue(targetWin, kAXMainAttribute as CFString, kCFBooleanTrue)
            }
        }
        let deadline = Date().addingTimeInterval(0.8)
        while Date() < deadline {
            if (try? evaluatePoints()) == nil { break }
            Thread.sleep(forTimeInterval: 0.025)
        }

        func restoreFocusIfNeeded() -> Bool {
            guard restoreFocus, focusSwitched, let prevPid = prevFrontPid, prevPid != target.pid else { return false }
            guard ax.frontmostPid() == target.pid else { return false }
            _ = ax.activateApp(pid: prevPid)
            let restoreDeadline = Date().addingTimeInterval(0.6)
            while Date() < restoreDeadline {
                if ax.frontmostPid() == prevPid { break }
                Thread.sleep(forTimeInterval: 0.025)
            }
            return ax.frontmostPid() == prevPid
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
        if let s = explicitSteps {
            return interpolatePolyline(waypoints, stepsPerSegment: max(1, min(s, 50)), maxTotalPoints: maxTotalPoints)
        }
        guard waypoints.count >= 2 else { return waypoints }
        let segCount = waypoints.count - 1
        let maxPerSeg = max(1, min(24, maxTotalPoints / max(1, segCount)))
        var out: [CGPoint] = [waypoints[0]]
        for i in 0..<segCount {
            let a = waypoints[i]
            let b = waypoints[i + 1]
            let dist = hypot(b.x - a.x, b.y - a.y)
            let steps = max(1, min(maxPerSeg, Int((dist / 24.0).rounded(.up))))
            for s in 1...steps {
                let t = Double(s) / Double(steps)
                out.append(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
            }
        }
        return out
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
        guard CGPreflightPostEventAccess() else {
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
            try ensureTargetWindowMain(target: target)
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
            try ensureTargetWindowMain(target: target)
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
            let stroke = Self.interpolatePolyline([p0, p1], stepsPerSegment: steps)
            let focus = try performStroke(
                target: target,
                points: stroke,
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
            let stroke = Self.interpolatePolylineAdaptive(waypoints, explicitSteps: explicitSteps)
            let defaultDur = max(120, min(5000, stroke.count * 8))
            let durationMs = max(10, min((params["duration_ms"] as? NSNumber)?.intValue ?? defaultDur, 30000))
            let focus = try performStroke(
                target: target,
                points: stroke,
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
        points: [CGPoint],
        guardPoints: [CGPoint],
        button: CGMouseButton,
        modifiers: CGEventFlags,
        durationMs: Int,
        allowFocusFallback: Bool,
        restoreFocus: Bool,
        ignoreHumanIdle: Bool,
        cancelFlag: @escaping () -> Bool
    ) throws -> (focusSwitched: Bool, focusRestored: Bool) {
        guard let first = points.first, points.count >= 2 else {
            throw DriverError(.config, "Stroke requires at least 2 points.")
        }
        let evTypes = Self.mouseEventTypes(for: button)
        let stepDelay = Double(durationMs) / 1000.0 / Double(max(1, points.count - 1))

        return try withUnoccludedPoints(
            target: target,
            points: guardPoints,
            allowFocusFallback: allowFocusFallback,
            restoreFocus: restoreFocus,
            ignoreHumanIdle: ignoreHumanIdle
        ) {
            var lastPt = first
            if let moveEv = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: first, mouseButton: button) {
                moveEv.flags = modifiers
                moveEv.post(tap: .cghidEventTap)
            }
            self.recordMouseDown(button)
            defer {
                if let up = CGEvent(mouseEventSource: nil, mouseType: evTypes.up, mouseCursorPosition: lastPt, mouseButton: button) {
                    up.flags = modifiers
                    up.post(tap: .cghidEventTap)
                }
                self.recordMouseUp(button)
            }
            if let down = CGEvent(mouseEventSource: nil, mouseType: evTypes.down, mouseCursorPosition: first, mouseButton: button) {
                down.flags = modifiers
                down.post(tap: .cghidEventTap)
            }
            for pt in points.dropFirst() {
                if cancelFlag() {
                    throw DriverError(.actionFailed, "Pointer stroke cancelled by kill_switch or daemon shutdown.")
                }
                if stepDelay > 0 {
                    Thread.sleep(forTimeInterval: stepDelay)
                }
                lastPt = pt
                if let drag = CGEvent(mouseEventSource: nil, mouseType: evTypes.drag, mouseCursorPosition: pt, mouseButton: button) {
                    drag.flags = modifiers
                    drag.post(tap: .cghidEventTap)
                }
            }
            Thread.sleep(forTimeInterval: 0.015)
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
        if isDown { recordKeyDown(keyCode) } else { recordKeyUp(keyCode) }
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

    private func postUnicodeToPid(pid: Int32, text: String) throws -> InputOutcome {
        let src = CGEventSource(stateID: .privateState)
        let lines = text.components(separatedBy: "\n")
        for (lineIdx, line) in lines.enumerated() {
            let chunks = Self.utf16Chunks(line, maxUnits: 20)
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
                if chunkIdx + 1 < chunks.count { Thread.sleep(forTimeInterval: 0.004) }
            }
            if lineIdx + 1 < lines.count {
                try postVirtualKeyToPid(pid: pid, keyCode: CGKeyCode(kVK_Return), flags: [])
            }
        }
        return InputOutcome(methodUsed: "post_to_pid", focusSwitched: false, focusRestored: false, clipboardRestored: false)
    }

    private func pasteWithThreePointFocusGuard(target: CanonicalTarget, text: String, restoreFocus: Bool, ignoreHumanIdle: Bool) throws -> InputOutcome {
        let targetPid = target.pid
        try enforceHumanIdleGuard(ignore: ignoreHumanIdle)
        let savedClipboard = try clipboardGuard.capture()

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
                if ax.frontmostPid() == targetPid { break }
                Thread.sleep(forTimeInterval: 0.025)
            }
            focusSwitched = true
        }

        if ax.frontmostPid() != targetPid {
            throw DriverError(.humanOverride, "Target pid \(targetPid) did not hold frontmost focus prior to paste.", hint: "Retry when user is not switching windows.")
        }

        do {
            try ensureTargetWindowMain(target: target)
        } catch {
            if restoreFocus && focusSwitched, let prevPid = prevFrontPid, ax.frontmostPid() == targetPid {
                _ = ax.activateApp(pid: prevPid)
            }
            throw error
        }

        // Re-verify frontmost focus right before mutating clipboard & posting global Cmd+V (closes TOCTOU window).
        guard ax.frontmostPid() == targetPid else {
            throw DriverError(
                .humanOverride,
                "Target pid \(targetPid) lost frontmost focus immediately prior to paste; aborted without modifying clipboard.",
                hint: "Retry when user is not switching windows."
            )
        }

        let writtenChangeCount = clipboardGuard.writeTemporaryText(text)
        var clipboardRestored = false
        do {
            if focusSwitched {
                // Allow newly activated Chromium/Electron/AppKit renderers to claim first-responder before Cmd+V.
                Thread.sleep(forTimeInterval: 0.06)
            }
            guard ax.frontmostPid() == targetPid else {
                throw DriverError(
                    .humanOverride,
                    "Target pid \(targetPid) lost frontmost focus before Cmd+V injection; clipboard restored safely.",
                    hint: "Retry when user is not switching windows."
                )
            }
            try postVirtualKeyToHid(keyCode: CGKeyCode(kVK_ANSI_V), flags: .maskCommand)
            // Wait long enough for multi-process Electron/Chromium renderers to read NSPasteboard before restoring.
            Thread.sleep(forTimeInterval: focusSwitched ? 0.24 : 0.16)
        } catch {
            _ = clipboardGuard.restore(savedClipboard, expectedChangeCount: writtenChangeCount)
            if restoreFocus && focusSwitched, let prevPid = prevFrontPid, ax.frontmostPid() == targetPid {
                _ = ax.activateApp(pid: prevPid)
            }
            throw error
        }

        clipboardRestored = clipboardGuard.restore(savedClipboard, expectedChangeCount: writtenChangeCount)

        if restoreFocus && focusSwitched, let prevPid = prevFrontPid, ax.frontmostPid() == targetPid {
            _ = ax.activateApp(pid: prevPid)
            let deadline = Date().addingTimeInterval(0.6)
            while Date() < deadline {
                if ax.frontmostPid() == prevPid { break }
                Thread.sleep(forTimeInterval: 0.025)
            }
            focusRestored = (ax.frontmostPid() == prevPid)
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
        recordKeyDown(keyCode)
        down.postToPid(pid)
        Thread.sleep(forTimeInterval: 0.01)
        up.postToPid(pid)
        recordKeyUp(keyCode)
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
        Thread.sleep(forTimeInterval: 0.015)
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
