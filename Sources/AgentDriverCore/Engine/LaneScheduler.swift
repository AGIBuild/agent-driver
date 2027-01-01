import Foundation

/// Owns the 3-Lane Daemon concurrency model (v1.3 §3.1):
/// 1. Out-of-Band Control Lane (never blocked by AX or focus work)
/// 2. Global Serial DesktopFocusClipboardLane (bounded mutex returning `busy`)
/// 3. Per-Window Serial AX Queue (different windows execute concurrently)
public final class LaneScheduler {
    public let controlQueue = DispatchQueue(
        label: "com.agibuild.agent-driver.control",
        qos: .userInteractive,
        attributes: .concurrent
    )
    public let connectionQueue = DispatchQueue(
        label: "com.agibuild.agent-driver.conn",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private let focusClipboardSem = DispatchSemaphore(value: 1)
    private let winQueueLock = NSLock()
    private var windowQueues: [String: WindowLane] = [:]

    private struct WindowLane {
        let queue: DispatchQueue
        var users = 0
        var retired = false
    }

    public init() {}

    public func withFocusClipboardLane<T>(timeoutMs: Int = 3000, _ body: () throws -> T) throws -> T {
        let res = focusClipboardSem.wait(timeout: .now() + .milliseconds(timeoutMs))
        guard res == .success else {
            throw DriverError(
                .busy,
                "Desktop focus/clipboard lane is busy with another operation.",
                hint: "Retry shortly once the concurrent focus or paste operation completes.",
                data: ["retry_after_ms": 500]
            )
        }
        defer { focusClipboardSem.signal() }
        return try body()
    }

    public func withWindowQueue<T>(pid: Int32, windowId: Int, _ body: () throws -> T) throws -> T {
        let key = "\(pid):\(windowId)"
        let q = acquireLane(key)
        defer { releaseLane(key) }
        return try q.sync(execute: body)
    }

    /// Retires the window's queue. It is only dropped once no caller is running on or waiting for it,
    /// so later callers can never get a second queue that runs concurrently.
    public func removeWindow(pid: Int32, windowId: Int) {
        let key = "\(pid):\(windowId)"
        winQueueLock.lock()
        defer { winQueueLock.unlock() }
        guard var lane = windowQueues[key] else { return }
        if lane.users == 0 {
            windowQueues.removeValue(forKey: key)
        } else {
            lane.retired = true
            windowQueues[key] = lane
        }
    }

    public func pruneDeadProcesses(isAlive: (Int32) -> Bool) {
        winQueueLock.lock()
        windowQueues = windowQueues.filter { key, lane in
            if lane.users > 0 { return true }
            guard let pidStr = key.split(separator: ":").first, let pid = Int32(pidStr) else { return false }
            return isAlive(pid)
        }
        winQueueLock.unlock()
    }

    public var trackedQueueCount: Int {
        winQueueLock.lock()
        defer { winQueueLock.unlock() }
        return windowQueues.count
    }

    private func acquireLane(_ key: String) -> DispatchQueue {
        winQueueLock.lock()
        defer { winQueueLock.unlock() }
        var lane = windowQueues[key] ?? WindowLane(queue: DispatchQueue(label: "com.agibuild.agent-driver.win.\(key)", qos: .userInitiated))
        lane.users += 1
        windowQueues[key] = lane
        return lane.queue
    }

    private func releaseLane(_ key: String) {
        winQueueLock.lock()
        defer { winQueueLock.unlock() }
        guard var lane = windowQueues[key] else { return }
        lane.users -= 1
        if lane.users == 0 && lane.retired {
            windowQueues.removeValue(forKey: key)
        } else {
            windowQueues[key] = lane
        }
    }
}
