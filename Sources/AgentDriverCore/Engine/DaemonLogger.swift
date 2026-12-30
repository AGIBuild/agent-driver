import Foundation

/// Canonical single-line key=value logger writing to `v1/driver.log` with zero text/clipboard/password plaintext.
public final class DaemonLogger {
    private let lock = NSLock()
    private let path: String?

    public init(path: String?) {
        self.path = path
    }

    public func log(reqId: String, method: String, targetPid: Int32?, windowId: Int?, durMs: Int, exitCode: Int32, errorClass: String?) {
        guard let path = path else { return }
        let line = "ts=\(JsonCodec.isoNow()) req_id=\(reqId) method=\(method) target_pid=\(targetPid ?? 0) win_id=\(windowId ?? 0) dur_ms=\(durMs) exit_code=\(exitCode) error_class=\(errorClass ?? "none")\n"
        lock.lock()
        defer { lock.unlock() }
        guard let data = line.data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: path),
           let fh = FileHandle(forWritingAtPath: path) {
            fh.seekToEndOfFile()
            fh.write(data)
            try? fh.close()
        } else {
            FileManager.default.createFile(atPath: path, contents: data, attributes: [.posixPermissions: 0o600])
        }
    }
}
