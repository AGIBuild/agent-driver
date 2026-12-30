import Foundation

/// Single-owner CLI argument parser supporting `--flag=val` (including negative coords), stdin `-`, and `--value-file`.
public struct CliArgs {
    public let raw: [String]

    public init(raw: [String]) {
        self.raw = raw
    }

    public var pretty: Bool {
        raw.contains("--pretty") && !raw.contains("--compact")
    }

    public func positional(_ index: Int) -> String? {
        var count = 0
        for a in raw.dropFirst() {
            if a == "-h" || a == "--help" {
                if index == 0 { return a }
                continue
            }
            if a.hasPrefix("-") { continue }
            if count == index { return a }
            count += 1
        }
        return nil
    }

    public func hasFlag(_ flag: String) -> Bool {
        raw.contains(flag)
    }

    public func value(_ flag: String) -> String? {
        let prefix = "\(flag)="
        for (i, a) in raw.enumerated() {
            if a.hasPrefix(prefix) {
                return String(a.dropFirst(prefix.count))
            }
            if a == flag, i + 1 < raw.count {
                return raw[i + 1]
            }
        }
        return nil
    }

    public func intValue(_ flag: String) -> Int? {
        value(flag).flatMap { Int($0) }
    }

    public func doubleValue(_ flag: String) -> Double? {
        value(flag).flatMap { Double($0) }
    }

    public func multiValues(_ flag: String) -> [String] {
        guard let idx = raw.firstIndex(of: flag) else { return [] }
        var out: [String] = []
        var i = idx + 1
        while i < raw.count && !raw[i].hasPrefix("--") {
            out.append(raw[i])
            i += 1
        }
        return out
    }

    /// Parses `--rect=x,y,w,h` (or `--rect x,y,w,h`), supporting negative multi-display coordinates.
    public func rectDict(_ flag: String = "--rect") throws -> [String: Int]? {
        guard let rectStr = value(flag) else { return nil }
        let parts = rectStr.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 4 else {
            throw DriverError(.config, "Invalid \(flag) '\(rectStr)'. Expected \(flag)=x,y,w,h (supports negative x,y).")
        }
        return ["x": parts[0], "y": parts[1], "w": parts[2], "h": parts[3]]
    }

    public func resolveValueArg() -> String? {
        if let vf = value("--value-file") {
            let expanded = (vf as NSString).expandingTildeInPath
            return try? String(contentsOfFile: expanded, encoding: .utf8)
        }
        if let v = value("--value") {
            if v == "-" {
                let data = FileHandle.standardInput.readDataToEndOfFile()
                return String(data: data, encoding: .utf8)
            }
            return v
        }
        return nil
    }

    public func targetDict() -> [String: Any]? {
        var d: [String: Any] = [:]
        if let app = value("--app") { d["app"] = app }
        if let bid = value("--bundle-id") { d["bundle_id"] = bid }
        if let pid = intValue("--pid") { d["pid"] = pid }
        if let wid = intValue("--window-id") { d["window_id"] = wid }
        if let w = value("--window") { d["window"] = w }
        return d.isEmpty ? nil : d
    }

    public func attachCommonParams(_ params: inout [String: Any]) {
        if hasFlag("--allow-self-control") { params["allow_self_control"] = true }
        if hasFlag("--ignore-human-idle") { params["ignore_human_idle"] = true }
        if hasFlag("--keep-a11y") { params["keep_a11y"] = true }
        if let idem = value("--idempotency-key") { params["idempotency_key"] = idem }

        let env = ProcessInfo.processInfo.environment
        var hints: [String: String] = [:]
        for k in ["TERM_PROGRAM", "CURSOR_TRACE_ID", "CURSOR_AGENT", "VSCODE_PID", "COPILOT_CLI"] {
            if let v = env[k], !v.isEmpty { hints[k] = v }
        }
        if !hints.isEmpty { params["caller_env_hints"] = hints }
    }
}

/// Single-owner helper for invoking fixed system executables (never passes user input to a shell).
public enum SystemExec {
    public static func run(_ executablePath: String, _ arguments: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executablePath)
        p.arguments = arguments
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            p.waitUntilExit()
            return p.terminationStatus
        } catch {
            return -1
        }
    }

    public static func capture(_ executablePath: String, _ arguments: [String]) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executablePath)
        p.arguments = arguments
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do {
            try p.run()
            p.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
        } catch {
            return (-1, "")
        }
    }
}
