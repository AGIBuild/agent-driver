import Foundation

/// Thin Command Registry CLI delegating parsing to `CliArgs` and daemon IPC to `DaemonTransport`.
public final class CliClient {
    private let cliArgs: CliArgs
    private let driver: PlatformDriver
    private let transport = DaemonTransport()
    private var commands: [String: () -> Int32] = [:]

    public init(args: [String], driver: PlatformDriver) {
        self.cliArgs = CliArgs(raw: args)
        self.driver = driver
        registerCommands()
    }

    public func run() -> Int32 {
        guard let subcmd = cliArgs.positional(0) else {
            return fail(.config, "Missing subcommand.", hint: "Run 'agent-driver --help' for available commands.")
        }
        if subcmd == "-h" || subcmd == "--help" {
            printHelp()
            return ExitCode.ok.rawValue
        }
        if subcmd == "help" {
            if let topic = cliArgs.positional(1) {
                if let text = Self.subcommandHelpText(for: topic) {
                    print(text)
                    return ExitCode.ok.rawValue
                }
                return fail(.config, "Unknown subcommand '\(topic)'.", hint: "Run 'agent-driver --help' for available commands.")
            }
            printHelp()
            return ExitCode.ok.rawValue
        }
        guard let handler = commands[subcmd] else {
            return fail(.config, "Unknown subcommand '\(subcmd)'.", hint: "Run 'agent-driver --help' for available commands.")
        }
        if cliArgs.hasHelpFlag {
            if let text = Self.subcommandHelpText(for: subcmd) {
                print(text)
            } else {
                printHelp()
            }
            return ExitCode.ok.rawValue
        }
        return handler()
    }

    private func registerCommands() {
        commands["doctor"] = { [unowned self] in self.cmdDoctor() }
        commands["grant"] = { [unowned self] in self.cmdGrant() }
        commands["daemon"] = { [unowned self] in self.cmdDaemonControl() }
        commands["kill-switch"] = { [unowned self] in
            if let rc = self.validate("kill-switch") { return rc }
            return self.invokeRpc("system.kill_switch", params: [:], timeoutMs: 5000)
        }
        commands["apps"] = { [unowned self] in
            if let rc = self.validate("apps") { return rc }
            return self.invokeRpc("os.apps", params: ["running_only": !self.cliArgs.hasFlag("--all")])
        }
        commands["app"] = { [unowned self] in self.cmdApp() }
        commands["windows"] = { [unowned self] in
            if let rc = self.validate("windows") { return rc }
            var p: [String: Any] = [:]
            if let t = self.cliArgs.targetDict() { p["target"] = t }
            return self.invokeRpc("os.windows", params: p)
        }
        commands["window"] = { [unowned self] in self.cmdWindow() }
        commands["snapshot"] = { [unowned self] in self.cmdSnapshot() }
        commands["menu"] = { [unowned self] in self.cmdMenu() }
        commands["act"] = { [unowned self] in self.cmdAct() }
        commands["input"] = { [unowned self] in self.cmdInput() }
        commands["wait"] = { [unowned self] in self.cmdWait() }
        commands["adapter"] = { [unowned self] in self.cmdAdapter() }
        commands["vision"] = { [unowned self] in self.cmdVision() }
        commands["schema"] = { [unowned self] in self.cmdSchema() }
    }

    private func validate(_ subcmd: String) -> Int32? {
        guard let spec = CommandSpec.byName[subcmd] else { return nil }
        do {
            try cliArgs.validateFlags(
                subcmd: subcmd,
                valueFlags: spec.valueFlags,
                boolFlags: spec.boolFlags,
                multiValueFlags: spec.multiValueFlags,
                intFlags: spec.intFlags,
                doubleFlags: spec.doubleFlags,
                enumRules: spec.enumRules,
                includeTarget: spec.includeTarget,
                includeCommon: spec.includeCommon
            )
            return nil
        } catch let derr as DriverError {
            emit(derr.toCliEnvelope())
            return derr.errorClass.exitCode.rawValue
        } catch {
            return fail(.config, error.localizedDescription)
        }
    }

    private func cmdSchema() -> Int32 {
        if let rc = validate("schema") { return rc }
        if let topic = cliArgs.positional(1) {
            guard let spec = CommandSpec.byName[topic] else {
                return fail(.config, "Unknown subcommand '\(topic)'.", hint: "Run 'agent-driver schema' to list all commands.")
            }
            emit(["ok": true, "command": spec.toSchemaDict()])
            return ExitCode.ok.rawValue
        }
        emit(CommandSpec.fullSchemaDict())
        return ExitCode.ok.rawValue
    }

