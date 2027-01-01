import Darwin
import Foundation

@_silgen_name("flock")
private func c_flock(_ fd: Int32, _ operation: Int32) -> Int32

/// Single owner of client-side Unix socket transport, `flock(v1/daemon.lock)` startup, and SHA/version hot-handoff.
public final class DaemonTransport {
    public init() {}

    public func call(method: String, params: [String: Any], timeoutMs: Int = 10000, autoStart: Bool = true, forceRestart: Bool = false) throws -> [String: Any] {
        let fd: Int32
        if autoStart {
            fd = try connectOrStart(forceRestart: forceRestart)
        } else {
            guard let existing = UnixSocketHelper.connect(path: BuildInfo.socketPath, timeoutMs: 250) else {
                throw DriverError(.driverUnavailable, "Daemon is not running.", hint: "Run any command (auto-starts daemon) or 'agent-driver daemon restart' to start it.")
            }
            fd = existing
        }
        defer { Darwin.close(fd) }
        return try sendOneRpc(fd: fd, method: method, params: params, timeoutMs: timeoutMs)
    }

    /// Sends one RPC over an already-connected persistent socket (used by `agent-driver pipe` streaming mode).
    public func callOnSocket(fd: Int32, method: String, params: [String: Any], timeoutMs: Int = 10000) throws -> [String: Any] {
        try sendOneRpc(fd: fd, method: method, params: params, timeoutMs: timeoutMs)
    }

    public func pingRunning(timeoutMs: Int = 2000) -> [String: Any]? {
        guard let fd = UnixSocketHelper.connect(path: BuildInfo.socketPath, timeoutMs: 250) else {
            return nil
        }
        defer { Darwin.close(fd) }
        guard let resp = try? sendOneRpc(fd: fd, method: "system.ping", params: [:], timeoutMs: timeoutMs),
              let result = resp["result"] as? [String: Any] else {
            return nil
        }
        return result
    }

    public func shutdownIfRunning(reason: String) {
        if let fd = UnixSocketHelper.connect(path: BuildInfo.socketPath, timeoutMs: 250) {
            let resp = try? sendOneRpc(fd: fd, method: "system.shutdown", params: ["reason": reason], timeoutMs: 1500)
            let pid = ((resp?["result"] as? [String: Any])?["daemon_pid"] as? Int).map { Int32($0) }
            Darwin.close(fd)
            waitUntilDaemonExits(pid: pid, timeoutSec: 2.5)
        }
    }

