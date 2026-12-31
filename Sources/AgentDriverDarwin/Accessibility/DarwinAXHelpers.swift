import AgentDriverCore
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Result of validating a screen coordinate against a specific target window in `CGWindowList`.
public enum PointTargetCheck: Equatable {
    case clear
    case occluded(by: String)
    case outOfBounds(windowBounds: RectDTO)
    case offScreen
}

/// Low-level macOS Accessibility (AXUIElement), multi-display geometry, occlusion, and Electron a11y helpers.
public final class DarwinAXHelpers {
    private let lock = NSLock()
    /// Tracks exact `(pid -> attributes)` that *we* flipped from false to true, so teardown never
    /// disables pre-existing accessibility attributes enabled by VoiceOver or window managers.
    private var selfEnabledA11yAttrs: [Int32: Set<String>] = [:]

    public init() {}

    public func exportSelfEnabledPids() -> [Int32] {
        lock.lock()
        defer { lock.unlock() }
        return Array(selfEnabledA11yAttrs.keys).sorted()
    }

    public func importSelfEnabledPids(_ pids: [Int32]) {
        lock.lock()
        defer { lock.unlock() }
        for p in pids {
            selfEnabledA11yAttrs[p, default: []].formUnion(["AXManualAccessibility", "AXEnhancedUserInterface"])
        }
    }

    /// Detects Electron/Chromium apps generically via bundled frameworks, plus known Chromium browsers.
    public static func isLikelyChromiumOrElectron(appPath: String, bundleId: String) -> Bool {
        if !appPath.isEmpty {
            let fm = FileManager.default
            let frameworksDir = (appPath as NSString).appendingPathComponent("Contents/Frameworks")
            if fm.fileExists(atPath: (frameworksDir as NSString).appendingPathComponent("Electron Framework.framework"))
                || fm.fileExists(atPath: (frameworksDir as NSString).appendingPathComponent("Chromium Embedded Framework.framework")) {
                return true
            }
        }
        let lower = bundleId.lowercased()
        return lower.contains("electron")
            || lower.contains("todesktop")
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
            || lower.contains("codex")
    }

    /// Lazily enables `AXManualAccessibility` + `AXEnhancedUserInterface` on Chromium/Electron apps
    /// ONLY if not already true, recording per-attribute ownership unless `keepA11y` is requested.
    @discardableResult
    public func ensureEnhancedA11yIfNeeded(
        pid: Int32,
        appEl: AXUIElement,
        bundleId: String,
        appPath: String = "",
        keepA11y: Bool = false
    ) -> Bool {
        AXUIElementSetMessagingTimeout(appEl, 1.0)
        guard Self.isLikelyChromiumOrElectron(appPath: appPath, bundleId: bundleId) else { return false }
        return enableEnhancedA11y(pid: pid, appEl: appEl, keepA11y: keepA11y)
    }

