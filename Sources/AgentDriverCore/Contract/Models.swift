import Foundation

/// Deterministic CLI exit codes aligned with `agent-controller` (v1.3 §4.3).
public enum ExitCode: Int32, Equatable {
    case ok = 0
    case error = 1
    case timeout = 2
    case circuitBreaker = 3      // Phase 2 upper-layer circuit breakers / max_turns
    case interactiveBlocker = 4  // Phase 2 deep adapters waiting for user action
    case humanOverride = 5
}

/// Canonical machine-branchable error classes and stable JSON-RPC 2.0 codes (-32001..-32017).
public enum ErrorClass: String, Equatable, CaseIterable {
    case config = "config"
    case targetNotFound = "target_not_found"
    case ambiguous = "ambiguous"
    case permission = "permission"
    case driverUnavailable = "driver_unavailable"
    case selfControlBlocked = "self_control_blocked"
    case screenLocked = "screen_locked"
    case busy = "busy"
    case staleRef = "stale_ref"
    case actionFailed = "action_failed"
    case timeout = "timeout"
    case stalled = "stalled"
    case humanOverride = "human_override"
    case circuitBreaker = "circuit_breaker"
    case interactiveBlocker = "interactive_blocker"

    public var rpcCode: Int {
        switch self {
        case .config: return -32001
        case .targetNotFound: return -32002
        case .ambiguous: return -32003
        case .permission: return -32004
        case .driverUnavailable: return -32005
        case .selfControlBlocked: return -32006
        case .screenLocked: return -32007
        case .busy: return -32008
        case .staleRef: return -32010
        case .actionFailed: return -32011
        case .timeout: return -32012
        case .stalled: return -32013
        case .humanOverride: return -32015
        case .circuitBreaker: return -32016
        case .interactiveBlocker: return -32017
        }
    }

    public var exitCode: ExitCode {
        switch self {
        case .timeout, .stalled: return .timeout
        case .circuitBreaker: return .circuitBreaker
        case .interactiveBlocker: return .interactiveBlocker
        case .humanOverride: return .humanOverride
        default: return .error
        }
    }
}

/// Structured driver error convertible to both JSON-RPC 2.0 error objects and flat CLI JSON envelopes.
public struct DriverError: Error {
    public let errorClass: ErrorClass
    public let message: String
    public let hint: String?
    public let data: [String: Any]

    public init(
        _ errorClass: ErrorClass,
        _ message: String,
        hint: String? = nil,
        data: [String: Any] = [:]
    ) {
        self.errorClass = errorClass
        self.message = message
        self.hint = hint
        self.data = data
    }

    public func toRpcErrorDict() -> [String: Any] {
        var d = data
        d["exit_code"] = Int(errorClass.exitCode.rawValue)
        d["error_class"] = errorClass.rawValue
        if let hint = hint, !hint.isEmpty {
            d["hint"] = hint
        }
        return [
            "code": errorClass.rpcCode,
            "message": message,
            "data": d
        ]
    }

    public func toCliEnvelope() -> [String: Any] {
        var out: [String: Any] = [
            "ok": false,
            "error_class": errorClass.rawValue,
            "code": errorClass.rpcCode,
            "message": message
        ]
        if let hint = hint, !hint.isEmpty {
            out["hint"] = hint
        }
        for (k, v) in data where out[k] == nil {
            out[k] = v
        }
        return out
    }
}

/// Platform-neutral target query passed by callers (forgiving: pid, bundle_id, or app name).
public struct TargetQuery {
    public let app: String?
    public let bundleId: String?
    public let pid: Int32?
    public let windowId: Int?
    public let windowTitle: String?

    public init(app: String? = nil, bundleId: String? = nil, pid: Int32? = nil, windowId: Int? = nil, windowTitle: String? = nil) {
        self.app = app
        self.bundleId = bundleId
        self.pid = pid
        self.windowId = windowId
        self.windowTitle = windowTitle
    }

    public static func fromDict(_ dict: [String: Any]?) -> TargetQuery {
        let d = dict ?? [:]
        return TargetQuery(
            app: d["app"] as? String,
            bundleId: d["bundle_id"] as? String,
            pid: (d["pid"] as? NSNumber)?.int32Value,
            windowId: (d["window_id"] as? NSNumber)?.intValue,
            windowTitle: d["window"] as? String ?? d["window_title"] as? String
        )
    }
}

/// Canonical resolved target echoed in every app-scoped response.
public struct CanonicalTarget {
    public let bundleId: String
    public let name: String
    public let appPath: String
    public let pid: Int32
    public let windowId: Int?
    public let windowTitle: String?

