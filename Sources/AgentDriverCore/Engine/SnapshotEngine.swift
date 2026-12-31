import Foundation

/// Stored entry binding `@eN` to its live platform handle & semantic identity fingerprint.
public struct RefEntry {
    public let ref: String
    public let stableKey: String
    public let shortRole: String
    public let label: String
    public let renderedLine: String
    public let handle: AnyObject?
}

public struct SnapshotOutput {
    public let rev: Int
    public let baseRev: Int?
    public let mode: String // "full" | "diff"
    public let tree: String
    public let visitedNodes: Int
    public let emittedNodes: Int
    public let truncated: Bool
    public let axBlindSuspected: Bool
    public let changedCount: Int?

    public func toDict() -> [String: Any] {
        var out: [String: Any] = [
            "rev": rev,
            "mode": mode,
            "tree": tree,
            "visited_nodes": visitedNodes,
            "emitted_nodes": emittedNodes,
            "truncated": truncated
        ]
        if let br = baseRev { out["base_rev"] = br }
        if let cc = changedCount { out["changed_count"] = cc }
        if axBlindSuspected { out["ax_blind_suspected"] = true }
        return out
    }
}

final class WindowRevisionState {
    var currentRev: Int = 0
    var activeScope: String = "window"
    var nextId: Int = 1
    var entriesByRef: [String: RefEntry] = [:]
    var refByIdentityKey: [String: String] = [:]
    var lastFullOrder: [String] = []
    var lastRenderedByRef: [String: String] = [:]
    var lastStatusOrder: [String] = []
    var lastStatusByKey: [String: String] = [:]
}

public final class SnapshotEngine {
    private let lock = NSLock()
    private var windows: [String: WindowRevisionState] = [:]

    public init() {}

    private func windowKey(pid: Int32, windowId: Int) -> String {
        "\(pid):\(windowId)"
    }

    public func invalidateWindow(pid: Int32, windowId: Int) {
        lock.lock()
        defer { lock.unlock() }
        if let st = windows[windowKey(pid: pid, windowId: windowId)] {
            st.currentRev += 1
            st.activeScope = "window"
            st.entriesByRef.removeAll()
            st.refByIdentityKey.removeAll()
            st.lastFullOrder.removeAll()
            st.lastRenderedByRef.removeAll()
            st.lastStatusOrder.removeAll()
            st.lastStatusByKey.removeAll()
        }
    }

    public func removeWindow(pid: Int32, windowId: Int) {
        lock.lock()
        defer { lock.unlock() }
        windows.removeValue(forKey: windowKey(pid: pid, windowId: windowId))
    }

    public func pruneDeadProcesses(isAlive: (Int32) -> Bool) {
        lock.lock()
        defer { lock.unlock() }
        windows = windows.filter { key, _ in
            guard let pidStr = key.split(separator: ":").first, let pid = Int32(pidStr) else { return false }
            return isAlive(pid)
        }
    }

