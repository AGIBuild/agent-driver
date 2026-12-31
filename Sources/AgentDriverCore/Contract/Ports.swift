import Foundation

/// Hexagonal Core Ports isolating platform-neutral Core from OS-specific drivers (v1.3 §2.2 + Phase 2/3 Ports).
public protocol AppLifecyclePort: AnyObject {
    func listApps(runningOnly: Bool) throws -> [AppInfo]
    func resolveApp(_ query: TargetQuery) throws -> CanonicalTarget
    func appOp(target: TargetQuery, op: String, force: Bool) throws -> [String: Any]
}

public protocol WindowManagerPort: AnyObject {
    func listWindows(target: TargetQuery?) throws -> [WindowInfo]
    func resolveWindow(_ query: TargetQuery) throws -> (CanonicalTarget, WindowInfo)
    func windowOp(
        target: TargetQuery,
        op: String,
        rect: RectDTO?,
        force: Bool,
        guards: GuardContext
    ) throws -> (result: [String: Any], invalidatedWindowId: Int?)
}

/// Pre-armed settle session allowing AX observers to register before a mutation runs
/// and exit deterministically once UI events settle (eliminating late-observer stalls).
public protocol PostActionSettleSession: AnyObject {
    func wait(settleMs: Int, quietMs: Int, anchorAtWaitStart: Bool)
    func cancel()
}

public extension PostActionSettleSession {
    func wait(settleMs: Int) {
        wait(settleMs: settleMs, quietMs: 40, anchorAtWaitStart: false)
    }

    func wait(settleMs: Int, quietMs: Int) {
        wait(settleMs: settleMs, quietMs: quietMs, anchorAtWaitStart: false)
    }
}

public protocol SemanticTreePort: AnyObject {
    func captureRawTree(
        target: TargetQuery,
        scope: String,
        scopeHandle: AnyObject?,
        offset: Int,
        visitBudget: Int,
        maxDepth: Int,
        includeBounds: Bool,
        keepA11y: Bool
    ) throws -> RawTreeCapture

    func performSemanticAction(
        target: CanonicalTarget,
        handle: AnyObject,
        expectedRole: String,
        expectedLabel: String,
        op: String,
        value: String?,
        guards: GuardContext
    ) throws -> Bool

    func readSemanticNode(
        target: CanonicalTarget,
        handle: AnyObject,
        expectedRole: String
    ) throws -> [String: Any]

    func invokeMenuBar(target: CanonicalTarget, path: [String]) throws -> String

    func waitForEvent(
        target: CanonicalTarget,
        until: String,
        timeoutMs: Int,
        stallMs: Int,
        watchFile: String?,
        textNeedle: String?,
        cancelFlag: () -> Bool
    ) throws -> WaitResult

    func waitForEvent(
        target: CanonicalTarget,
        until: String,
        timeoutMs: Int,
        stallMs: Int,
        watchFile: String?,
        textNeedle: String?,
        keepA11y: Bool,
        cancelFlag: () -> Bool
    ) throws -> WaitResult

    func beginPostActionSettle(target: CanonicalTarget) -> PostActionSettleSession?
    func waitPostActionSettle(target: CanonicalTarget, settleMs: Int)
    func restoreSelfEnabledA11y(reason: String)
    func exportSelfEnabledA11yPids() -> [Int32]
    func importSelfEnabledA11yPids(_ pids: [Int32])
}

public extension SemanticTreePort {
    func beginPostActionSettle(target: CanonicalTarget) -> PostActionSettleSession? { nil }

    func waitForEvent(
        target: CanonicalTarget,
        until: String,
        timeoutMs: Int,
        stallMs: Int,
        watchFile: String?,
        textNeedle: String?,
        keepA11y: Bool,
        cancelFlag: () -> Bool
    ) throws -> WaitResult {
        try waitForEvent(
            target: target,
            until: until,
            timeoutMs: timeoutMs,
            stallMs: stallMs,
            watchFile: watchFile,
            textNeedle: textNeedle,
            cancelFlag: cancelFlag
        )
    }
}

