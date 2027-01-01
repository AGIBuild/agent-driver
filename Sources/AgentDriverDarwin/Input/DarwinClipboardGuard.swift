import AgentDriverCore
import AppKit
import Foundation

/// Single owner of bounded macOS pasteboard snapshots (8 MiB / 500ms / skip promised types / fail-closed)
/// and concurrent-modification-safe restoration (v1.3 §4.5).
public final class DarwinClipboardGuard {
    public struct Snapshot {
        fileprivate let items: [[(NSPasteboard.PasteboardType, Data)]]
    }

    private let maxTotalBytes: Int
    private let maxDurationSec: TimeInterval

    public init(maxTotalBytes: Int = 8 * 1024 * 1024, maxDurationSec: TimeInterval = 0.5) {
        self.maxTotalBytes = maxTotalBytes
        self.maxDurationSec = maxDurationSec
    }

    public func capture(from pb: NSPasteboard = .general) throws -> Snapshot {
        let deadline = Date().addingTimeInterval(maxDurationSec)
        var totalBytes = 0
        var saved: [[(NSPasteboard.PasteboardType, Data)]] = []

        guard let items = pb.pasteboardItems else { return Snapshot(items: []) }
        for item in items {
            if Date() > deadline {
                throw DriverError(
                    .actionFailed,
                    "Clipboard snapshot exceeded \(Int(maxDurationSec * 1000))ms time budget (likely large/remote pasteboard data).",
                    hint: "Use --op type instead of paste, or clear oversized clipboard items.",
                    data: ["reason": "clipboard_snapshot_timeout"]
                )
            }
            var pairs: [(NSPasteboard.PasteboardType, Data)] = []
            var sawPromisedType = false
            for ptype in item.types {
                if Date() > deadline {
                    throw DriverError(
                        .actionFailed,
                        "Clipboard snapshot exceeded \(Int(maxDurationSec * 1000))ms time budget (likely large/remote pasteboard data).",
                        hint: "Use --op type instead of paste, or clear oversized clipboard items.",
                        data: ["reason": "clipboard_snapshot_timeout"]
                    )
                }
                let rawName = ptype.rawValue
                if rawName.contains("promise") || rawName.contains("Promise") || rawName.contains("NSFilesPromisePboardType") {
                    sawPromisedType = true
                    continue
                }
                if let data = item.data(forType: ptype) {
                    totalBytes += data.count
                    if totalBytes > maxTotalBytes {
                        throw DriverError(
                            .actionFailed,
                            "Clipboard content exceeds \(maxTotalBytes / (1024 * 1024)) MiB snapshot cap; refused to overwrite user clipboard.",
                            hint: "Use --op type instead of paste so user clipboard remains untouched.",
                            data: ["reason": "clipboard_snapshot_cap_exceeded"]
                        )
                    }
                    pairs.append((ptype, data))
                }
            }
            if sawPromisedType && pairs.isEmpty {
                throw DriverError(
                    .actionFailed,
                    "Clipboard holds promised-only data that cannot be safely snapshotted without loss; refused to overwrite user clipboard.",
                    hint: "Use --op type instead of paste so user clipboard remains untouched.",
                    data: ["reason": "clipboard_promised_data"]
                )
            }
            if !pairs.isEmpty { saved.append(pairs) }
        }
        return Snapshot(items: saved)
    }

    public func writeTemporaryText(_ text: String, to pb: NSPasteboard = .general) -> Int {
        pb.clearContents()
        pb.setString(text, forType: .string)
        return pb.changeCount
    }

    public func restore(_ snapshot: Snapshot, expectedChangeCount: Int, to pb: NSPasteboard = .general) -> Bool {
        if pb.changeCount != expectedChangeCount { return false }
        pb.clearContents()
        if snapshot.items.isEmpty { return true }
        let pbItems: [NSPasteboardItem] = snapshot.items.map { pairs in
            let item = NSPasteboardItem()
            for (t, d) in pairs { item.setData(d, forType: t) }
            return item
        }
        return pb.writeObjects(pbItems)
    }
}
