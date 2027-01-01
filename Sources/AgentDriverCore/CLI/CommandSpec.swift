import Foundation

/// Single source of truth for every CLI subcommand's flags, validation rules, `--help` rendering,
/// and machine-readable `agent-driver schema` introspection.
public struct OptionSpec {
    public enum Kind: String {
        case bool
        case value
        case multiValue = "multi_value"
    }

    public enum ValueType: String {
        case string
        case int
        case double
    }

    public let flag: String
    public let kind: Kind
    public let valueType: ValueType
    public let placeholder: String?
    public let description: String
    public let enumValues: [String]?
    public let enumAliases: [String]

    public init(
        _ flag: String,
        kind: Kind = .value,
        valueType: ValueType = .string,
        placeholder: String? = nil,
        description: String,
        enumValues: [String]? = nil,
        enumAliases: [String] = []
    ) {
        self.flag = flag
        self.kind = kind
        self.valueType = valueType
        self.placeholder = placeholder
        self.description = description
        self.enumValues = enumValues
        self.enumAliases = enumAliases
    }

    public func toSchemaDict() -> [String: Any] {
        var d: [String: Any] = [
            "flag": flag,
            "kind": kind.rawValue,
            "description": description
        ]
        if valueType != .string { d["type"] = valueType.rawValue }
        if let ph = placeholder { d["placeholder"] = ph }
        if let ev = enumValues, !ev.isEmpty { d["enum"] = ev }
        return d
    }

    public var compactTypeValue: Any {
        if let ev = enumValues, !ev.isEmpty { return ev }
        switch kind {
        case .bool: return "bool"
        case .multiValue: return "string[]"
        case .value: return valueType.rawValue
        }
    }
}

public struct CommandSpec {
    public let name: String
    public let usage: String
    public let summary: String
    public let options: [OptionSpec]
    public let includeTarget: Bool
    public let includeCommon: Bool
    public let notes: [String]
    public let examples: [String]

    public init(
        name: String,
        usage: String,
        summary: String,
        options: [OptionSpec] = [],
        includeTarget: Bool = false,
        includeCommon: Bool = false,
        notes: [String] = [],
        examples: [String] = []
    ) {
        self.name = name
        self.usage = usage
        self.summary = summary
        self.options = options
        self.includeTarget = includeTarget
        self.includeCommon = includeCommon
        self.notes = notes
        self.examples = examples
    }

    public var valueFlags: Set<String> {
        Set(options.filter { $0.kind == .value }.map { $0.flag })
    }

    public var boolFlags: Set<String> {
        Set(options.filter { $0.kind == .bool }.map { $0.flag })
    }

    public var multiValueFlags: Set<String> {
        Set(options.filter { $0.kind == .multiValue }.map { $0.flag })
    }

    public var intFlags: Set<String> {
        var set = Set(options.filter { $0.kind == .value && $0.valueType == .int }.map { $0.flag })
        if includeTarget {
            set.formUnion(Self.targetOptionSpecs.filter { $0.valueType == .int }.map { $0.flag })
        }
        return set
    }

    public var doubleFlags: Set<String> {
        Set(options.filter { $0.kind == .value && $0.valueType == .double }.map { $0.flag })
    }

    public var enumRules: [String: (allowed: [String], accepted: Set<String>)] {
        var rules: [String: (allowed: [String], accepted: Set<String>)] = [:]
        for opt in options {
            if let ev = opt.enumValues, !ev.isEmpty {
                var accepted = Set(ev.map { $0.lowercased() })
                accepted.formUnion(opt.enumAliases.map { $0.lowercased() })
                rules[opt.flag] = (allowed: ev, accepted: accepted)
            }
        }
        return rules
    }