    public init(bundleId: String, name: String, appPath: String, pid: Int32, windowId: Int? = nil, windowTitle: String? = nil) {
        self.bundleId = bundleId
        self.name = name
        self.appPath = appPath
        self.pid = pid
        self.windowId = windowId
        self.windowTitle = windowTitle
    }

    public func withWindowId(_ windowId: Int, title: String? = nil) -> CanonicalTarget {
        CanonicalTarget(bundleId: bundleId, name: name, appPath: appPath, pid: pid, windowId: windowId, windowTitle: title)
    }

    public func toDict() -> [String: Any] {
        var out: [String: Any] = [
            "bundle_id": bundleId,
            "name": name,
            "pid": Int(pid)
        ]
        if let wid = windowId { out["window_id"] = wid }
        if let wt = windowTitle, !wt.isEmpty { out["window_title"] = wt }
        return out
    }
}

public struct AppInfo {
    public let bundleId: String
    public let name: String
    public let appPath: String
    public let pid: Int32
    public let frontmost: Bool
    public let hidden: Bool
    public let windowCount: Int

    public init(bundleId: String, name: String, appPath: String, pid: Int32, frontmost: Bool, hidden: Bool, windowCount: Int) {
        self.bundleId = bundleId
        self.name = name
        self.appPath = appPath
        self.pid = pid
        self.frontmost = frontmost
        self.hidden = hidden
        self.windowCount = windowCount
    }

    public func toDict() -> [String: Any] {
        [
            "bundle_id": bundleId,
            "name": name,
            "pid": Int(pid),
            "frontmost": frontmost,
            "hidden": hidden,
            "window_count": windowCount
        ]
    }
}

public struct RectDTO: Equatable {
    public let x: Int
    public let y: Int
    public let w: Int
    public let h: Int

    public init(x: Int, y: Int, w: Int, h: Int) {
        self.x = x
        self.y = y
        self.w = w
        self.h = h
    }

    public func toDict() -> [String: Any] {
        ["x": x, "y": y, "w": w, "h": h]
    }

    public static func fromDict(_ d: [String: Any]?) -> RectDTO? {
        guard let d = d,
              let x = (d["x"] as? NSNumber)?.intValue,
              let y = (d["y"] as? NSNumber)?.intValue,
              let w = (d["w"] as? NSNumber)?.intValue,
              let h = (d["h"] as? NSNumber)?.intValue else {
            return nil
        }
        return RectDTO(x: x, y: y, w: w, h: h)
    }
}

public struct WindowInfo {
    public let windowId: Int
    public let bundleId: String
    public let appName: String
    public let pid: Int32
    public let title: String
    public let state: String
    public let minimized: Bool
    public let hidden: Bool
    public let maximized: Bool
    public let occlusionRatio: Double
    public let occludedBy: [String]
    public let bounds: RectDTO
    public let displayId: Int

    public init(
        windowId: Int,
        bundleId: String,
        appName: String,
        pid: Int32,
        title: String,
        state: String,
        minimized: Bool,
        hidden: Bool,
        maximized: Bool,
        occlusionRatio: Double,
        occludedBy: [String],
        bounds: RectDTO,
        displayId: Int
    ) {
        self.windowId = windowId
        self.bundleId = bundleId
        self.appName = appName
        self.pid = pid
        self.title = title
        self.state = state
        self.minimized = minimized
        self.hidden = hidden
        self.maximized = maximized
        self.occlusionRatio = occlusionRatio
        self.occludedBy = occludedBy
        self.bounds = bounds
        self.displayId = displayId
    }

    public func toDict() -> [String: Any] {
        var out: [String: Any] = [
            "window_id": windowId,
            "bundle_id": bundleId,
            "app": appName,
            "pid": Int(pid),
            "title": title,
            "state": state,
            "minimized": minimized,
            "hidden": hidden,
            "maximized": maximized,
            "occlusion_ratio": NSDecimalNumber(mantissa: UInt64(max(0, Int((occlusionRatio * 100.0).rounded()))), exponent: -2, isNegative: false),
            "bounds": bounds.toDict(),
            "display_id": displayId
        ]
        if !occludedBy.isEmpty {
            out["occluded_by"] = occludedBy
        }
        return out
    }
}

/// Request-level guard overrides accepted uniformly by CLI and direct IPC (v1.3 §4.2).
public struct GuardContext {
    public let allowSelfControl: Bool
    public let ignoreHumanIdle: Bool
    public let keepA11y: Bool
    public let callerEnvHints: [String: String]

