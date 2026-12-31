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

    /// Validates an optional caller-supplied output path via shared `VisionValidation` single source of truth.
    public static func validateOutputPath(_ rawPath: String?, format: String, createCapturesDir: Bool = true) throws -> URL {
        try VisionValidation.validateOutputPath(rawPath, format: format, createCapturesDir: createCapturesDir)
    }

    public func captureWindow(
        target: TargetQuery,
        format: String,
        outputPath: String?,
        maxDimension: Int
    ) throws -> (CanonicalTarget, CaptureResult) {
        let normFormat = try VisionValidation.normalizeFormat(format)
        // Validate output_path BEFORE Screen Recording TCC check so path traversal/symlinks always fail fast with -32001.
        _ = try VisionValidation.validateOutputPath(outputPath, format: normFormat, createCapturesDir: false)

        try requireScreenRecordingTrust()
        pruneOldCaptures()

        let destURL = try VisionValidation.validateOutputPath(outputPath, format: normFormat, createCapturesDir: true)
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
        try VisionValidation.validateMinConfidence(minConfidence)
        try requireScreenRecordingTrust()
        pruneOldCaptures()

        let (resolved, winInfo) = try appWindows.resolveWindow(target)
        let cgImage = try captureSingleWindowImage(windowId: winInfo.windowId, maxDimension: 2560)

        var savedPath: String? = nil
        if keepImage {
            let destURL = try VisionValidation.validateOutputPath(nil, format: "png", createCapturesDir: true)
            _ = try writeImage(cgImage, to: destURL, format: "png")
            savedPath = destURL.path
        }

        let blocks = try recognizeTextBlocks(
            cgImage: cgImage,
            windowBounds: winInfo.bounds,
            languages: languages,
            minConfidence: minConfidence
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
        final class CaptureBox: @unchecked Sendable {
            private let lock = NSLock()
            private var image: CGImage?
            private var error: Error?
            func set(image: CGImage?, error: Error?) {
                lock.lock()
                self.image = image
                self.error = error
                lock.unlock()
            }
            func take() -> (image: CGImage?, error: Error?) {
                lock.lock()
                defer { lock.unlock() }
                return (image, error)
            }
        }

        let sem = DispatchSemaphore(value: 0)
        let box = CaptureBox()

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
                let img = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
                box.set(image: img, error: nil)
            } catch {
                box.set(image: nil, error: error)
            }
            sem.signal()
        }

        guard sem.wait(timeout: .now() + .seconds(8)) == .success else {
            throw DriverError(.timeout, "ScreenCaptureKit single-window capture timed out after 8s.")
        }
        let result = box.take()
        if let derr = result.error as? DriverError { throw derr }
        if let err = result.error {
            throw DriverError(.actionFailed, "ScreenCaptureKit capture failed: \(err.localizedDescription)")
        }
        guard let img = result.image else {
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

        // Secure atomic write without world-readable umask window or TOCTOU symlink swap:
        // open parent dir with O_NOFOLLOW -> create 0600 temp file via openat(O_EXCL|O_NOFOLLOW) -> fchmod(0600)
        // -> write bytes -> verify target leaf via fstatat(AT_SYMLINK_NOFOLLOW) -> atomic renameat.
        let parentDir = url.deletingLastPathComponent().path
        let leafName = url.lastPathComponent
        let dirFd = Darwin.open(parentDir, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard dirFd >= 0 else {
            throw DriverError(.config, "Output parent directory '\(parentDir)' is missing, inaccessible, or a symbolic link (errno=\(errno)).")
        }
        defer { Darwin.close(dirFd) }

        let tmpName = ".agent-driver-tmp-\(UUID().uuidString.lowercased())"
        let tmpFd = openat(dirFd, tmpName, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard tmpFd >= 0 else {
            throw DriverError(.actionFailed, "Failed to create secure temporary capture file (errno=\(errno)).")
        }
        var committed = false
        defer {
            Darwin.close(tmpFd)
            if !committed { _ = unlinkat(dirFd, tmpName, 0) }
        }
        guard fchmod(tmpFd, 0o600) == 0 else {
            throw DriverError(.actionFailed, "Failed to enforce 0600 permissions on capture file (errno=\(errno)).")
        }

        let bytes = data as Data
        try bytes.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var written = 0
            while written < bytes.count {
                let n = Darwin.write(tmpFd, base.advanced(by: written), bytes.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw DriverError(.actionFailed, "Failed writing capture file (errno=\(errno)).")
                }
                written += n
            }
        }

        var existingStat = stat()
        if fstatat(dirFd, leafName, &existingStat, AT_SYMLINK_NOFOLLOW) == 0 {
            let kind = existingStat.st_mode & S_IFMT
            if kind == S_IFLNK || kind == S_IFDIR {
                throw DriverError(.config, "Refused to overwrite symbolic link or directory at '\(url.path)'.")
            }
        }
        guard renameat(dirFd, tmpName, dirFd, leafName) == 0 else {
            throw DriverError(.actionFailed, "Failed to atomically commit capture file '\(url.path)' (errno=\(errno)).")
        }
        committed = true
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
