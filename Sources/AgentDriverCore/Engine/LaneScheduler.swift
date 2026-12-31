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
    private var windowQueues: [String: DispatchQueue] = [:]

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
        let q = queueForWindow(pid: pid, windowId: windowId)
        return try q.sync(execute: body)
    }

    public func removeWindow(pid: Int32, windowId: Int) {
        let key = "\(pid):\(windowId)"
        winQueueLock.lock()
        windowQueues.removeValue(forKey: key)
        winQueueLock.unlock()
    }

    public func pruneDeadProcesses(isAlive: (Int32) -> Bool) {
        winQueueLock.lock()
        windowQueues = windowQueues.filter { key, _ in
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

    private func queueForWindow(pid: Int32, windowId: Int) -> DispatchQueue {
        let key = "\(pid):\(windowId)"
        winQueueLock.lock()
        defer { winQueueLock.unlock() }
        if let existing = windowQueues[key] { return existing }
        let created = DispatchQueue(label: "com.agibuild.agent-driver.win.\(key)", qos: .userInitiated)
        windowQueues[key] = created
        return created
    }
}
