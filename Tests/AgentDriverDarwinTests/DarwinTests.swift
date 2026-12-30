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
        XCTAssertThrowsError(try DarwinVisionService.validateOutputPath("/Users/Shared/evil.png", format: "png"))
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