    public func renderHelp() -> String {
        var lines: [String] = ["Usage: \(usage)", "", summary]
        if !options.isEmpty {
            lines.append("")
            lines.append("Options:")
            for opt in options {
                let lhs = opt.placeholder.map { "\(opt.flag) \($0)" } ?? opt.flag
                let pad = lhs.count < 22 ? String(repeating: " ", count: 22 - lhs.count) : "  "
                var desc = opt.description
                if let ev = opt.enumValues, !ev.isEmpty {
                    desc += " [\(ev.joined(separator: "|"))]"
                }
                lines.append("  \(lhs)\(pad)\(desc)")
            }
        }
        if includeTarget {
            lines.append("")
            lines.append("Target options: --app <name|bundle_id> | --bundle-id <id> | --pid <pid> | --window-id <id> | --window <title>")
        }
        if includeCommon {
            lines.append("Guard options:  --idempotency-key <key> | --allow-self-control | --ignore-human-idle | --keep-a11y")
        }
        if !notes.isEmpty {
            lines.append("")
            lines.append("Notes:")
            for n in notes { lines.append("  - \(n)") }
        }
        if !examples.isEmpty {
            lines.append("")
            lines.append("Examples:")
            for ex in examples { lines.append("  \(ex)") }
        }
        return lines.joined(separator: "\n")
    }

    public func toSchemaDict(expandShared: Bool = true) -> [String: Any] {
        if !expandShared {
            var compactOpts: [String: Any] = [:]
            for opt in options { compactOpts[opt.flag] = opt.compactTypeValue }
            var inherits: [String] = []
            if includeTarget { inherits.append("target") }
            if includeCommon { inherits.append("guard") }
            var d: [String: Any] = [
                "name": name,
                "summary": summary
            ]
            // Only emit usage for subcommand-dispatched verbs where positional syntax matters; flag-only verbs are fully described by `options`.
            if ["daemon", "adapter", "vision", "schema"].contains(name) {
                d["usage"] = usage
            }
            if !compactOpts.isEmpty { d["options"] = compactOpts }
            if !inherits.isEmpty { d["inherits"] = inherits }
            return d
        }
        var allOpts = options.map { $0.toSchemaDict() }
        if includeTarget {
            allOpts.append(contentsOf: Self.targetOptionSpecs.map { $0.toSchemaDict() })
        }
        if includeCommon {
            allOpts.append(contentsOf: Self.commonOptionSpecs.map { $0.toSchemaDict() })
        }
        var d: [String: Any] = [
            "name": name,
            "usage": usage,
            "summary": summary,
            "options": allOpts
        ]
        if !notes.isEmpty { d["notes"] = notes }
        if !examples.isEmpty { d["examples"] = examples }
        return d
    }

    // MARK: - Built-in Command Catalog (Single Source of Truth)

    public static let targetOptionSpecs: [OptionSpec] = [
        OptionSpec("--app", kind: .value, placeholder: "<name|id>", description: "Target application name or bundle ID"),
        OptionSpec("--bundle-id", kind: .value, placeholder: "<id>", description: "Exact target bundle ID"),
        OptionSpec("--pid", kind: .value, valueType: .int, placeholder: "<pid>", description: "Target process ID"),
        OptionSpec("--window-id", kind: .value, valueType: .int, placeholder: "<id>", description: "Target specific window ID"),
        OptionSpec("--window", kind: .value, placeholder: "<title>", description: "Target window matching title substring")
    ]

    public static let commonOptionSpecs: [OptionSpec] = [
        OptionSpec("--idempotency-key", kind: .value, placeholder: "<key>", description: "Deduplicate retried mutating calls within 60s (replays include replayed=true)"),
        OptionSpec("--allow-self-control", kind: .bool, description: "Allow targeting caller's own ancestor IDE process"),
        OptionSpec("--ignore-human-idle", kind: .bool, description: "Skip human keyboard/mouse idle guard"),
        OptionSpec("--keep-a11y", kind: .bool, description: "Keep self-enabled Electron/Chromium accessibility active")
    ]

    public static let allValueFlags: Set<String> = {
        var set = Set(targetOptionSpecs.map { $0.flag })
        set.insert("--idempotency-key")
        for spec in catalog {
            set.formUnion(spec.valueFlags)
        }
        return set
    }()

    public static let allMultiValueFlags: Set<String> = {
        var set = Set<String>()
        for spec in catalog {
            set.formUnion(spec.multiValueFlags)
        }
        return set
    }()

