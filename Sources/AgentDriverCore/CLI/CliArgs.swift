import Foundation

/// Single-owner CLI argument parser supporting `--flag=val` (including negative coords), stdin `-`, and `--value-file`.
public struct CliArgs {
    public let raw: [String]

    public init(raw: [String]) {
        self.raw = raw
    }

    public var pretty: Bool {
        hasFlag("--pretty") && !hasFlag("--compact")
    }

    private func advancePastOption(
        at i: Int,
        valueFlags: Set<String> = CommandSpec.allValueFlags,
        multiValueFlags: Set<String> = CommandSpec.allMultiValueFlags
    ) -> Int {
        let tok = raw[i]
        if tok.contains("=") { return i + 1 }
        if multiValueFlags.contains(tok) {
            var j = i + 1
            while j < raw.count && !raw[j].hasPrefix("--") && raw[j] != "-h" {
                j += 1
            }
            return j
        }
        if valueFlags.contains(tok) {
            return min(raw.count, i + 2)
        }
        return i + 1
    }

    public func positional(
        _ index: Int,
        valueFlags: Set<String> = CommandSpec.allValueFlags,
        multiValueFlags: Set<String> = CommandSpec.allMultiValueFlags
    ) -> String? {
        var count = 0
        var i = 1
        while i < raw.count {
            let a = raw[i]
            if a == "--" { break }
            if a == "-h" || a == "--help" {
                if index == 0 && count == 0 { return a }
                i += 1
                continue
            }
            if a.hasPrefix("-") && a != "-" {
                i = advancePastOption(at: i, valueFlags: valueFlags, multiValueFlags: multiValueFlags)
                continue
            }
            if count == index { return a }
            count += 1
            i += 1
        }
        return nil
    }

    public var hasHelpFlag: Bool {
        var i = 1
        while i < raw.count {
            let tok = raw[i]
            if tok == "--" { break }
            if tok == "-h" || tok == "--help" { return true }
            if tok.hasPrefix("-") && tok != "-" {
                i = advancePastOption(at: i)
                continue
            }
            i += 1
        }
        return false
    }

    /// Strictly validates CLI options for `subcmd`, rejecting unknown options, invalid/non-finite numbers, and invalid enum values with `-32001 (config)`.
    public func validateFlags(
        subcmd: String,
        valueFlags: Set<String> = [],
        boolFlags: Set<String> = [],
        multiValueFlags: Set<String> = [],
        intFlags: Set<String> = [],
        doubleFlags: Set<String> = [],
        enumRules: [String: (allowed: [String], accepted: Set<String>)] = [:],
        includeTarget: Bool = false,
        includeCommon: Bool = false
    ) throws {
        var allowedBool: Set<String> = ["--pretty", "--compact", "--force-restart", "-h", "--help"]
        allowedBool.formUnion(boolFlags)
        var allowedValue: Set<String> = valueFlags
        var allowedInts: Set<String> = intFlags
        if includeTarget {
            for opt in CommandSpec.targetOptionSpecs {
                allowedValue.insert(opt.flag)
                if opt.valueType == .int { allowedInts.insert(opt.flag) }
            }
        }
        if includeCommon {
            for opt in CommandSpec.commonOptionSpecs {
                if opt.kind == .bool {
                    allowedBool.insert(opt.flag)
                } else {
                    allowedValue.insert(opt.flag)
                    if opt.valueType == .int { allowedInts.insert(opt.flag) }
                }
            }
        }

        var i = 1
        while i < raw.count {
            let tok = raw[i]
            if tok == "--" { break }
            if tok.hasPrefix("-") && tok != "-" {
                let eqIdx = tok.firstIndex(of: "=")
                let flagName = eqIdx.map { String(tok[..<$0]) } ?? tok
                if multiValueFlags.contains(flagName) {
                    if eqIdx != nil {
                        i += 1
                    } else {
                        i += 1
                        while i < raw.count && !raw[i].hasPrefix("--") && raw[i] != "-h" {
                            i += 1
                        }
                    }
                    continue
                }
                if allowedValue.contains(flagName) {
                    let rawVal: String
                    if let eq = eqIdx {
                        rawVal = String(tok[tok.index(after: eq)...])
                        i += 1
                    } else {
                        guard i + 1 < raw.count else {
                            throw DriverError(
                                .config,
                                "Option '\(flagName)' for '\(subcmd)' requires a value.",
                                hint: "Run 'agent-driver \(subcmd) --help' to see valid options."
                            )
                        }
                        rawVal = raw[i + 1]
                        i += 2
                    }
                    if allowedInts.contains(flagName), Int(rawVal) == nil {
                        throw DriverError(
                            .config,
                            "Option '\(flagName)' for '\(subcmd)' requires an integer, got '\(rawVal)'.",
                            hint: "Pass a valid integer for \(flagName)."
                        )
                    }
                    if doubleFlags.contains(flagName) {
                        guard let parsedDouble = Double(rawVal), parsedDouble.isFinite else {
                            throw DriverError(
                                .config,
                                "Option '\(flagName)' for '\(subcmd)' requires a finite number, got '\(rawVal)'.",
                                hint: "Pass a valid finite numeric value for \(flagName)."
                            )
                        }
                    }
                    if let rule = enumRules[flagName] {
                        let norm = rawVal.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        if !rule.accepted.contains(norm) {
                            throw DriverError(
                                .config,
                                "Invalid value '\(rawVal)' for '\(flagName)' in '\(subcmd)'.",
                                hint: "Valid values for \(flagName): \(rule.allowed.joined(separator: ", "))."
                            )
                        }
                    }
                    continue
                }
                if allowedBool.contains(flagName) {
                    if eqIdx != nil {
                        throw DriverError(
                            .config,
                            "Flag '\(flagName)' for '\(subcmd)' does not accept a value.",
                            hint: "Run 'agent-driver \(subcmd) --help' to see valid options."
                        )
                    }
                    i += 1
                    continue
                }
                throw DriverError(
                    .config,
                    "Unknown option '\(flagName)' for '\(subcmd)'.",
                    hint: "Run 'agent-driver \(subcmd) --help' to see valid options."
                )
            }
            i += 1
        }
    }

