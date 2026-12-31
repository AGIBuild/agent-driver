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

    public func performInput(target: CanonicalTarget, op: String, params: [String: Any], guards: GuardContext) throws -> InputOutcome {
        guard CGPreflightPostEventAccess() else {
            throw DriverError(.permission, "Input Monitoring (PostEvent) permission is not granted for AgentDriver.app.", hint: "Run: agent-driver grant --wait-sec 120")
        }

        let restoreFocus = (params["restore_focus"] as? Bool) ?? true
        let allowFocusFallback = (params["allow_focus_fallback"] as? Bool) ?? true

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

        case "click_xy":
            guard let x = (params["x"] as? NSNumber)?.doubleValue,
                  let y = (params["y"] as? NSNumber)?.doubleValue else {
                throw DriverError(.config, "ui.input op=click_xy requires integer 'x' and 'y'.")
            }
            let pt = CGPoint(x: x, y: y)
            let focus = try withUnoccludedPoint(target: target, point: pt, allowFocusFallback: allowFocusFallback, restoreFocus: restoreFocus, ignoreHumanIdle: guards.ignoreHumanIdle) {
                try clickPoint(pt, button: .left, clickCount: 1)
            }
            return InputOutcome(methodUsed: "cg_click_xy", focusSwitched: focus.focusSwitched, focusRestored: focus.focusRestored, clipboardRestored: false)

        case "scroll_xy":
            guard let x = (params["x"] as? NSNumber)?.doubleValue,
                  let y = (params["y"] as? NSNumber)?.doubleValue else {
                throw DriverError(.config, "ui.input op=scroll_xy requires 'x' and 'y'.")
            }
            let dx = (params["dx"] as? NSNumber)?.int32Value ?? 0
            let dy = (params["dy"] as? NSNumber)?.int32Value ?? -3
            let pt = CGPoint(x: x, y: y)
            let focus = try withUnoccludedPoint(target: target, point: pt, allowFocusFallback: allowFocusFallback, restoreFocus: restoreFocus, ignoreHumanIdle: guards.ignoreHumanIdle) {
                if let moveEv = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) { moveEv.post(tap: .cghidEventTap) }
                if let scrollEv = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) { scrollEv.post(tap: .cghidEventTap) }
            }
            return InputOutcome(methodUsed: "cg_scroll_xy", focusSwitched: focus.focusSwitched, focusRestored: focus.focusRestored, clipboardRestored: false)

        case "drag_xy":
            guard let x = (params["x"] as? NSNumber)?.doubleValue,
                  let y = (params["y"] as? NSNumber)?.doubleValue,
                  let dx = (params["dx"] as? NSNumber)?.doubleValue,
                  let dy = (params["dy"] as? NSNumber)?.doubleValue else {
                throw DriverError(.config, "ui.input op=drag_xy requires 'x', 'y', 'dx', 'dy'.")
            }
            let p0 = CGPoint(x: x, y: y)
            let p1 = CGPoint(x: x + dx, y: y + dy)
            let focus = try withUnoccludedPoints(target: target, points: [p0, p1], allowFocusFallback: allowFocusFallback, restoreFocus: restoreFocus, ignoreHumanIdle: guards.ignoreHumanIdle) {
                self.recordMouseDown(.left)
                defer {
                    if let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: p1, mouseButton: .left) { up.post(tap: .cghidEventTap) }
                    self.recordMouseUp(.left)
                }
                if let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: p0, mouseButton: .left) { down.post(tap: .cghidEventTap) }
                Thread.sleep(forTimeInterval: 0.03)
                if let drag = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: p1, mouseButton: .left) { drag.post(tap: .cghidEventTap) }
                Thread.sleep(forTimeInterval: 0.03)
            }
            return InputOutcome(methodUsed: "cg_drag_xy", focusSwitched: focus.focusSwitched, focusRestored: focus.focusRestored, clipboardRestored: false)

        default:
            throw DriverError(.config, "Unsupported ui.input op '\(op)'.")
        }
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
            guard ax.frontmostPid() == targetPid else {
                throw DriverError(
                    .humanOverride,
                    "Target pid \(targetPid) lost frontmost focus before Cmd+V injection; clipboard restored safely.",
                    hint: "Retry when user is not switching windows."
                )
            }
            try postVirtualKeyToHid(keyCode: CGKeyCode(kVK_ANSI_V), flags: .maskCommand)
            Thread.sleep(forTimeInterval: 0.14)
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

    public func clickPoint(_ pt: CGPoint, button: CGMouseButton, clickCount: Int) throws {
        let downType: CGEventType = (button == .right) ? .rightMouseDown : .leftMouseDown
        let upType: CGEventType = (button == .right) ? .rightMouseUp : .leftMouseUp
        guard let down = CGEvent(mouseEventSource: nil, mouseType: downType, mouseCursorPosition: pt, mouseButton: button),
              let up = CGEvent(mouseEventSource: nil, mouseType: upType, mouseCursorPosition: pt, mouseButton: button) else {
            throw DriverError(.actionFailed, "Failed to create mouse CGEvent.")
        }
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
