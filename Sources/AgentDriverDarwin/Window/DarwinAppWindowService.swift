import AgentDriverCore
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Single owner of macOS `AppLifecyclePort` and `WindowManagerPort`.
public final class DarwinAppWindowService {
    private let ax: DarwinAXHelpers
    private let input: DarwinInput

    public init(ax: DarwinAXHelpers, input: DarwinInput) {
        self.ax = ax
        self.input = input
    }

    public func listApps(runningOnly: Bool) throws -> [AppInfo] {
        let apps = NSWorkspace.shared.runningApplications
        let cgList = ax.cgWindowList()
        var winCountByPid: [Int32: Int] = [:]
        for w in cgList {
            let layer = (w[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            if layer != 0 { continue }
            let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
            winCountByPid[pid, default: 0] += 1
        }
        let frontPid = ax.frontmostPid()
        var result: [AppInfo] = []
        for a in apps {
            if runningOnly && a.activationPolicy != .regular { continue }
            guard let name = a.localizedName, !name.isEmpty else { continue }
            result.append(AppInfo(
                bundleId: a.bundleIdentifier ?? "",
                name: name,
                appPath: a.bundleURL?.path ?? "",
                pid: a.processIdentifier,
                frontmost: (frontPid != nil) ? (a.processIdentifier == frontPid) : a.isActive,
                hidden: a.isHidden,
                windowCount: winCountByPid[a.processIdentifier] ?? 0
            ))
        }
        return result.sorted { $0.name.lowercased() < $1.name.lowercased() }
    }

    public func resolveApp(_ query: TargetQuery) throws -> CanonicalTarget {
        let running = NSWorkspace.shared.runningApplications.filter { !$0.isTerminated }

        if let pid = query.pid {
            guard let app = running.first(where: { $0.processIdentifier == pid }) else {
                throw DriverError(.targetNotFound, "No running application found with pid \(pid).")
            }
            return makeTarget(app)
        }

        if let bid = query.bundleId, !bid.isEmpty {
            let matches = running.filter { ($0.bundleIdentifier ?? "").caseInsensitiveCompare(bid) == .orderedSame }
            if matches.count == 1, let app = matches.first { return makeTarget(app) }
            if matches.count > 1 { throw ambiguousAppError(query: bid, matches: matches) }
            throw DriverError(.targetNotFound, "No running application found with bundle_id '\(bid)'.")
        }

        guard let rawApp = query.app, !rawApp.isEmpty else {
            throw DriverError(.config, "Target must specify --app, --bundle-id, or --pid.")
        }

        let byBid = running.filter { ($0.bundleIdentifier ?? "").caseInsensitiveCompare(rawApp) == .orderedSame }
        if byBid.count == 1, let app = byBid.first { return makeTarget(app) }

        let guiApps = running.filter { $0.activationPolicy == .regular }
        let exact = guiApps.filter { ($0.localizedName ?? "").caseInsensitiveCompare(rawApp) == .orderedSame }
        if exact.count == 1, let app = exact.first { return makeTarget(app) }
        if exact.count > 1 { throw ambiguousAppError(query: rawApp, matches: exact) }

        let lower = rawApp.lowercased()
        let partial = guiApps.filter {
            ($0.localizedName ?? "").lowercased().contains(lower)
            || ($0.bundleIdentifier ?? "").lowercased().contains(lower)
        }
        if partial.count == 1, let app = partial.first { return makeTarget(app) }
        if partial.count > 1 { throw ambiguousAppError(query: rawApp, matches: partial) }

        throw DriverError(
            .targetNotFound,
            "No running GUI application matched '\(rawApp)'.",
            hint: "Run 'agent-driver apps' to inspect running app names and bundle_ids, or launch it with 'agent-driver app --app \"\(rawApp)\" --op launch'."
        )
    }

    public func appOp(target: TargetQuery, op: String, force: Bool) throws -> [String: Any] {
        if op == "launch" {
            let nameOrId = target.bundleId ?? target.app ?? ""
            guard !nameOrId.isEmpty else {
                throw DriverError(.config, "os.app op=launch requires --app or --bundle-id.")
            }
            if nameOrId.contains("."), let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: nameOrId) {
                if SystemExec.run("/usr/bin/open", [url.path]) != 0 {
                    throw DriverError(.targetNotFound, "Could not launch application '\(nameOrId)'.")
                }
            } else if SystemExec.run("/usr/bin/open", ["-a", nameOrId]) != 0 {
                throw DriverError(.targetNotFound, "Could not launch application '\(nameOrId)'.")
            }
            Thread.sleep(forTimeInterval: 0.4)
            if let resolved = try? resolveApp(target) {
                return ["ok": true, "op": op, "target": resolved.toDict()]
            }
            return ["ok": true, "op": op, "launched": nameOrId]
        }

        let resolved = try resolveApp(target)
        guard let app = NSRunningApplication(processIdentifier: resolved.pid) else {
            throw DriverError(.targetNotFound, "Process \(resolved.pid) is no longer running.")
        }
        switch op {
        case "activate": return ["ok": ax.activateApp(pid: resolved.pid), "op": op, "target": resolved.toDict()]
        case "hide": return ["ok": app.hide(), "op": op, "target": resolved.toDict()]
        case "unhide": return ["ok": app.unhide(), "op": op, "target": resolved.toDict()]
        case "quit": return ["ok": force ? app.forceTerminate() : app.terminate(), "op": op, "force": force, "target": resolved.toDict()]
        default:
            throw DriverError(.config, "Unsupported os.app op '\(op)'. Expected launch|activate|hide|unhide|quit.")
        }
    }

    public func listWindows(target: TargetQuery?) throws -> [WindowInfo] {
        let filterPid: Int32? = try target.map { try resolveApp($0).pid }
        let cgList = ax.cgWindowList()
        let frontPid = ax.frontmostPid()
        var out: [WindowInfo] = []
        var zOrder = 0

        for w in cgList {
            let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
            if let fp = filterPid, pid != fp { continue }
            let layer = (w[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            if layer != 0 { continue }
            let wid = (w[kCGWindowNumber as String] as? NSNumber)?.intValue ?? 0
            let bounds = ax.rectFromCgBounds(w[kCGWindowBounds as String] as? [String: Any])
            if bounds.w < 10 || bounds.h < 10 { continue }

            let ownerName = (w[kCGWindowOwnerName as String] as? String) ?? ""
            let title = (w[kCGWindowName as String] as? String) ?? ""
            let appObj = NSRunningApplication(processIdentifier: pid)
            let bundleId = appObj?.bundleIdentifier ?? ""
            let isHidden = appObj?.isHidden ?? false
            let occ = ax.computeOcclusion(windowId: wid, targetRect: bounds, cgList: cgList)
            let disp = ax.displayId(for: bounds)

            let isFront = (frontPid != nil) ? (pid == frontPid) : (appObj?.isActive ?? false)
            let state: String = {
                if isHidden { return "hidden" }
                if zOrder == 0 && isFront { return "foreground_top" }
                if occ.ratio >= 0.85 { return "behind_other_windows" }
                if occ.ratio > 0.05 { return "partially_occluded" }
                return "background_unoccluded"
            }()

            out.append(WindowInfo(
                windowId: wid,
                bundleId: bundleId,
                appName: ownerName,
                pid: pid,
                title: title,
                state: state,
                minimized: false,
                hidden: isHidden,
                maximized: false,
                occlusionRatio: occ.ratio,
                occludedBy: occ.occludedBy,
                bounds: bounds,
                displayId: disp
            ))
            zOrder += 1
        }
        return out
    }

    public func resolveWindow(_ query: TargetQuery) throws -> (CanonicalTarget, WindowInfo) {
        let appTarget = try resolveApp(query)
        let wins = try listWindows(target: TargetQuery(pid: appTarget.pid))

        if let wid = query.windowId {
            guard let w = wins.first(where: { $0.windowId == wid }) else {
                throw DriverError(.targetNotFound, "Window \(wid) not found for app '\(appTarget.name)'.")
            }
            return (withWindow(appTarget, wid: w.windowId, title: w.title), w)
        }

        if let wTitle = query.windowTitle, !wTitle.isEmpty {
            let lower = wTitle.lowercased()
            let matches = wins.filter { $0.title.lowercased().contains(lower) }
            if matches.count == 1, let w = matches.first { return (withWindow(appTarget, wid: w.windowId, title: w.title), w) }
            if matches.count > 1 {
                throw DriverError(.ambiguous, "Multiple windows in '\(appTarget.name)' matched title '\(wTitle)'.", hint: "Specify --window-id from candidates.", data: ["candidates": matches.map { $0.toDict() }])
            }
            throw DriverError(.targetNotFound, "No window in '\(appTarget.name)' matched title '\(wTitle)'.")
        }

        if let first = wins.first {
            return (withWindow(appTarget, wid: first.windowId, title: first.title), first)
        }

        if let axWin = axWindowsForApp(pid: appTarget.pid).first {
            let wid = ax.axWindowId(of: axWin) ?? 0
            let title = ax.stringAttr(axWin, kAXTitleAttribute) ?? ""
            let bounds = ax.frame(of: axWin) ?? RectDTO(x: 0, y: 0, w: 0, h: 0)
            let minimized = ax.boolAttr(axWin, kAXMinimizedAttribute) ?? false
            let wi = WindowInfo(
                windowId: wid, bundleId: appTarget.bundleId, appName: appTarget.name, pid: appTarget.pid, title: title,
                state: minimized ? "minimized" : "hidden", minimized: minimized, hidden: !minimized, maximized: false,
                occlusionRatio: 0.0, occludedBy: [], bounds: bounds, displayId: ax.displayId(for: bounds)
            )
            return (withWindow(appTarget, wid: wid, title: title), wi)
        }

        throw DriverError(.targetNotFound, "Application '\(appTarget.name)' currently has no accessible windows.")
    }

    public func windowOp(
        target: TargetQuery,
        op: String,
        rect: RectDTO?,
        force: Bool,
        guards: GuardContext
    ) throws -> (result: [String: Any], invalidatedWindowId: Int?) {
        guard AXIsProcessTrusted() else {
            throw DriverError(.permission, "Accessibility permission is not granted for AgentDriver.app.", hint: "Run: agent-driver grant --wait-sec 120")
        }
        let (resolved, winInfo) = try resolveWindow(target)
        let appEl = AXUIElementCreateApplication(resolved.pid)
        AXUIElementSetMessagingTimeout(appEl, 1.0)
        guard let axWin = findAxWindow(pid: resolved.pid, windowId: winInfo.windowId) else {
            throw DriverError(.targetNotFound, "Could not locate AXWindow for window \(winInfo.windowId).")
        }

        switch op {
        case "focus":
            try input.enforceHumanIdleGuard(ignore: guards.ignoreHumanIdle)
            _ = ax.activateApp(pid: resolved.pid)
            _ = AXUIElementPerformAction(axWin, kAXRaiseAction as CFString)
            _ = AXUIElementSetAttributeValue(axWin, kAXMainAttribute as CFString, kCFBooleanTrue)
            return (["ok": true, "op": op, "target": resolved.toDict()], nil)

        case "raise":
            _ = AXUIElementPerformAction(axWin, kAXRaiseAction as CFString)
            return (["ok": true, "op": op, "target": resolved.toDict()], nil)

        case "move", "resize":
            guard let r = rect else {
                throw DriverError(.config, "os.window_op op=\(op) requires --rect=x,y,w,h.")
            }
            ax.withPausedA11yForGeometry(pid: resolved.pid, appEl: appEl) {
                var pt = CGPoint(x: r.x, y: r.y)
                var sz = CGSize(width: r.w, height: r.h)
                if let posVal = AXValueCreate(.cgPoint, &pt) {
                    _ = AXUIElementSetAttributeValue(axWin, kAXPositionAttribute as CFString, posVal)
                }
                if op == "resize" || (r.w > 0 && r.h > 0) {
                    if let szVal = AXValueCreate(.cgSize, &sz) {
                        _ = AXUIElementSetAttributeValue(axWin, kAXSizeAttribute as CFString, szVal)
                    }
                }
            }
            let actual = ax.frame(of: axWin) ?? r
            return (["ok": true, "op": op, "requested_rect": r.toDict(), "rect": actual.toDict(), "target": resolved.toDict()], nil)

        case "minimize":
            _ = AXUIElementSetAttributeValue(axWin, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
            return (["ok": true, "op": op, "target": resolved.toDict()], winInfo.windowId)

        case "unminimize":
            _ = AXUIElementSetAttributeValue(axWin, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            return (["ok": true, "op": op, "target": resolved.toDict()], nil)

        case "close":
            guard let closeBtnRef = ax.copyAttr(axWin, kAXCloseButtonAttribute) else {
                throw DriverError(.actionFailed, "Window does not expose an AXCloseButton.")
            }
            let rc = AXUIElementPerformAction(closeBtnRef as! AXUIElement, kAXPressAction as CFString)
            guard rc == .success else {
                throw DriverError(.actionFailed, "Failed to press window close button (AXError \(rc.rawValue)).")
            }
            return (["ok": true, "op": op, "target": resolved.toDict()], winInfo.windowId)

        default:
            throw DriverError(.config, "Unsupported os.window_op '\(op)'. Expected focus|raise|move|resize|minimize|unminimize|close.")
        }
    }

    public func axWindowsForApp(pid: Int32) -> [AXUIElement] {
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 1.0)
        return (ax.copyAttr(appEl, kAXWindowsAttribute) as? [AXUIElement]) ?? []
    }

    public func findAxWindow(pid: Int32, windowId: Int) -> AXUIElement? {
        let wins = axWindowsForApp(pid: pid)
        if windowId > 0, let exact = wins.first(where: { ax.axWindowId(of: $0) == windowId }) { return exact }
        return wins.first
    }

    private func makeTarget(_ app: NSRunningApplication) -> CanonicalTarget {
        CanonicalTarget(
            bundleId: app.bundleIdentifier ?? "",
            name: app.localizedName ?? "pid:\(app.processIdentifier)",
            appPath: app.bundleURL?.path ?? "",
            pid: app.processIdentifier
        )
    }

    private func withWindow(_ t: CanonicalTarget, wid: Int, title: String) -> CanonicalTarget {
        CanonicalTarget(bundleId: t.bundleId, name: t.name, appPath: t.appPath, pid: t.pid, windowId: wid, windowTitle: title)
    }

    private func ambiguousAppError(query: String, matches: [NSRunningApplication]) -> DriverError {
        let candidates: [[String: Any]] = matches.map {
            ["pid": Int($0.processIdentifier), "bundle_id": $0.bundleIdentifier ?? "", "name": $0.localizedName ?? ""]
        }
        return DriverError(.ambiguous, "Multiple running applications matched '\(query)'.", hint: "Specify --pid or --bundle-id from candidates.", data: ["candidates": candidates])
    }
}