    public func hasFlag(_ flag: String) -> Bool {
        var i = 1
        while i < raw.count {
            let tok = raw[i]
            if tok == "--" { break }
            if tok == flag { return true }
            if tok.hasPrefix("-") && tok != "-" {
                i = advancePastOption(at: i)
                continue
            }
            i += 1
        }
        return false
    }

    public func value(_ flag: String) -> String? {
        let prefix = "\(flag)="
        var i = 1
        while i < raw.count {
            let tok = raw[i]
            if tok == "--" { break }
            if tok.hasPrefix(prefix) {
                return String(tok.dropFirst(prefix.count))
            }
            if tok == flag {
                return (i + 1 < raw.count) ? raw[i + 1] : nil
            }
            if tok.hasPrefix("-") && tok != "-" {
                i = advancePastOption(at: i)
                continue
            }
            i += 1
        }
        return nil
    }

    public func intValue(_ flag: String) -> Int? {
        value(flag).flatMap { Int($0) }
    }

    public func doubleValue(_ flag: String) -> Double? {
        value(flag).flatMap { Double($0) }.flatMap { $0.isFinite ? $0 : nil }
    }

    public func multiValues(_ flag: String) -> [String] {
        let prefix = "\(flag)="
        var out: [String] = []
        var i = 1
        while i < raw.count {
            let tok = raw[i]
            if tok == "--" { break }
            if tok.hasPrefix(prefix) {
                let v = String(tok.dropFirst(prefix.count))
                if !v.isEmpty { out.append(v) }
                i += 1
                continue
            }
            if tok == flag {
                var j = i + 1
                while j < raw.count && !raw[j].hasPrefix("--") && raw[j] != "-h" {
                    out.append(raw[j])
                    j += 1
                }
                i = j
                continue
            }
            if tok.hasPrefix("-") && tok != "-" {
                i = advancePastOption(at: i)
                continue
            }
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

    public func resolveValueArg() throws -> String? {
        if let vf = value("--value-file") {
            let expanded = (vf as NSString).expandingTildeInPath
            do {
                return try String(contentsOfFile: expanded, encoding: .utf8)
            } catch {
                throw DriverError(
                    .config,
                    "Failed to read --value-file '\(expanded)': \(error.localizedDescription)",
                    hint: "Verify the file exists, is readable, and contains valid UTF-8 text."
                )
            }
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
