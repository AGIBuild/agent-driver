import AgentDriverCore
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers
import Vision

/// Phase 3 Opt-in Local Vision Service: `ScreenCaptureKit` single-window capture + Apple `Vision` local OCR (`@oN`).
/// Strictly zero cloud models, fail-closed without Screen Recording TCC, and bounded secure file storage.
public final class DarwinVisionService {
    private let appWindows: DarwinAppWindowService
    private let maxCaptureBytes = 16 * 1024 * 1024

    public init(appWindows: DarwinAppWindowService) {
        self.appWindows = appWindows
    }

    /// Validates an optional caller-supplied output path (rejects traversal, null bytes, and paths outside captures dir or /tmp).
    public static func validateOutputPath(_ rawPath: String?, format: String) throws -> URL {
        let ext = (format == "jpeg" || format == "jpg") ? "jpg" : "png"
        let capturesDir = BuildInfo.capturesDirURL.standardizedFileURL
        try FileManager.default.createDirectory(at: capturesDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(capturesDir.path, 0o700)

        guard let raw = rawPath, !raw.isEmpty else {
            let fileName = "win-\(UUID().uuidString.lowercased()).\(ext)"
            return capturesDir.appendingPathComponent(fileName, isDirectory: false)
        }

        if raw.contains("\0") || raw.contains("..") {
            throw DriverError(.config, "Invalid output_path: path traversal ('..') and null bytes are rejected.")
        }
        let expanded = (raw as NSString).expandingTildeInPath
        let resolved = URL(fileURLWithPath: expanded).standardizedFileURL
        let allowedRoots = [capturesDir.path, "/tmp", "/private/tmp"]
        let isAllowed = allowedRoots.contains { root in
            resolved.path == root || resolved.path.hasPrefix(root + "/")
        }
        guard isAllowed else {
            throw DriverError(
                .config,
                "output_path must reside inside \(capturesDir.path) or /tmp.",
                hint: "Omit --out to save automatically inside \(capturesDir.path)."
            )
        }
        return resolved
    }

    public func captureWindow(
        target: TargetQuery,
        format: String,
        outputPath: String?,
        maxDimension: Int
    ) throws -> (CanonicalTarget, CaptureResult) {
        try requireScreenRecordingTrust()
        pruneOldCaptures()

        let normFormat = (format == "jpeg" || format == "jpg") ? "jpeg" : "png"
        let destURL = try Self.validateOutputPath(outputPath, format: normFormat)
        let (resolved, winInfo) = try appWindows.resolveWindow(target)
        let cgImage = try captureSingleWindowImage(windowId: winInfo.windowId, maxDimension: max(256, min(maxDimension, 4096)))
        let byteCount = try writeImage(cgImage, to: destURL, format: normFormat)

        let res = CaptureResult(
            path: destURL.path,
            format: normFormat,
            width: cgImage.width,
            height: cgImage.height,
            byteCount: byteCount,
            windowBounds: winInfo.bounds
        )
        return (resolved, res)
    }

    public func ocrWindow(
        target: TargetQuery,
        languages: [String],
        keepImage: Bool,
        minConfidence: Double
    ) throws -> (CanonicalTarget, OcrResult) {
        try requireScreenRecordingTrust()
        pruneOldCaptures()

        let (resolved, winInfo) = try appWindows.resolveWindow(target)
        let cgImage = try captureSingleWindowImage(windowId: winInfo.windowId, maxDimension: 2560)

        var savedPath: String? = nil
        if keepImage {
            let destURL = try Self.validateOutputPath(nil, format: "png")
            _ = try writeImage(cgImage, to: destURL, format: "png")
            savedPath = destURL.path
        }

        let blocks = try recognizeTextBlocks(
            cgImage: cgImage,
            windowBounds: winInfo.bounds,
            languages: languages,
            minConfidence: max(0.0, min(minConfidence, 1.0))
        )

        var lines = ["# win:\(winInfo.windowId) app:\(resolved.bundleId) ocr_blocks:\(blocks.count)"]
        for b in blocks {
            let esc = SnapshotEngine.escapeQuoted(SnapshotEngine.truncateText(b.text, limit: 120))
            lines.append("\(b.ref) \"\(esc)\" [\(b.windowRect.x),\(b.windowRect.y),\(b.windowRect.w),\(b.windowRect.h)] click=(\(b.screenCenterX),\(b.screenCenterY))")
        }

        let res = OcrResult(
            blocks: blocks,
            compactText: lines.joined(separator: "\n"),
            imageWidth: cgImage.width,
            imageHeight: cgImage.height,
            capturePath: savedPath
        )
        return (resolved, res)
    }

    // MARK: - ScreenCaptureKit Single-Window Capture

    private func requireScreenRecordingTrust() throws {
        guard CGPreflightScreenCaptureAccess() else {
            throw DriverError(
                .permission,
                "Screen Recording permission is not granted for AgentDriver.app (required for opt-in vision.* commands).",
                hint: "Run: agent-driver grant --with-vision --wait-sec 120"
            )
        }
    }

    private func captureSingleWindowImage(windowId: Int, maxDimension: Int) throws -> CGImage {
        let sem = DispatchSemaphore(value: 0)
        var capturedImage: CGImage?
        var capturedError: Error?

        Task.detached {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                guard let scWin = content.windows.first(where: { Int($0.windowID) == windowId }) else {
                    throw DriverError(.targetNotFound, "ScreenCaptureKit could not find shareable window \(windowId).")
                }
                let filter = SCContentFilter(desktopIndependentWindow: scWin)
                let cfg = SCStreamConfiguration()
                let scale = min(1.0, Double(maxDimension) / max(1.0, max(scWin.frame.width, scWin.frame.height)))
                cfg.width = max(1, Int((scWin.frame.width * scale).rounded()))
                cfg.height = max(1, Int((scWin.frame.height * scale).rounded()))
                cfg.showsCursor = false
                cfg.scalesToFit = true
                capturedImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
            } catch {
                capturedError = error
            }
            sem.signal()
        }

        guard sem.wait(timeout: .now() + .seconds(8)) == .success else {
            throw DriverError(.timeout, "ScreenCaptureKit single-window capture timed out after 8s.")
        }
        if let derr = capturedError as? DriverError { throw derr }
        if let err = capturedError {
            throw DriverError(.actionFailed, "ScreenCaptureKit capture failed: \(err.localizedDescription)")
        }
        guard let img = capturedImage else {
            throw DriverError(.actionFailed, "ScreenCaptureKit returned an empty image for window \(windowId).")
        }
        return img
    }

