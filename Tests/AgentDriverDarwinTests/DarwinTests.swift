import AgentDriverCore
import AgentDriverDarwin
import AppKit
import XCTest

final class DarwinTests: XCTestCase {

    func testDarwinInputKeyCodeMapping() {
        XCTAssertEqual(DarwinInput.keyCodeFor("return"), 36)
        XCTAssertEqual(DarwinInput.keyCodeFor("escape"), 53)
        XCTAssertEqual(DarwinInput.keyCodeFor("tab"), 48)
        XCTAssertEqual(DarwinInput.keyCodeFor("v"), 9)
        XCTAssertEqual(DarwinInput.keyCodeFor("f12"), 111)
        XCTAssertNil(DarwinInput.keyCodeFor("nonexistent_key_xyz"))
    }

    func testUtf16ChunksPreservesEmojiSurrogatePairs() {
        // 19 ASCII chars + 2-unit emoji "🌍" places the surrogate pair directly across the 20-unit boundary
        let line = String(repeating: "a", count: 19) + "🌍你好✨"
        let chunks = DarwinInput.utf16Chunks(line, maxUnits: 20)
        XCTAssertEqual(chunks.count, 2)
        for chunk in chunks {
            if let last = chunk.last {
                XCTAssertFalse((0xD800...0xDBFF).contains(last), "Chunk must never end on a lone high surrogate")
            }
        }
        let rebuilt = chunks.map { String(utf16CodeUnits: $0, count: $0.count) }.joined()
        XCTAssertEqual(rebuilt, line)
    }

    func testSubroleLabelFallbackForWindowChrome() {
        XCTAssertEqual(DarwinAXHelpers.subroleLabel(for: "AXCloseButton"), "close")
        XCTAssertEqual(DarwinAXHelpers.subroleLabel(for: "AXMinimizeButton"), "minimize")
        XCTAssertEqual(DarwinAXHelpers.subroleLabel(for: "AXFullScreenButton"), "fullscreen")
        XCTAssertEqual(DarwinAXHelpers.subroleLabel(for: "AXZoomButton"), "zoom")
        XCTAssertEqual(DarwinAXHelpers.subroleLabel(for: "AXUnknown"), "")
    }

    func testOcclusionIgnoresNonNormalLayersLikeDockAndChecksPoint() {
        let ax = DarwinAXHelpers()
        let dockOverlay: [String: Any] = [
            kCGWindowNumber as String: 10,
            kCGWindowLayer as String: 20,
            kCGWindowAlpha as String: 1.0,
            kCGWindowOwnerName as String: "Dock",
            kCGWindowBounds as String: ["X": 0, "Y": 0, "Width": 1512, "Height": 982]
        ]
        let normalCover: [String: Any] = [
            kCGWindowNumber as String: 20,
            kCGWindowLayer as String: 0,
            kCGWindowAlpha as String: 1.0,
            kCGWindowOwnerName as String: "Code",
            kCGWindowBounds as String: ["X": 0, "Y": 0, "Width": 500, "Height": 500]
        ]
        let targetWin: [String: Any] = [
            kCGWindowNumber as String: 30,
            kCGWindowLayer as String: 0,
            kCGWindowAlpha as String: 1.0,
            kCGWindowOwnerName as String: "TextEdit",
            kCGWindowBounds as String: ["X": 0, "Y": 0, "Width": 1000, "Height": 500]
        ]
        let targetRect = RectDTO(x: 0, y: 0, w: 1000, h: 500)

        // Dock overlay alone (layer 20) must NOT report false occlusion
        let dockOnly = ax.computeOcclusion(windowId: 30, targetRect: targetRect, cgList: [dockOverlay, targetWin])
        XCTAssertEqual(dockOnly.ratio, 0.0)
        XCTAssertTrue(dockOnly.occludedBy.isEmpty)
        XCTAssertFalse(ax.isPointOccluded(point: CGPoint(x: 100, y: 100), targetWindowId: 30, cgList: [dockOverlay, targetWin]).occluded)

        // Normal layer-0 window covering left half -> 0.5 occlusion; left point occluded, right point unoccluded
        let mixed = [dockOverlay, normalCover, targetWin]
        let halfOcc = ax.computeOcclusion(windowId: 30, targetRect: targetRect, cgList: mixed)
        XCTAssertEqual(halfOcc.ratio, 0.5, accuracy: 0.05)
        XCTAssertEqual(halfOcc.occludedBy, ["Code"])

        let leftPt = ax.isPointOccluded(point: CGPoint(x: 100, y: 100), targetWindowId: 30, cgList: mixed)
        XCTAssertTrue(leftPt.occluded)
        XCTAssertEqual(leftPt.occludedBy, "Code")
        XCTAssertFalse(ax.isPointOccluded(point: CGPoint(x: 750, y: 100), targetWindowId: 30, cgList: mixed).occluded)

        // Out-of-bounds click must fail closed even when targetWin is frontmost (prevents self-control bypass)
        XCTAssertEqual(ax.checkPointForWindow(point: CGPoint(x: 1200, y: 100), targetWindowId: 30, cgList: [targetWin]), .outOfBounds(windowBounds: targetRect))
        // Missing/off-screen targetWindowId must fail closed
        XCTAssertEqual(ax.checkPointForWindow(point: CGPoint(x: 100, y: 100), targetWindowId: 999, cgList: [targetWin]), .offScreen)
    }