    public var trackedWindowCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return windows.count
    }

    public func currentRev(pid: Int32, windowId: Int) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return windows[windowKey(pid: pid, windowId: windowId)]?.currentRev ?? 0
    }

    public func currentScope(pid: Int32, windowId: Int) -> String {
        lock.lock()
        defer { lock.unlock() }
        return windows[windowKey(pid: pid, windowId: windowId)]?.activeScope ?? "window"
    }

    public func resolveRef(pid: Int32, windowId: Int, expectedRev: Int, ref: String) throws -> RefEntry {
        lock.lock()
        defer { lock.unlock() }
        guard let st = windows[windowKey(pid: pid, windowId: windowId)] else {
            throw DriverError(
                .staleRef,
                "No snapshot revision exists for window \(windowId); run 'snapshot' first.",
                hint: "Run 'agent-driver snapshot' on the target window to obtain current @eN refs."
            )
        }
        guard st.currentRev == expectedRev else {
            throw DriverError(
                .staleRef,
                "Ref \(ref) is stale (requested rev \(expectedRev), current rev is \(st.currentRev)).",
                hint: "Use updated @eN refs from rev \(st.currentRev) and retry.",
                data: ["rev": st.currentRev, "base_rev": expectedRev]
            )
        }
        guard let entry = st.entriesByRef[ref] else {
            throw DriverError(
                .staleRef,
                "Ref \(ref) does not exist at rev \(expectedRev).",
                hint: "Run 'snapshot' to inspect valid @eN refs for this window.",
                data: ["rev": st.currentRev]
            )
        }
        return entry
    }

    public func resolveScopeHandle(pid: Int32, windowId: Int, ref: String) throws -> AnyObject {
        lock.lock()
        defer { lock.unlock() }
        guard let st = windows[windowKey(pid: pid, windowId: windowId)],
              let entry = st.entriesByRef[ref],
              let handle = entry.handle else {
            throw DriverError(
                .staleRef,
                "Scope ref \(ref) not found in active window revision.",
                hint: "Run a full 'snapshot' first, then pass a valid container @eN to --scope."
            )
        }
        return handle
    }

    public func render(
        capture: RawTreeCapture,
        wantDiff: Bool,
        baseRev: Int?,
        scoped: Bool,
        scope: String = "window",
        query: String?,
        maxNodes: Int,
        maxChars: Int,
        maxValChars: Int,
        includeBounds: Bool
    ) -> SnapshotOutput {
        lock.lock()
        defer { lock.unlock() }

        let wid = capture.target.windowId ?? 0
        let key = windowKey(pid: capture.target.pid, windowId: wid)
        let st = windows[key] ?? {
            let created = WindowRevisionState()
            windows[key] = created
            return created
        }()

        let prevRev = st.currentRev
        let prevScope = st.activeScope
        let prevRendered = st.lastRenderedByRef
        let prevOrder = st.lastFullOrder
        let prevStatusOrder = st.lastStatusOrder
        let prevStatusByKey = st.lastStatusByKey

        let qLower = query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hasQuery = !(qLower ?? "").isEmpty
        let isPartialScope = scoped && scope != "web"
        let preserveExistingRefs = isPartialScope || (scope != "window") || hasQuery

        let nextRev = prevRev + 1
        var newEntries: [String: RefEntry] = preserveExistingRefs ? st.entriesByRef : [:]
        var newIdentityMap: [String: String] = preserveExistingRefs ? st.refByIdentityKey : [:]
        var seenIdentityCounts: [String: Int] = [:]
        var usedRefsThisPass: Set<String> = []
        var emittedOrder: [String] = []
        var emittedRendered: [String: String] = [:]
        var emittedStatusOrder: [String] = []
        var emittedStatusByKey: [String: String] = [:]
        var seenStatusCounts: [String: Int] = [:]
        var lines: [String] = []
        var emittedCount = 0
        var charCount = 0
        var truncated = capture.truncatedByBudget

        let footer = "# truncated: true (use --scope @eN or --query <text>)"
        let headerTitle = Self.escapeQuoted(Self.truncateText(capture.target.windowTitle ?? "", limit: 120))
        let header = "# win:\(wid) app:\(capture.target.bundleId) title:\"\(headerTitle)\" rev:\(nextRev) state:\(capture.windowState)"
        lines.append(header)
        charCount += header.count + 1
        let contentBudget = max(charCount, maxChars - footer.count - 1)

        func previewOrAllocateIdentity(for node: SemanticNode) -> (idKey: String, ref: String, isFresh: Bool) {
            let baseKey = "\(node.stableKey)|\(node.shortRole)|\(node.label)"
            let occ = seenIdentityCounts[baseKey, default: 0]
            let idKey = (occ == 0) ? baseKey : "\(baseKey)#\(occ)"
            if let existing = st.refByIdentityKey[idKey], !usedRefsThisPass.contains(existing) {
                return (idKey, existing, false)
            }
            return (idKey, "@e\(st.nextId)", true)
        }

        func commitAllocatedIdentity(baseKey: String, idKey: String, ref: String, isFresh: Bool) {
            seenIdentityCounts[baseKey, default: 0] += 1
            usedRefsThisPass.insert(ref)
            if isFresh { st.nextId += 1 }
            newIdentityMap[idKey] = ref
        }

        func formatNodeLine(_ node: SemanticNode, ref: String?) -> String {
            var parts: [String] = []
            if let ref = ref { parts.append(ref) }
            parts.append(node.shortRole)
            if !node.label.isEmpty {
                let lbl = Self.escapeQuoted(Self.truncateText(node.label, limit: 120))
                parts.append("\"\(lbl)\"")
            }
            if node.isSecure {
                parts.append("[REDACTED]")
            } else if let val = node.value {
                let v = Self.escapeQuoted(Self.truncateText(val, limit: maxValChars))
                parts.append("val=\"\(v)\"")
            }
            if includeBounds, let b = node.bounds {
                parts.append("[\(b.x),\(b.y),\(b.w),\(b.h)]")
            }
            for s in node.states { parts.append(s) }
            if let range = node.shownRange, node.totalChildCount > range.1 {
                let nextOffset = range.1
                if let ref = ref {
                    parts.append("(\(node.totalChildCount) items, showing \(range.0)..\(range.1); use --scope \(ref) --offset \(nextOffset))")
                } else {
                    parts.append("(\(node.totalChildCount) items, showing \(range.0)..\(range.1))")
                }
            }
            return parts.joined(separator: " ")
        }

        func walk(_ node: SemanticNode, indent: Int) {
            if emittedCount >= maxNodes || charCount >= contentBudget {
                truncated = true
                return
            }

            let isCollapsibleWrapper = (node.shortRole == "grp")
                && !node.isActionable
                && node.label.isEmpty
                && node.value == nil
                && node.states.isEmpty
                && node.shownRange == nil
            if isCollapsibleWrapper {
                for c in node.children {
                    walk(c, indent: indent)
                    if emittedCount >= maxNodes || charCount >= contentBudget {
                        truncated = true
                        return
                    }
                }
                return
            }

            let needsContainerRef = node.shownRange != nil && node.totalChildCount > (node.shownRange?.1 ?? 0)
            let assignRef = node.isActionable || needsContainerRef

            var matchesQuery = true
            if hasQuery, let ql = qLower {
                matchesQuery = node.label.lowercased().contains(ql)
                    || (node.value?.lowercased().contains(ql) ?? false)
                    || node.shortRole.contains(ql)
            }

            let shouldPrint = !hasQuery || matchesQuery || (indent == 0 && node.shortRole == "win")
            let willAssignRef = assignRef && (!hasQuery || matchesQuery)

            if shouldPrint {
                let candidate = willAssignRef ? previewOrAllocateIdentity(for: node) : nil
                let rendered = formatNodeLine(node, ref: candidate?.ref)
                let pad = String(repeating: "  ", count: min(indent, 16))
                let fullLine = pad + rendered
                if charCount + fullLine.count + 1 > contentBudget {
                    truncated = true
                    return
                }
                if let cand = candidate {
                    let baseKey = "\(node.stableKey)|\(node.shortRole)|\(node.label)"
                    commitAllocatedIdentity(baseKey: baseKey, idKey: cand.idKey, ref: cand.ref, isFresh: cand.isFresh)
                    let entry = RefEntry(
                        ref: cand.ref,
                        stableKey: node.stableKey,
                        shortRole: node.shortRole,
                        label: node.label,
                        renderedLine: rendered,
                        handle: node.platformHandle
                    )
                    newEntries[cand.ref] = entry
                    emittedOrder.append(cand.ref)
                    emittedRendered[cand.ref] = rendered
                    emittedCount += 1
                } else if node.isLiveStatus && !rendered.isEmpty {
                    let baseStatusKey = "\(node.stableKey)|\(node.shortRole)|\(node.label)"
                    let occ = seenStatusCounts[baseStatusKey, default: 0]
                    seenStatusCounts[baseStatusKey, default: 0] = occ + 1
                    let statusKey = (occ == 0) ? baseStatusKey : "\(baseStatusKey)#\(occ)"
                    emittedStatusOrder.append(statusKey)
                    emittedStatusByKey[statusKey] = rendered
                }
                lines.append(fullLine)
                charCount += fullLine.count + 1
            }

            for c in node.children {
                walk(c, indent: indent + 1)
                if emittedCount >= maxNodes || charCount >= contentBudget {
                    truncated = true
                    return
                }
            }
        }

        walk(capture.root, indent: 0)

        let axBlind = (capture.visitedNodes <= 7 && emittedCount <= 2)
        if axBlind {
            lines.insert("# warning: ax_blind_suspected (exposed_nodes=\(capture.visitedNodes); try 'vision ocr' if Screen Recording is enabled)", at: 1)
        }
        if truncated {
            lines.append(footer)
        }

        st.currentRev = nextRev
        st.entriesByRef = newEntries
        st.refByIdentityKey = newIdentityMap
        if !isPartialScope && !hasQuery {
            st.activeScope = scope
            st.lastFullOrder = emittedOrder
            st.lastRenderedByRef = emittedRendered
            st.lastStatusOrder = emittedStatusOrder
            st.lastStatusByKey = emittedStatusByKey
        } else {
            for (r, txt) in emittedRendered { st.lastRenderedByRef[r] = txt }
        }

        let effectiveBase = baseRev ?? (wantDiff && prevRev > 0 ? prevRev : nil)
        if wantDiff, let bRev = effectiveBase, bRev == prevRev, prevScope == scope, !prevOrder.isEmpty, !isPartialScope, !hasQuery {
            var diffLines: [String] = []
            let currSet = Set(emittedOrder)
            let prevSet = Set(prevOrder)

            for r in prevOrder where !currSet.contains(r) {
                if let oldLine = prevRendered[r] { diffLines.append("- \(oldLine)") }
            }
            for r in emittedOrder {
                guard let newLine = emittedRendered[r] else { continue }
                if !prevSet.contains(r) {
                    diffLines.append("+ \(newLine)")
                } else if prevRendered[r] != newLine {
                    diffLines.append("~ \(newLine)")
                }
            }

            let currStatusSet = Set(emittedStatusOrder)
            let prevStatusSet = Set(prevStatusOrder)
            for k in prevStatusOrder where !currStatusSet.contains(k) {
                if let oldLine = prevStatusByKey[k] { diffLines.append("- \(oldLine)") }
            }
            for k in emittedStatusOrder {
                guard let newLine = emittedStatusByKey[k] else { continue }
                if !prevStatusSet.contains(k) {
                    diffLines.append("+ \(newLine)")
                } else if prevStatusByKey[k] != newLine {
                    diffLines.append("~ \(newLine)")
                }
            }

            let fullLineCount = max(1, emittedOrder.count + emittedStatusOrder.count)
            if Double(diffLines.count) <= Double(fullLineCount) * 0.60 {
                let diffHeader = "# win:\(wid) rev:\(nextRev) base:\(bRev) changed:\(diffLines.count)"
                var outLines = [diffHeader]
                if axBlind {
                    outLines.append("# warning: ax_blind_suspected (exposed_nodes=\(capture.visitedNodes))")
                }
                outLines.append(contentsOf: diffLines)
                return SnapshotOutput(
                    rev: nextRev,
                    baseRev: bRev,
                    mode: "diff",
                    tree: outLines.joined(separator: "\n"),
                    visitedNodes: capture.visitedNodes,
                    emittedNodes: emittedCount,
                    truncated: truncated,
                    axBlindSuspected: axBlind,
                    changedCount: diffLines.count
                )
            }
        }

        return SnapshotOutput(
            rev: nextRev,
            baseRev: effectiveBase,
            mode: "full",
            tree: lines.joined(separator: "\n"),
            visitedNodes: capture.visitedNodes,
            emittedNodes: emittedCount,
            truncated: truncated,
            axBlindSuspected: axBlind,
            changedCount: nil
        )
    }

    public static func escapeQuoted(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        for ch in raw {
            switch ch {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default: out.append(ch)
            }
        }
        return out
    }

    public static func truncateText(_ raw: String, limit: Int) -> String {
        guard limit > 0, raw.count > limit else { return raw }
        let prefix = String(raw.prefix(limit))
        let extra = raw.count - limit
        return "\(prefix)…[+\(extra) chars]"
    }
}
