import AgentDriverCore
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Low-level macOS Accessibility (AXUIElement), multi-display geometry, occlusion, and Electron a11y helpers.
public final class DarwinAXHelpers {
    private let lock = NSLock()
    private var selfEnabledA11yPids: Set<Int32> = []

    public init() {}

    public func exportSelfEnabledPids() -> [Int32] {
        lock.lock()
        defer { lock.unlock() }
        return Array(selfEnabledA11yPids).sorted()
    }

    public func importSelfEnabledPids(_ pids: [Int32]) {
        lock.lock()
        defer { lock.unlock() }
        for p in pids { selfEnabledA11yPids.insert(p) }
    }

    /// Lazily enables `AXManualAccessibility` + `AXEnhancedUserInterface` on Chromium/Electron apps
    /// ONLY if not already true, recording ownership so shutdown restores only what we enabled.
    public func ensureEnhancedA11yIfNeeded(pid: Int32, appEl: AXUIElement, bundleId: String) {
        AXUIElementSetMessagingTimeout(appEl, 1.0)
        let lower = bundleId.lowercased()
        let likelyElectron = lower.contains("electron")
            || lower.contains("vscode")
            || lower.contains("cursor")
            || lower.contains("slack")
            || lower.contains("notion")
            || lower.contains("discord")
            || lower.contains("figma")
            || lower.contains("linear")
            || lower.contains("chrome")
            || lower.contains("brave")
            || lower.contains("arc")
            || lower.contains("edge")
            || lower.contains("teams")
        guard likelyElectron else { return }

        var enabledAny = false
        for attr in ["AXManualAccessibility", "AXEnhancedUserInterface"] {
            var curVal: CFTypeRef?
            let rc = AXUIElementCopyAttributeValue(appEl, attr as CFString, &curVal)
            if rc == .success, let n = curVal as? NSNumber, n.boolValue { continue }
            if AXUIElementSetAttributeValue(appEl, attr as CFString, kCFBooleanTrue) == .success {
                enabledAny = true
            }
        }
        if enabledAny {
            lock.lock()
            selfEnabledA11yPids.insert(pid)
            lock.unlock()
            Thread.sleep(forTimeInterval: 0.15)
        }
    }

