import Darwin
import Foundation

@_silgen_name("flock")
private func c_server_flock(_ fd: Int32, _ operation: Int32) -> Int32

/// Persisted daemon metadata in `v1/state.json` enabling upgrade a11y ownership transfer, crash recovery,
/// and zero-ping version/SHA fast-path verification by CLI clients.
public struct DaemonPersistedState: Codable {
    public var daemonPid: Int32
    public var selfEnabledA11yPids: [Int32]
    /// No revision number above this has ever been issued; a restarted daemon continues from here.
    public var revisionCeiling: Int?
    public var heldInputs: [String]?
    public var buildSha256: String?
    public var driverVersion: String?
    public var protocolVersion: Int?

    public init(
        daemonPid: Int32,
        selfEnabledA11yPids: [Int32],
        revisionCeiling: Int? = nil,
        heldInputs: [String]? = nil,
        buildSha256: String? = nil,
        driverVersion: String? = nil,
        protocolVersion: Int? = nil
    ) {
        self.daemonPid = daemonPid
        self.selfEnabledA11yPids = selfEnabledA11yPids
        self.revisionCeiling = revisionCeiling
        self.heldInputs = heldInputs
        self.buildSha256 = buildSha256
        self.driverVersion = driverVersion
        self.protocolVersion = protocolVersion
    }

    public static func load(path: String) -> DaemonPersistedState? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return try? JSONDecoder().decode(DaemonPersistedState.self, from: data)
    }
}

/// Unix Domain Socket JSON-RPC 2.0 Server owning socket lifecycle, SIGTERM/SIGINT graceful cleanup,
/// idle watchdog, and state persistence. Delegates lanes to `LaneScheduler` and dispatch to `RpcRouter`.
public final class DaemonServer: DaemonLifecycleDelegate {
    private let driver: PlatformDriver
    private let lanes = LaneScheduler()
    private let snapshots: SnapshotEngine
    private let idempotency = IdempotencyCache()
    private let logger = DaemonLogger(path: BuildInfo.logPath)
    private let router: RpcRouter

    private let stateLock = NSLock()
    private let persistLock = NSLock()
    private let inFlight = DispatchGroup()
    private var inFlightCount = 0
    private var revisionCeiling = 0
    private var lastActivity = Date()
    private var shuttingDown = false
    private var shutdownReason = "idle"
    private var killGeneration: Int = 0
    private var listenFd: Int32 = -1
    private var serverLockFd: Int32 = -1
    private var boundSocketIdentity: (dev: dev_t, ino: ino_t)? = nil
    private var signalSources: [DispatchSourceSignal] = []

    public init(driver: PlatformDriver) {
        self.driver = driver
        let floor = DaemonPersistedState.load(path: BuildInfo.statePath)?.revisionCeiling ?? 0
        let ceilingBox = CeilingBox()
        self.snapshots = SnapshotEngine(revisionFloor: floor, persistCeiling: { ceilingBox.onReserve?($0) })
        self.revisionCeiling = floor
        self.router = RpcRouter(
            driver: driver,
            snapshots: snapshots,
            lanes: lanes,
            idempotency: idempotency,
            logger: logger,
            lifecycle: nil
        )
        self.router.lifecycle = self
        ceilingBox.onReserve = { [weak self] ceiling in
            guard let self = self else { return }
            self.stateLock.lock()
            self.revisionCeiling = ceiling
            self.stateLock.unlock()
            self.persistState()
        }
    }

    private final class CeilingBox {
        var onReserve: ((Int) -> Void)?
    }

