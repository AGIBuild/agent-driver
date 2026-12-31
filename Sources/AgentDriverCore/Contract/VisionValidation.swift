#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// Single source of truth for Phase 3 Vision parameter & output-path security validation.
/// Shared by both Core (`RpcRouter`) and platform drivers (`DarwinVisionService`) so
/// path traversal, symlink escapes (including dangling symlinks), directories, and unsupported
/// formats always fail fast with `-32001 (config)` before any TCC check or filesystem mutation.
public enum VisionValidation {
    public static func normalizeFormat(_ rawFormat: String) throws -> String {
        let norm = rawFormat.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch norm {
        case "png": return "png"
        case "jpeg", "jpg": return "jpeg"
        default:
            throw DriverError(
                .config,
                "Unsupported vision capture format '\(rawFormat)'.",
                hint: "Valid --format values: png, jpeg."
            )
        }
    }

    public static func validateMinConfidence(_ value: Double) throws {
        guard value.isFinite && value >= 0.0 && value <= 1.0 else {
            throw DriverError(
                .config,
                "Invalid min_confidence '\(value)'; must be within 0.0..1.0.",
                hint: "Pass a finite number between 0.0 and 1.0 (default: 0.35)."
            )
        }
    }

    /// Validates `rawPath` against null bytes, `..` traversal, directories, and symlink escape
    /// (including dangling symlinks) outside `BuildInfo.capturesDirURL` or `/tmp`.
    public static func validateOutputPath(
        _ rawPath: String?,
        format: String,
        createCapturesDir: Bool = false
    ) throws -> URL {
        let normFormat = try normalizeFormat(format)
        let ext = (normFormat == "jpeg") ? "jpg" : "png"
        let capturesDir = BuildInfo.capturesDirURL.standardizedFileURL
        let capturesRealRoot = try resolveRealPath(capturesDir.path)

        if let raw = rawPath, !raw.isEmpty {
            let expanded = (raw as NSString).expandingTildeInPath
            if raw.contains("\0") || raw.contains("..") || expanded.contains("..") {
                throw DriverError(.config, "Invalid output_path: path traversal ('..') and null bytes are rejected.")
            }

            let targetStd = URL(fileURLWithPath: expanded).standardizedFileURL.path
            // Reject if the final leaf itself already exists as a symlink or directory.
            var leafStat = stat()
            if lstat(targetStd, &leafStat) == 0 {
                let kind = leafStat.st_mode & S_IFMT
                if kind == S_IFLNK {
                    throw DriverError(.config, "Invalid output_path: symbolic link targets are rejected.")
                }
                if kind == S_IFDIR {
                    throw DriverError(.config, "Invalid output_path: path points to a directory, not a file.")
                }
            }

            let realTargetPath = try resolveRealPath(targetStd)
            // Also verify resolved destination is not an existing directory.
            var resolvedStat = stat()
            if lstat(realTargetPath, &resolvedStat) == 0 && (resolvedStat.st_mode & S_IFMT) == S_IFDIR {
                throw DriverError(.config, "Invalid output_path: path points to a directory, not a file.")
            }

            let allowedRoots = try buildAllowedRoots(capturesRealRoot: capturesRealRoot)
            // Require strict containment strictly *inside* an allowed root (never the root directory itself).
            let isAllowed = allowedRoots.contains { root in
                realTargetPath.hasPrefix(root + "/")
            }
            guard isAllowed else {
                throw DriverError(
                    .config,
                    "output_path must be a file strictly inside \(capturesDir.path) or /tmp (symlinks outside allowed roots are rejected).",
                    hint: "Omit --out to save automatically inside \(capturesDir.path)."
                )
            }
            if createCapturesDir && realTargetPath.hasPrefix(capturesRealRoot + "/") {
                try ensureSecureCapturesDir(capturesDir)
            }
            return URL(fileURLWithPath: realTargetPath)
        }

        if createCapturesDir {
            try ensureSecureCapturesDir(capturesDir)
        }
        let fileName = "win-\(UUID().uuidString.lowercased()).\(ext)"
        return capturesDir.appendingPathComponent(fileName, isDirectory: false)
    }

    private static func buildAllowedRoots(capturesRealRoot: String) throws -> [String] {
        var roots = Set<String>([capturesRealRoot])
        if let tmpReal = try? resolveRealPath("/tmp") {
            roots.insert(tmpReal)
        }
        roots.insert("/tmp")
        #if os(macOS)
        roots.insert("/private/tmp")
        #endif
        return Array(roots)
    }

    private static func ensureSecureCapturesDir(_ dir: URL) throws {
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        #if canImport(Darwin) || canImport(Glibc)
        chmod(dir.path, 0o700)
        #endif
    }

    /// Walks path components using `lstat(2)` + `readlink(2)` so BOTH live symlinks AND dangling symlinks
    /// (including intermediate dangling directory symlinks) are fully resolved against their real destinations.
    private static func resolveRealPath(_ rawPath: String) throws -> String {
        var pending = splitAbsoluteComponents(rawPath)
        var resolved: [String] = []
        var symlinkHops = 0
        let maxHops = 32

        while !pending.isEmpty {
            let comp = pending.removeFirst()
            if comp.isEmpty || comp == "." { continue }
            if comp == ".." {
                if !resolved.isEmpty { resolved.removeLast() }
                continue
            }
            let candidate = "/" + (resolved + [comp]).joined(separator: "/")
            var st = stat()
            if lstat(candidate, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK {
                symlinkHops += 1
                if symlinkHops > maxHops {
                    throw DriverError(.config, "Invalid output_path: too many levels of symbolic links.")
                }
                guard let linkTarget = readLinkTarget(at: candidate) else {
                    throw DriverError(.config, "Invalid output_path: unreadable symbolic link.")
                }
                if linkTarget.hasPrefix("/") {
                    resolved = []
                    pending = splitAbsoluteComponents(linkTarget) + pending
                } else {
                    pending = linkTarget.split(separator: "/").map(String.init) + pending
                }
            } else {
                resolved.append(comp)
            }
        }
        return "/" + resolved.joined(separator: "/")
    }

    private static func splitAbsoluteComponents(_ path: String) -> [String] {
        URL(fileURLWithPath: path).standardizedFileURL.path
            .split(separator: "/")
            .map(String.init)
    }

    private static func readLinkTarget(at path: String) -> String? {
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let len = readlink(path, &buf, buf.count - 1)
        guard len > 0 else { return nil }
        buf[len] = 0
        return String(cString: buf)
    }
}
