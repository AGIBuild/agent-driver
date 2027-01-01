import AgentDriverCore
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

/// Darwin session, TCC, screen-lock, Human-Idle, and kernel-backed Self-Control Guard (v1.3 §4.5).
public final class DarwinSessionGuard {
    private let tccLock = NSLock()
    private var postEventTrustedUntil: Date = .distantPast

    public init() {}

    /// Fast hot-path PostEvent check: caches positive trust for 5s (never caches `false`, so newly granted
    /// permissions take effect immediately; `permissionStatus()` / `doctor` always probe `tccd` live).
    public func hasPostEventAccessCached() -> Bool {
        let now = Date()
        tccLock.lock()
        let cached = now < postEventTrustedUntil
        tccLock.unlock()
        if cached { return true }
        let ok = CGPreflightPostEventAccess()
        if ok {
            tccLock.lock()
            postEventTrustedUntil = now.addingTimeInterval(5.0)
            tccLock.unlock()
        }
        return ok
    }

    public func permissionStatus() -> PermissionStatus {
        PermissionStatus(
            accessibility: AXIsProcessTrusted(),
            postEvent: CGPreflightPostEventAccess(),
            screenRecording: CGPreflightScreenCaptureAccess()
        )
    }

    /// Triggers native macOS TCC registration APIs from inside `AgentDriver.app` so macOS
    /// auto-lists the bundle in Privacy & Security panes instead of forcing users to browse hidden `~/Library`.
    public func requestPermissionPrompts(withVision: Bool) -> PermissionStatus {
        if !AXIsProcessTrusted() {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
        }
        if !CGPreflightPostEventAccess() {
            _ = CGRequestPostEventAccess()
        }
        if withVision && !CGPreflightScreenCaptureAccess() {
            _ = CGRequestScreenCaptureAccess()
        }
        return permissionStatus()
    }

    public func isScreenLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        if let locked = dict["CGSSessionScreenIsLocked"] as? Bool, locked { return true }
        if let onConsole = dict["kCGSSessionOnConsoleKey"] as? Bool, !onConsole { return true }
        return false
    }

    /// Uses CGEventType(rawValue: ~0)! verified in Gate 0.
    public func humanIdleMs() -> Int {
        guard let anyEvent = CGEventType(rawValue: ~0) else { return 0 }
        let secs = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: anyEvent)
        if !secs.isFinite || secs < 0 { return 0 }
        return Int(min(secs * 1000.0, Double(Int.max / 2)))
    }

    public func detectCallerHost(peerPid: Int32, envHints: [String: String]) -> String? {
        let ancestors = collectAncestorPids(startingAt: peerPid)
        return detectCallerHostIdentifiers(ancestors: ancestors, envHints: envHints).sorted().first
    }

    public func assertNotSelfControl(target: CanonicalTarget, peerPid: Int32, guards: GuardContext) throws {
        if guards.allowSelfControl { return }

        let ancestors = collectAncestorPids(startingAt: peerPid)
        if ancestors.contains(target.pid) {
            throw DriverError(
                .selfControlBlocked,
                "Refused mutating action targeting caller's own ancestor process '\(target.name)' (pid \(target.pid)).",
                hint: "Target a different app, or pass --allow-self-control only when explicitly testing your own host."
            )
        }

        let callerHosts = detectCallerHostIdentifiers(ancestors: ancestors, envHints: guards.callerEnvHints)
        let targetBundle = target.bundleId.lowercased()
        let targetName = target.name.lowercased()

        let targetIsCursor = targetBundle.contains("todesktop.230313mzl4w4u92")
            || targetBundle.contains("cursor")
            || targetName == "cursor"
            || targetName == "grok build"
        let targetIsVSCode = targetBundle == "com.microsoft.vscode" || targetName == "code" || targetName == "visual studio code"

        if (callerHosts.contains("cursor") && targetIsCursor)
            || (callerHosts.contains("vscode") && targetIsVSCode) {
            throw DriverError(
                .selfControlBlocked,
                "Refused mutating action targeting caller's own host IDE '\(target.name)' (\(target.bundleId)).",
                hint: "Target an external app, or pass --allow-self-control explicitly if intentional."
            )
        }
    }

    private func collectAncestorPids(startingAt startPid: Int32) -> [Int32] {
        var result: [Int32] = []
        var cur = startPid
        var seen = Set<Int32>()
        var hops = 0
        while cur > 1 && hops < 32 && !seen.contains(cur) {
            seen.insert(cur)
            result.append(cur)
            guard let ppid = parentPid(of: cur), ppid != cur else { break }
            cur = ppid
            hops += 1
        }
        return result
    }

    private func parentPid(of pid: Int32) -> Int32? {
        var info = proc_bsdinfo()
        let sz = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sz) == sz else { return nil }
        return Int32(info.pbi_ppid)
    }

    private func processPath(of pid: Int32) -> String {
        var buf = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return "" }
        return String(cString: buf)
    }

    private func processArgv0(of pid: Int32) -> String {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size: Int = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return "" }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0 else { return "" }
        var idx = MemoryLayout<Int32>.size
        while idx < size && buf[idx] != 0 { idx += 1 }
        while idx < size && buf[idx] == 0 { idx += 1 }
        let start = idx
        while idx < size && buf[idx] != 0 { idx += 1 }
        guard idx > start else { return "" }
        return String(decoding: buf[start..<idx], as: UTF8.self)
    }

    private func detectCallerHostIdentifiers(ancestors: [Int32], envHints: [String: String]) -> Set<String> {
        var hosts = Set<String>()
        for pid in ancestors {
            let path = processPath(of: pid)
            let argv0 = processArgv0(of: pid).lowercased()
            if path.contains("Cursor.app") || path.contains("Grok Build.app")
                || argv0.contains("grok-agents") || argv0.contains("cursor") {
                hosts.insert("cursor")
            }
            if path.contains("Visual Studio Code.app") || path.contains("/Code.app/") {
                hosts.insert("vscode")
            }
        }
        if envHints["CURSOR_TRACE_ID"] != nil || envHints["CURSOR_AGENT"] != nil { hosts.insert("cursor") }
        if let tp = envHints["TERM_PROGRAM"]?.lowercased() {
            if tp.contains("cursor") { hosts.insert("cursor") }
            if tp == "vscode" { hosts.insert("vscode") }
        }
        if envHints["VSCODE_PID"] != nil { hosts.insert("vscode") }
        return hosts
    }
}