    public static let catalog: [CommandSpec] = [
        CommandSpec(
            name: "doctor",
            usage: "agent-driver doctor",
            summary: "Health, codesign & TCC check (ensures latest daemon is running to probe live TCC status)."
        ),
        CommandSpec(
            name: "grant",
            usage: "agent-driver grant [--wait-sec 120] [--with-vision]",
            summary: "Guided Accessibility + Input Monitoring (+ opt-in Vision Screen Recording) consent flow.",
            options: [
                OptionSpec("--wait-sec", kind: .value, valueType: .int, placeholder: "<n>", description: "Seconds to wait for TCC approval (default: 120)"),
                OptionSpec("--with-vision", kind: .bool, description: "Also guide opt-in Screen Recording consent for Phase 3 vision commands")
            ]
        ),
        CommandSpec(
            name: "daemon",
            usage: "agent-driver daemon <status|stop|restart>",
            summary: "Inspect or stop/restart the background daemon (stop is idempotent when already stopped)."
        ),
        CommandSpec(
            name: "apps",
            usage: "agent-driver apps [--all]",
            summary: "List running GUI applications.",
            options: [
                OptionSpec("--all", kind: .bool, description: "Include background daemons (verbose; omit for GUI apps)")
            ]
        ),
        CommandSpec(
            name: "app",
            usage: "agent-driver app --app <name|id> --op <op> [--force]",
            summary: "Application lifecycle control.",
            options: [
                OptionSpec("--op", kind: .value, placeholder: "<op>", description: "Lifecycle operation", enumValues: ["launch", "activate", "hide", "unhide", "quit"]),
                OptionSpec("--force", kind: .bool, description: "Force-terminate when --op quit")
            ],
            includeTarget: true,
            includeCommon: true
        ),
        CommandSpec(
            name: "windows",
            usage: "agent-driver windows [--app <name|id>]",
            summary: "List visible windows with multi-display bounds, display_id, state & 20x20 occlusion_ratio.",
            includeTarget: true,
            notes: ["Enriches window titles via Accessibility even without Screen Recording TCC."]
        ),
        CommandSpec(
            name: "window",
            usage: "agent-driver window --app <name|id> [--window-id N] --op <op> [--rect=x,y,w,h]",
            summary: "Window geometry, focus, minimize, and background close operations.",
            options: [
                OptionSpec("--op", kind: .value, placeholder: "<op>", description: "Window operation", enumValues: ["focus", "raise", "move", "resize", "minimize", "unminimize", "close"]),
                OptionSpec("--rect", kind: .value, placeholder: "=x,y,w,h", description: "Target bounds for move/resize (use '=' for negative multi-display x,y)"),
                OptionSpec("--force", kind: .bool, description: "Optional force flag")
            ],
            includeTarget: true,
            includeCommon: true,
            notes: ["'--op close' works in background. If an unsaved document opens a confirmation sheet (Save/Delete), returns close_status=\"sheet_opened\" with incremental @eN diff/tree."]
        ),
        CommandSpec(
            name: "snapshot",
            usage: "agent-driver snapshot --app <name|id> [--window-id N] [--diff] [--scope @eN --offset N] [--query Q]",
            summary: "Capture compact @eN semantic Accessibility tree or incremental diff.",
            options: [
                OptionSpec("--diff", kind: .bool, description: "Return incremental diff against previous revision (if <=60% changed)"),
                OptionSpec("--base-rev", kind: .value, valueType: .int, placeholder: "<n>", description: "Explicit base revision for diff"),
                OptionSpec("--scope", kind: .value, placeholder: "<scope>", description: "window (default) | web | focused | menubar | @eN (container pagination)"),
                OptionSpec("--offset", kind: .value, valueType: .int, placeholder: "<n>", description: "Child offset when paginating a container with --scope @eN"),
                OptionSpec("--query", kind: .value, placeholder: "<text>", description: "Unpaginated filter matching label/value/role substring"),
                OptionSpec("--role", kind: .value, placeholder: "<csv>", description: "Unpaginated filter by short roles (e.g. btn,tf,ta)"),
                OptionSpec("--max-nodes", kind: .value, valueType: .int, placeholder: "<n>", description: "Max @eN refs emitted (default: 250)"),
                OptionSpec("--max-chars", kind: .value, valueType: .int, placeholder: "<n>", description: "Max tree char budget 512..7200 (default: 6800)"),
                OptionSpec("--max-val-chars", kind: .value, valueType: .int, placeholder: "<n>", description: "Max value snippet length per node (default: 120)"),
                OptionSpec("--max-depth", kind: .value, valueType: .int, placeholder: "<n>", description: "Max AX traversal depth (default: 64)"),
                OptionSpec("--visit-budget", kind: .value, valueType: .int, placeholder: "<n>", description: "Max AX nodes visited (default: 12000)"),
                OptionSpec("--include-bounds", kind: .bool, description: "Include [x,y,w,h] screen bounds on nodes")
            ],
            includeTarget: true,
            includeCommon: true
        ),
        CommandSpec(
            name: "menu",
            usage: "agent-driver menu --app <name|id> --path <Menu> <Item> [...]",
            summary: "Invoke macOS AXMenuBar item directly (works even with 0 open windows).",
            options: [
                OptionSpec("--path", kind: .multiValue, placeholder: "<M> <I>...", description: "Menu bar path segments (e.g. --path File New)"),
                OptionSpec("--no-diff", kind: .bool, description: "Skip post-action snapshot/diff"),
                OptionSpec("--settle-ms", kind: .value, valueType: .int, placeholder: "<n>", description: "Post-action AX settle cap in ms (default: 250)")
            ],
            includeTarget: true,
            includeCommon: true,
            notes: ["Disabled menu items (AXEnabled=false, e.g. File > Close while backgrounded) fail explicitly; use 'window --op close' instead."]
        ),
        CommandSpec(
            name: "act",
            usage: "agent-driver act --app <name|id> [--window-id N] (--rev N --ref @eN | --match JSON) [--op <op>] [--value V|-]",
            summary: "Semantic action or untruncated read on an @eN ref, or on a unique --match without a snapshot.",
            options: [
                OptionSpec("--rev", kind: .value, valueType: .int, placeholder: "<n>", description: "Expected snapshot revision (stale_ref returns refreshed rev + tree)"),
                OptionSpec("--ref", kind: .value, placeholder: "<@eN>", description: "Target element ref from snapshot"),
                OptionSpec("--match", kind: .value, placeholder: "<json>", description: "{role,label,contains?,in_sheet?}: act on the single matching element"),
                OptionSpec("--timeout-ms", kind: .value, valueType: .int, placeholder: "<n>", description: "With --match, wait up to n ms for it to appear (default: 1000)"),
                OptionSpec("--op", kind: .value, placeholder: "<op>", description: "Semantic operation", enumValues: ["press", "toggle", "select", "focus", "set_value", "read", "scroll_to_visible", "increment", "decrement", "confirm", "show_menu", "click", "double_click", "right_click"]),
                OptionSpec("--value", kind: .value, placeholder: "<val|->", description: "Value for set_value ('-' reads UTF-8 from stdin)"),
                OptionSpec("--value-file", kind: .value, placeholder: "<path>", description: "Read value payload from file"),
                OptionSpec("--no-diff", kind: .bool, description: "Skip post-action diff"),
                OptionSpec("--settle-ms", kind: .value, valueType: .int, placeholder: "<n>", description: "Post-action AX settle cap in ms (default: 200)")
            ],
            includeTarget: true,
            includeCommon: true,
            notes: [
                "'--op read' returns full untruncated element value/attributes (read-only; secure fields remain [REDACTED]).",
                "If an action closes the targeted window/dialog, returns action_ok=true, diff_status=\"window_closed\" (do NOT retry).",
                "--match returns the batch shape: step_results[0] (with value for read) plus the diff. 2+ matches fail closed."
            ]
        ),
        CommandSpec(
            name: "input",
            usage: "agent-driver input --app <name|id> [--window-id N] --op <op> [options]",
            summary: "Background typing, safe paste, hotkeys, pointer ops & smooth draw_path strokes.",
            options: [
                OptionSpec("--op", kind: .value, placeholder: "<op>", description: "Input operation", enumValues: ["type", "paste", "hotkey", "key_press", "key_down", "key_up", "click_xy", "move_xy", "mouse_down", "mouse_up", "drag_xy", "draw_path", "scroll_xy", "release_all"]),
                OptionSpec("--text", kind: .value, placeholder: "<str>", description: "Text payload for type/paste"),
                OptionSpec("--value", kind: .value, placeholder: "<val|->", description: "Text or JSON path payload ('-' reads stdin)"),
                OptionSpec("--value-file", kind: .value, placeholder: "<path>", description: "Read text or JSON path payload from file"),
                OptionSpec("--keys", kind: .value, placeholder: "<combo>", description: "Key/chord for hotkey/key_press/key_down/key_up"),
                OptionSpec("--x", kind: .value, valueType: .double, placeholder: "<n>", description: "X coordinate (screen/window pts or 0..1 normalized)"),
                OptionSpec("--y", kind: .value, valueType: .double, placeholder: "<n>", description: "Y coordinate (screen/window pts or 0..1 normalized)"),
                OptionSpec("--dx", kind: .value, valueType: .double, placeholder: "<n>", description: "Horizontal delta (lines for scroll_xy, pts/ratio for drag_xy)"),
                OptionSpec("--dy", kind: .value, valueType: .double, placeholder: "<n>", description: "Vertical delta (lines for scroll_xy, pts/ratio for drag_xy)"),
                OptionSpec("--coord-space", kind: .value, placeholder: "<cs>", description: "Coordinate space for XY/path ops", enumValues: ["screen", "window", "normalized"]),
                OptionSpec("--button", kind: .value, placeholder: "<btn>", description: "Mouse button", enumValues: ["left", "right", "center"]),
                OptionSpec("--clicks", kind: .value, valueType: .int, placeholder: "<1..3>", description: "Click count for click_xy (default: 1)"),
                OptionSpec("--modifiers", kind: .value, placeholder: "<csv>", description: "Held modifiers (e.g. cmd,shift,opt,ctrl)"),
                OptionSpec("--steps", kind: .value, valueType: .int, placeholder: "<n>", description: "Interpolation steps for drag_xy/draw_path"),
                OptionSpec("--duration-ms", kind: .value, valueType: .int, placeholder: "<n>", description: "Stroke duration in ms for drag_xy/draw_path"),
                OptionSpec("--path-json", kind: .value, placeholder: "<json>", description: "JSON [[x,y],...] waypoints for draw_path"),
                OptionSpec("--return-diff", kind: .bool, description: "Attach post-input incremental diff"),
                OptionSpec("--settle-ms", kind: .value, valueType: .int, placeholder: "<n>", description: "Post-input AX settle cap in ms (default: 200)"),
                OptionSpec("--no-restore-focus", kind: .bool, description: "Do not restore prior frontmost app"),
                OptionSpec("--no-focus-fallback", kind: .bool, description: "Fail closed instead of transiently raising focus")
            ],
            includeTarget: true,
            includeCommon: true,
            notes: [
                "'--op type' sends Unicode/Emoji/newlines directly in background via post_to_pid (focus_switched=false) and marks documents dirty.",
                "'--op paste' preserves/restores system clipboard (clipboard_restored=true) and restores prior focus (focus_restored=true) synchronously; omit --return-diff for lowest latency.",
                "'--op draw_path' streams smooth vertex-preserving drags across [[x,y],...] waypoints with bounds guard & kill-switch cancellation."
            ]
        ),
        CommandSpec(
            name: "batch",
            usage: "agent-driver batch --app <name|id> [--rev N] --steps-json <json> [--no-diff]",
            summary: "Run 1..20 deterministic act/input/menu/window/wait/sleep steps fail-fast with one final diff.",
            options: [
                OptionSpec("--rev", kind: .value, valueType: .int, placeholder: "<n>", description: "Snapshot rev (required for act ref; optional when using act match)"),
                OptionSpec("--steps-json", kind: .value, placeholder: "<json>", description: "JSON array of {cmd:act|input|menu|window|wait|sleep,...} steps"),
                OptionSpec("--value-file", kind: .value, placeholder: "<path>", description: "Read steps JSON array from file"),
                OptionSpec("--no-diff", kind: .bool, description: "Skip final post-batch diff"),
                OptionSpec("--settle-ms", kind: .value, valueType: .int, placeholder: "<n>", description: "Final AX settle cap in ms (default: 200)")
            ],
            includeTarget: true,
            includeCommon: true,
            notes: [
                "Fails fast on first error or stale_ref (reporting failed_step/completed_steps), short-circuits if window closes, and supports --idempotency-key.",
                "Steps: {cmd:act,match|ref,op,value?,timeout_ms?} {cmd:input,op,text|keys|x,y} {cmd:menu,path:[..]} {cmd:window,op} {cmd:wait,until,text?} {cmd:sleep,ms}.",
                "act match:{role,label,contains?,in_sheet?} is strict-unique and waits up to timeout_ms (default 1000) to appear, so no sleep is needed before it.",
                "act op=read returns value in step_results. A menu that opens a window retargets later steps to it. Prior app focus is restored at the end."
            ]
        ),
        CommandSpec(
            name: "wait",
            usage: "agent-driver wait [--app <name|id>] [--window-id N] --until <cond> [--return-diff] [options]",
            summary: "Event-driven wait via AXObserver, kqueue file watch, or human HID idle.",
            options: [
                OptionSpec("--until", kind: .value, placeholder: "<cond>", description: "Wait condition", enumValues: ["ax_change", "idle", "text", "file_change", "human_idle", "window"], enumAliases: ["ax_changed", "text_appears", "file_changed", "window_opened"]),
                OptionSpec("--watch-file", kind: .value, placeholder: "<path>", description: "File path to watch via kqueue (--app optional)"),
                OptionSpec("--text", kind: .value, placeholder: "<substr>", description: "Substring to wait for in AX tree (--until text)"),
                OptionSpec("--idle-ms", kind: .value, valueType: .int, placeholder: "<n>", description: "Quiet ms for idle/human_idle (default: 500/3000)"),
                OptionSpec("--timeout-ms", kind: .value, valueType: .int, placeholder: "<n>", description: "Max wait duration in ms (default: 10000)"),
                OptionSpec("--stall-ms", kind: .value, valueType: .int, placeholder: "<n>", description: "Optional stall threshold in ms (off unless explicitly set)"),
                OptionSpec("--return-diff", kind: .bool, description: "Attach fresh rev + incremental diff on match (saves a follow-up snapshot)")
            ],
            includeTarget: true,
            includeCommon: true,
            examples: ["agent-driver wait --until file_change --watch-file /tmp/watch.txt --timeout-ms 5000"]
        ),
        CommandSpec(
            name: "adapter",
            usage: "agent-driver adapter <list|exec --name N [--app A]> [--args-json JSON]",
            summary: "Allowlisted probes: workspace.summary (displays), ide.probe (IDE/Electron), web.probe (browsers).",
            options: [
                OptionSpec("--name", kind: .value, placeholder: "<id>", description: "workspace.summary | ide.probe (IDE/Electron) | web.probe (browsers)"),
                OptionSpec("--args-json", kind: .value, placeholder: "<json>", description: "Optional JSON object of adapter arguments")
            ],
            includeTarget: true,
            includeCommon: true
        ),
        CommandSpec(
            name: "vision",
            usage: "agent-driver vision <capture [--format --out --max-dim] | ocr [--lang --min-confidence --keep-image --query --max-blocks]> --app <name|id>",
            summary: "Opt-in local ScreenCaptureKit single-window capture (0600) + budgeted Apple Vision OCR (@oN).",
            options: [
                OptionSpec("--format", kind: .value, placeholder: "<fmt>", description: "[capture] Image format (default: png)", enumValues: ["png", "jpeg"], enumAliases: ["jpg"]),
                OptionSpec("--out", kind: .value, placeholder: "<path>", description: "[capture] Output path inside captures dir or /tmp (rejects '..')"),
                OptionSpec("--max-dim", kind: .value, valueType: .int, placeholder: "<n>", description: "[capture] Max pixel dimension 256..4096 (default: 2048)"),
                OptionSpec("--lang", kind: .value, placeholder: "<l1,l2>", description: "[ocr] Comma-separated BCP-47 languages (default: en-US,zh-Hans)"),
                OptionSpec("--min-confidence", kind: .value, valueType: .double, placeholder: "<0..1>", description: "[ocr] Minimum OCR confidence (default: 0.35)"),
                OptionSpec("--keep-image", kind: .bool, description: "[ocr] Keep temporary OCR screenshot file and return capture_path"),
                OptionSpec("--query", kind: .value, placeholder: "<text>", description: "[ocr] Filter OCR blocks matching text substring"),
                OptionSpec("--offset", kind: .value, valueType: .int, placeholder: "<n>", description: "[ocr] Block offset for pagination (default: 0)"),
                OptionSpec("--max-blocks", kind: .value, valueType: .int, placeholder: "<n>", description: "[ocr] Max OCR blocks emitted (default: 80)"),
                OptionSpec("--max-chars", kind: .value, valueType: .int, placeholder: "<n>", description: "[ocr] Max OCR response char budget (default: 6800)"),
                OptionSpec("--include-blocks", kind: .bool, description: "[ocr] Also include structured JSON blocks array alongside compact tree"),
                OptionSpec("--fast", kind: .bool, description: "[ocr] Use fast Vision recognition (~4x faster)")
            ],
            includeTarget: true,
            includeCommon: true
        ),
        CommandSpec(
            name: "pipe",
            usage: "agent-driver pipe",
            summary: "Persistent NDJSON stdio streaming RPC over one socket (~0.15ms/RPC)."
        ),
        CommandSpec(
            name: "kill-switch",
            usage: "agent-driver kill-switch",
            summary: "Emergency stop: cancels in-flight waits and releases all held keyboard/mouse inputs."
        ),
        CommandSpec(
            name: "schema",
            usage: "agent-driver schema [subcommand]",
            summary: "Emit machine-readable JSON schema of CLI commands, options, exit codes & error codes."
        )
    ]

