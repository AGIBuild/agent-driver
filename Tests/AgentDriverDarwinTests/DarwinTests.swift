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

    func testCoordSpaceResolutionModifiersAndPolylineInterpolation() throws {
        let wb = RectDTO(x: 100, y: -1050, w: 1000, h: 800)

        let screenPt = try DarwinInput.resolveScreenPoint(x: 250, y: -400, coordSpace: "screen", windowBounds: wb)
        XCTAssertEqual(screenPt, CGPoint(x: 250, y: -400))

        let winPt = try DarwinInput.resolveScreenPoint(x: 50, y: 120, coordSpace: "window", windowBounds: wb)
        XCTAssertEqual(winPt, CGPoint(x: 150, y: -930))

        let normPt = try DarwinInput.resolveScreenPoint(x: 0.5, y: 0.5, coordSpace: "normalized", windowBounds: wb)
        XCTAssertEqual(normPt.x, 100 + 0.5 * 999, accuracy: 0.01)
        XCTAssertEqual(normPt.y, -1050 + 0.5 * 799, accuracy: 0.01)

        // Out-of-range normalized & non-finite coords must fail closed with config
        XCTAssertThrowsError(try DarwinInput.resolveScreenPoint(x: 1.2, y: 0.5, coordSpace: "normalized", windowBounds: wb))
        XCTAssertThrowsError(try DarwinInput.resolveScreenPoint(x: .nan, y: 10, coordSpace: "screen", windowBounds: wb))

        let mods = try DarwinInput.parseModifiers("cmd,shift")
        XCTAssertTrue(mods.contains(.maskCommand))
        XCTAssertTrue(mods.contains(.maskShift))
        XCTAssertThrowsError(try DarwinInput.parseModifiers("hyper"))

        XCTAssertEqual(try DarwinInput.parseMouseButton("right"), .right)
        XCTAssertEqual(try DarwinInput.parseMouseButton("center"), .center)
        XCTAssertThrowsError(try DarwinInput.parseMouseButton("thumb"))

        let poly = DarwinInput.interpolatePolyline([CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 0), CGPoint(x: 100, y: 100)], stepsPerSegment: 4)
        XCTAssertEqual(poly.count, 9)
        XCTAssertEqual(poly[2], CGPoint(x: 50, y: 0))
        XCTAssertEqual(poly.last, CGPoint(x: 100, y: 100))

        // Adaptive interpolation: long sparse segment auto-subdivides; short dense segment stays 1 step
        let adaptiveSparse = DarwinInput.interpolatePolylineAdaptive([CGPoint(x: 0, y: 0), CGPoint(x: 240, y: 0)], explicitSteps: nil)
        XCTAssertEqual(adaptiveSparse.count, 11)
        let adaptiveDense = DarwinInput.interpolatePolylineAdaptive([CGPoint(x: 0, y: 0), CGPoint(x: 5, y: 0)], explicitSteps: nil)
        XCTAssertEqual(adaptiveDense.count, 2)
    }

    func testAxBlindDetectionDistinguishesChromeOnlyFromContentTrees() {
        let target = CanonicalTarget(bundleId: "com.openai.codex", name: "ChatGPT", appPath: "", pid: 1, windowId: 10, windowTitle: "ChatGPT")
        let chromeOnlyRoot = SemanticNode(
            stableKey: "win", rawRole: "AXWindow", shortRole: "win", label: "ChatGPT", isContainer: true,
            children: [
                SemanticNode(stableKey: "c1", rawRole: "AXButton", shortRole: "btn", label: "close", isActionable: true),
                SemanticNode(stableKey: "c2", rawRole: "AXButton", shortRole: "btn", label: "minimize", isActionable: true),
                SemanticNode(stableKey: "c3", rawRole: "AXButton", shortRole: "btn", label: "fullscreen", isActionable: true)
            ]
        )
        let blindCap = RawTreeCapture(target: target, windowState: "normal", root: chromeOnlyRoot, visitedNodes: 10, truncatedByBudget: false)
        XCTAssertTrue(DarwinAXHelpers.isLikelyAxBlind(blindCap))

        let richRoot = SemanticNode(
            stableKey: "win", rawRole: "AXWindow", shortRole: "win", label: "ChatGPT", isContainer: true,
            children: [
                SemanticNode(stableKey: "c1", rawRole: "AXButton", shortRole: "btn", label: "close", isActionable: true),
                SemanticNode(stableKey: "ta1", rawRole: "AXTextArea", shortRole: "ta", label: "Work with Codex", value: "", isActionable: true)
            ]
        )
        let richCap = RawTreeCapture(target: target, windowState: "normal", root: richRoot, visitedNodes: 12, truncatedByBudget: false)
        XCTAssertFalse(DarwinAXHelpers.isLikelyAxBlind(richCap))
    }

    func testVisionOcrAndSecure0600PngWriteRoundTrip() throws {
        // Render an in-memory bitmap containing two crisp text lines at known locations
        let w = 800, h = 400
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: w, height: h).fill()
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.boldSystemFont(ofSize: 42),
            .foregroundColor: NSColor.black
        ]
        // NSGraphicsContext uses bottom-left origin: y=300 is near top, y=80 is near bottom
        ("AGENT DRIVER READY" as NSString).draw(at: NSPoint(x: 60, y: 300), withAttributes: attrs)
        ("SUBMIT ORDER" as NSString).draw(at: NSPoint(x: 380, y: 80), withAttributes: attrs)
        NSGraphicsContext.restoreGraphicsState()
        let cgImage = try XCTUnwrap(rep.cgImage)

        let sg = DarwinSessionGuard()
        let ax = DarwinAXHelpers()
        let input = DarwinInput(sessionGuard: sg, ax: ax)
        let appWin = DarwinAppWindowService(ax: ax, input: input)
        let vision = DarwinVisionService(appWindows: appWin)

        // 1. Verify secure 0600 atomic PNG capture write
        let outPath = "/tmp/agent-driver-vision-test-\(UUID().uuidString).png"
        defer { try? FileManager.default.removeItem(atPath: outPath) }
        let outURL = try DarwinVisionService.validateOutputPath(outPath, format: "png", createCapturesDir: false)
        let byteCount = try vision.writeImage(cgImage, to: outURL, format: "png")
        XCTAssertGreaterThan(byteCount, 1000)
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: outURL.path)
        let posixPerms = (fileAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(posixPerms & 0o777, 0o600, "Capture file must enforce strict 0600 permissions")

        // 2. Verify real Apple Vision OCR (@o1, @o2) + negative multi-display coordinate projection
        let negBounds = RectDTO(x: -1080, y: -908, w: w, h: h)
        let blocks = try vision.recognizeTextBlocks(
            cgImage: cgImage, windowBounds: negBounds, languages: ["en-US"], minConfidence: 0.35
        )
        XCTAssertGreaterThanOrEqual(blocks.count, 2)
        XCTAssertEqual(blocks[0].ref, "@o1")
        XCTAssertEqual(blocks[1].ref, "@o2")
        XCTAssertTrue(blocks[0].text.uppercased().contains("AGENT DRIVER READY"), "Got: \(blocks[0].text)")
        XCTAssertTrue(blocks[1].text.uppercased().contains("SUBMIT ORDER"), "Got: \(blocks[1].text)")
        // Reading order: @o1 (top) must have smaller screenCenterY than @o2 (bottom), both inside negative Display 2 bounds
        XCTAssertLessThan(blocks[0].screenCenterY, blocks[1].screenCenterY)
        XCTAssertTrue((-1080..<(-280)).contains(blocks[0].screenCenterX))
        XCTAssertTrue((-908..<(-508)).contains(blocks[0].screenCenterY))
        XCTAssertGreaterThan(blocks[1].screenCenterX, blocks[0].screenCenterX)
    }
}
