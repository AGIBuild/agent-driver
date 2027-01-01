import Foundation

/// Single source of truth for version, protocol, and unified runtime directory paths (v1.3 §3.1).
public enum BuildInfo {
    public static let protocolVersion: Int = 1
    public static let bundleId: String = "com.agibuild.agent-driver"
    public static let driverVersion: String = BuildInfoGenerated.driverVersion
    public static let buildSha256: String = BuildInfoGenerated.buildSha256
    public static let maxFrameBytes: Int = 8 * 1024 * 1024
    public static let defaultIdleTimeoutSec: TimeInterval = 600

    public static var cacheRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/agibuild/agent-driver", isDirectory: true)
    }

    public static var appBundleURL: URL {
        cacheRoot.appendingPathComponent("AgentDriver.app", isDirectory: true)
    }

    public static var versionFileURL: URL {
        cacheRoot.appendingPathComponent("driver.version", isDirectory: false)
    }

    public static var v1DirURL: URL {
        cacheRoot.appendingPathComponent("v1", isDirectory: true)
    }

    public static var capturesDirURL: URL {
        v1DirURL.appendingPathComponent("captures", isDirectory: true)
    }

    public static var socketPath: String {
        v1DirURL.appendingPathComponent("driver.sock", isDirectory: false).path
    }

    public static var lockPath: String {
        v1DirURL.appendingPathComponent("daemon.lock", isDirectory: false).path
    }

    public static var serverLockPath: String {
        v1DirURL.appendingPathComponent("daemon.server.lock", isDirectory: false).path
    }

    public static var statePath: String {
        v1DirURL.appendingPathComponent("state.json", isDirectory: false).path
    }

    public static var logPath: String {
        v1DirURL.appendingPathComponent("driver.log", isDirectory: false).path
    }
}
