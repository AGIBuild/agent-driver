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

struct RevisionRecord {
    let scope: String
    let order: [String]
    let rendered: [String: String]
    let compare: [String: String]
    let textOrder: [String]
    let textRendered: [String: String]
    let textCompare: [String: String]
    /// Every printed line key (refs and text) in display order, for reorder detection.
    let lineOrder: [String]
}

/// Hashable wrapper over a platform element so equal `AXUIElement`s compare equal across captures.
struct ElementIdentity: Hashable {
    let element: AnyObject

    static func == (lhs: ElementIdentity, rhs: ElementIdentity) -> Bool {
        CFEqual(lhs.element as CFTypeRef, rhs.element as CFTypeRef)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(CFHash(element as CFTypeRef))
    }
}

final class WindowRevisionState {
    static let maxHistory = 4
    var currentRev: Int = 0
    var activeScope: String = "window"
    var nextId: Int = 1
    var entriesByRef: [String: RefEntry] = [:]
    var refByIdentityKey: [String: String] = [:]
    var nextTextId: Int = 1
    var textIdByElement: [ElementIdentity: Int] = [:]
    var lastFullOrder: [String] = []
    var lastRenderedByRef: [String: String] = [:]
    var lastCompareByRef: [String: String] = [:]
    var lastTextOrder: [String] = []
    var lastTextByKey: [String: String] = [:]
    var lastTextCompareByKey: [String: String] = [:]
    var lastLineOrder: [String] = []
    var history: [Int: RevisionRecord] = [:]

    func recordHistory(rev: Int, record: RevisionRecord) {
        history[rev] = record
        if history.count > Self.maxHistory {
            let sortedRevs = history.keys.sorted()
            for oldRev in sortedRevs.prefix(history.count - Self.maxHistory) {
                history.removeValue(forKey: oldRev)
            }
        }
    }
}

public final class SnapshotEngine {
    private let lock = NSLock()
    private var windows: [String: WindowRevisionState] = [:]
    /// Revision numbers are engine-global so a `(rev, ref)` pair is never issued twice.
    private var lastRevision: Int
    private var reservedCeiling: Int
    private let reserveBlock: Int
    private let persistCeiling: ((Int) -> Void)?

    public init(revisionFloor: Int = 0, reserveBlock: Int = 100, persistCeiling: ((Int) -> Void)? = nil) {
        self.lastRevision = revisionFloor
        self.reservedCeiling = revisionFloor
        self.reserveBlock = max(1, reserveBlock)
        self.persistCeiling = persistCeiling
    }

    /// Caller must hold `lock`. The new ceiling is persisted before the revision is handed out.
    private func issueRevisionLocked() -> Int {
        lastRevision += 1
        if lastRevision > reservedCeiling {
            reservedCeiling = lastRevision + reserveBlock - 1
            persistCeiling?(reservedCeiling)
        }
        return lastRevision
    }

    private func windowKey(pid: Int32, windowId: Int) -> String {
        "\(pid):\(windowId)"
    }

