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

/// Persistent per-PID `AXObserver` hub eliminating 12-24 Mach IPCs per `act`/`input`/`batch`/`wait` call.
/// Callbacks strictly update an in-memory atomic sequence + signal waiters (zero AX IPC on the RunLoop thread),
/// and unused entries automatically detach after 15s idle (or when the target PID exits) to prevent RunLoop noise.
private final class DarwinAXObserverHub: @unchecked Sendable {
    static let shared = DarwinAXObserverHub()

    static let standardNotifications: [String] = [
        kAXValueChangedNotification,
        "AXSelectedTextChanged",
        kAXLayoutChangedNotification,
        kAXUIElementDestroyedNotification,
        kAXWindowCreatedNotification,
        kAXFocusedUIElementChangedNotification,
        kAXTitleChangedNotification,
        "AXLoadComplete",
        "AXChildrenChanged",
        "AXLiveRegionChanged"
    ]

    final class PidState: @unchecked Sendable {
        private let lock = NSLock()
        private var seq: UInt64 = 0
        private var valueSeq: UInt64 = 0
        private var lastEventAt: Date?
        private var lastValueEventAt: Date?
        private var nextWaiterId: UInt64 = 1
        private var waiters: [UInt64: DispatchSemaphore] = [:]

        func onEvent(isValueMutation: Bool = false) {
            let now = Date()
            lock.lock()
            seq &+= 1
            lastEventAt = now
            if isValueMutation {
                valueSeq &+= 1
                lastValueEventAt = now
            }
            let sems = Array(waiters.values)
            lock.unlock()
            for s in sems { s.signal() }
        }

        func snapshot() -> (seq: UInt64, lastEventAt: Date?, valueSeq: UInt64, lastValueEventAt: Date?) {
            lock.lock()
            defer { lock.unlock() }
            return (seq, lastEventAt, valueSeq, lastValueEventAt)
        }

        func addWaiter(_ sem: DispatchSemaphore) -> UInt64 {
            lock.lock()
            defer { lock.unlock() }
            let id = nextWaiterId
            nextWaiterId &+= 1
            waiters[id] = sem
            return id
        }

        func removeWaiter(_ id: UInt64) {
            lock.lock()
            waiters.removeValue(forKey: id)
            lock.unlock()
        }
    }

    private final class Entry {
        let pid: Int32
        let observer: AXObserver
        let appEl: AXUIElement
        let source: CFRunLoopSource
        let state: PidState
        let retainedState: Unmanaged<PidState>
        var activeUsers: Int = 0
        var lastUsedAt: Date = Date()

        init(pid: Int32, observer: AXObserver, appEl: AXUIElement, source: CFRunLoopSource, state: PidState, retainedState: Unmanaged<PidState>) {
            self.pid = pid
            self.observer = observer
            self.appEl = appEl
            self.source = source
            self.state = state
            self.retainedState = retainedState
        }
    }

    final class Handle {
        let pid: Int32
        let state: PidState
        private let lock = NSLock()
        private var released = false

        init(pid: Int32, state: PidState) {
            self.pid = pid
            self.state = state
        }

        func release() {
            lock.lock()
            let already = released
            released = true
            lock.unlock()
            if !already {
                DarwinAXObserverHub.shared.release(pid: pid)
            }
        }

        deinit { release() }
    }

    private let lock = NSLock()
    private var entries: [Int32: Entry] = [:]
    private let sweepQueue = DispatchQueue(label: "com.agibuild.agent-driver.ax-hub-sweep", qos: .utility)
    private var sweepScheduled = false
    private let idleEvictionSec: TimeInterval = 15.0

    private init() {}

    private static func isAlive(_ pid: Int32) -> Bool {
        guard pid > 1 else { return false }
        return Darwin.kill(pid, 0) == 0 || errno == EPERM
    }

    func acquire(pid: Int32) -> Handle? {
        guard pid > 0, AXIsProcessTrusted(), Self.isAlive(pid) else { return nil }
        lock.lock()
        if let existing = entries[pid] {
            existing.activeUsers += 1
            existing.lastUsedAt = Date()
            let st = existing.state
            lock.unlock()
            return Handle(pid: pid, state: st)
        }
        lock.unlock()

        // Create and attach outside `lock` so slow AX IPC never blocks other PIDs.
        let state = PidState()
        let retained = Unmanaged.passRetained(state)
        let cb: AXObserverCallback = { _, _, notification, refcon in
            guard let refcon = refcon else { return }
            let n = notification as String
            let isVal = (n == kAXValueChangedNotification || n == "AXSelectedTextChanged")
            Unmanaged<PidState>.fromOpaque(refcon).takeUnretainedValue().onEvent(isValueMutation: isVal)
        }
        var obsRef: AXObserver?
        guard AXObserverCreate(pid, cb, &obsRef) == .success, let obs = obsRef else {
            retained.release()
            return nil
        }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.25)
        for n in Self.standardNotifications {
            _ = AXObserverAddNotification(obs, appEl, n as CFString, retained.toOpaque())
        }
        let src = AXObserverGetRunLoopSource(obs)
        guard DarwinAXRunLoop.shared.addSource(src) else {
            for n in Self.standardNotifications {
                _ = AXObserverRemoveNotification(obs, appEl, n as CFString)
            }
            retained.release()
            return nil
        }