    public init(
        allowSelfControl: Bool = false,
        ignoreHumanIdle: Bool = false,
        keepA11y: Bool = false,
        callerEnvHints: [String: String] = [:]
    ) {
        self.allowSelfControl = allowSelfControl
        self.ignoreHumanIdle = ignoreHumanIdle
        self.keepA11y = keepA11y
        self.callerEnvHints = callerEnvHints
    }

    public static func fromParams(_ params: [String: Any]) -> GuardContext {
        GuardContext(
            allowSelfControl: (params["allow_self_control"] as? Bool) ?? false,
            ignoreHumanIdle: (params["ignore_human_idle"] as? Bool) ?? false,
            keepA11y: (params["keep_a11y"] as? Bool) ?? false,
            callerEnvHints: (params["caller_env_hints"] as? [String: String]) ?? [:]
        )
    }
}

public struct PermissionStatus {
    public let accessibility: Bool
    public let postEvent: Bool
    public let screenRecording: Bool

    public init(accessibility: Bool, postEvent: Bool, screenRecording: Bool) {
        self.accessibility = accessibility
        self.postEvent = postEvent
        self.screenRecording = screenRecording
    }

    public func toDict() -> [String: Any] {
        [
            "accessibility": accessibility,
            "post_event": postEvent,
            "screen_recording": screenRecording
        ]
    }
}

/// Platform-neutral semantic node returned by SemanticTreePort for SnapshotEngine rendering & diffing.
public final class SemanticNode {
    public let stableKey: String
    public let rawRole: String
    public let shortRole: String
    public let label: String
    public let value: String?
    public let isSecure: Bool
    public let states: [String]
    public let bounds: RectDTO?
    public let isActionable: Bool
    public let isLiveStatus: Bool
    public let isContainer: Bool
    public let totalChildCount: Int
    public let shownRange: (Int, Int)?
    public let platformHandle: AnyObject?
    public var children: [SemanticNode]

    public init(
        stableKey: String,
        rawRole: String,
        shortRole: String,
        label: String,
        value: String? = nil,
        isSecure: Bool = false,
        states: [String] = [],
        bounds: RectDTO? = nil,
        isActionable: Bool = false,
        isLiveStatus: Bool = false,
        isContainer: Bool = false,
        totalChildCount: Int = 0,
        shownRange: (Int, Int)? = nil,
        platformHandle: AnyObject? = nil,
        children: [SemanticNode] = []
    ) {
        self.stableKey = stableKey
        self.rawRole = rawRole
        self.shortRole = shortRole
        self.label = label
        self.value = value
        self.isSecure = isSecure
        self.states = states
        self.bounds = bounds
        self.isActionable = isActionable
        self.isLiveStatus = isLiveStatus
        self.isContainer = isContainer
        self.totalChildCount = totalChildCount
        self.shownRange = shownRange
        self.platformHandle = platformHandle
        self.children = children
    }
}

public struct RawTreeCapture {
    public let target: CanonicalTarget
    public let windowState: String
    public let root: SemanticNode
    public let visitedNodes: Int
    public let truncatedByBudget: Bool

    public init(target: CanonicalTarget, windowState: String, root: SemanticNode, visitedNodes: Int, truncatedByBudget: Bool) {
        self.target = target
        self.windowState = windowState
        self.root = root
        self.visitedNodes = visitedNodes
        self.truncatedByBudget = truncatedByBudget
    }
}

public struct InputOutcome {
    public let methodUsed: String
    public let focusSwitched: Bool
    public let focusRestored: Bool
    public let clipboardRestored: Bool
    public let clipboardWarning: String?

    public init(methodUsed: String, focusSwitched: Bool, focusRestored: Bool, clipboardRestored: Bool, clipboardWarning: String? = nil) {
        self.methodUsed = methodUsed
        self.focusSwitched = focusSwitched
        self.focusRestored = focusRestored
        self.clipboardRestored = clipboardRestored
        self.clipboardWarning = clipboardWarning
    }

    public func toDict() -> [String: Any] {
        var out: [String: Any] = [
            "method_used": methodUsed,
            "focus_switched": focusSwitched,
            "focus_restored": focusRestored,
            "clipboard_restored": clipboardRestored
        ]
        if let w = clipboardWarning, !w.isEmpty {
            out["clipboard_warning"] = w
        }
        return out
    }
}

public struct WaitResult {
    public let matched: Bool
    public let until: String
    public let elapsedMs: Int
    public let eventsSeen: Int
    public let lastActivityAt: String

    public init(matched: Bool, until: String, elapsedMs: Int, eventsSeen: Int, lastActivityAt: String) {
        self.matched = matched
        self.until = until
        self.elapsedMs = elapsedMs
        self.eventsSeen = eventsSeen
        self.lastActivityAt = lastActivityAt
    }

