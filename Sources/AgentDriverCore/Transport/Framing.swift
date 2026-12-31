import Darwin
import Foundation

/// Length-prefixed (`uint32` little-endian + UTF-8 JSON) framing over AF_UNIX sockets (max 8 MiB).
public enum RpcFraming {
    public static func writeFrame(fd: Int32, payload: Data) throws {
        guard payload.count <= BuildInfo.maxFrameBytes else {
            throw DriverError(.config, "RPC frame exceeds maximum size (\(BuildInfo.maxFrameBytes) bytes).")
        }
        var lenLE = UInt32(payload.count).littleEndian
        let header = Data(bytes: &lenLE, count: 4)
        try writeAll(fd: fd, data: header)
        try writeAll(fd: fd, data: payload)
    }

    public static func writeJson(fd: Int32, dict: [String: Any]) throws {
        guard JSONSerialization.isValidJSONObject(dict) else {
            throw DriverError(
                .config,
                "RPC payload contains non-serializable values (e.g. NaN or Infinity).",
                hint: "Ensure all numeric options are finite numbers."
            )
        }
        let data = try JSONSerialization.data(withJSONObject: dict, options: [])
        try writeFrame(fd: fd, payload: data)
    }

    public static func readFrame(fd: Int32, timeoutMs: Int? = nil) throws -> Data? {
        if let t = timeoutMs {
            var tv = timeval(tv_sec: t / 1000, tv_usec: Int32((t % 1000) * 1000))
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        }
        guard let hdr = try readExact(fd: fd, count: 4) else {
            return nil
        }
        var rawLen: UInt32 = 0
        _ = withUnsafeMutableBytes(of: &rawLen) { hdr.copyBytes(to: $0) }
        let length = Int(UInt32(littleEndian: rawLen))
        guard length > 0 && length <= BuildInfo.maxFrameBytes else {
            throw DriverError(.config, "Invalid RPC frame length: \(length).")
        }
        guard let body = try readExact(fd: fd, count: length) else {
            throw DriverError(.driverUnavailable, "Unexpected EOF while reading RPC frame body.")
        }
        return body
    }

    private static func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var sent = 0
            while sent < data.count {
                let n = Darwin.write(fd, base.advanced(by: sent), data.count - sent)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw DriverError(.driverUnavailable, "Socket write failed (errno=\(errno)).")
                }
                if n == 0 {
                    throw DriverError(.driverUnavailable, "Socket closed during write.")
                }
                sent += n
            }
        }
    }

    private static func readExact(fd: Int32, count: Int) throws -> Data? {
        var buf = Data(count: count)
        var got = 0
        while got < count {
            let n: Int = buf.withUnsafeMutableBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return -1 }
                return Darwin.read(fd, base.advanced(by: got), count - got)
            }
            if n < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    throw DriverError(.timeout, "Timed out waiting for daemon RPC response.")
                }
                throw DriverError(.driverUnavailable, "Socket read failed (errno=\(errno)).")
            }
            if n == 0 {
                return nil
            }
            got += n
        }
        return buf
    }
}

public enum UnixSocketHelper {
    public static func makeSockAddr(path: String) throws -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = path.utf8CString
        let maxPath = MemoryLayout.size(ofValue: addr.sun_path)
        guard bytes.count <= maxPath else {
            throw DriverError(.config, "Unix socket path too long: \(path)")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { dst in
            for i in 0..<bytes.count {
                dst[i] = UInt8(bitPattern: bytes[i])
            }
        }
        return addr
    }

    public static func connect(path: String, timeoutMs: Int = 250) -> Int32? {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var nosig: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: timeoutMs / 1000, tv_usec: Int32((timeoutMs % 1000) * 1000))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        guard var addr = try? makeSockAddr(path: path) else {
            Darwin.close(fd)
            return nil
        }
        let len = socklen_t(MemoryLayout<sockaddr_un>.size)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, len)
            }
        }
        if rc != 0 {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    public static func peerCredentials(fd: Int32) -> (uid: uid_t, pid: pid_t)? {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0 else { return nil }
        var pid: pid_t = 0
        var pidLen = socklen_t(MemoryLayout<pid_t>.size)
        _ = getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &pidLen)
        return (uid, pid)
    }
}