        let created = Entry(pid: pid, observer: obs, appEl: appEl, source: src, state: state, retainedState: retained)
        var loser: Entry? = nil
        var winnerState: PidState = state

        lock.lock()
        if let existing = entries[pid] {
            existing.activeUsers += 1
            existing.lastUsedAt = Date()
            winnerState = existing.state
            loser = created
        } else {
            created.activeUsers = 1
            created.lastUsedAt = Date()
            entries[pid] = created
            scheduleSweepLocked()
        }
        lock.unlock()

        if let dup = loser {
            Self.detach(dup)
        }
        return Handle(pid: pid, state: winnerState)
    }

    func release(pid: Int32) {
        lock.lock()
        if let entry = entries[pid] {
            entry.activeUsers = max(0, entry.activeUsers - 1)
            entry.lastUsedAt = Date()
        }
        lock.unlock()
    }

    private func scheduleSweepLocked() {
        guard !sweepScheduled else { return }
        sweepScheduled = true
        sweepQueue.asyncAfter(deadline: .now() + 10.0) { [weak self] in
            self?.runSweep()
        }
    }

    private func runSweep() {
        let now = Date()
        var toDetach: [Entry] = []
        lock.lock()
        sweepScheduled = false
        for (pid, entry) in entries {
            if entry.activeUsers == 0 && (!Self.isAlive(pid) || now.timeIntervalSince(entry.lastUsedAt) >= idleEvictionSec) {
                toDetach.append(entry)
            }
        }
        for entry in toDetach {
            entries.removeValue(forKey: entry.pid)
        }
        if !entries.isEmpty {
            scheduleSweepLocked()
        }
        lock.unlock()

        for entry in toDetach {
            Self.detach(entry)
        }
    }

    private static func detach(_ entry: Entry) {
        // Remove RunLoop source synchronously FIRST so no callback can fire after this line.
        DarwinAXRunLoop.shared.removeSource(entry.source)
        for n in standardNotifications {
            _ = AXObserverRemoveNotification(entry.observer, entry.appEl, n as CFString)
        }
        entry.retainedState.release()
    }
}

/// Lightweight event-driven cold-hydration helper backed by `DarwinAXObserverHub`.
public final class DarwinHydrationWaiter {
    private let handle: DarwinAXObserverHub.Handle
    private var lastSeenSeq: UInt64

    public init?(pid: Int32) {
        guard let h = DarwinAXObserverHub.shared.acquire(pid: pid) else { return nil }
        self.handle = h
        self.lastSeenSeq = h.state.snapshot().seq
    }

    public func waitForNextEvent(timeoutMs: Int) -> Bool {
        let clamped = max(10, timeoutMs)
        let cur = handle.state.snapshot().seq
        if cur != lastSeenSeq {
            lastSeenSeq = cur
            return true
        }
        let sem = DispatchSemaphore(value: 0)
        let wid = handle.state.addWaiter(sem)
        defer { handle.state.removeWaiter(wid) }
        if handle.state.snapshot().seq != lastSeenSeq {
            lastSeenSeq = handle.state.snapshot().seq
            return true
        }
        _ = sem.wait(timeout: .now() + .milliseconds(clamped))
        let after = handle.state.snapshot().seq
        if after != lastSeenSeq {
            lastSeenSeq = after
            return true
        }
        return false
    }

    public func finish() {
        handle.release()
    }

    deinit { finish() }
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

    private struct Attachment {
        let observer: AXObserver
        let appEl: AXUIElement
        let source: CFRunLoopSource
    }

    private struct HubBinding {
        let handle: DarwinAXObserverHub.Handle
        let baseSeq: UInt64
        let baseValueSeq: UInt64
    }

    private let state = State()
    private let notes: [String]
    private let valueMutationsOnly: Bool
    private var attachments: [Attachment] = []
    private var hubBindings: [HubBinding] = []
    private let retainedState: Unmanaged<State>?
    private let finishLock = NSLock()
    private var finished = false