    /// Attempts to enable `AXManualAccessibility` + `AXEnhancedUserInterface` on any app (used for both Electron and `ax_blind_suspected` fallback).
    @discardableResult
    public func enableEnhancedA11y(pid: Int32, appEl: AXUIElement, keepA11y: Bool = false) -> Bool {
        AXUIElementSetMessagingTimeout(appEl, 1.0)
        var newlyEnabled: [String] = []
        for attr in ["AXManualAccessibility", "AXEnhancedUserInterface"] {
            var curVal: CFTypeRef?
            let rc = AXUIElementCopyAttributeValue(appEl, attr as CFString, &curVal)
            if rc == .success, let n = curVal as? NSNumber, n.boolValue { continue }
            if AXUIElementSetAttributeValue(appEl, attr as CFString, kCFBooleanTrue) == .success {
                newlyEnabled.append(attr)
            }
        }
        lock.lock()
        if keepA11y {
            selfEnabledA11yAttrs.removeValue(forKey: pid)
        } else if !newlyEnabled.isEmpty {
            selfEnabledA11yAttrs[pid, default: []].formUnion(newlyEnabled)
        }
        lock.unlock()
        if !newlyEnabled.isEmpty {
            Thread.sleep(forTimeInterval: 0.15)
        }
        return !newlyEnabled.isEmpty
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
        let snapshot = selfEnabledA11yAttrs
        selfEnabledA11yAttrs.removeAll()
        lock.unlock()
        for (pid, attrs) in snapshot {
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, 0.5)
            for attr in attrs {
                _ = AXUIElementSetAttributeValue(appEl, attr as CFString, kCFBooleanFalse)
            }
        }
    }

    /// Live frontmost application PID that never goes stale in a headless daemon without an AppKit RunLoop:
    /// 1) System-Wide AX `kAXFocusedApplicationAttribute` (fast path ~0.5ms),
    /// 2) Live `CGWindowList` normal-layer owner check via per-app `kAXFrontmostAttribute` (handles multi-instance
    ///    `open -na` apps where system-wide `AXFocusedApplication` returns `-25204` while `NSWorkspace` is stale),
    /// 3) Direct `NSRunningApplication(processIdentifier:).isActive` probe as final live fallback.
    public func frontmostPid() -> Int32? {
        let sys = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(sys, 0.25)
        if let focusedEl = elementAttr(sys, kAXFocusedApplicationAttribute) {
            var pid: pid_t = 0
            if AXUIElementGetPid(focusedEl, &pid) == .success, pid > 0 {
                return pid
            }
        }
        var checkedPids = Set<Int32>()
        for w in cgWindowList() {
            let layer = (w[kCGWindowLayer as String] as? NSNumber)?.intValue ?? -1
            if layer != 0 { continue }
            let alpha = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            if alpha <= 0.01 { continue }
            let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
            guard pid > 0, checkedPids.insert(pid).inserted else { continue }
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, 0.15)
            if boolAttr(appEl, kAXFrontmostAttribute) == true {
                return pid
            }
            if NSRunningApplication(processIdentifier: pid)?.isActive == true {
                return pid
            }
            if checkedPids.count >= 12 { break }
        }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier
    }

    /// Reliably brings `pid` to front from a background GCD thread in an `LSUIElement` daemon.
    /// Uses thread-safe AX `kAXFrontmostAttribute` first (~10ms); avoids calling `NSRunningApplication.activate`
    /// unconditionally from a background thread (which stalls ~1000ms waiting on AppKit main-RunLoop negotiation).
    public func activateApp(pid: Int32) -> Bool {
        let running = NSRunningApplication(processIdentifier: pid)
        if running?.isHidden == true {
            _ = running?.unhide()
        }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.5)
        if AXUIElementSetAttributeValue(appEl, kAXFrontmostAttribute as CFString, kCFBooleanTrue) == .success {
            return true
        }
        if let running = running {
            return running.activate(options: [.activateAllWindows])
        }
        return false
    }

    // MARK: - AX Attribute Helpers

    public func copyAttr(_ el: AXUIElement, _ attr: String) -> CFTypeRef? {
        var val: CFTypeRef?
        return AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success ? val : nil
    }

    /// Type-checked AXUIElement attribute accessor verifying `CFGetTypeID` (never force-casting `kCFNull`).
    public func elementAttr(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
        guard let val = copyAttr(el, attr), CFGetTypeID(val) == AXUIElementGetTypeID() else {
            return nil
        }
        return (val as! AXUIElement)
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

    public func hasAttachedSheetOrDialog(_ axWin: AXUIElement) -> Bool {
        !attachedSheetElements(of: axWin).isEmpty
    }

    public func attachedSheetElements(of axWin: AXUIElement) -> [AXUIElement] {
        var found: [AXUIElement] = []
        if let sheets = copyAttr(axWin, "AXSheets") as? [AXUIElement] {
            found.append(contentsOf: sheets)
        }
        for child in children(of: axWin) {
            let role = stringAttr(child, kAXRoleAttribute) ?? ""
            if role == "AXSheet" || role == "AXDialog" {
                found.append(child)
            }
        }
        return found
    }

    public func attachedSheetWindowIds(for axWin: AXUIElement) -> Set<Int> {
        var ids = Set<Int>()
        for el in attachedSheetElements(of: axWin) {
            if let wid = axWindowId(of: el), wid > 0 {
                ids.insert(wid)
            }
        }
        return ids
    }

    public func urlString(of el: AXUIElement) -> String? {
        guard let v = copyAttr(el, "AXURL") else { return nil }
        if let url = v as? URL { return url.absoluteString }
        if let nsurl = v as? NSURL { return nsurl.absoluteString }
        if let s = v as? String, !s.isEmpty { return s }
        return nil
    }

    /// Locates the primary visible top-level `AXWebArea` inside a browser/Electron window,
    /// avoiding hidden background New Tab ghost web areas by scoring frame area, title match, and URL.
    public func findActiveWebArea(in rootEl: AXUIElement, maxVisit: Int = 300) -> AXUIElement? {
        let winTitle = Self.cleanLabel(stringAttr(rootEl, kAXTitleAttribute)).lowercased()
        var candidates: [(el: AXUIElement, score: Double)] = []
        var visited = 0
        var queue: [AXUIElement] = [rootEl]
        var head = 0

        while head < queue.count && visited < maxVisit {
            let el = queue[head]
            head += 1
            visited += 1

            let role = stringAttr(el, kAXRoleAttribute) ?? ""
            if role == "AXWebArea" {
                var score = 0.0
                if let rect = frame(of: el), rect.w > 20, rect.h > 20 {
                    score += Double(rect.w * rect.h) / 10_000.0
                }
                let title = Self.cleanLabel(stringAttr(el, kAXTitleAttribute))
                if !title.isEmpty {
                    score += 50.0
                    if !winTitle.isEmpty && winTitle.contains(title.lowercased()) {
                        score += 200.0
                    }
                }
                if let url = urlString(of: el), !url.isEmpty {
                    score += 30.0
                    let lowerUrl = url.lowercased()
                    if lowerUrl.hasPrefix("chrome://newtab") || lowerUrl.hasPrefix("chrome-untrusted://") || lowerUrl == "about:blank" {
                        score -= 80.0
                    }
                }
                if boolAttr(el, kAXFocusedAttribute) == true {
                    score += 10.0
                }
                candidates.append((el, score))
                // Do not descend into top-level AXWebArea (avoid picking nested iframe AXWebAreas).
                continue
            }
            for child in children(of: el) {
                if queue.count < maxVisit {
                    queue.append(child)
                }
            }
        }
        return candidates.max(by: { $0.score < $1.score })?.el
    }

    /// Collects top-level browser tab titles/selected states from `AXTabGroup` containers outside `AXWebArea`.
    public func collectBrowserTabs(in rootEl: AXUIElement, maxVisit: Int = 180) -> [[String: Any]] {
        var tabs: [[String: Any]] = []
        var visited = 0
        var queue: [AXUIElement] = [rootEl]
        var head = 0

        while head < queue.count && visited < maxVisit && tabs.count < 32 {
            let el = queue[head]
            head += 1
            visited += 1

            let role = stringAttr(el, kAXRoleAttribute) ?? ""
            if role == "AXWebArea" { continue }
            if role == "AXTabGroup" {
                for child in children(of: el) {
                    let cr = stringAttr(child, kAXRoleAttribute) ?? ""
                    guard cr == "AXRadioButton" || cr == "AXTab" else { continue }
                    let title = Self.cleanLabel(stringAttr(child, kAXTitleAttribute) ?? stringAttr(child, kAXDescriptionAttribute))
                    if title.isEmpty { continue }
                    let sel = (boolAttr(child, kAXSelectedAttribute) == true)
                        || ((copyAttr(child, kAXValueAttribute) as? NSNumber)?.intValue == 1)
                    tabs.append(["title": title, "selected": sel])
                    if tabs.count >= 32 { break }
                }
                continue
            }
            for child in children(of: el) {
                if queue.count < maxVisit { queue.append(child) }
            }
        }
        return tabs
    }

    /// Lightweight, pagination-free, early-exit Accessibility text search used by `wait --until text`.
    /// Deliberately skips `AXSecureTextField` values so wait queries can never oracle password fields,
    /// and never truncates list/scroll/table containers at snapshot page limits.
    public func containsText(
        in rootEl: AXUIElement,
        needle: String,
        visitBudget: Int = 12000,
        maxDepth: Int = 64
    ) -> Bool {
        let lowerNeedle = needle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lowerNeedle.isEmpty else { return false }

        var visited = 0
        var stack: [(el: AXUIElement, depth: Int)] = [(rootEl, 0)]
        stack.reserveCapacity(128)

        while let (el, depth) = stack.popLast(), visited < visitBudget {
            if depth > maxDepth { continue }
            visited += 1

            let axRole = stringAttr(el, kAXRoleAttribute) ?? ""
            if axRole == "AXRulerMarker" { continue }
            let subrole = stringAttr(el, kAXSubroleAttribute) ?? ""
            let isSecure = (subrole == "AXSecureTextField" || axRole == "AXSecureTextField")

            if let title = stringAttr(el, kAXTitleAttribute), title.lowercased().contains(lowerNeedle) {
                return true
            }
            if let desc = stringAttr(el, kAXDescriptionAttribute), desc.lowercased().contains(lowerNeedle) {
                return true
            }
            if !isSecure, let val = stringAttr(el, kAXValueAttribute), val.lowercased().contains(lowerNeedle) {
                return true
            }

            if depth == maxDepth { continue }
            var rawChildren = children(of: el)
            if axRole == "AXTable" {
                let hasRows = rawChildren.contains { (stringAttr($0, kAXRoleAttribute) ?? "") == "AXRow" }
                if hasRows {
                    rawChildren = rawChildren.filter { child in
                        let cr = stringAttr(child, kAXRoleAttribute) ?? ""
                        let csr = stringAttr(child, kAXSubroleAttribute) ?? ""
                        return !Self.shouldPruneTableChild(role: cr, subrole: csr)
                    }
                }
            }
            for child in rawChildren.reversed() {
                stack.append((child, depth + 1))
            }
        }
        return false
    }

    /// Finds the browser address bar URL text when `AXWebArea`'s `AXURL` is absent.
    public func findAddressBarValue(in rootEl: AXUIElement, maxVisit: Int = 140) -> String? {
        var visited = 0
        var queue: [AXUIElement] = [rootEl]
        var head = 0
        while head < queue.count && visited < maxVisit {
            let el = queue[head]
            head += 1
            visited += 1
            let role = stringAttr(el, kAXRoleAttribute) ?? ""
            if role == "AXWebArea" { continue }
            if role == "AXTextField" {
                let label = Self.cleanLabel(stringAttr(el, kAXDescriptionAttribute) ?? stringAttr(el, kAXTitleAttribute)).lowercased()
                if label.contains("address") || label.contains("location") || label.contains("url") || label.contains("search bar") {
                    if let v = stringAttr(el, kAXValueAttribute), !v.isEmpty {
                        return v
                    }
                }
            }
            for child in children(of: el) {
                if queue.count < maxVisit { queue.append(child) }
            }
        }
        return nil
    }

    public static func shouldPruneTableChild(role: String, subrole: String) -> Bool {
        role == "AXColumn" || role == "AXHeader" || role == "AXCell" || subrole == "AXTableHeader"
    }

    public static func isLiveStatusElement(subrole: String, ariaLive: String?) -> Bool {
        if subrole == "AXApplicationStatus" || subrole == "AXApplicationAlert" {
            return true
        }
        if let live = ariaLive?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !live.isEmpty && live != "off" {
            return true
        }
        return false
    }

    /// Returns true when a window capture contains only window chrome / empty wrappers and no real UI content.
    public static func isLikelyAxBlind(_ capture: RawTreeCapture) -> Bool {
        let chromeLabels: Set<String> = ["close", "minimize", "fullscreen", "zoom", "toolbar"]
        var contentNodes = 0
        func walk(_ node: SemanticNode, depth: Int) {
            if contentNodes >= 3 { return }
            if depth > 0 {
                let valEmpty = (node.value ?? "").isEmpty
                let isChromeBtn = node.shortRole == "btn" && chromeLabels.contains(node.label.lowercased())
                let isEmptyWrapper = ["grp", "scroll", "web", "split", "win"].contains(node.shortRole)
                    && valEmpty
                    && (node.label.isEmpty || node.label == capture.root.label || node.label.lowercased().hasPrefix("notifications"))
                if !isChromeBtn && !isEmptyWrapper && (node.isActionable || !valEmpty || !node.label.isEmpty) {
                    contentNodes += 1
                }
            }
            for child in node.children {
                walk(child, depth: depth + 1)
            }
        }
        walk(capture.root, depth: 0)
        return capture.visitedNodes <= 7 || (capture.visitedNodes <= 20 && contentNodes == 0)
    }

    public static func cleanLabel(_ raw: String?) -> String {
        guard let raw = raw else { return "" }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func subroleLabel(for subrole: String) -> String {
        switch subrole {
        case "AXCloseButton": return "close"
        case "AXMinimizeButton": return "minimize"
        case "AXFullScreenButton": return "fullscreen"
        case "AXZoomButton": return "zoom"
        case "AXToolbarButton": return "toolbar"
        default: return ""
        }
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
            // Only normal-layer (kCGNormalWindowLevel == 0) visible windows count as occluders;
            // ignore Dock/Desktop/MenuBar overlay layers that otherwise report false 100% occlusion.
            if layer != 0 || alpha <= 0.01 { continue }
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

    /// Strictly validates that `point` lies inside `targetWindowId`'s on-screen bounds and is not occluded
    /// by any normal-layer window above it (fail-closed for off-screen windows and out-of-bounds clicks).
    /// Same-window attached modal sheets listed in `allowedSheetWindowIds` are permitted when they contain `point`.
    public func checkPointForWindow(
        point: CGPoint,
        targetWindowId: Int,
        cgList: [[String: Any]],
        allowedSheetWindowIds: Set<Int> = []
    ) -> PointTargetCheck {
        guard targetWindowId > 0 else { return .offScreen }
        var occluderAbove: String? = nil
        for w in cgList {
            let wid = (w[kCGWindowNumber as String] as? NSNumber)?.intValue ?? 0
            let layer = (w[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            let alpha = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            let r = rectFromCgBounds(w[kCGWindowBounds as String] as? [String: Any])
            if wid == targetWindowId {
                guard layer == 0, alpha > 0.01, r.w > 1, r.h > 1 else { return .offScreen }
                let targetRect = CGRect(x: r.x, y: r.y, width: r.w, height: r.h)
                guard targetRect.contains(point) else { return .outOfBounds(windowBounds: r) }
                if let occ = occluderAbove { return .occluded(by: occ) }
                return .clear
            }
            if layer != 0 || alpha <= 0.01 { continue }
            if r.w <= 1 || r.h <= 1 { continue }
            let winRect = CGRect(x: r.x, y: r.y, width: r.w, height: r.h)
            if allowedSheetWindowIds.contains(wid) && winRect.contains(point) {
                if let occ = occluderAbove { return .occluded(by: occ) }
                return .clear
            }
            if occluderAbove == nil && winRect.contains(point) {
                occluderAbove = (w[kCGWindowOwnerName as String] as? String) ?? "unknown"
            }
        }
        return .offScreen
    }

    /// Checks whether a screen coordinate intended for `targetWindowId` is currently covered or outside target bounds.
    public func isPointOccluded(point: CGPoint, targetWindowId: Int, cgList: [[String: Any]]) -> (occluded: Bool, occludedBy: String?) {
        switch checkPointForWindow(point: point, targetWindowId: targetWindowId, cgList: cgList) {
        case .clear: return (false, nil)
        case .occluded(let owner): return (true, owner)
        case .outOfBounds: return (true, "outside_target_window")
        case .offScreen: return (true, "target_off_screen")
        }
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

        func build(_ el: AXUIElement, depth: Int, pathKey: String, isTopRoot: Bool, inLiveRegion: Bool) -> SemanticNode? {
            if visited >= visitBudget || depth > maxDepth {
                truncatedByBudget = true
                return nil
            }
            visited += 1

            let axRole = stringAttr(el, kAXRoleAttribute) ?? "AXUnknown"
            // Prune pure visual/layout noise nodes that bloat Agent context without semantic value.
            if axRole == "AXRulerMarker" { return nil }
            let subrole = stringAttr(el, kAXSubroleAttribute) ?? ""
            let shortRole = mapRole(axRole: axRole, subrole: subrole)

            let title = Self.cleanLabel(stringAttr(el, kAXTitleAttribute))
            let desc = Self.cleanLabel(stringAttr(el, kAXDescriptionAttribute))
            let placeholder = Self.cleanLabel(stringAttr(el, kAXPlaceholderValueAttribute))
            let rawId = stringAttr(el, kAXIdentifierAttribute) ?? ""
            let domId = rawId.isEmpty ? (stringAttr(el, "AXDOMIdentifier") ?? "") : ""
            let identifier = !rawId.isEmpty ? rawId : domId
            let label = !title.isEmpty
                ? title
                : (!desc.isEmpty ? desc : (!placeholder.isEmpty ? placeholder : Self.subroleLabel(for: subrole)))

            let isSecure = (subrole == "AXSecureTextField" || axRole == "AXSecureTextField")
            var value: String? = nil
            if !isSecure, let rawVal = stringAttr(el, kAXValueAttribute), !rawVal.isEmpty {
                if shortRole != "txt" || rawVal != label { value = rawVal }
            }

            let ariaLive = stringAttr(el, "AXARIALive")
            let isLiveHere = inLiveRegion || Self.isLiveStatusElement(subrole: subrole, ariaLive: ariaLive)
            let nodeIsLiveStatus = isLiveHere && shortRole == "txt" && (!label.isEmpty || !(value ?? "").isEmpty)

            var states: [String] = []
            if boolAttr(el, kAXFocusedAttribute) == true { states.append("focused") }
            if boolAttr(el, kAXSelectedAttribute) == true { states.append("selected") }
            if boolAttr(el, kAXEnabledAttribute) == false { states.append("disabled") }
            if shortRole == "scrollbar" && states.contains("disabled") { return nil }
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
            var rawChildren = children(of: el)

            // Prune redundant AXColumn and duplicate table-header copies inside AXTable when AXRow children exist.
            if axRole == "AXTable" {
                let hasRows = rawChildren.contains { (stringAttr($0, kAXRoleAttribute) ?? "") == "AXRow" }
                if hasRows {
                    rawChildren = rawChildren.filter { child in
                        let cr = stringAttr(child, kAXRoleAttribute) ?? ""
                        let csr = stringAttr(child, kAXSubroleAttribute) ?? ""
                        if Self.shouldPruneTableChild(role: cr, subrole: csr) { return false }
                        if cr == "AXGroup" {
                            let grand = children(of: child)
                            if !grand.isEmpty && grand.allSatisfy({ (stringAttr($0, kAXRoleAttribute) ?? "") == "AXCell" }) {
                                return false
                            }
                        }
                        return true
                    }
                }
            }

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
                if let cn = build(childEl, depth: depth + 1, pathKey: "\(stableSegment)/\(idx)", isTopRoot: false, inLiveRegion: isLiveHere) {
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
                isLiveStatus: nodeIsLiveStatus,
                isContainer: isPaginatedContainer,
                totalChildCount: totalChildCount,
                shownRange: shownRange,
                platformHandle: el,
                children: builtChildren
            )
        }

        let root = build(rootEl, depth: 0, pathKey: "root", isTopRoot: true, inLiveRegion: false) ?? SemanticNode(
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