    public func run(idleTimeoutSec: TimeInterval = BuildInfo.defaultIdleTimeoutSec) throws {
        try ensureDirectories()

        // Enforce single-daemon exclusivity (INV-SINGLE-DAEMON) even if launched directly outside CLI flock.
        let srvLockFd = Darwin.open(BuildInfo.serverLockPath, O_CREAT | O_RDWR, 0o600)
        guard srvLockFd >= 0 else {
            throw DriverError(.driverUnavailable, "Failed to open daemon server lock at \(BuildInfo.serverLockPath) (errno=\(errno)).")
        }
        var lockAcquired = false
        let lockDeadline = Date().addingTimeInterval(3.0)
        while Date() < lockDeadline {
            if c_server_flock(srvLockFd, LOCK_EX | LOCK_NB) == 0 {
                lockAcquired = true
                break
            }
            Thread.sleep(forTimeInterval: 0.03)
        }
        guard lockAcquired else {
            Darwin.close(srvLockFd)
            throw DriverError(.driverUnavailable, "Another agent-driver daemon instance is already running.")
        }
        stateLock.lock()
        serverLockFd = srvLockFd
        stateLock.unlock()

        loadPersistedA11yState()
        installSignalHandlers()

        let sockPath = BuildInfo.socketPath
        unlink(sockPath)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw DriverError(.driverUnavailable, "Failed to create AF_UNIX socket (errno=\(errno)).")
        }
        var nosig: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))

        var addr = try UnixSocketHelper.makeSockAddr(path: sockPath)
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let bindRc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, len)
            }
        }
        guard bindRc == 0 else {
            Darwin.close(fd)
            throw DriverError(.driverUnavailable, "Failed to bind Unix socket at \(sockPath) (errno=\(errno)).")
        }
        chmod(sockPath, 0o600)
        var sockStat = stat()
        let sockId: (dev: dev_t, ino: ino_t)? = (lstat(sockPath, &sockStat) == 0) ? (sockStat.st_dev, sockStat.st_ino) : nil
        guard Darwin.listen(fd, 64) == 0 else {
            Darwin.close(fd)
            throw DriverError(.driverUnavailable, "Failed to listen on Unix socket (errno=\(errno)).")
        }

        stateLock.lock()
        let alreadyShuttingDown = shuttingDown
        if !alreadyShuttingDown {
            listenFd = fd
            boundSocketIdentity = sockId
        }
        stateLock.unlock()
        if alreadyShuttingDown {
            Darwin.close(fd)
            cleanupOnExit()
            return
        }
        persistState()
        startIdleWatchdog(idleTimeoutSec: idleTimeoutSec)

        while !isShuttingDown() {
            let clientFd = Darwin.accept(fd, nil, nil)
            if clientFd < 0 {
                if errno == EINTR { continue }
                if isShuttingDown() { break }
                continue
            }
            lanes.connectionQueue.async { [weak self] in
                self?.handleConnection(clientFd)
            }
        }

        cleanupOnExit()
    }

    // MARK: - DaemonLifecycleDelegate

    public func persistState() {
        persistState(activePid: getpid())
    }

    private func persistState(activePid: Int32) {
        persistLock.lock()
        defer { persistLock.unlock() }
        let alivePids = driver.exportSelfEnabledA11yPids().filter { Self.isProcessAlive($0) }
        stateLock.lock()
        let ceiling = revisionCeiling
        stateLock.unlock()
        let state = DaemonPersistedState(
            daemonPid: activePid,
            selfEnabledA11yPids: alivePids,
            revisionCeiling: ceiling,
            heldInputs: driver.heldInputs(),
            buildSha256: activePid > 0 ? BuildInfo.buildSha256 : nil,
            driverVersion: activePid > 0 ? BuildInfo.driverVersion : nil,
            protocolVersion: activePid > 0 ? BuildInfo.protocolVersion : nil
        )
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: URL(fileURLWithPath: BuildInfo.statePath), options: .atomic)
            chmod(BuildInfo.statePath, 0o600)
        }
    }

    public func triggerKillSwitch() {
        stateLock.lock()
        killGeneration += 1
        stateLock.unlock()
        driver.releaseAllHeld()
    }

    public func requestShutdown(reason: String) {
        stateLock.lock()
        if shuttingDown {
            stateLock.unlock()
            return
        }
        shuttingDown = true
        shutdownReason = reason
        killGeneration += 1
        let fd = listenFd
        listenFd = -1
        stateLock.unlock()
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }

    public func currentKillGeneration() -> Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return killGeneration
    }

    public func isShuttingDown() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return shuttingDown
    }

    // MARK: - Signals, Connection Loop & Lifecycle Helpers

    private func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: lanes.controlQueue)
            src.setEventHandler { [weak self] in
                self?.requestShutdown(reason: "signal")
            }
            src.resume()
            signalSources.append(src)
        }
    }

    private static func isProcessAlive(_ pid: Int32) -> Bool {
        guard pid > 1 else { return false }
        if Darwin.kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    private func handleConnection(_ fd: Int32) {
        defer { Darwin.close(fd) }
        var nosig: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))

        guard let creds = UnixSocketHelper.peerCredentials(fd: fd), creds.uid == getuid() else {
            return
        }

        while !isShuttingDown() {
            guard let frame = try? RpcFraming.readFrame(fd: fd) else { break }
            touchActivity()

            guard let req = JsonCodec.parseDict(frame) else {
                let errResp: [String: Any] = [
                    "jsonrpc": "2.0",
                    "id": NSNull(),
                    "error": DriverError(.config, "Malformed JSON-RPC request.").toRpcErrorDict()
                ]
                try? RpcFraming.writeJson(fd: fd, dict: errResp)
                continue
            }

            let reqId = req["id"] ?? NSNull()
            let method = (req["method"] as? String) ?? ""
            let params = (req["params"] as? [String: Any]) ?? [:]

            inFlight.enter()
            stateLock.lock()
            inFlightCount += 1
            stateLock.unlock()
            let (resp, shouldClose) = router.handle(reqId: reqId, method: method, params: params, peerPid: creds.pid)
            try? RpcFraming.writeJson(fd: fd, dict: resp)
            stateLock.lock()
            inFlightCount -= 1
            lastActivity = Date()
            stateLock.unlock()
            inFlight.leave()
            if shouldClose {
                let reason = (params["reason"] as? String) ?? "manual"
                requestShutdown(reason: reason)
                break
            }
        }
    }

    private func ensureDirectories() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: BuildInfo.cacheRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.createDirectory(at: BuildInfo.v1DirURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(BuildInfo.v1DirURL.path, 0o700)
    }

    private func loadPersistedA11yState() {
        guard let state = DaemonPersistedState.load(path: BuildInfo.statePath) else { return }
        let alive = state.selfEnabledA11yPids.filter { Self.isProcessAlive($0) }
        if !alive.isEmpty {
            driver.importSelfEnabledA11yPids(alive)
        }
        // A daemon that died while holding a key or button left it stuck system-wide.
        if let held = state.heldInputs, !held.isEmpty, !Self.isProcessAlive(state.daemonPid) {
            driver.releaseInputs(held)
        }
    }

    private func cleanupOnExit() {
        for s in signalSources { s.cancel() }
        signalSources.removeAll()
        // Shutdown already cancelled waits; give running actions time to finish and answer
        // instead of being killed halfway by process exit.
        _ = inFlight.wait(timeout: .now() + .milliseconds(2000))
        driver.releaseAllHeld()
        let reason = currentShutdownReason()
        let ownedByUs: Bool = {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: BuildInfo.statePath)),
                  let persisted = try? JSONDecoder().decode(DaemonPersistedState.self, from: data) else {
                return true
            }
            return persisted.daemonPid == getpid() || persisted.daemonPid == 0 || !Self.isProcessAlive(persisted.daemonPid)
        }()
        if reason == "upgrade" {
            if ownedByUs { persistState() }
        } else {
            driver.restoreSelfEnabledA11y(reason: reason)
            if ownedByUs { persistState(activePid: 0) }
        }
        stateLock.lock()
        let fd = listenFd
        listenFd = -1
        let expectedSock = boundSocketIdentity
        boundSocketIdentity = nil
        stateLock.unlock()
        if fd >= 0 {
            Darwin.close(fd)
        }
        // Only unlink driver.sock if its (st_dev, st_ino) still belongs to *this* daemon instance.
        if let id = expectedSock {
            var cur = stat()
            if lstat(BuildInfo.socketPath, &cur) == 0 && cur.st_dev == id.dev && cur.st_ino == id.ino {
                unlink(BuildInfo.socketPath)
            }
        }
        stateLock.lock()
        let slFd = serverLockFd
        serverLockFd = -1
        stateLock.unlock()
        if slFd >= 0 {
            _ = c_server_flock(slFd, LOCK_UN)
            Darwin.close(slFd)
        }
    }

    private func startIdleWatchdog(idleTimeoutSec: TimeInterval) {
        lanes.controlQueue.async { [weak self] in
            var tick = 0
            while let self = self, !self.isShuttingDown() {
                Thread.sleep(forTimeInterval: 5.0)
                tick += 1
                if tick % 6 == 0 {
                    self.snapshots.pruneDeadProcesses(isAlive: Self.isProcessAlive)
                    self.lanes.pruneDeadProcesses(isAlive: Self.isProcessAlive)
                }
                if self.isIdle(timeoutSec: idleTimeoutSec) {
                    self.requestShutdown(reason: "idle")
                    break
                }
            }
        }
    }

    private func isIdle(timeoutSec: TimeInterval) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return inFlightCount == 0 && Date().timeIntervalSince(lastActivity) >= timeoutSec
    }

    private func touchActivity() {
        stateLock.lock()
        lastActivity = Date()
        stateLock.unlock()
    }

    private func currentShutdownReason() -> String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return shutdownReason
    }
}