    public init?(pid: Int32, additionalPids: [Int32] = [], notifications: [String]? = nil, valueMutationsOnly: Bool = false) {
        guard pid > 0, AXIsProcessTrusted() else { return nil }
        self.valueMutationsOnly = valueMutationsOnly

        var uniquePids: [Int32] = [pid]
        for extra in additionalPids where extra > 0 && !uniquePids.contains(extra) && uniquePids.count < 3 {
            uniquePids.append(extra)
        }

        // Fast zero-IPC path for standard post-action settle via persistent per-PID `DarwinAXObserverHub`.
        if notifications == nil {
            var bindings: [HubBinding] = []
            for targetPid in uniquePids {
                if let h = DarwinAXObserverHub.shared.acquire(pid: targetPid) {
                    let s = h.state.snapshot()
                    bindings.append(HubBinding(handle: h, baseSeq: s.seq, baseValueSeq: s.valueSeq))
                } else if targetPid == pid {
                    for b in bindings { b.handle.release() }
                    return nil
                }
            }
            self.notes = []
            self.hubBindings = bindings
            self.retainedState = nil
            return
        }

        let noteList = notifications ?? DarwinAXObserverHub.standardNotifications
        self.notes = noteList
        let retained = Unmanaged.passRetained(state)
        self.retainedState = retained

        let cb: AXObserverCallback = { _, _, _, refcon in
            guard let refcon = refcon else { return }
            Unmanaged<State>.fromOpaque(refcon).takeUnretainedValue().onEvent()
        }

        for targetPid in uniquePids {
            var obsRef: AXObserver?
            guard AXObserverCreate(targetPid, cb, &obsRef) == .success, let obs = obsRef else {
                if targetPid == pid {
                    finished = true
                    retained.release()
                    return nil
                }
                continue
            }
            let appElement = AXUIElementCreateApplication(targetPid)
            AXUIElementSetMessagingTimeout(appElement, 0.25)
            for n in noteList {
                _ = AXObserverAddNotification(obs, appElement, n as CFString, retained.toOpaque())
            }
            let src = AXObserverGetRunLoopSource(obs)
            if DarwinAXRunLoop.shared.addSource(src) {
                attachments.append(Attachment(observer: obs, appEl: appElement, source: src))
            } else {
                for n in noteList {
                    _ = AXObserverRemoveNotification(obs, appElement, n as CFString)
                }
                if targetPid == pid {
                    // Mark finished BEFORE returning nil so Swift's `deinit -> cancel()` never double-releases `retainedState`.
                    finished = true
                    for att in attachments {
                        DarwinAXRunLoop.shared.removeSource(att.source)
                        for n in noteList {
                            _ = AXObserverRemoveNotification(att.observer, att.appEl, n as CFString)
                        }
                    }
                    attachments.removeAll()
                    retained.release()
                    return nil
                }
            }
        }
    }

    deinit {
        cancel()
    }

    /// Longest wait for a *first* event before `exitEarlyIfQuiet` gives up; `nil` keeps the full cap
    /// (Chromium/Electron apply changes asynchronously and may stay silent for a while).
    public var noEventExitMs: Int? = nil

    /// Whether any observed notification arrived. Only meaningful for sessions created with explicit notifications.
    public var sawEvents: Bool { state.snapshot().count > 0 }

    public func wait(settleMs: Int, quietMs: Int = 40, anchorAtWaitStart: Bool = false) {
        waitCore(settleMs: settleMs, quietMs: quietMs, anchorAtWaitStart: anchorAtWaitStart, noEventLimitMs: nil)
    }

    public func wait(settleMs: Int, quietMs: Int, anchorAtWaitStart: Bool, exitEarlyIfQuiet: Bool) {
        waitCore(settleMs: settleMs, quietMs: quietMs, anchorAtWaitStart: anchorAtWaitStart, noEventLimitMs: exitEarlyIfQuiet ? noEventExitMs : nil)
    }