    public static let byName: [String: CommandSpec] = Dictionary(uniqueKeysWithValues: catalog.map { ($0.name, $0) })

    /// Renders compact top-level `--help` directly from `CommandSpec.catalog` (single source of truth, zero drift).
    public static func renderTopLevelHelp() -> String {
        var lines: [String] = [
            "agent-driver \(BuildInfo.driverVersion) (protocol v\(BuildInfo.protocolVersion), macOS arm64)",
            "",
            "Commands (run 'agent-driver <command> --help' or 'agent-driver schema [command]' for full options):"
        ]
        for spec in catalog {
            let shortUsage = spec.usage.hasPrefix("agent-driver ")
                ? String(spec.usage.dropFirst("agent-driver ".count))
                : spec.usage
            let summaryLine: String = {
                if let opOpt = spec.options.first(where: { $0.flag == "--op" }),
                   let vals = opOpt.enumValues, !vals.isEmpty {
                    return "\(spec.summary) [\(vals.joined(separator: "|"))]"
                }
                if let untilOpt = spec.options.first(where: { $0.flag == "--until" }),
                   let vals = untilOpt.enumValues, !vals.isEmpty {
                    return "\(spec.summary) [\(vals.joined(separator: "|"))]"
                }
                return spec.summary
            }()
            if shortUsage.count <= 40 {
                let pad = String(repeating: " ", count: 42 - shortUsage.count)
                lines.append("  \(shortUsage)\(pad)\(summaryLine)")
            } else {
                lines.append("  \(shortUsage)")
                lines.append("                                            \(summaryLine)")
            }
        }
        lines.append("")
        lines.append("Common flags: --app @frontmost | --window-id <id> (standalone) | --compact (default) | --idempotency-key <key> | --allow-self-control | --ignore-human-idle")
        lines.append("Exit codes: 0=ok, 1=error, 2=timeout/stalled, 3=circuit_breaker, 4=interactive_blocker, 5=human_override")
        return lines.joined(separator: "\n")
    }