    private func writeImage(_ image: CGImage, to url: URL, format: String) throws -> Int {
        let data = NSMutableData()
        let uti: CFString = (format == "jpeg") ? (UTType.jpeg.identifier as CFString) : (UTType.png.identifier as CFString)
        guard let dest = CGImageDestinationCreateWithData(data, uti, 1, nil) else {
            throw DriverError(.actionFailed, "Failed to initialize CGImageDestination.")
        }
        let props: CFDictionary? = (format == "jpeg")
            ? ([kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
            : nil
        CGImageDestinationAddImage(dest, image, props)
        guard CGImageDestinationFinalize(dest) else {
            throw DriverError(.actionFailed, "Failed to encode captured window image.")
        }
        guard data.length <= maxCaptureBytes else {
            throw DriverError(.actionFailed, "Encoded capture exceeds \(maxCaptureBytes / (1024 * 1024)) MiB cap; retry with smaller --max-dim.")
        }
        try (data as Data).write(to: url, options: .atomic)
        chmod(url.path, 0o600)
        return data.length
    }

    // MARK: - Apple Vision Local OCR

    private func recognizeTextBlocks(
        cgImage: CGImage,
        windowBounds: RectDTO,
        languages: [String],
        minConfidence: Double
    ) throws -> [OcrBlock] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        if !languages.isEmpty { request.recognitionLanguages = languages }

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try handler.perform([request])

        let observations = request.results ?? []
        var rawBlocks: [(text: String, conf: Double, rect: RectDTO, cx: Int, cy: Int)] = []

        for obs in observations {
            guard let top = obs.topCandidates(1).first else { continue }
            let conf = Double(top.confidence)
            if conf < minConfidence { continue }
            let txt = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
            if txt.isEmpty { continue }

            // Vision boundingBox uses bottom-left origin (0..1); convert to top-left window points
            let bb = obs.boundingBox
            let rx = Int((bb.origin.x * Double(windowBounds.w)).rounded())
            let ry = Int(((1.0 - bb.origin.y - bb.size.height) * Double(windowBounds.h)).rounded())
            let rw = max(1, Int((bb.size.width * Double(windowBounds.w)).rounded()))
            let rh = max(1, Int((bb.size.height * Double(windowBounds.h)).rounded()))
            let winRect = RectDTO(x: rx, y: ry, w: rw, h: rh)
            let screenCx = windowBounds.x + rx + rw / 2
            let screenCy = windowBounds.y + ry + rh / 2
            rawBlocks.append((txt, conf, winRect, screenCx, screenCy))
        }

        // Reading order: top-to-bottom (row-bucketed), then left-to-right
        rawBlocks.sort { a, b in
            if abs(a.rect.y - b.rect.y) > 12 { return a.rect.y < b.rect.y }
            return a.rect.x < b.rect.x
        }

        return rawBlocks.enumerated().map { idx, item in
            OcrBlock(
                ref: "@o\(idx + 1)",
                text: item.text,
                confidence: item.conf,
                windowRect: item.rect,
                screenCenterX: item.cx,
                screenCenterY: item.cy
            )
        }
    }

    private func pruneOldCaptures(maxAgeSec: TimeInterval = 3600) {
        let dir = BuildInfo.capturesDirURL
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else {
            return
        }
        let cutoff = Date().addingTimeInterval(-maxAgeSec)
        for f in files {
            if let vals = try? f.resourceValues(forKeys: [.contentModificationDateKey]),
               let mtime = vals.contentModificationDate, mtime < cutoff {
                try? FileManager.default.removeItem(at: f)
            }
        }
    }
}