    // MARK: - Operator Commands (`doctor`, `grant`, `daemon`)

    private func cmdDoctor() -> Int32 {
        if let rc = validate("doctor") { return rc }
        let arch = driver.archName
        let isArm64 = (arch == "arm64")
        let appURL = BuildInfo.appBundleURL
        let appExists = FileManager.default.fileExists(atPath: appURL.path)
        let quarantine = appExists && (SystemExec.run("/usr/bin/xattr", ["-p", "com.apple.quarantine", appURL.path]) == 0)
        let codesignStable: Bool = {
            guard appExists else { return false }
            let res = SystemExec.capture("/usr/bin/codesign", ["-d", "-r-", appURL.path])
            return res.status == 0 && res.output.contains(BuildInfo.bundleId) && !res.output.contains("cdhash")
        }()
        let pathOk = isAgentDriverInPath()

        var daemonRunning = false
        var daemonPid: Int? = nil
        var daemonSha: String? = nil
        var perms = PermissionStatus(accessibility: false, postEvent: false, screenRecording: false)

        // Probe TCC strictly through the LaunchServices-spawned AgentDriver.app daemon (never the caller's terminal process).
        // Route through transport.call(autoStart: true) when the bundle is valid so `doctor` hot-upgrades stale daemons.
        let pingResult: [String: Any]? = {
            if appExists && !quarantine {
                if let r = (try? transport.call(method: "system.ping", params: [:], timeoutMs: 5000, autoStart: true))?["result"] as? [String: Any] {
                    return r
                }
            }
            return transport.pingRunning()
        }()

        if let r = pingResult {
            daemonRunning = true
            daemonPid = r["daemon_pid"] as? Int
            daemonSha = r["build_sha256"] as? String
            if let p = r["permissions"] as? [String: Any] {
                perms = PermissionStatus(
                    accessibility: (p["accessibility"] as? Bool) ?? false,
                    postEvent: (p["post_event"] as? Bool) ?? false,
                    screenRecording: (p["screen_recording"] as? Bool) ?? false
                )
            }
        }

        // Screen Recording is strictly Opt-in (Phase 3 Tier 2/3) — Tier 0/1 readiness never requires it
        let ready = isArm64 && appExists && !quarantine && codesignStable && perms.accessibility && perms.postEvent
        var hint: String? = nil
        if !isArm64 {
            hint = "agent-driver supports Apple Silicon (arm64) only; Intel/Rosetta is not supported."
        } else if !appExists {
            hint = "Run scripts/build-macos.sh or scripts/install.sh to install \(appURL.path)."
        } else if quarantine {
            hint = "Run: xattr -dr com.apple.quarantine '\(appURL.path)'"
        } else if !codesignStable {
            hint = "Re-sign with scripts/build-macos.sh so TCC grants survive rebuilds."
        } else if !perms.accessibility || !perms.postEvent {
            hint = "Run: agent-driver grant --wait-sec 120"
        }

        var out: [String: Any] = [
            "ok": ready,
            "platform": driver.platformName,
            "arch": arch,
            "driver_version": BuildInfo.driverVersion,
            "build_sha256": BuildInfo.buildSha256,
            "app_path": appURL.path,
            "app_exists": appExists,
            "quarantine_present": quarantine,
            "codesign_stable": codesignStable,
            "tcc_ax": perms.accessibility,
            "tcc_post_event": perms.postEvent,
            "tcc_screen_recording": perms.screenRecording,
            "vision_ready": perms.screenRecording,
            "daemon_running": daemonRunning,
            "path_ok": pathOk,
            "log_path": BuildInfo.logPath
        ]
        if let dp = daemonPid { out["daemon_pid"] = dp }
        if let ds = daemonSha { out["daemon_sha256"] = ds }
        if let h = hint { out["hint"] = h }
        emit(out)
        return ready ? ExitCode.ok.rawValue : ExitCode.error.rawValue
    }