    public static func fullSchemaDict() -> [String: Any] {
        var errorCodes: [String: String] = [:]
        for ec in ErrorClass.allCases {
            errorCodes["\(ec.rpcCode)"] = ec.rawValue
        }
        var targetCompact: [String: Any] = [:]
        for opt in targetOptionSpecs { targetCompact[opt.flag] = opt.compactTypeValue }
        var guardCompact: [String: Any] = [:]
        for opt in commonOptionSpecs { guardCompact[opt.flag] = opt.compactTypeValue }
        return [
            "ok": true,
            "driver_version": BuildInfo.driverVersion,
            "protocol_version": BuildInfo.protocolVersion,
            "detail_hint": "Run 'agent-driver schema <command>' for per-option descriptions, notes & examples. Compact JSON is default; omit --pretty to save context budget.",
            "global_flags": ["--compact", "--pretty", "--force-restart", "--help", "-h"],
            "exit_codes": [
                "0": "ok",
                "1": "error",
                "2": "timeout_or_stalled",
                "3": "circuit_breaker",
                "4": "interactive_blocker",
                "5": "human_override"
            ],
            "error_codes": errorCodes,
            "shared_option_groups": [
                "target": targetCompact,
                "guard": guardCompact
            ],
            "commands": catalog.map { $0.toSchemaDict(expandShared: false) }
        ]
    }
}
