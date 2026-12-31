import AgentDriverCore
import ApplicationServices
import Darwin
import Foundation

/// Dedicated persistent RunLoop thread hosting all `AXObserver` sources without ever blocking
/// `DispatchQueue.global()` worker threads or suffering lost `CFRunLoopStop` races.
private final class DarwinAXRunLoop: @unchecked Sendable {
    static let shared = DarwinAXRunLoop()

    private let readySem = DispatchSemaphore(value: 0)
    private var runLoop: CFRunLoop?

    private init() {
        let thread = Thread { [weak self] in
            guard let self = self else { return }
            let rl = CFRunLoopGetCurrent()
            self.runLoop = rl
            // Keep the RunLoop alive across idle periods when zero AXObservers are attached.
            RunLoop.current.add(Port(), forMode: .default)
            self.readySem.signal()
            CFRunLoopRun()
        }
        thread.name = "com.agibuild.agent-driver.ax-runloop"
        thread.qualityOfService = .userInitiated
        thread.start()
        _ = readySem.wait(timeout: .now() + .seconds(2))
    }

    func addSource(_ source: CFRunLoopSource) -> Bool {
        guard let rl = runLoop else { return false }
        final class AddGate: @unchecked Sendable {
            private let lock = NSLock()
            private var cancelled = false
            private var added = false

            func tryMarkAdded() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if cancelled { return false }
                added = true
                return true
            }

            func cancelAndCheckIfAdded() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                cancelled = true
                return added
            }
        }

        let gate = AddGate()
        let done = DispatchSemaphore(value: 0)
        CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue) {
            if gate.tryMarkAdded() {
                CFRunLoopAddSource(rl, source, .defaultMode)
            }
            done.signal()
        }
        CFRunLoopWakeUp(rl)
        if done.wait(timeout: .now() + .milliseconds(250)) == .success {
            return true
        }
        // Timed out: prevent late add, or detach immediately if the block ran concurrently.
        if gate.cancelAndCheckIfAdded() {
            removeSource(source)
        }
        return false
    }

    /// Removes `source` on the RunLoop thread without performing blocking AX IPC on the shared RunLoop.
    func removeSource(_ source: CFRunLoopSource) {
        guard let rl = runLoop else { return }
        let done = DispatchSemaphore(value: 0)
        CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue) {
            CFRunLoopRemoveSource(rl, source, .defaultMode)
            done.signal()
        }
        CFRunLoopWakeUp(rl)
        _ = done.wait(timeout: .now() + .milliseconds(500))
    }
}

/// Pre-armed macOS AXObserver settle session that registers *before* a UI mutation executes,
/// captures synchronous/async AX notifications (including window create/destroy), and returns
/// after a brief quiet-settle window without wasting the full `settleMs` cap.
public final class DarwinSettleSession: PostActionSettleSession, @unchecked Sendable {
    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var eventCount = 0
        private var lastEventAt: Date?
        private var firstSignaled = false
        let firstEventSem = DispatchSemaphore(value: 0)

        func onEvent() {
            lock.lock()
            eventCount += 1
            lastEventAt = Date()
            let shouldSignal = !firstSignaled
            if shouldSignal { firstSignaled = true }
            lock.unlock()
            if shouldSignal { firstEventSem.signal() }
        }