    private func cmdGrant() -> Int32 {
        if let rc = validate("grant") { return rc }
        let waitSec = cliArgs.intValue("--wait-sec") ?? 120
        let withVision = cliArgs.hasFlag("--with-vision")
        let appURL = BuildInfo.appBundleURL
        guard FileManager.default.fileExists(atPath: appURL.path) else {
            return fail(.driverUnavailable, "AgentDriver.app not found at \(appURL.path).", hint: "Run scripts/build-macos.sh first.")
        }

        func probeTrust() -> (ax: Bool, post: Bool, screen: Bool) {
            if let resp = try? transport.call(method: "system.ping", params: [:], timeoutMs: 2500),
               let r = resp["result"] as? [String: Any],
               let p = r["permissions"] as? [String: Any] {
                return (
                    (p["accessibility"] as? Bool) ?? false,
                    (p["post_event"] as? Bool) ?? false,
                    (p["screen_recording"] as? Bool) ?? false
                )
            }
            return (false, false, false)
        }

        func isSatisfied(_ s: (ax: Bool, post: Bool, screen: Bool)) -> Bool {
            s.ax && s.post && (!withVision || s.screen)
        }

        let initial = probeTrust()
        if isSatisfied(initial) {
            emit(["ok": true, "tcc_ax": initial.ax, "tcc_post_event": initial.post, "tcc_screen_recording": initial.screen, "already_granted": true])
            return ExitCode.ok.rawValue
        }

        _ = SystemExec.run("/usr/bin/open", ["-R", appURL.path])
        let deadline = Date().addingTimeInterval(TimeInterval(waitSec))
        var openedAx = false
        var openedInput = false
        var openedScreen = false
        let totalSteps = withVision ? 3 : 2

        while Date() < deadline {
            let status = probeTrust()
            if isSatisfied(status) {
                transport.shutdownIfRunning(reason: "upgrade")
                emit(["ok": true, "tcc_ax": status.ax, "tcc_post_event": status.post, "tcc_screen_recording": status.screen, "daemon_restarted": true])
                return ExitCode.ok.rawValue
            }
            let remaining = max(0, Int(deadline.timeIntervalSinceNow))
            if !status.ax && !openedAx {
                openedAx = true
                fputs("[1/\(totalSteps)] Accessibility required: enable AgentDriver.app in Privacy & Security -> Accessibility. (\(remaining)s left)\n", stderr)
                _ = SystemExec.run("/usr/bin/open", ["x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"])
            } else if status.ax && !status.post && !openedInput {
                openedInput = true
                fputs("[2/\(totalSteps)] Input Monitoring required: enable AgentDriver.app in Privacy & Security -> Input Monitoring. (\(remaining)s left)\n", stderr)
                _ = SystemExec.run("/usr/bin/open", ["x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"])
            } else if withVision && status.ax && status.post && !status.screen && !openedScreen {
                openedScreen = true
                fputs("[3/\(totalSteps)] Screen Recording (Opt-in Vision): enable AgentDriver.app in Privacy & Security -> Screen & System Audio Recording. (\(remaining)s left)\n", stderr)
                _ = SystemExec.run("/usr/bin/open", ["x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"])
            }
            Thread.sleep(forTimeInterval: 1.5)
            transport.shutdownIfRunning(reason: "upgrade")
        }

        let finalStatus = probeTrust()
        var missing: [String] = []
        if !finalStatus.ax { missing.append("accessibility") }
        if !finalStatus.post { missing.append("input_monitoring") }
        if withVision && !finalStatus.screen { missing.append("screen_recording") }
        return fail(
            .timeout,
            "Timed out waiting for macOS TCC consent (\(waitSec)s).",
            hint: "Enable AgentDriver.app for: \(missing.joined(separator: ", ")), then re-run 'agent-driver doctor'.",
            data: ["missing_permissions": missing]
        )
    }

    private func cmdDaemonControl() -> Int32 {
        if let rc = validate("daemon") { return rc }
        let action = cliArgs.positional(1) ?? "status"
        switch action {
        case "stop":
            guard let ping = transport.pingRunning() else {
                emit(["ok": true, "shutting_down": false, "already_stopped": true])
                return ExitCode.ok.rawValue
            }
            let daemonPid = (ping["daemon_pid"] as? Int).map { Int32($0) }
            let rc = invokeRpc("system.shutdown", params: ["reason": "manual"], timeoutMs: 5000, autoStart: false)
            if rc == ExitCode.ok.rawValue {
                transport.waitUntilDaemonExits(pid: daemonPid, timeoutSec: 2.5)
            }
            return rc
        case "restart":
            transport.shutdownIfRunning(reason: "manual")
            return invokeRpc("system.ping", params: [:], timeoutMs: 5000)
        case "status": return invokeRpc("system.ping", params: [:], timeoutMs: 3000, autoStart: false)
        default: return fail(.config, "Unknown daemon action '\(action)'. Expected stop|restart|status.")
        }
    }

