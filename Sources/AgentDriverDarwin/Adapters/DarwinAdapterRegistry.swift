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
    private var entries: [String: Entry] = [:]

    public init(ax: DarwinAXHelpers, appWindows: DarwinAppWindowService, sessionGuard: DarwinSessionGuard) {
        self.ax = ax
        self.appWindows = appWindows
        self.sessionGuard = sessionGuard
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
                    visitBudget: sampleBudget, maxDepth: 8, includeBounds: false
                )
                if DarwinAXHelpers.isLikelyAxBlind(raw) {
                    _ = self.ax.enableEnhancedA11y(pid: resolved.pid, appEl: appEl, keepA11y: guards.keepA11y)
                    let warmupDeadline = Date().addingTimeInterval(0.6)
                    while Date() < warmupDeadline && DarwinAXHelpers.isLikelyAxBlind(raw) {
                        Thread.sleep(forTimeInterval: 0.1)
                        raw = self.ax.captureSemanticTree(
                            rootEl: axWin, target: resolved, windowState: winInfo.state, offset: 0,
                            visitBudget: sampleBudget, maxDepth: 8, includeBounds: false
                        )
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
    }
}