    public func invalidateWindow(pid: Int32, windowId: Int) {
        lock.lock()
        defer { lock.unlock() }
        if let st = windows[windowKey(pid: pid, windowId: windowId)] {
            st.currentRev = issueRevisionLocked()
            st.activeScope = "window"
            st.entriesByRef.removeAll()
            st.refByIdentityKey.removeAll()
            st.textIdByElement.removeAll()
            st.lastFullOrder.removeAll()
            st.lastRenderedByRef.removeAll()
            st.lastCompareByRef.removeAll()
            st.lastTextOrder.removeAll()
            st.lastTextByKey.removeAll()
            st.lastTextCompareByKey.removeAll()
            st.lastLineOrder.removeAll()
            st.history.removeAll()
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
        roles: Set<String>? = nil,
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
        let prevHistory = st.history
        let fallbackPrevRecord = RevisionRecord(
            scope: st.activeScope,
            order: st.lastFullOrder,
            rendered: st.lastRenderedByRef,
            compare: st.lastCompareByRef,
            textOrder: st.lastTextOrder,
            textRendered: st.lastTextByKey,
            textCompare: st.lastTextCompareByKey,
            lineOrder: st.lastLineOrder
        )

        let qLower = query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hasQuery = !(qLower ?? "").isEmpty
        let normRoles: Set<String> = Set((roles ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
        let hasRoles = !normRoles.isEmpty
        let hasFilter = hasQuery || hasRoles
        let isPartialScope = scoped && scope != "web"
        let preserveExistingRefs = isPartialScope || (scope != "window") || hasFilter

        var presentElements = Set<ElementIdentity>()
        func collectElements(_ node: SemanticNode) {
            if let h = node.platformHandle { presentElements.insert(ElementIdentity(element: h)) }
            node.children.forEach(collectElements)
        }
        collectElements(capture.root)
        var refByElement: [ElementIdentity: String] = [:]
        for (ref, entry) in st.entriesByRef {
            if let h = entry.handle { refByElement[ElementIdentity(element: h)] = ref }
        }

        let nextRev = issueRevisionLocked()
        var newEntries: [String: RefEntry] = preserveExistingRefs ? st.entriesByRef : [:]
        var newIdentityMap: [String: String] = preserveExistingRefs ? st.refByIdentityKey : [:]
        var newTextIds: [ElementIdentity: Int] = preserveExistingRefs ? st.textIdByElement : [:]
        var seenIdentityCounts: [String: Int] = [:]
        var usedRefsThisPass: Set<String> = []
        var emittedOrder: [String] = []
        var emittedRendered: [String: String] = [:]
        var emittedCompare: [String: String] = [:]
        var emittedTextOrder: [String] = []
        var emittedTextByKey: [String: String] = [:]
        var emittedTextCompare: [String: String] = [:]
        var emittedLineOrder: [String] = []
        var seenTextCounts: [String: Int] = [:]
        var lines: [String] = []
        var emittedCount = 0
        var charCount = 0
        var truncated = capture.truncatedByBudget

        let footer = "# truncated: true (use --scope @eN or --query <text>)"
        let headerTitle = Self.escapeQuoted(Self.truncateText(capture.target.windowTitle ?? "", limit: 120))
        let header = "# win:\(wid) app:\(capture.target.bundleId) title:\"\(headerTitle)\" rev:\(nextRev) state:\(capture.windowState)"
        lines.append(header)
        charCount += Self.encodedCost(header) + 2
        let contentBudget = max(charCount, maxChars - Self.encodedCost(footer) - 2)

        /// A ref follows its element first; the structural key is only a fallback, and never takes
        /// over a ref whose previous element is still on screen.
        func reusableRef(for node: SemanticNode, idKey: String) -> String? {
            if let h = node.platformHandle, let ref = refByElement[ElementIdentity(element: h)],
               !usedRefsThisPass.contains(ref), st.entriesByRef[ref]?.shortRole == node.shortRole {
                return ref
            }
            guard let ref = st.refByIdentityKey[idKey], !usedRefsThisPass.contains(ref) else { return nil }
            if node.platformHandle != nil, let old = st.entriesByRef[ref]?.handle,
               presentElements.contains(ElementIdentity(element: old)) {
                return nil
            }
            return ref
        }

        func previewOrAllocateIdentity(for node: SemanticNode) -> (idKey: String, ref: String, isFresh: Bool) {
            let baseKey = "\(node.stableKey)|\(node.shortRole)|\(node.label)"
            let occ = seenIdentityCounts[baseKey, default: 0]
            let idKey = (occ == 0) ? baseKey : "\(baseKey)#\(occ)"
            if let existing = reusableRef(for: node, idKey: idKey) {
                return (idKey, existing, false)
            }
            return (idKey, "@e\(st.nextId)", true)
        }

        func textLineKey(for node: SemanticNode) -> String {
            if let h = node.platformHandle {
                let identity = ElementIdentity(element: h)
                let id = newTextIds[identity] ?? st.textIdByElement[identity] ?? {
                    defer { st.nextTextId += 1 }
                    return st.nextTextId
                }()
                newTextIds[identity] = id
                let key = "t\(id)"
                if emittedTextByKey[key] == nil { return key }
            }
            let baseKey = "\(node.stableKey)|\(node.shortRole)"
            let occ = seenTextCounts[baseKey, default: 0]
            seenTextCounts[baseKey, default: 0] = occ + 1
            return "\(baseKey)#\(occ)"
        }

        func commitAllocatedIdentity(baseKey: String, idKey: String, ref: String, isFresh: Bool) {
            seenIdentityCounts[baseKey, default: 0] += 1
            usedRefsThisPass.insert(ref)
            if isFresh { st.nextId += 1 }
            newIdentityMap[idKey] = ref
        }

        func formatNodeLine(_ node: SemanticNode, ref: String?, withBounds: Bool) -> String {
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
            if withBounds, let b = node.bounds {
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

        func walk(_ node: SemanticNode, indent: Int, parentRole: String = "", parentLabel: String = "") {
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
                    walk(c, indent: indent, parentRole: parentRole, parentLabel: parentLabel)
                    if emittedCount >= maxNodes || charCount >= contentBudget {
                        truncated = true
                        return
                    }
                }
                return
            }

            // Prune redundant child AXStaticText nodes that merely repeat their parent control/heading's label
            // (ubiquitous in Chromium/Electron/WebKit AX trees; saves 20-40% context chars losslessly).
            let nodeText = node.value ?? node.label
            let isRedundantParentLabelText = (node.shortRole == "txt")
                && !node.isActionable
                && !node.isLiveStatus
                && node.children.isEmpty
                && node.states.isEmpty
                && parentRole != "win"
                && parentRole != "web"
                && !parentLabel.isEmpty
                && !nodeText.isEmpty
                && nodeText == parentLabel
            if isRedundantParentLabelText {
                return
            }

            let needsContainerRef = node.shownRange != nil && node.totalChildCount > (node.shownRange?.1 ?? 0)
            let assignRef = node.isActionable || needsContainerRef

            var matchesFilter = true
            if hasQuery, let ql = qLower {
                matchesFilter = node.label.lowercased().contains(ql)
                    || (node.value?.lowercased().contains(ql) ?? false)
                    || node.shortRole.contains(ql)
            }
            if matchesFilter && hasRoles {
                matchesFilter = normRoles.contains(node.shortRole.lowercased())
            }

            let shouldPrint = !hasFilter || matchesFilter || (indent == 0 && (node.shortRole == "win" || node.shortRole == "web"))
            let willAssignRef = assignRef && (!hasFilter || matchesFilter)

            if shouldPrint {
                let candidate = willAssignRef ? previewOrAllocateIdentity(for: node) : nil
                let rendered = formatNodeLine(node, ref: candidate?.ref, withBounds: includeBounds)
                let compareLine = includeBounds ? formatNodeLine(node, ref: candidate?.ref, withBounds: false) : rendered
                let pad = String(repeating: "  ", count: min(indent, 16))
                let fullLine = pad + rendered
                if charCount + Self.encodedCost(fullLine) + 2 > contentBudget {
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
                    emittedCompare[cand.ref] = compareLine
                    emittedLineOrder.append(cand.ref)
                    emittedCount += 1
                } else if !rendered.isEmpty {
                    let textKey = textLineKey(for: node)
                    emittedTextOrder.append(textKey)
                    emittedTextByKey[textKey] = rendered
                    emittedTextCompare[textKey] = compareLine
                    emittedLineOrder.append(textKey)
                }
                lines.append(fullLine)
                charCount += Self.encodedCost(fullLine) + 2
            }

            let nextParentRole = shouldPrint ? node.shortRole : parentRole
            let nextParentLabel = shouldPrint ? node.label : parentLabel
            for c in node.children {
                walk(c, indent: indent + 1, parentRole: nextParentRole, parentLabel: nextParentLabel)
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
        st.textIdByElement = newTextIds
        if !isPartialScope && !hasFilter {
            st.activeScope = scope
            st.lastFullOrder = emittedOrder
            st.lastRenderedByRef = emittedRendered
            st.lastCompareByRef = emittedCompare
            st.lastTextOrder = emittedTextOrder
            st.lastTextByKey = emittedTextByKey
            st.lastTextCompareByKey = emittedTextCompare
            st.lastLineOrder = emittedLineOrder
            st.recordHistory(
                rev: nextRev,
                record: RevisionRecord(
                    scope: scope,
                    order: emittedOrder,
                    rendered: emittedRendered,
                    compare: emittedCompare,
                    textOrder: emittedTextOrder,
                    textRendered: emittedTextByKey,
                    textCompare: emittedTextCompare,
                    lineOrder: emittedLineOrder
                )
            )
        } else {
            for (r, txt) in emittedRendered { st.lastRenderedByRef[r] = txt }
            for (r, cmp) in emittedCompare { st.lastCompareByRef[r] = cmp }
        }

        let effectiveBase = baseRev ?? (wantDiff && prevRev > 0 ? prevRev : nil)
        let baseRecord: RevisionRecord? = {
            guard let bRev = effectiveBase else { return nil }
            if let hit = prevHistory[bRev] { return hit }
            return (bRev == prevRev) ? fallbackPrevRecord : nil
        }()
        if wantDiff, let bRev = effectiveBase, let rec = baseRecord, rec.scope == scope, !rec.lineOrder.isEmpty, !isPartialScope, !hasFilter {
            var diffLines: [String] = []
            func appendChanges(
                old: (order: [String], rendered: [String: String], compare: [String: String]),
                new: (order: [String], rendered: [String: String], compare: [String: String])
            ) {
                let currSet = Set(new.order)
                let prevSet = Set(old.order)
                for key in old.order where !currSet.contains(key) {
                    if let oldLine = old.rendered[key] { diffLines.append("- \(oldLine)") }
                }
                for key in new.order {
                    guard let newLine = new.rendered[key] else { continue }
                    if !prevSet.contains(key) {
                        diffLines.append("+ \(newLine)")
                    } else if (old.compare[key] ?? old.rendered[key]) != (new.compare[key] ?? newLine) {
                        diffLines.append("~ \(newLine)")
                    }
                }
            }
            appendChanges(
                old: (rec.order, rec.rendered, rec.compare),
                new: (emittedOrder, emittedRendered, emittedCompare)
            )
            appendChanges(
                old: (rec.textOrder, rec.textRendered, rec.textCompare),
                new: (emittedTextOrder, emittedTextByKey, emittedTextCompare)
            )

            // A diff cannot express moves, so any reordering of surviving lines falls back to full.
            let currentKeys = Set(emittedLineOrder)
            let baseKeys = Set(rec.lineOrder)
            let reordered = rec.lineOrder.filter(currentKeys.contains) != emittedLineOrder.filter(baseKeys.contains)

            let fullLineCount = max(1, emittedLineOrder.count)
            var outLines = ["# win:\(wid) rev:\(nextRev) base:\(bRev) changed:\(diffLines.count)"]
            if axBlind {
                outLines.append("# warning: ax_blind_suspected (exposed_nodes=\(capture.visitedNodes))")
            }
            outLines.append(contentsOf: diffLines)
            if truncated {
                outLines.append(footer)
            }
            let diffTree = outLines.joined(separator: "\n")
            if !reordered, Double(diffLines.count) <= Double(fullLineCount) * 0.60, Self.encodedCost(diffTree) <= maxChars {
                return SnapshotOutput(
                    rev: nextRev,
                    baseRev: bRev,
                    mode: "diff",
                    tree: diffTree,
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

    /// Length of `raw` once JSON-encoded (in Unicode scalars), which is what the caller's context pays for.
    public static func encodedCost(_ raw: String) -> Int {
        var cost = 0
        for scalar in raw.unicodeScalars {
            switch scalar {
            case "\"", "\\", "\n", "\r", "\t": cost += 2
            default: cost += scalar.value < 0x20 ? 6 : 1
            }
        }
        return cost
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
