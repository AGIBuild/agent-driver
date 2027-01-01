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

        // 1. Verify secure 0600 atomic PNG capture write & kernel-verified fstat permissions
        let outPath = "/tmp/agent-driver-vision-test-\(UUID().uuidString).png"
        defer { try? FileManager.default.removeItem(atPath: outPath) }
        let outURL = try DarwinVisionService.validateOutputPath(outPath, format: "png", createCapturesDir: false)
        let (byteCount, verifiedPerms) = try vision.writeImageVerified(cgImage, to: outURL, format: "png")
        XCTAssertGreaterThan(byteCount, 1000)
        XCTAssertEqual(verifiedPerms, "0600")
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

    func testAttachedSheetAllowedInOcclusionCheckWhileExternalOccluderBlocked() {
        let ax = DarwinAXHelpers()
        let externalApp: [String: Any] = [
            kCGWindowNumber as String: 10,
            kCGWindowLayer as String: 0,
            kCGWindowAlpha as String: 1.0,
            kCGWindowOwnerName as String: "Finder",
            kCGWindowBounds as String: ["X": 0, "Y": 0, "Width": 200, "Height": 200]
        ]
        let attachedSheet: [String: Any] = [
            kCGWindowNumber as String: 530,
            kCGWindowLayer as String: 0,
            kCGWindowAlpha as String: 1.0,
            kCGWindowOwnerName as String: "Google Chrome",
            kCGWindowBounds as String: ["X": 300, "Y": 200, "Width": 600, "Height": 400]
        ]
        let chromeMain: [String: Any] = [
            kCGWindowNumber as String: 496,
            kCGWindowLayer as String: 0,
            kCGWindowAlpha as String: 1.0,
            kCGWindowOwnerName as String: "Google Chrome",
            kCGWindowBounds as String: ["X": 100, "Y": 50, "Width": 1200, "Height": 800]
        ]
        let cgList = [externalApp, attachedSheet, chromeMain]

        // Without allowedSheetWindowIds, clicking the sheet area targeting parent 496 is rejected as occluded
        XCTAssertEqual(
            ax.checkPointForWindow(point: CGPoint(x: 500, y: 400), targetWindowId: 496, cgList: cgList),
            .occluded(by: "Google Chrome")
        )
        // With attached sheet 530 allowlisted, clicking inside the sheet succeeds
        XCTAssertEqual(
            ax.checkPointForWindow(point: CGPoint(x: 500, y: 400), targetWindowId: 496, cgList: cgList, allowedSheetWindowIds: [530]),
            .clear
        )
        // External occluder above the parent/sheet is still strictly blocked
        XCTAssertEqual(
            ax.checkPointForWindow(point: CGPoint(x: 150, y: 150), targetWindowId: 496, cgList: cgList, allowedSheetWindowIds: [530]),
            .occluded(by: "Finder")
        )
    }

    func testWebTablePruningLiveStatusWaitStallAndWebProbeRegistration() {
        XCTAssertTrue(DarwinAXHelpers.shouldPruneTableChild(role: "AXColumn", subrole: ""))
        XCTAssertTrue(DarwinAXHelpers.shouldPruneTableChild(role: "AXHeader", subrole: ""))
        XCTAssertTrue(DarwinAXHelpers.shouldPruneTableChild(role: "AXGroup", subrole: "AXTableHeader"))
        XCTAssertFalse(DarwinAXHelpers.shouldPruneTableChild(role: "AXRow", subrole: ""))

        XCTAssertTrue(DarwinAXHelpers.isLiveStatusElement(subrole: "AXApplicationStatus", ariaLive: nil))
        XCTAssertTrue(DarwinAXHelpers.isLiveStatusElement(subrole: "AXApplicationAlert", ariaLive: nil))
        XCTAssertTrue(DarwinAXHelpers.isLiveStatusElement(subrole: "", ariaLive: "polite"))
        XCTAssertFalse(DarwinAXHelpers.isLiveStatusElement(subrole: "", ariaLive: "off"))
        XCTAssertFalse(DarwinAXHelpers.isLiveStatusElement(subrole: "", ariaLive: nil))

        // wait --until text must not falsely stall when zero AXObserver events have arrived (e.g. Chromium page load),
        // but must still detect genuine stalls once an AX event stream goes silent.
        XCTAssertFalse(DarwinEventWaiter.shouldCheckStall(until: "text", stallMs: 5000, eventsSeen: 0))
        XCTAssertTrue(DarwinEventWaiter.shouldCheckStall(until: "text", stallMs: 5000, eventsSeen: 3))
        XCTAssertTrue(DarwinEventWaiter.shouldCheckStall(until: "idle", stallMs: 5000, eventsSeen: 0))
        XCTAssertFalse(DarwinEventWaiter.shouldCheckStall(until: "ax_change", stallMs: 5000, eventsSeen: 5))

        // Live app discovery & web.probe allowlist registration
        let sg = DarwinSessionGuard()
        let ax = DarwinAXHelpers()
        let input = DarwinInput(sessionGuard: sg, ax: ax)
        let appWin = DarwinAppWindowService(ax: ax, input: input)
        XCTAssertFalse(appWin.liveRunningApplications().isEmpty)
        XCTAssertThrowsError(try appWin.resolveApp(TargetQuery(pid: 999_999))) { err in
            XCTAssertEqual((err as? DriverError)?.errorClass, .targetNotFound)
        }
        // Standalone --window-id resolves owning app without --app/--pid and fails closed when absent
        XCTAssertThrowsError(try appWin.resolveApp(TargetQuery(windowId: 999_999_999))) { err in
            XCTAssertEqual((err as? DriverError)?.errorClass, .targetNotFound)
        }
        if let anyWin = try? appWin.listWindows(target: nil).first {
            let resolved = try? appWin.resolveApp(TargetQuery(windowId: anyWin.windowId))
            XCTAssertEqual(resolved?.pid, anyWin.pid)
        }

        let reg = DarwinAdapterRegistry(ax: ax, appWindows: appWin, sessionGuard: sg)
        let names = reg.list().map { $0.name }
        XCTAssertTrue(names.contains("web.probe"))
        XCTAssertEqual(reg.isMutating("web.probe"), false)
    }

    func testStrokeCornerVertexTaggingAndOcrBudgetTruncation() {
        // Sharp 90-degree turn flags interior corner vertex; smooth collinear/gentle path does not.
        let lTurn = [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 0), CGPoint(x: 100, y: 100)]
        XCTAssertEqual(DarwinInput.cornerVertexIndices(in: lTurn), [1])
        let samples = DarwinInput.buildStrokeSamples(lTurn, explicitSteps: 4)
        XCTAssertEqual(samples.count, 9)
        XCTAssertTrue(samples[4].isCornerVertex, "Exact corner waypoint (100,0) must be tagged for coalescing dwell")
        XCTAssertEqual(samples[4].point, CGPoint(x: 100, y: 0))
        XCTAssertFalse(samples[2].isCornerVertex)
        XCTAssertFalse(samples.last!.isCornerVertex)

        // Smooth 36-point circle (10° per step < 15° threshold) produces zero corner stalls
        let smoothCircle = (0..<36).map { i -> CGPoint in
            let a = Double(i) * (2.0 * .pi / 36.0)
            return CGPoint(x: 200 + cos(a) * 100, y: 200 + sin(a) * 100)
        }
        XCTAssertTrue(DarwinInput.cornerVertexIndices(in: smoothCircle).isEmpty)

        // Dense 250-block OCR window (like Activity Monitor) must stay bounded within default 6800-char budget
        let denseBlocks = (1...250).map { idx in
            OcrBlock(
                ref: "@o\(idx)",
                text: "Process-\(idx) CPU 12.4% Memory 482.1 MB",
                confidence: 0.98,
                windowRect: RectDTO(x: 20, y: idx * 14, w: 320, h: 12),
                screenCenterX: 180,
                screenCenterY: idx * 14 + 6
            )
        }
        let budgeted = DarwinVisionService.applyOcrBudget(
            blocks: denseBlocks, windowId: 356, bundleId: "com.apple.ActivityMonitor",
            query: nil, offset: 0, maxBlocks: 80, maxChars: 6800
        )
        XCTAssertEqual(budgeted.totalCount, 250)
        XCTAssertTrue(budgeted.truncated)
        XCTAssertLessThan(budgeted.blocks.count, 80)
        XCTAssertTrue(budgeted.compactText.contains("# truncated: true"))
        let resultJson = JsonCodec.serialize(OcrResult(
            blocks: budgeted.blocks, totalCount: budgeted.totalCount, truncated: budgeted.truncated,
            compactText: budgeted.compactText, imageWidth: 1440, imageHeight: 885
        ).toDict())
        XCTAssertLessThanOrEqual(resultJson.count, 7200, "Budgeted OCR JSON exploded to \(resultJson.count) chars")

        // Query + offset filtering works cleanly
        let queried = DarwinVisionService.applyOcrBudget(
            blocks: denseBlocks, windowId: 356, bundleId: "com.apple.ActivityMonitor",
            query: "Process-199", offset: 0, maxBlocks: 80, maxChars: 6800
        )
        XCTAssertEqual(queried.totalCount, 1)
        XCTAssertFalse(queried.truncated)
        XCTAssertEqual(queried.blocks.first?.ref, "@o199")

        // Compact mode (includeBlocks: false) fits significantly more OCR blocks within the same char budget
        let compactBudgeted = DarwinVisionService.applyOcrBudget(
            blocks: denseBlocks, windowId: 356, bundleId: "com.apple.ActivityMonitor",
            query: nil, offset: 0, maxBlocks: 80, maxChars: 6800, includeBlocks: false
        )
        XCTAssertGreaterThan(compactBudgeted.blocks.count, budgeted.blocks.count)
        let compactJson = JsonCodec.serialize(OcrResult(
            blocks: compactBudgeted.blocks, totalCount: compactBudgeted.totalCount, truncated: compactBudgeted.truncated,
            compactText: compactBudgeted.compactText, imageWidth: 1440, imageHeight: 885
        ).toDict(includeBlocks: false))
        XCTAssertFalse(compactJson.contains("\"blocks\""))
        XCTAssertLessThanOrEqual(compactJson.count, 7200)
    }

    func testNormalizedLinesAndDefaultWindowSkipsAttachedSheet() {
        XCTAssertEqual(DarwinInput.normalizedLines("你好 🌍\n第二行 🚀"), ["你好 🌍", "第二行 🚀"])
        XCTAssertEqual(DarwinInput.normalizedLines("a\r\nb\rc"), ["a", "b", "c"])

        let sheetWin = WindowInfo(
            windowId: 1486, bundleId: "com.google.Chrome", appName: "Google Chrome", pid: 100,
            title: "", state: "foreground_top", minimized: false, hidden: false, maximized: false,
            occlusionRatio: 0, occludedBy: [], bounds: RectDTO(x: 200, y: 100, w: 600, h: 400), displayId: 1
        )
        let mainWin = WindowInfo(
            windowId: 1466, bundleId: "com.google.Chrome", appName: "Google Chrome", pid: 100,
            title: "SPA", state: "partially_occluded", minimized: false, hidden: false, maximized: false,
            occlusionRatio: 0.4, occludedBy: ["Google Chrome"], bounds: RectDTO(x: 120, y: 60, w: 1280, h: 860), displayId: 1
        )
        // When an XPC NSOpenPanel sheet (1486) floats above the main AXWindow (1466), default selection picks 1466.
        let picked = DarwinAppWindowService.selectDefaultWindow(from: [sheetWin, mainWin], axWindowIds: [1466])
        XCTAssertEqual(picked?.windowId, 1466)
        // If axWindowIds is empty (e.g. non-AX fallback), falls back cleanly to first window.
        XCTAssertEqual(DarwinAppWindowService.selectDefaultWindow(from: [sheetWin, mainWin], axWindowIds: [])?.windowId, 1486)

        // Homogeneous repeating AXGroup (>12 items, >=70% same repeating role) paginates; mixed form AXGroup does not.
        let sidebarRoles = Array(repeating: "AXButton", count: 14) + ["AXHeading", "AXStaticText"]
        XCTAssertTrue(DarwinAXHelpers.shouldPaginateGroup(sampledChildRoles: sidebarRoles, totalCount: 24))
        let mixedFormRoles = ["AXHeading", "AXTextField", "AXStaticText", "AXTextField", "AXCheckBox", "AXButton", "AXButton", "AXPopUpButton", "AXHeading", "AXTextArea", "AXStaticText", "AXLink", "AXSlider", "AXGroup"]
        XCTAssertFalse(DarwinAXHelpers.shouldPaginateGroup(sampledChildRoles: mixedFormRoles, totalCount: 14))
        XCTAssertFalse(DarwinAXHelpers.shouldPaginateGroup(sampledChildRoles: Array(repeating: "AXButton", count: 12), totalCount: 12))
    }

    func testDynamicChromeLabelNormalizationAndPromisedClipboardFailClosed() {
        XCTAssertEqual(
            DarwinAXHelpers.normalizedActionLabel("agent-driver S12 Eval SPA - Memory usage - 20.0 MB"),
            "agent-driver S12 Eval SPA"
        )
        XCTAssertEqual(
            DarwinAXHelpers.normalizedActionLabel("agent-driver S12 Eval SPA - Memory usage - 24.5 MB"),
            "agent-driver S12 Eval SPA"
        )
        XCTAssertNotEqual(
            DarwinAXHelpers.normalizedActionLabel("Cancel"),
            DarwinAXHelpers.normalizedActionLabel("Delete")
        )

        // INV-CLIP1: A pasteboard item containing ONLY a promised type must fail closed instead of silently wiping.
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        let promisedType = NSPasteboard.PasteboardType("com.apple.NSFilesPromisePboardType")
        let item = NSPasteboardItem()
        item.setData(Data(), forType: promisedType)
        pb.clearContents()
        pb.writeObjects([item])
        let guardObj = DarwinClipboardGuard()
        XCTAssertThrowsError(try guardObj.capture(from: pb)) { err in
            let derr = err as? DriverError
            XCTAssertEqual(derr?.errorClass, .actionFailed)
            XCTAssertEqual(derr?.data["reason"] as? String, "clipboard_promised_data")
        }
    }
}