    public func connectOrStart(forceRestart: Bool) throws -> Int32 {
        if !forceRestart, let fd = UnixSocketHelper.connect(path: BuildInfo.socketPath, timeoutMs: 250) {
            // Fast path (~0.1ms, zero extra RPC/TCC syscalls): verify connected peer PID + build SHA via v1/state.json.
            if matchesLivePersistedDaemon(fd: fd) {
                return fd
            }
            if let ping = try? sendOneRpc(fd: fd, method: "system.ping", params: [:], timeoutMs: 1500),
               let res = ping["result"] as? [String: Any],
               !shouldReplaceDaemon(pingResult: res) {
                return fd
            }
            Darwin.close(fd)
        }

        try FileManager.default.createDirectory(at: BuildInfo.v1DirURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lockFd = Darwin.open(BuildInfo.lockPath, O_CREAT | O_RDWR, 0o600)
        guard lockFd >= 0 else {
            throw DriverError(.driverUnavailable, "Could not open daemon lock file at \(BuildInfo.lockPath).")
        }
        defer {
            _ = c_flock(lockFd, LOCK_UN)
            Darwin.close(lockFd)
        }
        _ = c_flock(lockFd, LOCK_EX)

        if let fd = UnixSocketHelper.connect(path: BuildInfo.socketPath, timeoutMs: 250) {
            if !forceRestart,
               let ping = try? sendOneRpc(fd: fd, method: "system.ping", params: [:], timeoutMs: 1500),
               let res = ping["result"] as? [String: Any],
               !shouldReplaceDaemon(pingResult: res) {
                return fd
            }
            let shutResp = try? sendOneRpc(fd: fd, method: "system.shutdown", params: ["reason": "upgrade"], timeoutMs: 1500)
            let oldPid = ((shutResp?["result"] as? [String: Any])?["daemon_pid"] as? Int).map { Int32($0) }
            Darwin.close(fd)
            waitUntilDaemonExits(pid: oldPid, timeoutSec: 2.5)
        } else if FileManager.default.fileExists(atPath: BuildInfo.socketPath) {
            unlink(BuildInfo.socketPath)
        }

        try launchDaemonBundle()
        let deadline = Date().addingTimeInterval(4.0)
        while Date() < deadline {
            if let fd = UnixSocketHelper.connect(path: BuildInfo.socketPath, timeoutMs: 250) {
                return fd
            }
            Thread.sleep(forTimeInterval: 0.08)
        }
        throw DriverError(
            .driverUnavailable,
            "AgentDriver.app daemon did not start within 4s.",
            hint: "Check \(BuildInfo.logPath) or run 'agent-driver doctor'."
        )
    }

    /// Verifies that the connected Unix socket belongs to the live daemon recorded in `v1/state.json`
    /// with matching protocol version, driver version, and build SHA, avoiding a redundant `system.ping` RPC per CLI call.
    private func matchesLivePersistedDaemon(fd: Int32) -> Bool {
        guard let state = DaemonPersistedState.load(path: BuildInfo.statePath),
              state.daemonPid > 1,
              state.protocolVersion == BuildInfo.protocolVersion,
              state.driverVersion == BuildInfo.driverVersion,
              state.buildSha256 == BuildInfo.buildSha256,
              let creds = UnixSocketHelper.peerCredentials(fd: fd),
              creds.uid == getuid(),
              creds.pid == state.daemonPid else {
            return false
        }
        return true
    }

    private func shouldReplaceDaemon(pingResult: [String: Any]) -> Bool {
        let proto = (pingResult["protocol_version"] as? Int) ?? 0
        if proto != BuildInfo.protocolVersion { return true }
        let remoteVer = (pingResult["driver_version"] as? String) ?? "0.0.0"
        let cmp = compareSemver(BuildInfo.driverVersion, remoteVer)
        if cmp > 0 { return true }
        let remoteSha = (pingResult["build_sha256"] as? String) ?? ""
        return cmp == 0 && !remoteSha.isEmpty && remoteSha != BuildInfo.buildSha256
    }

    private func compareSemver(_ a: String, _ b: String) -> Int {
        let pa = a.split(separator: ".").compactMap { Int($0) }
        let pb = b.split(separator: ".").compactMap { Int($0) }
        for i in 0..<max(pa.count, pb.count) {
            let va = i < pa.count ? pa[i] : 0
            let vb = i < pb.count ? pb[i] : 0
            if va != vb { return va < vb ? -1 : 1 }
        }
        return 0
    }

    public func waitUntilDaemonExits(pid: Int32?, timeoutSec: TimeInterval = 2.5) {
        let deadline = Date().addingTimeInterval(timeoutSec)
        while Date() < deadline {
            if let fd = UnixSocketHelper.connect(path: BuildInfo.socketPath, timeoutMs: 100) {
                Darwin.close(fd)
                Thread.sleep(forTimeInterval: 0.03)
                continue
            }
            if let p = pid, p > 1 {
                if Darwin.kill(p, 0) == 0 || errno == EPERM {
                    Thread.sleep(forTimeInterval: 0.03)
                    continue
                }
            }
            break
        }
    }

    public func waitUntilSocketCloses(timeoutSec: TimeInterval = 2.0) {
        waitUntilDaemonExits(pid: nil, timeoutSec: timeoutSec)
    }

    private func launchDaemonBundle() throws {
        let appURL = BuildInfo.appBundleURL
        guard FileManager.default.fileExists(atPath: appURL.path) else {
            throw DriverError(
                .driverUnavailable,
                "AgentDriver.app not installed at \(appURL.path).",
                hint: "Run scripts/build-macos.sh or scripts/install.sh."
            )
        }
        let rc = SystemExec.run("/usr/bin/open", ["-g", "-j", "-n", "-a", appURL.path, "--args", "--daemon-server"])
        if rc != 0 {
            throw DriverError(.driverUnavailable, "Failed to launch AgentDriver.app via LaunchServices (exit \(rc)).")
        }
    }

    private func sendOneRpc(fd: Int32, method: String, params: [String: Any], timeoutMs: Int) throws -> [String: Any] {
        let req: [String: Any] = [
            "jsonrpc": "2.0",
            "id": Int.random(in: 1...999_999),
            "method": method,
            "params": params
        ]
        try RpcFraming.writeJson(fd: fd, dict: req)
        guard let body = try RpcFraming.readFrame(fd: fd, timeoutMs: timeoutMs),
              let dict = JsonCodec.parseDict(body) else {
            throw DriverError(.driverUnavailable, "Invalid or empty JSON-RPC response from daemon.")
        }
        return dict
    }
}
