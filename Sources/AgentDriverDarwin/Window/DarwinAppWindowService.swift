import AgentDriverCore
import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

/// Single owner of macOS `AppLifecyclePort` and `WindowManagerPort`.
public final class DarwinAppWindowService {
    private let ax: DarwinAXHelpers
    private let input: DarwinInput

    public init(ax: DarwinAXHelpers, input: DarwinInput) {
        self.ax = ax
        self.input = input
    }

    /// Live running applications via kernel `proc_listallpids` + direct `NSRunningApplication(processIdentifier:)`,
    /// avoiding stale `NSWorkspace.shared.runningApplications` caches in headless daemons without a main RunLoop.
    public func liveRunningApplications() -> [NSRunningApplication] {
        var seenPids = Set<Int32>()
        var result: [NSRunningApplication] = []

        func appendIfLive(_ pid: Int32) {
            guard pid > 0, !seenPids.contains(pid) else { return }
            guard kill(pid, 0) == 0 || errno == EPERM else { return }
            seenPids.insert(pid)
            if let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated {
                result.append(app)
            }
        }

        let estimated = proc_listallpids(nil, 0)
        if estimated > 0 {
            let cap = max(Int(estimated) + 128, 512)
            var pids = [pid_t](repeating: 0, count: cap)
            let filled = proc_listallpids(&pids, Int32(cap * MemoryLayout<pid_t>.stride))
            let safeCount = min(max(0, Int(filled)), pids.count)
            for idx in 0..<safeCount {
                appendIfLive(pids[idx])
            }
        }

        for app in NSWorkspace.shared.runningApplications {
            appendIfLive(app.processIdentifier)
        }
        return result
    }