    func testCleanLabelAndGenericElectronDetection() {
        XCTAssertEqual(DarwinAXHelpers.cleanLabel("\u{00A0}  \u{00A0}\n"), "")
        XCTAssertEqual(DarwinAXHelpers.cleanLabel("  Save \u{00A0}"), "Save")
        XCTAssertTrue(DarwinAXHelpers.isLikelyChromiumOrElectron(appPath: "", bundleId: "com.todesktop.230313mzl4w4u92"))
        XCTAssertFalse(DarwinAXHelpers.isLikelyChromiumOrElectron(appPath: "/System/Applications/TextEdit.app", bundleId: "com.apple.TextEdit"))
    }

    func testVisionOutputPathRejectsTraversalAndOutsideRoots() throws {
        // Default nil path creates a randomized file inside capturesDirURL
        let autoPath = try DarwinVisionService.validateOutputPath(nil, format: "png")
        XCTAssertTrue(autoPath.path.hasPrefix(BuildInfo.capturesDirURL.standardizedFileURL.path + "/"))
        XCTAssertTrue(autoPath.path.hasSuffix(".png"))

        // Allowed /tmp path passes
        let tmpPath = try DarwinVisionService.validateOutputPath("/tmp/agent-driver-test.jpg", format: "jpeg")
        XCTAssertTrue(tmpPath.path.hasSuffix("agent-driver-test.jpg"))

        // Path traversal rejected
        XCTAssertThrowsError(try DarwinVisionService.validateOutputPath("/tmp/../etc/passwd", format: "png"))
        // Null byte rejected
        XCTAssertThrowsError(try DarwinVisionService.validateOutputPath("/tmp/a\0b.png", format: "png"))
        // Outside allowlist rejected
        XCTAssertThrowsError(try DarwinVisionService.validateOutputPath("/Users/Shared/evil.png", format: "png", createCapturesDir: false))
        // Unsupported format rejected
        XCTAssertThrowsError(try DarwinVisionService.validateOutputPath("/tmp/test.bmp", format: "bmp", createCapturesDir: false))
        // Symlink escape outside /tmp rejected even when leaf file does not exist yet
        let linkPath = "/tmp/agent-driver-symlink-test-\(UUID().uuidString)"
        try FileManager.default.createSymbolicLink(atPath: linkPath, withDestinationPath: "/etc")
        defer { try? FileManager.default.removeItem(atPath: linkPath) }
        XCTAssertThrowsError(try DarwinVisionService.validateOutputPath("\(linkPath)/escaped.png", format: "png", createCapturesDir: false)) { err in
            XCTAssertEqual((err as? DriverError)?.errorClass, .config)
        }
        // Dangling symlink escape rejected via lstat/readlink
        let danglingPath = "/tmp/agent-driver-dangling-\(UUID().uuidString).png"
        try FileManager.default.createSymbolicLink(atPath: danglingPath, withDestinationPath: "/etc/nonexistent-target-xyz.png")
        defer { try? FileManager.default.removeItem(atPath: danglingPath) }
        XCTAssertThrowsError(try DarwinVisionService.validateOutputPath(danglingPath, format: "png", createCapturesDir: false)) { err in
            XCTAssertEqual((err as? DriverError)?.errorClass, .config)
        }
        // Bare allowed root directory itself rejected as output file
        XCTAssertThrowsError(try DarwinVisionService.validateOutputPath("/tmp", format: "png", createCapturesDir: false)) { err in
            XCTAssertEqual((err as? DriverError)?.errorClass, .config)
        }
    }

    func testKqueueFileWaitWakesOnAtomicSave() throws {
        let path = "/tmp/agent-driver-atomic-wait-\(UUID().uuidString).txt"
        let url = URL(fileURLWithPath: path)
        try Data("v1".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(120)) {
            // Atomic save replaces file via rename-over-target (NOTE_DELETE on original vnode)
            try? Data("v2-atomic".utf8).write(to: url, options: .atomic)
        }

        let waiter = DarwinEventWaiter()
        let synthetic = CanonicalTarget(bundleId: "", name: "", appPath: "", pid: 0)
        let res = try waiter.waitForEvent(
            target: synthetic,
            until: "file_change",
            timeoutMs: 2000,
            stallMs: 1000,
            watchFile: path,
            textNeedle: nil,
            textCheck: { false },
            cancelFlag: { false }
        )
        XCTAssertTrue(res.matched)
        XCTAssertEqual(res.until, "kqueue_file_changed")
        XCTAssertLessThan(res.elapsedMs, 1500)
    }

    func testClipboardGuardRestoresPrivatePasteboardAndRespectsConcurrentChange() throws {
        let pbName = NSPasteboard.Name("com.agibuild.agent-driver.test.\(UUID().uuidString)")
        let pb = NSPasteboard(name: pbName)
        defer { pb.releaseGlobally() }

        pb.clearContents()
        pb.setString("original-secret-value-123", forType: .string)

        let guardObj = DarwinClipboardGuard()
        let snap = try guardObj.capture(from: pb)

        // Mutate pasteboard as paste operation would
        let expectedCount = guardObj.writeTemporaryText("transient-pasted-text", to: pb)
        XCTAssertEqual(pb.string(forType: .string), "transient-pasted-text")

        // Restore must bring back exact original bytes when changeCount matches
        XCTAssertTrue(guardObj.restore(snap, expectedChangeCount: expectedCount, to: pb))
        XCTAssertEqual(pb.string(forType: .string), "original-secret-value-123")

        // Concurrent user copy must NOT be clobbered
        let count2 = guardObj.writeTemporaryText("transient-2", to: pb)
        pb.clearContents()
        pb.setString("user-copied-concurrently", forType: .string)
        XCTAssertFalse(guardObj.restore(snap, expectedChangeCount: count2, to: pb))
        XCTAssertEqual(pb.string(forType: .string), "user-copied-concurrently")
    }
}