        func snapshot() -> (count: Int, lastEventAt: Date?) {
            lock.lock()
            defer { lock.unlock() }
            return (eventCount, lastEventAt)
        }
    }

    private let state = State()
    private let observer: AXObserver
    private let appEl: AXUIElement
    private let notes: [String]
    private let source: CFRunLoopSource
    private let retainedState: Unmanaged<State>
    private let finishLock = NSLock()
    private var finished = false

    public init?(pid: Int32, notifications: [String]? = nil) {
        guard pid > 0, AXIsProcessTrusted() else { return nil }
        var obsRef: AXObserver?
        let cb: AXObserverCallback = { _, _, _, refcon in
            guard let refcon = refcon else { return }
            Unmanaged<State>.fromOpaque(refcon).takeUnretainedValue().onEvent()
        }
        guard AXObserverCreate(pid, cb, &obsRef) == .success, let obs = obsRef else {
            return nil
        }

        self.observer = obs
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.25)
        self.appEl = appElement
        self.notes = notifications ?? [
            kAXLayoutChangedNotification,
            kAXValueChangedNotification,
            kAXFocusedUIElementChangedNotification,
            kAXTitleChangedNotification,
            kAXWindowCreatedNotification,
            kAXUIElementDestroyedNotification
        ]
        self.retainedState = Unmanaged.passRetained(state)
        for n in notes {
            _ = AXObserverAddNotification(obs, appEl, n as CFString, retainedState.toOpaque())
        }
        self.source = AXObserverGetRunLoopSource(obs)
        if !DarwinAXRunLoop.shared.addSource(source) {
            // Mark finished BEFORE returning nil so Swift's `deinit -> cancel()` never double-releases `retainedState`.
            finished = true
            for n in notes {
                _ = AXObserverRemoveNotification(obs, appEl, n as CFString)
            }
            retainedState.release()
            return nil
        }
    }

    deinit {
        cancel()
    }

    public func wait(settleMs: Int, quietMs: Int = 40, anchorAtWaitStart: Bool = false) {
        defer { cancel() }
        let clamped = max(20, min(settleMs, 2000))
        let quietSec = Double(max(20, min(quietMs, clamped))) / 1000.0
        let waitStart = Date()
        let deadline = waitStart.addingTimeInterval(Double(clamped) / 1000.0)

        var snap = state.snapshot()
        if snap.count == 0 {
            let remMs = max(1, Int(deadline.timeIntervalSinceNow * 1000.0))
            _ = state.firstEventSem.wait(timeout: .now() + .milliseconds(remMs))
            snap = state.snapshot()
        }
        guard snap.count > 0 else { return }

        while Date() < deadline {
            snap = state.snapshot()
            guard let last = snap.lastEventAt else { break }
            let anchor = anchorAtWaitStart ? max(waitStart, last) : last
            let sinceAnchor = Date().timeIntervalSince(anchor)
            if sinceAnchor >= quietSec { break }
            let remainingQuiet = quietSec - sinceAnchor
            let remainingCap = deadline.timeIntervalSinceNow
            if remainingCap <= 0 { break }
            Thread.sleep(forTimeInterval: min(0.015, min(remainingQuiet, remainingCap)))
        }
    }

    public func cancel() {
        finishLock.lock()
        let alreadyFinished = finished
        finished = true
        finishLock.unlock()
        if alreadyFinished { return }

        // Detach RunLoop source first so no callback can fire afterward, then remove notifications off the shared RunLoop.
        DarwinAXRunLoop.shared.removeSource(source)
        for n in notes {
            _ = AXObserverRemoveNotification(observer, appEl, n as CFString)
        }
        retainedState.release()
    }
}

/// Single owner of event-driven macOS UI waiting (`AXObserver` + `kqueue` file watch) and bounded post-action settle.
public final class DarwinEventWaiter {
    public init() {}

    public func beginPostActionSettle(target: CanonicalTarget) -> PostActionSettleSession? {
        DarwinSettleSession(pid: target.pid)
    }

    public func waitPostActionSettle(target: CanonicalTarget, settleMs: Int) {
        let clamped = max(20, min(settleMs, 2000))
        if let session = DarwinSettleSession(pid: target.pid) {
            session.wait(settleMs: clamped)
        } else {
            Thread.sleep(forTimeInterval: Double(clamped) / 1000.0)
        }
    }

    public static func shouldCheckStall(until: String, stallMs: Int, eventsSeen: Int) -> Bool {
        guard stallMs > 0 else { return false }
        if until == "ax_change" { return false }
        if until == "text" { return eventsSeen > 0 }
        return true
    }

