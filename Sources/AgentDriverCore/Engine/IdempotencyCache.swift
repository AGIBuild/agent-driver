import Foundation

/// 60-second in-memory idempotency cache for mutating RPCs with atomic in-flight reservation (v1.3 §4.2).
public final class IdempotencyCache {
    public enum ReservationResult {
        case hit([String: Any])
        case reserved
    }

    private struct Entry {
        let expiresAt: Date
        let fingerprint: String
        let response: [String: Any]
    }
    private let lock = NSLock()
    private var store: [String: Entry] = [:]
    private var inFlight: [String: String] = [:] // key -> fingerprint

    public init() {}

    public func lookup(key: String, fingerprint: String) throws -> [String: Any]? {
        lock.lock()
        defer { lock.unlock() }
        pruneExpiredLocked()
        if let activeFp = inFlight[key] {
            if activeFp != fingerprint {
                throw DriverError(
                    .config,
                    "Idempotency key '\(key)' was reused with different request parameters.",
                    hint: "Generate a fresh idempotency_key for distinct mutations."
                )
            }
            throw DriverError(
                .busy,
                "Request with idempotency_key '\(key)' is currently in flight.",
                hint: "Wait briefly and retry with the same idempotency_key to receive the cached result.",
                data: ["retry_after_ms": 200]
            )
        }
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

    /// Atomically returns a cached response or reserves `key` as in-flight to prevent concurrent duplicate execution.
    public func lookupOrReserve(key: String, fingerprint: String) throws -> ReservationResult {
        lock.lock()
        defer { lock.unlock() }
        pruneExpiredLocked()
        if let activeFp = inFlight[key] {
            if activeFp != fingerprint {
                throw DriverError(
                    .config,
                    "Idempotency key '\(key)' was reused with different request parameters.",
                    hint: "Generate a fresh idempotency_key for distinct mutations."
                )
            }
            throw DriverError(
                .busy,
                "Request with idempotency_key '\(key)' is currently in flight.",
                hint: "Wait briefly and retry with the same idempotency_key to receive the cached result.",
                data: ["retry_after_ms": 200]
            )
        }
        if let e = store[key] {
            if e.fingerprint != fingerprint {
                throw DriverError(
                    .config,
                    "Idempotency key '\(key)' was reused with different request parameters.",
                    hint: "Generate a fresh idempotency_key for distinct mutations."
                )
            }
            return .hit(e.response)
        }
        inFlight[key] = fingerprint
        return .reserved
    }

    public func put(key: String, fingerprint: String, response: [String: Any], ttlSec: TimeInterval = 60.0) {
        lock.lock()
        defer { lock.unlock() }
        pruneExpiredLocked()
        inFlight.removeValue(forKey: key)
        store[key] = Entry(expiresAt: Date().addingTimeInterval(ttlSec), fingerprint: fingerprint, response: response)
    }

    public func release(key: String) {
        lock.lock()
        defer { lock.unlock() }
        inFlight.removeValue(forKey: key)
    }

    private func pruneExpiredLocked() {
        let now = Date()
        store = store.filter { $0.value.expiresAt > now }
    }
}