    private func waitCore(settleMs: Int, quietMs: Int, anchorAtWaitStart: Bool, noEventLimitMs: Int?) {
        defer { cancel() }
        let clamped = max(20, min(settleMs, 2000))
        let quietSec = Double(max(20, min(quietMs, clamped))) / 1000.0
        let waitStart = Date()
        let deadline = waitStart.addingTimeInterval(Double(clamped) / 1000.0)
        let firstEventDeadline = noEventLimitMs.map { min(deadline, waitStart.addingTimeInterval(Double($0) / 1000.0)) } ?? deadline

        if !hubBindings.isEmpty {
            let wakeSem = DispatchSemaphore(value: 0)
            var registrations: [(DarwinAXObserverHub.PidState, UInt64)] = []
            registrations.reserveCapacity(hubBindings.count)
            for b in hubBindings {
                registrations.append((b.handle.state, b.handle.state.addWaiter(wakeSem)))
            }
            defer {
                for (st, id) in registrations { st.removeWaiter(id) }
            }

            func hubStats() -> (hasEvents: Bool, latestAt: Date?) {
                var latest: Date? = nil
                var any = false
                for b in hubBindings {
                    let s = b.handle.state.snapshot()
                    if valueMutationsOnly {
                        if s.valueSeq != b.baseValueSeq {
                            any = true
                            if let t = s.lastValueEventAt, latest == nil || t > latest! {
                                latest = t
                            }
                        }
                    } else if s.seq != b.baseSeq {
                        any = true
                        if let t = s.lastEventAt, latest == nil || t > latest! {
                            latest = t
                        }
                    }
                }
                return (any, latest)
            }

            var hs = hubStats()
            while !hs.hasEvents && Date() < firstEventDeadline {
                let remMs = max(1, Int(firstEventDeadline.timeIntervalSinceNow * 1000.0))
                _ = wakeSem.wait(timeout: .now() + .milliseconds(remMs))
                hs = hubStats()
            }
            guard hs.hasEvents else { return }

            while Date() < deadline {
                hs = hubStats()
                guard let last = hs.latestAt else { break }
                let anchor = anchorAtWaitStart ? max(waitStart, last) : last
                let sinceAnchor = Date().timeIntervalSince(anchor)
                if sinceAnchor >= quietSec { break }
                let remainingQuiet = quietSec - sinceAnchor
                let remainingCap = deadline.timeIntervalSinceNow
                if remainingCap <= 0 { break }
                let waitMs = max(1, Int(min(remainingQuiet, remainingCap) * 1000.0))
                _ = wakeSem.wait(timeout: .now() + .milliseconds(waitMs))
            }
            return
        }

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
        let active = attachments
        attachments.removeAll()
        let hubs = hubBindings
        hubBindings.removeAll()
        finishLock.unlock()
        if alreadyFinished { return }

        for b in hubs {
            b.handle.release()
        }
        // Detach all RunLoop sources first so no callback can fire afterward, then remove notifications off-RunLoop.
        for att in active {
            DarwinAXRunLoop.shared.removeSource(att.source)
        }
        for att in active {
            for n in notes {
                _ = AXObserverRemoveNotification(att.observer, att.appEl, n as CFString)
            }
        }
        retainedState?.release()
    }
}

/// Single owner of event-driven macOS UI waiting (`AXObserver` + `kqueue` file watch) and bounded post-action settle.
public final class DarwinEventWaiter {
    public init() {}

    public func beginPostActionSettle(target: CanonicalTarget, additionalPids: [Int32] = []) -> PostActionSettleSession? {
        DarwinSettleSession(pid: target.pid, additionalPids: additionalPids)
    }

    public func beginHydrationWait(pid: Int32) -> DarwinHydrationWaiter? {
        DarwinHydrationWaiter(pid: pid)
    }

    public func waitPostActionSettle(target: CanonicalTarget, settleMs: Int, additionalPids: [Int32] = []) {
        let clamped = max(20, min(settleMs, 2000))
        if let session = DarwinSettleSession(pid: target.pid, additionalPids: additionalPids) {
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
        idleMs: Int? = nil,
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

        guard let hubHandle = DarwinAXObserverHub.shared.acquire(pid: target.pid) else {
            throw DriverError(.actionFailed, "Failed to attach AXObserver for pid \(target.pid).")
        }
        defer { hubHandle.release() }

        let baseSeq = hubHandle.state.snapshot().seq
        let wakeSem = DispatchSemaphore(value: 0)
        let waiterId = hubHandle.state.addWaiter(wakeSem)
        defer { hubHandle.state.removeWaiter(waiterId) }

        let idleQuietMs = max(100, min(idleMs ?? (stallMs > 0 ? min(stallMs, 500) : 500), 30000))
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
            _ = wakeSem.wait(timeout: .now() + .milliseconds(100))

            let snap = hubHandle.state.snapshot()
            let count = Int(snap.seq &- baseSeq)
            let lastAt = (count > 0 ? (snap.lastEventAt ?? start) : start)
            let idleSinceLastMs = max(0, Int(Date().timeIntervalSince(lastAt) * 1000))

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
