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
            return try postUnicodeToPid(pid: target.pid, text: text)

        case "paste":
            guard let text = params["text"] as? String else {
                throw DriverError(.config, "ui.input op=paste requires 'text'.")
            }
            guard allowFocusFallback else {
                throw DriverError(.actionFailed, "Paste requires transient focus activation, but allow_focus_fallback=false.", hint: "Use --op type for background postToPid typing, or enable focus fallback.")
            }
            return try pasteWithThreePointFocusGuard(targetPid: target.pid, text: text, restoreFocus: restoreFocus, ignoreHumanIdle: guards.ignoreHumanIdle)

        case "hotkey", "key_press":
            guard let keys = params["keys"] as? String, !keys.isEmpty else {
                throw DriverError(.config, "ui.input op=\(op) requires 'keys'.")
            }
            return try sendKeyCombo(pid: target.pid, combo: keys)

        case "click_xy":
            guard let x = (params["x"] as? NSNumber)?.doubleValue,
                  let y = (params["y"] as? NSNumber)?.doubleValue else {
                throw DriverError(.config, "ui.input op=click_xy requires integer 'x' and 'y'.")
            }
            try enforceHumanIdleGuard(ignore: guards.ignoreHumanIdle)
            try clickPoint(CGPoint(x: x, y: y), button: .left, clickCount: 1)
            return InputOutcome(methodUsed: "cg_click_xy", focusSwitched: false, focusRestored: false, clipboardRestored: false)

        case "scroll_xy":
            guard let x = (params["x"] as? NSNumber)?.doubleValue,
                  let y = (params["y"] as? NSNumber)?.doubleValue else {
                throw DriverError(.config, "ui.input op=scroll_xy requires 'x' and 'y'.")
            }
            let dx = (params["dx"] as? NSNumber)?.int32Value ?? 0
            let dy = (params["dy"] as? NSNumber)?.int32Value ?? -3
            try enforceHumanIdleGuard(ignore: guards.ignoreHumanIdle)
            if let moveEv = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: x, y: y), mouseButton: .left) { moveEv.post(tap: .cghidEventTap) }
            if let scrollEv = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0) { scrollEv.post(tap: .cghidEventTap) }
            return InputOutcome(methodUsed: "cg_scroll_xy", focusSwitched: false, focusRestored: false, clipboardRestored: false)

        case "drag_xy":
            guard let x = (params["x"] as? NSNumber)?.doubleValue,
                  let y = (params["y"] as? NSNumber)?.doubleValue,
                  let dx = (params["dx"] as? NSNumber)?.doubleValue,
                  let dy = (params["dy"] as? NSNumber)?.doubleValue else {
                throw DriverError(.config, "ui.input op=drag_xy requires 'x', 'y', 'dx', 'dy'.")
            }
            try enforceHumanIdleGuard(ignore: guards.ignoreHumanIdle)
            let p0 = CGPoint(x: x, y: y)
            let p1 = CGPoint(x: x + dx, y: y + dy)
            if let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: p0, mouseButton: .left) { down.post(tap: .cghidEventTap) }
            Thread.sleep(forTimeInterval: 0.03)
            if let drag = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: p1, mouseButton: .left) { drag.post(tap: .cghidEventTap) }
            Thread.sleep(forTimeInterval: 0.03)
            if let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: p1, mouseButton: .left) { up.post(tap: .cghidEventTap) }
            return InputOutcome(methodUsed: "cg_drag_xy", focusSwitched: false, focusRestored: false, clipboardRestored: false)

        default:
            throw DriverError(.config, "Unsupported ui.input op '\(op)'.")
        }
    }

    private func postUnicodeToPid(pid: Int32, text: String) throws -> InputOutcome {
        let src = CGEventSource(stateID: .hidSystemState)
        let lines = text.components(separatedBy: "\n")
        for (lineIdx, line) in lines.enumerated() {
            let units = Array(line.utf16)
            var idx = 0
            while idx < units.count {
                let end = min(units.count, idx + 20)
                var chunk = Array(units[idx..<end])
                guard let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
                      let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) else {
                    throw DriverError(.actionFailed, "Failed to construct CGEvent for Unicode typing.")
                }
                down.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
                up.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
                down.postToPid(pid)
                up.postToPid(pid)
                idx = end
                if idx < units.count { Thread.sleep(forTimeInterval: 0.004) }
            }
            if lineIdx + 1 < lines.count {
                try postVirtualKeyToPid(pid: pid, keyCode: CGKeyCode(kVK_Return), flags: [])
            }
        }
        return InputOutcome(methodUsed: "post_to_pid", focusSwitched: false, focusRestored: false, clipboardRestored: false)
    }

    private func pasteWithThreePointFocusGuard(targetPid: Int32, text: String, restoreFocus: Bool, ignoreHumanIdle: Bool) throws -> InputOutcome {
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

        let writtenChangeCount = clipboardGuard.writeTemporaryText(text)
        try postVirtualKeyToHid(keyCode: CGKeyCode(kVK_ANSI_V), flags: .maskCommand)
        Thread.sleep(forTimeInterval: 0.14)

        let clipboardRestored = clipboardGuard.restore(savedClipboard, expectedChangeCount: writtenChangeCount)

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
        let src = CGEventSource(stateID: .hidSystemState)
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
        let src = CGEventSource(stateID: .hidSystemState)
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
        down.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: 0.02)
        up.post(tap: .cghidEventTap)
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