public protocol InputInjectorPort: AnyObject {
    func humanIdleMs() -> Int
    func waitForHumanIdle(thresholdMs: Int, maxWaitMs: Int, ignore: Bool) throws
    func performInput(
        target: CanonicalTarget,
        op: String,
        params: [String: Any],
        guards: GuardContext
    ) throws -> InputOutcome
    func performInput(
        target: CanonicalTarget,
        op: String,
        params: [String: Any],
        guards: GuardContext,
        cancelFlag: @escaping () -> Bool
    ) throws -> InputOutcome
    func releaseAllHeld()
}

public extension InputInjectorPort {
    func performInput(
        target: CanonicalTarget,
        op: String,
        params: [String: Any],
        guards: GuardContext,
        cancelFlag: @escaping () -> Bool
    ) throws -> InputOutcome {
        try performInput(target: target, op: op, params: params, guards: guards)
    }
}

public protocol SessionGuardPort: AnyObject {
    var platformName: String { get }
    var archName: String { get }
    func isScreenLocked() -> Bool
    func permissionStatus() -> PermissionStatus
    func requestPermissionPrompts(withVision: Bool) -> PermissionStatus
    func detectCallerHost(peerPid: Int32, envHints: [String: String]) -> String?
    func assertNotSelfControl(target: CanonicalTarget, peerPid: Int32, guards: GuardContext) throws
}

public extension SessionGuardPort {
    func requestPermissionPrompts(withVision: Bool) -> PermissionStatus {
        permissionStatus()
    }
}

/// Phase 2 Port: Allowlisted in-process adapter extension point (zero arbitrary shell execution).
public protocol AdapterPort: AnyObject {
    func listAdapters() -> [AdapterDescriptor]
    func adapterIsMutating(_ name: String) -> Bool?
    func executeAdapter(
        name: String,
        target: TargetQuery?,
        args: [String: Any],
        peerPid: Int32,
        guards: GuardContext
    ) throws -> [String: Any]
}

/// Phase 3 Port: Opt-in local vision fallback (ScreenCaptureKit + Apple Vision OCR, zero cloud models).
public protocol VisionPort: AnyObject {
    func captureWindow(
        target: TargetQuery,
        format: String,
        outputPath: String?,
        maxDimension: Int
    ) throws -> (CanonicalTarget, CaptureResult)

    func ocrWindow(
        target: TargetQuery,
        languages: [String],
        keepImage: Bool,
        minConfidence: Double
    ) throws -> (CanonicalTarget, OcrResult)

    func ocrWindow(
        target: TargetQuery,
        languages: [String],
        keepImage: Bool,
        minConfidence: Double,
        query: String?,
        offset: Int,
        maxBlocks: Int,
        maxChars: Int
    ) throws -> (CanonicalTarget, OcrResult)
}

public extension VisionPort {
    func ocrWindow(
        target: TargetQuery,
        languages: [String],
        keepImage: Bool,
        minConfidence: Double,
        query: String?,
        offset: Int,
        maxBlocks: Int,
        maxChars: Int
    ) throws -> (CanonicalTarget, OcrResult) {
        try ocrWindow(target: target, languages: languages, keepImage: keepImage, minConfidence: minConfidence)
    }
}

/// Unified OS Driver facade combining all Core + Phase 2 + Phase 3 Ports.
public protocol PlatformDriver:
    AppLifecyclePort,
    WindowManagerPort,
    SemanticTreePort,
    InputInjectorPort,
    SessionGuardPort,
    AdapterPort,
    VisionPort {}

/// Abstract Factory & Registry selecting the active OS driver at startup.
public final class PlatformDriverRegistry {
    public static let shared = PlatformDriverRegistry()
    private var factories: [String: () -> PlatformDriver] = [:]

    private init() {}

    public func register(platform: String, factory: @escaping () -> PlatformDriver) {
        factories[platform] = factory
    }

    public func resolveCurrent() throws -> PlatformDriver {
        #if os(macOS)
        let key = "darwin"
        #elseif os(Windows)
        let key = "windows"
        #elseif os(Linux)
        let key = "linux"
        #else
        let key = "unknown"
        #endif
        guard let factory = factories[key] else {
            throw DriverError(
                .driverUnavailable,
                "No platform driver registered for '\(key)'.",
                hint: "agent-driver currently ships with macOS (darwin/arm64) support."
            )
        }
        return factory()
    }
}
