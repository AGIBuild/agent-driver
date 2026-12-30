import AgentDriverCore
import ApplicationServices
import Darwin
import Foundation

/// Single owner of event-driven macOS UI waiting (`AXObserver` + `kqueue` file watch) and bounded post-action settle.
public final class DarwinEventWaiter {
    public init() {}

    public func waitPostActionSettle(target: CanonicalTarget, settleMs: Int) {
        let clamped = max(20, min(settleMs, 2000))
        let sem = DispatchSemaphore(value: 0)
        let box = Unmanaged.passRetained(sem)
        var observer: AXObserver?
        let cb: AXObserverCallback = { _, _, _, refcon in
            guard let refcon = refcon else { return }
            Unmanaged<DispatchSemaphore>.fromOpaque(refcon).takeUnretainedValue().signal()
        }
        if AXObserverCreate(target.pid, cb, &observer) == .success, let obs = observer {
            let appEl = AXUIElementCreateApplication(target.pid)
            let notes = [kAXLayoutChangedNotification, kAXValueChangedNotification, kAXFocusedUIElementChangedNotification, kAXTitleChangedNotification]
            for n in notes { _ = AXObserverAddNotification(obs, appEl, n as CFString, box.toOpaque()) }
            let src = AXObserverGetRunLoopSource(obs)
            let runLoopDone = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                CFRunLoopAddSource(CFRunLoopGetCurrent(), src, .defaultMode)
                CFRunLoopRunInMode(.defaultMode, Double(clamped) / 1000.0, false)
                CFRunLoopRemoveSource(CFRunLoopGetCurrent(), src, .defaultMode)
                runLoopDone.signal()
            }
            _ = sem.wait(timeout: .now() + .milliseconds(clamped))
            Thread.sleep(forTimeInterval: 0.06)
            _ = runLoopDone.wait(timeout: .now() + .milliseconds(clamped + 100))
            box.release()
        } else {
            box.release()
            Thread.sleep(forTimeInterval: Double(clamped) / 1000.0)
        }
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
        guard AXIsProcessTrusted() else {
            throw DriverError(.permission, "Accessibility permission is not granted for AgentDriver.app.", hint: "Run: agent-driver grant --wait-sec 120")
        }
        let start = Date()
        let deadline = start.addingTimeInterval(Double(max(100, timeoutMs)) / 1000.0)

        if let wf = watchFile, !wf.isEmpty {
            let expanded = (wf as NSString).expandingTildeInPath
            let fd = Darwin.open(expanded, O_EVTONLY)
            if fd >= 0 {
                defer { Darwin.close(fd) }
                let changed = DispatchSemaphore(value: 0)
                let src = DispatchSource.makeFileSystemObjectSource(
                    fileDescriptor: fd,
                    eventMask: [.write, .extend, .rename, .attrib],
                    queue: DispatchQueue.global(qos: .userInitiated)
                )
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
        }

        let lock = NSLock()
        var eventsSeen = 0
        var lastEventAt = start
        let wakeSem = DispatchSemaphore(value: 0)

        final class CallbackCtx {
            let onEvent: () -> Void
            init(_ onEvent: @escaping () -> Void) { self.onEvent = onEvent }
        }
        let ctx = CallbackCtx {
            lock.lock(); eventsSeen += 1; lastEventAt = Date(); lock.unlock()
            wakeSem.signal()
        }
        let retainedCtx = Unmanaged.passRetained(ctx)
        defer { retainedCtx.release() }

        var observer: AXObserver?
        let cb: AXObserverCallback = { _, _, _, refcon in
            guard let refcon = refcon else { return }
            Unmanaged<CallbackCtx>.fromOpaque(refcon).takeUnretainedValue().onEvent()
        }
        guard AXObserverCreate(target.pid, cb, &observer) == .success, let obs = observer else {
            throw DriverError(.actionFailed, "Failed to create AXObserver for pid \(target.pid).")
        }

        let appEl = AXUIElementCreateApplication(target.pid)
        for n in [kAXValueChangedNotification, kAXLayoutChangedNotification, kAXUIElementDestroyedNotification, kAXWindowCreatedNotification, kAXFocusedUIElementChangedNotification, kAXTitleChangedNotification] {
            _ = AXObserverAddNotification(obs, appEl, n as CFString, retainedCtx.toOpaque())
        }

        let runLoopStop = DispatchSemaphore(value: 0)
        var workerRunLoop: CFRunLoop? = nil
        let rlReady = DispatchSemaphore(value: 0)
        let src = AXObserverGetRunLoopSource(obs)

        DispatchQueue.global(qos: .userInitiated).async {
            let rl = CFRunLoopGetCurrent()
            workerRunLoop = rl
            CFRunLoopAddSource(rl, src, .defaultMode)
            rlReady.signal()
            CFRunLoopRun()
            CFRunLoopRemoveSource(rl, src, .defaultMode)
            runLoopStop.signal()
        }
        _ = rlReady.wait(timeout: .now() + .seconds(1))
        defer {
            if let rl = workerRunLoop { CFRunLoopStop(rl) }
            _ = runLoopStop.wait(timeout: .now() + .seconds(1))
        }

        while Date() < deadline {
            if cancelFlag() {
                throw DriverError(.actionFailed, "Wait cancelled by kill_switch or daemon shutdown.")
            }
            _ = wakeSem.wait(timeout: .now() + .milliseconds(100))

            lock.lock()
            let count = eventsSeen
            let idleSinceLastMs = Int(Date().timeIntervalSince(lastEventAt) * 1000)
            lock.unlock()

            if until == "ax_change" && count > 0 {
                return WaitResult(matched: true, until: "ax_change", elapsedMs: Int(Date().timeIntervalSince(start) * 1000), eventsSeen: count, lastActivityAt: JsonCodec.isoNow())
            }
            if until == "idle" && count > 0 && idleSinceLastMs >= min(stallMs, 500) {
                return WaitResult(matched: true, until: "ax_idle", elapsedMs: Int(Date().timeIntervalSince(start) * 1000), eventsSeen: count, lastActivityAt: JsonCodec.isoNow())
            }
            if let needle = textNeedle, !needle.isEmpty, textCheck() {
                return WaitResult(matched: true, until: "text_matched", elapsedMs: Int(Date().timeIntervalSince(start) * 1000), eventsSeen: count, lastActivityAt: JsonCodec.isoNow())
            }
            if until != "ax_change" && stallMs > 0 && idleSinceLastMs >= stallMs {
                throw DriverError(.stalled, "No UI progress detected for \(idleSinceLastMs)ms (stall_ms=\(stallMs)).", hint: "Inspect current state with 'agent-driver snapshot'.")
            }
        }

        throw DriverError(.timeout, "Wait condition '\(until)' timed out after \(timeoutMs)ms.", hint: "Inspect window state with 'agent-driver snapshot'.")
    }
}