    public func toDict() -> [String: Any] {
        [
            "matched": matched,
            "until": until,
            "elapsed_ms": elapsedMs,
            "events_seen": eventsSeen,
            "last_activity_at": lastActivityAt
        ]
    }
}

// MARK: - Phase 2 Models (Allowlisted Adapter Registry)

public struct AdapterDescriptor {
    public let name: String
    public let summary: String
    public let isMutating: Bool
    public let requiresTarget: Bool
    public let usage: String?

    public init(name: String, summary: String, isMutating: Bool, requiresTarget: Bool = false, usage: String? = nil) {
        self.name = name
        self.summary = summary
        self.isMutating = isMutating
        self.requiresTarget = requiresTarget
        self.usage = usage
    }

    public func toDict() -> [String: Any] {
        var out: [String: Any] = [
            "name": name,
            "summary": summary,
            "is_mutating": isMutating,
            "requires_target": requiresTarget
        ]
        if let usage = usage, !usage.isEmpty {
            out["usage"] = usage
        }
        return out
    }
}

// MARK: - Phase 3 Models (Opt-in Local Vision Capture & OCR)

public struct CaptureResult {
    public let path: String
    public let format: String
    public let width: Int
    public let height: Int
    public let byteCount: Int
    public let windowBounds: RectDTO
    public let permissions: String?

    public init(path: String, format: String, width: Int, height: Int, byteCount: Int, windowBounds: RectDTO, permissions: String? = nil) {
        self.path = path
        self.format = format
        self.width = width
        self.height = height
        self.byteCount = byteCount
        self.windowBounds = windowBounds
        self.permissions = permissions
    }

    public func toDict() -> [String: Any] {
        var out: [String: Any] = [
            "path": path,
            "format": format,
            "width": width,
            "height": height,
            "bytes": byteCount,
            "window_bounds": windowBounds.toDict()
        ]
        if let perms = permissions, !perms.isEmpty {
            out["permissions"] = perms
        }
        return out
    }
}

public struct OcrBlock {
    public let ref: String         // "@o1", "@o2", ...
    public let text: String
    public let confidence: Double
    public let windowRect: RectDTO // Window-relative points
    public let screenCenterX: Int  // Directly usable with `input --op click_xy`
    public let screenCenterY: Int

    public init(ref: String, text: String, confidence: Double, windowRect: RectDTO, screenCenterX: Int, screenCenterY: Int) {
        self.ref = ref
        self.text = text
        self.confidence = confidence
        self.windowRect = windowRect
        self.screenCenterX = screenCenterX
        self.screenCenterY = screenCenterY
    }

    public func toDict() -> [String: Any] {
        [
            "ref": ref,
            "text": text,
            "confidence": NSDecimalNumber(mantissa: UInt64(max(0, Int((confidence * 1000.0).rounded()))), exponent: -3, isNegative: false),
            "rect": windowRect.toDict(),
            "click_xy": ["x": screenCenterX, "y": screenCenterY]
        ]
    }
}

public struct OcrResult {
    public let blocks: [OcrBlock]
    public let totalCount: Int
    public let truncated: Bool
    public let compactText: String
    public let imageWidth: Int
    public let imageHeight: Int
    public let capturePath: String?

    public init(
        blocks: [OcrBlock],
        totalCount: Int? = nil,
        truncated: Bool = false,
        compactText: String,
        imageWidth: Int,
        imageHeight: Int,
        capturePath: String? = nil
    ) {
        self.blocks = blocks
        self.totalCount = totalCount ?? blocks.count
        self.truncated = truncated
        self.compactText = compactText
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.capturePath = capturePath
    }

    public func toDict(includeBlocks: Bool = true) -> [String: Any] {
        var out: [String: Any] = [
            "count": blocks.count,
            "total_count": totalCount,
            "truncated": truncated,
            "image_width": imageWidth,
            "image_height": imageHeight,
            "tree": compactText
        ]
        if includeBlocks {
            out["blocks"] = blocks.map { $0.toDict() }
        }
        if let p = capturePath { out["capture_path"] = p }
        return out
    }
}

public enum JsonCodec {
    public static func serialize(_ obj: Any, pretty: Bool = false) -> String {
        var opts: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
        if pretty { opts.insert(.prettyPrinted) }
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj, options: opts),
              let str = String(data: data, encoding: .utf8) else {
            return "{\"ok\":false,\"error_class\":\"action_failed\",\"message\":\"JSON serialization failed\"}"
        }
        return str
    }

    public static func parseDict(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    public static func isoNow() -> String {
        ISO8601DateFormatter().string(from: Date())
    }
}
