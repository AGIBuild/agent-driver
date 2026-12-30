import Foundation

/// 60-second in-memory idempotency cache for mutating RPCs (v1.3 §4.2).
public final class IdempotencyCache {
    private struct Entry {
        let expiresAt: Date
        let fingerprint: String
        let response: [String: Any]
    }
    private let lock = NSLock()
    private var store: [String: Entry] = [:]

    public init() {}

    public func lookup(key: String, fingerprint: String) throws -> [String: Any]? {
        lock.lock()
        defer { lock.unlock() }
        pruneExpiredLocked()
        guard let e = store[key] else { return nil }
        if e.fingerprint != fingerprint {
            throw DriverError(
                .config,
                "Idempotency key '\(key)' was reused with different request parameters.",
                hint: "Generate a fresh idempotency_key for distinct mutations."
            )
        }
        return e.response
    }

    public func put(key: String, fingerprint: String, response: [String: Any], ttlSec: TimeInterval = 60.0) {
        lock.lock()
        defer { lock.unlock() }
        pruneExpiredLocked()
        store[key] = Entry(expiresAt: Date().addingTimeInterval(ttlSec), fingerprint: fingerprint, response: response)
    }

    private func pruneExpiredLocked() {
        let now = Date()
        store = store.filter { $0.value.expiresAt > now }
    }
}