    public func waitForEvent(
        target: CanonicalTarget,
        until: String,
        timeoutMs: Int,
        stallMs: Int,
        watchFile: String?,
        textNeedle: String?,
        textCheck: () -> Bool,
        cancelFlag: () -> Bool
    ) throws -> WaitResult {
        let normUntil: String
        switch until.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "ax_change", "ax_changed": normUntil = "ax_change"
        case "idle": normUntil = "idle"
        case "text", "text_appears": normUntil = "text"
        case "file_change", "file_changed": normUntil = "file_change"
        default:
            throw DriverError(
                .config,
                "Unsupported wait --until condition '\(until)'.",
                hint: "Valid --until values: ax_change, idle, text (requires --text), file_change (requires --watch-file <path>)."
            )
        }

        let start = Date()
        let deadline = start.addingTimeInterval(Double(max(100, timeoutMs)) / 1000.0)

        if let wf = watchFile, !wf.isEmpty {
            let expanded = (wf as NSString).expandingTildeInPath
            let fd = Darwin.open(expanded, O_EVTONLY)
            guard fd >= 0 else {
                throw DriverError(
                    .targetNotFound,
                    "Watch file does not exist or cannot be opened: '\(expanded)' (errno=\(errno)).",
                    hint: "Create the file before invoking 'agent-driver wait --until file_change --watch-file <path>'."
                )
            }
            let changed = DispatchSemaphore(value: 0)
            let src = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                // Include .delete and .revoke so atomic saves (rename-over-target) wake immediately.
                eventMask: [.write, .extend, .rename, .attrib, .delete, .revoke],
                queue: DispatchQueue.global(qos: .userInitiated)
            )
            // Transfer FD lifetime to DispatchSource's cancel handler so fd is closed only after kqueue teardown.
            src.setCancelHandler { Darwin.close(fd) }
            src.setEventHandler { changed.signal() }
            src.resume()
            defer { src.cancel() }

