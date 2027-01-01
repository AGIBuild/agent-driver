import AgentDriverCore
import ApplicationServices
import CoreGraphics
import Foundation

/// Phase 2 Allowlisted In-Process Adapter Registry (zero shell execution; strictly registered Swift handlers).
public final class DarwinAdapterRegistry {
    private struct Entry {
        let descriptor: AdapterDescriptor
        let handler: (TargetQuery?, [String: Any], Int32, GuardContext) throws -> [String: Any]
    }

    private let ax: DarwinAXHelpers
    private let appWindows: DarwinAppWindowService
    private let sessionGuard: DarwinSessionGuard
    private let waiter: DarwinEventWaiter
    private var entries: [String: Entry] = [:]

    public init(ax: DarwinAXHelpers, appWindows: DarwinAppWindowService, sessionGuard: DarwinSessionGuard, waiter: DarwinEventWaiter = DarwinEventWaiter()) {
        self.ax = ax
        self.appWindows = appWindows
        self.sessionGuard = sessionGuard
        self.waiter = waiter
        registerBuiltInAdapters()
    }

    public func register(
        _ descriptor: AdapterDescriptor,
        handler: @escaping (TargetQuery?, [String: Any], Int32, GuardContext) throws -> [String: Any]
    ) {
        entries[descriptor.name] = Entry(descriptor: descriptor, handler: handler)
    }

    public func list() -> [AdapterDescriptor] {
        entries.values.map { $0.descriptor }.sorted { $0.name < $1.name }
    }

    public func isMutating(_ name: String) -> Bool? {
        entries[name]?.descriptor.isMutating
    }

    public func execute(name: String, target: TargetQuery?, args: [String: Any], peerPid: Int32, guards: GuardContext) throws -> [String: Any] {
        guard let entry = entries[name] else {
            let avail = list().map { $0.name }.joined(separator: ", ")
            throw DriverError(.config, "Unknown adapter '\(name)'.", hint: "Available adapters: \(avail)")
        }
        return try entry.handler(target, args, peerPid, guards)
    }