    /// Fast live GUI application scan using WindowServer's `CGWindowList` (~10-25 active PIDs, ~0.5ms)
    /// instead of enumerating all ~600 kernel PIDs via `proc_listallpids`. Always 100% live (zero TTL cache).
    private func fastWindowedRunningApplications() -> [NSRunningApplication] {
        let opts: CGWindowListOption = [.excludeDesktopElements]
        guard let cgList = CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var seenPids = Set<Int32>()
        var result: [NSRunningApplication] = []
        for w in cgList {
            let layer = (w[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
            if layer != 0 { continue }
            let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
            guard pid > 0, seenPids.insert(pid).inserted else { continue }
            if let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated {
                result.append(app)
            }
        }
        return result
    }

    public func listApps(runningOnly: Bool) throws -> [AppInfo] {
        let apps = liveRunningApplications()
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
        if let pid = query.pid {
            guard pid > 0, (kill(pid, 0) == 0 || errno == EPERM),
                  let app = NSRunningApplication(processIdentifier: pid),
                  !app.isTerminated else {
                throw DriverError(.targetNotFound, "No running application found with pid \(pid).")
            }
            return makeTarget(app)
        }

        if query.bundleId == nil && (query.app ?? "").isEmpty {
            if let wid = query.windowId, wid > 0 {
                if let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(wid)) as? [[String: Any]],
                   let entry = list.first,
                   let ownerPid = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                   ownerPid > 0,
                   let app = NSRunningApplication(processIdentifier: ownerPid),
                   !app.isTerminated {
                    return makeTarget(app)
                }
                throw DriverError(
                    .targetNotFound,
                    "No running application window found with window_id \(wid).",
                    hint: "Run 'agent-driver windows' to obtain a live --window-id."
                )
            }
            throw DriverError(.config, "Target must specify --app, --bundle-id, --pid, or --window-id.")
        }

        // Dynamic frontmost target: `--app @frontmost` (still subject to self-control protection).
        if let rawApp = query.app?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           rawApp == "@frontmost" || rawApp == "@front" {
            if let fpid = ax.frontmostPid(),
               let app = NSRunningApplication(processIdentifier: fpid),
               !app.isTerminated {
                return makeTarget(app)
            }
            throw DriverError(.targetNotFound, "Could not determine current frontmost GUI application.")
        }

        // Tier 1 (~1.9ms, 100% live): match against WindowServer GUI PIDs (catches newly launched S12 browsers & multi-instance apps).
        if let fastHit = try resolveAppFromCandidates(fastWindowedRunningApplications(), query: query) {
            return fastHit
        }
        // Tier 2 (~0.05ms): match live PIDs known to NSWorkspace (catches 0-CG-window background apps like TextEdit without 700-PID scan).
        let liveWorkspaceApps = NSWorkspace.shared.runningApplications.filter {
            !$0.isTerminated && (kill($0.processIdentifier, 0) == 0 || errno == EPERM)
        }
        if let wsHit = try resolveAppFromCandidates(liveWorkspaceApps, query: query) {
            return wsHit
        }
        // Tier 3 (fallback): full kernel `proc_listallpids` scan for newly launched 0-window apps.
        if let fullHit = try resolveAppFromCandidates(liveRunningApplications(), query: query) {
            return fullHit
        }

        if let bid = query.bundleId, !bid.isEmpty {
            throw DriverError(.targetNotFound, "No running application found with bundle_id '\(bid)'.")
        }
        let rawApp = query.app ?? ""
        throw DriverError(
            .targetNotFound,
            "No running GUI application matched '\(rawApp)'.",
            hint: "Run 'agent-driver apps' to inspect running app names and bundle_ids, or launch it with 'agent-driver app --app \"\(rawApp)\" --op launch'."
        )
    }

    private func resolveAppFromCandidates(_ running: [NSRunningApplication], query: TargetQuery) throws -> CanonicalTarget? {
        if let bid = query.bundleId, !bid.isEmpty {
            let matches = running.filter { ($0.bundleIdentifier ?? "").caseInsensitiveCompare(bid) == .orderedSame }
            if matches.count == 1, let app = matches.first { return makeTarget(app) }
            if matches.count > 1 { throw ambiguousAppError(query: bid, matches: matches) }
            return nil
        }

        guard let rawApp = query.app, !rawApp.isEmpty else { return nil }

        let byBid = running.filter { ($0.bundleIdentifier ?? "").caseInsensitiveCompare(rawApp) == .orderedSame }
        if byBid.count == 1, let app = byBid.first { return makeTarget(app) }
        if byBid.count > 1 { throw ambiguousAppError(query: rawApp, matches: byBid) }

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
        return nil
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
        try listWindowsInternal(target: target, enrichAxTitles: true).windows
    }

    public func listWindows(target: TargetQuery?, enrichAxTitles: Bool) throws -> [WindowInfo] {
        try listWindowsInternal(target: target, enrichAxTitles: enrichAxTitles).windows
    }

    private func listWindowsInternal(
        target: TargetQuery?,
        enrichAxTitles: Bool
    ) throws -> (windows: [WindowInfo], scopedAxWins: [AXUIElement], scopedAxIds: Set<Int>) {
        let filterPid: Int32? = try target.map { try resolveApp($0).pid }
        let cgList = ax.cgWindowList()
        let frontPid = ax.frontmostPid()

        // Enrich window titles via AX so windows expose real titles even without Screen Recording TCC.
        // Scoped queries fetch `AXWindows` once and reuse it for ghost-filtering, offscreen windows, and default selection.
        final class AxTitleBag: @unchecked Sendable {
            private let lock = NSLock()
            var titlesByWindowId: [Int: String] = [:]
            /// Tracks live AX window IDs per PID whenever `kAXWindowsAttribute` succeeded (even if empty,
            /// so closing an app's *last* window still filters fading ghost windows).
            var knownIdsByPid: [Int32: Set<Int>] = [:]
            func markReadable(pid: Int32) {
                lock.lock()
                if knownIdsByPid[pid] == nil { knownIdsByPid[pid] = [] }
                lock.unlock()
            }
            func record(pid: Int32, wid: Int, title: String?) {
                lock.lock()
                knownIdsByPid[pid, default: []].insert(wid)
                if let t = title, !t.isEmpty {
                    titlesByWindowId[wid] = t
                }
                lock.unlock()
            }
        }
        let titleBag = AxTitleBag()
        var scopedAxWins: [AXUIElement] = []
        var scopedAxIdByIdx: [Int: Int] = [:]
        if enrichAxTitles && AXIsProcessTrusted() {
            if let fp = filterPid {
                if let axWins = axWindowsForAppIfReadable(pid: fp, timeoutSec: 0.4) {
                    scopedAxWins = axWins
                    titleBag.markReadable(pid: fp)
                    for (idx, axWin) in axWins.enumerated() {
                        AXUIElementSetMessagingTimeout(axWin, 0.25)
                        if let wid = ax.axWindowId(of: axWin) {
                            scopedAxIdByIdx[idx] = wid
                            titleBag.record(pid: fp, wid: wid, title: ax.stringAttr(axWin, kAXTitleAttribute))
                        }
                    }
                }
            } else {
                var pidsNeedingTitles: [Int32] = []
                var seenPids = Set<Int32>()
                for w in cgList {
                    let layer = (w[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
                    if layer != 0 { continue }
                    let alpha = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
                    if alpha <= 0.01 { continue }
                    let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
                    guard pid > 0, !seenPids.contains(pid) else { continue }
                    let cgTitle = (w[kCGWindowName as String] as? String) ?? ""
                    if cgTitle.isEmpty {
                        seenPids.insert(pid)
                        pidsNeedingTitles.append(pid)
                    }
                }
                if !pidsNeedingTitles.isEmpty {
                    DispatchQueue.concurrentPerform(iterations: pidsNeedingTitles.count) { idx in
                        let pid = pidsNeedingTitles[idx]
                        if let axWins = self.axWindowsForAppIfReadable(pid: pid, timeoutSec: 0.08) {
                            titleBag.markReadable(pid: pid)
                            for axWin in axWins {
                                AXUIElementSetMessagingTimeout(axWin, 0.08)
                                if let wid = self.ax.axWindowId(of: axWin) {
                                    titleBag.record(pid: pid, wid: wid, title: self.ax.stringAttr(axWin, kAXTitleAttribute))
                                }
                            }
                        }
                    }
                }
            }
        }

        var out: [WindowInfo] = []
        var zOrder = 0

        for w in cgList {
            let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
            if let fp = filterPid, pid != fp { continue }
            let layer = (w[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            if layer != 0 { continue }
            let alpha = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            if alpha <= 0.01 { continue }
            let wid = (w[kCGWindowNumber as String] as? NSNumber)?.intValue ?? 0
            // Skip closing/fading AppKit ghost windows that AXWindows has already removed (including last window).
            if alpha < 0.98, let known = titleBag.knownIdsByPid[pid], !known.contains(wid) {
                continue
            }
            let bounds = ax.rectFromCgBounds(w[kCGWindowBounds as String] as? [String: Any])
            if bounds.w < 10 || bounds.h < 10 { continue }

            let ownerName = (w[kCGWindowOwnerName as String] as? String) ?? ""
            let cgTitle = (w[kCGWindowName as String] as? String) ?? ""
            let axTitle = titleBag.titlesByWindowId[wid] ?? ""
            let title = !axTitle.isEmpty ? axTitle : cgTitle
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

        // For app-scoped queries, reuse `scopedAxWins` to surface minimized/offscreen AX windows
        // without issuing a second `kAXWindowsAttribute` IPC.
        if let fp = filterPid, AXIsProcessTrusted() {
            let existingIds = Set(out.map { $0.windowId })
            let candidateAxWins = scopedAxWins.isEmpty ? axWindowsForApp(pid: fp, timeoutSec: 0.4) : scopedAxWins
            let hasOffscreen = candidateAxWins.enumerated().contains { idx, axWin in
                let wid = scopedAxIdByIdx[idx] ?? ax.axWindowId(of: axWin) ?? 0
                return wid > 0 && !existingIds.contains(wid)
            }
            if hasOffscreen {
                let appObj = NSRunningApplication(processIdentifier: fp)
                let appName = appObj?.localizedName ?? ""
                let bundleId = appObj?.bundleIdentifier ?? ""
                let appEl = AXUIElementCreateApplication(fp)
                AXUIElementSetMessagingTimeout(appEl, 0.4)
                let mainWid = ax.elementAttr(appEl, kAXMainWindowAttribute).flatMap { ax.axWindowId(of: $0) }
                var offscreen: [(priority: Int, info: WindowInfo)] = []
                for (idx, axWin) in candidateAxWins.enumerated() {
                    AXUIElementSetMessagingTimeout(axWin, 0.25)
                    guard let wid = scopedAxIdByIdx[idx] ?? ax.axWindowId(of: axWin), wid > 0, !existingIds.contains(wid) else { continue }
                    let bounds = ax.frame(of: axWin) ?? RectDTO(x: 0, y: 0, w: 0, h: 0)
                    if bounds.w < 10 || bounds.h < 10 { continue }
                    let minimized = ax.boolAttr(axWin, kAXMinimizedAttribute) ?? false
                    let title = titleBag.titlesByWindowId[wid] ?? ax.stringAttr(axWin, kAXTitleAttribute) ?? ""
                    let subrole = ax.stringAttr(axWin, kAXSubroleAttribute) ?? ""
                    var prio = 0
                    if wid == mainWid { prio += 100 }
                    if minimized { prio += 50 }
                    if subrole == "AXStandardWindow" { prio += 20 }
                    if !title.isEmpty { prio += 5 }
                    let info = WindowInfo(
                        windowId: wid,
                        bundleId: bundleId,
                        appName: appName,
                        pid: fp,
                        title: title,
                        state: minimized ? "minimized" : "hidden",
                        minimized: minimized,
                        hidden: !minimized,
                        maximized: false,
                        occlusionRatio: 0.0,
                        occludedBy: [],
                        bounds: bounds,
                        displayId: ax.displayId(for: bounds)
                    )
                    offscreen.append((prio, info))
                }
                offscreen.sort { $0.priority > $1.priority }
                out.append(contentsOf: offscreen.map { $0.info })
            }
        }

        let scopedIds = filterPid.flatMap { titleBag.knownIdsByPid[$0] } ?? []
        return (out, scopedAxWins, scopedIds)
    }

    /// Chooses the default target window when no explicit `--window-id` or `--window` title is specified,
    /// preferring a primary `AXWindow` over transient attached modal sheets (e.g. XPC `NSOpenPanel`).
    public static func selectDefaultWindow(from wins: [WindowInfo], axWindowIds: Set<Int>) -> WindowInfo? {
        guard !wins.isEmpty else { return nil }
        if !axWindowIds.isEmpty, let primary = wins.first(where: { axWindowIds.contains($0.windowId) }) {
            return primary
        }
        return wins.first
    }

    public func resolveWindow(_ query: TargetQuery) throws -> (CanonicalTarget, WindowInfo) {
        try resolveWindowInternal(query, includeVisualMeta: true)
    }

    public func resolveWindowFast(_ query: TargetQuery) throws -> (CanonicalTarget, WindowInfo) {
        try resolveWindowInternal(query, includeVisualMeta: false)
    }

    private func resolveWindowInternal(_ query: TargetQuery, includeVisualMeta: Bool) throws -> (CanonicalTarget, WindowInfo) {
        let appTarget = try resolveApp(query)

        // Fast path when caller already specified `--window-id`: avoid computing 400-pt occlusion grids
        // or reading AX titles for unrelated windows of the same app (~10x faster on multi-window apps).
        if let targetWid = query.windowId {
            let cgList = ax.cgWindowList()
            var zOrderForPid = 0
            for w in cgList {
                let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
                if pid != appTarget.pid { continue }
                let layer = (w[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
                if layer != 0 { continue }
                let alpha = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
                if alpha <= 0.01 { continue }
                let wid = (w[kCGWindowNumber as String] as? NSNumber)?.intValue ?? 0
                let bounds = ax.rectFromCgBounds(w[kCGWindowBounds as String] as? [String: Any])
                if bounds.w < 10 || bounds.h < 10 { continue }
                if wid == targetWid {
                    // Reject fading ghost windows that AXWindows has already removed.
                    if alpha < 0.98, let liveIds = appWindowIds(pid: appTarget.pid), !liveIds.contains(targetWid) {
                        break
                    }
                    var title = (w[kCGWindowName as String] as? String) ?? ""
                    if includeVisualMeta && title.isEmpty, AXIsProcessTrusted(), let axWin = findAxWindow(pid: appTarget.pid, windowId: targetWid) {
                        title = ax.stringAttr(axWin, kAXTitleAttribute) ?? ""
                    }
                    let appObj = NSRunningApplication(processIdentifier: appTarget.pid)
                    let isHidden = appObj?.isHidden ?? false
                    let occ = includeVisualMeta ? ax.computeOcclusion(windowId: wid, targetRect: bounds, cgList: cgList) : (ratio: 0.0, occludedBy: [String]())
                    let state: String = {
                        if !includeVisualMeta { return isHidden ? "hidden" : "normal" }
                        if isHidden { return "hidden" }
                        let frontPid = ax.frontmostPid()
                        let isFront = (frontPid != nil) ? (appTarget.pid == frontPid) : (appObj?.isActive ?? false)
                        if zOrderForPid == 0 && isFront { return "foreground_top" }
                        if occ.ratio >= 0.85 { return "behind_other_windows" }
                        if occ.ratio > 0.05 { return "partially_occluded" }
                        return "background_unoccluded"
                    }()
                    let wi = WindowInfo(
                        windowId: wid,
                        bundleId: appTarget.bundleId,
                        appName: appTarget.name,
                        pid: appTarget.pid,
                        title: title,
                        state: state,
                        minimized: false,
                        hidden: isHidden,
                        maximized: false,
                        occlusionRatio: occ.ratio,
                        occludedBy: occ.occludedBy,
                        bounds: bounds,
                        displayId: includeVisualMeta ? ax.displayId(for: bounds) : 0
                    )
                    return (withWindow(appTarget, wid: wi.windowId, title: wi.title), wi)
                }
                zOrderForPid += 1
            }
            // Fall back to AXWindows so minimized/hidden/not-yet-onscreen windows remain addressable.
            let axWins = axWindowsForApp(pid: appTarget.pid, timeoutSec: 0.4)
            if let axWin = axWins.first(where: { ax.axWindowId(of: $0) == targetWid }) {
                let wid = ax.axWindowId(of: axWin) ?? targetWid
                let title = ax.stringAttr(axWin, kAXTitleAttribute) ?? ""
                let bounds = ax.frame(of: axWin) ?? RectDTO(x: 0, y: 0, w: 0, h: 0)
                let minimized = ax.boolAttr(axWin, kAXMinimizedAttribute) ?? false
                let appHidden = NSRunningApplication(processIdentifier: appTarget.pid)?.isHidden ?? false
                let state = minimized ? "minimized" : (appHidden ? "hidden" : "offscreen")
                let wi = WindowInfo(
                    windowId: wid, bundleId: appTarget.bundleId, appName: appTarget.name, pid: appTarget.pid, title: title,
                    state: state, minimized: minimized, hidden: appHidden, maximized: false,
                    occlusionRatio: 0.0, occludedBy: [], bounds: bounds, displayId: ax.displayId(for: bounds)
                )
                return (withWindow(appTarget, wid: wid, title: title), wi)
            }
            throw DriverError(.targetNotFound, "Window \(targetWid) not found for app '\(appTarget.name)'.")
        }

        let listed = try listWindowsInternal(target: TargetQuery(pid: appTarget.pid), enrichAxTitles: true)
        let wins = listed.windows
        let axWins = listed.scopedAxWins
        let axWinIds = listed.scopedAxIds

        func makeOffscreenWindowInfo(axWin: AXUIElement) -> (CanonicalTarget, WindowInfo) {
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

        if let wid = query.windowId {
            if let w = wins.first(where: { $0.windowId == wid }) {
                return (withWindow(appTarget, wid: w.windowId, title: w.title), w)
            }
            // Fall back to AXWindows so minimized/hidden windows remain addressable (e.g. `window --op unminimize`).
            if let axWin = axWins.first(where: { ax.axWindowId(of: $0) == wid }) {
                return makeOffscreenWindowInfo(axWin: axWin)
            }
            throw DriverError(.targetNotFound, "Window \(wid) not found for app '\(appTarget.name)'.")
        }

        if let wTitle = query.windowTitle, !wTitle.isEmpty {
            let lower = wTitle.lowercased()
            let matches = wins.filter { $0.title.lowercased().contains(lower) }
            if matches.count == 1, let w = matches.first { return (withWindow(appTarget, wid: w.windowId, title: w.title), w) }
            if matches.count > 1 {
                throw DriverError(.ambiguous, "Multiple windows in '\(appTarget.name)' matched title '\(wTitle)'.", hint: "Specify --window-id from candidates.", data: ["candidates": matches.map { $0.toDict() }])
            }
            let axMatches = axWins.filter {
                (ax.stringAttr($0, kAXTitleAttribute) ?? "").lowercased().contains(lower)
            }
            if axMatches.count == 1, let axWin = axMatches.first {
                return makeOffscreenWindowInfo(axWin: axWin)
            }
            if axMatches.count > 1 {
                let cands = axMatches.map { makeOffscreenWindowInfo(axWin: $0).1.toDict() }
                throw DriverError(.ambiguous, "Multiple minimized/hidden windows in '\(appTarget.name)' matched title '\(wTitle)'.", hint: "Specify --window-id from candidates.", data: ["candidates": cands])
            }
            throw DriverError(.targetNotFound, "No window in '\(appTarget.name)' matched title '\(wTitle)'.")
        }

        if let chosen = Self.selectDefaultWindow(from: wins, axWindowIds: axWinIds) {
            return (withWindow(appTarget, wid: chosen.windowId, title: chosen.title), chosen)
        }

        if let axWin = axWins.first {
            return makeOffscreenWindowInfo(axWin: axWin)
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
            if ax.boolAttr(axWin, kAXMinimizedAttribute) == true {
                _ = AXUIElementSetAttributeValue(axWin, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                let unminDeadline = Date().addingTimeInterval(0.4)
                while Date() < unminDeadline {
                    if ax.boolAttr(axWin, kAXMinimizedAttribute) != true { break }
                    Thread.sleep(forTimeInterval: 0.04)
                }
            }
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
            if let parentId = ax.axWindowId(of: axWin), parentId != winInfo.windowId {
                throw DriverError(
                    .config,
                    "Window \(winInfo.windowId) is a sheet of window \(parentId); closing it would close the parent document.",
                    hint: "Press one of the sheet's buttons (snapshot --window-id \(parentId) --scope sheet)."
                )
            }
            guard let closeBtn = ax.elementAttr(axWin, kAXCloseButtonAttribute) else {
                throw DriverError(.actionFailed, "Window does not expose an AXCloseButton.")
            }
            AXUIElementSetMessagingTimeout(closeBtn, 1.0)
            let rc = AXUIElementPerformAction(closeBtn, kAXPressAction as CFString)

            // Pressing close on an unsaved document often opens an AppKit modal sheet synchronously,
            // causing AXPress to time out with kAXErrorCannotComplete (-25204) even though the sheet opened.
            let checkDeadline = Date().addingTimeInterval(rc == .success ? 0.35 : 0.25)
            var closeStatus = "requested"
            while Date() < checkDeadline {
                if !isWindowPresent(pid: resolved.pid, windowId: winInfo.windowId) {
                    closeStatus = "closed"
                    break
                }
                if let liveWin = findAxWindow(pid: resolved.pid, windowId: winInfo.windowId),
                   ax.hasAttachedSheetOrDialog(liveWin) {
                    closeStatus = "sheet_opened"
                    break
                }
                Thread.sleep(forTimeInterval: 0.05)
            }

            if closeStatus == "closed" {
                return (["ok": true, "op": op, "close_status": "closed", "target": resolved.toDict()], winInfo.windowId)
            }
            if closeStatus == "sheet_opened" {
                return ([
                    "ok": true,
                    "op": op,
                    "close_status": "sheet_opened",
                    "hint": "Window close opened a confirmation sheet/dialog (e.g. Save/Delete). Use the attached @eN refs (or run 'snapshot') and press the desired button.",
                    "target": resolved.toDict()
                ], nil)
            }
            guard rc == .success else {
                throw DriverError(
                    .actionFailed,
                    "Failed to press window close button (AXError \(rc.rawValue)).",
                    hint: "Run 'agent-driver snapshot' on the window to check whether a modal dialog or disabled close button blocked closing."
                )
            }
            return (["ok": true, "op": op, "close_status": closeStatus, "target": resolved.toDict()], winInfo.windowId)

        default:
            throw DriverError(.config, "Unsupported os.window_op '\(op)'. Expected focus|raise|move|resize|minimize|unminimize|close.")
        }
    }

    public func appWindowIds(pid: Int32) -> Set<Int>? {
        guard AXIsProcessTrusted(), let wins = axWindowsForAppIfReadable(pid: pid, timeoutSec: 0.4) else { return nil }
        return Set(wins.compactMap { ax.axWindowId(of: $0) })
    }

    public func axWindowsForAppIfReadable(pid: Int32, timeoutSec: Float = 1.0) -> [AXUIElement]? {
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, timeoutSec)
        return ax.copyAttr(appEl, kAXWindowsAttribute) as? [AXUIElement]
    }

    public func axWindowsForApp(pid: Int32, timeoutSec: Float = 1.0) -> [AXUIElement] {
        axWindowsForAppIfReadable(pid: pid, timeoutSec: timeoutSec) ?? []
    }

    public func findAxWindow(pid: Int32, windowId: Int) -> AXUIElement? {
        let wins = axWindowsForApp(pid: pid)
        guard windowId > 0 else { return wins.first }
        if let exact = wins.first(where: { ax.axWindowId(of: $0) == windowId }) {
            return exact
        }
        // Check if `windowId` refers to a modal AXSheet/AXDialog attached to one of this app's AXWindows.
        for w in wins {
            if let sheets = ax.copyAttr(w, "AXSheets") as? [AXUIElement],
               sheets.contains(where: { ax.axWindowId(of: $0) == windowId }) {
                return w
            }
            if ax.children(of: w).contains(where: {
                let role = ax.stringAttr($0, kAXRoleAttribute) ?? ""
                return (role == "AXSheet" || role == "AXDialog") && ax.axWindowId(of: $0) == windowId
            }) {
                return w
            }
        }
        // Never silently fall back to a different window when AX window IDs are readable and `windowId` is gone.
        let anyHasId = wins.contains { ax.axWindowId(of: $0) != nil }
        return anyHasId ? nil : wins.first
    }

    public func isWindowPresent(pid: Int32, windowId: Int) -> Bool {
        if windowId <= 0 {
            return !axWindowsForApp(pid: pid).isEmpty
        }
        let axWinsOpt = AXIsProcessTrusted() ? axWindowsForAppIfReadable(pid: pid, timeoutSec: 0.4) : nil
        let axIds: Set<Int>? = axWinsOpt.map { Set($0.compactMap { ax.axWindowId(of: $0) }) }
        if let ids = axIds, ids.contains(windowId) {
            return true
        }
        let cgList = ax.cgWindowList()
        for w in cgList {
            let p = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
            let wid = (w[kCGWindowNumber as String] as? NSNumber)?.intValue ?? 0
            guard p == pid && wid == windowId else { continue }
            let layer = (w[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            let alpha = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            if layer != 0 || alpha <= 0.01 { continue }
            // Ignore fading AppKit ghost windows already removed from AXWindows.
            if alpha < 0.98, let ids = axIds, !ids.contains(windowId) { continue }
            return true
        }
        return false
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