            while Date() < deadline {
                if cancelFlag() {
                    throw DriverError(.actionFailed, "Wait cancelled by kill_switch or daemon shutdown.")
                }
                if changed.wait(timeout: .now() + .milliseconds(100)) == .success {
                    let elapsed = Int(Date().timeIntervalSince(start) * 1000)
                    return WaitResult(matched: true, until: "kqueue_file_changed", elapsedMs: elapsed, eventsSeen: 1, lastActivityAt: JsonCodec.isoNow())
                }
            }
            throw DriverError(.timeout, "Timed out waiting for file change at \(expanded) after \(timeoutMs)ms.")
        }

        if normUntil == "file_change" {
            throw DriverError(
                .config,
                "wait --until file_change requires --watch-file <path>.",
                hint: "Example: agent-driver wait --until file_change --watch-file /tmp/watch.txt"
            )
        }

        guard AXIsProcessTrusted() else {
            throw DriverError(.permission, "Accessibility permission is not granted for AgentDriver.app.", hint: "Run: agent-driver grant --wait-sec 120")
        }

        final class AxWaitState: @unchecked Sendable {
            private let lock = NSLock()
            private var eventsSeen = 0
            private var lastEventAt: Date
            private var wakePending = false
            let wakeSem = DispatchSemaphore(value: 0)

            init(start: Date) { self.lastEventAt = start }

            func onEvent() {
                lock.lock()
                eventsSeen += 1
                lastEventAt = Date()
                let shouldSignal = !wakePending
                if shouldSignal { wakePending = true }
                lock.unlock()
                if shouldSignal { wakeSem.signal() }
            }

            func clearWakePending() {
                lock.lock()
                wakePending = false
                lock.unlock()
            }

            func stats() -> (count: Int, idleSinceLastMs: Int) {
                lock.lock()
                let c = eventsSeen
                let idleMs = Int(Date().timeIntervalSince(lastEventAt) * 1000)
                lock.unlock()
                return (c, idleMs)
            }
        }

        let waitState = AxWaitState(start: start)
        var observer: AXObserver?
        let cb: AXObserverCallback = { _, _, _, refcon in
            guard let refcon = refcon else { return }
            Unmanaged<AxWaitState>.fromOpaque(refcon).takeUnretainedValue().onEvent()
        }
        guard AXObserverCreate(target.pid, cb, &observer) == .success, let obs = observer else {
            throw DriverError(.actionFailed, "Failed to create AXObserver for pid \(target.pid).")
        }

        let appEl = AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(appEl, 0.25)
        let notes = [
            kAXValueChangedNotification,
            kAXLayoutChangedNotification,
            kAXUIElementDestroyedNotification,
            kAXWindowCreatedNotification,
            kAXFocusedUIElementChangedNotification,
            kAXTitleChangedNotification,
            "AXLoadComplete",
            "AXChildrenChanged",
            "AXLiveRegionChanged"
        ]
        let retainedState = Unmanaged.passRetained(waitState)
        for n in notes {
            _ = AXObserverAddNotification(obs, appEl, n as CFString, retainedState.toOpaque())
        }

        let src = AXObserverGetRunLoopSource(obs)
        guard DarwinAXRunLoop.shared.addSource(src) else {
            for n in notes {
                _ = AXObserverRemoveNotification(obs, appEl, n as CFString)
            }
            retainedState.release()
            throw DriverError(.actionFailed, "Failed to attach AXObserver to persistent RunLoop for pid \(target.pid).")
        }
        defer {
            DarwinAXRunLoop.shared.removeSource(src)
            for n in notes {
                _ = AXObserverRemoveNotification(obs, appEl, n as CFString)
            }
            retainedState.release()
        }

        let idleQuietMs = stallMs > 0 ? min(stallMs, 500) : 500
        var lastTextCheckAt = Date.distantPast

        if let needle = textNeedle, !needle.isEmpty {
            lastTextCheckAt = Date()
            if textCheck() {
                return WaitResult(matched: true, until: "text_matched", elapsedMs: Int(Date().timeIntervalSince(start) * 1000), eventsSeen: 0, lastActivityAt: JsonCodec.isoNow())
            }
        }

        while Date() < deadline {
            if cancelFlag() {
                throw DriverError(.actionFailed, "Wait cancelled by kill_switch or daemon shutdown.")
            }
            _ = waitState.wakeSem.wait(timeout: .now() + .milliseconds(100))
            waitState.clearWakePending()

            let (count, idleSinceLastMs) = waitState.stats()

            if normUntil == "ax_change" && count > 0 {
                return WaitResult(matched: true, until: "ax_change", elapsedMs: Int(Date().timeIntervalSince(start) * 1000), eventsSeen: count, lastActivityAt: JsonCodec.isoNow())
            }
            if normUntil == "idle" && count > 0 && idleSinceLastMs >= idleQuietMs {
                return WaitResult(matched: true, until: "ax_idle", elapsedMs: Int(Date().timeIntervalSince(start) * 1000), eventsSeen: count, lastActivityAt: JsonCodec.isoNow())
            }
            if let needle = textNeedle, !needle.isEmpty, Date().timeIntervalSince(lastTextCheckAt) >= 0.25 {
                lastTextCheckAt = Date()
                if textCheck() {
                    return WaitResult(matched: true, until: "text_matched", elapsedMs: Int(Date().timeIntervalSince(start) * 1000), eventsSeen: count, lastActivityAt: JsonCodec.isoNow())
                }
            }
            // In text-wait mode, Chromium/WebKit AXWebArea pages often emit zero app-level AXObserver events
            // while loading; only treat quiet intervals as a stall once active AX events have been observed.
            if Self.shouldCheckStall(until: normUntil, stallMs: stallMs, eventsSeen: count) && idleSinceLastMs >= stallMs {
                throw DriverError(.stalled, "No UI progress detected for \(idleSinceLastMs)ms (stall_ms=\(stallMs)).", hint: "Inspect current state with 'agent-driver snapshot'.")
            }
        }

        throw DriverError(.timeout, "Wait condition '\(normUntil)' timed out after \(timeoutMs)ms.", hint: "Inspect window state with 'agent-driver snapshot'.")
    }
}