    private func registerBuiltInAdapters() {
        register(AdapterDescriptor(
            name: "workspace.summary",
            summary: "Read-only multi-display workspace inventory (displays, frontmost app, window occlusion counts, idle ms).",
            isMutating: false,
            requiresTarget: false,
            usage: "agent-driver adapter exec --name workspace.summary"
        )) { [unowned self] _, _, _, _ in
            let apps = try self.appWindows.listApps(runningOnly: true)
            let windows = try self.appWindows.listWindows(target: nil, enrichAxTitles: false)
            let frontApp = apps.first(where: { $0.frontmost })

            var displayIds = [CGDirectDisplayID](repeating: 0, count: 16)
            var displayCount: UInt32 = 0
            _ = CGGetActiveDisplayList(16, &displayIds, &displayCount)
            let displays: [[String: Any]] = (0..<Int(displayCount)).map { i in
                let d = displayIds[i]
                let b = CGDisplayBounds(d)
                return [
                    "display_id": Int(d),
                    "is_main": d == CGMainDisplayID(),
                    "bounds": ["x": Int(b.origin.x), "y": Int(b.origin.y), "w": Int(b.size.width), "h": Int(b.size.height)]
                ]
            }

            let activeApps: [[String: Any]] = apps
                .filter { $0.windowCount > 0 || $0.frontmost }
                .map {
                    [
                        "name": $0.name,
                        "bundle_id": $0.bundleId,
                        "pid": Int($0.pid),
                        "window_count": $0.windowCount,
                        "frontmost": $0.frontmost
                    ]
                }

            return [
                "displays": displays,
                "running_gui_apps": apps.count,
                "visible_windows": windows.count,
                "occluded_windows": windows.filter { $0.occlusionRatio >= 0.5 }.count,
                "frontmost_app": frontApp?.toDict() ?? NSNull(),
                "apps": activeApps,
                "human_idle_ms": self.sessionGuard.humanIdleMs(),
                "permissions": self.sessionGuard.permissionStatus().toDict()
            ]
        }

        register(AdapterDescriptor(
            name: "ide.probe",
            summary: "Read-only IDE/Electron accessibility & window readiness probe for upper-layer orchestrators.",
            isMutating: false,
            requiresTarget: true,
            usage: "agent-driver adapter exec --name ide.probe --app <name|bundle_id>"
        )) { [unowned self] target, _, _, guards in
            guard let tq = target else {
                throw DriverError(.config, "ide.probe requires a target (--app <name|bundle_id> or --pid <pid>).")
            }
            let (resolved, winInfo) = try self.appWindows.resolveWindow(tq)
            let appEl = AXUIElementCreateApplication(resolved.pid)
            AXUIElementSetMessagingTimeout(appEl, 1.0)
            let hydration = self.waiter.beginHydrationWait(pid: resolved.pid)
            defer { hydration?.finish() }
            self.ax.ensureEnhancedA11yIfNeeded(
                pid: resolved.pid,
                appEl: appEl,
                bundleId: resolved.bundleId,
                appPath: resolved.appPath,
                keepA11y: guards.keepA11y
            )

            let sampleBudget = 200
            var exposedChildren = 0
            var axBlind = true
            var axTitle = winInfo.title
            if let axWin = self.appWindows.findAxWindow(pid: resolved.pid, windowId: winInfo.windowId) {
                var raw = self.ax.captureSemanticTree(
                    rootEl: axWin, target: resolved, windowState: winInfo.state, offset: 0,
                    visitBudget: sampleBudget, maxDepth: 24, includeBounds: false
                )
                if DarwinAXHelpers.isLikelyAxBlind(raw) {
                    _ = self.ax.enableEnhancedA11y(pid: resolved.pid, appEl: appEl, keepA11y: guards.keepA11y)
                    let isElectron = DarwinAXHelpers.isLikelyChromiumOrElectron(appPath: resolved.appPath, bundleId: resolved.bundleId)
                    let warmupSec = isElectron ? 3.5 : 0.8
                    let warmupStart = Date()
                    let warmupDeadline = warmupStart.addingTimeInterval(warmupSec)
                    var retriedEnable = false
                    while Date() < warmupDeadline && DarwinAXHelpers.isLikelyAxBlind(raw) {
                        if let h = hydration {
                            _ = h.waitForNextEvent(timeoutMs: 120)
                        } else {
                            Thread.sleep(forTimeInterval: 0.15)
                        }
                        if !retriedEnable && Date().timeIntervalSince(warmupStart) >= 1.2 {
                            retriedEnable = true
                            _ = self.ax.enableEnhancedA11y(pid: resolved.pid, appEl: appEl, keepA11y: guards.keepA11y)
                        }
                        if let refreshedWin = self.appWindows.findAxWindow(pid: resolved.pid, windowId: winInfo.windowId) {
                            raw = self.ax.captureSemanticTree(
                                rootEl: refreshedWin, target: resolved, windowState: winInfo.state, offset: 0,
                                visitBudget: sampleBudget, maxDepth: 24, includeBounds: false
                            )
                        }
                    }
                }
                exposedChildren = raw.visitedNodes
                axBlind = DarwinAXHelpers.isLikelyAxBlind(raw)
                if axTitle.isEmpty { axTitle = self.ax.stringAttr(axWin, kAXTitleAttribute) ?? "" }
            }

            return [
                "target": resolved.toDict(),
                "window_title": axTitle,
                "window_state": winInfo.state,
                "occlusion_ratio": winInfo.occlusionRatio,
                "bounds": winInfo.bounds.toDict(),
                "display_id": winInfo.displayId,
                "sampled_ax_nodes": exposedChildren,
                "sample_budget": sampleBudget,
                "ax_blind_suspected": axBlind,
                "self_enabled_a11y": self.ax.exportSelfEnabledPids().contains(resolved.pid),
                "recommended_tier": axBlind ? "vision_ocr" : "ax_semantic"
            ]
        }

        register(AdapterDescriptor(
            name: "web.probe",
            summary: "Read-only browser/web-app probe returning active URL, tabs, AXWebArea readiness, and attached sheets.",
            isMutating: false,
            requiresTarget: true,
            usage: "agent-driver adapter exec --name web.probe --app <browser>"
        )) { [unowned self] target, _, _, guards in
            guard let tq = target else {
                throw DriverError(.config, "web.probe requires a target (--app <name|bundle_id> or --pid <pid>).")
            }
            let (resolved, winInfo) = try self.appWindows.resolveWindow(tq)
            let appEl = AXUIElementCreateApplication(resolved.pid)
            AXUIElementSetMessagingTimeout(appEl, 1.0)
            let hydration = self.waiter.beginHydrationWait(pid: resolved.pid)
            defer { hydration?.finish() }
            self.ax.ensureEnhancedA11yIfNeeded(
                pid: resolved.pid,
                appEl: appEl,
                bundleId: resolved.bundleId,
                appPath: resolved.appPath,
                keepA11y: guards.keepA11y
            )

            let sampleBudget = 200
            var axTitle = winInfo.title
            var webAreaFound = false
            var webTitle = ""
            var webUrl = ""
            var webLoaded = false
            var sampledNodes = 0
            var axBlind = true
            var tabs: [[String: Any]] = []
            var hasSheet = false
            var sheetIds: [Int] = []

            if let axWin = self.appWindows.findAxWindow(pid: resolved.pid, windowId: winInfo.windowId) {
                if axTitle.isEmpty { axTitle = self.ax.stringAttr(axWin, kAXTitleAttribute) ?? "" }
                hasSheet = self.ax.hasAttachedSheetOrDialog(axWin)
                sheetIds = Array(self.ax.attachedSheetWindowIds(for: axWin)).sorted()
                tabs = self.ax.collectBrowserTabs(in: axWin)

                var webArea = self.ax.findActiveWebArea(in: axWin)
                if webArea == nil {
                    let lowerBid = resolved.bundleId.lowercased()
                    let isBrowser = DarwinAXHelpers.isLikelyChromiumOrElectron(appPath: resolved.appPath, bundleId: resolved.bundleId)
                        || lowerBid.contains("safari")
                        || lowerBid.contains("firefox")
                    // Enable accessibility once upfront, then wake via AXObserver as soon as the renderer attaches AXWebArea.
                    _ = self.ax.enableEnhancedA11y(pid: resolved.pid, appEl: appEl, keepA11y: guards.keepA11y)
                    let waitSec = isBrowser ? 4.0 : 0.8
                    let waitStart = Date()
                    let deadline = waitStart.addingTimeInterval(waitSec)
                    var retriedEnable = false
                    while Date() < deadline && webArea == nil {
                        if let refreshed = self.appWindows.findAxWindow(pid: resolved.pid, windowId: winInfo.windowId) {
                            webArea = self.ax.findActiveWebArea(in: refreshed)
                            if webArea != nil {
                                tabs = self.ax.collectBrowserTabs(in: refreshed)
                                break
                            }
                        }
                        if !retriedEnable && Date().timeIntervalSince(waitStart) >= 1.5 {
                            retriedEnable = true
                            _ = self.ax.enableEnhancedA11y(pid: resolved.pid, appEl: appEl, keepA11y: guards.keepA11y)
                        }
                        if let h = hydration {
                            _ = h.waitForNextEvent(timeoutMs: 120)
                        } else {
                            Thread.sleep(forTimeInterval: 0.15)
                        }
                    }
                }

                if let wa = webArea {
                    webAreaFound = true
                    webTitle = DarwinAXHelpers.cleanLabel(self.ax.stringAttr(wa, kAXTitleAttribute))
                    webUrl = self.ax.urlString(of: wa) ?? self.ax.findAddressBarValue(in: axWin) ?? ""
                    webLoaded = self.ax.boolAttr(wa, "AXLoaded") ?? true
                    let raw = self.ax.captureSemanticTree(
                        rootEl: wa, target: resolved, windowState: winInfo.state, offset: 0,
                        visitBudget: sampleBudget, maxDepth: 10, includeBounds: false
                    )
                    sampledNodes = raw.visitedNodes
                    axBlind = DarwinAXHelpers.isLikelyAxBlind(raw)
                } else {
                    webUrl = self.ax.findAddressBarValue(in: axWin) ?? ""
                    let raw = self.ax.captureSemanticTree(
                        rootEl: axWin, target: resolved, windowState: winInfo.state, offset: 0,
                        visitBudget: sampleBudget, maxDepth: 8, includeBounds: false
                    )
                    sampledNodes = raw.visitedNodes
                    axBlind = DarwinAXHelpers.isLikelyAxBlind(raw)
                }
            }

            return [
                "target": resolved.toDict(),
                "window_title": axTitle,
                "window_state": winInfo.state,
                "occlusion_ratio": winInfo.occlusionRatio,
                "bounds": winInfo.bounds.toDict(),
                "display_id": winInfo.displayId,
                "web_area_found": webAreaFound,
                "web_title": webTitle,
                "url": webUrl,
                "web_loaded": webLoaded,
                "tabs": tabs,
                "tab_count": tabs.count,
                "has_attached_sheet": hasSheet,
                "attached_sheet_window_ids": sheetIds,
                "sampled_ax_nodes": sampledNodes,
                "sample_budget": sampleBudget,
                "ax_blind_suspected": axBlind,
                "self_enabled_a11y": self.ax.exportSelfEnabledPids().contains(resolved.pid),
                "recommended_tier": axBlind ? "vision_ocr" : "ax_semantic"
            ]
        }
    }
}