    // MARK: - Phase 1 Command Adapters

    private func normalizedEnumValue(_ flag: String) -> String? {
        cliArgs.value(flag)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func cmdApp() -> Int32 {
        if let rc = validate("app") { return rc }
        guard let target = cliArgs.targetDict() else { return fail(.config, "app requires --app <name|bundle_id> or --pid <pid>.", hint: "Run 'agent-driver app --help' for usage.") }
        guard let op = normalizedEnumValue("--op") else { return fail(.config, "app requires --op launch|activate|hide|unhide|quit.") }
        var params: [String: Any] = ["target": target, "op": op, "force": cliArgs.hasFlag("--force")]
        cliArgs.attachCommonParams(&params)
        return invokeRpc("os.app", params: params)
    }

    private func cmdWindow() -> Int32 {
        if let rc = validate("window") { return rc }
        guard let target = cliArgs.targetDict() else { return fail(.config, "window requires --app <name|bundle_id> or --pid <pid>.", hint: "Run 'agent-driver window --help' for usage.") }
        guard let op = normalizedEnumValue("--op") else { return fail(.config, "window requires --op focus|raise|move|resize|minimize|unminimize|close.") }
        var params: [String: Any] = ["target": target, "op": op, "force": cliArgs.hasFlag("--force")]
        do {
            if let rect = try cliArgs.rectDict("--rect") { params["rect"] = rect }
        } catch let derr as DriverError {
            emit(derr.toCliEnvelope())
            return derr.errorClass.exitCode.rawValue
        } catch {
            return fail(.config, error.localizedDescription)
        }
        cliArgs.attachCommonParams(&params)
        return invokeRpc("os.window_op", params: params)
    }

    private func cmdSnapshot() -> Int32 {
        if let rc = validate("snapshot") { return rc }
        guard let target = cliArgs.targetDict() else { return fail(.config, "snapshot requires --app <name|bundle_id> or --pid <pid>.", hint: "Run 'agent-driver snapshot --help' for usage.") }
        var params: [String: Any] = ["target": target]
        if let sc = cliArgs.value("--scope") { params["scope"] = sc }
        if let off = cliArgs.intValue("--offset") { params["offset"] = off }
        if let br = cliArgs.intValue("--base-rev") { params["base_rev"] = br }
        if cliArgs.hasFlag("--diff") { params["diff"] = true }
        if let q = cliArgs.value("--query") { params["query"] = q }
        if let mn = cliArgs.intValue("--max-nodes") { params["max_nodes"] = mn }
        if let vb = cliArgs.intValue("--visit-budget") { params["visit_budget"] = vb }
        if let md = cliArgs.intValue("--max-depth") { params["max_depth"] = md }
        if let mc = cliArgs.intValue("--max-chars") { params["max_chars"] = mc }
        if let mv = cliArgs.intValue("--max-val-chars") { params["max_val_chars"] = mv }
        if cliArgs.hasFlag("--include-bounds") { params["include_bounds"] = true }
        cliArgs.attachCommonParams(&params)
        return invokeRpc("ui.snapshot", params: params)
    }

    private func cmdMenu() -> Int32 {
        if let rc = validate("menu") { return rc }
        guard let target = cliArgs.targetDict() else { return fail(.config, "menu requires --app <name|bundle_id> or --pid <pid>.", hint: "Run 'agent-driver menu --help' for usage.") }
        let path = cliArgs.multiValues("--path")
        guard !path.isEmpty else { return fail(.config, "menu requires --path <Menu> <Item> ...") }
        var params: [String: Any] = ["target": target, "path": path, "return_diff": !cliArgs.hasFlag("--no-diff")]
        if let sm = cliArgs.intValue("--settle-ms") { params["settle_ms"] = sm }
        cliArgs.attachCommonParams(&params)
        return invokeRpc("ui.menu", params: params)
    }

    private func cmdAct() -> Int32 {
        if let rc = validate("act") { return rc }
        guard let target = cliArgs.targetDict() else { return fail(.config, "act requires --app <name|bundle_id> or --pid <pid>.", hint: "Run 'agent-driver act --help' for usage.") }
        guard let rev = cliArgs.intValue("--rev"), let ref = cliArgs.value("--ref"), let op = normalizedEnumValue("--op") else {
            return fail(.config, "act requires --rev <n> --ref <@eN> --op <press|toggle|select|focus|set_value|read|scroll_to_visible|increment|decrement|confirm|show_menu|click|double_click|right_click>.")
        }
        var params: [String: Any] = ["target": target, "rev": rev, "ref": ref, "op": op, "return_diff": !cliArgs.hasFlag("--no-diff")]
        do {
            if let val = try cliArgs.resolveValueArg() { params["value"] = val }
        } catch let derr as DriverError {
            emit(derr.toCliEnvelope())
            return derr.errorClass.exitCode.rawValue
        } catch {
            return fail(.config, error.localizedDescription)
        }
        if let sm = cliArgs.intValue("--settle-ms") { params["settle_ms"] = sm }
        cliArgs.attachCommonParams(&params)
        return invokeRpc("ui.act", params: params)
    }

    private func cmdInput() -> Int32 {
        if let rc = validate("input") { return rc }
        guard let target = cliArgs.targetDict() else { return fail(.config, "input requires --app <name|bundle_id> or --pid <pid>.", hint: "Run 'agent-driver input --help' for usage.") }
        guard let op = normalizedEnumValue("--op") else { return fail(.config, "input requires --op type|paste|hotkey|key_press|click_xy|drag_xy|scroll_xy|release_all.") }
        var params: [String: Any] = [
            "target": target,
            "op": op,
            "restore_focus": !cliArgs.hasFlag("--no-restore-focus"),
            "allow_focus_fallback": !cliArgs.hasFlag("--no-focus-fallback"),
            "return_diff": cliArgs.hasFlag("--return-diff")
        ]
        do {
            if let val = try cliArgs.resolveValueArg() ?? cliArgs.value("--text") { params["text"] = val }
        } catch let derr as DriverError {
            emit(derr.toCliEnvelope())
            return derr.errorClass.exitCode.rawValue
        } catch {
            return fail(.config, error.localizedDescription)
        }
        if let keys = cliArgs.value("--keys") { params["keys"] = keys }
        if let x = cliArgs.intValue("--x") { params["x"] = x }
        if let y = cliArgs.intValue("--y") { params["y"] = y }
        if let dx = cliArgs.intValue("--dx") { params["dx"] = dx }
        if let dy = cliArgs.intValue("--dy") { params["dy"] = dy }
        if let sm = cliArgs.intValue("--settle-ms") { params["settle_ms"] = sm }
        cliArgs.attachCommonParams(&params)
        return invokeRpc("ui.input", params: params)
    }

    private func cmdWait() -> Int32 {
        if let rc = validate("wait") { return rc }
        let watchFile = cliArgs.value("--watch-file")
        let defaultUntil = (watchFile != nil) ? "file_change" : "ax_change"
        let until = normalizedEnumValue("--until") ?? defaultUntil
        let isFileWait = (watchFile != nil) || until == "file_change" || until == "file_changed"
        let target = cliArgs.targetDict()
        if !isFileWait && target == nil {
            return fail(.config, "wait requires --app <name|bundle_id> or --pid <pid> (or --until file_change --watch-file <path>).", hint: "Run 'agent-driver wait --help' for usage.")
        }
        let timeoutMs = cliArgs.intValue("--timeout-ms") ?? 10000
        let stallMs = cliArgs.intValue("--stall-ms") ?? 5000
        var params: [String: Any] = ["until": until, "timeout_ms": timeoutMs, "stall_ms": stallMs]
        if let target = target { params["target"] = target }
        if let wf = watchFile { params["watch_file"] = wf }
        if let txt = cliArgs.value("--text") { params["text"] = txt }
        cliArgs.attachCommonParams(&params)
        return invokeRpc("ui.wait", params: params, timeoutMs: timeoutMs + 5000)
    }

    // MARK: - Phase 2 (`adapter`) & Phase 3 (`vision`) Command Adapters

    private func cmdAdapter() -> Int32 {
        let action = (cliArgs.positional(1) ?? "list").lowercased()
        switch action {
        case "list":
            do {
                try cliArgs.validateFlags(subcmd: "adapter list")
            } catch let derr as DriverError {
                emit(derr.toCliEnvelope())
                return derr.errorClass.exitCode.rawValue
            } catch {
                return fail(.config, error.localizedDescription)
            }
            return invokeRpc("adapter.list", params: [:])
        case "exec":
            if let rc = validate("adapter") { return rc }
            guard let name = cliArgs.value("--name") ?? cliArgs.positional(2), !name.isEmpty else {
                return fail(.config, "adapter exec requires --name <adapter_name>.", hint: "Run 'agent-driver adapter list' to see allowlisted adapters.")
            }
            var params: [String: Any] = ["name": name]
            if let t = cliArgs.targetDict() { params["target"] = t }
            if let rawJson = cliArgs.value("--args-json") {
                guard let data = rawJson.data(using: .utf8), let parsed = JsonCodec.parseDict(data) else {
                    return fail(.config, "Invalid JSON passed to --args-json.")
                }
                params["args"] = parsed
            }
            cliArgs.attachCommonParams(&params)
            return invokeRpc("adapter.exec", params: params, timeoutMs: 20000)
        default:
            return fail(.config, "Unknown adapter action '\(action)'. Expected list|exec.")
        }
    }

    private func cmdVision() -> Int32 {
        let action = (cliArgs.positional(1) ?? "").lowercased()
        guard action == "capture" || action == "ocr" else {
            return fail(.config, "Unknown vision action '\(action)'. Expected capture|ocr.", hint: "Run 'agent-driver vision --help' for usage.")
        }
        if let spec = CommandSpec.byName["vision"] {
            let captureFlags: Set<String> = ["--format", "--out", "--max-dim"]
            let ocrFlags: Set<String> = ["--lang", "--min-confidence", "--keep-image"]
            let activeFlags = (action == "capture") ? captureFlags : ocrFlags
            do {
                try cliArgs.validateFlags(
                    subcmd: "vision \(action)",
                    valueFlags: spec.valueFlags.intersection(activeFlags),
                    boolFlags: spec.boolFlags.intersection(activeFlags),
                    intFlags: spec.intFlags.intersection(activeFlags),
                    doubleFlags: spec.doubleFlags.intersection(activeFlags),
                    enumRules: spec.enumRules.filter { activeFlags.contains($0.key) },
                    includeTarget: spec.includeTarget,
                    includeCommon: spec.includeCommon
                )
            } catch let derr as DriverError {
                emit(derr.toCliEnvelope())
                return derr.errorClass.exitCode.rawValue
            } catch {
                return fail(.config, error.localizedDescription)
            }
        }
        guard let target = cliArgs.targetDict() else {
            return fail(.config, "vision \(action) requires --app <name|bundle_id> or --pid <pid>.", hint: "Run 'agent-driver vision --help' for usage.")
        }
        switch action {
        case "capture":
            var params: [String: Any] = ["target": target]
            if let fmt = normalizedEnumValue("--format") { params["format"] = fmt }
            if let out = cliArgs.value("--out") { params["output_path"] = out }
            if let md = cliArgs.intValue("--max-dim") { params["max_dim"] = md }
            cliArgs.attachCommonParams(&params)
            return invokeRpc("vision.capture", params: params, timeoutMs: 15000)
        case "ocr":
            var params: [String: Any] = ["target": target, "keep_image": cliArgs.hasFlag("--keep-image")]
            if let langs = cliArgs.value("--lang") {
                params["languages"] = langs.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
            }
            if let conf = cliArgs.doubleValue("--min-confidence") { params["min_confidence"] = conf }
            cliArgs.attachCommonParams(&params)
            return invokeRpc("vision.ocr", params: params, timeoutMs: 20000)
        default:
            return fail(.config, "Unknown vision action '\(action)'. Expected capture|ocr.")
        }
    }

    // MARK: - Envelope Rendering

    private func invokeRpc(_ method: String, params: [String: Any], timeoutMs: Int = 10000, autoStart: Bool = true) -> Int32 {
        do {
            let resp = try transport.call(
                method: method,
                params: params,
                timeoutMs: timeoutMs,
                autoStart: autoStart,
                forceRestart: cliArgs.hasFlag("--force-restart")
            )
            if let result = resp["result"] as? [String: Any] {
                emit(result)
                return ExitCode.ok.rawValue
            }
            if let err = resp["error"] as? [String: Any] {
                let data = (err["data"] as? [String: Any]) ?? [:]
                let ec = (data["error_class"] as? String) ?? "action_failed"
                let exitInt = (data["exit_code"] as? Int) ?? Int(ExitCode.error.rawValue)
                var flat: [String: Any] = [
                    "ok": false,
                    "error_class": ec,
                    "code": (err["code"] as? Int) ?? -32011,
                    "message": (err["message"] as? String) ?? "Unknown RPC error"
                ]
                for (k, v) in data where k != "exit_code" && flat[k] == nil {
                    flat[k] = v
                }
                emit(flat)
                return Int32(exitInt)
            }
            return fail(.driverUnavailable, "Daemon returned an empty RPC response.")
        } catch let derr as DriverError {
            emit(derr.toCliEnvelope())
            return derr.errorClass.exitCode.rawValue
        } catch {
            return fail(.driverUnavailable, error.localizedDescription)
        }
    }

    private func emit(_ dict: [String: Any]) {
        print(JsonCodec.serialize(dict, pretty: cliArgs.pretty))
    }

    private func fail(_ ec: ErrorClass, _ msg: String, hint: String? = nil, data: [String: Any] = [:]) -> Int32 {
        let derr = DriverError(ec, msg, hint: hint, data: data)
        emit(derr.toCliEnvelope())
        return ec.exitCode.rawValue
    }

    private func isAgentDriverInPath() -> Bool {
        let pathEnv = ProcessInfo.processInfo.environment["PATH"] ?? ""
        return pathEnv.split(separator: ":").contains { FileManager.default.isExecutableFile(atPath: "\($0)/agent-driver") }
    }

    private func printHelp() {
        print("""
        agent-driver \(BuildInfo.driverVersion) (protocol v\(BuildInfo.protocolVersion), macOS arm64)

        Commands (run 'agent-driver <command> --help' or 'agent-driver schema [command]' for full options):
          doctor                                    Health, codesign & TCC check (ensures latest daemon)
          grant [--wait-sec 120] [--with-vision]    Guided Accessibility + Input Monitoring (+ opt-in Vision) consent
          daemon <status|stop|restart>              Inspect or stop/restart the background daemon (stop is idempotent)
          apps [--all]                              List running GUI applications
          app --app <name|id> --op <op> [--force]   launch|activate|hide|unhide|quit
          windows [--app <name|id>]                 List windows with geometry, AX titles & occlusion
          window --app <name|id> --op <op> [--window-id N] [--rect=x,y,w,h]
                                                    focus|raise|move|resize|minimize|unminimize|close
          snapshot --app <name|id> [--window-id N] [--diff] [--scope @eN --offset N] [--query Q]
                                                    Capture compact @eN semantic tree or incremental diff
          menu --app <name|id> --path <M> <Item>    Invoke macOS Menu Bar item directly (works on 0-window apps)
          act --app <name|id> --rev N --ref @eN --op <op> [--value V|-]
                                                    press|toggle|select|focus|set_value|read|scroll_to_visible|increment|decrement|confirm|show_menu|click|double_click|right_click
          input --app <name|id> --op <op> [--text T|--keys K|--x X --y Y] [--return-diff] [--idempotency-key K]
                                                    type (background post_to_pid)|paste (clipboard+focus guard)|hotkey|key_press|click_xy|drag_xy|scroll_xy|release_all
          wait [--app <name|id>] --until <cond> [--watch-file P] [--text T]
                                                    Event-driven wait: ax_change|idle|text|file_change (AXObserver + kqueue)
          adapter <list|exec --name N [--app A]>    Run allowlisted Phase 2 in-process adapters (workspace.summary, ide.probe)
          vision <capture|ocr> --app <name|id> [--out P]
                                                    Opt-in Phase 3 local ScreenCaptureKit + Vision OCR (@oN)
          kill-switch                               Emergency stop waits & release all held keys
          schema [command]                          Emit machine-readable JSON schema of CLI commands & options

        Common flags: --pretty | --compact | --window-id <id> | --idempotency-key <key> | --allow-self-control | --ignore-human-idle
        Exit codes: 0=ok, 1=error, 2=timeout/stalled, 3=circuit_breaker, 4=interactive_blocker, 5=human_override
        """)
    }

    public static func subcommandHelpText(for subcmd: String) -> String? {
        CommandSpec.byName[subcmd]?.renderHelp()
    }
}