    /// Temporarily pauses AXEnhancedUserInterface during Electron move/resize (v1.3 §4.6).
    public func withPausedA11yForGeometry(pid: Int32, appEl: AXUIElement, _ body: () throws -> Void) rethrows {
        var wasOn = false
        var curVal: CFTypeRef?
        if AXUIElementCopyAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, &curVal) == .success,
           let n = curVal as? NSNumber, n.boolValue {
            wasOn = true
            _ = AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
        }
        defer {
            if wasOn {
                _ = AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            }
        }
        try body()
    }

    public func restoreSelfEnabledA11y(reason: String) {
        if reason == "upgrade" { return }
        lock.lock()
        let pids = Array(selfEnabledA11yPids)
        selfEnabledA11yPids.removeAll()
        lock.unlock()
        for pid in pids {
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, 0.5)
            _ = AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanFalse)
            _ = AXUIElementSetAttributeValue(appEl, "AXEnhancedUserInterface" as CFString, kCFBooleanFalse)
        }
    }

    /// Live frontmost application PID via System-Wide AX (never stale in a headless daemon without a main RunLoop).
    public func frontmostPid() -> Int32? {
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, 0.5)
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(sys, kAXFocusedApplicationAttribute as CFString, &focusedRef) == .success,
           let ref = focusedRef {
            var pid: pid_t = 0
            if AXUIElementGetPid(ref as! AXUIElement, &pid) == .success, pid > 0 {
                return pid
            }
        }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier
    }

    /// Reliably brings `pid` to front from an `LSUIElement` background daemon via AX `kAXFrontmostAttribute`.
    public func activateApp(pid: Int32) -> Bool {
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 1.0)
        let axOk = (AXUIElementSetAttributeValue(appEl, kAXFrontmostAttribute as CFString, kCFBooleanTrue) == .success)
        if let running = NSRunningApplication(processIdentifier: pid) {
            _ = running.activate(options: [.activateAllWindows])
        }
        return axOk
    }

    // MARK: - AX Attribute Helpers

    public func copyAttr(_ el: AXUIElement, _ attr: String) -> CFTypeRef? {
        var val: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success ? val : nil
    }

    public func stringAttr(_ el: AXUIElement, _ attr: String) -> String? {
        guard let v = copyAttr(el, attr) else { return nil }
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    public func boolAttr(_ el: AXUIElement, _ attr: String) -> Bool? {
        guard let v = copyAttr(el, attr) else { return nil }
        if let b = v as? Bool { return b }
        if let n = v as? NSNumber { return n.boolValue }
        return nil
    }

    public func children(of el: AXUIElement) -> [AXUIElement] {
        (copyAttr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    }

    public func actionNames(of el: AXUIElement) -> [String] {
        var arr: CFArray?
        guard AXUIElementCopyActionNames(el, &arr) == .success, let names = arr as? [String] else { return [] }
        return names
    }

    public func liveShortRole(of el: AXUIElement) -> String? {
        guard let axRole = stringAttr(el, kAXRoleAttribute) else { return nil }
        let subrole = stringAttr(el, kAXSubroleAttribute) ?? ""
        return mapRole(axRole: axRole, subrole: subrole)
    }

    public func frame(of el: AXUIElement) -> RectDTO? {
        guard let posRef = copyAttr(el, kAXPositionAttribute),
              let szRef = copyAttr(el, kAXSizeAttribute),
              CFGetTypeID(posRef) == AXValueGetTypeID(),
              CFGetTypeID(szRef) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(posRef as! AXValue, .cgPoint, &pt),
              AXValueGetValue(szRef as! AXValue, .cgSize, &sz) else { return nil }
        return RectDTO(x: Int(pt.x.rounded()), y: Int(pt.y.rounded()), w: Int(sz.width.rounded()), h: Int(sz.height.rounded()))
    }

    public func axWindowId(of el: AXUIElement) -> Int? {
        typealias GetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") else { return nil }
        let fn = unsafeBitCast(sym, to: GetWindowFn.self)
        var wid: CGWindowID = 0
        return (fn(el, &wid) == .success && wid != 0) ? Int(wid) : nil
    }

    // MARK: - Window Inventory & 20x20 Occlusion Grid

    public func cgWindowList() -> [[String: Any]] {
        let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        return (CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]]) ?? []
    }

    public func rectFromCgBounds(_ dict: [String: Any]?) -> RectDTO {
        guard let d = dict else { return RectDTO(x: 0, y: 0, w: 0, h: 0) }
        let x = (d["X"] as? NSNumber)?.doubleValue ?? 0
        let y = (d["Y"] as? NSNumber)?.doubleValue ?? 0
        let w = (d["Width"] as? NSNumber)?.doubleValue ?? 0
        let h = (d["Height"] as? NSNumber)?.doubleValue ?? 0
        return RectDTO(x: Int(x.rounded()), y: Int(y.rounded()), w: Int(w.rounded()), h: Int(h.rounded()))
    }

    public func computeOcclusion(windowId: Int, targetRect: RectDTO, cgList: [[String: Any]]) -> (ratio: Double, occludedBy: [String]) {
        guard targetRect.w > 0, targetRect.h > 0 else { return (0.0, []) }
        var aboveRects: [(CGRect, String)] = []
        for w in cgList {
            let wid = (w[kCGWindowNumber as String] as? NSNumber)?.intValue ?? 0
            if wid == windowId { break }
            let layer = (w[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            let alpha = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            if layer < 0 || alpha <= 0.01 { continue }
            let r = rectFromCgBounds(w[kCGWindowBounds as String] as? [String: Any])
            if r.w <= 1 || r.h <= 1 { continue }
            let owner = (w[kCGWindowOwnerName as String] as? String) ?? "unknown"
            aboveRects.append((CGRect(x: r.x, y: r.y, width: r.w, height: r.h), owner))
        }
        if aboveRects.isEmpty { return (0.0, []) }

        let grid = 20
        var covered = 0
        var occluders = Set<String>()
        for gx in 0..<grid {
            let px = Double(targetRect.x) + (Double(gx) + 0.5) * Double(targetRect.w) / Double(grid)
            for gy in 0..<grid {
                let py = Double(targetRect.y) + (Double(gy) + 0.5) * Double(targetRect.h) / Double(grid)
                let pt = CGPoint(x: px, y: py)
                if let hit = aboveRects.first(where: { $0.0.contains(pt) }) {
                    covered += 1
                    occluders.insert(hit.1)
                }
            }
        }
        let ratio = (Double(covered) / Double(grid * grid) * 1000.0).rounded() / 1000.0
        return (ratio, Array(occluders).sorted())
    }

    public func displayId(for rect: RectDTO) -> Int {
        let cx = Double(rect.x) + Double(rect.w) / 2.0
        let cy = Double(rect.y) + Double(rect.h) / 2.0
        var display: CGDirectDisplayID = 0
        var count: UInt32 = 0
        let rc = CGGetDisplaysWithPoint(CGPoint(x: cx, y: cy), 1, &display, &count)
        return (rc == .success && count > 0) ? Int(display) : Int(CGMainDisplayID())
    }

    // MARK: - Semantic Tree Capture

    public func captureSemanticTree(
        rootEl: AXUIElement,
        target: CanonicalTarget,
        windowState: String,
        offset: Int,
        visitBudget: Int,
        maxDepth: Int,
        includeBounds: Bool
    ) -> RawTreeCapture {
        var visited = 0
        var truncatedByBudget = false

        func build(_ el: AXUIElement, depth: Int, pathKey: String, isTopRoot: Bool) -> SemanticNode? {
            if visited >= visitBudget || depth > maxDepth {
                truncatedByBudget = true
                return nil
            }
            visited += 1

            let axRole = stringAttr(el, kAXRoleAttribute) ?? "AXUnknown"
            let subrole = stringAttr(el, kAXSubroleAttribute) ?? ""
            let shortRole = mapRole(axRole: axRole, subrole: subrole)

            let title = stringAttr(el, kAXTitleAttribute) ?? ""
            let desc = stringAttr(el, kAXDescriptionAttribute) ?? ""
            let placeholder = stringAttr(el, kAXPlaceholderValueAttribute) ?? ""
            let identifier = stringAttr(el, kAXIdentifierAttribute) ?? ""
            let label = !title.isEmpty ? title : (!desc.isEmpty ? desc : placeholder)

            let isSecure = (subrole == "AXSecureTextField" || axRole == "AXSecureTextField")
            var value: String? = nil
            if !isSecure, let rawVal = stringAttr(el, kAXValueAttribute), !rawVal.isEmpty {
                if shortRole != "txt" || rawVal != label { value = rawVal }
            }

            var states: [String] = []
            if boolAttr(el, kAXFocusedAttribute) == true { states.append("focused") }
            if boolAttr(el, kAXSelectedAttribute) == true { states.append("selected") }
            if boolAttr(el, kAXEnabledAttribute) == false { states.append("disabled") }
            if boolAttr(el, kAXExpandedAttribute) == true { states.append("expanded") }
            if let vNum = copyAttr(el, kAXValueAttribute) as? NSNumber,
               (shortRole == "chk" || shortRole == "radio" || shortRole == "switch") {
                states.append(vNum.intValue == 1 ? "checked" : "unchecked")
            }

            let actions = actionNames(of: el)
            let isContainerNoise = (shortRole == "grp" || shortRole == "web" || shortRole == "scroll" || shortRole == "list")
            let hasPressAction = actions.contains(kAXPressAction) || actions.contains(kAXConfirmAction)
            let isActionable = Self.actionableRoles.contains(shortRole) || (hasPressAction && (!isContainerNoise || !label.isEmpty))

            let bounds = includeBounds ? frame(of: el) : nil
            let rawChildren = children(of: el)
            let totalChildCount = rawChildren.count
            var shownRange: (Int, Int)? = nil
            var childSlice = rawChildren

            let isPaginatedContainer = ["outline", "tbl", "list", "scroll"].contains(shortRole)
            let pageLimit = 12
            if isPaginatedContainer && totalChildCount > pageLimit {
                let startIdx = isTopRoot ? max(0, min(offset, totalChildCount)) : 0
                let endIdx = min(totalChildCount, startIdx + pageLimit)
                childSlice = Array(rawChildren[startIdx..<endIdx])
                shownRange = (startIdx + 1, endIdx)
            }

            let stableSegment = !identifier.isEmpty ? "id:\(identifier)" : "\(shortRole):\(pathKey)"
            var builtChildren: [SemanticNode] = []
            for (idx, childEl) in childSlice.enumerated() {
                if visited >= visitBudget {
                    truncatedByBudget = true
                    break
                }
                if let cn = build(childEl, depth: depth + 1, pathKey: "\(stableSegment)/\(idx)", isTopRoot: false) {
                    builtChildren.append(cn)
                }
            }

            return SemanticNode(
                stableKey: stableSegment,
                rawRole: axRole,
                shortRole: shortRole,
                label: label,
                value: value,
                isSecure: isSecure,
                states: states,
                bounds: bounds,
                isActionable: isActionable,
                isContainer: isPaginatedContainer,
                totalChildCount: totalChildCount,
                shownRange: shownRange,
                platformHandle: el,
                children: builtChildren
            )
        }

        let root = build(rootEl, depth: 0, pathKey: "root", isTopRoot: true) ?? SemanticNode(
            stableKey: "root", rawRole: "AXWindow", shortRole: "win", label: target.windowTitle ?? "", isContainer: true, platformHandle: rootEl
        )

        return RawTreeCapture(target: target, windowState: windowState, root: root, visitedNodes: visited, truncatedByBudget: truncatedByBudget)
    }

    private static let actionableRoles: Set<String> = [
        "btn", "tf", "ta", "lnk", "chk", "radio", "switch", "tab", "pop", "combo", "mi", "slider", "row", "cell"
    ]

    public func mapRole(axRole: String, subrole: String) -> String {
        if subrole == "AXSearchField" || subrole == "AXSecureTextField" { return "tf" }
        if subrole == "AXSwitch" || subrole == "AXToggle" { return "switch" }
        switch axRole {
        case "AXWindow": return "win"
        case "AXSheet": return "sheet"
        case "AXDialog": return "dialog"
        case "AXButton": return "btn"
        case "AXTextField": return "tf"
        case "AXTextArea": return "ta"
        case "AXStaticText": return "txt"
        case "AXLink": return "lnk"
        case "AXCheckBox": return "chk"
        case "AXRadioButton": return "radio"
        case "AXTab": return "tab"
        case "AXTabGroup": return "tabs"
        case "AXPopUpButton", "AXMenuButton": return "pop"
        case "AXComboBox": return "combo"
        case "AXMenuBar": return "menubar"
        case "AXMenu": return "menu"
        case "AXMenuItem", "AXMenuBarItem": return "mi"
        case "AXRow": return "row"
        case "AXCell": return "cell"
        case "AXOutline": return "outline"
        case "AXTable": return "tbl"
        case "AXList": return "list"
        case "AXScrollArea": return "scroll"
        case "AXToolbar": return "toolbar"
        case "AXSlider": return "slider"
        case "AXImage": return "img"
        case "AXWebArea": return "web"
        case "AXGroup", "AXSplitGroup", "AXLayoutArea": return "grp"
        default: return axRole.replacingOccurrences(of: "AX", with: "").lowercased()
        }
    }
}
